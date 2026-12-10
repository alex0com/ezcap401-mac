import Foundation

/// The ezcap401 (GameDock Extreme Pro) capture card's vendor control protocol.
///
/// The card's Realtek firmware takes "AT" command packets through a UVC
/// extension unit. The framing and commands were reconstructed from the
/// vendor's Windows SDK (RTK_IO_x86.dll / RTICE_SDK_x86.dll) by ezcap-mac.
public enum Ezcap {
    public static let vendorID = 0x32ED
    public static let productID = 0x0401

    /// {961073c7-49f7-44f2-ab42-e940405940c2} as stored in a UVC descriptor.
    public static let extensionUnitGUID: [UInt8] = [
        0xC7, 0x73, 0x10, 0x96, 0xF7, 0x49, 0xF2, 0x44,
        0xAB, 0x42, 0xE9, 0x40, 0x40, 0x59, 0x40, 0xC2,
    ]
    /// Extension unit selectors: a data buffer and a 16-bit length register.
    public static let dataSelector: UInt8 = 1
    public static let lengthSelector: UInt8 = 2

    /// Firmware this app was written and tested against (`customerVersion`).
    public static let testedFirmware = ["2422.02.02.01"]

    public enum Command: UInt32, CaseIterable, Sendable {
        case protocolCheck = 0x67
        case vendorID = 0x17
        case productID = 0x19
        case hostProtocol = 0x40
        case powerStatus = 0x4C
        case edidMode = 0x4E
        case serialNumber = 0x50
        case manufacturer = 0x5F
        case vidPidBySpeed = 0x6E
        case linkStateCount = 0x8C
        case getForceSpeed = 0x8D
        case setForceSpeed = 0x8E
        case readEDIDTable = 0x54
        case setActiveEDIDTable = 0x55
        case getActiveEDIDTable = 0x56
        case setLiveEDID = 0x57
        case getLiveEDID = 0x58
        case setHotPlug = 0x6F
        /// HDMI input: 1 while a cable is connected (AT_HdmiRX_Get_Cable_Connect).
        case cableConnected = 0x36
        /// HDMI input: raw timing (AT_HdmiRX_GetRawTimingInfo).
        case inputTiming = 0x37
        /// HDMI input: 1 while the receiver is locked to a stable signal.
        case videoStable = 0x38
        /// HDMI input: the source's HDR (Dynamic Range and Mastering) InfoFrame.
        case hdrInfoFrame = 0x65
        /// Firmware version string, e.g. "2422.02.02.01.250618.NKOV.EC4010001".
        case customerVersion = 0x77
        /// HDMI input: vertical frequency × 100 (AT_Get_HdmiRX_Video_Vfreq).
        case inputFrameRate = 0x86
        /// HDMI input: the source's AVI InfoFrame (AT_Get_HdmiRX_AVI_Infoframe).
        case inputAVIInfoFrame = 0x92

        /// Commands that only read, safe to send for diagnostics.
        public var isRead: Bool {
            switch self {
            case .setForceSpeed, .setActiveEDIDTable, .setLiveEDID, .setHotPlug, .readEDIDTable, .getLiveEDID:
                false
            default:
                true
            }
        }

        public var name: String {
            switch self {
            case .protocolCheck: "Protocol check"
            case .vendorID: "USB vendor ID"
            case .productID: "USB product ID"
            case .hostProtocol: "Host link the card sees"
            case .powerStatus: "Power status"
            case .edidMode: "EDID mode"
            case .serialNumber: "Serial number"
            case .manufacturer: "Manufacturer"
            case .vidPidBySpeed: "VID/PID per link speed"
            case .linkStateCount: "Link state count"
            case .getForceSpeed: "Force-speed setting"
            case .setForceSpeed: "Set force speed"
            case .readEDIDTable: "Read flash EDID"
            case .setActiveEDIDTable: "Select flash EDID"
            case .getActiveEDIDTable: "Active flash EDID"
            case .setLiveEDID: "Load live EDID"
            case .getLiveEDID: "Read live EDID"
            case .setHotPlug: "HDMI hot-plug"
            case .cableConnected: "HDMI cable connected"
            case .inputTiming: "HDMI input timing"
            case .videoStable: "HDMI signal stable"
            case .hdrInfoFrame: "HDR InfoFrame"
            case .customerVersion: "Firmware version"
            case .inputFrameRate: "HDMI refresh rate"
            case .inputAVIInfoFrame: "AVI InfoFrame"
            }
        }
    }

    /// Number of EDID tables in the card's flash, 0x200 bytes apart.
    public static let edidTableCount = 7
    public static let maxEDIDSize = 512

    /// Force-speed values that have been seen to work. 1 is untested and not offered.
    public enum ForceSpeed: Int, CaseIterable, Sendable, Identifiable {
        case auto = 0
        case usb2 = 2
        case gen2 = 3

