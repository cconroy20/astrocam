import Foundation
import CAtik

// The camera layer. `AtikSDKCamera` calls Atik's Artemis C library; `SimulatedCamera` draws a star field for
// working without a camera. Neither is thread-safe: the app makes every call on one serial queue.
//
// Units and data layouts follow the INDI Atik driver (indi-atik/atik_ccd.cpp) and were checked on an Apx26
// (serial 31) on 2026-12-29: temperatures in hundredths of a degree C, gain and offset through
// camera-specific options, image sizes reported after binning.

public struct CameraError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

let errorNames = ["OK", "invalid parameter", "not connected", "not implemented", "no response",
                  "invalid function", "not initialized", "operation failed", "invalid password"]

func check(_ code: Int32, _ what: String) throws {
    if code != 0 {
        let name = (0..<errorNames.count).contains(Int(code)) ? errorNames[Int(code)] : "error \(code)"
        throw CameraError("\(what): \(name)")
    }
}

/// Which library talks to a camera.
public enum CameraDriver: String, Sendable {
    case atik, aravis, zwo, moravian, sim
    public var label: String { switch self { case .atik: "Atik SDK"; case .aravis: "Aravis"; case .zwo: "ZWO ASI SDK"; case .moravian: "Moravian gxccd"; case .sim: "simulator" } }
}

public struct DeviceInfo: Identifiable, Hashable, Sendable {
    public let index: Int                 // the driver's own index (Atik SDK device number)
    public let name: String
    public let serial: String
    public var driver: CameraDriver = .atik
    public var deviceID = ""              // Aravis device id
    /// A GigE Vision camera on the network, with its IPv4 address. A camera typed in by address has no serial
    /// number until it is open, so its serial is the address.
    public var network = false
    public var address = ""
    public var id: String { "\(driver.rawValue)-\(serial.isEmpty ? String(index) : serial)" }
    public init(index: Int, name: String, serial: String, driver: CameraDriver = .atik, deviceID: String = "",
                network: Bool = false, address: String = "") {
        self.index = index; self.name = name; self.serial = serial; self.driver = driver; self.deviceID = deviceID
        self.network = network; self.address = address
    }
}

public struct CameraProperties: Sendable {
    public var model = "", manufacturer = "", serial = ""
    public var width = 0, height = 0
    public var pixelX = 0.0, pixelY = 0.0
    public var sdkVersion = 0
    public var driver: CameraDriver = .atik
    public var driverVersion = ""         // e.g. "0.8.37" for Aravis
    /// The sensor's converter depth in bits, when the camera reports it (0 when not).
    public var adcBits = 0
    /// The USB link speed a camera reports, e.g. "SuperSpeed"; empty when it does not say.
    public var linkSpeed = ""
    /// True when the camera has a mechanical shutter, so a dark or bias needs no cap on the lens.
    public var hasShutter = false
    /// The largest binning offered for an Atik or the simulator. Binning the SDK refuses is done in the app.
    public var maxBin = 1
    /// A GigE Vision camera: its IPv4 address, and the link text is the packet size in use.
    public var network = false
    public var address = ""
    public var superSpeed: Bool { network || linkSpeed.isEmpty || linkSpeed.lowercased().contains("super") }
}

/// Averages each k × k block of a frame into one pixel. A partial block at the right or bottom edge is dropped.
public func averageBin(_ p: [UInt16], width w: Int, height h: Int, k: Int) -> (pixels: [UInt16], width: Int, height: Int) {
    guard k > 1, w >= k, h >= k else { return (p, w, h) }
    let ow = w / k, oh = h / k, n = UInt32(k * k)
    var out = [UInt16](repeating: 0, count: ow * oh)
    p.withUnsafeBufferPointer { src in
        out.withUnsafeMutableBufferPointer { dst in
            DispatchQueue.concurrentPerform(iterations: oh) { oy in
                for ox in 0..<ow {
                    var s: UInt32 = 0
                    for dy in 0..<k {
                        let row = (oy * k + dy) * w + ox * k
                        for dx in 0..<k { s += UInt32(src[row + dx]) }
                    }
                    dst[oy * ow + ox] = UInt16((s + n / 2) / n)
                }
            }
        }
    }
    return (out, ow, oh)
}

public struct CoolingInfo: Sendable {
    public var temperature: Double?
    public var on = false, warming = false
    public var power: Double?            // fraction of maximum
    public var canSetpoint = false
    /// The target the camera holds (after clamping and rounding), when the cooler is on and the backend knows it.
    public var setpoint: Double?
    public var flags = 0, level = 0, minLevel = 0, maxLevel = 0   // raw ArtemisCoolingInfo values
    public var canSetPower: Bool { flags & 0x08 != 0 }
}

public enum GainMode: String, CaseIterable, Identifiable, Sendable {
    case custom, low, medium, high
    public var id: String { rawValue }
    public var label: String { self == .custom ? "Custom" : rawValue.capitalized + " preset" }
    var code: UInt16 { switch self { case .custom: 0; case .low: 1; case .medium: 2; case .high: 3 } }
    init(code: Int) { self = [.custom, .low, .medium, .high][max(0, min(3, code))] }
}

public struct GainState: Sendable {
    public var mode: GainMode = .custom
    public var gain = 0, gainMin = 0, gainMax = 0
    public var offset = 0, offsetMin = 0, offsetMax = 0
    public var presets: [GainMode: (gain: Int, offset: Int)] = [:]
    /// Names for the presets, when the camera has its own (ZWO: Highest DR, Lowest RN); empty for the Atik names.
    public var labels: [GainMode: String] = [:]
    /// The gain and offset the camera is using: the preset's values in a preset mode.
    public var active: (gain: Int, offset: Int) { mode == .custom ? (gain, offset) : (presets[mode] ?? (gain, offset)) }
}

