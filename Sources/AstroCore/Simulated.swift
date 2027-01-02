import Foundation

// A stand-in for an Apx26 when no camera is attached (ASTRO_SIM=1 or the "Simulated camera" entry). It draws one of
// several scenes (stars, galaxies, a backlit dot grid, a flat field, a capped dark) through a detector model: bias,
// pixel-to-pixel gain variation, dark current with hot pixels, shot and read noise, a 50 000 e⁻ full well, cosmic
// rays, and a cooler that relaxes to its setpoint.

struct FastRandom {
    var s: UInt64
    mutating func next() -> UInt64 {
        s ^= s << 13; s ^= s >> 7; s ^= s << 17
        return s
    }
    mutating func uniform() -> Double { Double(next() >> 11) * (1.0 / 9007199254740992.0) }
    /// A standard normal deviate (Box–Muller).
    mutating func normal() -> Double { (-2 * log(Swift.max(uniform(), 1e-300))).squareRoot() * cos(2 * .pi * uniform()) }
    mutating func gaussian() -> Double {
        // Sum of four uniforms, rescaled: close enough to Gaussian for display noise and much faster.
        let u = uniform() + uniform() + uniform() + uniform()
        return (u - 2) * 1.7320508
    }
    mutating func poisson(_ mean: Double) -> Int {
        if mean > 30 { return Swift.max(0, Int((mean + mean.squareRoot() * gaussian()).rounded())) }
        let l = exp(-mean); var k = 0; var p = 1.0
        repeat { k += 1; p *= uniform() } while p > l
        return k - 1
    }
}

/// A fixed number in [0, 1) for each pixel, the same in every frame: the fixed pattern of the sensor.
@inline(__always) func pixelHash(_ i: Int, _ salt: UInt64) -> Double {
    var z = UInt64(truncatingIfNeeded: i) &+ salt &* 0x9E3779B97F4A7C15
    z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
    z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
    z ^= z >> 31
    return Double(z >> 11) * (1.0 / 9007199254740992.0)
}

public enum SimSceneKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case stars, galaxies, dotGrid, flat, dark
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .stars: "Stars"; case .galaxies: "Galaxies"; case .dotGrid: "Grid"; case .flat: "Flat"; case .dark: "Dark"
        }
    }
}

/// What the simulated camera looks at, and how. Lengths are in sensor pixels, rates in electrons per second.
public struct SimScene: Codable, Equatable, Sendable {
    public var kind: SimSceneKind = .stars
    public var seeing = 2.5            // FWHM of the point-spread function
    public var sky = 30.0              // per pixel
    public var skyGradient = 20.0      // percent change in sky brightness corner to corner, as from moonlight
    public var satellite = false       // one trail across each frame
    public var gridPitch = 200.0       // dot spacing
    public var gridDot = 20.0          // dot diameter
    public var gridAngle = 0.5         // degrees, counterclockwise
    public var gridRate = 3000.0       // inside a dot
    public var flatRate = 15000.0      // at the center of the flat
    public var vignetting = 25.0       // percent lower in the corners than at the center
    public var dust = true             // shadows of dust on the window
    public init() {}
}

