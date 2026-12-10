import EzcapKit
import SwiftUI

/// A label, a value and an optional ⓘ.
struct InfoRow<Value: View>: View {
    let label: String
    let topic: HelpTopic?
    @ViewBuilder let value: () -> Value

    init(_ label: String, topic: HelpTopic? = nil, @ViewBuilder value: @escaping () -> Value) {
        self.label = label
        self.topic = topic
        self.value = value
    }

    var body: some View {
        LabeledContent {
            HStack(spacing: 6) {
                value()
                if let topic { InfoButton(topic) }
            }
        } label: {
            Text(label)
        }
    }
}

extension InfoRow where Value == Text {
    init(_ label: String, _ text: String, topic: HelpTopic? = nil) {
        self.init(label, topic: topic) { Text(text) }
    }
}

/// A coloured one-line note: advice, a warning or a problem.
struct Note: View {
    enum Kind { case tip, warning, error }
    let kind: Kind
    let text: String

    init(_ kind: Kind, _ text: String) {
        self.kind = kind
        self.text = text
    }

    var body: some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: kind == .tip ? "lightbulb" : kind == .warning ? "exclamationmark.triangle" : "xmark.octagon")
                .foregroundStyle(kind == .tip ? .yellow : kind == .warning ? .orange : .red)
        }
        .font(.callout)
    }
}

/// Shown on panes that change the card, when changing it isn't allowed.
struct WriteGuard: View {
    @Environment(CardModel.self) private var card

    var body: some View {
        if !card.connected {
            Note(.error, "No ezcap401 connected.")
        } else if !card.canWrite {
            Note(.warning, "This firmware (\(card.identity.firmware ?? "unknown")) wasn't tested with this app, so "
                + "settings are read-only. You can allow changes in Diagnostics.")
        }
    }
}

/// The app's busy message and last error.
struct ActivityBar: View {
    @Environment(CardModel.self) private var card

    var body: some View {
        if let busy = card.busy {
            HStack { ProgressView().controlSize(.small); Text(busy) }
        } else if let error = card.lastError {
            Note(.error, error)
        }
    }
}

extension EDIDSummary {
    var modesLabel: String { uniqueModes.map(\.label).joined(separator: ", ") }
}

extension Double {
    var megabytes: String { String(format: "%.0f MB/s", self / 1e6) }
}
