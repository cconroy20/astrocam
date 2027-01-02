import SwiftUI
import Combine
import AppKit
import AstroCore

/// Every open camera, one tab each, and the scan that finds cameras as they are plugged in and out. A tab is a
/// `CameraModel` with its own queues, settings and state, so tabs run side by side: nothing is shared between
/// them except this list. Menu commands act on `active`, the tab in front.
@MainActor
final class Sessions: ObservableObject {
    @Published private(set) var tabs: [CameraModel] = []
    @Published private(set) var activeID: UUID?
    /// The All cameras tab (MultiView.swift): whether it is open, whether it is in front, and what it shows.
    @Published var multiOpen = false
    @Published var multiFront = false
    let multiState = MultiState()
    /// What the last scans saw.
    @Published private(set) var seen: [DeviceInfo] = []
    /// Cameras seen that have no tab, for the + menu.
    var available: [DeviceInfo] { seen.filter { d in !tabs.contains { $0.device?.id == d.id } } }

    var active: CameraModel? { tabs.first { $0.id == activeID } ?? tabs.first }

    /// Cameras open by themselves while fewer than this many camera tabs are open; the + menu opens more.
    static let autoOpenLimit = 4
    private static let lastKey = "lastCamera"

    private var scanning = false
    private var scanningNet = false
    private var lastNetScan = Date.distantPast
    /// Whether the app looks for GigE Vision cameras on the network. Off until the user turns it on.
    @Published private(set) var networkEnabled = Network.discoveryEnabled
    private var shuttingDown = false
    private var lastScan = Date.distantPast
    private let scanGroup = DispatchGroup()               // enters while a scan runs on scanQueue
    private var closing: [DispatchGroup] = []             // cameras of closed tabs still closing
    private var closingSaves: [DispatchGroup] = []        // saves of closed tabs still being written
    /// Seconds between scans while every tab's camera is present; a missing camera is looked for every 2 s.
    private static let quietInterval = 5.0
    private var timer: Timer?
    private var closedByUser = Set<String>()          // devices whose tab was closed; not reopened until unplugged
    private var simulators = 0
    private var activeSub: AnyCancellable?
    private var tabSubs: [UUID: AnyCancellable] = [:]
    private var firstScan = true
    private let scanQueue = DispatchQueue(label: "astro.scan", qos: .utility)
    private let netQueue = DispatchQueue(label: "astro.scan.network", qos: .utility)   // apart from the USB scan, which a slow broadcast never holds up

    // MARK: - Scan

