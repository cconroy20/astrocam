import Foundation
import CASI

// The ZWO backend: ASI cameras through ZWO's ASI Camera SDK (v1.41, Apple silicon build from INDI's indi-3rdparty).
// Written against an ASI6200MM Pro (Sony IMX455, mono, 9576 x 6388, 3.76 µm, 16 bit, cooled).
//
// Every call for one camera runs on that camera's own serial queue, as for the other backends. The SDK names a
// camera by an integer ID that is its index in the SDK's list at the time of the call, so two things matter here:
// the serial number (read after opening) is what identifies a camera across scans, and enumeration, open and close
// are serialized by one lock so that two tabs never walk the list at once. Calls on an open camera take no lock.
//
// Units: exposure in microseconds in the SDK and seconds here; temperature in tenths of a degree C; target
// temperature in whole degrees; cooler power in percent; ROI sizes and start positions in binned pixels.
// Frames are RAW16, little-endian words. The SDK scales cameras with a 12-bit or 14-bit converter up to 16 bits.

public struct ZWOCaps: Sendable {
    public var exposureMin = 32e-6, exposureMax = 2000.0       // seconds
    public var bins: [Int] = [1]
    public var maxBin: Int { bins.max() ?? 1 }
    public var gainMin = 0, gainMax = 0, offsetMin = 0, offsetMax = 0
    public var bandwidthMin: Int?, bandwidthMax: Int?
    public var hasHighSpeed = false, hasHardwareBin = false, hasFlip = false, hasAntiDew = false
    public var hasCooler = false, targetMin = -40, targetMax = 30
    public var mechanicalShutter = false, color = false
    /// ROI sizes in binned pixels must be multiples of these; the start position is kept even.
    public var widthIncrement = 8, heightIncrement = 2
    public init() {}
    public var hasBandwidth: Bool { bandwidthMin != nil && bandwidthMax != nil }
    /// The region rules in the form the shared subframe helper takes.
    var regionRules: ChameleonCaps {
        var k = ChameleonCaps()
        k.widthIncrement = widthIncrement; k.heightIncrement = heightIncrement
        k.xIncrement = 2; k.yIncrement = 2; k.minWidth = 64; k.minHeight = 64
        return k
    }
}

public struct ZWOState: Sendable {
    public var bandwidth = 100
    public var highSpeed = false, hardwareBin = false, antiDew = false
    public var flip = 0
}

func zcheck(_ code: Int32, _ what: String) throws {
    if code != 0 {
        let names = ["OK", "invalid index", "invalid ID", "invalid control type", "camera closed", "camera removed",
                     "invalid path", "invalid file format", "invalid size", "invalid image type", "start position out of bounds",
                     "timeout", "stop capture first", "buffer too small", "video mode active", "exposure in progress",
                     "general error (value out of range?)", "invalid mode"]
        let i = Int(code)
        throw CameraError("\(what): \(names.indices.contains(i) ? names[i] : "error \(i)")")
    }
}

public enum ZWOSDK {
    private static let lock = NSLock()
    private static var serials: [String: String] = [:]      // "index|name" -> serial, valid while the camera count holds
    private static var cachedCount = -1
    private static var opened: [Int: (name: String, serial: String)] = [:]   // cameras this process holds, by SDK ID

    /// Nil when ZWO's library loads. Otherwise a note for the user: the library is built for macOS 15 and the app
    /// runs on macOS 14, where it may not load. Cameras from the other drivers work either way.
    public static var unavailableNote: String? {
        if ASILibraryLoaded() != 0 { return nil }
        return "ZWO cameras need macOS 15 or later; the ZWO library did not load."
    }

    /// "1.41.0.0"
    public static var version: String {
        if ASILibraryLoaded() == 0 { return "not loaded" }
        guard let c = ASIGetSDKVersion() else { return "" }
        return String(cString: c).replacingOccurrences(of: ", ", with: ".").replacingOccurrences(of: ",", with: ".")
    }

    static func name(_ info: ASI_CAMERA_INFO) -> String { cString(info.Name) }

