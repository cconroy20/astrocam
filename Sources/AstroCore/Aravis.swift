import Foundation
import CAravis

// The Aravis backend: any GenICam camera on USB3 Vision or GigE Vision. It was written against a FLIR (Teledyne)
// Chameleon3 CM3-U3-31S4M on USB, and extended for a Balluff mvBlueCOUGAR-X on GigE Vision; each feature that not
// every camera has is checked before it is used. Every call for one camera runs on that camera's own serial queue; nothing here is thread-safe.
//
// Units follow GenICam. Aravis takes exposure times in microseconds and gains in dB; this layer takes seconds.
// Auto exposure and auto gain are switched off at connection. A camera left with auto exposure on returned a
// time of 51.7 ms for a request of 20 ms in an early test.

/// Runs an Aravis call that takes a GError and throws the error's message.
@inline(__always)
func gcall<T>(_ what: String, _ body: (UnsafeMutablePointer<UnsafeMutablePointer<GError>?>) -> T) throws -> T {
    var err: UnsafeMutablePointer<GError>?
    let r = body(&err)
    if let e = err {
        let message = String(cString: e.pointee.message)
        g_error_free(e)
        throw CameraError("\(what): \(message)")
    }
    return r
}

/// Like `gcall`, for a value that is only a convenience: the error is dropped and the result is nil.
@inline(__always)
func gtry<T>(_ body: (UnsafeMutablePointer<UnsafeMutablePointer<GError>?>) -> T) -> T? {
    var err: UnsafeMutablePointer<GError>?
    let r = body(&err)
    if let e = err { g_error_free(e); return nil }
    return r
}

public enum Aravis {
    public static var version: String {
        "\(arv_get_major_version()).\(arv_get_minor_version()).\(arv_get_micro_version())"
    }

    private static let setup: Void = {
        // The global device list is USB only. GigE Vision discovery sends broadcasts, which makes macOS ask for
        // local-network access and slows the scan. Network cameras have their own scan (see `Network`), which runs
        // only when the user turned it on, and they are opened through the GigE interface directly.
        arv_disable_interface("GigEVision")
        arv_disable_interface("Fake")
    }()
    static func configure() { _ = setup }

    private static let scanLock = NSLock()

    /// Cameras on USB3 Vision. The list is refreshed at each call. With `retry`, an empty list is tried again for
    /// about two seconds, since a camera just plugged in takes a moment to appear.
    public static func devices(retry: Bool = true) -> [DeviceInfo] {
        configure()
        scanLock.lock(); defer { scanLock.unlock() }
        let attempts = retry ? 5 : 1
        for attempt in 0..<attempts {
            arv_update_device_list()
            var out: [DeviceInfo] = []
            for i in 0..<arv_get_n_devices() {
                guard let id = arv_get_device_id(i) else { continue }
                let model = arv_get_device_model(i).map { String(cString: $0) } ?? "camera"
                let serial = arv_get_device_serial_nbr(i).map { String(cString: $0) } ?? ""
                out.append(DeviceInfo(index: Int(i), name: model, serial: serial, driver: .aravis, deviceID: String(cString: id)))
            }
            if !out.isEmpty || attempt == attempts - 1 { return out }
            Thread.sleep(forTimeInterval: 0.4)
        }
        return []
    }

    public static func shutdown() { arv_shutdown() }
}

/// ArvPixelFormat codes (GenICam PFNC) for the formats this layer converts. The monochrome ones come first. A
/// Bayer format has the layout of the monochrome format of the same depth; its pattern goes to the FITS header.
enum PFNC {
    /// Bayer formats by PFNC code: pattern letters and the monochrome code with the same layout.
    static let bayer: [UInt32: (pattern: String, layout: UInt32)] = {
        var t: [UInt32: (String, UInt32)] = [:]
        let order = ["GRBG", "RGGB", "GBRG", "BGGR"]
        for (i, p) in order.enumerated() {
            t[0x0108_0008 + UInt32(i)] = (p, 0x0108_0001)                 // Bayer?8
            t[0x0110_000C + UInt32(i)] = (p, 0x0110_0003)                 // Bayer?10
            t[0x0110_0010 + UInt32(i)] = (p, 0x0110_0005)                 // Bayer?12
            t[0x010C_002A + UInt32(i)] = (p, 0x010C_0006)                 // Bayer?12Packed
            t[0x0110_002E + UInt32(i)] = (p, 0x0110_0007)                 // Bayer?16
        }
        return t
    }()
    static let mono8: UInt32 = 0x0108_0001
    static let mono10: UInt32 = 0x0110_0003
    static let mono10p: UInt32 = 0x010A_0046
    static let mono12: UInt32 = 0x0110_0005
    static let mono12Packed: UInt32 = 0x010C_0006         // GigE Vision packing: 2 pixels in 3 bytes, high bits first
    static let mono12p: UInt32 = 0x010C_0047              // PFNC packing: 2 pixels in 3 bytes, low bits first
    static let mono16: UInt32 = 0x0110_0007
}

public final class AravisCamera: CameraBackend {
    var cam: UnsafeMutablePointer<ArvCamera>?
    public private(set) var properties = CameraProperties()
    var caps = ChameleonCaps()
    private var stream: UnsafeMutablePointer<ArvStream>?
    var acquiring = false
    private var live = false
    var needFlush = true                         // the next acquisition starts with a frame exposed with old settings
    private var lastExposure = 0.0
    private var staleUntil = Date.distantPast            // live frames arriving before this began before the last change of settings
    private var skip = 0                                 // frames to drop when the camera cannot report its settings per frame
    var canTrigger = false                       // software trigger available: single exposures start on command
    var triggered = false                        // the running acquisition waits for a software trigger
    var exposing = false                         // a triggered exposure is under way
    private var retriggers = 0
    private var parser: OpaquePointer?                   // reads the exposure time and gain the camera attaches to each frame
    private var chunkExposure = false, chunkGain = false
    var pending: OpaquePointer?                  // a received buffer waiting for `finish`
    var expStart = Date(), readBack = 0.0
    private var bin = 1
    private var region = Subframe(x: 0, y: 0, width: 0, height: 0)
    private var current = CameraSettings()               // the settings as last read back
    public private(set) var droppedFrames = 0
    private let cancelLock = NSLock()
    private var canceled = false                         // set by `cancel()` from any thread; cleared by the next begin or startLive
    private var hasStatusSelector = false                // AcquisitionStatus (FrameTriggerWait) is readable
    private var previousExposure = 0.0                   // the exposure time of the last trigger sent, which may still be reading out
    private var frameFloor: UInt64?                      // frames with an id at or below this were triggered earlier
    private var staleRisk = false                        // a retrigger may have left a second frame in flight
    private var chunkUntrusted = false                   // the chunk values disagree with the read-back ones: use the frame status only
    private var chunksUnreadable = false                 // a frame came in a chunk layout Aravis cannot take an image from
    private var lastGood = Date()                        // live: when a frame last matched the settings
    var dead = false                             // the camera stopped answering: skip register writes when closing
    private var aliveAt = Date.distantPast, aliveFailures = 0
    private var controlLoss: ControlLoss?                // set by Aravis when a GigE camera drops this program's control
    private var exposureIncrement = 0.0                  // the camera's exposure step (seconds)
    private var isGigE = false, network = false           // a GigE Vision camera; opened through the network scan's interface
    private var decimation = 1
    private var flir = false                              // a FLIR / Point Grey camera, the one this layer was first tested on
    private var packetSize = 0
    // Triggers, output line and features (AravisFeatures.swift).
    var trigger = TriggerSetup()                         // what the next exposure waits for
    var armed: TriggerSetup?                             // what the open acquisition was armed with
    var waitingForTrigger = false                        // armed for a button or external trigger that has not come
    var exposureTrigger: String?                         // how the exposure now under way was started, for the header
    var triggerCaps: TriggerCaps?
    var strobeCaps: StrobeCaps?
    var levelViaWidth = false                            // level triggers use ExposureMode TriggerWidth (FLIR)
    var widthActive = false                              // ExposureMode is TriggerWidth now
    private var resentSeen: UInt64 = 0, missingSeen: UInt64 = 0, failuresSeen: UInt64 = 0   // stream counts already reported
    private var netWarnAt = Date.distantPast, statsAt = Date.distantPast

