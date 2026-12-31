import Foundation
import Accelerate

// Sky background estimation and removal. The frame is divided into square boxes. Each box gives a robust sky
// level from its pixels with stars and other sources clipped away; boxes that a large source (a galaxy, a bright
// star's halo) still biases are then rejected as outliers among their neighbors or against the fitted surface.
// The chosen model is fit to the surviving boxes and evaluated at every pixel.

public enum BackgroundModel: String, CaseIterable, Identifiable, Sendable {
    case off, uniform, plane, quadratic, mesh
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .off: "Off"
        case .uniform: "Uniform"
        case .plane: "Plane"
        case .quadratic: "Quad"
        case .mesh: "Mesh"
        }
    }
}

public struct BackgroundEstimate: Sendable {
    public var model = BackgroundModel.off
    public var map: [Float] = []           // the background at each pixel, ADU
    public var level = 0.0                 // median of the map: the sky level the corrected frame keeps
    public var low = 0.0, high = 0.0       // range of the map across the frame
    public var noise = 0.0                 // typical sky noise per pixel, from the boxes
    public var boxes = 0, rejected = 0     // boxes used, and boxes rejected as biased by sources
    public var masked = 0.0                // fraction of the frame masked as sources
    public var fitted = BackgroundModel.off  // the model fitted: a simpler one when too few boxes are clear
}

public enum Background {
    /// One box: its center, robust sky level and noise, and the fraction of its pixels that survived clipping.
    struct Box { var x: Double, y: Double, level: Double, sigma: Double, kept: Double, good = true }

    /// Estimates the background. `box` is the box size in pixels; `filter` the size of the median filter over
    /// the grid of boxes (mesh only; 1 for none).
    public static func estimate(_ f: Frame, model: BackgroundModel, box: Int = 256, filter: Int = 3) -> BackgroundEstimate {
        var est = BackgroundEstimate()
        est.model = model
        guard model != .off, f.width > 8, f.height > 8 else { return est }
        let b = Swift.max(16, Swift.min(box, Swift.min(f.width, f.height)))
        let nx = Swift.max(1, Int((Double(f.width) / Double(b)).rounded())), ny = Swift.max(1, Int((Double(f.height) / Double(b)).rounded()))
        // First pass: a quick mesh from clipped boxes, used only to find the sources. Pixels in blocks that
        // stand above it are masked, the mask is grown to cover faint outskirts, and the boxes are measured
        // again without them.
        var first = measureBoxes(f, nx: nx, ny: ny)
        for i in first.indices where first[i].kept < 0.5 { first[i].good = false }
        let sig1 = median(first.filter(\.good).map(\.sigma))
        let g1 = meshGrid(&first, nx: nx, ny: ny, filter: 3, noise: sig1)
        let mask = sourceMask(f, grid: g1, nx: nx, ny: ny, sigma: sig1)
        est.masked = mask.fraction
        var boxes = measureBoxes(f, nx: nx, ny: ny, mask: mask)

        // Boxes with most of their pixels clipped sit on a large source: drop them before any fit.
        for i in boxes.indices where boxes[i].kept < 0.5 { boxes[i].good = false }
        est.boxes = boxes.count
        let sig = median(boxes.filter(\.good).map(\.sigma))
        est.noise = sig

        var grid = [Double](repeating: 0, count: nx * ny)
        var coeffs: [Double] = [0, 0, 0]
        switch model {
        case .off: break
        case .uniform:
            // Reject boxes far from the median of the good boxes, then take the median of the rest.
            let lv = boxes.filter(\.good).map(\.level)
            let m = median(lv), s = 1.4826 * median(lv.map { abs($0 - m) })
            let tol = Swift.max(3 * s, 0.5 * sig)
            for i in boxes.indices where boxes[i].good && abs(boxes[i].level - m) > tol { boxes[i].good = false }
            let level = median(boxes.filter(\.good).map(\.level))
            grid = grid.map { _ in level }
        case .plane, .quadratic:
            // Too few clear boxes for the surface asked for: fall back to a plane, then to a flat level.
            var c = fitSurface(&boxes, order: model == .plane ? 1 : 2, width: f.width, height: f.height, noise: sig)
            est.fitted = model
            if c.isEmpty && model == .quadratic {
                c = fitSurface(&boxes, order: 1, width: f.width, height: f.height, noise: sig)
                est.fitted = .plane
            }
            if c.isEmpty {
                c = [median(boxes.filter(\.good).map(\.level)), 0, 0]
                est.fitted = .uniform
            }
            coeffs = c
            for j in 0..<ny { for i in 0..<nx { grid[j * nx + i] = poly(coeffs, boxes[j * nx + i].x, boxes[j * nx + i].y, f.width, f.height) } }
        case .mesh:
            grid = meshGrid(&boxes, nx: nx, ny: ny, filter: filter, noise: sig)
        }
        est.rejected = boxes.filter { !$0.good }.count

        // The full-resolution map: the polynomial at each pixel, or the mesh interpolated between box centers.
        var map = [Float](repeating: 0, count: f.width * f.height)
        let w = f.width, h = f.height
        map.withUnsafeMutableBufferPointer { mp in
            let out = mp.baseAddress!
            DispatchQueue.concurrentPerform(iterations: h) { y in
                if model == .mesh {
                    let gy = (Double(y) + 0.5) / Double(h) * Double(ny) - 0.5
                    let j0 = Swift.min(Swift.max(Int(floor(gy)), 0), ny - 1), j1 = Swift.min(j0 + 1, ny - 1)
                    let ty = Swift.min(Swift.max(gy - Double(j0), 0), 1)
                    for x in 0..<w {
                        let gx = (Double(x) + 0.5) / Double(w) * Double(nx) - 0.5
                        let i0 = Swift.min(Swift.max(Int(floor(gx)), 0), nx - 1), i1 = Swift.min(i0 + 1, nx - 1)
                        let tx = Swift.min(Swift.max(gx - Double(i0), 0), 1)
                        let a = grid[j0 * nx + i0] * (1 - tx) + grid[j0 * nx + i1] * tx
                        let c = grid[j1 * nx + i0] * (1 - tx) + grid[j1 * nx + i1] * tx
                        out[y * w + x] = Float(a * (1 - ty) + c * ty)
                    }
                } else if model == .uniform {
                    for x in 0..<w { out[y * w + x] = Float(grid[0]) }
                } else {
                    // The polynomial along a row is a0 + a1 u + a2 u², with u across the frame.
                    let c = coeffs, q = c.count == 6
                    let v = 2 * (Double(y) + 0.5) / Double(h) - 1
                    let a0 = c[0] + c[2] * v + (q ? c[5] * v * v : 0), a1 = c[1] + (q ? c[4] * v : 0), a2 = q ? c[3] : 0
                    let du = 2 / Double(w)
                    for x in 0..<w {
                        let u = (Double(x) + 0.5) * du - 1
                        out[y * w + x] = Float(a0 + u * (a1 + u * a2))
                    }
                }
            }
        }
        est.map = map
        est.level = median(grid)
        est.low = Double(grid.min() ?? 0); est.high = Double(grid.max() ?? 0)
        if model != .mesh && model != .uniform {
            // The polynomial's extremes over the frame, from its corners and center.
            let c = coeffs
            let v = [(0.0, 0.0), (Double(w), 0), (0, Double(h)), (Double(w), Double(h)), (Double(w) / 2, Double(h) / 2)].map { poly(c, $0.0, $0.1, w, h) }
            est.low = v.min()!; est.high = v.max()!
        }
        return est
    }

