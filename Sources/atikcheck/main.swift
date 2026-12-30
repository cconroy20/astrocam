import Foundation
import AtikCore

// Smoke test for the Swift camera layer.
//   atikcheck                 SDK version and cameras on USB
//   atikcheck info            connect to the first camera and print its state
//   atikcheck expose S FILE   take one S-second frame with the first camera and write FILE
//   atikcheck sim [FILE]      run the simulated camera, check the FITS round trip and star measurement

func run(_ cam: CameraBackend, seconds: Double, kind: FrameKind = .light) throws -> Frame {
    try cam.begin(exposure: seconds, kind: kind, bin: 1, subframe: nil)
    let t0 = Date()
    while !cam.poll().ready {
        Thread.sleep(forTimeInterval: 0.02)
        if Date().timeIntervalSince(t0) > seconds + 30 { throw AtikError("timed out waiting for the image") }
    }
    var f = try cam.finish()
    f.gain = try cam.gainState()
    f.speed = try cam.readoutSpeed()
    print(String(format: "frame %dx%d in %.2f s", f.width, f.height, Date().timeIntervalSince(t0)))
    return f
}

func describe(_ f: Frame) {
    let s = ImageStats.compute(f)
    print(String(format: "min %d  max %d  mean %.1f  median %.0f  std %.1f  saturated %d", s.min, s.max, s.mean, s.median, s.std, s.saturated))
}

let args = Array(CommandLine.arguments.dropFirst())
do {
    switch args.first {
    case nil:
        print("Atik SDK version \(AtikSDK.version)")
        let devs = AtikSDK.devices()
        if devs.isEmpty { print("no cameras found") }
        for d in devs { print("  [\(d.index)] \(d.name)  serial \(d.serial)") }
    case "exptest":
        // Does the camera honor the exposure time? For each time: the time the camera reports, the wall time
        // from start to image ready, and the median and 99th percentile of the frame.
        guard let d = AtikSDK.devices().first else { throw AtikError("no cameras found") }
        let cam = try AtikSDKCamera(device: d)
        defer { cam.close(); AtikSDK.shutdown() }
        let times = args.count > 1 ? args.dropFirst().compactMap(Double.init) : [0.001, 0.01, 0.1, 1, 3]
        print("  set (s)   reported (s)   wall (s)   median   p99     max")
        for t in times {
            try cam.begin(exposure: t, kind: .light, bin: 1, subframe: nil)
            let t0 = Date()
            while !cam.poll().ready { Thread.sleep(forTimeInterval: 0.005) }
            let wall = Date().timeIntervalSince(t0)
            let f = try cam.finish()
            let st = ImageStats.compute(f)
            print(String(format: "  %-9g %-14.6g %-10.3f %-8.0f %-7d %d", t, f.exposure, wall, st.median, st.percentile(0.99), st.max))
        }
    case "info", "expose":
        guard let d = AtikSDK.devices().first else { throw AtikError("no cameras found") }
        let cam = try AtikSDKCamera(device: d)
        defer { cam.close(); AtikSDK.shutdown() }
        let p = cam.properties
        print("\(p.model)  serial \(p.serial)  \(p.width)x\(p.height) at \(p.pixelX) µm")
        let c = try cam.cooling()
        print("sensor \(c.temperature.map { String(format: "%.2f C", $0) } ?? "?")  cooler on \(c.on)  power \(c.power ?? -1)")
        if let g = try cam.gainState() {
            print("gain mode \(g.mode.rawValue)  gain \(g.active.gain)  offset \(g.active.offset)  custom range \(g.gainMin)–\(g.gainMax)")
        }
        if let r = try cam.readoutSpeed() { print("readout \(r.short)") }
        if args.first == "info" {
            let caps = cam.capabilities()
            print(String(format: "camera flags 0x%x  cooling flags 0x%x  color %@  continuous %@  fast %@", caps.cameraFlags,
                         caps.coolingFlags, caps.color ? "yes" : "no", caps.continuousSupported ? "yes" : "no", caps.fastMode ? "yes" : "no"))
            print("  has: " + caps.cameraList.filter(\.1).map(\.0).joined(separator: ", "))
            print("  cooler range \(c.minLevel)–\(c.maxLevel), level \(c.level)")
            let a = cam.advanced()
            for o in a.options { print("  option \(o.id) \(o.name): \(o.display)   [\(o.hex)]") }
            print("  processing \(a.processing.map(String.init) ?? "n/a")  window heater \(a.windowHeater.map(String.init) ?? "n/a")  dark mode \(a.darkMode ?? false)  continuous \(a.continuous.map { $0 ? "on" : "off" } ?? "n/a")")
        }
        if args.first == "expose" {
            let secs = args.count > 1 ? Double(args[1]) ?? 0.001 : 0.001
            let f = try run(cam, seconds: secs)
            describe(f)
            if args.count > 2 {
                let url = URL(fileURLWithPath: args[2])
                try FITS.write(f, to: url)
                print("wrote \(url.path)")
            }
        }
    case "sim":
        let cam = SimulatedCamera()
        try cam.setCooling(-10)
        let f = try run(cam, seconds: 0.2)
        describe(f)
        let url = URL(fileURLWithPath: args.count > 1 ? args[1] : NSTemporaryDirectory() + "atikcheck_sim.fits")
        try FITS.write(f, to: url)
        let back = try FITS.read(url)
        print("FITS round trip \(back.pixels == f.pixels ? "identical" : "DIFFERS")  \(back.width)x\(back.height)  EXPTIME \(back.header["EXPTIME"] ?? "?")")
        // Measure the brightest pixel's star.
        let i = f.pixels.indices.max { f.pixels[$0] < f.pixels[$1] }!
        if let m = StarMeter.measure(f, x: Double(i % f.width), y: Double(i / f.width)) {
            print(String(format: "star at (%.2f, %.2f)  FWHM %.2f px  HFD %.2f px  peak %.0f  sky %.0f  SNR %.0f  saturated %@",
                         m.x, m.y, m.fwhm, m.hfd, m.peak, m.sky, m.snr, m.saturated ? "yes" : "no"))
        }
        let t0 = Date()
        let s = ImageStats.compute(f)
        let t1 = Date()
        _ = Render.image(f, black: Double(s.percentile(0.001)), white: Double(s.percentile(0.999)), stretch: .asinh)
        print(String(format: "stats %.0f ms, render %.0f ms", 1000 * t1.timeIntervalSince(t0), 1000 * Date().timeIntervalSince(t1)))
    default:
        print("usage: atikcheck [info | expose SECONDS [FILE] | exptest [SECONDS ...] | sim [FILE]]")
    }
} catch {
    print("error: \(error.localizedDescription)")
    exit(1)
}
