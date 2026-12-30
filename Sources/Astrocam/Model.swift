import SwiftUI
import AppKit
import AstroCore

/// The file types a saved frame is written as. PNG is the frame as displayed: the stretch, levels, color map
/// and Invert, at full resolution, without the grid or box overlays.
enum SaveFormat: String, CaseIterable, Identifiable {
    case fits, png, both
    var id: String { rawValue }
    var label: String { self == .both ? "Both" : rawValue.uppercased() }
    var writesFITS: Bool { self != .png }
    var writesPNG: Bool { self != .fits }
}

/// The last smoothed frame, so a change of levels or color map does not smooth again. Used only on the
/// image queue.
final class SmoothCache: @unchecked Sendable {
    private var key: (serial: Int, filter: SmoothFilter, size: Double)?
    private var stored: DisplayData?

    /// The frame's display data (real values after background removal, counts otherwise), smoothed.
    func data(_ f: Frame, serial: Int, filter: SmoothFilter, size: Double) -> DisplayData {
        guard filter != .off else {
            stored = nil; key = nil                       // free the smoothed copy
            return f.real.map { .real($0) } ?? .counts(f.pixels)
        }
        if let k = key, k.serial == serial, k.filter == filter, k.size == size, let stored { return stored }
        let d = Smooth.apply(f, filter: filter, size: size)
        stored = d
        key = (serial, filter, size)
        return d
    }
}

/// A camera the app can open: a real one on USB or the simulator.
struct CameraChoice: Identifiable, Hashable {
    let id: String
    let name: String
    let device: DeviceInfo?            // nil for the simulator
    static let simulated = CameraChoice(id: "sim", name: "Simulated camera", device: nil)
}

/// Units for positions and sizes on the image. Microns need the pixel size; arcseconds need a plate scale.
enum LengthUnit: String, CaseIterable, Identifiable {
    case px, um, arcsec
    var id: String { rawValue }
    var label: String { switch self { case .px: "px"; case .um: "µm"; case .arcsec: "arcsec" } }
    var suffix: String { switch self { case .px: " px"; case .um: " µm"; case .arcsec: "″" } }
}

struct StarSample: Identifiable {
    let id = UUID()
    let frame: Int
    let fwhm: Double
    let hfd: Double
}

final class Pointer: ObservableObject {
    @Published var at: (x: Int, y: Int, value: String)?
}

struct LogLine: Identifiable {
    let id = UUID()
    let time: Date
    let text: String
    let error: Bool
}

/// What the display shows: the 8-bit image at full size and at 1/2, 1/4 and 1/8, for fast drawing zoomed out.
struct DisplayImage {
    let version: Int
    let image: CGImage                 // the full-resolution frame, stretched
    let width: Int, height: Int
}


/// The app state. Camera calls run on one serial queue; image work runs on a second queue; the results
/// come back to the main actor, which owns every published value.
@MainActor
final class CameraModel: ObservableObject {
    // Camera
    @Published var choices: [CameraChoice] = [.simulated]
    @Published var selection: String = "sim"
    @Published private(set) var connected = false
    @Published private(set) var busy = false
    @Published private(set) var props: CameraProperties?
    @Published private(set) var cooling: CoolingInfo?
    @Published var setpoint: Double { didSet { defaults.set(setpoint, forKey: "setpoint") } }
    @Published private(set) var gain: GainState?
    @Published var gainMode: GainMode = .custom
    @Published var customGain = 0
    @Published var customOffset = 0
    @Published private(set) var speed: ReadoutSpeed?
    @Published private(set) var caps: Capabilities?
    @Published private(set) var advanced: AdvancedState?
    @Published var coolerPower = 50

    // Exposure
    static let minExposure = 0.001                        // Atik's stated shortest exposure for the Apx26
    @Published var exposure: Double { didSet { defaults.set(exposure, forKey: "exposure") } }
    @Published var useSubframe = false
    @Published var subframe = Subframe(x: 0, y: 0, width: 1024, height: 1024)
    @Published var count = 1
    @Published var interval = 0.0
    @Published private(set) var running = false
    @Published private(set) var looping = false
    @Published private(set) var progress = ExposureProgress()
    @Published private(set) var frameNumber = 0           // frames taken this session
    @Published private(set) var sequenceDone = 0
    @Published private(set) var sequenceTotal = 0
    @Published private(set) var exposureStarted: Date?

    // Display
    /// The frame shown and measured: the camera's frame with the background removed when that is on.
    @Published private(set) var frame: Frame?
    /// The frame as read out, which FITS files hold.
    private(set) var rawFrame: Frame?

