//
//  ReplyCards.swift
//  Conduit
//
//  Cards Hermes writes straight into a reply (docs/FEATURE_MAP.md: Cards
//  Hermes shows, stage 2): a fenced `ui` block of JSX-style tags. The plugin
//  compiles it (POST /boards/ui, its card_markup.py) to the composed card
//  conduit_show would have drawn, with the same checks, so Conduit draws
//  what comes back and never reads the markup itself. While the reply
//  streams, the markup so far is sent as its tags close, one ask at a time
//  and the newest wins, so the card grows as Hermes writes it, and what the
//  user did to it stays (GrowingCards). A block whose card doesn't come
//  shows as the code it is. Conduit for desktop does the same
//  (desktop src/renderer/src/state/replyCards.ts).
//

import SwiftUI

/// A block's card and its Markdown, for a card this Conduit can't draw.
struct ReplyCard: Equatable {
    /// The markup it was compiled from.
    let markup: String
    let card: RichCard?
    let markdown: String
    /// The state values a tool's answer gives it (`<Data tool>`), written
    /// into the reply as it ends: what was saved or held for one never sets
    /// it back.
    var filled: [String] = []

    /// Whether it draws as `other` does: the same card with the same values
    /// given, whatever was written since that drew nothing.
    func looksLike(_ other: ReplyCard?) -> Bool {
        guard let other else { return false }
        return card?.normalizedJSON == other.card?.normalizedJSON && markdown == other.markdown
            && filled == other.filled
    }
}

/// How a chat's `ui` blocks reach its own host's compiler; nil where the
/// chat has none (a saved copy, a plugin without "ui-cards").
struct ReplyCardAccess {
    enum Answer {
        case card(ReplyCard)
        /// Nothing in the block draws.
        case nothing
    }

    /// Nil when the host didn't answer.
    let compile: @MainActor (_ markup: String, _ isFinal: Bool) async -> Answer?

    static let capability = "ui-cards"

    static func path(profile: String) -> String {
        var components = URLComponents()
        components.queryItems = [URLQueryItem(name: "profile", value: profile)]
        return "/api/plugins/conduit_push/boards/ui?" + (components.percentEncodedQuery ?? "")
    }

    /// Through a dashboard's plugin, its bridge taken as each ask goes.
    static func through(profile: String, bridge: @escaping @MainActor () -> DashboardTicketBridge?) -> ReplyCardAccess {
        ReplyCardAccess { markup, isFinal in
            guard let bridge = bridge() else { return nil }
            let block: [String: Any] = ["markup": markup, "final": isFinal]
            let answer: [String: Any]? = try? await bridge.requestJSON(
                path: path(profile: profile), method: "POST", body: ["blocks": [block]],
                timeoutMilliseconds: 10_000, readsOnly: true)
            return read(answer, markup: markup)
        }
    }

    /// The plugin's answer for one block, or nil when it isn't one.
    static func read(_ answer: [String: Any]?, markup: String) -> Answer? {
        guard let first = (answer?["cards"] as? [Any])?.first else { return nil }
        guard let entry = first as? [String: Any], let json = entry["card"] as? [String: Any],
              json["type"] as? String == RichCard.Kind.composed.rawValue else { return .nothing }
        return .card(ReplyCard(markup: markup, card: RichCard(normalized: json, id: 0),
                               markdown: entry["markdown"] as? String ?? "",
                               filled: (entry["filled"] as? [Any] ?? []).compactMap { $0 as? String }))
    }
}

/// The blocks compiled this launch, so a row drawn again draws its cards at
/// once: each whole block, and the newest part of one being written.
@MainActor
final class ReplyCards {
    static let shared = ReplyCards()
    static let maxKept = 200

    private struct Entry {
        let markup: String
        let isFinal: Bool
        let card: ReplyCard?
    }

    /// Least recently kept first.
    private var entries: [Entry] = []

