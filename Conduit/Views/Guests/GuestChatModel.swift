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
import UniformTypeIdentifiers

@MainActor
final class GuestChatModel: ObservableObject {
    /// "Furina is taking a moment…" once a reply has said nothing for this long.
    static let momentAfter: TimeInterval = 4
    /// A chat others post in is read again this often while it's open.
    static let sharedRefreshEvery: TimeInterval = 30
    /// Page rows use the owner's clock and this device's turns its own: a copy this
    /// many seconds before or after a send still matches it.
    static let pageClockGrace: TimeInterval = 5
    /// Follow-up reads after a finished turn is kept because the page lacks its reply yet.
    static let replyRereadLimit = 5

    /// What one of this device's replies shows under the message.
    enum Reply: Equatable {
        case takingAMoment
        case arriving(text: String)
        case checking(text: String, canCheckAgain: Bool)
        case done(text: String, files: [GuestFile], cards: GuestCards?)
        /// It stopped short: "This reply didn't finish." and its tool lines, with Retry.
        case didntFinish(text: String, tools: [String])
        /// The owner refused it before it ran (busy, cap_reached, already_retried…).
        case refused(String)
        /// It never reached the owner's bot: its own words ("This message didn't reach the bot…") and Retry.
        case notSent(text: String)
    }

    /// One message this device sent here and its reply.
    struct Turn: Identifiable, Equatable {
        let id: String
        let text: String
        let sentAt: Date
        /// The files and voice message it sent.
        var files: [GuestUploadRef] = []
        var voice: GuestVoiceRef?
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
    /// The draft's files on their way to the owner (stage 3).
    let uploads: GuestUploads
    /// The owner's files and bot pictures, shared with the owner's other chats.
    let downloads: GuestDownloads?
    /// Told a new chat's id once the owner's Hermes has made it, also when its view has gone.
    var onNamed: ((String) -> Void)?
    @Published private(set) var chat: String? {
        didSet {
            if oldValue == nil || oldValue == "new", let chat, chat != "new" { onNamed?(chat) }
            guard oldValue != chat, oldValue != nil || classic || session.newChatHolders[place(nil)] == holder else { return }
            uploads.move(to: draftKey(chat))
            session.moveWords(from: place(oldValue), to: place(chat))
            if oldValue == nil, !classic { session.newChatHolders[place(nil)] = nil }
        }
    }
    /// Others can post here (the owner or another guest started it).
    var isShared: Bool { shared == true }
    /// nil: a notification opened it, and the owner's list hasn't said yet.
    @Published private(set) var shared: Bool?
    @Published private(set) var messages: [GuestMessage] = []
    @Published private(set) var earlier = Set<Int>()
    private var latestIDs = Set<Int>()
    /// Turns present when the newest page was last read: a turn sent since then
    /// can't be hidden by older matching text already on that page.
    private var pageTurns: Set<String> = []
    /// Established turn-to-row matches, kept while that row remains in messages
    /// even after it scrolls out of the newest page into expanded history.
    private var matchedRows: [String: Int] = [:]
    /// When each page row was first seen here, by this device's clock: a row already
    /// on screen before a turn was sent can't become that turn's copy on a refresh.
    private var firstSeen: [Int: Date] = [:]
    /// When each page row first arrived in a response, by this device's clock: a reply can
    /// arrive in a response to a read issued before the send; only its first arrival counts.
    private var firstReceived: [Int: Date] = [:]
    /// Rows first returned by a page read that straddled a send, with the turns whose send
    /// that read straddled: their owner timestamp can still be that turn's row, unlike a row
    /// already on screen before the send, and never another later send's row.
    private var straddledRows: [Int: Set<String>] = [:]
    /// Copies already matched to a turn, by row id: kept while the row or turn remains
    /// so a later match can never take a row another turn already owned.
    private var claimedRows: [Int: String] = [:]
    /// Assistant rows already attributed to a finished turn's reply: one assistant row
    /// never retires two answers, even after its turn leaves the kept list.
    private var claimedReplies: [Int: String] = [:]
    /// Finished turns superseded without the page holding a replied copy yet; their kept replies stay.
    private var awaitingReply: Set<String> = []
    /// Bounded automatic rereads while `awaitingReply` waits for the page's reply row.
    private var awaitingRetries: [String: Int] = [:]

    private struct PageCopy {
        let id: Int
        let key: String
        let voiceKey: String?
        let newest: Bool
        let at: Date
    }
    @Published private(set) var loadingPage = false
    @Published private(set) var notice: String? {
        didSet { if notice != nil { noticesGiven += 1 } }
    }
    /// Counts every notice, so the same one given again is brought into view again.
    @Published private(set) var noticesGiven = 0
    /// A send is waiting for the owner's accept: Send waits too.
    @Published private(set) var sending = false
    @Published var retryAsk: RetryAsk?
    /// The owner said this chat isn't this guest's (any more): the view closes it.
    @Published private(set) var closed = false

    private let now: () -> Date
    private var lastRefresh: Date?
    /// The newest page was read once. Until then a chat of one's own is tried again too, or it would stay empty.
    private var pageRead = false
    /// The question who started this chat, while it's out.
    private(set) var asking: Task<Void, Never>?
    /// The reminder for this chat the page was read after, and the one a read was last started for.
    private var lastReminderAt: Date?
    private var triedReminderAt: Date?
    /// The closed turns the page was last read with: one closing since reads the page again.
    private var readCloses: Set<String> = []
    private var watching: AnyCancellable?

    init(session: GuestSession, bot: GuestBot, chat: String?, isShared: Bool? = false, downloads: GuestDownloads? = nil,
         classic: Bool = false, draft: String? = nil, uploadsRoot: URL = GuestUploads.defaultRoot, now: @escaping () -> Date = Date.init) {
        self.session = session
        self.bot = bot
        self.downloads = downloads
        let newDraft = draft ?? (classic ? "call:" + UUID().uuidString : GuestUploads.draftKey(chat: nil, bot: bot.id))
        self.newDraft = newDraft
        self.apart = draft != nil || classic
        self.classic = classic
        self.share = session.share(of: bot.id)
        self.wasShared = session.access.bots.contains { $0.id == bot.id }
        self.uploads = session.uploads(root: uploadsRoot, draft: chat == nil ? newDraft : GuestUploads.draftKey(chat: chat, bot: bot.id),
                                       bot: bot.id, now: now)
        self.chat = chat
        self.shared = isShared
        self.now = now
        if chat == nil, !classic { session.newChatHolders[place(nil)] = holder }
        watching = session.objectWillChange.merge(with: uploads.objectWillChange).sink { [weak self] _ in self?.objectWillChange.send() }
    }

