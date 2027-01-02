import SwiftUI
import AppKit
import AstroCore

/// The Stats popover of the Box panel: a histogram of the raw counts in the box and a table of its statistics.
/// It follows the box and each new frame while it stays open.
struct BoxStatsPopover: View {
    @ObservedObject var model: CameraModel
    @ObservedObject private var live: StatsState
    @AppStorage("boxStatsLog") private var logY = true
    @AppStorage("boxStatsRange") private var range = "robust"     // "robust" (0.1–99.9 percent) or "full"
    init(model: CameraModel) { self.model = model; live = model.statsState }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let b = model.box, let s = live.boxStats, s.count > 0 {
                let t = BoxTable(s)
                Text(verbatim: "Box \(b.width) × \(b.height) at \(b.x), \(b.y)").font(.system(size: 13.5, weight: .semibold))
                HStack(spacing: 6) {
                    Segmented(selection: $range, options: [("robust", "0.1–99.9%"), ("full", "Min–max")])
                    Segmented(selection: $logY, options: [(true, "Log"), (false, "Linear")])
                }
                .help("The range of counts plotted, and the scale of the pixel axis")
                CountHistogram(stats: s, full: range == "full", logY: logY, mean: s.mean, median: s.median)
                    .frame(width: 400, height: 190)
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 3) {
                    ForEach(Array(stride(from: 0, to: t.rows.count, by: 2)), id: \.self) { i in
                        GridRow {
                            Readout(t.rows[i].0, t.rows[i].1, tint: t.rows[i].2)
                            if i + 1 < t.rows.count { Readout(t.rows[i + 1].0, t.rows[i + 1].1, tint: t.rows[i + 1].2) }
                        }
                    }
                }
                .frame(width: 400)
                HStack {
                    Text("Raw counts (ADU), before background removal or smoothing.")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Copy") { t.copy(box: b) }.buttonStyle(ChipStyle())
                        .help("Copy the statistics as text")
                }
                .frame(width: 400)
            } else {
                Text("No box. Shift-drag on the image to draw one.").foregroundStyle(.secondary).frame(width: 300)
            }
        }
        .padding(14)
        .background(Theme.panel)
    }
}

/// The statistics shown in the popover, with the robust ones computed from the 65536-bin histogram.
struct BoxTable {
    var rows: [(String, String, Color?)] = []
    init(_ s: Stats) {
        let mad = BoxTable.medianAbsoluteDeviation(s)
        let sum = s.mean * Double(s.count)
        rows = [
            ("Pixels", "\(s.count)", nil),
            ("Sum", String(format: "%.0f", sum), nil),
            ("Mean", String(format: "%.2f", s.mean), nil),
            ("Median", String(format: "%.0f", s.median), nil),
            ("Std dev", String(format: "%.2f", s.std), nil),
            ("Robust σ", String(format: "%.2f", 1.4826 * mad), nil),
            ("Min", "\(s.min)", nil),
            ("Max", "\(s.max)", s.saturated > 0 ? Theme.warn : nil),
            ("1% / 99%", "\(s.percentile(0.01)) / \(s.percentile(0.99))", nil),
            ("Saturated", s.saturated == 0 ? "none" : "\(s.saturated)", s.saturated > 0 ? Theme.warn : nil),
        ]
    }

    /// The median of |v − median|, found by widening a window around the median until it holds half the pixels.
    static func medianAbsoluteDeviation(_ s: Stats) -> Double {
        guard s.count > 1, s.histogram.count == 65536 else { return 0 }
        let m = Int(s.median.rounded())
        let half = (s.count + 1) / 2
        var inside = Int(s.histogram[max(0, min(65535, m))])
        var d = 0
        while inside < half && d < 65535 {
            d += 1
            if m - d >= 0 { inside += Int(s.histogram[m - d]) }
            if m + d <= 65535 { inside += Int(s.histogram[m + d]) }
        }
        return Double(d)
    }

    func copy(box b: PixelRect) {
        let text = (["Box\t\(b.width) x \(b.height) at \(b.x), \(b.y)"] + rows.map { "\($0.0)\t\($0.1)" }).joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text + "\n", forType: .string)
    }
}

/// Number of pixels vs. counts, in bins a whole number of counts wide, with tick labels on both axes.
/// The mean is marked in amber and the median in near white.
struct CountHistogram: View {
    let stats: Stats
    let full: Bool
    let logY: Bool
    let mean: Double, median: Double

