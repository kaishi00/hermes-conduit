//
//  PredictiveRow.swift
//  Conduit
//
//  The strip inside the top of the composer where Predictive guesses show
//  (Predictive.swift): continuations of a paused draft (blue, insert) and
//  whole messages (send), best first, in one horizontal scroll, split by
//  hairlines (Eric 2026-12-16, mockup F). Typing folds it away; it grows in
//  and folds over a short ease so the composer never jumps.
//

import SwiftUI

struct PredictiveRow: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @ObservedObject var store: PredictiveStore
    let appState: AppState
    /// A kept chat's row (the pane, a workstream, a chat window, stage 4c):
    /// its actions go to that chat and its own composer. Nil: the chat on screen.
    var keptChat: BackgroundChat? = nil
    // A switch turned off takes its chips with it.
    @AppStorage(Predictive.repliesKey) private var repliesOn = false
    @AppStorage(Predictive.pauseKey) private var pauseOn = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// What the strip draws: the store's guesses, mirrored inside an
    /// animation so the composer around it grows and shrinks with it rather
    /// than jumping (a change the store publishes animates only this view).
    @State private var shown: Shown?
    /// The strip's visible width, what's left beside its ⋯ menu.
    @State private var visibleWidth: CGFloat?

    struct Shown: Equatable {
        var next: [Predictive.Guess]
        var replies: [Predictive.Guess]
    }

    var body: some View {
        Group {
            if let shown {
                strip(shown)
            }
        }
        .onAppear { shown = wanted }
        .onChange(of: wanted) { _, new in
            withAnimation(Self.motion(reduceMotion: reduceMotion)) { shown = new }
        }
    }

    /// Short and eased; under Reduce Motion it just changes.
    static func motion(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: 0.18)
    }

    private var wanted: Shown? { Self.shown(store, repliesOn: repliesOn, pauseOn: pauseOn) }

    /// What the strip shows for the store and the two switches: a paused
    /// draft's guesses under While I pause, an empty composer's replies under
    /// Suggested replies, and no reply while something is staged with no draft,
    /// since a tap would send it along (#1990). Nil while folded or empty.
    static func shown(_ store: PredictiveStore, repliesOn: Bool, pauseOn: Bool) -> Shown? {
        guard store.isShowing, !store.isFolded else { return nil }
        let forDraft = !store.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let next = pauseOn ? store.currentNext : []
        let replies: [Predictive.Guess]
        if !forDraft && store.hasStagedAttachments {
            replies = []
        } else {
            replies = (forDraft ? pauseOn : repliesOn) ? store.currentReplies : []
        }
        // One chip per wording: the strip keys its chips by their words.
        return next.isEmpty && replies.isEmpty ? nil : Shown(next: unique(next), replies: unique(replies))
    }

    private static func unique(_ guesses: [Predictive.Guess]) -> [Predictive.Guess] {
        var seen = Set<String>()
        return guesses.filter { seen.insert($0.text).inserted }
    }

    private func strip(_ shown: Shown) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        // Keyed by kind and words, so a refreshed guess is a new
                        // chip, not the old one's view with new text.
                        ForEach(Array(shown.next.enumerated()), id: \.element.text) { index, guess in
                            if index > 0 { PredictiveStripDivider() }
                            continuationChip(guess)
                        }
                        ForEach(Array(shown.replies.enumerated()), id: \.element.text) { index, guess in
                            if index > 0 || !shown.next.isEmpty { PredictiveStripDivider() }
                            replyChip(guess)
                        }
                    }
                    .padding(.horizontal, Self.edgePadding)
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { visibleWidth = $0 }
                moreMenu
            }
            Rectangle()
                .fill(Color.primary.opacity(0.1))
                .frame(height: 1)
                .padding(.horizontal, 14)
        }
        .transition(.opacity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Suggestions"))
    }

    /// The space before the first guess and after the last.
    private static let edgePadding: CGFloat = 6

    /// How wide a whole message's words may run: 250 pt, or less where the
    /// strip shows less (a phone's composer beside the call button), so each
    /// of its lines can be read without scrolling.
    static func replyWidth(visibleWidth: CGFloat?) -> CGFloat {
        guard let visibleWidth, visibleWidth > 0 else { return PredictiveStripReply.widestText }
        let room = visibleWidth - 2 * (edgePadding + PredictiveStripReply.sidePadding)
        return min(PredictiveStripReply.widestText, max(room, 44))
    }

    /// A whole message: tap sends it, long-press puts it in the composer.
    private func replyChip(_ guess: Predictive.Guess) -> some View {
        PredictiveStripReply(text: guess.text, maxWidth: Self.replyWidth(visibleWidth: visibleWidth), send: send, edit: edit)
    }

    /// The next words of the draft: tap puts them after it.
    private func continuationChip(_ guess: Predictive.Guess) -> some View {
        Text(verbatim: "…" + guess.text.trimmingCharacters(in: .whitespaces))
            .lineLimit(1)
            .scaledFont(.subheadline)
            .foregroundStyle(Color.conduitAura)
            .padding(.horizontal, 10)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .onTapGesture { insert(guess.text) }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityHint(Text("Adds these words to your message."))
            .accessibilityAction { insert(guess.text) }
    }

    private var moreMenu: some View {
        Menu {
            Button {
                if let keptChat { appState.refreshKeptChatPredictions(keptChat) } else { appState.refreshPredictions() }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            Button {
                if let keptChat { appState.hideKeptChatPredictions(keptChat) } else { appState.hidePredictionsInOpenChat() }
            } label: {
                Label("Hide for this chat", systemImage: "eye.slash")
            }
        } label: {
            Image(systemName: "ellipsis")
                .scaledFont(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text("More suggestion options"))
    }

    private func send(_ text: String) {
        guard !store.tapIsGuarded() else { return }
        request(.send, text)
    }

    private func edit(_ text: String) {
        guard !store.tapIsGuarded() else { return }
        Haptics.light()
        request(.edit, text)
    }

    private func insert(_ text: String) {
        guard !store.tapIsGuarded() else { return }
        Haptics.selection()
        request(.insert, text)
    }

    private func request(_ action: PredictiveComposerRequest.Action, _ text: String) {
        if let keptChat {
            appState.requestKeptChatPredictiveComposer(keptChat, action, text: text)
        } else {
            appState.requestPredictiveComposer(action, text: text)
        }
    }
}

/// Over a reply Hermes wrote on its own: "Hermes followed up", and a tap
/// shows why it chose to.
struct PredictiveFollowUpTag: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let why: String
    @State private var showsWhy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Button {
                showsWhy.toggle()
            } label: {
                Label("Hermes followed up", systemImage: "sparkle")
                    .scaledFont(.caption.weight(.semibold))
                    .foregroundStyle(Color.conduitAura)
            }
            .buttonStyle(.plain)
            .disabled(why.isEmpty)
            .accessibilityHint(Text("Hermes wrote this without a new message from you. Shows why."))
            if showsWhy, !why.isEmpty {
                Text(why)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The hairline between two suggestions in the strip.
struct PredictiveStripDivider: View {
    var body: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.14))
            .frame(width: 1, height: 18)
            .accessibilityHidden(true)
    }
}

