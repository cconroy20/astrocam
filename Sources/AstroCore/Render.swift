import Foundation
import CoreGraphics

// Display stretch: a 65536-entry lookup table maps raw values to 8-bit gray, so any stretch costs the same.

public enum Stretch: String, CaseIterable, Identifiable, Sendable {
    case linear, sqrt, squared, asinh, log, histeq
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .linear: "Linear"
        case .sqrt: "Sqrt"
        case .squared: "Squared"
        case .asinh: "Asinh"
        case .log: "Log"
        case .histeq: "Hist eq"
        }
    }

    /// The stretched display value, 0–1, of a level 0–1 between black and white. Histogram equalization
    /// depends on the frame, so it is linear here; `Render.lut` builds the real curve from the histogram.
    public func value(_ t: Double) -> Double { apply(t) }

    func apply(_ t: Double) -> Double {
        switch self {
        case .linear, .histeq: return t
        case .sqrt: return t.squareRoot()
        case .squared: return t * t
        case .asinh: return Foundation.asinh(10 * t) / Foundation.asinh(10)
        case .log: return Foundation.log10(1 + 999 * t) / 3
        }
    }
}

public enum AutoLevels: String, CaseIterable, Identifiable, Sendable {
    case p999, p995, p99, zscale, minmax, manual
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .p999: "0.1–99.9%"
        case .p995: "0.5–99.5%"
        case .p99: "1–99%"
        case .zscale: "Astro"
        case .minmax: "Min–max"
        case .manual: "Manual"
        }
    }

    public var short: String {
        switch self {
        case .p999: "99.9%"
        case .p995: "99.5%"
        case .p99: "99%"
        case .zscale: "Astro"
        case .minmax: "Min–max"
        case .manual: "Manual"
        }
    }

    /// Black and white levels for these statistics; nil for manual.
    public func levels(_ s: Stats) -> (black: Double, white: Double)? {
        let lohi: (Double, Double)
        switch self {
        case .p999: lohi = (Double(s.percentile(0.001)), Double(s.percentile(0.999)))
        case .p995: lohi = (Double(s.percentile(0.005)), Double(s.percentile(0.995)))
        case .p99: lohi = (Double(s.percentile(0.01)), Double(s.percentile(0.99)))
        case .zscale:
            // Sky-centered: robust width from the 16th–84th percentiles, -2.5σ to +10σ around the median.
            let sig = Swift.max(1, Double(s.percentile(0.84) - s.percentile(0.16)) / 2)
            lohi = (s.median - 2.5 * sig, s.median + 10 * sig)
        case .minmax: lohi = (Double(s.min), Double(s.max))
        case .manual: return nil
        }
        return (lohi.0, Swift.max(lohi.1, lohi.0 + 1))
    }
}