    /// A new chat's draft until it has its id. A call has one of its own: its first words name its
    /// chat, and must not take along what waits in the bot's new chat.
    private let newDraft: String
    private let classic: Bool
    /// A call, or another app's share, with a draft of its own: until it's named, only the turns sent here are its.
    private let apart: Bool
    private var startedHere: Set<String> = []
    private let holder = UUID()
    private let share: String?
    private let wasShared: Bool

    private func draftKey(_ chat: String?) -> String {
        chat == nil ? newDraft : GuestUploads.draftKey(chat: chat, bot: bot.id)
    }

    private func place(_ chat: String?) -> GuestSession.DraftPlace {
        .init(draft: draftKey(chat), bot: bot.id, share: share)
    }

    private func sentHere(including adopting: [String] = []) -> [GuestOpenTurn] {
        let sent = session.sentTurns(inChat: chat, bot: bot.id, including: adopting)
        return apart && (chat == nil || chat == "new") ? sent.filter { startedHere.contains($0.turn) } : sent
    }

    /// The owner stopped sharing this bot, or did and shared it again: nothing more goes from here.
    var sharingEnded: Bool {
        wasShared && (!session.access.bots.contains(where: { $0.id == bot.id }) || session.share(of: bot.id) != share)
    }

    /// A new chat no message has gone from.
    var neverSent: Bool { chat == nil && turns.isEmpty }

    /// The draft's files that no message sent from here names.
    private var unsentFiles: [String] {
        let going = Set(sentHere(including: newChatTurns).flatMap { (sent: GuestOpenTurn) -> [String] in
            (sent.files ?? []).map(\.upload) + (sent.voice.map { [$0.upload] } ?? [])
        })
        return uploads.items.map(\.id).filter { !going.contains($0) }
    }

    /// Something waits in this new chat that was never sent, also beside a message the owner
    /// hasn't confirmed.
    var hasUnsentDraft: Bool {
        chat == nil && (!unsentFiles.isEmpty || !unsent.isEmpty || !boxWords.isEmpty)
    }

    /// Thrown away: a photo or file still loading for it isn't kept once it arrives.
    private var discarded = false

    /// Throws away what was never sent: files, and words. Nothing more is taken for it.
    func discardDraft() {
        discarded = true
        clearDraft()
    }

    private func clearDraft() {
        uploads.finished(unsentFiles)
        takeUnsent()
        boxWords = ""
    }

    /// This chat's words that were refused and aren't back in the box, oldest first.
    var unsent: [String] { session.unsent[place(chat)] ?? [] }

    /// The box's words, for when this chat is opened again.
    var boxWords: String {
        get { session.boxWords[place(chat)] ?? "" }
        set { session.boxWords[place(chat)] = newValue.isEmpty ? nil : newValue }
    }

    /// The owner refused a send, or it couldn't go: its words wait for the box to take them.
    func keepUnsent(_ text: String) { session.keepUnsent(text, at: place(chat)) }

    @discardableResult
    func takeUnsent(newest: Bool = false) -> String? { session.takeUnsent(at: place(chat), newest: newest) }

    /// The +, the mic and file pastes: only for an owner whose plugin takes files.
    var takesFiles: Bool { session.access.takesFiles }

    var ownerName: String { session.access.ownerName }