    public init(device: DeviceInfo) throws {
        Aravis.configure()
        DriverLock.aravis.lock(); defer { DriverLock.aravis.unlock() }       // not during a device-list scan
        network = device.network
        let opened: UnsafeMutablePointer<ArvCamera>?
        if device.network { opened = try Network.open(device) } else {
            opened = try gcall("open \(device.name)", { arv_camera_new(device.deviceID, $0) })
        }
        guard let c = opened else { throw CameraError("could not open \(device.name)") }
        cam = c
        if device.network { controlLoss = ControlLoss.watch(c) }
        do { try setup(device) } catch { close(); throw error }
    }

    deinit { close() }

    /// Thread-safe. Makes the blocking waits return promptly; cleared by the next `begin` or `startLive`.
    public func cancel() {
        cancelLock.lock(); canceled = true; cancelLock.unlock()
    }
    var isCanceled: Bool {
        cancelLock.lock(); defer { cancelLock.unlock() }
        return canceled
    }
    private func clearCancel() {
        cancelLock.lock(); canceled = false; cancelLock.unlock()
    }
    private var warnings: [String] = []                 // guarded by cancelLock
    func warnOnce(_ message: String) {
        FileHandle.standardError.write("Aravis: \(message)\n".data(using: .utf8)!)
        cancelLock.lock(); warnings.append(message); cancelLock.unlock()
    }
    public func takeWarnings() -> [String] {
        cancelLock.lock(); defer { cancelLock.unlock() }
        let w = warnings; warnings = []
        return w
    }

    public func close() {
        DriverLock.aravis.lock(); defer { DriverLock.aravis.unlock() }
        if network { Network.lock.lock() }
        defer { if network { Network.lock.unlock() } }
        teardown()
        if let p = parser { g_object_unref(UnsafeMutableRawPointer(p)); parser = nil }
        if let c = cam { controlLoss?.stop(c); controlLoss = nil; g_object_unref(UnsafeMutableRawPointer(c)); cam = nil }
    }

    func c() throws -> UnsafeMutablePointer<ArvCamera> {
        guard let c = cam else { throw CameraError("camera not connected") }
        return c
    }

    // MARK: - Connection

    private func setup(_ device: DeviceInfo) throws {
        let c = try c()
        var w: Int32 = 0, h: Int32 = 0
        if gtry({ arv_camera_get_sensor_size(c, &w, &h, $0) }) == nil || w <= 0 || h <= 0 {
            // No SensorWidth and SensorHeight: the largest image the camera makes is the sensor.
            var lo: Int32 = 0, hi: Int32 = 0
            try gcall("sensor size") { arv_camera_get_width_bounds(c, &lo, &hi, $0) }; w = hi
            try gcall("sensor size") { arv_camera_get_height_bounds(c, &lo, &hi, $0) }; h = hi
        }
        let vendor = (gtry { arv_camera_get_vendor_name(c, $0) }).flatMap { $0 }.map { String(cString: $0) } ?? ""
        let model = (gtry { arv_camera_get_model_name(c, $0) }).flatMap { $0 }.map { String(cString: $0) } ?? device.name
        let serial = (gtry { arv_camera_get_device_serial_number(c, $0) }).flatMap { $0 }.map { String(cString: $0) } ?? device.serial
        // The pixel size is not a standard GenICam feature. The Chameleon3 CM3-U3-31S4M (Sony IMX265) has 3.45 µm
        // pixels; for any other camera that does not report one, the size stays 0 (unknown) and the FITS header
        // leaves out the pixel size and scale.
        flir = vendor.lowercased().contains("flir") || vendor.lowercased().contains("point grey") || model.hasPrefix("CM3")
        let pixel = flir ? 3.45 : 0.0
        properties = CameraProperties(model: model, manufacturer: vendor, serial: serial, width: Int(w), height: Int(h),
                                      pixelX: pixel, pixelY: pixel)
        properties.driver = .aravis
        properties.driverVersion = Aravis.version
        for name in ["SensorPixelWidth", "PixelWidth"] where isFeature(name) {
            if let v = gtry({ arv_camera_get_float(c, name, $0) }), v > 0.5, v < 50 { properties.pixelX = v; properties.pixelY = v; break }
        }
        for name in ["SensorPixelHeight", "PixelHeight"] where isFeature(name) {
            if let v = gtry({ arv_camera_get_float(c, name, $0) }), v > 0.5, v < 50 { properties.pixelY = v; break }
        }
        properties.linkSpeed = string("U3VCurrentSpeed") ?? ""
        isGigE = arv_camera_is_gv_device(c) != 0
        if isGigE {
            properties.network = true
            properties.address = device.address
            setupGigE()
        }

        // Automatic control off where the camera has it: the exposure and gain asked for are the ones used.
        if isFeature("ExposureAuto") { _ = gtry { arv_camera_set_exposure_time_auto(c, ARV_AUTO_OFF, $0) } }
        if arv_camera_is_gain_available(c, nil) != 0, isFeature("GainAuto") { _ = gtry { arv_camera_set_gain_auto(c, ARV_AUTO_OFF, $0) } }
        _ = gtry { arv_camera_set_frame_rate_enable(c, 0, $0) }      // the frame rate follows the exposure time
        // The camera's gamma curve would bend the counts: keep the response linear unless asked.
        if isFeature("GammaEnabled") { _ = gtry { arv_camera_set_boolean(c, "GammaEnabled", 0, $0) } }
        // The look-up table would remap the counts too: off at connection, on only when asked.
        if isFeature("LUTEnable") { _ = gtry { arv_camera_set_boolean(c, "LUTEnable", 0, $0) } }
        if isFeature("TriggerSelector") { _ = gtry { arv_camera_set_string(c, "TriggerSelector", "FrameStart", $0) } }
        if isFeature("TriggerMode") { _ = gtry { arv_camera_set_string(c, "TriggerMode", "Off", $0) } }
        canTrigger = isFeature("TriggerMode") && isFeature("TriggerSource") && isFeature("TriggerSoftware")
            && gtry({ arv_camera_set_string(c, "TriggerSource", "Software", $0) }) != nil
        setupChunks()
        hasStatusSelector = isFeature("AcquisitionStatusSelector") && isFeature("AcquisitionStatus")
        exposureIncrement = (gtry { arv_camera_get_exposure_time_increment(c, $0) } ?? 0) / 1e6
        setupTemperature()

        readCaps()
        properties.adcBits = readADCBits()
        if properties.adcBits == 0 { properties.adcBits = guessADCBits() }
        if arv_camera_is_binning_available(c, nil) != 0 { _ = gtry { arv_camera_set_binning(c, 1, 1, $0) } }
        bin = 1
        if caps.maxDecimation > 1 { setDecimation(1) }
        _ = gtry { arv_camera_set_region(c, 0, 0, w, h, $0) }
        region = Subframe(x: 0, y: 0, width: Int(w), height: Int(h))
        current = try readSettings()
    }

    /// GigE Vision: the largest packet size the path carries (jumbo frames when the adapter allows), and the
    /// inter-packet delay the user chose.
    private func setupGigE() {
        guard let c = cam else { return }
        if Network.packetSize > 0 {
            _ = gtry { arv_camera_gv_set_packet_size(c, Int32(clamping: Network.packetSize), $0) }
        } else if gtry({ arv_camera_gv_auto_packet_size(c, $0) }) == nil {
            warnOnce("could not negotiate a packet size; the camera keeps its own")
        }
        packetSize = Int(gtry { arv_camera_gv_get_packet_size(c, $0) } ?? 0)
        if Network.packetDelayNs > 0 { _ = gtry { arv_camera_gv_set_packet_delay(c, Int64(Network.packetDelayNs), $0) } }
        properties.linkSpeed = "GigE, \(packetSize) B packets"
        if packetSize > 0, packetSize < 1400 {
            warnOnce("the network path carries \(packetSize) byte packets; the frame rate may be low")
        }
    }