    /// The frame with the background removed and its median level added back, so the sky is flat at the level
    /// it had. The result is real-valued, with a rounded copy in `pixels`. Saturated pixels stay saturated.
    public static func subtract(_ f: Frame, _ est: BackgroundEstimate) -> Frame {
        guard est.model != .off, est.map.count == f.pixels.count else { return f }
        var real = [Float](repeating: 0, count: f.pixels.count)
        let level = Float(est.level), w = f.width
        f.pixels.withUnsafeBufferPointer { src in
            est.map.withUnsafeBufferPointer { bg in
                real.withUnsafeMutableBufferPointer { dst in
                    let d = dst.baseAddress!
                    DispatchQueue.concurrentPerform(iterations: f.height) { y in
                        for i in (y * w)..<((y + 1) * w) {
                            let p = src[i]
                            d[i] = p == 65535 ? 65535 : Swift.min(Swift.max(Float(p) - bg[i] + level, 0), 65534)
                        }
                    }
                }
            }
        }
        return f.withReal(real)
    }

    /// The background map itself as a frame, for checking the model: real-valued, with a rounded copy in `pixels`.
    public static func modelFrame(_ f: Frame, _ est: BackgroundEstimate) -> Frame {
        guard est.map.count == f.pixels.count else { return f }
        return f.withReal(est.map.map { Swift.min(Swift.max($0, 0), 65535) })
    }

    // MARK: - Boxes