    /// This device's turns in this chat, oldest first, from the session, so a chat opened again, or
    /// after a relaunch, still shows a reply that's running. A finished one the page now holds (or
    /// that is older than the page) is drawn from the page, once per copy of its words, and its copy
    /// is consumed; one sent in the page's newest second stays drawn until the page holds a copy;
    /// a running, failed or lost one stays, with its notice and Retry, and its message isn't drawn
    /// twice. A copy must be within the clock grace of the send and couldn't have been on screen
    /// before it was sent. A history read initiated before the send, or earlier pages bound to its
    /// cursor, never proves ownership on repeated reads whatever the owner clock; a fresh eligible
    /// own copy first seen on a post-send newest read can match. A straddled row reconciles only
    /// on a later post-send newest read, with the completed turn's nonempty exact reply first
    /// received at or after the send (even if the read began before it) on the newest page after
    /// that row, with no intervening user, gap, other matching reply or claimant; a distinct
    /// post-send row wins over it. A finished
    /// turn keeps its own page or retained copy at or before its send when any assistant row
    /// follows it (its reply still needs attribution to retire), and otherwise yields a page
    /// copy first seen after a later same-text send within its grace to that send. A turn
    /// prefers a copy outside that later send's span and not assignable to a later same-text turn,
    /// then the copy nearest its own clock. One assistant row never retires two answers. A finished
    /// turn without its attributed reply stays drawn with its kept reply (a superseded turn keeps
    /// it too, never taking a later copy's reply); the tick rereads a bounded number of times
    /// while waiting for that reply.
    var turns: [Turn] {
        let retried = Set(session.sentTurns.values.compactMap(\.retryOf))
        let rows = sentHere(including: newChatTurns)
        let live = Set(rows.map(\.turn))
        var copies = messages.compactMap { message -> PageCopy? in
            guard isOwnUserMessage(message) else { return nil }
            let files = message.files.map(\.name)
            return PageCopy(id: message.id, key: Self.pageKey(message.text, files: files),
                            voiceKey: message.text.hasPrefix("(Voice message") ? Self.filesKey(files) : nil,
                            newest: latestIDs.contains(message.id), at: message.at)
        }
        copies.sort { $0.at == $1.at ? $0.id < $1.id : $0.at < $1.at }
        let newestOnPage = messages.filter { latestIDs.contains($0.id) }.map(\.at).max() ?? .distantPast
        let newestSecond = Self.second(newestOnPage)
        func takeCopy(turn: String, key: String, voiceFiles: [String]?, sentAt: Date, older: Bool,
                      notAfter: Date? = nil, between: (older: Date, newer: Date)? = nil) -> PageCopy? {
            let sent = Self.second(sentAt)
            let grace = Int64(Self.pageClockGrace)
            let latest = min(sent + grace, notAfter.map { Self.second($0) } ?? sent + grace)
            func consume(newest: Bool, datedOnly: Bool, allowBetween: Bool) -> PageCopy? {
                guard let index = copies.firstIndex(where: { copy in
                    guard copy.newest == newest else { return false }
                    guard claimedRows[copy.id] == nil || claimedRows[copy.id] == turn else { return false }
                    let matches = copy.key == key || (voiceFiles != nil && copy.voiceKey == voiceFiles.map { Self.filesKey($0) })
                    guard matches else { return false }
                    if datedOnly, copy.at == .distantPast { return false }
                    // A dated row outside the grace window can't be this turn's message; a row first
                    // seen before the turn was sent was already on screen and can't be either.
                    if copy.at != .distantPast {
                        let at = Self.second(copy.at)
                        if at < sent - grace || at > latest { return false }
                        // Prefer a copy outside the window between an older same-text send and this one;
                        // a row in that window can still be this send's own row when the owner clock trails.
                        if let between, !allowBetween, copy.at > between.older, copy.at < between.newer { return false }
                    }
                    // A history read initiated before the send never proves ownership, whatever
                    // the owner clock; only a row first observed by a post-send read matches here.
                    // A straddled row reconciles only below, with a newly observed exact reply.
                    guard let seen = firstSeen[copy.id], seen >= sentAt else { return false }
                    return true
                }) else { return nil }
                return copies.remove(at: index)
            }
            func pass(allowBetween: Bool) -> PageCopy? {
                if older {
                    if let copy = consume(newest: false, datedOnly: false, allowBetween: allowBetween) { return copy }
                    return consume(newest: true, datedOnly: false, allowBetween: allowBetween)
                }
                if let copy = consume(newest: true, datedOnly: false, allowBetween: allowBetween) { return copy }
                return consume(newest: false, datedOnly: true, allowBetween: allowBetween)
            }
            return pass(allowBetween: false) ?? pass(allowBetween: true)
        }
        // Nearest later turn with the same words and files; a done turn whose old row is gone can be
        // superseded by that send when the page copy was first seen after it.
        var nextSame: [String: Date] = [:]
        var nextByKey: [String: Date] = [:]
        for sent in rows.reversed() {
            let files = (sent.files ?? []).map(\.name) + [sent.voice?.name].compactMap { $0 }
            let key = Self.pageKey(sent.text, files: files)
            if let next = nextByKey[key] { nextSame[sent.turn] = next }
            nextByKey[key] = sent.sentAt
        }
        var previousSame: [String: Date] = [:]
        var lastByKey: [String: Date] = [:]
        for sent in rows {
            let files = (sent.files ?? []).map(\.name) + [sent.voice?.name].compactMap { $0 }
            let key = Self.pageKey(sent.text, files: files)
            if let previous = lastByKey[key] { previousSame[sent.turn] = previous }
            lastByKey[key] = sent.sentAt
        }
        var awaiting = Set<String>()
        var replyClaims = claimedReplies
        for (row, owner) in session.usedReplies(chat: chat, bot: bot.id) where replyClaims[row] == nil {
            replyClaims[row] = owner
        }
        let result: [Turn] = rows.compactMap { sent in
            let turn = Turn(id: sent.turn, text: sent.text, sentAt: sent.sentAt, files: sent.files ?? [], voice: sent.voice,
                            retried: retried.contains(sent.turn))
            let pageMessages = messages
            let seenByRow = firstSeen
            let returnedByRow = firstReceived
            let latestSet = latestIDs
            let claimedByRow = claimedRows
            let gaps = earlier
            let files = (sent.files ?? []).map(\.name) + [sent.voice?.name].compactMap { $0 }
            let key = Self.pageKey(sent.text, files: files)
            let voiceFiles = sent.voice != nil ? files : nil
            let matchesCopy: (PageCopy) -> Bool = { copy in
                copy.key == key || (voiceFiles != nil && copy.voiceKey == voiceFiles.map { Self.filesKey($0) })
            }
            let sentSecond = Self.second(sent.sentAt)
            let older = sentSecond <= newestSecond
            let grace = Int64(Self.pageClockGrace)
            let finished: Bool
            if case .done = session.transcripts[sent.turn]?.state { finished = true } else { finished = false }
            let replyText = session.transcripts[sent.turn]?.text
            let replyFiles = Set(session.transcripts[sent.turn]?.files.map(\.offer) ?? [])
            func canUseReply(_ id: Int) -> Bool {
                guard let owner = replyClaims[id] else { return true }
                return owner == sent.turn
            }
            // A reply belongs to this row when no later user row comes before the next reply, or
            // when a later assistant row carries the kept reply's text (shared-chat interleaving).
            func normalReplyID(after copy: PageCopy) -> Int? {
                let later = pageMessages.filter { $0.id > copy.id }
                if let text = replyText, !text.isEmpty {
                    return later.first(where: { $0.role == "assistant" && !$0.truncated && $0.text == text && canUseReply($0.id) })?.id
                }
                // The owner offers a file under one id, so the same files name the reply
                // wherever it is, others' messages in between or not.
                if !replyFiles.isEmpty, let reply = later.first(where: {
                    $0.role == "assistant" && !$0.truncated && $0.text.isEmpty
                        && Set($0.files.map(\.offer)) == replyFiles && canUseReply($0.id)
                }) { return reply.id }
                if let reply = later.first(where: {
                    $0.role == "assistant" && !$0.truncated && canUseReply($0.id)
                }) {
                    // With no text to match, rows not loaded in between may hold the real reply.
                    let blocked = later.contains { $0.role == "user" && $0.id < reply.id }
                        || gaps.contains { $0 > copy.id && $0 <= reply.id }
                    if !blocked { return reply.id }
                }
                return nil
            }
            // A straddled row reconciles only with its completed turn's nonempty exact reply,
            // first received at or after the send on the newest page (even if that read began
            // before the send), with no intervening user or gap, no other matching reply, and no
            // prior claimant.
            func straddledReplyID(after copy: PageCopy, text: String) -> Int? {
                let later = pageMessages.filter { $0.id > copy.id }.sorted { $0.id < $1.id }
                let matching = later.filter { $0.role == "assistant" && !$0.truncated && $0.text == text }
                guard matching.count == 1, let row = matching.first else { return nil }
                if later.contains(where: { $0.role == "user" && $0.id < row.id }) { return nil }
                let beforeReply = later.filter { $0.id < row.id }
                if row.id - copy.id - 1 != beforeReply.count { return nil }
                guard latestSet.contains(row.id), canUseReply(row.id),
                      let received = returnedByRow[row.id], received >= sent.sentAt else { return nil }
                return row.id
            }
            // Its own page or retained copy at or before the send with any assistant row after it
            // (attributed or not) is kept for this turn even when a later same-text send exists;
            // otherwise a copy first seen after that later send is reserved for it.
            func reservesOwnCopy() -> Bool {
                for copy in copies {
                    guard matchesCopy(copy), copy.at != .distantPast,
                          claimedByRow[copy.id] == nil || claimedByRow[copy.id] == sent.turn,
                          let seen = seenByRow[copy.id], seen >= sent.sentAt else { continue }
                    let at = Self.second(copy.at)
                    guard at >= sentSecond - grace, at <= sentSecond else { continue }
                    if normalReplyID(after: copy) != nil
                        || pageMessages.contains(where: { $0.id > copy.id && $0.role == "assistant" }) {
                        return true
                    }
                }
                return false
            }
            var superseded = false
            if finished, matchedRows[sent.turn] == nil, let next = nextSame[sent.turn],
               next.timeIntervalSince(sent.sentAt) <= Self.pageClockGrace, !reservesOwnCopy() {
                for copy in copies where matchesCopy(copy) && copy.at != .distantPast &&
                    abs(copy.at.timeIntervalSince(next)) <= Self.pageClockGrace {
                    guard let seen = seenByRow[copy.id], seen >= next else { continue }
                    superseded = true
                }
            }
            if superseded {
                // A superseded finished turn keeps its reply drawn; one later copy never lends its
                // reply to retire this answer.
                awaiting.insert(sent.turn)
                var kept = turn
                kept.wordsOnPage = true
                return kept
            }
            var matched = false
            var matchedCopy: PageCopy?
            var matchedWithEvidence = false
            var hasStraddledCopy = false
            if let id = matchedRows[sent.turn], let index = copies.firstIndex(where: { $0.id == id }) {
                matchedCopy = copies[index]
                copies.remove(at: index)
                claimedRows[id] = sent.turn
                matched = true
            } else {
                matchedRows.removeValue(forKey: sent.turn)
                let between: (older: Date, newer: Date)? = previousSame[sent.turn].flatMap { previous -> (older: Date, newer: Date)? in
                    previous < sent.sentAt ? (older: previous, newer: sent.sentAt) : nil
                }
                // Among equally eligible copies, prefer one not assignable to a later same-text turn,
                // then the one nearest this send's own clock.
                let laterSend = nextSame[sent.turn]
                copies.sort { lhs, rhs in
                    func key(_ copy: PageCopy) -> (Int, TimeInterval) {
                        let later = copy.at != .distantPast && (laterSend.map {
                            abs(copy.at.timeIntervalSince($0)) <= Self.pageClockGrace
                        } ?? false)
                        let distance = copy.at == .distantPast ? TimeInterval.infinity : abs(copy.at.timeIntervalSince(sent.sentAt))
                        return (later ? 1 : 0, distance)
                    }
                    let left = key(lhs), right = key(rhs)
                    return left.0 != right.0 ? left.0 < right.0 : left.1 < right.1
                }
                // A done turn prefers retained rows first; a non-done turn does once it is no later than the page.
                if pageTurns.contains(sent.turn),
                   let copy = takeCopy(turn: sent.turn, key: key, voiceFiles: voiceFiles, sentAt: sent.sentAt,
                                       older: finished || older,
                                       notAfter: nil,
                                       between: between) {
                    matchedCopy = copy
                    matchedRows[sent.turn] = copy.id
                    claimedRows[copy.id] = sent.turn
                    matched = true
                }
                // A row straddled by the send is not proof by timestamp or repeated reads; it reconciles
                // only with its completed turn's nonempty exact reply newly received after the row with
                // no intervening user row or gap. A distinct post-send copy above wins over it.
                if !matched {
                    let straddledCopies = copies.enumerated().filter { pair in
                        let copy = pair.element
                        guard matchesCopy(copy), straddledRows[copy.id]?.contains(sent.turn) == true,
                              copy.at != .distantPast,
                              let seen = seenByRow[copy.id], seen < sent.sentAt,
                              claimedByRow[copy.id] == nil || claimedByRow[copy.id] == sent.turn else { return false }
                        let at = Self.second(copy.at)
                        return at >= sentSecond - grace && at <= sentSecond + grace
                    }
                    hasStraddledCopy = !straddledCopies.isEmpty
                    if pageTurns.contains(sent.turn), finished, let text = replyText, !text.isEmpty {
                        for candidate in straddledCopies {
                            if let reply = straddledReplyID(after: candidate.element, text: text) {
                                replyClaims[reply] = sent.turn
                                session.recordUsedReply(row: reply, chat: chat == "new" ? sent.chat : chat,
                                                        bot: bot.id, turn: sent.turn)
                                matchedCopy = candidate.element
                                copies.remove(at: candidate.offset)
                                matchedRows[sent.turn] = candidate.element.id
                                claimedRows[candidate.element.id] = sent.turn
                                matched = true
                                matchedWithEvidence = true
                                break
                            }
                        }
                    }
                }
            }
            // Only a reply that finished is left to the page: a running, failed or lost one keeps its reply,
            // notice and Retry, and draws its message only while the page doesn't hold it.
            guard finished else {
                var kept = turn
                kept.wordsOnPage = matched
                return kept
            }
            // A done turn stays drawn and keeps its reply until the page holds its answer; one
            // assistant row can retire only one completed answer. Only a finished turn whose row is
            // older than the page's grace window is left to paged history without its local reply.
            if matchedWithEvidence { return nil }
            if let copy = matchedCopy {
                if let reply = normalReplyID(after: copy) {
                    replyClaims[reply] = sent.turn
                    session.recordUsedReply(row: reply, chat: chat == "new" ? sent.chat : chat,
                                            bot: bot.id, turn: sent.turn)
                    return nil
                }
                awaiting.insert(sent.turn)
                var kept = turn
                kept.wordsOnPage = true
                return kept
            }
            if hasStraddledCopy {
                awaiting.insert(sent.turn)
                return turn
            }
            if sent.sentAt.timeIntervalSince1970 + Self.pageClockGrace < newestOnPage.timeIntervalSince1970 {
                return nil
            }
            return turn
        }
        matchedRows = matchedRows.filter { live.contains($0.key) }
        let rowIDs = Set(messages.map(\.id))
        claimedRows = claimedRows.filter { rowIDs.contains($0.key) || live.contains($0.value) }
        claimedReplies = replyClaims.filter { rowIDs.contains($0.key) }
        // One a page left out for now can come back while its turn still waits on it.
        straddledRows = straddledRows.filter { rowIDs.contains($0.key) || !$0.value.isDisjoint(with: live) }
        awaitingReply = awaiting
        var retries: [String: Int] = [:]
        for turn in awaiting { retries[turn] = awaitingRetries[turn] ?? Self.replyRereadLimit }
        awaitingRetries = retries
        return result
    }

