import Foundation

/// The ezcap401's settings and state, over any transport.
///
/// Every call blocks; run them on one serial queue, so multi-command
/// operations (EDID transfers) can't interleave.
public final class EzcapCard: @unchecked Sendable {
    public let transport: EzcapTransport

    public init(transport: EzcapTransport) {
        self.transport = transport
    }

    /// Send one AT packet and return its reply's data bytes.
    @discardableResult
    public func command(_ command: Ezcap.Command, payload: [UInt8] = []) throws -> [UInt8] {
        try raw(command.rawValue, payload: payload)
    }

    /// Any command number, for diagnostics. Sending unknown commands can
    /// change settings; only use ones known to read.
    @discardableResult
    public func raw(_ command: UInt32, payload: [UInt8] = []) throws -> [UInt8] {
        let packet = Ezcap.packet(raw: command, payload: payload)
        let reply = try transport.transact(packet)
        do {
            return try Ezcap.replyData(reply, request: packet)
        } catch {
            throw EzcapError("Command 0x\(String(command, radix: 16)): \(error)")
        }
    }

    private func value(_ command: Ezcap.Command) throws -> Int {
        guard let value = Ezcap.value(try self.command(command)) else {
            throw EzcapError("The card's reply to \(command.name) has no value.")
        }
        return value
    }

    // MARK: - Identity

    /// e.g. "2422.02.02.01.250618.NKOV.EC4010001".
    public func firmwareVersion() throws -> String? { Ezcap.text(try command(.customerVersion)) }
    public func serialNumber() throws -> String? { Ezcap.text(try command(.serialNumber)) }
    public func manufacturer() throws -> String? { Ezcap.text(try command(.manufacturer)) }

    /// Whether `version` starts with a firmware release this app was tested on.
    public static func isTested(firmware version: String?) -> Bool {
        guard let version else { return false }
        return Ezcap.testedFirmware.contains { version.hasPrefix($0) }
    }

    // MARK: - USB link

    /// The card's force-speed setting (see `Ezcap.ForceSpeed`; 1 is untested).
    public func forceSpeed() throws -> Int { try value(.getForceSpeed) }

    /// 0 = USB 2, 1 = 5 Gb/s, 2 = 10 Gb/s, as the card sees its host link.
    public func hostProtocol() throws -> Int { try value(.hostProtocol) }

    /// Store a force speed on the card. If it changes, the card drops off the
    /// bus and reconnects at once.
    public func setForceSpeed(_ speed: Ezcap.ForceSpeed) throws {
        _ = try command(.setForceSpeed, payload: Ezcap.le32(1) + Ezcap.le32(UInt32(speed.rawValue)))
    }

    // MARK: - HDMI input

    /// What the source is sending, or why there's no picture.
    public func inputSignal() throws -> EzcapInput {
        guard try value(.cableConnected) == 1 else { return .disconnected }
        let timing = try command(.inputTiming)
        guard try value(.videoStable) == 1, var signal = EzcapInputSignal(timing: timing) else { return .noSignal }
        if let avi = try? command(.inputAVIInfoFrame) { signal.apply(aviInfoFrame: avi) }
        if let hdr = try? command(.hdrInfoFrame) { signal.hdr = EzcapHDRInfo(hdr) }
        return .signal(signal)
    }

    // MARK: - EDID

    public func activeEDIDTable() throws -> Int { try value(.getActiveEDIDTable) }

    /// Flash table `table`, or nil if it is empty or invalid.
    public func edidTable(_ table: Int) throws -> [UInt8]? {
        var e: [UInt8] = []
        for offset in stride(from: 0, to: Ezcap.maxEDIDSize, by: 0x80) {
            let address = table * 0x200 + offset
            let data = try command(.readEDIDTable, payload: Ezcap.le16(address) + Ezcap.le16(0x80))
            guard let chunk = Ezcap.bytes(data, expected: 0x80) else {
                throw EzcapError("EDID table \(table) reply is too short.")
            }
            e += chunk
        }
        return EDIDSummary.validSize(e).map { Array(e.prefix($0)) }
    }

