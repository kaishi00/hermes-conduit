//
//  GuestChatModel.swift
//  Conduit
//
//  One guest chat: its page from the owner, this device's own turns placed
//  by GuestTranscript, and what each reply says while it runs, stops or
//  fails (Chat mockup).
//

import Combine
import Foundation

@MainActor
final class GuestChatModel: ObservableObject {
    /// "Furina is taking a moment…" once a reply has said nothing for this long.
    static let momentAfter: TimeInterval = 4
    /// A chat others post in is read again this often while it's open.
    static let sharedRefreshEvery: TimeInterval = 30

    /// What one of this device's replies shows under the message.
    enum Reply: Equatable {
        case takingAMoment
        case arriving(text: String)
        case checking(text: String, canCheckAgain: Bool)
        case done(text: String)
        /// It stopped short: "This reply didn't finish." and its tool lines, with Retry.
        case didntFinish(text: String, tools: [String])
        /// The owner refused it before it ran (busy, cap_reached, already_retried…).
        case refused(String)
    }

    /// One message this device sent here and its reply.
    struct Turn: Identifiable, Equatable {
        let id: String
        let text: String
        let sentAt: Date
        /// A retry of it was sent: no second Retry.
        var retried = false
        /// The page above already shows its message, so only the reply is drawn.
        var wordsOnPage = false
    }

    struct RetryAsk: Identifiable, Equatable {
        var id: String { turn }
        let turn: String
        let question: String
    }

    let session: GuestSession
    let bot: GuestBot
    @Published private(set) var chat: String?
    /// Others can post here (the owner or another guest started it).
    let isShared: Bool
    @Published private(set) var messages: [GuestMessage] = []
    @Published private(set) var more = false
    @Published private(set) var notice: String?
    /// A send is waiting for the owner's accept: Send waits too.
    @Published private(set) var sending = false
    @Published var retryAsk: RetryAsk?
    /// The owner said this chat isn't this guest's (any more): the view closes it.
    @Published private(set) var closed = false

    private let now: () -> Date
    private var lastRefresh: Date?
    /// The closed turns the page was last read with: one closing since reads the page again.
    private var readCloses: Set<String> = []
    private var watching: AnyCancellable?

    init(session: GuestSession, bot: GuestBot, chat: String?, isShared: Bool = false, now: @escaping () -> Date = Date.init) {
        self.session = session
        self.bot = bot
        self.chat = chat
        self.isShared = isShared
        self.now = now
        watching = session.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }

    var ownerName: String { session.access.ownerName }

    /// This device's turns in this chat, oldest first, from the session, so a chat opened again, or
    /// after a relaunch, still shows a reply that's running. A finished one the page now holds is
    /// drawn from the page (once per copy of its words), and one sent before the page's newest message is left to it;
    /// a running, failed or lost one stays, with its notice and Retry, and its message isn't drawn twice.
    var turns: [Turn] {
        let retried = Set(session.sentTurns.values.compactMap(\.retryOf))
        var onPage: [String: Int] = [:]
        for message in messages where message.role == "user" { onPage[message.text, default: 0] += 1 }
        let newestOnPage = messages.map(\.at).max() ?? .distantPast
        func take(_ text: String) -> Bool {
            guard let left = onPage[text], left > 0 else { return false }
            onPage[text] = left - 1
            return true
        }
        return session.sentTurns(inChat: chat, bot: bot.id).compactMap { sent in
            let turn = Turn(id: sent.turn, text: sent.text, sentAt: sent.sentAt, retried: retried.contains(sent.turn))
            // Only a reply that finished is left to the page: a running, failed or lost one keeps its reply,
            // notice and Retry, and draws its message only while the page doesn't hold it.
            guard case .done = session.transcripts[sent.turn]?.state else {
                var kept = turn
                kept.wordsOnPage = take(sent.text)
                return kept
            }
            // Sent before the page's newest message: the page is its record (in a long chat, past the page's window).
            if sent.sentAt < newestOnPage { return nil }
            return take(sent.text) ? nil : turn
        }
    }

    private var closedTurns: Set<String> {
        Set(session.sentTurns(inChat: chat, bot: bot.id).map(\.turn).filter { session.transcripts[$0]?.state.isClosed == true })
    }