    /// Looks for cameras now and every 2 seconds after. A driver is not asked while one of its cameras is
    /// connecting or exposing, so a scan never disturbs it.
    func start() {
        scan()
        scanNetwork()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.scan(); self?.scanNetwork(); self?.retryAddresses() }
        }
        if let t = timer { RunLoop.main.add(t, forMode: .common) }
    }

    /// Looks again now. Asking for a scan also brings back cameras whose tab was closed.
    func rescanNow() { closedByUser.removeAll(); scan(force: true); scanNetwork(force: true) }

    /// With discovery off no scan finds a camera that was opened by its address, so a lost one is tried directly.
    private func retryAddresses() {
        guard !networkEnabled, !shuttingDown else { return }
        for m in tabs where m.device?.network == true && m.wantsReattach { m.connect() }
    }

    // MARK: - Network cameras

    /// Turns the broadcast search for GigE Vision cameras on or off. The first broadcast makes macOS ask for Local
    /// Network access, so nothing is sent until this is on.
    func setNetwork(_ on: Bool) {
        Network.discoveryEnabled = on
        networkEnabled = on
        if on { scanNetwork(force: true) } else { seen = seen.filter { !$0.network } }
    }

    private func scanNetwork(force: Bool = false) {
        guard networkEnabled, !scanningNet, !shuttingDown else { return }
        if !force, Date().timeIntervalSince(lastNetScan) < Self.quietInterval - 0.5 { return }
        scanningNet = true
        lastNetScan = Date()
        scanGroup.enter()
        netQueue.async {
            let found = Network.devices()
            self.scanGroup.leave()
            Task { @MainActor in
                guard !self.shuttingDown else { return }
                self.scanningNet = false
                guard self.networkEnabled else { return }
                self.seen = self.seen.filter { !$0.network } + found
                self.open(found)
            }
        }
    }

    /// Asks for a camera's IPv4 address and opens it, for a camera that discovery misses (another subnet, a
    /// firewall, a network that drops broadcasts). Asking is the user's act, so it works with discovery off.
    func promptForAddress() {
        let alert = NSAlert()
        alert.messageText = "Connect to a GigE Vision camera by IP address"
        alert.informativeText = "Enter the camera's IPv4 address. It must be on a subnet of one of this Mac's network adapters."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = Network.addresses.first ?? ""
        field.placeholderString = "192.168.1.20"
        alert.accessoryView = field
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard let a = Network.parse(address: field.stringValue) else {
            let bad = NSAlert()
            bad.messageText = "That is not an IPv4 address."
            bad.informativeText = "Use four numbers from 0 to 255 separated by dots, such as 192.168.1.20."
            bad.runModal()
            return
        }
        connect(address: a)
    }

    func connect(address: String) {
        Network.remember(address: address)
        let d = Network.device(address: address)
        if let tab = tabs.first(where: { $0.device?.network == true && $0.device?.address == address }) {
            if tab.lost, !tab.busy { tab.connect(with: d) }
            activate(tab)
        } else {
            activate(openTab(d))
        }
    }

    /// Opens a tab for each network camera that has none, matching on address so that a camera typed in by address
    /// and later found by discovery keeps one tab.
    private func open(_ found: [DeviceInfo]) {
        var opened: [CameraModel] = []
        for d in found {
            if let tab = tabs.first(where: { $0.device?.id == d.id || ($0.device?.network == true && $0.device?.address == d.address) }) {
                if tab.wantsReattach { tab.connect(with: d) }
                continue
            }
            guard !closedByUser.contains(d.id), tabs.filter({ $0.device != nil }).count < Self.autoOpenLimit else { continue }
            opened.append(openTab(d))
        }
        if !opened.isEmpty, let last = UserDefaults.standard.string(forKey: Self.lastKey),
           let m = opened.first(where: { $0.device?.id == last }) { activate(m) }
    }

    private func scan(force: Bool = false) {
        guard !scanning, !shuttingDown else { return }
        // With every camera present there is nothing to look for, and each scan touches the libraries' global
        // state, so it runs less often. A missing camera (or a new tab to fill) keeps the 2 s pace for hot-plug.
        let allPresent = !firstScan && tabs.allSatisfy { t in t.device == nil || t.device?.network == true || (!t.lost && seen.contains { $0.id == t.device?.id }) }
        if !force, allPresent, Date().timeIntervalSince(lastScan) < Self.quietInterval - 0.5 { return }
        // A driver is not asked while one of its cameras is connecting, exposing or streaming.
        var skip = Set<CameraDriver>()
        for m in tabs where m.busy || m.running { skip.insert(m.driver) }
        scanning = true
        lastScan = Date()
        let retry = firstScan
        scanGroup.enter()
        scanQueue.async {
            let found = Devices.scan(retry: retry, skip: skip)
            self.scanGroup.leave()
            Task { @MainActor in
                guard !self.shuttingDown else { return }
                self.scanning = false
                self.firstScan = false
                self.apply(found, skipped: skip)
            }
        }
    }

    private func apply(_ found: [DeviceInfo], skipped: Set<CameraDriver>) {
        // A driver that was not asked keeps what it had.
        let list = found + seen.filter { $0.network || skipped.contains($0.driver) }
        seen = list
        let ids = Set(list.map(\.id))
        closedByUser = closedByUser.filter { ids.contains($0) }       // unplugged: forget, so a replug opens a tab again
        var opened: [CameraModel] = []
        for d in found {
            if let tab = tabs.first(where: { $0.device?.id == d.id }) {
                if tab.wantsReattach { tab.connect(with: d) }         // the same camera is back: reattach, with its fresh scan entry
                continue
            }
            guard !closedByUser.contains(d.id), tabs.filter({ $0.device != nil }).count < Self.autoOpenLimit else { continue }
            opened.append(openTab(d))
        }
        // At launch the tab for the camera used last comes to the front.
        if !opened.isEmpty, let last = UserDefaults.standard.string(forKey: Self.lastKey),
           let m = opened.first(where: { $0.device?.id == last }) { activate(m) }
    }

    // MARK: - Tabs

    private func add(_ m: CameraModel) {
        tabs.append(m)
        m.askDisconnect = { [weak self, weak m] in if let m { self?.disconnect(m) } }
        tabSubs[m.id] = m.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        if activeID == nil { activate(m) }
    }

    @discardableResult
    func openTab(_ d: DeviceInfo) -> CameraModel {
        let m = CameraModel(device: d, key: d.id, title: d.name)
        add(m)
        if shuttingDown { m.shutdown(warm: false) } else { m.connect() }
        return m
    }

    @discardableResult
    func openSimulator(scene: SimSceneKind? = nil, key: String? = nil) -> CameraModel {
        simulators += 1
        let m = CameraModel(device: nil, key: key ?? "sim\(simulators)", title: simulators == 1 ? "Simulated camera" : "Simulated camera \(simulators)", scene: scene)
        add(m)
        activate(m)
        if shuttingDown { m.shutdown(warm: false) } else { m.connect() }
        return m
    }

    func activate(_ m: CameraModel) {
        activeID = m.id
        multiFront = false
        if let id = m.device?.id { UserDefaults.standard.set(id, forKey: Self.lastKey) }
        objectWillChange.send()
    }

    /// Asks before a running exposure is cut short and before a cooled camera is let go. Returns whether to warm the
    /// sensor, or nil when the user cancels. `verb` is Close or Disconnect.
    private func confirmRelease(_ m: CameraModel, _ verb: String) -> Bool? {
        if m.running {
            let alert = NSAlert()
            alert.messageText = m.looping ? "\(m.title) is looping." : "\(m.title) is exposing."
            alert.informativeText = "\(verb == "Close" ? "Closing the tab" : "Disconnecting") stops the run, and the frame under way is lost."
            alert.addButton(withTitle: "Stop and \(verb)")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        }
        guard m.connected, m.cooling?.on == true else { return false }
        let alert = NSAlert()
        alert.messageText = "The cooler is on."
        let zwo = m.driver == .zwo
        alert.informativeText = zwo ? "A ZWO camera warms up gently only while it is connected, so Cooler Off and \(verb) switches the cooler off at once. Use Warm Up on the tab first and wait until the cooler reads off."
                                    : "Warm Up and \(verb) tells the camera to ramp the cooler down. A sudden stop from deep cooling is hard on the sensor."
        alert.addButton(withTitle: zwo ? "Cooler Off and \(verb)" : "Warm Up and \(verb)")
        alert.addButton(withTitle: "\(verb), Leave Cooler On")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn: return true
        case .alertSecondButtonReturn: return false
        default: return nil
        }
    }

    /// Releases the camera and keeps its tab.
    func disconnect(_ m: CameraModel) {
        guard m.connected, let warm = confirmRelease(m, "Disconnect") else { return }
        m.disconnect(warm: warm)
    }

    /// Closing a tab disconnects only its camera. `ask: false` is for the debug checks.
    func close(_ m: CameraModel, ask: Bool = true) {
        guard tabs.contains(where: { $0.id == m.id }), let warm = ask ? confirmRelease(m, "Close") : false else { return }
        // Looked up after the questions, since tabs can change while a dialog is open.
        guard let i = tabs.firstIndex(where: { $0.id == m.id }) else { return }
        if let id = m.device?.id { closedByUser.insert(id) }
        // The tab goes at once; the camera cancels what it is doing and closes on its own queue.
        closing = closing.filter { $0.wait(timeout: .now()) != .success }
        closingSaves = closingSaves.filter { $0.wait(timeout: .now()) != .success }
        let ends = m.shutdown(warm: warm)
        closing.append(ends.camera)
        closingSaves.append(ends.saves)
        tabSubs[m.id] = nil
        tabs.remove(at: i)
        if activeID == m.id { activeID = tabs.isEmpty ? nil : tabs[min(i, tabs.count - 1)].id }
    }

    func activateNext(_ step: Int) {
        guard tabs.count > 1, let i = tabs.firstIndex(where: { $0.id == active?.id }) else { return }
        activate(tabs[(i + step + tabs.count) % tabs.count])
    }

    /// Closes every camera, then the libraries, for quitting. Every camera is told to cancel first, then each queue
    /// is waited on for at most 5 s in all, so quitting never hangs on a camera that does not answer. The
    /// libraries are shut down only when every camera closed and no scan runs. The waits and the library
    /// shutdown (Atik's alone takes 0.8 s) run off the main thread; `done` runs on main when all of it ends.
    /// Frames still being written get up to 60 s more, since a large PNG on a slow disk takes several seconds.
    func shutdownAll(warm: Bool, done: @escaping @MainActor () -> Void) {
        shuttingDown = true
        timer?.invalidate()
        var groups = closing, saves = closingSaves
        for m in tabs {
            let ends = m.shutdown(warm: warm && m.cooling?.on == true)
            groups.append(ends.camera); saves.append(ends.saves)
        }
        groups.append(scanGroup)
        let all = groups, writing = saves
        DispatchQueue.global(qos: .userInitiated).async {
            let deadline = DispatchTime.now() + 5
            var clean = true
            for g in all where g.wait(timeout: deadline) != .success { clean = false }
            if clean { Devices.shutdown() }
            let saveDeadline = DispatchTime.now() + 60
            for g in writing { _ = g.wait(timeout: saveDeadline) }
            DispatchQueue.main.async { MainActor.assumeIsolated { done() } }
        }
    }
}

extension CameraDriver: CaseIterable {
    public static var allCases: [CameraDriver] { [.atik, .aravis, .zwo, .moravian, .sim] }
}
