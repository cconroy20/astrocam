import Foundation
import CMoravian

// The Moravian Instruments backend: cameras through Moravian's gxccd library (INDI's indi-3rdparty copy, which is
// the library 0.11.3 for macOS; header version 2026). Written from gxccd.h without a camera attached, so every
// statement about what the hardware does is a question listed in HARDWARE_TESTS.md.
//
// Every call for one camera runs on that camera's own serial queue, as for the other backends. The library names a
// camera by an ID that enumeration reports and that stays with the camera, so the ID is the serial number here: a
// scan lists cameras from the IDs alone and never opens one. Enumeration, open and release are serialized by
// DriverLock.moravian.
//
// Units: exposure in seconds (the library's minimum is in microseconds and its maximum in milliseconds);
// temperatures in degrees C; cooler power 0 to 1; gain as the library's own register value, with
// gxccd_convert_gain giving dB and times-signal for display; subframes in unbinned sensor pixels with y down
// from the top, and a returned image whose first row is the bottom of the sensor (see finish()).
//
// Not wired: Ethernet adapters (gxccd_enumerate_eth, gxccd_initialize_eth), continuous exposures
// (gxccd_read_image_exposure), the guide port (gxccd_move_telescope), external filter wheels (gxfw_*), the
// advanced USB calls (gxusb_*) and the manual shutter calls (the shutter opens and closes with each exposure).

public struct MoravianFilter: Sendable {
    public var name: String
    public var color: UInt32
    public var offset: Int
}

public struct MoravianCaps: Sendable {
    public var exposureMin = 1e-4, exposureMax = 3600.0          // seconds
    public var maxBinX = 1, maxBinY = 1, asymmetricBinning = false
    public var subframe = true
    public var hasGain = false, gainMax = 0
    public var readModes: [String] = []
    public var defaultReadMode = 0, previewReadMode = 0
    public var hasCooler = false, hasPowerReading = false
    public var hasShutter = false, hasElectronicShutter = false
    public var hasFan = false, maxFan = 1
    public var hasWindowHeating = false, maxWindowHeating = 1
    public var hasPreflash = false
    public var hasGPS = false, hasTrigger = false, hasContinuous = false, hasGuidePort = false
    public var filters: [MoravianFilter] = []
    public var micrometerFilterOffsets = false
    public var color = false
    public init() {}
    public var maxBin: Int { max(1, min(maxBinX, maxBinY, 4)) }
    /// The region rules in the form the shared subframe helper takes: whole pixels, any offset.
    var regionRules: ChameleonCaps {
        var k = ChameleonCaps()
        k.minWidth = 8; k.minHeight = 8
        return k
    }
}

public struct MoravianState: Sendable {
    public var gain = 0, gainDB: Double?, gainTimes: Double?, electronsPerADU: Double?
    public var readMode = 0
    public var fan = 0, windowHeating = 0
    /// Index into the camera's filter list, or nil until a filter has been set (the library cannot read it back).
    public var filter: Int?
    public var preflashTime = 0.0, preflashClears = 2
    public var triggered = false
    public var ramp = 2.0                                          // degrees C per minute
    public var hotTemperature: Double?, cameraTemperature: Double?, environmentTemperature: Double?, supplyVoltage: Double?
    public var gps: MoravianGPS?
    public init() {}
}

public struct MoravianGPS: Sendable {
    public var latitude = 0.0, longitude = 0.0, altitude = 0.0
    public var satellites = 0
    public var fix = false
}

/// What goes on a frame's header besides the shared cards.
public struct MoravianFrameInfo: Sendable {
    public var filter: String?
    public var gain = 0, gainDB: Double?, gainTimes: Double?
    public var readMode = ""
    public var electronsPerADU: Double?
    public var hotTemperature: Double?
    public var fan = 0, windowHeating = 0
    public var gpsStamped = false
    public var triggered = false
}

public enum MoravianSetting: Sendable {
    case gain(Int)
    case readMode(Int)
    case fan(Int)
    case windowHeating(Int)
    case filter(Int)
    case rescanFilters
    case preflash(time: Double, clears: Int)
    case ramp(Double)
}

public enum MoravianSDK {
    private static let lock = NSLock()
    private static var names: [Int: String] = [:]                 // camera ID -> description, for cameras opened here
    private static var open: Set<Int> = []

