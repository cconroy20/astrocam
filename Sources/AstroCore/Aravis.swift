import Foundation
import CAravis

// The Aravis backend: any GenICam camera on USB3 Vision, written against a FLIR (Teledyne) Chameleon3
// CM3-U3-31S4M. Every call for one camera runs on that camera's own serial queue; nothing here is thread-safe.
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
        // USB only. GigE Vision discovery sends broadcasts, which makes macOS ask for local-network access and
        // slows the scan; the Chameleon3 is a USB camera.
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

/// ArvPixelFormat codes (GenICam PFNC) for the monochrome formats this layer converts.
enum PFNC {
    static let mono8: UInt32 = 0x0108_0001
    static let mono10: UInt32 = 0x0110_0003
    static let mono10p: UInt32 = 0x010A_0046
    static let mono12: UInt32 = 0x0110_0005
    static let mono12Packed: UInt32 = 0x010C_0006         // GigE Vision packing: 2 pixels in 3 bytes, high bits first
    static let mono12p: UInt32 = 0x010C_0047              // PFNC packing: 2 pixels in 3 bytes, low bits first
    static let mono16: UInt32 = 0x0110_0007
}

public final class AravisCamera: CameraBackend {
    private var cam: UnsafeMutablePointer<ArvCamera>?
    public private(set) var properties = CameraProperties()
    private var caps = ChameleonCaps()
    private var stream: UnsafeMutablePointer<ArvStream>?
    private var acquiring = false
    private var live = false
    private var needFlush = true                         // the next acquisition starts with a frame exposed with old settings
    private var lastExposure = 0.0
    private var skip = 0                                 // frames to drop when the camera cannot report its settings per frame
    private var canTrigger = false                       // software trigger available: single exposures start on command
    private var triggered = false                        // the running acquisition waits for a software trigger
    private var exposing = false                         // a triggered exposure is under way
    private var retriggers = 0
    private var parser: OpaquePointer?                   // reads the exposure time and gain the camera attaches to each frame
    private var chunkExposure = false, chunkGain = false
    private var pending: OpaquePointer?                  // a received buffer waiting for `finish`
    private var expStart = Date(), readBack = 0.0
    private var bin = 1
    private var region = Subframe(x: 0, y: 0, width: 0, height: 0)
    private var current = CameraSettings()               // the settings as last read back
    public private(set) var droppedFrames = 0

    public init(device: DeviceInfo) throws {
        Aravis.configure()
        guard let c = try gcall("open \(device.name)", { arv_camera_new(device.deviceID, $0) }) else {
            throw CameraError("could not open \(device.name)")
        }
        cam = c
        do { try setup(device) } catch { close(); throw error }
    }

    deinit { close() }

    public func close() {
        teardown()
        if let p = parser { g_object_unref(UnsafeMutableRawPointer(p)); parser = nil }
        if let c = cam { g_object_unref(UnsafeMutableRawPointer(c)); cam = nil }
    }

    private func c() throws -> UnsafeMutablePointer<ArvCamera> {
        guard let c = cam else { throw CameraError("camera not connected") }
        return c
    }

    // MARK: - Connection