    /// The sky in each box: a subsample of its pixels, clipped at 3σ about the median until it settles
    /// (sources are bright, so they fall off the top), then the mode estimate 2.5 median − 1.5 mean when the
    /// clipped distribution is close to symmetric, else the median.
    static func measureBoxes(_ f: Frame, nx: Int, ny: Int, mask: SourceMask? = nil) -> [Box] {
        var boxes = [Box](repeating: Box(x: 0, y: 0, level: 0, sigma: 0, kept: 0), count: nx * ny)
        let w = f.width, h = f.height
        boxes.withUnsafeMutableBufferPointer { bp in
            let out = bp.baseAddress!
            DispatchQueue.concurrentPerform(iterations: nx * ny) { k in
                let i = k % nx, j = k / nx
                let x0 = i * w / nx, x1 = (i + 1) * w / nx, y0 = j * h / ny, y1 = (j + 1) * h / ny
                let area = (x1 - x0) * (y1 - y0)
                let step = Swift.max(1, Int((Double(area) / 4096).squareRoot()))
                var v: [Float] = []
                var total = 0
                v.reserveCapacity(area / (step * step) + 1)
                var yy = y0
                while yy < y1 {
                    var xx = x0
                    while xx < x1 {
                        let p = f.pixels[yy * w + xx]
                        total += 1
                        if p < 65535 && !(mask?.masked(xx, yy) ?? false) { v.append(Float(p)) }
                        xx += step
                    }
                    yy += step
                }
                let n0 = Double(Swift.max(total, 1))
                var med = 0.0, sigma = 0.0, mean = 0.0
                for _ in 0..<8 {
                    guard v.count > 8 else { break }
                    v.sort()
                    med = Double(v[v.count / 2])
                    var dev = v.map { abs(Double($0) - med) }
                    dev.sort()
                    sigma = Swift.max(1.4826 * dev[dev.count / 2], 0.5)
                    let lo = Float(med - 3 * sigma), hi = Float(med + 3 * sigma)
                    let kept = v.filter { $0 >= lo && $0 <= hi }
                    mean = kept.reduce(0.0) { $0 + Double($1) } / Double(Swift.max(kept.count, 1))
                    if kept.count == v.count { break }
                    v = kept
                }
                let level = (mean - med) / Swift.max(sigma, 1e-6) < 0.3 ? 2.5 * med - 1.5 * mean : med
                out[k] = Box(x: Double(x0 + x1) / 2, y: Double(y0 + y1) / 2, level: v.count > 8 ? level : med,
                             sigma: sigma, kept: Double(v.count) / n0, good: v.count > 8)
            }
        }
        return boxes
    }

    // MARK: - Source mask

    /// Sources found in 8 × 8 pixel blocks: a block is a source when its median stands 4σ above the first-pass
    /// background, or when the mean of it and its eight neighbors stands 3.5σ above (which finds faint extended
    /// light). The thresholds keep noise from masking more than a fraction of a percent of the sky. The mask is
    /// then grown by one block on each side.
    struct SourceMask {
        let block: Int, bw: Int, bh: Int, bits: [Bool]
        func masked(_ x: Int, _ y: Int) -> Bool { bits[Swift.min(y / block, bh - 1) * bw + Swift.min(x / block, bw - 1)] }
        var fraction: Double { Double(bits.filter { $0 }.count) / Double(Swift.max(bits.count, 1)) }
    }

