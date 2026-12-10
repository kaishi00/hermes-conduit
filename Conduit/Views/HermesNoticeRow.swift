import SwiftUI
import UIKit

/// A notice Hermes showed in the chat (`notification.show`, issue 4222): a
/// muted line among the turn's steps, its symbol and tint by level, the
/// longer explanation a tap away when it has one. Kept on the device as the
/// chat's own notes are, so its long-press can remove it.
struct HermesNoticeRow: View {
    let message: ChatMessage
    let level: HermesNotice.Level
    @Environment(\.chatRowActions) private var rowActions
    @Environment(\.chatRowState) private var rowState
    @Environment(\.chatRowDisclosure) private var disclosure
    @State private var showsDetail = false

    private var detail: String? {
        let text = message.rawContent?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }

    var body: some View {
        row
            .contextMenu {
                Button {
                    UIPasteboard.general.string = [message.content, detail].compactMap { $0 }.joined(separator: "\n\n")
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                if let appState = rowActions?.appState, !rowState.isOffline {
                    Button(role: .destructive) {
                        appState.removeLocalNote(id: message.id)
                    } label: {
                        Label("Remove", systemImage: "trash")
                    }
                }
            }
    }

    private var row: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: Self.symbol(level))
                    .scaledFont(.caption.weight(.semibold))
                    .foregroundStyle(Self.tint(level))
                    .accessibilityHidden(true)
                Text(HermesNotice.shownText(message.content))
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if detail != nil {
                    Image(systemName: showsDetail ? "chevron.up" : "chevron.down")
                        .scaledFont(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            if showsDetail, let detail {
                Text(detail)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 22)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture {
            guard detail != nil else { return }
            // Tells the scroller first, as every row that opens does.
            disclosure?.willToggle(message.id, to: !showsDetail)
            showsDetail.toggle()
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(detail != nil ? .isButton : [])
        .accessibilityHint(detail != nil ? Text("Details") : Text(verbatim: ""))
    }

    static func symbol(_ level: HermesNotice.Level) -> String {
        switch level {
        case .info: "info.circle"
        case .warn: "exclamationmark.triangle"
        case .error: "xmark.octagon"
        case .success: "checkmark.circle"
        }
    }

    static func tint(_ level: HermesNotice.Level) -> Color {
        switch level {
        case .info: .secondary
        case .warn: .orange
        case .error: .red
        case .success: .green
        }
    }
}