    /// Picks the sensor for DeviceTemperature when the camera has a selector for it.
    private func setupTemperature() {
        guard let c = cam, isFeature("DeviceTemperatureSelector") else { return }
        var n: UInt32 = 0
        guard let list = gtry({ arv_camera_dup_available_enumerations_as_strings(c, "DeviceTemperatureSelector", &n, $0) }).flatMap({ $0 }) else { return }
        defer { g_free(UnsafeMutableRawPointer(mutating: list)) }
        let names = (0..<Int(n)).compactMap { list[$0].map { String(cString: $0) } }
        for want in ["Sensor", "Mainboard", "Device"] where names.contains(want) {
            if gtry({ arv_camera_set_string(c, "DeviceTemperatureSelector", want, $0) }) != nil { return }
        }
        if let first = names.first { _ = gtry { arv_camera_set_string(c, "DeviceTemperatureSelector", first, $0) } }
    }

    /// The converter depth from the pixel formats offered, when the camera does not say: the largest format
    /// below 16 bits (a 16-bit format on a 12-bit sensor repeats the bits shifted up), else 16.
    private func guessADCBits() -> Int {
        func bits(_ f: String) -> Int {
            f.contains("16") ? 16 : f.contains("12") ? 12 : f.contains("10") ? 10 : f.contains("8") ? 8 : 0
        }
        let b = caps.pixelFormats.map(bits).filter { $0 > 0 }
        return b.filter { $0 < 16 }.max() ?? b.max() ?? 12
    }

    private func setDecimation(_ d: Int) {
        guard let c = cam else { return }
        for f in ["DecimationHorizontal", "DecimationVertical"] where isFeature(f) {
            _ = gtry { arv_camera_set_integer(c, f, Int64(d), $0) }
        }
        decimation = d
        region = Subframe(x: 0, y: 0, width: 0, height: 0)
    }

    /// Asks the camera to attach its exposure time and gain to every frame, so a frame taken with old settings can
    /// be recognized and dropped.
    private func setupChunks() {
        chunkUntrusted = false                              // judged afresh for each acquisition
        guard let c = cam, isFeature("ChunkModeActive"), isFeature("ChunkSelector"), isFeature("ChunkEnable") else { return }
        // Aravis takes the image out of a chunked GigE Vision frame only in the extended layout of GigE Vision 2.0;
        // in the older one the frame arrives complete with no image in it (the mvBlueCOUGAR-X does this by default).
        // A camera that cannot send the extended layout keeps its chunks off.
        if chunksUnreadable || (isGigE && !extendedChunks(c)) {
            _ = gtry { arv_camera_set_boolean(c, "ChunkModeActive", 0, $0) }
            chunkExposure = false; chunkGain = false
            return
        }
        guard gtry({ arv_camera_set_boolean(c, "ChunkModeActive", 1, $0) }) != nil else { return }
        func enable(_ name: String) -> Bool {
            isFeature("Chunk" + name)                          // the parser reads this feature by name
                && gtry({ arv_camera_set_string(c, "ChunkSelector", name, $0) }) != nil
                && gtry({ arv_camera_set_boolean(c, "ChunkEnable", 1, $0) }) != nil
        }
        chunkExposure = enable("ExposureTime")
        chunkGain = caps.hasGain || isFeature("Gain") ? enable("Gain") : false
        if (chunkExposure || chunkGain) && parser == nil { parser = arv_camera_create_chunk_parser(c) }
    }

    /// Asks a GigE Vision camera for the extended chunk layout on stream channel 0, if it can send it. The bit is the
    /// last of the channel's capability register (SCC, 0x0D20) and of its configuration register (SCCFG, 0x0D24).
    private func extendedChunks(_ c: UnsafeMutablePointer<ArvCamera>) -> Bool {
        guard let dev = arv_camera_get_device(c) else { return false }
        var cap: UInt32 = 0, cfg: UInt32 = 0
        guard gtry({ arv_device_read_register(dev, 0x0D20, &cap, $0) }) != nil, cap & 1 != 0,
              gtry({ arv_device_read_register(dev, 0x0D24, &cfg, $0) }) != nil else { return false }
        if cfg & 1 != 0 { return true }
        return gtry({ arv_device_write_register(dev, 0x0D24, cfg | 1, $0) }) != nil
    }

    /// The exposure time (seconds) and gain (dB) the camera reports for a frame, when it attaches them.
    private func chunkValues(_ b: OpaquePointer) -> (exposure: Double?, gain: Double?) {
        guard let p = parser, arv_buffer_has_chunks(b) != 0 else { return (nil, nil) }
        let e = chunkExposure ? gtry { arv_chunk_parser_get_float_value(p, b, "ChunkExposureTime", $0) }.map { $0 / 1e6 } : nil
        let g = chunkGain ? gtry { arv_chunk_parser_get_float_value(p, b, "ChunkGain", $0) } : nil
        return (e, g)
    }

    /// Whether a frame was taken with the settings now held. Nil when the camera does not say.
    private func matchesSettings(_ b: OpaquePointer) -> Bool? {
        let (e, g) = chunkValues(b)
        if e == nil && g == nil { return nil }
        // The tolerance follows the camera's own exposure step, so a camera whose chunk value is rounded
        // differently from its read-back is not taken for a stale frame.
        if let e, abs(e - readBack) > 0.01 * readBack + max(5e-6, 2 * exposureIncrement) { return false }
        if let g, caps.hasGain, abs(g - current.gain) > 0.1 { return false }
        return true
    }

    /// Waits until the camera will accept a trigger, then sends it. The wait is bounded by the exposure still in
    /// progress plus its readout; it ends early on `cancel()` and throws when the camera never becomes ready.
    func fire() throws {
        let c = try c()
        if hasStatusSelector {
            _ = gtry { arv_camera_set_string(c, "AcquisitionStatusSelector", "FrameTriggerWait", $0) }
            let limit = max(previousExposure, readBack) + 1.5
            let until = Date().addingTimeInterval(limit)
            while (gtry { arv_camera_get_boolean(c, "AcquisitionStatus", $0) } ?? 1) == 0 {
                if isCanceled { throw CameraError("canceled") }
                if Date() >= until { throw CameraError("The camera did not become ready for the next exposure. Stop and start again, or reconnect it.") }
                Thread.sleep(forTimeInterval: 0.001)
            }
        }
        if isCanceled { throw CameraError("canceled") }
        if let s = stream { drainStream(s) }
        try gcall("trigger") { arv_camera_software_trigger(c, $0) }
        previousExposure = readBack
        expStart = Date()
        exposing = true
    }

    /// Pops every ready buffer and pushes it back, noting the newest frame id: anything at or below it was
    /// triggered before now and is not the result of the exposure about to start.
    func drainStream(_ s: UnsafeMutablePointer<ArvStream>) {
        var newest: UInt64?
        while let old = arv_stream_try_pop_buffer(s) {
            let id = arv_buffer_get_frame_id(old)
            if id > 0 { newest = max(newest ?? 0, id) }          // a camera that numbers nothing gives 0
            arv_stream_push_buffer(s, old)
        }
        if let n = newest { frameFloor = max(frameFloor ?? 0, n) }
    }

    /// Whether a frame's id is newer than the frames drained before the trigger. Ids that fall far below the
    /// floor are a wraparound or a camera restart and are accepted.
    private func isFresh(_ b: OpaquePointer) -> Bool {
        guard let floor = frameFloor else { return true }
        let id = arv_buffer_get_frame_id(b)
        if id == 0 { return true }
        // A counter narrower than 64 bits wraps, and a restarted camera counts from 1 again: an id far below the
        // floor, or a small id under a large floor, is a new frame.
        return id > floor || floor - id > 1 << 15 || (id < 1000 && floor >= 1000)
    }

    func isFeature(_ name: String) -> Bool {
        guard let c = cam else { return false }
        return (gtry { arv_camera_is_feature_available(c, name, $0) } ?? 0) != 0
    }

    func string(_ name: String) -> String? {
        guard let c = cam, isFeature(name) else { return nil }
        return gtry({ arv_camera_get_string(c, name, $0) }).flatMap { $0 }.map { String(cString: $0) }
    }

    private func readADCBits() -> Int {
        for name in ["AdcBitDepth", "ADCBitDepth", "SensorBitDepth"] {
            if let s = string(name), let n = Int(s.filter(\.isNumber)), n >= 8, n <= 16 { return n }
        }
        return 0
    }

