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

/// A tab's saved settings. Each camera keeps its own, so two tabs never write to the same keys; a camera
/// is known by its driver and serial number.
struct Prefs: @unchecked Sendable {
    let prefix: String
    private let d = UserDefaults.standard
    init(_ key: String) { prefix = "cam." + key + "." }
    func set(_ v: Any?, forKey k: String) { d.set(v, forKey: prefix + k) }
    func object(forKey k: String) -> Any? { d.object(forKey: prefix + k) }
    func string(forKey k: String) -> String? { d.string(forKey: prefix + k) }
    func data(forKey k: String) -> Data? { d.data(forKey: prefix + k) }
}

/// What a tab's status dot shows.
enum TabStatus { case idle, running, error, disconnected }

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
    let image: CGImage                 // the frame, stretched, at 1/level of its size
    let width: Int, height: Int        // the frame's size in pixels, not the image's
    var level = 1                      // 1, 2, 4, 8 or 16: the image is the average of level × level blocks
}


/// The app state. Camera calls run on one serial queue; image work runs on a second queue; the results
/// come back to the main actor, which owns every published value.
@MainActor
final class CameraModel: ObservableObject {
    // Camera
    /// The camera this tab belongs to: nil for the simulator.
    private(set) var device: DeviceInfo?
    let id = UUID()
    let tabKey: String
    @Published private(set) var title: String
    @Published private(set) var connected = false { didSet { updateAwake() } }
    @Published private(set) var busy = false
    /// The connection dropped (the camera was unplugged or stopped answering); the tab keeps its place and
    /// reattaches when the same camera appears again.
    @Published private(set) var lost = false
    @Published private(set) var lastError = false
    @Published private(set) var props: CameraProperties?
    @Published private(set) var cooling: CoolingInfo? { didSet { updateAwake() } }
    @Published var setpoint: Double { didSet { defaults.set(setpoint, forKey: "setpoint") } }
    @Published private(set) var gain: GainState?
    @Published var gainMode: GainMode = .custom
    @Published var customGain = 0
    @Published var customOffset = 0
    @Published private(set) var speed: ReadoutSpeed?
    @Published private(set) var caps: Capabilities?
    @Published private(set) var advanced: AdvancedState?
    @Published var coolerPower = 50
    /// What starts each exposure, kept for each camera. Cameras without a trigger input stay on Software.
    @Published var trigger = TriggerSetup() { didSet { saveTrigger() } }
    @Published private(set) var bitDepth = 16
    /// The camera's I/O lines as last read; nil when it has none.
    @Published private(set) var gpio: GpioState?
    @Published var triggerOutput = TriggerOutput()
    /// The exposure output line of a GenICam camera, kept for each camera.
    @Published var strobe = StrobeSetup()
    // Chameleon (Aravis) cameras
    @Published private(set) var chamCaps: ChameleonCaps?
    /// The settings the camera holds, as read back. Edits go through `setChameleon`.
    @Published private(set) var cham = CameraSettings()
    @Published private(set) var deviceTemp: Double?
    /// Frames per second over the last second or two of a stream, as measured here.
    private(set) var fps: Double? { get { rateState.fps } set { rateState.fps = newValue } }
    private(set) var dropped: Int { get { rateState.dropped } set { rateState.dropped = newValue } }               // frames the camera lost in this stream
    /// Binning for cameras that bin in hardware (the Chameleon); the Atik cameras bin only in software.
    @Published var bin = 1 { didSet { defaults.set(bin, forKey: "bin") } }

    // Exposure
    /// The shortest exposure: Atik's stated minimum for the Apx26, the camera's own bound for a Chameleon.
    var minExposure: Double { chamCaps.map { max($0.exposureMin, 1e-5) } ?? caps?.zwo.map { $0.exposureMin } ?? caps?.moravian.map { $0.exposureMin } ?? 0.001 }
    var maxExposure: Double { chamCaps?.exposureMax ?? caps?.zwo?.exposureMax ?? caps?.moravian?.exposureMax ?? 3600 }
    /// Cameras that bin in the sensor or the SDK (Chameleon, ZWO); the Atik cameras bin only in software.
    /// The target temperatures the cooler takes: the ZWO SDK's range for the camera, else a sane range for an Atik.
    var setpointRange: ClosedRange<Double> {
        if let z = caps?.zwo { return Double(z.targetMin)...Double(z.targetMax) }
        return -50...30
    }
    var maxBin: Int { chamCaps?.maxBin ?? caps?.zwo?.maxBin ?? caps?.moravian?.maxBin ?? props?.maxBin ?? 1 }
    /// The binnings offered: the ZWO's own list, else 1× to 4×, then 6× and 8× where the camera goes that far.
    var binOptions: [Int] {
        if let z = caps?.zwo, !z.bins.isEmpty { return Array(Set(z.bins)).sorted() }
        return [1, 2, 3, 4, 6, 8].filter { $0 <= maxBin }
    }
    /// Cameras whose exposure time is a field in ms or s with a log slider.
    var wideExposure: Bool { chamCaps != nil || caps?.zwo != nil || caps?.moravian != nil }
    @Published var exposure: Double {
        didSet {
            defaults.set(exposure, forKey: "exposure")
            if running, liveActive, exposure != oldValue { setLiveExposure() }
        }
    }
    /// Light, dark, bias or flat, kept for each camera. A bias runs at the camera's shortest exposure; the time set
    /// by the user is kept and comes back when the type changes.
    @Published var frameType: FrameKind { didSet { defaults.set(frameType.rawValue, forKey: "frameType") } }
    /// The time each frame is exposed for: the camera's minimum for a bias, else the time set, at least the minimum.
    var effectiveExposure: Double { frameType == .bias ? minExposure : max(exposure, minExposure) }
    /// A dark or bias on a camera without a shutter needs the lens capped.
    var needsCap: Bool { frameType.closed && props?.hasShutter != true }
    @Published var useSubframe = false
    @Published var subframe = Subframe(x: 0, y: 0, width: 1024, height: 1024)
    @Published var count = 1
    @Published var interval = 0.0
    @Published private(set) var running = false { didSet { updateAwake() } }
    @Published private(set) var looping = false
    // Per-frame values live in small observable objects (LiveState.swift); the model forwards to them unpublished.
    let progressState = ProgressState(), rateState = RateState(), statsState = StatsState()
    private(set) var progress: ExposureProgress { get { progressState.progress } set { progressState.progress = newValue } }
    @Published private(set) var frameNumber = 0           // frames taken this session
    @Published private(set) var sequenceDone = 0
    @Published private(set) var sequenceTotal = 0
    private(set) var exposureStarted: Date? { get { progressState.exposureStarted } set { progressState.exposureStarted = newValue } }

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
    let bgTracker = BackgroundTracker()
    @Published private(set) var display: DisplayImage?
    private(set) var stats: Stats? { get { statsState.stats } set { statsState.stats = newValue } }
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
    private(set) var boxStats: Stats? { get { statsState.boxStats } set { statsState.boxStats = newValue } }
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
    @Published var autosave: Bool {
        didSet {
            defaults.set(autosave, forKey: "autosave")
            guard autosave else { return }
            if autosaveBroken { autosaveBytes = 0 }       // after a stop, the size limit counts afresh
            autosaveBroken = false
            saveProblem = nil
        }
    }
    /// Why frames are not reaching the disk. Stays in the status bar, the tab and the Save file panel until autosave
    /// is switched on again, a new run starts, or the user dismisses it.
    @Published private(set) var saveProblem: String?
    func dismissSaveProblem() { saveProblem = nil }
    @Published var saveFormat: SaveFormat { didSet { defaults.set(saveFormat.rawValue, forKey: "saveFormat") } }
    @Published var saveFolder: URL { didSet { defaults.set(saveFolder.path, forKey: "saveFolder"); refreshDiskFree() } }
    /// Autosave stops after writing this much in one run (Expose or Loop), so a loop left running cannot fill the disk.
    @Published var autosaveLimitGB: Int { didSet { defaults.set(autosaveLimitGB, forKey: "autosaveLimitGB") } }
    static let autosaveLimits = [5, 20, 100, 500]
    @Published private(set) var autosaveBytes: Int64 = 0  // written by autosave in this run
    @Published private(set) var diskFree: Int64?          // bytes free on the volume of the save folder
    @Published var nightFolders: Bool { didSet { defaults.set(nightFolders, forKey: "nightFolders") } }
    @Published var prefix: String { didSet { defaults.set(prefix, forKey: "prefix") } }
    @Published var object: String { didSet { defaults.set(object, forKey: "object") } }
    @Published var telescope: String { didSet { defaults.set(telescope, forKey: "telescope") } }
    @Published var filterName: String { didSet { defaults.set(filterName, forKey: "filter") } }
    /// Focal length in millimeters; 0 when not set.
    @Published var focalLength: Double { didSet { defaults.set(focalLength, forKey: "focalLength") } }
    private var openedID = ""                             // marks the opened file, for SaveNames
    @Published private(set) var lastSaved: URL?