public enum ReadoutSpeed: Int, CaseIterable, Identifiable, Sendable {
    case powerSave = 0, normal = 1, fast = 2
    public var id: Int { rawValue }
    public var label: String { switch self { case .powerSave: "PowerSave (lowest noise)"; case .normal: "Normal"; case .fast: "Fast" } }
    public var short: String { switch self { case .powerSave: "powersave"; case .normal: "normal"; case .fast: "fast" } }
}

public struct Subframe: Equatable, Sendable {
    public var x: Int, y: Int, width: Int, height: Int
    public init(x: Int, y: Int, width: Int, height: Int) { self.x = x; self.y = y; self.width = width; self.height = height }
}

public enum ExposurePhase: String, Sendable { case idle, waiting, exposing, reading, downloading, flushing, error }

public struct ExposureProgress: Sendable {
    public var ready = false
    public var phase: ExposurePhase = .idle
    public var remaining = 0.0
    public var download = 0
    /// True while the camera is armed and waits for a trigger; the exposure starts when it arrives.
    public var awaitingTrigger = false
    public init(ready: Bool = false, phase: ExposurePhase = .idle, remaining: Double = 0, download: Int = 0, awaitingTrigger: Bool = false) {
        self.ready = ready; self.phase = phase; self.remaining = remaining; self.download = download
        self.awaitingTrigger = awaitingTrigger
    }
}

/// What starts an exposure. Software starts it at once. Manual arms the camera and starts it when the app sends a
/// software trigger (a button, for testing without a wire). External arms it and starts it on a signal at the camera's
/// trigger input.
public enum TriggerSource: String, CaseIterable, Identifiable, Sendable {
    case software, manual, external
    public var id: String { rawValue }
    public var label: String { switch self { case .software: "Software"; case .manual: "Button"; case .external: "External" } }
}

/// An edge starts the exposure and the exposure time sets its length. A level starts it when the signal goes active
/// and ends it when the signal goes inactive.
public enum TriggerType: String, CaseIterable, Identifiable, Sendable {
    case edge, level
    public var id: String { rawValue }
    public var label: String { rawValue.capitalized }
}

/// The active direction of the signal: rising or falling for an edge, high or low for a level.
public enum TriggerPolarity: String, CaseIterable, Identifiable, Sendable {
    case high, low
    public var id: String { rawValue }
    public func label(_ t: TriggerType) -> String {
        switch (t, self) { case (.edge, .high): "Rising"; case (.edge, .low): "Falling"; case (.level, .high): "High"; case (.level, .low): "Low" }
    }
}

public struct TriggerSetup: Equatable, Sendable {
    public var source = TriggerSource.software
    public var type = TriggerType.edge
    public var polarity = TriggerPolarity.high
    /// The input line of an external trigger on a camera with several ("Line0"); empty on a camera with one.
    public var line = ""
    /// Microseconds from the trigger to the start of the exposure; 0 for none.
    public var delay = 0.0
    public init(source: TriggerSource = .software, type: TriggerType = .edge, polarity: TriggerPolarity = .high, line: String = "", delay: Double = 0) {
        self.source = source; self.type = type; self.polarity = polarity; self.line = line; self.delay = delay
    }
    /// A short description for the log and the FITS header: "external, Line0, rising edge".
    public var summary: String {
        switch source {
        case .software: return "software"
        case .manual: return "button"
        case .external:
            return "external, " + (line.isEmpty ? "" : line + ", ") + "\(polarity.label(type).lowercased()) \(type.rawValue)"
                + (delay > 0 ? String(format: ", delay %g µs", delay) : "")
        }
    }
}

/// What a camera reports about triggers. A camera lists only the modes its SDK names: the Atik SDK offers one
/// external trigger with no edge, level or polarity to choose, the ZWO SDK lists each mode.
public struct TriggerCaps: Sendable {
    public var manual = false
    public var external = false
    /// The (type, polarity) pairs the camera takes for an external trigger; empty means the camera has one fixed mode.
    public var modes: [(type: TriggerType, polarity: TriggerPolarity)] = []
    /// The camera has trigger output pins (A and B) that can be set.
    public var output = false
    /// The input lines an external trigger can come from (a GenICam camera's Line0 to Line3); empty for one fixed input.
    public var lines: [String] = []
    /// The range of the delay between the trigger and the exposure, in microseconds; nil when the camera has none.
    public var delayRange: ClosedRange<Double>?
    public init() {}
    public var types: [TriggerType] { TriggerType.allCases.filter { t in modes.contains { $0.type == t } } }
    public func polarities(for t: TriggerType) -> [TriggerPolarity] { TriggerPolarity.allCases.filter { p in modes.contains { $0.type == t && $0.polarity == p } } }
    public var sources: [TriggerSource] { [.software] + (manual ? [.manual] : []) + (external ? [.external] : []) }
    /// A setup this camera can run: the nearest mode when the camera lacks the one asked for.
    public func clamped(_ t: TriggerSetup) -> TriggerSetup {
        var r = t
        if !sources.contains(r.source) { r.source = .software }
        if !lines.isEmpty, !lines.contains(r.line) { r.line = lines[0] }
        if lines.isEmpty { r.line = "" }
        if let d = delayRange { r.delay = min(max(r.delay, d.lowerBound), d.upperBound) } else { r.delay = 0 }
        if r.source == .external, !modes.isEmpty {
            if !types.contains(r.type) { r.type = types[0] }
            if !polarities(for: r.type).contains(r.polarity) { r.polarity = polarities(for: r.type)[0] }
        }
        return r
    }
}