    /// A page row that can match this guest's own turn: the owner's and another
    /// guest's words never hide it; older null-author rows stay eligible.
    private func isOwnUserMessage(_ message: GuestMessage) -> Bool {
        guard message.role == "user" else { return false }
        switch message.author {
        case nil: return true
        case .owner: return false
        case .guest(let id, _):
            guard let mine = session.access.guestID else { return false }
            return id == mine
        }
    }

    /// A user message as the page and this device's turn both have it: its words and its files'
    /// names, so a picture-only message matches its own turn (and isn't drawn twice).
    static func pageKey(_ text: String, files: [String]) -> String {
        ([text] + files.sorted()).joined(separator: "\u{1F}")
    }

    static func filesKey(_ files: [String]) -> String {
        files.sorted().joined(separator: "\u{1F}")
    }

    private var closedTurns: Set<String> {
        Set(sentHere().map(\.turn).filter { session.transcripts[$0]?.state.isClosed == true })
    }

    /// This device's turn still running here, the one Stop stops.
    var runningTurn: String? {
        turns.last { turn in
            guard let transcript = session.transcripts[turn.id] else { return false }
            return !transcript.state.isClosed
        }?.id
    }

    // MARK: - Reading

    /// True once the newest page was read and shown.
    @discardableResult
    func load() async -> Bool {
        guard !loadingPage, let chat, chat != "new" else { return false }
        loadingPage = true
        defer { loadingPage = false }
        var decremented = awaitingRetries
        for (turn, remaining) in awaitingRetries where remaining > 0 { decremented[turn] = remaining - 1 }
        awaitingRetries = decremented
        lastRefresh = now()
        let readAt = now()
        // Turns present when this read starts: a turn sent while it is in flight waits for the next read.
        let readTurns = Set(sentHere(including: newChatTurns).map(\.turn))
        readCloses = closedTurns
        do {
            let page = try await session.page(chat: chat)
            guard self.chat == chat, !Task.isCancelled else { return false }
            let receivedAt = now()
            let nowTurns = Set(sentHere(including: newChatTurns).map(\.turn))
            let straddledSends = nowTurns.subtracting(readTurns)
            merge(page, before: nil, seenAt: readAt, receivedAt: receivedAt, straddled: straddledSends)
            pageTurns = readTurns
            pageRead = true
            // Finished turns the page now holds needn't be kept for a relaunch; failed or lost ones stay for Retry.
            let shown = Set(turns.map(\.id))
            for sent in sentHere()
            where session.transcripts[sent.turn]?.state.isClosed == true && !shown.contains(sent.turn)
                && !awaitingReply.contains(sent.turn) {
                session.dropKept(sent.turn)
            }
            return true
        } catch let error as GuestRequestError {
            take(error)
        } catch {}
        return false
    }