    @Published private(set) var log: [LogLine] = []

    private let defaults: Prefs
    private let cameraQueue: DispatchQueue            // every call into this camera runs here, and only here
    private let imageQueue: DispatchQueue
    nonisolated private let holder = CameraHolder()
    /// The open camera. Read only on cameraQueue. Main never calls into it, except `cancel()` through `holder`.
    nonisolated private var camera: CameraBackend? { holder.camera }
    private var closed = false                            // the tab was closed: no connect, no timers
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
    private let processQueue: DispatchQueue
    private var rawSerial = 0                             // counts raw frames handed to show()
    private var shownRawSerial = 0                        // the raw frame the shown frame came from
    private var processing = false
    private var processPending = false
    private var autosaveInFlight = 0                      // files queued or writing; at most `maxAutosaves` of each format
    private var autosaveSkipped = 0                       // frames skipped this run because the disk fell behind
    private var autosaveBroken = false                    // a write failed; autosave stays off until switched on again
    private static let maxAutosaves = 2
    private var autosavePending: Int64 = 0                // estimated bytes of autosaves queued or writing

    /// Every save, by hand or automatic, leaves at least this much free on the disk: 10 GB or 5% of the volume,
    /// whichever is larger.
    nonisolated static func reserve(capacity: Int64) -> Int64 { max(10_000_000_000, capacity / 20) }