    /// The serial number needs an open camera. The scan opens each camera once, briefly, and remembers the answer
    /// until the number of cameras changes; a camera that a tab holds is not opened again.
    static func serial(ofOpen id: Int) -> String? {
        var sn = ASI_SN()
        guard ASIGetSerialNumber(Int32(id), &sn) == 0 else { return nil }
        let s = withUnsafeBytes(of: sn.id) { $0.map { String(format: "%02X", $0) }.joined() }
        return s.allSatisfy({ $0 == "0" }) ? nil : s
    }

    public static func devices() -> [DeviceInfo] {
        lock.lock(); defer { lock.unlock() }
        let n = Int(ASIGetNumOfConnectedCameras())
        if n != cachedCount { serials.removeAll(); cachedCount = n }
        var out: [DeviceInfo] = []
        for i in 0..<n {
            var info = ASI_CAMERA_INFO()
            guard ASIGetCameraProperty(&info, Int32(i)) == 0 else { continue }
            let nm = name(info), key = "\(i)|\(nm)"
            var sn = ""
            if let o = opened[Int(info.CameraID)], o.name == nm { sn = o.serial }
            else if let s = serials[key] { sn = s }
            else if ASIOpenCamera(info.CameraID) == 0 {
                if let s = serial(ofOpen: Int(info.CameraID)) { sn = s; serials[key] = s }
                ASICloseCamera(info.CameraID)
            }
            out.append(DeviceInfo(index: i, name: nm, serial: sn, driver: .zwo))
        }
        return out
    }

    static func open(_ d: DeviceInfo) throws -> (id: Int, info: ASI_CAMERA_INFO, serial: String) {
        lock.lock(); defer { lock.unlock() }
        let n = Int(ASIGetNumOfConnectedCameras())
        if n != cachedCount { serials.removeAll(); cachedCount = n }
        guard n > 0 else { throw CameraError("no ZWO camera connected") }
        // The camera may have moved in the list since the scan: try its old slot first, then the others, and
        // keep the one whose serial number matches.
        var order = Array(0..<n)
        if order.contains(d.index) { order.removeAll { $0 == d.index }; order.insert(d.index, at: 0) }
        var busy = false
        for i in order {
            var info = ASI_CAMERA_INFO()
            guard ASIGetCameraProperty(&info, Int32(i)) == 0 else { continue }
            let id = Int(info.CameraID)
            if opened[id] != nil { continue }
            guard ASIOpenCamera(info.CameraID) == 0 else { busy = true; continue }
            let sn = serial(ofOpen: id) ?? ""
            if !d.serial.isEmpty, !sn.isEmpty, sn != d.serial { ASICloseCamera(info.CameraID); continue }
            guard ASIInitCamera(info.CameraID) == 0 else { ASICloseCamera(info.CameraID); throw CameraError("could not initialize \(name(info))") }
            opened[id] = (name(info), sn)
            serials["\(i)|\(name(info))"] = sn
            return (id, info, sn)
        }
        throw CameraError(busy ? "could not open \(d.name): is another program using it?" : "\(d.name) is no longer connected")
    }

    static func close(_ id: Int) {
        lock.lock(); defer { lock.unlock() }
        ASICloseCamera(Int32(id))
        opened[id] = nil
    }

    public static func shutdown() {}
}

extension ASI_CONTROL_TYPE { var c: Int32 { Int32(rawValue) } }

private func cString<T>(_ tuple: T) -> String {
    withUnsafeBytes(of: tuple) { raw in
        String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }
}

public final class ZWOCamera: CameraBackend {
    private var id: Int32
    private var open = true
    public private(set) var properties = CameraProperties()
    private var zcaps = ZWOCaps()
    private var info = ASI_CAMERA_INFO()
    private var ranges: [Int32: (min: Int, max: Int, writable: Bool)] = [:]
    private var setpoint: Double?
    private var presetValues: [GainMode: (gain: Int, offset: Int)] = [:]
    private let openedAt = Date()
    // The exposure under way.
    private var expStart = Date(), expLength = 0.0, expKind = FrameKind.light
    private var expROI = (x: 0, y: 0, w: 0, h: 0, bin: 1)
    // The live stream.
    private var live = false, liveROI = (x: 0, y: 0, w: 0, h: 0, bin: 1), liveExposure = 0.0
    private var liveBuffer: [UInt8] = []
    private var liveMarks: [Date] = []

