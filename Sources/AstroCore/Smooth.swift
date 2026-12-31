import Foundation
import Accelerate

// Display smoothing. The filters act on a copy of the frame for the screen and for PNG files; the data, the
// statistics and the FITS files are never smoothed.

public enum SmoothFilter: String, CaseIterable, Identifiable, Sendable {
    case off, box, gaussian, median
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .off: "Off"
        case .box: "Box"
        case .gaussian: "Gaussian"
        case .median: "Median"
        }
    }

    /// What the size number means for this filter.
    public var sizeHelp: String {
        switch self {
        case .off: ""
        case .box: "Box radius in pixels: the mean over a square 2r + 1 pixels on a side"
        case .gaussian: "Gaussian σ in pixels; the kernel runs to 3σ"
        case .median: "Median radius in pixels, 1 or 2: the median over a 3 × 3 or 5 × 5 square"
        }
    }

    /// The allowed size range.
    public var sizeRange: ClosedRange<Double> {
        switch self {
        case .off: 0...0
        case .box: 1...25
        case .gaussian: 0.3...15
        case .median: 1...2
        }
    }
}

/// What the display draws: the frame's counts, or its real values after background removal.
public enum DisplayData: Sendable {
    case counts([UInt16])
    case real([Float])
}

public enum Smooth {
    /// The smoothed frame, or the input when the filter is Off. Edges repeat the outermost pixels.
    public static func apply(_ px: [UInt16], width w: Int, height h: Int, filter: SmoothFilter, size: Double) -> [UInt16] {
        guard w > 2, h > 2, px.count == w * h else { return px }
        let s = min(max(size, filter.sizeRange.lowerBound), filter.sizeRange.upperBound)
        switch filter {
        case .off: return px
        case .box, .gaussian:
            return separable(px, w, h, kernel: kernel(filter, s))
        case .median:
            let r = Int(s.rounded())
            return r == 2 ? median5(px, w, h, vector: SIMD16<UInt16>.self) : median(px, w, h, radius: r)
        }
    }

    /// The smoothed values of a real-valued frame, or the input when the filter is Off.
    public static func apply(real v: [Float], width w: Int, height h: Int, filter: SmoothFilter, size: Double) -> [Float] {
        guard w > 2, h > 2, v.count == w * h else { return v }
        let s = min(max(size, filter.sizeRange.lowerBound), filter.sizeRange.upperBound)
        switch filter {
        case .off: return v
        case .median:
            let r = Int(s.rounded())
            return r == 2 ? median5(v, w, h, vector: SIMD8<Float>.self) : median(v, w, h, radius: r)
        case .box, .gaussian:
            var f = v
            convolve(&f, w, h, kernel: kernel(filter, s))
            return f
        }
    }

    /// The display data of a frame, smoothed: real values when the frame carries them, counts otherwise.
    public static func apply(_ f: Frame, filter: SmoothFilter, size: Double) -> DisplayData {
        if let r = f.real { return .real(apply(real: r, width: f.width, height: f.height, filter: filter, size: size)) }
        return .counts(apply(f.pixels, width: f.width, height: f.height, filter: filter, size: size))
    }

    static func kernel(_ filter: SmoothFilter, _ s: Double) -> [Float] {
        if filter == .box {
            let r = Int(s.rounded())
            return [Float](repeating: 1 / Float(2 * r + 1), count: 2 * r + 1)
        }
        let r = max(1, Int((3 * s).rounded(.up)))
        let k = (-r...r).map { Float(exp(-0.5 * Double($0 * $0) / (s * s))) }
        let sum = k.reduce(0, +)
        return k.map { $0 / sum }
    }

    /// A separable convolution: the kernel along rows, then along columns, in floating point.
    private static func separable(_ px: [UInt16], _ w: Int, _ h: Int, kernel: [Float]) -> [UInt16] {
        var f = [Float](repeating: 0, count: w * h)
        vDSP.convertElements(of: px, to: &f)
        convolve(&f, w, h, kernel: kernel)
        vDSP.clip(f, to: 0...65535, result: &f)
        var out = [UInt16](repeating: 0, count: w * h)
        vDSP.convertElements(of: f, to: &out, rounding: .towardNearestInteger)
        return out
    }

