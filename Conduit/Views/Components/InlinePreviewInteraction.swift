//
//  InlinePreviewInteraction.swift
//  Conduit
//
//  The one page in a chat the user is touching in place (#3578).
//

import SwiftUI

/// The page a chat has made interactive in place. One at a time: starting
/// another ends the one before, so only one page takes touches and the
/// Done bar names a single mode.
final class InlinePreviewInteraction: ObservableObject {
    static let shared = InlinePreviewInteraction()

    @Published private(set) var active: UUID?

    func begin(_ page: UUID) {
        if active != page { active = page }
    }

    func end(_ page: UUID) {
        if active == page { active = nil }
    }

    func endAll() {
        if active != nil { active = nil }
    }
}

/// The bar over a chat while a page is interactive. It stays at the top of
/// the transcript, so Done is reachable even when the page's own header has
/// scrolled away.
struct InlinePreviewDoneBar: View {
    @ObservedObject private var interaction = InlinePreviewInteraction.shared

    var body: some View {
        if interaction.active != nil {
            Button {
                interaction.endAll()
            } label: {
                Label {
                    Text("Done")
                } icon: {
                    Image(systemName: "checkmark.circle.fill")
                }
                .scaledFont(.footnote.weight(.semibold))
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .conduitGlassControl(cornerRadius: 16, tint: .conduitAccent.opacity(0.12))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Done"))
            .padding(.top, 8)
            .padding(.bottom, 2)
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }
}

private struct InlinePreviewInteractionEnabledKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Whether a transcript offers a preview's controls in place (#3578).
    /// Outside a chat transcript the card keeps its static, tap-to-full-
    /// screen rule.
    var inlinePreviewInteractionEnabled: Bool {
        get { self[InlinePreviewInteractionEnabledKey.self] }
        set { self[InlinePreviewInteractionEnabledKey.self] = newValue }
    }
}