    /// Make flash table `table` the one the card serves after an HDMI replug
    /// or power cycle. Refuses tables that don't read back as a valid EDID.
    public func setActiveEDIDTable(_ table: Int) throws {
        guard (0..<Ezcap.edidTableCount).contains(table), try edidTable(table) != nil else {
            throw EzcapError("EDID table \(table) is empty or invalid, so it was not selected.")
        }
        _ = try command(.setActiveEDIDTable, payload: [UInt8(table)])
    }

    /// The EDID the card is serving to the source right now, or nil if invalid.
    public func liveEDID() throws -> [UInt8]? {
        var e = try readLive(256)
        let size = 128 * (1 + Int(e[126]))
        if size > 256, size <= Ezcap.maxEDIDSize { e = try readLive(size) }
        return EDIDSummary.validSize(e).map { Array(e.prefix($0)) }
    }

    /// Serve `edid` to the source from the card's memory (flash is not
    /// touched) and pulse hot-plug so the source re-reads it. Throws if the
    /// read-back differs.
    public func loadLiveEDID(_ edid: [UInt8]) throws {
        guard EDIDSummary.validSize(edid) == edid.count else {
            throw EzcapError("Not a complete EDID: it needs the EDID header, a correct checksum on "
                + "every 128-byte block, and a size matching its extension count (at most 512 bytes).")
        }
        let hotPlug = (try? setHotPlug(false)) != nil  // the source sees a disconnect
        defer {
            if hotPlug {
                Thread.sleep(forTimeInterval: 0.8)
                try? setHotPlug(true)  // it reconnects and reads the new EDID
            }
        }
        Thread.sleep(forTimeInterval: 0.5)
        for offset in stride(from: 0, to: edid.count, by: 0x80) {
            let chunk = Array(edid[offset..<min(offset + 0x80, edid.count)])
            _ = try command(.setLiveEDID, payload: liveHeader(offset: offset, chunk: chunk.count,
                                                               total: edid.count) + chunk)
        }
        Thread.sleep(forTimeInterval: 0.2)
        guard try readLive(edid.count) == edid else {
            throw EzcapError("The card was sent the EDID but reads back something different.")
        }
    }

    /// Drop and raise HDMI hot-plug so the source re-reads the EDID without a
    /// cable replug (a real replug makes the card reload its flash table).
    public func pulseHotPlug() throws {
        try setHotPlug(false)
        Thread.sleep(forTimeInterval: 1)
        try setHotPlug(true)
    }

    private func setHotPlug(_ high: Bool) throws {
        _ = try command(.setHotPlug, payload: [high ? 1 : 0])
    }

    /// Payload for 0x57/0x58: `[last] [00] [u16 chunk] [u16 total]`. There is
    /// no offset; the firmware keeps its own position.
    private func liveHeader(offset: Int, chunk: Int, total: Int) -> [UInt8] {
        [offset + chunk >= total ? 1 : 0, 0] + Ezcap.le16(chunk) + Ezcap.le16(total)
    }

    private func readLive(_ total: Int) throws -> [UInt8] {
        var e: [UInt8] = []
        for offset in stride(from: 0, to: total, by: 0x80) {
            let chunk = min(0x80, total - offset)
            let data = try command(.getLiveEDID, payload: liveHeader(offset: offset, chunk: chunk, total: total))
            guard let bytes = Ezcap.bytes(data, expected: chunk) else {
                throw EzcapError("Live EDID reply is too short.")
            }
            e += bytes
        }
        return e
    }
}

/// The HDMI input's state.
public enum EzcapInput: Sendable, Equatable {
    case disconnected
    case noSignal
    case signal(EzcapInputSignal)

    public var signal: EzcapInputSignal? {
        if case .signal(let s) = self { return s }
        return nil
    }

    public var label: String {
        switch self {
        case .disconnected: "No HDMI cable"
        case .noSignal: "No signal"
        case .signal(let s): s.label
        }
    }
}

/// What the card is receiving on its HDMI input.
public struct EzcapInputSignal: Sendable, Equatable {
    public var width: Int
    public var height: Int
    /// Vertical refresh in Hz, e.g. 119.99.
    public var refresh: Double
    public var hTotal: Int
    public var vTotal: Int
    /// From the source's AVI InfoFrame, if it sent one.
    public var colorFormat: ColorFormat?
    public var fullRange: Bool?
    /// CTA-861 video code (VIC), 0 when the mode has none.
    public var vic: Int?
    public var hdr: EzcapHDRInfo?