/// Color maps for display. Each runs from black (no signal) to bright; the stretch output indexes a 256-entry palette.
public enum ColorMap: String, CaseIterable, Identifiable, Sendable {
    case gray, heat, ice, rainbow
    case copper, bb, cubehelix, magma, inferno, plasma, viridis, cividis, torch, ember, sepia, freeze, ocean, gothic
    case hot, bone, pink, gnuplot2, cmrmap, cosmic, amber, lilac, sunburst, flamingo, jungle, voltage
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .bb: "Blackbody"
        case .cubehelix: "Cubehelix"
        case .gnuplot2: "Gnuplot"
        case .cmrmap: "CMR"
        default: rawValue.capitalized
        }
    }

    /// The maps shown as buttons; the rest are in the Other menu.
    public static let front: [ColorMap] = [.gray, .heat, .ice, .rainbow]
    public static var others: [ColorMap] { allCases.filter { !front.contains($0) } }

    /// The 256 colors, as RGB bytes.
    public var palette: [(UInt8, UInt8, UInt8)] {
        (0..<256).map { i in
            let (r, g, b) = color(Double(i) / 255)
            func byte(_ v: Double) -> UInt8 { UInt8((Swift.min(1, Swift.max(0, v)) * 255).rounded()) }
            return (byte(r), byte(g), byte(b))
        }
    }

    func color(_ x: Double) -> (Double, Double, Double) {
        switch self {
        case .gray: return (x, x, x)
        case .copper: return (1.25 * x, 0.7812 * x, 0.4975 * x)
        case .heat: return Self.stops(x, [(0, 0x000000), (0.35, 0x8C1A0A), (0.7, 0xF08C00), (1, 0xFFFBE0)])
        case .ice: return Self.stops(x, [(0, 0x000000), (0.35, 0x10306A), (0.7, 0x3A9AD0), (1, 0xEAF7FF)])
        case .bb:
            // DS9's blackbody ramp: red, then green, then blue rise in turn.
            return (2 * x, 2 * x - 0.5, 2 * x - 1)
        case .magma: return Self.stops(x, [(0, 0x000004), (0.0625, 0x0A0822), (0.125, 0x1D1147), (0.1875, 0x36106B), (0.25, 0x51127C), (0.3125, 0x6A1C81), (0.375, 0x832681), (0.4375, 0x9C2E7F), (0.5, 0xB73779), (0.5625, 0xD0416F), (0.625, 0xE75263), (0.6875, 0xF56B5C), (0.75, 0xFC8961), (0.8125, 0xFEA772), (0.875, 0xFEC488), (0.9375, 0xFDE2A3), (1, 0xFCFDBF)])
        case .inferno: return Self.stops(x, [(0, 0x000004), (0.0625, 0x0B0724), (0.125, 0x210C4A), (0.1875, 0x3D0965), (0.25, 0x57106E), (0.3125, 0x71196E), (0.375, 0x8A226A), (0.4375, 0xA32C61), (0.5, 0xBC3754), (0.5625, 0xD24644), (0.625, 0xE45A31), (0.6875, 0xF1731D), (0.75, 0xF98E09), (0.8125, 0xFCAC11), (0.875, 0xF9CB35), (0.9375, 0xF2EA69), (1, 0xFCFFA4)])
        case .plasma: return Self.stops(x, [(0, 0x0D0887), (0.0625, 0x310597), (0.125, 0x4C02A1), (0.1875, 0x6600A7), (0.25, 0x7E03A8), (0.3125, 0x9511A1), (0.375, 0xAA2395), (0.4375, 0xBC3587), (0.5, 0xCC4778), (0.5625, 0xDA5A6A), (0.625, 0xE66C5C), (0.6875, 0xF0804E), (0.75, 0xF89540), (0.8125, 0xFDAC33), (0.875, 0xFDC527), (0.9375, 0xF8DF25), (1, 0xF0F921)])
        case .viridis: return Self.stops(x, [(0, 0x440154), (0.0625, 0x48186A), (0.125, 0x472D7B), (0.1875, 0x424086), (0.25, 0x3B528B), (0.3125, 0x33638D), (0.375, 0x2C728E), (0.4375, 0x26828E), (0.5, 0x21918C), (0.5625, 0x1FA088), (0.625, 0x28AE80), (0.6875, 0x3FBC73), (0.75, 0x5EC962), (0.8125, 0x84D44B), (0.875, 0xADDC30), (0.9375, 0xD8E219), (1, 0xFDE725)])
        case .cividis: return Self.stops(x, [(0, 0x00224E), (0.0625, 0x002E6A), (0.125, 0x1A386F), (0.1875, 0x32436D), (0.25, 0x434E6C), (0.3125, 0x535A6D), (0.375, 0x61656F), (0.4375, 0x6F7073), (0.5, 0x7D7C78), (0.5625, 0x8C8878), (0.625, 0x9B9476), (0.6875, 0xABA072), (0.75, 0xBCAE6C), (0.8125, 0xCDBB63), (0.875, 0xDEC958), (0.9375, 0xF0D846), (1, 0xFEE838)])
        case .cubehelix: return Self.stops(x, [(0, 0x000000), (0.0625, 0x150B1D), (0.125, 0x1B1E3B), (0.1875, 0x17374D), (0.25, 0x16534C), (0.3125, 0x236A3E), (0.375, 0x447731), (0.4375, 0x727B32), (0.5, 0xA1794A), (0.5625, 0xC57A76), (0.625, 0xD484A9), (0.6875, 0xD198D4), (0.75, 0xC6B4EE), (0.8125, 0xC1D1F3), (0.875, 0xCBE8F0), (0.9375, 0xE3F6F0), (1, 0xFFFFFF)])
        case .torch: return Self.stops(x, [(0, 0x000000), (0.0625, 0x040A14), (0.125, 0x031A39), (0.1875, 0x01256A), (0.25, 0x2C2497), (0.3125, 0x4F3096), (0.375, 0x6B3D90), (0.4375, 0x87478C), (0.5, 0xA45087), (0.5625, 0xC2577C), (0.625, 0xDF616A), (0.6875, 0xF77154), (0.75, 0xFF8F4F), (0.8125, 0xFAB16F), (0.875, 0xF5CFA0), (0.9375, 0xF5E9D4), (1, 0xFFFFFF)])
        case .freeze: return Self.stops(x, [(0, 0x000000), (0.0625, 0x0A080F), (0.125, 0x1B162A), (0.1875, 0x2A2347), (0.25, 0x382E69), (0.3125, 0x42398F), (0.375, 0x4746B9), (0.4375, 0x3C59D9), (0.5, 0x2572E0), (0.5625, 0x1A89DD), (0.625, 0x2D9ED9), (0.6875, 0x4CB0D7), (0.75, 0x6FC2D6), (0.8125, 0x95D1D8), (0.875, 0xBBE0E1), (0.9375, 0xDFEFEF), (1, 0xFFFFFF)])
        case .ember: return Self.stops(x, [(0, 0x000000), (0.0625, 0x07070E), (0.125, 0x1E1123), (0.1875, 0x361733), (0.25, 0x501A3E), (0.3125, 0x6A1A44), (0.375, 0x861545), (0.4375, 0xA10C40), (0.5, 0xBA0D34), (0.5625, 0xCE2625), (0.625, 0xDB4217), (0.6875, 0xE55D09), (0.75, 0xEC7801), (0.8125, 0xF19206), (0.875, 0xF4AC17), (0.9375, 0xF3C72B), (1, 0xF1E13E)])
        case .sepia: return Self.stops(x, [(0, 0x000000), (0.0625, 0x0A070B), (0.125, 0x1D151E), (0.1875, 0x302030), (0.25, 0x442A3F), (0.3125, 0x59344B), (0.375, 0x6C3F52), (0.4375, 0x7F4C57), (0.5, 0x905A5B), (0.5625, 0x9F6960), (0.625, 0xAC7A67), (0.6875, 0xB78D71), (0.75, 0xBFA180), (0.8125, 0xC8B693), (0.875, 0xD0CAA9), (0.9375, 0xD9E0C1), (1, 0xE4F4DA)])
        case .gothic: return Self.stops(x, [(0, 0x000000), (0.0625, 0x080812), (0.125, 0x171731), (0.1875, 0x272156), (0.25, 0x3C2482), (0.3125, 0x5917B1), (0.375, 0x7805C9), (0.4375, 0x931CCA), (0.5, 0xAD31C5), (0.5625, 0xC446BB), (0.625, 0xCA69B8), (0.6875, 0xC888C9), (0.75, 0xC8A3DC), (0.8125, 0xC9BDEE), (0.875, 0xD0D6F7), (0.9375, 0xE6ECF9), (1, 0xFFFFFF)])
        case .ocean: return Self.stops(x, [(0, 0x1C0041), (0.0625, 0x231653), (0.125, 0x262864), (0.1875, 0x273972), (0.25, 0x254A7E), (0.3125, 0x255B88), (0.375, 0x276B8F), (0.4375, 0x2D7B96), (0.5, 0x388B9C), (0.5625, 0x469BA2), (0.625, 0x59ABA7), (0.6875, 0x72B9AD), (0.75, 0x90C7B6), (0.8125, 0xAED3C5), (0.875, 0xCBE1D7), (0.9375, 0xE6F0EB), (1, 0xFFFFFF)])
        case .hot: return Self.stops(x, [(0, 0x0B0000), (0.0625, 0x350000), (0.125, 0x5F0000), (0.1875, 0x890000), (0.25, 0xB30000), (0.3125, 0xDD0000), (0.375, 0xFF0800), (0.4375, 0xFF3200), (0.5, 0xFF5C00), (0.5625, 0xFF8600), (0.625, 0xFFB000), (0.6875, 0xFFDA00), (0.75, 0xFFFF07), (0.8125, 0xFFFF46), (0.875, 0xFFFF85), (0.9375, 0xFFFFC4), (1, 0xFFFFFF)])
        case .bone: return Self.stops(x, [(0, 0x000000), (0.0625, 0x0E0E13), (0.125, 0x1C1C27), (0.1875, 0x2A2A3A), (0.25, 0x38384E), (0.3125, 0x464661), (0.375, 0x545574), (0.4375, 0x626882), (0.5, 0x707B90), (0.5625, 0x7E8F9E), (0.625, 0x8CA2AC), (0.6875, 0x9AB5BA), (0.75, 0xA9C8C8), (0.8125, 0xBFD6D6), (0.875, 0xD5E4E4), (0.9375, 0xEAF2F2), (1, 0xFFFFFF)])
        case .pink: return Self.stops(x, [(0, 0x1E0000), (0.0625, 0x553434), (0.125, 0x744A4A), (0.1875, 0x8D5A5A), (0.25, 0xA16868), (0.3125, 0xB47575), (0.375, 0xC38280), (0.4375, 0xCA988A), (0.5, 0xD0AC94), (0.5625, 0xD7BD9C), (0.625, 0xDDCDA5), (0.6875, 0xE3DCAD), (0.75, 0xE9E9B6), (0.8125, 0xEFEFCB), (0.875, 0xF4F4DE), (0.9375, 0xFAFAF0), (1, 0xFFFFFF)])
        case .gnuplot2: return Self.stops(x, [(0, 0x000000), (0.0625, 0x000040), (0.125, 0x000080), (0.1875, 0x0000C0), (0.25, 0x0100FF), (0.3125, 0x3300FF), (0.375, 0x6500FF), (0.4375, 0x970AF5), (0.5, 0xC92AD5), (0.5625, 0xFB4AB5), (0.625, 0xFF6A95), (0.6875, 0xFF8A75), (0.75, 0xFFAA55), (0.8125, 0xFFCA35), (0.875, 0xFFEA15), (0.9375, 0xFFFF43), (1, 0xFFFFFF)])
        case .cmrmap: return Self.stops(x, [(0, 0x000000), (0.0625, 0x131340), (0.125, 0x262680), (0.1875, 0x3A26A0), (0.25, 0x4D26BF), (0.3125, 0x732D9F), (0.375, 0x9A337E), (0.4375, 0xCD3A52), (0.5, 0xFF4126), (0.5625, 0xF26112), (0.625, 0xE68100), (0.6875, 0xE6A10D), (0.75, 0xE6C01C), (0.8125, 0xE6D34F), (0.875, 0xE6E683), (0.9375, 0xF3F3C3), (1, 0xFFFFFF)])
        case .cosmic: return Self.stops(x, [(0, 0x000000), (0.0625, 0x0A060E), (0.125, 0x1D1028), (0.1875, 0x2F1747), (0.25, 0x421A6C), (0.3125, 0x54139B), (0.375, 0x6004CD), (0.4375, 0x5B31E6), (0.5, 0x4B56E5), (0.5625, 0x3B72DF), (0.625, 0x2C88DB), (0.6875, 0x219DD8), (0.75, 0x17B1D7), (0.8125, 0x0BC4D7), (0.875, 0x03D9D6), (0.9375, 0x20EDD4), (1, 0x5FFDD0)])
        case .amber: return Self.stops(x, [(0, 0x000000), (0.0625, 0x0D0607), (0.125, 0x231215), (0.1875, 0x391C20), (0.25, 0x502528), (0.3125, 0x672D2D), (0.375, 0x7D352E), (0.4375, 0x92402B), (0.5, 0xA64C27), (0.5625, 0xB75C22), (0.625, 0xC56E1E), (0.6875, 0xD2811E), (0.75, 0xDD9622), (0.8125, 0xE6AC2A), (0.875, 0xEEC337), (0.9375, 0xF5DB46), (1, 0xFBF357)])
        case .lilac: return Self.stops(x, [(0, 0x000000), (0.0625, 0x01090C), (0.125, 0x001928), (0.1875, 0x042649), (0.25, 0x1E2D6C), (0.3125, 0x3E3280), (0.375, 0x593B84), (0.4375, 0x6F4681), (0.5, 0x82537C), (0.5625, 0x936277), (0.625, 0xA27272), (0.6875, 0xAC846E), (0.75, 0xB2996D), (0.8125, 0xB4AF6F), (0.875, 0xB1C772), (0.9375, 0xA7E176), (1, 0x92FB7A)])
        case .sunburst: return Self.stops(x, [(0, 0x000000), (0.0625, 0x0F060D), (0.125, 0x290F20), (0.1875, 0x44142D), (0.25, 0x601634), (0.3125, 0x7D1534), (0.375, 0x9A102F), (0.4375, 0xB60F22), (0.5, 0xCB270D), (0.5625, 0xD64B0A), (0.625, 0xDC6A22), (0.6875, 0xDF873F), (0.75, 0xE0A360), (0.8125, 0xE0BD86), (0.875, 0xE3D6B0), (0.9375, 0xEDECDC), (1, 0xFFFFFF)])
        case .flamingo: return Self.stops(x, [(0, 0x000000), (0.0625, 0x100603), (0.125, 0x2A1107), (0.1875, 0x44190B), (0.25, 0x5F1E0F), (0.3125, 0x7C1D16), (0.375, 0x991722), (0.4375, 0xB60538), (0.5, 0xCD0C5A), (0.5625, 0xDA337F), (0.625, 0xE0579E), (0.6875, 0xE278B5), (0.75, 0xE397C7), (0.8125, 0xE5B3D6), (0.875, 0xEACEE4), (0.9375, 0xF2E8F1), (1, 0xFFFFFF)])
        case .jungle: return Self.stops(x, [(0, 0x000000), (0.0625, 0x050B08), (0.125, 0x0B1E15), (0.1875, 0x0E301E), (0.25, 0x0D4224), (0.3125, 0x095326), (0.375, 0x046524), (0.4375, 0x0D761C), (0.5, 0x2C8706), (0.5625, 0x57931B), (0.625, 0x749F3F), (0.6875, 0x8DAD5F), (0.75, 0xA4BC80), (0.8125, 0xBBCBA1), (0.875, 0xD1DBC2), (0.9375, 0xE8EDE2), (1, 0xFFFFFF)])
        case .voltage: return Self.stops(x, [(0, 0x000000), (0.0625, 0x0F060C), (0.125, 0x280F22), (0.1875, 0x41143C), (0.25, 0x59145C), (0.3125, 0x700E84), (0.375, 0x7E18AE), (0.4375, 0x8334CF), (0.5, 0x8252E5), (0.5625, 0x7C6FF5), (0.625, 0x738AFD), (0.6875, 0x6EA4FE), (0.75, 0x7BBBF7), (0.8125, 0x9ACDF1), (0.875, 0xBDDEF0), (0.9375, 0xE0EEF5), (1, 0xFFFFFF)])
        case .rainbow:
            // A polynomial fit to the Turbo map (Mikhailov 2019), from dark blue through green and yellow to dark red.
            let r = 0.13572138 + x * (4.61539260 + x * (-42.66032258 + x * (132.13108234 + x * (-152.94239396 + x * 59.28637943))))
            let g = 0.09140261 + x * (2.19418839 + x * (4.84296658 + x * (-14.18503333 + x * (4.27729857 + x * 2.82956604))))
            let b = 0.10667330 + x * (12.64194608 + x * (-60.58204836 + x * (110.36276771 + x * (-89.90310912 + x * 27.34824973))))
            return (r, g, b)
        }
    }

    private static func stops(_ x: Double, _ s: [(Double, Int)]) -> (Double, Double, Double) {
        func rgb(_ c: Int) -> (Double, Double, Double) {
            (Double((c >> 16) & 0xFF) / 255, Double((c >> 8) & 0xFF) / 255, Double(c & 0xFF) / 255)
        }
        for k in 1..<s.count where x <= s[k].0 {
            let f = (x - s[k - 1].0) / (s[k].0 - s[k - 1].0)
            let a = rgb(s[k - 1].1), b = rgb(s[k].1)
            return (a.0 + f * (b.0 - a.0), a.1 + f * (b.1 - a.1), a.2 + f * (b.2 - a.2))
        }
        return rgb(s.last!.1)
    }
}