    /// Convolves in place, rows then columns, with the edges extended.
    private static func convolve(_ f: inout [Float], _ w: Int, _ h: Int, kernel: [Float]) {
        var tmp = [Float](repeating: 0, count: w * h)
        let n = UInt32(kernel.count)
        f.withUnsafeMutableBufferPointer { fb in
            tmp.withUnsafeMutableBufferPointer { tb in
                kernel.withUnsafeBufferPointer { k in
                    var a = vImage_Buffer(data: fb.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
                    var b = vImage_Buffer(data: tb.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
                    let flags = vImage_Flags(kvImageEdgeExtend)
                    _ = vImageConvolve_PlanarF(&a, &b, nil, 0, 0, k.baseAddress!, 1, n, 0, flags)
                    _ = vImageConvolve_PlanarF(&b, &a, nil, 0, 0, k.baseAddress!, n, 1, 0, flags)
                }
            }
        }
    }

    /// The plain quickselect median, kept as the reference that the fast paths are checked against (astrocheck sim).
    public static func medianReference<T: Comparable>(_ px: [T], width w: Int, height h: Int, radius r: Int) -> [T] {
        median(px, w, h, radius: r)
    }

    /// The median over a (2r + 1)-square window, rows split across the cores.
    static func median<T: Comparable>(_ px: [T], _ w: Int, _ h: Int, radius r: Int) -> [T] {
        if r == 1 { return median3(px, w, h) }
        var out = [T](repeating: px[0], count: w * h)
        let side = 2 * r + 1, n = side * side, mid = n / 2
        let chunks = max(1, ProcessInfo.processInfo.activeProcessorCount * 4)
        let rowsPer = (h + chunks - 1) / chunks
        px.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                let dstBase = dst.baseAddress!
                DispatchQueue.concurrentPerform(iterations: chunks) { c in
                    var win = [T](repeating: px[0], count: n)
                    let y0 = c * rowsPer, y1 = min(h, y0 + rowsPer)
                    guard y0 < y1 else { return }
                    for y in y0..<y1 {
                        for x in 0..<w {
                            var k = 0
                            for dy in -r...r {
                                let row = min(h - 1, max(0, y + dy)) * w
                                for dx in -r...r {
                                    win[k] = src[row + min(w - 1, max(0, x + dx))]
                                    k += 1
                                }
                            }
                            dstBase[y * w + x] = select(&win, mid)
                        }
                    }
                }
            }
        }
        return out
    }

    /// The 3 × 3 median from sorted columns: each column of three is sorted once per row, and the median of
    /// the nine is the median of (largest low, median of middles, smallest high) of three adjacent columns.
    static func median3<T: Comparable>(_ px: [T], _ w: Int, _ h: Int) -> [T] {
        var out = [T](repeating: px[0], count: w * h)
        @inline(__always) func med(_ a: T, _ b: T, _ c: T) -> T {
            max(min(a, b), min(max(a, b), c))
        }
        px.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                let s = src.baseAddress!, d = dst.baseAddress!
                DispatchQueue.concurrentPerform(iterations: h) { y in
                    let r0 = max(0, y - 1) * w, r1 = y * w, r2 = min(h - 1, y + 1) * w
                    var lo = [T](repeating: px[0], count: w), mid = lo, hi = lo
                    for x in 0..<w {
                        let a = s[r0 + x], b = s[r1 + x], c = s[r2 + x]
                        lo[x] = min(a, min(b, c)); hi[x] = max(a, max(b, c)); mid[x] = med(a, b, c)
                    }
                    for x in 0..<w {
                        let xa = max(0, x - 1), xb = min(w - 1, x + 1)
                        let l = max(lo[xa], max(lo[x], lo[xb]))
                        let m = med(mid[xa], mid[x], mid[xb])
                        let u = min(hi[xa], min(hi[x], hi[xb]))
                        d[r1 + x] = med(l, m, u)
                    }
                }
            }
        }
        return out
    }

    /// The k-th smallest value (quickselect); reorders the buffer.
    private static func select<T: Comparable>(_ a: inout [T], _ k: Int) -> T {
        var lo = 0, hi = a.count - 1
        while lo < hi {
            let pivot = a[(lo + hi) / 2]
            var i = lo, j = hi
            while i <= j {
                while a[i] < pivot { i += 1 }
                while a[j] > pivot { j -= 1 }
                if i <= j { a.swapAt(i, j); i += 1; j -= 1 }
            }
            if k <= j { hi = j } else if k >= i { lo = i } else { return a[k] }
        }
        return a[k]
    }
}
