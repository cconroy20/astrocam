import SwiftUI
import AppKit
import AstroCore

/// The frame display. Scrolling or a pinch zooms about the pointer, a click and drag pans,
/// shift-drag draws a statistics box, a click measures the nearest source, a double click fits the frame.
struct ImageCanvas: NSViewRepresentable {
    @ObservedObject var model: CameraModel

    func makeNSView(context: Context) -> CanvasView {
        let v = CanvasView()
        // Since macOS 14 a view draws past its bounds unless told not to; a zoomed image would spill over the
        // toolbar, the status bar and the side columns.
        v.clipsToBounds = true
        v.model = model
        return v
    }

    func updateNSView(_ v: CanvasView, context: Context) {
        v.model = model
        if v.display?.version != model.display?.version {
            let resized = v.display.map { $0.width != model.display?.width || $0.height != model.display?.height } ?? true
            v.display = model.display
            if resized { v.fit() }
        }
        if v.fitSeen != model.fitRequest { v.fitSeen = model.fitRequest; v.fit() }
        v.needsDisplay = true
    }
}

final class CanvasView: NSView {
    weak var model: CameraModel?
    var display: DisplayImage? { didSet { needsDisplay = true } }
    var fitSeen = 0

    /// Screen points per image pixel, and the view position of image pixel (0, 0).
    private(set) var scale: CGFloat = 0.1
    private var origin = CGPoint.zero
    private var dragStart: CGPoint?
    private var dragOrigin = CGPoint.zero
    private var boxStart: CGPoint?
    /// A drag on the readout region: which edges move (all four to move the region) and the starting state.
    private var subDrag: (left: Bool, right: Bool, top: Bool, bottom: Bool, start: CGPoint, sub: Subframe)?
    /// A drag on one of the photometry circles: 0 the aperture, 1 the inner sky radius, 2 the outer.
    private var ringDrag: Int?
    private var moved = false
    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    /// Takes keyboard focus when the window opens, so no text field starts focused and stray typing
    /// cannot land in the file prefix or object name.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        DispatchQueue.main.async { [weak self] in
            guard let self, let w = self.window else { return }
            w.makeFirstResponder(self)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    // MARK: - Geometry

    func fit() {
        guard let d = display, bounds.width > 10, bounds.height > 10 else { return }
        scale = min((bounds.width - 16) / CGFloat(d.width), (bounds.height - 16) / CGFloat(d.height))
        origin = CGPoint(x: (bounds.width - CGFloat(d.width) * scale) / 2, y: (bounds.height - CGFloat(d.height) * scale) / 2)
        // Debug hook for snapshots: ASTRO_ZOOM=S fits to S screen points per image pixel, centered.
        if let z = ProcessInfo.processInfo.environment["ASTRO_ZOOM"].flatMap(Double.init) {
            scale = CGFloat(z)
            origin = CGPoint(x: (bounds.width - CGFloat(d.width) * scale) / 2, y: (bounds.height - CGFloat(d.height) * scale) / 2)
        }
        needsDisplay = true
    }

    private func zoom(to s: CGFloat, about p: CGPoint) {
        let img = toImage(p)
        scale = min(max(s, 0.01), 40)
        origin = CGPoint(x: p.x - img.x * scale, y: p.y - img.y * scale)
        needsDisplay = true
    }

    func toImage(_ p: CGPoint) -> CGPoint { CGPoint(x: (p.x - origin.x) / scale, y: (p.y - origin.y) / scale) }
    func toView(_ p: CGPoint) -> CGPoint { CGPoint(x: origin.x + p.x * scale, y: origin.y + p.y * scale) }

    override func setFrameSize(_ newSize: NSSize) {
        let old = bounds.size
        super.setFrameSize(newSize)
        // Keep the image center where it was.
        origin.x += (newSize.width - old.width) / 2
        origin.y += (newSize.height - old.height) / 2
    }

    // MARK: - Drawing

