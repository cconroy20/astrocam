import SwiftUI
import AppKit
import Combine
import AstroCore

/// Debug: ASTRO_TEST=checks runs the app's own logic on simulated cameras (reconnecting, saving, triggers, binned
/// measurements), prints PASS or FAIL for each check and quits with the number of failures. ASTRO_SIM_TRIGGER=2 and
/// ASTRO_SIM_SIZE=1200x900 suit it. Files go to a temporary folder and the settings it writes are removed at the end.
@MainActor func runChecks(_ sessions: Sessions) {
    Task { @MainActor in
        let c = Checks(sessions)
        await c.run()
    }
}

@MainActor private final class Checks {
    let sessions: Sessions
    var failures = 0, models = 0
    /// A new folder in the temporary folder, or in ASTRO_TEST_DIR, to try another volume.
    let dir = (ProcessInfo.processInfo.environment["ASTRO_TEST_DIR"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory)
        .appendingPathComponent("astrocam-checks-\(UUID().uuidString)")
    init(_ s: Sessions) { sessions = s }

    func check(_ ok: Bool, _ what: String) {
        if !ok { failures += 1 }
        print((ok ? "PASS  " : "FAIL  ") + what); fflush(stdout)
    }

    func wait(_ seconds: Double, until done: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if done() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return done()
    }
    func pause(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

    /// A connected simulator tab that saves into its own folder.
    func open() async -> CameraModel {
        models += 1
        let m = sessions.openSimulator(key: "checks\(models)")
        m.trigger = TriggerSetup(); m.exposure = 0.05; m.count = 1; m.bin = 1; m.nightFolders = false
        m.saveFolder = dir.appendingPathComponent("\(models)"); m.saveFormat = .fits; m.autosave = false
        _ = await wait(5) { m.connected }
        return m
    }

    func files(_ m: CameraModel) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: m.saveFolder.path)) ?? [])
            .filter { $0.hasSuffix(".fits") || $0.hasSuffix(".png") }.sorted()          // not a file half written
    }

    func run() async {
        await reconnect()
        await saving()
        await saveTrouble()
        await openedFile()
        await hostileFile()
        await subframeFields()
        await triggers()
        await binnedSource()
        await slowProcessing()
        await modalDialog()
        locks()
        await quitWhileSaving()
        for i in 1...models {
            for k in UserDefaults.standard.dictionaryRepresentation().keys where k.hasPrefix("cam.checks\(i).") { UserDefaults.standard.removeObject(forKey: k) }
        }
        try? FileManager.default.removeItem(at: dir)
        print("checks: \(failures) failed"); fflush(stdout)
        exit(Int32(min(failures, 100)))
    }

    func reconnect() async {
        let m = await open()
        check(m.connected, "the simulator connects")
        SimulatedCamera.refusals = 2
        m.markLost("Test: unplugged.")
        // The scan's part: it asks wantsReattach each time it sees the camera.
        let back = await wait(12) { if m.wantsReattach { m.connect() }; return m.connected }
        check(back && SimulatedCamera.refusals == 0 && !m.lost, "a camera that refuses twice after a replug is taken back")
        check(m.log.filter { $0.text.hasPrefix("Could not reconnect") }.count == 1, "only the first failed try is logged")
        sessions.close(m, ask: false)
    }

    func saving() async {
        let m = await open()
        m.saveFormat = .both; m.autosave = true; m.count = 2
        m.expose()
        check(m.running, "a run starts")
        _ = await wait(12) { !m.running }
        _ = await wait(5) { self.files(m).count == 4 }
        check(files(m).count == 4, "autosave writes a FITS and a PNG for each of 2 frames: \(files(m).count) files. \(m.saveProblem ?? "")")
        m.save(); m.save()
        await pause(1)
        check(files(m).count == 4, "saving the frame on screen again reuses its own files")
        sessions.close(m, ask: false)
    }

    func saveTrouble() async {
        let m = await open()
        m.saveFolder = URL(fileURLWithPath: "/dev/null/astrocam")
        m.autosave = true
        m.expose(loop: true)
        _ = await wait(8) { m.saveProblem != nil }
        check(m.saveProblem?.hasPrefix("Autosave stopped") == true && m.running && !m.autosave, "a failed autosave leaves a lasting warning while the loop goes on")
        await pause(7)
        check(m.saveProblem != nil && m.banner == nil, "the warning outlasts the banner")
        m.saveFolder = dir.appendingPathComponent("retry"); m.autosave = true
        check(m.saveProblem == nil, "turning autosave on again clears the warning")
        let saved = await wait(8) { !self.files(m).isEmpty }
        check(saved, "autosave works again after it is turned on")
        m.stop()
        sessions.close(m, ask: false)
    }

    func openedFile() async {
        let m = await open()
        m.expose()
        _ = await wait(8) { m.frameNumber == 1 && !m.running && m.frame != nil }
        m.save()
        _ = await wait(5) { self.files(m).count == 1 }
        guard let name = files(m).first else { check(false, "a frame is saved by hand"); return }
        let url = m.saveFolder.appendingPathComponent(name)
        // A mark in the header's padding shows whether the file is replaced.
        var d = (try? Data(contentsOf: url)) ?? Data()
        d.append(Data(count: 2880)); try? d.write(to: url)
        m.open(url)
        _ = await wait(5) { m.sourceName == name }
        m.save()
        _ = await wait(5) { self.files(m).count == 2 }
        check((try? Data(contentsOf: url)) == d && files(m).count == 2, "saving an opened file leaves the original alone: \(files(m))")
        sessions.close(m, ask: false)
    }

    /// External (ASTRO_SIM_TRIGGER seconds after arming) and button triggers: the start time, and the overdue clock.
    /// Headers with control characters and with numbers out of range.
    func hostileFile() async {
        let m = await open()
        m.saveFolder = dir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var meta = FrameMeta(); meta.object = "M\t51\n"
        let f = Frame(pixels: [UInt16](repeating: 100, count: 64 * 48), width: 64, height: 48)
        let good = FITS.data(f, meta: meta)
        check(good.prefix(2880).allSatisfy { $0 >= 32 && $0 < 127 }, "a tab and a line break in the object name leave a valid header")
        func patched(_ key: String, _ value: String) -> URL {
            var d = good
            // The card of this key, or else the blank card after END takes its place and END moves one down.
            func card(_ s: String) -> Data { Data(s.padding(toLength: 80, withPad: " ", startingAt: 0).utf8) }
            let text = card(key.padding(toLength: 8, withPad: " ", startingAt: 0) + "= " + value)
            let keys = (0..<(d.count / 80)).map { String(decoding: d[(80 * $0)..<(80 * $0 + 8)], as: UTF8.self).trimmingCharacters(in: .whitespaces) }
            if let i = keys.firstIndex(of: key) { d.replaceSubrange((80 * i)..<(80 * i + 80), with: text) }
            else if let i = keys.firstIndex(of: "END") { d.replaceSubrange((80 * i)..<(80 * i + 160), with: text + card("END")) }
            let url = dir.appendingPathComponent("hostile-\(key).fits")
            try? d.write(to: url)
            return url
        }
        let t0 = Date()
        check((try? FITS.read(patched("NAXIS", "9000000000000000000"))) == nil && Date().timeIntervalSince(t0) < 1, "a file with an impossible NAXIS is refused at once")
        for key in ["XBINNING", "XORGSUBF"] {
            let url = patched(key, "9000000000000000000")
            m.open(url)
            let shown = await wait(5) { m.sourceName == url.lastPathComponent && m.stats != nil }
            check(shown, "a file with an impossible \(key) opens: \(m.frame.map { "bin \($0.binX), origin \($0.x)" } ?? "no frame")")
        }
        // Each opened file gets its own sky map.
        m.bgModel = .mesh
        let url = dir.appendingPathComponent("plain.fits")
        try? good.write(to: url)
        m.open(url); _ = await wait(3) { m.bgTracker.made > 0 && m.sourceName == url.lastPathComponent }
        await pause(0.3)
        let made = m.bgTracker.made
        m.open(url)
        check(await wait(3) { m.bgTracker.made > made }, "an opened file does not reuse the sky map of the file before")
        sessions.close(m, ask: false)
    }

    func subframeFields() async {
        let m = await open()
        let w = m.props?.width ?? 0, h = m.props?.height ?? 0
        m.subframe = Subframe(x: 0, y: 0, width: w, height: h)
        m.setSubframe(.x, 400); m.setSubframe(.y, 100)
        check(m.subframe == Subframe(x: 400, y: 100, width: w - 400, height: h - 100), "a typed subframe position is kept and the size makes room")
        m.setSubframe(.width, 1_000_000); m.setSubframe(.height, -5)
        check(m.subframe == Subframe(x: 400, y: 100, width: w - 400, height: 16), "a typed subframe size stays on the sensor")
        m.setSubframe(.x, 1_000_000)
        check(m.subframe == m.clampedSubframe(), "the subframe fields show the region that is used: \(m.subframe)")
        sessions.close(m, ask: false)
    }

    func triggers() async {
        let keep = CameraModel.overdueAfter
        defer { CameraModel.overdueAfter = keep }
        let m = await open()
        if let delay = Double(ProcessInfo.processInfo.environment["ASTRO_SIM_TRIGGER"] ?? "") {
            m.trigger = TriggerSetup(source: .external)
            let t0 = Date()
            m.expose()
            _ = await wait(delay + 8) { m.frameNumber == 1 }
            let late = m.rawFrameStart.map { $0.timeIntervalSince(t0) } ?? -1
            check(abs(late - delay) < 0.5, String(format: "an externally triggered frame starts at the signal: %.2f s after arming, signal at %.2f s", late, delay))
        }
        // Overdue after 2 s in place of 60 s: the button is pressed 4 s after arming.
        CameraModel.overdueAfter = 2
        _ = await wait(3) { !m.running }
        let n = m.frameNumber
        m.trigger = TriggerSetup(source: .manual)
        m.expose()
        await pause(4)
        check(m.running && m.progress.awaitingTrigger, "an armed exposure waits past the overdue time")
        let pressed = Date()
        m.fireTrigger()
        _ = await wait(8) { m.frameNumber > n || !m.running }
        check(m.frameNumber == n + 1, "a button pressed late still gives its frame")
        check(abs((m.rawFrameStart ?? .distantPast).timeIntervalSince(pressed)) < 0.5, "its start time is the press")
        sessions.close(m, ask: false)
    }

    /// The same star at 1x and 2x binning: the FWHM in sensor pixels and the aperture should agree.
    func binnedSource() async {
        let m = await open()
        m.setAperture(12); m.setSkyInner(16); m.setSkyOuter(22)
        m.simScene.seeing = 6
        m.expose()
        _ = await wait(8) { m.frame != nil && !m.running }
        guard let f = m.frame else { check(false, "a frame for the binning check"); return }
        // The brightest unsaturated star away from the edges.
        var best = 0, at = CGPoint.zero
        for y in stride(from: 60, to: f.height - 60, by: 2) { for x in stride(from: 60, to: f.width - 60, by: 2) {
            let v = Int(f.pixels[y * f.width + x]); if v > best, v < 50000 { best = v; at = CGPoint(x: x, y: y) }
        } }
        m.measureStar(at: at)
        guard let one = m.star else { check(false, "a star to measure at 1x"); return }
        m.bin = 2
        m.expose()
        _ = await wait(8) { m.frame?.binX == 2 && !m.running }
        m.measureStar(at: CGPoint(x: (one.x + 0.5) / 2 - 0.5, y: (one.y + 0.5) / 2 - 0.5))
        guard let two = m.star else { check(false, "a star to measure at 2x"); return }
        check(abs(two.aperture * 2 - 12) < 0.01 && abs(one.aperture - 12) < 0.01, "the aperture covers 12 sensor pixels at 1x and 2x")
        check(abs(two.fwhm * 2 / one.fwhm - 1) < 0.2, String(format: "the FWHM agrees: %.2f sensor px at 1x, %.2f at 2x", one.fwhm, two.fwhm * 2))
        sessions.close(m, ask: false)
    }

    /// Frames that arrive faster than the background is removed must still reach the screen.
    func slowProcessing() async {
        let m = await open()
        m.expose()
        _ = await wait(8) { m.frame != nil && !m.running }
        guard let f = m.frame else { check(false, "a frame for the processing check"); return }
        m.bgModel = .mesh
        m.exposure = 60
        m.expose()
        var shown = 0
        let sub = m.$frame.dropFirst().sink { _ in shown += 1 }
        var fed = 0
        let end = Date().addingTimeInterval(15)
        while shown < 3, Date() < end {
            fed += 1
            var g = f; g.start = Date()                    // a new frame each time, every 10 ms
            g.exposure = 0.05 + Double(fed) * 1e-6
            m.show(g)
            await pause(0.01)
        }
        check(shown >= 3, "frames keep appearing when processing is slower than the camera: \(shown) shown, \(fed) sent")
        sub.cancel()
        m.bgModel = .off; m.exposure = 0.05
        m.stop()
        sessions.close(m, ask: false)
    }

    /// A sequence goes on while a dialog is open.
    func modalDialog() async {
        let m = await open()
        let window = NSPanel(contentRect: NSRect(x: 200, y: 200, width: 260, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Dialog test"
        var n = 0
        m.expose(loop: true)
        // The dialog opens from a timer, as from a click. Opened from this task it would hold the main queue itself.
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let end = Timer(timeInterval: 5, repeats: false) { _ in NSApp.stopModal() }
            RunLoop.main.add(end, forMode: .common)
            let begin = Timer(timeInterval: 0.1, repeats: false) { _ in
                MainActor.assumeIsolated {
                    n = m.frameNumber
                    NSApp.runModal(for: window)
                    window.orderOut(nil)
                    n = m.frameNumber - n
                    done.resume()
                }
            }
            RunLoop.main.add(begin, forMode: .common)
        }
        check(n >= 2, "a loop goes on while a dialog is open: \(n) frames in 5 s")
        m.stop()
        sessions.close(m, ask: false)
    }

    func locks() {
        let held = DispatchSemaphore(value: 0), free = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { DriverLock.withLock(.zwo) { held.signal(); free.wait() } }
        held.wait()
        let t0 = Date()
        let busy = DriverLock.tryLock(.zwo) { 1 } == nil
        free.signal()
        check(busy && Date().timeIntervalSince(t0) < 0.1, "a status reading does not wait for another camera's connection")
    }

    /// Quits right after a frame arrives, with both files still to write.
    func quitWhileSaving() async {
        let m = await open()
        m.saveFormat = .both; m.autosave = true
        m.expose()
        _ = await wait(10) { m.frameNumber == 1 }
        let early = files(m).count
        var done = false
        sessions.shutdownAll(warm: false) { done = true }
        _ = await wait(20) { done }
        let good = files(m).filter { f in
            let u = m.saveFolder.appendingPathComponent(f)
            return f.hasSuffix(".fits") ? (try? FITS.read(u)) != nil : NSImage(contentsOf: u)?.isValid == true
        }
        check(done && good.count == 2, "quitting waits for the last frame's files (\(early) on disk at quit, \(good.count) after)")
    }
}
