import EzcapKit
import SwiftUI

struct OverviewView: View {
    @Environment(CardModel.self) private var card
    @Environment(CaptureModel.self) private var capture

    var body: some View {
        Form {
            Section("Card") {
                if card.connected {
                    InfoRow("Firmware", topic: .firmware) {
                        Text(card.identity.firmware ?? "unknown")
                        if card.identity.tested {
                            Image(systemName: "checkmark.seal").foregroundStyle(.green).help("Tested with this app")
                        } else {
                            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                                .help("Not tested with this app")
                        }
                    }
                    InfoRow("Serial number", card.identity.serial ?? "?")
                    InfoRow("USB link", linkLabel, topic: .linkSpeed)
                    InfoRow("Force speed", forceLabel, topic: .forceSpeed)
                } else {
                    Note(.error, "No ezcap401 found. Plug it straight into the Mac with its USB-C cable.")
                }
            }

            if card.connected {
                Section("HDMI input") {
                    switch card.input {
                    case .signal(let s):
                        InfoRow("Mode", s.modeLabel, topic: .hdmiInput)
                        if let color = s.colorFormat {
                            InfoRow("Colour", color.label + (s.fullRange.map { $0 ? ", full range" : ", limited range" } ?? ""),
                                    topic: .chroma)
                        }
                        if let clock = s.pixelClockMHz {
                            InfoRow("Pixel clock", String(format: "%.0f MHz · %@", clock,
                                                          clock <= 600.5 ? "classic HDMI" : "HDMI 2.1"),
                                    topic: clock <= 600.5 ? .tmds : .frl)
                        }
                        InfoRow("Dynamic range", s.hdr?.eotf.label ?? "SDR", topic: .hdr)
                        if let vic = s.vic, vic > 0 {
                            InfoRow("Video code", "VIC \(vic)" + (CTAVideoCode.label(vic).map { " (\($0))" } ?? ""))
                        }
                    case .noSignal:
                        InfoRow("State", "Cable connected, no signal", topic: .hdmiInput)
                    case .disconnected:
                        InfoRow("State", "No HDMI cable", topic: .hdmiInput)
                    case nil:
                        InfoRow("State", "Reading…")
                    }
                }

                Section("EDID the source sees") {
                    if let live = card.live {
                        InfoRow("Live EDID", live.name, topic: .liveEDID)
                        InfoRow("Native mode", live.nativeMode?.label ?? "?")
                        InfoRow("HDMI 2.1", live.frlLabel, topic: .frl)
                        InfoRow("Colour", live.colorLabel, topic: .chroma)
                    }
                    InfoRow("Active table", card.activeTable.map { "\($0) · \(card.tables[$0]?.name ?? "?")" } ?? "?",
                            topic: .edidTables)
                    if card.keptEDID != nil { InfoRow("Keeping", card.keeperStatus, topic: .keepEDID) }
                }

                Section("Advice") {
                    let notes = advice
                    if notes.isEmpty { Text("Everything looks fine.").foregroundStyle(.secondary) }
                    ForEach(notes.indices, id: \.self) { notes[$0] }
                }
            }

            Section { ActivityBar() }
        }
        .formStyle(.grouped)
        .navigationTitle("Overview")
        .toolbar {
            Button { Task { await card.refreshAll() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .help("Read everything from the card again")
        }
    }

    private var linkLabel: String {
        guard let registry = card.registry else { return "?" }
        return (registry.linkSpeed.map(CardModel.speedLabel) ?? "?") + (registry.behindHub ? " · through a hub" : " · direct")
    }

    private var forceLabel: String {
        guard let value = card.forceSpeed else { return "?" }
        return Ezcap.ForceSpeed(rawValue: value)?.label ?? "\(value) (unknown)"
    }

    private var advice: [Note] {
        var notes: [Note] = []
        if let speed = card.registry?.linkSpeed, speed < 10_000_000_000 {
            notes.append(Note(.tip, "The card is linked at \(CardModel.speedLabel(speed)). Set USB Link › Force speed "
                + "to 10 Gb/s for high refresh rates."))
        }
        if card.registry?.behindHub == true {
            notes.append(Note(.warning, "The card is behind a hub or dock, which shares its bandwidth. Plug it straight "
                + "into the Mac."))
        }
        if let s = card.input?.signal {
            if let color = s.colorFormat, !color.isFullColor {
                notes.append(Note(.tip, "The source sends \(color.label), so colour detail is reduced before the card "
                    + "sees it. For sharp text, apply an RGB preset (EDID › Responsive 1440p144 or Sharp 4K60)."))
            }
            if s.width >= 3840, s.refresh < 61 {
                notes.append(Note(.tip, "4K at \(Int(s.refresh.rounded())) Hz. For a more responsive picture through "
                    + "a dock or adapter, 2560×1440 at 144 Hz fits classic HDMI (EDID › Responsive 1440p144)."))
            }
            if s.width == 2560, s.height == 1440, s.refresh > 100, capture.source == .off {
                notes.append(Note(.tip, "1440p above 100 Hz: macOS's own capture only manages about 91 fps of it. "
                    + "Use Preview › Raw › NV12 for the full rate."))
            }
        }
        return notes
    }
}

struct LinkView: View {
    @Environment(CardModel.self) private var card
    @State private var choice = Ezcap.ForceSpeed.gen2
    @State private var confirming = false

    var body: some View {
        Form {
            Section {
                InfoRow("Link now", card.registry?.linkSpeed.map(CardModel.speedLabel) ?? "?", topic: .linkSpeed)
                InfoRow("Card sees", hostLabel)
                InfoRow("Connected", card.registry.map { $0.behindHub ? "through a hub or dock" : "directly" } ?? "?",
                        topic: .hub)
            }
            Section {
                InfoRow("Setting on the card", card.forceSpeed.flatMap { Ezcap.ForceSpeed(rawValue: $0)?.label } ?? "?",
                        topic: .forceSpeed)
                Picker("Change to", selection: $choice) {
                    ForEach(Ezcap.ForceSpeed.allCases) { Text($0.label).tag($0) }
                }
                HStack {
                    Spacer()
                    Button("Apply…") { confirming = true }
                        .disabled(!card.canWrite || card.busy != nil || card.forceSpeed == choice.rawValue)
                }
                WriteGuard()
            } header: {
                Text("Force speed")
            } footer: {
                Text("Stored on the card; it survives unplugging. The card reconnects at once. "
                    + "Automatic links at 5 Gb/s on Macs; 10 Gb/s needs a 10 Gb/s USB-C or Thunderbolt port.")
                    .foregroundStyle(.secondary)
            }
            Section { ActivityBar() }
        }
        .formStyle(.grouped)
        .navigationTitle("USB Link")
        .onAppear { choice = card.forceSpeed.flatMap(Ezcap.ForceSpeed.init) ?? .gen2 }
        .confirmationDialog("Change the card's USB link to \(choice.label)?", isPresented: $confirming) {
            Button("Change") { Task { await card.setForceSpeed(choice) } }
        } message: {
            Text("The card disconnects and reconnects. Quit other apps using it first.")
        }
    }

    private var hostLabel: String {
        switch card.hostProtocol {
        case 0: "USB 2"
        case 1: "5 Gb/s"
        case 2: "10 Gb/s"
        default: "?"
        }
    }
}