    private func readCaps() {
        guard let c = cam else { return }
        var k = ChameleonCaps()
        var lo = 0.0, hi = 0.0
        if gtry({ arv_camera_get_exposure_time_bounds(c, &lo, &hi, $0) }) != nil { k.exposureMin = lo / 1e6; k.exposureMax = hi / 1e6 }
        if arv_camera_is_gain_available(c, nil) != 0, gtry({ arv_camera_get_gain_bounds(c, &lo, &hi, $0) }) != nil {
            k.gainMin = lo; k.gainMax = hi
        }
        var n: UInt32 = 0
        if let list = gtry({ arv_camera_dup_available_pixel_formats_as_strings(c, &n, $0) }).flatMap({ $0 }) {
            for i in 0..<Int(n) { if let s = list[i] { k.pixelFormats.append(String(cString: s)) } }
            g_free(UnsafeMutableRawPointer(mutating: list))
        }
        // The formats this layer converts: monochrome first, then the raw Bayer formats of a color camera.
        let order = ["Mono8", "Mono10", "Mono10p", "Mono12p", "Mono12Packed", "Mono12", "Mono16"]
        let bayer = ["GR", "RG", "GB", "BG"].flatMap { p in ["8", "10", "12", "12Packed", "16"].map { "Bayer\(p)\($0)" } }
        k.pixelFormats = (order + bayer).filter { k.pixelFormats.contains($0) }
        if arv_camera_is_binning_available(c, nil) != 0 {
            var xl: Int32 = 1, xh: Int32 = 1, yl: Int32 = 1, yh: Int32 = 1
            _ = gtry { arv_camera_get_x_binning_bounds(c, &xl, &xh, $0) }
            _ = gtry { arv_camera_get_y_binning_bounds(c, &yl, &yh, $0) }
            k.maxBin = Int(max(1, min(xh, yh)))
        }
        if arv_camera_is_frame_rate_available(c, nil) != 0, gtry({ arv_camera_get_frame_rate_bounds(c, &lo, &hi, $0) }) != nil {
            k.frameRateMin = lo; k.frameRateMax = hi
        }
        if arv_camera_is_black_level_available(c, nil) != 0, gtry({ arv_camera_get_black_level_bounds(c, &lo, &hi, $0) }) != nil {
            k.blackMin = lo; k.blackMax = hi
        }
        if isFeature("Gamma"), gtry({ arv_camera_get_float_bounds(c, "Gamma", &lo, &hi, $0) }) != nil {
            k.gammaMin = lo; k.gammaMax = hi
        }
        k.widthIncrement = Int(max(1, gtry { arv_camera_get_width_increment(c, $0) } ?? 1))
        k.heightIncrement = Int(max(1, gtry { arv_camera_get_height_increment(c, $0) } ?? 1))
        if arv_camera_is_region_offset_available(c, nil) != 0 {
            k.xIncrement = Int(max(1, gtry { arv_camera_get_x_offset_increment(c, $0) } ?? 1))
            k.yIncrement = Int(max(1, gtry { arv_camera_get_y_offset_increment(c, $0) } ?? 1))
        }
        var wlo: Int32 = 0, whi: Int32 = 0
        if gtry({ arv_camera_get_width_bounds(c, &wlo, &whi, $0) }) != nil { k.minWidth = Int(max(wlo, 1)) }
        if gtry({ arv_camera_get_height_bounds(c, &wlo, &whi, $0) }) != nil { k.minHeight = Int(max(wlo, 1)) }
        k.hasReverse = isFeature("ReverseX") && isFeature("ReverseY")
        k.hasBinningMode = isFeature("BinningHorizontalMode")
        k.hasTemperature = isFeature("DeviceTemperature")
        // SFNC black level is in device units unless the camera says percent.
        if isFeature("BlackLevel") {
            k.blackUnit = flir ? "%" : ""             // the Chameleon reports percent; trust the camera's own unit when given
            if let g = arv_device_get_genicam(arv_camera_get_device(c)), let node = arv_gc_get_node(g, "BlackLevel"),
               g_type_check_instance_is_a(UnsafeMutableRawPointer(node).assumingMemoryBound(to: GTypeInstance.self), arv_gc_float_get_type()) != 0,
               let u = arv_gc_float_get_unit(OpaquePointer(node)) {
                if u.pointee != 0 { k.blackUnit = String(cString: u) }
            }
        }
        if isFeature("DecimationHorizontal"), isFeature("DecimationVertical") {
            var lo: Int64 = 1, hi: Int64 = 1
            if gtry({ arv_camera_get_integer_bounds(c, "DecimationHorizontal", &lo, &hi, $0) }) != nil { k.maxDecimation = Int(max(1, min(hi, 8))) }
        }
        k.hasLUT = isFeature("LUTEnable")
        if isFeature("UserSetSelector"), isFeature("UserSetLoad") {
            var n: UInt32 = 0
            if let list = gtry({ arv_camera_dup_available_enumerations_as_strings(c, "UserSetSelector", &n, $0) }).flatMap({ $0 }) {
                k.userSets = (0..<Int(n)).compactMap { list[$0].map { String(cString: $0) } }
                g_free(UnsafeMutableRawPointer(mutating: list))
            }
        }
        k.isGigE = isGigE
        caps = k
        triggerCaps = readTriggerCaps()
        strobeCaps = readStrobeCaps()
        trigger = triggerCaps?.clamped(trigger) ?? TriggerSetup()
    }

    /// Reads one register, at most once a second: the caller may ask on every poll or frame.
    public func isAlive() -> Bool {
        guard let c = cam, !dead else { return false }
        // A GigE camera that timed out this program's control (a pulled cable, a power cycle) still answers reads.
        if controlLoss?.isSet == true { dead = true; return false }
        if Date().timeIntervalSince(aliveAt) < 1 { return true }
        aliveAt = Date()
        // One failed read can be a passing timeout. Two in a row mean the camera is gone.
        aliveFailures = gtry { arv_camera_get_exposure_time(c, $0) } != nil ? 0 : aliveFailures + 1
        dead = aliveFailures >= 2
        return !dead
    }

    public func deviceTemperature() -> Double? {
        guard let c = cam, caps.hasTemperature else { return nil }
        return gtry { arv_camera_get_float(c, "DeviceTemperature", $0) }
    }

    public func frameRate() -> Double? {
        guard let c = cam else { return nil }
        if isFeature("AcquisitionResultingFrameRate"), let r = gtry({ arv_camera_get_float(c, "AcquisitionResultingFrameRate", $0) }), r > 0 { return r }
        return gtry { arv_camera_get_frame_rate(c, $0) }
    }

    // MARK: - Settings

    private func readSettings() throws -> CameraSettings {
        let c = try c()
        var s = CameraSettings()
        if caps.hasGain { s.gain = try gcall("gain") { arv_camera_get_gain(c, $0) } }
        if let name = try gcall("pixel format", { arv_camera_get_pixel_format_as_string(c, $0) }) { s.pixelFormat = String(cString: name) }
        if caps.hasFrameRate, (gtry { arv_camera_get_frame_rate_enable(c, $0) } ?? 0) != 0 {
            s.frameRate = gtry { arv_camera_get_frame_rate(c, $0) } ?? 0
        }
        if caps.hasBlackLevel { s.blackLevel = gtry { arv_camera_get_black_level(c, $0) } }
        if caps.hasGamma, (gtry { arv_camera_get_boolean(c, "GammaEnabled", $0) } ?? 0) != 0 {
            s.gamma = gtry { arv_camera_get_float(c, "Gamma", $0) }
        }
        if caps.hasReverse {
            s.reverseX = (gtry { arv_camera_get_boolean(c, "ReverseX", $0) } ?? 0) != 0
            s.reverseY = (gtry { arv_camera_get_boolean(c, "ReverseY", $0) } ?? 0) != 0
        }
        if caps.hasBinningMode { s.binSum = (string("BinningHorizontalMode") ?? "").lowercased().hasPrefix("add") }
        s.decimation = decimation
        if caps.hasLUT { s.lutEnabled = (gtry { arv_camera_get_boolean(c, "LUTEnable", $0) } ?? 0) != 0 }
        return s
    }

    public func settings() throws -> CameraSettings? { current }

    public func apply(_ s: CameraSettings) throws -> CameraSettings {
        let before = current
        defer { if live, current != before { settingsChanged(longest: readBack) } }
        do { return try applyAll(s) } catch {
            // Some of the settings may have gone through: keep what the camera holds, for the frames' headers.
            if let held = try? readSettings() { current = held }
            needFlush = true
            throw error
        }
    }