public enum Render {
    /// The 16-bit to 8-bit table. Histogram equalization needs the frame's 65536-bin histogram: each level
    /// then maps to the fraction of pixels between black and that level, so each display shade covers
    /// roughly the same number of pixels.
    public static func lut(black: Double, white: Double, stretch: Stretch, invert: Bool = false,
                           histogram: [UInt32]? = nil) -> [UInt8] {
        var t = [UInt8](repeating: 0, count: 65536)
        let span = Swift.max(white - black, 1e-6)
        let cdf = stretch == .histeq ? histogramCDF(black: black, white: white, histogram: histogram) : nil
        for v in 0..<65536 {
            var y: Double
            if let c = cdf { y = c[v] } else {
                let x = Swift.min(1, Swift.max(0, (Double(v) - black) / span))
                y = stretch.apply(x)
            }
            if invert { y = 1 - y }
            t[v] = UInt8((y * 255).rounded())
        }
        return t
    }

    /// The fraction of the frame's pixels between black and each value, for Hist eq; nil without a histogram.
    static func histogramCDF(black: Double, white: Double, histogram: [UInt32]?) -> [Double]? {
        guard let h = histogram, h.count == 65536 else { return nil }
        let lo = Swift.max(0, Swift.min(65535, Int(black.rounded(.down))))
        let hi = Swift.max(lo, Swift.min(65535, Int(white.rounded(.up))))
        var c = [Double](repeating: 0, count: 65536)
        var run = 0.0
        for v in lo...hi { run += Double(h[v]); c[v] = run }
        guard run > 0 else { return nil }
        for v in lo...hi { c[v] /= run }
        for v in (hi + 1)..<65536 where hi < 65535 { c[v] = 1 }
        return c
    }