    private var limits: (lo: Int, hi: Int) {
        let lo = full ? stats.min : stats.percentile(0.001)
        let hi = full ? stats.max : stats.percentile(0.999)
        // Kept inside the 65536 counts of the histogram: a saturated box has both ends at 65535.
        let a = min(lo, 65534)
        return (a, min(max(hi, a + 1), 65535))
    }

    var body: some View {
        let (lo, hi) = limits
        let width = max(1, Int((Double(hi - lo + 1) / 120).rounded(.up)))     // counts per bin
        let n = (hi - lo + 1 + width - 1) / width
        var bins = [Double](repeating: 0, count: n)
        for v in lo...hi where stats.histogram[v] > 0 { bins[(v - lo) / width] += Double(stats.histogram[v]) }
        let top = bins.max() ?? 1
        // On the log axis the baseline sits at half a pixel, so a bin of one pixel still shows.
        let yOf: (Double) -> Double = { c in
            logY ? max(0, log10(max(c, 0.5) / 0.5)) / max(log10(max(top, 1) / 0.5), 1e-9) : c / max(top, 1)
        }
        let xTicks = CountHistogram.ticks(Double(lo), Double(lo + n * width), count: 5)
        return GeometryReader { g in
            let left: CGFloat = 46, bottom: CGFloat = 18
            let w = g.size.width - left, h = g.size.height - bottom
            let xOf: (Double) -> CGFloat = { left + CGFloat(($0 - Double(lo)) / Double(n * width)) * w }
            ZStack(alignment: .topLeading) {
                Path { p in
                    for (i, c) in bins.enumerated() where c > 0 {
                        let x0 = left + CGFloat(i) / CGFloat(n) * w, x1 = left + CGFloat(i + 1) / CGFloat(n) * w
                        let y = h - CGFloat(yOf(c)) * h
                        p.addRect(CGRect(x: x0, y: y, width: max(x1 - x0 - (n < 80 ? 1 : 0), 0.8), height: h - y))
                    }
                }
                .fill(Theme.fill.opacity(0.8))
                // The axes: a baseline and a left edge, no grid.
                Path { p in p.move(to: CGPoint(x: left, y: 0)); p.addLine(to: CGPoint(x: left, y: h)); p.addLine(to: CGPoint(x: left + w, y: h)) }
                    .stroke(Theme.heading, lineWidth: 1)
                ForEach([(mean, Theme.second), (median, Theme.line)], id: \.0) { v, c in
                    if v >= Double(lo), v <= Double(lo + n * width) {
                        Rectangle().fill(c).frame(width: 1.5, height: h).offset(x: xOf(v) - 0.75)
                    }
                }
                ForEach(xTicks, id: \.self) { t in
                    Text(CountHistogram.label(t)).font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
                        .fixedSize().position(x: xOf(t), y: h + 10)
                }
                ForEach(yTicks(top: top), id: \.self) { c in
                    Text(CountHistogram.label(c)).font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
                        .frame(width: left - 6, alignment: .trailing).position(x: (left - 6) / 2, y: h - CGFloat(yOf(c)) * h)
                }
            }
        }
        .help("Pixels per bin vs. counts, \(width) count\(width == 1 ? "" : "s") per bin. Amber: mean. White: median.")
    }

    /// Pixel-count ticks: powers of ten on a log axis, round steps on a linear one.
    private func yTicks(top: Double) -> [Double] {
        if logY { return (0...9).map { pow(10, Double($0)) }.filter { $0 <= top } }
        return CountHistogram.ticks(0, top, count: 4)
    }

    /// Round tick values (1, 2 or 5 times a power of ten) inside lo...hi.
    static func ticks(_ lo: Double, _ hi: Double, count: Int) -> [Double] {
        guard hi > lo else { return [lo] }
        let raw = (hi - lo) / Double(count)
        let p = pow(10, floor(log10(raw)))
        let step = [1.0, 2, 5, 10].map { $0 * p }.first { $0 >= raw } ?? 10 * p
        var out: [Double] = []
        var t = (lo / step).rounded(.up) * step
        while t <= hi + 1e-9 { out.append(t); t += step }
        return out
    }

    static func label(_ v: Double) -> String {
        if v >= 1e5 { return String(format: "%.0e", v).replacingOccurrences(of: "e+0", with: "e") }
        return String(format: "%.0f", v)
    }
}
