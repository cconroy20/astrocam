import SwiftUI
import Combine
import AppKit
import AstroCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let sessions = Sessions()
    /// The tab in front, which menu commands and the debug hooks act on.
    var model: CameraModel? { sessions.active }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// With a cooler on, asks whether to warm the sensors before quitting. A sudden stop from deep cooling
    /// is hard on the sensor, so warming is the default.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Closing runs off the main thread, so the app answers .terminateLater and replies when every camera is closed.
        func quit(warm: Bool) -> NSApplication.TerminateReply {
            sessions.shutdownAll(warm: warm) { NSApp.reply(toApplicationShouldTerminate: true) }
            return .terminateLater
        }
        return MainActor.assumeIsolated {
            let cooled = sessions.tabs.filter { $0.connected && $0.cooling?.on == true }
            guard !cooled.isEmpty, ProcessInfo.processInfo.environment["ASTRO_SNAPSHOT"] == nil else {
                return quit(warm: false)
            }
            let alert = NSAlert()
            alert.messageText = cooled.count == 1 ? "The cooler is on." : "\(cooled.count) coolers are on."
            alert.informativeText = "Warm Up and Quit tells an Atik camera to ramp the cooler down; it does this itself after the app quits, as long as it keeps its 12 V supply. A ZWO camera has no ramp that survives quitting, so its cooler is switched off at once. To ramp a ZWO down gently, cancel and use Warm Up on its tab first."
            alert.addButton(withTitle: "Warm Up and Quit")
            alert.addButton(withTitle: "Quit, Leave Cooler On")
            alert.addButton(withTitle: "Cancel")
            switch alert.runModal() {
            case .alertFirstButtonReturn: return quit(warm: true)
            case .alertSecondButtonReturn: return quit(warm: false)
            default: return .terminateCancel
            }
        }
    }

    /// ASTRO_TEST=closeconnect|closeexposure|quitloop (with ASTRO_SIM_OPEN or ASTRO_SIM_SLOW seconds): closes a tab
    /// while its simulator connects, closes one during a long exposure, or quits during a loop, and prints how long
    /// the main thread was held and how many simulated cameras stay open.
    private func runShutdownTest(_ what: String) {
        func after(_ s: Double, _ f: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + s) { MainActor.assumeIsolated { f() } }
        }
        func report(_ t0: Date, _ label: String) {
            print(String(format: "%@: main thread held %.3f s", label, Date().timeIntervalSince(t0)))
            fflush(stdout)
        }
        let m = sessions.openSimulator()
        switch what {
        case "closeconnect":
            after(0.5) {
                let t0 = Date(); self.sessions.close(m, ask: false); report(t0, "close during connect")
                after(1.0) { print("open simulated cameras after 1 s: \(SimulatedCamera.openCount), tabs \(self.sessions.tabs.count)"); fflush(stdout); exit(0) }
            }
        case "closeexposure":
            after(1.0) { m.exposure = 0.1; m.expose() }
            after(3.0) {
                let t0 = Date(); self.sessions.close(m, ask: false); report(t0, "close during exposure")
                after(1.0) { print("open simulated cameras after 1 s: \(SimulatedCamera.openCount)"); fflush(stdout); exit(0) }
            }
        case "stopdownload":
            // ASTRO_SIM_ABORT=1 makes the simulated abort wait out the download, as the Atik SDK does. Stops once the
            // download starts, then exposes again at once: prints how long Stop held main, whether the tab was idle
            // then, how long until the next frame, and how many frames arrived (the stopped one must not).
            // The simulator's saved trigger setting may be external; it is put back at the end.
            let savedTrigger = m.trigger
            after(1.0) { m.trigger = TriggerSetup(); m.exposure = 0.1; m.expose() }
            var stopped = false
            var t0 = Date(), n0 = 0, t1: Date?
            Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { _ in
                MainActor.assumeIsolated {
                    if !stopped, m.running, m.progress.phase == .downloading {
                        stopped = true
                        t0 = Date(); n0 = m.frameNumber
                        m.stop(); report(t0, "stop during download")
                        print("running after stop: \(m.running)"); fflush(stdout)
                        m.expose()
                    } else if stopped, t1 == nil, m.frameNumber > n0 { t1 = Date() }
                }
            }
            after(12.0) {
                m.trigger = savedTrigger
                print(String(format: "stopped: %@; next frame after %.2f s; frames since stop: %d", stopped ? "yes" : "no", t1?.timeIntervalSince(t0) ?? -1, m.frameNumber - n0)); fflush(stdout); exit(0)
            }
        default:
            after(1.0) { m.exposure = Double(ProcessInfo.processInfo.environment["ASTRO_TEST_EXP"] ?? "") ?? 0.1; m.expose(loop: true) }
            after(3.0) {
                let t0 = Date()
                self.sessions.shutdownAll(warm: false) {
                    print(String(format: "all cameras and libraries closed after %.3f s (off the main thread)", Date().timeIntervalSince(t0)))
                    print("open simulated cameras after quit: \(SimulatedCamera.openCount)"); fflush(stdout); exit(0)
                }
                report(t0, "quit during loop")
            }
        }
    }

    /// Debug hooks for checking the layout. ASTRO_SNAPSHOT=out.png draws the window into a PNG and quits.
    /// ASTRO_SIM=1 opens a simulator tab and takes one frame; ASTRO_SIM2=1 opens a second simulator tab with the
    /// scene in ASTRO_SCENE2 and takes a frame there too (of ASTRO_EXP2 seconds); ASTRO_WITH_CAMERAS=1 also scans for
    /// cameras; ASTRO_EXPAND=1 draws all sections open and ASTRO_LOWER=1 leaves out the panels above the options; ASTRO_OPEN=file.fits opens a file;
    /// ASTRO_STAR=x,y measures a star; ASTRO_BOX=x,y,w,h draws a box; ASTRO_SUBFRAME=1 makes the box the readout
    /// region; ASTRO_LOOP=1 starts a loop in each tab that has a camera. The measurement hooks act on the tab
    /// in front. ASTRO_TAB=N brings tab N (from 0) to the front before the snapshot. ASTRO_ERROR=text shows a test error.
    func applicationDidFinishLaunching(_ notification: Notification) {
        let env = ProcessInfo.processInfo.environment
        if env["ASTRO_TEST"] == "checks" { MainActor.assumeIsolated { runChecks(sessions) }; return }
        if let t = env["ASTRO_TEST"] { MainActor.assumeIsolated { runShutdownTest(t) }; return }
        if let b = env["ASTRO_BENCH"] { MainActor.assumeIsolated { runMultiBench(sessions, spec: b) }; return }
        MainActor.assumeIsolated {
            let looping = env["ASTRO_LOOP"] != nil
            func startFrames(_ m: CameraModel, _ exposure: Double?) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    MainActor.assumeIsolated {
                        if let e = exposure { m.exposure = e }
                        if env["ASTRO_TRIGGER"] == nil { m.trigger = TriggerSetup() }     // not a trigger left saved by an earlier test
                        m.expose(loop: looping)
                    }
                }
            }
            if env["ASTRO_SIM"] != nil || env["ASTRO_SIM2"] != nil || env["ASTRO_SIMS"] != nil {
                let scene = env["ASTRO_SCENE"].flatMap { SimSceneKind(rawValue: $0) }
                let m = sessions.openSimulator(scene: scene)
                if env["ASTRO_BGMODEL"] != nil { m.bgShowModel = true }
                startFrames(m, env["ASTRO_EXP"].flatMap(Double.init))
                if env["ASTRO_SIM2"] != nil {
                    let m2 = sessions.openSimulator(scene: env["ASTRO_SCENE2"].flatMap { SimSceneKind(rawValue: $0) })
                    startFrames(m2, env["ASTRO_EXP2"].flatMap(Double.init))
                }
                // ASTRO_SIMS=N opens N simulator tabs in all.
                for i in 1..<max(1, Int(env["ASTRO_SIMS"] ?? "") ?? 0) {
                    startFrames(sessions.openSimulator(scene: i % 2 == 1 ? .galaxies : .stars), nil)
                }
                if env["ASTRO_WITH_CAMERAS"] != nil {
                    sessions.start()
                    if looping {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                            MainActor.assumeIsolated { for m in self.sessions.tabs where m.connected && !m.isSimulated { m.expose(loop: true) } }
                        }
                    }
                }
            } else if let f = env["ASTRO_OPEN"] {
                let m = sessions.openSimulator()
                m.open(URL(fileURLWithPath: f))
            } else if env["ASTRO_NO_SCAN"] == nil {         // ASTRO_NO_SCAN=1 shows the empty window and touches no camera
                sessions.start()
                if looping {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                        MainActor.assumeIsolated { for m in self.sessions.tabs where m.connected { m.expose(loop: true) } }
                    }
                }
            }
        }
        if env["ASTRO_SWEEP"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { MainActor.assumeIsolated { if let m = self.model { self.sweep(m) } } }
        }
        guard let out = env["ASTRO_SNAPSHOT"] else { return }
        let wait = Double(env["ASTRO_WAIT"] ?? "") ?? 6
        DispatchQueue.main.asyncAfter(deadline: .now() + wait - 1.5) {
            MainActor.assumeIsolated {
                if let n = env["ASTRO_TAB"].flatMap(Int.init), self.sessions.tabs.indices.contains(n) { self.sessions.activate(self.sessions.tabs[n]) }
                // ASTRO_MULTI=grid shows the All cameras tab; ASTRO_MULTI=N shows camera N (from 0) alone in it.
                if let mm = env["ASTRO_MULTI"] {
                    self.sessions.showAllCameras()
                    if let n = Int(mm), self.sessions.tabs.indices.contains(n) { self.sessions.multiState.solo = self.sessions.tabs[n].id }
                }
                guard let m = self.model else { return }
                if let s = env["ASTRO_STAR"]?.split(separator: ",").compactMap({ Double($0) }), s.count == 2 {
                    m.measureStar(at: CGPoint(x: s[0], y: s[1]))
                    if env["ASTRO_ANNULUS"] != nil { m.showAnnulus = true }
                    // ASTRO_PROFILE=out.png draws the profile window's content into a PNG as well.
                    if let pp = env["ASTRO_PROFILE"] {
                        let r = ImageRenderer(content: ProfileView(model: m, logScale: env["ASTRO_PROFILE_LOG"] != nil, binned: env["ASTRO_PROFILE_BIN"] != nil).frame(width: 680, height: 500))
                        r.scale = 2
                        if let cg = r.cgImage {
                            let rep = NSBitmapImageRep(cgImage: cg)
                            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: pp))
                        }
                    }
                }
                if let b = env["ASTRO_BOX"]?.split(separator: ",").compactMap({ Int($0) }), b.count == 4 {
                    m.box = PixelRect(x: b[0], y: b[1], width: b[2], height: b[3])
                    // ASTRO_BOXSTATS=out.png draws the box's Stats popover into a PNG as well.
                    if let bp = env["ASTRO_BOXSTATS"] {
                        let r = ImageRenderer(content: BoxStatsPopover(model: m).environment(\.colorScheme, .dark))
                        r.scale = 2
                        if let cg = r.cgImage {
                            try? NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: bp))
                        }
                    }
                }
                if env["ASTRO_SUBFRAME"] != nil { m.useBoxAsSubframe() }
                if env["ASTRO_SUBFRAME"] == "2" { m.expose() }
                if let e = env["ASTRO_ERROR"] { m.injectError(e) }
                // ASTRO_TRIGGER=manual|external[,level[,low]] sets the trigger and starts an exposure that waits for it.
                if let t = env["ASTRO_TRIGGER"]?.split(separator: ",").map(String.init), let src = t.first.flatMap(TriggerSource.init) {
                    m.trigger = TriggerSetup(source: src, type: t.contains("level") ? .level : .edge, polarity: t.contains("low") ? .low : .high)
                    m.expose()
                }
                if let st = env["ASTRO_STRETCH"], let s = Stretch(rawValue: st) { m.stretch = s }
            }
        }
        // ASTRO_WINDOW=WxH makes the window that tall and wide, so a snapshot shows the whole control column.
        if let wh = env["ASTRO_WINDOW"]?.split(separator: "x").compactMap({ Double($0) }), wh.count == 2 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                MainActor.assumeIsolated {
                    guard let w = NSApp.windows.first(where: { $0.isVisible }) else { return }
                    w.setFrame(NSRect(x: w.frame.minX, y: w.frame.maxY - wh[1], width: wh[0], height: wh[1]), display: true)
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
            guard let window = NSApp.windows.first(where: { $0.isVisible }), let view = window.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(2) }
            view.cacheDisplay(in: view.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
            exit(0)
        }
    }
}