    func keep(_ card: ReplyCard?, markup: String, isFinal: Bool) {
        entries.removeAll { ($0.isFinal == isFinal && $0.markup == markup) || (!$0.isFinal && markup.hasPrefix($0.markup)) }
        entries.append(Entry(markup: markup, isFinal: isFinal, card: card))
        if entries.count > Self.maxKept { entries.removeFirst(entries.count - Self.maxKept) }
    }

    /// A whole block's answer: its card, `.some(nil)` when nothing in it
    /// draws, nil when it wasn't compiled.
    func whole(_ markup: String) -> ReplyCard?? {
        entries.last { $0.isFinal && $0.markup == markup }.map(\.card)
    }

    /// The card of what was written of a block before this much of it: a
    /// reply that settles, or a row scrolled back, starts from it. A block
    /// whose values are in starts from the whole one before they were.
    func earlier(_ markup: String) -> ReplyCard? {
        let bare = Self.unfilled(markup)
        return entries.last {
            $0.card != nil && ($0.isFinal ? bare != markup && $0.markup == bare : bare.hasPrefix($0.markup))
        }?.card
    }

    /// A block as it was written, before the plugin put what each tool
    /// answered into its Data tags (its card_markup.py, Fills): the same
    /// card, whose user may have moved something meanwhile.
    nonisolated static func unfilled(_ markup: String) -> String {
        markup.replacingOccurrences(of: #"(<data) got=\{[^<>}]*\}{1,2}"#, with: "$1", options: [.regularExpression, .caseInsensitive])
    }

    /// What's asked for a block: while it's being written, up to its last
    /// closed tag, since nothing after that draws yet.
    nonisolated static func askable(_ markup: String, isFinal: Bool) -> String {
        if isFinal { return markup }
        guard let end = markup.lastIndex(of: ">") else { return "" }
        return String(markup[...end])
    }
}

/// One block's card as it's written.
@MainActor
final class ReplyCardModel: ObservableObject {
    /// The least time between two asks while the block is being written.
    static let askGap: Duration = .milliseconds(250)
    /// How long a whole block may go without a card before it shows as
    /// code; a card that still comes replaces it.
    static let codeAfter: Duration = .seconds(5)
    /// When a whole block's ask that failed goes again.
    static let again: [Duration] = [.seconds(1), .seconds(4), .seconds(15)]


    @Published private(set) var shown: ReplyCard?
    /// The whole block was compiled, and nothing in it draws.
    @Published private(set) var drawsNothing = false
    /// The host didn't answer the last few asks: the code shows, until it does.
    @Published private(set) var unreachable = false
    /// How many asks in a row go unanswered before then.
    static let missesAllowed = 3

    private var access: ReplyCardAccess?
    private var wanted: (markup: String, isFinal: Bool)?
    private var asking = false
    private var failures = 0
    private var misses = 0
    /// Counts the whole cards shown from what was kept: an ask sent before
    /// one is out of date when it answers.
    private var settled = 0
    private let kept: ReplyCards

    init(kept: ReplyCards? = nil) {
        self.kept = kept ?? ReplyCards.shared
    }

    /// The block as it's written now, and how to compile it.
    func write(_ markup: String, isFinal: Bool, access: ReplyCardAccess?) {
        self.access = access
        let asked = ReplyCards.askable(markup, isFinal: isFinal)
        guard !asked.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if isFinal, let whole = kept.whole(asked) {
            wanted = nil
            settled += 1
            misses = 0
            if unreachable { unreachable = false }
            return show(whole, isFinal: true)
        }
        if shown == nil, let earlier = kept.earlier(asked) { shown = earlier }
        wanted = (asked, isFinal)
        ask()
    }

    private func ask() {
        guard !asking, wanted != nil, access != nil else { return }
        asking = true
        Task { [weak self] in
            while let pause = await self?.askOnce() {
                try? await Task.sleep(for: pause)
            }
        }
    }

