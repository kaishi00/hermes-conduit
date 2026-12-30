import Combine
import Foundation

/// A chat in a guest's list (guest_chats._list_row).
struct GuestChatRow: Equatable, Hashable, Identifiable, Sendable {
    enum StartedBy: Equatable, Hashable, Sendable {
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
    /// Its pictures and files, offered to this guest (stage 3).
    var files: [GuestFile] = []
    /// The cards a reply showed.
    var cards: GuestCards? = nil
    /// Pictures the owner couldn't offer: one placeholder each.
    var missingPictures: Int = 0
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
    /// The owner counts a message's Unicode scalars (the plugin's MAX_TEXT).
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
    @Published private(set) var revoked = false {
        didSet {
            guard revoked else { return }
            access.sendToken = nil
            unsent = [:]
            boxWords = [:]
        }
    }
    /// Turns refused with not_yours or revoked: their chat closes as it would for an immediate one.
    @Published private(set) var refusedTurns: Set<String> = []
    /// Turns the owner accepted (their chat is known), for a send that came back unreachable.
    @Published private(set) var acceptedTurns: Set<String> = []
    /// The upload ids each sent turn named, kept until its copies are cleared (even if the turn is pruned).
    private var turnUploads: [String: [String]] = [:]
    /// Upload ids whose copies were already cleared at accept, so a later reload still prunes them.
    private var acceptedUploadIDs: Set<String> = []
    /// Bumped whenever an envelope from the owner arrives (a Shared chat may have news).
    @Published private(set) var heardAt: Date?
    /// When a `guest.reminder` for a chat came round, so an open chat refreshes its page (stage 5).
    @Published var reminderChatAt: [String: Date] = [:]
    /// Goes up when this device pauses, resumes or deletes a reminder, or finds one gone: the guest home reads its next one again.
    @Published var remindersChanges = 0
    /// Goes up with each turn that closes: its bot may have set a reminder.
    @Published private(set) var turnsClosed = 0
    /// Goes up when the owner shares or takes back a bot: a reminders list or answer from before it is another grant's.
    @Published private(set) var grantGeneration = 0

    /// The owner's Hermes ended a Live call, and why.
    let liveOver = PassthroughSubject<(call: String, reason: String), Never>()

    /// What this device lets a bot read, sent with each message, and a bot's ask to read it (stage 6).
    /// Nil on a device with nothing to read, which then is never asked.
    var phoneOffers: ((String) -> [GuestPhoneKind]?)?
    var onPhoneAsk: ((GuestPhoneAsk) -> Void)?
    /// The guest pressed Stop on a turn: called before the owner is told.
    var onStop: ((String) -> Void)?
    /// Turns the guest pressed Stop on here: nothing more is read for them, whether or not the owner heard yet.
    private(set) var stoppedTurns: Set<String> = []
    /// A reminder that calls came round (its id, bot, words and until when it rings), and how one ended.
    /// Only a device with something to ring says it does: the Watch, which runs this session too, never sets it.
    var onRing: ((_ id: String, _ bot: String, _ text: String, _ until: Date) -> Void)?
    var onRingOver: ((_ id: String, _ outcome: String) -> Void)?
    /// Bots the owner no longer shares, as this device hears it.
    var onBotsTakenBack: ((Set<String>) -> Void)?

    /// Called once when the owner revokes this guest (not on Leave).
    var onRevoked: ((GuestAccess) -> Void)?

    private let store: GuestAccessStore
    private let mailbox: GuestMailboxing
    let now: () -> Date
    /// The device's current IANA zone, read at send time (stage 5).
    let zone: () -> String
    /// A reminder in the page being read couldn't be saved.
    private var reminderUnsaved = false
    private let requestWait: TimeInterval
    private let removalRetryDelay: TimeInterval
    private var reader: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var removalTask: Task<Void, Never>?
    private var announcedRevoke = false
    private var waiting: [String: CheckedContinuation<GuestJSON?, Never>] = [:]
    /// Sends that stopped waiting for their accept, by req: a late accept still names the turn's chat.
    private var lateSends: [String: String] = [:]
    private var early: [String: GuestJSON] = [:]
    private var syncRequests: [String: String] = [:]
    private var syncPosts: [String: Task<Void, Never>] = [:]
    private var lastHeard: [String: Date] = [:]
    private var lastSync: [String: Date] = [:]
    private var unansweredSyncs: [String: Int] = [:]
    private var resentUnknown: Set<String> = []
    /// Upload chunks sent, by req, so a refusal of one is kept for that upload's attach.
    private var uploadRequests: [String: String] = [:]
    /// The upload requests in the order they went: the oldest go when the map is full.
    private var uploadRequestOrder: [String] = []
    private var uploadRefusals: [String: String] = [:]
    /// `guest.chunk`s arriving for a `guest.file` request, by req.
    private var chunkBuffers: [String: [Int: Data]] = [:]
    @Published private(set) var leaving = false
    /// Set by stop(): work still in flight then (a fetch, a send's accept) changes nothing saved, so a session
    /// stopped because its record was removed never writes the record back.
    @Published private(set) var stopped = false

    init(access: GuestAccess, store: GuestAccessStore, mailbox: GuestMailboxing, now: @escaping () -> Date = Date.init,
         requestWait: TimeInterval = GuestSession.requestWait, removalRetryDelay: TimeInterval = 2,
         zone: @escaping () -> String = { TimeZone.current.identifier }) {
        self.access = access
        self.store = store
        self.mailbox = mailbox
        self.now = now
        self.zone = zone
        self.requestWait = requestWait
        self.removalRetryDelay = removalRetryDelay
        for open in access.openTurns {
            transcripts[open.turn] = GuestTranscript(turn: open.turn)
            sentTurns[open.turn] = open
            sendOrder[open.turn] = sendOrder.count
            if open.chat != "new" { chatOfTurn[open.turn] = open.chat }
            recordUploads(for: open)
        }
        // Closed turns kept from before a relaunch: a failed or lost one still shows its notice and Retry.
        for kept in access.keptTurns ?? [] where sentTurns[kept.open.turn] == nil {
            let open = kept.open
            transcripts[open.turn] = GuestTranscript(turn: open.turn, kept: kept)
            sentTurns[open.turn] = open
            sendOrder[open.turn] = sendOrder.count
            if open.chat != "new" { chatOfTurn[open.turn] = open.chat }
            recordUploads(for: open)
            // A refused not_yours/revoked turn stays a closed chat after a relaunch, with no Retry.
            if case .failed(let code, _) = kept.state, code == "not_yours" || code == "revoked" {
                refusedTurns.insert(open.turn)
            }
        }
    }