    func loadEarlier(before cursor: Int? = nil) async {
        guard !loadingPage, let chat, let before = cursor ?? messages.first?.id, earlier.contains(before) else { return }
        loadingPage = true
        defer { loadingPage = false }
        let readAt = now()
        // Earlier rows existed by the time their cursor row was first seen, even if this read is later;
        // a straddled cursor keeps that provenance for its earlier rows.
        let seenAt = min(readAt, firstSeen[before] ?? readAt)
        let cursorStraddled = straddledRows[before] ?? []
        do {
            let page = try await session.page(chat: chat, before: before)
            guard self.chat == chat, earlier.contains(before), !Task.isCancelled else { return }
            merge(page, before: before, seenAt: seenAt, receivedAt: now(), straddled: cursorStraddled)
        } catch let error as GuestRequestError {
            if self.chat == chat, !Task.isCancelled { take(error) }
        } catch {}
    }

    /// Replace only the answered range. A disjoint refresh leaves a load button at
    /// the gap, not a jump in history or a discarded older page (desktop#2230).
    private func merge(_ page: GuestPage, before: Int?, seenAt: Date, receivedAt: Date, straddled: Set<String>) {
        var seen = Set<Int>()
        let incoming = page.messages.filter { row in
            if let before, row.id >= before { return false }
            return seen.insert(row.id).inserted
        }.sorted { $0.id < $1.id }
        let first = incoming.first?.id
        guard !page.more || first != nil else { return }
        for row in incoming where firstSeen[row.id] == nil {
            firstSeen[row.id] = seenAt
            firstReceived[row.id] = receivedAt
            if !straddled.isEmpty { straddledRows[row.id, default: []].formUnion(straddled) }
        }
        if before == nil { latestIDs = seen }
        let older = page.more ? messages.filter { $0.id < (first ?? Int.min) } : []
        let newer = before.map { cursor in messages.filter { $0.id >= cursor } } ?? []
        var gaps = earlier.intersection((older + newer).map(\.id))
        if let before { gaps.remove(before) }
        if page.more, let first, earlier.contains(first) || !messages.contains(where: { $0.id == first }) {
            // Adjacent integer IDs cannot hide an intervening message.
            if first == Int.min || older.last?.id != first - 1 { gaps.insert(first) }
        }
        messages = older + incoming + newer
        earlier = gaps
    }