    static func sourceMask(_ f: Frame, grid: [Double], nx: Int, ny: Int, sigma: Double) -> SourceMask {
        let blk = 8, w = f.width, h = f.height
        let bw = (w + blk - 1) / blk, bh = (h + blk - 1) / blk
        var r = [Double](repeating: 0, count: bw * bh)
        f.pixels.withUnsafeBufferPointer { px in
        let base = px.baseAddress!
        r.withUnsafeMutableBufferPointer { rp in
            let out = rp.baseAddress!
            DispatchQueue.concurrentPerform(iterations: bh) { by in
                let gy = (Double(by * blk) + Double(blk) / 2) / Double(h) * Double(ny) - 0.5
                let j0 = Swift.min(Swift.max(Int(floor(gy)), 0), ny - 1), j1 = Swift.min(j0 + 1, ny - 1)
                let ty = Swift.min(Swift.max(gy - Double(j0), 0), 1)
                var vals = [UInt16]()
                vals.reserveCapacity(blk * blk)
                let scratch = UnsafeMutablePointer<UInt16>.allocate(capacity: blk * blk)
                defer { scratch.deallocate() }
                for bx in 0..<bw {
                    // The block's median: hot pixels and cosmic-ray hits, which are single pixels, do not move it.
                    // A full block is copied row by row into a scratch buffer and sorted there; the blocks at the
                    // right and bottom edges, which are smaller, take the general path.
                    let med: Double
                    if bx * blk + blk <= w && by * blk + blk <= h {
                        for r in 0..<blk {
                            let src = base + (by * blk + r) * w + bx * blk
                            (scratch + r * blk).update(from: src, count: blk)
                        }
                        var sb = UnsafeMutableBufferPointer(start: scratch, count: blk * blk)
                        sb.sort()
                        med = Double(scratch[blk * blk / 2])
                    } else {
                        vals.removeAll(keepingCapacity: true)
                        for y in (by * blk)..<Swift.min(h, by * blk + blk) {
                            for x in (bx * blk)..<Swift.min(w, bx * blk + blk) { vals.append(f.pixels[y * w + x]) }
                        }
                        vals.sort()
                        med = Double(vals[vals.count / 2])
                    }
                    let gx = (Double(bx * blk) + Double(blk) / 2) / Double(w) * Double(nx) - 0.5
                    let i0 = Swift.min(Swift.max(Int(floor(gx)), 0), nx - 1), i1 = Swift.min(i0 + 1, nx - 1)
                    let tx = Swift.min(Swift.max(gx - Double(i0), 0), 1)
                    let a = grid[j0 * nx + i0] * (1 - tx) + grid[j0 * nx + i1] * tx
                    let c = grid[j1 * nx + i0] * (1 - tx) + grid[j1 * nx + i1] * tx
                    out[by * bw + bx] = med - (a * (1 - ty) + c * ty)
                }
            }
        }
        }
        // The noise of a block median is about 1.25σ / 8; of the mean of nine block medians, a third of that.
        let s1 = 1.25 * sigma / Double(blk), s3 = s1 / 3
        var hit = [Bool](repeating: false, count: bw * bh)
        for by in 0..<bh {
            for bx in 0..<bw {
                let v = r[by * bw + bx]
                if v > 4 * s1 { hit[by * bw + bx] = true; continue }
                var sum = 0.0, n = 0
                for yy in Swift.max(0, by - 1)...Swift.min(bh - 1, by + 1) {
                    for xx in Swift.max(0, bx - 1)...Swift.min(bw - 1, bx + 1) { sum += r[yy * bw + xx]; n += 1 }
                }
                if sum / Double(n) > 3.5 * s3 { hit[by * bw + bx] = true }
            }
        }
        // Grow by one block, to take in the edges of each source.
        var grown = hit
        for by in 0..<bh {
            for bx in 0..<bw where hit[by * bw + bx] {
                for yy in Swift.max(0, by - 1)...Swift.min(bh - 1, by + 1) {
                    for xx in Swift.max(0, bx - 1)...Swift.min(bw - 1, bx + 1) { grown[yy * bw + xx] = true }
                }
            }
        }
        return SourceMask(block: blk, bw: bw, bh: bh, bits: grown)
    }

    // MARK: - Fits

    /// Polynomial terms in coordinates scaled to −1…1 across the frame.
    static func terms(_ x: Double, _ y: Double, _ w: Int, _ h: Int, order: Int) -> [Double] {
        let u = 2 * x / Double(w) - 1, v = 2 * y / Double(h) - 1
        return order == 1 ? [1, u, v] : [1, u, v, u * u, u * v, v * v]
    }

    static func poly(_ c: [Double], _ x: Double, _ y: Double, _ w: Int, _ h: Int) -> Double {
        let u = 2 * x / Double(w) - 1, v = 2 * y / Double(h) - 1
        let p = c[0] + c[1] * u + c[2] * v
        return c.count == 6 ? p + c[3] * u * u + c[4] * u * v + c[5] * v * v : p
    }

    /// Least squares on the good boxes, repeated with boxes more than 2.5σ from the surface rejected, until no
    /// more are. σ is the larger of the residuals' robust spread and the box-level noise.
    static func fitSurface(_ boxes: inout [Box], order: Int, width: Int, height: Int, noise: Double) -> [Double] {
        var c = [Double]()
        for _ in 0..<10 {
            let good = boxes.filter(\.good)
            guard let s = solve(good, order: order, width: width, height: height) else { break }
            c = s
            let res = boxes.map { $0.level - poly(c, $0.x, $0.y, width, height) }
            let goodRes = zip(boxes, res).filter { $0.0.good }.map { abs($0.1) }
            let spread = Swift.max(1.4826 * median(goodRes), noise / 8)
            var changed = false
            for i in boxes.indices where boxes[i].good && abs(res[i]) > 2.5 * spread {
                boxes[i].good = false; changed = true
            }
            if !changed { break }
        }
        return c
    }