    /// Asks for the newest markup; how long to wait before the next ask, or
    /// nil when there's none to make.
    private func askOnce() async -> Duration? {
        guard let next = wanted, let access else {
            asking = false
            return nil
        }
        wanted = nil
        let before = settled
        let answer = await access.compile(next.markup, next.isFinal)
        guard settled == before else {
            guard wanted != nil else {
                asking = false
                return nil
            }
            return Self.askGap
        }
        misses = answer == nil ? misses + 1 : 0
        let isUnreachable = misses >= Self.missesAllowed
        if unreachable != isUnreachable { unreachable = isUnreachable }
        switch answer {
        case .card(let card):
            failures = 0
            kept.keep(card, markup: next.markup, isFinal: next.isFinal)
            show(card, isFinal: next.isFinal)
        case .nothing:
            failures = 0
            if next.isFinal { kept.keep(nil, markup: next.markup, isFinal: true) }
            show(nil, isFinal: next.isFinal)
        case nil:
            // A part's next one asks again anyway; a whole block has none.
            if next.isFinal, wanted == nil, failures < Self.again.count {
                wanted = next
                failures += 1
                return Self.again[failures - 1]
            }
        }
        guard wanted != nil else {
            asking = false
            return nil
        }
        return Self.askGap
    }

    private func show(_ card: ReplyCard?, isFinal: Bool) {
        // A part that draws nothing yet leaves what's shown.
        if isFinal { drawsNothing = card == nil }
        guard card != nil || isFinal else { return }
        if let card, card.looksLike(shown) { return }
        if shown != card { shown = card }
    }
}

// MARK: - A card that grows

/// What the user did to a card a reply is still writing, for the card it
/// grows into: in the same row, or in the settled one that takes its place.
@MainActor
final class GrowingCard {
    let markup: String
    let chat: String?
    /// The program of the view that draws it, while that view lasts.
    private(set) weak var owner: CardProgram?
    /// When its view went.
    var leftAt: Date?
    var values: [String: String] = [:]
    var open = false
    /// Its code's state: the values it declares, what it last drew and
    /// holds, and whether the host's kept state couldn't be read.
    var declared: [String] = []
    var drawn: [String: Any]?
    var state: [String: Any] = [:]
    var hostUnread = false
    /// The state values a tool's answer had given it, by name.
    var filled: [String: String] = [:]
    /// Saves its state on the host, under the key `savedAs`.
    var saver: CardStateSaver?
    var savedAs: String?
    /// Each field's newest change its code hasn't answered.
    /// `at` is when it was made (CardProgram.nextChange), as a run's `id`.
    var unanswered: [String: (path: String, value: String, at: Int)] = [:]
    /// The fields holding a number not yet one (CardProgram.hold).
    var held: Set<String> = []
    /// The run buttons tapped that its code hasn't answered.
    var runs: [(id: Int, path: String)] = []
    /// The whole block, once it's written: from then on only that same
    /// block takes this up, not another card that starts the same.
    var whole: String?

    init(markup: String, chat: String?, owner: CardProgram?) {
        self.markup = markup
        self.chat = chat
        self.owner = owner
    }

    /// Takes over what the user did to `before` that no code has answered.
    func takeOver(_ before: GrowingCard) {
        unanswered = before.unanswered
        held = before.held
        runs = before.runs
        before.handOver()
    }

    /// Another card took this one up: what was still to be answered or
    /// saved goes on there, and no other card that starts the same goes on
    /// from this older one.
    private(set) var isTaken = false

    func handOver() {
        isTaken = true
        unanswered = [:]
        held = []
        runs = []
        saver = nil
    }

    /// Whether it's still on screen, or was a moment ago.
    func isCurrent(now: Date = Date()) -> Bool {
        if let leftAt { return now.timeIntervalSince(leftAt) < GrowingCards.keptFor }
        return owner != nil
    }
}

@MainActor
enum GrowingCards {
    /// How long a card whose row went may still be taken up by another row.
    static let keptFor: TimeInterval = 10
    private static let maxKept = 40
    private static var cards: [GrowingCard] = []