extension AppDelegate {
    /// Debug: changes the black level 60 times in one second, as a fast drag would, and prints how far the
    /// display falls behind and the longest stall of the main thread.
    @MainActor func sweep(_ m: CameraModel) {
        var sub: AnyCancellable?
        var publishes: [Date] = []
        sub = m.$display.dropFirst().sink { _ in publishes.append(Date()) }
        let b0 = m.black, w0 = m.white
        var i = 0, last = Date(), worst = 0.0
        Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { t in
            MainActor.assumeIsolated {
                let now = Date(); worst = max(worst, now.timeIntervalSince(last)); last = now
                i += 1
                m.setLevels(black: b0 + Double(i % 20), white: w0)
                if i == 60 {
                    t.invalidate()
                    let end = Date()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        let lag = (publishes.last ?? end).timeIntervalSince(end)
                        FileHandle.standardError.write(String(format: "sweep: %d redraws shown for 60 changes; last shown %.0f ms after the last change; longest main-thread gap %.0f ms",
                                     publishes.count, 1000 * lag, 1000 * worst).data(using: .utf8)!)
                        fflush(stdout)
                        _ = sub
                    }
                }
            }
        }
    }
}

/// The window: a strip of tabs, one per camera, over the active camera's view. Every tab's view stays alive,
/// so each keeps its own zoom and position; the others are hidden.
struct RootView: View {
    @ObservedObject var sessions: Sessions
    var body: some View {
        VStack(spacing: 0) {
            TabBar(sessions: sessions)
            ZStack {
                if sessions.tabs.isEmpty { EmptyTabs(sessions: sessions) }
                ForEach(sessions.tabs, id: \.id) { m in
                    let on = m.id == sessions.active?.id && !sessions.multiFront
                    ContentView(model: m)
                        .opacity(on ? 1 : 0)
                        .allowsHitTesting(on)
                        .zIndex(on ? 1 : 0)
                }
                if sessions.multiOpen && sessions.multiFront { MultiView(sessions: sessions, state: sessions.multiState).zIndex(2) }
            }
        }
        .background(Theme.panel)
        .preferredColorScheme(.dark)
        .tint(Theme.accent)
    }
}

