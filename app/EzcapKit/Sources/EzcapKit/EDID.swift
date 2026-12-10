import Foundation

/// What an EDID tells the source: its name, modes, HDMI 2.1 FRL rate, VRR
/// range and colour capabilities.
public struct EDIDSummary: Sendable, Equatable {
    public struct Mode: Sendable, Equatable, Hashable {
        public let width: Int
        public let height: Int
        public let refresh: Double
        /// Pixel clock in MHz.
        public let clockMHz: Double

        public var label: String { "\(width)×\(height)@\(Int(refresh.rounded()))" }
        /// Fits classic (TMDS) HDMI at 8-bit RGB.
        public var fitsTMDS: Bool { clockMHz <= 600.5 }
    }

    public var name = "?"
    public var productCode = 0
    public var modes: [Mode] = []
    /// HDMI Forum VSDB Max_FRL_Rate; 0 means classic TMDS only.
    public var frlRate = 0
    public var maxTMDSMHz = 0
    public var vrr: ClosedRange<Int>?
    public var freeSync = false
    /// HDMI 1.4 VSDB deep colour bits (30/36/48-bit).
    public var deepColor = false
    public var ycbcr444 = false
    public var ycbcr422 = false
    /// CTA HDR static metadata block present.
    public var hdr = false
    /// HDMI Forum VSDB has the DSC fields.
    public var dsc = false
    /// CTA video codes (VICs) the source may send as YCbCr 4:2:0.
    public var y420VICs: [Int] = []
    /// The complete EDID: base block plus extensions.
    public let bytes: [UInt8]
    public var size: Int { bytes.count }

    /// The size of a complete EDID (base block plus extensions, every block's
    /// checksum correct), or nil.
    public static func validSize(_ e: [UInt8]) -> Int? {
        let header: [UInt8] = [0, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0]
        guard e.count >= 128, Array(e.prefix(8)) == header else { return nil }
        let size = 128 * (1 + Int(e[126]))
        guard size <= Ezcap.maxEDIDSize, size <= e.count else { return nil }
        for block in stride(from: 0, to: size, by: 128)
        where e[block..<block + 128].reduce(0, &+) != 0 {
            return nil
        }
        return size
    }

    public init?(_ e: [UInt8]) {
        guard let size = Self.validSize(e) else { return nil }
        bytes = Array(e.prefix(size))
        productCode = Int(e[10]) | Int(e[11]) << 8
        for k in 0..<4 {
            let d = Array(e[54 + 18 * k..<72 + 18 * k])
            if d[0] == 0, d[1] == 0, d[3] == 0xFC {
                let text = d[5...].prefix { $0 != 0x0A }
                name = String(decoding: text, as: UTF8.self).trimmingCharacters(in: .whitespaces)
            } else if d[0] != 0 || d[1] != 0 {
                addDetailedTiming(d)
            }
        }
        for b in stride(from: 128, to: size, by: 128) {
            let x = Array(e[b..<b + 128])
            if x[0] == 0x02 { parseCTA(x) } else if x[0] == 0x70 { parseDisplayID(x) }
        }
    }

    /// Modes without repeats, in EDID order.
    public var uniqueModes: [Mode] {
        var seen = Set<String>()
        return modes.filter { seen.insert($0.label).inserted }
    }

    /// The first (preferred) mode: what macOS uses as the display's native size.
    public var nativeMode: Mode? { modes.first }

    public var frlLabel: String {
        let names = ["none (classic HDMI only)", "3 Gbps x3", "6 Gbps x3", "6 Gbps x4 (24 Gbps)",
                     "8 Gbps x4 (32 Gbps)", "10 Gbps x4 (40 Gbps)", "12 Gbps x4 (48 Gbps)"]
        return names.indices.contains(frlRate) ? names[frlRate] : "unknown (\(frlRate))"
    }

    public var vrrLabel: String {
        if let vrr { return "\(vrr.lowerBound)–\(vrr.upperBound) Hz" + (freeSync ? " + FreeSync" : "") }
        return freeSync ? "FreeSync block only" : "none"
    }

    /// What the source may send for colour, in plain words.
    public var colorLabel: String {
        var parts = ["RGB"]
        if ycbcr444 { parts.append("YCbCr 4:4:4") }
        if ycbcr422 { parts.append("4:2:2") }
        if !y420VICs.isEmpty { parts.append("4:2:0") }
        var text = parts.joined(separator: ", ")
        text += deepColor ? "; 8–12-bit" : "; 8-bit"
        if hdr { text += "; HDR" }
        return text
    }

