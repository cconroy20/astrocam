import SwiftUI
import AppKit
import AstroCore

// The "All cameras" tab: the latest frame of every open camera side by side, for watching several cameras loop at
// once. It is display only. Each tile shows the image its camera tab already rendered (same stretch, levels, color
// map and smoothing), so a tile costs no render of its own: a new frame sets the image on a layer and the window
// server scales it. Only a frame larger than the tile needs (a 61 MP frame while its camera tab is zoomed in) is
// reduced first, once per frame on a utility queue. The tiles exist only while the tab is in front.

/// Which cameras the tab shows, and the one shown alone.
@MainActor
final class MultiState: ObservableObject {
    @Published var hidden = Set<UUID>()
    /// The tile shown alone (double click), or nil for the grid.
    @Published var solo: UUID?
}

extension Sessions {
    /// Opens the All cameras tab, or brings it to the front.
    func showAllCameras() {
        multiOpen = true
        multiFront = true
    }

    /// Closing the tab touches no camera.
    func closeAllCameras() {
        multiOpen = false
        multiFront = false
    }

    /// Close Tab: the All cameras tab when it is in front, else the camera tab in front.
    func closeFront() {
        if multiFront { closeAllCameras() } else if let m = active { close(m) }
    }
}

/// The tab's chip in the tab strip.
struct MultiChip: View {
    @ObservedObject var sessions: Sessions
    var body: some View {
        let on = sessions.multiFront
        HStack(spacing: 7) {
            Button { sessions.showAllCameras() } label: {
                HStack(spacing: 7) {
                    Image(systemName: "square.grid.2x2").font(.system(size: 11, weight: .medium))
                    Text("All cameras").font(.system(size: 13, weight: on ? .semibold : .regular)).lineLimit(1)
                }
                .foregroundStyle(on ? Theme.text : Color.secondary).contentShape(Rectangle())
            }
            .buttonStyle(BareStyle()).accessibilityAddTraits(on ? .isSelected : [])
            Button { sessions.closeAllCameras() } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)) }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("Close this tab. No camera is touched.").accessibilityLabel("Close All cameras")
        }
        .padding(.horizontal, 12).frame(height: 30)
        .background(on ? Theme.panel : Color.clear)
        .overlay(alignment: .top) { Rectangle().fill(on ? Theme.accent : Color.clear).frame(height: 2) }
        .overlay(alignment: .trailing) { Rectangle().fill(Theme.rule).frame(width: 1) }
        .contentShape(Rectangle())
        .onTapGesture { sessions.showAllCameras() }
        .help("The latest frame of every camera. The controls stay in each camera's tab.")
    }
}

/// The tab's content: a strip with the camera menu, over the grid of tiles.
struct MultiView: View {
    @ObservedObject var sessions: Sessions
    @ObservedObject var state: MultiState

    private var shown: [CameraModel] { sessions.tabs.filter { !state.hidden.contains($0.id) } }

    var body: some View {
        let all = sessions.tabs
        let tiles = shown
        let solo = state.solo.flatMap { id in tiles.first { $0.id == id } }
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Menu {
                    ForEach(all, id: \.id) { m in
                        Toggle(m.title, isOn: Binding(get: { !state.hidden.contains(m.id) },
                                                      set: { if $0 { state.hidden.remove(m.id) } else { state.hidden.insert(m.id) } }))
                    }
                } label: {
                    Text(tiles.count == all.count ? "Cameras" : "Cameras (\(tiles.count) of \(all.count))")
                }
                .menuStyle(.borderlessButton).fixedSize()
                .help("Choose the cameras shown")
                .disabled(all.isEmpty)
                if solo != nil {
                    Button("Show All Tiles") { state.solo = nil }.buttonStyle(ChipStyle())
                } else if tiles.count > 1 {
                    Text("Double click a tile to enlarge it").font(.system(size: 12)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12).frame(height: 30)
            .background(Theme.paper)
            .overlay(alignment: .bottom) { Rectangle().fill(Theme.rule).frame(height: 1) }
            GeometryReader { geo in
                if all.isEmpty {
                    note("No camera is open.")
                } else if tiles.isEmpty {
                    note("All cameras are hidden. Choose some in the Cameras menu.")
                } else if let s = solo {
                    MultiTile(model: s, state: state, sessions: sessions).padding(6)
                } else {
                    grid(tiles, geo.size)
                }
            }
            .background(Theme.canvas)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 13.5)).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func grid(_ tiles: [CameraModel], _ size: CGSize) -> some View {
        let gap: CGFloat = 6
        let aspects = tiles.compactMap { $0.display.map { Double($0.width) / Double(max($0.height, 1)) } }
        let aspect = aspects.isEmpty ? 1.5 : aspects.reduce(0, +) / Double(aspects.count)
        let cols = Self.columns(count: tiles.count, in: size, aspect: aspect, gap: gap)
        let rows = (tiles.count + cols - 1) / cols
        let w = max(40, (size.width - gap * CGFloat(cols + 1)) / CGFloat(cols))
        let h = max(40, (size.height - gap * CGFloat(rows + 1)) / CGFloat(rows))
        return VStack(spacing: gap) {
            ForEach(0..<rows, id: \.self) { r in
                HStack(spacing: gap) {
                    ForEach(tiles[(r * cols)..<min(tiles.count, (r + 1) * cols)], id: \.id) { m in
                        MultiTile(model: m, state: state, sessions: sessions).frame(width: w, height: h)
                    }
                }
            }
        }
        .frame(width: size.width, height: size.height)
    }

