import EzcapKit
import SwiftUI

struct FormatsView: View {
    @Environment(CardModel.self) private var card
    @Environment(CaptureModel.self) private var capture
    var showPreview: () -> Void

    var body: some View {
        Form {
            Section {
                Text("Every way the card can send video to the Mac. MB/s is at the selected rate. macOS's own driver "
                    + "carries about 505 MB/s; raw capture about 1 GB/s.")
                    .foregroundStyle(.secondary)
                HStack { InfoButton(.formats); InfoButton(.macLimit); InfoButton(.rawCapture) }
            }
            if card.formats.isEmpty {
                Section { Text(card.connected ? "Reading the card's formats…" : "No card.").foregroundStyle(.secondary) }
            }
            ForEach(card.formats) { format in
                Section {
                    ForEach(format.modes) { mode in
                        ModeRow(format: format, mode: mode, showPreview: showPreview)
                    }
                } header: {
                    HStack {
                        Text(format.name).font(.headline)
                        Text(format.summary).foregroundStyle(.secondary)
                        Spacer()
                        Text(format.visibleToMacOS ? "macOS: yes" : "macOS: hidden")
                            .font(.caption).foregroundStyle(format.visibleToMacOS ? Color.secondary : Color.orange)
                        InfoButton(topic(for: format))
                    }
                }
            }
            if !capture.measurements.isEmpty || capture.measuring != nil {
                Section("Speed tests (through the helper)") {
                    if let measuring = capture.measuring {
                        HStack { ProgressView().controlSize(.small); Text("Measuring \(measuring)…") }
                    }
                    ForEach(capture.measurements) { m in
                        HStack {
                            Text(m.label)
                            Spacer()
                            Text(String(format: "%.1f fps · %.0f MB/s", m.fps, m.megabytesPerSecond))
                                .foregroundStyle(m.fps >= m.expectedFPS * 0.97 ? .green : .orange)
                        }
                    }
                }
            }
            if !capture.status.isEmpty { Section { Note(.warning, capture.status) } }
        }
        .formStyle(.grouped)
        .navigationTitle("Video Formats")
    }

    private func topic(for format: VideoFormat) -> HelpTopic {
        switch format.name {
        case "NV12": .nv12
        case "YUY2": .yuy2
        case "RGB24": .rgb24
        case "P010": .p010
        default: .mjpeg
        }
    }
}

private struct ModeRow: View {
    @Environment(CaptureModel.self) private var capture
    let format: VideoFormat
    let mode: EzcapRaw.Mode
    var showPreview: () -> Void
    @State private var rate: Double = 0

    var body: some View {
        HStack {
            Text(mode.sizeLabel).frame(width: 90, alignment: .leading).monospacedDigit()
            Picker("", selection: $rate) {
                ForEach(mode.allRates, id: \.self) { Text(rateLabel(mode, $0)).tag($0) }
            }
            .labelsHidden()
            .frame(width: 170)
            if let bytes = mode.bytesPerSecond(at: rate) {
                Text(bytes.megabytes).monospacedDigit().frame(width: 80, alignment: .trailing)
                    .foregroundStyle(bytes > USBBandwidth.cardLimit ? .red
                                     : bytes > USBBandwidth.macOSDriverLimit ? .orange : .primary)
                    .help(bytes > USBBandwidth.cardLimit ? "More than the card sends"
                          : bytes > USBBandwidth.macOSDriverLimit ? "Full rate only with raw capture" : "Fits macOS's driver")
            } else {
                Text("compressed").foregroundStyle(.secondary).frame(width: 80, alignment: .trailing)
            }
            Spacer()
            if format.kind != .mjpeg {
                Button("Preview") {
                    capture.startRaw(mode, rate: rate)
                    showPreview()
                }
                Button("Measure") { Task { await capture.measure(mode, rate: rate) } }
                    .disabled(capture.measuring != nil)
            } else {
                Text("via macOS").font(.caption).foregroundStyle(.secondary)
            }
        }
        .onAppear { if rate == 0 { rate = mode.frameRates.first ?? 60 } }
    }
}

/// "120 fps", or for a rate the card doesn't list, "120 → 89 fps (unlisted)".
func rateLabel(_ mode: EzcapRaw.Mode, _ rate: Double) -> String {
    let asked = MacFormat.rateLabel(rate)
    guard mode.isUnlisted(rate) else { return "\(asked) fps" }
    let delivered = mode.deliveredRate(rate)
    return delivered == rate ? "\(asked) fps (unlisted)" : "\(asked) → \(MacFormat.rateLabel(delivered)) fps (unlisted)"
}
