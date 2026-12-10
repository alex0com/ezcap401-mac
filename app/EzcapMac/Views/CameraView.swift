import EzcapKit
import SwiftUI

struct CameraView: View {
    @Environment(CaptureModel.self) private var capture

    var body: some View {
        @Bindable var capture = capture
        Form {
            Section {
                Text("“ezcap401 (raw)” is a camera other apps can pick (OBS, Zoom, browsers). It shows this app's "
                    + "preview, so it reaches raw formats and full frame rates that macOS's own capture can't.")
                    .foregroundStyle(.secondary)
                InfoRow("Camera", capture.camera.isAvailable ? "Available to apps" : "Not installed", topic: .virtualCamera)
                Text(capture.camera.state.label).foregroundStyle(.secondary)
                HStack {
                    Button("Install Camera") { capture.camera.install() }
                    Button("Uninstall") { capture.camera.uninstall() }
                    Spacer()
                }
            }
            Section {
                Toggle("Send the preview to the camera", isOn: $capture.feedCamera)
                Text("The camera shows a picture while ezcap-mac is open and the preview is running. Apps choose "
                    + "the size and frame rate; the camera scales to fit.")
                    .foregroundStyle(.secondary)
                if capture.feedCamera, capture.source == .off {
                    Note(.tip, "Start the preview (Preview, or a Recommended Setup) to give the camera a picture.")
                }
            }
            Section("Notes") {
                Note(.tip, "The app must be in the Applications folder to install the camera.")
                Note(.tip, "While raw capture runs, the card itself is hidden from other apps; this camera is how they see it.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Virtual Camera")
    }
}

struct SetupsView: View {
    @Environment(CardModel.self) private var card
    @Environment(CaptureModel.self) private var capture
    var showPreview: () -> Void

    var body: some View {
        Form {
            setup(
                "Responsive Mac desktop through a USB-C dock or adapter",
                steps: [
                    "Applies the Responsive 1440p144 EDID (RGB, classic HDMI).",
                    "On the source Mac: System Settings › Displays › Show all resolutions, pick 2560×1440 (not a "
                        + "“looks like” mode) at 144 Hz.",
                    "Captures raw NV12 1440p144: the full 144 fps, uncompressed.",
                ],
                note: "Measured: 144 fps, about 5 ms per frame over USB. Through macOS's own capture this mode gets ~91 fps.",
                apply: {
                    await card.applyPreset(.responsive1440, keep: true)
                    startRaw("NV12", 2560, 1440, 144)
                })
            setup(
                "Full colour at 1440p, nearly 90 fps",
                steps: [
                    "Applies the Responsive 1440p144 EDID (RGB, classic HDMI).",
                    "On the source: 2560×1440 at 144 Hz, as for the responsive setup.",
                    "Captures raw RGB24 1440p, asked for 120 fps: the card sends 89 fps in full colour, all its USB link carries.",
                ],
                note: "An unlisted mode (tested on firmware 2422.02.02.01). Each frame takes 10 ms over USB, against 5 ms for NV12.",
                apply: {
                    await card.applyPreset(.responsive1440, keep: true)
                    startRaw("RGB24", 2560, 1440, 120)
                })
            setup(
                "Half colour at 1440p, 132 fps",
                steps: [
                    "Applies the Responsive 1440p144 EDID.",
                    "Captures raw YUY2 (4:2:2) 1440p, asked for 144 fps: the card sends 132 fps with twice NV12's colour detail.",
                ],
                note: "A middle ground between NV12 1440p144 and RGB24.",
                apply: {
                    await card.applyPreset(.responsive1440, keep: true)
                    startRaw("YUY2", 2560, 1440, 144)
                })
            setup(
                "Sharpest text at 4K",
                steps: [
                    "Applies the Sharp 4K60 EDID (RGB, classic HDMI).",
                    "On the source: 3840×2160 at 60 Hz (a Mac's default “looks like” modes send this).",
                    "Captures raw RGB24 4K at 30 fps: full colour on every pixel.",
                ],
                note: "For 60 fps at 4K use raw NV12 4K60 instead; colour detail is quartered but motion is smooth.",
                apply: {
                    await card.applyPreset(.sharp4K60, keep: true)
                    startRaw("RGB24", 3840, 2160, 30)
                })
            setup(
                "4K144 from a PC or console with HDMI 2.1",
                steps: [
                    "Applies the HDMI 2.1, no VRR EDID (48 Gbps).",
                    "On the source: 3840×2160 at 144 Hz.",
                    "Captures through macOS as MJPEG 4K144 (the only way the card sends 4K above 60 Hz).",
                ],
                note: "Most USB-C adapters and docks can't do HDMI 2.1 with this card; a GPU's own HDMI 2.1 port can.",
                apply: {
                    await card.applyPreset(.hdmi21, keep: true)
                    try? await Task.sleep(for: .seconds(4))
                    capture.startMac(input: card.input?.signal)
                    showPreview()
                })
            setup(
                "Use the card in OBS, Zoom or a browser",
                steps: [
                    "Virtual Camera › Install Camera, then approve it in System Settings.",
                    "Turn on Send the preview to the camera and start any preview.",
                    "In the other app, pick “ezcap401 (raw)”.",
                ],
                note: nil, apply: nil)
            Section { ActivityBar() }
        }
        .formStyle(.grouped)
        .navigationTitle("Recommended Setups")
    }

    private func startRaw(_ name: String, _ width: Int, _ height: Int, _ rate: Double) {
        guard let mode = card.formats.first(where: { $0.name == name })?.modes
            .first(where: { $0.width == width && $0.height == height })
        else {
            card.fail("The card doesn't offer \(name) \(width)×\(height).")
            return
        }
        capture.startRaw(mode, rate: mode.allRates.min { abs($0 - rate) < abs($1 - rate) } ?? rate)
        showPreview()
    }

    private func setup(_ title: String, steps: [String], note: String?, apply: (() async -> Void)?) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(steps.indices, id: \.self) { i in
                    Text("\(i + 1). \(steps[i])").fixedSize(horizontal: false, vertical: true)
                }
                if let note { Text(note).font(.callout).foregroundStyle(.secondary) }
            }
            if let apply {
                HStack {
                    Spacer()
                    Button("Apply and Start") { Task { await apply() } }
                        .disabled(!card.canWrite || card.busy != nil)
                }
            }
        } header: {
            Text(title).font(.headline)
        }
    }
}