    /// The number of columns that gives the largest images: 1, 2 side by side, 2 × 2, 3 × 2 and so on for
    /// the window's shape.
    static func columns(count n: Int, in size: CGSize, aspect: Double, gap: CGFloat) -> Int {
        var best = 1, bestArea = 0.0
        for c in 1...max(n, 1) {
            let r = (n + c - 1) / c
            let w = (Double(size.width) - Double(gap) * Double(c + 1)) / Double(c)
            let h = (Double(size.height) - Double(gap) * Double(r + 1)) / Double(r) - MultiTile.headerHeight
            guard w > 0, h > 0 else { continue }
            let s = min(w / aspect, h)
            let area = s * s * aspect
            if area > bestArea + 1 { best = c; bestArea = area }
        }
        return best
    }
}

/// One camera: a header and its latest frame.
struct MultiTile: View {
    @ObservedObject var model: CameraModel
    @ObservedObject var state: MultiState
    @ObservedObject var sessions: Sessions
    static let headerHeight: Double = 26
    /// Counts the frames this tile has seen, for the rate in the header.
    @State private var meter = FrameMeter()

    var body: some View {
        VStack(spacing: 0) {
            header
            ZStack {
                Theme.canvas
                TileImage(model: model, meter: meter)
                if model.display == nil {
                    Text(model.status == .disconnected ? "Not connected" : "No frame yet")
                        .font(.system(size: 13)).foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { state.solo = state.solo == model.id ? nil : model.id }
        }
        .overlay(Rectangle().stroke(Theme.rule, lineWidth: 1))
    }

    private var header: some View {
        HStack(spacing: 8) {
            StatusDot(status: model.status)
            Button { sessions.activate(model) } label: {
                Text(model.title).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Theme.text)
                    .lineLimit(1).truncationMode(.middle)
            }
            .buttonStyle(BareStyle())
            if let p = model.saveProblem { SaveWarning().help(p) }
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                detail
            }
            Spacer(minLength: 0)
            Button { state.hidden.insert(model.id); if state.solo == model.id { state.solo = nil } } label: {
                Image(systemName: "eye.slash").font(.system(size: 11))
            }
            .buttonStyle(.plain).foregroundStyle(.secondary).help("Hide this camera from the tab").accessibilityLabel("Hide \(model.title)")
        }
        .padding(.horizontal, 8).frame(height: Self.headerHeight)
        .background(Theme.paper)
        .contentShape(Rectangle())
        .onTapGesture { sessions.activate(model) }
        .help("Go to this camera's tab")
    }