    /// Entries in the table for real values, spread evenly from the black level to the white level.
    public static let realSteps = 65536

    /// The display table for real values: entry k is the display byte of black + k (white − black)/(realSteps − 1).
    /// Hist eq interpolates the cumulative histogram between whole counts, so the curve stays continuous.
    public static func realLUT(black: Double, white: Double, stretch: Stretch, invert: Bool = false,
                               histogram: [UInt32]? = nil) -> [UInt8] {
        let n = realSteps
        var t = [UInt8](repeating: 0, count: n)
        let span = Swift.max(white - black, 1e-6)
        let cdf = stretch == .histeq ? histogramCDF(black: black, white: white, histogram: histogram) : nil
        for k in 0..<n {
            let x = Double(k) / Double(n - 1)
            var y: Double
            if let c = cdf {
                let v = Swift.min(Swift.max(black + x * span, 0), 65535)
                let i = Swift.min(Int(v), 65534), f = v - Double(i)
                y = c[i] * (1 - f) + c[i + 1] * f
            } else {
                y = stretch.apply(x)
            }
            if invert { y = 1 - y }
            t[k] = UInt8((y * 255).rounded())
        }
        return t
    }

    /// An image of real values through a table from `realLUT`. With `reduce` k > 1 the image is 1/k the size:
    /// each pixel is the average of the display bytes of a k × k block (the stretch first, then the average).
    public static func image(real v: [Float], width: Int, height: Int, black: Double, white: Double,
                             table: [UInt8], map: ColorMap = .gray, reduce k: Int = 1) -> CGImage? {
        let n = width * height
        guard v.count == n, table.count == realSteps else { return nil }
        let b = Float(black), scale = Float(realSteps - 1) / Float(Swift.max(white - black, 1e-6)), top = Float(realSteps - 1)
        return v.withUnsafeBufferPointer { p in
            table.withUnsafeBufferPointer { t in
                let pp = p.baseAddress!, tp = t.baseAddress!
                return render(width: width, height: height, reduce: k, palette: map == .gray ? nil : map.palette) { i in
                    let j = Swift.min(Swift.max(((pp[i] - b) * scale).rounded(), 0), top)
                    return tp[j.isFinite ? Int(j) : 0]
                }
            }
        }
    }

