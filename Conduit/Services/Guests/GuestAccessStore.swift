import Combine
import CryptoKit
import Foundation

/// A bot an owner shares, as the guest sees it (`id` is its profile name).
struct GuestBot: Codable, Equatable, Hashable, Identifiable, Sendable {
    let id: String
    let name: String
    /// The bot's own picture, offered by the owner (stage 3); nil draws the starter face.
    var avatar: Avatar? = nil
    /// Takes Live calls, on its owner's OpenAI key; nil from an owner without them.
    var live: Bool? = nil

    struct Avatar: Codable, Equatable, Hashable, Sendable {
        let file: String
        /// Changes when the owner changes the picture, so a new one is fetched once.
        let revision: String
    }

    /// A row of the welcome's, an invite's or `guest.bots`' `bots`.
    init?(json row: GuestJSON) {
        guard let id = row["id"]?.string, let name = row["name"]?.string else { return nil }
        var avatar: Avatar?
        if let file = row["avatar"]?["file"]?.string, GuestFilesProtocol.isOfferID(file),
           let revision = row["avatar"]?["revision"]?.string, !revision.isEmpty, revision.count <= 128 {
            avatar = Avatar(file: file, revision: revision)
        }
        self.init(id: id, name: name, avatar: avatar, live: row["live"]?.bool == true ? true : nil)
    }

    /// The rows of an invite or a welcome a guest can use. One with no name,
    /// no id or a padded one, and a second with an id already there, is left
    /// out rather than ending a join that can't be tried again; `guest.bots`
    /// refuses the whole answer instead, keeping the saved list.
    static func usable(_ rows: [GuestJSON]) -> [GuestBot] {
        var ids = Set<String>()
        return rows.compactMap(GuestBot.init(json:)).filter { $0.isUsable && ids.insert($0.id).inserted }
    }

    /// IDs match grants verbatim: padding is refused, never trimmed into
    /// another grant. Desktop's `String.trim` also takes a byte-order mark.
    var isUsable: Bool {
        let padding = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}"))
        return !id.isEmpty && id == id.trimmingCharacters(in: padding) && !name.trimmingCharacters(in: padding).isEmpty
    }

    init(id: String, name: String, avatar: Avatar? = nil, live: Bool? = nil) {
        self.id = id
        self.name = name
        self.avatar = avatar
        self.live = live
    }
}

/// An invite an owner's Share with a guest made: `https://hermesconduit.app/join#`
/// (or the older `conduit://guest#`) and base64url JSON (hermes-conduit-notifier
/// guest_handlers.invite_link). The invite rides after `#`, which a browser never
/// sends to the site. Good for one join within 24 hours.
struct GuestInvite: Equatable, Sendable {
    static let prefix = "conduit://guest#"
    static let webPrefix = "https://hermesconduit.app/join#"
    static let prefixes = [webPrefix, prefix]
    static let maxLength = 4096

    let owner: String
    let mailbox: URL
    let inbox: String
    let sign: Data
    let seal: Data
    let invite: String
    let token: String
    let secret: String
    let exp: Int64
    let bots: [GuestBot]

    /// The invite inside pasted or scanned text, if there is one.
    static func parse(_ text: String) -> GuestInvite? {
        // The first good invite in the text, whichever spelling it uses: a
        // bare mention of the join page before it doesn't hide it.
        var starts: [Range<String.Index>] = []
        for prefix in prefixes {
            var from = text.startIndex
            while let found = text.range(of: prefix, options: .caseInsensitive, range: from..<text.endIndex) {
                starts.append(found)
                from = found.upperBound
            }
        }
        return starts.sorted { $0.lowerBound < $1.lowerBound }.lazy.compactMap { read(text[$0.upperBound...]) }.first
    }