    /// Frame type and exposure, frame number, rate and state. Read twice a second, so a frame never redraws it.
    private var detail: some View {
        var parts: [String] = []
        if let f = model.frame { parts.append("\(f.kind.label) \(Self.seconds(f.exposure))") }
        else { parts.append("\(model.frameType.label) \(Self.seconds(model.exposure))") }
        if model.frameNumber > 0 { parts.append("frame \(model.frameNumber)") }
        if model.looping, let r = model.rateState.fps ?? meter.fps { parts.append(String(format: "%.1f fps", r)) }
        var state: (String, Color)?
        if model.status == .disconnected { state = ("Not connected", Color.secondary) }
        else if model.status == .error { state = ("Error: " + (model.log.last { $0.error }?.text ?? "see the camera's log"), Theme.warn) }
        else if model.progress.awaitingTrigger { state = ("Waiting for trigger", Theme.accent) }
        return HStack(spacing: 8) {
            Text(parts.joined(separator: "  ·  ")).font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
            if let s = state { Text(s.0).font(.system(size: 12, weight: .medium)).foregroundStyle(s.1).lineLimit(1).truncationMode(.tail) }
        }
    }

    private static func seconds(_ s: Double) -> String { s < 1 ? String(format: "%g ms", (s * 1000 * 1000).rounded() / 1000) : String(format: "%g s", s) }
}

/// Frames per second from the times frames arrived over the last few seconds.
final class FrameMeter {
    private var marks: [Date] = []
    private var last = -1
    func tick(_ n: Int) {
        guard n != last else { return }
        last = n
        let now = Date()
        marks.append(now)
        marks.removeAll { now.timeIntervalSince($0) > 3 }
    }
    var fps: Double? {
        let now = Date()
        guard marks.count >= 3, let a = marks.first, let b = marks.last, now.timeIntervalSince(b) < 2, b.timeIntervalSince(a) > 0 else { return nil }
        return Double(marks.count - 1) / b.timeIntervalSince(a)
    }
}

struct TileImage: NSViewRepresentable {
    @ObservedObject var model: CameraModel
    let meter: FrameMeter

    func makeNSView(context: Context) -> TileLayerView { TileLayerView() }
    func updateNSView(_ v: TileLayerView, context: Context) {
        meter.tick(model.frameNumber)
        v.show(model.display)
    }
}

/// Draws a camera's display image scaled to fit, through a layer. The view's size and the image's version decide
/// whether anything is done, so a redraw of the tile that brings no new frame costs nothing.
final class TileLayerView: NSView {
    private var shown: DisplayImage?
    private var shownVersion = -1
    private var shownSize = CGSize.zero
    private var busy = false
    private var again = false
    private static let queue = DispatchQueue(label: "astro.tile", qos: .utility)

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = Theme.canvas.cgColor
        layer?.contentsGravity = .resizeAspect
        layer?.minificationFilter = .trilinear
        layer?.magnificationFilter = .nearest
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        if bounds.size != shownSize { show(shown) }
    }

    /// Debug: seconds spent in `show` and the images it set or reduced, which the benchmark prints.
    nonisolated(unsafe) static var spent = 0.0, shows = 0, lastWidth = 0

    func show(_ d: DisplayImage?) {
        let t0 = CACurrentMediaTime()
        defer { if shownVersion >= 0 { Self.spent += CACurrentMediaTime() - t0; Self.shows += 1; Self.lastWidth = d?.image.width ?? 0 } }
        shown = d
        guard let d else { layer?.contents = nil; shownVersion = -1; return }
        guard d.version != shownVersion || bounds.size != shownSize else { return }
        shownVersion = d.version
        shownSize = bounds.size
        // The size the image has on screen, in pixels.
        let bs = window?.backingScaleFactor ?? 2
        let fit = min(bounds.width / CGFloat(d.width), bounds.height / CGFloat(d.height))
        let tw = Int((CGFloat(d.width) * fit * bs).rounded()), th = Int((CGFloat(d.height) * fit * bs).rounded())
        guard tw > 0, th > 0 else { return }
        if d.image.width <= tw * 3 / 2 || d.image.width <= 1024 {
            layer?.contents = d.image
            return
        }
        // Much larger than the tile: reduce it off the main thread. A frame that arrives meanwhile waits its turn,
        // and only the newest is reduced.
        if busy { again = true; return }
        busy = true
        let image = d.image, version = d.version
        let queue = TileLayerView.queue
        queue.async { [weak self] in
            let small = TileLayerView.reduce(image, width: tw, height: th)
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                if let small, self.shownVersion == version { self.layer?.contents = small }
                if self.again { self.again = false; self.shownVersion = -1; self.show(self.shown) }
            }
        }
    }

    fileprivate static func reduce(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }
}