    /// The turns one chat draws below its page, oldest first: those sent to it, or, for a new chat,
    /// this bot's turns no accept has named a chat for yet (and one the model is adopting now).
    func sentTurns(inChat chat: String?, bot: String, including adopting: [String] = []) -> [GuestOpenTurn] {
        sentTurns.values.filter { sent in
            let runsIn = chatOfTurn[sent.turn] ?? sent.chat
            if let chat, chat != "new" { return runsIn == chat }
            if adopting.contains(sent.turn) { return sent.bot == bot }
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
                do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
                guard !Task.isCancelled else { return }
                self?.checkOpenTurns()
            }
        }
    }

    func stop() {
        stopped = true
        reader?.cancel()
        watchdog?.cancel()
        removalTask?.cancel()
        removalTask = nil
        for post in syncPosts.values { post.cancel() }
        syncPosts.removeAll()
        syncRequests.removeAll()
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
                for delivered in page.envelopes {
                    handle(delivered)
                    // A revoke in this batch stopped the reader; don't even ack the batch.
                    guard isLive else { return }
                }
                if reminderUnsaved {
                    // Nothing else holds its words: the page stays in the inbox until they can be kept.
                    reminderUnsaved = false
                    throw GuestRequestError(code: "unsaved")
                }
                // `next`, not the last row's place: rows that couldn't be read are read past too.
                if page.next > access.cursor { try? await mailbox.ack(keys: access.keys, through: page.next) }
                guard !Task.isCancelled, isLive else { return }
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
        guard let opened = access.open(delivered, now: Int64(now().timeIntervalSince1970)) else { return }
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
                    let code = body["code"]?.string ?? "unavailable"
                    transcripts[turn]?.fail(code: code)
                    closed(turn: turn)
                    // A late not_yours or revoked closes that turn's chat, as an immediate one does.
                    if code == "not_yours" || code == "revoked" { refusedTurns.insert(turn) }
                }
            } else if let upload = uploadRequests.removeValue(forKey: req) {
                uploadRequestOrder.removeAll { $0 == req }
                // A chunk is answered only when it's refused: its upload's attach says why.
                if body["ok"]?.bool == false { uploadRefusals[upload] = body["code"]?.string ?? "bad_upload" }
            } else if early.count < 64 {
                early[req] = body
            }
        case "guest.stream", "guest.prompt", "guest.done", "guest.failed":
            guard let turn = body["turn"]?.string else { return }
            // A restored open turn the owner sends envelopes for was accepted (its accept reply may have
            // been missed while the app was closed): record acceptance so its staged copies go.
            if let open = access.openTurns.first(where: { $0.turn == turn }), open.accepted != true {
                accept(turn: turn, chat: open.chat)
            }
            var transcript = transcripts[turn] ?? GuestTranscript(turn: turn)
            if transcript.place(kind: opened.kind, body: body) {
                transcript.heard()
                lastHeard[turn] = now()
                unansweredSyncs[turn] = 0
            }
            transcripts[turn] = transcript
            if transcript.state.isClosed { closed(turn: turn) }
        case "guest.chunk":
            // A chunk nobody waits for (its window gave up, or a repeat) is dropped; the reader acks it.
            guard let req = body["req"]?.string, chunkBuffers[req] != nil, let i = body["i"]?.int, i >= 0,
                  let text = body["data"]?.string, let data = Data(base64Encoded: text),
                  data.count <= GuestFilesProtocol.chunkBytes else { return }
            chunkBuffers[req]?[i] = data
        case "guest.live.over":
            guard let call = body["call"]?.string else { return }
            liveOver.send((call, body["reason"]?.string ?? "lost"))
        case "guest.revoked":
            revokedNow()
        case "guest.reminder":
            guard isLive, !leaving else { return }
            let isNew = body["id"]?.string.map { !(access.seenReminderIDs ?? []).contains($0) } ?? false
            guard recordReminder(body) else {
                reminderUnsaved = true
                return
            }
            // Kept first, so it's there to read whether or not anyone answers. A redelivery never rings again.
            if isNew, let id = body["id"]?.string, (access.seenReminderIDs ?? []).contains(id), GuestReminders.isRingID(id), let bot = body["bot"]?.string,
               let text = body["text"]?.string, let ring = body["ring"], ring["over"] == nil {
                onRing?(id, bot, text, Self.date(ring["until"]))
            }
        case "guest.ring_over":
            guard isLive, !leaving, let id = body["id"]?.string, let outcome = body["outcome"]?.string else { return }
            // Read again until its card is really gone, as one that couldn't be saved is.
            if outcome == "withdrawn", !dismissArrivedReminder(id: id) { reminderUnsaved = true }
            onRingOver?(id, outcome)
        case "guest.phone":
            guard isLive, !leaving, access.takesPhone, let ask = GuestPhoneAsk(json: body) else { return }
            onPhoneAsk?(ask)
        default:
            return
        }
    }

    /// The watchdog's tick: asks after every open turn that needs it, at most once per `syncEvery`.
    func checkOpenTurns() {
        guard isLive, !leaving else { return }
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
        return try roster(data)
    }

    /// A call always starts from the live roster, never the last displayed list.
    func classicGrant(bot: String) async throws -> String {
        let data = try await request("guest.bots", ["classic_bot": .string(bot)])
        guard isLive, try roster(data).contains(where: { $0.id == bot }),
              let marker = data["classic"]?.string, marker.utf8.count == 64,
              marker.allSatisfy({ "0123456789abcdef".contains($0) }) else {
            throw GuestRequestError(code: "unavailable")
        }
        return marker
    }

    /// Starts a Live call: the answer to this device's WebRTC offer, never a key. A repeat is the same call.
    func liveStart(call: String, bot: String, marker: String, offer: String) async throws -> String {
        let data = try await request("guest.live", ["call": .string(call), "bot": .string(bot), "classic": .string(marker), "sdp": .string(offer)])
        guard let sdp = data["sdp"]?.string, sdp.hasPrefix("v=0") else { throw GuestRequestError(code: "live_failed") }
        return sdp
    }

    /// This device is still on the call; refused `call_ended` once it isn't.
    func liveOn(call: String) async throws {
        _ = try await request("guest.live.on", ["call": .string(call)])
    }

    func liveEnd(call: String) async throws {
        _ = try await request("guest.live.end", ["call": .string(call)])
    }

    private func roster(_ data: GuestJSON) throws -> [GuestBot] {
        // A reply without a bots array is not an authoritative empty grant. A transient
        // profile lookup failure comes back as an error, leaving the saved list untouched.
        guard let rows = data["bots"]?.array else { throw GuestRequestError(code: "unavailable") }
        let bots = rows.compactMap(GuestBot.init(json:))
        guard bots.count == rows.count, Set(bots.map(\.id)).count == bots.count,
              bots.allSatisfy(\.isUsable) else {
            throw GuestRequestError(code: "unavailable")
        }
        let features = data["features"]?.array?.compactMap(\.string)
        if features != access.featureList {
            access.featureList = features
            persist()
        }
        return bots
    }

    /// Asks the owner which bots they share now and keeps the answer, so a bot they add or take
    /// back shows here without another invite.
    func refreshBots() async {
        guard let bots = try? await bots(), bots != access.bots else { return }
        // Someone signed in again as this guest, and this session hasn't been stopped yet: the list, and
        // the files under this owner, are the new sign-in's.
        if let current = store.access(ownerInbox: access.ownerInbox), current.deviceID != access.deviceID { return }
        let old = Set(access.bots.map(\.id)), now = Set(bots.map(\.id))
        var shares = (access.botShares ?? [:]).filter { now.contains($0.key) }
        for id in now.subtracting(old) { shares[id] = GuestJoin.randomID(12) }
        if now != old {
            // A bot taken away takes its reminders along, so they aren't there if it's shared again.
            let kept = (access.arrivedReminders ?? []).filter { now.contains($0.bot) }
            access.arrivedReminders = kept.isEmpty ? nil : kept
            // Nor may it read this device again without being asked anew.
            let choices = (access.phoneChoices ?? [:]).filter { now.contains($0.key) }
            access.phoneChoices = choices.isEmpty ? nil : choices
            grantGeneration += 1
        }
        access.bots = bots
        access.botShares = shares.isEmpty ? nil : shares
        persist()
        if !old.isSubset(of: now) {
            dropDrafts(exceptBots: now)
            onBotsTakenBack?(old.subtracting(now))
        }
    }

    /// Which sharing of a bot this is (`GuestAccess.botShares`).
    func share(of bot: String) -> String? { access.botShares?[bot] }

    /// What a bot may read here, as chosen for this sharing of it.
    func phoneChoices(of bot: String) -> GuestPhoneChoices? {
        guard let choices = access.phoneChoices?[bot], choices.share == share(of: bot),
              access.bots.contains(where: { $0.id == bot }) else { return nil }
        return choices
    }

    /// Answers a bot's ask. Posted once: what it read goes again only when its caller has checked anew
    /// that it still may. False when it didn't reach the mailbox.
    func answerPhone(_ ask: GuestPhoneAsk, _ answer: [GuestJSON.Member]) async -> Bool {
        let req = "q" + GuestJoin.randomID(15)
        do {
            try await post("guest.phone.answer", req: req, body: .object([.init("req", .string(req)), .init("ask", .string(ask.id))] + answer))
        } catch {
            return false
        }
        _ = await waitReply(req)
        return true
    }

    /// The owner stopped sharing some bots: the files and words waiting for them go. Anything that
    /// outlives this (a copy still being made, a refusal still on its way, a quit just now) is of a
    /// sharing that's over, so a bot shared again never shows it.
    private func dropDrafts(exceptBots kept: Set<String>) {
        let roots = Set(uploadCache.values.map(\.root) + [GuestUploads.defaultRoot])
        for (key, uploads) in uploadCache {
            guard let bot = uploads.bot, !kept.contains(bot) else { continue }
            uploads.drop()
            uploadCache.removeValue(forKey: key)
        }
        for root in roots { GuestUploads.dropBots(except: kept, owner: access.ownerInbox, root: root) }
        boxWords = boxWords.filter { kept.contains($0.key.bot) }
        newChatHolders = newChatHolders.filter { kept.contains($0.key.bot) }
        if unsent.keys.contains(where: { !kept.contains($0.bot) }) { unsent = unsent.filter { kept.contains($0.key.bot) } }
    }

    // MARK: - A chat's words that aren't sent

    /// A chat's draft, under one sharing of its bot.
    struct DraftPlace: Hashable {
        /// `GuestUploads.draftKey`, or a call's own.
        let draft: String
        let bot: String
        let share: String?
    }

    /// Words refused sends gave back, by draft, oldest first, until the box takes them or they're removed. Held
    /// here rather than by the chat's view, which can be closed while its send is on its way.
    @Published private(set) var unsent: [DraftPlace: [String]] = [:]
    /// The words in each chat's box, for a chat closed and opened again. In memory, as `unsent` is:
    /// neither outlives a quit. Not published: it changes with every key.
    var boxWords: [DraftPlace: String] = [:]
    /// The open copy that has a bot's new chat now. One closed before its chat got its id doesn't
    /// take along what the next new chat holds.
    var newChatHolders: [DraftPlace: UUID] = [:]

    /// Returned words go after what's there, as everywhere in Conduit.
    nonisolated static func joined(_ words: String, _ returned: String) -> String {
        words.isEmpty ? returned : words + "\n\n" + returned
    }

    func keepUnsent(_ text: String, at place: DraftPlace) {
        // Refused after the owner stopped sharing the bot: nothing would ever show them.
        guard isLive, access.bots.contains(where: { $0.id == place.bot }), share(of: place.bot) == place.share,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        unsent[place, default: []].append(text)
    }

    /// Takes refused words out, to go in the box or to be thrown away: all of them, or the newest.
    @discardableResult
    func takeUnsent(at place: DraftPlace, newest: Bool = false) -> String? {
        guard var kept = unsent[place], let last = kept.popLast() else { return nil }
        guard newest else {
            unsent[place] = nil
            return (kept + [last]).reduce("", Self.joined)
        }
        unsent[place] = kept.isEmpty ? nil : kept
        return last
    }

    /// A new chat got its id: its words follow it.
    func moveWords(from old: DraftPlace, to new: DraftPlace) {
        guard old != new else { return }
        if let words = boxWords.removeValue(forKey: old) { boxWords[new] = words }
        if let words = unsent.removeValue(forKey: old) { unsent[new, default: []].append(contentsOf: words) }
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
                                truncated: row["truncated"]?.bool ?? false, files: GuestFile.rows(row["files"]),
                                cards: GuestCards(row["cards"]), missingPictures: max(0, min(GuestFilesProtocol.maxMissingPictures, row["missing_pictures"]?.int ?? 0)))
        }
        return GuestPage(messages: messages, more: data["more"]?.bool ?? false)
    }

    /// Sends a message: a new turn, its id made here so every resend is the same turn. Returns the
    /// turn and its chat (a `new` chat's id comes from the owner's accept; while it hasn't come,
    /// the turn stays open and is asked after, so this returns "new" then).
    @discardableResult
    func send(chat: String, bot: String?, text: String, files: [GuestUploadRef] = [], voice: GuestVoiceRef? = nil,
              retryOf: String? = nil, classic: String? = nil, live: GuestLiveTurn? = nil, onTurn: ((String) -> Void)? = nil) async throws -> (turn: String, chat: String, accepted: Bool) {
        if text.hasPrefix("/") { throw GuestRequestError(code: "slash_refused") }
        var files = files
        var voice = voice
        // A retry names the files and recording its message sent: the owner still holds them, so the same refs go again.
        if let retryOf, files.isEmpty, voice == nil, let retried = sentTurns[retryOf] {
            files = retried.files ?? []
            voice = retried.voice
        }
        guard !text.isEmpty || !files.isEmpty || voice != nil, text.unicodeScalars.count <= Self.maxText,
              files.count <= GuestFilesProtocol.maxFilesPerSend else { throw GuestRequestError(code: "too_large") }
        let turn = "t" + GuestJoin.randomID(21)
        let sent = GuestOpenTurn(turn: turn, chat: chat, bot: bot ?? "", text: text, lastContiguous: -1, sentAt: now(), retryOf: retryOf,
                                 files: files.isEmpty ? nil : files, voice: voice, classic: classic, live: live, share: bot.flatMap(share(of:)))
        access.openTurns.append(sent)
        transcripts[turn] = GuestTranscript(turn: turn)
        sentTurns[turn] = sent
        sendOrder[turn] = sendOrder.count
        recordUploads(for: sent)
        // The open turn is saved before it goes: a save that fails sends nothing.
        guard persist() else {
            access.openTurns.removeAll { $0.turn == turn }
            transcripts.removeValue(forKey: turn)
            sentTurns.removeValue(forKey: turn)
            sendOrder.removeValue(forKey: turn)
            turnUploads.removeValue(forKey: turn)
            throw GuestRequestError(code: "unavailable")
        }
        onTurn?(turn)
        do {
            let data = try await sendTurn(sent)
            let accepted = data["chat"]?.string ?? chat
            accept(turn: turn, chat: accepted)
            return (turn, accepted, true)
        } catch let error as GuestRequestError where error.code == "unreachable" {
            return (turn, chat, false)  // it may have gone: the watchdog asks after it
        } catch {
            forget(turn: turn)
            throw error
        }
    }

    // MARK: - Files (stage 3)

    /// One chunk of an upload. It's answered only when refused, and that refusal comes back from
    /// the upload's `attach`, so this waits for nothing.
    func uploadChunk(upload: String, name: String, size: Int, sha256: String, i: Int, of: Int, data: Data) async throws {
        if revoked { throw GuestRequestError(code: "revoked") }
        let req = "u" + GuestJoin.randomID(15)
        // The oldest entries go, not all of them: a refusal on a large send still finds its upload.
        if uploadRequests.count >= 256, let oldest = uploadRequestOrder.first {
            uploadRequests.removeValue(forKey: oldest)
            uploadRequestOrder.removeFirst()
        }
        uploadRequests[req] = upload
        uploadRequestOrder.append(req)
        let body = GuestJSON.object([
            .init("req", .string(req)), .init("upload", .string(upload)), .init("name", .string(name)), .init("size", .int(size)),
            .init("sha256", .string(sha256)), .init("i", .int(i)), .init("of", .int(of)), .init("data", .string(data.base64EncodedString())),
        ])
        do {
            try await post("guest.upload", req: req, body: body)
        } catch {
            uploadRequests.removeValue(forKey: req)
            uploadRequestOrder.removeAll { $0 == req }
            throw error
        }
    }

    /// Whether the owner holds an upload whole, or which chunks it still needs. A chunk the owner
    /// refused makes this throw that refusal's code.
    func attach(upload: String) async throws -> GuestAttachState {
        if let code = uploadRefusals.removeValue(forKey: upload) { throw GuestRequestError(code: code) }
        let data = try await request("guest.attach", ["upload": .string(upload)])
        if let code = uploadRefusals.removeValue(forKey: upload) { throw GuestRequestError(code: code) }
        if data["stored"]?.bool == true {
            return .stored(size: data["size"]?.int ?? 0, name: data["name"]?.string ?? "")
        }
        guard let missing = data["missing"]?.array else { throw GuestRequestError(code: "unavailable") }
        return .missing(missing.compactMap(\.int).filter { $0 >= 0 })
    }

    /// A window of an offer: its head, and the chunks that came within the wait (the caller asks
    /// again from the first gap).
    func fileWindow(offer: String, from: Int) async throws -> (GuestFileHead, [Int: Data]) {
        if revoked { throw GuestRequestError(code: "revoked") }
        let req = "q" + GuestJoin.randomID(15)
        chunkBuffers[req] = [:]
        defer { chunkBuffers.removeValue(forKey: req) }
        let data = try await request("guest.file", [.init("file", .string(offer)), .init("from", .int(from))], givenReq: req)
        guard let name = data["name"]?.string, let size = data["size"]?.int, size >= 0, size <= GuestFilesProtocol.maxFileBytes,
              let sha256 = data["sha256"]?.string, let of = data["of"]?.int, of == GuestFilesProtocol.chunkCount(size: size),
              case let start = data["from"]?.int ?? from, (0..<of).contains(start) else { throw GuestRequestError(code: "unavailable") }
        let head = GuestFileHead(offer: data["file"]?.string ?? offer, name: name, size: size,
                                 mime: data["mime"]?.string ?? "application/octet-stream", sha256: sha256, of: of, from: start)
        let wanted = Set(head.from..<min(head.of, head.from + GuestFilesProtocol.fileWindow))
        let deadline = Date().addingTimeInterval(requestWait)
        while !wanted.isSubset(of: Set((chunkBuffers[req] ?? [:]).keys)), Date() < deadline, !stopped {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return (head, (chunkBuffers[req] ?? [:]).filter { wanted.contains($0.key) })
    }

    /// Turns this device's notifications for this owner on: the owner claims the pairing code at
    /// the relay and answers with the relay's id for it, which the device's key is saved under.
    func registerPush(relayURL: URL, code: String, installationID: String, kid: String, secret: Data) async throws -> String {
        let data = try await request("guest.push", [
            .init("relay_url", .string(relayURL.absoluteString)), .init("code", .string(code)),
            .init("installation_id", .string(installationID)),
            .init("e2e", .object([.init("kid", .string(kid)), .init("secret", .string(secret.base64URLEncoded()))])),
        ])
        guard let gateway = data["gateway_id"]?.string, !gateway.isEmpty else { throw GuestRequestError(code: "relay_refused") }
        return gateway
    }

    /// Still this owner's guest: not left, revoked or stopped.
    var isLive: Bool { !revoked && !stopped }

    /// One draft's files, shared by every open copy of that chat (same owner, root and draft).
    private var uploadCache: [String: GuestUploads] = [:]

    func uploads(root: URL = GuestUploads.defaultRoot, draft: String?, bot: String? = nil, now: @escaping () -> Date = Date.init) -> GuestUploads {
        let share = bot.flatMap(share(of:))
        let key = Self.uploadsKey(root, draft ?? "", share)
        if let kept = uploadCache[key] { return kept }
        let made = GuestUploads(owner: access.ownerInbox, root: root, session: self, draft: draft, bot: bot, share: share, now: now,
                                onDraftChange: { [weak self] old, new in
            self?.rekeyUploads(root: root, share: share, from: old, to: new)
        })
        uploadCache[key] = made
        return made
    }

    private static func uploadsKey(_ root: URL, _ draft: String, _ share: String?) -> String {
        root.path + "|" + draft + "|" + (share ?? "")
    }

    private func rekeyUploads(root: URL, share: String?, from old: String, to new: String) {
        let from = Self.uploadsKey(root, old, share)
        let to = Self.uploadsKey(root, new, share)
        guard from != to, let kept = uploadCache.removeValue(forKey: from) else { return }
        uploadCache[to] = kept
    }

    /// Keeps the session's record in step with a change made beside it (notifications on or off).
    /// False when the record couldn't be saved (then the record is put back as it was).
    @discardableResult
    func update(_ change: (inout GuestAccess) -> Void) -> Bool {
        let before = access
        change(&access)
        if persist() { return true }
        access = before
        return false
    }

    /// Whether this turn was refused with not_yours or revoked, for the chat it belongs to.
    func isRefusedTurn(_ turn: String, inChat chat: String?, bot: String) -> Bool {
        guard refusedTurns.contains(turn) else { return false }
        let runsIn = chatOfTurn[turn] ?? sentTurns[turn]?.chat ?? "new"
        if let chat, chat != "new" { return runsIn == chat }
        return runsIn == "new" && sentTurns[turn]?.bot == bot
    }

    func stopTurn(_ turn: String) async throws {
        stoppedTurns.insert(turn)
        onStop?(turn)
        update { access in
            guard let index = access.openTurns.firstIndex(where: { $0.turn == turn }) else { return }
            access.openTurns[index].stopped = true
        }
        _ = try await request("guest.stop", ["turn": .string(turn)])
    }

    func answer(turn: String, prompt: String, choice: String) async throws {
        _ = try await request("guest.answer", ["turn": .string(turn), "prompt": .string(prompt), "choice": .string(choice)])
        transcripts[turn]?.answered(prompt: prompt, choice: choice)
    }

    /// Asks the owner where a turn stands. Its answer is the turn's envelopes; only a refusal is a reply.
    func sync(turn: String, after: Int) {
        guard isLive, !leaving else { return }
        let req = "s" + GuestJoin.randomID(15)
        syncRequests[req] = turn
        lastSync[turn] = now()
        let body: GuestJSON = .obj(["req": .string(req), "turn": .string(turn), "after": .int(after)])
        syncPosts[req] = Task { [weak self] in
            guard let self else { return }
            defer { self.syncPosts.removeValue(forKey: req) }
            do {
                try await self.post("guest.sync", req: req, body: body)
            } catch {
                self.syncRequests.removeValue(forKey: req)
            }
        }
    }

    /// Leave: tells the owner, waits a moment for its answer, and forgets this owner whatever came back.
    /// False when the record couldn't be removed: the session stays live so Leave isn't reported done.
    @discardableResult
    func leave() async -> Bool {
        leaving = true
        let req = "l" + GuestJoin.randomID(15)
        // The 5 s window counts from before the POST, which itself can take a while.
        let until = now().addingTimeInterval(Self.leaveWait)
        try? await post("guest.leave", req: req, body: .obj(["req": .string(req)]))
        while !revoked, !stopped, now() < until { try? await Task.sleep(nanoseconds: 250_000_000) }
        if revoked {
            leaving = false
            // Success only if the old sign-in is gone or a replacement sign-in took its place.
            if store.access(ownerInbox: access.ownerInbox)?.deviceID == access.deviceID {
                if !store.remove(ownerInbox: access.ownerInbox, deviceID: access.deviceID) {
                    retryRemoval(announceRevoke: false)
                }
            }
            return store.access(ownerInbox: access.ownerInbox)?.deviceID != access.deviceID
        }
        guard !stopped else {
            leaving = false
            return false
        }
        guard store.remove(ownerInbox: access.ownerInbox, deviceID: access.deviceID) else {
            leaving = false
            if store.access(ownerInbox: access.ownerInbox)?.deviceID == access.deviceID {
                retryRemoval(announceRevoke: false)
            }
            return false
        }
        stop()
        revoked = true
        return true
    }

    /// Retries a removal that didn't land (unreadable, or a failed write) for a short window so it
    /// lands in-session once the store reads and writes again.
    private func retryRemoval(announceRevoke: Bool) {
        if announceRevoke, !leaving {
            store.expectRevocationNotice(ownerInbox: access.ownerInbox, deviceID: access.deviceID)
        }
        removalTask?.cancel()
        removalTask = Task { [weak self] in
            for _ in 0..<5 {
                guard let self else { return }
                do { try await Task.sleep(nanoseconds: UInt64(max(0, self.removalRetryDelay) * 1_000_000_000)) }
                catch { return }
                guard !Task.isCancelled else { return }
                if self.store.unreadable { self.store.reload() }
                let removed = self.store.remove(ownerInbox: self.access.ownerInbox, deviceID: self.access.deviceID)
                let current = self.store.access(ownerInbox: self.access.ownerInbox)
                if removed {
                    if announceRevoke, !self.leaving { self.announceRevokeOnce() }
                    return
                }
                // A replacement sign-in keeps its record; a reset or external
                // wipe leaves no record and must not publish a late revoke.
                if let current, current.deviceID != self.access.deviceID { return }
                if current == nil { return }
            }
        }
    }

    private func announceRevokeOnce() {
        guard !announcedRevoke, !leaving else { return }
        announcedRevoke = true
        onRevoked?(access)
    }

    // MARK: - Helpers

    private func sendTurn(_ sent: GuestOpenTurn) async throws -> GuestJSON {
        var members: [GuestJSON.Member] = [.init("turn", .string(sent.turn)), .init("chat", .string(sent.chat))]
        if let files = sent.files, !files.isEmpty {
            members.append(.init("files", .array(files.map { .object([.init("upload", .string($0.upload)), .init("name", .string($0.name))]) })))
        }
        if let voice = sent.voice {
            var fields: [GuestJSON.Member] = [.init("upload", .string(voice.upload)), .init("name", .string(voice.name))]
            if let words = voice.words, !words.isEmpty { fields.append(.init("words", .string(words))) }
            members.append(.init("voice", .object(fields)))
        }
        members.append(.init("text", .string(sent.text)))
        members.append(.init("zone", .string(zone())))
        if access.takesPhone, let offers = phoneOffers?(sent.bot) {
            members.append(.init("phone", .array(offers.map { .string($0.rawValue) })))
        }
        if onRing != nil { members.append(.init("rings", .bool(true))) }
        if !sent.bot.isEmpty { members.append(.init("bot", .string(sent.bot))) }
        if let retryOf = sent.retryOf { members.append(.init("retry_of", .string(retryOf))) }
        if let marker = sent.classic {
            members.append(.init("classic", .string(marker)))
            if let live = sent.live {
                members += [.init("call", .string(live.call)), .init("delegation", .string(live.delegation))]
                return try await request("guest.live.turn", members, lateTurn: sent.turn)
            }
            return try await request("guest.classic", members, lateTurn: sent.turn)
        }
        return try await request("guest.send", members, lateTurn: sent.turn)
    }

    private func request(_ kind: String, _ fields: KeyValuePairs<String, GuestJSON>) async throws -> GuestJSON {
        try await request(kind, fields.map { GuestJSON.Member($0.key, $0.value) })
    }

    /// A request and its answer: sent, answered within `requestWait` or sent once more with the
    /// same `req` (the owner answers a repeat from its reply cache), then `unreachable`.
    /// `lateTurn`: a send's turn, whose answer is still taken after this stops waiting.
    func request(_ kind: String, _ fields: [GuestJSON.Member], lateTurn: String? = nil,
                         givenReq: String? = nil) async throws -> GuestJSON {
        if revoked { throw GuestRequestError(code: "revoked") }
        let req = givenReq ?? "q" + GuestJoin.randomID(15)
        let body = GuestJSON.object([.init("req", .string(req))] + fields)
        for _ in 0..<2 {
            if revoked { throw GuestRequestError(code: "revoked") }
            if stopped || Task.isCancelled { throw CancellationError() }
            let response: GuestJSON?
            do {
                try await post(kind, req: req, body: body)
                guard isLive, !Task.isCancelled else { throw CancellationError() }
                response = await waitReply(req)
            } catch let error as GuestRequestError where error.code == "unreachable" && lateTurn != nil {
                guard isLive, !Task.isCancelled else { throw CancellationError() }
                // A lost receipt doesn't mean the owner missed the send. Consume an
                // already delivered reply, or keep its req for the late-accept path.
                guard let queued = early.removeValue(forKey: req) else { break }
                response = queued
            }
            guard let reply = response else {
                // A stopped or cancelled wait isn't a timeout: never post a second time.
                if stopped || revoked || Task.isCancelled { throw CancellationError() }
                continue
            }
            guard reply["ok"]?.bool == true else { throw GuestRequestError(code: reply["code"]?.string ?? "unavailable") }
            return reply["data"] ?? .null
        }
        if let lateTurn, lateSends.count < 64 { lateSends[req] = lateTurn }
        throw GuestRequestError(code: "unreachable")
    }

    private func post(_ kind: String, req: String, body: GuestJSON) async throws {
        guard !revoked, let token = access.sendToken else { throw GuestRequestError(code: "revoked") }
        guard !stopped, !Task.isCancelled else { throw CancellationError() }
        let id = "q.\(req)"
        let data = try access.sealed(kind: kind, id: id, body: body, at: Int64(now().timeIntervalSince1970))
        do {
            try await mailbox.send(inbox: access.ownerInbox, token: token, data: data, idempotencyKey: id)
        } catch let error as GuestMailboxError where error.status == 401 || error.status == 403 {
            guard isLive, !Task.isCancelled else { throw CancellationError() }
            revokedNow()
            throw GuestRequestError(code: "revoked")
        } catch let error as GuestMailboxError {
            // A 2xx receipt over the byte limit is not a refusal. Keep the original
            // turn for reconciliation instead of offering a duplicate send.
            let uncertain = ["guest.send", "guest.classic", "guest.live.turn"].contains(kind) && (200..<300).contains(error.status ?? 0)
            throw GuestRequestError(code: error.isRetryable || uncertain ? "unreachable" : "unavailable")
        }
    }

    private func waitReply(_ req: String) async -> GuestJSON? {
        if let reply = early.removeValue(forKey: req) { return reply }
        let wait = requestWait
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<GuestJSON?, Never>) in
                waiting[req] = continuation
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                    self?.finishWait(req)
                }
                if Task.isCancelled { finishWait(req) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finishWait(req) }
        }
    }

    private func finishWait(_ req: String) {
        waiting.removeValue(forKey: req)?.resume(returning: nil)
    }

    private func accept(turn: String, chat: String) {
        chatOfTurn[turn] = chat
        acceptedTurns.insert(turn)
        var changed = false
        if let index = access.openTurns.firstIndex(where: { $0.turn == turn }) {
            let old = access.openTurns[index]
            let next = Self.recatted(old, chat: chat, accepted: true)
            if next != old {
                access.openTurns[index] = next
                changed = true
            }
        }
        // A turn that closed before its accept was kept with the new-chat placeholder: give it its chat.
        if var keptTurns = access.keptTurns, let index = keptTurns.firstIndex(where: { $0.open.turn == turn }) {
            let old = keptTurns[index]
            let next = GuestKeptTurn(open: Self.recatted(old.open, chat: chat, accepted: true), reply: old.reply,
                                     state: old.state, files: old.files, cards: old.cards)
            if next != old {
                keptTurns[index] = next
                access.keptTurns = keptTurns
                changed = true
            }
        }
        if let sent = sentTurns[turn] {
            let next = Self.recatted(sent, chat: chat, accepted: true)
            if next != sent { sentTurns[turn] = next }
        }
        if changed { persist() }
        // The owner took the turn: its staged copies go now, with no ticking model needed.
        finishUploads(for: turn)
    }

    private static func recatted(_ open: GuestOpenTurn, chat: String, accepted: Bool? = nil) -> GuestOpenTurn {
        GuestOpenTurn(turn: open.turn, chat: chat, bot: open.bot, text: open.text,
                      lastContiguous: open.lastContiguous, sentAt: open.sentAt,
                      retryOf: open.retryOf, files: open.files, voice: open.voice,
                      accepted: accepted ?? open.accepted, classic: open.classic, live: open.live, share: open.share, stopped: open.stopped)
    }

    /// Removes the staged copies a turn sent from its draft, in every open chat's shared uploads and on disk.
    private func finishUploads(for turn: String) {
        var ids = turnUploads[turn] ?? []
        if ids.isEmpty, let sent = sentTurns[turn] ?? access.openTurns.first(where: { $0.turn == turn }) {
            ids = Self.uploadIDs(of: sent)
        }
        guard !ids.isEmpty else { return }
        for uploads in uploadCache.values { uploads.finished(ids) }
        let roots = Set(uploadCache.values.map(\.root) + [GuestUploads.defaultRoot])
        for root in roots { GuestUploads.removeSaved(owner: access.ownerInbox, root: root, ids: ids) }
        acceptedUploadIDs.formUnion(ids)
        turnUploads.removeValue(forKey: turn)
        // Remember any copy that couldn't be deleted yet so a relaunch still refuses to stage it.
        let remaining = ids.filter { id in roots.contains { GuestUploads.exists(owner: access.ownerInbox, root: $0, id: id) } }
        var tombstones = Set(access.finishedUploads ?? [])
        tombstones.subtract(ids)
        tombstones.formUnion(remaining)
        let before = access.finishedUploads
        let next = tombstones.sorted()
        access.finishedUploads = next.isEmpty ? nil : next
        if access.finishedUploads != before { persist() }
    }

    private static func uploadIDs(of open: GuestOpenTurn) -> [String] {
        (open.files ?? []).map(\.upload) + [open.voice?.upload].compactMap { $0 }
    }

    private func recordUploads(for open: GuestOpenTurn) {
        let ids = Self.uploadIDs(of: open)
        if !ids.isEmpty { turnUploads[open.turn] = ids }
    }

    /// Copies verified deleted from disk: drop their persisted tombstones.
    func finishedUploadsRemoved(_ ids: [String]) {
        guard let list = access.finishedUploads, !list.isEmpty else { return }
        let gone = Set(ids)
        let kept = list.filter { !gone.contains($0) }
        guard kept != list else { return }
        access.finishedUploads = kept.isEmpty ? nil : kept
        persist()
    }

    /// The upload ids of accepted turns, so a relaunch never reloads their staged copies as staged.
    var finishedUploadIDs: Set<String> {
        var ids = acceptedUploadIDs
        ids.formUnion(access.finishedUploads ?? [])
        func add(_ open: GuestOpenTurn) {
            for file in open.files ?? [] { ids.insert(file.upload) }
            if let voice = open.voice { ids.insert(voice.upload) }
        }
        for kept in access.keptTurns ?? [] where kept.open.accepted == true { add(kept.open) }
        for open in access.openTurns where open.accepted == true { add(open) }
        for turn in acceptedTurns {
            if let sent = sentTurns[turn] { add(sent) }
            for id in turnUploads[turn] ?? [] { ids.insert(id) }
        }
        return ids
    }

    private func closed(turn: String) {
        guard let index = access.openTurns.firstIndex(where: { $0.turn == turn }) else { return }
        let open = access.openTurns.remove(at: index)
        turnsClosed += 1
        // A closed turn stays kept until the page holds it: a relaunch still draws a failed or lost
        // reply with its notice and Retry, and a finished one the page hasn't read yet.
        if let transcript = transcripts[turn], let state = GuestKeptTurn.closed(transcript.state) {
            keep(GuestKeptTurn(open: open, reply: transcript.text, state: state, files: transcript.files, cards: transcript.cards))
        }
        persist()
    }

    private func keep(_ kept: GuestKeptTurn) {
        var all = (access.keptTurns ?? []).filter { $0.open.turn != kept.open.turn }
        all.append(kept)
        // Bounded: the newest 100 closed turns kept.
        access.keptTurns = Array(all.suffix(100))
    }

    /// The reply rows already attributed to a finished turn in this chat, by row id and owner.
    func usedReplies(chat: String?, bot: String) -> [Int: String] {
        guard let chat, chat != "new", let rows = access.usedReplyRows?["\(bot)\u{1F}\(chat)"] else { return [:] }
        var claims: [Int: String] = [:]
        for (row, turn) in rows {
            if let id = Int(row) { claims[id] = turn }
        }
        return claims
    }

    static let usedRepliesKept = 500

    /// Keep a consumed reply row across relaunches so one saved answer retires only once.
    func recordUsedReply(row: Int, chat: String?, bot: String, turn: String) {
        guard let chat, chat != "new" else { return }
        let key = "\(bot)\u{1F}\(chat)"
        var all = access.usedReplyRows ?? [:]
        var rows = all[key] ?? [:]
        guard rows[String(row)] == nil else { return }
        rows[String(row)] = turn
        // Bounded: the newest rows kept, far more than the closed turns kept that could claim one.
        if rows.count > Self.usedRepliesKept {
            let oldest = rows.keys.compactMap { Int($0) }.sorted().prefix(rows.count - Self.usedRepliesKept)
            for id in oldest { rows[String(id)] = nil }
        }
        all[key] = rows
        access.usedReplyRows = all
        persist()
    }

    /// The page holds this finished turn: it no longer needs keeping for a relaunch.
    func dropKept(_ turn: String) {
        guard let kept = access.keptTurns, kept.contains(where: { $0.open.turn == turn }) else { return }
        access.keptTurns = kept.filter { $0.open.turn != turn }
        sentTurns.removeValue(forKey: turn)
        transcripts.removeValue(forKey: turn)
        persist()
    }

    private func forget(turn: String) {
        transcripts.removeValue(forKey: turn)
        sentTurns.removeValue(forKey: turn)
        turnUploads.removeValue(forKey: turn)
        if let kept = access.keptTurns { access.keptTurns = kept.filter { $0.open.turn != turn } }
        closed(turn: turn)
    }

    /// A sync the owner refused. `unknown`: its send never reached the ledger, so it's sent again
    /// as the same turn (once; the ledger drops a repeat). `not_yours`: it can't be read any more.
    private func syncRefused(turn: String, code: String) {
        switch code {
        case "unknown":
            // Never under a later sharing of its bot than the one it was sent under: the guest can Retry it.
            guard let open = access.openTurns.first(where: { $0.turn == turn }), !resentUnknown.contains(turn),
                  open.share == share(of: open.bot) else {
                transcripts[turn]?.fail(code: "not_sent")
                closed(turn: turn)
                return
            }
            resentUnknown.insert(turn)
            Task { [weak self] in
                guard let self else { return }
                guard open.share == self.share(of: open.bot) else {
                    self.transcripts[turn]?.fail(code: "not_sent")
                    self.closed(turn: turn)
                    return
                }
                do {
                    let data = try await self.sendTurn(open)
                    self.accept(turn: turn, chat: data["chat"]?.string ?? open.chat)
                } catch let error as GuestRequestError where error.code == "call_ended" {
                    // A call's request goes only while that call is on: it won't run.
                    self.transcripts[turn]?.fail(code: error.code)
                    self.closed(turn: turn)
                } catch {}
            }
        case "not_yours", "revoked":
            transcripts[turn]?.fail(code: code)
            closed(turn: turn)
            refusedTurns.insert(turn)
        default:
            break  // unavailable: asked again on the next tick
        }
    }

    private func revokedNow() {
        guard !revoked else { return }
        revoked = true
        stop()
        let removed = store.remove(ownerInbox: access.ownerInbox, deviceID: access.deviceID)
        let current = store.access(ownerInbox: access.ownerInbox)
        if removed {
            if !leaving { announceRevokeOnce() }
            return
        }
        if let current, current.deviceID != access.deviceID { return }
        // The record still can't be removed: retry so the revocation lands and its notice shows.
        retryRemoval(announceRevoke: true)
    }

    @discardableResult
    private func persist() -> Bool {
        // A deferred Leave can remove this record before GuestApp's next refresh stops
        // the reader. Only a join may create a record or replace another device's sign-in.
        guard isLive, store.access(ownerInbox: access.ownerInbox)?.deviceID == access.deviceID else { return false }
        return store.save(access)
    }

    private static func date(_ value: GuestJSON?) -> Date {
        if let seconds = value?.int64 { return Date(timeIntervalSince1970: TimeInterval(seconds)) }
        if case .double(let seconds)? = value { return Date(timeIntervalSince1970: seconds) }
        return .distantPast
    }
}