    /// Nil when the library loads. Otherwise why it did not: Moravian cameras are not offered, the others work.
    public static var unavailableNote: String? {
        MILibraryLoaded() != 0 ? nil : "Moravian cameras need libgxccd.dylib, which did not load."
    }

    public static var version: String { MILibraryLoaded() != 0 ? "loaded" : "not loaded" }

    /// Cameras on USB, from the IDs the library enumerates. Ethernet adapters are not scanned. A camera this process
    /// holds open may drop out of the library's list, so the open ones are added back.
    public static func devices() -> [DeviceInfo] {
        guard MILibraryLoaded() != 0 else { return [] }
        var ids = [Int32](repeating: 0, count: 64)
        let n = Int(MIEnumerateUSB(&ids, 64))
        var found = ids.prefix(max(0, n)).map(Int.init)
        lock.lock()
        for id in open where !found.contains(id) { found.append(id) }
        let known = names
        lock.unlock()
        return found.map { DeviceInfo(index: $0, name: known[$0] ?? "Moravian camera \($0)", serial: String($0), driver: .moravian) }
    }

    static func opened(_ id: Int, name: String) { lock.lock(); names[id] = name; open.insert(id); lock.unlock() }
    static func closed(_ id: Int) { lock.lock(); open.remove(id); lock.unlock() }
    public static func shutdown() {}
}

public final class MoravianCamera: CameraBackend {
    private var cam: OpaquePointer?
    private let cameraID: Int
    public private(set) var properties = CameraProperties()
    private var mcaps = MoravianCaps()
    private var state = MoravianState()
    private let prefix: String
    // Cooling. The library has a target and a ramp but no cooler switch and no read-back of the target.
    private var coolerOn = false
    private var setpoint: Double?
    private var warmTarget: Double?
    // The exposure under way.
    private var exposing = false
    private var expStart = Date(), expLength = 0.0, expKind = FrameKind.light, expTrigger = false
    private var expROI = (x: 0, y: 0, w: 0, h: 0, bin: 1)
    private var expBits = 16
    private var appliedBin = 0, appliedMode = -1
    private var warnings: [String] = []                  // for the log; used on the camera queue, like the camera
    public func takeWarnings() -> [String] { let w = warnings; warnings = []; return w }
    /// Whether the camera gave a sensor temperature at connection. One that never does is not taken for lost.
    private var hasTemperature = true
    private let cancelLock = NSLock()
    private var canceled = false
    private var isCanceled: Bool { cancelLock.lock(); defer { cancelLock.unlock() }; return canceled }
    private func setCanceled(_ v: Bool) { cancelLock.lock(); canceled = v; cancelLock.unlock() }

    /// Thread-safe. Makes poll return idle and finish throw "canceled"; the next begin clears it. The app then calls
    /// abort() on the camera's queue, which is what reaches the library.
    public func cancel() { setCanceled(true) }

    // MARK: Library calls

