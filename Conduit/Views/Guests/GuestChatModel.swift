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
        var retried = false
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
    @Published private(set) var turns: [Turn] = []
    @Published private(set) var notice: String?
    @Published var retryAsk: RetryAsk?
    /// The owner said this chat isn't this guest's (any more): the view closes it.
    @Published private(set) var closed = false

    private let now: () -> Date
    private var lastRefresh: Date?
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
        do {
            let page = try await session.page(chat: chat)
            messages = page.messages
            more = page.more
            // A turn of ours the page now holds is shown from the page.
            let pageTexts = Set(page.messages.filter { $0.role == "user" }.map(\.text))
            turns.removeAll { turn in
                session.transcripts[turn.id]?.state.isClosed == true && pageTexts.contains(turn.text)
            }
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
        if shouldRefresh(at: now()) { await load() }
    }

    // MARK: - Acting

    func send(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        await send(trimmed, retryOf: nil)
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
    func retry(_ turn: String) async {
        guard let sent = turns.first(where: { $0.id == turn }), !sent.retried else { return }
        let lines = toolLines(turn)
        if !lines.isEmpty, retryAsk?.turn != turn {
            retryAsk = RetryAsk(turn: turn, question: AppLocalization.string("Try again anyway?", table: .rooms)
                + "\n" + lines.joined(separator: "\n"))
            return
        }
        retryAsk = nil
        if let index = turns.firstIndex(where: { $0.id == turn }) { turns[index].retried = true }
        await send(sent.text, retryOf: turn)
    }

    func confirmRetry() async {
        guard let ask = retryAsk else { return }
        await retry(ask.turn)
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
            if let words = Self.refusal(code, bot: bot.name), (tools ?? []).isEmpty, text.isEmpty { return .refused(words) }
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
            id != nil && id == session.access.guestID ? AppLocalization.string("You", table: .rooms) : name
        case nil: nil
        }
    }

    // MARK: - Helpers

    private func send(_ text: String, retryOf: String?) async {
        notice = nil
        do {
            let sent = try await session.send(chat: chat ?? "new", bot: bot.id, text: text, retryOf: retryOf)
            if sent.chat != "new" { chat = sent.chat }
            turns.append(Turn(id: sent.turn, text: text, sentAt: now()))
        } catch let error as GuestRequestError {
            take(error)
        } catch {}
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