/// What the window shows with no tab open.
struct EmptyTabs: View {
    @ObservedObject var sessions: Sessions
    var body: some View {
        VStack(spacing: 10) {
            Text(sessions.available.isEmpty ? "No camera found" : "No camera open").font(.system(size: 16.5, weight: .semibold)).foregroundStyle(Theme.text)
            Text("Plug in an Atik, ZWO, Moravian or Chameleon camera and a tab opens. The simulator needs no camera.")
                .font(.system(size: 13.5)).foregroundStyle(.secondary)
            // A camera whose tab was closed is still plugged in.
            ForEach(sessions.available) { d in
                Button("Open \(d.name)  \(d.serial)") { sessions.activate(sessions.openTab(d)) }.buttonStyle(ChipStyle(active: true))
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("If the camera does not appear:").foregroundStyle(Theme.text)
                Text("· Quit SpinView, ASIStudio and other camera programs. Only one program can hold a camera.")
                Text("· Check the cable and the port. The Chameleon needs a USB 3 port.")
                Text("· A cooled camera needs its 12 V supply for cooling.")
            }
            .font(.system(size: 12.5)).foregroundStyle(.secondary).padding(.vertical, 6)
            if let note = ZWOSDK.unavailableNote {
                Text(note).font(.system(size: 12.5)).foregroundStyle(.secondary)
            }
            HStack {
                Button("Open Simulator") { sessions.openSimulator() }.buttonStyle(ChipStyle(active: true))
                Button("Scan Again") { sessions.rescanNow() }.buttonStyle(ChipStyle())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .frame(minWidth: 1220, minHeight: 760)
    }
}

struct TabBar: View {
    @ObservedObject var sessions: Sessions
    var body: some View {
        HStack(spacing: 0) {
            ForEach(sessions.tabs, id: \.id) { m in TabChip(model: m, sessions: sessions) }
            if sessions.multiOpen { MultiChip(sessions: sessions) }
            Menu {
                ForEach(sessions.available) { d in
                    Button("\(d.name)  \(d.serial)  (\(d.driver.label))") { sessions.activate(sessions.openTab(d)) }
                }
                if !sessions.available.isEmpty { Divider() }
                if let note = ZWOSDK.unavailableNote { Text(note); Divider() }
                Button("Simulator") { sessions.openSimulator() }
                Button("Connect by IP Address…") { sessions.promptForAddress() }
                Button("Scan Again") { sessions.rescanNow() }
            } label: {
                Image(systemName: "plus").font(.system(size: 12, weight: .semibold)).frame(width: 30, height: 28)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("Open another camera, or the simulator").accessibilityLabel("Open another camera")
            Spacer(minLength: 0)
        }
        .frame(height: 30)
        .background(Theme.paper)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.rule).frame(height: 1) }
    }
}

struct TabChip: View {
    @ObservedObject var model: CameraModel
    @ObservedObject var sessions: Sessions
    var body: some View {
        let on = model.id == sessions.active?.id && !sessions.multiFront
        HStack(spacing: 7) {
            Button { sessions.activate(model) } label: {
                HStack(spacing: 7) {
                    StatusDot(status: model.status)
                    Text(model.title).font(.system(size: 13, weight: on ? .semibold : .regular)).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(on ? Theme.text : Color.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(BareStyle()).accessibilityAddTraits(on ? .isSelected : [])
            if let p = model.saveProblem { SaveWarning().help(p) }
            Button { sessions.close(model) } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)) }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("Close this tab and release its camera")
                .accessibilityLabel("Close \(model.title)")
        }
        .padding(.horizontal, 12).frame(height: 30)
        .frame(maxWidth: 260)
        .background(on ? Theme.panel : Color.clear)
        .overlay(alignment: .top) { Rectangle().fill(on ? Theme.accent : Color.clear).frame(height: 2) }
        .overlay(alignment: .trailing) { Rectangle().fill(Theme.rule).frame(width: 1) }
        .contentShape(Rectangle())
        .onTapGesture { sessions.activate(model) }
        .help(model.props.map { "\($0.manufacturer) \($0.model), serial \($0.serial), \($0.driver.label)" }
              ?? model.device.map { "\($0.name), serial \($0.serial.isEmpty ? "unknown" : $0.serial), \($0.driver.label)" } ?? model.title)
    }
}

/// Frames are not reaching the disk: a triangle, so the sign does not rest on color.
struct SaveWarning: View {
    var body: some View {
        Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(Theme.warn)
            .accessibilityLabel("Frames not saved")
    }
}

/// A tab's status: a dot when idle, a play sign when exposing or streaming, an exclamation mark after an error, and a
/// hollow dot when disconnected.
struct StatusDot: View {
    let status: TabStatus
    private var helpText: String {
        switch status {
        case .idle: "Idle"
        case .running: "Exposing or streaming"
        case .error: "Error: see the log"
        case .disconnected: "Not connected"
        }
    }
    var body: some View {
        Group {
            switch status {
            // Each state has its own shape as well as its color.
            case .idle: Circle().fill(Theme.heading).frame(width: 8, height: 8)
            case .running: Image(systemName: "play.fill").resizable().foregroundStyle(Theme.accent).frame(width: 9, height: 10)
            case .error: Image(systemName: "exclamationmark.circle.fill").resizable().foregroundStyle(Theme.warn)
            case .disconnected: Circle().stroke(Theme.heading, lineWidth: 1.2).frame(width: 8, height: 8)
            }
        }
        .frame(width: 11, height: 11)
        .help(helpText)
        .accessibilityElement(children: .ignore).accessibilityLabel(helpText)
    }
}

/// A short, non-modal error over the top of the image. It goes after a few seconds, or at the x. The log keeps the message.
struct ErrorBanner: View {
    @ObservedObject var model: CameraModel
    var body: some View {
        if let text = model.banner {
            HStack(alignment: .top, spacing: 10) {
                Rectangle().fill(Theme.warn).frame(width: 3)
                Text(text).font(.system(size: 13)).foregroundStyle(Theme.text)
                    .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("see log").font(.system(size: 12.5)).foregroundStyle(Theme.accent)
                Button { model.dismissBanner() } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Dismiss")
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.trailing, 10).padding(.vertical, 8)
            .background(Theme.paper.opacity(0.96))
            .overlay(Rectangle().strokeBorder(Theme.warn.opacity(0.6), lineWidth: 1))
            .padding(10)
            .transition(.opacity)
        }
    }
}

struct ContentView: View {
    @ObservedObject var model: CameraModel
    var body: some View {
        HStack(spacing: 0) {
            ControlColumn(model: model).frame(width: 320)
            Rectangle().fill(Theme.rule).frame(width: 1)
            VStack(spacing: 0) {
                ImageToolbar(model: model)
                ImageCanvas(model: model).clipped()
                    .overlay(alignment: .top) { ErrorBanner(model: model) }
                StatusBar(model: model, pointer: model.pointer)
            }
            Rectangle().fill(Theme.rule).frame(width: 1)
            InspectorColumn(model: model).frame(width: 320)
        }
        .frame(minWidth: 1220, minHeight: 760)
        .preferredColorScheme(.dark)
        .tint(Theme.accent)
    }
}

/// Display settings over the image, one labeled row each: the stretch (the shape of the curve from black
/// to white), the range (how the black and white levels are chosen), and the colors.
struct ImageToolbar: View {
    @ObservedObject var model: CameraModel
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                RowLabel("Stretch")
                Segmented(selection: $model.stretch, options: Stretch.allCases.map { ($0, $0.label) })
                    .help("The curve from the black level to the white level. Linear, Sqrt, Squared, Asinh and Log are fixed curves; Hist eq follows the frame's histogram, so each shade covers approximately the same number of pixels.")
                Spacer(minLength: 8)
                smooth
                grid
                Button("Fit") { model.fitRequest += 1 }.buttonStyle(ChipStyle())
                    .help("Fit the frame to the window (⌘0, or double-click the image). Scroll to zoom, drag to move, click a source to measure it.")
            }
            HStack(spacing: 6) {
                RowLabel("Range")
                Segmented(selection: $model.autoLevels, options: AutoLevels.allCases.map { ($0, $0.short) })
                    .help("How the black and white levels are set: percentiles of the frame, a range set by the background noise (Astro), min to max, or manual levels")
                Segmented(selection: $model.holdLevels, options: [(false, "Adapt"), (true, "Fixed")])
                    .disabled(model.autoLevels == .manual)
                    .padding(.leading, 8)
                    .help(model.autoLevels == .manual ? "Manual levels stay as set. Choose another range to let new frames set their own." : "Adapt: each new frame sets its own black and white levels with the chosen range. Fixed: new frames keep the current levels, so frames can be compared as exposures change.")
                Spacer(minLength: 0)
            }
            ScaleBar(model: model)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Theme.paper)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.rule).frame(height: 1) }
    }

    /// Display smoothing: a menu of filters, and the filter's size once one is on.
    @ViewBuilder private var smooth: some View {
        let on = model.smoothFilter != .off
        Menu {
            ForEach(SmoothFilter.allCases) { f in
                Button { model.smoothFilter = f } label: {
                    if f == model.smoothFilter { Label(f.label, systemImage: "checkmark") } else { Text(f.label) }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(on ? model.smoothFilter.label : "Smooth")
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
        }
        .menuStyle(.button)
        .buttonStyle(ChipStyle(selected: on))
        .fixedSize()
        .help("Smooth the displayed image (and PNG files) with a box, Gaussian or median filter. The data, statistics and FITS files are not smoothed.")
        if on {
            NumberField(title: "size", value: $model.smoothSize, width: 44,
                        format: .number.precision(.fractionLength(0...1)).grouping(.never))
                .help(model.smoothFilter.sizeHelp)
            Text("px").font(.system(size: 12.5)).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var grid: some View {
        Button { model.showGrid.toggle() } label: { Label("Grid", systemImage: "grid") }.buttonStyle(ChipStyle(selected: model.showGrid))
            .help("Grid lines on the image, every set number of sensor pixels from the sensor's corner")
        if model.showGrid {
            let u = model.unitPerPixel ?? 1
            NumberField(title: "spacing", value: Binding(get: { (model.gridSize * u * 100).rounded() / 100 },
                                                         set: { model.gridSize = max($0 / u, 1) }), width: 60,
                        format: .number.precision(.fractionLength(0...2)).grouping(.never))
                .help("Grid spacing, in the units chosen at the bottom right")
            Text((model.unitPerPixel == nil ? LengthUnit.px : model.units).suffix.trimmingCharacters(in: .whitespaces))
                .font(.system(size: 12.5)).foregroundStyle(.secondary)
        }
    }
}

/// The name at the start of a toolbar row.
struct RowLabel: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text.uppercased())
            .font(.system(size: 11, weight: .semibold)).tracking(0.8)
            .foregroundStyle(Theme.heading)
            .frame(width: 64, alignment: .leading)
    }
}