    private static func read(_ rest: Substring) -> GuestInvite? {
        let payload = rest.prefix { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        guard !payload.isEmpty, payload.count <= maxLength, let data = Data(base64URL: String(payload)),
              let json = try? GuestJSON.parse(data), json["v"]?.int == 1 else { return nil }
        guard let owner = json["owner"]?.string, let mailboxText = json["mailbox"]?.string,
              let mailbox = URL(string: mailboxText), mailbox.scheme == "https", mailbox.host != nil,
              mailbox.user == nil, mailbox.password == nil, mailbox.path.isEmpty || mailbox.path == "/",
              mailbox.query == nil, mailbox.fragment == nil,
              let inbox = json["inbox"]?.string, RoomEnvelope.matches(inbox, "^[A-Za-z0-9_-]{43}$"),
              let signText = json["sign"]?.string, let sign = Data(base64URL: signText), sign.count == 32,
              RoomEnvelope.inboxID(sign) == inbox,
              let sealText = json["seal"]?.string, let seal = Data(base64URL: sealText), seal.count == 32,
              let invite = json["invite"]?.string, RoomEnvelope.matches(invite, "^[A-Za-z0-9_-]{1,45}$"),
              let token = json["token"]?.string, GuestMailbox.isToken(token),
              let secret = json["secret"]?.string, RoomEnvelope.matches(secret, "^[A-Za-z0-9_-]{16,128}$"),
              let exp = json["exp"]?.int64, let rows = json["bots"]?.array else { return nil }
        let bots = GuestBot.usable(rows)
        let ownerName = owner.trimmingCharacters(in: .whitespacesAndNewlines)
        return GuestInvite(owner: ownerName.isEmpty ? AppLocalization.string("Your host", table: .rooms) : ownerName, mailbox: mailbox, inbox: inbox, sign: sign,
                           seal: seal, invite: invite, token: token, secret: secret, exp: exp, bots: bots)
    }

    func isExpired(now: Date = Date()) -> Bool {
        TimeInterval(exp) <= now.timeIntervalSince1970
    }
}

/// The Live call and the handover a turn answers.
struct GuestLiveTurn: Codable, Equatable, Sendable {
    let call: String
    let delegation: String
}

/// A turn this device sent that hasn't closed yet, kept so a relaunch can
/// ask after it (sync) instead of sending it again.
struct GuestOpenTurn: Codable, Equatable, Sendable {
    let turn: String
    let chat: String
    let bot: String
    let text: String
    var lastContiguous: Int
    let sentAt: Date
    let retryOf: String?
    /// The uploads the send named, the same on a resend (stage 3).
    var files: [GuestUploadRef]? = nil
    var voice: GuestVoiceRef? = nil
    /// The owner took the turn (set at accept): its staged copies are done and never reload.
    var accepted: Bool? = nil
    var classic: String? = nil
    /// A resend stays that Live call's, so it never runs after it.
    var live: GuestLiveTurn? = nil
    /// Which sharing of its bot it was sent under (`GuestAccess.botShares`): never sent again under a later one.
    var share: String? = nil
    /// The guest pressed Stop, whether or not the owner heard: nothing on this device is read for it, a relaunch included.
    var stopped: Bool? = nil
}

/// A closed turn kept until the page holds it, so a relaunch still draws a failed or lost reply,
/// its notice and Retry (and a finished one the page hasn't read yet).
struct GuestKeptTurn: Codable, Equatable, Sendable {
    enum Closed: Codable, Equatable, Sendable {
        case done
        case failed(code: String, tools: [GuestTranscript.LostTool]?)
        case lost(tools: [GuestTranscript.LostTool])
    }

    let open: GuestOpenTurn
    let reply: String
    let state: Closed
    var files: [GuestFile] = []
    var cards: GuestCards? = nil

    /// The kept form of a transcript's closed state; nil while it isn't closed.
    static func closed(_ state: GuestTranscript.State) -> Closed? {
        switch state {
        case .done: return .done
        case .failed(let code, let tools): return .failed(code: code, tools: tools)
        case .lost(let tools): return .lost(tools: tools)
        case .arriving, .checking: return nil
        }
    }
}

/// What a guest can let a bot read on this device (stage 6).
enum GuestPhoneKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case calendar, reminders, location
    var id: String { rawValue }
}

