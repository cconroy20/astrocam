import Foundation
import CAtik

// The camera layer. `AtikSDKCamera` calls Atik's Artemis C library; `SimulatedCamera` draws a star field for
// working without a camera. Neither is thread-safe: the app makes every call on one serial queue.
//
// Units and data layouts follow the INDI Atik driver (indi-atik/atik_ccd.cpp) and were checked on an Apx26
// (serial 31) on 2026-12-29: temperatures in hundredths of a degree C, gain and offset through
// camera-specific options, image sizes reported after binning.

public struct AtikError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

let errorNames = ["OK", "invalid parameter", "not connected", "not implemented", "no response",
                  "invalid function", "not initialized", "operation failed", "invalid password"]

func check(_ code: Int32, _ what: String) throws {
    if code != 0 {
        let name = (0..<errorNames.count).contains(Int(code)) ? errorNames[Int(code)] : "error \(code)"
        throw AtikError("\(what): \(name)")
    }
}

public struct DeviceInfo: Identifiable, Hashable, Sendable {
    public let index: Int
    public let name: String
    public let serial: String
    public var id: String { "\(index)-\(serial)" }
}

public struct CameraProperties: Sendable {
    public var model = "", manufacturer = "", serial = ""
    public var width = 0, height = 0
    public var pixelX = 0.0, pixelY = 0.0
    public var sdkVersion = 0
}

public struct CoolingInfo: Sendable {
    public var temperature: Double?
    public var on = false, warming = false
    public var power: Double?            // fraction of maximum
    public var canSetpoint = false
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
    public init(ready: Bool = false, phase: ExposurePhase = .idle, remaining: Double = 0, download: Int = 0) {
        self.ready = ready; self.phase = phase; self.remaining = remaining; self.download = download
    }
}

public enum FrameKind: String, CaseIterable, Identifiable, Sendable {
    case light, dark, bias, flat
    public var id: String { rawValue }
    public var label: String { rawValue.capitalized }
    public var closed: Bool { self == .dark || self == .bias }
}

/// One image as read out, with what is needed for the FITS header.
public struct Frame: Sendable {
    public let pixels: [UInt16]
    public let width: Int, height: Int
    public let x: Int, y: Int, binX: Int, binY: Int     // subframe origin in unbinned pixels
    public var exposure = 0.0                            // seconds, as the camera reports it
    public var start = Date()
    public var kind: FrameKind = .light
    public var temperature: Double?
    public var setpoint: Double?
    public var gain: GainState?
    public var speed: ReadoutSpeed?
    public var camera = CameraProperties()
    /// The values as real numbers, when processing has made them fractional (background removal);
    /// `pixels` then holds the same values rounded, for statistics and measurement.
    public var real: [Float]?

