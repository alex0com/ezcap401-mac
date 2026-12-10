import AppKit
import EzcapKit
import Foundation
import Observation

/// Everything the app knows about the card, and the actions that change it.
@MainActor
@Observable
final class CardModel {
    struct Identity: Equatable {
        var firmware: String?
        var serial: String?
        var manufacturer: String?
        var tested: Bool { EzcapCard.isTested(firmware: firmware) }
    }

    struct LogEntry: Identifiable {
        let id = UUID()
        let time = Date()
        let text: String
        let isError: Bool
    }

    // Connection
    var connected = false
    var registry: IOKitTransport.RegistryInfo?
    var identity = Identity()
    // USB link
    var forceSpeed: Int?
    var hostProtocol: Int?
    // HDMI
    var input: EzcapInput?
    // EDID
    var activeTable: Int?
    var tables: [EDIDSummary?] = Array(repeating: nil, count: Ezcap.edidTableCount)
    var live: EDIDSummary?
    // Formats
    var formats: [VideoFormat] = []

    var busy: String?
    var lastError: String?
    var log: [LogEntry] = []

    /// Allow writes on firmware this app wasn't tested with.
    var allowUntestedWrites = UserDefaults.standard.bool(forKey: "allowUntestedWrites") {
        didSet { UserDefaults.standard.set(allowUntestedWrites, forKey: "allowUntestedWrites") }
    }

    /// The EDID to keep serving after replugs (see `checkKeptEDID`).
    var keptEDID: [UInt8]? = (UserDefaults.standard.data(forKey: "keptEDID")).map { [UInt8]($0) } {
        didSet { UserDefaults.standard.set(keptEDID.map { Data($0) }, forKey: "keptEDID") }
    }
    var keeperStatus = ""

    private let service = CardService.shared
    private var pollTask: Task<Void, Never>?
    private var reapplies: [Date] = []

    var canWrite: Bool { connected && (identity.tested || allowUntestedWrites) }

    var defaultEDID: [UInt8]? { tables.first.flatMap { $0?.bytes } }

    // MARK: - Polling

    func start() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                await self?.poll(full: tick == 0)
                tick += 1
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// Light polling every 2 s (link, input, live EDID); everything after a
    /// (re)connect.
    private func poll(full: Bool) async {
        let info = IOKitTransport.registryInfo()
        let wasConnected = connected
        registry = info
        connected = info != nil
        guard connected else {
            if wasConnected { note("The card was disconnected.") }
            input = nil
            return
        }
        if !wasConnected || full {
            await refreshAll()
            return
        }
        await refreshInput()
        await checkKeptEDID()
    }

    func refreshAll() async {
        do {
            let snapshot = try await service.run { card in
                (identity: Identity(firmware: try? card.firmwareVersion(), serial: try? card.serialNumber(),
                                    manufacturer: try? card.manufacturer()),
                 forceSpeed: try card.forceSpeed(), hostProtocol: try card.hostProtocol(),
                 input: try card.inputSignal(), active: try card.activeEDIDTable(),
                 tables: try (0..<Ezcap.edidTableCount).map { try card.edidTable($0).flatMap(EDIDSummary.init) },
                 live: try card.liveEDID().flatMap(EDIDSummary.init))
            }
            identity = snapshot.identity
            forceSpeed = snapshot.forceSpeed
            hostProtocol = snapshot.hostProtocol
            input = snapshot.input
            activeTable = snapshot.active
            tables = snapshot.tables
            live = snapshot.live
            lastError = nil
        } catch {
            lastError = "\(error)"
        }
        if formats.isEmpty, !service.isRelayed, let d = try? await service.configurationDescriptor() {
            formats = VideoFormat.parse(configuration: d)
        }
        await checkKeptEDID()
    }

    func refreshInput() async {
        do {
            let (input, live) = try await service.run { card in
                (try card.inputSignal(), try card.liveEDID().flatMap(EDIDSummary.init))
            }
            self.input = input
            self.live = live
            lastError = nil
        } catch {
            lastError = "\(error)"
        }
    }