/// What one bot may read on this device. All off until the guest turns one on, and kept here only:
/// the owner's Hermes is told with each message, and asks again for every read.
struct GuestPhoneChoices: Codable, Equatable, Sendable {
    /// The owner's marker of the grant these were chosen under. Taken back and shared again, replaced, or
    /// its chats made Shared or Private: another marker, and these count for nothing.
    let grant: String
    /// Which sharing of the bot (`GuestAccess.botShares`).
    let share: String?
    var kinds: [GuestPhoneKind] = []
    /// Location without asking each time.
    var alwaysLocation = false
    /// Chats others can see where the guest allowed a kind for the whole chat.
    var chats: [String: [GuestPhoneKind]] = [:]
}

/// A bot's ask to read this device (`guest.phone`).
struct GuestPhoneAsk: Equatable, Identifiable, Sendable {
    let id: String
    let turn: String
    let chat: String
    let bot: String
    let grant: String
    let kind: GuestPhoneKind
    /// Days here, both included (`2026-12-27`).
    let from: String?
    let to: String?
    /// Whether others can see the chat the answer lands in. Anything but a plain "private" counts as yes.
    let shared: Bool
    let until: Date

    init?(json body: GuestJSON) {
        guard let id = body["ask"]?.string, !id.isEmpty, let turn = body["turn"]?.string, let chat = body["chat"]?.string,
              let bot = body["bot"]?.string, let grant = body["grant"]?.string,
              let kind = body["kind"]?.string.flatMap(GuestPhoneKind.init(rawValue:)), let until = body["until"]?.int64 else { return nil }
        self.id = id
        self.turn = turn
        self.chat = chat
        self.bot = bot
        self.grant = grant
        self.kind = kind
        from = body["from"]?.string
        to = body["to"]?.string
        shared = body["audience"]?.string != "private"
        self.until = Date(timeIntervalSince1970: TimeInterval(until))
    }
}

/// Everything this device keeps for one owner who shares bots with it.
struct GuestAccess: Codable, Equatable, Identifiable, Sendable {
    /// The owner's guest inbox: one record per owner.
    var id: String { ownerInbox }
    let ownerInbox: String
    var ownerName: String
    let mailbox: URL
    let ownerSign: Data
    let ownerSeal: Data
    let keys: GuestKeys
    let deviceID: String
    let laneToken: String
    /// The join this record was made for, until its welcome arrives.
    var pendingJoin: PendingJoin?
    /// The token the owner gave this device to send with (from the welcome).
    var sendToken: String?
    var guestID: String?
    var guestName: String?
    var bots: [GuestBot]
    /// The inbox seq read through.
    var cursor: Int64
    var openTurns: [GuestOpenTurn]
    /// Closed turns kept across a relaunch until the page holds them (stage 2 leftovers).
    var keptTurns: [GuestKeptTurn]? = nil
    /// What the owner's plugin takes beyond text ("files", "push", "reminders", "phone"), from the welcome and each bots reply.
    /// Nil on an owner whose plugin sends none (0.309 or older), or a record from before stage 3.
    var featureList: [String]? = nil
    /// Arrived `guest.reminder` cards, newest first, until dismissed (stage 5). Nil on older records.
    var arrivedReminders: [GuestArrivedReminder]? = nil
    /// Envelope ids of arrived reminders already shown, newest last, so a redelivery never shows twice.
    var seenReminderIDs: [String]? = nil
    /// The id this device's notifications pairing for this owner is minted under, made once.
    var pushDashboardID: UUID? = nil
    /// When the current notification pairing registration started; a crash before
    /// its key is saved leaves this set without a kid, protected only briefly.
    var pushStartedAt: Date? = nil
    /// The kid of this owner's notification key, while notifications are on.
    var pushKid: String? = nil
    /// Upload ids of accepted turns whose copies couldn't be deleted yet: never restore them as staged.
    var finishedUploads: [String]? = nil
    /// Consumed assistant reply rows, by bot and chat, so one stored answer can never retire a
    /// second kept reply after a relaunch.
    var usedReplyRows: [String: [String: String]]? = nil
    /// Which sharing of a bot this is: an id made at the join and each time the owner shares one that
    /// wasn't on the list; none on a record from before this. What waits in a chat's box belongs to
    /// one sharing.
    var botShares: [String: String]? = nil
    /// What each bot may read on this device, by bot (stage 6). Nil until something is turned on.
    var phoneChoices: [String: GuestPhoneChoices]? = nil
    /// On this guest's iPhone, while their Apple Watch is on for this owner (GuestWatch): made anew each time.
    var watchEpoch: String? = nil

