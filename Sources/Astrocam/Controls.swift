import SwiftUI
import Charts
import AstroCore

/// The left column: camera, cooling, exposure, sensor and saving.
struct ControlColumn: View {
    @ObservedObject var model: CameraModel
    /// Snapshot hook: ASTRO_LOWER=1 leaves out the panels above the options, so a short window shows the rest.
    private static let lower = ProcessInfo.processInfo.environment["ASTRO_LOWER"] != nil

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                if model.connected && ProcessInfo.processInfo.environment["ASTRO_OPTIONS"] != nil { OptionsPanel(model: model) }   // snapshot hook
                if !Self.lower { CameraPanel(model: model) }
                // Each panel shows only for a camera that has what it controls. The Chameleon's temperature, gain
                // and options take the places of the Atik's cooling, gain/offset and options.
                if !Self.lower, model.connected, model.caps?.hasCooling ?? true { CoolingPanel(model: model) }
                if !Self.lower, model.connected, model.chamCaps?.hasTemperature == true { TemperaturePanel(model: model) }
                if !Self.lower, model.connected && model.isSimulated { SimulatorPanel(model: model) }
                if model.connected {
                    if model.caps?.hasPresets ?? true { SensorPanel(model: model) }
                    if let k = model.chamCaps { ChameleonGainPanel(model: model, caps: k) }
                    if model.caps?.hasAdvanced ?? true { OptionsPanel(model: model) }
                    if let k = model.chamCaps { ChameleonOptionsPanel(model: model, caps: k) }
                    if let k = model.caps?.zwo { ZWOOptionsPanel(model: model, caps: k) }
                    if let k = model.caps?.moravian { MoravianOptionsPanel(model: model, caps: k) }
                    ExposurePanel(model: model)
                }
                SavingPanel(model: model)
            }
        }
        .background(Theme.panel)
    }
}

/// The simulated camera's scene and its settings. Lengths are in sensor pixels, rates in electrons per second.
struct SimulatorPanel: View {
    @ObservedObject var model: CameraModel

    private func field(_ label: String, _ key: WritableKeyPath<SimScene, Double>, _ unit: String, _ help: String,
                       minimum: Double = 0) -> some View {
        HStack(spacing: 6) {
            Text(label).foregroundStyle(.secondary).frame(width: 92, alignment: .leading)
            NumberField(title: label, value: Binding(get: { model.simScene[keyPath: key] },
                                                     set: { model.simScene[keyPath: key] = max($0, minimum) }),
                        width: 70, format: .number.precision(.fractionLength(0...2)).grouping(.never))
            Text(unit).foregroundStyle(.secondary)
        }
        .font(.system(size: 13.5))
        .help(help)
    }

    private func toggle(_ label: String, _ key: WritableKeyPath<SimScene, Bool>, _ help: String) -> some View {
        Toggle(label, isOn: Binding(get: { model.simScene[keyPath: key] }, set: { model.simScene[keyPath: key] = $0 }))
            .font(.system(size: 13.5)).help(help)
    }

    var body: some View {
        Panel("Simulator") {
            Segmented(selection: Binding(get: { model.simScene.kind }, set: { model.simScene.kind = $0 }),
                      options: SimSceneKind.allCases.map { ($0, $0.label) })
                .help("What the simulated camera sees: a star field, galaxies and stars, a backlit dot grid, an evenly lit flat, or a capped lens. Takes effect with the next exposure.")
            switch model.simScene.kind {
            case .stars, .galaxies:
                field("Seeing", \.seeing, "px FWHM", "Width of the star images", minimum: 0.5)
                field("Sky", \.sky, "e⁻/s", "Sky background per pixel")
                field("Gradient", \.skyGradient, "%", "How much brighter the sky is in one corner than the other, as from moonlight")
                toggle("Satellite", \.satellite, "One trail across each frame")
            case .dotGrid:
                field("Pitch", \.gridPitch, "px", "Spacing of the dots", minimum: 4)
                field("Dot size", \.gridDot, "px", "Diameter of each dot", minimum: 1)
                field("Angle", \.gridAngle, "°", "Rotation of the grid, counterclockwise")
                field("Blur", \.seeing, "px FWHM", "Blur of the dot edges", minimum: 0.5)
                field("Brightness", \.gridRate, "e⁻/s", "Light per pixel inside a dot")
                field("Vignetting", \.vignetting, "%", "How much dimmer the corners are than the center")
            case .flat:
                field("Brightness", \.flatRate, "e⁻/s", "Light per pixel at the center")
                field("Vignetting", \.vignetting, "%", "How much dimmer the corners are than the center")
                toggle("Dust shadows", \.dust, "Soft donut shadows from dust on the window")
            case .dark:
                EmptyView()
            }
        }
    }
}

