import Foundation

// Frame statistics and star measurement. Statistics come from a full 65536-bin histogram, so the
// median and percentiles are exact and a 26-megapixel frame takes a few tens of milliseconds.

public struct PixelRect: Equatable, Sendable {
    public var x: Int, y: Int, width: Int, height: Int
    public init(x: Int, y: Int, width: Int, height: Int) { self.x = x; self.y = y; self.width = width; self.height = height }
    public func clamped(width w: Int, height h: Int) -> PixelRect? {
        let x0 = max(0, x), y0 = max(0, y), x1 = min(w, x + width), y1 = min(h, y + height)
        return x1 > x0 && y1 > y0 ? PixelRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0) : nil
    }
}

public struct Stats: Sendable {
    public var count = 0
    public var min = 0, max = 0
    public var mean = 0.0, std = 0.0, median = 0.0
    public var saturated = 0                  // pixels at or above `saturationLevel`
    public var histogram: [UInt32] = []       // 65536 bins

    public static let saturationLevel = 65000

    /// The value below which a fraction `p` (0–1) of the pixels lie.
    public func percentile(_ p: Double) -> Int {
        guard count > 0, !histogram.isEmpty else { return 0 }
        let target = Int((p * Double(count - 1)).rounded())
        var run = 0
        for v in min...max {
            run += Int(histogram[v])
            if run > target { return v }
        }
        return max
    }
}

public enum ImageStats {
    public static func compute(_ f: Frame, region: PixelRect? = nil) -> Stats {
        let r = (region ?? PixelRect(x: 0, y: 0, width: f.width, height: f.height)).clamped(width: f.width, height: f.height)
            ?? PixelRect(x: 0, y: 0, width: f.width, height: f.height)
        var hist = [UInt32](repeating: 0, count: 65536)
        var sum = 0.0, sum2 = 0.0
        f.pixels.withUnsafeBufferPointer { p in
            hist.withUnsafeMutableBufferPointer { h in
                for row in r.y..<(r.y + r.height) {
                    var s: UInt64 = 0, s2: UInt64 = 0
                    let base = row * f.width
                    for i in (base + r.x)..<(base + r.x + r.width) {
                        let v = p[i]
                        h[Int(v)] &+= 1
                        s &+= UInt64(v)
                        s2 &+= UInt64(v) * UInt64(v)
                    }
                    sum += Double(s); sum2 += Double(s2)
                }
            }
        }
        var st = Stats()
        st.count = r.width * r.height
        st.histogram = hist
        st.min = hist.firstIndex(where: { $0 > 0 }) ?? 0
        st.max = hist.lastIndex(where: { $0 > 0 }) ?? 0
        st.mean = sum / Double(st.count)
        st.std = (Swift.max(0, sum2 / Double(st.count) - st.mean * st.mean)).squareRoot()
        st.median = Double(st.percentile(0.5))
        st.saturated = hist[min(f.saturationLevel, 65535)...].reduce(0) { $0 + Int($1) }
        return st
    }
}

public struct StarMeasurement: Sendable {
    public var x = 0.0, y = 0.0              // centroid, frame pixels (0-based)
    public var peak = 0.0                    // above sky, ADU
    public var sky = 0.0, skyNoise = 0.0
    public var flux = 0.0                    // summed above sky inside the aperture, ADU
    public var fwhm = 0.0                    // pixels, from the area above half maximum
    public var hfd = 0.0                     // pixels, half-flux diameter
    public var saturated = false
    public var snr = 0.0
    public var aperture = 0.0                // radius of the flux aperture, pixels
    public var skyInner = 0.0, skyOuter = 0.0 // radii of the sky annulus, pixels
}

