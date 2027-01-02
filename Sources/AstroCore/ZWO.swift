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
// Frames are RAW16 (little-endian words) or RAW8, as chosen; RAW8 counts stay 0 to 255 and the frame says so. The SDK scales cameras with a 12-bit or 14-bit converter up to 16 bits.

/// One writable control from the SDK's table (ASIGetControlCaps) that the app does not handle by name. The options
/// panel lists each with its range.
public struct ZWOControl: Identifiable, Sendable {
    public let type: Int
    public let name: String, detail: String
    public let min: Int, max: Int, def: Int
    public var id: Int { type }
    /// A 0/1 control: shown as a switch.
    public var isSwitch: Bool { min == 0 && max == 1 }
    /// A momentary action rather than a setting: the USB hub reset.
    public var isAction: Bool { type == Int(ASI_USBHUB_RESET.c) }
    /// A label for the controls the SDK names in a way that reads badly; else the SDK's own name.
    public var label: String {
        switch Int32(type) {
        case ASI_FAN_ON.c: "Fan"
        case ASI_FAN_ADJUST.c: "Fan speed"
        case ASI_PWRLED_BRIGNT.c: "Power LED brightness"
        case ASI_USBHUB_RESET.c: "USB hub"
        default: name
        }
    }
}

public struct ZWOCaps: Sendable {
    public var exposureMin = 32e-6, exposureMax = 2000.0       // seconds
    public var bins: [Int] = [1]
    public var maxBin: Int { bins.max() ?? 1 }
    public var gainMin = 0, gainMax = 0, offsetMin = 0, offsetMax = 0
    public var bandwidthMin: Int?, bandwidthMax: Int?
    public var hasHighSpeed = false, hasHardwareBin = false, hasFlip = false, hasAntiDew = false
    public var hasCooler = false, targetMin = -40, targetMax = 30
    public var mechanicalShutter = false, color = false
    /// Writable controls the app has no named setting for, in the SDK's order.
    public var controls: [ZWOControl] = []
    /// The pixel depths the camera sends: 16 always, 8 when the SDK lists RAW8.
    public var bitDepths = [16]
    public var trigger: TriggerCaps?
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
    /// Values of the controls in `ZWOCaps.controls`, by control type; read when the options panel asks.
    public var controls: [Int: Int] = [:]
    public init() {}
}

let zwoErrorNames = ["OK", "invalid index", "invalid ID", "invalid control type", "camera closed", "camera removed",
                     "invalid path", "invalid file format", "invalid size", "invalid image type", "start position out of bounds",
                     "timeout", "stop capture first", "buffer too small", "video mode active", "exposure in progress",
                     "general error (value out of range?)", "invalid mode"]

func zname(_ code: Int32) -> String {
    let i = Int(code)
    return zwoErrorNames.indices.contains(i) ? zwoErrorNames[i] : "error \(i)"
}

func zcheck(_ code: Int32, _ what: String) throws {
    if code != 0 { throw CameraError("\(what): \(zname(code))") }
}

public enum ZWOSDK {
    // The lock guards only the tables below and the SDK's list walk; it is never held across an open, a serial read,
    // a close or a sleep. A camera being opened or probed is marked in `claimed`, so no two threads touch it at once.
    private static let lock = NSLock()
    private static var serials: [String: String] = [:]      // "CameraID|name" -> serial
    private static var cachedCount = -1
    private static var opened: [Int: (name: String, serial: String)] = [:]   // cameras this process holds, by SDK ID
    private static var claimed: Set<Int> = []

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

    /// The serial number needs an open camera.
    static func serial(ofOpen id: Int) -> String? {
        var sn = ASI_SN()
        guard ASIGetSerialNumber(Int32(id), &sn) == 0 else { return nil }
        let s = withUnsafeBytes(of: sn.id) { $0.map { String(format: "%02X", $0) }.joined() }
        return s.allSatisfy({ $0 == "0" }) ? nil : s
    }

    private static func key(_ id: Int, _ name: String) -> String { "\(id)|\(name)" }

    /// Drops cached serials whose camera is gone or renamed (a swap of one camera for another keeps no stale entry).
    /// Call with the lock held.
    private static func prune(_ present: Set<String>, count n: Int) {
        if n != cachedCount { serials.removeAll(); cachedCount = n }
        else { for k in serials.keys where !present.contains(k) { serials[k] = nil } }
    }