    /// This device's turn still running here, the one Stop stops.
    var runningTurn: String? {
        turns.last { turn in
            guard let transcript = session.transcripts[turn.id] else { return false }
            return !transcript.state.isClosed
        }?.id
    }

    // MARK: - Reading

    func load() async {
        guard let chat, chat != "new" else { return }
        lastRefresh = now()
        readCloses = closedTurns
        do {
            let page = try await session.page(chat: chat)
            messages = page.messages
            more = page.more
        } catch let error as GuestRequestError {
            take(error)
        } catch {}
    }

    func loadEarlier() async {
        guard let chat, let first = messages.first else { return }
        guard let page = try? await session.page(chat: chat, before: first.id) else { return }
        messages = page.messages + messages
        more = page.more
    }

    /// The open chat's clock: a Shared chat is read again every 30 s.
    func shouldRefresh(at moment: Date) -> Bool {
        guard isShared, let chat, chat != "new" else { return false }
        guard let lastRefresh else { return true }
        return moment.timeIntervalSince(lastRefresh) >= Self.sharedRefreshEvery
    }

    func tick() async {
        followLateAccept()
        // A reply that finished is read back from the page, so the chat shows what the owner keeps.
        if shouldRefresh(at: now()) || !closedTurns.isSubset(of: readCloses) { await load() }
        // A quiet reply turns into "taking a moment" with time alone, so the view is told to look again.
        if turns.contains(where: { session.transcripts[$0.id]?.state.isClosed != true }) { objectWillChange.send() }
    }

    // MARK: - Acting