    /// Normal equations by Gaussian elimination with partial pivoting.
    static func solve(_ boxes: [Box], order: Int, width: Int, height: Int) -> [Double]? {
        let n = order == 1 ? 3 : 6
        guard boxes.count >= n + 1 else { return nil }
        var a = [[Double]](repeating: [Double](repeating: 0, count: n + 1), count: n)
        for b in boxes {
            let t = terms(b.x, b.y, width, height, order: order)
            for i in 0..<n {
                for j in 0..<n { a[i][j] += t[i] * t[j] }
                a[i][n] += t[i] * b.level
            }
        }
        for col in 0..<n {
            let piv = (col..<n).max { abs(a[$0][col]) < abs(a[$1][col]) }!
            guard abs(a[piv][col]) > 1e-12 else { return nil }
            a.swapAt(col, piv)
            for r in 0..<n where r != col {
                let f = a[r][col] / a[col][col]
                for k in col...n { a[r][k] -= f * a[col][k] }
            }
        }
        return (0..<n).map { a[$0][n] / a[$0][$0] }
    }

    /// The mesh: rejected boxes take the median of their good neighbors, boxes standing well above their
    /// neighborhood are rejected and filled the same way, then a median filter smooths the grid.
    static func meshGrid(_ boxes: inout [Box], nx: Int, ny: Int, filter: Int, noise: Double) -> [Double] {
        var g = boxes.map(\.level)
        func neighbors(_ i: Int, _ j: Int, _ r: Int, goodOnly: Bool) -> [Double] {
            var v: [Double] = []
            for jj in Swift.max(0, j - r)...Swift.min(ny - 1, j + r) {
                for ii in Swift.max(0, i - r)...Swift.min(nx - 1, i + r) where !(ii == i && jj == j) {
                    if !goodOnly || boxes[jj * nx + ii].good { v.append(g[jj * nx + ii]) }
                }
            }
            return v
        }
        // Boxes well above their neighbors carry light from a large source: reject them.
        for j in 0..<ny {
            for i in 0..<nx where boxes[j * nx + i].good {
                let nb = neighbors(i, j, 1, goodOnly: true)
                guard nb.count >= 3 else { continue }
                let m = median(nb), s = Swift.max(1.4826 * median(nb.map { abs($0 - m) }), noise / 8)
                if g[j * nx + i] - m > 3 * s { boxes[j * nx + i].good = false }
            }
        }
        // Fill the rejected boxes from their good neighbors, widening the search until some are found.
        for j in 0..<ny {
            for i in 0..<nx where !boxes[j * nx + i].good {
                var r = 1, nb: [Double] = []
                while nb.isEmpty && r < Swift.max(nx, ny) { nb = neighbors(i, j, r, goodOnly: true); r += 1 }
                if !nb.isEmpty { g[j * nx + i] = median(nb) }
            }
        }
        // The median filter.
        let r = Swift.max(0, (filter - 1) / 2)
        guard r > 0 else { return g }
        var out = g
        for j in 0..<ny {
            for i in 0..<nx {
                var v: [Double] = [g[j * nx + i]]
                for jj in Swift.max(0, j - r)...Swift.min(ny - 1, j + r) {
                    for ii in Swift.max(0, i - r)...Swift.min(nx - 1, i + r) where !(ii == i && jj == j) { v.append(g[jj * nx + ii]) }
                }
                out[j * nx + i] = median(v)
            }
        }
        return out
    }

    static func median(_ v: [Double]) -> Double {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : 0.5 * (s[s.count / 2 - 1] + s[s.count / 2])
    }
}

extension Frame {
    /// The same frame and metadata with other pixel values.
    public func withPixels(_ p: [UInt16]) -> Frame {
        var g = Frame(pixels: p, width: width, height: height, x: x, y: y, binX: binX, binY: binY)
        g.exposure = exposure; g.start = start; g.kind = kind; g.temperature = temperature
        g.setpoint = setpoint; g.gain = gain; g.speed = speed; g.camera = camera
        g.gainDB = gainDB; g.blackLevel = blackLevel; g.pixelFormat = pixelFormat; g.bitDepth = bitDepth
        g.deviceTemperature = deviceTemperature; g.mirrorX = mirrorX; g.mirrorY = mirrorY
        return g
    }

    /// The same frame and metadata with real values (0–65535), and those values rounded as its pixels.
    public func withReal(_ r: [Float]) -> Frame {
        var px = [UInt16](repeating: 0, count: r.count)
        vDSP.convertElements(of: r, to: &px, rounding: .towardNearestInteger)
        var g = withPixels(px)
        g.real = r
        return g
    }
}
