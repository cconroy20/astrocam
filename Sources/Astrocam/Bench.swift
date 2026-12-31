import SwiftUI
import AppKit
import AstroCore

/// Debug: ASTRO_BENCH=N,mode,seconds (mode camera or all) opens N simulator tabs that loop at ASTRO_EXP seconds
/// (default 0.05), puts the camera tab or the All cameras tab in front, and after 3 s of warm-up counts the frames
/// taken and the time the main thread spends running (not waiting in its run loop) for `seconds`. Prints the frame
/// rate of each tab and the main-thread time per frame, then quits.
@MainActor func runMultiBench(_ sessions: Sessions, spec: String) {
    let env = ProcessInfo.processInfo.environment
    let p = spec.split(separator: ",").map(String.init)
    let n = Int(p.first ?? "") ?? 2, all = p.count > 1 && p[1] == "all", secs = p.count > 2 ? Double(p[2]) ?? 15 : 15
    let exposure = Double(env["ASTRO_EXP"] ?? "") ?? 0.05
    var models: [CameraModel] = []
    for i in 0..<n { models.append(sessions.openSimulator(scene: i % 2 == 0 ? .stars : .galaxies)) }
    sessions.activate(models[0])
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
        MainActor.assumeIsolated { for m in models { m.trigger = TriggerSetup(); m.exposure = exposure; m.expose(loop: true) } }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { MainActor.assumeIsolated { if all { sessions.showAllCameras() } } }
    // Main-thread busy time: from the run loop waking to its going back to sleep.
    var busy = 0.0, woke = 0.0, counting = false
    let obs = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue, true, 0) { _, a in
        let t = CACurrentMediaTime()
        if a == .afterWaiting { woke = t } else if counting, woke > 0 { busy += t - woke }
    }
    CFRunLoopAddObserver(CFRunLoopGetMain(), obs, .commonModes)
    var f0: [Int] = []
    DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
        MainActor.assumeIsolated { f0 = models.map(\.frameNumber); busy = 0; counting = true; TileLayerView.spent = 0; TileLayerView.shows = 0 }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 5 + secs) {
        MainActor.assumeIsolated {
            counting = false
            let frames = zip(models, f0).map { $0.frameNumber - $1 }
            let total = frames.reduce(0, +)
            let rates = frames.map { String(format: "%.1f", Double($0) / secs) }.joined(separator: " ")
            let line = String(format: "bench: %d tabs, %@ in front, %.0f s: tab frame rates %@ fps; main thread busy %.1f%%, %.2f ms per frame\n",
                              n, all ? "All cameras" : "camera tab", secs, rates, 100 * busy / secs, total > 0 ? 1000 * busy / Double(total) : 0)
            let tile = String(format: "bench: tile show() %d calls, %.1f ms total, image %d px wide\n", TileLayerView.shows, 1000 * TileLayerView.spent, TileLayerView.lastWidth)
            FileHandle.standardError.write(tile.data(using: .utf8)!)
            FileHandle.standardError.write(line.data(using: .utf8)!)
            exit(0)
        }
    }
}
