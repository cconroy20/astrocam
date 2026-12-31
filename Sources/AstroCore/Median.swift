import Foundation

// The 5 x 5 median for the Median smooth option. Output is the exact median of the 25 values, the same as a
// selection would give (a median is a value, not an estimate), so the result matches the quickselect path bit
// for bit. The network is the 99-exchange median-of-25 selection network (Paeth, as published by N. Devillard);
// it was checked on all 2^25 binary inputs (the 0-1 principle), which proves it for any ordered values.
// It runs on SIMD vectors, many pixels at once, with rows split across the cores.

extension Smooth {
    @inline(__always) private static func cx<V: SIMD>(_ a: inout V, _ b: inout V) where V.Scalar: Comparable {
        let lo = pointwiseMin(a, b), hi = pointwiseMax(a, b)
        a = lo; b = hi
    }

    /// The median of 25 vectors, lane by lane.
    @inline(__always) private static func median25<V: SIMD>(_ v: UnsafeBufferPointer<V>) -> V where V.Scalar: Comparable {
        var p0 = v[0]
        var p1 = v[1]
        var p2 = v[2]
        var p3 = v[3]
        var p4 = v[4]
        var p5 = v[5]
        var p6 = v[6]
        var p7 = v[7]
        var p8 = v[8]
        var p9 = v[9]
        var p10 = v[10]
        var p11 = v[11]
        var p12 = v[12]
        var p13 = v[13]
        var p14 = v[14]
        var p15 = v[15]
        var p16 = v[16]
        var p17 = v[17]
        var p18 = v[18]
        var p19 = v[19]
        var p20 = v[20]
        var p21 = v[21]
        var p22 = v[22]
        var p23 = v[23]
        var p24 = v[24]
        cx(&p0, &p1)
        cx(&p3, &p4)
        cx(&p2, &p4)
        cx(&p2, &p3)
        cx(&p6, &p7)
        cx(&p5, &p7)
        cx(&p5, &p6)
        cx(&p9, &p10)
        cx(&p8, &p10)
        cx(&p8, &p9)
        cx(&p12, &p13)
        cx(&p11, &p13)
        cx(&p11, &p12)
        cx(&p15, &p16)
        cx(&p14, &p16)
        cx(&p14, &p15)
        cx(&p18, &p19)
        cx(&p17, &p19)
        cx(&p17, &p18)
        cx(&p21, &p22)
        cx(&p20, &p22)
        cx(&p20, &p21)
        cx(&p23, &p24)
        cx(&p2, &p5)
        cx(&p3, &p6)
        cx(&p0, &p6)
        cx(&p0, &p3)
        cx(&p4, &p7)
        cx(&p1, &p7)
        cx(&p1, &p4)
        cx(&p11, &p14)
        cx(&p8, &p14)
        cx(&p8, &p11)
        cx(&p12, &p15)
        cx(&p9, &p15)
        cx(&p9, &p12)
        cx(&p13, &p16)
        cx(&p10, &p16)
        cx(&p10, &p13)
        cx(&p20, &p23)
        cx(&p17, &p23)
        cx(&p17, &p20)
        cx(&p21, &p24)
        cx(&p18, &p24)
        cx(&p18, &p21)
        cx(&p19, &p22)
        cx(&p8, &p17)
        cx(&p9, &p18)
        cx(&p0, &p18)
        cx(&p0, &p9)
        cx(&p10, &p19)
        cx(&p1, &p19)
        cx(&p1, &p10)
        cx(&p11, &p20)
        cx(&p2, &p20)
        cx(&p2, &p11)
        cx(&p12, &p21)
        cx(&p3, &p21)
        cx(&p3, &p12)
        cx(&p13, &p22)
        cx(&p4, &p22)
        cx(&p4, &p13)
        cx(&p14, &p23)
        cx(&p5, &p23)
        cx(&p5, &p14)
        cx(&p15, &p24)
        cx(&p6, &p24)
        cx(&p6, &p15)
        cx(&p7, &p16)
        cx(&p7, &p19)
        cx(&p13, &p21)
        cx(&p15, &p23)
        cx(&p7, &p13)
        cx(&p7, &p15)
        cx(&p1, &p9)
        cx(&p3, &p11)
        cx(&p5, &p17)
        cx(&p11, &p17)
        cx(&p9, &p17)
        cx(&p4, &p10)
        cx(&p6, &p12)
        cx(&p7, &p14)
        cx(&p4, &p6)
        cx(&p4, &p7)
        cx(&p12, &p14)
        cx(&p10, &p14)
        cx(&p6, &p7)
        cx(&p10, &p12)
        cx(&p6, &p10)
        cx(&p6, &p17)
        cx(&p12, &p17)
        cx(&p7, &p17)
        cx(&p7, &p10)
        cx(&p12, &p18)
        cx(&p7, &p12)
        cx(&p10, &p18)
        cx(&p12, &p20)
        cx(&p10, &p20)
        cx(&p10, &p12)
        return p12
    }

    /// One pixel's 5 x 5 median by sorting its window; used at the edges, where the window repeats pixels.
    static func medianAt<T: Comparable>(_ s: UnsafePointer<T>, _ w: Int, _ h: Int, _ x: Int, _ y: Int) -> T {
        var win: [T] = []
        win.reserveCapacity(25)
        for dy in -2...2 {
            let row = min(h - 1, max(0, y + dy)) * w
            for dx in -2...2 { win.append(s[row + min(w - 1, max(0, x + dx))]) }
        }
        win.sort()
        return win[12]
    }

    /// The 5 x 5 median of a frame, edges repeating the outermost pixels. One vector holds the pixels done together.
    static func median5<T: SIMDScalar & Comparable, V: SIMD>(_ px: [T], _ w: Int, _ h: Int, vector: V.Type) -> [T]
        where V.Scalar == T {
        var out = [T](repeating: px[0], count: w * h)
        let lanes = V.scalarCount
        let chunks = max(1, ProcessInfo.processInfo.activeProcessorCount * 4)
        let rowsPer = (h + chunks - 1) / chunks
        px.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                let d = dst.baseAddress!
                DispatchQueue.concurrentPerform(iterations: chunks) { c in
                    let y0 = c * rowsPer, y1 = min(h, y0 + rowsPer)
                    guard y0 < y1 else { return }
                    let s = src.baseAddress!
                    let buf = UnsafeMutablePointer<V>.allocate(capacity: 25)
                    defer { buf.deallocate() }
                    for y in y0..<y1 {
                        let rows = (-2...2).map { min(h - 1, max(0, y + $0)) * w }
                        var x = 0
                        while x < w {
                            if x >= 2 && x + lanes + 2 <= w {
                                for k in 0..<5 {
                                    for dx in 0..<5 {
                                        let p = UnsafeRawPointer(s + rows[k] + x - 2 + dx)
                                        buf[k * 5 + dx] = p.loadUnaligned(as: V.self)
                                    }
                                }
                                let m = median25(UnsafeBufferPointer(start: buf, count: 25))
                                UnsafeMutableRawPointer(d + y * w + x).storeBytes(of: m, as: V.self)
                                x += lanes
                            } else {
                                d[y * w + x] = medianAt(s, w, h, x, y)
                                x += 1
                            }
                        }
                    }
                }
            }
        }
        return out
    }
}