/// A trigger output pin of a camera with a trigger port: the level it puts out when it fires, how long after the
/// trigger input it fires, and for how long. Times are in microseconds.
public struct TriggerOutput: Equatable, Sendable {
    public enum Pin: Int, CaseIterable, Identifiable, Sendable {
        case a = 0, b = 1
        public var id: Int { rawValue }
        public var label: String { self == .a ? "A" : "B" }
    }
    public var pin = Pin.a
    public var activeHigh = true
    public var delay = 0, duration = 0           // a duration of 0 closes the pin
    public init(pin: Pin = .a, activeHigh: Bool = true, delay: Int = 0, duration: Int = 0) {
        self.pin = pin; self.activeHigh = activeHigh; self.delay = delay; self.duration = duration
    }
}

/// The camera's general-purpose input/output lines. Bit n of `direction` is line n; a set bit is an output.
public struct GpioState: Equatable, Sendable {
    public var lines = 0
    public var direction = 0
    public var values = 0
    public init(lines: Int = 0, direction: Int = 0, values: Int = 0) { self.lines = lines; self.direction = direction; self.values = values }
}

/// A GenICam camera's output line: it can show that the sensor is exposing (to fire a flash or log the exposure) or
/// follow another source. Times are in microseconds.
public struct StrobeCaps: Sendable {
    /// The lines that can be outputs ("Line1", "Line2").
    public var lines: [String] = []
    /// What a line can show ("ExposureActive", "Timer1Active", "UserOutput0"), as the camera names them.
    public var sources: [String] = []
    public var hasInverter = false
    public var delayRange: ClosedRange<Double>?, durationRange: ClosedRange<Double>?
    public init() {}
}

public struct StrobeSetup: Equatable, Sendable {
    public var enabled = false
    public var line = ""
    public var source = "ExposureActive"
    public var invert = false
    public var delay = 0.0, duration = 0.0
    public init(enabled: Bool = false, line: String = "", source: String = "ExposureActive", invert: Bool = false, delay: Double = 0, duration: Double = 0) {
        self.enabled = enabled; self.line = line; self.source = source; self.invert = invert; self.delay = delay; self.duration = duration
    }
    public func clamped(_ c: StrobeCaps) -> StrobeSetup {
        var r = self
        if !c.lines.contains(r.line) { r.line = c.lines.first ?? "" }
        if !c.sources.contains(r.source) { r.source = c.sources.first ?? "ExposureActive" }
        if !c.hasInverter { r.invert = false }
        if let d = c.delayRange { r.delay = min(max(r.delay, d.lowerBound), d.upperBound) } else { r.delay = 0 }
        if let d = c.durationRange { r.duration = min(max(r.duration, d.lowerBound), d.upperBound) } else { r.duration = 0 }
        return r
    }
}

/// The value of a camera feature the app has no named control for.
public enum FeatureValue: Equatable, Sendable {
    case flag(Bool)
    case number(Double)
    case text(String)
}

/// One writable GenICam feature, with its range or choices and the value the camera holds. The panel lists these
/// under `group`, so a feature needs no code of its own in the app.
public struct CameraFeature: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case toggle
        case integer(min: Double, max: Double)
        case real(min: Double, max: Double)
        case choice([String])
    }
    /// The feature name, which is also the key under which the app saves the value.
    public var id: String
    public var label: String
    public var group: String
    public var help: String
    public var kind: Kind
    public var value: FeatureValue
    /// The value shown is the camera's value divided by `scale`, in `unit` (bytes per second shown as MB/s).
    public var unit = ""
    public var scale = 1.0
    /// False for a setting that should not come back at the next connection (a test pattern).
    public var remember = true
    public init(id: String, label: String, group: String, help: String, kind: Kind, value: FeatureValue, unit: String = "", scale: Double = 1) {
        self.id = id; self.label = label; self.group = group; self.help = help; self.kind = kind; self.value = value
        self.unit = unit; self.scale = scale
    }
}

public enum FrameKind: String, CaseIterable, Identifiable, Sendable {
    case light, dark, bias, flat
    public var id: String { rawValue }
    public var label: String { rawValue.capitalized }
    public var closed: Bool { self == .dark || self == .bias }
    /// The IMAGETYP value: the spelling MaxIm DL and N.I.N.A. write, which Siril and PixInsight match by keyword.
    public var imageType: String {
        switch self { case .light: "Light Frame"; case .dark: "Dark Frame"; case .bias: "Bias Frame"; case .flat: "Flat Field" }
    }
    /// The kind named by an IMAGETYP value in any common spelling ("Light", "LIGHT", "Dark Frame", "Flat Field", "Master Bias").
    public init?(imageType: String) {
        let t = imageType.trimmingCharacters(in: CharacterSet(charactersIn: "' ")).lowercased()
        guard let k = FrameKind.allCases.first(where: { t.contains($0.rawValue) }) else { return nil }
        self = k
    }
}

