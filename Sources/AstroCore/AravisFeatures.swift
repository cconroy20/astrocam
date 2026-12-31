import Foundation
import CAravis

// The GenICam features of an Aravis camera beyond exposure, gain and the pixel format: hardware triggers, the
// exposure output line, stored settings and the writable features the panel lists by name. Each one exists only
// where the camera reports the feature, so a camera without it shows nothing.

extension AravisCamera {
    // MARK: - Enumerations

    /// The entries of an enumeration feature that the camera offers now.
    func entries(_ name: String) -> [String] {
        guard let c = cam, isFeature(name) else { return [] }
        var n: UInt32 = 0
        guard let list = gtry({ arv_camera_dup_available_enumerations_as_strings(c, name, &n, $0) }).flatMap({ $0 }) else { return [] }
        defer { g_free(UnsafeMutableRawPointer(mutating: list)) }
        return (0..<Int(n)).compactMap { list[$0].map { String(cString: $0) } }
    }

    private static func numberedLess(_ a: String, _ b: String) -> Bool { a.compare(b, options: .numeric) == .orderedAscending }

    // MARK: - Triggers

    /// What starts an exposure, from the TriggerSource, TriggerActivation and TriggerDelay features. Nil for a camera
    /// without a software trigger, which the single-exposure path needs.
    func readTriggerCaps() -> TriggerCaps? {
        guard canTrigger, let c = cam else { return nil }
        var t = TriggerCaps()
        t.manual = true
        let lines = entries("TriggerSource").filter { $0.hasPrefix("Line") || $0.hasPrefix("Input") }.sorted(by: Self.numberedLess)
        if !lines.isEmpty { t.external = true; t.lines = lines }
        let act = entries("TriggerActivation")
        var modes: [(type: TriggerType, polarity: TriggerPolarity)] = []
        if act.contains("RisingEdge") || act.contains("AnyEdge") { modes.append((.edge, .high)) }
        if act.contains("FallingEdge") || act.contains("AnyEdge") { modes.append((.edge, .low)) }
        if act.contains("LevelHigh") { modes.append((.level, .high)) }
        if act.contains("LevelLow") { modes.append((.level, .low)) }
        // FLIR cameras make a level trigger of an edge: ExposureMode TriggerWidth exposes from the active edge to the other.
        levelViaWidth = false
        if !act.contains("LevelHigh"), !act.contains("LevelLow"), entries("ExposureMode").contains("TriggerWidth") {
            if act.contains("RisingEdge") { modes.append((.level, .high)); levelViaWidth = true }
            if act.contains("FallingEdge") { modes.append((.level, .low)); levelViaWidth = true }
        }
        if t.external { t.modes = modes }
        if isFeature("TriggerDelay"), gtry({ arv_camera_get_float(c, "TriggerDelay", $0) }) != nil {
            var lo = 0.0, hi = 0.0
            if gtry({ arv_camera_get_float_bounds(c, "TriggerDelay", &lo, &hi, $0) }) != nil, hi > 0 { t.delayRange = max(0, lo)...hi }
        }
        return t
    }

    /// The trigger as the acquisition is armed with it. A button arms the camera as Software does.
    func armKey(_ t: TriggerSetup) -> TriggerSetup {
        t.source == .external ? t : TriggerSetup()
    }

    /// TriggerActivation for an edge or level and its polarity.
    private func activation(_ t: TriggerSetup) -> String {
        switch (t.type, t.polarity) {
        case (.edge, .high): return "RisingEdge"
        case (.edge, .low): return "FallingEdge"
        case (.level, .high): return entries("TriggerActivation").contains("LevelHigh") ? "LevelHigh" : "RisingEdge"
        case (.level, .low): return entries("TriggerActivation").contains("LevelLow") ? "LevelLow" : "FallingEdge"
        }
    }