    // Background removal for display and measurement; files keep the raw data.
    @Published var bgModel: BackgroundModel = .off { didSet { defaults.set(bgModel.rawValue, forKey: "bgModel"); reprocess() } }
    @Published var bgBox: Double = 256 { didSet { defaults.set(bgBox, forKey: "bgBox"); reprocess() } }
    @Published var bgFilter = 3 { didSet { defaults.set(bgFilter, forKey: "bgFilter"); reprocess() } }
    @Published var bgShowModel = false { didSet { reprocess() } }
    /// The last estimate's numbers, without its pixel map.
    @Published private(set) var bgSummary: BackgroundEstimate?
    @Published private(set) var display: DisplayImage?
    @Published private(set) var stats: Stats?
    @Published var autoLevels: AutoLevels = .zscale {
        didSet {
            if autoLevels == .manual { holdLevels = true } else { lastAuto = autoLevels }
            applyLevels()
        }
    }
    /// Fixed: new frames keep the current black and white levels. Adapt: each new frame sets its own levels
    /// with the chosen range. Levels set by hand are fixed; switching back to Adapt restores the last range.
    @Published var holdLevels = false {
        didSet {
            guard !holdLevels else { return }
            if autoLevels == .manual { autoLevels = lastAuto } else { applyLevels() }
        }
    }
    private var lastAuto: AutoLevels = .zscale
    @Published var stretch: Stretch = .linear { didSet { rerender() } }
    @Published var invert = false { didSet { rerender() } }
    @Published var smoothFilter: SmoothFilter = .off {
        didSet { defaults.set(smoothFilter.rawValue, forKey: "smoothFilter"); clampSmoothSize(); rerender() }
    }
    @Published var smoothSize: Double = 1.5 {
        didSet { defaults.set(smoothSize, forKey: "smoothSize"); if !clampSmoothSize() { rerender() } }
    }
    private let smoothCache = SmoothCache()

    /// Keeps the size inside the filter's range; true when it had to change it (the change rerenders).
    @discardableResult private func clampSmoothSize() -> Bool {
        guard smoothFilter != .off else { return false }
        let r = smoothFilter.sizeRange
        let c = min(max(smoothSize, r.lowerBound), r.upperBound)
        if c != smoothSize { smoothSize = c; return true }
        return false
    }
    @Published var colorMap: ColorMap = .gray { didSet { defaults.set(colorMap.rawValue, forKey: "colorMap"); rerender() } }
    @Published var black = 0.0
    @Published var white = 65535.0
    @Published var box: PixelRect? { didSet { updateBoxStats() } }
    @Published private(set) var boxStats: Stats?
    @Published private(set) var starTarget: CGPoint?
    @Published private(set) var star: StarMeasurement?
    @Published private(set) var starHistory: [StarSample] = []
    let pointer = Pointer()                               // the pixel under the mouse, observed only by the readout
    @Published var showGrid = false
    @Published var showAnnulus = false
    /// Source photometry radii in sensor pixels: the flux aperture and the sky annulus.
    @Published var apertureRadius: Double = 12 { didSet { photometryChanged("apertureRadius", apertureRadius) } }
    @Published var skyInner: Double = 16 { didSet { photometryChanged("skyInner", skyInner) } }
    @Published var skyOuter: Double = 22 { didSet { photometryChanged("skyOuter", skyOuter) } }

    /// Sets the aperture radius, pushing the sky annulus out when the aperture would reach it.
    func setAperture(_ v: Double) {
        let a = min(max(v, 1), 200)
        apertureRadius = a
        if skyInner < a { skyInner = a + 4 }
        if skyOuter <= skyInner { skyOuter = skyInner + 6 }
    }

    /// Sets the inner sky radius, kept outside the aperture, pushing the outer radius out if needed.
    func setSkyInner(_ v: Double) {
        skyInner = min(max(v, apertureRadius), 300)
        if skyOuter <= skyInner { skyOuter = skyInner + 6 }
    }

    /// Sets the outer sky radius, kept at least a pixel beyond the inner one.
    func setSkyOuter(_ v: Double) { skyOuter = min(max(v, skyInner + 1), 320) }

    /// Saves a radius and remeasures once, after the one to three radii a single change can move.
    private func photometryChanged(_ key: String, _ value: Double) {
        defaults.set(value, forKey: key)
        guard !remeasureQueued else { return }
        remeasureQueued = true
        Task { @MainActor in
            self.remeasureQueued = false
            self.remeasureStar(resetHistory: false, replaceLast: true)
        }
    }
    private var remeasureQueued = false
    @Published var gridSize: Double { didSet { defaults.set(gridSize, forKey: "gridSize") } }   // sensor pixels

    /// The simulated camera's scene. Saved between launches and sent to the simulator when it changes.
    @Published var simScene: SimScene {
        didSet {
            guard simScene != oldValue else { return }
            if let data = try? JSONEncoder().encode(simScene) { defaults.set(data, forKey: "simScene") }
            let s = simScene
            cameraQueue.async { (self.camera as? SimulatedCamera)?.scene = s }
        }
    }
    var isSimulated: Bool { props?.serial == "SIM" }

    // Units for positions and sizes on the image
    @Published var units: LengthUnit { didSet { defaults.set(units.rawValue, forKey: "units") } }
    /// Arcseconds per sensor pixel, supplied by the user; 0 when not set.
    @Published var plateScale: Double { didSet { defaults.set(plateScale, forKey: "plateScale") } }
    /// Pixel size of an opened file, from its XPIXSZ card divided by its binning.
    @Published private(set) var filePixelMicrons: Double?