    public init(device: DeviceInfo) throws {
        let o = try ZWOSDK.open(device)
        id = Int32(o.id); info = o.info
        properties = CameraProperties(model: ZWOSDK.name(info), manufacturer: "ZWO", serial: o.serial,
                                      width: Int(info.MaxWidth), height: Int(info.MaxHeight),
                                      pixelX: info.PixelSize, pixelY: info.PixelSize,
                                      sdkVersion: 0, driver: .zwo, driverVersion: ZWOSDK.version,
                                      adcBits: Int(info.BitDepth),
                                      linkSpeed: info.IsUSB3Camera.rawValue == 1 ? (info.IsUSB3Host.rawValue == 1 ? "SuperSpeed" : "High-Speed (USB 3 camera on a USB 2 port)") : "High-Speed")
        do { try configure() } catch { ZWOSDK.close(o.id); open = false; throw error }
    }

    deinit { close() }

    public func close() {
        guard open else { return }
        open = false
        stopLive()
        _ = ASIStopExposure(id)
        ZWOSDK.close(Int(id))
    }

    private func ctl(_ type: ASI_CONTROL_TYPE) -> Int? {
        var v = 0, a: Int32 = 0
        return ASIGetControlValue(id, type.c, &v, &a) == 0 ? Int(v) : nil
    }

    private func setCtl(_ type: ASI_CONTROL_TYPE, _ v: Int, _ what: String) throws {
        try zcheck(ASISetControlValue(id, type.c, v, 0), what)
    }

    /// Reads the control table, switches every automatic control off and sets the full frame in RAW16.
    private func configure() throws {
        var n: Int32 = 0
        try zcheck(ASIGetNumOfControls(id, &n), "controls")
        for k in 0..<n {
            var cc = ASI_CONTROL_CAPS()
            guard ASIGetControlCaps(id, k, &cc) == 0 else { continue }
            ranges[cc.ControlType.c] = (Int(cc.MinValue), Int(cc.MaxValue), cc.IsWritable.rawValue == 1)
        }
        func has(_ t: ASI_CONTROL_TYPE) -> Bool { ranges[t.c] != nil }
        var z = ZWOCaps()
        if let e = ranges[ASI_EXPOSURE.c] { z.exposureMin = Double(e.min) * 1e-6; z.exposureMax = Double(e.max) * 1e-6 }
        for b in Mirror(reflecting: info.SupportedBins).children.compactMap({ $0.value as? Int32 }).prefix(while: { $0 != 0 }) { z.bins.append(Int(b)) }
        z.bins = Array(Set(z.bins)).sorted()
        if let g = ranges[ASI_GAIN.c] { z.gainMin = g.min; z.gainMax = g.max }
        if let o = ranges[ASI_OFFSET.c] { z.offsetMin = o.min; z.offsetMax = o.max }
        if let b = ranges[ASI_BANDWIDTHOVERLOAD.c] { z.bandwidthMin = b.min; z.bandwidthMax = b.max }
        z.hasHighSpeed = has(ASI_HIGH_SPEED_MODE); z.hasHardwareBin = has(ASI_HARDWARE_BIN)
        z.hasFlip = has(ASI_FLIP); z.hasAntiDew = has(ASI_ANTI_DEW_HEATER)
        z.hasCooler = info.IsCoolerCam.rawValue == 1 && has(ASI_COOLER_ON)
        if let t = ranges[ASI_TARGET_TEMP.c] { z.targetMin = t.min; z.targetMax = t.max }
        z.mechanicalShutter = info.MechanicalShutter.rawValue == 1
        z.color = info.IsColorCam.rawValue == 1
        zcaps = z
        // Automatic exposure and gain stay off: the values asked for are the values used.
        for t in [ASI_GAIN, ASI_EXPOSURE, ASI_BANDWIDTHOVERLOAD] where has(t) {
            if let v = ctl(t) { _ = ASISetControlValue(id, t.c, v, 0) }
        }
        var hdr = 0, unity = 0, rnGain = 0, rn = 0
        var a: Int32 = 0, b: Int32 = 0, c: Int32 = 0, d: Int32 = 0
        if ASIGetGainOffset(id, &a, &b, &c, &d) == 0 { hdr = Int(a); unity = Int(b); rnGain = Int(c); rn = Int(d) }
        _ = unity
        presetValues = [.low: (z.gainMin, hdr), .high: (rnGain, rn)]
        liveROI = (0, 0, properties.width, properties.height, 1)
        try zcheck(ASISetROIFormat(id, Int32(properties.width), Int32(properties.height), 1, ASI_IMG_RAW16.rawValue), "image format")
        _ = ASISetStartPos(id, 0, 0)
    }