    /// The cameras the SDK lists, with their serials. A scan opens each camera whose serial is not yet known, once and
    /// briefly, outside the lock. A camera that cannot be opened for its serial (busy, or being opened by a tab) is left
    /// out of this scan and tried again in the next one, so a camera with a serial never appears under a temporary ID.
    public static func devices() -> [DeviceInfo] {
        struct Entry { var index: Int, id: Int, name: String, serial: String? }
        var entries: [Entry] = []
        lock.lock()
        let n = Int(ASIGetNumOfConnectedCameras())
        var present = Set<String>()
        var infos: [(Int, ASI_CAMERA_INFO)] = []
        for i in 0..<max(n, 0) {
            var info = ASI_CAMERA_INFO()
            if ASIGetCameraProperty(&info, Int32(i)) == 0 { infos.append((i, info)); present.insert(key(Int(info.CameraID), name(info))) }
        }
        prune(present, count: n)
        for (i, info) in infos {
            let id = Int(info.CameraID), nm = name(info)
            var sn: String?
            if let o = opened[id], o.name == nm { sn = o.serial }      // "" for a model with no serial
            else { sn = serials[key(id, nm)] }
            entries.append(Entry(index: i, id: id, name: nm, serial: sn))
        }
        lock.unlock()
        for k in entries.indices where entries[k].serial == nil {
            let id = entries[k].id
            lock.lock()
            let busy = claimed.contains(id) || opened[id] != nil
            if !busy { claimed.insert(id) }
            lock.unlock()
            if busy { continue }
            var sn: String?
            // A camera that opens but has no serial (models without one in flash) is listed with an empty serial;
            // only a camera that cannot be opened now (busy) waits for the next scan.
            if ASIOpenCamera(Int32(id)) == 0 { sn = serial(ofOpen: id) ?? ""; ASICloseCamera(Int32(id)) }
            lock.lock()
            claimed.remove(id)
            if let s = sn { serials[key(id, entries[k].name)] = s }
            lock.unlock()
            entries[k].serial = sn
        }
        return entries.compactMap { e in
            e.serial.map { DeviceInfo(index: e.index, name: e.name, serial: $0, driver: .zwo) }
        }
    }