    /// The sensor's pixel size in microns: from the camera when one is connected, else from an opened file.
    var pixelMicrons: Double? {
        if let p = props, p.pixelX > 0 { return p.pixelX }
        return filePixelMicrons
    }

    /// One sensor pixel in the chosen unit, or nil when the unit cannot be used (no pixel size, no plate scale).
    var unitPerPixel: Double? {
        switch units {
        case .px: return 1
        case .um: return pixelMicrons
        case .arcsec: return plateScale > 0 ? plateScale : nil
        }
    }

    /// A length or position given in sensor pixels, in the chosen unit; in pixels when the unit is unavailable.
    func length(_ sensorPixels: Double, decimals: Int = 1, suffix: Bool = true) -> String {
        let u = unitPerPixel
        let s = String(format: "%.\(decimals)f", sensorPixels * (u ?? 1))
        guard suffix else { return s }
        return s + ((u == nil ? LengthUnit.px : units).suffix)
    }
    @Published var fitRequest = 0                         // bumped to ask the image view to fit
    @Published private(set) var sourceName = ""          // the file shown, when one was opened

    // Saving
    @Published var autosave: Bool { didSet { defaults.set(autosave, forKey: "autosave") } }
    @Published var saveFormat: SaveFormat { didSet { defaults.set(saveFormat.rawValue, forKey: "saveFormat") } }
    @Published var saveFolder: URL { didSet { defaults.set(saveFolder.path, forKey: "saveFolder") } }
    @Published var nightFolders: Bool { didSet { defaults.set(nightFolders, forKey: "nightFolders") } }
    @Published var prefix: String { didSet { defaults.set(prefix, forKey: "prefix") } }
    @Published var object: String { didSet { defaults.set(object, forKey: "object") } }
    @Published private(set) var lastSaved: URL?

    @Published private(set) var log: [LogLine] = []

    private let defaults = UserDefaults.standard
    private let cameraQueue = DispatchQueue(label: "astro.camera", qos: .userInitiated)
    private let imageQueue = DispatchQueue(label: "astro.image", qos: .userInitiated)
    private var camera: CameraBackend?                    // touched only on cameraQueue after connect
    private var statusTimer: Timer?
    private var pollTimer: Timer?
    private var finishing = false
    private var stopRequested = false
    private var runID = 0                                 // bumped at each start and stop; late camera replies from an old run are dropped
    private var pollErrors = 0
    private var nextFrameWork: DispatchWorkItem?
    private var frameSerial = 0
    private var displayVersion = 0
    private var rendering = false
    private var renderPending = false
    private let processQueue = DispatchQueue(label: "astro.background", qos: .userInitiated)
    private var rawSerial = 0                             // counts raw frames handed to show()
    private var shownRawSerial = 0                        // the raw frame the shown frame came from
    private var processing = false
    private var processPending = false
    private var autosaveWaiting = false                   // a new frame waits for its background removal before saving
    /// True while the background of a frame is being measured.
    @Published private(set) var processingBackground = false
    private var exposureSettings: (kind: FrameKind, exposure: Double, bin: Int, sub: Subframe?)?

    init() {
        let d = UserDefaults.standard
        d.set(true, forKey: "panel.Cooling")                 // the cooling section opens at every launch
        setpoint = d.object(forKey: "setpoint") as? Double ?? -10
        exposure = max(d.object(forKey: "exposure") as? Double ?? 1, Self.minExposure)
        colorMap = d.string(forKey: "colorMap").flatMap(ColorMap.init) ?? .gray
        bgModel = d.string(forKey: "bgModel").flatMap(BackgroundModel.init) ?? .off
        bgBox = (d.object(forKey: "bgBox") as? NSNumber)?.doubleValue ?? 256
        bgFilter = (d.object(forKey: "bgFilter") as? NSNumber)?.intValue ?? 3
        apertureRadius = (d.object(forKey: "apertureRadius") as? NSNumber)?.doubleValue ?? 12
        skyInner = (d.object(forKey: "skyInner") as? NSNumber)?.doubleValue ?? 16
        skyOuter = (d.object(forKey: "skyOuter") as? NSNumber)?.doubleValue ?? 22
        smoothFilter = d.string(forKey: "smoothFilter").flatMap(SmoothFilter.init) ?? .off
        smoothSize = (d.object(forKey: "smoothSize") as? NSNumber)?.doubleValue ?? 1.5
        gridSize = max((d.object(forKey: "gridSize") as? NSNumber)?.doubleValue ?? 500, 1)
        units = d.string(forKey: "units").flatMap(LengthUnit.init) ?? .px
        simScene = d.data(forKey: "simScene").flatMap { try? JSONDecoder().decode(SimScene.self, from: $0) } ?? SimScene()
        plateScale = d.object(forKey: "plateScale") as? Double ?? 0
        autosave = d.object(forKey: "autosave") as? Bool ?? false
        saveFormat = d.string(forKey: "saveFormat").flatMap(SaveFormat.init) ?? .fits
        nightFolders = d.object(forKey: "nightFolders") as? Bool ?? true
        prefix = d.string(forKey: "prefix") ?? ""
        object = d.string(forKey: "object") ?? ""
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Atik")
        saveFolder = d.string(forKey: "saveFolder").map { URL(fileURLWithPath: $0) } ?? docs
    }

