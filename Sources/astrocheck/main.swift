import Foundation
import AstroCore

// Smoke test for the Swift camera layer.
//   astrocheck                  list the cameras on USB, Atik and Chameleon (Aravis) alike
//   astrocheck info [N]         connect to camera N (default 0) and print its settings
//   astrocheck expose S [FILE]  one S-second frame, with min, max and mean; FILE gets a FITS copy
//   astrocheck exptest [S ...]  frames at several exposures; checks the exposure read back
//   astrocheck live [S [N]]     N frames (default 30) of a live stream at S seconds, with the frame rate
//   astrocheck region S BIN [X Y W H]  one frame at a bin and subframe (unbinned pixels), with its size and origin
//   astrocheck abort S          start an S-second exposure, abort it after 2 s, then take a short one to check recovery
//   astrocheck cool T [SECONDS]  cool to T C for SECONDS (default 30), print temperature and power every 5 s, then switch the cooler off
//   astrocheck net              list the cameras a network broadcast finds (GigE Vision), with the time it took
//   astrocheck trigger S N      N software-triggered single exposures of S seconds, with the time of each
//   astrocheck armed            the trigger caps, then a button trigger, an external trigger that never comes (canceled), and Software again
//   astrocheck change           Aravis: changes gain and exposure during a live stream and while armed for a trigger, and
//                               checks that the first frame after each change was taken with the new settings
//   astrocheck packet           GigE: changes the packet size between triggered exposures and while one waits
//   astrocheck alive [S]        asks for S seconds (default 20) whether the camera is still there; unplug or restart it meanwhile
//   astrocheck cancel           start a long exposure and a live stream, cancel each, and time how fast it returns
//   astrocheck sim [FILE]       run the simulated camera, check the FITS round trip and star measurement
// Set ASTRO_CAMERA=N to choose camera N from the list for every command. Set ASTRO_NETWORK=1 to add GigE Vision
// discovery to the scan, and ASTRO_IP=a.b.c.d to connect to a GigE Vision camera by address, without a scan.

func run(_ cam: CameraBackend, seconds: Double, kind: FrameKind = .light, bin: Int = 1, subframe: Subframe? = nil) throws -> Frame {
    try cam.begin(exposure: seconds, kind: kind, bin: bin, subframe: subframe)
    let t0 = Date()
    while !cam.poll().ready {
        Thread.sleep(forTimeInterval: 0.005)
        if Date().timeIntervalSince(t0) > seconds + 30 { cam.abort(); throw CameraError("timed out waiting for the image") }
    }
    let f = try cam.finish()
    print(String(format: "frame %dx%d, %d-bit %@, in %.3f s", f.width, f.height, f.bitDepth, f.pixelFormat, Date().timeIntervalSince(t0)))
    return f
}

func pick(_ n: Int? = nil) throws -> (DeviceInfo, CameraBackend) {
    if let ip = ProcessInfo.processInfo.environment["ASTRO_IP"] {
        guard let a = Network.parse(address: ip) else { throw CameraError("ASTRO_IP \(ip) is not an IPv4 address") }
        let d = Network.device(address: a)
        return (d, try Devices.open(d))
    }
    let devs = Devices.scan() + Network.devices()
    let i = n ?? Int(ProcessInfo.processInfo.environment["ASTRO_CAMERA"] ?? "") ?? 0
    guard devs.indices.contains(i) else { throw CameraError("no camera \(i): \(devs.count) found") }
    return (devs[i], try Devices.open(devs[i]))
}

func describe(_ f: Frame) {
    let s = ImageStats.compute(f)
    print(String(format: "min %d  max %d  mean %.1f  median %.0f  std %.1f  saturated %d", s.min, s.max, s.mean, s.median, s.std, s.saturated))
}