    /// Puts the camera in trigger mode for the next acquisition: Software for a software or button start, the chosen
    /// line, activation and delay for an external one.
    func armTrigger() throws {
        guard canTrigger, let c = cam else { return }
        let t = trigger
        try gcall("trigger mode") { arv_camera_set_string(c, "TriggerMode", "On", $0) }
        if t.source != .external {
            try gcall("trigger source") { arv_camera_set_string(c, "TriggerSource", "Software", $0) }
            if widthActive { _ = gtry { arv_camera_set_string(c, "ExposureMode", "Timed", $0) }; widthActive = false }
        } else {
            let line = t.line.isEmpty ? (triggerCaps?.lines.first ?? "") : t.line
            guard !line.isEmpty else { throw CameraError("this camera has no external trigger input") }
            try gcall("trigger source") { arv_camera_set_string(c, "TriggerSource", line, $0) }
            if isFeature("TriggerActivation") {
                let a = activation(t)
                try gcall("trigger activation") { arv_camera_set_string(c, "TriggerActivation", a, $0) }
            }
            if levelViaWidth, isFeature("ExposureMode") {
                let mode = t.type == .level ? "TriggerWidth" : "Timed"
                try gcall("exposure mode") { arv_camera_set_string(c, "ExposureMode", mode, $0) }
                widthActive = t.type == .level
            }
            if triggerCaps?.delayRange != nil, isFeature("TriggerDelay") {
                if isFeature("TriggerDelayEnabled") {
                    try gcall("trigger delay") { arv_camera_set_boolean(c, "TriggerDelayEnabled", t.delay > 0 ? 1 : 0, $0) }
                }
                if t.delay > 0 { try gcall("trigger delay") { arv_camera_set_float(c, "TriggerDelay", t.delay, $0) } }
            }
        }
        armed = armKey(t)
    }

    public func setTrigger(_ t: TriggerSetup) throws {
        guard let k = triggerCaps else {
            if t.source == .software { return }
            throw CameraError("this camera has no trigger input")
        }
        guard k.sources.contains(t.source) else { throw CameraError("this camera does not take a \(t.source.label.lowercased()) trigger") }
        if t.source == .external, !k.modes.isEmpty, !k.modes.contains(where: { $0.type == t.type && $0.polarity == t.polarity }) {
            throw CameraError("this camera does not take a \(t.polarity.label(t.type).lowercased()) \(t.type.rawValue) trigger")
        }
        trigger = k.clamped(t)
    }

    public func sendSoftTrigger() throws {
        guard waitingForTrigger, trigger.source == .manual else { throw CameraError("the camera is not waiting for a button trigger") }
        waitingForTrigger = false
        do { try fire() } catch { waitingForTrigger = true; throw error }
    }

    // MARK: - Output line

    /// The lines that can be outputs and what they can show, found by looking at each line in turn. The line
    /// selected before is selected again afterward.
    func readStrobeCaps() -> StrobeCaps? {
        guard let c = cam, isFeature("LineSelector"), isFeature("LineMode") else { return nil }
        let before = string("LineSelector")
        defer { if let before { _ = gtry { arv_camera_set_string(c, "LineSelector", before, $0) } } }
        var k = StrobeCaps()
        var sources: [String] = []
        for line in entries("LineSelector") {
            guard gtry({ arv_camera_set_string(c, "LineSelector", line, $0) }) != nil, entries("LineMode").contains("Output") else { continue }
            k.lines.append(line)
            for s in entries("LineSource") where !sources.contains(s) { sources.append(s) }
            if isFeature("LineInverter") { k.hasInverter = true }
            var lo = 0.0, hi = 0.0
            if k.delayRange == nil, isFeature("StrobeDelay"), gtry({ arv_camera_get_float_bounds(c, "StrobeDelay", &lo, &hi, $0) }) != nil, hi > 0 { k.delayRange = max(0, lo)...hi }
            if k.durationRange == nil, isFeature("StrobeDuration"), gtry({ arv_camera_get_float_bounds(c, "StrobeDuration", &lo, &hi, $0) }) != nil, hi > 0 { k.durationRange = max(0, lo)...hi }
        }
        guard !k.lines.isEmpty else { return nil }
        k.lines.sort(by: Self.numberedLess)
        // A camera that lists no source for an input line still names the standard one on an output line.
        let preferred = ["ExposureActive", "FrameTriggerWait", "Timer1Active", "UserOutput0", "UserOutput1", "Counter1Active"]
        k.sources = sources.isEmpty ? ["ExposureActive"] : sources.filter { $0 != "Off" }.sorted { (preferred.firstIndex(of: $0) ?? 99, $0) < (preferred.firstIndex(of: $1) ?? 99, $1) }
        return k.sources.isEmpty ? nil : k
    }

