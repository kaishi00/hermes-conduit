//
//  BotWorkBarList.swift
//  Conduit
//
//  What the bar over a bot's composer lists (BotWorkBar, Eric 2026-12-23):
//  which workstreams, in what order, under what name, and where its row
//  scrolls to. Plain values, so tests ask the rules directly.
//

import Foundation

enum BotWorkBarList {
    /// With less going on than this the last finished fill the row, so the
    /// bar stays put, and useful, between jobs: most bots have nothing
    /// running most of the time.
    static let least = 3

    /// The workstreams the bar shows: what waits on the user, then what
    /// runs, then what the user pinned and the last finished. The one open
    /// is always there, at the end when nothing else puts it there.
    static func items(_ all: [BotWorkItem], open: BotWorkItem? = nil) -> [BotWorkItem] {
        let chats = inOrder(all.filter(isListed))
        let going = chats.filter(isGoing)
        var shown = going.filter(\.needsYou) + going.filter { !$0.needsYou }
        let rest = chats.filter { !isGoing($0) }
        shown += rest.filter(\.isPinned)
        shown += rest.filter { !$0.isPinned }.prefix(max(0, least - shown.count))
        if let open, !shown.contains(where: { $0.ref == open.ref }) { shown.append(open) }
        return shown
    }

    /// A workstream still on its bot's list, with a chat to open: not one a
    /// call started, which is its call's.
    private static func isListed(_ item: BotWorkItem) -> Bool {
        item.kind == .workstream && item.fromCall.isEmpty && !item.isClosed && !item.sessionID.isEmpty
    }

    /// What's going, newest started first, which holds a name still while
    /// its work moves on; then the finished, the last one first.
    static func inOrder(_ items: [BotWorkItem]) -> [BotWorkItem] {
        items.filter(isGoing).sorted { started($0) > started($1) }
            + items.filter { !isGoing($0) }.sorted { $0.updatedAt > $1.updatedAt }
    }

    /// Under way, or stopped on the user. Work ready to look at is finished:
    /// it goes by when it finished, or a bot's old ones would crowd out the
    /// rest (one of Eric's bots kept 26).
    static func isGoing(_ item: BotWorkItem) -> Bool {
        item.needsYou || ["starting", "running", "waiting"].contains(item.status)
    }

    /// The order workstreams started in, by their numbers (W3 before W12).
    private static func started(_ item: BotWorkItem) -> Int {
        Int(item.ref.drop { !$0.isNumber }) ?? 0
    }

    /// What waits on the user that the row doesn't show: a question the bot
    /// asked in its chat, or work of its kind the bar leaves out. All says so.
    static func waitingElsewhere(needsYouCount: Int, shown: [BotWorkItem]) -> Int {
        max(0, needsYouCount - shown.filter(\.needsYou).count)
    }

    // MARK: - Names

    /// Names longer than this are shortened to their first part.
    static let longName = 24

    /// Each workstream's name in the bar, by its ref: a long title's first
    /// part ("Contributor fixes: session titles, dictation" reads
    /// "Contributor fixes"). Two that start the same would look the same,
    /// cut to a name's width, so their numbers go first ("W12 · Release
    /// notes"): with one of the bot's (`all`) that isn't in the bar too,
    /// which it could be taken for, and so a name stays put as the other
    /// comes and goes.
    static func names(_ items: [BotWorkItem], among all: [BotWorkItem] = []) -> [String: String] {
        func start(_ item: BotWorkItem) -> String { String(shortName(item.shownTitle).prefix(longName)).lowercased() }
        let starts = Dictionary((all.filter(isListed) + items).map { ($0.ref, start($0)) }, uniquingKeysWith: { first, _ in first })
        let counts = Dictionary(starts.values.map { ($0, 1) }, uniquingKeysWith: +)
        return Dictionary(items.map { item in
            let name = shortName(item.shownTitle)
            return (item.ref, counts[start(item), default: 0] > 1 ? "\(item.ref) · \(name)" : name)
        }, uniquingKeysWith: { first, _ in first })
    }

    /// A title's part before its first colon, dash, bracket or comma, when
    /// it's enough to know the work by; the whole title otherwise.
    static func shortName(_ title: String) -> String {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard title.count > longName else { return title }
        let end = breaks.compactMap { title.range(of: $0)?.lowerBound }.min()
        guard let end else { return title }
        let head = title[..<end].trimmingCharacters(in: .whitespaces)
        // One short word ("Conduit", "Fix") could be any of the bot's work.
        guard head.contains(" ") || head.count >= 10 else { return title }
        return head
    }

    private static let breaks = [": ", " - ", " – ", " — ", " · ", " (", ", ", "; ", "：", "（", "，", "、"]

    // MARK: - The row

    /// Where the row starts: on the name at `first`, cut to `cut` when it
    /// only fills what the ones after it leave, with `tail` of room left
    /// after the last name, which an open one too long for the row takes.
    /// `cut` is always under the name's own width (it would be whole
    /// otherwise), so the most a name may take leaves no gap there.
    struct Start: Equatable {
        var first = 0
        var cut: CGFloat?
        var tail: CGFloat = 0
    }

    /// The row starts on a name, with the open workstream whole and as many
    /// whole names before it as fit. When the last name then ends short of
    /// the row's end, the one before the first fills the gap, cut at its own
    /// end: an empty half read as there being no other workstreams. A gap
    /// under `shortest` is too little to know a name by, and stays.
    /// `widths` are the names' own, in order; `room` is the row's, none
    /// before it's measured: the row starts at its first name until then.
    static func start(widths: [CGFloat], open: Int?, room: CGFloat, shortest: CGFloat) -> Start {
        guard room > 0, let open, widths.indices.contains(open), widths.reduce(0, +) > room else { return Start() }
        var first = open
        var used = widths[open]
        while first > 0, used + widths[first - 1] <= room {
            first -= 1
            used += widths[first]
        }
        let gap = room - widths[first...].reduce(0, +)
        guard gap > 0 else { return Start(first: first) }
        return first > 0 && gap >= shortest ? Start(first: first - 1, cut: gap) : Start(first: first, tail: gap)
    }
}
