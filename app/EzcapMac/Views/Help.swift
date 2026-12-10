import SwiftUI

/// Short explanations, shown from ⓘ buttons and on the Help page.
enum HelpTopic: String, CaseIterable, Identifiable {
    case linkSpeed, forceSpeed, hub, firmware
    case hdmiInput, pixelClock, tmds, frl, dsc, chroma, colorRange, hdr, vrr
    case edid, edidTables, liveEDID, keepEDID, hotPlug, presets
    case formats, nv12, yuy2, rgb24, p010, mjpeg, macLimit
    case rawCapture, helper, latency, virtualCamera, hidpi

    var id: String { rawValue }

    var title: String {
        switch self {
        case .linkSpeed: "USB link speed"
        case .forceSpeed: "Force speed"
        case .hub: "Hubs and docks"
        case .firmware: "Firmware version"
        case .hdmiInput: "HDMI input"
        case .pixelClock: "Pixel clock"
        case .tmds: "Classic HDMI (TMDS)"
        case .frl: "HDMI 2.1 (FRL)"
        case .dsc: "DSC compression"
        case .chroma: "4:4:4, 4:2:2, 4:2:0"
        case .colorRange: "Full and limited range"
        case .hdr: "HDR"
        case .vrr: "VRR"
        case .edid: "EDID"
        case .edidTables: "Built-in EDID tables"
        case .liveEDID: "Live EDID"
        case .keepEDID: "Keep this EDID"
        case .hotPlug: "Hot-plug"
        case .presets: "EDID presets"
        case .formats: "USB video formats"
        case .nv12: "NV12"
        case .yuy2: "YUY2"
        case .rgb24: "RGB24"
        case .p010: "P010"
        case .mjpeg: "MJPEG"
        case .macLimit: "macOS's 500 MB/s limit"
        case .rawCapture: "Raw capture"
        case .helper: "Capture helper"
        case .latency: "Latency"
        case .virtualCamera: "Virtual camera"
        case .hidpi: "HiDPI (Retina) modes"
        }
    }