    private func applyAll(_ s: CameraSettings) throws -> CameraSettings {
        let c = try c()
        if let name = s.loadUserSet {
            // A failure is reported as a warning and the request dropped, so the caller does not repeat it.
            do { return try loadUserSet(name) } catch {
                warnOnce("stored settings: \(error.localizedDescription)")
                var back = current; back.loadUserSet = nil
                return back
            }
        }
        // An idle triggered acquisition is only kept for the next exposure: close it so every setting can change.
        // One armed for a button or an external trigger stays armed, and takes the settings a running sensor can take.
        if acquiring, triggered, !exposing, pending == nil, !waitingForTrigger { teardown() }
        // These three cannot change while the sensor runs. Say so instead of dropping the change.
        if acquiring {
            if s.pixelFormat != current.pixelFormat, caps.pixelFormats.contains(s.pixelFormat) {
                throw CameraError("Stop the exposure to change the pixel format.")
            }
            if caps.hasReverse, s.reverseX != current.reverseX || s.reverseY != current.reverseY {
                throw CameraError("Stop the exposure to change the mirroring.")
            }
            if caps.hasBinningMode, s.binSum != current.binSum {
                throw CameraError("Stop the exposure to change the binning mode.")
            }
            if caps.maxDecimation > 1, s.decimation != decimation {
                throw CameraError("Stop the exposure to change the decimation.")
            }
        }
        if !acquiring, caps.maxDecimation > 1, s.decimation != decimation { setDecimation(min(max(1, s.decimation), caps.maxDecimation)) }
        if caps.hasLUT, s.lutEnabled != current.lutEnabled {
            try gcall("look-up table") { arv_camera_set_boolean(c, "LUTEnable", s.lutEnabled ? 1 : 0, $0) }
        }
        if !acquiring, s.pixelFormat != current.pixelFormat, caps.pixelFormats.contains(s.pixelFormat) {
            try gcall("pixel format") { arv_camera_set_pixel_format_from_string(c, s.pixelFormat, $0) }
        }
        if let lo = caps.gainMin, let hi = caps.gainMax {
            try gcall("gain") { arv_camera_set_gain(c, min(max(s.gain, lo), hi), $0) }
        }
        if let lo = caps.frameRateMin, let hi = caps.frameRateMax {
            if s.frameRate > 0 {
                try gcall("frame rate") { arv_camera_set_frame_rate_enable(c, 1, $0) }
                try gcall("frame rate") { arv_camera_set_frame_rate(c, min(max(s.frameRate, lo), hi), $0) }
            } else {
                _ = gtry { arv_camera_set_frame_rate_enable(c, 0, $0) }
            }
        }
        if let lo = caps.blackMin, let hi = caps.blackMax, let b = s.blackLevel {
            try gcall("black level") { arv_camera_set_black_level(c, min(max(b, lo), hi), $0) }
        }
        if let lo = caps.gammaMin, let hi = caps.gammaMax, isFeature("GammaEnabled") {
            if let g = s.gamma, abs(g - 1) > 1e-6 {
                try gcall("gamma") { arv_camera_set_boolean(c, "GammaEnabled", 1, $0) }
                try gcall("gamma") { arv_camera_set_float(c, "Gamma", min(max(g, lo), hi), $0) }
            } else {
                try gcall("gamma") { arv_camera_set_boolean(c, "GammaEnabled", 0, $0) }
            }
        }
        if caps.hasReverse, !acquiring {
            try gcall("mirror") { arv_camera_set_boolean(c, "ReverseX", s.reverseX ? 1 : 0, $0) }
            try gcall("mirror") { arv_camera_set_boolean(c, "ReverseY", s.reverseY ? 1 : 0, $0) }
        }
        if caps.hasBinningMode, !acquiring {
            let mode = s.binSum ? "Additive" : "Average"
            for f in ["BinningHorizontalMode", "BinningVerticalMode"] where isFeature(f) {
                _ = gtry { arv_camera_set_string(c, f, mode, $0) }
            }
        }
        current = try readSettings()
        needFlush = true
        return current
    }

    /// Loads one of the camera's stored settings, then reads everything back: the pixel format, region, binning
    /// and limits can all change. Automatic exposure and gain, the trigger and the chunks are set again.
    private func loadUserSet(_ name: String) throws -> CameraSettings {
        let c = try c()
        guard caps.userSets.contains(name) else { throw CameraError("the camera has no stored setting \(name)") }
        if acquiring, !(triggered && !exposing && pending == nil && !waitingForTrigger) { throw CameraError("Stop the exposure to load stored settings.") }
        teardown()
        try gcall("stored settings") { arv_camera_set_string(c, "UserSetSelector", name, $0) }
        try gcall("stored settings") { arv_camera_execute_command(c, "UserSetLoad", $0) }
        if isFeature("ExposureAuto") { _ = gtry { arv_camera_set_exposure_time_auto(c, ARV_AUTO_OFF, $0) } }
        if arv_camera_is_gain_available(c, nil) != 0, isFeature("GainAuto") { _ = gtry { arv_camera_set_gain_auto(c, ARV_AUTO_OFF, $0) } }
        _ = gtry { arv_camera_set_frame_rate_enable(c, 0, $0) }
        if isFeature("TriggerSelector") { _ = gtry { arv_camera_set_string(c, "TriggerSelector", "FrameStart", $0) } }
        if isFeature("TriggerMode") { _ = gtry { arv_camera_set_string(c, "TriggerMode", "Off", $0) } }
        setupChunks()
        readCaps()
        if arv_camera_is_binning_available(c, nil) != 0 { _ = gtry { arv_camera_set_binning(c, 1, 1, $0) } }
        bin = 1
        if caps.maxDecimation > 1 { setDecimation(1) } else { decimation = 1 }
        var w: Int32 = 0, h: Int32 = 0
        _ = gtry { arv_camera_get_sensor_size(c, &w, &h, $0) }
        if w > 0, h > 0 { _ = gtry { arv_camera_set_region(c, 0, 0, w, h, $0) } }
        region = Subframe(x: 0, y: 0, width: 0, height: 0)
        needFlush = true
        current = try readSettings()
        return current
    }

    /// Sets the exposure time (seconds) and returns the time the camera holds, in seconds. Works during
    /// acquisition.
    @discardableResult
    private func setExposure(_ seconds: Double) throws -> Double {
        let c = try c()
        let us = min(max(seconds, caps.exposureMin), caps.exposureMax) * 1e6
        try gcall("exposure") { arv_camera_set_exposure_time(c, us, $0) }
        return try gcall("exposure") { arv_camera_get_exposure_time(c, $0) } / 1e6
    }

    /// Call after a live change of exposure, gain or the like. Frames already queued were taken before it and go back to
    /// the stream. The one under way arrives within its own exposure time; with short exposures one more is dropped, for
    /// a camera that applies a change a frame late. `nextFrame` ignores this when frames carry their own settings.
    private func settingsChanged(longest: Double) {
        guard live, let s = stream else { return }
        drainStream(s)
        staleUntil = Date().addingTimeInterval(longest + 0.15)
        skip = readBack < 1 ? 1 : 0
        lastGood = Date()
    }

    public func setLiveExposure(_ seconds: Double) throws -> Double {
        let old = readBack
        readBack = try setExposure(seconds)
        if live, abs(readBack - old) > 1e-9 {
            lastGood = Date()
            settingsChanged(longest: max(old, readBack))
            // A frame already under way keeps the old time. Rather than wait out a long one, restart the sensor.
            if old > 0.25, readBack < old, let c = cam {
                _ = gtry { arv_camera_abort_acquisition(c, $0) }
                if let s = stream { drainStream(s) }
                try gcall("start acquisition") { arv_camera_start_acquisition(c, $0) }
                skip = 0; staleUntil = .distantPast
            }
        }
        lastExposure = readBack
        return readBack
    }

    // MARK: - Acquisition