    /// Sends; false when the owner refused it (its words show, and the view puts the text back in the box).
    @discardableResult
    func send(_ text: String) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !sending, runningTurn == nil else { return false }
        return await send(trimmed, retryOf: nil)
    }

    func stop() async {
        guard let turn = runningTurn else { return }
        do {
            try await session.stopTurn(turn)
        } catch let error as GuestRequestError {
            take(error)
        } catch {}
    }

    func answer(prompt: String, choice: String) async {
        guard let turn = turns.first(where: { session.transcripts[$0.id]?.prompts.contains { $0.id == prompt } == true }) else { return }
        do {
            try await session.answer(turn: turn.id, prompt: prompt, choice: choice)
        } catch let error as GuestRequestError {
            take(error)
        } catch {}
    }

    /// Retry: a new turn naming the one that didn't finish. When tools ran, it asks first.
    func retry(_ turn: String, confirmed: Bool = false) async {
        guard let sent = turns.first(where: { $0.id == turn }), !sent.retried else { return }
        let lines = toolLines(turn)
        if !lines.isEmpty, !confirmed, retryAsk?.turn != turn {
            retryAsk = RetryAsk(turn: turn, question: AppLocalization.string("Try again anyway?", table: .rooms)
                + "\n" + lines.joined(separator: "\n"))
            return
        }
        retryAsk = nil
        await send(sent.text, retryOf: turn)
    }

    /// The dialog's Retry: the turn it asked about, taken as it was tapped, since the
    /// dialog clears its ask as it closes, before this runs.
    func confirmRetry(_ turn: String? = nil) async {
        guard let turn = turn ?? retryAsk?.turn else { return }
        await retry(turn, confirmed: true)
    }

    /// "Check again" on a reply that's still being checked.
    func checkAgain(_ turn: String) {
        session.sync(turn: turn, after: session.transcripts[turn]?.lastContiguousN ?? -1)
    }

    // MARK: - What a reply says

    func reply(_ turn: String) -> Reply {
        guard let transcript = session.transcripts[turn] else { return .takingAMoment }
        let text = transcript.text
        switch transcript.state {
        case .done:
            return .done(text: text)
        case .failed(let code, let tools):
            if code == "already_retried" { return .refused(AppLocalization.string("This reply was already retried.", table: .rooms)) }
            // not_sent never ran, so it keeps Retry, as its words say.
            if code != "not_sent", let words = Self.refusal(code, bot: bot.name), (tools ?? []).isEmpty, text.isEmpty { return .refused(words) }
            return .didntFinish(text: text, tools: Self.toolLines(tools ?? [], bot: bot.name))
        case .lost(let tools):
            return .didntFinish(text: text, tools: Self.toolLines(tools, bot: bot.name))
        case .checking:
            return .checking(text: text, canCheckAgain: true)
        case .arriving:
            let sentAt = turns.first { $0.id == turn }?.sentAt ?? now()
            if text.isEmpty, transcript.tools.isEmpty, now().timeIntervalSince(sentAt) >= Self.momentAfter { return .takingAMoment }
            return .arriving(text: text)
        }
    }

    func toolLines(_ turn: String) -> [String] {
        switch session.transcripts[turn]?.state {
        case .failed(_, let tools?): Self.toolLines(tools, bot: bot.name)
        case .lost(let tools): Self.toolLines(tools, bot: bot.name)
        default: []
        }
    }

    /// The prompt asking this device now, with whether "Always allow" is offered.
    func openPrompt(_ turn: String) -> GuestTranscript.Prompt? {
        session.transcripts[turn]?.openPrompt
    }

    static func offersAlways(_ prompt: GuestTranscript.Prompt) -> Bool {
        prompt.choices.contains("always")
    }

    static var didntFinish: String { AppLocalization.string("This reply didn't finish.", table: .rooms) }

    static func takingAMoment(bot: String) -> String {
        String(format: AppLocalization.string("%@ is taking a moment…", table: .rooms), bot)
    }

    static func toolLines(_ tools: [GuestTranscript.LostTool], bot: String) -> [String] {
        tools.map { tool in
            switch tool.state {
            case "done": String(format: AppLocalization.string("%1$@ %2$@.", table: .rooms), bot, tool.name)
            case "failed": String(format: AppLocalization.string("%1$@ tried %2$@, and it didn't work.", table: .rooms), bot, tool.name)
            default: String(format: AppLocalization.string("%1$@ started %2$@. We don't know if it went through.", table: .rooms),
                            bot, tool.name)
            }
        }
    }

    /// The words for an owner's refusal, or nil for one that has none of its own.
    static func refusal(_ code: String, bot: String) -> String? {
        switch code {
        case "cap_reached":
            String(format: AppLocalization.string("You've reached today's limit for %@. Try again tomorrow.", table: .rooms), bot)
        case "busy":
            String(format: AppLocalization.string("%@ is still answering. Wait for that reply, then send again.", table: .rooms), bot)
        case "slash_refused":
            AppLocalization.string("Commands aren't available to guests.", table: .rooms)
        case "too_large":
            AppLocalization.string("This message is too long to send.", table: .rooms)
        case "already_retried":
            AppLocalization.string("This reply was already retried.", table: .rooms)
        case "not_sent":
            AppLocalization.string("This message didn't reach the bot. Retry to send it again.", table: .rooms)
        default:
            nil
        }
    }

    /// A user message's label: "Eric · yesterday", "You · 2m".
    func authorName(_ message: GuestMessage) -> String? {
        switch message.author {
        case .owner?: ownerName
        case .guest(let id, let name)?:
            id != nil && id == session.access.guestID ? AppLocalization.string("You") : name
        case nil: nil
        }
    }

    // MARK: - Helpers

    /// A new chat's send that stopped waiting for its accept: the chat it was sent to.
    private var newChatTurn: String?

    /// A late accept named the new chat: this chat is that one from now on.
    private func followLateAccept() {
        guard chat == nil || chat == "new", let turn = newChatTurn, let named = session.chatOfTurn[turn], named != "new" else { return }
        chat = named
        newChatTurn = nil
    }

    /// The message shows at once (the session keeps it from the start); a refusal drops it.
    @discardableResult
    private func send(_ text: String, retryOf: String?) async -> Bool {
        notice = nil
        sending = true
        defer { sending = false }
        do {
            let sent = try await session.send(chat: chat ?? "new", bot: bot.id, text: text, retryOf: retryOf)
            if sent.chat != "new" { chat = sent.chat } else { newChatTurn = sent.turn }
            return true
        } catch let error as GuestRequestError {
            take(error)
            return false
        } catch {
            return false
        }
    }

    private func take(_ error: GuestRequestError) {
        switch error.code {
        case "not_yours":
            closed = true
        case "revoked":
            closed = true
        default:
            notice = Self.refusal(error.code, bot: bot.name) ?? String(
                format: AppLocalization.string("Couldn't reach %@'s Hermes. Check your connection and try again.", table: .rooms), ownerName)
        }
    }
}