    static func open(_ d: DeviceInfo) throws -> (id: Int, info: ASI_CAMERA_INFO, serial: String) {
        // A camera that a scan is probing right now is skipped and tried again in a moment.
        for attempt in 0..<40 {
            var skipped = false
            if let r = try openOnce(d, skipped: &skipped) { return r }
            if !skipped || attempt == 39 { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw CameraError("could not open \(d.name): is another program using it?")
    }

    /// One pass over the SDK's list. Returns nil when no camera could be taken; `skipped` says a candidate was in use
    /// by a scan, so a retry may succeed.
    private static func openOnce(_ d: DeviceInfo, skipped: inout Bool) throws -> (id: Int, info: ASI_CAMERA_INFO, serial: String)? {
        lock.lock()
        let n = Int(ASIGetNumOfConnectedCameras())
        var cands: [(Int, ASI_CAMERA_INFO)] = []
        for i in 0..<max(n, 0) {
            var info = ASI_CAMERA_INFO()
            if ASIGetCameraProperty(&info, Int32(i)) == 0 { cands.append((i, info)) }
        }
        lock.unlock()
        guard n > 0 else { throw CameraError("no ZWO camera connected") }
        // The camera may have moved in the list since the scan: try its old slot first, then the others, and
        // keep the one whose serial number matches.
        if let k = cands.firstIndex(where: { $0.0 == d.index }) { cands.insert(cands.remove(at: k), at: 0) }
        var busy = false, unread = false
        for (i, info) in cands {
            let id = Int(info.CameraID), nm = name(info)
            lock.lock()
            let taken = opened[id] != nil
            let probing = claimed.contains(id)
            if !taken && !probing { claimed.insert(id) }
            lock.unlock()
            if taken { continue }
            if probing { skipped = true; continue }
            func release() { lock.lock(); claimed.remove(id); lock.unlock() }
            guard ASIOpenCamera(info.CameraID) == 0 else { busy = true; release(); continue }
            let sn = serial(ofOpen: id) ?? ""
            // A serial number that cannot be read is accepted only when no other ZWO camera could be the one meant.
            if !d.serial.isEmpty, sn != d.serial, !(sn.isEmpty && cands.count == 1) {
                if sn.isEmpty { unread = true }
                ASICloseCamera(info.CameraID); release(); continue
            }
            guard ASIInitCamera(info.CameraID) == 0 else { ASICloseCamera(info.CameraID); release(); throw CameraError("could not initialize \(nm)") }
            lock.lock()
            opened[id] = (nm, sn)
            if !sn.isEmpty { serials[key(id, nm)] = sn }
            claimed.remove(id)
            lock.unlock()
            _ = i
            return (id, info, sn)
        }
        if skipped { return nil }
        if unread { throw CameraError("could not read the serial number of a ZWO camera, so it is not certain which one is \(d.name). Unplug it and plug it in again") }
        throw CameraError(busy ? "could not open \(d.name): is another program using it?" : "\(d.name) is no longer connected")
    }

    static func close(_ id: Int) {
        lock.lock(); claimed.insert(id); lock.unlock()
        ASICloseCamera(Int32(id))
        lock.lock(); opened[id] = nil; claimed.remove(id); lock.unlock()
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
    /// Controls with their own setting in the app; every other writable control goes in the generic list.
    private static let named: Set<Int32> = [ASI_GAIN.c, ASI_EXPOSURE.c, ASI_OFFSET.c, ASI_BANDWIDTHOVERLOAD.c, ASI_TEMPERATURE.c,
                                            ASI_FLIP.c, ASI_HARDWARE_BIN.c, ASI_HIGH_SPEED_MODE.c, ASI_COOLER_POWER_PERC.c,
                                            ASI_TARGET_TEMP.c, ASI_COOLER_ON.c, ASI_ANTI_DEW_HEATER.c]
    private var id: Int32
    private var open = true
    public private(set) var properties = CameraProperties()
    private var zcaps = ZWOCaps()
    private var info = ASI_CAMERA_INFO()
    private var ranges: [Int32: (min: Int, max: Int, writable: Bool)] = [:]
    private var setpoint: Double?
    // Pixel depth (8 or 16 bits), the trigger and the camera's mode, which ASISetCameraMode holds.
    private var bits = 16
    private var trigger = TriggerSetup()
    private var cameraMode = ASI_MODE_NORMAL.rawValue
    private var triggerFired = false
    private var exposureTrigger: String?
    private var presetValues: [GainMode: (gain: Int, offset: Int)] = [:]
    private let openedAt = Date()
    // The exposure under way.
    private var expStart = Date(), expLength = 0.0, expKind = FrameKind.light
    private var expROI = (x: 0, y: 0, w: 0, h: 0, bin: 1)
    // The live stream.
    private var live = false, liveROI = (x: 0, y: 0, w: 0, h: 0, bin: 1), liveExposure = 0.0
    private var liveMarks: [Date] = []
    // Live frames dropped by the SDK since the stream started, and consecutive failed reads (see nextFrame).
    public private(set) var droppedFrames = 0
    private var droppedBase = 0, readErrors = 0
    // Live exposure change: frames that arrive before `liveSettleAt` may have started under the old exposure.
    private var liveSettleAt = Date.distantPast
    // Telemetry cache: the SDK answers each control with a USB transfer, so frames reuse a reading up to a second old.
    private struct Telemetry { var at = Date.distantPast, temperature: Double?, coolerOn = false, gain: GainState?, egain: Double?, advanced: ZWOState? }
    private var telemetry = Telemetry()
    // Warm-up ramp, advanced by calls to cooling() and warmUp().
    private var warmTarget: Double?, warmStepAt = Date()
    /// The integer setpoint the camera was last given, after clamping to its range; nil when the cooler is off.
    public private(set) var appliedSetpoint: Double?
    // Cancellation: set from any thread, cleared by the next begin or startLive.
    private let cancelLock = NSLock()
    private var canceled = false
    private var isCanceled: Bool { cancelLock.lock(); defer { cancelLock.unlock() }; return canceled }
    private func setCanceled(_ v: Bool) { cancelLock.lock(); canceled = v; cancelLock.unlock() }

    /// Thread-safe. Makes blocking waits in begin, poll, finish and nextFrame return promptly (throwing "canceled" or
    /// returning nil or idle). The next begin or startLive clears it.
    public func cancel() { setCanceled(true) }

    public init(device: DeviceInfo) throws {
        let o = try ZWOSDK.open(device)
        id = Int32(o.id); info = o.info
        properties = CameraProperties(model: ZWOSDK.name(info), manufacturer: "ZWO", serial: o.serial,
                                      width: Int(info.MaxWidth), height: Int(info.MaxHeight),
                                      pixelX: info.PixelSize, pixelY: info.PixelSize,
                                      sdkVersion: 0, driver: .zwo, driverVersion: ZWOSDK.version,
                                      adcBits: Int(info.BitDepth),
                                      linkSpeed: info.IsUSB3Camera.rawValue == 1 ? (info.IsUSB3Host.rawValue == 1 ? "SuperSpeed" : "High-Speed (USB 3 camera on a USB 2 port)") : "High-Speed")
        properties.hasShutter = info.MechanicalShutter.rawValue == 1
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

    private func ctlRaw(_ type: Int32) -> Int? {
        var v = 0, a: Int32 = 0
        return ASIGetControlValue(id, type, &v, &a) == 0 ? Int(v) : nil
    }

    private func setCtl(_ type: ASI_CONTROL_TYPE, _ v: Int, _ what: String) throws {
        try zcheck(ASISetControlValue(id, type.c, v, 0), what)
    }

    /// Reads the control table, switches every automatic control off and sets the full frame in RAW16.
    private func configure() throws {
        var n: Int32 = 0
        var generic: [ZWOControl] = []
        try zcheck(ASIGetNumOfControls(id, &n), "controls")
        for k in 0..<n {
            var cc = ASI_CONTROL_CAPS()
            guard ASIGetControlCaps(id, k, &cc) == 0 else { continue }
            ranges[cc.ControlType.c] = (Int(cc.MinValue), Int(cc.MaxValue), cc.IsWritable.rawValue == 1)
            if cc.IsWritable.rawValue == 1, !Self.named.contains(cc.ControlType.c) {
                generic.append(ZWOControl(type: Int(cc.ControlType.c), name: cString(cc.Name), detail: cString(cc.Description),
                                          min: Int(cc.MinValue), max: Int(cc.MaxValue), def: Int(cc.DefaultValue)))
            }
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
        z.controls = generic
        let formats = Mirror(reflecting: info.SupportedVideoFormat).children.compactMap { $0.value as? ASI_IMG_TYPE }
            .prefix(while: { $0.rawValue != ASI_IMG_END.rawValue }).map(\.rawValue)
        if formats.contains(ASI_IMG_RAW8.rawValue), formats.contains(ASI_IMG_RAW16.rawValue) { z.bitDepths = [16, 8] }
        z.trigger = triggerCaps()
        zcaps = z
        // Automatic exposure and gain stay off: the values asked for are the values used.
        for t in [ASI_GAIN, ASI_EXPOSURE, ASI_BANDWIDTHOVERLOAD] where has(t) {
            if let v = ctl(t) { _ = ASISetControlValue(id, t.c, v, 0) }
        }
        var hdr = 0, unity = 0, rnGain = 0, rn = 0
        var a: Int32 = 0, b: Int32 = 0, c: Int32 = 0, d: Int32 = 0
        if ASIGetGainOffset(id, &a, &b, &c, &d) == 0 { hdr = Int(a); unity = Int(b); rnGain = Int(c); rn = Int(d) }
        presetValues = [.low: (z.gainMin, hdr), .high: (rnGain, rn)]
        if let u = unityGain(offset: unity, range: z.gainMin...z.gainMax) { presetValues[.medium] = u }
        liveROI = (0, 0, properties.width, properties.height, 1)
        try zcheck(ASISetROIFormat(id, Int32(properties.width), Int32(properties.height), 1, ASI_IMG_RAW16.rawValue), "image format")
        _ = ASISetStartPos(id, 0, 0)
    }

    // MARK: - Pixel depth and triggers

    public func setBitDepth(_ b: Int) throws {
        guard zcaps.bitDepths.contains(b) else { throw CameraError(b == 8 ? "this camera has no RAW8 mode" : "\(b)-bit frames are not available") }
        bits = b      // the next exposure or stream sets the format with its region
    }

    private var imageType: Int32 { bits == 8 ? ASI_IMG_RAW8.rawValue : ASI_IMG_RAW16.rawValue }

    /// The modes the camera lists (ASIGetCameraSupportMode), as trigger capabilities. Nil for a camera without a trigger port.
    private func triggerCaps() -> TriggerCaps? {
        guard info.IsTriggerCam.rawValue == 1 else { return nil }
        var m = ASI_SUPPORTED_MODE()
        guard ASIGetCameraSupportMode(id, &m) == 0 else { return nil }
        var t = TriggerCaps()
        t.output = true
        let modes = Mirror(reflecting: m.SupportedCameraMode).children.compactMap { $0.value as? ASI_CAMERA_MODE }
            .prefix(while: { $0.rawValue != ASI_MODE_END.rawValue }).map(\.rawValue)
        for r in modes {
            switch r {
            case ASI_MODE_TRIG_SOFT_EDGE.rawValue: t.manual = true
            case ASI_MODE_TRIG_RISE_EDGE.rawValue: t.external = true; t.modes.append((.edge, .high))
            case ASI_MODE_TRIG_FALL_EDGE.rawValue: t.external = true; t.modes.append((.edge, .low))
            case ASI_MODE_TRIG_HIGH_LEVEL.rawValue: t.external = true; t.modes.append((.level, .high))
            case ASI_MODE_TRIG_LOW_LEVEL.rawValue: t.external = true; t.modes.append((.level, .low))
            default: break
            }
        }
        return t
    }

    private func mode(for t: TriggerSetup) -> ASI_CAMERA_MODE {
        switch t.source {
        case .software: return ASI_MODE_NORMAL
        case .manual: return ASI_MODE_TRIG_SOFT_EDGE
        case .external:
            switch (t.type, t.polarity) {
            case (.edge, .high): return ASI_MODE_TRIG_RISE_EDGE
            case (.edge, .low): return ASI_MODE_TRIG_FALL_EDGE
            case (.level, .high): return ASI_MODE_TRIG_HIGH_LEVEL
            case (.level, .low): return ASI_MODE_TRIG_LOW_LEVEL
            }
        }
    }

    /// Puts the camera in the mode for `t`; the SDK needs capture stopped, so call it before a start.
    private func applyMode(_ t: TriggerSetup) throws {
        guard zcaps.trigger != nil else { return }
        let m = mode(for: t)
        if m.rawValue == cameraMode { return }
        try zcheck(ASISetCameraMode(id, m), "trigger mode")
        cameraMode = m.rawValue
    }

    public func setTrigger(_ t: TriggerSetup) throws {
        guard let c = zcaps.trigger else {
            if t.source == .software { return }
            throw CameraError("this camera has no trigger input")
        }
        guard c.sources.contains(t.source) else { throw CameraError("this camera does not take a \(t.source.label.lowercased()) trigger") }
        if t.source == .external, !c.modes.contains(where: { $0.type == t.type && $0.polarity == t.polarity }) {
            throw CameraError("this camera does not take a \(t.polarity.label(t.type).lowercased()) \(t.type.rawValue) trigger")
        }
        trigger = t
    }

    public func sendSoftTrigger() throws {
        guard open else { throw CameraError("camera not connected") }
        guard trigger.source == .manual else { throw CameraError("the camera is not waiting for a button trigger") }
        try zcheck(ASISendSoftTrigger(id, 1), "software trigger")
        triggerFired = true
        expStart = Date()
    }

    public func setTriggerOutput(_ o: TriggerOutput) throws {
        guard open else { throw CameraError("camera not connected") }
        guard zcaps.trigger?.output == true else { throw CameraError("this camera has no trigger output") }
        let pin = o.pin == .a ? ASI_TRIG_OUTPUT_PINA : ASI_TRIG_OUTPUT_PINB
        let lim = 2_000_000_000
        try zcheck(ASISetTriggerOutputIOConf(id, pin, o.activeHigh ? 1 : 0, min(max(o.delay, 0), lim), min(max(o.duration, 0), lim)), "trigger output")
    }

    /// The gain at which the SDK's electrons per ADU reach 1, and the SDK's offset for it, or nil when there is none
    /// in the camera's gain range. Electrons per ADU fall by a factor 10 for each 200 gain steps (0.1 dB each), so the
    /// reading at the current gain gives a candidate. The camera is set to the candidate and asked again, and the
    /// candidate stands only if the SDK then reports 1 within 10 percent. The gain is put back afterward.
    private func unityGain(offset: Int, range: ClosedRange<Int>) -> (gain: Int, offset: Int)? {
        guard range.upperBound > range.lowerBound, let g0 = ctl(ASI_GAIN) else { return nil }
        func eadu() -> Double? {
            var p = ASI_CAMERA_INFO()
            return ASIGetCameraPropertyByID(id, &p) == 0 && p.ElecPerADU > 0 ? Double(p.ElecPerADU) : nil
        }
        guard let e0 = eadu() else { return nil }
        let u = g0 + Int((200 * log10(e0)).rounded())
        guard range.contains(u) else { return nil }
        _ = ASISetControlValue(id, ASI_GAIN.c, u, 0)
        let e = eadu()
        _ = ASISetControlValue(id, ASI_GAIN.c, g0, 0)
        guard let e, abs(e - 1) < 0.1 else { return nil }
        return (u, offset)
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
        guard ctl(ASI_TEMPERATURE) != nil else { throw CameraError("temperature: camera not answering") }
        advanceWarmUp()
        var c = CoolingInfo()
        c.temperature = gettingTemperature()
        c.canSetpoint = zcaps.hasCooler
        if zcaps.hasCooler {
            c.on = (ctl(ASI_COOLER_ON) ?? 0) != 0
            c.power = ctl(ASI_COOLER_POWER_PERC).map { Double($0) / 100 }
            c.warming = warmTarget != nil
        }
        if c.on, setpoint == nil, let s = ctl(ASI_TARGET_TEMP) { setpoint = Double(s) }
        appliedSetpoint = c.on ? setpoint : nil
        return c
    }

    /// Sets the target, clamped to the camera's range and rounded to a whole degree; `appliedSetpoint` holds the result.
    public func setCooling(_ celsius: Double) throws {
        guard zcaps.hasCooler else { throw CameraError("this camera has no cooler") }
        warmTarget = nil
        let t = min(max(Int(celsius.rounded()), zcaps.targetMin), zcaps.targetMax)
        try setCtl(ASI_TARGET_TEMP, t, "target temperature")
        try setCtl(ASI_COOLER_ON, 1, "cooler")
        setpoint = Double(t); appliedSetpoint = setpoint
        telemetry.at = .distantPast
    }

    /// Warms the sensor gradually: the target rises 5 C per minute, advanced by each call to cooling() (the app polls
    /// every 2 s) or to warmUp(), and the cooler goes off once the target passes +5 C or the cooler is idle with the sensor
    /// at or within 2 C below the target (the sensor has then reached ambient). Use forceCoolerOff() to stop at once.
    public func warmUp() throws {
        guard zcaps.hasCooler else { return }
        if warmTarget == nil {
            guard (ctl(ASI_COOLER_ON) ?? 0) != 0 else { return }
            let start = ctl(ASI_TARGET_TEMP).map(Double.init) ?? setpoint ?? Double(zcaps.targetMin)
            warmTarget = start; warmStepAt = Date()
        }
        advanceWarmUp()
    }

    /// Switches the cooler off at once: an abrupt thermal step, for emergencies and for closing.
    public func forceCoolerOff() throws {
        guard zcaps.hasCooler else { return }
        warmTarget = nil
        try setCtl(ASI_COOLER_ON, 0, "cooler")
        setpoint = nil; appliedSetpoint = nil
        telemetry.at = .distantPast
    }

    private func advanceWarmUp() {
        guard var t = warmTarget else { return }
        let now = Date()
        t += now.timeIntervalSince(warmStepAt) * 5.0 / 60.0
        warmStepAt = now
        let sensor = gettingTemperature()
        let idle = (ctl(ASI_COOLER_POWER_PERC) ?? 100) <= 0
        if t > 5 || (idle && sensor.map({ $0 >= t - 2 }) == true) {
            _ = ASISetControlValue(id, ASI_COOLER_ON.c, 0, 0)
            warmTarget = nil; setpoint = nil; appliedSetpoint = nil
            telemetry.at = .distantPast
            return
        }
        warmTarget = t
        let k = min(max(Int(t.rounded()), zcaps.targetMin), zcaps.targetMax)
        if Double(k) != setpoint { if ASISetControlValue(id, ASI_TARGET_TEMP.c, k, 0) == 0 { setpoint = Double(k); appliedSetpoint = setpoint } }
    }

    // MARK: - Gain and offset

    public func gainState() throws -> GainState? {
        guard let g = ctl(ASI_GAIN) else { throw CameraError("gain: camera not answering") }
        let o = ctl(ASI_OFFSET) ?? 0
        var s = GainState(mode: .custom, gain: g, gainMin: zcaps.gainMin, gainMax: zcaps.gainMax,
                          offset: o, offsetMin: zcaps.offsetMin, offsetMax: zcaps.offsetMax)
        s.presets = presetValues
        s.labels = [.low: "Highest DR", .high: "Lowest read noise"]
        if presetValues[.medium] != nil { s.labels[.medium] = "Unity gain" }
        if let m = presetValues.first(where: { $0.value.gain == g && $0.value.offset == o })?.key { s.mode = m }
        return s
    }

    public func setPreset(_ mode: GainMode) throws {
        guard let p = presetValues[mode] else { throw CameraError("no such preset") }
        try setGain(p.gain, offset: p.offset)
    }

    public func setGain(_ gain: Int, offset: Int) throws {
        telemetry.at = .distantPast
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
        c.trigger = zcaps.trigger
        c.bitDepths = zcaps.bitDepths
        return c
    }

    private func advancedState(controls: Bool = false) -> ZWOState {
        var z = ZWOState()
        if controls { for c in zcaps.controls { if let v = ctlRaw(Int32(c.type)) { z.controls[c.type] = v } } }
        z.bandwidth = ctl(ASI_BANDWIDTHOVERLOAD) ?? 100
        z.highSpeed = (ctl(ASI_HIGH_SPEED_MODE) ?? 0) != 0
        z.hardwareBin = (ctl(ASI_HARDWARE_BIN) ?? 0) != 0
        z.flip = ctl(ASI_FLIP) ?? 0
        z.antiDew = (ctl(ASI_ANTI_DEW_HEATER) ?? 0) != 0
        return z
    }

    public func advanced() -> AdvancedState {
        var s = AdvancedState()
        s.zwo = advancedState(controls: true)
        return s
    }

    public func set(_ setting: AdvancedSetting) throws {
        guard open else { throw CameraError("camera not connected") }
        telemetry.at = .distantPast        // the next frame reads the new settings
        switch setting {
        case .zwoBandwidth(let v):
            try setCtl(ASI_BANDWIDTHOVERLOAD, min(max(v, zcaps.bandwidthMin ?? 40), zcaps.bandwidthMax ?? 100), "USB bandwidth")
        case .zwoHighSpeed(let on): try setCtl(ASI_HIGH_SPEED_MODE, on ? 1 : 0, "high-speed mode")
        case .zwoHardwareBin(let on): try setCtl(ASI_HARDWARE_BIN, on ? 1 : 0, "hardware binning")
        case .zwoFlip(let v): try setCtl(ASI_FLIP, min(max(v, 0), 3), "flip")
        case .zwoAntiDew(let on): try setCtl(ASI_ANTI_DEW_HEATER, on ? 1 : 0, "anti-dew heater")
        case .zwoControl(let t, let v):
            guard let c = zcaps.controls.first(where: { $0.type == t }) else { throw CameraError("this camera has no such control") }
            try zcheck(ASISetControlValue(id, Int32(t), min(max(v, c.min), c.max), 0), c.label.lowercased())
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
        try zcheck(ASISetROIFormat(id, Int32(wb), Int32(hb), Int32(b), imageType), "image format")
        let x = subframe == nil ? 0 : s.x / b, y = subframe == nil ? 0 : s.y / b
        try zcheck(ASISetStartPos(id, Int32(x), Int32(y)), "start position")
        return (x * b, y * b, wb, hb, b)
    }

    // MARK: - Single exposures

    public func begin(exposure: Double, kind: FrameKind, bin: Int, subframe: Subframe?) throws {
        guard open else { throw CameraError("camera not connected") }
        setCanceled(false)
        stopLive()
        // A running exposure (an earlier abort not yet seen by the camera) must end first.
        var waited = 0
        var st = ASI_EXP_IDLE
        while ASIGetExpStatus(id, &st) == 0, st == ASI_EXP_WORKING, waited < 100 {
            if isCanceled { throw CameraError("canceled") }
            Thread.sleep(forTimeInterval: 0.05); waited += 1
        }
        if isCanceled { throw CameraError("canceled") }
        try applyMode(trigger)
        triggerFired = false
        exposureTrigger = trigger.source == .software ? nil : trigger.summary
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
        if isCanceled { return ExposureProgress(phase: .idle) }
        var st = ASI_EXP_IDLE
        guard ASIGetExpStatus(id, &st) == 0 else { return ExposureProgress(phase: .error) }
        let left = max(0, expLength - Date().timeIntervalSince(expStart))
        switch st {
        case ASI_EXP_WORKING:
            // Armed for a trigger, the SDK says only that the exposure is working. An external trigger is not
            // reported, so the wait lasts until the frame is ready; a button trigger is known when it is sent.
            if trigger.source == .external || (trigger.source == .manual && !triggerFired) {
                return ExposureProgress(phase: .waiting, awaitingTrigger: true)
            }
            return ExposureProgress(phase: left > 0 ? .exposing : .downloading, remaining: left)
        case ASI_EXP_SUCCESS: return ExposureProgress(ready: true, phase: .downloading, download: 100)
        case ASI_EXP_FAILED: return ExposureProgress(phase: .error)
        default: return ExposureProgress(phase: .idle)
        }
    }

    public func abort() { if open { _ = ASIStopExposure(id) } }

    public func finish() throws -> Frame {
        guard open else { throw CameraError("camera not connected") }
        if isCanceled { throw CameraError("canceled") }
        let r = expROI
        var pixels = [UInt16](repeating: 0, count: r.w * r.h)
        if bits == 8 {
            var raw = [UInt8](repeating: 0, count: r.w * r.h)
            let code = raw.withUnsafeMutableBytes { ASIGetDataAfterExp(id, $0.baseAddress!.assumingMemoryBound(to: UInt8.self), $0.count) }
            try zcheck(code, "image data")
            for i in raw.indices { pixels[i] = UInt16(raw[i]) }
        } else {
            let code = pixels.withUnsafeMutableBytes { ASIGetDataAfterExp(id, $0.baseAddress!.assumingMemoryBound(to: UInt8.self), $0.count) }
            try zcheck(code, "image data")
        }
        var f = makeFrame(pixels, roi: r, start: expStart, exposure: expLength, kind: expKind)
        f.trigger = exposureTrigger
        return f
    }

    /// Reads temperature, cooler state, gain, offset and electrons per count at most once a second; a change of gain,
    /// offset or cooler clears the stamp so the next frame reads them again.
    private func refreshTelemetry() {
        let now = Date()
        guard now.timeIntervalSince(telemetry.at) >= 1 else { return }
        var t = Telemetry(at: now)
        t.temperature = gettingTemperature()
        t.coolerOn = (ctl(ASI_COOLER_ON) ?? 0) != 0
        t.gain = try? gainState()
        t.advanced = advancedState()
        // The SDK recomputes this with the gain.
        var p = ASI_CAMERA_INFO()
        if ASIGetCameraPropertyByID(id, &p) == 0, p.ElecPerADU > 0 { t.egain = Double(p.ElecPerADU) }
        telemetry = t
    }

    private func makeFrame(_ pixels: [UInt16], roi r: (x: Int, y: Int, w: Int, h: Int, bin: Int), start: Date, exposure: Double, kind: FrameKind) -> Frame {
        var f = Frame(pixels: pixels, width: r.w, height: r.h, x: r.x, y: r.y, binX: r.bin, binY: r.bin)
        f.exposure = exposure
        f.start = start
        f.kind = kind
        f.camera = properties
        f.bitDepth = bits
        f.pixelFormat = bits == 8 ? "RAW8" : "RAW16"
        refreshTelemetry()
        f.temperature = telemetry.temperature
        f.setpoint = telemetry.coolerOn ? setpoint : nil
        f.gain = telemetry.gain
        f.zwo = telemetry.advanced
        if r.bin == 1, let e = telemetry.egain { f.egain = e }
        return f
    }

    // MARK: - Live stream (video mode)

    public var supportsLive: Bool { true }

    public func startLive(exposure: Double, bin: Int, subframe: Subframe?) throws {
        guard open else { throw CameraError("camera not connected") }
        setCanceled(false)
        stopLive()
        _ = ASIStopExposure(id)
        try applyMode(TriggerSetup())
        liveROI = try setROI(bin: bin, subframe: subframe)
        _ = try setLiveExposure(exposure)
        liveSettleAt = .distantPast
        liveMarks = []
        readErrors = 0
        var d: Int32 = 0
        droppedBase = ASIGetDroppedFrames(id, &d) == 0 ? Int(d) : 0
        droppedFrames = 0
        try zcheck(ASIStartVideoCapture(id), "start video")
        live = true
    }

    /// Changes the exposure of the running stream. The camera free-runs, so a frame already exposing keeps the old
    /// value: frames that arrive before (now + new exposure + one readout) are dropped by nextFrame, and every frame
    /// after that carries the new exposure. One readout is estimated from the shortest recent frame interval, and at
    /// most the time to move the frame at 60 MB/s.
    public func setLiveExposure(_ seconds: Double) throws -> Double {
        let us = min(max(Int((seconds * 1e6).rounded()), Int(zcaps.exposureMin * 1e6)), Int(zcaps.exposureMax * 1e6))
        let old = liveExposure
        try setCtl(ASI_EXPOSURE, us, "exposure")
        liveExposure = Double(ctl(ASI_EXPOSURE) ?? us) * 1e-6
        if live, liveExposure != old {
            var readout = Double(liveROI.w * liveROI.h * (bits == 8 ? 1 : 2)) / 60e6
            if liveMarks.count >= 2 {
                let gaps = zip(liveMarks.dropFirst(), liveMarks).map { $0.timeIntervalSince($1) }
                if let m = gaps.min(), m > 0 { readout = min(readout, m) }
            }
            // A frame begun under the old exposure can arrive up to that exposure plus a readout from now.
            liveSettleAt = Date().addingTimeInterval(max(old, liveExposure) + readout)
        }
        return liveExposure
    }

    /// The longest single ASIGetVideoData wait, in ms: the bound on how long cancel() can go unheard.
    private static let liveSliceMs = 50.0

    public func nextFrame(timeout: Double) throws -> Frame? {
        guard live else { throw CameraError("the live stream is not running") }
        if isCanceled { Thread.sleep(forTimeInterval: 0.02); return nil }
        let count = liveROI.w * liveROI.h, size = count * (bits == 8 ? 1 : 2)
        // The wait is cut into slices so that cancel() is heard within one slice (50 ms), and Stop, which queues
        // behind this read on the camera queue, waits at most that plus the frame's conversion. A slice that times out
        // costs nothing: the SDK keeps a frame that arrives between calls, and a short exposure returns as soon as the
        // frame is there. One allocation receives the frame; the SDK writes straight into it.
        var code = Int32(ASI_ERROR_TIMEOUT.rawValue)
        let deadline = Date().addingTimeInterval(max(timeout, 0.001))
        func read(_ raw: UnsafeMutablePointer<UInt8>) {
            while true {
                let ms = Int32(max(1, min(Self.liveSliceMs, deadline.timeIntervalSinceNow * 1000)))
                code = ASIGetVideoData(id, raw, size, ms)
                if code != Int32(ASI_ERROR_TIMEOUT.rawValue) || isCanceled || Date() >= deadline { break }
            }
        }
        var pixels: [UInt16]
        if bits == 8 {
            var bytes = [UInt8](repeating: 0, count: count)
            bytes.withUnsafeMutableBufferPointer { read($0.baseAddress!) }
            pixels = code == 0 ? bytes.map { UInt16($0) } : []
        } else {
            pixels = [UInt16](unsafeUninitializedCapacity: count) { buf, n in
                n = 0
                read(UnsafeMutableRawPointer(buf.baseAddress!).assumingMemoryBound(to: UInt8.self))
                if code == 0 { n = count }
            }
        }
        if code == Int32(ASI_ERROR_TIMEOUT.rawValue) { return nil }
        if code == Int32(ASI_ERROR_CAMERA_REMOVED.rawValue) || code == Int32(ASI_ERROR_CAMERA_CLOSED.rawValue) { throw CameraError("the camera stopped answering") }
        if code != 0 {
            // A dropped or partial frame. A run of failures is a fault, not a drop: report it instead of spinning.
            readErrors += 1
            var d: Int32 = 0
            if ASIGetDroppedFrames(id, &d) == 0 { droppedFrames = max(0, Int(d) - droppedBase) }
            if readErrors >= 20 { throw CameraError("live read failed: \(zname(code))") }
            Thread.sleep(forTimeInterval: 0.01)
            return nil
        }
        readErrors = 0
        let now = Date()
        liveMarks.append(now); if liveMarks.count > 30 { liveMarks.removeFirst() }
        // Frames that began under the old exposure after a change are not shown with the new label.
        if now < liveSettleAt { return nil }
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
