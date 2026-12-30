import SwiftUI
import Combine
import AppKit
import AstroCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let shared = CameraModel()
    var model: CameraModel? { shared }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// With the cooler on, asks whether to warm the sensor before quitting. A sudden stop from deep cooling
    /// is hard on the sensor, so warming is the default.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            guard let m = model else { return .terminateNow }
            guard m.connected, m.cooling?.on == true, ProcessInfo.processInfo.environment["ASTRO_SNAPSHOT"] == nil else {
                m.shutdown(warm: false)
                return .terminateNow
            }
            let alert = NSAlert()
            alert.messageText = "The cooler is on."
            alert.informativeText = "Warm Up and Quit tells the camera to ramp the cooler down. The camera does this itself after the app quits, as long as it keeps its 12 V supply."
            alert.addButton(withTitle: "Warm Up and Quit")
            alert.addButton(withTitle: "Quit, Leave Cooler On")
            alert.addButton(withTitle: "Cancel")
            switch alert.runModal() {
            case .alertFirstButtonReturn: m.shutdown(warm: true); return .terminateNow
            case .alertSecondButtonReturn: m.shutdown(warm: false); return .terminateNow
            default: return .terminateCancel
            }
        }
    }

    /// Debug hook for checking the layout: ASTRO_SNAPSHOT=out.png draws the window into a PNG and quits.
    /// ASTRO_SIM=1 connects the simulated camera and takes one frame; ASTRO_OPEN=file.fits opens a file;
    /// ASTRO_STAR=x,y measures a star; ASTRO_BOX=x,y,w,h draws a box; ASTRO_SUBFRAME=1 makes the box the readout region.
    func applicationDidFinishLaunching(_ notification: Notification) {
        let env = ProcessInfo.processInfo.environment
        MainActor.assumeIsolated {
            guard let m = model else { return }
            if env["ASTRO_SIM"] != nil {
                m.selection = "sim"
                if let k = env["ASTRO_SCENE"], let kind = SimSceneKind(rawValue: k) { m.simScene.kind = kind }
                if env["ASTRO_BGMODEL"] != nil { m.bgShowModel = true }
                m.connect()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    MainActor.assumeIsolated {
                        if let e = env["ASTRO_EXP"].flatMap(Double.init) { m.exposure = e }
                        m.expose()
                    }
                }
            } else if let f = env["ASTRO_OPEN"] {
                m.open(URL(fileURLWithPath: f))
            } else {
                m.rescan(connectIfOne: true)
            }
        }
        if env["ASTRO_SWEEP"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { MainActor.assumeIsolated { if let m = self.model { self.sweep(m) } } }
        }
        guard let out = env["ASTRO_SNAPSHOT"] else { return }
        let wait = Double(env["ASTRO_WAIT"] ?? "") ?? 6
        DispatchQueue.main.asyncAfter(deadline: .now() + wait - 1.5) {
            MainActor.assumeIsolated {
                guard let m = self.model else { return }
                if let s = env["ASTRO_STAR"]?.split(separator: ",").compactMap({ Double($0) }), s.count == 2 {
                    m.measureStar(at: CGPoint(x: s[0], y: s[1]))
                    if env["ASTRO_ANNULUS"] != nil { m.showAnnulus = true }
                    // ASTRO_PROFILE=out.png draws the profile window's content into a PNG as well.
                    if let pp = env["ASTRO_PROFILE"] {
                        let r = ImageRenderer(content: ProfileView(model: m, logScale: env["ASTRO_PROFILE_LOG"] != nil, binned: env["ASTRO_PROFILE_BIN"] != nil).frame(width: 680, height: 500))
                        r.scale = 2
                        if let cg = r.cgImage {
                            let rep = NSBitmapImageRep(cgImage: cg)
                            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: pp))
                        }
                    }
                }
                if let b = env["ASTRO_BOX"]?.split(separator: ",").compactMap({ Int($0) }), b.count == 4 {
                    m.box = PixelRect(x: b[0], y: b[1], width: b[2], height: b[3])
                }
                if env["ASTRO_SUBFRAME"] != nil { m.useBoxAsSubframe() }
                if env["ASTRO_SUBFRAME"] == "2" { m.expose() }
                if let st = env["ASTRO_STRETCH"], let s = Stretch(rawValue: st) { m.stretch = s }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
            guard let window = NSApp.windows.first(where: { $0.isVisible }), let view = window.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(2) }
            view.cacheDisplay(in: view.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
            exit(0)
        }
    }
}