    /// Asks the owner's list who started a chat a notification opened. Until it answers the chat claims neither, and
    /// is read again as a Shared one is, asking again with each read. On its own, one at a time: an owner who
    /// doesn't answer takes half a minute, and the chat's clock doesn't wait for that.
    func learnWhoStartedIt() {
        guard shared == nil, !closed, asking == nil, let chat, chat != "new" else { return }
        asking = Task { [weak self, session, bot] in
            let row = try? await session.chats(bot: bot.id).first(where: { $0.id == chat })
            guard let self else { return }
            self.asking = nil
            if let row, self.chat == chat { self.shared = !row.mine }
        }
    }

    /// The open chat's clock: a Shared chat is read again every 30 s.
    func shouldRefresh(at moment: Date) -> Bool {
        guard shared != false, let chat, chat != "new" else { return false }
        guard let lastRefresh else { return true }
        return moment.timeIntervalSince(lastRefresh) >= Self.sharedRefreshEvery
    }

    func tick() async {
        followLateAccept()
        // This chat closes with its bot's sharing, as on the desktop.
        if !closed, sharingEnded { closed = true }
        if !closed, session.refusedTurns.contains(where: { turn in
            session.isRefusedTurn(turn, inChat: chat, bot: bot.id) && (!apart || chat != nil || startedHere.contains(turn))
        }) { closed = true }
        // A reply that finished is read back from the page, so the chat shows what the owner keeps.
        var needsRead = shouldRefresh(at: now()) || !closedTurns.isSubset(of: readCloses) || awaitingRetries.values.contains(where: { $0 > 0 })
        if !closed, !pageRead, let lastRefresh, now().timeIntervalSince(lastRefresh) >= Self.sharedRefreshEvery { needsRead = true }
        // A reminder written here: read until a page that was asked for after it came is shown. One that failed waits a while.
        var reminder: Date?
        if !closed, !loadingPage, let chat, let came = session.reminderChatAt[chat], came != lastReminderAt,
           came != triedReminderAt || now().timeIntervalSince(lastRefresh ?? .distantPast) >= Self.sharedRefreshEvery {
            triedReminderAt = came
            reminder = came
            needsRead = true
        }
        if needsRead, await load(), let reminder { lastReminderAt = reminder }
        if needsRead { learnWhoStartedIt() }
        // A quiet reply turns into "taking a moment" with time alone, so the view is told to look again.
        if turns.contains(where: { session.transcripts[$0.id]?.state.isClosed != true }) { objectWillChange.send() }
    }

    // MARK: - Acting

    /// The host refused the turn, or its reply failed: the chat already says why.
    struct ClassicTurnFailed: Error {}

    /// Pin the exact turn before send can suspend. Page reconciliation may retire
    /// it before the accept arrives; never infer which reply to speak from a row.
    /// `onArrival` runs once, as the turn's end lands: this returns later, once the send has its receipt.
    func classicReply(_ words: String, marker: String, onArrival: @escaping @MainActor () -> Void = {}) async throws -> String {
        guard !sending, runningTurn == nil, !closed, session.isLive else { throw CancellationError() }
        let (replies, channel) = AsyncStream<GuestTranscript>.makeStream()
        var observer: AnyCancellable?
        var arrived = false
        defer { observer?.cancel(); channel.finish() }
        // Once submitted, the send owns its receipt even if hang-up cancels audio.
        let delivery = Task { @MainActor in
            await self.send(words, retryOf: nil, classic: marker) { [session = self.session] id in
                observer = session.$transcripts.sink { turns in
                    if let reply = turns[id], reply.state.isClosed, !arrived {
                        arrived = true
                        onArrival()
                        channel.yield(reply)
                        channel.finish()
                    }
                }
            }
        }
        guard await delivery.value != nil else { throw ClassicTurnFailed() }
        for await reply in replies {
            try Task.checkCancellation()
            guard session.isLive, !closed else { break }
            followLateAccept()
            switch reply.state {
            case .done: return reply.text
            case .failed(code: "stopped", tools: _): return "" // Stop skips readback, not a microphone error.
            default: throw ClassicTurnFailed()
            }
        }
        throw CancellationError()
    }

    /// What a Live call's voice handed over, as this guest's own turn. Its reply reaches the voice
    /// from the owner's Hermes; a refusal shows here, and is false.
    func liveRequest(_ words: String, marker: String, live: GuestLiveTurn) async -> Bool {
        guard !closed, session.isLive else { return false }
        // A late accept may have named the chat the call goes on in.
        followLateAccept()
        return await send(words, retryOf: nil, classic: marker, live: live) != nil
    }

    /// Sends; false when the owner refused it (its words show, and the view puts the text back in the box).
    @discardableResult
    func send(_ text: String) async -> Bool {
        // A voice message kept from a send that didn't go goes again as one, with its words.
        let voice = uploads.items.first(where: \.voice)
        return await send(text: text, uploads: uploads.items.filter { !$0.voice }.map(\.id),
                          voice: voice.map { (id: $0.id, name: $0.name, words: $0.words) })
    }