    /// Free and total bytes on the volume that holds `url` (or its nearest existing parent).
    nonisolated static func volumeSpace(_ url: URL) -> (free: Int64, total: Int64)? {
        var u = url
        while !FileManager.default.fileExists(atPath: u.path), u.pathComponents.count > 1 { u.deleteLastPathComponent() }
        guard let v = try? u.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey, .volumeTotalCapacityKey]),
              let total = v.volumeTotalCapacity else { return nil }
        // macOS gives the first figure, which counts space it can purge, only for APFS. On exFAT, HFS+ and network
        // volumes it is 0 or missing, and the plain figure is the right one.
        let important = v.volumeAvailableCapacityForImportantUsage ?? 0, plain = v.volumeAvailableCapacity.map(Int64.init)
        guard important > 0 || plain != nil else { return nil }
        return (max(important, plain ?? 0), Int64(total))
    }

    func refreshDiskFree() {
        let url = saveFolder
        imageQueue.async { let f = Self.volumeSpace(url)?.free; Task { @MainActor in self.diskFree = f } }
    }

    /// The bytes a save of `f` will write, a little on the high side: 16-bit FITS, and an 8-bit RGB PNG before compression.
    private func estimatedBytes(_ f: Frame, _ format: SaveFormat) -> Int64 {
        let n = Int64(f.width) * Int64(f.height)
        return (format.writesFITS ? 2 * n + 17_280 : 0) + (format.writesPNG ? 3 * n : 0)
    }

    private func stopAutosave(_ message: String) {
        guard !autosaveBroken else { return }
        autosave = false
        autosaveBroken = true
        saveProblem = message
        note(message, error: true)
    }

    /// Counts a frame that autosave had to skip. The warning appears at the first one and is brought up to date at
    /// most every 2 s, since each change redraws the window.
    private func countSkipped() {
        autosaveSkipped += 1
        guard !autosaveBroken, Date().timeIntervalSince(skipShownAt) > 2 else { return }
        skipShownAt = Date()
        saveProblem = Self.skippedText(autosaveSkipped)
    }
    private var skipShownAt = Date.distantPast
    private static func skippedText(_ n: Int) -> String {
        "Autosave skipped \(n) \(n == 1 ? "frame" : "frames") in this run: the disk could not keep up with the camera."
    }
    private var adoptHooks: [Int: (Stats) -> Void] = [:]  // run when the frame with this serial reaches the screen
    private var pngWaiting: [Int: Frame] = [:]            // autosaved frames whose PNG waits for the frame to reach the screen
    /// True while the background of a frame is being measured.
    @Published private(set) var processingBackground = false
    private var exposureSettings: (kind: FrameKind, exposure: Double, bin: Int, sub: Subframe?)?

    /// A tab for a camera, or for the simulator when `device` is nil. `key` names the tab's saved settings.
    init(device: DeviceInfo?, key: String, title: String, scene: SimSceneKind? = nil) {
        self.device = device
        self.tabKey = key
        self.title = title
        let d = Prefs(key)
        defaults = d
        cameraQueue = DispatchQueue(label: "astro.camera." + key, qos: .userInitiated)
        imageQueue = DispatchQueue(label: "astro.image." + key, qos: .userInitiated)
        processQueue = DispatchQueue(label: "astro.background." + key, qos: .userInitiated)
        UserDefaults.standard.set(true, forKey: "panel.Cooling")        // the cooling section opens at every launch
        setpoint = d.object(forKey: "setpoint") as? Double ?? -10
        exposure = max(d.object(forKey: "exposure") as? Double ?? (device?.driver == .aravis ? 0.02 : device?.driver == .zwo ? 0.1 : 1), 1e-5)
        bin = (d.object(forKey: "bin") as? NSNumber)?.intValue ?? 1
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
        var sc = d.data(forKey: "simScene").flatMap { try? JSONDecoder().decode(SimScene.self, from: $0) } ?? SimScene()
        if let scene { sc.kind = scene }
        simScene = sc
        plateScale = d.object(forKey: "plateScale") as? Double ?? 0
        autosave = d.object(forKey: "autosave") as? Bool ?? false
        saveFormat = d.string(forKey: "saveFormat").flatMap(SaveFormat.init) ?? .fits
        nightFolders = d.object(forKey: "nightFolders") as? Bool ?? true
        prefix = d.string(forKey: "prefix") ?? ""
        object = d.string(forKey: "object") ?? ""
        telescope = d.string(forKey: "telescope") ?? ""
        filterName = d.string(forKey: "filter") ?? ""
        focalLength = max(0, (d.object(forKey: "focalLength") as? NSNumber)?.doubleValue ?? 0)
        frameType = d.string(forKey: "frameType").flatMap { FrameKind(rawValue: $0) } ?? .light
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Astrocam")
        saveFolder = d.string(forKey: "saveFolder").map { URL(fileURLWithPath: $0) } ?? docs
        autosaveLimitGB = d.object(forKey: "autosaveLimitGB") as? Int ?? 20
        refreshDiskFree()
    }

    // MARK: - Log

    /// An error shown over the image for a few seconds; the log keeps it.
    @Published private(set) var banner: String?
    private var bannerToken = 0
    /// Why the last Connect failed, shown under the button.
    @Published private(set) var connectError: String?
    /// True once the user has clicked a star: the hint at the left of the status bar goes away for good.
    @Published private(set) var hintSeen = UserDefaults.standard.bool(forKey: "hintSeen")

    func note(_ text: String, error: Bool = false) {
        log.append(LogLine(time: Date(), text: text, error: error))
        if log.count > 400 { log.removeFirst(log.count - 400) }
        if error {
            banner = text
            bannerToken += 1
            let token = bannerToken
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { MainActor.assumeIsolated { if self.bannerToken == token { self.banner = nil } } }
        }
    }

    func dismissBanner() { banner = nil }

    /// Hook for the snapshot checks: shows a test error the way a camera error appears.
    func injectError(_ text: String) { note(text, error: true) }

    // MARK: - Connection

    var status: TabStatus {
        if lost || !connected { return .disconnected }
        if lastError && !running { return .error }
        return running ? .running : .idle
    }

    /// The driver this tab's camera uses.
    var driver: CameraDriver { device?.driver ?? .sim }

    /// True when the camera dropped out and it is time for the next try at taking it back.
    var wantsReattach: Bool { lost && !busy && !closed && Date() >= nextReattach }
    private var reattachFailures = 0
    private var nextReattach = Date.distantPast

    /// Holds off idle sleep and App Nap while the camera exposes or its cooler runs, so an unattended run is never
    /// cut short and a warm-up ramp, which advances only while the app polls, goes on. The display may still sleep.
    private var awake: NSObjectProtocol?
    private func updateAwake() {
        let want = !closed && (running || (connected && cooling?.on == true))
        if want, awake == nil {
            awake = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Astrocam: \(title) is exposing or cooling")
        } else if !want, let a = awake {
            ProcessInfo.processInfo.endActivity(a)
            awake = nil
        }
    }

    /// Opens the camera this tab belongs to (or the simulator).
    /// `fresh` is the camera's entry from the latest scan, so a reconnect never uses a stale driver index.
    func connect(with fresh: DeviceInfo? = nil) {
        guard !connected, !busy, !closed else { return }
        if let fresh, fresh.id == device?.id { device = fresh }
        busy = true
        let reattaching = lost
        lost = false
        lastError = false
        connectError = nil
        let scene = simScene, dev = device, prefs = defaults
        cameraQueue.async {
            do {
                let cam: CameraBackend
                if let dev { cam = try Devices.open(dev) } else { try SimulatedCamera.checkRefusal(); let sim = SimulatedCamera(); sim.scene = scene; cam = sim }
                // The tab was closed while the camera opened: close it again at once. Otherwise cancel() can reach it.
                guard self.holder.install(cam) else { Devices.close(cam); return }
                if let sim = cam as? SimulatedCamera, !sim.simulateOpen() { _ = self.holder.take(); Devices.close(cam); return }
                let g = try? cam.gainState()
                let s = try? cam.readoutSpeed()
                let c = try? cam.cooling()
                let caps = cam.capabilities()
                let adv = cam.advanced()
                var applied: CameraSettings?
                var settingsError: String?
                if let k = caps.chameleon, let held = try? cam.settings() {
                    // Saved settings, kept inside what the camera accepts; the pixel format is Mono16 on the first run.
                    var want = held
                    let d = self.defaults
                    if let v = d.object(forKey: "ch.gain") as? Double { want.gain = v }
                    want.pixelFormat = d.string(forKey: "ch.format") ?? (k.pixelFormats.contains("Mono16") ? "Mono16" : held.pixelFormat)
                    if !k.pixelFormats.contains(want.pixelFormat) { want.pixelFormat = k.pixelFormats.last ?? held.pixelFormat }
                    if let v = d.object(forKey: "ch.black") as? Double { want.blackLevel = v }
                    want.frameRate = d.object(forKey: "ch.rate") as? Double ?? 0
                    want.reverseX = d.object(forKey: "ch.mirrorX") as? Bool ?? false
                    want.reverseY = d.object(forKey: "ch.mirrorY") as? Bool ?? false
                    want.binSum = d.object(forKey: "ch.binSum") as? Bool ?? false
                    if let v = d.object(forKey: "ch.gamma") as? Double, k.hasGamma { want.gamma = v }
                    if k.maxDecimation > 1, let v = d.object(forKey: "ch.decimation") as? Int { want.decimation = min(max(v, 1), k.maxDecimation) }
                    if k.hasLUT, let v = d.object(forKey: "ch.lut") as? Bool { want.lutEnabled = v }
                    do { applied = try cam.apply(want) } catch {
                        applied = (try? cam.settings()) ?? nil
                        settingsError = error.localizedDescription
                    }
                }
                if caps.zwo != nil, let d = self.defaults.object(forKey: "zwo.gain") as? Int, let o = self.defaults.object(forKey: "zwo.offset") as? Int {
                    try? cam.setGain(d, offset: o)       // a ZWO camera forgets its gain when it loses power
                }
                if let k = caps.zwo {
                    // The other ZWO settings come back as they were left, each only where the camera has it.
                    let d = prefs
                    var saved: [AdvancedSetting] = []
                    if k.hasBandwidth, let v = d.object(forKey: "zwo.bandwidth") as? Int { saved.append(.zwoBandwidth(min(max(v, k.bandwidthMin ?? v), k.bandwidthMax ?? v))) }
                    if k.hasHighSpeed, let v = d.object(forKey: "zwo.highSpeed") as? Bool { saved.append(.zwoHighSpeed(v)) }
                    if k.hasHardwareBin, let v = d.object(forKey: "zwo.hardwareBin") as? Bool { saved.append(.zwoHardwareBin(v)) }
                    if k.hasFlip, let v = d.object(forKey: "zwo.flip") as? Int, (0...3).contains(v) { saved.append(.zwoFlip(v)) }
                    if k.hasAntiDew, let v = d.object(forKey: "zwo.antiDew") as? Bool { saved.append(.zwoAntiDew(v)) }
                    for s in saved { try? cam.set(s) }
                }
                // Pixel depth, trigger output and the other ZWO controls come back as they were left.
                var depth = 16
                if let b = prefs.object(forKey: "bitDepth") as? Int, caps.bitDepths.contains(b), (try? cam.setBitDepth(b)) != nil { depth = b }
                if let k = caps.zwo {
                    for c in k.controls where !c.isAction {
                        if let v = prefs.object(forKey: "zwo.ctl.\(c.type)") as? Int { try? cam.set(.zwoControl(c.type, v)) }
                    }
                }
                // A GenICam camera's listed features and its output line come back as they were left.
                var strobeSaved = StrobeSetup()
                if let k = caps.strobe {
                    strobeSaved = Self.loadStrobe(prefs).clamped(k)
                    if strobeSaved.enabled { try? cam.setStrobe(strobeSaved) }
                }
                if caps.chameleon != nil {
                    for f in adv.features where f.remember {
                        switch (f.kind, prefs.object(forKey: "feat.\(f.id)")) {
                        case (.toggle, let v as Bool): try? cam.set(.feature(f.id, .flag(v)))
                        case (.integer, let v as Double), (.real, let v as Double): try? cam.set(.feature(f.id, .number(v)))
                        case (.choice(let e), let v as String) where e.contains(v): try? cam.set(.feature(f.id, .text(v)))
                        default: break
                        }
                    }
                }
                let advNow = caps.zwo != nil || caps.chameleon != nil ? cam.advanced() : adv
                var out = TriggerOutput()
                if caps.trigger?.output == true {
                    out = Self.loadTriggerOutput(prefs)
                    if out.duration > 0 { try? cam.setTriggerOutput(out) }
                }
                let io = try? cam.gpioState()
                let g2 = caps.zwo != nil ? try? cam.gainState() : g
                let temp = cam.deviceTemperature()
                let p = cam.properties, failedSetting = settingsError
                Task { @MainActor in
                    guard !self.closed else { return }
                    self.busy = false
                    self.reattachFailures = 0
                    self.connected = true
                    self.props = p
                    self.setGainState(g2 ?? g)
                    self.speed = s
                    if s == .fast { self.setSpeed(.powerSave) }   // Fast would leave exposures waiting forever
                    self.cooling = c
                    self.caps = caps
                    self.advanced = advNow
                    self.strobe = strobeSaved
                    self.chamCaps = caps.chameleon
                    self.bitDepth = depth
                    self.triggerOutput = out
                    self.gpio = io ?? nil
                    if let tc = caps.trigger { self.trigger = tc.clamped(Self.loadTrigger(prefs)) } else { self.trigger = TriggerSetup() }
                    if let applied { self.cham = applied }
                    if let e = failedSetting { self.note("Some saved settings did not go back to the camera: \(e). Check the gain and pixel format.", error: true) }
                    self.deviceTemp = temp
                    if let k = caps.chameleon {
                        self.exposure = min(max(self.exposure, k.exposureMin), k.exposureMax)
                        self.bin = min(max(self.bin, 1), k.maxBin)
                        if !p.superSpeed {
                            self.note("The camera is on a \(p.linkSpeed) USB link, not SuperSpeed. Use a USB 3 cable and port: the frame rate is limited to a fraction of the camera's maximum.", error: true)
                        }
                    }
                    if let k = caps.zwo {
                        self.exposure = min(max(self.exposure, k.exposureMin), k.exposureMax)
                        self.bin = min(max(self.bin, 1), k.maxBin)
                        if !p.superSpeed { self.note("The camera is on a \(p.linkSpeed) link, not SuperSpeed. Use a USB 3 cable and port.", error: true) }
                    }
                    if let k = caps.moravian {
                        self.exposure = min(max(self.exposure, k.exposureMin), k.exposureMax)
                        self.bin = min(max(self.bin, 1), k.maxBin)
                    }
                    if let c, c.on { self.note("Cooler is already on.") }
                    if self.subframe.width > p.width || self.subframe.height > p.height ||
                       (self.subframe.x == 0 && self.subframe.y == 0 && self.subframe.width == 1024 && self.subframe.height == 1024) {
                        let w = min(1024, p.width), h = min(1024, p.height)
                        self.subframe = Subframe(x: (p.width - w) / 2, y: (p.height - h) / 2, width: w, height: h)
                    }
                    self.title = Self.shortTitle(p, fallback: self.title)
                    self.note("Connected to \(p.model), \(p.width) × \(p.height).")
                    self.startStatusTimer()
                }
            } catch {
                Task { @MainActor in
                    guard !self.closed else { return }
                    self.busy = false
                    self.lastError = true
                    let detail = error.localizedDescription
                    if reattaching {
                        // A camera just plugged in can refuse the first tries. The scan keeps trying, each time after a
                        // longer wait (2 s to 1 min); only the first failure goes to the log.
                        self.reattachFailures += 1
                        self.nextReattach = Date().addingTimeInterval(min(60, pow(2, Double(self.reattachFailures))))
                        self.lost = true
                        self.connectError = "Could not reconnect yet: \(detail)\(detail.hasSuffix(".") ? "" : ".") The app keeps trying while the camera is plugged in."
                        if self.reattachFailures == 1, let e = self.connectError { self.note(e, error: true) }
                        return
                    }
                    let msg = "Could not connect: \(detail)\(detail.hasSuffix(".") ? "" : ".") Quit other camera programs, check the cable and try Connect again."
                    self.connectError = msg
                    self.note(msg, error: true)
                }
            }
        }
    }

    /// A tab title: the model without its family prefix, and the end of the serial number.
    static func shortTitle(_ p: CameraProperties, fallback: String) -> String {
        if p.driver == .sim { return fallback }
        var m = p.model.replacingOccurrences(of: "Chameleon3 ", with: "").replacingOccurrences(of: "Atik ", with: "").replacingOccurrences(of: "ZWO ", with: "")
        if m.isEmpty { m = fallback }
        let sn = p.serial.count > 6 ? "…" + p.serial.suffix(6) : p.serial
        return sn.isEmpty ? m : "\(m) · \(sn)"
    }

    /// Set by `Sessions`: asks about a running exposure or cooler, then disconnects.
    var askDisconnect: (() -> Void)?

    func disconnect(warm: Bool = false) {
        guard connected else { return }
        stop()
        releaseCamera(warm: warm)
        note("Disconnected.")
    }

    private func releaseCamera(warm: Bool = false) {
        statusTimer?.invalidate(); statusTimer = nil
        statusFailures = 0
        connected = false
        props = nil; cooling = nil; gain = nil; speed = nil; caps = nil; advanced = nil; chamCaps = nil
        deviceTemp = nil; fps = nil
        let cam = holder.take().map(CameraRef.init)
        cam?.cam.cancel()
        cameraQueue.async { if let cam { Self.teardown(cam.cam, warm: warm) } }
    }

    /// Ends whatever the camera does and closes it. Runs on the camera queue.
    nonisolated private static func teardown(_ cam: CameraBackend, warm: Bool) {
        cam.stopLive()
        cam.abort()
        if warm {
            // The ZWO ramp advances only while the app polls, so closing would strand it: switch the cooler off at once.
            if let z = cam as? ZWOCamera { try? z.forceCoolerOff() } else { try? cam.warmUp() }
        }
        Devices.close(cam)
    }

    /// The camera stopped answering or was unplugged: the tab stays, marked disconnected, and takes the camera
    /// back when it reappears.
    func markLost(_ why: String) {
        guard connected, !lost else { return }
        if running { stop() }
        lost = true
        reattachFailures = 0; nextReattach = .distantPast
        releaseCamera()
        note("\(why) Plug it in again and the tab reconnects.", error: true)
    }

    /// Stops every timer and closes the camera, as a tab is closed or the app quits. Returns at once: the camera
    /// is told to cancel whatever blocks, then closes on its own queue. The first group finishes when the camera is
    /// closed, the second when every frame handed to autosave is on disk.
    @discardableResult
    func shutdown(warm: Bool) -> (camera: DispatchGroup, saves: DispatchGroup) {
        // Frames whose PNG waits for the screen are written now, from the raw data.
        for k in pngWaiting.keys.sorted() {
            if let g = pngWaiting.removeValue(forKey: k) { save(g, only: .png, auto: true, last: true) }
        }
        let saves = DispatchGroup()
        saves.enter()
        imageQueue.async { saves.leave() }                // the queue is serial: every save is ahead of this
        closed = true
        holder.markClosed()
        statusTimer?.invalidate()
        pollTimer?.invalidate()
        nextFrameWork?.cancel()
        runID += 1
        let cam = holder.take().map(CameraRef.init)
        cam?.cam.cancel()
        let group = DispatchGroup()
        group.enter()
        cameraQueue.async {
            if let cam { Self.teardown(cam.cam, warm: warm) }
            group.leave()
        }
        connected = false
        running = false
        return (group, saves)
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
        statusTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshStatus() }
        }
        if let t = statusTimer { RunLoop.main.add(t, forMode: .common) }      // keeps going while a menu or dialog is open
        refreshStatus()
    }

    private var statusFailures = 0

    func refreshStatus() {
        guard connected else { return }
        refreshGpio()
        cameraQueue.async {
            guard let cam = self.camera else { return }
            let driver = cam.properties.driver
            if driver == .aravis {
                // While another camera of this make connects or closes, skip this reading: waiting would hold up this
                // camera's frames, which come through the same queue.
                guard let (alive, t) = DriverLock.tryLock(driver, { () -> (Bool, Double?) in
                    let a = cam.isAlive()
                    return (a, a ? cam.deviceTemperature() : nil)
                }) else { return }
                let warnings = cam.takeWarnings()
                let lost = cam.droppedFrames
                Task { @MainActor in
                    guard self.connected else { return }
                    if self.dropped != lost { self.dropped = lost }
                    for w in warnings { self.note("Camera: \(w)", error: true) }
                    if alive { self.statusFailures = 0; self.deviceTemp = t } else {
                        self.statusFailures += 1
                        if self.statusFailures >= 2 { self.markLost("The camera stopped answering.") }
                    }
                }
                return
            }
            guard let result = DriverLock.tryLock(driver, { Result { () -> CoolingInfo in
                var c = try cam.cooling()
                if c.on, c.setpoint == nil { c.setpoint = (cam as? ZWOCamera)?.appliedSetpoint }
                return c
            } }) else { return }
            let lost = cam.droppedFrames, warnings = cam.takeWarnings()
            Task { @MainActor in
                if self.dropped != lost { self.dropped = lost }
                for w in warnings { self.note("Camera: \(w)", error: true) }
                switch result {
                case .success(let c):
                    self.statusFailures = 0
                    self.cooling = c
                case .failure(let e):
                    self.statusFailures += 1
                    if self.statusFailures == 3 {
                        self.note("Reading the camera status: \(e.localizedDescription). The camera is not answering. Check the USB cable and 12 V supply.", error: true)
                        if !self.isSimulated { self.markLost("The camera stopped answering.") }
                    }
                }
            }
        }
    }

    func startCooling() {
        let sp = min(max(setpoint, setpointRange.lowerBound), setpointRange.upperBound)
        // A camera clamps and rounds the target; the field and the note show what it holds.
        cameraQueue.async {
            guard let cam = self.camera else { return }
            do {
                try cam.setCooling(sp)
                let applied = (cam as? ZWOCamera)?.appliedSetpoint ?? (try? cam.cooling().setpoint) ?? sp
                Task { @MainActor in
                    if applied != self.setpoint { self.setpoint = applied }
                    self.note(String(format: "Cooling to %.1f °C.", applied)); self.refreshStatus()
                }
            } catch {
                Task { @MainActor in self.note("Starting the cooler: \(error.localizedDescription). Check the 12 V supply and try Cool again.", error: true) }
            }
        }
    }

    func warmUp() {
        onCamera("Warm up", { try $0.warmUp() }) { self.note(self.driver == .zwo ? "Warming up by 5 °C per minute, then the cooler switches off. Keep the app open and the camera powered until the cooler reads off." : "Warming up: the cooler ramps down and then switches off."); self.refreshStatus() }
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
                if cam.properties.driver == .zwo, let a = g?.active { self.defaults.set(a.gain, forKey: "zwo.gain"); self.defaults.set(a.offset, forKey: "zwo.offset") }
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

    // MARK: - Chameleon settings

    private var chamApplyPending = false

    /// Changes the Chameleon's gain, black level, pixel format, frame-rate limit, mirroring or binning mode. Edits
    /// that arrive together (a slider drag) go to the camera as one call, and the camera's rounded values come back.
    func setChameleon(_ edit: (inout CameraSettings) -> Void) {
        edit(&cham)
        let d = defaults
        d.set(cham.gain, forKey: "ch.gain"); d.set(cham.pixelFormat, forKey: "ch.format"); d.set(cham.blackLevel, forKey: "ch.black")
        d.set(cham.frameRate, forKey: "ch.rate"); d.set(cham.reverseX, forKey: "ch.mirrorX"); d.set(cham.reverseY, forKey: "ch.mirrorY")
        d.set(cham.binSum, forKey: "ch.binSum"); d.set(cham.gamma, forKey: "ch.gamma")
        d.set(cham.decimation, forKey: "ch.decimation"); d.set(cham.lutEnabled, forKey: "ch.lut")
        guard !chamApplyPending else { return }
        chamApplyPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            self.chamApplyPending = false
            let want = self.cham
            self.cameraQueue.async {
                guard let cam = self.camera else { return }
                do {
                    let back = try cam.apply(want)
                    Task { @MainActor in self.cham = back }
                } catch {
                    // Show what the camera holds, since part of the change may have gone through.
                    let held = try? cam.settings()
                    Task { @MainActor in
                        if let held { self.cham = held }
                        self.note("Camera setting: \(error.localizedDescription)", error: true)
                    }
                }
            }
        }
    }

    /// The exposure the wait for the next live frame allows for.
    private var liveWait = 0.0

    /// A new exposure time during a live stream.
    private func setLiveExposure() {
        let e = exposure, old = exposureSettings?.exposure ?? e
        exposureSettings?.exposure = e
        // A frame already under way may still have the old time, and one more may be dropped after the change.
        liveWait = 2 * max(old, e)
        onCamera("Exposure", { _ = try $0.setLiveExposure(e) })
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
                Task { @MainActor in
                    self.rememberZWO(setting)
                    self.advanced = a; self.note(description + "."); self.refreshStatus() }
            } catch {
                Task { @MainActor in self.note("\(description): \(error.localizedDescription)", error: true); self.refreshAdvanced() }
            }
        }
    }

    /// Saves a ZWO setting for this camera, so connecting sends it again; the camera forgets it at power-off.
    private func rememberZWO(_ s: AdvancedSetting) {
        switch s {
        case .zwoBandwidth(let v): defaults.set(v, forKey: "zwo.bandwidth")
        case .zwoHighSpeed(let v): defaults.set(v, forKey: "zwo.highSpeed")
        case .zwoHardwareBin(let v): defaults.set(v, forKey: "zwo.hardwareBin")
        case .zwoFlip(let v): defaults.set(v, forKey: "zwo.flip")
        case .zwoAntiDew(let v): defaults.set(v, forKey: "zwo.antiDew")
        case .zwoControl(let t, let v): defaults.set(v, forKey: "zwo.ctl.\(t)")
        case .feature(let n, let v):
            guard advanced?.features.first(where: { $0.id == n })?.remember ?? true else { break }
            switch v {
            case .flag(let b): defaults.set(b, forKey: "feat.\(n)")
            case .number(let x): defaults.set(x, forKey: "feat.\(n)")
            case .text(let t): defaults.set(t, forKey: "feat.\(n)")
            }
        default: break
        }
    }

    // MARK: - Pixel depth, trigger and GPIO

    private func saveTrigger() {
        defaults.set(trigger.source.rawValue, forKey: "trigger.source")
        defaults.set(trigger.type.rawValue, forKey: "trigger.type")
        defaults.set(trigger.polarity.rawValue, forKey: "trigger.polarity")
        defaults.set(trigger.line, forKey: "trigger.line")
        defaults.set(trigger.delay, forKey: "trigger.delay")
    }

    nonisolated static func loadTrigger(_ d: Prefs) -> TriggerSetup {
        TriggerSetup(source: d.string(forKey: "trigger.source").flatMap(TriggerSource.init) ?? .software,
                     type: d.string(forKey: "trigger.type").flatMap(TriggerType.init) ?? .edge,
                     polarity: d.string(forKey: "trigger.polarity").flatMap(TriggerPolarity.init) ?? .high,
                     line: d.string(forKey: "trigger.line") ?? "", delay: d.object(forKey: "trigger.delay") as? Double ?? 0)
    }

    nonisolated static func loadStrobe(_ d: Prefs) -> StrobeSetup {
        StrobeSetup(enabled: d.object(forKey: "strobe.on") as? Bool ?? false, line: d.string(forKey: "strobe.line") ?? "",
                    source: d.string(forKey: "strobe.source") ?? "ExposureActive", invert: d.object(forKey: "strobe.invert") as? Bool ?? false,
                    delay: d.object(forKey: "strobe.delay") as? Double ?? 0, duration: d.object(forKey: "strobe.duration") as? Double ?? 0)
    }

    /// Changes the output line; the camera is set at once and the setting is kept for this camera.
    func setStrobe(_ edit: (inout StrobeSetup) -> Void) {
        edit(&strobe)
        guard let k = caps?.strobe else { return }
        strobe = strobe.clamped(k)
        let s = strobe
        defaults.set(s.enabled, forKey: "strobe.on"); defaults.set(s.line, forKey: "strobe.line"); defaults.set(s.source, forKey: "strobe.source")
        defaults.set(s.invert, forKey: "strobe.invert"); defaults.set(s.delay, forKey: "strobe.delay"); defaults.set(s.duration, forKey: "strobe.duration")
        onCamera("Output line", { try $0.setStrobe(s) }) {
            self.note(s.enabled ? "Output line \(s.line) shows \(s.source)." : "Output line \(s.line) off.")
        }
    }

    /// Changes one of the listed GenICam features; the camera's value comes back and is kept for this camera.
    func setFeature(_ f: CameraFeature, _ v: FeatureValue) {
        let shown: String
        switch v {
        case .flag(let on): shown = on ? "on" : "off"
        case .number(let x): shown = f.unit.isEmpty ? String(format: "%g", x / f.scale) : String(format: "%g %@", x / f.scale, f.unit)
        case .text(let t): shown = t
        }
        setAdvanced(.feature(f.id, v), "\(f.label) \(shown)")
    }

    nonisolated static func loadTriggerOutput(_ d: Prefs) -> TriggerOutput {
        TriggerOutput(pin: (d.object(forKey: "trigger.outPin") as? Int).flatMap(TriggerOutput.Pin.init) ?? .a,
                      activeHigh: d.object(forKey: "trigger.outHigh") as? Bool ?? true,
                      delay: d.object(forKey: "trigger.outDelay") as? Int ?? 0, duration: d.object(forKey: "trigger.outDuration") as? Int ?? 0)
    }

    func setBitDepth(_ b: Int) {
        guard b != bitDepth else { return }
        cameraQueue.async {
            guard let cam = self.camera else { return }
            do {
                try cam.setBitDepth(b)
                Task { @MainActor in
                    self.bitDepth = b; self.defaults.set(b, forKey: "bitDepth")
                    self.note("Frames are \(b)-bit." + (b == 8 ? " Counts run from 0 to 255." : ""))
                }
            } catch { Task { @MainActor in self.note("Pixel depth: \(error.localizedDescription)", error: true) } }
        }
    }

    func applyTriggerOutput() {
        let o = triggerOutput
        defaults.set(o.pin.rawValue, forKey: "trigger.outPin"); defaults.set(o.activeHigh, forKey: "trigger.outHigh")
        defaults.set(o.delay, forKey: "trigger.outDelay"); defaults.set(o.duration, forKey: "trigger.outDuration")
        onCamera("Trigger output", { try $0.setTriggerOutput(o) }) {
            self.note(o.duration > 0 ? "Trigger output \(o.pin.label): active \(o.activeHigh ? "high" : "low"), \(o.delay) µs after the trigger, for \(o.duration) µs." : "Trigger output \(o.pin.label) off.")
        }
    }

    /// Starts the exposure that waits for a button trigger.
    func fireTrigger() { onCamera("Trigger", { try $0.sendSoftTrigger() }) { self.note("Trigger sent.") } }

    func refreshGpio() {
        guard caps?.gpioLines ?? 0 > 0, !running else { return }
        cameraQueue.async {
            guard let cam = self.camera, let g = try? cam.gpioState() else { return }
            Task { @MainActor in self.gpio = g }
        }
    }

    func setGpio(direction: Int? = nil, values: Int? = nil) {
        cameraQueue.async {
            guard let cam = self.camera else { return }
            do {
                if let direction { try cam.setGpioDirection(direction) }
                if let values { try cam.setGpioValues(values) }
                let g = try cam.gpioState()
                Task { @MainActor in self.gpio = g }
            } catch { Task { @MainActor in self.note("GPIO: \(error.localizedDescription)", error: true) } }
        }
    }

    // MARK: - Exposure sequence

    /// Loop streams from cameras that do (Chameleon, ZWO); the Atik cameras repeat single exposures.
    /// Whether the camera lists any feature of this group (the panel shows a group heading only then).
    func hasFeatures(_ group: String) -> Bool { advanced?.features.contains { $0.group == group } ?? false }

    var cameraStreams: Bool { props?.driver == .aravis || props?.driver == .zwo }

    var canExpose: Bool { connected && !running && !busy }

    func expose(loop: Bool = false) {
        guard canExpose else { return }
        NSApp.keyWindow?.makeFirstResponder(nil)          // end typing, so a field shows the value used
        if exposure < minExposure { exposure = minExposure }
        looping = loop
        lastError = false
        running = true
        stopRequested = false
        runID += 1
        autosaveSkipped = 0
        skipShownAt = .distantPast
        if autosave { saveProblem = nil }                 // a stopped autosave keeps its warning through the next run
        autosaveBytes = 0
        autosavePending = 0
        refreshDiskFree()
        sequenceDone = 0
        sequenceTotal = loop ? 0 : max(1, count)
        liveActive = loop && cameraStreams && trigger.source == .software
        fps = nil
        dropped = 0
        fpsMarks = []
        if liveActive { beginLive() } else { beginNext() }
    }

    // MARK: - Live stream (Loop on a camera that streams)

    /// True while a live stream runs: Loop on a Chameleon. Frames are pulled one at a time from the camera queue, so a
    /// stop or a change of exposure gets its turn between pulls.
    private(set) var liveActive = false
    private var fpsMarks: [Date] = []

    private func beginLive() {
        let secs = effectiveExposure
        let sub = useSubframe ? clampedSubframe() : nil
        let b = min(max(bin, 1), maxBin)
        exposureSettings = (kind: frameType, exposure: secs, bin: b, sub: sub)
        liveWait = secs
        let id = runID
        progress = ExposureProgress(phase: .exposing, remaining: secs)
        exposureStarted = Date()
        cameraQueue.async {
            guard let cam = self.camera else { return }
            do {
                try cam.startLive(exposure: secs, bin: b, subframe: sub)
                Task { @MainActor in self.pullLive(id) }
            } catch {
                Task { @MainActor in
                    guard self.runID == id else { return }
                    self.note("Starting the live stream: \(error.localizedDescription). Try Loop again.", error: true)
                    self.lastError = true
                    self.finishSequence()
                }
            }
        }
    }

    private func pullLive(_ id: Int) {
        guard runID == id, running, liveActive else { return }
        cameraQueue.async {
            guard let cam = self.camera else { return }
            do {
                let f = try cam.nextFrame(timeout: 0.1)
                Task { @MainActor in
                    guard self.runID == id, self.running else { return }
                    if let f { self.receivedLive(f) } else if let t = self.exposureStarted,
                                                              Date().timeIntervalSince(t) > self.liveWait + Self.overdueAfter {
                        self.note("The camera sent no frame for 60 s. Check the cable and try Loop again.", error: true)
                        self.lastError = true
                        self.stop()
                        return
                    }
                    self.pullLive(id)
                }
            } catch {
                Task { @MainActor in
                    guard self.runID == id else { return }
                    self.note("Reading the live stream: \(error.localizedDescription). Try Loop again.", error: true)
                    self.lastError = true
                    self.stop()
                    if !self.isSimulated { self.refreshStatus() }
                }
            }
        }
    }

    private func receivedLive(_ f: Frame) {
        liveWait = exposureSettings?.exposure ?? exposure
        if lastError { lastError = false }
        frameNumber += 1
        sequenceDone += 1
        sourceName = ""
        exposureStarted = Date()
        let now = Date()
        fpsMarks.append(now)
        fpsMarks.removeAll { now.timeIntervalSince($0) > 2 }
        if fpsMarks.count >= 3, let first = fpsMarks.first, now.timeIntervalSince(first) > 0 {
            fps = Double(fpsMarks.count - 1) / now.timeIntervalSince(first)
        }
        var g = f
        g.deviceTemperature = deviceTemp
        g.kind = exposureSettings?.kind ?? frameType
        g.runIndex = sequenceDone
        let n = frameNumber, exp = g.exposure, label = g.kind.label
        let logIt = frameNumber == 1 || frameNumber % 100 == 0
        show(g, then: logIt ? { s in
            self.note(String(format: "Live %@ frame %d: %g s, median %.0f, max %d%@.", label, n, exp, s.median, s.max,
                             s.saturated > 0 ? ", \(s.saturated) saturated" : ""))
        } : nil)
        autosaveFrame(g)
    }

    func stop() {
        guard running else { return }
        stopRequested = true
        runID += 1
        nextFrameWork?.cancel()
        pollTimer?.invalidate(); pollTimer = nil
        liveActive = false
        holder.cancel()                                   // cuts short a blocked wait, so the abort below is not stuck behind it
        onCamera("Abort", { $0.stopLive(); $0.abort() })
        finishSequence("Stopped.")
    }

    private func finishSequence(_ message: String? = nil) {
        running = false
        liveActive = false
        looping = false
        finishing = false
        exposureStarted = nil
        progress = ExposureProgress()
        pollTimer?.invalidate(); pollTimer = nil
        if let message { note(message) }
        if autosaveSkipped > 0 {
            saveProblem = Self.skippedText(autosaveSkipped)
            note(Self.skippedText(autosaveSkipped), error: true)
            autosaveSkipped = 0
        }
    }

    private func beginNext() {
        guard running, !stopRequested else { return }
        let secs = effectiveExposure
        let sub = useSubframe ? clampedSubframe() : nil
        let settings = (kind: frameType, exposure: secs, bin: min(max(bin, 1), maxBin), sub: sub)
        exposureSettings = settings
        finishing = false
        pollErrors = 0
        let id = runID
        let trig = trigger, hasTrigger = caps?.trigger != nil
        cameraQueue.async {
            guard let cam = self.camera else { return }
            do {
                if hasTrigger { try cam.setTrigger(trig) }
                try cam.begin(exposure: settings.exposure, kind: settings.kind, bin: settings.bin, subframe: settings.sub)
                Task { @MainActor in
                    guard self.runID == id, self.running else { return }
                    self.exposureStarted = Date()
                    self.armed = hasTrigger && trig.source != .software
                    self.progress = ExposureProgress(phase: .exposing, remaining: settings.exposure)
                    self.startPolling()
                }
            } catch {
                Task { @MainActor in
                    guard self.runID == id else { return }
                    self.note("Starting the exposure: \(error.localizedDescription). Try Expose again.", error: true)
                    self.lastError = true
                    self.finishSequence()
                }
            }
        }
    }

    enum SubframeEdge { case x, y, width, height }
    /// Sets one of the subframe's numbers as typed, kept on the sensor. The number typed wins: the size shrinks to
    /// make room for a position, and a size stops at the sensor's edge. The fields then show what will be used.
    func setSubframe(_ edge: SubframeEdge, _ v: Int) {
        let w = props?.width ?? 6248, h = props?.height ?? 4176
        switch edge {
        case .x: subframe.x = min(max(0, v), w - 16); subframe.width = min(subframe.width, w - subframe.x)
        case .y: subframe.y = min(max(0, v), h - 16); subframe.height = min(subframe.height, h - subframe.y)
        case .width: subframe.width = min(max(16, v), w - subframe.x)
        case .height: subframe.height = min(max(16, v), h - subframe.y)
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
        if let t = pollTimer { RunLoop.main.add(t, forMode: .common) }        // keeps going while a menu or dialog is open
    }

    /// True from arming a button or external trigger until the exposure is seen to start.
    private var armed = false
    /// Seconds past the exposure's end before a missing frame ends the run.
    static var overdueAfter = 60.0

    private func pollExposure() {
        guard running, !finishing else { return }
        let id = runID
        cameraQueue.async {
            guard let cam = self.camera else { return }
            let p = cam.poll(), now = Date()
            Task { @MainActor in
                guard self.runID == id, self.running, !self.finishing else { return }
                self.progress = p
                if self.armed, !p.awaitingTrigger, p.phase != .error {
                    // The trigger came since the last poll: the exposure, and the wait for its frame, count from here.
                    // A frame already past its exposure began that much earlier.
                    self.armed = false
                    self.exposureStarted = p.phase == .exposing ? now : now.addingTimeInterval(-(self.exposureSettings?.exposure ?? 0))
                }
                if p.ready { self.collectFrame(); return }
                // A camera that stops answering, or a frame long overdue, ends the run.
                self.pollErrors = p.phase == .error ? self.pollErrors + 1 : 0
                let overdue = !p.awaitingTrigger && self.exposureStarted.map { Date().timeIntervalSince($0) > (self.exposureSettings?.exposure ?? 0) + Self.overdueAfter } ?? false
                if self.pollErrors >= 30 || overdue {
                    self.note(overdue ? "The camera sent no frame within 60 s of the exposure's end. Check the cable and try Expose again." :
                                        "The camera stopped answering. Check the cable and the 12 V supply, then try again.", error: true)
                    self.lastError = true
                    self.stop()
                    if !self.isSimulated { self.refreshStatus() }
                }
            }
        }
    }

    private func collectFrame() {
        finishing = true
        pollTimer?.invalidate(); pollTimer = nil
        let temp = cooling?.temperature
        let started = exposureStarted, external = caps?.trigger != nil && trigger.source == .external
        let id = runID
        cameraQueue.async {
            guard let cam = self.camera else { return }
            do {
                var f = try cam.finish()
                f.gain = try? cam.gainState()
                f.speed = try? cam.readoutSpeed()
                f.temperature = temp
                // Each driver stamps the start of an exposure it began itself. With an external trigger the camera does
                // not say when the signal came, so the start is worked out here (by the driver for Aravis cameras),
                // unless the camera has a GPS time.
                if external, f.moravian?.gpsStamped != true {
                    f.startEstimated = true
                    if cam.properties.driver != .aravis, let started { f.start = started }
                }
                Task { @MainActor in if self.runID == id { self.received(f) } }
            } catch {
                Task { @MainActor in
                    guard self.runID == id else { return }
                    self.note("Reading out the frame: \(error.localizedDescription). Try Expose again.", error: true)
                    self.lastError = true
                    self.finishSequence()
                }
            }
        }
    }

    private func received(_ f: Frame) {
        lastError = false
        var f = f
        f.deviceTemperature = deviceTemp
        frameNumber += 1
        sequenceDone += 1
        f.runIndex = sequenceDone
        f.runCount = sequenceTotal
        sourceName = ""
        let n = frameNumber, exp = f.exposure, label = f.kind.label
        // The log line waits for the statistics, which are measured off the main thread.
        show(f, then: { s in
            self.note(String(format: "%@ frame %d: %g s, median %.0f, max %d%@.", label, n, exp,
                             s.median, s.max, s.saturated > 0 ? ", \(s.saturated) saturated" : ""))
        })
        autosaveFrame(f)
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
    func show(_ raw: Frame, then: ((Stats) -> Void)? = nil) {
        rawFrame = raw
        rawSerial += 1
        if let then { adoptHooks[rawSerial] = then }
        process()
    }

    /// The start time of the newest frame.
    var rawFrameStart: Date? { rawFrame?.start }

    /// Redoes the background on the current frame after a change of its settings.
    private func reprocess() { process() }

    /// Makes the frame to show from the raw frame. Requests that arrive while a removal runs collapse into
    /// one, so dragging a setting never builds a backlog.
    private func process() {
        guard let raw = rawFrame else { return }
        if processing { processPending = true; return }
        processing = true
        processPending = false
        processingBackground = bgModel != .off
        let serial = rawSerial
        let model = bgModel, box = Int(bgBox), filter = bgFilter, showModel = bgShowModel, tracker = bgTracker
        processQueue.async {
            // With background removal off only the statistics are measured, so the main thread never waits on them.
            var est: BackgroundEstimate?
            let out: Frame
            if model == .off { out = raw } else {
                var e = tracker.estimate(raw, model: model, box: box, filter: filter)
                out = showModel ? Background.modelFrame(raw, e) : Background.subtract(raw, e)
                e.map = []
                est = e
            }
            let s = ImageStats.compute(out)
            Task { @MainActor in
                self.processing = false
                // A change of settings supersedes this result. During a run a newer frame does not: when frames come
                // faster than they are processed, each finished one is shown and the newest is taken next.
                let sameSettings = self.bgModel == model && Int(self.bgBox) == box && self.bgFilter == filter && self.bgShowModel == showModel
                let newer = self.rawSerial != serial
                if sameSettings, newer, self.running, self.sourceName.isEmpty {
                    self.bgSummary = est
                    self.adopt(out, stats: s, from: serial)
                    self.process()
                } else if sameSettings, !newer, !self.processPending {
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
        if !holdLevels, let l = autoLevels.levels(s) {
            // During a run the levels follow the frames smoothly: each frame's own levels wander with the noise,
            // and taking them as they come made the display and the histogram flicker. A large change, such as
            // a new exposure time, is taken at once.
            let span = max(white - black, 1)
            if running, !sameRaw, !sizeChanged, abs(l.black - black) < 0.5 * span, abs(l.white - white) < 0.5 * span {
                black += 0.2 * (l.black - black); white += 0.2 * (l.white - white)
            } else {
                black = l.black; white = l.white
            }
        }
        updateHistAxis(s, reset: sizeChanged)
        rerender()
        updateBoxStats()
        remeasureStar(resetHistory: false, replaceLast: sameRaw && !sizeChanged)
        if sizeChanged { fitRequest += 1 }
        // A frame that was replaced before it reached the screen gets its PNG from the raw data; the shown one
        // gets the frame as displayed.
        for k in pngWaiting.keys.sorted() where k <= serial {
            guard let g = pngWaiting.removeValue(forKey: k) else { continue }
            if k == serial { if !sameRaw { save(g, only: .png, auto: true, displayed: f) } } else { save(g, only: .png, auto: true) }
        }
        // A log hook runs with its own frame's statistics; the hook of a frame replaced before it was shown is dropped.
        for k in adoptHooks.keys where k <= serial {
            let hook = adoptHooks.removeValue(forKey: k)
            if k == serial { hook?(s) }
        }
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
        updateHistAxis(reset: true)
        rerender()
    }

    /// The range the histogram plots. It stays put while the levels sit comfortably inside it, so the plot
    /// does not rescale with every frame of a run; it is refit when a level leaves it or the levels shrink to
    /// a small part of it.
    private(set) var histAxis: (lo: Double, hi: Double)? { get { statsState.histAxis } set { statsState.histAxis = newValue } }

    func updateHistAxis(_ s: Stats? = nil, reset: Bool = false) {
        guard let s = s ?? stats else { histAxis = nil; return }
        let span = max(white - black, 8)
        if !reset, let a = histAxis, a.lo <= black, a.hi >= white, span >= 0.3 * (a.hi - a.lo) { return }
        let lo = max(Double(s.min), black - 0.6 * span, 0)
        let hi = min(Double(s.max), white + 0.6 * span, 65535)
        let lo2 = min(lo, black)
        histAxis = (lo2.rounded(.down), max(hi, white, lo2 + 8).rounded(.up))
    }

    /// Manual levels from the histogram or the fields.
    func setLevels(black b: Double, white w: Double) {
        if autoLevels != .manual { autoLevels = .manual }
        let b = min(max(b, 0), 65534)
        black = b; white = min(max(w, b + 1), 65535)
        updateHistAxis()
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
        let filter = smoothFilter, size = smoothSize, cache = smoothCache, k = displayLevel
        let b = black, w = white, st = stretch, inv = invert, hist = stretch == .histeq ? stats?.histogram : nil
        imageQueue.async {
            let full: CGImage?
            switch cache.data(f, serial: serial, filter: filter, size: size) {
            case .counts(let px): full = Render.image(px, width: f.width, height: f.height, table: table, map: map, reduce: k)
            case .real(let v):
                full = Render.image(real: v, width: f.width, height: f.height, black: b, white: w,
                                    table: Render.realLUT(black: b, white: w, stretch: st, invert: inv, histogram: hist), map: map, reduce: k)
            }
            Task { @MainActor in
                if self.frameSerial == serial && !self.renderPending, let full { self.publish(full, f, level: k) }
                self.renderDone()
            }
        }
    }

    private func publish(_ image: CGImage, _ f: Frame, level: Int) {
        displayVersion += 1
        display = DisplayImage(version: displayVersion, image: image, width: f.width, height: f.height, level: level)
    }

    /// The reduction the canvas wants: the image drawn at 1/k of the frame's size is enough at this zoom, and
    /// rendering it is k² times cheaper. A change renders again, which is cheap except when it asks for full size.
    private(set) var displayLevel = 1
    func requestLevel(_ k: Int) {
        guard k != displayLevel else { return }
        displayLevel = k
        rerender()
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
        if p != nil && !hintSeen { hintSeen = true; UserDefaults.standard.set(true, forKey: "hintSeen") }
        remeasureStar(resetHistory: true)
        if p != nil && star == nil { note("No source stands out above the sky near that point.") }
    }

    /// `replaceLast` remeasures the current frame after a change of radii, so the plot gains no new point.
    private func remeasureStar(resetHistory: Bool, replaceLast: Bool = false) {
        if resetHistory { starHistory = [] }
        guard let f = frame, let p = starTarget else { star = nil; return }
        // The radii are in sensor pixels and the measurement is in frame pixels. The annulus keeps a width of at least
        // 2 frame pixels, to hold enough of them for a median.
        let bin = Double(f.binX), inner = skyInner / bin
        let m = StarMeter.measure(f, x: p.x, y: p.y, aperture: apertureRadius / bin, skyInner: inner,
                                  skyOuter: max(skyOuter / bin, inner + 2), gain: f.egain ?? 1)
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
        // A dark, bias or flat is named for its type; the object is for lights.
        if f.kind != .light { parts.append(f.kind.label) } else if !clean(object).isEmpty { parts.append(clean(object)) }
        parts.append(String(format: "%gs", f.exposure))
        if f.binX > 1 { parts.append("bin\(f.binX)") }
        parts.append(Self.stamp.string(from: f.start))
        return parts.joined(separator: "_") + ".fits"
    }

    /// Saves a frame in the chosen formats, or as the one file named by `url`, whose extension sets the format.
    /// A PNG takes the display settings at the moment of the call, so a new frame saved on arrival uses the
    /// levels set for that frame.
    /// Saves a new frame when autosave is on. A PNG shows the frame as displayed, so it waits for the frame to
    /// reach the screen (and its background removal).
    nonisolated static func gb(_ bytes: Int64) -> String {
        bytes >= 10_000_000_000 ? String(format: "%.0f GB", Double(bytes) / 1e9) : String(format: "%.1f GB", Double(bytes) / 1e9)
    }

    private func autosaveFrame(_ f: Frame) {
        guard autosave, !autosaveBroken else { return }
        if saveFormat.writesFITS { save(f, only: .fits, auto: true) }
        if saveFormat.writesPNG {
            pngWaiting[rawSerial] = f
            // Never hold more than a few large frames waiting: the oldest is counted as skipped.
            while pngWaiting.count > 3, let k = pngWaiting.keys.min() { pngWaiting[k] = nil; countSkipped() }
        }
    }

    /// `last` marks a save made as the tab closes, which is never skipped for a busy disk.
    func save(_ f: Frame? = nil, to url: URL? = nil, only: SaveFormat? = nil, auto: Bool = false, last: Bool = false,
              displayed: Frame? = nil) {
        guard let f = f ?? rawFrame else { return }
        if !auto { NSApp.keyWindow?.makeFirstResponder(nil) }     // end typing, so the name shows what is used
        if auto {
            guard !autosaveBroken else { return }
            if autosaveInFlight >= (saveFormat == .both ? 2 : 1) * Self.maxAutosaves, !last { countSkipped(); return }
            let est = estimatedBytes(f, only ?? saveFormat)
            let limit = Int64(autosaveLimitGB) * 1_000_000_000
            if autosaveBytes + autosavePending + est > limit {
                stopAutosave("Autosave stopped: this run has written \(Self.gb(autosaveBytes + autosavePending)) of its \(autosaveLimitGB) GB limit. Turn on Autosave each frame again, in Save file, to save up to the limit once more, or raise the limit first.")
                return
            }
            autosaveInFlight += 1
            autosavePending += est
        }
        // The PNG shows the frame as displayed, background removal included.
        let shown = displayed ?? (rawFrame?.start == f.start && shownRawSerial == rawSerial ? (frame ?? f) : f)
        let base = folder(for: f).appendingPathComponent(fileName(for: f))
        // The same frame may be saved again over its own file, and over no other.
        let owner = !auto && !sourceName.isEmpty ? tabKey + openedID : tabKey + "\(f.start.timeIntervalSinceReferenceDate)"

        var targets: [URL] = []
        if let url {
            targets = [url]
        } else {
            let format = only ?? saveFormat
            if format.writesFITS { targets.append(base) }
            if format.writesPNG { targets.append(base.deletingPathExtension().appendingPathExtension("png")) }
        }
        let meta = FrameMeta(object: f.kind == .light ? object : "", telescope: telescope, filter: filterName,
                             focalLength: focalLength, plateScale: plateScale)
        let wantsPNG = targets.contains { $0.pathExtension.lowercased() == "png" }
        let map = colorMap
        let filter = smoothFilter, size = smoothSize
        let b = black, w = white, st = stretch, inv = invert, hist = stretch == .histeq ? stats?.histogram : nil
        let est = estimatedBytes(f, targets.count == 2 ? .both : (wantsPNG ? .png : .fits))
        imageQueue.async {
            // Never fill the disk: refuse a save that would leave less than the reserve free.
            if let space = Self.volumeSpace(targets.first ?? base) {
                let keep = Self.reserve(capacity: space.total)
                if space.free - est < keep {
                    let msg = "only \(Self.gb(space.free)) free on the disk, and Astrocam keeps at least \(Self.gb(keep)) free."
                    Task { @MainActor in
                        self.diskFree = space.free
                        if auto {
                            self.autosaveInFlight -= 1; self.autosavePending -= est
                            self.stopAutosave("Autosave stopped: \(msg) Free some space or choose another folder, then turn on Autosave each frame again.")
                        } else {
                            self.note("Not saved: \(msg)", error: true)
                        }
                    }
                    return
                }
            }
            let image = wantsPNG ? Render.image(Smooth.apply(shown, filter: filter, size: size), width: f.width, height: f.height,
                                                black: b, white: w, stretch: st, invert: inv, histogram: hist, map: map) : nil
            var failed = false
            var written: Int64 = 0
            for name in targets where !failed {
                let target = url == nil ? SaveNames.free(name, owner: owner) : name
                do {
                    if target.pathExtension.lowercased() == "png" {
                        try Self.writePNG(image, to: target)
                    } else {
                        try FITS.write(f, to: target, meta: meta)
                    }
                    written += (try? FileManager.default.attributesOfItem(atPath: target.path)[.size] as? Int64) ?? 0
                    Task { @MainActor in self.lastSaved = target; self.note("Saved \(target.lastPathComponent).") }
                } catch {
                    failed = true
                    Task { @MainActor in
                        if auto {
                            self.stopAutosave("Autosave stopped: \(error.localizedDescription) Check the save folder and the free disk space, then turn on Autosave each frame again.")
                        } else {
                            self.note("Save failed: \(error.localizedDescription)", error: true)
                        }
                    }
                }
            }
            let free = Self.volumeSpace(targets.first ?? base)?.free
            Task { @MainActor in
                if auto { self.autosaveInFlight -= 1; self.autosavePending -= est; self.autosaveBytes += written }
                if let free { self.diskFree = free }
            }
        }
    }

    nonisolated private static func writePNG(_ image: CGImage?, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = NSMutableData()
        guard let image, let dest = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
        try (data as Data).write(to: url, options: .atomic)      // all of it or nothing, as for FITS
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
                          x: min(max(0, int("XORGSUBF", 0)), 1_000_000), y: min(max(0, int("YORGSUBF", 0)), 1_000_000),
                          binX: min(max(1, int("XBINNING", 1)), 64), binY: min(max(1, int("YBINNING", 1)), 64))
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
            if let k = r.header["IMAGETYP"].flatMap(FrameKind.init(imageType:)) { f.kind = k }
            f.bitDepth = min(max(int("BITDEPTH", 16), 1), 16)
            f.pixelFormat = text("PIXFMT") ?? ""
            bgTracker.reset()                              // a stored sky map belongs to the frames before this file
            show(f)
            sourceName = url.lastPathComponent
            openedID = UUID().uuidString
            note("Opened \(url.lastPathComponent)\(r.header["RESCALED"] == nil ? "" : ", with the values rescaled to 0–65535").")
        } catch {
            note("Open failed: \(error.localizedDescription)", error: true)
        }
    }
}


/// Holds a tab's open camera. The camera is used only on the tab's camera queue; main reaches it only through
/// `cancel()`, which is thread-safe. `closed` is set when the tab closes, so a camera that finishes opening
/// afterward is closed at once instead of leaking.
final class CameraHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var cam: CameraBackend?
    private var isClosed = false

    var camera: CameraBackend? { lock.lock(); defer { lock.unlock() }; return cam }
    /// False when the tab is already closed; the caller must then close the camera itself.
    func install(_ c: CameraBackend) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if isClosed { return false }
        cam = c
        return true
    }
    func take() -> CameraBackend? { lock.lock(); defer { lock.unlock() }; let c = cam; cam = nil; return c }
    func markClosed() { lock.lock(); isClosed = true; lock.unlock() }
    func cancel() { camera?.cancel() }
}

/// Names for automatic saves that never replace a file already there: a name in use gets "-2", "-3" and so on. The
/// one exception is the file an owner wrote itself, so saving one frame twice gives one file. Shared by all tabs, since
/// two cameras can save into one folder at the same moment.
enum SaveNames {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var owners: [String: String] = [:]
    nonisolated(unsafe) private static var order: [String] = []

    static func free(_ url: URL, owner: String) -> URL {
        lock.lock(); defer { lock.unlock() }
        let stem = url.deletingPathExtension().path, ext = url.pathExtension
        var n = 1
        while true {
            let path = n == 1 ? url.path : "\(stem)-\(n).\(ext)"
            if owners[path] == owner { return URL(fileURLWithPath: path) }
            if owners[path] == nil, !FileManager.default.fileExists(atPath: path) {
                owners[path] = owner
                order.append(path)
                if order.count > 4000 { for p in order.prefix(2000) { owners[p] = nil }; order.removeFirst(2000) }
                return URL(fileURLWithPath: path)
            }
            n += 1
        }
    }
}

/// Hands a camera to its own queue. The camera is then used on that queue only.
struct CameraRef: @unchecked Sendable { let cam: CameraBackend }