/// The third toolbar row: the color map, a color bar from the black level to the white level, and Invert.
struct ScaleBar: View {
    @ObservedObject var model: CameraModel
    var body: some View {
        HStack(spacing: 8) {
            RowLabel("Color").padding(.trailing, -2)
            Segmented(selection: $model.colorMap, options: ColorMap.front.map { ($0, $0.label) })
                .help("Color map")
            otherMaps
            Text(level(model.black)).font(.system(size: 12).monospacedDigit()).foregroundStyle(Theme.heading)
                .help("Black level")
            colorBar
            Text(level(model.white)).font(.system(size: 12).monospacedDigit()).foregroundStyle(Theme.heading)
                .help("White level")
            Button("Invert") { model.invert.toggle() }.buttonStyle(ChipStyle(selected: model.invert)).help("Reverse the color bar")
        }
    }

    private func level(_ v: Double) -> String { String(format: "%.0f", v) }

    /// The Other menu: the remaining color maps, each with a swatch. It shows the chosen map's name, highlighted,
    /// when that map is one of these.
    private var otherMaps: some View {
        let chosen = ColorMap.others.contains(model.colorMap)
        return Menu {
            ForEach(ColorMap.others) { m in
                Button { model.colorMap = m } label: {
                    Label { Text(m.label) }
                          icon: { Image(nsImage: Self.swatch(m)) }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(chosen ? model.colorMap.label : "Other")
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
        }
        .menuStyle(.button)
        .buttonStyle(ChipStyle(selected: chosen))
        .fixedSize()
        .help("More color maps")
    }

    /// A small strip of the map, for the menu.
    private static func swatch(_ m: ColorMap) -> NSImage {
        let w = 48, h = 12
        let img = NSImage(size: NSSize(width: w, height: h))
        img.lockFocus()
        let pal = m.palette
        for i in 0..<w {
            let c = pal[i * 255 / (w - 1)]
            NSColor(red: CGFloat(c.0) / 255, green: CGFloat(c.1) / 255, blue: CGFloat(c.2) / 255, alpha: 1).setFill()
            NSRect(x: i, y: 0, width: 1, height: h).fill()
        }
        img.unlockFocus()
        return img
    }

    @State private var dragStart: (black: Double, white: Double)?
    private var manual: Bool { model.autoLevels == .manual }

    /// In manual levels the bar can be dragged: sideways moves both levels together (brightness), up narrows
    /// the range and down widens it (contrast), about the middle of the range.
    private var colorBar: some View {
        GeometryReader { g in
            LinearGradient(stops: stops, startPoint: .leading, endPoint: .trailing)
                .overlay(Rectangle().stroke(manual ? Theme.accent.opacity(0.7) : Theme.rule, lineWidth: 1))
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 1)
                    .onChanged { v in
                        guard manual else { return }
                        let start = dragStart ?? (model.black, model.white)
                        dragStart = start
                        let span0 = max(start.white - start.black, 1)
                        let center = (start.black + start.white) / 2 - v.translation.width / max(g.size.width, 1) * span0
                        let span = max(span0 * exp(v.translation.height / 80), 2)
                        model.setLevels(black: (center - span / 2).rounded(), white: (center + span / 2).rounded())
                    }
                    .onEnded { _ in dragStart = nil })
                .onHover { inside in
                    if inside && manual { NSCursor.openHand.set() } else { NSCursor.arrow.set() }
                }
        }
        .frame(height: 12)
        .help(manual ? "Drag sideways to move the levels, up for more contrast, down for less"
                     : "Color bar from the black level to the white level, with the stretch applied. Choose Manual to drag it.")
    }

