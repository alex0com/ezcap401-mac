import SwiftUI

@main
struct EzcapMacApp: App {
    @State private var card = CardModel()
    @State private var capture = CaptureModel()

    var body: some Scene {
        WindowGroup("ezcap-mac") {
            ContentView()
                .environment(card)
                .environment(capture)
                .frame(minWidth: 900, minHeight: 600)
                .onAppear { card.start() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    capture.stop()  // hands the card back to macOS
                }
        }
        .commands {
            CommandGroup(after: .toolbar) {
                Button("Refresh Card") { Task { await card.refreshAll() } }.keyboardShortcut("r")
            }
        }
    }
}

enum Pane: String, CaseIterable, Identifiable {
    case overview, link, edid, formats, preview, camera, setups, help, diagnostics

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: "Overview"
        case .link: "USB Link"
        case .edid: "EDID"
        case .formats: "Video Formats"
        case .preview: "Preview"
        case .camera: "Virtual Camera"
        case .setups: "Recommended Setups"
        case .help: "Help"
        case .diagnostics: "Diagnostics"
        }
    }

    var icon: String {
        switch self {
        case .overview: "gauge"
        case .link: "cable.connector"
        case .edid: "display"
        case .formats: "film.stack"
        case .preview: "play.rectangle"
        case .camera: "web.camera"
        case .setups: "star"
        case .help: "questionmark.circle"
        case .diagnostics: "stethoscope"
        }
    }
}

struct ContentView: View {
    @Environment(CardModel.self) private var card
    @State private var pane: Pane? = .overview

    var body: some View {
        NavigationSplitView {
            List(Pane.allCases, selection: $pane) { pane in
                Label(pane.title, systemImage: pane.icon).tag(pane)
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 210)
            .safeAreaInset(edge: .bottom) {
                Label(card.connected ? "ezcap401 connected" : "No card",
                      systemImage: card.connected ? "checkmark.circle.fill" : "xmark.circle")
                    .foregroundStyle(card.connected ? .green : .secondary)
                    .font(.callout)
                    .padding(10)
            }
        } detail: {
            switch pane ?? .overview {
            case .overview: OverviewView()
            case .link: LinkView()
            case .edid: EDIDView()
            case .formats: FormatsView { pane = .preview }
            case .preview: PreviewPane()
            case .camera: CameraView()
            case .setups: SetupsView { pane = .preview }
            case .help: HelpView { pane = $0 }
            case .diagnostics: DiagnosticsView()
            }
        }
    }
}