    var text: String {
        switch self {
        case .linkSpeed:
            "How fast the card's USB connection to this Mac runs. 10 Gb/s is needed for high refresh rates; "
                + "at 5 Gb/s the card falls back to slower modes."
        case .forceSpeed:
            "A setting stored on the card. Out of the box it's Automatic, which ends up at 5 Gb/s on Macs "
                + "(the card stalls on a USB step called BOS). 10 Gb/s skips that and links at full speed. "
                + "The card reconnects when you change it. Set it back to Automatic before using a slower port."
        case .hub:
            "A hub or dock shares one USB link between everything plugged into it. Plug the card straight "
                + "into the Mac for full bandwidth."
        case .firmware:
            "Read from the card. This app was tested on 2422.02.02.01; on other versions it won't change "
                + "settings unless you allow it in Diagnostics."
        case .hdmiInput:
            "What the source (your other computer or console) is sending into the card right now."
        case .pixelClock:
            "Pixels per second on the HDMI cable, including blanking. Classic HDMI tops out at 600 MHz; "
                + "anything higher needs HDMI 2.1 (FRL)."
        case .tmds:
            "HDMI 2.0 and earlier: up to 600 MHz, enough for 4K60, 1440p144 or 1080p240 in full colour. "
                + "Works through almost every adapter and dock."
        case .frl:
            "HDMI 2.1 signalling, up to 48 Gbps, needed for 4K above 60 Hz (4K120 only as 4:2:0 without it). "
                + "Needs HDMI 2.1 on both ends; many USB-C adapters and docks can't do it with this card."
        case .dsc:
            "Compression some HDMI 2.1 links use for very high modes. The card doesn't accept it, so a source "
                + "or dock that relies on DSC can't send those modes to it."
        case .chroma:
            "How much colour detail survives. 4:4:4 (and RGB) keeps colour for every pixel: sharp coloured "
                + "text. 4:2:2 halves it across; 4:2:0 quarters it. Brightness detail is always full."
        case .colorRange:
            "Full range uses 0–255 for each colour; limited uses 16–235. A mismatch looks washed out or crushed."
        case .hdr:
            "High dynamic range. The source tells the card with an HDR InfoFrame; SDR means a normal picture."
        case .vrr:
            "Variable refresh rate. Some adapters lose the picture when it's advertised, so presets remove it."
        case .edid:
            "The card's description of itself as a display: the modes, colours and HDMI features it accepts. "
                + "The source reads it and only offers what it lists. Changing it changes what your source sends."
        case .edidTables:
            "Seven EDIDs stored in the card. The active one is served after an HDMI replug or power cycle."
        case .liveEDID:
            "What the card is serving to the source right now. A loaded EDID lives in memory until the card "
                + "is unplugged or the HDMI cable is replugged; then the active table comes back."
        case .keepEDID:
            "The app checks the live EDID every few seconds and loads yours again when the card falls back, "
                + "even during raw capture. Quit the app and it stops."
        case .hotPlug:
            "A signal on the HDMI cable that tells the source a display was connected. Pulsing it makes the "
                + "source re-read the EDID without touching the cable."
        case .presets:
            "Ready-made EDIDs built from your card's own Default table. Loaded into memory only; the card's "
                + "flash is never written."
        case .formats:
            "How the card can send video to the Mac. macOS shows apps only some of them; raw capture reaches all."
        case .nv12:
            "Uncompressed, colour at quarter resolution (4:2:0). Smallest uncompressed format: 1440p at 144 fps."
        case .yuy2:
            "Uncompressed, colour at half resolution across (4:2:2). Sharper text than NV12, at up to 60 fps for 1440p."
        case .rgb24:
            "Uncompressed full colour (4:4:4). The sharpest text; up to 1440p60 or 4K30. Hidden by macOS."
        case .p010:
            "Uncompressed 10-bit 4:2:0, for HDR sources. Hidden by macOS."
        case .mjpeg:
            "Compressed JPEG frames. The only way the card sends 4K above 60 Hz. Some blockiness on fine text, "
                + "and decoding adds a little delay."
        case .macLimit:
            "Through macOS's own driver the card delivers at most about 505 MB/s of uncompressed video, so "
                + "1440p144 NV12 arrives at about 91 fps. Raw capture reads the card directly at up to about 1 GB/s."
        case .rawCapture:
            "Captures through the app's helper instead of macOS: every format, at the card's full rate. While "
                + "it runs, other apps can't use the card (use the virtual camera to share it)."
        case .helper:
            "A small program that needs administrator rights to take the card from macOS. Install it once as a "
                + "background item and it starts by itself; otherwise the app asks for your password each time."
        case .latency:
            "Here: from the moment a frame finished arriving over USB to it being on screen. The source's own "
                + "frame time and the card's processing come on top."
        case .virtualCamera:
            "A camera called “ezcap401 (raw)” that other apps (OBS, Zoom, browsers) can pick. It shows the "
                + "app's preview, so it reaches raw formats and full frame rates."
        case .hidpi:
            "Retina (“looks like”) modes on a Mac source send a 4K signal, so they're limited to 4K's refresh "
                + "rates. Use a low-resolution mode (Displays › Show all resolutions) for 1440p at 144 Hz."
        }
    }
}

/// An ⓘ button that shows a topic's explanation.
struct InfoButton: View {
    let topic: HelpTopic
    @State private var shown = false

    init(_ topic: HelpTopic) { self.topic = topic }

    var body: some View {
        Button { shown.toggle() } label: {
            Image(systemName: "info.circle").foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .help(topic.title)
        .popover(isPresented: $shown, arrowEdge: .trailing) {
            VStack(alignment: .leading, spacing: 6) {
                Text(topic.title).font(.headline)
                Text(topic.text).fixedSize(horizontal: false, vertical: true)
            }
            .padding()
            .frame(width: 320)
        }
    }
}

struct HelpView: View {
    var body: some View {
        List(HelpTopic.allCases) { topic in
            VStack(alignment: .leading, spacing: 4) {
                Text(topic.title).font(.headline)
                Text(topic.text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 4)
        }
        .navigationTitle("Help")
    }
}
