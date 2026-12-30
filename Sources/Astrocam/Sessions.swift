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
    /// What the last scans saw.
    @Published private(set) var seen: [DeviceInfo] = []
    /// Cameras seen that have no tab, for the + menu.
    var available: [DeviceInfo] { seen.filter { d in !tabs.contains { $0.device?.id == d.id } } }

    var active: CameraModel? { tabs.first { $0.id == activeID } ?? tabs.first }

    /// Auto-opened tabs stop at this many; the + menu opens more.
    static let autoOpenLimit = 4
    private static let lastKey = "lastCamera"

    private var scanning = false
    private var timer: Timer?
    private var closedByUser = Set<String>()          // devices whose tab was closed; not reopened until unplugged
    private var autoOpened = 0
    private var simulators = 0
    private var activeSub: AnyCancellable?
    private var tabSubs: [UUID: AnyCancellable] = [:]
    private var firstScan = true
    private let scanQueue = DispatchQueue(label: "astro.scan", qos: .utility)

    // MARK: - Scan

    /// Looks for cameras now and every 2 seconds after. A driver is not asked while one of its cameras is
    /// connecting or exposing, so a scan never disturbs it.
    func start() {
        scan()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.scan() }
        }
    }

    func rescanNow() { scan() }

    private func scan() {
        guard !scanning else { return }
        var skip = Set<CameraDriver>()
        for m in tabs where m.busy || m.running { skip.insert(m.driver) }
        scanning = true
        let retry = firstScan
        scanQueue.async {
            let found = Devices.scan(retry: retry, skip: skip)
            Task { @MainActor in
                self.scanning = false
                self.firstScan = false
                self.apply(found, skipped: skip)
            }
        }
    }

    private func apply(_ found: [DeviceInfo], skipped: Set<CameraDriver>) {
        // A driver that was not asked keeps what it had.
        let list = found + seen.filter { skipped.contains($0.driver) }
        seen = list
        let ids = Set(list.map(\.id))
        closedByUser = closedByUser.filter { ids.contains($0) }       // unplugged: forget, so a replug opens a tab again
        var opened: [CameraModel] = []
        for d in found {
            if let tab = tabs.first(where: { $0.device?.id == d.id }) {
                if tab.lost, !tab.busy { tab.connect() }              // the same camera is back: reattach to its tab
                continue
            }
            guard !closedByUser.contains(d.id), autoOpened < Self.autoOpenLimit else { continue }
            autoOpened += 1
            opened.append(openTab(d))
        }
        // At launch the tab for the camera used last comes to the front.
        if !opened.isEmpty, let last = UserDefaults.standard.string(forKey: Self.lastKey),
           let m = opened.first(where: { $0.device?.id == last }) { activate(m) }
    }

    // MARK: - Tabs

    private func add(_ m: CameraModel) {
        tabs.append(m)
        tabSubs[m.id] = m.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        if activeID == nil { activate(m) }
    }

    @discardableResult
    func openTab(_ d: DeviceInfo) -> CameraModel {
        let m = CameraModel(device: d, key: d.id, title: d.name)
        add(m)
        m.connect()
        return m
    }

    @discardableResult
    func openSimulator(scene: SimSceneKind? = nil) -> CameraModel {
        simulators += 1
        let m = CameraModel(device: nil, key: "sim\(simulators)", title: simulators == 1 ? "Simulator" : "Simulator \(simulators)", scene: scene)
        add(m)
        activate(m)
        m.connect()
        return m
    }

    func activate(_ m: CameraModel) {
        activeID = m.id
        if let id = m.device?.id { UserDefaults.standard.set(id, forKey: Self.lastKey) }
        objectWillChange.send()
    }

    /// Closing a tab disconnects only its camera.
    func close(_ m: CameraModel) {
        guard let i = tabs.firstIndex(where: { $0.id == m.id }) else { return }
        if let id = m.device?.id { closedByUser.insert(id) }
        m.shutdown(warm: false)
        tabSubs[m.id] = nil
        tabs.remove(at: i)
        if activeID == m.id { activeID = tabs.isEmpty ? nil : tabs[min(i, tabs.count - 1)].id }
    }

    func activateNext(_ step: Int) {
        guard tabs.count > 1, let i = tabs.firstIndex(where: { $0.id == active?.id }) else { return }
        activate(tabs[(i + step + tabs.count) % tabs.count])
    }

    /// Closes every camera, then the libraries, for quitting.
    func shutdownAll(warm: Bool) {
        timer?.invalidate()
        for m in tabs { m.shutdown(warm: warm && m.cooling?.on == true) }
        Devices.shutdown()
    }
}

extension CameraDriver: CaseIterable {
    public static var allCases: [CameraDriver] { [.atik, .aravis, .zwo, .sim] }
}