extension AppDelegate {
    /// Debug: changes the black level 60 times in one second, as a fast drag would, and prints how far the
    /// display falls behind and the longest stall of the main thread.
    @MainActor func sweep(_ m: CameraModel) {
        var sub: AnyCancellable?
        var publishes: [Date] = []
        sub = m.$display.dropFirst().sink { _ in publishes.append(Date()) }
        let b0 = m.black, w0 = m.white
        var i = 0, last = Date(), worst = 0.0
        Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { t in
            MainActor.assumeIsolated {
                let now = Date(); worst = max(worst, now.timeIntervalSince(last)); last = now
                i += 1
                m.setLevels(black: b0 + Double(i % 20), white: w0)
                if i == 60 {
                    t.invalidate()
                    let end = Date()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        let lag = (publishes.last ?? end).timeIntervalSince(end)
                        FileHandle.standardError.write(String(format: "sweep: %d redraws shown for 60 changes; last shown %.0f ms after the last change; longest main-thread gap %.0f ms",
                                     publishes.count, 1000 * lag, 1000 * worst).data(using: .utf8)!)
                        fflush(stdout)
                        _ = sub
                    }
                }
            }
        }
    }
}

struct ContentView: View {
    @ObservedObject var model: CameraModel
    var body: some View {
        HStack(spacing: 0) {
            ControlColumn(model: model).frame(width: 320)
            Rectangle().fill(Theme.rule).frame(width: 1)
            VStack(spacing: 0) {
                ImageToolbar(model: model)
                ImageCanvas(model: model).clipped()
                StatusBar(model: model, pointer: model.pointer)
            }
            Rectangle().fill(Theme.rule).frame(width: 1)
            InspectorColumn(model: model).frame(width: 320)
        }
        .frame(minWidth: 1220, minHeight: 760)
        .preferredColorScheme(.dark)
        .tint(Theme.accent)
    }
}

/// Display settings over the image, one labeled row each: the stretch (the shape of the curve from black
/// to white), the range (how the black and white levels are chosen), and the colors.
struct ImageToolbar: View {
    @ObservedObject var model: CameraModel
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                RowLabel("Stretch")
                Segmented(selection: $model.stretch, options: Stretch.allCases.map { ($0, $0.label) })
                    .help("The curve from the black level to the white level. Linear, Sqrt, Squared, Asinh and Log are fixed curves; Hist eq follows the frame's histogram, so each shade covers approximately the same number of pixels.")
                Spacer(minLength: 8)
                smooth
                grid
                Button("Fit") { model.fitRequest += 1 }.buttonStyle(ChipStyle())
                    .help("Fit the frame to the window (⌘0, or double-click the image). Scroll to zoom, drag to move, click a source to measure it.")
            }
            HStack(spacing: 6) {
                RowLabel("Range")
                Segmented(selection: $model.autoLevels, options: AutoLevels.allCases.map { ($0, $0.short) })
                    .help("How the black and white levels are set: percentiles of the frame, a range set by the background noise (Astro), min to max, or manual levels")
                Segmented(selection: $model.holdLevels, options: [(false, "Adapt"), (true, "Fixed")])
                    .disabled(model.autoLevels == .manual)
                    .padding(.leading, 8)
                    .help("Adapt: each new frame sets its own black and white levels with the chosen range. Fixed: new frames keep the current levels, so frames can be compared as exposures change.")
                Spacer(minLength: 0)
            }
            ScaleBar(model: model)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Theme.paper)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.rule).frame(height: 1) }
    }

    /// Display smoothing: a menu of filters, and the filter's size once one is on.
    @ViewBuilder private var smooth: some View {
        let on = model.smoothFilter != .off
        Menu {
            ForEach(SmoothFilter.allCases) { f in
                Button { model.smoothFilter = f } label: {
                    if f == model.smoothFilter { Label(f.label, systemImage: "checkmark") } else { Text(f.label) }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(on ? model.smoothFilter.label : "Smooth")
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
        }
        .menuStyle(.button)
        .buttonStyle(ChipStyle(selected: on))
        .fixedSize()
        .help("Smooth the displayed image (and PNG files) with a box, Gaussian or median filter. The data, statistics and FITS files are not smoothed.")
        if on {
            NumberField(title: "size", value: $model.smoothSize, width: 44,
                        format: .number.precision(.fractionLength(0...1)).grouping(.never))
                .help(model.smoothFilter.sizeHelp)
            Text("px").font(.system(size: 12.5)).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var grid: some View {
        Button { model.showGrid.toggle() } label: { Label("Grid", systemImage: "grid") }.buttonStyle(ChipStyle(selected: model.showGrid))
            .help("Grid lines on the image, every set number of sensor pixels from the sensor's corner")
        if model.showGrid {
            let u = model.unitPerPixel ?? 1
            NumberField(title: "spacing", value: Binding(get: { (model.gridSize * u * 100).rounded() / 100 },
                                                         set: { model.gridSize = max($0 / u, 1) }), width: 60,
                        format: .number.precision(.fractionLength(0...2)).grouping(.never))
                .help("Grid spacing, in the units chosen at the bottom right")
            Text((model.unitPerPixel == nil ? LengthUnit.px : model.units).suffix.trimmingCharacters(in: .whitespaces))
                .font(.system(size: 12.5)).foregroundStyle(.secondary)
        }
    }
}

/// The name at the start of a toolbar row.
struct RowLabel: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text.uppercased())
            .font(.system(size: 11, weight: .semibold)).tracking(0.8)
            .foregroundStyle(Theme.heading)
            .frame(width: 64, alignment: .leading)
    }
}