    /// An image of display data with the given levels and curve.
    public static func image(_ d: DisplayData, width: Int, height: Int, black: Double, white: Double, stretch: Stretch,
                             invert: Bool, histogram: [UInt32]?, map: ColorMap) -> CGImage? {
        switch d {
        case .counts(let px):
            return image(px, width: width, height: height,
                         table: lut(black: black, white: white, stretch: stretch, invert: invert, histogram: histogram), map: map)
        case .real(let v):
            return image(real: v, width: width, height: height, black: black, white: white,
                         table: realLUT(black: black, white: white, stretch: stretch, invert: invert, histogram: histogram), map: map)
        }
    }

    /// An 8-bit gray image of the frame.
    public static func image(_ f: Frame, black: Double, white: Double, stretch: Stretch, invert: Bool = false) -> CGImage? {
        image(f.pixels, width: f.width, height: f.height, table: lut(black: black, white: white, stretch: stretch, invert: invert))
    }

    public static func image(_ pixels: [UInt16], width: Int, height: Int, table: [UInt8], map: ColorMap = .gray,
                             reduce k: Int = 1) -> CGImage? {
        guard pixels.count == width * height, table.count == 65536 else { return nil }
        return pixels.withUnsafeBufferPointer { p in
            table.withUnsafeBufferPointer { t in
                let pp = p.baseAddress!, tp = t.baseAddress!
                // Gray draws the bytes directly; a color map draws the same bytes through an indexed color space.
                return render(width: width, height: height, reduce: k, palette: map == .gray ? nil : map.palette) { i in tp[Int(pp[i])] }
            }
        }
    }