    /// The card `markup` grew from: the newest one whose markup it starts
    /// with, in this chat. `whole` is its block once that's all written.
    static func before(_ markup: String, whole: String? = nil, chat: String?, sameChat: @MainActor (String, String) -> Bool) -> GrowingCard? {
        cards.last { card in
            guard card.isCurrent(), !card.isTaken, markup.hasPrefix(card.markup) else { return false }
            if let written = card.whole, written != whole { return false }
            guard let old = card.chat, let chat else { return card.chat == chat }
            return old == chat || sameChat(old, chat)
        }
    }

    static func add(_ card: GrowingCard) {
        cards.removeAll { !$0.isCurrent() || ($0.owner != nil && $0.owner === card.owner) }
        cards.append(card)
        if cards.count > maxKept { cards.removeFirst(cards.count - maxKept) }
    }
}

// MARK: - The block in a reply

/// A `ui` block where the reply has it: its card, or `code` where no card
/// comes (another surface than a chat's rows, a plugin that doesn't compile
/// it, a block that draws nothing).
struct ReplyCardBlock<Code: View>: View {
    let markup: String
    /// False while the reply may still be writing it.
    let isComplete: Bool
    @ViewBuilder let code: () -> Code

    @Environment(\.chatRowState) private var rowState
    @Environment(\.chatRowActions) private var rowActions
    @Environment(\.chatRowsKeptChat) private var keptChat
    @StateObject private var model = ReplyCardModel()
    @State private var isLate = false
    /// The card as it stands on screen, for its Export menu.
    @State private var drawn = DrawnCard()

    /// Whether a fenced block's language makes it a card.
    static func draws(_ language: String) -> Bool { TranscriptDirectives.isCardLanguage(language) }

    /// As a board's (ChatBoardView): a kept chat's own, the open chat's
    /// otherwise, and nil outside a chat's rows.
    private var context: RichCardActionContext? {
        guard let appState = rowActions?.appState else { return nil }
        if let keptChat { return appState.richCardActionContext(keptChat: keptChat) }
        return appState.richCardActionContext(canSend: rowState.cardsCanSend, keepsCardState: !rowState.isOffline)
    }

    var body: some View {
        let context = context
        let access = context?.replyCards
        let asked = ReplyCards.askable(markup, isFinal: isComplete)
        Group {
            // A whole block whose end never came back isn't shown as if it were all there.
            if let shown = model.shown, !(isComplete && model.unreachable) {
                if let card = shown.card {
                    RichComposedCard(card: card, growing: ReplyCards.unfilled(shown.markup),
                                     whole: isComplete ? ReplyCards.unfilled(markup) : nil, filled: shown.filled)
                        .environment(\.drawnCard, drawn)
                    if isComplete {
                        HStack(alignment: .top, spacing: 20) {
                            if let keeping = context?.keeping {
                                KeepCardButton(markup: markup, keeping: keeping)
                            }
                            ExportCardMenu(title: card.title, drawn: drawn, access: context?.exports)
                        }
                    }
                } else {
                    RichBoardMarkdown(markdown: shown.markdown)
                }
            } else if access != nil, !model.drawsNothing, !model.unreachable, !isLate {
                Text(AppLocalization.string("Loading…"))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            } else {
                code()
            }
        }
        .environment(\.richCardActions, context)
        .environment(\.markdownTapsCardsOnly, false)
        .environment(\.richCardHostDashboard, keptChat?.dashboardID ?? rowActions?.appState.richCardHostDashboard)
        .frame(maxWidth: model.shown == nil ? nil : 560, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { model.write(markup, isFinal: isComplete, access: access) }
        .onChange(of: asked) { _, _ in model.write(markup, isFinal: isComplete, access: access) }
        .onChange(of: isComplete) { _, _ in model.write(markup, isFinal: isComplete, access: access) }
        // The plugin's report landing after the row was drawn asks then.
        .onChange(of: access != nil) { _, _ in model.write(markup, isFinal: isComplete, access: access) }
        .task(id: isComplete) {
            guard isComplete else { return }
            try? await Task.sleep(for: ReplyCardModel.codeAfter)
            if !Task.isCancelled { isLate = true }
        }
    }
}
