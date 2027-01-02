import SwiftUI
import Charts
import AstroCore

/// The measured source's radial profile, in its own window: each pixel's value above the sky vs. its
/// distance from the centroid, out to the edge of the sky annulus. It follows the source as new frames arrive.
/// The points can be averaged in radial bins, and the axis ranges set by hand.
struct ProfileView: View {
    @ObservedObject var model: CameraModel
    @State private var logScale: Bool
    @State private var binned = false
    @State private var binWidth = 1.0                   // sensor pixels
    // Hand-set axis ends; nil is automatic.
    @State private var xLo: Double?
    @State private var xHi: Double?
    @State private var yLo: Double?
    @State private var yHi: Double?

    init(model: CameraModel, logScale: Bool = false, binned: Bool = false) {
        self.model = model
        _logScale = State(initialValue: logScale)
        _binned = State(initialValue: binned)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let f = model.frame, let m = model.star {
                let all = StarMeter.profile(f, m)
                let points = Self.thinned(all, core: 2 * m.fwhm).filter { !logScale || $0.v > 0 }
                let auto = autoDomains(m, points)
                let x = domain(auto.x, xLo, xHi), y = domain(auto.y, yLo, yHi)
                header(m)
                controls(auto: auto)
                HStack(spacing: 4) {
                    Text("ADU above sky")
                        .font(.system(size: 13.5)).foregroundStyle(.white)
                        .fixedSize().rotationEffect(.degrees(-90)).frame(width: 18)
                    chart(m, points, mean: binned ? bins(all) : [], x: x, y: y)
                }
            } else {
                Spacer()
                Text("Click a source in the image to measure it.")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity)
                Spacer()
            }
        }
        .padding(16)
        .frame(minWidth: 620, minHeight: 440)
        .background(Theme.panel)
        .font(.system(size: 13.5))
        .onChange(of: logScale) { _, _ in xLo = nil; xHi = nil; yLo = nil; yHi = nil }
    }

    /// At most a few thousand points to draw, since a wide annulus holds hundreds of thousands of pixels. Pixels within
    /// `core` of the center are kept as far as possible and the sky is thinned. The mean profile uses them all.
    static func thinned(_ pts: [(r: Double, v: Double)], core: Double, limit: Int = 3000) -> [(r: Double, v: Double)] {
        guard pts.count > limit else { return pts }
        let inner = pts.filter { $0.r <= core }, outer = pts.filter { $0.r > core }
        func every(_ p: [(r: Double, v: Double)], _ n: Int) -> [(r: Double, v: Double)] {
            let step = Swift.max(1, (p.count + n - 1) / Swift.max(n, 1))
            return stride(from: 0, to: p.count, by: step).map { p[$0] }
        }
        return every(inner, limit / 2) + every(outer, limit / 2)
    }

    private var bin: Double { Double(model.frame?.binX ?? 1) }
    /// The chosen unit per frame pixel: measurements are in frame pixels, which binning makes larger than the sensor's.
    private var scale: Double { (model.unitPerPixel ?? 1) * bin }
    private var unit: String { (model.unitPerPixel == nil ? LengthUnit.px : model.units).label }

    // MARK: - Ranges

    /// The automatic ranges: out to the sky annulus's outer edge, and from the sky (or the faintest point on a
    /// log axis) to a little above the peak.
    private func autoDomains(_ m: StarMeasurement, _ pts: [(r: Double, v: Double)]) -> (x: ClosedRange<Double>, y: ClosedRange<Double>) {
        if logScale {
            let r0 = Swift.max((pts.map(\.r).min() ?? 0.3) * 0.8, 0.2) * scale
            let v0 = Swift.max(pts.map(\.v).min() ?? 1, 0.5)
            return (r0...(m.skyOuter * scale), v0...Swift.max(m.peak * 1.5, v0 * 10))
        }
        let low = Swift.min(0, pts.map(\.v).min() ?? 0)
        return (0...(m.skyOuter * scale), low...(m.peak * 1.08))
    }

    /// A range with any hand-set ends in place of the automatic ones; on a log axis the ends stay positive.
    private func domain(_ auto: ClosedRange<Double>, _ lo: Double?, _ hi: Double?) -> ClosedRange<Double> {
        var a = lo ?? auto.lowerBound, b = hi ?? auto.upperBound
        if logScale { a = a > 0 ? a : auto.lowerBound; b = b > 0 ? b : auto.upperBound }
        if b <= a { b = a + Swift.max(abs(a) * 0.1, 1e-6) }
        return a...b
    }

    /// Ticks at 1, 2 and 5 times each power of ten inside the range, for a log axis.
    private static func logTicks(_ r: ClosedRange<Double>) -> [Double] {
        guard r.lowerBound > 0 else { return [] }
        var v: [Double] = []
        for e in Int(Foundation.floor(log10(r.lowerBound)))...Int(Foundation.ceil(log10(r.upperBound))) {
            for k in [1.0, 2, 5] {
                let t = k * pow(10, Double(e))
                if r.contains(t) { v.append(t) }
            }
        }
        return v
    }

    // MARK: - Binning

    /// Mean radius and mean value in rings `binWidth` sensor pixels wide.
    private func bins(_ pts: [(r: Double, v: Double)]) -> [(r: Double, v: Double)] {
        let w = Swift.max(binWidth, 0.25) / bin
        var sums: [Int: (r: Double, v: Double, n: Int)] = [:]
        for p in pts {
            let k = Int(p.r / w)
            let s = sums[k] ?? (0, 0, 0)
            sums[k] = (s.r + p.r, s.v + p.v, s.n + 1)
        }
        return sums.keys.sorted().compactMap { k in
            let s = sums[k]!
            let v = s.v / Double(s.n)
            return logScale && v <= 0 ? nil : (s.r / Double(s.n), v)
        }
    }

    // MARK: - Pieces

    private func header(_ m: StarMeasurement) -> some View {
        HStack(spacing: 20) {
            stat("FWHM", model.length(m.fwhm * bin, decimals: 2))
            stat("Peak", String(format: "%.0f", m.peak) + (m.saturated ? " (saturated)" : ""), tint: m.saturated ? Theme.warn : nil)
            stat("Sky", String(format: "%.0f ± %.1f", m.sky, m.skyNoise))
            stat("S/N", String(format: "%.0f", m.snr))
            Spacer()
            Segmented(selection: $logScale, options: [(false, "Linear"), (true, "Log-log")])
                .help("Linear axes, or logarithmic on both axes to show the core and the wings together (pixels at or below the sky are left out)")
        }
    }

    private func stat(_ label: String, _ value: String, tint: Color? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label.uppercased()).font(.system(size: 11, weight: .semibold)).tracking(0.6).foregroundStyle(Theme.heading)
            Text(value).font(.system(size: 14.5).monospacedDigit()).foregroundStyle(tint ?? Theme.text)
        }
    }

    private func controls(auto: (x: ClosedRange<Double>, y: ClosedRange<Double>)) -> some View {
        let fmt = FloatingPointFormatStyle<Double>.number.precision(.significantDigits(1...4)).grouping(.never)
        func field(_ v: Binding<Double?>, _ fallback: Double) -> some View {
            NumberField(title: "", value: Binding(get: { v.wrappedValue ?? fallback }, set: { v.wrappedValue = $0 }),
                        width: 62, format: fmt)
        }
        return HStack(spacing: 6) {
            Button("Smooth") { binned.toggle() }.buttonStyle(ChipStyle(selected: binned))
                .help("Average the points in rings of the set width and draw the mean profile over them")
            if binned {
                NumberField(title: "bin", value: $binWidth, width: 44,
                            format: .number.precision(.fractionLength(0...2)).grouping(.never))
                    .help("Ring width in sensor pixels")
                Text("px").foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            Text("x").foregroundStyle(.secondary)
            field($xLo, auto.x.lowerBound).help("Left end of the distance axis, in \(unit)")
            Text("–").foregroundStyle(.secondary)
            field($xHi, auto.x.upperBound).help("Right end of the distance axis, in \(unit)")
            Text("y").foregroundStyle(.secondary).padding(.leading, 6)
            field($yLo, auto.y.lowerBound).help("Bottom of the value axis, in ADU above the sky")
            Text("–").foregroundStyle(.secondary)
            field($yHi, auto.y.upperBound).help("Top of the value axis, in ADU above the sky")
            Button("Auto") { xLo = nil; xHi = nil; yLo = nil; yHi = nil }
                .buttonStyle(ChipStyle(selected: xLo == nil && xHi == nil && yLo == nil && yHi == nil))
                .help("Fit both axes to the data again")
        }
    }

    /// `mean` is binned from all the pixels, including those at or below the sky, so it is not biased upward
    /// on a log axis.
    private func chart(_ m: StarMeasurement, _ points: [(r: Double, v: Double)], mean: [(r: Double, v: Double)],
                       x: ClosedRange<Double>, y: ClosedRange<Double>) -> some View {
        let tickStyle = StrokeStyle(lineWidth: 0.8)
        return Chart {
            // The sky annulus, shaded, and the flux aperture.
            RectangleMark(xStart: .value("r", m.skyInner * scale), xEnd: .value("r", m.skyOuter * scale))
                .foregroundStyle(Theme.accent.opacity(0.12))
            RuleMark(x: .value("aperture", m.aperture * scale))
                .foregroundStyle(Theme.second).lineStyle(StrokeStyle(lineWidth: 1.2))
            if !logScale {
                RuleMark(y: .value("sky", 0)).foregroundStyle(Theme.heading.opacity(0.5))
            }
            RuleMark(y: .value("half maximum", m.peak / 2))
                .foregroundStyle(Theme.heading.opacity(0.7))
                .annotation(position: .top, alignment: .trailing) {
                    Text("half max").font(.system(size: 12)).foregroundStyle(.white)
                }
            RuleMark(x: .value("half width", m.fwhm / 2 * scale))
                .foregroundStyle(Theme.heading.opacity(0.7))
                .annotation(position: .trailing, alignment: .top) {
                    Text("FWHM/2").font(.system(size: 12)).foregroundStyle(.white)
                }
            ForEach(Array(points.enumerated()), id: \.offset) { _, p in
                PointMark(x: .value("r", p.r * scale), y: .value("ADU", p.v))
                    .symbolSize(binned ? 8 : 12)
                    .foregroundStyle(binned ? Theme.heading.opacity(0.45) : Color.white.opacity(0.85))
            }
            ForEach(Array(mean.enumerated()), id: \.offset) { _, p in
                LineMark(x: .value("r", p.r * scale), y: .value("ADU", p.v), series: .value("", "mean"))
                    .foregroundStyle(Theme.accent).lineStyle(StrokeStyle(lineWidth: 2))
                PointMark(x: .value("r", p.r * scale), y: .value("ADU", p.v))
                    .symbolSize(22).foregroundStyle(Theme.accent)
            }
        }
        .chartXScale(domain: x, type: logScale ? .log : .linear)
        .chartYScale(domain: y, type: logScale ? .log : .linear)
        .chartXAxisLabel(position: .bottom, alignment: .center) {
            Text("distance from centroid (\(unit))").font(.system(size: 13.5)).foregroundStyle(.white)
        }
        .chartXAxis {
            if logScale {
                AxisMarks(values: Self.logTicks(x)) { _ in
                    AxisTick(length: 4, stroke: tickStyle).foregroundStyle(.white)
                    AxisValueLabel().font(.system(size: 12.5)).foregroundStyle(.white)
                }
            } else {
                AxisMarks(values: .automatic(desiredCount: 6)) { _ in
                    AxisTick(length: 4, stroke: tickStyle).foregroundStyle(.white)
                    AxisValueLabel().font(.system(size: 12.5)).foregroundStyle(.white)
                }
            }
        }
        .chartYAxis {
            if logScale {
                AxisMarks(position: .leading, values: Self.logTicks(y)) { _ in
                    AxisTick(length: 4, stroke: tickStyle).foregroundStyle(.white)
                    AxisValueLabel().font(.system(size: 12.5)).foregroundStyle(.white)
                }
            } else {
                AxisMarks(position: .leading, values: .automatic(desiredCount: 6)) { _ in
                    AxisTick(length: 4, stroke: tickStyle).foregroundStyle(.white)
                    AxisValueLabel().font(.system(size: 12.5)).foregroundStyle(.white)
                }
            }
        }
        .chartPlotStyle { $0.border(Color.white.opacity(0.9), width: 1).clipped() }
    }
}
