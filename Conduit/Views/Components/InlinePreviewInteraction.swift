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
    /// The chat whose page is active, so another chat's bar never shows it.
    @Published private(set) var owner: String?

    func begin(_ page: UUID, owner: String) {
        active = page
        self.owner = owner
    }

    func end(_ page: UUID) {
        guard active == page else { return }
        active = nil
        owner = nil
    }

    /// Ends the interaction if it belongs to `chat`, so another chat's page
    /// is untouched when this one changes.
    func end(owner chat: String) {
        guard owner == chat else { return }
        endAll()
    }

    func endAll() {
        guard active != nil else { return }
        active = nil
        owner = nil
    }
}

/// The bar over a chat while a page is interactive. It stays at the top of
/// the transcript, so Done is reachable even when the page's own header has
/// scrolled away.
struct InlinePreviewDoneBar: View {
    /// The chat this bar belongs to; another chat's page never shows it.
    let owner: String

    @ObservedObject private var interaction = InlinePreviewInteraction.shared

    var body: some View {
        Group {
            if interaction.active != nil, interaction.owner == owner {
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
        // The bar's own change, including the chat's top inset it makes,
        // lands with the mode.
        .animation(.easeInOut(duration: 0.18), value: interaction.active)
    }
}

private struct InlinePreviewInteractionEnabledKey: EnvironmentKey {
    static let defaultValue = false
}

private struct InlinePreviewOwnerKey: EnvironmentKey {
    static let defaultValue = ""
}

extension EnvironmentValues {
    /// Whether a transcript offers a preview's controls in place (#3578).
    /// Outside a chat transcript the card keeps its static, tap-to-full-
    /// screen rule.
    var inlinePreviewInteractionEnabled: Bool {
        get { self[InlinePreviewInteractionEnabledKey.self] }
        set { self[InlinePreviewInteractionEnabledKey.self] = newValue }
    }

    /// The chat a preview's in-place interaction belongs to.
    var inlinePreviewOwner: String {
        get { self[InlinePreviewOwnerKey.self] }
        set { self[InlinePreviewOwnerKey.self] = newValue }
    }
}
