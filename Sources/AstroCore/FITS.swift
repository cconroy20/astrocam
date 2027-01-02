import Foundation

// A minimal FITS writer: one 16-bit image HDU, unsigned data stored as signed with BZERO = 32768,
// big-endian, 80-character cards in 2880-byte blocks. Row 0 of the camera buffer is written first
// (FITS row 1), the same order the Python driver uses.

public enum FITSValue {
    case int(Int), double(Double, Int), string(String), bool(Bool)
}

public struct FITSCard {
    public let key: String, value: FITSValue?, comment: String
    public init(_ key: String, _ value: FITSValue?, _ comment: String = "") {
        self.key = key; self.value = value; self.comment = comment
    }

    var text: String {
        let k = key.uppercased().padding(toLength: 8, withPad: " ", startingAt: 0)
        guard let value else { return pad(k + "  " + comment) }
        var v: String
        switch value {
        case .int(let i): v = String(i).leftPad(20)
        case .double(let d, let places): v = String(format: "%.\(places)f", d).leftPad(20)
        case .bool(let b): v = (b ? "T" : "F").leftPad(20)
        case .string(let s):
            // Quotes double inside a FITS string, and the closing quote must land by column 80.
            var body = String(s.replacingOccurrences(of: "'", with: "''").prefix(68))
            if body.reversed().prefix(while: { $0 == "'" }).count % 2 == 1 { body.removeLast() }   // a split '' pair
            let q = "'" + body.padding(toLength: max(8, body.count), withPad: " ", startingAt: 0) + "'"
            v = q.padding(toLength: max(20, q.count), withPad: " ", startingAt: 0)
        }
        var line = k + "= " + v
        if !comment.isEmpty { line += " / " + comment }
        return pad(line)
    }

    private func pad(_ s: String) -> String {
        // A card holds only the printable ASCII characters: a tab or other control character becomes a space.
        let ascii = String(s.unicodeScalars.map { !$0.isASCII ? "?" : $0.value < 32 || $0.value == 127 ? " " : Character($0) })
        return String(ascii.prefix(80)).padding(toLength: 80, withPad: " ", startingAt: 0)
    }
}

private extension String {
    func leftPad(_ n: Int) -> String { count >= n ? self : String(repeating: " ", count: n - count) + self }
}

public struct FrameMeta {
    public var object = ""
    public var observer = ""
    public var extra: [FITSCard] = []
    /// From the Save file panel: telescope and filter names, focal length in mm (0 when not set), and the plate
    /// scale in arcseconds per sensor pixel (0 when not set).
    public var telescope = "", filter = ""
    public var focalLength = 0.0, plateScale = 0.0
    public init(object: String = "", observer: String = "", extra: [FITSCard] = [],
                telescope: String = "", filter: String = "", focalLength: Double = 0, plateScale: Double = 0) {
        self.object = object; self.observer = observer; self.extra = extra
        self.telescope = telescope; self.filter = filter; self.focalLength = focalLength; self.plateScale = plateScale
    }
}

