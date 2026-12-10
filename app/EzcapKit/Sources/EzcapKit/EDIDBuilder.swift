import Foundation

/// A ready-made EDID, built from the card's own Default EDID (flash table 0).
public struct EDIDPreset: Identifiable, Sendable, Hashable {
    public let id: String
    public let title: String
    /// One or two plain sentences: what it's for.
    public let summary: String
    /// What the source sees as the display's name; also tells presets apart.
    public let displayName: String
    let productCode: Int
    /// Cap HDMI 2.1 FRL at this code (0 = classic HDMI only); nil keeps Default's.
    let frl: Int?
    /// Drop DisplayID timings above this pixel clock (MHz).
    let maxMHz: Double?
    /// Make this mode the native (preferred) one.
    let native: NativeMode?
    /// 8-bit RGB only: no deep colour, HDR, YCbCr or 4:2:0.
    let rgb8: Bool

    struct NativeMode: Sendable, Hashable {
        let width: Int, height: Int, refresh: Int
    }

    public static let responsive1440 = EDIDPreset(
        id: "1440p144-rgb", title: "Responsive 1440p144",
        summary: "2560×1440 at 144 Hz, 8-bit RGB, classic HDMI. Works through docks and adapters "
            + "without HDMI 2.1. Full colour and the highest refresh they can carry.",
        displayName: "EZ-1440RGB", productCode: 0x1118, frl: 0, maxMHz: 600,
        native: NativeMode(width: 2560, height: 1440, refresh: 144), rgb8: true)

    public static let sharp4K60 = EDIDPreset(
        id: "4k60-rgb", title: "Sharp 4K60",
        summary: "3840×2160 at 60 Hz, 8-bit RGB, classic HDMI. Full colour detail at 4K; best for "
            + "small text. Other classic-HDMI modes stay available.",
        displayName: "EZ-4K60RGB", productCode: 0x1119, frl: 0, maxMHz: 600, native: nil, rgb8: true)

    public static let classicHDMI = EDIDPreset(
        id: "tmds", title: "Classic HDMI, all modes",
        summary: "Every Default mode that fits classic HDMI: 1440p144, 1080p240, 4K60, and 4K120 "
            + "as 4:2:0. Keeps deep colour and HDR.",
        displayName: "EZ-TMDS", productCode: 0x1116, frl: 0, maxMHz: 600, native: nil, rgb8: false)

    public static let hdmi21 = EDIDPreset(
        id: "novrr", title: "HDMI 2.1, no VRR",
        summary: "Default with variable refresh removed. HDMI 2.1 (48 Gbps) for 4K144 from a source "
            + "with a real HDMI 2.1 port.",
        displayName: "EZ-NOVRR", productCode: 0x1112, frl: nil, maxMHz: nil, native: nil, rgb8: false)

    public static let hdmi21at40 = EDIDPreset(
        id: "novrr-frl40", title: "HDMI 2.1 at 40 Gbps",
        summary: "As HDMI 2.1, no VRR, capped at 40 Gbps; still enough for 4K144 8-bit. Try it when "
            + "a source or adapter fails at 48 Gbps.",
        displayName: "EZ-NOVRR40", productCode: 0x1113, frl: 5, maxMHz: nil, native: nil, rgb8: false)

    public static let all: [EDIDPreset] = [responsive1440, sharp4K60, classicHDMI, hdmi21, hdmi21at40]

    /// Build the preset from the card's Default EDID.
    public func build(from defaultEDID: [UInt8]) throws -> [UInt8] {
        try EDIDBuilder.build(defaultEDID, name: displayName, product: productCode, frl: frl,
                              maxMHz: maxMHz, native: native, rgb8: rgb8)
    }
}

