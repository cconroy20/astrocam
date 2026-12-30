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
    private var skip = 0                                 // live frames to drop: the camera sends one more with the old exposure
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
        if isFeature("TriggerMode") { _ = gtry { arv_camera_set_string(c, "TriggerMode", "Off", $0) } }

        readCaps()
        if properties.adcBits == 0 { properties.adcBits = 12 }       // not reported: the IMX265 is a 12-bit sensor
        try gcall("binning") { arv_camera_set_binning(c, 1, 1, $0) }
        bin = 1
        try gcall("region") { arv_camera_set_region(c, 0, 0, w, h, $0) }
        region = Subframe(x: 0, y: 0, width: Int(w), height: Int(h))
        current = try readSettings()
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
        if live, abs(readBack - old) > 1e-9 { skip += 1 }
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
        if let s = stream { g_object_unref(UnsafeMutableRawPointer(s)); stream = nil }
    }

    public func begin(exposure: Double, kind: FrameKind, bin: Int, subframe: Subframe?) throws {
        teardown()
        try configure(exposure: exposure, bin: bin, subframe: subframe)
        try openStream(buffers: 2)
        // The sensor keeps exposing between acquisitions, and a new exposure time or gain reaches the frame after the
        // one in progress. Free running, each frame carried the previous request's time (a 12 s request arrived
        // after 8 s, as a frame exposed for 8 s). So a single exposure runs as a continuous acquisition whose first
        // frame is dropped when the exposure time or another setting changed since the last frame. A software
        // trigger would avoid the wait but stalled on the second exposure in a session.
        skip = (needFlush || abs(readBack - lastExposure) > 1e-9) ? 1 : 0
        needFlush = false
        lastExposure = readBack
        try startAcquisition(continuous: true)
        expStart = Date()
    }

    public func poll() -> ExposureProgress {
        guard acquiring, !live, let s = stream else { return ExposureProgress(phase: .idle) }
        if pending == nil, let b = arv_stream_try_pop_buffer(s) {
            if skip > 0 { skip -= 1; arv_stream_push_buffer(s, b); expStart = Date() } else { pending = b }
        }
        if pending != nil { return ExposureProgress(ready: true, phase: .idle) }
        let t = Date().timeIntervalSince(expStart)
        if t < readBack { return ExposureProgress(phase: .exposing, remaining: readBack - t) }
        if !isAlive() { return ExposureProgress(phase: .error) }
        return ExposureProgress(phase: .downloading, download: 0)
    }

    public func abort() { teardown() }

    public func finish() throws -> Frame {
        guard let b = pending else { throw CameraError("no exposure to read") }
        pending = nil
        defer { g_object_unref(UnsafeMutableRawPointer(b)); teardown(abort: false) }
        return try convert(b, start: expStart)
    }

    public var supportsLive: Bool { true }

    public func startLive(exposure: Double, bin: Int, subframe: Subframe?) throws {
        teardown()
        try configure(exposure: exposure, bin: bin, subframe: subframe)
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
        if skip > 0 { skip -= 1; return nil }                   // a frame exposed with the previous time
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
        f.exposure = readBack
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