/// A whole message in the strip (PredictiveRow): tap sends it, long-press
/// puts it in the composer.
struct PredictiveStripReply: View {
    static let widestText: CGFloat = 250
    static let sidePadding: CGFloat = 10

    let text: String
    /// Where its words wrap (PredictiveRow.replyWidth).
    var maxWidth: CGFloat = widestText
    let send: (String) -> Void
    let edit: (String) -> Void

    var body: some View {
        // A tap sends it, so it shows all of it: never cut short with an
        // ellipsis, it wraps instead.
        WrapsPastWidth(maxWidth: maxWidth) {
            Text(text)
                .multilineTextAlignment(.leading)
        }
        .scaledFont(.subheadline)
        .foregroundStyle(.primary)
        .padding(.horizontal, Self.sidePadding)
        .padding(.vertical, 7)
        // A 44 pt target around the words.
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .onTapGesture { send(text) }
        .onLongPressGesture(minimumDuration: 0.4) { edit(text) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(Text("Sends this message. Use the Edit action to change it first."))
        .accessibilityAction { send(text) }
        .accessibilityAction(named: Text("Edit")) { edit(text) }
    }
}

/// A whole message as a boxed chip: a board's follow-ups (RichBoardFollowUps),
/// out of the composer. Tap sends it, long-press puts it in the composer.
struct PredictiveReplyChip: View {
    let text: String
    let isFirst: Bool
    let send: (String) -> Void
    let edit: (String) -> Void

    var body: some View {
        HStack(spacing: 6) {
            // A tap sends it, so it shows all of it: never cut short with
            // an ellipsis, it wraps instead.
            WrapsPastWidth(maxWidth: 250) {
                Text(text)
                    .multilineTextAlignment(.leading)
            }
            Image(systemName: "arrow.up")
                .scaledFont(.caption.weight(.bold))
                .foregroundStyle(Color.conduitAura)
                .accessibilityHidden(true)
        }
        .scaledFont(.subheadline)
        .foregroundStyle(.primary)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        // Rounded, not a capsule: a chip that wraps keeps its corners.
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.conduitAura.opacity(isFirst ? 0.2 : 0.1)))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.conduitAura.opacity(isFirst ? 0.6 : 0.35), lineWidth: 1)
        )
        // A 44 pt target around the smaller chip.
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .onTapGesture { send(text) }
        .onLongPressGesture(minimumDuration: 0.4) { edit(text) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(Text("Sends this message. Use the Edit action to change it first."))
        .accessibilityAction { send(text) }
        .accessibilityAction(named: Text("Edit")) { edit(text) }
    }
}

/// Its content at its natural width up to `maxWidth` (or the width offered,
/// when narrower), and past that wrapped at whatever height that takes. A
/// horizontal scroll view offers no width at all, so a plain
/// `frame(maxWidth:)` there sizes text for one line and then cuts it short.
struct WrapsPastWidth: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        return content.sizeThatFits(contentProposal(proposal, content: content))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let content = subviews.first else { return }
        content.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }

    private func contentProposal(_ proposal: ProposedViewSize, content: LayoutSubview) -> ProposedViewSize {
        var width = min(content.sizeThatFits(.unspecified).width, maxWidth)
        if let offered = proposal.width, offered.isFinite { width = min(width, offered) }
        return ProposedViewSize(width: width, height: nil)
    }
}
