import Foundation
import Testing

@testable import EzcapKit

func fixture(_ name: String) throws -> [UInt8] {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures"))
    return [UInt8](try Data(contentsOf: url))
}

private func bytes(_ hex: String) -> [UInt8] {
    hex.split(separator: " ").map { UInt8($0, radix: 16)! }
}

// Replies captured from an ezcap401 on firmware 2422.02.02.01.
@Suite struct IdentityTests {
    @Test func firmwareVersionIsZeroTerminated() {
        let reply = Array("2422.02.02.01.250618.NKOV.EC4010001".utf8) + [UInt8](repeating: 0, count: 93)
        #expect(Ezcap.text(reply) == "2422.02.02.01.250618.NKOV.EC4010001")
        #expect(EzcapCard.isTested(firmware: Ezcap.text(reply)))
        #expect(!EzcapCard.isTested(firmware: "2420.02.02.01.241126.NKJV"))
        #expect(!EzcapCard.isTested(firmware: nil))
    }

    @Test func countedText() {
        #expect(Ezcap.text(bytes("09 00 00 00 45 43 34 30 31 30 30 30 31 00 00")) == "EC4010001")
        #expect(Ezcap.text(bytes("03 00 00 00 65 7a 63 00 00 00")) == "ezc")
        #expect(Ezcap.text([UInt8](repeating: 0, count: 16)) == nil)
    }
}

@Suite struct HDRInfoTests {
    @Test func sdrInfoFrame() throws {
        // 3840×2160 at 60 Hz from a Mac through a dock: header only, EOTF 0.
        let reply = bytes("87 01 1a") + [UInt8](repeating: 0, count: 27) + [0xFC, 0x15]
        let info = try #require(EzcapHDRInfo(reply))
        #expect(info.eotf == .sdr)
    }

    @Test func pqInfoFrame() throws {
        var payload = [UInt8](repeating: 0, count: 26)
        payload[0] = 2  // PQ
        payload[18] = 0xE8; payload[19] = 0x03  // 1000 nits
        payload[22] = 0x20; payload[23] = 0x03  // MaxCLL 800
        let info = try #require(EzcapHDRInfo(bytes("87 01 1a") + payload))
        #expect(info.eotf == .pq)
        #expect(info.masteringPeak == 1000)
        #expect(info.maxCLL == 800)
    }

    @Test func noInfoFrame() {
        #expect(EzcapHDRInfo([UInt8](repeating: 0, count: 32)) == nil)
    }

    @Test func signalTotalsAndVIC() throws {
        // 3840×2160 at 59.99 Hz, 4400×2250 total, YCbCr 4:2:2, VIC 97.
        var signal = try #require(EzcapInputSignal(timing: bytes(
            "30 00 ca 08 30 11 70 08 00 0f 52 00 80 01 6f 17 b9 34 00 0a")))
        #expect(signal.hTotal == 4400 && signal.vTotal == 2250)
        #expect(abs((signal.pixelClockMHz ?? 0) - 593.9) < 0.1)
        signal.apply(aviInfoFrame: bytes("82 02 0d 75 32 a8 00 61 00"))
        #expect(signal.colorFormat == .ycbcr422)
        #expect(signal.vic == 97)
        #expect(signal.colorFormat?.isFullColor == false)
    }
}

@Suite struct VideoFormatTests {
    // The configuration descriptor of an ezcap401 linked at 10 Gb/s.
    @Test func parsesEveryFormat() throws {
        let formats = VideoFormat.parse(configuration: try fixture("ezcap401-config-10g.bin"))
        #expect(formats.map(\.name) == ["YUY2", "MJPG", "NV12", "RGB24", "P010"])
        #expect(formats.map(\.index) == [1, 2, 3, 5, 7])
        let nv12 = try #require(formats.first { $0.name == "NV12" })
        let q = try #require(nv12.modes.first { $0.width == 2560 && $0.height == 1440 })
        #expect(q.frameRates.first == 144)
        #expect(q.frameRates.contains(59.94))
        #expect(nv12.isBT709 == true)
        #expect(formats.first { $0.name == "MJPG" }?.isBT709 == false)  // labelled BT.601
        let rgb = try #require(formats.first { $0.name == "RGB24" })
        #expect(rgb.bitsPerPixel == 24)
        #expect(!rgb.visibleToMacOS)
        #expect(rgb.modes.map(\.sizeLabel) == ["1920×1080", "2560×1080", "2560×1440", "3840×2160"])
        #expect(rgb.modes.last?.frameRates.first == 30)
    }