public final class SimulatedCamera: CameraBackend {
    public private(set) var properties = CameraProperties(model: "Simulated Apx26", manufacturer: "Atik", serial: "SIM",
                                                          width: 6248, height: 4176, pixelX: 3.76, pixelY: 3.76,
                                                          sdkVersion: AtikSDK.version, driver: .sim)
    // The app bins the simulated frames, as it does for an Atik whose SDK refuses a binning.
    private static let simMaxBin = 4
    private struct Star { var x: Double, y: Double, flux: Double }
    private enum GalaxyKind { case elliptical, spiral, barred, flocculent, disk }
    /// A galaxy: an exponential disk with a de Vaucouleurs bulge, or a pure de Vaucouleurs elliptical. Spirals
    /// carry two logarithmic arms (grand design), two arms from the ends of a bar (barred), or many short arm
    /// segments (flocculent), all patchy, with knots of star formation along them.
    private struct Galaxy {
        var x: Double, y: Double, flux: Double, re: Double, q: Double, pa: Double, bulge: Double
        var kind = GalaxyKind.disk, pitch = 0.3, phase = 0.0
        var barLength = 0.0, barAngle = 0.0, barFraction = 0.0
        var seed: UInt64 = 1
        var knots: [Star] = []
    }
    private struct Dust { var x: Double, y: Double, r: Double, depth: Double }
    private var stars: [Star] = []
    private var galaxies: [Galaxy] = []
    /// Each galaxy's smooth light in electrons per second per pixel, built on first use.
    private struct Template { let x0: Int, y0: Int, w: Int, h: Int, rate: [Float] }
    private var templates: [Int: Template] = [:]
    private var dust: [Dust] = []
    private var rng = FastRandom(s: 0x9E3779B97F4A7C15)
    private var temp = 20.0, target: Double?, lastTempTime = Date()
    private var gain = GainState(mode: .medium, gain: 70, gainMin: 0, gainMax: 420, offset: 400, offsetMin: 0, offsetMax: 4095,
                                 presets: [.low: (0, 200), .medium: (70, 400), .high: (300, 1000)])
    var speed = ReadoutSpeed.powerSave
    var simPreview = false, simHotPixels = false
    var simOptions: [UInt16: Int] = [:]
    /// ASTRO_SIM_ZWO=1 makes the simulator report a ZWO camera's controls (fan, hub, generic list, full trigger modes);
    /// otherwise it reports an Atik's (GPIO, one external trigger).
    let simZWO = ProcessInfo.processInfo.environment["ASTRO_SIM_ZWO"] != nil
    /// ASTRO_SIM_CHAM=1 makes the simulator report a GenICam camera's controls: trigger lines and delay, an output
    /// line, stored settings and the listed features, as a Chameleon3 or a GigE Vision camera does.
    let simCham = ProcessInfo.processInfo.environment["ASTRO_SIM_CHAM"] != nil
    var simSettings = CameraSettings()
    var simFeatures: [String: FeatureValue] = [:]
    var simUserSetDefault = "Default"
    var simStrobe = StrobeSetup()
    var simBits = 16
    var simTrigger = TriggerSetup()
    var simGpio = GpioState(lines: 4, direction: 0, values: 0)
    var simZWOState = ZWOState()
    var simControls: [Int: Int] = [:]
    private var armedAt: Date?, fired = false, triggerText: String?
    /// ASTRO_SIM_TRIGGER=seconds: an external trigger arrives this long after the camera is armed. Unset, it never does.
    private let autoTrigger = Double(ProcessInfo.processInfo.environment["ASTRO_SIM_TRIGGER"] ?? "")
    public var scene = SimScene()
    private var started: Date?, length = 0.0, kind = FrameKind.light, bin = 1, sub: Subframe?
    private var aborted = false
    private let fullWell = 50_000.0
    private let canceled = CancelFlag()
    /// Test hooks: ASTRO_SIM_OPEN seconds of connect time, ASTRO_SIM_SLOW seconds of exposure and download that
    /// only cancel() or abort() can cut short. Both are unset in normal use.
    public static let openDelay = Double(ProcessInfo.processInfo.environment["ASTRO_SIM_OPEN"] ?? "") ?? 0
    private let slowSeconds = Double(ProcessInfo.processInfo.environment["ASTRO_SIM_SLOW"] ?? "") ?? 0

    public func cancel() { canceled.set() }

    /// Test hook: this many connections are refused before one succeeds.
    nonisolated(unsafe) public static var refusals = 0
    public static func checkRefusal() throws {
        openLock.lock(); defer { openLock.unlock() }
        if refusals > 0 { refusals -= 1; throw CameraError("simulated refusal") }
    }

    /// Waits as a camera would while connecting; a cancel() ends the wait. Returns false when canceled.
    public func simulateOpen() -> Bool { Self.openDelay <= 0 || canceled.sleep(Self.openDelay) }

    public init() {
        Self.openLock.lock(); Self.opened += 1; Self.openLock.unlock()
        properties.maxBin = Self.simMaxBin
        // Test hook: ASTRO_SIM_SIZE=9576x6388 makes the sensor that size (for timing 61 MP frames).
        if let t = ProcessInfo.processInfo.environment["ASTRO_SIM_SIZE"]?.split(separator: "x").compactMap({ Int($0) }), t.count == 2, t[0] >= 64, t[1] >= 64 {
            properties.width = t[0]; properties.height = t[1]
        }
        var r = FastRandom(s: 12345)
        let w = Double(properties.width), h = Double(properties.height)
        for _ in 0..<1200 {
            // A power-law brightness distribution: many faint stars, a few bright ones.
            stars.append(Star(x: r.uniform() * w, y: r.uniform() * h, flux: 400 * pow(r.uniform() + 0.002, -1.4)))
        }
        // Three large spirals of different types, then smaller galaxies of mixed shapes. Fluxes follow the size
        // squared, so the small galaxies have about the surface brightness of the sky, as faint field galaxies do.
        galaxies.append(Self.spiral(.spiral, x: w * 0.47, y: h * 0.52, re: 300, q: 0.68, pa: 0.5, &r))
        galaxies.append(Self.spiral(.barred, x: w * 0.18, y: h * 0.24, re: 170, q: 0.8, pa: 2.1, &r))
        galaxies.append(Self.spiral(.flocculent, x: w * 0.8, y: h * 0.74, re: 140, q: 0.6, pa: 1.2, &r))
        for _ in 0..<30 {
            let re = 6 + 60 * pow(r.uniform(), 2.2)
            let x = r.uniform() * w, y = r.uniform() * h, pa = r.uniform() * .pi
            if r.uniform() < 0.3 {
                // Elliptical: all bulge, round to moderately flat.
                galaxies.append(Galaxy(x: x, y: y, flux: 45 * re * re * (0.5 + r.uniform()), re: re,
                                       q: 0.55 + 0.45 * r.uniform(), pa: pa, bulge: 1, kind: .elliptical))
                continue
            }
            // Disk: random inclination, so the axis ratio runs from face-on to nearly edge-on.
            let q = Swift.max(0.12, abs(cos(r.uniform() * .pi / 2)))
            if re > 20 && q > 0.4 {
                let u = r.uniform()
                galaxies.append(Self.spiral(u < 0.4 ? .spiral : u < 0.7 ? .barred : .flocculent, x: x, y: y, re: re, q: q, pa: pa, &r))
            } else {
                galaxies.append(Galaxy(x: x, y: y, flux: 25 * re * re * (0.5 + r.uniform()) * q.squareRoot(), re: re,
                                       q: q, pa: pa, bulge: 0.05 + 0.4 * r.uniform(), kind: .disk))
            }
        }
        for _ in 0..<9 {
            dust.append(Dust(x: r.uniform() * w, y: r.uniform() * h, r: 25 + 60 * r.uniform(), depth: 0.015 + 0.04 * r.uniform()))
        }
    }

