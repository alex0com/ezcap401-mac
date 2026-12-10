import Testing

@testable import EzcapKit

private func hex(_ bytes: [UInt8]) -> String {
    bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
}

private func bytes(_ hex: String) -> [UInt8] {
    hex.split(separator: " ").map { UInt8($0, radix: 16)! }
}

// Golden packets captured from an ezcap401 (firmware 2422.02.02.01) by ezcap-mac.
@Suite struct EzcapFramingTests {
    @Test func getForceSpeed() {
        #expect(hex(Ezcap.packet(.getForceSpeed)) == "a1 06 00 00 8d 00 00 00 cc")
    }

    @Test func setForceSpeed10G() {
        #expect(hex(Ezcap.packet(.setForceSpeed, payload: Ezcap.le32(1) + Ezcap.le32(3)))
            == "a1 0e 00 00 8e 00 00 00 01 00 00 00 03 00 00 00 bf")
    }

    @Test func protocolCheckUsesFlagZeroHeader() {
        #expect(hex(Ezcap.packet(.protocolCheck)) == "a0 06 00 00 67 00 00 00 f3")
    }

    @Test func longPayloadUsesTwoByteLength() {
        let packet = Ezcap.packet(.setLiveEDID, payload: [UInt8](repeating: 0, count: 6 + 0x80))
        // n = 1 + 4 + 134 = 139 = 0x8b
        #expect(Array(packet.prefix(8)) == [0xA1, 0x80, 0x8B, 0x00, 0x57, 0, 0, 0])
        #expect(packet.count == 4 + 4 + 134 + 1)
        #expect(packet.reduce(0, &+) == 0)
    }

    @Test func shortReply() throws {
        let request = Ezcap.packet(.protocolCheck)
        let data = try Ezcap.replyData(bytes("a0 06 00 00 02 00 00 00 58"), request: request)
        #expect(data == [2, 0, 0, 0])
        #expect(Ezcap.value(data) == 2)
    }

    @Test func acknowledgement() throws {
        let data = try Ezcap.replyData(bytes("a1 00 5f"), request: Ezcap.packet(.setForceSpeed))
        #expect(data.isEmpty)
    }

    @Test func longReplyValueIsFirstByte() throws {
        // [hdr] [0x80 | Lhi] [Llo] [00] [u32 count = 1] [value] ... [sum]
        var reply: [UInt8] = [0xA1, 0x80, 0x07, 0x00, 1, 0, 0, 0, 3, 0]
        reply.append(0 &- reply.reduce(0, &+))
        let data = try Ezcap.replyData(reply, request: Ezcap.packet(.getForceSpeed))
        #expect(data == [1, 0, 0, 0, 3, 0])
        #expect(Ezcap.value(data) == 3)
    }

    @Test func invertedHeaderIsAccepted() throws {
        var reply: [UInt8] = [~0xA1, 0x06, 0, 0, 2, 0, 0, 0]
        reply.append(0 &- reply.reduce(0, &+))
        #expect(try Ezcap.replyData(reply, request: Ezcap.packet(.hostProtocol)) == [2, 0, 0, 0])
    }

    @Test func rejectsBadChecksumAndForeignHeader() {
        let request = Ezcap.packet(.protocolCheck)
        #expect(throws: EzcapError.self) { try Ezcap.replyData(bytes("a0 06 00 00 02 00 00 00 59"), request: request) }
        #expect(throws: EzcapError.self) { try Ezcap.replyData(bytes("72 01 02 8b"), request: request) }
        #expect(throws: EzcapError.self) { try Ezcap.replyData(bytes("a0 06 00 00"), request: request) }
    }

    @Test func locationFromCaptureID() {
        #expect(IOKitTransport.locationID(fromCaptureID: "0x220000032ed0401") == 0x0220_0000)
        #expect(IOKitTransport.locationID(fromCaptureID: "0x1130002e1a4c06") == nil)  // another UVC camera
        #expect(IOKitTransport.locationID(fromCaptureID: "4BA85DDE-7965-43F0-BEF3-EF2BD91FB4D3") == nil)
    }
}