    /// The bar samples the stretch and the color map at 64 points, as the image does.
    private var stops: [Gradient.Stop] {
        let pal = model.colorMap.palette
        return (0..<64).map { i in
            let x = Double(i) / 63
            let y = model.displayValue(x)
            let c = pal[Int((y * 255).rounded())]
            return .init(color: Color(red: Double(c.0) / 255, green: Double(c.1) / 255, blue: Double(c.2) / 255), location: x)
        }
    }
}

struct StatusBar: View {
    @ObservedObject var model: CameraModel
    @ObservedObject var pointer: Pointer
    var body: some View {
        HStack(spacing: 14) {
            if let p = pointer.at {
                if model.units == .px || model.unitPerPixel == nil {
                    Text("x \(p.x)   y \(p.y)   value \(p.value)").font(.system(size: 13, design: .monospaced))
                    if let f = model.frame, f.binX > 1 || f.x != 0 || f.y != 0 {
                        Text("sensor \(f.x + p.x * f.binX), \(f.y + p.y * f.binY)").monospacedDigit().foregroundStyle(.secondary)
                    }
                } else if let f = model.frame {
                    // Positions from the sensor's corner, at the pixel center.
                    let sx = Double(f.x) + (Double(p.x) + 0.5) * Double(f.binX), sy = Double(f.y) + (Double(p.y) + 0.5) * Double(f.binY)
                    Text("x \(model.length(sx))   y \(model.length(sy))   value \(p.value)").font(.system(size: 13, design: .monospaced))
                }
            }
            if !model.hintSeen && model.star == nil && model.box == nil && model.frame != nil {
                Text("Click a star to measure FWHM · Shift-drag for a box · double-click to fit")
                    .foregroundStyle(Theme.heading).lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 0)
            if let m = model.star {
                // The number to watch while focusing.
                Text("FWHM \(model.length(m.fwhm * Double(model.frame?.binX ?? 1), decimals: 2))\(m.saturated ? " (saturated)" : "")")
                    .monospacedDigit().foregroundStyle(m.saturated ? Theme.warn : Theme.text)
                    .help(m.saturated ? "FWHM of the source, which is saturated: an underestimate" : "FWHM of the source being followed")
            }
            if let p = model.saveProblem {
                Button { model.dismissSaveProblem() } label: {
                    HStack(spacing: 5) { SaveWarning(); Text(model.autosave ? "Frames skipped" : "Autosave stopped").foregroundStyle(Theme.warn) }
                }
                .buttonStyle(.plain).fixedSize().help(p + " Click to dismiss.")
            }
            if model.processingBackground {
                ProgressView().controlSize(.small).help("Removing the background")
            }
            if model.running {
                Text((model.looping ? "looping" : "exposing") + (model.autosave ? ", autosaving" : ", not saving"))
                    .font(.system(size: 13, weight: .regular)).foregroundStyle(Theme.accent).fixedSize()
                    .help(model.autosave ? "Each frame is written to \(model.saveFolder.path)" : "Frames are shown only. Turn on Autosave each frame, in Save file, to write them.")
            }
            if model.units == .um && model.pixelMicrons == nil {
                Text("no pixel size").foregroundStyle(Theme.warn).help("Neither the camera nor the file gives a pixel size, so lengths stay in pixels")
            }
            NumberField(title: "″/px", value: $model.plateScale, width: 64,
                        format: .number.precision(.fractionLength(0...4)).grouping(.never), live: false)
                .help("Plate scale: arcseconds per sensor pixel, for this camera and lens. Enter it to use arcseconds.")
            Text("″/px").foregroundStyle(model.plateScale > 0 ? Color.secondary : Theme.heading)
            Segmented(selection: $model.units, options: LengthUnit.allCases.map { ($0, $0.label) },
                      unavailable: model.plateScale > 0 ? [:] : [.arcsec: "Enter a plate scale first"])
                .help("Units for positions and sizes on the image: sensor pixels, microns on the sensor, or arcseconds on the sky")
        }
        .font(.system(size: 13))
        .padding(.horizontal, 10)
        .frame(height: 32)                         // fixed, so the bar stays put when the pointer leaves the image
        .background(Theme.paper)
        .overlay(alignment: .top) { Rectangle().fill(Theme.rule).frame(height: 1) }
    }
}

