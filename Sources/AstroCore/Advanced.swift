import Foundation
import CAtik
import CASI

// The camera's full set of settings: capability flags from ArtemisProperties and ArtemisCoolingInfo,
// the camera-specific option table (enum CameraSpecificOptionsIDs in AtikDefs.h) and the SDK switches
// (preview, hot-pixel removal, continuous exposing, CCD processing, window heater, fixed cooler power).

public struct Capabilities: Sendable {
    public var cameraFlags = 0, ccdFlags = 0, coolingFlags = 0
    public var color = false
    public var continuousSupported = false
    public var fastMode = false
    /// Which controls the camera has. The Atik cameras have cooling, gain presets, a readout speed and the option
    /// table; the Chameleon has gain in dB, black level, pixel formats, binning and a frame-rate limit.
    public var driver: CameraDriver = .atik
    public var hasCooling = true, hasPresets = true, hasReadoutSpeed = true, hasAdvanced = true
    public var chameleon: ChameleonCaps?
    public var zwo: ZWOCaps?
    /// The triggers the camera takes, nil when it has no trigger input.
    public var trigger: TriggerCaps?
    /// The output lines of a GenICam camera, nil when it has none.
    public var strobe: StrobeCaps?
    /// The pixel depths the camera sends, e.g. [16, 8]; one entry means no choice.
    public var bitDepths: [Int] = [16]
    /// Number of general-purpose I/O lines, 0 when the camera has none.
    public var gpioLines = 0
    public var moravian: MoravianCaps?

    public static let cameraFlagNames: [(Int, String)] = [
        (1, "readout FIFO"), (2, "external trigger"), (4, "preview mode"), (8, "subsampled readout"),
        (16, "mechanical shutter"), (32, "guide port"), (64, "GPIO"), (128, "window heater"),
        (256, "8-bit download"), (512, "overlapped exposures"), (1024, "internal filter wheel"),
    ]
    public static let coolingFlagNames: [(Int, String)] = [
        (1, "has cooling"), (2, "controllable"), (4, "on/off control"), (8, "fixed power control"),
        (16, "setpoint control"),
    ]
    public var cameraList: [(String, Bool)] { Self.cameraFlagNames.map { ($0.1, cameraFlags & $0.0 != 0) } }
    public var coolingList: [(String, Bool)] { Self.coolingFlagNames.map { ($0.1, coolingFlags & $0.0 != 0) } }
    public var hasShutter: Bool { cameraFlags & 16 != 0 }
    public var hasWindowHeater: Bool { cameraFlags & 128 != 0 }
    public var hasPreview: Bool { cameraFlags & 4 != 0 }
}

/// One entry of the camera-specific option table.
public struct OptionInfo: Identifiable, Sendable {
    public let id: UInt16
    public let name: String
    public let note: String
    public let bytes: [UInt8]
    /// Settable here as one 16-bit value. Gain, offset and readout speed have their own controls.
    public let editable: Bool
    public let handledElsewhere: Bool

    public var hex: String { bytes.map { String(format: "%02x", $0) }.joined(separator: " ") }
    public var words: [Int] { stride(from: 0, to: bytes.count - 1, by: 2).map { Int(bytes[$0]) | Int(bytes[$0 + 1]) << 8 } }
    /// A readable form: versions as dotted words, single words as numbers, the rest as hex.
    public var display: String {
        if id == 200 || id == 201 { return words.map(String.init).joined(separator: ".") }
        if [2, 3, 4].contains(id), bytes.count >= 5 {
            return "gain \(Int(bytes[1]) | Int(bytes[2]) << 8), offset \(Int(bytes[3]) | Int(bytes[4]) << 8)"
        }
        if [5, 6].contains(id), words.count >= 3 { return "\(words[2])  (range \(words[0])–\(words[1]))" }
        if bytes.count == 2 { return String(words[0]) }
        if bytes.count == 1 { return String(bytes[0]) }
        return hex
    }
}