    private func gettingTemperature() -> Double? {
        guard let t = ctl(ASI_TEMPERATURE) else { return nil }
        // The SDK reports 0 until its first temperature read, a second or two after the camera opens.
        if t == 0 && Date().timeIntervalSince(openedAt) < 6 { return nil }
        return Double(t) / 10
    }

    // MARK: - Cooling

    public func cooling() throws -> CoolingInfo {
        guard open else { throw CameraError("camera not connected") }
        guard let t = ctl(ASI_TEMPERATURE) else { throw CameraError("temperature: camera not answering") }
        _ = t
        var c = CoolingInfo()
        c.temperature = gettingTemperature()
        c.canSetpoint = zcaps.hasCooler
        if zcaps.hasCooler {
            c.on = (ctl(ASI_COOLER_ON) ?? 0) != 0
            c.power = ctl(ASI_COOLER_POWER_PERC).map { Double($0) / 100 }
        }
        if c.on, setpoint == nil, let s = ctl(ASI_TARGET_TEMP) { setpoint = Double(s) }
        return c
    }

    public func setCooling(_ celsius: Double) throws {
        guard zcaps.hasCooler else { throw CameraError("this camera has no cooler") }
        let t = min(max(Int(celsius.rounded()), zcaps.targetMin), zcaps.targetMax)
        try setCtl(ASI_TARGET_TEMP, t, "target temperature")
        try setCtl(ASI_COOLER_ON, 1, "cooler")
        setpoint = Double(t)
    }

    /// The SDK has no gentle ramp: this switches the cooler off.
    public func warmUp() throws {
        guard zcaps.hasCooler else { return }
        try setCtl(ASI_COOLER_ON, 0, "cooler")
        setpoint = nil
    }

    // MARK: - Gain and offset

    public func gainState() throws -> GainState? {
        guard let g = ctl(ASI_GAIN) else { throw CameraError("gain: camera not answering") }
        let o = ctl(ASI_OFFSET) ?? 0
        var s = GainState(mode: .custom, gain: g, gainMin: zcaps.gainMin, gainMax: zcaps.gainMax,
                          offset: o, offsetMin: zcaps.offsetMin, offsetMax: zcaps.offsetMax)
        s.presets = presetValues
        s.labels = [.low: "Highest DR", .high: "Lowest read noise"]
        if let m = presetValues.first(where: { $0.value.gain == g && $0.value.offset == o })?.key { s.mode = m }
        return s
    }

    public func setPreset(_ mode: GainMode) throws {
        guard let p = presetValues[mode] else { throw CameraError("no such preset") }
        try setGain(p.gain, offset: p.offset)
    }

    public func setGain(_ gain: Int, offset: Int) throws {
        try setCtl(ASI_GAIN, min(max(gain, zcaps.gainMin), zcaps.gainMax), "gain")
        try setCtl(ASI_OFFSET, min(max(offset, zcaps.offsetMin), zcaps.offsetMax), "offset")
    }

    public func readoutSpeed() throws -> ReadoutSpeed? { nil }
    public func setReadoutSpeed(_ speed: ReadoutSpeed) throws { throw CameraError("no readout speed") }

    // MARK: - Capabilities and advanced settings

    public func capabilities() -> Capabilities {
        var c = Capabilities()
        c.driver = .zwo
        c.color = zcaps.color
        c.hasCooling = zcaps.hasCooler; c.hasPresets = true; c.hasReadoutSpeed = false; c.hasAdvanced = false
        c.zwo = zcaps
        return c
    }

    public func advanced() -> AdvancedState {
        var s = AdvancedState()
        var z = ZWOState()
        z.bandwidth = ctl(ASI_BANDWIDTHOVERLOAD) ?? 100
        z.highSpeed = (ctl(ASI_HIGH_SPEED_MODE) ?? 0) != 0
        z.hardwareBin = (ctl(ASI_HARDWARE_BIN) ?? 0) != 0
        z.flip = ctl(ASI_FLIP) ?? 0
        z.antiDew = (ctl(ASI_ANTI_DEW_HEATER) ?? 0) != 0
        s.zwo = z
        return s
    }