        public var id: Int { rawValue }

        public var label: String {
            switch self {
            case .auto: "Automatic (factory setting)"
            case .usb2: "USB 2 only (480 Mb/s)"
            case .gen2: "10 Gb/s (SuperSpeed+)"
            }
        }
    }

    /// Request: `[hdr] [L] [00] [00] [u32 cmd LE] [payload] [sum]`, hdr = 0xA1
    /// (0xA0 for the protocol check), L = bytes after L excluding the sum. If
    /// 4 + payload is over 0x7E the length takes two bytes:
    /// `[0x80 | n >> 8] [n & 0xFF] [00]`, n = 1 + 4 + payload. The sum makes
    /// all bytes add up to 0 mod 256.
    public static func packet(_ command: Command, payload: [UInt8] = []) -> [UInt8] {
        packet(raw: command.rawValue, payload: payload)
    }

    public static func packet(raw command: UInt32, payload: [UInt8] = []) -> [UInt8] {
        let header: UInt8 = command == Command.protocolCheck.rawValue ? 0xA0 : 0xA1
        let body = 4 + payload.count
        var out: [UInt8] = [header]
        if body <= 0x7E {
            out += [UInt8(body + 2), 0, 0]
        } else {
            out += [UInt8(0x80 | ((body + 1) >> 8)), UInt8((body + 1) & 0xFF), 0]
        }
        out += le32(command) + payload
        out.append(0 &- out.reduce(0, &+))
        return out
    }

    /// The data bytes of a reply to `request`: `[hdr] [L] [00] [00] [data] [sum]`
    /// or, when L's top bit is set, `[hdr] [0x80 | Lhi] [Llo] [00] [data] [sum]`.
    /// An acknowledgement (`[hdr] [00] [sum]`) has no data.
    public static func replyData(_ reply: [UInt8], request: [UInt8]) throws -> [UInt8] {
        guard reply.count >= 3, reply[0] == request[0] || reply[0] == ~request[0] else {
            throw EzcapError("Unexpected reply from the card: \(hex(reply.prefix(8)))")
        }
        let total: Int, count: Int
        if reply[1] & 0x80 != 0 {
            let length = Int(reply[1] & 0x7F) << 8 | Int(reply[2])
            (total, count) = (3 + length + 1, length - 1)
        } else {
            let length = Int(reply[1])
            (total, count) = (2 + length + 1, max(length - 2, 0))
        }
        guard total <= reply.count, count >= 0 else {
            throw EzcapError("The card's reply is shorter than its length field.")
        }
        guard reply.prefix(total).reduce(0, &+) == 0 else {
            throw EzcapError("The card's reply failed its checksum.")
        }
        return count > 0 ? Array(reply[4..<4 + count]) : []
    }

    /// A short reply carries one u32; a long one `[u32 count] [count bytes]`,
    /// of which the first byte is the value.
    public static func value(_ data: [UInt8]) -> Int? {
        if data.count == 4 { return Int(readLE32(data, 0)) }
        if data.count >= 5, readLE32(data, 0) >= 1 { return Int(data[4]) }
        return nil
    }

    /// The bytes of a long reply, `[u32 count] [count bytes]`, or the whole
    /// reply if it has no count.
    public static func bytes(_ data: [UInt8], expected: Int) -> [UInt8]? {
        if data.count >= 4 + expected, readLE32(data, 0) == expected {
            return Array(data[4..<4 + expected])
        }
        return data.count >= expected ? Array(data.prefix(expected)) : nil
    }

    /// Text from a reply: either `[u32 count] [count chars]` (serial number,
    /// manufacturer) or a zero-terminated string (firmware version).
    public static func text(_ data: [UInt8]) -> String? {
        var chars = data
        if data.count >= 4 {
            let count = Int(readLE32(data, 0))
            if count > 0, count <= data.count - 4, data[0] < 0x20 || data[1] == 0 {
                chars = Array(data[4..<4 + count])
            }
        }
        let printable = chars.prefix { $0 != 0 }
        guard !printable.isEmpty, printable.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) else { return nil }
        return String(decoding: printable, as: UTF8.self)
    }

    public static func le32(_ v: UInt32) -> [UInt8] {
        [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 24)]
    }

    public static func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)] }

    public static func readLE32(_ d: [UInt8], _ i: Int) -> UInt32 {
        UInt32(d[i]) | UInt32(d[i + 1]) << 8 | UInt32(d[i + 2]) << 16 | UInt32(d[i + 3]) << 24
    }

    public static func hex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
    }
}

public struct EzcapError: Error, CustomStringConvertible, LocalizedError {
    public let description: String
    public init(_ description: String) { self.description = description }
    public var errorDescription: String? { description }
}