public let optionTable: [(id: UInt16, name: String, note: String, editable: Bool, elsewhere: Bool)] = [
    (1, "GOPresetMode", "gain mode: 0 custom, 1 low, 2 medium, 3 high", false, true),
    (2, "GOPresetLow", "low preset", false, true),
    (3, "GOPresetMed", "medium preset", false, true),
    (4, "GOPresetHigh", "high preset", false, true),
    (5, "GOCustomGain", "custom gain", false, true),
    (6, "GOCustomOffset", "custom offset", false, true),
    // The options Atik documents for Apx cameras. Options for other lines (EvenIllumination and PadData for
    // Horizon, BitSendMode for ACIS, 16BitMode for ChemiMOS, ReadoutModeTE and ADC1OffsetTE for TE) are left out.
    (12, "EvenIllumination", "0 off, 1 on: evens out the illumination across the frame (Horizon cameras)", true, false),
    (13, "PadData", "0 off, 1 on: pads the frame data (Horizon cameras)", true, false),
    (14, "ExposureSpeed", "0 power save, 1 normal, 2 fast", false, true),
    (15, "BitSendMode", "how the camera sends bits (ACIS cameras); shown, not set here", false, false),
    (18, "16BitMode", "0 off, 1 on: 16-bit conversion (ChemiMOS cameras)", true, false),
    (20, "ReadoutModeTE", "0 lowest noise, 1 low noise, 2 preview (TE series)", true, false),
    (88, "ADC1OffsetTE", "converter offset (TE series); shown, not set here", false, false),
    (200, "FX3Version", "USB controller firmware", false, false),
    (201, "FPGAVersion", "FPGA firmware", false, false),
]

public struct AdvancedState: Sendable {
    public var options: [OptionInfo] = []
    public var preview = false
    public var hotPixelRemoval = false
    public var continuous: Bool?
    public var processing: Int?                 // bit 1 linearize, bit 2 venetian-blind correction (CCDs)
    public var windowHeater: Int?               // 0–255
    public var darkMode: Bool?
    public var zwo: ZWOState?
    public var moravian: MoravianState?
    public var gige: GigEState?
    /// The writable GenICam features the camera has that the app has no named control for, with their values.
    public var features: [CameraFeature] = []
    /// The camera's stored settings: the set that loads at power-up. Empty when the camera has none.
    public var userSetDefault: String?
}

/// A GigE Vision camera's stream: the packet size and delay in use, and what the stream has lost since it started.
public struct GigEState: Sendable {
    public var packetSize = 0, packetDelayNs = 0
    public var address = ""
    public var resent: UInt64 = 0, missing: UInt64 = 0, failed: UInt64 = 0
}

public enum AdvancedSetting: Sendable {
    case preview(Bool)
    case hotPixelRemoval(Bool)
    case continuous(Bool)
    case processing(Int)
    case windowHeater(Int)
    case coolerPower(Int)                       // fixed cooler power, from ArtemisCoolingInfo's min to max
    case option(UInt16, UInt16)
    // ZWO ASI cameras
    case zwoBandwidth(Int)                      // USB bandwidth, percent
    case zwoHighSpeed(Bool)
    case zwoHardwareBin(Bool)
    case zwoFlip(Int)                           // 0 none, 1 horizontal, 2 vertical, 3 both
    case zwoAntiDew(Bool)
    /// Any other writable control in the SDK's table, by control type and value.
    case zwoControl(Int, Int)
    case moravian(MoravianSetting)
    // GigE Vision cameras
    case gigePacketSize(Int)                    // bytes; 0 negotiates the largest the path carries
    case gigePacketDelay(Int)                   // inter-packet delay, nanoseconds
    /// A GenICam feature listed in `AdvancedState.features`, by name.
    case feature(String, FeatureValue)
    /// Writes the camera's current settings to one of its stored sets (UserSetSave).
    case userSetSave(String)
    /// The stored set the camera loads at power-up (UserSetDefault).
    case userSetDefault(String)
}

extension AtikSDKCamera {
    public func capabilities() -> Capabilities {
        var c = Capabilities(cameraFlags: cameraFlags, ccdFlags: ccdFlags)
        guard let h = handle else { return c }
        var flags: Int32 = 0, l: Int32 = 0, lo: Int32 = 0, hi: Int32 = 0, sp: Int32 = 0
        if ArtemisCoolingInfo(h, &flags, &l, &lo, &hi, &sp) == 0 { c.coolingFlags = Int(flags) }
        var type = ARTEMIS_COLOUR_UNKNOWN
        var a: Int32 = 0, b: Int32 = 0, d: Int32 = 0, e: Int32 = 0
        if ArtemisColourProperties(h, &type, &a, &b, &d, &e) == 0 { c.color = type == ARTEMIS_COLOUR_RGGB }
        c.continuousSupported = ArtemisContinuousExposingModeSupported(h) != 0
        c.fastMode = ArtemisHasFastMode(h) != 0
        if cameraFlags & 2 != 0 { var t = TriggerCaps(); t.external = true; c.trigger = t }
        if cameraFlags & 256 != 0 { c.bitDepths = [16, 8] }
        c.gpioLines = (try? gpioState())?.lines ?? 0
        return c
    }