    /// Binning, region and exposure for the next acquisition.
    private func configure(exposure: Double, bin b: Int, subframe: Subframe?) throws {
        let c = try c()
        let bin = min(max(1, b), caps.maxBin)
        if bin != self.bin {
            try gcall("binning") { arv_camera_set_binning(c, Int32(bin), Int32(bin), $0) }
            self.bin = bin
            region = Subframe(x: 0, y: 0, width: 0, height: 0)       // the sensor size in pixels changed
        }
        let eff = bin * decimation                                   // the region is in binned, decimated pixels
        let want = subframe ?? Subframe(x: 0, y: 0, width: properties.width, height: properties.height)
        let a = alignedSubframe(want, bin: eff, sensorWidth: properties.width, sensorHeight: properties.height, caps: caps)
        if a != region {
            let bx = Int32(a.x / eff), by = Int32(a.y / eff), bw = Int32(a.width / eff), bh = Int32(a.height / eff)
            do {
                try gcall("region") { arv_camera_set_region(c, bx, by, bw, bh, $0) }
            } catch {
                // Offsets back to zero first, so the camera never sees a region that leaves the sensor.
                try gcall("region") { arv_camera_set_region(c, 0, 0, bw, bh, $0) }
                try gcall("region") { arv_camera_set_region(c, bx, by, bw, bh, $0) }
            }
            region = a
        }
        readBack = try setExposure(exposure)
    }

    private func openStream(buffers: Int) throws {
        let c = try c()
        teardown()
        let payload = try gcall("payload") { arv_camera_get_payload(c, $0) }
        guard payload > 0, let s = try gcall("stream", { arv_camera_create_stream(c, nil, nil, $0) }) else {
            throw CameraError("could not open a stream")
        }
        stream = s
        if isGigE { tuneGigEStream(s, payload: Int(payload)) }
        for _ in 0..<buffers { arv_stream_push_buffer(s, arv_buffer_new(Int(payload), nil)) }
    }

    private func setProperty(_ obj: UnsafeMutableRawPointer, _ name: String, _ value: Int) {
        let inst = obj.assumingMemoryBound(to: GTypeInstance.self)
        let klass = UnsafeMutableRawPointer(inst.pointee.g_class).assumingMemoryBound(to: GObjectClass.self)
        guard let spec = g_object_class_find_property(klass, name) else { return }
        var v = GValue()
        g_value_init(&v, spec.pointee.value_type)
        defer { g_value_unset(&v) }
        if g_type_fundamental(spec.pointee.value_type) == 12 << 2 { g_value_set_enum(&v, Int32(value)) } else { g_value_set_int(&v, Int32(value)) }
        g_object_set_property(obj.assumingMemoryBound(to: GObject.self), name, &v)
    }

    /// GigE Vision stream: ask the camera to resend lost packets, and size the socket buffer to hold about two
    /// frames at most 8 MiB (macOS caps a socket buffer near that; a larger request is refused).
    private func tuneGigEStream(_ s: UnsafeMutablePointer<ArvStream>, payload: Int) {
        let raw = UnsafeMutableRawPointer(s)
        setProperty(raw, "packet-resend", Int(ARV_GV_STREAM_PACKET_RESEND_ALWAYS.rawValue))
        setProperty(raw, "socket-buffer", Int(ARV_GV_STREAM_SOCKET_BUFFER_FIXED.rawValue))
        setProperty(raw, "socket-buffer-size", min(max(2 * payload, 1 << 21), 8 << 20))
        resentSeen = 0; missingSeen = 0; failuresSeen = 0
        netWarnAt = Date.distantPast
        statsAt = Date()
    }

    /// Reports lost and resent GigE packets, at most every 5 s and only when the counts grew.
    private func checkStreamHealth(force: Bool = false) {
        guard isGigE, let s = stream, force || Date().timeIntervalSince(statsAt) > 1 else { return }
        statsAt = Date()
        let st = streamCounts()
        guard st.resent > resentSeen || st.missing > missingSeen || st.failed > failuresSeen,
              Date().timeIntervalSince(netWarnAt) > 5 else { return }
        _ = s
        resentSeen = st.resent; missingSeen = st.missing; failuresSeen = st.failed
        netWarnAt = Date()
        warnOnce("GigE stream: \(st.resent) packets resent, \(st.missing) missing, \(st.failed) frames incomplete since it started. "
                 + "Check the cable and switch, use jumbo frames (MTU 9000 on this Mac's adapter), or raise the inter-packet delay.")
    }

    /// Packet and frame counts of the open GigE stream: resent and missing packets, and incomplete frames.
    func streamCounts() -> (resent: UInt64, missing: UInt64, failed: UInt64) {
        guard isGigE, let s = stream else { return (0, 0, 0) }
        var resent: UInt64 = 0, missing: UInt64 = 0, done: UInt64 = 0, failed: UInt64 = 0, under: UInt64 = 0
        arv_gv_stream_get_statistics(OpaquePointer(s), &resent, &missing)
        arv_stream_get_statistics(s, &done, &failed, &under)
        return (resent, missing, failed)
    }

    private func startAcquisition(continuous: Bool) throws {
        let c = try c()
        if chunksUnreadable && (chunkExposure || chunkGain) { setupChunks() }      // chunks off before this acquisition
        try gcall("acquisition mode") {
            arv_camera_set_acquisition_mode(c, continuous ? ARV_ACQUISITION_MODE_CONTINUOUS : ARV_ACQUISITION_MODE_SINGLE_FRAME, $0)
        }
        try gcall("start acquisition") { arv_camera_start_acquisition(c, $0) }
        acquiring = true
    }

    /// Stops the camera and frees the stream and any buffer held.
    func teardown(abort: Bool = true) {
        if let p = pending { g_object_unref(UnsafeMutableRawPointer(p)); pending = nil }
        if acquiring, let c = cam, !dead {
            // On a removed device each register write fails at once (libusb answers NO_DEVICE), so these do not
            // block for long; `dead` skips them after the camera has been seen not to answer.
            if abort { _ = gtry { arv_camera_abort_acquisition(c, $0) } }
            _ = gtry { arv_camera_stop_acquisition(c, $0) }
        }
        acquiring = false
        live = false
        triggered = false
        exposing = false
        if let s = stream { g_object_unref(UnsafeMutableRawPointer(s)); stream = nil }
        if canTrigger, let c = cam, !dead {
            _ = gtry { arv_camera_set_string(c, "TriggerMode", "Off", $0) }
            if widthActive { _ = gtry { arv_camera_set_string(c, "ExposureMode", "Timed", $0) }; widthActive = false }
        }
        armed = nil
        waitingForTrigger = false
        frameFloor = nil
    }

    /// Whether binning or the region would change, which needs the acquisition stopped.
    private func layoutChanges(bin b: Int, subframe: Subframe?) -> Bool {
        let bin = min(max(1, b), caps.maxBin)
        if bin != self.bin { return true }
        let want = subframe ?? Subframe(x: 0, y: 0, width: properties.width, height: properties.height)
        return alignedSubframe(want, bin: bin * decimation, sensorWidth: properties.width, sensorHeight: properties.height, caps: caps) != region
    }

    public func begin(exposure: Double, kind: FrameKind, bin: Int, subframe: Subframe?) throws {
        // Free running, the sensor exposes all the time, and a new exposure time or gain reaches the frame after the
        // one in progress (a 12 s request arrived after 8 s, as a frame exposed for 8 s). With a software trigger
        // the sensor waits, and each exposure starts on command with the settings held at that moment; on
        // 2026-12-30 a run of triggered exposures switching between 2 s, 1 s, 2 ms and 0.5 ms each came back with
        // its own time. The acquisition stays open between exposures: stopping and restarting it between
        // triggers is what stalled the second exposure earlier.
        clearCancel()
        if canTrigger {
            // A retrigger may have left a second frame in flight: start from a fresh stream.
            if staleRisk { teardown(); staleRisk = false }
            // A change of trigger source, line, activation or delay needs the acquisition armed again.
            if !(acquiring && triggered) || layoutChanges(bin: bin, subframe: subframe) || armed != armKey(trigger) {
                teardown()
                try configure(exposure: exposure, bin: bin, subframe: subframe)
                setupChunks()                                   // after any pixel-format change, which can reset them
                try openStream(buffers: 4)                      // this closes any earlier stream, which sets free running
                try armTrigger()
                try startAcquisition(continuous: true)
                triggered = true
            } else {
                readBack = try setExposure(exposure)
            }
            skip = 0
            retriggers = 0
            needFlush = false
            lastExposure = readBack
            exposureTrigger = trigger.source == .software ? nil : trigger.summary
            if trigger.source == .software { try fire(); return }
            // A button or an external signal starts this exposure: the camera waits, with the settings held now.
            if let s = stream { drainStream(s) }
            waitingForTrigger = true
            exposing = false
            expStart = Date()
            return
        }
        teardown()
        try configure(exposure: exposure, bin: bin, subframe: subframe)
        try openStream(buffers: 2)
        // No trigger: run free and drop the first frame when a setting changed since the last one.
        skip = (needFlush || abs(readBack - lastExposure) > 1e-9) ? 1 : 0
        needFlush = false
        lastExposure = readBack
        try startAcquisition(continuous: true)
        expStart = Date()
    }

