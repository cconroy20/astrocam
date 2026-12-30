// Draws the Atik Camera icon (1024 px PNG).
//   swift make_icon.swift out.png
// A front view of a round Atik camera body (dark red) with a black sensor window, on the Shortlist navy tile.
// Palette: navy tile, Atik red #7A1E24, sky blue #58C4FF, amber #FFB547.
import AppKit

let size: CGFloat = 1024

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}
let sky = rgb(0x58C4FF), amber = rgb(0xFFB547)

func disc(_ c: NSPoint, _ r: CGFloat) -> NSBezierPath {
    NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
}
func star(_ c: NSPoint, _ r: CGFloat, _ color: NSColor) {
    let p = NSBezierPath()
    for k in 0..<8 {
        let ang = CGFloat.pi / 2 + CGFloat(k) * .pi / 4
        let rr = k % 2 == 0 ? r : r * 0.28
        let q = NSPoint(x: c.x + rr * cos(ang), y: c.y + rr * sin(ang))
        k == 0 ? p.move(to: q) : p.line(to: q)
    }
    p.close(); color.setFill(); p.fill()
    NSGradient(colors: [color.withAlphaComponent(0.35), color.withAlphaComponent(0)])!
        .draw(fromCenter: c, radius: 0, toCenter: c, radius: r * 1.8, options: [])
}

func render() -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let tileRect = NSRect(x: 100, y: 100, width: 824, height: 824)
    NSGraphicsContext.saveGraphicsState()
    NSBezierPath(roundedRect: tileRect, xRadius: 186, yRadius: 186).addClip()
    rgb(0x060B1C).setFill(); tileRect.fill()
    NSGradient(colors: [rgb(0x1D3366), rgb(0x0E1A3B), rgb(0x060B1C)], atLocations: [0, 0.55, 1], colorSpace: .sRGB)!
        .draw(fromCenter: NSPoint(x: 560, y: 600), radius: 0, toCenter: NSPoint(x: 512, y: 512), radius: 640, options: [])

    // Stars
    star(NSPoint(x: 220, y: 770), 34, sky)
    star(NSPoint(x: 800, y: 810), 26, amber)
    star(NSPoint(x: 810, y: 250), 22, sky)
    star(NSPoint(x: 235, y: 245), 20, amber)

    let c = NSPoint(x: 512, y: 512)
    // Body: shadow, rim, red face with highlight.
    NSGraphicsContext.saveGraphicsState()
    let sh = NSShadow()
    sh.shadowColor = NSColor(white: 0, alpha: 0.55); sh.shadowBlurRadius = 40; sh.shadowOffset = NSSize(width: 0, height: -20)
    sh.set(); rgb(0x4A1216).setFill(); disc(c, 300).fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(colors: [rgb(0xB5434B), rgb(0x7A1E24), rgb(0x4A1216)], atLocations: [0, 0.5, 1], colorSpace: .sRGB)!
        .draw(in: disc(c, 300), angle: -60)
    let face = disc(c, 262)
    NSGradient(colors: [rgb(0x9A3038), rgb(0x7A1E24)], atLocations: [0, 1], colorSpace: .sRGB)!
        .draw(in: face, angle: -70)
    NSColor(white: 1, alpha: 0.18).setStroke(); face.lineWidth = 5; face.stroke()

    // Black bore with a steel ring.
    rgb(0xC9CFDB).setFill(); disc(c, 200).fill()
    rgb(0x2A2E38).setFill(); disc(c, 186).fill()
    rgb(0x020306).setFill(); disc(c, 168).fill()
    NSGradient(colors: [rgb(0x0C1428), rgb(0x020306)])!.draw(in: disc(c, 150), relativeCenterPosition: NSPoint(x: 0.3, y: 0.3))

    // Sky-blue reflection arc, upper left inside the bore.
    let arc = NSBezierPath()
    arc.appendArc(withCenter: c, radius: 128, startAngle: 110, endAngle: 170)
    arc.lineWidth = 22; arc.lineCapStyle = .round
    sky.withAlphaComponent(0.85).setStroke(); arc.stroke()
    NSGraphicsContext.restoreGraphicsState()   // tile clip

    NSColor(white: 1, alpha: 0.08).setStroke()
    let edge = NSBezierPath(roundedRect: tileRect.insetBy(dx: 1.5, dy: 1.5), xRadius: 185, yRadius: 185)
    edge.lineWidth = 3; edge.stroke()
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let args = CommandLine.arguments
let out = args.count > 1 ? args[1] : "icon.png"
try! render().representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