    /// Simulated cameras opened and not yet closed; the scripted shutdown checks read it.
    public static var openCount: Int { openLock.lock(); defer { openLock.unlock() }; return opened }
    private static let openLock = NSLock()
    nonisolated(unsafe) private static var opened = 0
    private var counted = true

    public func close() {
        guard counted else { return }
        counted = false
        Self.openLock.lock(); Self.opened -= 1; Self.openLock.unlock()
    }

    private func stepTemperature() {
        let now = Date(), dt = now.timeIntervalSince(lastTempTime)
        lastTempTime = now
        let goal = target ?? 20.0
        temp += (goal - temp) * (1 - exp(-dt / 40))
    }

    public func cooling() throws -> CoolingInfo {
        stepTemperature()
        let power = target.map { Swift.min(1, Swift.max(0, (20 - $0) / 45 + 0.1 * (temp - $0))) }
        return CoolingInfo(temperature: (temp * 100).rounded() / 100, on: target != nil, warming: false, power: power ?? 0, canSetpoint: true, setpoint: target)
    }
    public func setCooling(_ celsius: Double) throws { stepTemperature(); target = Swift.min(Swift.max(celsius, -50), 30) }
    public func warmUp() throws { stepTemperature(); target = nil }
    public func gainState() throws -> GainState? { gain }
    public func setPreset(_ mode: GainMode) throws { gain.mode = mode }
    public func setGain(_ g: Int, offset: Int) throws { gain.mode = .custom; gain.gain = g; gain.offset = offset }
    public func readoutSpeed() throws -> ReadoutSpeed? { speed }
    public func setReadoutSpeed(_ s: ReadoutSpeed) throws { speed = s }

    public func begin(exposure: Double, kind: FrameKind, bin: Int, subframe: Subframe?) throws {
        canceled.clear()
        length = exposure; self.kind = kind; self.bin = bin; sub = subframe; aborted = false
        fired = false
        if simTrigger.source == .software { started = Date(); armedAt = nil; triggerText = nil }
        else { started = nil; armedAt = Date(); triggerText = simTrigger.summary }
    }

    public func setTrigger(_ t: TriggerSetup) throws { simTrigger = t }

    public func sendSoftTrigger() throws {
        guard simTrigger.source == .manual, armedAt != nil, !fired else { throw CameraError("the camera is not waiting for a button trigger") }
        fire()
    }

    private func fire() { fired = true; started = Date() }

    public func setBitDepth(_ bits: Int) throws { simBits = bits }
    public func setTriggerOutput(_ o: TriggerOutput) throws {}
    public func gpioState() throws -> GpioState? { simZWO ? nil : simGpio }
    public func setGpioDirection(_ mask: Int) throws { simGpio.direction = mask }
    public func setGpioValues(_ mask: Int) throws { simGpio.values = mask & simGpio.direction }

    private var readout: Double { speed == .fast ? 0.4 : 1.1 }