    // MARK: - Actions

    /// Change the USB link setting, wait for the card to come back (up to
    /// 20 s) and report the speed it reconnected at.
    func setForceSpeed(_ speed: Ezcap.ForceSpeed) async {
        guard canWrite else { return }
        busy = "Changing the USB link…"
        defer { busy = nil }
        do {
            let current = try await service.run { try $0.forceSpeed() }
            guard current != speed.rawValue else {
                note("The card is already set to \(speed.label).")
                return
            }
            try await service.run { try $0.setForceSpeed(speed) }
            note("Set force speed to \(speed.label). The card reconnects now.")
        } catch {
            fail("Changing the link speed failed: \(error)")
            return
        }
        try? await Task.sleep(for: .seconds(2))
        for _ in 0..<18 {
            if let info = IOKitTransport.registryInfo(), let speed = info.linkSpeed {
                registry = info
                note("The card is back at \(Self.speedLabel(speed)).")
                await refreshAll()
                return
            }
            try? await Task.sleep(for: .seconds(1))
        }
        fail("The card didn't come back within 20 s. Unplug it and plug it back in.")
    }

    func selectTable(_ table: Int) async {
        guard canWrite else { return }
        busy = "Selecting EDID table \(table)…"
        defer { busy = nil }
        do {
            try await service.run { try $0.setActiveEDIDTable(table) }
            // Serve it now too, so no HDMI replug is needed.
            if let edid = tables[table]?.bytes {
                try await service.run { try $0.loadLiveEDID(edid) }
            }
            note("Table \(table) is now active and being served.")
            if keptEDID != nil {
                keptEDID = nil
                note("Stopped keeping a custom EDID, so the table stays.")
            }
            await refreshAll()
        } catch {
            fail("Selecting table \(table) failed: \(error)")
        }
    }

    /// Serve `edid` from the card's memory and pulse hot-plug.
    func loadEDID(_ edid: [UInt8], keep: Bool) async {
        guard canWrite else { return }
        let name = EDIDSummary(edid)?.name ?? "EDID"
        busy = "Loading \(name)…"
        defer { busy = nil }
        do {
            try await service.run { try $0.loadLiveEDID(edid) }
            note("Serving \(name). The source re-reads it now.")
            keptEDID = keep ? edid : nil
            reapplies = []
            await refreshInput()
        } catch {
            fail("Loading \(name) failed: \(error)")
        }
    }

    func applyPreset(_ preset: EDIDPreset, keep: Bool) async {
        guard let source = defaultEDID else {
            fail("Table 0 (Default) couldn't be read, so presets can't be built.")
            return
        }
        do {
            await loadEDID(try preset.build(from: source), keep: keep)
        } catch {
            fail("\(error)")
        }
    }

    func pulseHotPlug() async {
        guard canWrite else { return }
        busy = "Pulsing hot-plug…"
        defer { busy = nil }
        do {
            try await service.run { try $0.pulseHotPlug() }
            note("Pulsed HDMI hot-plug; the source re-reads the EDID.")
        } catch {
            fail("Hot-plug pulse failed: \(error)")
        }
    }

    func stopKeeping() {
        keptEDID = nil
        keeperStatus = ""
        note("Stopped keeping the custom EDID.")
    }

    /// An EDID loaded into memory is lost when the card is unplugged or the
    /// HDMI cable is replugged; load it again when that happens. More than 3
    /// re-applies in 2 minutes means something keeps reverting it: pause.
    private func checkKeptEDID() async {
        guard let kept = keptEDID, connected, busy == nil else { return }
        let name = EDIDSummary(kept)?.name ?? "the custom EDID"
        if let live, live.bytes == kept {
            keeperStatus = "Keeping \(name)."
            return
        }
        reapplies = reapplies.filter { Date().timeIntervalSince($0) < 120 }
        guard reapplies.count < 3 else {
            keeperStatus = "Paused: the card reverted \(name) 3 times in 2 minutes."
            return
        }
        reapplies.append(Date())
        do {
            try await service.run { try $0.loadLiveEDID(kept) }
            keeperStatus = "Re-applied \(name) at \(Date().formatted(date: .omitted, time: .shortened))."
            note("The card had fallen back to its flash EDID; re-applied \(name).")
            await refreshInput()
        } catch {
            keeperStatus = "Couldn't re-apply \(name): \(error)"
        }
    }

