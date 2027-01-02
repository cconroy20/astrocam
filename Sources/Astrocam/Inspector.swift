import SwiftUI
import Charts
import AstroCore

/// The right column: display levels, frame statistics, the box, the star and the log.
struct InspectorColumn: View {
    @ObservedObject var model: CameraModel
    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 0) {
                    DisplayPanel(model: model)
                    BackgroundPanel(model: model)
                    if model.frame != nil { FramePanel(model: model) }
                    if model.box != nil { BoxPanel(model: model) }
                    if model.star != nil { StarPanel(model: model) }
                }
            }
            LogPanel(model: model)
        }
        .background(Theme.panel)
    }
}

/// Sky background removal: the model, its box size and filter, and what the estimate found.
struct BackgroundPanel: View {
    @ObservedObject var model: CameraModel
    var body: some View {
        Panel("Background") {
            Segmented(selection: $model.bgModel, options: BackgroundModel.allCases.map { ($0, $0.label) })
                .help("Remove the sky background from the display and the measurements: a constant, a tilted plane, a quadratic surface, or a mesh that follows the sky box by box. The sky keeps its median level. Files keep the raw data.")
            if model.bgModel != .off {
                HStack(spacing: 6) {
                    Text("Box").foregroundStyle(.secondary).frame(width: 46, alignment: .leading)
                    NumberField(title: "box", value: Binding(get: { model.bgBox }, set: { model.bgBox = min(max($0, 16), 2048) }),
                                width: 52, format: .number.precision(.fractionLength(0)).grouping(.never), live: false)
                    Text("px").foregroundStyle(.secondary)
                    if model.bgModel == .mesh {
                        Text("Filter").foregroundStyle(.secondary).padding(.leading, 8)
                        Segmented(selection: $model.bgFilter, options: [(1, "1"), (3, "3"), (5, "5")])
                            .help("Median filter over the grid of boxes, in boxes: smooths the mesh and removes the residue of large sources")
                    }
                }
                .font(.system(size: 13.5))
                .help("Box size in pixels. Each box gives one sky value with the stars clipped out. Make the boxes larger than the largest sources; smaller boxes follow faster changes in the sky.")
                if let b = model.bgSummary {
                    Readout("Sky level", String(format: "%.1f ± %.1f", b.level, b.noise))
                        .help("Median of the background and the typical sky noise per pixel")
                    Readout("Range", String(format: "%.1f to %.1f", b.low, b.high))
                        .help("Lowest and highest background across the frame")
                    Readout("Masked", String(format: "%.1f%% of the frame", 100 * b.masked))
                        .help("Pixels found to belong to stars and galaxies, with a margin around each, are left out of the sky estimate")
                    Readout("Boxes", "\(b.boxes - b.rejected) of \(b.boxes) used")
                        .help("Boxes rejected as covered by a large source or standing out from their neighbors are left out of the fit")
                    if (b.model == .plane || b.model == .quadratic) && b.fitted != b.model {
                        Text("Too few clear boxes for \(b.model.label); fitted \(b.fitted == .plane ? "a plane" : "a flat level"). Use smaller boxes.")
                            .font(.system(size: 12.5)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Button("Show Model") { model.bgShowModel.toggle() }.buttonStyle(ChipStyle(selected: model.bgShowModel))
                    .help("Show the background model itself in place of the corrected frame")
            }
        }
    }
}

struct DisplayPanel: View {
    @ObservedObject var model: CameraModel
    @ObservedObject private var live: StatsState
    init(model: CameraModel) { self.model = model; live = model.statsState }

    private var levelsNote: String {
        switch model.autoLevels {
        case .manual: return "Manual levels, held for new frames. Stretch and presets are above the image."
        case .zscale: return "Astro: black 2.5σ below the median background, white 10σ above it, for faint stars and structure."
        case .minmax: return "Min to max of the frame."
        default: return "Percentiles \(model.autoLevels.label) of the frame."
        }
    }

    var body: some View {
        Panel("Display levels") {
            if let s = live.stats {
                Histogram(model: model, stats: s).frame(height: 110)
                    .help(levelsNote + " Drag an orange line to move the black or white level.")
            }
        }
    }
}

/// Log-count histogram between the levels, with room on each side. The black and white levels are orange
/// lines; dragging a line moves that level. The axis holds still during a drag, so the line follows the pointer.
struct Histogram: View {
    @ObservedObject var model: CameraModel
    @ObservedObject private var live: StatsState
    let stats: Stats
    init(model: CameraModel, stats: Stats) { self.model = model; self.stats = stats; live = model.statsState }
    @State private var frozenAxis: (lo: Double, hi: Double)?
    @State private var grabbed: Int?          // 0 black, 1 white, -1 a drag that started away from both lines
    private let grabDistance: CGFloat = 8

    /// The plotted range. During a drag it is the range at the start of the drag, widened to keep a level
    /// that has been dragged past either end at that end.
    private var axis: (lo: Double, hi: Double) {
        if let f = frozenAxis { return (min(f.lo, model.black), max(f.hi, model.white)) }
        if let a = live.histAxis { return (min(a.lo, model.black), max(a.hi, model.white)) }
        let span = max(model.white - model.black, 8)
        let lo = max(Double(stats.min), model.black - 0.4 * span)
        let hi = min(Double(stats.max), model.white + 0.4 * span)
        let lo2 = min(lo, model.black)
        return (lo2, max(hi, model.white, lo2 + 8))
    }

    var body: some View {
        let (lo2, hi2) = axis
        let bins = Render.histogram(stats, lo: Int(lo2), hi: Int(hi2), bins: 160, continuous: model.frame?.real != nil)
        GeometryReader { g in
            let w = g.size.width, h = g.size.height - 14
            let peak = log10((bins.max() ?? 1) + 1)
            let xOf: (Double) -> CGFloat = { CGFloat(($0 - lo2) / (hi2 - lo2)) * w }
            let near: (CGFloat) -> Int? = { x in
                let db = abs(x - xOf(model.black)), dw = abs(x - xOf(model.white))
                if min(db, dw) > grabDistance { return nil }
                return db <= dw ? 0 : 1
            }
            ZStack(alignment: .topLeading) {
                Path { p in
                    p.move(to: CGPoint(x: 0, y: h))
                    for (i, c) in bins.enumerated() {
                        let x0 = CGFloat(i) / CGFloat(bins.count) * w, x1 = CGFloat(i + 1) / CGFloat(bins.count) * w
                        let y = h - CGFloat(log10(c + 1) / max(peak, 1e-9)) * h
                        p.addLine(to: CGPoint(x: x0, y: y)); p.addLine(to: CGPoint(x: x1, y: y))
                    }
                    p.addLine(to: CGPoint(x: w, y: h)); p.closeSubpath()
                }
                .fill(Theme.fill.opacity(0.7))
                ForEach(Array([model.black, model.white].enumerated()), id: \.offset) { i, v in
                    let thick: CGFloat = grabbed == i ? 2.5 : 1.5
                    ZStack(alignment: .top) {
                        Rectangle().fill(Theme.second).frame(width: thick, height: h)
                        Circle().fill(Theme.second).frame(width: 9, height: 9).offset(y: -2)   // a handle to grab
                    }
                    .frame(width: 9)
                    .offset(x: xOf(v) - 4.5)
                }
                HStack {
                    Text(String(format: "%.0f", lo2)); Spacer(); Text(String(format: "%.0f", hi2))
                }
                .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
                .offset(y: h + 1)
                .help("The range of values the histogram plots. The black and white levels are the orange lines.")
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { d in
                    if grabbed == nil {
                        grabbed = near(d.startLocation.x) ?? -1
                        frozenAxis = (lo2, hi2)
                    }
                    guard let f = frozenAxis else { return }
                    // Inside the plot the value follows the pointer. Past either end it grows faster the
                    // farther out the pointer goes: 60 px out adds 1.7 plotted ranges, 180 px adds 19.
                    let x = Double(d.location.x), width = Double(w), span = f.hi - f.lo
                    var v = f.lo + x / width * span
                    if x > width { v = f.hi + span * (exp((x - width) / 60) - 1) }
                    if x < 0 { v = f.lo - span * (exp(-x / 60) - 1) }
                    v = min(max(v, 0), 65535).rounded()
                    switch grabbed {
                    case 0: model.setLevels(black: min(v, model.white - 1), white: model.white)
                    case 1: model.setLevels(black: model.black, white: max(v, model.black + 1))
                    default: break
                    }
                }
                .onEnded { _ in grabbed = nil; frozenAxis = nil })
            .onContinuousHover { phase in
                if case .active(let p) = phase, near(p.x) != nil || grabbed != nil { NSCursor.resizeLeftRight.set() }
                else { NSCursor.arrow.set() }
            }
        }
    }
}

struct FramePanel: View {
    @ObservedObject var model: CameraModel
    @ObservedObject private var live: StatsState
    init(model: CameraModel) { self.model = model; live = model.statsState }

    /// A share of the frame as a percentage, with two significant figures below 1%.
    /// The saturated count, with the fraction of the frame in parentheses once it reaches 1%.
    private func saturated(_ n: Int, of total: Int) -> String {
        let p = 100 * Double(n) / Double(max(total, 1))
        return p >= 1 ? String(format: "%d px (%.1f%%)", n, p) : "\(n) px"
    }

    var body: some View {
        Panel("Frame stats") {
            if let f = model.frame, let s = live.stats {
                Text(model.sourceName.isEmpty
                     ? (f.runIndex > 0 ? "Frame \(f.runIndex) · " : "") + "\(f.kind.label) · \(CameraModel.timeLabel(f.exposure))" : model.sourceName)
                    .font(.system(size: 13.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
                Readout("Size", "\(f.width) × \(f.height)" + (f.binX > 1 ? ", bin \(f.binX)" : ""))
                if f.x != 0 || f.y != 0 || f.width * f.binX != (model.props?.width ?? f.width * f.binX) {
                    Readout("Origin", "\(f.x), \(f.y)")
                }
                Readout("Min / max", "\(s.min) / \(s.max)")
                Readout("Mean", String(format: "%.1f", s.mean))
                Readout("Median", String(format: "%.0f", s.median))
                Readout("Std dev", String(format: "%.1f", s.std))
                Readout("Saturated", s.saturated == 0 ? "none" : saturated(s.saturated, of: f.width * f.height),
                        tint: s.saturated > 0 ? Theme.warn : nil)
            }
        }
    }
}

struct BoxPanel: View {
    @ObservedObject var model: CameraModel
    @ObservedObject private var live: StatsState
    @State private var showStats = false
    init(model: CameraModel) { self.model = model; live = model.statsState }
    var body: some View {
        Panel("Box") {
            if let b = model.box, let s = live.boxStats {
                if model.units == .px || model.unitPerPixel == nil {
                    Readout("Box", "\(b.width) × \(b.height) at \(b.x), \(b.y)")
                } else {
                    let bin = Double(model.frame?.binX ?? 1)
                    Readout("Box", model.length(Double(b.width) * bin, suffix: false) + " × " + model.length(Double(b.height) * bin))
                        .help("Width and height of the box")
                }
                Readout("Mean", String(format: "%.1f", s.mean))
                Readout("Median", String(format: "%.0f", s.median))
                Readout("Std dev", String(format: "%.2f", s.std))
                Readout("Min / max", "\(s.min) / \(s.max)")
                HStack(spacing: 6) {
                    Button("Stats") { showStats.toggle() }.buttonStyle(ChipStyle(selected: showStats))
                        .help("A histogram of the counts in the box, with its statistics")
                        .popover(isPresented: $showStats, arrowEdge: .leading) { BoxStatsPopover(model: model) }
                    Button("Use as Subframe") { model.useBoxAsSubframe() }.buttonStyle(ChipStyle()).disabled(model.running || !model.connected)
                        .help(model.running ? "Stop the run first" : !model.connected ? "Connect the camera first" : "Read out only this part of the sensor from the next exposure on. Subframe, in Exposure, switches back to the full frame.")
                    Button("Clear") { showStats = false; model.box = nil }.buttonStyle(ChipStyle())
                }
            }
        }
    }
}

struct StarPanel: View {
    @ObservedObject var model: CameraModel
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Panel("Source") {
            if let m = model.star {
                let bin = Double(model.frame?.binX ?? 1)
                let ox = Double(model.frame?.x ?? 0), oy = Double(model.frame?.y ?? 0)
                Readout("Position", model.units == .px
                        ? String(format: "%.2f, %.2f", m.x, m.y)
                        : model.length(ox + (m.x + 0.5) * bin, decimals: 2, suffix: false) + ", " + model.length(oy + (m.y + 0.5) * bin, decimals: 2))
                    .help(model.units == .px ? "Centroid in frame pixels" : "Centroid from the sensor's corner")
                Readout("FWHM", model.length(m.fwhm * bin, decimals: 2)).help("Full width at half maximum, from the area above half the peak")
                Readout("Peak", String(format: "%.0f above sky", m.peak) + (m.saturated ? " (saturated)" : ""), tint: m.saturated ? Theme.warn : nil)
                    .help(m.saturated ? "Saturated: the FWHM and flux are underestimates." : "Brightest pixel above the sky")
                Readout("Sky", String(format: "%.0f ± %.1f", m.sky, m.skyNoise))
                Readout("Flux", String(format: "%.0f ADU", m.flux))
                Readout("S/N", String(format: "%.0f", m.snr))
                if model.starHistory.count > 1 {
                    StarChart(samples: model.starHistory, scale: (model.unitPerPixel ?? 1) * bin,
                              unit: (model.unitPerPixel == nil ? LengthUnit.px : model.units).label)
                }
                HStack(spacing: 6) {
                    Text("Aperture").foregroundStyle(.secondary).frame(width: 62, alignment: .leading)
                    NumberField(title: "aperture", value: Binding(get: { model.apertureRadius },
                                set: { model.setAperture($0) }), width: 46,
                                format: .number.precision(.fractionLength(0...1)).grouping(.never), live: false)
                    Text("px").foregroundStyle(.secondary)
                }
                .font(.system(size: 13.5))
                .help("Radius of the circle the flux is summed in, in sensor pixels. Make it a few times the FWHM to hold all the light.")
                HStack(spacing: 6) {
                    Text("Annulus").foregroundStyle(.secondary).frame(width: 62, alignment: .leading)
                    NumberField(title: "sky inner", value: Binding(get: { model.skyInner },
                                set: { model.setSkyInner($0) }), width: 46,
                                format: .number.precision(.fractionLength(0...1)).grouping(.never), live: false)
                    Text("to").foregroundStyle(.secondary)
                    NumberField(title: "sky outer", value: Binding(get: { model.skyOuter },
                                set: { model.setSkyOuter($0) }), width: 46,
                                format: .number.precision(.fractionLength(0...1)).grouping(.never), live: false)
                    Text("px").foregroundStyle(.secondary)
                }
                .font(.system(size: 13.5))
                .help("Inner and outer radii of the sky annulus, in sensor pixels. The sky is the median of the pixels between them.")
                HStack(spacing: 6) {
                    Button("Profile") { openWindow(id: "profile") }.buttonStyle(ChipStyle())
                        .help("Show the radial profile in its own window: each pixel's value above the sky vs. its distance from the centroid")
                    Button("Annulus") { model.showAnnulus.toggle() }.buttonStyle(ChipStyle(selected: model.showAnnulus))
                        .help("Show the flux aperture and the sky annulus on the image")
                    Button("Clear") { model.measureStar(at: nil) }.buttonStyle(ChipStyle()).help("Stop measuring this source")
                }
            }
        }
    }
}

struct StarChart: View {
    let samples: [StarSample]
    var scale = 1.0                 // chosen units per frame pixel
    var unit = "px"
    var body: some View {
        Chart {
            ForEach(samples) { s in
                LineMark(x: .value("Frame", s.frame), y: .value(unit, s.fwhm * scale))
                    .foregroundStyle(Theme.line)
            }
        }
        .chartXAxis { AxisMarks(values: .automatic(desiredCount: 4)) { _ in AxisTick(); AxisValueLabel() } }
        .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { _ in AxisTick(); AxisValueLabel() } }
        .chartYAxisLabel("FWHM (\(unit))", position: .leading)
        .frame(height: 100)
        .font(.system(size: 11.5))
    }
}

struct LogPanel: View {
    @ObservedObject var model: CameraModel
    static let time: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()
    var body: some View {
        Panel("Log") {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(model.log) { l in
                            Text("\(Self.time.string(from: l.time))  \(l.error ? "⚠ " : "")\(l.text)")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(l.error ? Theme.warn : Theme.text.opacity(0.75))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(l.id)
                        }
                    }
                }
                .onChange(of: model.log.count) { _, _ in if let last = model.log.last { proxy.scrollTo(last.id, anchor: .bottom) } }
                .onAppear { if let last = model.log.last { proxy.scrollTo(last.id, anchor: .bottom) } }
            }
            .frame(height: 250)
        }
        .overlay(alignment: .top) { Rectangle().fill(Theme.rule).frame(height: 1) }
    }
}