    public func poll() -> ExposureProgress {
        if armedAt != nil, !fired, !aborted {
            if simTrigger.source == .external, let a = autoTrigger, Date().timeIntervalSince(armedAt!) >= a { fire() }
            else { return ExposureProgress(phase: .waiting, awaitingTrigger: true) }
        }
        if armedAt != nil, !fired, !aborted {
            if simTrigger.source == .external, let a = autoTrigger, Date().timeIntervalSince(armedAt!) >= a { fire() }
            else { return ExposureProgress(phase: .waiting, awaitingTrigger: true) }
        }
        guard let s = started, !aborted else { return ExposureProgress(ready: false, phase: .idle) }
        let t = Date().timeIntervalSince(s)
        if t < length { return ExposureProgress(phase: .exposing, remaining: length - t) }
        if t < length + readout { return ExposureProgress(phase: .downloading, download: Int(100 * (t - length) / readout)) }
        return ExposureProgress(ready: true, phase: .idle)
    }

    /// ASTRO_SIM_ABORT=1 mimics an SDK whose abort cannot interrupt a download (the Atik one): abort() returns only
    /// when the download in progress has ended, and cancel() does not shorten that.
    private let abortWaitsForDownload = ProcessInfo.processInfo.environment["ASTRO_SIM_ABORT"] != nil

    public func abort() {
        if abortWaitsForDownload, let s = started, !aborted {
            let left = length + readout - Date().timeIntervalSince(s)
            if left > 0, Date().timeIntervalSince(s) >= length { Thread.sleep(forTimeInterval: left) }
        }
        aborted = true; started = nil; armedAt = nil
    }

    // MARK: - Drawing, in electrons on the full-resolution readout region

    /// The region being read out: origin and size in sensor pixels.
    private struct Region { let x0: Int, y0: Int, w: Int, h: Int }

    /// Adds `value(dx, dy)` over a box of half-size `r` around sensor position (cx, cy).
    private func addBox(_ e: inout [Double], _ g: Region, _ cx: Double, _ cy: Double, _ r: Double,
                        _ value: (Double, Double) -> Double) {
        let lx = Swift.max(0, Int(floor(cx - r)) - g.x0), hx = Swift.min(g.w - 1, Int(ceil(cx + r)) - g.x0)
        let ly = Swift.max(0, Int(floor(cy - r)) - g.y0), hy = Swift.min(g.h - 1, Int(ceil(cy + r)) - g.y0)
        guard lx <= hx, ly <= hy else { return }
        for y in ly...hy {
            let dy = Double(y + g.y0) + 0.5 - cy
            for x in lx...hx { e[y * g.w + x] += value(Double(x + g.x0) + 0.5 - cx, dy) }
        }
    }

    /// A point source of `total` electrons: a Moffat profile (β = 3) at the seeing.
    private func addPoint(_ e: inout [Double], _ g: Region, _ x: Double, _ y: Double, _ total: Double) {
        guard total > 0.5 else { return }
        let fwhm = Swift.max(scene.seeing, 0.8)
        let beta = 3.0, alpha = fwhm / (2 * (pow(2, 1 / beta) - 1).squareRoot())
        let peak = total * (beta - 1) / (Double.pi * alpha * alpha)
        // Out to where the wings fall below a tenth of an electron, at most 250 pixels.
        let reach = Swift.min(250, Swift.max(3 * fwhm, alpha * pow(peak / 0.1, 1 / (2 * beta))))
        let a2 = alpha * alpha
        addBox(&e, g, x, y, reach) { dx, dy in peak * pow(1 + (dx * dx + dy * dy) / a2, -beta) }
    }

    private func drawStars(_ e: inout [Double], _ g: Region, jx: Double, jy: Double) {
        for st in stars where st.x + 260 > Double(g.x0) && st.x - 260 < Double(g.x0 + g.w)
                            && st.y + 260 > Double(g.y0) && st.y - 260 < Double(g.y0 + g.h) {
            addPoint(&e, g, st.x + jx, st.y + jy, st.flux * length)
        }
    }