    var features: Set<String> { Set(featureList ?? []) }
    var takesFiles: Bool { features.contains("files") }
    var takesPush: Bool { features.contains("push") }
    var takesReminders: Bool { features.contains("reminders") }
    var takesPhone: Bool { features.contains("phone") }

    struct PendingJoin: Codable, Equatable, Sendable {
        let req: String
        let envelopeID: String
        let invite: String
        let secret: String
        let inviteToken: String
        let deviceName: String
        let exp: Int64
        /// Reserved before each automatic finish. Older records start with the full budget.
        var backgroundAttempts: Int? = nil
    }

    var isJoined: Bool { sendToken != nil && guestID != nil }
}

/// A stopped-sharing notice whose local record removal still has to land.
struct GuestPendingRevocationNotice: Codable, Equatable {
    let ownerInbox: String
    let deviceID: String
    let ownerName: String
    let bots: [GuestBot]
    let pushKid: String?
}

/// The Keychain record of every owner sharing with this device. One item,
/// readable after first unlock and never synced (KeychainHelper.guestAccessKey).
@MainActor
final class GuestAccessStore: ObservableObject {
    @Published private(set) var all: [GuestAccess]
    private(set) var landedRevocations: [GuestPendingRevocationNotice] = []
    /// The saved record exists but couldn't be read or decoded: it is never an
    /// empty list, and a save or removal leaves it alone rather than replacing it.
    private(set) var unreadable: Bool

    private let storage: KeychainHelper.GuestStorage
    private let read: () -> KeychainHelper.GuestAccessRead
    private let write: (Data) -> Bool
    private let clear: () -> Bool
    private let defaults: UserDefaults
    /// Only the app's live store owns durable pending removals/notices. Read-only
    /// stores (relay sweeps, key cleanup) must never apply or consume them.
    private let appliesPending: Bool
    /// Hashes of owner inbox + device id whose removals are queued: never owner names or bots.
    private var pendingRemovals: [String] = []
    /// Hashes of queued removals that also owe a stopped-sharing notice.
    private var pendingNoticeTokens: [String] = []
    static let pendingRemovalsKey = "guest.pendingRemovals"
    static let pendingNoticesKey = "guest.pendingRevocationNotices"
    /// Hashes of notices already shown, or dropped by a reset, that the Keychain wouldn't let go of:
    /// they're never shown again, and the next write that lands retires them.
    private var consumedNoticeTokens: [String] = []
    static let consumedNoticesKey = "guest.consumedRevocationNotices"

    private struct StoredRemoval: Codable, Equatable {
        let token: String
    }

    init(read: (() -> KeychainHelper.GuestAccessRead)? = nil,
         write: ((Data) -> Bool)? = nil, clear: (() -> Bool)? = nil,
         defaults: UserDefaults = .standard, appliesPending: Bool = true) {
        let storage = KeychainHelper.GuestStorage()
        self.storage = storage
        self.read = read ?? storage.readAccess
        self.write = write ?? storage.saveAccess
        self.clear = clear ?? storage.clearAccess
        self.defaults = defaults
        self.appliesPending = appliesPending
        all = []
        unreadable = false
        if appliesPending { loadPendingState() }
        reload()
    }