public enum FITS {
    static let utc: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS"
        return f
    }()

    static let utcSeconds: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f
    }()

    /// The app's name and version for SWCREATE: "Astrocam 1.0 (build 42)", or "Astrocam dev" outside the app bundle.
    static let software: String = {
        let info = Bundle.main.infoDictionary
        guard let v = info?["CFBundleShortVersionString"] as? String, !v.isEmpty else { return "Astrocam dev" }
        if let b = info?["CFBundleVersion"] as? String, !b.isEmpty { return "Astrocam \(v) (build \(b))" }
        return "Astrocam \(v)"
    }()

    /// A header date such as '2026-12-29T03:14:15.926', with or without the fraction.
    public static func date(_ value: String) -> Date? {
        let t = value.trimmingCharacters(in: CharacterSet(charactersIn: "' "))
        if let d = utc.date(from: t) { return d }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f.date(from: String(t.prefix(19)))
    }

    public static func cards(_ f: Frame, meta: FrameMeta) -> [FITSCard] {
        var c: [FITSCard] = [
            FITSCard("SIMPLE", .bool(true), "conforms to FITS standard"),
            FITSCard("BITPIX", .int(16), "16-bit integers"),
            FITSCard("NAXIS", .int(2)),
            FITSCard("NAXIS1", .int(f.width)),
            FITSCard("NAXIS2", .int(f.height)),
            FITSCard("BZERO", .int(32768), "data are unsigned 16-bit"),
            FITSCard("BSCALE", .int(1)),
            FITSCard("ROWORDER", .string("TOP-DOWN"), "first row is the top of the image"),
            FITSCard("DATE-OBS", .string(utc.string(from: f.start)), f.startEstimated ? "UTC at start, estimated from the trigger" : "UTC at exposure start"),
            FITSCard("DATE-END", .string(utc.string(from: f.start.addingTimeInterval(f.exposure))), "UTC at exposure end"),
            FITSCard("MJD-OBS", .double(f.start.timeIntervalSince1970 / 86400 + 40587, 6), "Modified Julian Date at exposure start"),
            FITSCard("DATE", .string(utcSeconds.string(from: Date())), "UTC, file written"),
            FITSCard("EXPTIME", .double(f.exposure, 6), "s"),
            FITSCard("IMAGETYP", .string(f.kind.imageType), "frame type"),
        ]
        if f.runIndex > 0 { c.append(FITSCard("FRAMENUM", .int(f.runIndex), "frame number in this run, from 1")) }
        if f.runCount > 0 { c.append(FITSCard("SEQCOUNT", .int(f.runCount), "frames in this sequence")) }
        if !meta.object.isEmpty { c.append(FITSCard("OBJECT", .string(meta.object))) }
        if !meta.observer.isEmpty { c.append(FITSCard("OBSERVER", .string(meta.observer))) }
        if !meta.telescope.isEmpty { c.append(FITSCard("TELESCOP", .string(meta.telescope))) }
        // A Moravian camera with a filter wheel knows which filter it set; that name wins over the Save file field.
        if let n = f.moravian?.filter { c.append(FITSCard("FILTER", .string(n), "filter from the camera's wheel")) }
        if !meta.filter.isEmpty { c.append(FITSCard("FILTER", .string(meta.filter))) }
        if meta.focalLength > 0 { c.append(FITSCard("FOCALLEN", .double(meta.focalLength, 1), "mm")) }
        let cam = f.camera
        c += [
            FITSCard("INSTRUME", .string(cam.model.isEmpty ? "unknown camera" : cam.model)),
            FITSCard("CAMSER", .string(cam.serial), "camera serial number"),
            FITSCard("DRIVER", .string(cam.driver.rawValue), "library that read the camera"),
            FITSCard("XBINNING", .int(f.binX)),
            FITSCard("YBINNING", .int(f.binY)),
            FITSCard("XORGSUBF", .int(f.x), "subframe origin, unbinned pixels"),
            FITSCard("YORGSUBF", .int(f.y), "subframe origin, unbinned pixels"),
        ]
        if cam.pixelX > 0 {
            c += [FITSCard("XPIXSZ", .double(cam.pixelX * Double(f.binX), 3), "micron, binned"),
                  FITSCard("YPIXSZ", .double(cam.pixelY * Double(f.binY), 3), "micron, binned")]
        }
        if let b = f.bayerPattern { c.append(FITSCard("BAYERPAT", .string(b), "Bayer pattern of the raw data, first two rows")) }
        if f.decimation > 1 { c.append(FITSCard("DECIMATE", .int(f.decimation), "pixels skipped in x and y; included in the binning")) }
        if let t = f.temperature { c.append(FITSCard("CCD-TEMP", .double(t, 2), "C, sensor at exposure start")) }
        if let s = f.setpoint { c.append(FITSCard("SET-TEMP", .double(s, 2), "C, cooler setpoint")) }
        if let g = f.gain {
            let a = g.active
            c += [FITSCard("GAINMODE", .string(g.mode.rawValue)),
                  FITSCard("GAIN", .int(a.gain), "camera gain setting"),
                  FITSCard("OFFSET", .int(a.offset), "camera offset setting")]
        }
        if let r = f.speed { c.append(FITSCard("READOUT", .string(r.short), "exposure speed mode")) }
        if f.bitDepth != 16 || f.gainDB != nil || cam.driver == .aravis || cam.driver == .zwo {
            // Counts are as the camera sent them: a 12-bit format runs from 0 to 4095, not scaled to 16 bits.
            c.append(FITSCard("BITDEPTH", .int(f.bitDepth), "bits in the pixel format; counts are unscaled"))
            if cam.adcBits > 0 { c.append(FITSCard("ADCBITS", .int(cam.adcBits), "sensor converter depth")) }
            if !f.pixelFormat.isEmpty { c.append(FITSCard("PIXFMT", .string(f.pixelFormat), "camera pixel format")) }
        }
        if let t = f.trigger {
            c.append(FITSCard("TRIGGER", .string(t), "exposure started by a trigger"))
            if t.contains("level") { 
                c.append(FITSCard("COMMENT", nil, "Level trigger: the signal sets the exposure length."))
                c.append(FITSCard("COMMENT", nil, "EXPTIME is the nominal value."))
            }
        }
        if let e = f.egain { c.append(FITSCard("EGAIN", .double(e, 4), "electrons per ADU at this gain, from the SDK")) }
        if let g = f.gainDB { c.append(FITSCard("GAIN", .double(g, 2), "dB")) }
        if let b = f.blackLevel { c.append(FITSCard("BLKLEVEL", .double(b, 3), "percent")) }
        if let t = f.deviceTemperature { c.append(FITSCard("DEVTEMP", .double(t, 1), "C, camera body")) }
        if f.mirrorX || f.mirrorY { c.append(FITSCard("MIRROR", .string((f.mirrorX ? "X" : "") + (f.mirrorY ? "Y" : "")), "image mirrored in the camera")) }
        if let z = f.zwo {
            c += [FITSCard("MIRROR", .string(["NONE", "X", "Y", "XY"][min(max(z.flip, 0), 3)]), "ZWO flip: none, X, Y or XY"),
                  FITSCard("HWBIN", .bool(z.hardwareBin), "hardware binning"),
                  FITSCard("HISPEED", .bool(z.highSpeed), "high-speed mode"),
                  FITSCard("USBBW", .int(z.bandwidth), "USB bandwidth, percent")]
        }
        if let m = f.moravian {
            c += [FITSCard("GAIN", .int(m.gain), "camera gain register"),
                  FITSCard("BITDEPTH", .int(f.bitDepth), "bits in the counts; counts are unscaled")]
            if let g = m.gainDB { c.append(FITSCard("GAINDB", .double(g, 2), "dB, from the SDK")) }
            if let g = m.gainTimes { c.append(FITSCard("GAINX", .double(g, 3), "times signal, from the SDK")) }
            if let e = m.electronsPerADU, f.binX == 1 { c.append(FITSCard("EGAIN", .double(e, 4), "electrons per ADU, from the SDK")) }
            if !m.readMode.isEmpty { c.append(FITSCard("READMODE", .string(m.readMode), "camera read mode")) }
            if let t = m.hotTemperature { c.append(FITSCard("HOTTEMP", .double(t, 1), "C, cooler hot side")) }
            c += [FITSCard("FANSPEED", .int(m.fan), "cooling fan setting"), FITSCard("WINDHEAT", .int(m.windowHeating), "window heating setting")]
            if m.triggered, f.trigger == nil { c.append(FITSCard("TRIGGER", .bool(true), "exposure started by the trigger port")) }
            if m.gpsStamped { c.append(FITSCard("TIMESYS", .string("UTC"), "DATE-OBS comes from the camera's GPS")) }
        }
        if meta.plateScale > 0 {
            c.append(FITSCard("PIXSCALE", .double(meta.plateScale * Double(f.binX), 4), "arcsec/pixel, from the plate scale set"))
        } else if meta.focalLength > 0, cam.pixelX > 0 {
            c.append(FITSCard("PIXSCALE", .double(206.265 * cam.pixelX * Double(f.binX) / meta.focalLength, 4),
                              "arcsec/pixel, from pixel size and FOCALLEN"))
        }
        if f.real != nil { c.append(FITSCard("HISTORY", nil, "Background removed: values are processed, not raw.")) }
        if f.kind.closed && !cam.hasShutter { c.append(FITSCard("COMMENT", nil, "No shutter: the lens must be capped for a dark or bias.")) }
        c += meta.extra
        c.append(FITSCard("SWCREATE", .string(software), "software"))
        if cam.driver == .atik { c.append(FITSCard("SDKVER", .int(cam.sdkVersion), "Atik SDK version")) }
        if cam.driver == .zwo { c.append(FITSCard("SDKVER", .string(cam.driverVersion), "ZWO ASI SDK version")) }
        if cam.driver == .moravian { c.append(FITSCard("SDKVER", .string(cam.driverVersion), "Moravian gxccd library version")) }
        if cam.driver == .aravis { c.append(FITSCard("ARAVIS", .string(cam.driverVersion), "Aravis version")) }
        // One card per keyword (COMMENT and HISTORY may repeat): the first wins.
        var seen = Set<String>()
        return c.filter { $0.key == "COMMENT" || $0.key == "HISTORY" || seen.insert($0.key).inserted }
    }

    public static func data(_ f: Frame, meta: FrameMeta = FrameMeta()) -> Data {
        var header = cards(f, meta: meta).map(\.text).joined()
        header += "END".padding(toLength: 80, withPad: " ", startingAt: 0)
        while header.utf8.count % 2880 != 0 { header += " " }
        var out = Data(header.utf8)
        var body = [UInt8](repeating: 0, count: f.pixels.count * 2)
        f.pixels.withUnsafeBufferPointer { src in
            body.withUnsafeMutableBufferPointer { dst in
                for i in 0..<src.count {
                    let v = src[i] ^ 0x8000              // subtract BZERO
                    dst[2 * i] = UInt8(v >> 8)
                    dst[2 * i + 1] = UInt8(v & 0xFF)
                }
            }
        }
        out.append(contentsOf: body)
        let pad = (2880 - out.count % 2880) % 2880
        out.append(Data(count: pad))
        return out
    }

    public static func write(_ f: Frame, to url: URL, meta: FrameMeta = FrameMeta()) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data(f, meta: meta).write(to: url, options: .atomic)
    }

    /// Reads a 2-D FITS image (or a cube's first plane when NAXIS3 is 1): BITPIX 8, 16, 32, −32 or −64,
    /// with BSCALE and BZERO applied. Values outside 0–65535, and floating-point images whose largest value
    /// is 1 or less, are rescaled linearly to fill 0–65535; the header then carries RESCALED = T.
    public static func read(_ url: URL) throws -> (header: [String: String], width: Int, height: Int, pixels: [UInt16]) {
        let d = try Data(contentsOf: url)
        var header: [String: String] = [:]
        var pos = 0, done = false
        while !done && pos + 2880 <= d.count {
            for i in 0..<36 {
                let card = String(decoding: d[(pos + 80 * i)..<(pos + 80 * i + 80)], as: UTF8.self)
                let key = card.prefix(8).trimmingCharacters(in: .whitespaces)
                if key == "END" { done = true; break }
                if card.dropFirst(8).hasPrefix("= ") {
                    var v = String(card.dropFirst(10))
                    let t = v.drop(while: { $0 == " " })
                    if t.hasPrefix("'") {
                        // A string ends at the first single quote that is not doubled; a comment may follow it.
                        var chars = Array(t.dropFirst()), i = 0, end = chars.count
                        while i < chars.count {
                            if chars[i] == "'" { if i + 1 < chars.count && chars[i + 1] == "'" { i += 2; continue }; end = i; break }
                            i += 1
                        }
                        chars = Array(chars[..<end])
                        v = "'" + String(chars).replacingOccurrences(of: "''", with: "'") + "'"
                    } else if let slash = v.range(of: " /") { v = String(v[..<slash.lowerBound]) }
                    header[key] = v.trimmingCharacters(in: .whitespaces)
                }
            }
            pos += 2880
        }
        guard done else { throw CameraError("not a FITS file: no END card") }
        func int(_ k: String) -> Int? { header[k].flatMap { Int($0) } }
        let bitpix = int("BITPIX") ?? 0
        guard [8, 16, 32, -32, -64].contains(bitpix) else { throw CameraError("BITPIX \(bitpix) is not an image type") }
        let naxis = int("NAXIS") ?? 0
        guard naxis >= 2, let w = int("NAXIS1"), let h = int("NAXIS2"), w > 0, h > 0 else {
            throw CameraError("the primary HDU holds no 2-D image")
        }
        guard naxis <= 999 else { throw CameraError("NAXIS \(naxis) is not valid") }
        for k in stride(from: 3, through: naxis, by: 1) where (int("NAXIS\(k)") ?? 1) != 1 {
            throw CameraError("the image is a cube; only 2-D images can be opened")
        }
        let (n, o1) = w.multipliedReportingOverflow(by: h)
        guard !o1, n <= 1 << 28 else { throw CameraError("the image is too large") }
        let bytes = abs(bitpix) / 8
        guard d.count >= pos + n * bytes else { throw CameraError("FITS file is truncated") }
        let zero = header["BZERO"].flatMap { Double($0) } ?? 0
        let scale = header["BSCALE"].flatMap { Double($0) } ?? 1

        // The common case, this app's own files: unsigned 16-bit as signed with BZERO 32768, read exactly.
        if bitpix == 16, scale == 1, zero == 32768 || zero == 0 {
            var px = [UInt16](repeating: 0, count: n)
            let z = Int(zero)
            var clipped = false
            d.withUnsafeBytes { raw in
                let b = raw.bindMemory(to: UInt8.self)
                for i in 0..<n {
                    let v = Int(Int16(bitPattern: UInt16(b[pos + 2 * i]) << 8 | UInt16(b[pos + 2 * i + 1]))) + z
                    if v < 0 { clipped = true }
                    px[i] = UInt16(clamping: v)
                }
            }
            if !clipped { return (header, w, h, px) }
        }

        // Everything else goes through physical values in Double.
        var v = [Double](repeating: 0, count: n)
        d.withUnsafeBytes { raw in
            let b = raw.bindMemory(to: UInt8.self)
            func u32(_ j: Int) -> UInt32 { UInt32(b[j]) << 24 | UInt32(b[j + 1]) << 16 | UInt32(b[j + 2]) << 8 | UInt32(b[j + 3]) }
            for i in 0..<n {
                let j = pos + bytes * i
                let r: Double
                switch bitpix {
                case 8: r = Double(b[j])
                case 16: r = Double(Int16(bitPattern: UInt16(b[j]) << 8 | UInt16(b[j + 1])))
                case 32: r = Double(Int32(bitPattern: u32(j)))
                case -32: r = Double(Float(bitPattern: u32(j)))
                default: r = Double(bitPattern: UInt64(u32(j)) << 32 | UInt64(u32(j + 4)))
                }
                v[i] = scale * r + zero
            }
        }
        var lo = Double.infinity, hi = -Double.infinity
        for x in v where x.isFinite { lo = min(lo, x); hi = max(hi, x) }
        if !lo.isFinite { lo = 0; hi = 0 }
        let rescale = lo < 0 || hi > 65535 || (bitpix < 0 && hi <= 1 && hi > lo)
        let a = rescale ? lo : 0, k = rescale && hi > lo ? 65535 / (hi - lo) : 1
        let px = v.map { x -> UInt16 in x.isFinite ? UInt16(min(max(((x - a) * k).rounded(), 0), 65535)) : 0 }
        if rescale { header["RESCALED"] = "T" }
        return (header, w, h, px)
    }
}