    /// Exponential disks with a de Vaucouleurs-like bulge; some carry two logarithmic spiral arms.
    /// A spiral of the given type with its arms, bar and knots set up.
    private static func spiral(_ kind: GalaxyKind, x: Double, y: Double, re: Double, q: Double, pa: Double,
                               _ r: inout FastRandom) -> Galaxy {
        var g = Galaxy(x: x, y: y, flux: 40 * re * re * (0.7 + 0.6 * r.uniform()), re: re, q: q, pa: pa, bulge: 0.15, kind: kind)
        g.seed = UInt64(r.uniform() * 1e9) + 1
        let hd = re / 1.678
        switch kind {
        case .spiral:
            g.pitch = 0.22 + 0.12 * r.uniform()
            g.phase = r.uniform() * 2 * .pi
        case .barred:
            g.pitch = 0.38 + 0.1 * r.uniform()
            g.barLength = hd * (1.2 + 0.3 * r.uniform())
            g.barAngle = r.uniform() * .pi
            g.barFraction = 0.1
            g.bulge = 0.1
            // The arms leave the bar's ends.
            g.phase = g.barAngle - log(g.barLength / hd) / tan(g.pitch)
        case .flocculent:
            g.pitch = 0.3 + 0.1 * r.uniform()
            g.bulge = 0.08
        default: break
        }
        // Star-forming knots in small clusters, just ahead of the arm ridges (anywhere in a flocculent disk).
        let clusters = Swift.max(4, Int(re * 0.5))
        let inner = kind == .barred ? g.barLength / hd : 0.6
        let c = cos(pa), s = sin(pa)
        let scale = g.flux * 0.015 / Double(clusters * 5)
        for _ in 0..<clusters {
            let rad = hd * (inner + (3.4 - inner) * pow(r.uniform(), 0.8))
            var theta: Double
            if kind == .flocculent {
                theta = r.uniform() * 2 * .pi
            } else {
                theta = log(rad / hd) / tan(g.pitch) + (r.uniform() < 0.5 ? 0 : .pi) + g.phase + 0.05 + 0.08 * r.normal()
            }
            let u = rad * cos(theta), v = rad * sin(theta) * q
            let cx = x + u * c - v * s, cy = y + u * s + v * c
            for _ in 0..<(2 + Int(r.uniform() * 7)) {
                // A Pareto (α = 2) spread of brightness: mostly faint, a few bright.
                let f = scale * (1 / Swift.max(r.uniform(), 0.02).squareRoot() - 1)
                g.knots.append(Star(x: cx + 0.02 * re * r.normal(), y: cy + 0.02 * re * r.normal(), flux: f))
            }
        }
        return g
    }

    /// Smooth value noise in three dimensions, 0–1.
    private static func noise(_ x: Double, _ y: Double, _ z: Double, _ seed: UInt64) -> Double {
        let xi = Int(floor(x)), yi = Int(floor(y)), zi = Int(floor(z))
        func f(_ t: Double) -> Double { t * t * (3 - 2 * t) }
        let fx = f(x - Double(xi)), fy = f(y - Double(yi)), fz = f(z - Double(zi))
        func h(_ i: Int, _ j: Int, _ k: Int) -> Double { pixelHash(i &* 73856093 ^ j &* 19349663 ^ k &* 83492791, seed) }
        func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
        let x00 = lerp(h(xi, yi, zi), h(xi + 1, yi, zi), fx), x10 = lerp(h(xi, yi + 1, zi), h(xi + 1, yi + 1, zi), fx)
        let x01 = lerp(h(xi, yi, zi + 1), h(xi + 1, yi, zi + 1), fx), x11 = lerp(h(xi, yi + 1, zi + 1), h(xi + 1, yi + 1, zi + 1), fx)
        return lerp(lerp(x00, x10, fy), lerp(x01, x11, fy), fz)
    }

    /// Noise in coordinates that wind with the arms, so patches stretch along the spiral. `around` sets the
    /// number of patches per turn and `radial` how fast the pattern changes with log radius.
    private static func armNoise(_ along: Double, _ logr: Double, around: Double, radial: Double,
                                 octaves: Int, _ seed: UInt64) -> Double {
        var sum = 0.0, amp = 1.0, norm = 0.0, k = around / (2 * .pi), kr = radial
        for o in 0..<octaves {
            sum += amp * noise(k * cos(along) + 32, k * sin(along) + 32, kr * logr + 32, seed &+ UInt64(o * 7))
            norm += amp; amp *= 0.6; k *= 2; kr *= 2
        }
        return sum / norm
    }

