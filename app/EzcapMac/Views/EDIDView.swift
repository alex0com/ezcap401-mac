import AppKit
import EzcapKit
import SwiftUI
import UniformTypeIdentifiers

struct EDIDView: View {
    @Environment(CardModel.self) private var card
    @AppStorage("keepAppliedEDID") private var keep = true

    var body: some View {
        Form {
            Section {
                if let live = card.live {
                    InfoRow("Name", live.name, topic: .liveEDID)
                    InfoRow("Native mode", live.nativeMode?.label ?? "?")
                    InfoRow("Modes", live.modesLabel)
                    InfoRow("HDMI 2.1", live.frlLabel, topic: .frl)
                    InfoRow("Colour", live.colorLabel, topic: .chroma)
                    InfoRow("VRR", live.vrrLabel, topic: .vrr)
                    InfoRow("DSC", live.dsc ? "accepted" : "not accepted", topic: .dsc)
                } else {
                    Text(card.connected ? "Reading…" : "No card.").foregroundStyle(.secondary)
                }
                HStack {
                    Button("Pulse Hot-Plug") { Task { await card.pulseHotPlug() } }
                        .help("Make the source re-read the EDID")
                    InfoButton(.hotPlug)
                    Spacer()
                    Button("Save…") { if let live = card.live { save(live.bytes, name: live.name) } }
                        .disabled(card.live == nil)
                }
                .disabled(!card.canWrite || card.busy != nil)
            } header: {
                Text("Live EDID (what the source reads now)")
            }

            Section {
                ForEach(EDIDPreset.all) { preset in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(preset.title).font(.headline)
                                if card.live?.name == preset.displayName {
                                    Text("in use").font(.caption).padding(.horizontal, 6).background(.green.opacity(0.2), in: .capsule)
                                }
                            }
                            Text(preset.summary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        Button("Apply") { Task { await card.applyPreset(preset, keep: keep) } }
                            .disabled(!card.canWrite || card.busy != nil || card.defaultEDID == nil)
                    }
                }
                Toggle(isOn: $keep) {
                    HStack { Text("Keep the applied EDID after replugs"); InfoButton(.keepEDID) }
                }
                if card.keptEDID != nil {
                    HStack {
                        Text(card.keeperStatus.isEmpty ? "Keeping a custom EDID." : card.keeperStatus)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Stop Keeping") { card.stopKeeping() }
                    }
                }
                WriteGuard()
            } header: {
                HStack { Text("Presets"); InfoButton(.presets) }
            } footer: {
                Text("Loaded into the card's memory and the source re-reads it at once. "
                    + "On a Mac source, then pick the mode in System Settings › Displays.")
                    .foregroundStyle(.secondary)
            }

            Section {
                ForEach(0..<Ezcap.edidTableCount, id: \.self) { index in
                    let table = card.tables[index]
                    HStack {
                        Image(systemName: card.activeTable == index ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(card.activeTable == index ? Color.accentColor : .secondary)
                        VStack(alignment: .leading) {
                            Text("\(index) · \(table?.name ?? "empty")")
                            if let table {
                                Text("\(table.modesLabel) · HDMI 2.1: \(table.frlLabel)")
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                        Spacer()
                        Button("Use") { Task { await card.selectTable(index) } }
                            .disabled(table == nil || !card.canWrite || card.busy != nil)
                            .help("Make this table active and serve it now")
                        Button("Save…") { if let table { save(table.bytes, name: "table\(index)-\(table.name)") } }
                            .disabled(table == nil)
                    }
                }
            } header: {
                HStack { Text("Built-in tables"); InfoButton(.edidTables) }
            } footer: {
                Text("The active table is what the card serves after an HDMI replug or power cycle.")
                    .foregroundStyle(.secondary)
            }

            Section("Custom EDID file") {
                HStack {
                    Text("Load a .bin EDID (128–512 bytes) into the card's memory.")
                    Spacer()
                    Button("Load File…") { loadFile() }.disabled(!card.canWrite || card.busy != nil)
                }
            }
            Section { ActivityBar() }
        }
        .formStyle(.grouped)
        .navigationTitle("EDID")
    }

    private func save(_ bytes: [UInt8], name: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(name).bin"
        panel.allowedContentTypes = [.data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try Data(bytes).write(to: url)
            card.note("Saved \(url.lastPathComponent).")
        } catch {
            card.fail("Couldn't save: \(error.localizedDescription)")
        }
    }

    private func loadFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.data]
        guard panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url) else { return }
        let bytes = [UInt8](data)
        guard let size = EDIDSummary.validSize(bytes) else {
            card.fail("\(url.lastPathComponent) isn't a complete EDID (header, checksums, at most 512 bytes).")
            return
        }
        Task { await card.loadEDID(Array(bytes.prefix(size)), keep: keep) }
    }
}