    /// Re-reads the saved record and decodes it again: a join calls this first, so a transient
    /// read failure (a locked Keychain) heals on the next attempt without a reset. A failed
    /// read keeps the last readable records in memory while blocking writes until it recovers.
    func reload() {
        // Before a queued removal lands: its notice joins the saved ones instead of replacing them.
        if appliesPending { mergeLandedNotices() }
        switch read() {
        case .empty:
            all = []
            unreadable = false
            if appliesPending, !pendingRemovals.isEmpty || !pendingNoticeTokens.isEmpty {
                finishRemovals(pendingRemovals, removed: [])
            }
        case .unreadable:
            unreadable = true
        case .data(let data):
            if let decoded = try? JSONDecoder().decode([GuestAccess].self, from: data) {
                all = decoded
                unreadable = false
                if appliesPending { applyPendingRemovals() }
            } else {
                unreadable = true
            }
        }
    }

    /// One reader per pending join. A card reopened during an automatic attempt
    /// must receive that attempt's welcome, not compete for and ack the same page.
    private var joinFlights: [String: Task<GuestAccess, Error>] = [:]

    func finishOnce(owner: String, req: String, operation: @escaping @MainActor () async throws -> GuestAccess) async throws -> GuestAccess {
        let key = owner + "|" + req
        if let flight = joinFlights[key] { return try await flight.value }
        try Task.checkCancellation()
        let flight = Task { try await operation() }
        joinFlights[key] = flight
        defer { joinFlights.removeValue(forKey: key) }
        return try await withTaskCancellationHandler {
            try await flight.value
        } onCancel: {
            flight.cancel()
        }
    }

    /// Applies removals queued while the record was unreadable, once it can be read and written again.
    private func applyPendingRemovals() {
        guard !pendingRemovals.isEmpty || !pendingNoticeTokens.isEmpty else { return }
        let pending = Set(pendingRemovals)
        let matching = all.filter { pending.contains(Self.token($0)) }
        guard !matching.isEmpty else {
            finishRemovals(pendingRemovals, removed: [])
            return
        }
        let removedTokens = matching.map(Self.token)
        let removedSet = Set(removedTokens)
        let kept = all.filter { !removedSet.contains(Self.token($0)) }
        let saved: Bool
        if kept.isEmpty {
            saved = clear()
        } else if let data = try? JSONEncoder().encode(kept) {
            saved = write(data)
        } else {
            saved = false
        }
        if saved {
            all = kept
            finishRemovals(removedTokens, removed: matching)
        }
    }

    /// A queued removal landed (or its record is already gone): clear its
    /// obligation and release any stopped-sharing notice it was holding, built
    /// from the record before it went. A replacement sign-in for the same owner
    /// drops the old notice.
    private func finishRemovals(_ tokens: [String], removed: [GuestAccess]) {
        let done = Set(tokens)
        pendingRemovals.removeAll { done.contains($0) }
        let owed = pendingNoticeTokens.filter { done.contains($0) }
        pendingNoticeTokens.removeAll { done.contains($0) }
        var landedNew = false
        for token in owed {
            guard let record = removed.first(where: { Self.token($0) == token }) else { continue }
            if let current = all.first(where: { $0.ownerInbox == record.ownerInbox }), current.deviceID != record.deviceID { continue }
            landedRevocations.append(GuestPendingRevocationNotice(ownerInbox: record.ownerInbox, deviceID: record.deviceID,
                                                                  ownerName: record.ownerName, bots: record.bots, pushKid: record.pushKid))
            landedNew = true
        }
        // With no record left there is nothing to show; don't keep a stale token forever.
        if !pendingNoticeTokens.isEmpty, all.isEmpty { pendingNoticeTokens.removeAll() }
        persistPendingState()
        if landedNew { persistLandedNotices() }
    }