    /// The smooth light of a galaxy, relative units, at offset (dx, dy) from its center: disk with arms and
    /// dust lanes, bulge and bar. Normalized afterward from the template's sum.
    private static func galaxyLight(_ gal: Galaxy, _ dx: Double, _ dy: Double) -> (disk: Double, bulge: Double, bar: Double) {
        let hd = gal.re / 1.678
        let c = cos(gal.pa), s = sin(gal.pa)
        let u = dx * c + dy * s, vs = -dx * s + dy * c
        let qb = gal.kind == .elliptical ? gal.q : Swift.max(gal.q, 0.75)
        let rb = gal.kind == .elliptical ? gal.re : 0.2 * gal.re
        let rbul = Swift.max((u * u + (vs / qb) * (vs / qb)).squareRoot(), 0.5)
        let bulge = exp(-7.67 * pow(rbul / rb, 0.25))
        if gal.kind == .elliptical { return (0, bulge, 0) }
        let v = vs / gal.q
        let r = Swift.max((u * u + v * v).squareRoot(), 1e-3)
        let logr = log(r / hd), theta = atan2(v, u)
        let wind = 1 / tan(gal.pitch)
        var mod = 1.0
        switch gal.kind {
        case .spiral, .barred:
            // Two patchy arms of modest contrast over the smooth disk, each with a dust lane on its inner side.
            let along = theta - gal.phase - wind * logr
            var d = (2 * along).truncatingRemainder(dividingBy: 2 * .pi)
            if d > .pi { d -= 2 * .pi } else if d < -.pi { d += 2 * .pi }
            d /= 2
            let ridge = exp(-0.5 * (d / 0.28) * (d / 0.28))
            let patch = Swift.min(Swift.max((armNoise(along, logr, around: 10, radial: 3, octaves: 3, gal.seed) - 0.3) / 0.4, 0), 1.6)
            let start = gal.kind == .barred ? 0.95 * gal.barLength : 0.5 * hd
            let onset = 1 / (1 + exp(-(r - start) / ((gal.kind == .barred ? 0.08 : 0.2) * hd)))
            let fade = exp(-Swift.max(r - 3.5 * hd, 0) / hd)
            mod = 1 + 1.6 * onset * fade * (ridge * patch * 1.6 - 0.35)
            let lane = 0.45 * onset * exp(-0.5 * pow((d + 0.3) / 0.07, 2)) * exp(-r / (3 * hd)) * (0.5 + patch)
            mod *= Swift.max(1 - lane, 0.2)
        case .flocculent:
            // Many short arm fragments: noise stretched along a spiral.
            let along = theta - wind * logr
            let n = armNoise(along, logr, around: 11, radial: 2, octaves: 2, gal.seed)
            let onset = 1 / (1 + exp(-(r - 0.4 * hd) / (0.2 * hd)))
            mod = 1 + onset * 1.6 * (pow(Swift.max(n - 0.4, 0), 1.3) * 4.5 - 0.3)
        default: break
        }
        if gal.kind == .disk && gal.q < 0.3 {
            // A dust lane along the midplane of an edge-on disk.
            mod *= 1 - 0.7 * exp(-0.5 * pow(vs / (0.06 * hd + 0.6), 2))
        }
        var bar = 0.0
        if gal.barLength > 0 {
            let ub = u * cos(gal.barAngle) + v * sin(gal.barAngle), vb = -u * sin(gal.barAngle) + v * cos(gal.barAngle)
            let ba = gal.barLength
            bar = exp(-0.5 * pow(vb / (0.13 * ba), 2)) / (1 + exp((abs(ub) - ba) / (0.06 * ba)))
        }
        return (exp(-r / hd) * Swift.max(mod, 0.15), bulge, bar)
    }

    /// The galaxy's smooth light in electrons per second, computed over its box on all cores.
    private func template(_ index: Int) -> Template {
        if let t = templates[index] { return t }
        let gal = galaxies[index]
        let reach = Swift.min(4.5 * gal.re, 1500)
        let x0 = Int(floor(gal.x - reach)), y0 = Int(floor(gal.y - reach))
        let n = Int(ceil(2 * reach)) + 1
        var disk = [Float](repeating: 0, count: n * n), bulge = disk, bar = disk
        disk.withUnsafeMutableBufferPointer { dp in
            bulge.withUnsafeMutableBufferPointer { bp in
                bar.withUnsafeMutableBufferPointer { rp in
                    let d = dp.baseAddress!, b = bp.baseAddress!, br = rp.baseAddress!
                    DispatchQueue.concurrentPerform(iterations: n) { y in
                        let dy = Double(y0 + y) + 0.5 - gal.y
                        for x in 0..<n {
                            let l = Self.galaxyLight(gal, Double(x0 + x) + 0.5 - gal.x, dy)
                            d[y * n + x] = Float(l.disk); b[y * n + x] = Float(l.bulge); br[y * n + x] = Float(l.bar)
                        }
                    }
                }
            }
        }
        let fd = gal.kind == .elliptical ? 0 : 1 - gal.bulge - gal.barFraction
        let sd = Double(disk.reduce(0, +)), sb = Double(bulge.reduce(0, +)), sr = Double(bar.reduce(0, +))
        let kd = Float(sd > 0 ? gal.flux * fd * 0.985 / sd : 0)
        let kb = Float(sb > 0 ? gal.flux * (gal.kind == .elliptical ? 1 : gal.bulge) / sb : 0)
        let kr = Float(sr > 0 ? gal.flux * gal.barFraction / sr : 0)
        var rate = [Float](repeating: 0, count: n * n)
        for i in 0..<(n * n) { rate[i] = kd * disk[i] + kb * bulge[i] + kr * bar[i] }
        let t = Template(x0: x0, y0: y0, w: n, h: n, rate: rate)
        templates[index] = t
        return t
    }