    /// Sends words with the draft's files, or a voice message: each file is stored with the owner
    /// first (resuming from what it holds), and the send goes only once all are. False when
    /// something was refused; the words and files stay to send again.
    @discardableResult
    func send(text: String, uploads ids: [String], voice: (id: String, name: String, words: String?)?) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !ids.isEmpty || voice != nil, !sending, runningTurn == nil else { return false }
        guard !uploads.items.contains(where: { ids.contains($0.id) && $0.state != .staged && $0.state != .stored
                                                && !Self.isFailed($0.state) }) else { return false }
        guard !ids.isEmpty || voice != nil else { return await send(trimmed, retryOf: nil) != nil }
        notice = nil
        sending = true
        let stored = await uploads.storeAll(ids + [voice?.id].compactMap { $0 })
        sending = false
        switch stored {
        case .failure(let error):
            notice = Self.fileRefusal(error, bot: bot.name)
            return false
        case .success(let refs):
            let files = Array(refs.prefix(ids.count))
            let voiceRef = voice.flatMap { voice in refs.last.map { GuestVoiceRef(upload: $0.upload, name: $0.name, words: voice.words) } }
            // Accept cleared the copies from the shared uploads; a send that stayed pending keeps them.
            guard (await send(trimmed, files: files, voice: voiceRef, retryOf: nil)) != nil else { return false }
            return true
        }
    }

    private static func isFailed(_ state: GuestUploadItem.State) -> Bool {
        if case .failed = state { return true }
        return false
    }

    /// The words for an upload that didn't go.
    static func fileRefusal(_ error: GuestUploadError, bot: String) -> String {
        switch error {
        case .tooLarge, .refused("too_large"):
            AppLocalization.string("This file is over 16 MB.", table: .rooms)
        case .tooMany:
            AppLocalization.string("You can send up to 10 files at a time.", table: .rooms)
        case .refused("upload_budget"):
            AppLocalization.string("You've sent a lot of files today. Try again tomorrow.", table: .rooms)
        case .refused("bad_upload"), .unreadable:
            AppLocalization.string("A file didn't arrive whole. Try sending it again.", table: .rooms)
        case .refused("upload_incomplete"):
            AppLocalization.string("A file is still on its way. Try again in a moment.", table: .rooms)
        case .refused(let code):
            refusal(code, bot: bot) ?? AppLocalization.string("Something went wrong. Try again.", table: .rooms)
        }
    }

    /// Picked, pasted or recorded: kept for the send, or why not.
    @discardableResult
    func stage(_ url: URL, name: String, voice: Bool = false, words: String? = nil) async -> GuestUploadItem? {
        // Left or revoked while a picker or the camera was open: its folder is gone and stays gone.
        guard session.isLive, !discarded else { return nil }
        do {
            notice = nil
            let item = try await uploads.stage(url, name: name, voice: voice, words: words)
            // Thrown away while it was copied.
            guard !discarded else {
                uploads.remove(item.id)
                return nil
            }
            return item
        } catch let error as GuestUploadError {
            notice = Self.fileRefusal(error, bot: bot.name)
        } catch {
            notice = Self.fileRefusal(.unreadable, bot: bot.name)
        }
        return nil
    }

    /// A paste or drop the box can't hold (`GuestSession.maxText`): on the draft as a text file
    /// where this owner takes a guest's files, by the same limits as a picked one; otherwise
    /// left out, and the notice says why.
    func takeLongPaste(_ text: String) -> LongPasteOutcome {
        guard session.isLive, !discarded else { return .refused }
        guard takesFiles else {
            notice = PastedText.noFilesMessage
            return .refused
        }
        do {
            try uploads.stagePaste(text)
            notice = nil
            return .attached
        } catch let error as GuestUploadError where error != .unreadable {
            notice = Self.fileRefusal(error, bot: bot.name)
        } catch {
            notice = PastedText.noFilesMessage
        }
        return .refused
    }

    /// Told as each message of this chat is saved to go, before it does.
    var onSend: (() -> Void)?

    /// Takes what another app shared: its files on the draft, by a picked file's limits, and its
    /// words back for the box. The notice says to read it over, or what was left out and why.
    func takeShared(files: [(url: URL?, name: String)], text: String) async -> String {
        // What an earlier opening of this same share left (a quit, a send that failed once closed).
        clearDraft()
        var left: [String] = []
        func leaveOut(_ why: String?) {
            if let why, !left.contains(why) { left.append(why) }
        }
        if !files.isEmpty, !takesFiles {
            leaveOut(String(format: AppLocalization.string("%@'s Hermes doesn't take files from guests, so they were left out.", table: .rooms), ownerName))
        } else {
            for file in files {
                guard let url = file.url else {
                    leaveOut(Self.fileRefusal(.unreadable, bot: bot.name))
                    continue
                }
                let jpeg = await Self.jpegCopy(of: url, name: file.name)
                let name = jpeg == nil ? file.name : (file.name as NSString).deletingPathExtension + ".jpg"
                if await stage(jpeg ?? url, name: name) == nil { leaveOut(notice) }
                if let jpeg { try? FileManager.default.removeItem(at: jpeg) }
            }
        }
        var words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // As the box measures it: longer than it takes goes as a file. An owner who takes none still gets
        // words that fit a message, though they're slow to draw (emoji count twice in the box).
        if words.utf16.count > GuestSession.maxText, takesFiles || words.unicodeScalars.count > GuestSession.maxText {
            if case .refused = takeLongPaste(words) { leaveOut(notice) }
            words = ""
        }
        notice = left.isEmpty ? AppLocalization.string("Shared from another app. Review it, then send it.") : left.joined(separator: "\n")
        return words
    }

    /// A JPEG of a picture the owner can't hand the model as it is; nil for any other file.
    private static func jpegCopy(of url: URL, name: String) async -> URL? {
        let ext = (name as NSString).pathExtension.lowercased()
        guard UTType(filenameExtension: ext)?.conforms(to: .image) == true, !GuestFilesProtocol.pictureExtensions.contains(ext) else { return nil }
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
        return await Task.detached(priority: .userInitiated) { AttachmentStaging.writeJPEG(from: url, to: copy) ? copy : nil }.value
    }

    func stop() async {
        guard let turn = runningTurn else { return }
        do {
            try await session.stopTurn(turn)
        } catch let error as GuestRequestError {
            take(error)
        } catch {}
    }