    // MARK: - Log

    func note(_ text: String, error: Bool = false) {
        log.append(LogLine(time: Date(), text: text, error: error))
        if log.count > 400 { log.removeFirst(log.count - 400) }
    }

    // MARK: - Connection

    /// Looks for cameras on USB. With `connectIfOne`, opens the camera when exactly one is found.
    func rescan(connectIfOne: Bool = false) {
        guard !connected else { return }
        busy = true
        cameraQueue.async {
            let found = AtikSDK.devices()
            Task { @MainActor in
                self.busy = false
                self.choices = found.map { CameraChoice(id: $0.id, name: "\($0.name)  (\($0.serial))", device: $0) } + [.simulated]
                if let first = found.first, self.selection == "sim" || !self.choices.contains(where: { $0.id == self.selection }) {
                    self.selection = first.id
                }
                self.note(found.isEmpty ? "No cameras on USB." : "Found " + found.map { "\($0.name) \($0.serial)" }.joined(separator: ", ") + ".")
                if connectIfOne && found.count == 1 { self.connect() }
            }
        }
    }

    func connect() {
        guard !connected, let choice = choices.first(where: { $0.id == selection }) else { return }
        busy = true
        let scene = simScene
        cameraQueue.async {
            do {
                let cam: CameraBackend = try choice.device.map { try AtikSDKCamera(device: $0) }
                    ?? { let sim = SimulatedCamera(); sim.scene = scene; return sim }()
                let g = try? cam.gainState()
                let s = try? cam.readoutSpeed()
                let c = try? cam.cooling()
                let caps = cam.capabilities()
                let adv = cam.advanced()
                self.camera = cam
                let p = cam.properties
                Task { @MainActor in
                    self.busy = false
                    self.connected = true
                    self.props = p
                    self.setGainState(g)
                    self.speed = s
                    if s == .fast { self.setSpeed(.powerSave) }   // Fast would leave exposures waiting forever
                    self.cooling = c
                    self.caps = caps
                    self.advanced = adv
                    if let c { self.coolerPower = c.level }
                    if self.subframe.width > p.width || self.subframe.height > p.height ||
                       (self.subframe.x == 0 && self.subframe.y == 0 && self.subframe.width == 1024 && self.subframe.height == 1024) {
                        self.subframe = Subframe(x: (p.width - 1024) / 2, y: (p.height - 1024) / 2, width: 1024, height: 1024)
                    }
                    if let c, c.on { self.note("Cooler is already on.") }
                    self.note("Connected to \(p.model), \(p.width) × \(p.height).")
                    self.startStatusTimer()
                }
            } catch {
                Task { @MainActor in
                    self.busy = false
                    self.note("Could not connect: \(error.localizedDescription)", error: true)
                }
            }
        }
    }

    func disconnect() {
        guard connected else { return }
        stop()
        statusTimer?.invalidate(); statusTimer = nil
        connected = false
        props = nil; cooling = nil; gain = nil; speed = nil; caps = nil; advanced = nil
        cameraQueue.async {
            self.camera?.close()
            self.camera = nil
        }
        note("Disconnected.")
    }

    /// Closes the camera synchronously, for quitting.
    func shutdown(warm: Bool) {
        statusTimer?.invalidate()
        pollTimer?.invalidate()
        cameraQueue.sync {
            if let cam = camera {
                cam.abort()
                if warm { try? cam.warmUp() }
                cam.close()
            }
            camera = nil
            AtikSDK.shutdown()
        }
    }

    private func onCamera(_ what: String, _ work: @escaping (CameraBackend) throws -> Void, then: (@MainActor () -> Void)? = nil) {
        cameraQueue.async {
            guard let cam = self.camera else { return }
            do {
                try work(cam)
                if let then { Task { @MainActor in then() } }
            } catch {
                Task { @MainActor in self.note("\(what): \(error.localizedDescription)", error: true) }
            }
        }
    }

    // MARK: - Status and cooling