    private func setup(_ device: DeviceInfo) throws {
        let c = try c()
        var w: Int32 = 0, h: Int32 = 0
        try gcall("sensor size") { arv_camera_get_sensor_size(c, &w, &h, $0) }
        let vendor = (gtry { arv_camera_get_vendor_name(c, $0) }).flatMap { $0 }.map { String(cString: $0) } ?? ""
        let model = (gtry { arv_camera_get_model_name(c, $0) }).flatMap { $0 }.map { String(cString: $0) } ?? device.name
        let serial = (gtry { arv_camera_get_device_serial_number(c, $0) }).flatMap { $0 }.map { String(cString: $0) } ?? device.serial
        properties = CameraProperties(model: model, manufacturer: vendor, serial: serial, width: Int(w), height: Int(h),
                                      pixelX: 3.45, pixelY: 3.45)
        properties.driver = .aravis
        properties.driverVersion = Aravis.version
        // The pixel size is not a standard GenICam feature. Use it when the camera offers it; the Chameleon3
        // CM3-U3-31S4M (Sony IMX265) has 3.45 µm pixels.
        for name in ["SensorPixelWidth", "PixelWidth"] where isFeature(name) {
            if let v = gtry({ arv_camera_get_float(c, name, $0) }), v > 0.5, v < 50 { properties.pixelX = v; properties.pixelY = v; break }
        }
        for name in ["SensorPixelHeight", "PixelHeight"] where isFeature(name) {
            if let v = gtry({ arv_camera_get_float(c, name, $0) }), v > 0.5, v < 50 { properties.pixelY = v; break }
        }
        properties.adcBits = readADCBits()
        properties.linkSpeed = string("U3VCurrentSpeed") ?? ""

        // Automatic control off: the exposure and gain asked for are the ones used.
        try gcall("exposure auto") { arv_camera_set_exposure_time_auto(c, ARV_AUTO_OFF, $0) }
        if arv_camera_is_gain_available(c, nil) != 0 { try gcall("gain auto") { arv_camera_set_gain_auto(c, ARV_AUTO_OFF, $0) } }
        _ = gtry { arv_camera_set_frame_rate_enable(c, 0, $0) }      // the frame rate follows the exposure time
        // The camera's gamma curve would bend the counts: keep the response linear unless asked.
        if isFeature("GammaEnabled") { _ = gtry { arv_camera_set_boolean(c, "GammaEnabled", 0, $0) } }
        if isFeature("TriggerSelector") { _ = gtry { arv_camera_set_string(c, "TriggerSelector", "FrameStart", $0) } }
        if isFeature("TriggerMode") { _ = gtry { arv_camera_set_string(c, "TriggerMode", "Off", $0) } }
        canTrigger = isFeature("TriggerMode") && isFeature("TriggerSource")
            && gtry({ arv_camera_set_string(c, "TriggerSource", "Software", $0) }) != nil
        setupChunks()

        readCaps()
        if properties.adcBits == 0 { properties.adcBits = 12 }       // not reported: the IMX265 is a 12-bit sensor
        try gcall("binning") { arv_camera_set_binning(c, 1, 1, $0) }
        bin = 1
        try gcall("region") { arv_camera_set_region(c, 0, 0, w, h, $0) }
        region = Subframe(x: 0, y: 0, width: Int(w), height: Int(h))
        current = try readSettings()
    }

    /// Asks the camera to attach its exposure time and gain to every frame, so a frame taken with old settings can
    /// be recognized and dropped.
    private func setupChunks() {
        guard let c = cam, isFeature("ChunkModeActive"), isFeature("ChunkSelector"), isFeature("ChunkEnable") else { return }
        guard gtry({ arv_camera_set_boolean(c, "ChunkModeActive", 1, $0) }) != nil else { return }
        func enable(_ name: String) -> Bool {
            gtry({ arv_camera_set_string(c, "ChunkSelector", name, $0) }) != nil
                && gtry({ arv_camera_set_boolean(c, "ChunkEnable", 1, $0) }) != nil
        }
        chunkExposure = enable("ExposureTime")
        chunkGain = caps.hasGain || isFeature("Gain") ? enable("Gain") : false
        if (chunkExposure || chunkGain) && parser == nil { parser = arv_camera_create_chunk_parser(c) }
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
        if let e, abs(e - readBack) > 0.01 * readBack + 5e-6 { return false }
        if let g, caps.hasGain, abs(g - current.gain) > 0.05 { return false }
        return true
    }

    private func setTrigger(_ on: Bool) throws {
        guard canTrigger, let c = cam else { return }
        try gcall("trigger mode") { arv_camera_set_string(c, "TriggerMode", on ? "On" : "Off", $0) }
        if on { try gcall("trigger source") { arv_camera_set_string(c, "TriggerSource", "Software", $0) } }
    }

    /// Waits until the camera will accept a trigger, then sends it.
    private func fire() throws {
        let c = try c()
        if isFeature("AcquisitionStatusSelector") {
            _ = gtry { arv_camera_set_string(c, "AcquisitionStatusSelector", "FrameTriggerWait", $0) }
            let until = Date().addingTimeInterval(2 + readBack)
            while Date() < until, (gtry { arv_camera_get_boolean(c, "AcquisitionStatus", $0) } ?? 1) == 0 {
                Thread.sleep(forTimeInterval: 0.001)
            }
        }
        try gcall("trigger") { arv_camera_software_trigger(c, $0) }
        expStart = Date()
        exposing = true
    }

    private func isFeature(_ name: String) -> Bool {
        guard let c = cam else { return false }
        return (gtry { arv_camera_is_feature_available(c, name, $0) } ?? 0) != 0
    }

    private func string(_ name: String) -> String? {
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
        // Only the monochrome formats this layer converts.
        let order = ["Mono8", "Mono10", "Mono10p", "Mono12p", "Mono12Packed", "Mono12", "Mono16"]
        k.pixelFormats = order.filter { k.pixelFormats.contains($0) }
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
        caps = k
    }

    public func isAlive() -> Bool {
        guard let c = cam else { return false }
        return gtry { arv_camera_get_exposure_time(c, $0) } != nil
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
        return s
    }