    private static func token(_ access: GuestAccess) -> String {
        token(access.ownerInbox, access.deviceID)
    }

    private static func token(_ ownerInbox: String, _ deviceID: String) -> String {
        SHA256.hash(data: Data((ownerInbox + "\0" + deviceID).utf8))
            .map { String(format: "%02x", Int($0)) }.joined()
    }

    /// Keeps a stopped-sharing obligation with its queued removal so a quit before
    /// the Keychain heals doesn't lose it. Only hashes are persisted; names and bots
    /// come from the record when the removal actually lands.
    func expectRevocationNotice(ownerInbox: String, deviceID: String) {
        guard access(ownerInbox: ownerInbox)?.deviceID == deviceID else { return }
        let token = Self.token(ownerInbox, deviceID)
        if !pendingRemovals.contains(token) { pendingRemovals.append(token) }
        if !pendingNoticeTokens.contains(token) { pendingNoticeTokens.append(token) }
        persistPendingState()
    }

    /// Notices whose record removal has landed since the last call.
    func takeLandedRevocations() -> [GuestPendingRevocationNotice] {
        let landed = landedRevocations
        landedRevocations = []
        if !landed.isEmpty { persistLandedNotices(dropping: landed) }
        return landed
    }

    private func mergeLandedNotices() {
        let stored: [GuestPendingRevocationNotice]
        switch storage.readNotices() {
        case .empty: stored = []
        case .unreadable: return
        case .data(let data):
            guard let rows = try? JSONDecoder().decode([GuestPendingRevocationNotice].self, from: data) else { return }
            stored = rows
        }
        // Read once: nothing can be said of notices that can't be read, so none are written over either.
        let consumed = Set(consumedNoticeTokens)
        for notice in stored
        where !consumed.contains(Self.token(notice.ownerInbox, notice.deviceID)) && !landedRevocations.contains(notice) {
            landedRevocations.append(notice)
        }
        if !consumed.isEmpty { persistLandedNotices() }
    }

    /// Saves the notices still to show. `gone` are the ones just consumed: while the Keychain
    /// refuses to drop them, their hashes keep a relaunch from showing them again.
    private func persistLandedNotices(dropping gone: [GuestPendingRevocationNotice] = []) {
        guard appliesPending else { return }
        let saved: Bool
        if landedRevocations.isEmpty {
            saved = storage.clearNotices()
        } else if let data = try? JSONEncoder().encode(landedRevocations) {
            saved = storage.saveNotices(data)
        } else {
            saved = false
        }
        if saved {
            consumedNoticeTokens = []
        } else {
            for notice in gone {
                let token = Self.token(notice.ownerInbox, notice.deviceID)
                if !consumedNoticeTokens.contains(token) { consumedNoticeTokens.append(token) }
            }
        }
        persistTokens(consumedNoticeTokens, forKey: Self.consumedNoticesKey)
    }

    private func clearPending(ownerInbox: String, deviceID: String) {
        let token = Self.token(ownerInbox, deviceID)
        pendingRemovals.removeAll { $0 == token }
        pendingNoticeTokens.removeAll { $0 == token }
        persistPendingState()
    }

    private func clearAllPending() {
        pendingRemovals.removeAll()
        pendingNoticeTokens.removeAll()
        let gone = landedRevocations
        landedRevocations.removeAll()
        persistPendingState()
        persistLandedNotices(dropping: gone)
    }

    private static func decodeTokens(_ data: Data?) -> [String]? {
        guard let data, let rows = try? JSONDecoder().decode([StoredRemoval].self, from: data) else { return nil }
        return rows.map(\.token)
    }

