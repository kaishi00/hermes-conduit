import Combine
import Foundation

/// A chat in a guest's list (guest_chats._list_row).
struct GuestChatRow: Equatable, Identifiable, Sendable {
    enum StartedBy: Equatable, Sendable {
        case owner
        case guest(id: String, name: String)
    }

    let id: String
    let title: String
    let updatedAt: Date
    let startedBy: StartedBy
    /// This guest started it.
    let mine: Bool
}

/// A message on a chat's page (guest_turns.read_messages, guest_chats._with_authors).
struct GuestMessage: Equatable, Identifiable, Sendable {
    enum Author: Equatable, Sendable {
        case owner
        case guest(id: String?, name: String)
    }

    let id: Int
    let role: String
    let text: String
    let at: Date
    let author: Author?
    /// The owner cut it to fit one envelope.
    let truncated: Bool
}

struct GuestPage: Equatable, Sendable {
    let messages: [GuestMessage]
    let more: Bool
}

/// A refusal from the owner's lane, with its code (`not_yours`, `busy`, `cap_reached`, …), or
/// one of this device's own: `unreachable`, `revoked`, `slash_refused`, `too_large`.
struct GuestRequestError: Error, Equatable {
    let code: String
}

/// One owner's guest lane on this device: reads the device's inbox, answers
/// requests by their `req`, and places each turn's envelopes on its
/// `GuestTranscript`. A turn that goes quiet, or shows a gap, is asked after
/// (`guest.sync`): Recover or Reconnect, never a second run.
@MainActor
final class GuestSession: ObservableObject {
    nonisolated static let requestWait: TimeInterval = 15
    nonisolated static let leaveWait: TimeInterval = 5
    nonisolated static let syncEvery: TimeInterval = 20
    nonisolated static let maxText = 32_000

    @Published private(set) var access: GuestAccess
    @Published private(set) var transcripts: [String: GuestTranscript] = [:]
    /// The chat each of this device's turns runs in, from the send's accept.
    @Published private(set) var chatOfTurn: [String: String] = [:]
    /// What each of this device's turns sent, kept after it closes, so a chat opened again (or after a
    /// relaunch) still draws the message and its reply. A refused send is dropped.
    @Published private(set) var sentTurns: [String: GuestOpenTurn] = [:]
    /// The order turns were sent in, for two sent within the same clock tick.
    private var sendOrder: [String: Int] = [:]
    @Published private(set) var revoked = false
    /// Bumped whenever an envelope from the owner arrives (a Shared chat may have news).
    @Published private(set) var heardAt: Date?

    /// Called once when the owner revokes this guest (not on Leave).
    var onRevoked: ((GuestAccess) -> Void)?

    private let store: GuestAccessStore
    private let mailbox: GuestMailboxing
    private let now: () -> Date
    private let requestWait: TimeInterval
    private var reader: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var waiting: [String: CheckedContinuation<GuestJSON?, Never>] = [:]
    /// Sends that stopped waiting for their accept, by req: a late accept still names the turn's chat.
    private var lateSends: [String: String] = [:]
    private var early: [String: GuestJSON] = [:]
    private var syncRequests: [String: String] = [:]
    private var lastHeard: [String: Date] = [:]
    private var lastSync: [String: Date] = [:]
    private var unansweredSyncs: [String: Int] = [:]
    private var resentUnknown: Set<String> = []
    private var leaving = false
    /// Set by stop(): work still in flight then (a fetch, a send's accept) changes nothing saved, so a session
    /// stopped because its record was removed never writes the record back.
    private var stopped = false

    init(access: GuestAccess, store: GuestAccessStore, mailbox: GuestMailboxing, now: @escaping () -> Date = Date.init,
         requestWait: TimeInterval = GuestSession.requestWait) {
        self.access = access
        self.store = store
        self.mailbox = mailbox
        self.now = now
        self.requestWait = requestWait
        for open in access.openTurns {
            transcripts[open.turn] = GuestTranscript(turn: open.turn)
            sentTurns[open.turn] = open
            sendOrder[open.turn] = sendOrder.count
            if open.chat != "new" { chatOfTurn[open.turn] = open.chat }
        }
    }

    /// The turns one chat draws below its page, oldest first: those sent to it, or, for a new chat,
    /// this bot's turns no accept has named a chat for yet.
    func sentTurns(inChat chat: String?, bot: String) -> [GuestOpenTurn] {
        sentTurns.values.filter { sent in
            let runsIn = chatOfTurn[sent.turn] ?? sent.chat
            if let chat, chat != "new" { return runsIn == chat }
            return runsIn == "new" && sent.bot == bot
        }
        .sorted { ($0.sentAt, sendOrder[$0.turn] ?? 0) < ($1.sentAt, sendOrder[$1.turn] ?? 0) }
    }