    public func settings() throws -> CameraSettings? { current }

    public func apply(_ s: CameraSettings) throws -> CameraSettings {
        let c = try c()
        // An idle triggered acquisition is only kept for the next exposure: close it so every setting can change.
        if acquiring, triggered, !exposing, pending == nil { teardown() }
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

    /// Sets the exposure time (seconds) and returns the time the camera holds, in seconds. Works during
    /// acquisition.
    @discardableResult
    private func setExposure(_ seconds: Double) throws -> Double {
        let c = try c()
        let us = min(max(seconds, caps.exposureMin), caps.exposureMax) * 1e6
        try gcall("exposure") { arv_camera_set_exposure_time(c, us, $0) }
        return try gcall("exposure") { arv_camera_get_exposure_time(c, $0) } / 1e6
    }

    public func setLiveExposure(_ seconds: Double) throws -> Double {
        let old = readBack
        readBack = try setExposure(seconds)
        if live, abs(readBack - old) > 1e-9 {
            if parser == nil { skip += 1 }                      // otherwise each frame says which exposure it had
            // A frame already under way keeps the old time. Rather than wait out a long one, restart the sensor.
            if old > 0.25, readBack < old, let c = cam {
                _ = gtry { arv_camera_abort_acquisition(c, $0) }
                try gcall("start acquisition") { arv_camera_start_acquisition(c, $0) }
                skip = 0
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
        let want = subframe ?? Subframe(x: 0, y: 0, width: properties.width, height: properties.height)
        let a = alignedSubframe(want, bin: bin, sensorWidth: properties.width, sensorHeight: properties.height, caps: caps)
        if a != region {
            let bx = Int32(a.x / bin), by = Int32(a.y / bin), bw = Int32(a.width / bin), bh = Int32(a.height / bin)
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
        for _ in 0..<buffers { arv_stream_push_buffer(s, arv_buffer_new(Int(payload), nil)) }
    }

    private func startAcquisition(continuous: Bool) throws {
        let c = try c()
        try gcall("acquisition mode") {
            arv_camera_set_acquisition_mode(c, continuous ? ARV_ACQUISITION_MODE_CONTINUOUS : ARV_ACQUISITION_MODE_SINGLE_FRAME, $0)
        }
        try gcall("start acquisition") { arv_camera_start_acquisition(c, $0) }
        acquiring = true
    }

    /// Stops the camera and frees the stream and any buffer held.
    private func teardown(abort: Bool = true) {
        if let p = pending { g_object_unref(UnsafeMutableRawPointer(p)); pending = nil }
        if acquiring, let c = cam {
            if abort { _ = gtry { arv_camera_abort_acquisition(c, $0) } }
            _ = gtry { arv_camera_stop_acquisition(c, $0) }
        }
        acquiring = false
        live = false
        triggered = false
        exposing = false
        if let s = stream { g_object_unref(UnsafeMutableRawPointer(s)); stream = nil }
        if canTrigger, let c = cam { _ = gtry { arv_camera_set_string(c, "TriggerMode", "Off", $0) } }
    }

    /// Whether binning or the region would change, which needs the acquisition stopped.
    private func layoutChanges(bin b: Int, subframe: Subframe?) -> Bool {
        let bin = min(max(1, b), caps.maxBin)
        if bin != self.bin { return true }
        let want = subframe ?? Subframe(x: 0, y: 0, width: properties.width, height: properties.height)
        return alignedSubframe(want, bin: bin, sensorWidth: properties.width, sensorHeight: properties.height, caps: caps) != region
    }

    public func begin(exposure: Double, kind: FrameKind, bin: Int, subframe: Subframe?) throws {
        // Free running, the sensor exposes all the time, and a new exposure time or gain reaches the frame after the
        // one in progress (a 12 s request arrived after 8 s, as a frame exposed for 8 s). With a software trigger
        // the sensor waits, and each exposure starts on command with the settings held at that moment; on
        // 2026-12-30 a run of triggered exposures switching between 2 s, 1 s, 2 ms and 0.5 ms each came back with
        // its own time. The acquisition stays open between exposures: stopping and restarting it between
        // triggers is what stalled the second exposure earlier.
        if canTrigger {
            if !(acquiring && triggered) || layoutChanges(bin: bin, subframe: subframe) {
                teardown()
                try configure(exposure: exposure, bin: bin, subframe: subframe)
                setupChunks()                                   // after any pixel-format change, which can reset them
                try openStream(buffers: 4)                      // this closes any earlier stream, which sets free running
                try setTrigger(true)
                try startAcquisition(continuous: true)
                triggered = true
            } else {
                readBack = try setExposure(exposure)
            }
            if let s = stream { while let old = arv_stream_try_pop_buffer(s) { arv_stream_push_buffer(s, old) } }
            skip = 0
            retriggers = 0
            needFlush = false
            lastExposure = readBack
            try fire()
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
        if pending == nil, let b = arv_stream_try_pop_buffer(s) {
            if triggered {
                // The camera says which settings it used. A frame that is incomplete or does not match is dropped;
                // if no good frame follows, the poll below triggers again.
                let ok = arv_buffer_get_status(b) == ARV_BUFFER_STATUS_SUCCESS && matchesSettings(b) != false
                if ProcessInfo.processInfo.environment["ASTRO_DEBUG"] != nil, !ok {
                    FileHandle.standardError.write("dropped frame: status \(arv_buffer_get_status(b).rawValue), \(chunkValues(b)), want \(readBack)\n".data(using: .utf8)!)
                }
                if ok { pending = b; exposing = false } else { arv_stream_push_buffer(s, b) }
            } else if skip > 0, matchesSettings(b) != true {
                skip -= 1; arv_stream_push_buffer(s, b); expStart = Date()
            } else {
                pending = b
            }
        }
        if pending != nil { return ExposureProgress(ready: true, phase: .idle) }
        let t = Date().timeIntervalSince(expStart)
        if t < readBack { return ExposureProgress(phase: .exposing, remaining: readBack - t) }
        if triggered, t > readBack + 1, retriggers < 2 {           // the frame never came: take it again
            retriggers += 1
            if (try? fire()) == nil { return ExposureProgress(phase: .error) }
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
        teardown()
        try configure(exposure: exposure, bin: bin, subframe: subframe)
        setupChunks()
        try openStream(buffers: 8)
        droppedFrames = 0
        skip = (needFlush || abs(readBack - lastExposure) > 1e-9) ? 1 : 0
        needFlush = false
        lastExposure = readBack
        try startAcquisition(continuous: true)
        live = true
    }

    public func nextFrame(timeout: Double) throws -> Frame? {
        guard live, let s = stream else { throw CameraError("the live stream is not running") }
        guard let b = arv_stream_timeout_pop_buffer(s, UInt64(max(timeout, 0.001) * 1e6)) else { return nil }
        defer { arv_stream_push_buffer(s, b) }                  // the buffer goes back to the stream after the copy
        guard arv_buffer_get_status(b) == ARV_BUFFER_STATUS_SUCCESS else {
            droppedFrames += 1
            if !isAlive() { throw CameraError("the camera stopped answering") }
            return nil
        }
        // A frame exposed with the previous time or gain. The camera says so when it attaches its settings;
        // otherwise one frame is dropped after each change.
        if let ok = matchesSettings(b) {
            if !ok { return nil }
        } else if skip > 0 { skip -= 1; return nil }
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
        guard w > 0, h > 0, let raw = arv_buffer_get_image_data(b, &size) else { throw CameraError("empty frame") }
        let n = w * h
        let src = raw.assumingMemoryBound(to: UInt8.self)
        var out = [UInt16](repeating: 0, count: n)
        var bits = 16
        switch fmt {
        case PFNC.mono8:
            guard size >= n else { throw CameraError("short frame") }
            bits = 8
            out.withUnsafeMutableBufferPointer { d in for i in 0..<n { d[i] = UInt16(src[i]) } }
        case PFNC.mono10, PFNC.mono12, PFNC.mono16:
            guard size >= 2 * n else { throw CameraError("short frame") }
            bits = fmt == PFNC.mono10 ? 10 : fmt == PFNC.mono12 ? 12 : 16
            // The camera sends little-endian 16-bit words, as arm64 stores them.
            out.withUnsafeMutableBytes { d in _ = memcpy(d.baseAddress!, src, 2 * n) }
        case PFNC.mono12p, PFNC.mono12Packed:
            guard size >= n / 2 * 3 else { throw CameraError("short frame") }
            bits = 12
            let low = fmt == PFNC.mono12p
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
        var f = Frame(pixels: out, width: w, height: h, x: region.x, y: region.y, binX: bin, binY: bin)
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
    public func chameleonCaps() -> ChameleonCaps { caps }

    public func capabilities() -> Capabilities {
        var c = Capabilities()
        c.driver = .aravis
        c.hasCooling = false; c.hasPresets = false; c.hasReadoutSpeed = false; c.hasAdvanced = false
        c.chameleon = caps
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
    public func advanced() -> AdvancedState { AdvancedState() }
    public func set(_ setting: AdvancedSetting) throws { throw CameraError("not available on this camera") }
}
