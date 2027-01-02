import SwiftUI
import AppKit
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
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("astrocam-checks-\(UUID().uuidString)")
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
        sessions.close(m)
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
        sessions.close(m)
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
        sessions.close(m)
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
        sessions.close(m)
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