    public func set(_ setting: AdvancedSetting) throws {
        guard open else { throw CameraError("camera not connected") }
        switch setting {
        case .zwoBandwidth(let v):
            try setCtl(ASI_BANDWIDTHOVERLOAD, min(max(v, zcaps.bandwidthMin ?? 40), zcaps.bandwidthMax ?? 100), "USB bandwidth")
        case .zwoHighSpeed(let on): try setCtl(ASI_HIGH_SPEED_MODE, on ? 1 : 0, "high-speed mode")
        case .zwoHardwareBin(let on): try setCtl(ASI_HARDWARE_BIN, on ? 1 : 0, "hardware binning")
        case .zwoFlip(let v): try setCtl(ASI_FLIP, min(max(v, 0), 3), "flip")
        case .zwoAntiDew(let on): try setCtl(ASI_ANTI_DEW_HEATER, on ? 1 : 0, "anti-dew heater")
        default: throw CameraError("not available on this camera")
        }
    }

    // MARK: - Region of interest

    /// Sets the format and start position for a bin and subframe given in unbinned sensor pixels, and returns the
    /// region the camera was given (unbinned origin, binned size).
    private func setROI(bin: Int, subframe: Subframe?) throws -> (x: Int, y: Int, w: Int, h: Int, bin: Int) {
        let b = zcaps.bins.contains(bin) ? bin : 1
        let full = Subframe(x: 0, y: 0, width: properties.width, height: properties.height)
        let s = alignedSubframe(subframe ?? full, bin: b, sensorWidth: properties.width, sensorHeight: properties.height, caps: zcaps.regionRules)
        // A full frame is the largest size the camera takes at this bin, rounded down to its multiples.
        let wb = subframe == nil ? properties.width / b / zcaps.widthIncrement * zcaps.widthIncrement : s.width / b
        let hb = subframe == nil ? properties.height / b / zcaps.heightIncrement * zcaps.heightIncrement : s.height / b
        try zcheck(ASISetROIFormat(id, Int32(wb), Int32(hb), Int32(b), ASI_IMG_RAW16.rawValue), "image format")
        let x = subframe == nil ? 0 : s.x / b, y = subframe == nil ? 0 : s.y / b
        try zcheck(ASISetStartPos(id, Int32(x), Int32(y)), "start position")
        return (x * b, y * b, wb, hb, b)
    }

    // MARK: - Single exposures

    public func begin(exposure: Double, kind: FrameKind, bin: Int, subframe: Subframe?) throws {
        guard open else { throw CameraError("camera not connected") }
        stopLive()
        // A running exposure (an earlier abort not yet seen by the camera) must end first.
        var waited = 0
        var st = ASI_EXP_IDLE
        while ASIGetExpStatus(id, &st) == 0, st == ASI_EXP_WORKING, waited < 100 { Thread.sleep(forTimeInterval: 0.05); waited += 1 }
        expROI = try setROI(bin: bin, subframe: subframe)
        let us = min(max(Int((exposure * 1e6).rounded()), Int(zcaps.exposureMin * 1e6)), Int(zcaps.exposureMax * 1e6))
        try setCtl(ASI_EXPOSURE, us, "exposure")
        expLength = Double(ctl(ASI_EXPOSURE) ?? us) * 1e-6
        expKind = kind; expStart = Date()
        // Without a mechanical shutter the SDK ignores the dark flag; the lens must be capped.
        try zcheck(ASIStartExposure(id, kind.closed ? 1 : 0), "start exposure")
    }

    public func poll() -> ExposureProgress {
        guard open else { return ExposureProgress(phase: .error) }
        var st = ASI_EXP_IDLE
        guard ASIGetExpStatus(id, &st) == 0 else { return ExposureProgress(phase: .error) }
        let left = max(0, expLength - Date().timeIntervalSince(expStart))
        switch st {
        case ASI_EXP_WORKING: return ExposureProgress(phase: left > 0 ? .exposing : .downloading, remaining: left)
        case ASI_EXP_SUCCESS: return ExposureProgress(ready: true, phase: .downloading, download: 100)
        case ASI_EXP_FAILED: return ExposureProgress(phase: .error)
        default: return ExposureProgress(phase: .idle)
        }
    }