/// One image as read out, with what is needed for the FITS header.
public struct Frame: Sendable {
    public let pixels: [UInt16]
    public let width: Int, height: Int
    public let x: Int, y: Int, binX: Int, binY: Int     // subframe origin in unbinned pixels
    public var exposure = 0.0                            // seconds, as the camera reports it
    public var start = Date()
    /// The start was worked out from when a trigger was noticed or the frame arrived, good to a few tenths of a second.
    public var startEstimated = false
    public var kind: FrameKind = .light
    /// Position in the run that made it (1-based, 0 when unknown) and the run's length (0 for a loop or when unknown).
    public var runIndex = 0, runCount = 0
    /// ZWO advanced settings at the time of the frame (from the cached telemetry, not read per frame).
    public var zwo: ZWOState?
    /// Moravian settings at the time of the frame: filter, gain, read mode, fan, GPS stamp.
    public var moravian: MoravianFrameInfo?
    public var temperature: Double?
    public var setpoint: Double?
    public var gain: GainState?
    public var speed: ReadoutSpeed?
    public var camera = CameraProperties()
    // Chameleon (Aravis) cameras: gain in dB, the pixel format and its bit depth, the camera's temperature.
    public var gainDB: Double?
    public var blackLevel: Double?
    public var pixelFormat = ""
    /// Bits in the pixel format. Counts run from 0 to 2^bitDepth − 1 and are kept as the camera sent them.
    public var bitDepth = 16
    public var deviceTemperature: Double?
    public var mirrorX = false, mirrorY = false
    /// The Bayer pattern of a color camera's raw frame as the first two rows read ("RGGB"), after offsets and
    /// mirroring; nil for monochrome frames and for binned or decimated ones.
    public var bayerPattern: String?
    /// Pixels skipped in x and y by the camera's decimation; `binX` and `binY` include it.
    public var decimation = 1
    /// Electrons per count the SDK reports at the gain of this frame (ZWO cameras).
    public var egain: Double?
    /// How the exposure was started, when it waited for a trigger ("external, rising edge"); nil for a software start.
    public var trigger: String?
    /// The values as real numbers, when processing has made them fractional (background removal);
    /// `pixels` then holds the same values rounded, for statistics and measurement.
    public var real: [Float]?

    public init(pixels: [UInt16], width: Int, height: Int, x: Int = 0, y: Int = 0, binX: Int = 1, binY: Int = 1) {
        self.pixels = pixels; self.width = width; self.height = height; self.x = x; self.y = y; self.binX = binX; self.binY = binY
    }
    /// The largest count the format can hold.
    public var fullScale: Int { (1 << min(max(bitDepth, 1), 16)) - 1 }
    /// Counts at or above this are called saturated: 99.2% of full scale, as 65000 is of 16 bits.
    public var saturationLevel: Int { max(1, fullScale * 65000 / 65535) }
    public func value(_ px: Int, _ py: Int) -> UInt16? {
        guard px >= 0, py >= 0, px < width, py < height else { return nil }
        return pixels[py * width + px]
    }
    /// The value at a pixel, real when the frame carries real values.
    public func realValue(_ px: Int, _ py: Int) -> Double? {
        guard px >= 0, py >= 0, px < width, py < height else { return nil }
        if let r = real { return Double(r[py * width + px]) }
        return Double(pixels[py * width + px])
    }
}

public protocol CameraBackend: AnyObject {
    var properties: CameraProperties { get }
    func cooling() throws -> CoolingInfo
    func setCooling(_ celsius: Double) throws
    func warmUp() throws
    func gainState() throws -> GainState?
    func setPreset(_ mode: GainMode) throws
    func setGain(_ gain: Int, offset: Int) throws
    func readoutSpeed() throws -> ReadoutSpeed?
    func setReadoutSpeed(_ speed: ReadoutSpeed) throws
    func capabilities() -> Capabilities
    func advanced() -> AdvancedState
    func set(_ setting: AdvancedSetting) throws
    func begin(exposure: Double, kind: FrameKind, bin: Int, subframe: Subframe?) throws
    func poll() -> ExposureProgress
    func abort()
    func finish() throws -> Frame
    func close()

    // The members below serve the Chameleon (Aravis) cameras; the defaults say "not available".
    /// The settings the camera holds now (gain, pixel format, ...); nil for cameras without them.
    func settings() throws -> CameraSettings?
    /// Applies the settings and returns what the camera reports back (it rounds to its own steps).
    func apply(_ s: CameraSettings) throws -> CameraSettings
    /// Sets the exposure time during a live stream and returns the time the camera holds.
    func setLiveExposure(_ seconds: Double) throws -> Double
    /// False when the connection has been lost (unplugged, or the camera stopped answering).
    func isAlive() -> Bool
    func frameRate() -> Double?
    func deviceTemperature() -> Double?
    /// True when the camera streams frames: Loop then uses `startLive`, `nextFrame` and `stopLive`.
    var supportsLive: Bool { get }
    func startLive(exposure: Double, bin: Int, subframe: Subframe?) throws
    /// The next frame of a live stream, or nil when none arrived within `timeout` seconds.
    func nextFrame(timeout: Double) throws -> Frame?
    func stopLive()
    /// Sets what starts the next exposures. Throws for a source the camera does not have.
    func setTrigger(_ t: TriggerSetup) throws
    /// Starts an exposure that waits for a manual trigger (`TriggerSource.manual`).
    func sendSoftTrigger() throws
    func setTriggerOutput(_ o: TriggerOutput) throws
    /// Sets an output line to show the exposure (or another source) for a flash or a log; `Capabilities.strobe` says which.
    func setStrobe(_ s: StrobeSetup) throws
    /// Selects the pixel depth of the frames the camera sends (8 or 16), for cameras whose capabilities list both.
    func setBitDepth(_ bits: Int) throws
    /// The general-purpose I/O lines, or nil when the camera has none.
    func gpioState() throws -> GpioState?
    func setGpioDirection(_ mask: Int) throws
    func setGpioValues(_ mask: Int) throws
    /// Frames lost in the current stream (the camera or the USB link could not keep up); 0 when not known.
    var droppedFrames: Int { get }
    /// Thread-safe. May be called from any thread while another call on this camera is running on its queue.
    /// Makes blocking waits inside begin/poll/finish/nextFrame return promptly (throwing CameraError("canceled")
    /// or returning nil/idle), and is cleared by the next begin or startLive.
    func cancel()
}