    private func startStatusTimer() {
        statusTimer?.invalidate()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            Task { @MainActor in self.refreshStatus() }
        }
        refreshStatus()
    }

    private var statusFailures = 0

    func refreshStatus() {
        guard connected else { return }
        cameraQueue.async {
            guard let cam = self.camera else { return }
            let result = Result { try cam.cooling() }
            Task { @MainActor in
                switch result {
                case .success(let c):
                    self.statusFailures = 0
                    self.cooling = c
                case .failure(let e):
                    self.statusFailures += 1
                    if self.statusFailures == 3 {
                        self.note("Camera is not answering (\(e.localizedDescription)). Check the USB cable and 12 V supply.", error: true)
                    }
                }
            }
        }
    }

    func startCooling() {
        let sp = setpoint
        onCamera("Cooling", { try $0.setCooling(sp) }) { self.note(String(format: "Cooling to %.1f °C.", sp)); self.refreshStatus() }
    }

    func warmUp() {
        onCamera("Warm up", { try $0.warmUp() }) { self.note("Warming up: the cooler ramps down and then switches off."); self.refreshStatus() }
    }

    // MARK: - Gain and readout

    private func setGainState(_ g: GainState?) {
        gain = g
        guard let g else { return }
        gainMode = g.mode
        customGain = g.gain
        customOffset = g.offset
    }

    func applyGain() {
        let mode = gainMode, cg = customGain, co = customOffset
        cameraQueue.async {
            guard let cam = self.camera else { return }
            do {
                if mode == .custom { try cam.setGain(cg, offset: co) } else { try cam.setPreset(mode) }
                let g = try cam.gainState()
                Task { @MainActor in
                    self.setGainState(g)
                    if let a = g?.active { self.note("Gain \(a.gain), offset \(a.offset) (\(mode.label.lowercased())).") }
                }
            } catch {
                Task { @MainActor in self.note("Gain: \(error.localizedDescription)", error: true) }
            }
        }
    }

    func setSpeed(_ s: ReadoutSpeed) {
        onCamera("Readout speed", { try $0.setReadoutSpeed(s) }) { self.speed = s; self.note("Readout speed \(s.short).") }
    }

    // MARK: - Other camera settings

    func refreshAdvanced() {
        cameraQueue.async {
            guard let cam = self.camera else { return }
            let a = cam.advanced()
            Task { @MainActor in self.advanced = a }
        }
    }

    func setAdvanced(_ setting: AdvancedSetting, _ description: String) {
        cameraQueue.async {
            guard let cam = self.camera else { return }
            do {
                try cam.set(setting)
                let a = cam.advanced()
                Task { @MainActor in self.advanced = a; self.note(description + "."); self.refreshStatus() }
            } catch {
                Task { @MainActor in self.note("\(description): \(error.localizedDescription)", error: true); self.refreshAdvanced() }
            }
        }
    }

    // MARK: - Exposure sequence

    var canExpose: Bool { connected && !running && !busy }

    func expose(loop: Bool = false) {
        guard canExpose else { return }
        NSApp.keyWindow?.makeFirstResponder(nil)          // end typing, so a field shows the value used
        if exposure < Self.minExposure { exposure = Self.minExposure }
        looping = loop
        running = true
        stopRequested = false
        runID += 1
        sequenceDone = 0
        sequenceTotal = loop ? 0 : max(1, count)
        beginNext()
    }

    func stop() {
        guard running else { return }
        stopRequested = true
        runID += 1
        nextFrameWork?.cancel()
        pollTimer?.invalidate(); pollTimer = nil
        onCamera("Abort", { $0.abort() })
        finishSequence("Stopped.")
    }

    private func finishSequence(_ message: String? = nil) {
        running = false
        looping = false
        finishing = false
        exposureStarted = nil
        progress = ExposureProgress()
        pollTimer?.invalidate(); pollTimer = nil
        if let message { note(message) }
    }

    private func beginNext() {
        guard running, !stopRequested else { return }
        let secs = max(exposure, Self.minExposure)
        let sub = useSubframe ? clampedSubframe() : nil
        let settings = (kind: FrameKind.light, exposure: secs, bin: 1, sub: sub)   // Apx cameras bin only in software
        exposureSettings = settings
        finishing = false
        pollErrors = 0
        let id = runID
        cameraQueue.async {
            guard let cam = self.camera else { return }
            do {
                try cam.begin(exposure: settings.exposure, kind: settings.kind, bin: settings.bin, subframe: settings.sub)
                Task { @MainActor in
                    guard self.runID == id, self.running else { return }
                    self.exposureStarted = Date()
                    self.progress = ExposureProgress(phase: .exposing, remaining: settings.exposure)
                    self.startPolling()
                }
            } catch {
                Task { @MainActor in
                    guard self.runID == id else { return }
                    self.note("Exposure: \(error.localizedDescription)", error: true)
                    self.finishSequence()
                }
            }
        }
    }

    func clampedSubframe() -> Subframe {
        let w = props?.width ?? 6248, h = props?.height ?? 4176
        var s = subframe
        s.width = min(max(16, s.width), w); s.height = min(max(16, s.height), h)
        s.x = min(max(0, s.x), w - s.width); s.y = min(max(0, s.y), h - s.height)
        return s
    }

    private func startPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            Task { @MainActor in self.pollExposure() }
        }
    }

    private func pollExposure() {
        guard running, !finishing else { return }
        let id = runID
        cameraQueue.async {
            guard let cam = self.camera else { return }
            let p = cam.poll()
            Task { @MainActor in
                guard self.runID == id, self.running, !self.finishing else { return }
                self.progress = p
                if p.ready { self.collectFrame(); return }
                // A camera that stops answering, or a frame long overdue, ends the run.
                self.pollErrors = p.phase == .error ? self.pollErrors + 1 : 0
                let overdue = self.exposureStarted.map { Date().timeIntervalSince($0) > (self.exposureSettings?.exposure ?? 0) + 60 } ?? false
                if self.pollErrors >= 30 || overdue {
                    self.note(overdue ? "The camera sent no frame within 60 s of the exposure's end." :
                                        "The camera stopped answering.", error: true)
                    self.stop()
                }
            }
        }
    }

    private func collectFrame() {
        finishing = true
        pollTimer?.invalidate(); pollTimer = nil
        let temp = cooling?.temperature
        let started = exposureStarted ?? Date()
        let id = runID
        cameraQueue.async {
            guard let cam = self.camera else { return }
            do {
                var f = try cam.finish()
                f.gain = try? cam.gainState()
                f.speed = try? cam.readoutSpeed()
                f.temperature = temp
                f.start = started
                Task { @MainActor in if self.runID == id { self.received(f) } }
            } catch {
                Task { @MainActor in
                    guard self.runID == id else { return }
                    self.note("Readout: \(error.localizedDescription)", error: true)
                    self.finishSequence()
                }
            }
        }
    }

    private func received(_ f: Frame) {
        frameNumber += 1
        sequenceDone += 1
        sourceName = ""
        show(f)
        // With background removal off, show() has measured this frame already.
        let s = bgModel == .off ? (stats ?? ImageStats.compute(f)) : ImageStats.compute(f)
        note(String(format: "Frame %d: %g s, median %.0f, max %d%@.", frameNumber, f.exposure,
                    s.median, s.max, s.saturated > 0 ? ", \(s.saturated) saturated" : ""))
        if autosave {
            // A PNG shows the frame as displayed, so the PNG waits for the background removal.
            if bgModel == .off { save(f) } else {
                if saveFormat.writesFITS { save(f, only: .fits) }
                if saveFormat.writesPNG { autosaveWaiting = true }
            }
        }
        let more = looping || sequenceDone < sequenceTotal
        if more && !stopRequested {
            progress = ExposureProgress(phase: .waiting)
            exposureStarted = nil
            let work = DispatchWorkItem { Task { @MainActor in self.beginNext() } }
            nextFrameWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, interval), execute: work)
        } else {
            finishSequence(sequenceTotal > 1 ? "Sequence of \(sequenceTotal) done." : nil)
        }
    }

    // MARK: - Display

    /// Shows a frame: statistics, levels, the stretched image, the box statistics and the star. With
    /// background removal on, the removal runs on a worker queue and the frame appears when it is done.
    func show(_ raw: Frame) {
        rawFrame = raw
        rawSerial += 1
        process()
    }

    /// Redoes the background on the current frame after a change of its settings.
    private func reprocess() { process() }

    /// Makes the frame to show from the raw frame. Requests that arrive while a removal runs collapse into
    /// one, so dragging a setting never builds a backlog.
    private func process() {
        guard let raw = rawFrame else { return }
        guard bgModel != .off else {
            bgSummary = nil
            processingBackground = false
            adopt(raw, stats: ImageStats.compute(raw), from: rawSerial)
            return
        }
        if processing { processPending = true; return }
        processing = true
        processPending = false
        processingBackground = true
        let serial = rawSerial
        let model = bgModel, box = Int(bgBox), filter = bgFilter, showModel = bgShowModel
        processQueue.async {
            var est = Background.estimate(raw, model: model, box: box, filter: filter)
            let out = showModel ? Background.modelFrame(raw, est) : Background.subtract(raw, est)
            est.map = []
            let s = ImageStats.compute(out)
            Task { @MainActor in
                self.processing = false
                // A newer frame or a change of settings supersedes this result.
                if !self.processPending && self.rawSerial == serial && self.bgModel != .off {
                    self.processingBackground = false
                    self.bgSummary = est
                    self.adopt(out, stats: s, from: serial)
                } else {
                    self.process()
                }
            }
        }
    }

    /// Puts a processed frame on screen: levels, the stretched image, the box statistics and the star.
    private func adopt(_ f: Frame, stats s: Stats, from serial: Int) {
        let sizeChanged = frame.map { $0.width != f.width || $0.height != f.height } ?? true
        let sameRaw = serial == shownRawSerial            // a change of settings, not a new frame
        shownRawSerial = serial
        frame = f
        frameSerial += 1
        stats = s
        if sizeChanged { box = nil; starTarget = nil }
        if !holdLevels, let l = autoLevels.levels(s) { black = l.black; white = l.white }
        rerender()
        updateBoxStats()
        remeasureStar(resetHistory: false, replaceLast: sameRaw && !sizeChanged)
        if sizeChanged { fitRequest += 1 }
        if autosaveWaiting, !sameRaw { autosaveWaiting = false; save(rawFrame, only: .png) }
    }

    /// Back to the plain view: Astro levels that adapt to each frame, linear stretch, gray, no smoothing.
    func resetDisplay() {
        stretch = .linear
        invert = false
        colorMap = .gray
        smoothFilter = .off
        autoLevels = .zscale
        holdLevels = false
        applyLevels()
    }

    func applyLevels() {
        if let s = stats, let l = autoLevels.levels(s) { black = l.black; white = l.white }
        rerender()
    }

    /// Manual levels from the histogram or the fields.
    func setLevels(black b: Double, white w: Double) {
        if autoLevels != .manual { autoLevels = .manual }
        let b = min(max(b, 0), 65534)
        black = b; white = min(max(w, b + 1), 65535)
        rerender()
    }

    /// The table behind the current display, which the color bar samples.
    private(set) var displayTable: [UInt8] = []

    /// The display value, 0–1, at a fraction 0–1 of the way from black to white, with the stretch and
    /// Invert applied: the same curve the image is drawn with.
    func displayValue(_ x: Double) -> Double {
        if stretch == .histeq, displayTable.count == 65536 {
            let v = Int((black + x * (white - black)).rounded())
            return Double(displayTable[min(65535, max(0, v))]) / 255
        }
        let y = stretch.value(x)
        return invert ? 1 - y : y
    }

    /// Redraws the display after a change of levels or stretch: the full-resolution frame, nothing reduced.
    /// Requests that arrive while a render runs collapse into one, so a slider or histogram drag never builds
    /// a backlog.
    func rerender() {
        guard let f = frame else { return }
        if rendering { renderPending = true; return }
        rendering = true
        renderPending = false
        let serial = frameSerial
        let table = Render.lut(black: black, white: white, stretch: stretch, invert: invert,
                               histogram: stretch == .histeq ? stats?.histogram : nil)
        displayTable = table
        let map = colorMap
        let filter = smoothFilter, size = smoothSize, cache = smoothCache
        let b = black, w = white, st = stretch, inv = invert, hist = stretch == .histeq ? stats?.histogram : nil
        imageQueue.async {
            let full: CGImage?
            switch cache.data(f, serial: serial, filter: filter, size: size) {
            case .counts(let px): full = Render.image(px, width: f.width, height: f.height, table: table, map: map)
            case .real(let v):
                full = Render.image(real: v, width: f.width, height: f.height, black: b, white: w,
                                    table: Render.realLUT(black: b, white: w, stretch: st, invert: inv, histogram: hist), map: map)
            }
            Task { @MainActor in
                if self.frameSerial == serial && !self.renderPending, let full { self.publish(full, f) }
                self.renderDone()
            }
        }
    }

    private func publish(_ image: CGImage, _ f: Frame) {
        displayVersion += 1
        display = DisplayImage(version: displayVersion, image: image, width: f.width, height: f.height)
    }

    private func renderDone() {
        rendering = false
        if renderPending { rerender() }
    }

    private func updateBoxStats() {
        guard let f = frame, let b = box?.clamped(width: f.width, height: f.height) else { boxStats = nil; return }
        boxStats = ImageStats.compute(f, region: b)
    }

    /// Measures the star nearest a point and follows it in later frames; nil clears the star.
    func measureStar(at p: CGPoint?) {
        starTarget = p
        remeasureStar(resetHistory: true)
        if p != nil && star == nil { note("No source stands out above the sky near that point.") }
    }

    /// `replaceLast` remeasures the current frame after a change of radii, so the plot gains no new point.
    private func remeasureStar(resetHistory: Bool, replaceLast: Bool = false) {
        if resetHistory { starHistory = [] }
        guard let f = frame, let p = starTarget else { star = nil; return }
        let m = StarMeter.measure(f, x: p.x, y: p.y, aperture: apertureRadius, skyInner: skyInner, skyOuter: skyOuter)
        star = m
        guard let m else { return }
        starTarget = CGPoint(x: m.x, y: m.y)          // follow the star from frame to frame
        if replaceLast, !starHistory.isEmpty { starHistory.removeLast() }
        starHistory.append(StarSample(frame: frameNumber, fwhm: m.fwhm, hfd: m.hfd))
        if starHistory.count > 200 { starHistory.removeFirst() }
    }

    /// The value at a pixel as text: a whole count, or two decimals for a frame with real values.
    func pixel(_ x: Int, _ y: Int) -> String? {
        guard let f = frame, let v = f.realValue(x, y) else { return nil }
        return f.real == nil ? String(Int(v)) : String(format: "%.2f", v)
    }

    func useBoxAsSubframe() {
        guard let b = box, let f = frame else { return }
        // Box coordinates are in frame pixels; the subframe is in unbinned sensor pixels.
        subframe = Subframe(x: f.x + b.x * f.binX, y: f.y + b.y * f.binY, width: b.width * f.binX, height: b.height * f.binY)
        subframe = clampedSubframe()
        useSubframe = true
        note("Subframe set to \(subframe.width) × \(subframe.height) at (\(subframe.x), \(subframe.y)).")
    }

    // MARK: - Files

    static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss.SSS"
        return f
    }()

    static let night: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    /// The folder for a frame: the save folder, then the local date of the evening the night began.
    func folder(for f: Frame) -> URL {
        guard nightFolders else { return saveFolder }
        return saveFolder.appendingPathComponent(Self.night.string(from: f.start.addingTimeInterval(-12 * 3600)))
    }

    func fileName(for f: Frame) -> String {
        var parts: [String] = []
        let clean: (String) -> String = { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: " ", with: "_")
            .replacingOccurrences(of: "/", with: "-") }
        if !clean(prefix).isEmpty { parts.append(clean(prefix)) }
        if !clean(object).isEmpty { parts.append(clean(object)) }
        parts.append(String(format: "%gs", f.exposure))
        if f.binX > 1 { parts.append("bin\(f.binX)") }
        parts.append(Self.stamp.string(from: f.start))
        return parts.joined(separator: "_") + ".fits"
    }

    /// Saves a frame in the chosen formats, or as the one file named by `url`, whose extension sets the format.
    /// A PNG takes the display settings at the moment of the call, so a new frame saved on arrival uses the
    /// levels set for that frame.
    func save(_ f: Frame? = nil, to url: URL? = nil, only: SaveFormat? = nil) {
        guard let f = f ?? rawFrame else { return }
        // The PNG shows the frame as displayed, background removal included.
        let shown = rawFrame?.start == f.start && shownRawSerial == rawSerial ? (frame ?? f) : f
        let base = folder(for: f).appendingPathComponent(fileName(for: f))
        var targets: [URL] = []
        if let url {
            targets = [url]
        } else {
            let format = only ?? saveFormat
            if format.writesFITS { targets.append(base) }
            if format.writesPNG { targets.append(base.deletingPathExtension().appendingPathExtension("png")) }
        }
        let meta = FrameMeta(object: object)
        let wantsPNG = targets.contains { $0.pathExtension.lowercased() == "png" }
        let map = colorMap
        let filter = smoothFilter, size = smoothSize
        let b = black, w = white, st = stretch, inv = invert, hist = stretch == .histeq ? stats?.histogram : nil
        imageQueue.async {
            let image = wantsPNG ? Render.image(Smooth.apply(shown, filter: filter, size: size), width: f.width, height: f.height,
                                                black: b, white: w, stretch: st, invert: inv, histogram: hist, map: map) : nil
            for target in targets {
                do {
                    if target.pathExtension.lowercased() == "png" {
                        try Self.writePNG(image, to: target)
                    } else {
                        try FITS.write(f, to: target, meta: meta)
                    }
                    Task { @MainActor in self.lastSaved = target; self.note("Saved \(target.lastPathComponent).") }
                } catch {
                    Task { @MainActor in self.note("Save failed: \(error.localizedDescription)", error: true) }
                }
            }
        }
    }

    nonisolated private static func writePNG(_ image: CGImage?, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let image, let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
    }

    func saveAs() {
        guard let f = rawFrame else { return }
        let panel = NSSavePanel()
        let name = fileName(for: f)
        panel.nameFieldStringValue = saveFormat == .png ? (name as NSString).deletingPathExtension + ".png" : name
        panel.directoryURL = folder(for: f)
        panel.allowedContentTypes = ["fits", "png"].compactMap { .init(filenameExtension: $0) }
        panel.allowsOtherFileTypes = false
        panel.message = "End the name in .fits for the data or .png for the image as displayed."
        if panel.runModal() == .OK, let url = panel.url { save(f, to: url) }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = saveFolder
        panel.prompt = "Use Folder"
        if panel.runModal() == .OK, let url = panel.url { saveFolder = url }
    }

    func openFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["fits", "fit", "fts"].compactMap { .init(filenameExtension: $0) }
        panel.directoryURL = lastSaved?.deletingLastPathComponent() ?? saveFolder
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(url)
    }

    func open(_ url: URL) {
        do {
            let r = try FITS.read(url)
            func num(_ k: String) -> Double? { r.header[k].flatMap { Double($0) }.flatMap { $0.isFinite ? $0 : nil } }
            func int(_ k: String, _ d: Int) -> Int { num(k).flatMap { Int(exactly: $0.rounded()) } ?? d }
            func text(_ k: String) -> String? {
                r.header[k].map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "' ")) }.flatMap { $0.isEmpty ? nil : $0 }
            }
            var f = Frame(pixels: r.pixels, width: r.width, height: r.height,
                          x: max(0, int("XORGSUBF", 0)), y: max(0, int("YORGSUBF", 0)),
                          binX: max(1, int("XBINNING", 1)), binY: max(1, int("YBINNING", 1)))
            f.exposure = num("EXPTIME") ?? num("EXPOSURE") ?? 0
            f.temperature = num("CCD-TEMP")
            f.setpoint = num("SET-TEMP")
            if let d = r.header["DATE-OBS"].flatMap(FITS.date) { f.start = d }
            // Keep the camera's name and pixel size, so a file saved again carries them.
            f.camera.model = text("INSTRUME") ?? ""
            f.camera.serial = text("CAMSER") ?? ""
            f.camera.pixelX = (num("XPIXSZ") ?? 0) / Double(f.binX)
            f.camera.pixelY = (num("YPIXSZ") ?? num("XPIXSZ") ?? 0) / Double(f.binY)
            filePixelMicrons = num("XPIXSZ").map { $0 / Double(f.binX) }
            if let k = r.header["IMAGETYP"]?.trimmingCharacters(in: CharacterSet(charactersIn: "' ")).lowercased(),
               let kind = FrameKind(rawValue: k) { f.kind = kind }
            show(f)
            sourceName = url.lastPathComponent
            note("Opened \(url.lastPathComponent)\(r.header["RESCALED"] == nil ? "" : ", with the values rescaled to 0–65535").")
        } catch {
            note("Open failed: \(error.localizedDescription)", error: true)
        }
    }
}