    private func loadPendingState() {
        if let tokens = Self.decodeTokens(defaults.data(forKey: Self.pendingRemovalsKey)) {
            pendingRemovals = tokens
        }
        if let tokens = Self.decodeTokens(defaults.data(forKey: Self.pendingNoticesKey)) {
            pendingNoticeTokens = tokens
        }
        if let tokens = Self.decodeTokens(defaults.data(forKey: Self.consumedNoticesKey)) {
            consumedNoticeTokens = tokens
        }
    }

    private func persistPendingState() {
        persistTokens(pendingRemovals, forKey: Self.pendingRemovalsKey)
        persistTokens(pendingNoticeTokens, forKey: Self.pendingNoticesKey)
    }

    private func persistTokens(_ tokens: [String], forKey key: String) {
        if tokens.isEmpty {
            defaults.removeObject(forKey: key)
        } else if let data = try? JSONEncoder().encode(tokens.map { StoredRemoval(token: $0) }) {
            defaults.set(data, forKey: key)
        }
    }

    /// Test isolation: drop any durable pending state this suite left in a defaults store.
    nonisolated static func clearPersistedPendingState(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: "guest.pendingRemovals")
        defaults.removeObject(forKey: "guest.pendingRevocationNotices")
    }

    /// Explicit recovery for an unreadable record: clears it so a join can start again.
    /// Only the confirmed "Reset guest access" action (and tests) calls this.
    @discardableResult
    func resetUnreadable() -> Bool {
        guard unreadable, clear() else { return false }
        all = []
        unreadable = false
        clearAllPending()
        return true
    }

    /// Joined owners, the ones the guest app shows.
    var joined: [GuestAccess] { all.filter(\.isJoined) }

    func access(ownerInbox: String) -> GuestAccess? {
        all.first { $0.ownerInbox == ownerInbox }
    }

    @discardableResult
    func save(_ access: GuestAccess) -> Bool {
        var next = all
        if let index = next.firstIndex(where: { $0.ownerInbox == access.ownerInbox }) {
            next[index] = access
            // A concurrent foreground finish can save its older snapshot with an updated
            // cursor. Never refund automatic attempts, or carry them into a new request.
            if let previous = all[index].pendingJoin, let spent = previous.backgroundAttempts,
               let pending = access.pendingJoin, pending.req == previous.req,
               (pending.backgroundAttempts ?? 0) < spent {
                next[index].pendingJoin?.backgroundAttempts = spent
            }
        } else {
            next.append(access)
        }
        return persist(next)
    }

    /// Whether the record is gone (false when the Keychain refused the delete, or the store was unreadable).
    @discardableResult
    func remove(ownerInbox: String) -> Bool {
        persist(all.filter { $0.ownerInbox != ownerInbox })
    }

    /// Removes the owner's record only while it is still this sign-in (same device id): a late Leave or
    /// revoke from an old session can't delete a replacement join saved for the same owner. While the
    /// record can't be read the removal is queued and applied once it reads again (returns false now).
    @discardableResult
    func remove(ownerInbox: String, deviceID: String) -> Bool {
        guard access(ownerInbox: ownerInbox)?.deviceID == deviceID else { return false }
        let removed = unreadable ? false : remove(ownerInbox: ownerInbox)
        if removed {
            clearPending(ownerInbox: ownerInbox, deviceID: deviceID)
            return true
        }
        let token = Self.token(ownerInbox, deviceID)
        if !pendingRemovals.contains(token) {
            pendingRemovals.append(token)
            persistPendingState()
        }
        return false
    }

    @discardableResult
    func wipeAll() -> Bool {
        guard !unreadable, clear() else { return false }
        all = []
        clearAllPending()
        return true
    }

    @discardableResult
    private func persist(_ next: [GuestAccess]) -> Bool {
        guard !unreadable else { return false }
        if next.isEmpty {
            guard clear() else { return false }
            all = []
            return true
        }
        guard let data = try? JSONEncoder().encode(next), write(data) else { return false }
        all = next
        return true
    }
}