    override func draw(_ dirty: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clip(to: bounds)
        ctx.setFillColor(Theme.rgb(0x08090A).cgColor)
        ctx.fill(bounds)
        guard let d = display else { return }

        // The visible part of the image, in image pixels.
        let tl = toImage(.zero), br = toImage(CGPoint(x: bounds.maxX, y: bounds.maxY))
        let x0 = max(0, floor(tl.x)), y0 = max(0, floor(tl.y))
        let x1 = min(CGFloat(d.width), ceil(br.x)), y1 = min(CGFloat(d.height), ceil(br.y))
        if x1 > x0 && y1 > y0 {
            // Draw only the visible part of the image. At a low zoom the image is a reduced one, 1/level of
            // the frame's size, so a 61 MP frame is not stretched and resampled on every redraw.
            let device = scale * (window?.backingScaleFactor ?? 2)
            let img = d.image
            let lv = CGFloat(d.level)
            let crop = CGRect(x: floor(x0 / lv), y: floor(y0 / lv), width: ceil((x1 - x0) / lv) + 1, height: ceil((y1 - y0) / lv) + 1)
                .intersection(CGRect(x: 0, y: 0, width: img.width, height: img.height))
            if let part = img.cropping(to: crop) {
                let dest = CGRect(x: origin.x + crop.minX * lv * scale, y: origin.y + crop.minY * lv * scale,
                                  width: crop.width * lv * scale, height: crop.height * lv * scale)
                ctx.saveGState()
                ctx.interpolationQuality = device * lv >= 1 ? .none : .medium
                // The view is flipped; CGImage draws with row 0 at the bottom, so flip it back.
                ctx.translateBy(x: dest.minX, y: dest.maxY)
                ctx.scaleBy(x: 1, y: -1)
                ctx.draw(part, in: CGRect(x: 0, y: 0, width: dest.width, height: dest.height))
                ctx.restoreGState()
            }
            wantLevel(device)
        }
        drawOverlays(ctx, d)
    }

    /// Asks the model for the reduction that suits the zoom: the largest power of two, up to 16, that still leaves
    /// at least one image pixel per screen pixel. Done after drawing, so a zoom is never held up by a render.
    private func wantLevel(_ device: CGFloat) {
        var k = 1
        while k < 16 && CGFloat(k * 2) * device <= 1 { k *= 2 }
        guard let m = model, m.displayLevel != k else { return }
        DispatchQueue.main.async { [weak m] in m?.requestLevel(k) }
    }