    /// True when the owner took the answer (the view then clears the typed text).
    @discardableResult
    func answer(prompt: String, choice: String) async -> Bool {
        guard let turn = turns.first(where: { session.transcripts[$0.id]?.prompts.contains { $0.id == prompt } == true }) else { return false }
        do {
            try await session.answer(turn: turn.id, prompt: prompt, choice: choice)
            return true
        } catch let error as GuestRequestError {
            take(error)
            return false
        } catch {
            return false
        }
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
        // The session sends the same files and recording again (the owner still holds them).
        await send(sent.text, retryOf: turn)
    }

    /// The whole second a date falls in. 64 bits: no page yet is `.distantPast`, which an older Apple Watch's
    /// 32-bit `Int` can't hold, and converting it there ends the app. The owner's Hermes names the page's times,
    /// so one no calendar has counts as the nearest end: past `Int64` it would end the app too.
    nonisolated static func second(_ date: Date) -> Int64 {
        Int64(min(max(date.timeIntervalSince1970, Date.distantPast.timeIntervalSince1970), Date.distantFuture.timeIntervalSince1970))
    }

    /// Whether a turn's words are to be drawn, with only these saved messages on screen: not when one of
    /// them is that turn's own.
    func drawsWords(_ turn: Turn, with shown: [GuestMessage]) -> Bool {
        guard turn.wordsOnPage else { return true }
        guard let row = matchedRows[turn.id] else { return !shown.contains { $0.role == "user" && $0.text == turn.text } }
        return !shown.contains { $0.id == row }
    }

    /// The dialog's Retry: the turn it asked about, taken as it was tapped, since the
    /// dialog clears its ask as it closes, before this runs.
    func confirmRetry(_ turn: String? = nil) async {
        // A request spoken on a call while it asked goes first: Retry is still there after it.
        guard let turn = turn ?? retryAsk?.turn, !sending, runningTurn == nil, !closed else { return }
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
            return .done(text: text, files: transcript.files, cards: transcript.cards)
        case .failed(let code, let tools):
            if code == "already_retried" { return .refused(AppLocalization.string("This reply was already retried.", table: .rooms)) }
            // not_sent never ran: its own "didn't reach the bot" words and Retry, not "This reply didn't finish."
            if code == "not_sent" { return .notSent(text: text) }
            if let words = Self.refusal(code, bot: bot.name),
               code == "not_yours" || code == "revoked" || ((tools ?? []).isEmpty && text.isEmpty) {
                return .refused(words)
            }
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

    /// An approval or question that waits in this chat. A call can only say so: it's answered on the screen.
    var waitingPrompt: GuestTranscript.Prompt? { turns.lazy.compactMap { self.openPrompt($0.id) }.first }

    static func offersAlways(_ prompt: GuestTranscript.Prompt) -> Bool {
        prompt.choices.contains("always")
    }

    static var didntFinish: String { AppLocalization.string("This reply didn't finish.", table: .rooms) }

    static var notSent: String { AppLocalization.string("This message didn't reach the bot. Retry to send it again.", table: .rooms) }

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
        case "call_ended":
            AppLocalization.string("The call ended before this could be sent, so it didn't run.", table: .rooms)
        case "not_sent":
            AppLocalization.string("This message didn't reach the bot. Retry to send it again.", table: .rooms)
        case "not_yours":
            AppLocalization.string("This chat isn't yours anymore.", table: .rooms)
        case "revoked":
            AppLocalization.string("You no longer have access to this chat.", table: .rooms)
        case "api_server_off", "api_key_refused":
            // The owner's Hermes answered: the bot just isn't set up for rooms (its API server), not a connection.
            String(format: AppLocalization.string(
                "%1$@ isn't set up for sharing yet. Ask whoever shared it to open Settings > Multiplayer, pick %2$@ and tap Set up.",
                table: .rooms), bot, bot)
        case "stale_bot":
            AppLocalization.string(
                "This bot is no longer available. Ask the owner to remove or replace it, or send you a fresh invite.",
                table: .rooms)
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

    /// A new chat's sends that stopped waiting for their accept: the chat they were sent to.
    /// A call's requests all go to one chat, so whichever of them is answered names it.
    private var newChatTurns: [String] = []

    /// A late accept named the new chat: this chat is that one from now on.
    private func followLateAccept() {
        guard chat == nil || chat == "new", let named = newChatTurns.lazy.compactMap({ self.session.chatOfTurn[$0] }).first(where: { $0 != "new" }) else { return }
        chat = named
        newChatTurns = []
    }

    /// The message shows at once (the session keeps it from the start); a refusal drops it.
    @discardableResult
    private func send(_ text: String, files: [GuestUploadRef] = [], voice: GuestVoiceRef? = nil, retryOf: String?,
                      classic: String? = nil, live: GuestLiveTurn? = nil, started: ((String) -> Void)? = nil) async -> (turn: String, accepted: Bool)? {
        notice = nil
        // Its files can take a while to go: the sharing they were for may be over by now.
        guard !sharingEnded else {
            closed = true
            return nil
        }
        sending = true
        defer { sending = false }
        // A call can ask again before its first request's answer: refused, it leaves that one to name the chat.
        let naming = newChatTurns
        let isLive = live != nil
        do {
            let sent = try await session.send(chat: chat ?? "new", bot: bot.id, text: text, files: files, voice: voice, retryOf: retryOf, classic: classic, live: live,
                                              onTurn: { [weak self] turn in
                started?(turn)
                self?.startedHere.insert(turn)
                self?.onSend?()
                // A new chat keeps drawing its turn while the accept names its chat: no blink between the two.
                if self?.chat == nil || self?.chat == "new" { self?.newChatTurns = isLive ? naming + [turn] : [turn] }
            })
            if sent.chat != "new" { chat = sent.chat } else { newChatTurns = isLive ? naming + [sent.turn] : [sent.turn] }
            return (sent.turn, sent.accepted)
        } catch let error as GuestRequestError {
            newChatTurns = naming
            take(error)
            return nil
        } catch {
            newChatTurns = naming
            return nil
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