let args = Array(CommandLine.arguments.dropFirst())
if ProcessInfo.processInfo.environment["ASTRO_NETWORK"] == "1" || args.first == "net" { Network.discoveryOverride = true }
do {
    switch args.first {
    case nil:
        print("Atik SDK \(AtikSDK.version), Aravis \(Aravis.version), ZWO ASI SDK \(ZWOSDK.version), Moravian gxccd \(MoravianSDK.version)")
        let devs = Devices.scan() + Network.devices()
        if devs.isEmpty { print("no cameras found") }
        for (i, d) in devs.enumerated() { print("  [\(i)] \(d.driver.rawValue)  \(d.name)  serial \(d.serial)") }
    case "net":
        let t0 = Date()
        let found = Network.devices()
        print(String(format: "network discovery %@: %d camera(s) in %.2f s", Network.discoveryEnabled ? "on" : "off", found.count, Date().timeIntervalSince(t0)))
        for d in found { print("  \(d.name)  serial \(d.serial)  address \(d.address)  id \(d.deviceID)") }
    case "scantime":
        // The USB scan alone, with network discovery off; then while a network scan runs on another queue.
        func usb() -> Double { let t = Date(); _ = Devices.scan(retry: false); return Date().timeIntervalSince(t) }
        Network.discoveryOverride = false
        _ = usb()
        let off = (0..<3).map { _ in usb() }
        Network.discoveryOverride = true
        let g = DispatchGroup()
        var netTime = 0.0, netCount = 0
        g.enter()
        DispatchQueue.global().async { let t = Date(); netCount = Network.devices().count; netTime = Date().timeIntervalSince(t); g.leave() }
        Thread.sleep(forTimeInterval: 0.1)
        let during = usb()
        g.wait()
        print(String(format: "USB scan, network off: %.3f %.3f %.3f s", off[0], off[1], off[2]))
        print(String(format: "USB scan during a network scan: %.3f s; the network scan took %.3f s and found %d", during, netTime, netCount))
    case "trigger":
        let (_, cam) = try pick()
        defer { cam.close(); Devices.shutdown() }
        let secs = args.count > 1 ? Double(args[1]) ?? 0.05 : 0.05
        let n = args.count > 2 ? Int(args[2]) ?? 3 : 3
        for _ in 0..<n {
            let t0 = Date()
            let f = try run(cam, seconds: secs)
            describe(f)
            print(String(format: "  exposure reported %.4f s, wall %.3f s, bayer %@", f.exposure, Date().timeIntervalSince(t0), f.bayerPattern ?? "none"))
        }
        for w in cam.takeWarnings() { print("warning: \(w)") }
    case "armed":
        let (_, cam) = try pick()
        defer { cam.close(); Devices.shutdown() }
        let k = cam.capabilities()
        guard let t = k.trigger else { print("no trigger caps"); break }
        print("trigger: sources \(t.sources.map(\.label)), lines \(t.lines), modes \(t.modes.map { "\($0.type.rawValue)/\($0.polarity.rawValue)" }), delay \(String(describing: t.delayRange))")
        if let o = k.strobe { print("output: lines \(o.lines), sources \(o.sources), inverter \(o.hasInverter)") }
        let feats = cam.advanced().features
        print("features: \(feats.map { "\($0.id)=\($0.value)" })")
        // Button: armed, waits, then the soft trigger starts the exposure.
        try cam.setTrigger(TriggerSetup(source: .manual))
        try cam.begin(exposure: 0.05, kind: .light, bin: 1, subframe: nil)
        var p = cam.poll()
        print("button: waiting \(p.awaitingTrigger), phase \(p.phase)")
        Thread.sleep(forTimeInterval: 0.6)
        p = cam.poll()
        print("button, 0.6 s later: waiting \(p.awaitingTrigger), ready \(p.ready)")
        try cam.sendSoftTrigger()
        let t0 = Date()
        while !cam.poll().ready { Thread.sleep(forTimeInterval: 0.005); if Date().timeIntervalSince(t0) > 10 { print("button: no frame"); break } }
        if let f = try? cam.finish() { print(String(format: "button frame %dx%d, trigger %@, %.3f s after the button", f.width, f.height, f.trigger ?? "-", Date().timeIntervalSince(t0))) }
        // External: arms and waits; no signal comes, so it stays waiting until canceled.
        if t.external {
            var ext = TriggerSetup(source: .external, type: .edge, polarity: .high, line: t.lines.first ?? "", delay: t.delayRange == nil ? 0 : 100)
            ext = t.clamped(ext)
            try cam.setTrigger(ext)
            try cam.begin(exposure: 0.05, kind: .light, bin: 1, subframe: nil)
            Thread.sleep(forTimeInterval: 1.5)
            p = cam.poll()
            print("external (\(ext.summary)): after 1.5 s waiting \(p.awaitingTrigger), ready \(p.ready)")
            let t1 = Date(); cam.cancel(); cam.abort()
            print(String(format: "external canceled in %.3f s", Date().timeIntervalSince(t1)))
        }
        try cam.setTrigger(TriggerSetup())
        let f = try run(cam, seconds: 0.05)
        describe(f)
        print("software exposure after the others works, trigger \(f.trigger ?? "-")")
        for w in cam.takeWarnings() { print("warning: \(w)") }
    case "change":
        let (_, cam) = try pick()
        defer { cam.close(); Devices.shutdown() }
        guard var s = try cam.settings() else { print("not an Aravis camera"); break }
        func live() throws -> Double {
            let end = Date().addingTimeInterval(5)
            while Date() < end { if let f = try cam.nextFrame(timeout: 0.2) { return ImageStats.compute(f).mean } }
            throw CameraError("no live frame in 5 s")
        }
        // The mean of the first frame after a change, next to the mean once the stream has settled and before the change.
        func step(_ what: String, _ change: () throws -> Void) throws {
            let before = try live()
            try change()
            let first = try live()
            for _ in 0..<5 { _ = try live() }
            let settled = try live()
            let ok = abs(first - settled) < 0.2 * abs(settled - before)
            print(String(format: "%@  %@: mean %.1f before, %.1f in the first frame after, %.1f settled", ok ? "PASS" : "FAIL", what, before, first, settled))
        }
        s.gain = 0
        s = try cam.apply(s)
        try cam.startLive(exposure: 0.02, bin: 1, subframe: nil)
        Thread.sleep(forTimeInterval: 0.3)
        try step("gain up") { s.gain = 6; s = try cam.apply(s) }
        Thread.sleep(forTimeInterval: 0.3)                     // lets frames queue, as with a busy app
        try step("gain down") { s.gain = 0; s = try cam.apply(s) }
        Thread.sleep(forTimeInterval: 0.3)
        try step("exposure up") { _ = try cam.setLiveExposure(0.2) }
        Thread.sleep(forTimeInterval: 0.3)
        try step("exposure down") { _ = try cam.setLiveExposure(0.02) }
        cam.stopLive()
        guard cam.capabilities().trigger != nil else { break }
        try cam.setTrigger(TriggerSetup(source: .manual))
        try cam.begin(exposure: 0.05, kind: .light, bin: 1, subframe: nil)
        s.gain = 3; s = try cam.apply(s)
        print((cam.poll().awaitingTrigger ? "PASS" : "FAIL") + "  still armed after a gain change")
        try cam.sendSoftTrigger()
        let t0 = Date()
        while !cam.poll().ready, Date().timeIntervalSince(t0) < 5 { Thread.sleep(forTimeInterval: 0.005) }
        let f = try? cam.finish()
        print((f != nil ? "PASS" : "FAIL") + "  the trigger gives a frame, gain \(f?.gainDB ?? -1) dB")
        try cam.setTrigger(TriggerSetup())
        for w in cam.takeWarnings() { print("warning: \(w)") }
    case "packet":
        // GigE: the packet size can change between triggered exposures, and not while one waits.
        let (_, cam) = try pick()
        defer { cam.close(); Devices.shutdown() }
        try cam.setTrigger(TriggerSetup(source: .manual))
        func one() throws {
            try cam.begin(exposure: 0.05, kind: .light, bin: 1, subframe: nil)
            try cam.sendSoftTrigger()
            let t0 = Date()
            while !cam.poll().ready, Date().timeIntervalSince(t0) < 5 { Thread.sleep(forTimeInterval: 0.005) }
            _ = try cam.finish()
        }
        try one()
        do { try cam.set(.gigePacketSize(1400)); print("PASS  the packet size changes between triggered frames") } catch { print("FAIL  \(error.localizedDescription)") }
        do { try one(); print("PASS  the next triggered frame arrives") } catch { print("FAIL  \(error.localizedDescription)") }
        try cam.begin(exposure: 0.05, kind: .light, bin: 1, subframe: nil)
        print(((try? cam.set(.gigePacketSize(1500))) == nil ? "PASS" : "FAIL") + "  a change is refused while a frame waits for its trigger")
        cam.cancel(); cam.abort()
        try cam.setTrigger(TriggerSetup())
    case "alive":
        // Asks once a second whether the camera is still there: pull the cable or restart the camera meanwhile.
        let (_, cam) = try pick()
        defer { cam.close(); Devices.shutdown() }
        let t0 = Date(), seconds = args.count > 1 ? Double(args[1]) ?? 20 : 20
        print("connected"); fflush(stdout)
        while cam.isAlive(), Date().timeIntervalSince(t0) < seconds { Thread.sleep(forTimeInterval: 0.25) }
        print(String(format: cam.isAlive() ? "still there after %.1f s" : "lost after %.1f s", Date().timeIntervalSince(t0)))
    case "cancel":
        let (_, cam) = try pick()
        defer { cam.close(); Devices.shutdown() }
        try cam.begin(exposure: 5, kind: .light, bin: 1, subframe: nil)
        Thread.sleep(forTimeInterval: 0.5)
        var t0 = Date()
        cam.cancel(); cam.abort()
        print(String(format: "exposure canceled in %.3f s", Date().timeIntervalSince(t0)))
        let f = try run(cam, seconds: 0.05)                    // the camera still works
        describe(f)
        if cam.supportsLive {
            try cam.startLive(exposure: 0.05, bin: 1, subframe: nil)
            var got = 0
            while got < 3 { if try cam.nextFrame(timeout: 0.2) != nil { got += 1 } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { cam.cancel() }
            t0 = Date()
            var frames = 0
            while Date().timeIntervalSince(t0) < 5, let f = try cam.nextFrame(timeout: 1) { frames += 1; _ = f }
            print(String(format: "live stream canceled after %.3f s (%d frames)", Date().timeIntervalSince(t0), frames))
            cam.stopLive()
        }
    case "exptest":
        // Does the camera honor the exposure time? For each time: the time the camera reports, the wall time
        // from start to image ready, and the median, 99th percentile and maximum of the frame.
        let (_, cam) = try pick()
        defer { cam.close(); Devices.shutdown() }
        let times = args.count > 1 ? args.dropFirst().compactMap(Double.init) : [0.001, 0.005, 0.02, 0.05]
        print("  set (s)   reported (s)  ratio   wall (s)   min  median  p99  max  mean")
        var bad = false
        for t in times {
            let f = try run(cam, seconds: t)
            let st = ImageStats.compute(f)
            let ratio = f.exposure / t
            if abs(ratio - 1) > 0.05 && t >= 0.0005 { bad = true }
            print(String(format: "  %-9g %-13.6g %-7.3f %.3f   %d  %.0f  %d  %d  %.1f", t, f.exposure, ratio, 0.0, st.min, st.median, st.percentile(0.99), st.max, st.mean))
        }
        print(bad ? "CHECK FAILED: a read-back exposure differs from the request by more than 5%" : "check passed: read-back exposures match the requests within 5%")
    case "format":
        // astrocheck format FORMAT [SECONDS [GAIN_DB]]: one frame in a pixel format, with the low bits of the counts
        let (_, cam) = try pick()
        defer { cam.close(); Devices.shutdown() }
        var st = try cam.settings() ?? CameraSettings()
        st.pixelFormat = args.count > 1 ? args[1] : "Mono16"
        if args.count > 3 { st.gain = Double(args[3]) ?? 0 }
        print("applied: \(try cam.apply(st))")
        let f = try run(cam, seconds: args.count > 2 ? Double(args[2]) ?? 0.02 : 0.02)
        describe(f)
        var low = 0
        for v in f.pixels { low |= Int(v) & 0xF }
        print("bit depth \(f.bitDepth); OR of the low four bits over all pixels: 0x\(String(low, radix: 16)); gain \(f.gainDB ?? -1) dB; Bayer pattern \(f.bayerPattern ?? "none")")
        if let out = ProcessInfo.processInfo.environment["ASTRO_FITS"] {
            try FITS.write(f, to: URL(fileURLWithPath: out), meta: FrameMeta())
            print("wrote \(out)")
        }
    case "longexp":
        // astrocheck longexp S...: exposures of seconds, with the frame-rate limit off; reports the time read back
        let (_, cam) = try pick()
        defer { cam.close(); Devices.shutdown() }
        var st = try cam.settings() ?? CameraSettings()
        st.frameRate = 0; st.pixelFormat = "Mono16"
        _ = try cam.apply(st)
        for t in args.dropFirst().compactMap(Double.init) {
            let t0 = Date()
            let f = try run(cam, seconds: t)
            print(String(format: "set %g s, read back %.4f s, wall %.2f s, median %.0f", t, f.exposure, Date().timeIntervalSince(t0), ImageStats.compute(f).median))
        }
    case "live":
        let (_, cam) = try pick()
        defer { cam.close(); Devices.shutdown() }
        guard cam.supportsLive else { throw CameraError("this camera has no live stream") }
        let secs = args.count > 1 ? Double(args[1]) ?? 0.02 : 0.02
        let n = args.count > 2 ? Int(args[2]) ?? 30 : 30
        // ASTRO_SUB=x,y,w,h and ASTRO_BIN=n give the stream a subframe (unbinned pixels) and a bin.
        let sr = (ProcessInfo.processInfo.environment["ASTRO_SUB"] ?? "").split(separator: ",").compactMap { Int($0) }
        let lb = Int(ProcessInfo.processInfo.environment["ASTRO_BIN"] ?? "") ?? 1
        try cam.startLive(exposure: secs, bin: lb, subframe: sr.count == 4 ? Subframe(x: sr[0], y: sr[1], width: sr[2], height: sr[3]) : nil)
        var got = 0, t0 = Date(), last = Date()
        while got < n {
            if let f = try cam.nextFrame(timeout: 0.1) {
                if got == 0 { t0 = Date() }
                got += 1; last = Date()
                if got == 1 || got == n { print("frame \(got): \(f.width)x\(f.height) exposure \(f.exposure) s"); describe(f) }
            } else if Date().timeIntervalSince(last) > secs + 5 { throw CameraError("no frame for \(secs + 5) s") }
        }
        let dt = Date().timeIntervalSince(t0)
        print(String(format: "%d frames in %.2f s: %.1f frames/s (camera reports %.1f)", n - 1, dt, Double(n - 1) / dt, cam.frameRate() ?? 0))
        cam.stopLive()
    case "info", "expose":
        let (d, cam) = try pick()
        defer { cam.close(); Devices.shutdown() }
        let p = cam.properties
        print("\(p.model)  serial \(p.serial)  driver \(d.driver.rawValue)  \(p.width)x\(p.height) at \(p.pixelX) µm  link \(p.linkSpeed.isEmpty ? "n/a" : p.linkSpeed)  ADC \(p.adcBits) bit")
        if d.driver == .aravis {
            if let k = cam.capabilities().chameleon {
                print(String(format: "exposure %.6g–%.6g s  gain %@ dB  formats %@  max bin %d  frame rate %@  black level %@  gamma %@",
                             k.exposureMin, k.exposureMax, k.hasGain ? "\(k.gainMin!)–\(k.gainMax!)" : "n/a", k.pixelFormats.joined(separator: ","), k.maxBin,
                             k.hasFrameRate ? "\(k.frameRateMin!)–\(k.frameRateMax!) Hz" : "n/a", k.hasBlackLevel ? "\(k.blackMin!)–\(k.blackMax!) %" : "n/a",
                             k.hasGamma ? "\(k.gammaMin!)–\(k.gammaMax!)" : "n/a"))
                print("  region steps x \(k.xIncrement) y \(k.yIncrement) w \(k.widthIncrement) h \(k.heightIncrement); mirror \(k.hasReverse)  bin mode \(k.hasBinningMode)  temperature \(cam.deviceTemperature().map { String(format: "%.1f C", $0) } ?? "n/a")")
            }
            if let s = try cam.settings() { print("settings: \(s)") }
            if let k = cam.capabilities().chameleon {
                print("  black level unit '\(k.blackUnit)'  decimation up to \(k.maxDecimation)  LUT \(k.hasLUT)  stored settings \(k.userSets)  GigE \(k.isGigE)")
            }
            if let g = cam.advanced().gige { print("  GigE: \(g)") }
        } else if d.driver == .zwo {
            let caps = cam.capabilities()
            if let k = caps.zwo {
                print(String(format: "exposure %.6g–%.6g s  bins %@  gain %d–%d  offset %d–%d  region steps w %d h %d  cooler %@ (target %d to %d C)  shutter %@  color %@",
                             k.exposureMin, k.exposureMax, k.bins.map(String.init).joined(separator: ","), k.gainMin, k.gainMax, k.offsetMin, k.offsetMax,
                             k.widthIncrement, k.heightIncrement, k.hasCooler ? "yes" : "no", k.targetMin, k.targetMax,
                             k.mechanicalShutter ? "yes" : "no", k.color ? "yes" : "no"))
                print("  bandwidth \(k.bandwidthMin.map(String.init) ?? "n/a")–\(k.bandwidthMax.map(String.init) ?? "n/a")  high speed \(k.hasHighSpeed)  hardware bin \(k.hasHardwareBin)  flip \(k.hasFlip)  anti-dew \(k.hasAntiDew)")
            }
            let c = try cam.cooling()
            print("sensor \(c.temperature.map { String(format: "%.1f C", $0) } ?? "?")  cooler on \(c.on)  power \(c.power.map { String(format: "%.0f%%", 100 * $0) } ?? "?")")
            if let g = try cam.gainState() {
                print("gain \(g.gain) (\(g.gainMin)–\(g.gainMax))  offset \(g.offset) (\(g.offsetMin)–\(g.offsetMax))  presets " +
                      g.presets.sorted { $0.key.rawValue < $1.key.rawValue }.map { "\(g.labels[$0.key] ?? $0.key.label): gain \($0.value.gain) offset \($0.value.offset)" }.joined(separator: "; "))
            }
            if let z = cam.advanced().zwo { print("settings: \(z)") }
        } else if d.driver == .moravian {
            if let k = cam.capabilities().moravian {
                print(String(format: "exposure %.6g–%.6g s  max bin %d,%d (asymmetric %@)  subframe %@  gain %@  read modes %@  cooler %@  shutter %@  fan %@  window heat %@  preflash %@  GPS %@  trigger %@  color %@",
                             k.exposureMin, k.exposureMax, k.maxBinX, k.maxBinY, k.asymmetricBinning ? "yes" : "no", k.subframe ? "yes" : "no",
                             k.hasGain ? "0–\(k.gainMax)" : "n/a", k.readModes.isEmpty ? "n/a" : k.readModes.joined(separator: ", "),
                             k.hasCooler ? "yes" : "no", k.hasShutter ? "yes" : "no", k.hasFan ? "yes" : "no", k.hasWindowHeating ? "yes" : "no",
                             k.hasPreflash ? "yes" : "no", k.hasGPS ? "yes" : "no", k.hasTrigger ? "yes" : "no", k.color ? "yes" : "no"))
                print("filters: \(k.filters.map(\.name).joined(separator: ", "))")
            }
            let c = try cam.cooling()
            print("sensor \(c.temperature.map { String(format: "%.2f C", $0) } ?? "?")  cooler on \(c.on)  power \(c.power.map { String(format: "%.0f%%", 100 * $0) } ?? "?")")
            if let m = cam.advanced().moravian { print("state: \(m)") }
        } else {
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
                for o in cam.advanced().options { print("  option \(o.id) \(o.name): \(o.display)   [\(o.hex)]") }
            }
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
    case "region":
        let (_, cam) = try pick()
        defer { cam.close(); Devices.shutdown() }
        let secs = args.count > 1 ? Double(args[1]) ?? 0.01 : 0.01
        let bin = args.count > 2 ? Int(args[2]) ?? 1 : 1
        let r = args.dropFirst(3).compactMap { Int($0) }
        let sub = r.count == 4 ? Subframe(x: r[0], y: r[1], width: r[2], height: r[3]) : nil
        let f = try run(cam, seconds: secs, bin: bin, subframe: sub)
        print("origin (\(f.x), \(f.y))  size \(f.width)x\(f.height)  bin \(f.binX)")
        describe(f)
    case "abort":
        let (_, cam) = try pick()
        defer { cam.close(); Devices.shutdown() }
        let secs = args.count > 1 ? Double(args[1]) ?? 10 : 10
        try cam.begin(exposure: secs, kind: .light, bin: 1, subframe: nil)
        let t0 = Date()
        Thread.sleep(forTimeInterval: 2)
        print("phase before abort: \(cam.poll().phase.rawValue), remaining \(String(format: "%.1f", cam.poll().remaining)) s")
        cam.abort()
        Thread.sleep(forTimeInterval: 0.5)
        let p = cam.poll()
        print(String(format: "aborted after %.2f s: phase %@, ready %@", Date().timeIntervalSince(t0), p.phase.rawValue, p.ready ? "yes" : "no"))
        let f = try run(cam, seconds: 0.01)
        describe(f)
        print("recovered: a 10 ms frame followed the abort")
    case "cool":
        let (_, cam) = try pick()
        defer { try? cam.warmUp(); cam.close(); Devices.shutdown() }
        let target = args.count > 1 ? Double(args[1]) ?? 15 : 15
        let secs = args.count > 2 ? Double(args[2]) ?? 30 : 30
        try cam.setCooling(target)
        let t0 = Date()
        while Date().timeIntervalSince(t0) < secs {
            let c = try cam.cooling()
            print(String(format: "%3.0f s  %@  power %@  on %@", Date().timeIntervalSince(t0), c.temperature.map { String(format: "%.1f C", $0) } ?? "?",
                         c.power.map { String(format: "%.0f%%", 100 * $0) } ?? "?", c.on ? "yes" : "no"))
            Thread.sleep(forTimeInterval: 5)
        }
        try cam.warmUp()
        Thread.sleep(forTimeInterval: 1)
        let c = try cam.cooling()
        print("cooler off: on \(c.on), power \(c.power.map { String(format: "%.0f%%", 100 * $0) } ?? "?")")
    case "sim":
        let cam = SimulatedCamera()
        let f = try run(cam, seconds: 0.2)
        describe(f)
        // Binning in the app: a 2× and a 3× frame of a subframe, with the size, origin and mean they should have.
        for k in [2, 3] {
            let sub = Subframe(x: 100, y: 200, width: 1000, height: 601)
            let b = try run(cam, seconds: 0.2, bin: k, subframe: sub)
            let ok = b.width == 1000 / k && b.height == 601 / k && b.binX == k && b.x == 100 && b.y == 200
            let mean = b.pixels.reduce(0.0) { $0 + Double($1) } / Double(b.pixels.count)
            print(String(format: "bin %d×: %dx%d at (%d, %d), mean %.1f  %@", k, b.width, b.height, b.x, b.y, mean, ok ? "ok" : "WRONG"))
        }
        let url = URL(fileURLWithPath: args.count > 1 ? args[1] : NSTemporaryDirectory() + "astrocheck_sim.fits")
        try FITS.write(f, to: url)
        let back = try FITS.read(url)
        print("FITS round trip \(back.pixels == f.pixels ? "identical" : "DIFFERS")  \(back.width)x\(back.height)  EXPTIME \(back.header["EXPTIME"] ?? "?")")
        // Measure the brightest pixel's star.
        let i = f.pixels.indices.max { f.pixels[$0] < f.pixels[$1] }!
        if let m = StarMeter.measure(f, x: Double(i % f.width), y: Double(i / f.width)) {
            print(String(format: "star at (%.2f, %.2f)  FWHM %.2f px  HFD %.2f px  peak %.0f  sky %.0f  SNR %.0f  saturated %@",
                         m.x, m.y, m.fwhm, m.hfd, m.peak, m.sky, m.snr, m.saturated ? "yes" : "no"))
        }
        // One file of each frame type: IMAGETYP round trip, 80-character cards and one card per keyword.
        let dir = NSTemporaryDirectory()
        for (n, kind) in FrameKind.allCases.enumerated() {
            var g = f
            g.kind = kind; g.runIndex = n + 1; g.runCount = 4
            var z = ZWOState(); z.bandwidth = 80; z.highSpeed = true; z.flip = 3
            g.zwo = z
            let meta = FrameMeta(object: kind == .light ? "M42" : "", telescope: "Test 80/480", filter: "L", focalLength: 480, plateScale: 0)
            let fileURL = URL(fileURLWithPath: dir + "astrocheck_\(kind.label).fits")
            try FITS.write(g, to: fileURL, meta: meta)
            let raw = try Data(contentsOf: fileURL)
            var keys: [String] = [], pos = 0, ended = false
            while !ended && pos + 80 <= raw.count {
                let card = String(decoding: raw[pos..<pos + 80], as: UTF8.self)
                let key = card.prefix(8).trimmingCharacters(in: .whitespaces)
                if key == "END" { ended = true } else if key != "COMMENT" && key != "HISTORY" { keys.append(key) }
                pos += 80
            }
            let r = try FITS.read(fileURL)
            let ok = ended && Set(keys).count == keys.count && raw.count % 2880 == 0 && r.header["IMAGETYP"].flatMap(FrameKind.init(imageType:)) == kind
            print("\(kind.label): IMAGETYP \(r.header["IMAGETYP"] ?? "?")  FRAMENUM \(r.header["FRAMENUM"] ?? "?")  \(ok ? "header ok" : "HEADER BAD")  \(fileURL.path)")
        }
        // The fast 5 × 5 median against the quickselect reference, bit for bit, on frames of odd sizes with ties.
        var rng = SystemRandomNumberGenerator()
        var medianOK = true
        for (w, h) in [(5, 5), (7, 3), (37, 29), (64, 17), (203, 101)] {
            let px = (0..<(w * h)).map { _ in UInt16.random(in: 0...300, using: &rng) &* 200 }
            let fl = px.map { Float($0) * 0.37 + Float.random(in: 0...1, using: &rng) }
            let a = Smooth.apply(px, width: w, height: h, filter: .median, size: 2)
            let b = Smooth.medianReference(px, width: w, height: h, radius: 2)
            let c = Smooth.apply(real: fl, width: w, height: h, filter: .median, size: 2)
            let d = Smooth.medianReference(fl, width: w, height: h, radius: 2)
            if a != b || c.map(\.bitPattern) != d.map(\.bitPattern) { medianOK = false }
        }
        print("median 5 x 5 matches the reference bit for bit: \(medianOK ? "ok" : "WRONG")")
        let t0 = Date()
        let s = ImageStats.compute(f)
        let t1 = Date()
        _ = Render.image(f, black: Double(s.percentile(0.001)), white: Double(s.percentile(0.999)), stretch: .asinh)
        print(String(format: "stats %.0f ms, render %.0f ms", 1000 * t1.timeIntervalSince(t0), 1000 * Date().timeIntervalSince(t1)))
    default:
        print("usage: astrocheck [info | expose SECONDS [FILE] | exptest [SECONDS ...] | live [SECONDS [N]] | sim [FILE]]")
    }
} catch {
    print("error: \(error.localizedDescription)")
    exit(1)
}
