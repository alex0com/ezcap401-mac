import AppKit
import EzcapKit
import SwiftUI

struct PreviewPane: View {
    @Environment(CardModel.self) private var card
    @Environment(CaptureModel.self) private var capture

    var body: some View {
        @Bindable var capture = capture
        VStack(spacing: 0) {
            HStack {
                sourceMenu
                Toggle("Send to camera", isOn: $capture.feedCamera)
                    .toggleStyle(.checkbox)
                    .help("Show this preview as the “ezcap401 (raw)” camera in other apps")
                InfoButton(.virtualCamera)
                Spacer()
                Button {
                    NSApp.keyWindow?.toggleFullScreen(nil)
                } label: { Label("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right") }
            }
            .padding(8)
            ZStack(alignment: .topLeading) {
                if let pipeline = capture.pipeline {
                    MetalLayerView(pipeline: pipeline)
                } else {
                    Color.black
                }
                if capture.source != .off { statsOverlay }
                if capture.source == .off {
                    Text("Choose a source above. Raw capture gets every format at the card's full rate.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(.black)
            if !capture.status.isEmpty {
                Note(.warning, capture.status).padding(8).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .navigationTitle("Preview")
    }

    private var sourceMenu: some View {
        Menu(capture.source.label) {
            Button("Off") { capture.stop() }
            Divider()
            Menu("Raw (full rate, through the helper)") {
                ForEach(card.formats.filter { $0.kind != .mjpeg }) { format in
                    Menu(format.name) {
                        ForEach(format.modes) { mode in
                            Menu(mode.sizeLabel) {
                                ForEach(mode.frameRates, id: \.self) { rate in
                                    Button("\(MacFormat.rateLabel(rate)) fps") { capture.startRaw(mode, rate: rate) }
                                }
                            }
                        }
                    }
                }
            }
            Menu("macOS (what other apps get)") {
                Button("Automatic (match the HDMI input)") { capture.startMac(input: card.input?.signal) }
                Divider()
                ForEach(capture.macFormats) { format in
                    Button(format.label) { capture.startMac(format, input: card.input?.signal) }
                }
            }
        }
        .frame(maxWidth: 420)
    }

    private var statsOverlay: some View {
        let s = capture.stats
        var lines = [String(format: "%@ %.0f×%.0f · %.1f fps", s.format, s.size.width, s.size.height, capture.fps)]
        lines.append(String(format: "to screen %.1f ms · delivered %.1f ms", s.latency * 1000, s.delivery * 1000))
        if case .raw = capture.source {
            lines.append(String(format: "%.0f MB/s · %d dropped", capture.megabytesPerSecond, s.dropped))
        }
        if let input = card.input?.signal { lines.append("HDMI in: \(input.label)") }
        return VStack(alignment: .leading, spacing: 2) {
            ForEach(lines, id: \.self) { Text($0) }
        }
        .font(.system(size: 11, design: .monospaced))
        .foregroundStyle(.white)
        .padding(6)
        .background(.black.opacity(0.6), in: .rect(cornerRadius: 6))
        .padding(8)
        .help("Latency: from a frame's last byte arriving over USB to it being on screen")
    }
}

/// Hosts the pipeline's CAMetalLayer and keeps its drawable size in pixels.
struct MetalLayerView: NSViewRepresentable {
    let pipeline: VideoPipeline

    func makeNSView(context: Context) -> LayerView {
        let view = LayerView()
        view.pipeline = pipeline
        view.wantsLayer = true
        view.layer = pipeline.layer
        return view
    }

    func updateNSView(_ view: LayerView, context: Context) {}

    final class LayerView: NSView {
        var pipeline: VideoPipeline?

        override func layout() {
            super.layout()
            updateSize()
        }

        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            updateSize()
        }

        private func updateSize() {
            let scale = window?.backingScaleFactor ?? 2
            pipeline?.layer.contentsScale = scale
            pipeline?.setDrawableSize(CGSize(width: bounds.width * scale, height: bounds.height * scale))
        }
    }
}