struct DiagnosticsView: View {
    @Environment(CardModel.self) private var card
    @Environment(CaptureModel.self) private var capture
    @State private var probe: [CardModel.ProbeResult] = []
    @State private var probing = false

    var body: some View {
        @Bindable var card = card
        Form {
            Section("Capture helper") {
                InfoRow("Background helper", capture.helper.state == .enabled ? "Installed" : "Not installed", topic: .helper)
                Text(capture.helper.state.label).foregroundStyle(.secondary)
                if let error = capture.helper.lastError { Note(.error, error) }
                HStack {
                    Button("Install Helper") { capture.helper.install() }
                        .disabled(capture.helper.state == .enabled)
                    Button("Uninstall") { capture.helper.uninstall() }
                        .disabled(capture.helper.state == .notRegistered)
                    Button("Open Login Items") { capture.helper.openSettings() }
                    Spacer()
                }
                Text("Logs: /Library/Logs/ezcap-mac-helper.log (background helper), /tmp/ezcap-uvc.log (one-off).")
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Section("Safety") {
                Toggle("Allow changes on untested firmware", isOn: $card.allowUntestedWrites)
                Text("Tested: \(Ezcap.testedFirmwareLabel). This card: \(card.identity.firmware ?? "unknown").")
                    .foregroundStyle(.secondary)
            }
            Section("Read-only probe") {
                HStack {
                    Text("Sends every read command and shows the raw replies.")
                    Spacer()
                    Button(probing ? "Probing…" : "Run Probe") {
                        probing = true
                        Task {
                            probe = await card.probe()
                            probing = false
                        }
                    }
                    .disabled(probing || !card.connected)
                }
                ForEach(probe) { result in
                    VStack(alignment: .leading) {
                        Text(String(format: "0x%02X %@", result.command.rawValue, result.command.name)).font(.headline)
                        Text(result.reply).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    }
                }
            }
            Section("Log") {
                if card.log.isEmpty { Text("Nothing yet.").foregroundStyle(.secondary) }
                ForEach(card.log.reversed()) { entry in
                    HStack(alignment: .top) {
                        Text(entry.time.formatted(date: .omitted, time: .standard)).monospacedDigit().foregroundStyle(.secondary)
                        Text(entry.text).foregroundStyle(entry.isError ? .red : .primary)
                    }
                }
            }
            Section {
                HStack {
                    Spacer()
                    Button("Copy Report") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(card.report(), forType: .string)
                    }
                    Button("Save Report…") { saveReport() }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Diagnostics")
    }

    private func saveReport() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "ezcap-mac report.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? card.report().write(to: url, atomically: true, encoding: .utf8)
    }
}

extension Ezcap {
    static var testedFirmwareLabel: String { testedFirmware.joined(separator: ", ") }
}