    // MARK: - Running

    func start() {
        guard reader == nil, !revoked else { return }
        stopped = false
        // A turn still open from before a relaunch is asked after at once: its text wasn't kept, so from the start.
        for open in access.openTurns { sync(turn: open.turn, after: -1) }
        reader = Task { [weak self] in await self?.readLoop() }
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                self?.checkOpenTurns()
            }
        }
    }

    func stop() {
        stopped = true
        reader?.cancel()
        watchdog?.cancel()
        reader = nil
        watchdog = nil
        for (_, continuation) in waiting { continuation.resume(returning: nil) }
        waiting = [:]
    }

    private func readLoop() async {
        var failures = 0
        while !Task.isCancelled, !revoked {
            do {
                let page = try await mailbox.fetch(keys: access.keys, after: access.cursor, limit: 50, wait: GuestMailbox.maxWait)
                guard !Task.isCancelled, !stopped else { return }
                failures = 0
                for delivered in page.envelopes { handle(delivered) }
                if let last = page.envelopes.last?.seq { try? await mailbox.ack(keys: access.keys, through: last) }
                if page.next > access.cursor {
                    access.cursor = page.next
                    persist()
                }
            } catch is CancellationError {
                return
            } catch {
                failures += 1
                try? await Task.sleep(nanoseconds: UInt64(min(30, 2 * failures)) * 1_000_000_000)
            }
        }
    }

    /// One envelope from the inbox (the reader's, and the tests').
    func handle(_ delivered: GuestDelivered) {
        guard let opened = access.open(delivered, now: Int(now().timeIntervalSince1970)) else { return }
        heardAt = now()
        let body = opened.body
        switch opened.kind {
        case "guest.reply":
            guard let req = body["req"]?.string else { return }
            if let turn = syncRequests.removeValue(forKey: req) {
                if body["ok"]?.bool == false { syncRefused(turn: turn, code: body["code"]?.string ?? "unavailable") }
            } else if let continuation = waiting.removeValue(forKey: req) {
                continuation.resume(returning: body)
            } else if let turn = lateSends.removeValue(forKey: req) {
                // The accept of a send that stopped waiting: its turn runs in the chat it names.
                if body["ok"]?.bool == true, let chat = body["data"]?["chat"]?.string {
                    accept(turn: turn, chat: chat)
                } else if body["ok"]?.bool == false {
                    // Refused after all: the turn shows the owner's refusal, not a message that never arrived.
                    transcripts[turn]?.fail(code: body["code"]?.string ?? "unavailable")
                    closed(turn: turn)
                }
            } else if early.count < 64 {
                early[req] = body
            }
        case "guest.stream", "guest.prompt", "guest.done", "guest.failed":
            guard let turn = body["turn"]?.string else { return }
            var transcript = transcripts[turn] ?? GuestTranscript(turn: turn)
            if transcript.place(kind: opened.kind, body: body) {
                transcript.heard()
                lastHeard[turn] = now()
                unansweredSyncs[turn] = 0
            }
            transcripts[turn] = transcript
            if transcript.state.isClosed { closed(turn: turn) }
        case "guest.revoked":
            revokedNow()
        default:
            return
        }
    }

    /// The watchdog's tick: asks after every open turn that needs it, at most once per `syncEvery`.
    func checkOpenTurns() {
        let moment = now()
        for open in access.openTurns {
            guard var transcript = transcripts[open.turn] else { continue }
            let heard = lastHeard[open.turn] ?? open.sentAt
            guard transcript.needsSync(now: moment, lastHeard: heard),
                  moment.timeIntervalSince(lastSync[open.turn] ?? .distantPast) >= Self.syncEvery else { continue }
            let unanswered = (unansweredSyncs[open.turn] ?? 0) + 1
            unansweredSyncs[open.turn] = unanswered
            if unanswered >= 3 {
                transcript.markChecking()
                transcripts[open.turn] = transcript
            }
            sync(turn: open.turn, after: transcript.lastContiguousN)
        }
    }

    // MARK: - Requests

    func bots() async throws -> [GuestBot] {
        let data = try await request("guest.bots", [:])
        return (data["bots"]?.array ?? []).compactMap { row in
            guard let id = row["id"]?.string, let name = row["name"]?.string else { return nil }
            return GuestBot(id: id, name: name)
        }
    }

    /// Asks the owner which bots they share now and keeps the answer, so a bot they add or take
    /// back shows here without another invite.
    func refreshBots() async {
        guard let bots = try? await bots(), bots != access.bots else { return }
        access.bots = bots
        persist()
    }

    func chats(bot: String) async throws -> [GuestChatRow] {
        let data = try await request("guest.chats", ["bot": .string(bot)])
        return (data["chats"]?.array ?? []).compactMap { row in
            guard let id = row["id"]?.string else { return nil }
            let startedBy: GuestChatRow.StartedBy
            if let guest = row["started_by"], let guestID = guest["id"]?.string {
                startedBy = .guest(id: guestID, name: guest["name"]?.string ?? "")
            } else {
                startedBy = .owner
            }
            return GuestChatRow(id: id, title: row["title"]?.string ?? "", updatedAt: Self.date(row["updated_at"]),
                                startedBy: startedBy, mine: row["mine"]?.bool ?? false)
        }
    }

    func page(chat: String, before: Int? = nil) async throws -> GuestPage {
        var fields: KeyValuePairs<String, GuestJSON> = ["chat": .string(chat)]
        if let before { fields = ["chat": .string(chat), "before": .int(before)] }
        let data = try await request("guest.page", fields)
        let messages = (data["messages"]?.array ?? []).compactMap { row -> GuestMessage? in
            guard let id = row["id"]?.int, let role = row["role"]?.string else { return nil }
            var author: GuestMessage.Author?
            if row["author"]?.string == "owner" {
                author = .owner
            } else if let named = row["author"], let name = named["name"]?.string {
                author = .guest(id: named["id"]?.string, name: name)
            }
            return GuestMessage(id: id, role: role, text: row["text"]?.string ?? "", at: Self.date(row["at"]), author: author,
                                truncated: row["truncated"]?.bool ?? false)
        }
        return GuestPage(messages: messages, more: data["more"]?.bool ?? false)
    }

    /// Sends a message: a new turn, its id made here so every resend is the same turn. Returns the
    /// turn and its chat (a `new` chat's id comes from the owner's accept; while it hasn't come,
    /// the turn stays open and is asked after, so this returns "new" then).
    @discardableResult
    func send(chat: String, bot: String?, text: String, retryOf: String? = nil) async throws -> (turn: String, chat: String) {
        if text.hasPrefix("/") { throw GuestRequestError(code: "slash_refused") }
        guard !text.isEmpty, text.count <= Self.maxText else { throw GuestRequestError(code: "too_large") }
        let turn = "t" + GuestJoin.randomID(21)
        let sent = GuestOpenTurn(turn: turn, chat: chat, bot: bot ?? "", text: text, lastContiguous: -1, sentAt: now(), retryOf: retryOf)
        access.openTurns.append(sent)
        transcripts[turn] = GuestTranscript(turn: turn)
        sentTurns[turn] = sent
        sendOrder[turn] = sendOrder.count
        persist()
        do {
            let data = try await sendTurn(turn: turn, chat: chat, bot: bot, text: text, retryOf: retryOf)
            let accepted = data["chat"]?.string ?? chat
            accept(turn: turn, chat: accepted)
            return (turn, accepted)
        } catch let error as GuestRequestError where error.code == "unreachable" {
            return (turn, chat)  // it may have gone: the watchdog asks after it
        } catch {
            forget(turn: turn)
            throw error
        }
    }

    func stopTurn(_ turn: String) async throws {
        _ = try await request("guest.stop", ["turn": .string(turn)])
    }

    func answer(turn: String, prompt: String, choice: String) async throws {
        _ = try await request("guest.answer", ["turn": .string(turn), "prompt": .string(prompt), "choice": .string(choice)])
        transcripts[turn]?.answered(prompt: prompt, choice: choice)
    }

    /// Asks the owner where a turn stands. Its answer is the turn's envelopes; only a refusal is a reply.
    func sync(turn: String, after: Int) {
        let req = "s" + GuestJoin.randomID(15)
        syncRequests[req] = turn
        lastSync[turn] = now()
        let body: GuestJSON = .obj(["req": .string(req), "turn": .string(turn), "after": .int(after)])
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.post("guest.sync", req: req, body: body)
            } catch {
                self.syncRequests.removeValue(forKey: req)
            }
        }
    }

    /// Leave: tells the owner, waits a moment for its answer, and forgets this owner whatever came back.
    func leave() async {
        leaving = true
        let req = "l" + GuestJoin.randomID(15)
        try? await post("guest.leave", req: req, body: .obj(["req": .string(req)]))
        let until = now().addingTimeInterval(Self.leaveWait)
        while !revoked, now() < until { try? await Task.sleep(nanoseconds: 250_000_000) }
        stop()
        store.remove(ownerInbox: access.ownerInbox)
        revoked = true
    }

    // MARK: - Helpers

    private func sendTurn(turn: String, chat: String, bot: String?, text: String, retryOf: String?) async throws -> GuestJSON {
        var members: [GuestJSON.Member] = [.init("turn", .string(turn)), .init("chat", .string(chat)), .init("text", .string(text))]
        if let bot, !bot.isEmpty { members.append(.init("bot", .string(bot))) }
        if let retryOf { members.append(.init("retry_of", .string(retryOf))) }
        return try await request("guest.send", members, lateTurn: turn)
    }

    private func request(_ kind: String, _ fields: KeyValuePairs<String, GuestJSON>) async throws -> GuestJSON {
        try await request(kind, fields.map { GuestJSON.Member($0.key, $0.value) })
    }

    /// A request and its answer: sent, answered within `requestWait` or sent once more with the
    /// same `req` (the owner answers a repeat from its reply cache), then `unreachable`.
    /// `lateTurn`: a send's turn, whose answer is still taken after this stops waiting.
    private func request(_ kind: String, _ fields: [GuestJSON.Member], lateTurn: String? = nil) async throws -> GuestJSON {
        if revoked { throw GuestRequestError(code: "revoked") }
        let req = "q" + GuestJoin.randomID(15)
        let body = GuestJSON.object([.init("req", .string(req))] + fields)
        for _ in 0..<2 {
            try await post(kind, req: req, body: body)
            guard let reply = await waitReply(req) else { continue }
            guard reply["ok"]?.bool == true else { throw GuestRequestError(code: reply["code"]?.string ?? "unavailable") }
            return reply["data"] ?? .null
        }
        if let lateTurn, lateSends.count < 64 { lateSends[req] = lateTurn }
        throw GuestRequestError(code: "unreachable")
    }

    private func post(_ kind: String, req: String, body: GuestJSON) async throws {
        guard let token = access.sendToken else { throw GuestRequestError(code: "revoked") }
        let id = "q.\(req)"
        let data = try access.sealed(kind: kind, id: id, body: body, at: Int(now().timeIntervalSince1970))
        do {
            try await mailbox.send(inbox: access.ownerInbox, token: token, data: data, idempotencyKey: id)
        } catch let error as GuestMailboxError where error.status == 401 || error.status == 403 {
            revokedNow()
            throw GuestRequestError(code: "revoked")
        } catch let error as GuestMailboxError {
            throw GuestRequestError(code: error.isRetryable ? "unreachable" : "unavailable")
        }
    }

    private func waitReply(_ req: String) async -> GuestJSON? {
        if let reply = early.removeValue(forKey: req) { return reply }
        let wait = requestWait
        return await withCheckedContinuation { continuation in
            waiting[req] = continuation
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                self?.waiting.removeValue(forKey: req)?.resume(returning: nil)
            }
        }
    }

    private func accept(turn: String, chat: String) {
        chatOfTurn[turn] = chat
        if let index = access.openTurns.firstIndex(where: { $0.turn == turn }), access.openTurns[index].chat != chat {
            let open = access.openTurns[index]
            access.openTurns[index] = GuestOpenTurn(turn: open.turn, chat: chat, bot: open.bot, text: open.text,
                                                    lastContiguous: open.lastContiguous, sentAt: open.sentAt, retryOf: open.retryOf)
            persist()
        }
    }

    private func closed(turn: String) {
        guard access.openTurns.contains(where: { $0.turn == turn }) else { return }
        access.openTurns.removeAll { $0.turn == turn }
        persist()
    }

    private func forget(turn: String) {
        transcripts.removeValue(forKey: turn)
        sentTurns.removeValue(forKey: turn)
        closed(turn: turn)
    }

    /// A sync the owner refused. `unknown`: its send never reached the ledger, so it's sent again
    /// as the same turn (once; the ledger drops a repeat). `not_yours`: it can't be read any more.
    private func syncRefused(turn: String, code: String) {
        switch code {
        case "unknown":
            guard let open = access.openTurns.first(where: { $0.turn == turn }), !resentUnknown.contains(turn) else {
                transcripts[turn]?.fail(code: "not_sent")
                closed(turn: turn)
                return
            }
            resentUnknown.insert(turn)
            Task { [weak self] in
                guard let self else { return }
                if let data = try? await self.sendTurn(turn: turn, chat: open.chat, bot: open.bot, text: open.text, retryOf: open.retryOf) {
                    self.accept(turn: turn, chat: data["chat"]?.string ?? open.chat)
                }
            }
        case "not_yours", "revoked":
            transcripts[turn]?.fail(code: code)
            closed(turn: turn)
        default:
            break  // unavailable: asked again on the next tick
        }
    }

    private func revokedNow() {
        guard !revoked else { return }
        revoked = true
        stop()
        store.remove(ownerInbox: access.ownerInbox)
        if !leaving { onRevoked?(access) }
    }

    private func persist() {
        guard !revoked, !stopped else { return }
        store.save(access)
    }

    private static func date(_ value: GuestJSON?) -> Date {
        if let seconds = value?.int { return Date(timeIntervalSince1970: TimeInterval(seconds)) }
        if case .double(let seconds)? = value { return Date(timeIntervalSince1970: seconds) }
        return .distantPast
    }
}