    // MARK: - Diagnostics

    struct ProbeResult: Identifiable {
        let id = UUID()
        let command: Ezcap.Command
        let reply: String
    }

    /// Send every read-only command and show the raw replies.
    func probe() async -> [ProbeResult] {
        let commands = Ezcap.Command.allCases.filter(\.isRead)
        let replies = await (try? service.run { card in
            commands.map { command -> String in
                do {
                    let data = try card.command(command)
                    return data.isEmpty ? "acknowledged" : Ezcap.hex(data.prefix(48)) + (data.count > 48 ? " …" : "")
                } catch {
                    return "error: \(error)"
                }
            }
        }) ?? commands.map { _ in "card not reachable" }
        return zip(commands, replies).map { ProbeResult(command: $0, reply: $1) }
    }

    /// A text report of everything the app knows, for troubleshooting.
    func report() -> String {
        var lines = ["ezcap-mac report, \(Date().formatted())", ""]
        lines.append("Card: \(connected ? "connected" : "not connected")")
        lines.append("Firmware: \(identity.firmware ?? "?") (\(identity.tested ? "tested" : "not tested with this app"))")
        lines.append("Serial: \(identity.serial ?? "?")")
        if let registry {
            lines.append("USB link: \(registry.linkSpeed.map(Self.speedLabel) ?? "?")"
                + (registry.behindHub ? ", behind a hub" : ", direct"))
        }
        lines.append("Force speed: \(forceSpeed.map(String.init) ?? "?"), host protocol: \(hostProtocol.map(String.init) ?? "?")")
        lines.append("HDMI input: \(input?.label ?? "?")")
        if let clock = input?.signal?.pixelClockMHz { lines.append(String(format: "Pixel clock: %.1f MHz", clock)) }
        lines.append("Active EDID table: \(activeTable.map(String.init) ?? "?")")
        for (i, t) in tables.enumerated() {
            lines.append("  table \(i): " + (t.map { "\($0.name) · \($0.uniqueModes.map(\.label).joined(separator: ", "))" } ?? "empty"))
        }
        if let live {
            lines.append("Live EDID: \(live.name), FRL \(live.frlLabel), colour \(live.colorLabel), VRR \(live.vrrLabel)")
            lines.append("  " + Ezcap.hex(live.bytes))
        }
        lines.append("Kept EDID: \(keptEDID.flatMap(EDIDSummary.init)?.name ?? "none")")
        lines.append("")
        lines.append("Formats:")
        for f in formats {
            lines.append("  #\(f.index) \(f.name): " + f.modes.map { "\($0.sizeLabel)@\(Int($0.frameRates.first ?? 0))" }.joined(separator: ", "))
        }
        lines.append("")
        lines.append("Log:")
        lines += log.map { "  \($0.time.formatted(date: .omitted, time: .standard)) \($0.isError ? "ERROR " : "")\($0.text)" }
        return lines.joined(separator: "\n")
    }

    // MARK: - Helpers

    func note(_ text: String) {
        log.append(LogEntry(text: text, isError: false))
    }

    func fail(_ text: String) {
        lastError = text
        log.append(LogEntry(text: text, isError: true))
    }

    static func speedLabel(_ bitsPerSecond: Int) -> String {
        switch bitsPerSecond {
        case 10_000_000_000...: "10 Gb/s"
        case 5_000_000_000...: "5 Gb/s"
        case 480_000_000...: "USB 2 (480 Mb/s)"
        default: "\(bitsPerSecond / 1_000_000) Mb/s"
        }
    }
}