    private func drawOverlays(_ ctx: CGContext, _ d: DisplayImage) {
        guard let m = model else { return }
        let sky = Theme.rgb(0x9FA8F5).cgColor, orange = Theme.rgb(0xE69F00).cgColor
        if m.showGrid, let f = m.frame {
            // Lines every gridSize sensor pixels from the sensor's corner, so the grid stays put on the sensor
            // when a subframe is read out. Too dense to see (under 4 points apart) is not drawn.
            let n = CGFloat(max(m.gridSize, 1))
            let stepX = n / CGFloat(f.binX) * scale, stepY = n / CGFloat(f.binY) * scale
            if stepX >= 4 && stepY >= 4 {
                let a = toView(.zero), z = toView(CGPoint(x: d.width, y: d.height))
                var segs: [CGPoint] = []
                let kx0 = Int(ceil(CGFloat(f.x) / n)), kx1 = Int(floor(CGFloat(f.x + d.width * f.binX) / n))
                if kx0 <= kx1 { for k in kx0...kx1 {
                    let x = toView(CGPoint(x: (CGFloat(k) * n - CGFloat(f.x)) / CGFloat(f.binX), y: 0)).x
                    if x >= bounds.minX && x <= bounds.maxX { segs += [CGPoint(x: x, y: a.y), CGPoint(x: x, y: z.y)] }
                } }
                let ky0 = Int(ceil(CGFloat(f.y) / n)), ky1 = Int(floor(CGFloat(f.y + d.height * f.binY) / n))
                if ky0 <= ky1 { for k in ky0...ky1 {
                    let y = toView(CGPoint(x: 0, y: (CGFloat(k) * n - CGFloat(f.y)) / CGFloat(f.binY))).y
                    if y >= bounds.minY && y <= bounds.maxY { segs += [CGPoint(x: a.x, y: y), CGPoint(x: z.x, y: y)] }
                } }
                ctx.setStrokeColor(sky.copy(alpha: 0.55)!)
                ctx.setLineWidth(1)
                ctx.strokeLineSegments(between: segs)
            }
        }
        if let r = subframeRect() {
            if r.width < bounds.width * 3 {
                ctx.setStrokeColor(orange.copy(alpha: subDrag != nil ? 1 : 0.8)!)
                ctx.setLineWidth(subDrag != nil ? 2 : 1)
                ctx.setLineDash(phase: 0, lengths: [6, 4])
                ctx.stroke(r)
                ctx.setLineDash(phase: 0, lengths: [])
                let label = NSAttributedString(string: "readout region", attributes: [.font: NSFont.systemFont(ofSize: 10.5),
                                                                                       .foregroundColor: NSColor(cgColor: orange)!])
                label.draw(at: CGPoint(x: r.minX + 3, y: r.minY - 15))
            }
        }
        if let b = m.box {
            let a = toView(CGPoint(x: b.x, y: b.y)), z = toView(CGPoint(x: b.x + b.width, y: b.y + b.height))
            ctx.setStrokeColor(sky)
            ctx.setLineWidth(1.5)
            ctx.stroke(CGRect(x: a.x, y: a.y, width: z.x - a.x, height: z.y - a.y))
        }
        if let s = m.star {
            let c = toView(CGPoint(x: s.x + 0.5, y: s.y + 0.5))
            func circle(_ r: CGFloat) -> CGRect { CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r) }
            if m.showAnnulus {
                // The flux aperture as a solid circle; the sky annulus shaded between two thin circles.
                let ra = CGFloat(s.aperture) * scale, r0 = CGFloat(s.skyInner) * scale, r1 = CGFloat(s.skyOuter) * scale
                ctx.saveGState()
                ctx.addEllipse(in: circle(r1)); ctx.addEllipse(in: circle(r0))
                ctx.setFillColor(Theme.rgb(0x9FA8F5).withAlphaComponent(0.18).cgColor)
                ctx.fillPath(using: .evenOdd)
                ctx.restoreGState()
                ctx.setStrokeColor(sky)
                ctx.setLineWidth(1)
                ctx.strokeEllipse(in: circle(r0)); ctx.strokeEllipse(in: circle(r1))
                ctx.setStrokeColor(orange)
                ctx.setLineWidth(1.5)
                ctx.strokeEllipse(in: circle(ra))
            } else {
                let r = max(8, CGFloat(s.fwhm) * scale * 1.5)
                ctx.setStrokeColor(orange)
                ctx.setLineWidth(1.5)
                ctx.strokeEllipse(in: circle(r))
            }
        }
    }

    /// The readout region set for the next exposure, in view coordinates, when a subframe is on.
    private func subframeRect() -> CGRect? {
        guard let m = model, m.useSubframe, let f = m.frame else { return nil }
        let s = m.clampedSubframe()
        let a = toView(CGPoint(x: CGFloat(s.x - f.x) / CGFloat(f.binX), y: CGFloat(s.y - f.y) / CGFloat(f.binY)))
        let z = toView(CGPoint(x: CGFloat(s.x + s.width - f.x) / CGFloat(f.binX), y: CGFloat(s.y + s.height - f.y) / CGFloat(f.binY)))
        return CGRect(x: a.x, y: a.y, width: z.x - a.x, height: z.y - a.y)
    }

    /// Which part of the readout region is under the point: edges within 6 points, or the inside.
    private func subframeHit(_ p: CGPoint) -> (left: Bool, right: Bool, top: Bool, bottom: Bool)? {
        guard let r = subframeRect(), r.insetBy(dx: -6, dy: -6).contains(p) else { return nil }
        let left = abs(p.x - r.minX) <= 6, right = abs(p.x - r.maxX) <= 6
        let top = abs(p.y - r.minY) <= 6, bottom = abs(p.y - r.maxY) <= 6
        if left || right || top || bottom { return (left, right, top, bottom) }
        return r.contains(p) ? (true, true, true, true) : nil
    }

    /// Which photometry circle is within 6 points of the pointer, when the annulus is shown.
    private func ringHit(_ p: CGPoint) -> Int? {
        guard let m = model, m.showAnnulus, let s = m.star else { return nil }
        let c = toView(CGPoint(x: s.x + 0.5, y: s.y + 0.5))
        let d = hypot(p.x - c.x, p.y - c.y)
        let radii = [s.aperture, s.skyInner, s.skyOuter].map { CGFloat($0) * scale }
        let best = radii.enumerated().min { abs($0.element - d) < abs($1.element - d) }!
        return abs(best.element - d) <= 6 ? best.offset : nil
    }

    private func cursor(_ p: CGPoint) -> NSCursor? {
        if ringHit(p) != nil { return .crosshair }
        return subframeCursor(p)
    }

    /// Sets the dragged circle's radius to the pointer's distance from the source, to the half pixel.
    private func dragRing(to p: CGPoint) {
        guard let i = ringDrag, let m = model, let s = m.star else { return }
        let q = toImage(p)
        let bin = CGFloat(m.frame?.binX ?? 1)                     // the radii are kept in sensor pixels
        let r = (hypot(q.x - (s.x + 0.5), q.y - (s.y + 0.5)) * bin * 2).rounded() / 2
        switch i {
        case 0: m.setAperture(r)
        case 1: m.setSkyInner(r)
        default: m.setSkyOuter(r)
        }
        needsDisplay = true
    }

    private func subframeCursor(_ p: CGPoint) -> NSCursor? {
        guard let h = subframeHit(p) else { return nil }
        if h.left && h.right && h.top && h.bottom { return .openHand }
        if (h.left || h.right) && (h.top || h.bottom) { return .crosshair }
        return (h.left || h.right) ? .resizeLeftRight : .resizeUpDown
    }

    // MARK: - Mouse

    override func scrollWheel(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        // Scrolling always zooms about the pointer; a click and drag pans.
        let dy = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY / 40 : e.scrollingDeltaY / 6
        zoom(to: scale * pow(1.25, dy), about: p)
    }

    override func magnify(with e: NSEvent) {
        zoom(to: scale * (1 + e.magnification), about: convert(e.locationInWindow, from: nil))
    }

    private var pendingClick: DispatchWorkItem?

    override func mouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        moved = false
        if e.clickCount == 2 { pendingClick?.cancel(); pendingClick = nil; fit(); return }
        if e.modifierFlags.contains(.shift) { boxStart = toImage(p); return }
        if let i = ringHit(p) { ringDrag = i; return }
        if let h = subframeHit(p), let m = model {
            subDrag = (h.left, h.right, h.top, h.bottom, toImage(p), m.clampedSubframe())
            if h.left && h.right && h.top && h.bottom { NSCursor.closedHand.set() }
            needsDisplay = true
            return
        }
        dragStart = p; dragOrigin = origin
    }

    /// Moves the readout region (a drag inside it) or one or two of its edges (a drag on an edge or corner),
    /// in sensor pixels, kept on the sensor and at least 16 pixels on a side.
    private func dragSubframe(to p: CGPoint) {
        guard let d = subDrag, let m = model, let f = m.frame else { return }
        let q = toImage(p)
        let dx = Int(((q.x - d.start.x) * CGFloat(f.binX)).rounded()), dy = Int(((q.y - d.start.y) * CGFloat(f.binY)).rounded())
        let w = m.props?.width ?? 6248, h = m.props?.height ?? 4176
        var x0 = d.sub.x, y0 = d.sub.y, x1 = d.sub.x + d.sub.width, y1 = d.sub.y + d.sub.height
        if d.left && d.right && d.top && d.bottom {
            let mx = min(max(dx, -x0), w - x1), my = min(max(dy, -y0), h - y1)
            x0 += mx; x1 += mx; y0 += my; y1 += my
        } else {
            if d.left { x0 = min(max(0, x0 + dx), x1 - 16) }
            if d.right { x1 = max(min(w, x1 + dx), x0 + 16) }
            if d.top { y0 = min(max(0, y0 + dy), y1 - 16) }
            if d.bottom { y1 = max(min(h, y1 + dy), y0 + 16) }
        }
        m.subframe = Subframe(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        needsDisplay = true
    }

    override func mouseDragged(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        moved = true
        if ringDrag != nil {
            dragRing(to: p)
        } else if subDrag != nil {
            dragSubframe(to: p)
        } else if let b = boxStart, let d = display {
            let q = toImage(p)
            let x0 = Int(max(0, min(b.x, q.x))), y0 = Int(max(0, min(b.y, q.y)))
            let x1 = Int(min(CGFloat(d.width), max(b.x, q.x))), y1 = Int(min(CGFloat(d.height), max(b.y, q.y)))
            if x1 - x0 >= 2 && y1 - y0 >= 2 { model?.box = PixelRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0) }
        } else if let s = dragStart {
            origin = CGPoint(x: dragOrigin.x + p.x - s.x, y: dragOrigin.y + p.y - s.y)
            needsDisplay = true
        }
        hoverUpdate(p)
    }

    override func mouseUp(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        if ringDrag != nil {
            ringDrag = nil
            (cursor(p) ?? .arrow).set()
            return
        }
        if subDrag != nil {
            subDrag = nil
            needsDisplay = true
            (cursor(p) ?? .arrow).set()
            return
        }
        if !moved && e.clickCount == 1, display != nil {
            if boxStart != nil { model?.box = nil }
            else {
                // Wait briefly, so the first click of a double-click (fit) measures nothing.
                let q = toImage(p)
                pendingClick?.cancel()
                let work = DispatchWorkItem { [weak self] in self?.model?.measureStar(at: q); self?.pendingClick = nil }
                pendingClick = work
                DispatchQueue.main.asyncAfter(deadline: .now() + min(NSEvent.doubleClickInterval, 0.3), execute: work)
            }
        }
        boxStart = nil
        dragStart = nil
    }

    override func rightMouseDown(with e: NSEvent) {
        let menu = NSMenu()
        menu.addItem(withTitle: "Fit to Window", action: #selector(menuFit), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Clear Box", action: #selector(menuClearBox), keyEquivalent: "")
        menu.addItem(withTitle: "Clear Source", action: #selector(menuClearStar), keyEquivalent: "")
        for item in menu.items { item.target = self }
        NSMenu.popUpContextMenu(menu, with: e, for: self)
    }

    @objc private func menuFit() { fit() }
    @objc private func menuClearBox() { model?.box = nil }
    @objc private func menuClearStar() { model?.measureStar(at: nil) }

    override func cursorUpdate(with event: NSEvent) {
        (cursor(convert(event.locationInWindow, from: nil)) ?? .arrow).set()
    }

    override func mouseMoved(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        (cursor(p) ?? .arrow).set()
        hoverUpdate(p)
    }
    override func mouseExited(with e: NSEvent) { model?.pointer.at = nil }

    private func hoverUpdate(_ p: CGPoint) {
        guard let m = model else { return }
        let q = toImage(p)
        let x = Int(floor(q.x)), y = Int(floor(q.y))
        m.pointer.at = m.pixel(x, y).map { (x, y, $0) }
    }
}