/// The third toolbar row: the color map, a color bar from the black level to the white level, and Invert.
struct ScaleBar: View {
    @ObservedObject var model: CameraModel
    var body: some View {
        HStack(spacing: 8) {
            RowLabel("Color").padding(.trailing, -2)
            Segmented(selection: $model.colorMap, options: ColorMap.front.map { ($0, $0.label) })
                .help("Color map")
            otherMaps
            Text(level(model.black)).font(.system(size: 12).monospacedDigit()).foregroundStyle(Theme.heading)
                .help("Black level")
            colorBar
            Text(level(model.white)).font(.system(size: 12).monospacedDigit()).foregroundStyle(Theme.heading)
                .help("White level")
            Button("Invert") { model.invert.toggle() }.buttonStyle(ChipStyle(selected: model.invert)).help("Reverse the color bar")
        }
    }

    private func level(_ v: Double) -> String { String(format: "%.0f", v) }

    /// The Other menu: the remaining color maps, each with a swatch. It shows the chosen map's name, highlighted,
    /// when that map is one of these.
    private var otherMaps: some View {
        let chosen = ColorMap.others.contains(model.colorMap)
        return Menu {
            ForEach(ColorMap.others) { m in
                Button { model.colorMap = m } label: {
                    Label { Text(m.label) }
                          icon: { Image(nsImage: Self.swatch(m)) }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(chosen ? model.colorMap.label : "Other")
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
        }
        .menuStyle(.button)
        .buttonStyle(ChipStyle(selected: chosen))
        .fixedSize()
        .help("More color maps")
    }

    /// A small strip of the map, for the menu.
    private static func swatch(_ m: ColorMap) -> NSImage {
        let w = 48, h = 12
        let img = NSImage(size: NSSize(width: w, height: h))
        img.lockFocus()
        let pal = m.palette
        for i in 0..<w {
            let c = pal[i * 255 / (w - 1)]
            NSColor(red: CGFloat(c.0) / 255, green: CGFloat(c.1) / 255, blue: CGFloat(c.2) / 255, alpha: 1).setFill()
            NSRect(x: i, y: 0, width: 1, height: h).fill()
        }
        img.unlockFocus()
        return img
    }

    @State private var dragStart: (black: Double, white: Double)?
    private var manual: Bool { model.autoLevels == .manual }

    /// In manual levels the bar can be dragged: sideways moves both levels together (brightness), up narrows
    /// the range and down widens it (contrast), about the middle of the range.
    private var colorBar: some View {
        GeometryReader { g in
            LinearGradient(stops: stops, startPoint: .leading, endPoint: .trailing)
                .overlay(Rectangle().stroke(manual ? Theme.accent.opacity(0.7) : Theme.rule, lineWidth: 1))
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 1)
                    .onChanged { v in
                        guard manual else { return }
                        let start = dragStart ?? (model.black, model.white)
                        dragStart = start
                        let span0 = max(start.white - start.black, 1)
                        let center = (start.black + start.white) / 2 - v.translation.width / max(g.size.width, 1) * span0
                        let span = max(span0 * exp(v.translation.height / 80), 2)
                        model.setLevels(black: (center - span / 2).rounded(), white: (center + span / 2).rounded())
                    }
                    .onEnded { _ in dragStart = nil })
                .onHover { inside in
                    if inside && manual { NSCursor.openHand.set() } else { NSCursor.arrow.set() }
                }
        }
        .frame(height: 12)
        .help(manual ? "Drag sideways to move the levels, up for more contrast, down for less"
                     : "Color bar from the black level to the white level, with the stretch applied. Choose Manual to drag it.")
    }

    /// The bar samples the stretch and the color map at 64 points, as the image does.
    private var stops: [Gradient.Stop] {
        let pal = model.colorMap.palette
        return (0..<64).map { i in
            let x = Double(i) / 63
            let y = model.displayValue(x)
            let c = pal[Int((y * 255).rounded())]
            return .init(color: Color(red: Double(c.0) / 255, green: Double(c.1) / 255, blue: Double(c.2) / 255), location: x)
        }
    }
}

