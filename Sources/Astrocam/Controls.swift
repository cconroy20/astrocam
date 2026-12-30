import SwiftUI
import Charts
import AstroCore

/// The left column: camera, cooling, exposure, sensor and saving.
struct ControlColumn: View {
    @ObservedObject var model: CameraModel

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                if model.connected && ProcessInfo.processInfo.environment["ASTRO_OPTIONS"] != nil { OptionsPanel(model: model) }   // snapshot hook
                CameraPanel(model: model)
                if model.connected { CoolingPanel(model: model) }
                if model.connected && model.isSimulated { SimulatorPanel(model: model) }
                if model.connected {
                    SensorPanel(model: model)
                    OptionsPanel(model: model)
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
                    .help(String(format: "%@ %@, %.2f µm pixels, Atik SDK %d", p.manufacturer, p.model, p.pixelX, p.sdkVersion))
                Readout("Sensor", "\(p.width) × \(p.height)")
                Button("Disconnect") { model.disconnect() }.buttonStyle(ChipStyle()).disabled(model.running)
                    .help("Release the camera so other programs can use it")
            } else {
                Picker("", selection: $model.selection) {
                    ForEach(model.choices) { Text($0.name).tag($0.id) }
                }
                .labelsHidden()
                HStack {
                    Button("Connect") { model.connect() }.buttonStyle(ChipStyle(active: true))
                        .help("Connect to the selected camera. An Atik needs its 12 V supply as well as USB.")
                    Button("Rescan USB") { model.rescan() }.buttonStyle(ChipStyle()).help("Look for cameras on USB again")
                    if model.busy { ProgressView().controlSize(.small) }
                }
                .disabled(model.busy)
            }
        }
    }
}

struct CoolingPanel: View {
    @ObservedObject var model: CameraModel
    var body: some View {
        Panel("Cooling") {
            let c = model.cooling
            Readout("Sensor", c?.temperature.map { String(format: "%.2f °C", $0) } ?? "–")
            Readout("Cooler", c.map { $0.warming ? "warming up" : ($0.on ? "on" : "off") } ?? "–")
            Readout("Power", c?.power.map { String(format: "%.0f%%", 100 * $0) } ?? "–")
            HStack(spacing: 6) {
                Text("Setpoint").font(.system(size: 13.5)).foregroundStyle(.secondary)
                NumberField(title: "°C", value: $model.setpoint, width: 52, format: .number.precision(.fractionLength(0...1)))
                Text("°C").font(.system(size: 13.5)).foregroundStyle(.secondary)
                Spacer()
                Button("Cool") { model.startCooling() }.buttonStyle(ChipStyle()).help("Turn the cooler on and hold the sensor at the setpoint")
                Button("Warm Up") { model.warmUp() }.buttonStyle(ChipStyle()).disabled(!(c?.on ?? false))
                    .help("Ramp the cooler down gently, then switch it off")
            }
        }
    }
}

struct ExposurePanel: View {
    @ObservedObject var model: CameraModel
    private var quick: [Double] { [CameraModel.minExposure, 0.01, 0.1, 1, 10, 60] }

    var body: some View {
        Panel("Exposure") {
            HStack(spacing: 6) {
                Text("Time").font(.system(size: 13.5)).foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
                NumberField(title: "s", value: $model.exposure, width: 76, minimum: CameraModel.minExposure)
                Text("s").font(.system(size: 13.5)).foregroundStyle(.secondary)
            }
            .help("Exposure time in seconds")
            HStack(spacing: 4) {
                ForEach(quick, id: \.self) { q in
                    Button(q < 1 ? String(format: "%g", q) : String(format: "%.0f", q)) { model.exposure = q }
                        .buttonStyle(ChipStyle(selected: model.exposure == q))
                        .help("\(String(format: "%g", q)) s")
                }
            }
            Toggle("Subframe", isOn: $model.useSubframe).font(.system(size: 13.5))
                .help("Read out only part of the sensor. x, y, width and height are in sensor pixels. Drag the dashed outline on the image to move it, or its edges to resize it.")
            if model.useSubframe {
                HStack(spacing: 4) {
                    Text("x").foregroundStyle(.secondary); IntField(title: "x", value: $model.subframe.x, width: 52)
                    Text("y").foregroundStyle(.secondary); IntField(title: "y", value: $model.subframe.y, width: 52)
                }.font(.system(size: 13.5))
                HStack(spacing: 4) {
                    Text("w").foregroundStyle(.secondary); IntField(title: "w", value: $model.subframe.width, width: 52)
                    Text("h").foregroundStyle(.secondary); IntField(title: "h", value: $model.subframe.height, width: 52)
                }.font(.system(size: 13.5))
                Button("Center") {
                    if let p = model.props {
                        model.subframe.x = (p.width - model.subframe.width) / 2
                        model.subframe.y = (p.height - model.subframe.height) / 2
                    }
                }.buttonStyle(ChipStyle()).help("Center the region on the sensor")
            }
            HStack(spacing: 6) {
                Text("Frames").font(.system(size: 13.5)).foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
                IntField(title: "n", value: $model.count, width: 48)
                Text("gap").font(.system(size: 13.5)).foregroundStyle(.secondary)
                NumberField(title: "s", value: $model.interval, width: 48)
                Text("s").font(.system(size: 13.5)).foregroundStyle(.secondary)
            }
            .help("Number of frames for Expose, and the wait between the end of one frame and the start of the next")
            HStack {
                Button(model.count > 1 ? "Expose \(model.count)" : "Expose") { model.expose() }
                    .buttonStyle(ChipStyle(active: true))
                    .disabled(!model.canExpose)
                    .help("Take the set number of frames (⌘↩)")
                Button("Loop") { model.expose(loop: true) }.buttonStyle(ChipStyle()).disabled(!model.canExpose)
                    .help("Expose again and again until Stop (⌘L)")
                Button("Stop") { model.stop() }.buttonStyle(ChipStyle())
                    .disabled(!model.running)
                    .help("Abort the exposure now (⌘.)")
            }
            if model.running { ExposureProgressView(model: model) }
        }
    }
}