    private func flag(_ i: Int) -> Bool { var v = false; return gxccd_get_boolean_parameter(cam, Int32(i), &v) == 0 && v }
    private func int(_ i: Int) -> Int? { var v: Int32 = 0; return gxccd_get_integer_parameter(cam, Int32(i), &v) == 0 ? Int(v) : nil }
    private func str(_ i: Int) -> String {
        var b = [CChar](repeating: 0, count: 256)
        guard gxccd_get_string_parameter(cam, Int32(i), &b, 256) == 0 else { return "" }
        return String(cString: b).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private func value(_ i: Int) -> Double? { var v: Float = 0; return gxccd_get_value(cam, Int32(i), &v) == 0 ? Double(v) : nil }
    private func lastError() -> String {
        var b = [CChar](repeating: 0, count: 256)
        gxccd_get_last_error(cam, &b, 256)
        return String(cString: b).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private func ok(_ code: Int32, _ what: String) throws {
        guard code != 0 else { return }
        let e = lastError()
        throw CameraError(e.isEmpty ? "\(what): failed" : "\(what): \(e)")
    }
    private func handle() throws -> OpaquePointer {
        guard let c = cam else { throw CameraError("camera not connected") }
        return c
    }

    // MARK: Open and close

    public init(device: DeviceInfo) throws {
        guard MILibraryLoaded() != 0 else { throw CameraError("the Moravian library did not load") }
        cameraID = Int(device.serial) ?? device.index
        prefix = "moravian.\(cameraID)."
        guard let c = gxccd_initialize_usb(Int32(cameraID)) else { throw CameraError("could not open \(device.name): is another program using it?") }
        cam = c
        guard flag(Int(GBP_CONNECTED)) else { gxccd_release(c); cam = nil; throw CameraError("\(device.name) is not connected") }
        do { try configure() } catch { gxccd_release(c); cam = nil; throw error }
        MoravianSDK.opened(cameraID, name: properties.model)
    }

    deinit { close() }

    public func close() {
        guard let c = cam else { return }
        if exposing { _ = gxccd_abort_exposure(c, false); exposing = false }
        cam = nil
        MoravianSDK.closed(cameraID)
        gxccd_release(c)
    }

    private func configure() throws {
        var k = MoravianCaps()
        let w = int(Int(GIP_CHIP_W)) ?? 0, h = int(Int(GIP_CHIP_D)) ?? 0
        guard w > 0, h > 0 else { throw CameraError("the camera reports no sensor size") }
        k.exposureMin = max(1e-6, Double(int(Int(GIP_MINIMAL_EXPOSURE)) ?? 100) * 1e-6)
        k.exposureMax = max(k.exposureMin, Double(int(Int(GIP_MAXIMAL_EXPOSURE)) ?? 3_600_000) * 1e-3)
        k.maxBinX = max(1, int(Int(GIP_MAX_BINNING_X)) ?? 1); k.maxBinY = max(1, int(Int(GIP_MAX_BINNING_Y)) ?? 1)
        k.asymmetricBinning = flag(Int(GBP_ASYMMETRIC_BINNING))
        k.subframe = flag(Int(GBP_SUB_FRAME))
        k.hasGain = flag(Int(GBP_GAIN)); k.gainMax = int(Int(GIP_MAX_GAIN)) ?? 0
        if flag(Int(GBP_READ_MODES)) {
            for i in 0..<32 {
                var b = [CChar](repeating: 0, count: 128)
                if gxccd_enumerate_read_modes(cam, Int32(i), &b, 128) != 0 { break }
                k.readModes.append(String(cString: b))
            }
        }
        k.defaultReadMode = int(Int(GIP_DEFAULT_READ_MODE)) ?? 0; k.previewReadMode = int(Int(GIP_PREVIEW_READ_MODE)) ?? 0
        k.hasCooler = flag(Int(GBP_COOLER)); k.hasPowerReading = flag(Int(GBP_POWER_UTILIZATION))
        k.hasShutter = flag(Int(GBP_SHUTTER)); k.hasElectronicShutter = flag(Int(GBP_ELECTRONIC_SHUTTER))
        k.hasFan = flag(Int(GBP_FAN)); k.maxFan = max(1, int(Int(GIP_MAX_FAN)) ?? 1)
        k.hasWindowHeating = flag(Int(GBP_WINDOW_HEATING)); k.maxWindowHeating = max(1, int(Int(GIP_MAX_WINDOW_HEATING)) ?? 1)
        k.hasPreflash = flag(Int(GBP_PREFLASH))
        k.hasGPS = flag(Int(GBP_GPS)); k.hasTrigger = flag(Int(GBP_TRIGGER))
        k.hasContinuous = flag(Int(GBP_CONTINUOUS_EXPOSURES)); k.hasGuidePort = flag(Int(GBP_GUIDE))
        k.micrometerFilterOffsets = flag(Int(GBP_MICROMETER_FILTER_OFFSETS))
        // The Bayer start offsets are not mapped to a pattern here, so only the plain RGGB layout counts as color.
        k.color = flag(Int(GBP_RGB)) && !flag(Int(GBP_DEBAYER_X_ODD)) && !flag(Int(GBP_DEBAYER_Y_ODD))
        mcaps = k
        loadFilters()

        let serial = str(Int(GSP_CAMERA_SERIAL))
        var p = CameraProperties()
        p.model = str(Int(GSP_CAMERA_DESCRIPTION)); if p.model.isEmpty { p.model = "Moravian camera \(cameraID)" }
        p.manufacturer = str(Int(GSP_MANUFACTURER)); if p.manufacturer.isEmpty { p.manufacturer = "Moravian Instruments" }
        p.serial = serial.isEmpty ? String(cameraID) : serial
        p.width = w; p.height = h
        p.pixelX = Double(int(Int(GIP_PIXEL_W)) ?? 0) / 1000; p.pixelY = Double(int(Int(GIP_PIXEL_D)) ?? 0) / 1000
        p.driver = .moravian
        let v = [GIP_DRIVER_MAJOR, GIP_DRIVER_MINOR, GIP_DRIVER_BUILD].map { int(Int($0)).map(String.init) ?? "?" }
        p.driverVersion = v.joined(separator: ".")
        p.hasShutter = k.hasShutter
        properties = p

        // The library cannot read the gain, read mode, fan or heating back, so the app holds them: the values saved
        // for this camera, else the library's defaults. The fan and the window heater are touched only when saved.
        let d = UserDefaults.standard
        state.readMode = k.readModes.indices.contains(d.object(forKey: prefix + "readMode") as? Int ?? -1)
            ? d.integer(forKey: prefix + "readMode") : k.defaultReadMode
        if k.readModes.count > 0 {
            if gxccd_set_read_mode(cam, Int32(state.readMode)) == 0 { appliedMode = state.readMode } else {
                // appliedMode stays unset, so the next exposure sets the mode again and reports a failure.
                warnings.append("the saved read mode was not accepted; the next exposure tries again")
            }
        }
        state.gain = min(max(d.object(forKey: prefix + "gain") as? Int ?? 0, 0), k.gainMax)
        if k.hasGain, gxccd_set_gain(cam, UInt16(state.gain)) != 0 {
            warnings.append("the saved gain \(state.gain) was not accepted; set the gain before taking frames")
            state.gain = 0                                 // the library's own start value
        }
        if k.hasFan, let f = d.object(forKey: prefix + "fan") as? Int { state.fan = min(max(f, 0), k.maxFan); _ = gxccd_set_fan(cam, UInt8(state.fan)) }
        if k.hasWindowHeating, let f = d.object(forKey: prefix + "heating") as? Int {
            state.windowHeating = min(max(f, 0), k.maxWindowHeating); _ = gxccd_set_window_heating(cam, UInt8(state.windowHeating))
        }
        if k.hasCooler {
            state.ramp = d.object(forKey: prefix + "ramp") as? Double ?? 2.0
            _ = gxccd_set_temperature_ramp(cam, Float(state.ramp))
            // A cooler already pulling on the sensor was started by an earlier session.
            coolerOn = (value(Int(GV_POWER_UTILIZATION)) ?? 0) > 0.05
        }
        hasTemperature = value(Int(GV_CHIP_TEMPERATURE)) != nil
        refreshGain()
        if k.hasGPS { state.gps = readGPS() }
        properties.adcBits = bits(forMax: int(Int(GIP_MAX_PIXEL_VALUE)) ?? 65535)
    }

    private func bits(forMax m: Int) -> Int { m <= 0 ? 16 : min(16, Int.bitWidth - (m).leadingZeroBitCount) }

    private func loadFilters() {
        var list: [MoravianFilter] = []
        let n = int(Int(GIP_FILTERS)) ?? 0
        for i in 0..<min(n, 24) {
            var b = [CChar](repeating: 0, count: 128), color: UInt32 = 0, offset: Int32 = 0
            let r = gxccd_enumerate_filters(cam, Int32(i), &b, 128, &color, &offset)
            let name = r == 0 ? String(cString: b).trimmingCharacters(in: .whitespaces) : ""
            list.append(MoravianFilter(name: name.isEmpty ? "Filter \(i + 1)" : name, color: color, offset: Int(offset)))
        }
        mcaps.filters = list
    }

    private func refreshGain() {
        guard mcaps.hasGain else { return }
        var db = 0.0, times = 0.0
        if gxccd_convert_gain(cam, UInt16(state.gain), &db, &times) == 0 { state.gainDB = db; state.gainTimes = times }
        state.electronsPerADU = value(Int(GV_ADC_GAIN))
    }

    private func readGPS() -> MoravianGPS? {
        var lat = 0.0, lon = 0.0, msl = 0.0, geoid = 0.0, sec = 0.0
        var y: Int32 = 0, mo: Int32 = 0, d: Int32 = 0, h: Int32 = 0, mi: Int32 = 0
        var sats: UInt32 = 0, fix = false
        guard gxccd_get_gps_data2(cam, &lat, &lon, &msl, &geoid, &y, &mo, &d, &h, &mi, &sec, &sats, &fix) == 0 else { return nil }
        return MoravianGPS(latitude: lat, longitude: lon, altitude: msl, satellites: Int(sats), fix: fix)
    }

    // MARK: Cooling

    public func cooling() throws -> CoolingInfo {
        _ = try handle()
        var c = CoolingInfo()
        let reading = value(Int(GV_CHIP_TEMPERATURE))
        if reading == nil, hasTemperature || mcaps.hasCooler { throw CameraError("temperature: camera not answering") }
        c.temperature = reading
        c.canSetpoint = mcaps.hasCooler
        guard mcaps.hasCooler, let t = reading else { return c }
        let power = mcaps.hasPowerReading ? value(Int(GV_POWER_UTILIZATION)) : nil
        c.power = power
        if let w = warmTarget, t >= w - 1.5 {
            // The sensor has reached the warm-up target, which is ambient: nothing more to ramp.
            warmTarget = nil; coolerOn = false; setpoint = nil
        }
        c.warming = warmTarget != nil
        c.on = coolerOn
        c.setpoint = coolerOn && !c.warming ? setpoint : nil
        return c
    }

    public func setCooling(_ celsius: Double) throws {
        let c = try handle()
        guard mcaps.hasCooler else { throw CameraError("this camera has no cooler") }
        let t = min(max(celsius, -60), 40)
        try ok(gxccd_set_temperature(c, Float(t)), "set temperature")
        setpoint = t; coolerOn = true; warmTarget = nil
    }

    /// The library has no cooler switch, so a warm-up sets the target to the ambient temperature and lets the library
    /// ramp there at the ramp rate; the cooler counts as off once the sensor arrives.
    public func warmUp() throws {
        let c = try handle()
        guard mcaps.hasCooler, coolerOn else { return }
        let ambient = value(Int(GV_ENVIRONMENT_TEMPERATURE)) ?? value(Int(GV_CAMERA_TEMPERATURE)) ?? 20
        let target = min(max(ambient, -10), 30)
        try ok(gxccd_set_temperature(c, Float(target)), "warm up")
        warmTarget = target; setpoint = nil
    }

    // MARK: Gain, read mode and the other settings

    public func gainState() throws -> GainState? { nil }
    public func setPreset(_ mode: GainMode) throws { throw CameraError("no presets") }
    public func setGain(_ gain: Int, offset: Int) throws { try set(.moravian(.gain(gain))) }
    public func readoutSpeed() throws -> ReadoutSpeed? { nil }
    public func setReadoutSpeed(_ speed: ReadoutSpeed) throws { throw CameraError("no readout speed") }

    public func capabilities() -> Capabilities {
        var c = Capabilities()
        c.driver = .moravian
        c.color = mcaps.color
        c.hasCooling = mcaps.hasCooler; c.hasPresets = false; c.hasReadoutSpeed = false; c.hasAdvanced = false
        c.moravian = mcaps
        // One hardware trigger on the camera's trigger port: no edge or level to choose, and no software trigger.
        if mcaps.hasTrigger { var t = TriggerCaps(); t.external = true; c.trigger = t }
        return c
    }

    public func setTrigger(_ t: TriggerSetup) throws {
        guard t.source != .manual else { throw CameraError("this camera has no software trigger") }
        guard t.source == .software || mcaps.hasTrigger else { throw CameraError("this camera has no trigger port") }
        state.triggered = t.source == .external
    }

    public func advanced() -> AdvancedState {
        var s = AdvancedState()
        guard cam != nil else { return s }
        var m = state
        m.hotTemperature = value(Int(GV_HOT_TEMPERATURE))
        m.cameraTemperature = value(Int(GV_CAMERA_TEMPERATURE))
        m.environmentTemperature = value(Int(GV_ENVIRONMENT_TEMPERATURE))
        m.supplyVoltage = value(Int(GV_SUPPLY_VOLTAGE))
        if mcaps.hasGPS { m.gps = readGPS() }
        s.moravian = m
        return s
    }

    public func set(_ setting: AdvancedSetting) throws {
        let c = try handle()
        guard case .moravian(let s) = setting else { throw CameraError("not available on this camera") }
        let d = UserDefaults.standard
        switch s {
        case .gain(let g):
            guard mcaps.hasGain else { throw CameraError("this camera has no gain control") }
            let v = min(max(g, 0), mcaps.gainMax)
            try ok(gxccd_set_gain(c, UInt16(v)), "gain")
            state.gain = v; d.set(v, forKey: prefix + "gain"); refreshGain()
        case .readMode(let m):
            guard mcaps.readModes.indices.contains(m) else { throw CameraError("no such read mode") }
            try ok(gxccd_set_read_mode(c, Int32(m)), "read mode")
            state.readMode = m; appliedMode = m; d.set(m, forKey: prefix + "readMode"); refreshGain()
        case .fan(let f):
            guard mcaps.hasFan else { throw CameraError("this camera has no fan control") }
            let v = min(max(f, 0), mcaps.maxFan)
            try ok(gxccd_set_fan(c, UInt8(v)), "fan")
            state.fan = v; d.set(v, forKey: prefix + "fan")
        case .windowHeating(let f):
            guard mcaps.hasWindowHeating else { throw CameraError("this camera has no window heater") }
            let v = min(max(f, 0), mcaps.maxWindowHeating)
            try ok(gxccd_set_window_heating(c, UInt8(v)), "window heating")
            state.windowHeating = v; d.set(v, forKey: prefix + "heating")
        case .filter(let i):
            guard mcaps.filters.indices.contains(i) else { throw CameraError("no such filter") }
            guard !exposing else { throw CameraError("stop the exposure before changing the filter") }
            try ok(gxccd_set_filter(c, Int32(i)), "filter")
            state.filter = i
        case .rescanFilters:
            guard !exposing else { throw CameraError("stop the exposure before reinitializing the filter wheel") }
            var n: Int32 = 0
            try ok(gxccd_reinit_filter_wheel(c, &n), "filter wheel")
            loadFilters(); state.filter = nil
        case .preflash(let t, let n):
            guard mcaps.hasPreflash else { throw CameraError("this camera has no preflash") }
            state.preflashTime = max(0, t); state.preflashClears = min(max(n, 2), 5)
        case .ramp(let r):
            guard mcaps.hasCooler else { throw CameraError("this camera has no cooler") }
            let v = min(max(r, 0.1), 30)
            try ok(gxccd_set_temperature_ramp(c, Float(v)), "temperature ramp")
            state.ramp = v; d.set(v, forKey: prefix + "ramp")
        }
    }

    // MARK: Single exposures

    public func begin(exposure: Double, kind: FrameKind, bin: Int, subframe: Subframe?) throws {
        let c = try handle()
        setCanceled(false)
        if exposing { _ = gxccd_abort_exposure(c, false); exposing = false }
        let b = min(max(bin, 1), mcaps.maxBin)
        if b != appliedBin { try ok(gxccd_set_binning(c, Int32(b), Int32(b)), "binning"); appliedBin = b }
        if mcaps.readModes.count > 0, appliedMode != state.readMode { try ok(gxccd_set_read_mode(c, Int32(state.readMode)), "read mode"); appliedMode = state.readMode }
        let W = properties.width, H = properties.height
        // Origin and size in unbinned pixels, whole multiples of the bin. The image comes back binned.
        var r = (x: 0, y: 0, w: W / b * b, h: H / b * b)
        if let s = subframe, mcaps.subframe {
            let a = alignedSubframe(s, bin: b, sensorWidth: W, sensorHeight: H, caps: mcaps.regionRules)
            r = (a.x, a.y, a.width, a.height)
        }
        expROI = (r.x, r.y, r.w / b, r.h / b, b)
        expBits = bits(forMax: int(Int(GIP_MAX_PIXEL_VALUE)) ?? 65535)
        expLength = min(max(exposure, mcaps.exposureMin), mcaps.exposureMax)
        expKind = kind; expTrigger = state.triggered && mcaps.hasTrigger
        if mcaps.hasPreflash, state.preflashTime > 0 { try ok(gxccd_set_preflash(c, state.preflashTime, Int32(state.preflashClears)), "preflash") }
        // use_shutter false takes a dark frame. A camera without a shutter ignores it, so the lens must be capped.
        let light = !kind.closed
        expStart = Date()
        let code = expTrigger
            ? gxccd_start_exposure_trigger(c, expLength, light, Int32(r.x), Int32(r.y), Int32(r.w), Int32(r.h))
            : gxccd_start_exposure(c, expLength, light, Int32(r.x), Int32(r.y), Int32(r.w), Int32(r.h))
        try ok(code, "start exposure")
        exposing = true
    }

    public func poll() -> ExposureProgress {
        guard let c = cam, exposing else { return ExposureProgress(phase: cam == nil ? .error : .idle) }
        if isCanceled { return ExposureProgress(phase: .idle) }
        let left = max(0, expLength - Date().timeIntervalSince(expStart))
        // The library asks for no polling during the exposure itself.
        if !expTrigger, left > 0.05 { return ExposureProgress(phase: .exposing, remaining: left) }
        var ready = false
        guard gxccd_image_ready(c, &ready) == 0 else { return ExposureProgress(phase: .error) }
        if ready { return ExposureProgress(ready: true, phase: .downloading, download: 100) }
        return ExposureProgress(phase: expTrigger ? .waiting : .downloading, remaining: left, awaitingTrigger: expTrigger)
    }

    public func abort() {
        guard let c = cam, exposing else { return }
        _ = gxccd_abort_exposure(c, false)
        exposing = false
    }

    public func finish() throws -> Frame {
        let c = try handle()
        if isCanceled { throw CameraError("canceled") }
        let r = expROI
        let count = r.w * r.h
        var pixels = [UInt16](repeating: 0, count: count)
        let code = pixels.withUnsafeMutableBytes { gxccd_read_image(c, $0.baseAddress, $0.count) }
        exposing = false
        try ok(code, "read image")
        // The library's first row is the bottom of the sensor and the y axis of a subframe grows down, so the rows
        // are reversed to put the sensor's top row first, as for the other cameras. Words are little-endian, as here.
        pixels.withUnsafeMutableBufferPointer { p in
            var top = 0, bottom = r.h - 1
            while top < bottom {
                for x in 0..<r.w { let a = top * r.w + x, b = bottom * r.w + x; let t = p[a]; p[a] = p[b]; p[b] = t }
                top += 1; bottom -= 1
            }
        }
        var f = Frame(pixels: pixels, width: r.w, height: r.h, x: r.x, y: r.y, binX: r.bin, binY: r.bin)
        f.exposure = expLength; f.start = expStart; f.kind = expKind
        f.camera = properties
        f.bitDepth = expBits; f.pixelFormat = "RAW16"
        f.temperature = value(Int(GV_CHIP_TEMPERATURE))
        f.setpoint = coolerOn && warmTarget == nil ? setpoint : nil
        var info = MoravianFrameInfo()
        info.filter = state.filter.flatMap { mcaps.filters.indices.contains($0) ? mcaps.filters[$0].name : nil }
        info.gain = state.gain; info.gainDB = state.gainDB; info.gainTimes = state.gainTimes
        info.electronsPerADU = state.electronsPerADU
        info.readMode = mcaps.readModes.indices.contains(state.readMode) ? mcaps.readModes[state.readMode] : ""
        info.hotTemperature = value(Int(GV_HOT_TEMPERATURE))
        info.fan = state.fan; info.windowHeating = state.windowHeating
        info.triggered = expTrigger
        if mcaps.hasGPS {
            var y: Int32 = 0, mo: Int32 = 0, d: Int32 = 0, h: Int32 = 0, mi: Int32 = 0, s = 0.0
            if gxccd_get_image_time_stamp(c, &y, &mo, &d, &h, &mi, &s) == 0, y > 2000 {
                var comp = DateComponents(timeZone: TimeZone(identifier: "UTC"), year: Int(y), month: Int(mo), day: Int(d), hour: Int(h), minute: Int(mi))
                var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
                comp.second = 0
                if let t = cal.date(from: comp) { f.start = t.addingTimeInterval(s); info.gpsStamped = true }
            }
        }
        f.moravian = info
        if expTrigger { f.trigger = "external" }
        return f
    }

    public func isAlive() -> Bool { cam != nil && (!hasTemperature || value(Int(GV_CHIP_TEMPERATURE)) != nil) }
}