    public func setStrobe(_ s: StrobeSetup) throws {
        guard let k = strobeCaps, let c = cam else { throw CameraError("this camera has no output line") }
        let s = s.clamped(k)
        try gcall("output line") { arv_camera_set_string(c, "LineSelector", s.line, $0) }
        if s.enabled {
            if string("LineMode") != "Output" { try gcall("line mode") { arv_camera_set_string(c, "LineMode", "Output", $0) } }
            if isFeature("LineSource") { try gcall("line source") { arv_camera_set_string(c, "LineSource", s.source, $0) } }
            if k.hasInverter, isFeature("LineInverter") { try gcall("line inverter") { arv_camera_set_boolean(c, "LineInverter", s.invert ? 1 : 0, $0) } }
            if isFeature("StrobeEnable") { try gcall("strobe") { arv_camera_set_boolean(c, "StrobeEnable", 1, $0) } }
            if k.delayRange != nil, isFeature("StrobeDelay") { try gcall("strobe delay") { arv_camera_set_float(c, "StrobeDelay", s.delay, $0) } }
            if k.durationRange != nil, s.duration > 0, isFeature("StrobeDuration") { try gcall("strobe duration") { arv_camera_set_float(c, "StrobeDuration", s.duration, $0) } }
        } else {
            if isFeature("StrobeEnable") { _ = gtry { arv_camera_set_boolean(c, "StrobeEnable", 0, $0) } }
            if entries("LineSource").contains("Off") { _ = gtry { arv_camera_set_string(c, "LineSource", "Off", $0) } }
        }
    }

    // MARK: - Features by name

    private enum Access { case toggle, number, choice }
    private struct Spec {
        var names: [String]
        var label: String, group: String, help: String
        var access: Access
        var unit = "", scale = 1.0
        var remember = true
    }

    /// The features the panel lists, in order. The first name the camera has is used (the SFNC name, then the vendor's).
    private static let specs: [Spec] = [
        Spec(names: ["DeviceLinkThroughputLimitMode"], label: "Limit link", group: "Link",
             help: "Limit the data rate on the link, to leave bandwidth for another camera on the same hub or switch.", access: .toggle),
        Spec(names: ["DeviceLinkThroughputLimit"], label: "Link limit", group: "Link",
             help: "The most data the camera sends each second. Lower it when two cameras share a USB or network link and frames drop. The camera's own maximum means no limit.",
             access: .number, unit: "MB/s", scale: 1e6),
        Spec(names: ["BlackLevelClampingEnable"], label: "Black level clamp", group: "Image processing",
             help: "Hold the black level of the sensor's dark pixels at the offset, so it does not drift with temperature or gain. Off lets the sensor's own level through.",
             access: .toggle),
        Spec(names: ["pgrDefectPixelCorrectionEnable", "DefectPixelCorrectionEnable", "DefectCorrectionMode"], label: "Defect pixel correction", group: "Image processing",
             help: "The camera replaces the pixels it knows are defective with the average of their neighbors. Switch it off for dark and flat frames that you will calibrate yourself.",
             access: .toggle),
        Spec(names: ["Sharpness"], label: "Sharpness", group: "Image processing",
             help: "The camera's own sharpening of the image. It changes the counts, so leave it at its neutral value for measurements.",
             access: .number),
        Spec(names: ["pgrHDRModeEnabled"], label: "HDR mode", group: "Image processing",
             help: "Take several exposures for each frame and merge them. The counts are no longer proportional to the light.",
             access: .toggle),
        Spec(names: ["SensorShutterMode"], label: "Shutter mode", group: "Sensor",
             help: "How the sensor starts and stops its exposure: rolling, global or global reset.", access: .choice),
        Spec(names: ["TestPattern", "TestImageSelector"], label: "Test pattern", group: "Diagnostics",
             help: "Send a pattern made in the camera instead of the sensor's image, to check the link and the file path. Switch it off before taking data.",
             access: .choice, remember: false),
    ]

    private func resolve(_ s: Spec) -> String? { s.names.first { isFeature($0) } }

    /// Whether an enumeration is a switch: it offers On and Off.
    private func isOnOff(_ name: String) -> Bool {
        let e = entries(name)
        return e.contains("On") && e.contains("Off")
    }

    private func numberBounds(_ name: String) -> (isInt: Bool, lo: Double, hi: Double)? {
        guard let c = cam else { return nil }
        var ilo: Int64 = 0, ihi: Int64 = 0
        if gtry({ arv_camera_get_integer_bounds(c, name, &ilo, &ihi, $0) }) != nil { return (true, Double(ilo), Double(ihi)) }
        var flo = 0.0, fhi = 0.0
        if gtry({ arv_camera_get_float_bounds(c, name, &flo, &fhi, $0) }) != nil { return (false, flo, fhi) }
        return nil
    }