    private func drawGalaxies(_ e: inout [Double], _ g: Region) {
        for (i, gal) in galaxies.enumerated() {
            let reach = Swift.min(4.5 * gal.re, 1500)
            guard gal.x + reach > Double(g.x0), gal.x - reach < Double(g.x0 + g.w),
                  gal.y + reach > Double(g.y0), gal.y - reach < Double(g.y0 + g.h) else { continue }
            let t = template(i)
            let lx = Swift.max(g.x0, t.x0), hx = Swift.min(g.x0 + g.w, t.x0 + t.w)
            let ly = Swift.max(g.y0, t.y0), hy = Swift.min(g.y0 + g.h, t.y0 + t.h)
            if lx < hx && ly < hy {
                for y in ly..<hy {
                    let er = (y - g.y0) * g.w - g.x0, tr = (y - t.y0) * t.w - t.x0
                    for x in lx..<hx { e[er + x] += Double(t.rate[tr + x]) * length }
                }
            }
            for k in gal.knots { addPoint(&e, g, k.x, k.y, k.flux * length) }
            if gal.kind != .elliptical { addPoint(&e, g, gal.x, gal.y, gal.flux * length * 0.002) }   // a faint nucleus
        }
    }

    /// A backlit mask of round dots on a square grid, centered on the sensor and turned by `gridAngle`,
    /// its edges blurred by the seeing and dimmed toward the corners.
    private func drawDotGrid(_ e: inout [Double], _ g: Region) {
        let p = Swift.max(scene.gridPitch, 4), rd = Swift.max(scene.gridDot, 1) / 2
        let sg = Swift.max(scene.seeing, 0.5) / 2.3548
        let ang = scene.gridAngle * .pi / 180, c = cos(ang), s = sin(ang)
        let cx0 = Double(properties.width) / 2, cy0 = Double(properties.height) / 2
        let n = Int(Double(Swift.max(properties.width, properties.height)) / p) + 2
        let rate = scene.gridRate * length
        for i in -n...n {
            for j in -n...n {
                let x = cx0 + Double(i) * p * c - Double(j) * p * s
                let y = cy0 + Double(i) * p * s + Double(j) * p * c
                guard x > -p, y > -p, x < Double(properties.width) + p, y < Double(properties.height) + p else { continue }
                let level = rate * vignette(x, y)
                addBox(&e, g, x, y, rd + 4 * sg) { dx, dy in
                    level * 0.5 * erfc(((dx * dx + dy * dy).squareRoot() - rd) / (1.41421356 * sg))
                }
            }
        }
    }

    /// The fraction of the central illumination reaching sensor position (x, y): a cos⁴-like falloff that is
    /// `vignetting` percent lower in the corners.
    private func vignette(_ x: Double, _ y: Double) -> Double {
        let hx = Double(properties.width) / 2, hy = Double(properties.height) / 2
        let r2 = ((x - hx) * (x - hx) + (y - hy) * (y - hy)) / (hx * hx + hy * hy)
        return 1 - scene.vignetting / 100 * r2 * (0.6 + 0.4 * r2)
    }

    private func drawFlat(_ e: inout [Double], _ g: Region) {
        let rate = scene.flatRate * length
        for y in 0..<g.h {
            for x in 0..<g.w {
                e[y * g.w + x] += rate * vignette(Double(x + g.x0) + 0.5, Double(y + g.y0) + 0.5)
            }
        }
        guard scene.dust else { return }
        // Dust on the window casts soft donut shadows a few percent deep.
        for d in dust {
            addBox(&e, g, d.x, d.y, d.r * 1.3) { dx, dy in
                let r = (dx * dx + dy * dy).squareRoot() / d.r
                let ring = exp(-pow((r - 0.8) / 0.18, 2)) + 0.6 * exp(-pow(r / 0.5, 2))
                return -rate * d.depth * ring
            }
        }
    }

    private func drawSatellite(_ e: inout [Double], _ g: Region) {
        let ang = rng.uniform() * .pi, c = cos(ang), s = sin(ang)
        let x0 = rng.uniform() * Double(properties.width), y0 = rng.uniform() * Double(properties.height)
        let sg = Swift.max(scene.seeing, 0.8) / 2.3548
        let peak = 4000 * Swift.min(length, 1) / (2.5066 * sg)          // the satellite crosses in under a second
        for y in 0..<g.h {
            for x in 0..<g.w {
                let d = (Double(x + g.x0) - x0) * s - (Double(y + g.y0) - y0) * c
                if abs(d) < 5 * sg { e[y * g.w + x] += peak * exp(-d * d / (2 * sg * sg)) }
            }
        }
    }

