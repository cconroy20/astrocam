import Foundation

/// Runs the background estimate on every Nth frame of a run and reuses it in between. The estimate is the
/// expensive part (about 0.2 s at 61 MP, nearly all of it the source mask); the sky's shape changes slowly, and
/// subtracting a stored map takes a few tens of milliseconds. A new estimate is made when
///   - the settings change (model, box, filter), or the frame's size, origin, binning, exposure, gain or mirroring;
///   - `refreshEvery` frames have used the stored one;
///   - the sky level, sampled on a sparse grid, has moved from the stored map by more than half the sky noise
///     of a pixel, as in twilight or a passing cloud.
/// Subtracting a stored map from a frame whose sky level has shifted leaves the shift in the result, so a level
/// change that is smaller than that is shown as it is, not hidden.
public final class BackgroundTracker: @unchecked Sendable {
    /// Frames that reuse one estimate, after the one that made it.
    public var refreshEvery: Int
    /// Estimates made, and frames that reused one; for tests and the log.
    public private(set) var made = 0, reused = 0

    struct Key: Equatable {
        var model: BackgroundModel, box: Int, filter: Int
        var width: Int, height: Int, x: Int, y: Int, binX: Int, binY: Int
        var exposure: Double, gain: String, gainDB: Double?, mirrorX: Bool, mirrorY: Bool
    }
    private let lock = NSLock()
    private var key: Key?
    private var stored = BackgroundEstimate()
    private var age = 0
    private var referenceLevel = 0.0

    public init(refreshEvery: Int = 8) { self.refreshEvery = refreshEvery }

    /// Forgets the stored estimate, so the next frame gets a new one.
    public func reset() { lock.lock(); key = nil; lock.unlock() }

    /// The estimate for this frame: a stored one when it still applies, else a new one.
    public func estimate(_ f: Frame, model: BackgroundModel, box: Int = 256, filter: Int = 3) -> BackgroundEstimate {
        lock.lock(); defer { lock.unlock() }
        let k = Key(model: model, box: box, filter: filter, width: f.width, height: f.height, x: f.x, y: f.y,
                    binX: f.binX, binY: f.binY, exposure: f.exposure, gain: String(describing: f.gain), gainDB: f.gainDB, mirrorX: f.mirrorX, mirrorY: f.mirrorY)
        if key == k, age < refreshEvery, stored.map.count == f.pixels.count, model != .off {
            let drift = skyLevel(f, stored.map) - referenceLevel
            if abs(drift) <= 0.5 * Swift.max(stored.noise, 1) {
                age += 1; reused += 1
                return stored
            }
        }
        let e = Background.estimate(f, model: model, box: box, filter: filter)
        made += 1
        key = k; stored = e; age = 0
        referenceLevel = model == .off ? 0 : skyLevel(f, e.map)
        return e
    }

    /// The median of frame minus map over a sparse grid of about 4000 pixels: where the sky sits against the map.
    private func skyLevel(_ f: Frame, _ map: [Float]) -> Double {
        guard map.count == f.pixels.count, !map.isEmpty else { return 0 }
        let step = Swift.max(1, Int((Double(map.count) / 4000).squareRoot()))
        var d: [Float] = []
        var y = 0
        while y < f.height {
            var x = 0
            while x < f.width {
                let i = y * f.width + x
                let p = f.pixels[i]
                if p < 65535 { d.append(Float(p) - map[i]) }
                x += step + 1   // an odd stride in x, so that it does not lock to a pattern
            }
            y += step
        }
        guard !d.isEmpty else { return 0 }
        d.sort()
        return Double(d[d.count / 2])
    }
}