    /// The display bytes of a frame, rows split across the cores. With `k` > 1 each output pixel is the rounded
    /// average of the bytes of a k × k block of the frame (smaller at the right and bottom edges), and the image
    /// is ceil(width / k) by ceil(height / k). `byte(i)` is the display byte of the frame's pixel i.
    @inline(__always)
    private static func render(width: Int, height: Int, reduce k: Int, palette: [(UInt8, UInt8, UInt8)]?,
                               byte: (Int) -> UInt8) -> CGImage? {
        let k = Swift.max(1, k)
        let ow = (width + k - 1) / k, oh = (height + k - 1) / k
        guard let out = malloc(ow * oh)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        if k == 1 {
            DispatchQueue.concurrentPerform(iterations: height) { y in
                for x in 0..<width { out[y * width + x] = byte(y * width + x) }
            }
        } else {
            DispatchQueue.concurrentPerform(iterations: oh) { oy in
                let y0 = oy * k, y1 = Swift.min(height, y0 + k)
                for ox in 0..<ow {
                    let x0 = ox * k, x1 = Swift.min(width, x0 + k)
                    var sum = 0
                    for y in y0..<y1 { for x in x0..<x1 { sum += Int(byte(y * width + x)) } }
                    let area = (y1 - y0) * (x1 - x0)
                    out[oy * ow + ox] = UInt8((sum + area / 2) / area)
                }
            }
        }
        return make(owned: out, width: ow, height: oh, components: 1, palette: palette)
    }