    public func poll() -> ExposureProgress {
        guard acquiring, !live, let s = stream else { return ExposureProgress(phase: .idle) }
        if isCanceled { return ExposureProgress(phase: .idle) }
        checkStreamHealth()
        if pending == nil, let b = arv_stream_try_pop_buffer(s) {
            if triggered {
                // The camera says which settings it used. A frame that is incomplete, older than the trigger or
                // does not match is dropped; if no good frame follows, the poll below triggers again. Once the
                // retriggers are used up, a frame that differs only in its chunk values is accepted, and
                // the chunk values are not used again: the camera reports them differently from its read-back.
                let complete = arv_buffer_get_status(b) == ARV_BUFFER_STATUS_SUCCESS
                let fresh = isFresh(b)
                // An external trigger starts the exposure with the settings armed, and a level trigger sets its own
                // length, so the chunk values say nothing there.
                let match = trigger.source == .external ? nil : matchesSettings(b)
                var ok = complete && fresh && match != false
                if complete && fresh && match == false && (chunkUntrusted || retriggers >= 2) {
                    if !chunkUntrusted {
                        warnOnce("frame chunk values \(chunkValues(b)) differ from the settings read back (\(readBack) s, \(current.gain) dB); trusting the frames")
                    }
                    chunkUntrusted = true
                    ok = true
                }
                if ProcessInfo.processInfo.environment["ASTRO_DEBUG"] != nil, !ok {
                    FileHandle.standardError.write("dropped frame: status \(arv_buffer_get_status(b).rawValue), \(chunkValues(b)), want \(readBack)\n".data(using: .utf8)!)
                }
                if !complete {
                    droppedFrames += 1
                    // The software trigger is sent again below. An external signal is gone with its frame.
                    if waitingForTrigger, trigger.source == .external {
                        warnOnce("the frame of an external trigger arrived damaged and was dropped; the camera waits for the next signal")
                    }
                }
                if ok {
                    pending = b; exposing = false
                    if waitingForTrigger {
                        waitingForTrigger = false
                        // The frame began readBack seconds before it arrived; the camera does not say when the signal came.
                        if trigger.source == .external { expStart = Date().addingTimeInterval(-readBack) }
                    }
                    if retriggers > 0 { staleRisk = true }
                    let id = arv_buffer_get_frame_id(b)
                    if id > 0, id > (frameFloor ?? 0) { frameFloor = id }
                } else { arv_stream_push_buffer(s, b) }
            } else if skip > 0, chunkUntrusted || matchesSettings(b) != true {
                skip -= 1; arv_stream_push_buffer(s, b); expStart = Date()
            } else {
                pending = b
            }
        }
        if pending != nil { return ExposureProgress(ready: true, phase: .idle) }
        if waitingForTrigger { return ExposureProgress(phase: .waiting, awaitingTrigger: true) }
        let t = Date().timeIntervalSince(expStart)
        if t < readBack { return ExposureProgress(phase: .exposing, remaining: readBack - t) }
        if triggered, trigger.source != .external, t > readBack + 1, retriggers < 2 {           // the frame never came: take it again
            retriggers += 1
            do { try fire() } catch { return ExposureProgress(phase: isCanceled ? .idle : .error) }
            return ExposureProgress(phase: .exposing, remaining: readBack)
        }
        if !isAlive() { return ExposureProgress(phase: .error) }
        return ExposureProgress(phase: .downloading, download: 0)
    }

    public func abort() { teardown() }

    public func finish() throws -> Frame {
        guard let b = pending else { throw CameraError("no exposure to read") }
        pending = nil
        if triggered, let s = stream {
            // The acquisition stays open for the next exposure; the buffer goes back to the stream.
            defer { arv_stream_push_buffer(s, b) }
            return try convert(b, start: expStart)
        }
        defer { g_object_unref(UnsafeMutableRawPointer(b)); teardown(abort: false) }
        return try convert(b, start: expStart)
    }

    public var supportsLive: Bool { true }

    public func startLive(exposure: Double, bin: Int, subframe: Subframe?) throws {
        clearCancel()
        teardown()
        try configure(exposure: exposure, bin: bin, subframe: subframe)
        setupChunks()
        try openStream(buffers: 8)
        droppedFrames = 0
        skip = (needFlush || abs(readBack - lastExposure) > 1e-9) ? 1 : 0
        needFlush = false
        lastExposure = readBack
        try startAcquisition(continuous: true)
        lastGood = Date()
        live = true
    }

    public func nextFrame(timeout: Double) throws -> Frame? {
        guard live, let s = stream else { throw CameraError("the live stream is not running") }
        checkStreamHealth()
        // Wait in slices so that `cancel()` is honored within 50 ms.
        let until = Date().addingTimeInterval(max(timeout, 0.001))
        var popped: OpaquePointer?
        while popped == nil {
            if isCanceled { return nil }
            let left = until.timeIntervalSinceNow
            if left <= 0 { return nil }
            popped = arv_stream_timeout_pop_buffer(s, UInt64(min(left, 0.05) * 1e6))
        }
        guard let b = popped else { return nil }
        defer { arv_stream_push_buffer(s, b) }                  // the buffer goes back to the stream after the copy
        guard arv_buffer_get_status(b) == ARV_BUFFER_STATUS_SUCCESS else {
            droppedFrames += 1
            if !isAlive() { throw CameraError("the camera stopped answering") }
            return nil
        }
        // A frame exposed with the previous time or gain. The camera says so when it attaches its settings;
        // otherwise one frame is dropped after each change.
        if !chunkUntrusted, let ok = matchesSettings(b) {
            if !ok {
                // If no frame has matched for a while, the chunk values themselves are off: stop filtering.
                guard Date().timeIntervalSince(lastGood) > 2 + 2 * readBack else { return nil }
                warnOnce("no live frame matched the settings for 2 s (chunk \(chunkValues(b)), read back \(readBack) s, \(current.gain) dB); showing every frame")
                chunkUntrusted = true
            } else { lastGood = Date(); skip = 0; staleUntil = .distantPast }
        } else if Date() < staleUntil { return nil } else if skip > 0 { skip -= 1; return nil }
        return try convert(b, start: nil)
    }

    public func stopLive() { teardown() }

    // MARK: - Frames