    public func advanced() -> AdvancedState {
        var s = AdvancedState(preview: preview, hotPixelRemoval: hotPixelRemoval)
        guard let h = handle else { return s }
        for o in optionTable {
            if let b = try? option(o.id, length: 32) {
                s.options.append(OptionInfo(id: o.id, name: o.name, note: o.note, bytes: b, editable: o.editable, handledElsewhere: o.elsewhere))
            }
        }
        if ArtemisContinuousExposingModeSupported(h) != 0 { s.continuous = ArtemisGetContinuousExposingMode(h) != 0 }
        let p = ArtemisGetProcessing(h)
        if p >= 0 && !ArtemisHasCameraSpecificOption(h, 1) { s.processing = Int(p) }   // CCDs; CMOS cameras have gain options
        if cameraFlags & 128 != 0 {
            var w: Int32 = 0
            if ArtemisGetWindowHeaterPower(h, &w) == 0 { s.windowHeater = Int(w) }
        }
        s.darkMode = ArtemisGetDarkMode(h) != 0
        return s
    }

    public func set(_ setting: AdvancedSetting) throws {
        let h = try h()
        switch setting {
        case .preview(let on):
            try check(ArtemisSetPreview(h, on), "preview mode"); preview = on
        case .hotPixelRemoval(let on):
            try check(ArtemisHotPixelAutoRemoval(h, on), "hot-pixel removal"); hotPixelRemoval = on
        case .continuous(let on):
            try check(ArtemisSetContinuousExposingMode(h, on), "continuous exposing")
        case .processing(let v):
            try check(ArtemisSetProcessing(h, Int32(v)), "processing")
        case .windowHeater(let v):
            try check(ArtemisSetWindowHeaterPower(h, Int32(max(0, min(255, v)))), "window heater")
        case .coolerPower(let v):
            try check(ArtemisSetCoolingPower(h, Int32(v)), "cooler power")
        case .option(let id, let v):
            try setOption(id, v)
        default:
            throw CameraError("not available on this camera")
        }
    }
}

extension SimulatedCamera {
    public func capabilities() -> Capabilities {
        var c = Capabilities(cameraFlags: 1 | 2 | 4 | 8 | 64 | 256, ccdFlags: 0, coolingFlags: 0x1f, color: false, continuousSupported: false, driver: .sim)
        c.bitDepths = [16, 8]
        var t = TriggerCaps(); t.manual = true; t.external = true
        if simCham {
            c.hasCooling = false; c.hasPresets = false; c.hasReadoutSpeed = false; c.hasAdvanced = false; c.bitDepths = [16]
            t.modes = [(.edge, .high), (.edge, .low), (.level, .high), (.level, .low)]
            t.lines = ["Line0", "Line2", "Line3"]; t.delayRange = 0...2_000_000
            var k = ChameleonCaps()
            k.gainMin = 0; k.gainMax = 48; k.blackMin = 0; k.blackMax = 12.5; k.gammaMin = 0.5; k.gammaMax = 4
            k.pixelFormats = ["Mono8", "Mono12p", "Mono16"]; k.maxBin = 2; k.frameRateMin = 1; k.frameRateMax = 60
            k.hasReverse = true; k.hasTemperature = true; k.maxDecimation = 2; k.hasLUT = true
            k.userSets = ["Default", "UserSet1", "UserSet2"]
            c.chameleon = k
            var o = StrobeCaps()
            o.lines = ["Line1", "Line2"]; o.sources = ["ExposureActive", "FrameTriggerWait"]; o.hasInverter = true
            o.delayRange = 0...1_000_000; o.durationRange = 0...1_000_000
            c.strobe = o
        } else if simZWO {
            t.modes = [(.edge, .high), (.edge, .low), (.level, .high), (.level, .low)]; t.output = true
            c.hasAdvanced = false
            var z = ZWOCaps()
            z.bandwidthMin = 40; z.bandwidthMax = 100; z.hasHighSpeed = true; z.hasHardwareBin = true; z.hasFlip = true; z.hasAntiDew = true
            z.bins = [1, 2, 3, 4]
            z.controls = [
                ZWOControl(type: Int(ASI_FAN_ON.c), name: "FanOn", detail: "Switch the camera fan on or off", min: 0, max: 1, def: 0),
                ZWOControl(type: Int(ASI_FAN_ADJUST.c), name: "FanAdjust", detail: "Fan speed", min: 0, max: 10, def: 5),
                ZWOControl(type: Int(ASI_PWRLED_BRIGNT.c), name: "PwrLedBrightness", detail: "Brightness of the power LED", min: 0, max: 5, def: 5),
                ZWOControl(type: Int(ASI_USBHUB_RESET.c), name: "UsbHubReset", detail: "Reset the camera's USB hub", min: 0, max: 1, def: 0),
                ZWOControl(type: Int(ASI_GAMMA.c), name: "Gamma", detail: "Gamma of the video output", min: 1, max: 100, def: 50),
            ]
            z.bitDepths = [16, 8]
            z.trigger = t
            c.zwo = z
        } else {
            c.gpioLines = simGpio.lines
        }
        c.trigger = t
        return c
    }