    /// The listed features the camera has, with the values it holds.
    func readFeatures() -> [CameraFeature] {
        guard let c = cam, !dead else { return [] }
        var out: [CameraFeature] = []
        for s in Self.specs {
            guard let name = resolve(s) else { continue }
            var f = CameraFeature(id: name, label: s.label, group: s.group, help: s.help, kind: .toggle, value: .flag(false), unit: s.unit, scale: s.scale)
            f.remember = s.remember
            switch s.access {
            case .toggle:
                if isOnOff(name) { f.value = .flag(string(name) == "On") }
                else if let v = gtry({ arv_camera_get_boolean(c, name, $0) }) { f.value = .flag(v != 0) }
                else { continue }
            case .number:
                guard let b = numberBounds(name) else { continue }
                let v: Double = b.isInt ? Double(gtry { arv_camera_get_integer(c, name, $0) } ?? Int64(b.lo)) : (gtry { arv_camera_get_float(c, name, $0) } ?? b.lo)
                f.kind = b.isInt ? .integer(min: b.lo, max: b.hi) : .real(min: b.lo, max: b.hi)
                f.value = .number(v)
            case .choice:
                let e = entries(name)
                guard e.count > 1, let v = string(name) else { continue }
                f.kind = .choice(e); f.value = .text(v)
            }
            out.append(f)
        }
        return out
    }

    func setFeature(_ name: String, _ value: FeatureValue) throws {
        guard let c = cam, let s = Self.specs.first(where: { $0.names.contains(name) }), isFeature(name) else {
            throw CameraError("this camera has no such feature")
        }
        // An idle triggered acquisition is only kept for the next exposure: close it so the feature can change.
        if acquiring, triggered, !exposing, pending == nil, !waitingForTrigger { teardown() }
        if acquiring { throw CameraError("Stop the exposure to change \(s.label.lowercased()).") }
        switch (s.access, value) {
        case (.toggle, .flag(let on)):
            if isOnOff(name) { try gcall(s.label) { arv_camera_set_string(c, name, on ? "On" : "Off", $0) } }
            else { try gcall(s.label) { arv_camera_set_boolean(c, name, on ? 1 : 0, $0) } }
        case (.number, .number(let v)):
            guard let b = numberBounds(name) else { throw CameraError("\(s.label) is not available") }
            let x = min(max(v, b.lo), b.hi)
            if b.isInt { try gcall(s.label) { arv_camera_set_integer(c, name, Int64(x.rounded()), $0) } }
            else { try gcall(s.label) { arv_camera_set_float(c, name, x, $0) } }
        case (.choice, .text(let t)):
            guard entries(name).contains(t) else { throw CameraError("\(s.label) has no setting \(t)") }
            try gcall(s.label) { arv_camera_set_string(c, name, t, $0) }
        default:
            throw CameraError("\(s.label) takes another kind of value")
        }
        needFlush = true
    }

    // MARK: - Stored settings

    func userSetDefault() -> String? {
        guard !caps.userSets.isEmpty else { return nil }
        for n in ["UserSetDefault", "UserSetDefaultSelector"] where isFeature(n) { return string(n) }
        return nil
    }

    func setUserSetDefault(_ name: String) throws {
        guard let c = cam, caps.userSets.contains(name) else { throw CameraError("the camera has no stored setting \(name)") }
        guard let feature = ["UserSetDefault", "UserSetDefaultSelector"].first(where: { isFeature($0) }) else {
            throw CameraError("this camera cannot choose the settings it starts with")
        }
        try gcall("start-up settings") { arv_camera_set_string(c, feature, name, $0) }
    }

    /// Writes the settings the camera holds now into one of its stored sets. The acquisition is closed first, so the
    /// camera is not saved in trigger mode.
    func saveUserSet(_ name: String) throws {
        guard let c = cam, caps.userSets.contains(name), isFeature("UserSetSave") else { throw CameraError("the camera has no stored setting \(name)") }
        if acquiring, !(triggered && !exposing && pending == nil && !waitingForTrigger) { throw CameraError("Stop the exposure to save stored settings.") }
        teardown()
        try gcall("stored settings") { arv_camera_set_string(c, "UserSetSelector", name, $0) }
        try gcall("stored settings") { arv_camera_execute_command(c, "UserSetSave", $0) }
    }
}