public enum StarMeter {
    /// Measures the star nearest (x, y): finds the brightest pixel within `search` pixels, takes the sky
    /// from an annulus, iterates a centroid and returns FWHM and HFD. Returns nil when nothing stands out
    /// above the sky noise. The radii are in frame pixels. `gain` is electrons per count, for the source's share of the
    /// noise; 1 when the camera does not give it.
    public static func measure(_ f: Frame, x: Double, y: Double, search: Int = 15, aperture: Double = 12,
                               skyInner: Double = 16, skyOuter: Double = 22, gain: Double = 1) -> StarMeasurement? {
        let aperture = Swift.max(aperture, 1)
        let skyInner = Swift.max(skyInner, aperture), skyOuter = Swift.max(skyOuter, skyInner + 1)
        func v(_ px: Int, _ py: Int) -> Double? { f.realValue(px, py) }

        // Brightest 3x3 sum near the click, so one hot pixel does not win.
        var best = -1.0, bx = Int(x), by = Int(y)
        for py in (Int(y) - search)...(Int(y) + search) {
            for px in (Int(x) - search)...(Int(x) + search) {
                var s = 0.0, n = 0
                for dy in -1...1 { for dx in -1...1 { if let p = v(px + dx, py + dy) { s += p; n += 1 } } }
                if n == 9 && s > best { best = s; bx = px; by = py }
            }
        }
        guard best >= 0 else { return nil }

        var cx = Double(bx), cy = Double(by)
        var m = StarMeasurement()
        for _ in 0..<4 {
            // Sky: median of the annulus.
            var ring: [Double] = []
            let r0 = skyInner, r1 = skyOuter
            for py in Int(cy - r1)...Int(cy + r1) {
                for px in Int(cx - r1)...Int(cx + r1) {
                    let d = hypot(Double(px) - cx, Double(py) - cy)
                    if d >= r0 && d <= r1, let p = v(px, py) { ring.append(p) }
                }
            }
            guard ring.count > 10 else { return nil }
            ring.sort()
            m.sky = ring[ring.count / 2]
            let mad = ring.map { abs($0 - m.sky) }.sorted()[ring.count / 2]
            m.skyNoise = Swift.max(1.4826 * mad, 0.5)

            var sx = 0.0, sy = 0.0, s = 0.0, peak = 0.0, sat = false
            var samples: [(r: Double, f: Double)] = []
            let a = aperture
            for py in Int(cy - a)...Int(cy + a) {
                for px in Int(cx - a)...Int(cx + a) {
                    guard let p = v(px, py) else { continue }
                    let d = hypot(Double(px) - cx, Double(py) - cy)
                    guard d <= a else { continue }
                    let q = p - m.sky
                    if p >= Double(f.saturationLevel) { sat = true }
                    peak = Swift.max(peak, q)
                    samples.append((d, q))
                    if q > 0 { sx += q * Double(px); sy += q * Double(py); s += q }
                }
            }
            guard s > 0, peak > 5 * m.skyNoise else { return nil }
            m.flux = samples.reduce(0) { $0 + $1.f }
            m.peak = peak
            m.saturated = sat
            let nx = sx / s, ny = sy / s
            let moved = hypot(nx - cx, ny - cy)
            cx = nx; cy = ny

            let above = samples.filter { $0.f >= peak / 2 }.count
            m.fwhm = 2 * (Double(above) / Double.pi).squareRoot()

            // Half-flux diameter: the radius enclosing half the positive flux.
            let pos = samples.filter { $0.f > 0 }.sorted { $0.r < $1.r }
            let total = pos.reduce(0) { $0 + $1.f }
            var run = 0.0
            for p in pos {
                run += p.f
                if run >= total / 2 { m.hfd = 2 * p.r; break }
            }
            // Sky noise in the aperture and the source's photon noise, added in quadrature.
            m.snr = m.flux / (m.skyNoise * m.skyNoise * Double(samples.count) + Swift.max(m.flux, 0) / (gain > 0 ? gain : 1)).squareRoot()
            if moved < 0.05 { break }
        }
        m.x = cx; m.y = cy
        m.aperture = aperture
        m.skyInner = skyInner; m.skyOuter = skyOuter
        return m
    }

    /// The radial profile: each pixel out to the outer edge of the sky annulus, as distance from the centroid
    /// (pixels) and value above the sky (ADU).
    public static func profile(_ f: Frame, _ m: StarMeasurement) -> [(r: Double, v: Double)] {
        var out: [(r: Double, v: Double)] = []
        let r1 = m.skyOuter
        for py in Int(m.y - r1)...Int(m.y + r1) + 1 {
            for px in Int(m.x - r1)...Int(m.x + r1) + 1 {
                let d = hypot(Double(px) - m.x, Double(py) - m.y)
                if d <= r1, let p = f.realValue(px, py) { out.append((d, p - m.sky)) }
            }
        }
        return out
    }
}
