import Testing

@testable import EzcapKit

@Suite struct EzcapRawTests {
    // From `ezcap-uvc list --plain` on an ezcap401 (firmware 2422.02.02.01) at 10 Gb/s.
    static let list = """
        1 YUY2 4 2560 1440 60.000 59.940 50.000 30.000 29.970 25.000
        3 NV12 4 2560 1440 144.000 120.000 60.000 59.940 50.000 30.000 29.970 25.000
        5 RGB24 4 3840 2160 30.000 29.970 25.000

        not a mode
        """

    @Test func parsesModesAndSkipsOtherLines() {
        let modes = EzcapRaw.parseModes(Self.list)
        #expect(modes.count == 3)
        #expect(modes[1] == EzcapRaw.Mode(
            formatIndex: 3, formatName: "NV12", frameIndex: 4, width: 2560, height: 1440,
            frameRates: [144, 120, 60, 59.94, 50, 30, 29.97, 25]))
        #expect(modes[2].formatName == "RGB24")
    }

    @Test func bandwidth() {
        let modes = EzcapRaw.parseModes(Self.list)
        #expect(modes[1].bytesPerSecond(at: 144) == 2560 * 1440 * 1.5 * 144)
        #expect(modes[2].bytesPerSecond(at: 30) == Double(3840 * 2160 * 3 * 30))
    }

    @Test func startRequest() {
        let mode = EzcapRaw.parseModes(Self.list)[1]
        #expect(EzcapRaw.startRequest(mode, frameRate: 144) == "START 3 4 144.000 SHM\n")
        #expect(EzcapRaw.startRequest(mode, frameRate: 59.94, sharedMemory: false) == "START 3 4 59.940\n")
    }

    @Test func parsesFrameHeader() {
        var b: [UInt8] = Array("UVCS".utf8)
        b += [0x00, 0x0A, 0, 0, 0xA0, 0x05, 0, 0]  // 2560 x 1440
        b += Array("NV12".utf8)
        b += [0x00, 0x40, 0x54, 0x00]  // 5_521_408
        b += [0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11]
        b += [7, 0, 0, 0]
        let h = EzcapRaw.FrameHeader(b)
        #expect(h?.inSharedMemory == true)
        #expect(h?.width == 2560 && h?.height == 1440)
        #expect(h?.fourCC == "NV12")
        #expect(h?.size == 0x54_4000)
        #expect(h?.timestampNanos == 0x1122_3344_5566_7788)
        #expect(h?.sequence == 7)
        #expect(h?.slotOffset == EzcapRaw.sharedMemorySlotBytes)  // 7 % 3 = 1
        #expect(EzcapRaw.PixelFormat(fourCC: h!.fourCC) == .nv12)
    }

    @Test func rejectsOtherHeaders() {
        #expect(EzcapRaw.FrameHeader([UInt8](repeating: 0, count: 32)) == nil)
        #expect(EzcapRaw.FrameHeader(Array("UVCF".utf8)) == nil)
        #expect(EzcapRaw.PixelFormat(fourCC: "MJPG") == nil)
    }

    @Test func slotsHoldTheLargestFrameAndAreWholePages() {
        #expect(EzcapRaw.sharedMemorySlotBytes >= EzcapRaw.PixelFormat.bgr24.frameBytes(width: 3840, height: 2160))
        #expect(EzcapRaw.sharedMemorySlotBytes % 16384 == 0)
    }
}