struct CameraPanel: View {
    @ObservedObject var model: CameraModel
    var body: some View {
        Panel("Camera") {
            if let p = model.props {
                Text(p.model).font(.system(size: 16.5, weight: .semibold, design: .monospaced)).foregroundStyle(Theme.text)
                    .help(model.driver == .aravis
                          ? String(format: "%@ %@, %.2f µm pixels, Aravis %@", p.manufacturer, p.model, p.pixelX, p.driverVersion)
                          : model.driver == .zwo
                          ? String(format: "%@ %@, %.2f µm pixels, ZWO ASI SDK %@", p.manufacturer, p.model, p.pixelX, p.driverVersion)
                          : model.driver == .moravian
                          ? String(format: "%@ %@, %.2f µm pixels, Moravian gxccd %@", p.manufacturer, p.model, p.pixelX, p.driverVersion)
                          : String(format: "%@ %@, %.2f µm pixels, Atik SDK %d", p.manufacturer, p.model, p.pixelX, p.sdkVersion))
                if model.isSimulated {
                    Text("Simulated camera: the frames are made up, no hardware").font(.system(size: 12.5)).foregroundStyle(Theme.heading)
                }
                Readout("Sensor", "\(p.width) × \(p.height)")
                if model.driver == .aravis || model.driver == .zwo {
                    Readout("Link", p.linkSpeed.isEmpty ? "not reported" : p.linkSpeed, tint: p.superSpeed ? nil : Theme.warn)
                        .help("USB link speed the camera reports. The camera needs SuperSpeed (USB 3) for its full frame rate.")
                    if !p.superSpeed {
                        Text("Not SuperSpeed: use a USB 3 cable and port. The frame rate is a fraction of the camera's maximum.")
                            .font(.system(size: 12.5)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
                    }
                    if model.driver == .aravis {
                        Readout("Bit depth", model.cham.pixelFormat.isEmpty ? "–" : "\(model.cham.pixelFormat), \(p.adcBits)-bit sensor")
                    } else {
                        Readout("Bit depth", "RAW16, \(p.adcBits)-bit sensor")
                    }
                }
                Button("Disconnect") { model.askDisconnect?() }.buttonStyle(ChipStyle()).disabled(model.running)
                    .help(model.running ? "Stop the \(model.looping ? "loop" : "exposure") before disconnecting" : "Release the camera so other programs can use it")
            } else {
                Text(model.title).font(.system(size: 16.5, weight: .semibold, design: .monospaced)).foregroundStyle(Theme.text)
                if let d = model.device {
                    Readout("Serial", d.serial.isEmpty ? "–" : d.serial)
                    Readout("Driver", d.driver.label)
                }
                Text(model.lost ? "The camera was disconnected. It reconnects when plugged in again."
                                : "Not connected.").font(.system(size: 13.5)).foregroundStyle(.secondary)
                HStack {
                    Button("Connect") { model.connect() }.buttonStyle(ChipStyle(active: true))
                        .help(model.busy ? "The camera is still connecting" : "Connect to this camera. An Atik needs its 12 V supply as well as USB.")
                    if model.busy { ProgressView().controlSize(.small) }
                }
                .disabled(model.busy)
                if let e = model.connectError, !model.busy {
                    Text(e).font(.system(size: 12.5)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// The Chameleon's temperature and the frame rate, in the place the Atik's cooling takes.
struct TemperaturePanel: View {
    @ObservedObject var model: CameraModel
    @ObservedObject private var rate: RateState
    init(model: CameraModel) { self.model = model; rate = model.rateState }
    var body: some View {
        Panel("Temperature") {
            Readout("Camera", model.deviceTemp.map { String(format: "%.1f °C", $0) } ?? "–")
                .help("The camera body's own sensor (DeviceTemperature). It has no cooler.")
            Readout("Frame rate", rate.fps.map { String(format: "%.1f /s", $0) } ?? "–")
                .help("Frames per second received while Loop runs")
        }
    }
}

struct CoolingPanel: View {
    @ObservedObject var model: CameraModel
    var body: some View {
        Panel("Cooling", tag: model.isSimulated ? "(simulated)" : nil) {
            let c = model.cooling
            Readout("Sensor", c?.temperature.map { String(format: "%.2f °C", $0) } ?? "–")
            Readout("Cooler", c.map { $0.warming ? "warming up" : ($0.on ? "on" : "off") } ?? "–")
            Readout("Power", c?.power.map { String(format: "%.0f%%", 100 * $0) } ?? "–")
            if let c, c.on, !c.warming, let sp = c.setpoint {
                Readout("Holding", String(format: "%.1f °C", sp))
                    .help("The target the camera applied. A camera rounds the target to its own steps and keeps it inside its range.")
            }
            let range = model.setpointRange
            HStack(spacing: 6) {
                Text("Setpoint").font(.system(size: 13.5)).foregroundStyle(.secondary)
                NumberField(title: "°C", value: Binding(get: { model.setpoint }, set: { model.setpoint = min(max($0, range.lowerBound), range.upperBound) }),
                            width: 52, format: .number.precision(.fractionLength(0...1)))
                    .help(String(format: "Target sensor temperature, %.0f to %.0f °C", range.lowerBound, range.upperBound))
                Text("°C").font(.system(size: 13.5)).foregroundStyle(.secondary)
                Spacer()
                Button("Cool") { model.startCooling() }.buttonStyle(ChipStyle()).help("Turn the cooler on and hold the sensor at the setpoint")
                Button("Warm Up") { model.warmUp() }.buttonStyle(ChipStyle()).disabled(!(c?.on ?? false))
                    .help(!(c?.on ?? false) ? "The cooler is off" : model.driver == .zwo ? "Raise the target by 5 °C per minute, then switch the cooler off. The app must stay open." : "Ramp the cooler down gently, then switch it off")
            }
        }
    }
}

extension CameraModel {
    /// The time the fields show: the camera's minimum for a bias, else the time set. Edits do not reach a bias.
    var shownExposure: Binding<Double> {
        Binding(get: { self.frameType == .bias ? self.minExposure : self.exposure },
                set: { if self.frameType != .bias { self.exposure = $0 } })
    }
}

extension CameraModel {
    /// Help for a control that cannot change during a run: the reason while one runs, else the usual text.
    func help(_ normal: String, changing what: String) -> String {
        running ? "Stop the \(looping ? "loop" : "exposure") to change \(what)" : normal
    }

    /// Why Expose and Loop are unavailable, or nil when they are not.
    var exposeBlocked: String? {
        if !connected { return "Connect the camera first" }
        if busy { return "The camera is still connecting" }
        if running { return "Stop the current run first" }
        return nil
    }

    /// A time in milliseconds below 0.1 s and in seconds above: "0.032 ms", "10 ms", "0.1 s", "60 s".
    static func timeLabel(_ t: Double) -> String {
        t < 0.1 ? String(format: "%g ms", (t * 1e3 * 1000).rounded() / 1000)
                : String(format: "%g s", (t * 100).rounded() / 100)
    }
}

struct ExposurePanel: View {
    @ObservedObject var model: CameraModel
    /// The same buttons on every camera, those the camera's range allows.
    private var quick: [Double] {
        [0.001, 0.01, 0.1, 1, 10, 60].filter { $0 >= model.minExposure && $0 <= model.maxExposure }
    }

    var body: some View {
        Panel("Exposure") {
            HStack(spacing: 6) {
                Text("Type").font(.system(size: 13.5)).foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
                Segmented(selection: $model.frameType, options: FrameKind.allCases.map { ($0, $0.label) })
                    .disabled(model.running)
            }
            .help(model.help("What the frames are. Dark and bias close the shutter on a camera that has one; a bias uses the shortest exposure. The type goes in the file name and the IMAGETYP keyword.", changing: "the frame type"))
            if model.needsCap {
                Text("Cap the lens: this camera has no shutter.")
                    .font(.system(size: 12.5)).foregroundStyle(Theme.warn)
            }
            Group {
                ExposureTime(model: model)
                HStack(spacing: 4) {
                    ForEach(quick, id: \.self) { q in
                        Button { model.exposure = q } label: { Text(CameraModel.timeLabel(q)).lineLimit(1).fixedSize() }
                            .buttonStyle(ChipStyle(selected: model.shownExposure.wrappedValue == q))
                            .help(model.frameType == .bias ? "A bias uses the shortest exposure. Change the type to set a time." : "Set the exposure to \(CameraModel.timeLabel(q))")
                    }
                }
            }
            .disabled(model.frameType == .bias)
            Toggle("Subframe", isOn: $model.useSubframe).font(.system(size: 13.5))
                .help("Read out only part of the sensor. x, y, width and height are in sensor pixels. Drag the dashed outline on the image to move it, or its edges to resize it. Press Return to set a number: it is kept on the sensor, and the size shrinks to make room for a position. A camera can round the region; Frame stats shows the one read out.")
            if model.useSubframe {
                HStack(spacing: 4) {
                    Text("x").foregroundStyle(.secondary); IntField(title: "x", value: Binding(get: { model.subframe.x }, set: { model.setSubframe(.x, $0) }), width: 52, live: false)
                    Text("y").foregroundStyle(.secondary); IntField(title: "y", value: Binding(get: { model.subframe.y }, set: { model.setSubframe(.y, $0) }), width: 52, live: false)
                }.font(.system(size: 13.5))
                HStack(spacing: 4) {
                    Text("w").foregroundStyle(.secondary); IntField(title: "w", value: Binding(get: { model.subframe.width }, set: { model.setSubframe(.width, $0) }), width: 52, live: false)
                    Text("h").foregroundStyle(.secondary); IntField(title: "h", value: Binding(get: { model.subframe.height }, set: { model.setSubframe(.height, $0) }), width: 52, live: false)
                }.font(.system(size: 13.5))
                Button("Center") {
                    if let p = model.props {
                        model.subframe.x = (p.width - model.subframe.width) / 2
                        model.subframe.y = (p.height - model.subframe.height) / 2
                    }
                }.buttonStyle(ChipStyle()).help("Center the region on the sensor")
            }
            if model.maxBin > 1 {
                HStack(spacing: 6) {
                    Text("Binning").font(.system(size: 13.5)).foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
                    Segmented(selection: $model.bin, options: model.binOptions.map { ($0, "\($0)×") })
                        .disabled(model.running)
                }
                .help(model.help("Combine pixels: 2× is 2 by 2 pixels. The camera bins when it can. Otherwise the app averages each block as the frame arrives. The subframe stays in sensor pixels.", changing: "binning"))
            }
            HStack(spacing: 6) {
                Text("Frames").font(.system(size: 13.5)).foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
                IntField(title: "n", value: $model.count, width: 48)
                Text("gap").font(.system(size: 13.5)).foregroundStyle(.secondary)
                NumberField(title: "s", value: $model.interval, width: 48)
                Text("s").font(.system(size: 13.5)).foregroundStyle(.secondary)
            }
            .help("Number of frames for Expose, and the wait between the end of one frame and the start of the next")
            TriggerRows(model: model)
            HStack {
                Button(model.count > 1 ? "Expose \(model.count)" : "Expose") { model.expose() }
                    .buttonStyle(ChipStyle(active: true))
                    .disabled(!model.canExpose)
                    .help(model.exposeBlocked ?? "Take the set number of frames (⌘↩)")
                Button("Loop") { model.expose(loop: true) }.buttonStyle(ChipStyle()).disabled(!model.canExpose)
                    .help(model.exposeBlocked ?? "Expose again and again until Stop (⌘L)")
                Button("Stop") { model.stop() }.buttonStyle(ChipStyle())
                    .disabled(!model.running)
                    .help(model.running ? "Abort the exposure now (⌘.)" : "Nothing is running")
            }
            if model.running { ExposureProgressView(model: model) }
        }
    }
}

struct ExposureProgressView: View {
    @ObservedObject var model: CameraModel
    @ObservedObject private var progressState: ProgressState
    @ObservedObject private var rate: RateState
    init(model: CameraModel) { self.model = model; progressState = model.progressState; rate = model.rateState }

    var body: some View {
        if model.liveActive {
            // A free-running stream has no exposure to count down: one line says it is running.
            Text(liveText).font(.system(size: 12.5).monospacedDigit()).foregroundStyle(.secondary)
        } else if model.progress.awaitingTrigger {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Waiting for trigger").font(.system(size: 13.5, weight: .medium)).foregroundStyle(Theme.accent)
                    Spacer()
                    if model.trigger.source == .manual {
                        Button("Trigger Now") { model.fireTrigger() }.buttonStyle(ChipStyle(active: true))
                            .help("Send the software trigger that starts the exposure")
                    }
                }
                Text((model.trigger.source == .manual ? "Press Trigger Now" : "The camera starts on the signal (\(model.trigger.summary))")
                     + ". Stop cancels the wait"
                     + (model.looping ? "" : model.sequenceTotal > 1 ? ", frame \(min(model.sequenceDone + 1, model.sequenceTotal)) of \(model.sequenceTotal)." : ".")
                     + (model.looping ? ", frame \(model.sequenceDone + 1), looping." : ""))
                    .font(.system(size: 12.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        } else {
            let p = progressState.progress
            let total = model.effectiveExposure
            let fraction: Double = switch p.phase {
            case .exposing: 1 - min(1, p.remaining / total)
            case .downloading, .reading: Double(p.download) / 100
            default: 0
            }
            VStack(alignment: .leading, spacing: 3) {
                ProgressView(value: fraction).tint(Theme.accent)
                HStack {
                    Text(phaseText(p)).monospacedDigit()
                    Spacer()
                    Text(model.looping ? "frame \(model.sequenceDone + 1), looping" :
                            model.sequenceTotal > 1 ? "frame \(min(model.sequenceDone + 1, model.sequenceTotal)) of \(model.sequenceTotal)" : "")
                }
                .font(.system(size: 12.5)).foregroundStyle(.secondary)
            }
        }
    }

    /// "Looping · 2.0 frames/s · frame 37 · dropped 2"
    private var liveText: String {
        var parts = ["Looping"]
        if let f = rate.fps { parts.append(String(format: "%.1f frames/s", f)) }
        parts.append(model.sequenceDone > 0 ? "frame \(model.sequenceDone)" : "waiting for the first frame")
        if rate.dropped > 0 { parts.append("dropped \(rate.dropped)") }
        return parts.joined(separator: " · ")
    }

    private func phaseText(_ p: ExposureProgress) -> String {
        switch p.phase {
        case .exposing: return p.remaining > 0.05 ? String(format: "Exposing, %.1f s left", p.remaining) : "Exposing"
        case .reading: return "Reading out, \(p.download)%"
        case .downloading: return "Downloading, \(p.download)%"
        case .waiting: return progressState.exposureStarted == nil ? "Waiting for the next frame" : "Starting"
        case .flushing: return "Flushing"
        case .idle: return "Starting"
        case .error: return "Camera error"
        }
    }
}

struct SensorPanel: View {
    @ObservedObject var model: CameraModel
    var body: some View {
        Panel("Gain/offset", collapsed: true, summary: model.gain.map { "Gain \($0.active.gain) · Offset \($0.active.offset)" }) {
            if let g = model.gain {
                Picker("Presets", selection: $model.gainMode) {
                    ForEach(GainMode.allCases.filter { g.labels.isEmpty || $0 == .custom || g.labels[$0] != nil }) { m in
                        let name = g.labels[m] ?? m.label
                        if let v = g.presets[m] { Text("\(name) (\(v.gain), \(v.offset))").tag(m) } else { Text(name).tag(m) }
                    }
                }
                .font(.system(size: 13.5))
                .help("A gain preset, shown with its gain and offset, or a custom gain and offset. Apply sends the choice to the camera.")
                if model.gainMode == .custom {
                    HStack(spacing: 6) {
                        Text("Gain").foregroundStyle(.secondary).frame(width: 46, alignment: .leading)
                        IntField(title: "gain", value: $model.customGain)
                        Text("\(g.gainMin)–\(g.gainMax)").foregroundStyle(.tertiary)
                    }.font(.system(size: 13.5))
                    HStack(spacing: 6) {
                        Text("Offset").foregroundStyle(.secondary).frame(width: 46, alignment: .leading)
                        IntField(title: "offset", value: $model.customOffset)
                        Text("\(g.offsetMin)–\(g.offsetMax)").foregroundStyle(.tertiary)
                    }.font(.system(size: 13.5))
                }
                HStack {
                    Button("Apply") { model.applyGain() }.buttonStyle(ChipStyle()).disabled(model.running)
                        .help(model.help("Send the gain and offset to the camera", changing: "gain"))
                    Spacer()
                    Text("in use: gain \(g.active.gain), offset \(g.active.offset)").font(.system(size: 12.5)).foregroundStyle(.secondary)
                        .help("Gain and offset the camera is using")
                }
            } else {
                Text("This camera has no gain setting.").font(.system(size: 13.5)).foregroundStyle(.secondary)
            }
        }
    }
}

struct SavingPanel: View {
    @ObservedObject var model: CameraModel
    private var saveStatus: String {
        let free = model.diskFree.map { CameraModel.gb($0) + " free" } ?? "free space unknown"
        return model.autosave || model.autosaveBytes > 0 ? "This run \(CameraModel.gb(model.autosaveBytes)) · \(free)" : free
    }
    var body: some View {
        Panel("Save file", collapsed: true, summary: "\(model.autosave ? "Autosave \(model.saveFormat.label)" : "Autosave off") · \(model.saveFolder.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))") {
            HStack(spacing: 6) {
                Text("Format").foregroundStyle(.secondary).frame(width: 46, alignment: .leading)
                Segmented(selection: $model.saveFormat, options: SaveFormat.allCases.map { ($0, $0.label) })
            }
            .font(.system(size: 13.5))
            .help("FITS holds the data. PNG is the frame as displayed: stretch, levels, color map and Invert, at full resolution. Both writes the two files under one name.")
            Toggle("Autosave each frame", isOn: $model.autosave).font(.system(size: 13.5)).help("Write each new frame in the chosen format as soon as it is read out")
            HStack(spacing: 6) {
                Text("Limit").foregroundStyle(.secondary).frame(width: 46, alignment: .leading)
                Segmented(selection: $model.autosaveLimitGB, options: CameraModel.autosaveLimits.map { ($0, "\($0) GB") })
            }
            .font(.system(size: 13.5))
            .help("Autosave stops after writing this much in one run. Any save also stops short of leaving less than 10 GB, or 5% of the disk, free.")
            if let p = model.saveProblem {
                Text(p).font(.system(size: 12.5)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
            }
            Text(saveStatus).font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Image(systemName: "folder").foregroundStyle(.secondary)
                Text(model.saveFolder.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                    .lineLimit(1).truncationMode(.middle).font(.system(size: 13.5))
                    .help(model.saveFolder.path)
            }
            Button("Choose…") { model.chooseFolder() }.buttonStyle(ChipStyle()).help("Choose the folder for saved frames")
            Toggle("A folder for each night", isOn: $model.nightFolders).font(.system(size: 13.5))
                .help("Save into a subfolder named for the date of the evening the night began")
            HStack(spacing: 6) {
                Text("Prefix").foregroundStyle(.secondary).frame(width: 46, alignment: .leading)
                DraftText(title: "", value: $model.prefix)
            }.font(.system(size: 13.5)).help("Text at the start of each file name. Press Return or click away to set it.")
            HStack(spacing: 6) {
                Text("Object").foregroundStyle(.secondary).frame(width: 46, alignment: .leading)
                DraftText(title: "", value: $model.object)
            }.font(.system(size: 13.5)).help("Object name for lights: goes in the file name and the OBJECT keyword. Darks, biases and flats are named for their type. Press Return or click away to set it.")
            HStack(spacing: 6) {
                Text("Scope").foregroundStyle(.secondary).frame(width: 46, alignment: .leading)
                DraftText(title: "", value: $model.telescope)
            }.font(.system(size: 13.5)).help("Telescope name for the TELESCOP keyword. Press Return or click away to set it.")
            HStack(spacing: 6) {
                Text("Filter").foregroundStyle(.secondary).frame(width: 46, alignment: .leading)
                DraftText(title: "", value: $model.filterName)
            }.font(.system(size: 13.5)).help("Filter name for the FILTER keyword. Press Return or click away to set it.")
            HStack(spacing: 6) {
                Text("Focal").foregroundStyle(.secondary).frame(width: 46, alignment: .leading)
                DraftText(title: "mm", value: Binding(
                    get: { model.focalLength > 0 ? String(format: "%g", model.focalLength) : "" },
                    set: { t in
                        if t.isEmpty { model.focalLength = 0 }
                        else if let v = Double(t.replacingOccurrences(of: ",", with: ".")), v.isFinite, v > 0, v < 100_000 { model.focalLength = v }
                    }), width: 76)
                Text("mm").foregroundStyle(.secondary)
            }.font(.system(size: 13.5)).help("Focal length in millimeters, for the FOCALLEN keyword. With no plate scale set, the pixel scale in the file is worked out from it and the pixel size.")
            HStack {
                Button("Save Frame") { model.save() }.buttonStyle(ChipStyle()).disabled(model.frame == nil)
                    .help(model.frame == nil ? "No frame to save yet" : model.frame.map { "Save as " + model.fileName(for: $0).replacingOccurrences(of: ".fits", with: model.saveFormat == .fits ? ".fits" : model.saveFormat == .png ? ".png" : ".fits and .png") + " (⌘S)" } ?? "Save the frame shown (⌘S)")
                Button("Save As…") { model.saveAs() }.buttonStyle(ChipStyle()).disabled(model.frame == nil)
                    .help(model.frame == nil ? "No frame to save yet" : "Save the frame shown under a name you choose; end it in .fits or .png (⇧⌘S)")
            }
        }
    }
}

/// Every setting the camera reports, including those the other panels do not cover.
struct OptionsPanel: View {
    @ObservedObject var model: CameraModel
    @State private var edits: [UInt16: Int] = [:]

    private var summary: String? {
        var parts: [String] = []
        if let s = model.speed { parts.append(s.short) }
        if let a = model.advanced { parts.append("hot-pixel removal \(a.hotPixelRemoval ? "on" : "off")") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var body: some View {
        Panel("All camera options", collapsed: true, summary: summary, onExpand: { model.refreshAdvanced() }) { content }
    }

    @ViewBuilder private var content: some View {
        if let caps = model.caps {
            let has = caps.cameraList.filter(\.1).map(\.0)
            let cool = caps.coolingList.dropFirst().filter(\.1).map(\.0)
            NamesRow(label: "Hardware", names: has.isEmpty ? "none reported" : has.joined(separator: ", "))
                .help("The optional hardware the camera reports")
            NamesRow(label: "Cooler", names: caps.coolingFlags & 1 == 0 ? "none" : cool.isEmpty ? "yes" : cool.joined(separator: ", "))
                .help("How the camera's cooler can be controlled")
            Readout("Sensor", caps.color ? "color" : "mono")
                .help(caps.fastMode ? "The SDK offers a fast mode for this camera; the app does not use it." : "")
        }
        if let s = model.speed {
            Picker("Readout", selection: Binding(get: { s }, set: { model.setSpeed($0) })) {
                // Fast is left out: on Apx cameras it returns frames only through the SDK's streaming mode.
                ForEach([ReadoutSpeed.powerSave, .normal]) { Text($0.label).tag($0) }
            }
            .font(.system(size: 13.5))
            .disabled(model.running)
            .help(model.help("Power mode of the sensor electronics. PowerSave switches off circuits not needed during the exposure, for the lowest noise.", changing: "the readout mode"))
        }
        if let c = model.cooling, c.canSetPower {
            HStack(spacing: 6) {
                Text("Cooler power").font(.system(size: 13.5)).foregroundStyle(.secondary)
                IntField(title: "power", value: $model.coolerPower, width: 50)
                Text("\(c.minLevel)–\(c.maxLevel)").font(.system(size: 13)).foregroundStyle(.tertiary)
                Spacer()
                Button("Set") {
                    let v = max(c.minLevel, min(c.maxLevel, model.coolerPower))
                    model.setAdvanced(.coolerPower(v), "Cooler at fixed power \(v)")
                }
                .buttonStyle(ChipStyle())
            }
            .help("Run the cooler at a fixed power, without a setpoint, until Cool is pressed again. Now at \(c.level).")
        }
        if let a = model.advanced {
            Toggle("Hot-pixel removal in the SDK", isOn: Binding(get: { a.hotPixelRemoval },
                   set: { model.setAdvanced(.hotPixelRemoval($0), "Hot-pixel removal \($0 ? "on" : "off")") }))
                .help("Software removal inside the Atik library. The removal alters pixel values, so leave it off for science frames.")
            if model.caps?.hasPreview == true {
                Toggle("Preview readout", isOn: Binding(get: { a.preview }, set: { model.setAdvanced(.preview($0), "Preview \($0 ? "on" : "off")") }))
            }
            if let c = a.continuous {
                Toggle("Continuous exposing", isOn: Binding(get: { c }, set: { model.setAdvanced(.continuous($0), "Continuous exposing \($0 ? "on" : "off")") }))
            }
            if let p = a.processing {
                Toggle("Linearize (CCD)", isOn: Binding(get: { p & 1 != 0 }, set: { model.setAdvanced(.processing($0 ? p | 1 : p & ~1), "Linearize \($0 ? "on" : "off")") }))
                Toggle("Venetian-blind correction (CCD)", isOn: Binding(get: { p & 2 != 0 }, set: { model.setAdvanced(.processing($0 ? p | 2 : p & ~2), "Venetian-blind correction \($0 ? "on" : "off")") }))
            }
            if let w = a.windowHeater {
                HStack {
                    Text("Window heater").foregroundStyle(.secondary)
                    Slider(value: Binding(get: { Double(w) }, set: { model.setAdvanced(.windowHeater(Int($0)), "Window heater \(Int($0))") }), in: 0...255, step: 1)
                }
            }
            BitDepthRow(model: model)
            GpioRows(model: model)
            Text("Option table").font(.system(size: 12.5, weight: .medium)).foregroundStyle(.secondary).padding(.top, 2)
                .help("The camera-specific options the camera answers to, by ID")
            ForEach(a.options) { o in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("\(o.id)  \(o.name)").font(.system(size: 13, weight: .medium))
                        Spacer()
                        Text(o.display).font(.system(size: 13).monospacedDigit())
                    }
                    if o.editable {
                        HStack(spacing: 6) {
                            IntField(title: "value", value: Binding(get: { edits[o.id] ?? o.words.first ?? 0 }, set: { edits[o.id] = $0 }), width: 56)
                            Button("Set") {
                                let v = UInt16(clamping: edits[o.id] ?? o.words.first ?? 0)
                                model.setAdvanced(.option(o.id, v), "\(o.name) set to \(v)")
                            }
                            .buttonStyle(ChipStyle())
                        }
                    }
                }
                .help(o.note + (o.handledElsewhere ? (o.id == 14 ? " (set with the Readout menu)" : " (set with the Presets menu)") : ""))
            }
            Button("Read Again") { model.refreshAdvanced() }.buttonStyle(ChipStyle()).help("Read the option table from the camera again")
        }
    }
}

/// The exposure time on every camera: a field in milliseconds or seconds, and a slider that runs on a log scale
/// from 1 ms (or the camera's shortest time, if longer) to the camera's longest.
struct ExposureTime: View {
    @ObservedObject var model: CameraModel
    @AppStorage("exposureUnit") private var unit = "ms"
    private var scale: Double { unit == "s" ? 1 : 1e-3 }   // "ms", and "µs" from an older version
    private var sliderMin: Double { min(max(model.minExposure, 1e-3), model.maxExposure) }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text("Time").font(.system(size: 13.5)).foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
                NumberField(title: unit, value: Binding(get: { model.shownExposure.wrappedValue / scale }, set: { model.shownExposure.wrappedValue = min(max($0 * scale, model.minExposure), model.maxExposure) }),
                            width: 76, format: .number.precision(.fractionLength(0...4)).grouping(.never), live: false)
                Segmented(selection: Binding(get: { unit == "s" ? "s" : "ms" }, set: { unit = $0 }), options: [("ms", "ms"), ("s", "s")])
            }
            .help(model.frameType == .bias ? "A bias uses the camera's shortest exposure, \(CameraModel.timeLabel(model.minExposure))"
                  : "Exposure time. Minimum \(CameraModel.timeLabel(model.minExposure)), maximum \(CameraModel.timeLabel(model.maxExposure)).")
            Slider(value: Binding(get: { log10(min(max(model.shownExposure.wrappedValue, sliderMin), model.maxExposure)) },
                                  set: { model.shownExposure.wrappedValue = min(max(pow(10, $0), sliderMin), model.maxExposure) }),
                   in: log10(sliderMin)...log10(max(model.maxExposure, sliderMin * 1.0001)))
                .help("Exposure time on a log scale")
        }
    }
}

/// Gain and black level, in the place the Atik's gain/offset takes.
struct ChameleonGainPanel: View {
    @ObservedObject var model: CameraModel
    let caps: ChameleonCaps
    var body: some View {
        Panel("Gain") {
            if let lo = caps.gainMin, let hi = caps.gainMax {
                HStack(spacing: 6) {
                    Text("Gain").foregroundStyle(.secondary).frame(width: 66, alignment: .leading)
                    NumberField(title: "dB", value: Binding(get: { model.cham.gain }, set: { v in model.setChameleon { $0.gain = min(max(v, lo), hi) } }),
                                width: 60, format: .number.precision(.fractionLength(0...2)).grouping(.never), live: false)
                    Text("dB").foregroundStyle(.secondary)
                    Text(String(format: "%.0f–%.0f", lo, hi)).foregroundStyle(.tertiary)
                }.font(.system(size: 13.5))
                Slider(value: Binding(get: { model.cham.gain }, set: { v in model.setChameleon { $0.gain = v } }), in: lo...hi)
                    .help("Analog gain in decibels. Auto gain is off.")
            }
            if let lo = caps.blackMin, let hi = caps.blackMax, let b = model.cham.blackLevel {
                HStack(spacing: 6) {
                    Text("Black").foregroundStyle(.secondary).frame(width: 66, alignment: .leading)
                    NumberField(title: caps.blackUnit, value: Binding(get: { b }, set: { v in model.setChameleon { $0.blackLevel = min(max(v, lo), hi) } }),
                                width: 60, format: .number.precision(.fractionLength(0...2)).grouping(.never), live: false)
                    Text(caps.blackUnit).foregroundStyle(.secondary)
                    Text(String(format: "%.0f–%.1f", lo, hi)).foregroundStyle(.tertiary)
                }.font(.system(size: 13.5))
                .help(caps.blackUnit == "%" ? "The offset the camera adds before conversion, in percent of full scale"
                                            : "The offset the camera adds before conversion, in the camera's own units")
            }
        }
    }
}

/// The Chameleon's other settings: pixel format, frame-rate limit, binning mode, mirroring.
struct ChameleonOptionsPanel: View {
    @ObservedObject var model: CameraModel
    let caps: ChameleonCaps
    private var summary: String? {
        var parts = [model.cham.pixelFormat.isEmpty ? nil : model.cham.pixelFormat]
        if caps.hasBinningMode { parts.append(model.cham.binSum ? "sum bin" : "avg bin") }
        if model.cham.frameRate > 0 { parts.append(String(format: "limit %g Hz", model.cham.frameRate)) }
        if model.cham.reverseX || model.cham.reverseY { parts.append("mirror " + (model.cham.reverseX ? "X" : "") + (model.cham.reverseY ? "Y" : "")) }
        if let g = model.cham.gamma, abs(g - 1) > 1e-6 { parts.append(String(format: "gamma %g", g)) }
        let p = parts.compactMap { $0 }
        return p.isEmpty ? nil : p.joined(separator: " · ")
    }
    var body: some View {
        Panel("All camera options", collapsed: true, summary: summary, onExpand: { model.refreshAdvanced() }) {
            SubHeading("Format and readout")
            Picker("Pixel format", selection: Binding(get: { model.cham.pixelFormat }, set: { v in model.setChameleon { $0.pixelFormat = v } })) {
                ForEach(caps.pixelFormats, id: \.self) { Text(Self.label($0)).tag($0) }
            }
            .font(.system(size: 13.5)).disabled(model.running)
            .help(model.help("Counts are kept as the camera sends them: 8, 12 or 16 bits. Mono16 holds the 12-bit data shifted up four bits.", changing: "the pixel format"))
            if let lo = caps.frameRateMin, let hi = caps.frameRateMax {
                HStack(spacing: 6) {
                    Text("Rate limit").foregroundStyle(.secondary)
                    NumberField(title: "Hz", value: Binding(get: { model.cham.frameRate }, set: { v in model.setChameleon { $0.frameRate = v <= 0 ? 0 : min(max(v, lo), hi) } }),
                                width: 60, format: .number.precision(.fractionLength(0...2)).grouping(.never), live: false)
                    Text("Hz  (0 = none)").foregroundStyle(.secondary)
                }.font(.system(size: 13.5))
                .help("Limit the frame rate. With no limit the rate follows the exposure time and the USB link, up to \(String(format: "%.1f", hi)) Hz.")
            }
            if caps.hasBinningMode {
                Toggle("Binning adds pixels", isOn: Binding(get: { model.cham.binSum }, set: { v in model.setChameleon { $0.binSum = v } }))
                    .font(.system(size: 13.5)).disabled(model.running)
                    .help(model.help("Add the binned pixels instead of averaging them", changing: "the binning mode"))
            }
            if caps.hasReverse {
                HStack(spacing: 14) {
                    Toggle("Mirror X", isOn: Binding(get: { model.cham.reverseX }, set: { v in model.setChameleon { $0.reverseX = v } }))
                    Toggle("Mirror Y", isOn: Binding(get: { model.cham.reverseY }, set: { v in model.setChameleon { $0.reverseY = v } }))
                }
                .font(.system(size: 13.5)).disabled(model.running)
                .help(model.help("Flip the image in the camera, before it is sent", changing: "mirroring"))
            }
            if caps.maxDecimation > 1 {
                Picker("Decimation", selection: Binding(get: { model.cham.decimation }, set: { v in model.setChameleon { $0.decimation = v } })) {
                    ForEach(1...caps.maxDecimation, id: \.self) { Text($0 == 1 ? "None" : "Every \($0) pixels").tag($0) }
                }
                .font(.system(size: 13.5)).disabled(model.running)
                .help(model.help("Keep every n-th pixel in x and y. The frame header counts it with the binning.", changing: "the decimation"))
            }
            FeatureRows(model: model, group: "Sensor")

            if caps.hasLUT || caps.hasGamma || model.hasFeatures("Image processing") {
                SubHeading("Image processing")
                if caps.hasLUT {
                    Toggle("Look-up table", isOn: Binding(get: { model.cham.lutEnabled }, set: { v in model.setChameleon { $0.lutEnabled = v } }))
                        .font(.system(size: 13.5))
                        .help("The camera's own look-up table remaps the counts. Off keeps them linear.")
                }
                if let lo = caps.gammaMin, let hi = caps.gammaMax {
                    HStack(spacing: 6) {
                        Text("Gamma").foregroundStyle(.secondary)
                        NumberField(title: "gamma", value: Binding(get: { model.cham.gamma ?? 1 }, set: { v in model.setChameleon { $0.gamma = min(max(v, lo), hi) } }),
                                    width: 60, format: .number.precision(.fractionLength(0...2)).grouping(.never), live: false)
                        Text(String(format: "%g–%g  (1 = linear)", lo, hi)).foregroundStyle(.tertiary)
                    }.font(.system(size: 13.5))
                    .help("The camera's gamma curve. 1 keeps the response linear, which measurements need. Press Return to set it.")
                }
                FeatureRows(model: model, group: "Image processing")
            }

            if caps.isGigE || model.hasFeatures("Link") {
                SubHeading("Link")
                FeatureRows(model: model, group: "Link")
                if caps.isGigE, let g = model.advanced?.gige { GigEOptions(model: model, state: g) }
            }

            if !caps.userSets.isEmpty { StoredSettingsRows(model: model, caps: caps) }
            if let k = model.caps?.strobe { OutputLineRows(model: model, caps: k) }
            if model.hasFeatures("Diagnostics") {
                SubHeading("Diagnostics")
                FeatureRows(model: model, group: "Diagnostics")
            }
        }
    }

    static func label(_ f: String) -> String {
        switch f {
        case "Mono8": "Mono8 (8-bit)"
        case "Mono12p": "Mono12p (12-bit, packed)"
        case "Mono12Packed": "Mono12Packed (12-bit)"
        case "Mono16": "Mono16 (16-bit)"
        default: f
        }
    }
}

/// The ZWO camera's other settings, in the place of the Chameleon's: USB bandwidth and speed, binning mode, flip
/// and the anti-dew heater.
struct ZWOOptionsPanel: View {
    @ObservedObject var model: CameraModel
    let caps: ZWOCaps
    private static let flips = ["none", "horizontal", "vertical", "both"]
    private static let unsupported = "Not supported by this camera"

    private var summary: String? {
        guard let z = model.advanced?.zwo else { return nil }
        var parts: [String] = []
        if caps.hasBandwidth { parts.append("USB \(z.bandwidth)%") }
        if caps.hasHighSpeed { parts.append(z.highSpeed ? "high-speed" : "normal speed") }
        if caps.hasHardwareBin { parts.append(z.hardwareBin ? "hardware bin" : "avg bin") }
        if model.bitDepth == 8 { parts.append("8-bit") }
        if caps.hasFlip, z.flip != 0 { parts.append("flip \(Self.flips[min(z.flip, 3)])") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var body: some View {
        Panel("All camera options", collapsed: true, summary: summary, onExpand: { model.refreshAdvanced() }) {
            if let z = model.advanced?.zwo {
                HStack(spacing: 6) {
                    Text("USB bandwidth").foregroundStyle(.secondary)
                    let lo = caps.bandwidthMin ?? 40, hi = caps.bandwidthMax ?? 100
                    IntField(title: "%", value: Binding(get: { z.bandwidth }, set: { let v = min(max($0, lo), hi); model.setAdvanced(.zwoBandwidth(v), "USB bandwidth \(v)%") }), width: 50, live: false)
                        .disabled(!caps.hasBandwidth)
                    Text(caps.hasBandwidth ? "% (\(lo)–\(hi))" : "%").foregroundStyle(.tertiary)
                }.font(.system(size: 13.5))
                .help(caps.hasBandwidth ? "The share of the USB link the camera may use. Lower it when two cameras share a hub or frames drop. Press Return to set it." : Self.unsupported)
                Toggle("High-speed mode", isOn: Binding(get: { z.highSpeed }, set: { model.setAdvanced(.zwoHighSpeed($0), "High-speed mode \($0 ? "on" : "off")") }))
                    .font(.system(size: 13.5)).disabled(model.running || !caps.hasHighSpeed)
                    .help(!caps.hasHighSpeed ? Self.unsupported : model.help("Faster readout at the cost of more noise", changing: "high-speed mode"))
                Toggle("Hardware binning", isOn: Binding(get: { z.hardwareBin }, set: { model.setAdvanced(.zwoHardwareBin($0), "Hardware binning \($0 ? "on" : "off")") }))
                    .font(.system(size: 13.5)).disabled(model.running || !caps.hasHardwareBin)
                    .help(!caps.hasHardwareBin ? Self.unsupported : model.help("Bin in the sensor instead of in the SDK", changing: "hardware binning"))
                Picker("Flip", selection: Binding(get: { z.flip }, set: { model.setAdvanced(.zwoFlip($0), "Flip \(Self.flips[min(max($0, 0), 3)])") })) {
                    Text("None").tag(0); Text("Horizontal").tag(1); Text("Vertical").tag(2); Text("Both").tag(3)
                }
                .font(.system(size: 13.5)).disabled(model.running || !caps.hasFlip)
                .help(!caps.hasFlip ? Self.unsupported : model.help("Flip the image in the SDK, before it is sent to the app", changing: "flip"))
                Toggle("Anti-dew heater", isOn: Binding(get: { z.antiDew }, set: { model.setAdvanced(.zwoAntiDew($0), "Anti-dew heater \($0 ? "on" : "off")") }))
                    .font(.system(size: 13.5)).disabled(!caps.hasAntiDew)
                    .help(caps.hasAntiDew ? "Warm the window to keep dew off" : Self.unsupported)
                BitDepthRow(model: model)
                ZWOControlRows(model: model, caps: caps)
                TriggerOutputRows(model: model)
            }
        }
    }
}


/// What starts each exposure: Software, a button, or an external signal with the edge or level and polarity the
/// camera reports. A camera with no trigger input shows nothing.
struct TriggerRows: View {
    @ObservedObject var model: CameraModel
    var body: some View {
        if let c = model.caps?.trigger, c.sources.count > 1 {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text("Trigger").font(.system(size: 13.5)).foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
                    Segmented(selection: $model.trigger.source, options: c.sources.map { ($0, $0.label) }).disabled(model.running)
                }
                .help(model.help("What starts an exposure. Software starts it at once. Button arms the camera and waits for Trigger Now. External arms it and waits for a signal at the camera's trigger input. Stop cancels the wait.", changing: "the trigger"))
                if model.trigger.source == .external, c.lines.count > 1 {
                    HStack(spacing: 6) {
                        Text("Input").font(.system(size: 13.5)).foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
                        Segmented(selection: $model.trigger.line, options: c.lines.map { ($0, $0.replacingOccurrences(of: "Line", with: "")) }).disabled(model.running)
                    }
                    .help(model.help("The camera's input line that carries the trigger signal (Line0 to Line3 as the camera names them).", changing: "the trigger"))
                }
                if model.trigger.source == .external, !c.modes.isEmpty {
                    if c.types.count > 1 {
                        HStack(spacing: 6) {
                            Text("Start on").font(.system(size: 13.5)).foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
                            Segmented(selection: Binding(get: { model.trigger.type }, set: { v in var t = model.trigger; t.type = v; model.trigger = c.clamped(t) }),
                                      options: c.types.map { ($0, $0.label) }).disabled(model.running)
                        }
                        .help(model.help("An edge starts the exposure, which then runs for the exposure time. A level starts it when the signal goes active and ends it when the signal goes inactive.", changing: "the trigger"))
                    }
                    let pols = c.polarities(for: model.trigger.type)
                    if pols.count > 1 {
                        HStack(spacing: 6) {
                            Text("Signal").font(.system(size: 13.5)).foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
                            Segmented(selection: $model.trigger.polarity, options: pols.map { ($0, $0.label(model.trigger.type)) }).disabled(model.running)
                        }
                        .help(model.help("The direction of the signal that counts: a rising or falling edge, or a high or low level.", changing: "the trigger"))
                    }
                }
                if model.trigger.source == .external, let r = c.delayRange {
                    HStack(spacing: 6) {
                        Text("Delay").font(.system(size: 13.5)).foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
                        NumberField(title: "µs", value: $model.trigger.delay, width: 78, format: .number.precision(.fractionLength(0...3)).grouping(.never), minimum: r.lowerBound, live: false)
                        Text("µs").font(.system(size: 13.5)).foregroundStyle(.secondary)
                    }
                    .help(model.help("The wait from the trigger signal to the start of the exposure, up to \(Int(r.upperBound)) µs. Press Return to set it.", changing: "the trigger"))
                }
                if model.trigger.source != .software {
                    Text(model.trigger.type == .level && model.trigger.source == .external
                         ? "Each frame waits for the signal, which sets the exposure length."
                         : "Each frame waits for the trigger, then exposes for the time set.")
                        .font(.system(size: 12.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if model.cameraStreams {
                        Text("Loop repeats triggered exposures. The free-running live stream is off while a trigger is set, since it cannot wait for one.")
                            .font(.system(size: 12.5)).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}

/// A label over a list of names that can run to several lines.
struct NamesRow: View {
    let label: String, names: String
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.system(size: 13.5)).foregroundStyle(.secondary)
            Text(names).font(.system(size: 12.5)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// 8-bit or 16-bit frames, for cameras that offer both.
struct BitDepthRow: View {
    @ObservedObject var model: CameraModel
    var body: some View {
        if let c = model.caps, c.bitDepths.count > 1 {
            HStack(spacing: 6) {
                Text("Pixel depth").foregroundStyle(.secondary)
                Segmented(selection: Binding(get: { model.bitDepth }, set: { model.setBitDepth($0) }),
                          options: c.bitDepths.sorted(by: >).map { ($0, "\($0)-bit") }).disabled(model.running)
            }
            .font(.system(size: 13.5))
            .help(model.help("8-bit frames are smaller and faster to send and read, and run from 0 to 255 counts. The FITS file is still 16-bit integer data and BITDEPTH says 8.", changing: "the pixel depth"))
        }
    }
}

/// The camera's general-purpose I/O lines: direction and level of each.
struct GpioRows: View {
    @ObservedObject var model: CameraModel
    var body: some View {
        if let g = model.gpio, g.lines > 0 {
            Text("GPIO").font(.system(size: 12.5, weight: .medium)).foregroundStyle(.secondary).padding(.top, 2)
                .help("The camera's input/output lines, numbered from 0. An output line drives the level you set; an input line shows the level on the pin. The app sets no line until you do. Check the direction with a meter before wiring a device to the line.")
            ForEach(0..<g.lines, id: \.self) { n in
                let out = g.direction & (1 << n) != 0, high = g.values & (1 << n) != 0
                HStack(spacing: 8) {
                    Text("Line \(n)").font(.system(size: 13.5)).frame(width: 46, alignment: .leading)
                    Segmented(selection: Binding(get: { out }, set: { model.setGpio(direction: $0 ? g.direction | (1 << n) : g.direction & ~(1 << n)) }),
                              options: [(false, "In"), (true, "Out")]).disabled(model.running)
                        .help(model.help("Whether the camera reads this line or drives it", changing: "the line"))
                    if out {
                        Toggle("High", isOn: Binding(get: { high }, set: { model.setGpio(values: $0 ? g.values | (1 << n) : g.values & ~(1 << n)) }))
                            .font(.system(size: 13.5)).disabled(model.running)
                            .help(model.help("Drive the line high", changing: "the line"))
                    } else {
                        Text(high ? "reads high" : "reads low").font(.system(size: 13)).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

/// The trigger output pins of a camera with a trigger port.
struct TriggerOutputRows: View {
    @ObservedObject var model: CameraModel
    var body: some View {
        if model.caps?.trigger?.output == true {
            Text("Trigger output").font(.system(size: 12.5, weight: .medium)).foregroundStyle(.secondary).padding(.top, 2)
                .help("A pulse on pin A or B of the camera's trigger port, fired after each trigger input. A duration of 0 switches the pin off.")
            HStack(spacing: 6) {
                Text("Pin").foregroundStyle(.secondary)
                Segmented(selection: $model.triggerOutput.pin, options: TriggerOutput.Pin.allCases.map { ($0, $0.label) })
                Segmented(selection: $model.triggerOutput.activeHigh, options: [(true, "High"), (false, "Low")])
            }.font(.system(size: 13.5)).help("The pin and the level it puts out while the pulse is active")
            HStack(spacing: 6) {
                Text("Delay").foregroundStyle(.secondary)
                IntField(title: "µs", value: $model.triggerOutput.delay, width: 78, live: false)
                Text("Length").foregroundStyle(.secondary)
                IntField(title: "µs", value: $model.triggerOutput.duration, width: 78, live: false)
                Text("µs").foregroundStyle(.tertiary)
            }.font(.system(size: 13.5)).help("Microseconds from the trigger input to the pulse, and the pulse length, each up to 2 000 000 000. Press Return to set a value, then Set.")
            Button("Set") { model.applyTriggerOutput() }.buttonStyle(ChipStyle()).help("Send the pin settings to the camera")
        }
    }
}

/// The ZWO controls the app has no named setting for: the SDK's own list, each with its range.
struct ZWOControlRows: View {
    @ObservedObject var model: CameraModel
    let caps: ZWOCaps
    var body: some View {
        if !caps.controls.isEmpty, let z = model.advanced?.zwo {
            Text("Other controls").font(.system(size: 12.5, weight: .medium)).foregroundStyle(.secondary).padding(.top, 2)
                .help("Every writable control the camera lists that has no setting of its own above")
            ForEach(caps.controls) { c in
                let v = z.controls[c.type] ?? c.def
                if c.isAction {
                    HStack {
                        Text(c.label).foregroundStyle(.secondary)
                        Spacer()
                        Button("Reset") { model.setAdvanced(.zwoControl(c.type, 1), "\(c.label) reset") }.buttonStyle(ChipStyle())
                    }.font(.system(size: 13.5)).help(c.detail + ". The cameras on the hub drop off for a moment, so stop any run first.")
                } else if c.isSwitch {
                    Toggle(c.label, isOn: Binding(get: { v != 0 }, set: { model.setAdvanced(.zwoControl(c.type, $0 ? 1 : 0), "\(c.label) \($0 ? "on" : "off")") }))
                        .font(.system(size: 13.5)).help(c.detail)
                } else {
                    HStack(spacing: 6) {
                        Text(c.label).foregroundStyle(.secondary)
                        IntField(title: c.label, value: Binding(get: { v }, set: { let x = min(max($0, c.min), c.max); model.setAdvanced(.zwoControl(c.type, x), "\(c.label) \(x)") }), width: 60, live: false)
                        Text("\(c.min)–\(c.max)").foregroundStyle(.tertiary)
                    }.font(.system(size: 13.5)).help(c.detail + ". Press Return to set it.")
                }
            }
        }
    }
}

/// A GigE Vision camera's stream: packet size and delay, and the packets the stream has lost.
struct GigEOptions: View {
    @ObservedObject var model: CameraModel
    let state: GigEState
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Packet size").foregroundStyle(.secondary)
                IntField(title: "B", value: Binding(get: { state.packetSize }, set: { v in model.setAdvanced(.gigePacketSize(max(0, v)), v > 0 ? "Packet size \(v) B" : "Packet size negotiated") }), width: 60, live: false)
                Text("B  (0 = negotiate)").foregroundStyle(.tertiary)
            }
            .help("Bytes per network packet. Auto negotiation finds the largest the path carries: 8000 or more needs jumbo frames (MTU 9000) on this Mac's adapter and the switch.")
            HStack(spacing: 6) {
                Text("Packet delay").foregroundStyle(.secondary)
                IntField(title: "ns", value: Binding(get: { state.packetDelayNs }, set: { v in model.setAdvanced(.gigePacketDelay(max(0, v)), "Packet delay \(v) ns") }), width: 60, live: false)
                Text("ns").foregroundStyle(.tertiary)
            }
            .help("Pause between packets. Raise it when packets are lost on a slow adapter or a shared switch.")
            Text("\(state.address)   \(state.resent) resent, \(state.missing) missing packets")
                .font(.system(size: 12)).foregroundStyle(.tertiary)
        }
        .font(.system(size: 13.5))
    }
}


/// A small heading that groups the rows of a long options panel.
struct SubHeading: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.system(size: 12.5, weight: .medium)).foregroundStyle(.secondary).padding(.top, 6)
    }
}

/// The listed GenICam features of one group, each only on a camera that reports it.
struct FeatureRows: View {
    @ObservedObject var model: CameraModel
    let group: String
    var body: some View {
        ForEach(model.advanced?.features.filter { $0.group == group } ?? []) { f in
            switch f.kind {
            case .toggle:
                Toggle(f.label, isOn: Binding(get: { f.value == .flag(true) }, set: { model.setFeature(f, .flag($0)) }))
                    .font(.system(size: 13.5)).disabled(model.running).help(model.help(f.help, changing: "this setting"))
            case .integer(let lo, let hi), .real(let lo, let hi):
                HStack(spacing: 6) {
                    Text(f.label).foregroundStyle(.secondary)
                    NumberField(title: f.label, value: Binding(get: { if case .number(let x) = f.value { x / f.scale } else { 0 } },
                                                                set: { model.setFeature(f, .number(min(max($0 * f.scale, lo), hi))) }),
                                width: 60, format: .number.precision(.fractionLength(0...(f.scale > 1 ? 1 : 3))).grouping(.never), live: false)
                    Text(f.unit.isEmpty ? String(format: "%g–%g", lo / f.scale, hi / f.scale) : String(format: "%@  (%g–%g)", f.unit, lo / f.scale, hi / f.scale)).foregroundStyle(.tertiary)
                }
                .font(.system(size: 13.5)).disabled(model.running).help(model.help(f.help + " Press Return to set it.", changing: "this setting"))
            case .choice(let entries):
                Picker(f.label, selection: Binding(get: { if case .text(let t) = f.value { t } else { "" } }, set: { model.setFeature(f, .text($0)) })) {
                    ForEach(entries, id: \.self) { Text($0).tag($0) }
                }
                .font(.system(size: 13.5)).disabled(model.running).help(model.help(f.help, changing: "this setting"))
            }
        }
    }
}

/// The camera's stored settings: load one, save the current settings into one, and pick the one used at power-up.
struct StoredSettingsRows: View {
    @ObservedObject var model: CameraModel
    let caps: ChameleonCaps
    @State private var chosen = ""
    @State private var confirmSave = false
    private var name: String { caps.userSets.contains(chosen) ? chosen : (caps.userSets.first ?? "") }
    private var canSave: Bool { name.lowercased() != "default" }
    var body: some View {
        SubHeading("Stored settings")
        HStack(spacing: 6) {
            Picker("Set", selection: Binding(get: { name }, set: { chosen = $0 })) {
                ForEach(caps.userSets, id: \.self) { Text($0).tag($0) }
            }
            .font(.system(size: 13.5)).labelsHidden()
            Button("Load") { model.setChameleon { $0.loadUserSet = name } }.buttonStyle(ChipStyle()).disabled(model.running)
                .help(model.running ? "Stop the run to load stored settings" : "Load this set. Gain, pixel format, binning and the region come back as the camera holds them.")
            Button("Save") { confirmSave = true }.buttonStyle(ChipStyle()).disabled(model.running || !canSave)
                .help(model.running ? "Stop the run to save settings" : canSave ? "Write the camera's current settings into this set, replacing what it holds" : "The Default set is the camera's factory setting and cannot be saved")
        }
        .alert("Save the settings to \(name)?", isPresented: $confirmSave) {
            Button("Save") { model.setAdvanced(.userSetSave(name), "Settings saved to \(name)") }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The camera's current settings replace what \(name) holds, and stay in the camera when it is switched off.")
        }
        if let d = model.advanced?.userSetDefault {
            Picker("Start with", selection: Binding(get: { d }, set: { model.setAdvanced(.userSetDefault($0), "The camera starts with \($0)") })) {
                ForEach(caps.userSets, id: \.self) { Text($0).tag($0) }
            }
            .font(.system(size: 13.5)).disabled(model.running)
            .help(model.help("The stored set the camera loads when it is switched on", changing: "the stored set"))
        }
    }
}

/// An output line that shows the exposure (for a flash or a log), on a camera that has one.
struct OutputLineRows: View {
    @ObservedObject var model: CameraModel
    let caps: StrobeCaps
    var body: some View {
        SubHeading("Output line")
        Toggle("Show the exposure on an output line", isOn: Binding(get: { model.strobe.enabled }, set: { v in model.setStrobe { $0.enabled = v } }))
            .font(.system(size: 13.5))
            .help("The camera raises a line while the sensor exposes, to fire a flash or to log each exposure.")
        if model.strobe.enabled {
            if caps.lines.count > 1 {
                HStack(spacing: 6) {
                    Text("Line").font(.system(size: 13.5)).foregroundStyle(.secondary)
                    Segmented(selection: Binding(get: { model.strobe.line }, set: { v in model.setStrobe { $0.line = v } }), options: caps.lines.map { ($0, $0.replacingOccurrences(of: "Line", with: "")) })
                }.help("The output line, as the camera names it")
            }
            if caps.sources.count > 1 {
                Picker("Shows", selection: Binding(get: { model.strobe.source }, set: { v in model.setStrobe { $0.source = v } })) {
                    ForEach(caps.sources, id: \.self) { Text($0).tag($0) }
                }
                .font(.system(size: 13.5)).help("What the line follows. ExposureActive is high while the sensor exposes.")
            }
            if caps.hasInverter {
                Toggle("Invert", isOn: Binding(get: { model.strobe.invert }, set: { v in model.setStrobe { $0.invert = v } }))
                    .font(.system(size: 13.5)).help("Swap the active level of the line")
            }
            if caps.delayRange != nil {
                HStack(spacing: 6) {
                    Text("Delay").foregroundStyle(.secondary)
                    NumberField(title: "µs", value: Binding(get: { model.strobe.delay }, set: { v in model.setStrobe { $0.delay = v } }), width: 70,
                                format: .number.precision(.fractionLength(0...1)).grouping(.never), minimum: 0, live: false)
                    Text("µs").foregroundStyle(.tertiary)
                }.font(.system(size: 13.5)).help("The wait from the start of the exposure to the edge on the line. Press Return to set it.")
            }
            if caps.durationRange != nil {
                HStack(spacing: 6) {
                    Text("Duration").foregroundStyle(.secondary)
                    NumberField(title: "µs", value: Binding(get: { model.strobe.duration }, set: { v in model.setStrobe { $0.duration = v } }), width: 70,
                                format: .number.precision(.fractionLength(0...1)).grouping(.never), minimum: 0, live: false)
                    Text("µs  (0 = exposure)").foregroundStyle(.tertiary)
                }.font(.system(size: 13.5)).help("How long the line stays active, when the camera allows a set length. Press Return to set it.")
            }
        }
    }
}