struct ExposureProgressView: View {
    @ObservedObject var model: CameraModel
    var body: some View {
        let p = model.progress
        let total = max(model.exposure, CameraModel.minExposure)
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

    private func phaseText(_ p: ExposureProgress) -> String {
        switch p.phase {
        case .exposing: return p.remaining > 0.05 ? String(format: "exposing, %.1f s left", p.remaining) : "exposing"
        case .downloading, .reading: return "reading out, \(p.download)%"
        case .waiting: return model.exposureStarted == nil ? "waiting for the next frame" : "starting"
        case .flushing: return "flushing"
        case .idle: return "starting"
        case .error: return "camera error"
        }
    }
}

struct SensorPanel: View {
    @ObservedObject var model: CameraModel
    var body: some View {
        Panel("Gain/offset", collapsed: true) {
            if let g = model.gain {
                Picker("Presets", selection: $model.gainMode) {
                    ForEach(GainMode.allCases) { m in
                        if let v = g.presets[m] { Text("\(m.label) (\(v.gain), \(v.offset))").tag(m) } else { Text(m.label).tag(m) }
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
    var body: some View {
        Panel("Save file", collapsed: true) {
            HStack(spacing: 6) {
                Text("Format").foregroundStyle(.secondary).frame(width: 46, alignment: .leading)
                Segmented(selection: $model.saveFormat, options: SaveFormat.allCases.map { ($0, $0.label) })
            }
            .font(.system(size: 13.5))
            .help("FITS holds the data. PNG is the frame as displayed: stretch, levels, color map and Invert, at full resolution. Both writes the two files under one name.")
            Toggle("Save each frame", isOn: $model.autosave).font(.system(size: 13.5)).help("Write each new frame in the chosen format as soon as it is read out")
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
                TextField("", text: $model.prefix).textFieldStyle(.roundedBorder)
            }.font(.system(size: 13.5)).help("Text at the start of each file name")
            HStack(spacing: 6) {
                Text("Object").foregroundStyle(.secondary).frame(width: 46, alignment: .leading)
                TextField("", text: $model.object).textFieldStyle(.roundedBorder)
            }.font(.system(size: 13.5)).help("Object name for lights: goes in the file name and the OBJECT keyword")
            HStack {
                Button("Save Frame") { model.save() }.buttonStyle(ChipStyle()).disabled(model.frame == nil)
                    .help(model.frame.map { "Save as " + model.fileName(for: $0).replacingOccurrences(of: ".fits", with: model.saveFormat == .fits ? ".fits" : model.saveFormat == .png ? ".png" : ".fits and .png") + " (⌘S)" } ?? "Save the frame shown (⌘S)")
                Button("Save As…") { model.saveAs() }.buttonStyle(ChipStyle()).disabled(model.frame == nil)
                    .help("Save the frame shown under a name you choose; end it in .fits or .png (⇧⌘S)")
            }
        }
    }
}

/// Every setting the camera reports, including those the other panels do not cover.
struct OptionsPanel: View {
    @ObservedObject var model: CameraModel
    @State private var edits: [UInt16: Int] = [:]

    var body: some View {
        Panel("All camera options", collapsed: true, onExpand: { model.refreshAdvanced() }) { content }
    }

    @ViewBuilder private var content: some View {
        if let caps = model.caps {
            let has = caps.cameraList.filter(\.1).map(\.0)
            Readout("Hardware", has.isEmpty ? "none" : "\(has.count) flags")
                .help(has.isEmpty ? "The camera reports no optional hardware: no shutter, preview mode, window heater or 8-bit download." :
                        "The camera reports: " + has.joined(separator: ", "))
            Readout("Cooler", String(format: "flags 0x%x", caps.coolingFlags))
                .help("Cooler: " + caps.coolingList.filter(\.1).map(\.0).joined(separator: ", "))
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
            .help("Power mode of the sensor electronics. PowerSave switches off circuits not needed during the exposure, for the lowest noise.")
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