/// A thread-safe flag for `CameraBackend.cancel()`: a backend sets it from `cancel()`, checks it in its wait
/// loops, and clears it at the start of `begin` and `startLive`.
public final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    public init() {}
    public var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    public func set() { lock.lock(); value = true; lock.unlock() }
    public func clear() { lock.lock(); value = false; lock.unlock() }
    /// Sleeps up to `seconds` in short steps; returns false as soon as the flag is set.
    public func sleep(_ seconds: Double) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if isSet { return false }
            Thread.sleep(forTimeInterval: Swift.min(0.02, Swift.max(0, end.timeIntervalSinceNow)))
        }
        return !isSet
    }
}

public extension CameraBackend {
    var droppedFrames: Int { 0 }
    func cancel() {}
    /// Warnings the backend has noted since the last call, for the app's log. Thread-safe.
    func takeWarnings() -> [String] { [] }
    func settings() throws -> CameraSettings? { nil }
    func apply(_ s: CameraSettings) throws -> CameraSettings { throw CameraError("this camera has no such settings") }
    func setLiveExposure(_ seconds: Double) throws -> Double { seconds }
    func isAlive() -> Bool { true }
    func frameRate() -> Double? { nil }
    func deviceTemperature() -> Double? { nil }
    var supportsLive: Bool { false }
    func startLive(exposure: Double, bin: Int, subframe: Subframe?) throws { throw CameraError("this camera does not stream") }
    func nextFrame(timeout: Double) throws -> Frame? { nil }
    func stopLive() {}
    func setTrigger(_ t: TriggerSetup) throws { if t.source != .software { throw CameraError("this camera has no external trigger") } }
    func sendSoftTrigger() throws { throw CameraError("this camera has no software trigger") }
    func setTriggerOutput(_ o: TriggerOutput) throws { throw CameraError("this camera has no trigger output") }
    func setStrobe(_ s: StrobeSetup) throws { throw CameraError("this camera has no output line") }
    func setBitDepth(_ bits: Int) throws { if bits != 16 { throw CameraError("this camera sends 16-bit frames only") } }
    func gpioState() throws -> GpioState? { nil }
    func setGpioDirection(_ mask: Int) throws { throw CameraError("this camera has no GPIO lines") }
    func setGpioValues(_ mask: Int) throws { throw CameraError("this camera has no GPIO lines") }
}

/// What the Chameleon and other GenICam (Aravis) cameras can do, read once at connection.
public struct ChameleonCaps: Sendable {
    public var exposureMin = 0.0001, exposureMax = 60.0           // seconds
    public var gainMin: Double?, gainMax: Double?                  // dB
    public var pixelFormats: [String] = []
    public var maxBin = 1
    public var frameRateMin: Double?, frameRateMax: Double?        // Hz
    public var blackMin: Double?, blackMax: Double?                // percent
    public var gammaMin: Double?, gammaMax: Double?
    /// Offsets and sizes of a region must be multiples of these (in binned pixels).
    public var xIncrement = 1, yIncrement = 1, widthIncrement = 1, heightIncrement = 1
    public var minWidth = 16, minHeight = 16
    public var hasReverse = false, hasBinningMode = false, hasTemperature = false
    /// The unit of the black level: the Chameleon reports percent, other cameras often device counts.
    public var blackUnit = "%"
    /// Decimation (skipping pixels) as an SFNC camera offers it; 1 when absent.
    public var maxDecimation = 1
    public var hasLUT = false
    /// Names of the camera's stored settings (UserSetSelector entries), empty when it has none.
    public var userSets: [String] = []
    /// A GigE Vision camera: packet size, packet delay and the stream's resend counts apply.
    public var isGigE = false
    public init() {}
    public var hasGain: Bool { gainMin != nil && gainMax != nil }
    public var hasFrameRate: Bool { frameRateMin != nil && frameRateMax != nil }
    public var hasBlackLevel: Bool { blackMin != nil && blackMax != nil }
    public var hasGamma: Bool { gammaMin != nil && gammaMax != nil }
}

/// The Chameleon settings other than the exposure time, which each exposure sets.
public struct CameraSettings: Equatable, Sendable {
    public var gain = 0.0                  // dB
    public var pixelFormat = ""
    public var frameRate = 0.0             // Hz; 0 leaves the rate to the exposure time (the camera's maximum)
    public var blackLevel: Double?         // percent
    public var gamma: Double?
    public var reverseX = false, reverseY = false
    public var binSum = false              // binning adds the pixels (Additive) instead of averaging them
    public var decimation = 1              // keep every n-th pixel in x and y (SFNC DecimationHorizontal/Vertical)
    public var lutEnabled = false          // the camera's look-up table (SFNC LUTEnable)
    /// A request to load one of the camera's stored settings. `apply` loads it and returns nil here, with every
    /// other value read back.
    public var loadUserSet: String?
    public init() {}
}

/// A subframe, bin and region the camera accepts for a request: sizes and offsets rounded down to the camera's
/// increments and kept on the sensor. Positions are in unbinned sensor pixels.
public func alignedSubframe(_ s: Subframe, bin: Int, sensorWidth: Int, sensorHeight: Int, caps: ChameleonCaps) -> Subframe {
    let b = max(1, bin)
    let sw = sensorWidth / b, sh = sensorHeight / b                // binned sensor size
    func floorTo(_ v: Int, _ inc: Int) -> Int { max(0, v / max(1, inc) * max(1, inc)) }
    var w = floorTo(min(max(s.width / b, caps.minWidth), sw), caps.widthIncrement)
    var h = floorTo(min(max(s.height / b, caps.minHeight), sh), caps.heightIncrement)
    w = max(w, caps.widthIncrement); h = max(h, caps.heightIncrement)
    let x = floorTo(min(max(0, s.x / b), sw - w), caps.xIncrement)
    let y = floorTo(min(max(0, s.y / b), sh - h), caps.yIncrement)
    return Subframe(x: x * b, y: y * b, width: w * b, height: h * b)
}

