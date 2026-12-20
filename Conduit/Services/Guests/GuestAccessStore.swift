import Combine
import Foundation

/// A bot an owner shares, as the guest sees it (`id` is its profile name).
struct GuestBot: Codable, Equatable, Hashable, Identifiable, Sendable {
    let id: String
    let name: String
    /// The bot's own picture, offered by the owner (stage 3); nil draws the starter face.
    var avatar: Avatar? = nil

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
        self.init(id: id, name: name, avatar: avatar)
    }

    init(id: String, name: String, avatar: Avatar? = nil) {
        self.id = id
        self.name = name
        self.avatar = avatar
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
    let exp: Int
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
              let exp = json["exp"]?.int, let rows = json["bots"]?.array else { return nil }
        let bots = rows.compactMap(GuestBot.init(json:))
        let ownerName = owner.trimmingCharacters(in: .whitespacesAndNewlines)
        return GuestInvite(owner: ownerName.isEmpty ? AppLocalization.string("Your host", table: .rooms) : ownerName, mailbox: mailbox, inbox: inbox, sign: sign,
                           seal: seal, invite: invite, token: token, secret: secret, exp: exp, bots: bots)
    }

    func isExpired(now: Date = Date()) -> Bool {
        TimeInterval(exp) <= now.timeIntervalSince1970
    }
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
    var cursor: Int
    var openTurns: [GuestOpenTurn]
    /// Closed turns kept across a relaunch until the page holds them (stage 2 leftovers).
    var keptTurns: [GuestKeptTurn]? = nil
    /// What the owner's plugin takes beyond text ("files", "push"), from the welcome and each bots reply.
    /// Nil on an owner whose plugin sends none (0.309 or older), or a record from before stage 3.
    var featureList: [String]? = nil
    /// The id this device's notifications pairing for this owner is minted under, made once.
    var pushDashboardID: UUID? = nil
    /// When the current notification pairing registration started; a crash before
    /// its key is saved leaves this set without a kid, protected only briefly.
    var pushStartedAt: Date? = nil
    /// The kid of this owner's notification key, while notifications are on.
    var pushKid: String? = nil
    /// Upload ids of accepted turns whose copies couldn't be deleted yet: never restore them as staged.
    var finishedUploads: [String]? = nil

    var features: Set<String> { Set(featureList ?? []) }
    var takesFiles: Bool { features.contains("files") }
    var takesPush: Bool { features.contains("push") }

    struct PendingJoin: Codable, Equatable, Sendable {
        let req: String
        let envelopeID: String
        let invite: String
        let secret: String
        let inviteToken: String
        let deviceName: String
        let exp: Int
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

    private let read: () -> KeychainHelper.GuestAccessRead
    private let write: (Data) -> Bool
    private let clear: () -> Bool
    private let defaults: UserDefaults
    /// Removals asked for while the record couldn't be read: applied once it reads again.
    private var pendingRemovals: [(ownerInbox: String, deviceID: String)] = []
    /// Notices owed for those removals, kept across a quit until the removal lands.
    private var pendingNotices: [GuestPendingRevocationNotice] = []
    private static let pendingRemovalsKey = "guest.pendingRemovals"
    private static let pendingNoticesKey = "guest.pendingRevocationNotices"

    private struct StoredRemoval: Codable, Equatable {
        let ownerInbox: String
        let deviceID: String
    }

    init(read: @escaping () -> KeychainHelper.GuestAccessRead = KeychainHelper.readGuestAccess,
         write: @escaping (Data) -> Bool = { KeychainHelper.saveGuestAccess($0) },
         clear: @escaping () -> Bool = KeychainHelper.clearGuestAccess,
         defaults: UserDefaults = .standard) {
        self.read = read
        self.write = write
        self.clear = clear
        self.defaults = defaults
        all = []
        unreadable = false
        loadPendingState()
        reload()
    }

    /// Re-reads the saved record and decodes it again: a join calls this first, so a transient
    /// read failure (a locked Keychain) heals on the next attempt without a reset. A failed
    /// read keeps the last readable records in memory while blocking writes until it recovers.
    func reload() {
        switch read() {
        case .empty:
            all = []
            unreadable = false
            if !pendingRemovals.isEmpty || !pendingNotices.isEmpty { finishRemovals(pendingRemovals) }
        case .unreadable:
            unreadable = true
        case .data(let data):
            if let decoded = try? JSONDecoder().decode([GuestAccess].self, from: data) {
                all = decoded
                unreadable = false
                applyPendingRemovals()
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
        guard !pendingRemovals.isEmpty else { return }
        let matching = pendingRemovals.filter { pending in
            all.contains { $0.ownerInbox == pending.ownerInbox && $0.deviceID == pending.deviceID }
        }
        guard !matching.isEmpty else {
            finishRemovals(pendingRemovals)
            return
        }
        let kept = all.filter { record in
            !pendingRemovals.contains { $0.ownerInbox == record.ownerInbox && $0.deviceID == record.deviceID }
        }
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
            finishRemovals(pendingRemovals)
        }
    }

    /// A queued removal landed (or its record is already gone): clear its
    /// obligation and release any stopped-sharing notice it was holding. A
    /// replacement sign-in for the same owner drops the old notice.
    private func finishRemovals(_ entries: [(ownerInbox: String, deviceID: String)]) {
        let done = Set(entries.map { Self.key($0.ownerInbox, $0.deviceID) })
        pendingRemovals.removeAll { done.contains(Self.key($0.ownerInbox, $0.deviceID)) }
        let matched = pendingNotices.filter { done.contains(Self.key($0.ownerInbox, $0.deviceID)) }
        pendingNotices.removeAll { done.contains(Self.key($0.ownerInbox, $0.deviceID)) }
        for notice in matched {
            if let current = all.first(where: { $0.ownerInbox == notice.ownerInbox }), current.deviceID != notice.deviceID { continue }
            landedRevocations.append(notice)
        }
        if !pendingNotices.isEmpty, all.isEmpty {
            landedRevocations.append(contentsOf: pendingNotices)
            pendingNotices.removeAll()
        }
        persistPendingState()
    }

    private static func key(_ ownerInbox: String, _ deviceID: String) -> String {
        ownerInbox + "|" + deviceID
    }

    /// Keeps a stopped-sharing notice with its queued removal so a quit before
    /// the Keychain heals doesn't lose it. The removal entry is kept too.
    func expectRevocationNotice(ownerInbox: String, deviceID: String, ownerName: String, bots: [GuestBot], pushKid: String?) {
        guard access(ownerInbox: ownerInbox)?.deviceID == deviceID else { return }
        if !pendingRemovals.contains(where: { $0.ownerInbox == ownerInbox && $0.deviceID == deviceID }) {
            pendingRemovals.append((ownerInbox, deviceID))
        }
        if !pendingNotices.contains(where: { $0.ownerInbox == ownerInbox && $0.deviceID == deviceID }) {
            pendingNotices.append(GuestPendingRevocationNotice(ownerInbox: ownerInbox, deviceID: deviceID, ownerName: ownerName,
                                                               bots: bots, pushKid: pushKid))
        }
        persistPendingState()
    }

    /// Notices whose record removal has landed since the last call.
    func takeLandedRevocations() -> [GuestPendingRevocationNotice] {
        let landed = landedRevocations
        landedRevocations = []
        return landed
    }

    private func clearPending(ownerInbox: String, deviceID: String) {
        pendingRemovals.removeAll { $0.ownerInbox == ownerInbox && $0.deviceID == deviceID }
        pendingNotices.removeAll { $0.ownerInbox == ownerInbox && $0.deviceID == deviceID }
        persistPendingState()
    }

    private func loadPendingState() {
        if let data = defaults.data(forKey: Self.pendingRemovalsKey),
           let rows = try? JSONDecoder().decode([StoredRemoval].self, from: data) {
            pendingRemovals = rows.map { (ownerInbox: $0.ownerInbox, deviceID: $0.deviceID) }
        }
        if let data = defaults.data(forKey: Self.pendingNoticesKey),
           let rows = try? JSONDecoder().decode([GuestPendingRevocationNotice].self, from: data) {
            pendingNotices = rows
        }
    }

    private func persistPendingState() {
        let removals = pendingRemovals.map { StoredRemoval(ownerInbox: $0.ownerInbox, deviceID: $0.deviceID) }
        if removals.isEmpty {
            defaults.removeObject(forKey: Self.pendingRemovalsKey)
        } else if let data = try? JSONEncoder().encode(removals) {
            defaults.set(data, forKey: Self.pendingRemovalsKey)
        }
        if pendingNotices.isEmpty {
            defaults.removeObject(forKey: Self.pendingNoticesKey)
        } else if let data = try? JSONEncoder().encode(pendingNotices) {
            defaults.set(data, forKey: Self.pendingNoticesKey)
        }
    }

    /// Explicit recovery for an unreadable record: clears it so a join can start again.
    /// Only the confirmed "Reset guest access" action (and tests) calls this.
    @discardableResult
    func resetUnreadable() -> Bool {
        guard unreadable, clear() else { return false }
        all = []
        unreadable = false
        pendingRemovals.removeAll()
        pendingNotices.removeAll()
        landedRevocations.removeAll()
        persistPendingState()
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
        if !pendingRemovals.contains(where: { $0.ownerInbox == ownerInbox && $0.deviceID == deviceID }) {
            pendingRemovals.append((ownerInbox, deviceID))
            persistPendingState()
        }
        return false
    }

    @discardableResult
    func wipeAll() -> Bool {
        guard !unreadable, clear() else { return false }
        all = []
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