    public func advanced() -> AdvancedState {
        let w: (Int) -> [UInt8] = { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        var s = AdvancedState(preview: simPreview, hotPixelRemoval: simHotPixels, darkMode: false)
        if simZWO { var z = simZWOState; z.controls = simControls; s.zwo = z; return s }
        if simCham {
            func f(_ id: String, _ label: String, _ group: String, _ kind: CameraFeature.Kind, _ v: FeatureValue, unit: String = "", scale: Double = 1) -> CameraFeature {
                var x = CameraFeature(id: id, label: label, group: group, help: "Simulated \(label.lowercased()).", kind: kind, value: simFeatures[id] ?? v, unit: unit, scale: scale)
                x.remember = id != "TestPattern"
                return x
            }
            s.features = [
                f("DeviceLinkThroughputLimit", "Link limit", "Link", .integer(min: 1_000_000, max: 380_000_000), .number(380_000_000), unit: "MB/s", scale: 1e6),
                f("BlackLevelClampingEnable", "Black level clamp", "Image processing", .toggle, .flag(true)),
                f("pgrDefectPixelCorrectionEnable", "Defect pixel correction", "Image processing", .toggle, .flag(true)),
                f("Sharpness", "Sharpness", "Image processing", .integer(min: 0, max: 4095), .number(1024)),
                f("TestPattern", "Test pattern", "Diagnostics", .choice(["Off", "GreyHorizontalRamp", "DiagonalRamp"]), .text("Off")),
            ]
            s.userSetDefault = simUserSetDefault
            return s
        }
        let g = (try? gainState()) ?? GainState()
        let values: [UInt16: [UInt8]] = [
            1: w(Int(g.mode.code)), 2: [1] + w(0) + w(200), 3: [1] + w(70) + w(400), 4: [1] + w(300) + w(1000),
            5: w(0) + w(420) + w(g.gain), 6: w(0) + w(4095) + w(g.offset), 12: w(simOptions[12] ?? 0),
            13: w(simOptions[13] ?? 0), 14: w(speed.rawValue), 200: w(2025) + w(1) + w(3001),
            201: w(2025) + w(11) + w(500),
        ]
        for o in optionTable { if let b = values[o.id] {
            s.options.append(OptionInfo(id: o.id, name: o.name, note: o.note, bytes: b, editable: o.editable, handledElsewhere: o.elsewhere))
        } }
        return s
    }

    public func set(_ setting: AdvancedSetting) throws {
        switch setting {
        case .preview(let on): simPreview = on
        case .hotPixelRemoval(let on): simHotPixels = on
        case .option(let id, let v): simOptions[id] = Int(v)
        case .zwoBandwidth(let v): simZWOState.bandwidth = v
        case .zwoHighSpeed(let v): simZWOState.highSpeed = v
        case .zwoHardwareBin(let v): simZWOState.hardwareBin = v
        case .zwoFlip(let v): simZWOState.flip = v
        case .zwoAntiDew(let v): simZWOState.antiDew = v
        case .zwoControl(let t, let v): simControls[t] = v
        case .coolerPower: break
        case .feature(let n, let v) where simCham: simFeatures[n] = v
        case .userSetSave where simCham: break
        case .userSetDefault(let n) where simCham: simUserSetDefault = n
        default: throw CameraError("not available on this camera")
        }
    }

    public func settings() throws -> CameraSettings? {
        guard simCham else { return nil }
        if simSettings.pixelFormat.isEmpty { simSettings.pixelFormat = "Mono16"; simSettings.blackLevel = 0; simSettings.gain = 0 }
        return simSettings
    }
    public func apply(_ s: CameraSettings) throws -> CameraSettings {
        guard simCham else { throw CameraError("this camera has no such settings") }
        simSettings = s; simSettings.loadUserSet = nil
        return simSettings
    }
    public func setStrobe(_ s: StrobeSetup) throws {
        guard simCham else { throw CameraError("this camera has no output line") }
        simStrobe = s
    }
}