    public enum ColorFormat: Int, Sendable {
        case rgb = 0, ycbcr422, ycbcr444, ycbcr420

        public var label: String {
            switch self {
            case .rgb: "RGB"
            case .ycbcr422: "YCbCr 4:2:2"
            case .ycbcr444: "YCbCr 4:4:4"
            case .ycbcr420: "YCbCr 4:2:0"
            }
        }

        /// Whether every pixel keeps its own colour (best for text).
        public var isFullColor: Bool { self == .rgb || self == .ycbcr444 }
    }

    /// From AT_HdmiRX_GetRawTimingInfo (0x37), seen on firmware 2422.02.02.01:
    /// u16 LE fields, [1] V total, [2] H total, [3] V active, [4] H active,
    /// [7] V frequency × 100. All zero without a signal.
    public init?(timing d: [UInt8]) {
        guard d.count >= 16 else { return nil }
        func u16(_ i: Int) -> Int { Int(d[i]) | Int(d[i + 1]) << 8 }
        width = u16(8)
        height = u16(6)
        refresh = Double(u16(14)) / 100
        vTotal = u16(2)
        hTotal = u16(4)
        guard width > 0, height > 0, refresh > 0 else { return nil }
    }

    /// Pixel clock in MHz (H total × V total × refresh), when known.
    public var pixelClockMHz: Double? {
        hTotal > 0 && vTotal > 0 ? Double(hTotal * vTotal) * refresh / 1e6 : nil
    }

    /// Fill in the colour format, range and VIC from an AVI InfoFrame (0x92):
    /// [type 0x82] [version] [length] [checksum] [PB1] [PB2] [PB3] [PB4] [PB5] …
    public mutating func apply(aviInfoFrame d: [UInt8]) {
        guard d.count >= 9, d[0] == 0x82 else { return }
        colorFormat = ColorFormat(rawValue: Int(d[4] >> 5 & 3))
        vic = Int(d[7] & 0x7F)
        if colorFormat == .rgb {
            let q = d[6] >> 2 & 3  // 0 default, 1 limited, 2 full
            fullRange = q == 0 ? nil : q == 2
        } else {
            fullRange = d[8] >> 6 & 3 == 1  // YQ: 0 limited, 1 full
        }
    }

    public var modeLabel: String { "\(width)×\(height) at \(String(format: "%.2f", refresh)) Hz" }

    public var label: String {
        var text = modeLabel
        if let colorFormat { text += " · \(colorFormat.label)" }
        if let fullRange { text += fullRange ? ", full range" : ", limited range" }
        if let hdr, hdr.eotf != .sdr { text += " · \(hdr.eotf.label)" }
        return text
    }
}

/// The source's HDR InfoFrame, as the card reports it (0x65): header
/// `87 01 1a` then the payload, without the InfoFrame checksum byte.
public struct EzcapHDRInfo: Sendable, Equatable {
    public enum EOTF: Int, Sendable {
        case sdr = 0, hdrGamma, pq, hlg

        public var label: String {
            switch self {
            case .sdr: "SDR"
            case .hdrGamma: "HDR (gamma)"
            case .pq: "HDR10 (PQ)"
            case .hlg: "HLG"
            }
        }
    }

    public var eotf: EOTF
    /// Mastering display peak, MaxCLL and MaxFALL in nits; 0 when not given.
    public var masteringPeak: Int
    public var maxCLL: Int
    public var maxFALL: Int

    public init?(_ d: [UInt8]) {
        guard d.count >= 3 + 26, d[0] == 0x87 else { return nil }
        let p = Array(d[3...])
        func u16(_ i: Int) -> Int { Int(p[i]) | Int(p[i + 1]) << 8 }
        eotf = EOTF(rawValue: Int(p[0] & 7)) ?? .sdr
        masteringPeak = u16(18)
        maxCLL = u16(22)
        maxFALL = u16(24)
    }
}