    /// Converts a received buffer to 16-bit counts, as the camera sent them.
    private func convert(_ b: OpaquePointer, start: Date?) throws -> Frame {
        let status = arv_buffer_get_status(b)
        guard status == ARV_BUFFER_STATUS_SUCCESS else {
            throw CameraError("the camera returned an incomplete frame (status \(status.rawValue))")
        }
        let w = Int(arv_buffer_get_image_width(b)), h = Int(arv_buffer_get_image_height(b))
        let fmt = UInt32(arv_buffer_get_image_pixel_format(b))
        var size = 0
        guard w > 0, h > 0, let raw = arv_buffer_get_image_data(b, &size) else {
            let type = arv_buffer_get_payload_type(b)
            if type == ARV_BUFFER_PAYLOAD_TYPE_CHUNK_DATA {
                chunksUnreadable = true                         // the next acquisition starts with chunks off
                throw CameraError("the camera sent the frame in a chunk layout Aravis cannot read; chunk data is now off")
            }
            throw CameraError("empty frame (payload type \(type.rawValue))")
        }
        let n = w * h
        let src = raw.assumingMemoryBound(to: UInt8.self)
        var out = [UInt16](repeating: 0, count: n)
        var bits = 16
        var bayerName: String?
        var layout = fmt
        if let b = PFNC.bayer[fmt] { bayerName = b.pattern; layout = b.layout }
        switch layout {
        case PFNC.mono8:
            guard size >= n else { throw CameraError("short frame") }
            bits = 8
            out.withUnsafeMutableBufferPointer { d in for i in 0..<n { d[i] = UInt16(src[i]) } }
        case PFNC.mono10, PFNC.mono12, PFNC.mono16:
            guard size >= 2 * n else { throw CameraError("short frame") }
            bits = layout == PFNC.mono10 ? 10 : layout == PFNC.mono12 ? 12 : 16
            // The camera sends little-endian 16-bit words, as arm64 stores them.
            out.withUnsafeMutableBytes { d in _ = memcpy(d.baseAddress!, src, 2 * n) }
        case PFNC.mono12p, PFNC.mono12Packed:
            guard size >= n / 2 * 3 else { throw CameraError("short frame") }
            bits = 12
            let low = layout == PFNC.mono12p
            out.withUnsafeMutableBufferPointer { d in
                for k in 0..<(n / 2) {
                    let b0 = UInt16(src[3 * k]), b1 = UInt16(src[3 * k + 1]), b2 = UInt16(src[3 * k + 2])
                    if low {
                        d[2 * k] = b0 | (b1 & 0x0F) << 8
                        d[2 * k + 1] = (b1 >> 4) | b2 << 4
                    } else {
                        d[2 * k] = b0 << 4 | (b1 & 0x0F)
                        d[2 * k + 1] = b2 << 4 | (b1 >> 4)
                    }
                }
            }
        case PFNC.mono10p:
            guard size >= n * 10 / 8 else { throw CameraError("short frame") }
            bits = 10
            out.withUnsafeMutableBufferPointer { d in
                for k in 0..<(n / 4) {
                    let o = 5 * k
                    let v = UInt64(src[o]) | UInt64(src[o + 1]) << 8 | UInt64(src[o + 2]) << 16 | UInt64(src[o + 3]) << 24 | UInt64(src[o + 4]) << 32
                    for j in 0..<4 { d[4 * k + j] = UInt16((v >> UInt64(10 * j)) & 0x3FF) }
                }
            }
        default:
            throw CameraError(String(format: "the pixel format 0x%08X is not monochrome 8, 10, 12 or 16 bit", fmt))
        }
        let eff = bin * decimation
        var f = Frame(pixels: out, width: w, height: h, x: region.x, y: region.y, binX: eff, binY: eff)
        f.decimation = decimation
        if let p = bayerName, eff == 1 { f.bayerPattern = Self.shifted(p, x: region.x, y: region.y, mirrorX: current.reverseX && w % 2 == 0, mirrorY: current.reverseY && h % 2 == 0) }
        f.trigger = exposureTrigger
        f.exposure = chunkValues(b).exposure ?? readBack       // the camera's own figure when it attaches one
        f.kind = .light
        f.bitDepth = bits
        f.pixelFormat = current.pixelFormat
        f.gainDB = caps.hasGain ? current.gain : nil
        f.blackLevel = current.blackLevel
        f.mirrorX = current.reverseX; f.mirrorY = current.reverseY
        f.camera = properties
        if let s = start { f.start = s } else {
            let ns = arv_buffer_get_system_timestamp(b)
            f.start = (ns > 0 ? Date(timeIntervalSince1970: Double(ns) / 1e9) : Date()).addingTimeInterval(-readBack)
        }
        return f
    }
}

extension AravisCamera {
    /// The pattern seen at the top left of a frame: an odd offset or a mirror swaps the columns or the rows.
    static func shifted(_ p: String, x: Int, y: Int, mirrorX: Bool, mirrorY: Bool) -> String {
        var c = Array(p)
        if (x % 2 == 1) != mirrorX { c.swapAt(0, 1); c.swapAt(2, 3) }
        if (y % 2 == 1) != mirrorY { c.swapAt(0, 2); c.swapAt(1, 3) }
        return String(c)
    }

    public func chameleonCaps() -> ChameleonCaps { caps }

    public func capabilities() -> Capabilities {
        var c = Capabilities()
        c.driver = .aravis
        c.hasCooling = false; c.hasPresets = false; c.hasReadoutSpeed = false; c.hasAdvanced = false
        c.chameleon = caps
        c.trigger = triggerCaps
        c.strobe = strobeCaps
        return c
    }
    public func cooling() throws -> CoolingInfo { throw CameraError("no cooler") }
    public func setCooling(_ celsius: Double) throws { throw CameraError("no cooler") }
    public func warmUp() throws {}
    public func gainState() throws -> GainState? { nil }
    public func setPreset(_ mode: GainMode) throws { throw CameraError("no gain presets") }
    public func setGain(_ gain: Int, offset: Int) throws { throw CameraError("no gain presets") }
    public func readoutSpeed() throws -> ReadoutSpeed? { nil }
    public func setReadoutSpeed(_ speed: ReadoutSpeed) throws { throw CameraError("no readout speed") }
    public func advanced() -> AdvancedState {
        var a = AdvancedState()
        guard let c = cam else { return a }
        a.features = readFeatures()
        a.userSetDefault = userSetDefault()
        guard isGigE else { return a }
        let st = streamCounts()
        a.gige = GigEState(packetSize: packetSize, packetDelayNs: Int(gtry { arv_camera_gv_get_packet_delay(c, $0) } ?? 0),
                           address: properties.address, resent: st.resent, missing: st.missing, failed: st.failed)
        return a
    }
    public func set(_ setting: AdvancedSetting) throws {
        switch setting {
        case .feature(let name, let value): try setFeature(name, value); return
        case .userSetSave(let name): try saveUserSet(name); return
        case .userSetDefault(let name): try setUserSetDefault(name); return
        default: break
        }
        guard isGigE, let c = cam else { throw CameraError("not available on this camera") }
        switch setting {
        case .gigePacketSize(let size):
            // An idle triggered acquisition is only kept for the next exposure.
            if acquiring, triggered, !exposing, pending == nil, !waitingForTrigger { teardown() }
            if acquiring { throw CameraError("Stop the exposure to change the packet size.") }
            if size > 0 {
                try gcall("packet size") { arv_camera_gv_set_packet_size(c, Int32(clamping: size), $0) }
            } else {
                _ = try gcall("packet size") { arv_camera_gv_auto_packet_size(c, $0) }
            }
            Network.packetSize = size
            packetSize = Int(gtry { arv_camera_gv_get_packet_size(c, $0) } ?? 0)
            properties.linkSpeed = "GigE, \(packetSize) B packets"
        case .gigePacketDelay(let ns):
            try gcall("packet delay") { arv_camera_gv_set_packet_delay(c, Int64(max(0, ns)), $0) }
            Network.packetDelayNs = ns
        default:
            throw CameraError("not available on this camera")
        }
    }
}

/// Notes that a GigE camera took away this program's control, from Aravis's "control-lost" signal. The signal comes on
/// Aravis's heartbeat thread, so the note is behind a lock; the signal connection holds its own reference to it.
final class ControlLoss: @unchecked Sendable {
    private let lock = NSLock()
    private var lost = false
    private var handler: gulong = 0
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return lost }
    private func set() { lock.lock(); lost = true; lock.unlock() }

    static func watch(_ cam: UnsafeMutablePointer<ArvCamera>) -> ControlLoss? {
        guard let dev = arv_camera_get_device(cam) else { return nil }
        let note = ControlLoss()
        let call: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void = { _, data in
            if let data { Unmanaged<ControlLoss>.fromOpaque(data).takeUnretainedValue().set() }
        }
        note.handler = g_signal_connect_data(UnsafeMutableRawPointer(dev), "control-lost", unsafeBitCast(call, to: GCallback.self),
                                             Unmanaged.passRetained(note).toOpaque(), { data, _ in
            if let data { Unmanaged<ControlLoss>.fromOpaque(data).release() }
        }, GConnectFlags(rawValue: 0))
        return note
    }

    func stop(_ cam: UnsafeMutablePointer<ArvCamera>) {
        if handler != 0, let dev = arv_camera_get_device(cam) { g_signal_handler_disconnect(UnsafeMutableRawPointer(dev), handler) }
        handler = 0
    }
}