    public func abort() { if open { _ = ASIStopExposure(id) } }

    public func finish() throws -> Frame {
        guard open else { throw CameraError("camera not connected") }
        let r = expROI
        var pixels = [UInt16](repeating: 0, count: r.w * r.h)
        let code = pixels.withUnsafeMutableBytes { ASIGetDataAfterExp(id, $0.baseAddress!.assumingMemoryBound(to: UInt8.self), $0.count) }
        try zcheck(code, "image data")
        return makeFrame(pixels, roi: r, start: expStart, exposure: expLength, kind: expKind)
    }

    private func makeFrame(_ pixels: [UInt16], roi r: (x: Int, y: Int, w: Int, h: Int, bin: Int), start: Date, exposure: Double, kind: FrameKind) -> Frame {
        var f = Frame(pixels: pixels, width: r.w, height: r.h, x: r.x, y: r.y, binX: r.bin, binY: r.bin)
        f.exposure = exposure
        f.start = start
        f.kind = kind
        f.camera = properties
        f.bitDepth = 16
        f.pixelFormat = "RAW16"
        f.temperature = gettingTemperature()
        f.setpoint = (ctl(ASI_COOLER_ON) ?? 0) != 0 ? setpoint : nil
        f.gain = try? gainState()
        if r.bin == 1 {
            // The SDK recomputes this with the gain; read after the exposure it is the value for this frame.
            var p = ASI_CAMERA_INFO()
            if ASIGetCameraPropertyByID(id, &p) == 0, p.ElecPerADU > 0 { f.egain = Double(p.ElecPerADU) }
        }
        return f
    }

    // MARK: - Live stream (video mode)

    public var supportsLive: Bool { true }

    public func startLive(exposure: Double, bin: Int, subframe: Subframe?) throws {
        guard open else { throw CameraError("camera not connected") }
        stopLive()
        _ = ASIStopExposure(id)
        liveROI = try setROI(bin: bin, subframe: subframe)
        _ = try setLiveExposure(exposure)
        liveBuffer = [UInt8](repeating: 0, count: liveROI.w * liveROI.h * 2)
        liveMarks = []
        try zcheck(ASIStartVideoCapture(id), "start video")
        live = true
    }

    public func setLiveExposure(_ seconds: Double) throws -> Double {
        let us = min(max(Int((seconds * 1e6).rounded()), Int(zcaps.exposureMin * 1e6)), Int(zcaps.exposureMax * 1e6))
        try setCtl(ASI_EXPOSURE, us, "exposure")
        liveExposure = Double(ctl(ASI_EXPOSURE) ?? us) * 1e-6
        return liveExposure
    }

    public func nextFrame(timeout: Double) throws -> Frame? {
        guard live else { throw CameraError("the live stream is not running") }
        let size = liveBuffer.count
        let code = liveBuffer.withUnsafeMutableBufferPointer { ASIGetVideoData(id, $0.baseAddress!, size, Int32(max(1, timeout * 1000))) }
        if code == ASI_ERROR_TIMEOUT.rawValue { return nil }
        if code == ASI_ERROR_CAMERA_REMOVED.rawValue || code == ASI_ERROR_CAMERA_CLOSED.rawValue { throw CameraError("the camera stopped answering") }
        guard code == 0 else { return nil }       // a dropped or partial frame
        let now = Date()
        liveMarks.append(now); if liveMarks.count > 30 { liveMarks.removeFirst() }
        var pixels = [UInt16](repeating: 0, count: size / 2)
        pixels.withUnsafeMutableBytes { _ = memcpy($0.baseAddress!, liveBuffer, size) }
        return makeFrame(pixels, roi: liveROI, start: now.addingTimeInterval(-liveExposure), exposure: liveExposure, kind: .light)
    }

    public func stopLive() {
        guard live else { return }
        live = false
        _ = ASIStopVideoCapture(id)
    }

    public func frameRate() -> Double? {
        guard liveMarks.count >= 3, let a = liveMarks.first, let b = liveMarks.last, b > a else { return nil }
        return Double(liveMarks.count - 1) / b.timeIntervalSince(a)
    }

    public func isAlive() -> Bool { open && ctl(ASI_TEMPERATURE) != nil }
    public func deviceTemperature() -> Double? { nil }
}