/// The Image menu, acting on the tab in front. A struct of its own, so the Annulus check mark follows the model.
struct ImageCommands: Commands {
    @ObservedObject var sessions: Sessions
    var body: some Commands {
        CommandMenu("Image") {
            let model = sessions.active
            Button("Fit to Window") { model?.fitRequest += 1 }.keyboardShortcut("0").disabled(model == nil)
            Button("Reset Display") { model?.resetDisplay() }.keyboardShortcut("r", modifiers: [.command, .shift]).disabled(model == nil)
            Divider()
            Toggle("Show Annulus", isOn: Binding(get: { model?.showAnnulus ?? false }, set: { model?.showAnnulus = $0 }))
                .keyboardShortcut("a", modifiers: [.command, .shift]).disabled(model == nil)
            Button("Clear Source") { model?.measureStar(at: nil) }.keyboardShortcut("k").disabled(model?.star == nil)
            Button("Clear Box") { model?.box = nil }.keyboardShortcut("k", modifiers: [.command, .shift]).disabled(model?.box == nil)
        }
    }
}

@main
struct AstrocamApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    private var sessions: Sessions { delegate.sessions }

    var body: some Scene {
        Window("Astrocam", id: "main") {
            RootView(sessions: sessions)
        }
        .defaultSize(width: 1440, height: 930)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open FITS…") { sessions.active?.openFile() }.keyboardShortcut("o")
                Button("New Simulator Tab") { sessions.openSimulator() }.keyboardShortcut("t")
                Button("Close Tab") { sessions.closeFront() }.keyboardShortcut("w").disabled(sessions.active == nil && !sessions.multiOpen)
            }
            CommandGroup(after: .toolbar) {
                Button("Show All Cameras") { sessions.showAllCameras() }.keyboardShortcut("m", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .saveItem) {
                Button("Save Frame") { sessions.active?.save() }.keyboardShortcut("s")
                Button("Save Frame As…") { sessions.active?.saveAs() }.keyboardShortcut("s", modifiers: [.command, .shift])
            }
            CommandMenu("Camera") {
                Button("Expose") { sessions.active?.expose() }.keyboardShortcut(.return, modifiers: .command)
                Button("Loop") { sessions.active?.expose(loop: true) }.keyboardShortcut("l")
                Button("Stop") { sessions.active?.stop() }.keyboardShortcut(".")
                Divider()
                Button("Next Tab") { sessions.activateNext(1) }.keyboardShortcut("]", modifiers: [.command, .shift])
                Button("Previous Tab") { sessions.activateNext(-1) }.keyboardShortcut("[", modifiers: [.command, .shift])
                Divider()
                Button("Scan for Cameras") { sessions.rescanNow() }
                Toggle("Look for Network (GigE) Cameras", isOn: Binding(get: { sessions.networkEnabled }, set: { sessions.setNetwork($0) }))
                Button("Connect by IP Address…") { sessions.promptForAddress() }
                Button("Disconnect…") { if let m = sessions.active { sessions.disconnect(m) } }
            }
            ImageCommands(sessions: sessions)
        }
        Window("Source Profile", id: "profile") {
            ActiveProfile(sessions: sessions)
        }
        .defaultSize(width: 680, height: 500)
        .windowResizability(.contentMinSize)
    }
}

/// The profile window follows the tab in front.
struct ActiveProfile: View {
    @ObservedObject var sessions: Sessions
    var body: some View {
        if let m = sessions.active { ProfileView(model: m) } else { Text("No camera open").foregroundStyle(.secondary).padding(40) }
    }
}