    /// An 18-byte detailed timing descriptor.
    private mutating func addDetailedTiming(_ t: [UInt8]) {
        let clock = (Int(t[0]) | Int(t[1]) << 8) * 10_000  // Hz
        let ha = Int(t[2]) | Int(t[4] & 0xF0) << 4, hb = Int(t[3]) | Int(t[4] & 0x0F) << 8
        let va = Int(t[5]) | Int(t[7] & 0xF0) << 4, vb = Int(t[6]) | Int(t[7] & 0x0F) << 8
        guard clock > 0, ha + hb > 0, va + vb > 0 else { return }
        modes.append(Mode(width: ha, height: va, refresh: Double(clock) / Double((ha + hb) * (va + vb)),
                          clockMHz: Double(clock) / 1e6))
    }

    private mutating func parseCTA(_ x: [UInt8]) {
        ycbcr444 = ycbcr444 || x[3] & 0x20 != 0
        ycbcr422 = ycbcr422 || x[3] & 0x10 != 0
        let dtdStart = Int(x[2])
        var p = 4
        var svds: [Int] = []
        var y420Map: [UInt8]?
        while p < dtdStart, p < 127 {
            let tag = x[p] >> 5, length = Int(x[p] & 31)
            let block = Array(x[(p + 1)...].prefix(length))
            if tag == 2 {
                svds = block.map { Int($0 & 0x7F) }
            } else if tag == 3, block.count >= 3 {
                if block[0...2] == [0x03, 0x0C, 0x00], block.count >= 6 {  // HDMI 1.4 VSDB
                    deepColor = block[5] & 0x70 != 0
                }
                if block[0...2] == [0xD8, 0x5D, 0xC4] {  // HDMI Forum VSDB
                    if block.count >= 5 { maxTMDSMHz = Int(block[4]) * 5 }
                    if block.count >= 7 { frlRate = Int(block[6] >> 4) }
                    if block.count >= 10 {
                        let low = Int(block[8] & 0x3F), high = Int(block[8] >> 6) << 8 | Int(block[9])
                        if high > 0, low <= high { vrr = low...high }
                    }
                    dsc = block.count >= 11
                }
                if block[0...2] == [0x1A, 0x00, 0x00] { freeSync = true }  // AMD VSDB
            } else if tag == 7, let ext = block.first {
                if ext == 0x06 { hdr = true }
                if ext == 0x0F { y420Map = Array(block.dropFirst()) }
                if ext == 0x0E { y420VICs += block.dropFirst().map { Int($0 & 0x7F) } }
            }
            p += 1 + length
        }
        if let y420Map {
            for (k, vic) in svds.enumerated() where k / 8 < y420Map.count && y420Map[k / 8] >> (k % 8) & 1 == 1 {
                y420VICs.append(vic)
            }
        }
        guard dtdStart >= 4 else { return }
        var q = dtdStart
        while q + 18 <= 127, x[q] != 0 || x[q + 1] != 0 {
            addDetailedTiming(Array(x[q..<q + 18]))
            q += 18
        }
    }

    /// DisplayID type I (10 kHz) and type VII (1 kHz) timings, 20 bytes each.
    private mutating func parseDisplayID(_ x: [UInt8]) {
        let end = 5 + Int(x[2])
        var p = 5
        while p + 3 <= end, p + 3 < 127 {
            let tag = x[p], length = Int(x[p + 2])
            if tag == 0, length == 0 { break }
            if tag == 0x03 || tag == 0x22 {
                let unit = tag == 0x03 ? 10_000.0 : 1_000.0
                var k = 0
                while k + 20 <= length, p + 3 + k + 20 <= 128 {
                    let d = Array(x[p + 3 + k..<p + 23 + k])
                    let clock = Double((Int(d[0]) | Int(d[1]) << 8 | Int(d[2]) << 16) + 1) * unit
                    let ha = (Int(d[4]) | Int(d[5]) << 8) + 1, hb = (Int(d[6]) | Int(d[7]) << 8) + 1
                    let va = (Int(d[12]) | Int(d[13]) << 8) + 1, vb = (Int(d[14]) | Int(d[15]) << 8) + 1
                    modes.append(Mode(width: ha, height: va, refresh: clock / Double((ha + hb) * (va + vb)),
                                      clockMHz: clock / 1e6))
                    k += 20
                }
            }
            p += 3 + length
        }
    }
}

/// CTA-861 video codes the card's EDIDs use, for labels.
public enum CTAVideoCode {
    public static func label(_ vic: Int) -> String? {
        let known: [Int: String] = [
            2: "720×480p60", 3: "720×480p60", 4: "1280×720p60", 16: "1920×1080p60", 18: "720×576p50",
            19: "1280×720p50", 31: "1920×1080p50", 32: "1920×1080p24", 33: "1920×1080p25", 34: "1920×1080p30",
            63: "1920×1080p120", 64: "1920×1080p100", 93: "3840×2160p24", 94: "3840×2160p25",
            95: "3840×2160p30", 96: "3840×2160p50", 97: "3840×2160p60", 117: "3840×2160p100",
            118: "3840×2160p120",
        ]
        return known[vic]
    }
}
