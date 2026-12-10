import Foundation

/// The card's USB video formats, read from its configuration descriptor:
/// every format and size, including the ones macOS hides from apps.
public struct VideoFormat: Sendable, Hashable, Identifiable {
    public enum Kind: Sendable, Hashable {
        case uncompressed, mjpeg, frameBased
    }

    public let index: Int
    /// NV12, YUY2, MJPG, RGB24 or P010.
    public let name: String
    public let kind: Kind
    public let bitsPerPixel: Int
    public let modes: [EzcapRaw.Mode]
    /// UVC colour matching: true when the card labels it BT.709, false for BT.601.
    public let isBT709: Bool?

    public var id: Int { index }

    /// Whether macOS's UVC driver offers it to apps. RGB24 and P010 aren't;
    /// MJPEG is, decoded, but only where NV12 doesn't offer the same size and rate.
    public var visibleToMacOS: Bool { name == "NV12" || name == "YUY2" || name == "MJPG" }

    /// What the format is, in a few words.
    public var summary: String {
        switch name {
        case "NV12": "4:2:0, 8-bit. Uncompressed; colour at quarter resolution."
        case "YUY2": "4:2:2, 8-bit. Uncompressed; colour at half resolution across."
        case "RGB24": "4:4:4 RGB, 8-bit. Uncompressed; full colour on every pixel."
        case "P010": "4:2:0, 10-bit. Uncompressed; for HDR."
        case "MJPG": "Motion JPEG. Compressed; the only way to get 4K above 60 Hz."
        default: "Unknown format."
        }
    }

    /// The UVC video formats in a configuration descriptor.
    public static func parse(configuration d: [UInt8]) -> [VideoFormat] {
        struct Building {
            var index = 0, name = "", kind = Kind.uncompressed, bpp = 0
            var modes: [EzcapRaw.Mode] = []
            var bt709: Bool?
        }
        var formats: [Building] = []
        var i = 0
        var inVideoStreaming = false
        while i + 2 <= d.count {
            let length = Int(d[i]), type = d[i + 1]
            guard length >= 2, i + length <= d.count else { break }
            let p = Array(d[i..<i + length])
            if type == 0x04, length >= 9 {
                inVideoStreaming = p[5] == 0x0E && p[6] == 0x02
            } else if type == 0x24, inVideoStreaming, length >= 3 {
                let subtype = p[2]
                if (subtype == 0x04 || subtype == 0x10), length >= 23 {  // uncompressed / frame-based format
                    formats.append(Building(index: Int(p[3]), name: formatName(Array(p[5..<21])),
                                            kind: subtype == 0x04 ? .uncompressed : .frameBased, bpp: Int(p[21])))
                } else if subtype == 0x06, length >= 11 {  // MJPEG format
                    formats.append(Building(index: Int(p[3]), name: "MJPG", kind: .mjpeg, bpp: 0))
                } else if [0x05, 0x07, 0x11].contains(subtype), length >= 26, !formats.isEmpty {  // frame
                    let rateCount = Int(p[subtype == 0x11 ? 21 : 25])
                    var rates: [Double] = []
                    for k in 0..<rateCount where 26 + 4 * k + 4 <= length {
                        let interval = Ezcap.readLE32(p, 26 + 4 * k)
                        if interval > 0 { rates.append((1e9 / Double(interval)).rounded() / 100) }
                    }
                    let f = formats.count - 1
                    formats[f].modes.append(EzcapRaw.Mode(
                        formatIndex: formats[f].index, formatName: formats[f].name, frameIndex: Int(p[3]),
                        width: Int(p[5]) | Int(p[6]) << 8, height: Int(p[7]) | Int(p[8]) << 8, frameRates: rates))
                } else if subtype == 0x0D, length >= 6, !formats.isEmpty {  // colour matching
                    formats[formats.count - 1].bt709 = p[5] == 1
                }
            }
            i += length
        }
        return formats.map { f in
            let modes = f.modes.map { mode -> EzcapRaw.Mode in
                var mode = mode
                mode.unlistedRates = unlistedRates["\(f.name) \(mode.width)x\(mode.height)"] ?? [:]
                return mode
            }
            return VideoFormat(index: f.index, name: f.name, kind: f.kind, bitsPerPixel: f.bpp, modes: modes,
                               isBT709: f.bt709)
        }
    }

    /// Rates the card accepts at 2560×1440 without listing them, measured
    /// on firmware 2422.02.02.01 at 10 Gb/s: requested → delivered fps. The
    /// card's USB output (about 1 GB/s) sets the delivered rate; 100 fps
    /// isn't accepted at all (the card falls back to 30).
    public static let unlistedRates: [String: [Double: Double]] = [
        "YUY2 2560x1440": [120: 120, 144: 132],
        "RGB24 2560x1440": [120: 89],
    ]

    static func formatName(_ guid: [UInt8]) -> String {
        // MEDIASUBTYPE_RGB24, {e436eb7d-524f-11ce-9f53-0020af0ba770}
        let rgb24: [UInt8] = [0x7D, 0xEB, 0x36, 0xE4, 0x4F, 0x52, 0xCE, 0x11,
                              0x9F, 0x53, 0x00, 0x20, 0xAF, 0x0B, 0xA7, 0x70]
        if guid == rgb24 { return "RGB24" }
        let fourCC = guid.prefix(4)
        guard fourCC.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) else { return "?" }
        return String(decoding: fourCC, as: UTF8.self)
    }
}

/// Measured on an ezcap401 at 10 Gb/s: macOS's UVC driver delivers at most
/// about 505 MB/s of uncompressed video, the card itself about 1 GB/s.
public enum USBBandwidth {
    public static let macOSDriverLimit = 505e6
    public static let cardLimit = 1000e6
}