// Replies captured from an ezcap401 with a MacBook Air sending 2560×1440 at
// 120 Hz, 8-bit RGB, full range.
@Suite struct EzcapInputSignalTests {
    @Test func timingAndInfoFrame() throws {
        var signal = try #require(EzcapInputSignal(timing: bytes(
            "30 00 f5 05 c0 0a a0 05 00 0a 52 00 90 00 df 2e 7a 47 00 05 00 20 00 01 00 00 02 00 00 03 a0 12 10 ee 03 1e e7 75 15 00")))
        #expect(signal.width == 2560)
        #expect(signal.height == 1440)
        #expect(signal.refresh == 119.99)
        signal.apply(aviInfoFrame: bytes("82 02 0d ed 12 28 08 00 40 00 00 00 00 00 00 00 00 00 00 05"))
        #expect(signal.colorFormat == .rgb)
        #expect(signal.fullRange == true)
        #expect(signal.label == "2560×1440 at 119.99 Hz · RGB, full range")
    }

    @Test func noSignal() {
        #expect(EzcapInputSignal(timing: [UInt8](repeating: 0, count: 40)) == nil)
        #expect(EzcapInputSignal(timing: []) == nil)
    }

    @Test func limitedRangeYCbCr() throws {
        var signal = try #require(EzcapInputSignal(timing: bytes(
            "00 00 65 04 98 08 38 04 80 07 00 00 00 00 70 17")))
        // PB1 Y = 2 (4:4:4), PB5 YQ = 0 (limited)
        signal.apply(aviInfoFrame: bytes("82 02 0d 00 40 a8 00 10 00"))
        #expect(signal.colorFormat == .ycbcr444)
        #expect(signal.fullRange == false)
        #expect(signal.label == "1920×1080 at 60.00 Hz · YCbCr 4:4:4, limited range")
    }
}

@Suite struct EDIDSummaryTests {
    /// A one-block EDID with a 1920×1080@60 detailed timing and a name.
    private func edid(name: String = "TEST") -> [UInt8] {
        var e = [UInt8](repeating: 0, count: 128)
        e[0..<8] = [0, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0]
        // 148.5 MHz, 1920 + 280, 1080 + 45
        e[54..<72] = [0x02, 0x3A, 0x80, 0x18, 0x71, 0x38, 0x2D, 0x40, 0x58, 0x2C,
                      0x45, 0x00, 0, 0, 0, 0, 0, 0x1E]
        var d: [UInt8] = [0, 0, 0, 0xFC, 0] + Array(name.utf8) + [0x0A]
        d += [UInt8](repeating: 0x20, count: 18 - d.count)
        e[72..<90] = d[0..<18]
        e[127] = 0 &- e.prefix(127).reduce(0, &+)
        return e
    }

    @Test func decodesNameAndTiming() throws {
        let summary = try #require(EDIDSummary(edid()))
        #expect(summary.name == "TEST")
        #expect(summary.size == 128)
        #expect(summary.bytes == edid())
        #expect(summary.uniqueModes.map(\.label) == ["1920×1080@60"])
        #expect(summary.frlRate == 0)
        #expect(summary.vrr == nil)
    }

    @Test func rejectsBadChecksumAndHeader() {
        var e = edid()
        e[100] &+= 1
        #expect(EDIDSummary(e) == nil)
        #expect(EDIDSummary([UInt8](repeating: 0, count: 128)) == nil)
    }

    @Test func extensionWithHDMIForumBlock() throws {
        var e = edid()
        e[126] = 1
        e[127] = 0 &- e.prefix(127).reduce(0, &+)
        var x = [UInt8](repeating: 0, count: 128)
        x[0] = 0x02
        x[1] = 0x03
        // HDMI Forum VSDB: tag 3, length 10; FRL 6 (48 Gbps), VRR 48–360 Hz
        let vsdb: [UInt8] = [0x6A, 0xD8, 0x5D, 0xC4, 0x01, 0x78, 0x80, 0x60, 0x00, 0x70, 0x68]
        x[4..<4 + vsdb.count] = vsdb[...]
        x[2] = UInt8(4 + vsdb.count)
        x[127] = 0 &- x.prefix(127).reduce(0, &+)
        let summary = try #require(EDIDSummary(e + x))
        #expect(summary.size == 256)
        #expect(summary.frlRate == 6)
        #expect(summary.frlLabel == "12 Gbps x4 (48 Gbps)")
        #expect(summary.vrr == 48...360)
    }

    @Test func truncatedExtensionIsInvalid() {
        var e = edid()
        e[126] = 1
        e[127] = 0 &- e.prefix(127).reduce(0, &+)
        #expect(EDIDSummary.validSize(e) == nil)
    }
}