    @Test func findsTheControlUnit() throws {
        let (interface, unit) = try IOKitTransport.findExtensionUnit(try fixture("ezcap401-config-10g.bin"))
        #expect(interface == 0)
        #expect(unit == 4)
    }
}

@Suite struct EDIDPresetTests {
    // Expected bytes come from edid/make-novrr.py run on the same Default table.
    @Test(arguments: [
        (EDIDPreset.hdmi21, "ezcap-novrr.bin"),
        (EDIDPreset.hdmi21at40, "ezcap-novrr-frl40.bin"),
        (EDIDPreset.classicHDMI, "ezcap-tmds.bin"),
        (EDIDPreset.responsive1440, "ezcap-tmds-1440-rgb.bin"),
    ])
    func matchesThePythonTool(preset: EDIDPreset, file: String) throws {
        let built = try preset.build(from: try fixture("table0-default.bin"))
        let expected = try fixture(file)
        #expect(built == expected)
    }

    @Test func sharp4K60IsRGBClassicHDMI() throws {
        let built = try EDIDPreset.sharp4K60.build(from: try fixture("table0-default.bin"))
        let summary = try #require(EDIDSummary(built))
        #expect(summary.name == "EZ-4K60RGB")
        #expect(summary.frlRate == 0)
        #expect(!summary.deepColor && !summary.hdr && !summary.ycbcr444 && !summary.ycbcr422)
        #expect(summary.y420VICs.isEmpty)
        #expect(summary.nativeMode?.label == "3840×2160@60")
        let allFit = summary.modes.allSatisfy { $0.fitsTMDS }
        #expect(allFit)
        #expect(summary.vrr == nil && !summary.freeSync)
    }

    @Test func responsive1440IsNative() throws {
        let built = try EDIDPreset.responsive1440.build(from: try fixture("table0-default.bin"))
        #expect(EDIDSummary(built)?.nativeMode?.label == "2560×1440@144")
    }

    @Test func defaultCapabilities() throws {
        let summary = try #require(EDIDSummary(try fixture("table0-default.bin")))
        #expect(summary.name == "Default")
        #expect(summary.frlRate == 6)
        #expect(summary.maxTMDSMHz == 600)
        #expect(!summary.dsc)
        #expect(summary.hdr && summary.deepColor)
        #expect(summary.y420VICs == [97, 96, 118, 117])
        #expect(summary.vrr == 48...360)
    }

    @Test func table4IsSingleMode() throws {
        let summary = try #require(EDIDSummary(try fixture("table4-1440p144.bin")))
        #expect(summary.uniqueModes.map(\.label) == ["2560×1440@144"])
        #expect(summary.frlRate == 0)
    }

    @Test func refusesNonEDID() {
        #expect(throws: EzcapError.self) { try EDIDPreset.sharp4K60.build(from: [UInt8](repeating: 0, count: 256)) }
    }
}

@Suite struct UnlistedRateTests {
    @Test func fullColourAt1440pAsks120AndGets89() throws {
        let formats = VideoFormat.parse(configuration: try fixture("ezcap401-config-10g.bin"))
        let rgb = try #require(formats.first { $0.name == "RGB24" }?.modes.first { $0.width == 2560 && $0.height == 1440 })
        #expect(rgb.frameRates.first == 60)
        #expect(rgb.allRates.first == 120)
        #expect(rgb.isUnlisted(120) && !rgb.isUnlisted(60))
        #expect(rgb.deliveredRate(120) == 89)
        #expect(rgb.bytesPerSecond(at: 120) == Double(2560 * 1440 * 3 * 89))
        #expect(EzcapRaw.startRequest(rgb, frameRate: 120) == "START 5 3 120.000 SHM EXACT\n")
        #expect(EzcapRaw.startRequest(rgb, frameRate: 60) == "START 5 3 60.000 SHM\n")
    }

    @Test func otherModesHaveNone() throws {
        let formats = VideoFormat.parse(configuration: try fixture("ezcap401-config-10g.bin"))
        let nv12 = try #require(formats.first { $0.name == "NV12" }?.modes.first { $0.width == 2560 && $0.height == 1440 })
        #expect(nv12.unlistedRates.isEmpty)
        #expect(nv12.allRates == nv12.frameRates)
    }
}