// MARK: - SDK

public enum AtikSDK {
    public static var version: Int { Int(ArtemisDLLVersion()) }

    /// Cameras on USB. The SDK finds a camera that was just plugged in after a moment, so an empty list is
    /// retried for up to two seconds.
    public static func devices(retry: Bool = true) -> [DeviceInfo] {
        for attempt in 0..<(retry ? 7 : 1) {
            _ = ArtemisRefreshDevicesCount()
            var out: [DeviceInfo] = []
            for i in 0..<Int(ArtemisDeviceCount()) where ArtemisDevicePresent(Int32(i)) != 0 && ArtemisDeviceIsCamera(Int32(i)) != 0 {
                var name = [CChar](repeating: 0, count: 128), serial = [CChar](repeating: 0, count: 128)
                _ = ArtemisDeviceName(Int32(i), &name)
                _ = ArtemisDeviceSerial(Int32(i), &serial)
                out.append(DeviceInfo(index: i, name: String(cString: name).trimmingCharacters(in: .whitespaces),
                                      serial: String(cString: serial).trimmingCharacters(in: .whitespaces), driver: .atik))
            }
            if !out.isEmpty || attempt == 6 { return out }
            Thread.sleep(forTimeInterval: 0.3)
        }
        return []
    }

    public static func shutdown() { ArtemisShutdown() }
}

private func cString<T>(_ tuple: T) -> String {
    withUnsafeBytes(of: tuple) { raw in
        String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }
}

public final class AtikSDKCamera: CameraBackend {
    var handle: ArtemisHandle?
    public private(set) var properties = CameraProperties()
    private var setpoint: Double?
    var cameraFlags = 0, ccdFlags = 0
    var hotPixelRemoval = false, preview = false      // the SDK has no getter for these; the app sets both at connect
    private var expStart = Date(), expKind = FrameKind.light, expLength = 0.0
    private var sdkMaxBin = 1, expBin = 1, softBin = 1
    private let canceled = CancelFlag()
    // 8-bit download (flag 256), the external trigger (flag 2) and GPIO (flag 64). The SDK has no getter for the
    // GPIO direction, so the app keeps what it last set.
    var eightBit = false
    private var trigger = TriggerSetup(), armed = false, sdkTriggerOn = false
    private var exposureTrigger: String?
    var gpioDirection = 0

    public func cancel() { canceled.set() }