    public init(pixels: [UInt16], width: Int, height: Int, x: Int = 0, y: Int = 0, binX: Int = 1, binY: Int = 1) {
        self.pixels = pixels; self.width = width; self.height = height; self.x = x; self.y = y; self.binX = binX; self.binY = binY
    }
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
                                      serial: String(cString: serial).trimmingCharacters(in: .whitespaces)))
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

    public init(device: DeviceInfo) throws {
        guard let h = ArtemisConnect(Int32(device.index)) else { throw AtikError("could not connect to \(device.name)") }
        handle = h
        var p = ARTEMISPROPERTIES()
        try check(ArtemisProperties(h, &p), "properties")
        var serial: UnsafePointer<CChar>?
        let sn = ArtemisCameraSerialEx(h, &serial) == 0 && serial != nil ? String(cString: serial!) : device.serial
        properties = CameraProperties(model: cString(p.Description), manufacturer: cString(p.Manufacturer), serial: sn,
                                      width: Int(p.nPixelsX), height: Int(p.nPixelsY),
                                      pixelX: Double(p.PixelMicronsX), pixelY: Double(p.PixelMicronsY),
                                      sdkVersion: AtikSDK.version)
        cameraFlags = Int(p.cameraflags); ccdFlags = Int(p.ccdflags)
        _ = ArtemisSetPreview(h, false)
        _ = ArtemisHotPixelAutoRemoval(h, false)
    }

    deinit { close() }

    public func close() {
        if let h = handle { _ = ArtemisDisconnect(h); handle = nil }
    }

    func h() throws -> ArtemisHandle {
        guard let h = handle else { throw AtikError("camera not connected") }
        return h
    }

    // Cooling. Temperatures and setpoints pass in hundredths of a degree C.

    public func cooling() throws -> CoolingInfo {
        let h = try h()
        var t: Int32 = 0
        try check(ArtemisTemperatureSensorInfo(h, 1, &t), "temperature")
        var flags: Int32 = 0, level: Int32 = 0, lo: Int32 = 0, hi: Int32 = 0, sp: Int32 = 0
        try check(ArtemisCoolingInfo(h, &flags, &level, &lo, &hi, &sp), "cooling info")
        return CoolingInfo(temperature: Double(t) / 100, on: flags & 0x40 != 0, warming: flags & 0x20 != 0,
                           power: hi > 0 ? Double(level) / Double(hi) : nil, canSetpoint: flags & 0x10 != 0,
                           flags: Int(flags), level: Int(level), minLevel: Int(lo), maxLevel: Int(hi))
    }

    public func setCooling(_ celsius: Double) throws {
        try check(ArtemisSetCooling(try h(), Int32((celsius * 100).rounded())), "set cooling")
        setpoint = celsius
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
        var waited = 0
        while ArtemisCameraState(h) != 0 && waited < 300 { Thread.sleep(forTimeInterval: 0.05); waited += 1 }
        try check(ArtemisBin(h, Int32(bin), Int32(bin)), "binning")
        let s = subframe ?? Subframe(x: 0, y: 0, width: properties.width, height: properties.height)
        try check(ArtemisSubframe(h, Int32(s.x), Int32(s.y), Int32(s.width), Int32(s.height)), "subframe")
        // A camera without a shutter (the Apx series) refuses dark mode with "invalid function" (5).
        let dm = ArtemisSetDarkMode(h, kind.closed)
        if dm != 0 && dm != 5 { try check(dm, "dark mode") }
        expStart = Date(); expKind = kind; expLength = exposure
        try check(ArtemisStartExposure(h, Float(max(exposure, 0.0001))), "start exposure")
    }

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
        return ExposureProgress(ready: ArtemisImageReady(h) != 0, phase: phase,
                                remaining: Double(ArtemisExposureTimeRemaining(h)), download: Int(ArtemisDownloadPercent(h)))
    }

    public func abort() { if let h = handle { _ = ArtemisAbortExposure(h) } }

    public func finish() throws -> Frame {
        let h = try h()
        if ArtemisImageFailed(h) != 0 { throw AtikError("the camera reports that the image failed") }
        var x: Int32 = 0, y: Int32 = 0, w: Int32 = 0, ht: Int32 = 0, bx: Int32 = 0, by: Int32 = 0
        try check(ArtemisGetImageData(h, &x, &y, &w, &ht, &bx, &by), "image data")
        guard let ptr = ArtemisImageBuffer(h), w > 0, ht > 0 else { throw AtikError("empty image buffer") }
        let n = Int(w) * Int(ht)
        let pixels = Array(UnsafeBufferPointer(start: ptr.assumingMemoryBound(to: UInt16.self), count: n))
        var f = Frame(pixels: pixels, width: Int(w), height: Int(ht), x: Int(x), y: Int(y), binX: Int(bx), binY: Int(by))
        f.exposure = Double(ArtemisLastExposureDuration(h))
        if f.exposure <= 0 { f.exposure = expLength }
        f.start = expStart
        f.kind = expKind
        f.camera = properties
        f.setpoint = setpoint
        return f
    }
}