struct StatusBar: View {
    @ObservedObject var model: CameraModel
    @ObservedObject var pointer: Pointer
    var body: some View {
        HStack(spacing: 14) {
            if let p = pointer.at {
                if model.units == .px || model.unitPerPixel == nil {
                    Text("x \(p.x)   y \(p.y)   value \(p.value)").font(.system(size: 13, design: .monospaced))
                    if let f = model.frame, f.binX > 1 || f.x != 0 || f.y != 0 {
                        Text("sensor \(f.x + p.x * f.binX), \(f.y + p.y * f.binY)").monospacedDigit().foregroundStyle(.secondary)
                    }
                } else if let f = model.frame {
                    // Positions from the sensor's corner, at the pixel center.
                    let sx = Double(f.x) + (Double(p.x) + 0.5) * Double(f.binX), sy = Double(f.y) + (Double(p.y) + 0.5) * Double(f.binY)
                    Text("x \(model.length(sx))   y \(model.length(sy))   value \(p.value)").font(.system(size: 13, design: .monospaced))
                }
            }
            Spacer()
            if let m = model.star {
                // The number to watch while focusing.
                Text("FWHM \(model.length(m.fwhm * Double(model.frame?.binX ?? 1), decimals: 2))")
                    .monospacedDigit().foregroundStyle(m.saturated ? Theme.warn : Theme.text)
                    .help(m.saturated ? "FWHM of the source, which is saturated: an underestimate" : "FWHM of the source being followed")
            }
            if model.processingBackground {
                ProgressView().controlSize(.small).help("Removing the background")
            }
            if model.running { Text(model.looping ? "looping" : "exposing").foregroundStyle(Theme.accent) }
            Segmented(selection: $model.units, options: LengthUnit.allCases.map { ($0, $0.label) })
                .help("Units for positions and sizes on the image: sensor pixels, microns on the sensor, or arcseconds on the sky")
            if model.units == .um && model.pixelMicrons == nil {
                Text("no pixel size").foregroundStyle(Theme.warn).help("Neither the camera nor the file gives a pixel size, so lengths stay in pixels")
            }
            if model.units == .arcsec {
                NumberField(title: "″/px", value: $model.plateScale, width: 64,
                            format: .number.precision(.fractionLength(0...4)).grouping(.never))
                    .help("Plate scale: arcseconds per sensor pixel, for this camera and lens. Until it is set, lengths stay in pixels.")
                Text("″/px").foregroundStyle(model.plateScale > 0 ? Color.secondary : Theme.warn)
            }
        }
        .font(.system(size: 13))
        .padding(.horizontal, 10)
        .frame(height: 32)                         // fixed, so the bar stays put when the pointer leaves the image
        .background(Theme.paper)
        .overlay(alignment: .top) { Rectangle().fill(Theme.rule).frame(height: 1) }
    }
}

/// The Image menu. A struct of its own, so the Annulus check mark follows the model.
struct ImageCommands: Commands {
    @ObservedObject var model: CameraModel
    var body: some Commands {
        CommandMenu("Image") {
            Button("Fit to Window") { model.fitRequest += 1 }.keyboardShortcut("0")
            Button("Reset Display") { model.resetDisplay() }.keyboardShortcut("r", modifiers: [.command, .shift])
            Divider()
            Toggle("Show Annulus", isOn: $model.showAnnulus).keyboardShortcut("a", modifiers: [.command, .shift])
            Button("Clear Source") { model.measureStar(at: nil) }.keyboardShortcut("k").disabled(model.star == nil)
            Button("Clear Box") { model.box = nil }.keyboardShortcut("k", modifiers: [.command, .shift]).disabled(model.box == nil)
        }
    }
}

@main
struct AstrocamApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    private var model: CameraModel { delegate.shared }

    var body: some Scene {
        Window("Atik Camera", id: "main") {
            ContentView(model: model)
        }
        .defaultSize(width: 1440, height: 900)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open FITS…") { model.openFile() }.keyboardShortcut("o")
            }
            CommandGroup(replacing: .saveItem) {
                Button("Save Frame") { model.save() }.keyboardShortcut("s")
                Button("Save Frame As…") { model.saveAs() }.keyboardShortcut("s", modifiers: [.command, .shift])
            }
            CommandMenu("Camera") {
                Button("Expose") { model.expose() }.keyboardShortcut(.return, modifiers: .command)
                Button("Loop") { model.expose(loop: true) }.keyboardShortcut("l")
                Button("Stop") { model.stop() }.keyboardShortcut(".")
                Divider()
                Button("Rescan USB") { model.rescan() }
                Button("Disconnect") { model.disconnect() }
            }
            ImageCommands(model: model)
        }
        Window("Source Profile", id: "profile") {
            ProfileView(model: model)
        }
        .defaultSize(width: 680, height: 500)
        .windowResizability(.contentMinSize)
    }
}