/// Edits an EDID with a CTA-861 extension, as edid/make-novrr.py does:
/// removes VRR and FreeSync, renames it, and optionally caps FRL, drops fast
/// timings, picks a native mode and limits colour to 8-bit RGB.
enum EDIDBuilder {
    static func build(_ source: [UInt8], name: String, product: Int, frl: Int?, maxMHz: Double?,
                      native: EDIDPreset.NativeMode?, rgb8: Bool) throws -> [UInt8] {
        guard source.count >= 256, EDIDSummary.validSize(source) != nil, source[128] == 0x02 else {
            throw EzcapError("The card's Default EDID isn't an EDID with a CTA-861 extension.")
        }
        var e = source
        // Base block: product code and the monitor name descriptor (0xFC).
        e[10] = UInt8(product & 0xFF)
        e[11] = UInt8(product >> 8)
        for k in 0..<4 {
            let o = 54 + 18 * k
            if e[o] == 0, e[o + 1] == 0, e[o + 3] == 0xFC {
                let text = Array(name.utf8.prefix(13)) + [0x0A] + [UInt8](repeating: 0x20, count: 13)
                e.replaceSubrange(o + 5..<o + 18, with: text.prefix(13))
            }
        }
        var cta = Array(e[128..<256])
        if rgb8 {
            e[0x18] &= ~0x18  // base block: RGB 4:4:4 only
            cta[3] &= ~0x30  // CTA: no YCbCr 4:4:4 / 4:2:2
        }
        var kept: [UInt8] = []
        var i = 4
        while i < Int(cta[2]) {
            let tag = cta[i] >> 5, length = Int(cta[i] & 0x1F)
            var body = Array(cta[i + 1..<i + 1 + length])
            defer { i += 1 + length }
            if rgb8, tag == 7, let ext = body.first, [0x05, 0x06, 0x0F].contains(ext) {
                continue  // colorimetry, HDR static metadata, 4:2:0 map
            }
            if rgb8, tag == 3, body.starts(with: [0x03, 0x0C, 0x00]), body.count > 5 {
                body[5] &= 0x87  // HDMI 1.4 VSDB: no deep colour (30/36/48-bit, Y444)
            }
            if tag == 3, body.count >= 3 {
                if body[0...2] == [0x1A, 0x00, 0x00] { continue }  // AMD FreeSync VSDB
                if body[0...2] == [0xD8, 0x5D, 0xC4], body.count >= 10 {  // HDMI Forum VSDB
                    body[8] = 0  // VRRmin and VRRmax high bits
                    body[9] = 0  // VRRmax low bits
                    if let frl { body[6] = UInt8(frl << 4) | (body[6] & 0x0F) }
                }
            }
            kept += [cta[i]] + body
        }
        let dtds = Array(cta[Int(cta[2])..<127])
        var block = [UInt8](repeating: 0, count: 128)
        block.replaceSubrange(0..<4, with: cta[0..<4])
        block.replaceSubrange(4..<4 + kept.count, with: kept)
        block[2] = UInt8(4 + kept.count)
        let rest = dtds.prefix(127 - Int(block[2]))
        block.replaceSubrange(Int(block[2])..<Int(block[2]) + rest.count, with: rest)
        e.replaceSubrange(128..<256, with: block)

        if let maxMHz { dropDisplayIDTimings(&e, above: maxMHz) }
        if let native { try makeNative(&e, native) }
        fixChecksums(&e)
        return e
    }

    /// Remove DisplayID type I/VII timings whose pixel clock is above `max` MHz.
    static func dropDisplayIDTimings(_ e: inout [UInt8], above max: Double) {
        for b in 1...Int(e[126]) where e[b * 128] == 0x70 {
            let blk = Array(e[b * 128..<(b + 1) * 128])
            var out: [UInt8] = []
            var i = 5
            let end = 5 + Int(blk[2])
            while i < end {
                let tag = blk[i], rev = blk[i + 1], length = Int(blk[i + 2])
                if tag == 0, length == 0 { break }
                let body = Array(blk[i + 3..<min(i + 3 + length, 128)])
                if tag == 0x03 || tag == 0x22 {
                    let unit: Double = tag == 0x03 ? 10 : 1
                    var keep: [UInt8] = []
                    for k in stride(from: 0, to: length, by: 20) where k + 20 <= body.count {
                        let clock = Double(Int(body[k]) | Int(body[k + 1]) << 8 | Int(body[k + 2]) << 16) + 1
                        if clock * unit / 1000 <= max { keep += body[k..<k + 20] }
                    }
                    if !keep.isEmpty { out += [tag, rev, UInt8(keep.count)] + keep }
                } else {
                    out += [tag, rev, UInt8(length)] + body
                }
                i += 3 + length
            }
            var newBlock = [UInt8](repeating: 0, count: 128)
            newBlock.replaceSubrange(0..<5, with: blk[0..<5])
            newBlock[2] = 121  // keep the section length the original used (padded)
            newBlock.replaceSubrange(5..<5 + out.count, with: out)
            e.replaceSubrange(b * 128..<(b + 1) * 128, with: newBlock)
        }
    }