    public func finish() throws -> Frame {
        guard let began = started else { throw CameraError("no exposure to read") }
        if slowSeconds > 0, !canceled.sleep(slowSeconds) { started = nil; throw CameraError("canceled") }
        started = nil
        stepTemperature()
        let s = sub ?? Subframe(x: 0, y: 0, width: properties.width, height: properties.height)
        let g = Region(x0: s.x, y0: s.y, w: s.width, h: s.height)

        // The scene, in electrons per pixel of the readout region.
        var e = [Double](repeating: 0, count: g.w * g.h)
        // A dark or bias is taken with the lens capped, as the Dark scene shows.
        switch kind.closed ? SimSceneKind.dark : scene.kind {
        case .stars, .galaxies:
            // The sky brightens toward one corner, with a gentle curvature, as from moonlight or a nearby town.
            let sky = scene.sky * length, gr = scene.skyGradient / 100
            let W = Double(properties.width), H = Double(properties.height)
            e.withUnsafeMutableBufferPointer { eb in
                let ep = eb.baseAddress!
                DispatchQueue.concurrentPerform(iterations: g.h) { yy in
                    let v = (Double(g.y0 + yy) + 0.5) / H - 0.5
                    for xx in 0..<g.w {
                        let u = (Double(g.x0 + xx) + 0.5) / W - 0.5
                        let t = 0.7 * u + 0.5 * v + 0.35 * (u + v) * (u + v)
                        ep[yy * g.w + xx] = sky * (1 + gr * t)
                    }
                }
            }
            let jx = 0.5 * rng.gaussian(), jy = 0.5 * rng.gaussian()       // tracking jitter between frames
            if scene.kind == .galaxies { drawGalaxies(&e, g) }
            drawStars(&e, g, jx: jx, jy: jy)
            if scene.satellite { drawSatellite(&e, g) }
        case .dotGrid: drawDotGrid(&e, g)
        case .flat: drawFlat(&e, g)
        case .dark: break
        }

        // The detector. Gain follows the 0.1 dB steps of the IMX571: about 1.3 ADU per electron at gain 0, so a
        // full well fills most of the 16-bit range. Read noise drops when the high-conversion-gain mode starts.
        let active = gain.active
        let adu = 1.3 * pow(10, Double(active.gain) / 200)
        let bias = Double(active.offset) * 0.75
        let readE = (active.gain >= 100 ? 1.4 : 3.3) * (speed == .normal ? 1.1 : 1)
        let darkRate = 0.002 * pow(2, temp / 6)                          // e⁻/s at the sensor temperature
        let hotScale = pow(2, (temp - 20) / 6)
        var out = [UInt16](repeating: 0, count: g.w * g.h)
        // Rows run in parallel, each with its own random stream seeded from this frame's seed and the row.
        let seed = rng.next(), sensorWidth = properties.width, length = length, fullWell = fullWell
        e.withUnsafeBufferPointer { eb in
            out.withUnsafeMutableBufferPointer { ob in
                let ep = eb.baseAddress!, op = ob.baseAddress!
                DispatchQueue.concurrentPerform(iterations: g.h) { y in
                    var r = FastRandom(s: (seed ^ (UInt64(y + 1) &* 0x9E3779B97F4A7C15)) | 1)
                    _ = r.next(); _ = r.next()
                    let row = (y + g.y0) * sensorWidth
                    for x in 0..<g.w {
                        let i = y * g.w + x, id = row + x + g.x0
                        // Fixed pattern: 1% rms pixel-to-pixel gain variation, and one pixel in 5000 hot.
                        let prnu = 1 + 0.035 * (pixelHash(id, 1) - 0.5)
                        let hot = pixelHash(id, 2) < 0.0002 ? 2000 * pixelHash(id, 3) : 0
                        var electrons = Swift.max(0, ep[i]) * prnu + (darkRate + hot * hotScale) * length
                        electrons += electrons.squareRoot() * r.gaussian()
                        electrons = Swift.min(Swift.max(electrons, 0), fullWell)
                        let v = bias + (electrons + readE * r.gaussian()) * adu
                        op[i] = UInt16(Swift.max(0, Swift.min(65535, v.rounded())))
                    }
                }
            }
        }
        let k = Swift.min(Swift.max(bin, 1), Self.simMaxBin)
        let r = averageBin(out, width: g.w, height: g.h, k: k)
        let kb = r.width == g.w ? 1 : k
        var f = Frame(pixels: r.pixels, width: r.width, height: r.height, x: s.x, y: s.y, binX: kb, binY: kb)
        f.start = began
        f.exposure = length
        f.kind = kind
        f.camera = properties
        f.setpoint = target
        f.trigger = triggerText
        if simBits == 8 {
            var g = Frame(pixels: f.pixels.map { $0 >> 8 }, width: f.width, height: f.height, x: f.x, y: f.y, binX: f.binX, binY: f.binY)
            g.exposure = f.exposure; g.kind = f.kind; g.camera = f.camera; g.setpoint = f.setpoint; g.trigger = f.trigger
            g.bitDepth = 8; g.pixelFormat = "8-bit"
            f = g
        }
        armedAt = nil
        return f
    }
}