    public init(device: DeviceInfo) throws {
        // The index comes from a scan and can have shifted since: find this camera's serial in the SDK's list now.
        var index = device.index
        if !device.serial.isEmpty {
            _ = ArtemisRefreshDevicesCount()
            var found: Int?
            for i in 0..<Int(ArtemisDeviceCount()) where ArtemisDevicePresent(Int32(i)) != 0 && ArtemisDeviceIsCamera(Int32(i)) != 0 {
                var sn = [CChar](repeating: 0, count: 128)
                _ = ArtemisDeviceSerial(Int32(i), &sn)
                if String(cString: sn).trimmingCharacters(in: .whitespaces) == device.serial { found = i; break }
            }
            guard let f = found else { throw CameraError("\(device.name) \(device.serial) is not in the SDK's list of cameras. Plug it in again.") }
            index = f
        }
        guard let h = ArtemisConnect(Int32(index)) else { throw CameraError("could not connect to \(device.name)") }
        handle = h
        var p = ARTEMISPROPERTIES()
        try check(ArtemisProperties(h, &p), "properties")
        var serial: UnsafePointer<CChar>?
        let sn = ArtemisCameraSerialEx(h, &serial) == 0 && serial != nil ? String(cString: serial!) : device.serial
        properties = CameraProperties(model: cString(p.Description), manufacturer: cString(p.Manufacturer), serial: sn,
                                      width: Int(p.nPixelsX), height: Int(p.nPixelsY),
                                      pixelX: Double(p.PixelMicronsX), pixelY: Double(p.PixelMicronsY),
                                      sdkVersion: AtikSDK.version)
        let want = device.serial
        // The two SDK calls may format the serial differently ("31" vs "Apx26 31"): compare whole tokens, so
        // that serial 31 never accepts a camera with serial 131.
        func tokens(_ s: String) -> Set<String> {
            Set(s.uppercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        }
        let (a, b) = (tokens(sn), tokens(want))
        if !want.isEmpty, !sn.isEmpty, a != b, !a.isSuperset(of: b), !b.isSuperset(of: a) {
            _ = ArtemisDisconnect(h); handle = nil
            throw CameraError("Connected to a camera with serial \(sn), but this tab is for serial \(want). It was closed again.")
        }
        cameraFlags = Int(p.cameraflags); ccdFlags = Int(p.ccdflags)
        properties.hasShutter = cameraFlags & 16 != 0
        var mx: Int32 = 0, my: Int32 = 0
        if ArtemisGetMaxBin(h, &mx, &my) == 0 { sdkMaxBin = max(1, Int(min(mx, my))) }
        properties.maxBin = min(max(sdkMaxBin, 4), 8)
        _ = ArtemisSetPreview(h, false)
        _ = ArtemisHotPixelAutoRemoval(h, false)
    }

    deinit { close() }

    public func close() {
        if let h = handle { _ = ArtemisDisconnect(h); handle = nil }
    }

    func h() throws -> ArtemisHandle {
        guard let h = handle else { throw CameraError("camera not connected") }
        return h
    }

    // Cooling. Temperatures and setpoints pass in hundredths of a degree C.

    public func cooling() throws -> CoolingInfo {
        let h = try h()
        var flags: Int32 = 0, level: Int32 = 0, lo: Int32 = 0, hi: Int32 = 0, sp: Int32 = 0
        try check(ArtemisCoolingInfo(h, &flags, &level, &lo, &hi, &sp), "cooling info")
        // A camera without a cooler (bit 0) may have no temperature sensor either, which does not mean it is gone.
        var t: Int32 = 0
        let read = ArtemisTemperatureSensorInfo(h, 1, &t)
        if flags & 1 != 0 { try check(read, "temperature") }
        // After a reconnect with the cooler on, the target comes from the camera, for the frames' headers.
        if flags & 0x40 != 0, flags & 0x20 == 0, sp != 0 { setpoint = Double(sp) / 100 }
        return CoolingInfo(temperature: read == 0 ? Double(t) / 100 : nil, on: flags & 0x40 != 0, warming: flags & 0x20 != 0,
                           power: hi > 0 ? Double(level) / Double(hi) : nil, canSetpoint: flags & 0x10 != 0,
                           setpoint: setpoint,
                           flags: Int(flags), level: Int(level), minLevel: Int(lo), maxLevel: Int(hi))
    }

    public func setCooling(_ celsius: Double) throws {
        // The SDK reports no temperature limits (the levels in ArtemisCoolingInfo are power), so keep to a sane range.
        let t = min(max(celsius, -50), 30)
        try check(ArtemisSetCooling(try h(), Int32((t * 100).rounded())), "set cooling")
        setpoint = t
    }

    public func warmUp() throws {
        try check(ArtemisCoolerWarmUp(try h()), "warm up")
        setpoint = nil
    }

    // Camera-specific options (CMOS gain, offset, readout speed): little-endian uint16 fields.

    func option(_ id: UInt16, length: Int = 16) throws -> [UInt8]? {
        let h = try h()
        guard ArtemisHasCameraSpecificOption(h, id) else { return nil }
        var buf = [UInt8](repeating: 0, count: length)
        var n: Int32 = 0
        try check(ArtemisCameraSpecificOptionGetData(h, id, &buf, Int32(length), &n), "read option \(id)")
        return Array(buf.prefix(Int(n)))
    }

    func setOption(_ id: UInt16, _ value: UInt16) throws {
        var b: [UInt8] = [UInt8(value & 0xFF), UInt8(value >> 8)]
        try check(ArtemisCameraSpecificOptionSetData(try h(), id, &b, 2), "set option \(id)")
    }

    func u16(_ b: [UInt8], _ i: Int) -> Int { i + 1 < b.count ? Int(b[i]) | Int(b[i + 1]) << 8 : 0 }

    public func gainState() throws -> GainState? {
        guard let mode = try option(1), let g = try option(5), let o = try option(6) else { return nil }
        var s = GainState(mode: GainMode(code: u16(mode, 0)), gain: u16(g, 4), gainMin: u16(g, 0), gainMax: u16(g, 2),
                          offset: u16(o, 4), offsetMin: u16(o, 0), offsetMax: u16(o, 2))
        for (m, id) in [(GainMode.low, UInt16(2)), (.medium, 3), (.high, 4)] {
            if let p = try option(id) { s.presets[m] = (u16(p, 1), u16(p, 3)) }      // flag byte, gain, offset
        }
        return s
    }

    public func setPreset(_ mode: GainMode) throws { try setOption(1, mode.code) }

    public func setGain(_ gain: Int, offset: Int) throws {
        try setOption(1, 0)
        try setOption(5, UInt16(clamping: gain))
        try setOption(6, UInt16(clamping: offset))
    }

    public func readoutSpeed() throws -> ReadoutSpeed? {
        guard let b = try option(14) else { return nil }
        return ReadoutSpeed(rawValue: u16(b, 0))
    }

    public func setReadoutSpeed(_ speed: ReadoutSpeed) throws { try setOption(14, UInt16(speed.rawValue)) }

    // Exposure: begin, poll until ready, finish.

    public func begin(exposure: Double, kind: FrameKind, bin: Int, subframe: Subframe?) throws {
        let h = try h()
        canceled.clear()
        var waited = 0
        while ArtemisCameraState(h) != 0 && waited < 300 {
            if canceled.isSet { throw CameraError("canceled") }
            Thread.sleep(forTimeInterval: 0.05); waited += 1
        }
        if canceled.isSet { throw CameraError("canceled") }
        if ArtemisCameraState(h) != 0 { throw CameraError("the camera is still busy with the last exposure after 15 s. Stop, wait a moment and try again, or unplug and replug it") }
        // Binning the SDK refuses, or reports beyond its maximum, is done in the app when the frame arrives.
        let b = max(1, bin)
        expBin = b
        if b > 1, b <= sdkMaxBin, ArtemisBin(h, Int32(b), Int32(b)) == 0 { softBin = 1 } else {
            try check(ArtemisBin(h, 1, 1), "binning")
            softBin = b
        }
        let s = subframe ?? Subframe(x: 0, y: 0, width: properties.width, height: properties.height)
        try check(ArtemisSubframe(h, Int32(s.x), Int32(s.y), Int32(s.width), Int32(s.height)), "subframe")
        // A camera without a shutter (the Apx series) refuses dark mode with "invalid function" (5).
        let dm = ArtemisSetDarkMode(h, kind.closed)
        if dm != 0 && dm != 5 { try check(dm, "dark mode") }
        expStart = Date(); expKind = kind; expLength = exposure
        // The SDK has one external trigger. A manual trigger is not offered: the camera has no software trigger.
        let wait = trigger.source == .external && cameraFlags & 2 != 0
        if wait != sdkTriggerOn { try check(ArtemisTriggeredExposure(h, wait), "trigger mode"); sdkTriggerOn = wait }
        armed = wait
        exposureTrigger = wait ? trigger.summary : nil
        do { try check(ArtemisStartExposure(h, Float(max(exposure, 0.0001))), "start exposure") }
        catch { armed = false; if sdkTriggerOn { _ = ArtemisTriggeredExposure(h, false); sdkTriggerOn = false }; throw error }
    }

    public func setTrigger(_ t: TriggerSetup) throws {
        guard t.source != .manual else { throw CameraError("this camera has no software trigger") }
        guard t.source == .software || cameraFlags & 2 != 0 else { throw CameraError("this camera has no external trigger input") }
        trigger = t
    }

    /// Selects 8-bit or 16-bit frames (the camera's flag for 8-bit download, 256, says whether it can).
    public func setBitDepth(_ bits: Int) throws {
        guard bits == 8 || bits == 16 else { throw CameraError("\(bits)-bit frames are not available") }
        guard bits == 16 || cameraFlags & 256 != 0 else { throw CameraError("this camera has no 8-bit mode") }
        try check(ArtemisEightBitMode(try h(), bits == 8), "8-bit mode")
        eightBit = bits == 8
    }

    public func gpioState() throws -> GpioState? {
        guard cameraFlags & 64 != 0 else { return nil }
        var n: Int32 = 0, v: Int32 = 0
        try check(ArtemisGetGpioInformation(try h(), &n, &v), "GPIO")
        return n > 0 ? GpioState(lines: Int(n), direction: gpioDirection, values: Int(v)) : nil
    }

    public func setGpioDirection(_ mask: Int) throws {
        try check(ArtemisSetGpioDirection(try h(), Int32(mask)), "GPIO direction")
        gpioDirection = mask
    }

    public func setGpioValues(_ mask: Int) throws { try check(ArtemisSetGpioValues(try h(), Int32(mask)), "GPIO values") }

    public func poll() -> ExposureProgress {
        guard let h = handle else { return ExposureProgress(phase: .error) }
        let phase: ExposurePhase
        switch ArtemisCameraState(h) {
        case 0: phase = .idle
        case 1: phase = .waiting
        case 2: phase = .exposing
        case 3: phase = .reading
        case 4: phase = .downloading
        case 5: phase = .flushing
        default: phase = .error
        }
        let ready = ArtemisImageReady(h) != 0
        // Armed, the camera is idle or waiting until the trigger arrives, then it exposes.
        let waiting = armed && !ready && (phase == .idle || phase == .waiting) && !canceled.isSet
        return ExposureProgress(ready: ready, phase: phase,
                                remaining: Double(ArtemisExposureTimeRemaining(h)), download: Int(ArtemisDownloadPercent(h)),
                                awaitingTrigger: waiting)
    }

    public func abort() {
        guard let h = handle else { return }
        _ = ArtemisAbortExposure(h)
        // The SDK cannot interrupt a download. Wait for the camera to go idle (at most 5 s, so closing stays bounded),
        // so that nothing touches it mid-transfer and the next exposure starts from a clean state. The caller's
        // frame is already discarded; Stop does not wait for this, it runs on the camera queue.
        var waited = 0
        while ArtemisCameraState(h) != 0 && waited < 250 { Thread.sleep(forTimeInterval: 0.02); waited += 1 }
        armed = false
        if sdkTriggerOn { _ = ArtemisTriggeredExposure(h, false); sdkTriggerOn = false }
    }

    public func finish() throws -> Frame {
        let h = try h()
        if ArtemisImageFailed(h) != 0 { throw CameraError("the camera reports that the image failed") }
        var x: Int32 = 0, y: Int32 = 0, w: Int32 = 0, ht: Int32 = 0, bx: Int32 = 0, by: Int32 = 0
        try check(ArtemisGetImageData(h, &x, &y, &w, &ht, &bx, &by), "image data")
        guard let ptr = ArtemisImageBuffer(h), w > 0, ht > 0 else { throw CameraError("empty image buffer") }
        let n = Int(w) * Int(ht)
        // In 8-bit mode the buffer holds one byte per pixel. The counts stay 0 to 255 and the frame says so.
        var pixels = eightBit ? UnsafeBufferPointer(start: ptr.assumingMemoryBound(to: UInt8.self), count: n).map { UInt16($0) }
                              : Array(UnsafeBufferPointer(start: ptr.assumingMemoryBound(to: UInt16.self), count: n))
        var (fw, fh, fbx, fby) = (Int(w), Int(ht), Int(bx), Int(by))
        // An SDK that accepted a binning but sent the frame unbinned is binned here as well.
        let k = softBin > 1 ? softBin : (expBin > 1 && fbx <= 1 && fby <= 1 ? expBin : 1)
        if k > 1 {
            let r = averageBin(pixels, width: fw, height: fh, k: k)
            (pixels, fw, fh, fbx, fby) = (r.pixels, r.width, r.height, k, k)
        }
        var f = Frame(pixels: pixels, width: fw, height: fh, x: Int(x), y: Int(y), binX: fbx, binY: fby)
        f.exposure = Double(ArtemisLastExposureDuration(h))
        if f.exposure <= 0 { f.exposure = expLength }
        f.start = expStart
        f.kind = expKind
        f.camera = properties
        f.setpoint = setpoint
        if eightBit { f.bitDepth = 8; f.pixelFormat = "8-bit" }
        f.trigger = exposureTrigger
        armed = false
        return f
    }
}