    /// Make `mode` (a DisplayID timing) the preferred one. The old first base
    /// timing moves to the second slot, the old second to the CTA block.
    static func makeNative(_ e: inout [UInt8], _ mode: EDIDPreset.NativeMode) throws {
        let d1 = Array(e[54..<72]), d2 = Array(e[72..<90])
        guard let timing = findDisplayIDTiming(e, mode) else {
            throw EzcapError("The Default EDID has no \(mode.width)×\(mode.height)@\(mode.refresh) timing.")
        }
        var native = displayIDToDTD(timing, size: Array(d1[12..<15]))
        native[17] = 0x1E  // +H +V sync, as in the card's own 1440p144 table (table 4)
        e.replaceSubrange(54..<72, with: native)
        e.replaceSubrange(72..<90, with: d1)
        let cta = Array(e[128..<256])
        var off = Int(cta[2])
        while off + 18 <= 127, cta[off] != 0 || cta[off + 1] != 0 { off += 18 }
        if off + 18 <= 127 { e.replaceSubrange(128 + off..<128 + off + 18, with: d2) }
    }

    static func findDisplayIDTiming(_ e: [UInt8], _ mode: EDIDPreset.NativeMode) -> [UInt8]? {
        for b in 1...Int(e[126]) where e[b * 128] == 0x70 {
            let blk = Array(e[b * 128..<(b + 1) * 128])
            var i = 5
            while i < 5 + Int(blk[2]), i + 3 <= 128 {
                let tag = blk[i], length = Int(blk[i + 2])
                if tag == 0, length == 0 { break }
                if tag == 0x03 {
                    for k in stride(from: 0, to: length, by: 20) where i + 3 + k + 20 <= 128 {
                        let t = Array(blk[i + 3 + k..<i + 23 + k])
                        func g(_ o: Int) -> Int { Int(t[o]) | Int(t[o + 1]) << 8 }
                        let clock = Double((Int(t[0]) | Int(t[1]) << 8 | Int(t[2]) << 16) + 1) * 10e3
                        let total = Double((g(4) + g(6) + 2) * (g(12) + g(14) + 2))
                        if g(4) + 1 == mode.width, g(12) + 1 == mode.height,
                            Int((clock / total).rounded()) == mode.refresh
                        {
                            return t
                        }
                    }
                }
                i += 3 + length
            }
        }
        return nil
    }

    /// A 20-byte DisplayID type I timing as an 18-byte EDID DTD.
    static func displayIDToDTD(_ t: [UInt8], size: [UInt8]) -> [UInt8] {
        func g(_ o: Int) -> Int { Int(t[o]) | Int(t[o + 1]) << 8 }
        let clock = (Int(t[0]) | Int(t[1]) << 8 | Int(t[2]) << 16) + 1  // 10 kHz units, as a DTD
        let ha = g(4) + 1, hb = g(6) + 1
        let hso = (g(8) & 0x7FFF) + 1, hsw = g(10) + 1, hpos = g(8) >> 15
        let va = g(12) + 1, vb = g(14) + 1
        let vso = (g(16) & 0x7FFF) + 1, vsw = g(18) + 1, vpos = g(16) >> 15
        var d = [UInt8](repeating: 0, count: 18)
        d[0] = UInt8(clock & 0xFF); d[1] = UInt8(clock >> 8 & 0xFF)
        d[2] = UInt8(ha & 0xFF); d[3] = UInt8(hb & 0xFF); d[4] = UInt8((ha >> 8) << 4 | (hb >> 8))
        d[5] = UInt8(va & 0xFF); d[6] = UInt8(vb & 0xFF); d[7] = UInt8((va >> 8) << 4 | (vb >> 8))
        d[8] = UInt8(hso & 0xFF); d[9] = UInt8(hsw & 0xFF)
        d[10] = UInt8((vso & 15) << 4 | (vsw & 15))
        d[11] = UInt8((hso >> 8) << 6 | (hsw >> 8) << 4 | (vso >> 4) << 2 | (vsw >> 4))
        d.replaceSubrange(12..<15, with: size)
        d[17] = UInt8(0x18 | vpos << 2 | hpos << 1)  // digital separate sync
        return d
    }

    static func fixChecksums(_ e: inout [UInt8]) {
        for b in 0..<e.count / 128 {
            let start = b * 128
            if e[start] == 0x70 {  // DisplayID: the section checksum is the byte after the section
                let end = 5 + Int(e[start + 2])
                let sum = e[start + 1..<start + end].reduce(0, &+)
                e[start + end] = 0 &- sum
            }
            e[start + 127] = 0 &- e[start..<start + 127].reduce(0, &+)
        }
    }
}