    /// Wraps malloc'd bytes, which the image frees, with no copy.
    private static func make(owned bytes: UnsafeMutablePointer<UInt8>, width: Int, height: Int, components: Int,
                             palette: [(UInt8, UInt8, UInt8)]?) -> CGImage? {
        guard let provider = CGDataProvider(dataInfo: nil, data: bytes, size: width * height * components,
                                            releaseData: { _, p, _ in free(UnsafeMutableRawPointer(mutating: p)) })
        else { free(bytes); return nil }
        return makeImage(provider, width: width, height: height, components: components, palette: palette)
    }

    private static func makeImage(_ provider: CGDataProvider, width: Int, height: Int, components: Int,
                                  palette: [(UInt8, UInt8, UInt8)]? = nil) -> CGImage? {
        var space = components == 1 ? CGColorSpaceCreateDeviceGray() : CGColorSpaceCreateDeviceRGB()
        if let palette {
            let flat = palette.flatMap { [$0.0, $0.1, $0.2] }
            guard let indexed = CGColorSpace(indexedBaseSpace: CGColorSpaceCreateDeviceRGB(), last: 255, colorTable: flat)
            else { return nil }
            space = indexed
        }
        let info: CGBitmapInfo = components == 1 ? [] : CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8 * components,
                       bytesPerRow: width * components, space: space, bitmapInfo: info, provider: provider,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// `bins` counts between `lo` and `hi` from the full histogram, for the histogram plot.
    /// With `continuous` (a frame of real values counted after rounding), each count is spread evenly over
    /// a one-count-wide cell, so bins narrower than one count show no gaps between whole values.
    public static func histogram(_ s: Stats, lo: Int, hi: Int, bins: Int = 200, continuous: Bool = false) -> [Double] {
        let a = Swift.max(0, lo), z = Swift.min(65535, hi)
        guard s.histogram.count == 65536, hi > lo, bins > 0 else { return [] }
        var out = [Double](repeating: 0, count: bins)
        guard a <= z else { return out }                  // the range lies wholly outside 0–65535
        let width = Double(hi - lo + 1) / Double(bins)
        for v in a...z {
            let n = Double(s.histogram[v])
            guard n > 0 else { continue }
            if continuous && width < 1 {
                // The one-count-wide cell of v, in bin units: the same cell a whole count fills below.
                let p0 = Double(v - lo) / width, p1 = p0 + 1 / width
                var b = Swift.max(0, Int(p0.rounded(.down)))
                while b < bins && Double(b) < p1 {
                    let overlap = Swift.min(p1, Double(b + 1)) - Swift.max(p0, Double(b))
                    if overlap > 0 { out[b] += n * overlap * width }
                    b += 1
                }
            } else {
                out[Swift.min(bins - 1, Int(Double(v - lo) / width))] += n
            }
        }
        return out
    }
}
