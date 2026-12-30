import Foundation

/// Which conversations have activity the user hasn't seen yet (#454).
///
/// Two sources feed one answer, mirroring Hermes Desktop:
///
/// 1. Hermes' own read watermark (`sessions.last_read_at`), surfaced as the
///    `unread` flag on dashboard session rows. It is shared with Desktop:
///    Desktop's "Mark as unread" sets it, and opening a flagged chat on either
///    client clears it. Rows Hermes has never tracked report `unread: false`,
///    so reading one here writes the watermark (`readNeedsSharing`), and a
///    listing whose watermark covers a row's activity counts it read on this
///    device too: read on another device (issue 3492).
/// 2. A local seen watermark: the `message_count` this device last showed the
///    user for each conversation. It catches replies that landed while the
///    user was elsewhere even when Hermes isn't tracking the row. A row seen
///    for the first time is seeded as read, so a fresh install doesn't light
///    up every chat.
///
/// State is bucketed by profile and keyed by the conversation's DURABLE id
/// (the compression lineage root, same rule as pins), so compression's id
/// rotation keeps its read state.
struct ChatReadLedger: Codable, Equatable {
    /// profile → durable id → message count the user has seen.
    var seenCounts: [String: [String: Int]] = [:]
    /// profile → durable ids the user marked unread on this device.
    var markedUnread: [String: [String]] = [:]
    /// profile → durable id → when the user last had the chat on screen
    /// (seconds since 1970). With the host's time of the chat's newest row
    /// it shows, a count that grew only by hidden rows stays read (#3594).
    var seenTimes: [String: [String: TimeInterval]] = [:]
    /// Hidden Bot Chat session/durable id → when the user last viewed or
    /// replied in that Bot Chat (seconds since 1970). Bot Chats are born
    /// hidden (`hidden=1`) and omitted from `sessions`, so this watermark
    /// lets the app icon badge clear delivered Bot Chat notifications once
    /// opened or replied to (#4366).
    var botChatSeenTimes: [String: TimeInterval] = [:]
    /// Hosted group room id → the newest event of its log the user had on
    /// screen (`groups.log` seq), which a room's dot on Bots Home reads
    /// against its listed `latest_seq` (issue 4349). A room seen for the
    /// first time is seeded as read, as a chat row is.
    var roomSeenSeqs: [String: Int] = [:]
    /// Bot Chats and rooms read here that the host hasn't been told of yet
    /// (AppState+BotsReadSync, issue 5584): a bot's lowercased profile name
    /// → when it was read (seconds since 1970, this device's clock), and a
    /// room's id → the newest event read. What's only seeded isn't here.
    var unsentBotReads: [String: TimeInterval] = [:]
    var unsentRoomReads: [String: Int] = [:]

    /// Upper bound on remembered watermarks per profile. Past it, entries for
    /// conversations missing from the current listing are dropped; they
    /// reseed as read if they come back, which is the safe default.
    static let maxSeenCountsPerProfile = 2_000
}

extension ChatReadLedger {
    /// A ledger saved before a field existed reads it as empty.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        seenCounts = try container.decodeIfPresent([String: [String: Int]].self, forKey: .seenCounts) ?? [:]
        markedUnread = try container.decodeIfPresent([String: [String]].self, forKey: .markedUnread) ?? [:]
        seenTimes = try container.decodeIfPresent([String: [String: TimeInterval]].self, forKey: .seenTimes) ?? [:]
        botChatSeenTimes = try container.decodeIfPresent([String: TimeInterval].self, forKey: .botChatSeenTimes) ?? [:]
        roomSeenSeqs = try container.decodeIfPresent([String: Int].self, forKey: .roomSeenSeqs) ?? [:]
        unsentBotReads = try container.decodeIfPresent([String: TimeInterval].self, forKey: .unsentBotReads) ?? [:]
        unsentRoomReads = try container.decodeIfPresent([String: Int].self, forKey: .unsentRoomReads) ?? [:]
    }
}

struct ChatReadState: Equatable {
    /// A value Conduit just wrote to Hermes' read flag. A listing fetched
    /// before the write landed would otherwise repaint the old value.
    struct PendingServerValue: Equatable {
        var unread: Bool
        var writtenAt: Date
        /// Orders writes for one conversation: only the latest one's
        /// completion may change state.
        var generation: UInt64
        /// Hidden here without a write (`recordLocalRead`): Hermes still
        /// holds the old value, so an explicit read sends one.
        var localOnly = false
    }

    /// How long a written value outranks listings that disagree with it.
    static let pendingServerValueLifetime: TimeInterval = 30

    private(set) var ledger: ChatReadLedger
    /// "profile\u{1F}durable id" → value Conduit wrote to Hermes.
    private(set) var pendingServerValues: [String: PendingServerValue] = [:]
    /// Conversations the user had on screen, with when, whose listed count
    /// may predate what they saw (their own last turn, a reply that streamed
    /// in). Each listing until the moment lapses adopts its count as seen
    /// unless the row's activity is newer than that moment. It isn't spent on
    /// the first listing: one fetched before the turn was stored, or a local
    /// edit of the catalog, would use it up and leave the real count unread.
    private(set) var seenPendingRefresh: [String: Date] = [:]

    private var writeGeneration: UInt64 = 0
    /// "profile\u{1F}durable id" → when Conduit last wrote the flag, until a
    /// listing confirms it. Passive catch-up won't rewrite an unconfirmed
    /// value within `passiveRewriteInterval`, so a gateway that accepts the
    /// write but never stores it isn't asked on every listing.
    private(set) var lastWriteAttempts: [String: Date] = [:]
    static let passiveRewriteInterval: TimeInterval = 5 * 60
    /// A "seen" moment newer than this is left as is, so a chat sitting on
    /// screen doesn't republish state on every listing.
    static let seenRestampInterval: TimeInterval = 60

    /// How long a "seen while on screen" moment waits for a listing.
    static let seenPendingRefreshLifetime: TimeInterval = 10 * 60

    /// Slack for clock skew between this device and the Hermes host when
    /// comparing a row's activity with the moment the user looked at it.
    static let activityClockSlack: TimeInterval = 5

    /// A read Conduit shared with Hermes: when, and the row's activity then.
    struct SharedRead: Equatable {
        var activity: TimeInterval?
        var at: Date
        /// The write's generation, so a failure drops only its own record,
        /// even after a listing retired the pending value.
        var generation: UInt64
    }

    /// "profile\u{1F}durable id" → the last read Conduit wrote to Hermes for
    /// a row it doesn't flag (issue 3492). Runtime only.
    private(set) var sharedReads: [String: SharedRead] = [:]
    /// The least time between two shared reads of one chat, so a reply
    /// streaming into the chat on screen doesn't write on every listing.
    static let readShareInterval: TimeInterval = 15
    /// How many shared reads are remembered before old ones are dropped, and
    /// how long an old one is kept then.
    static let maxSharedReads = 2_000
    static let sharedReadLifetime: TimeInterval = 5 * 60

    /// profile → stored chat id → until when Hermes Desktop (or the web
    /// dashboard) on the host had the chat, in host time (notifier plugin
    /// 0.12+). Runtime only: the host keeps the record and is asked again.
    private(set) var desktopSeenThrough: [String: [String: TimeInterval]] = [:]

    /// What the host said about a chat's rows when the listing counted
    /// `count` of them: when the newest row the chat shows landed (host
    /// time), or nil when it shows none (notifier plugin 0.214+).
    struct LastVisible: Equatable {
        var count: Int
        var at: TimeInterval?
        /// The chat's listed activity when the host was asked: an answer holds
        /// only while both it and the count stand, so a count that falls and
        /// climbs back to the same number doesn't reuse it.
        var activity: TimeInterval? = nil

        /// A chat listed without an activity time has nothing to tell a fall
        /// and climb back from, so no answer holds for it.
        func answers(_ session: SessionSummary) -> Bool {
            session.lastActivityAt != nil && session.messageCount == count && session.lastActivityAt == activity
        }
    }

    /// profile → durable id → `LastVisible`. Runtime only: asked again for
    /// a chat whose count moves.
    private(set) var lastVisible: [String: [String: LastVisible]] = [:]
    /// profile → durable id → when the newest row the host last said the chat
    /// shows landed. Unlike `lastVisible` it outlives a moving count, so a
    /// chat with a turn running can still tell an earlier reply is unseen.
    private(set) var lastShownAt: [String: [String: TimeInterval]] = [:]
    /// profile → durable ids the host's last answer named as still running.
    private(set) var hostRunning: [String: Set<String>] = [:]
    /// profile → durable id → the activity of a chat last listed unread with
    /// no turn open in it (never read once listed without one), so a reply
    /// nobody has read stays unread as the next turn starts. Runtime only.
    private(set) var unreadBeforeTurn: [String: [String: TimeInterval]] = [:]
    /// profile → durable id → a chat's activity when it was first listed here
    /// and taken as read: where a chat never opened here counts as last seen.
    /// Runtime only.
    private(set) var firstListedAt: [String: [String: TimeInterval]] = [:]

    init(ledger: ChatReadLedger = ChatReadLedger()) {
        self.ledger = ledger
    }

    static func durableID(for session: SessionSummary) -> String {
        if let root = session.lineageRootId?.trimmingCharacters(in: .whitespacesAndNewlines), !root.isEmpty {
            return root
        }
        return session.id
    }

    private static func key(_ profile: String, _ durableID: String) -> String {
        "\(profile)\u{1F}\(durableID)"
    }

    // MARK: Reading

    /// Whether the row has something the user hasn't seen. While a turn runs
    /// in it (`turnRunning`), what that turn writes doesn't count yet: the
    /// count and Hermes' flag move with every progress note (#5359).
    func isUnread(_ session: SessionSummary, profile: String, turnRunning: Bool = false,
                  now: Date = Date()) -> Bool {
        if turnRunning { return isUnreadWhileRunning(session, profile: profile, now: now) }
        if locallyUnread(session, profile: profile) { return true }
        return serverUnread(session, profile: profile, now: now)
            && !desktopSawFlaggedActivity(session, profile: profile, now: now)
    }

    /// A mark, or a row the host has shown for the chat that nothing has
    /// seen: here, on another device (Hermes' watermark) or on Desktop. Until
    /// the host has answered for this turn, the chat also stays as unread as
    /// it was before it.
    private func isUnreadWhileRunning(_ session: SessionSummary, profile: String, now: Date) -> Bool {
        if isExplicitlyUnread(session, profile: profile, now: now) { return true }
        let id = Self.durableID(for: session)
        var seenAt = lastSeen(session, profile: profile) ?? 0
        if seenAt == 0 { seenAt = firstListedAt[profile]?[id] ?? 0 }
        let shownAt = lastShownAt[profile]?[id]
        if seenAt > 0, let shownAt, shownAt > seenAt + Self.activityClockSlack { return true }
        guard let before = unreadBeforeTurn[profile]?[id], before > seenAt + Self.activityClockSlack else { return false }
        guard isRunningAtHost(session, profile: profile) else { return true }
        // The host left this turn out of its answer. Where nothing says when
        // the chat was last seen, the reply is the row it still shows, not a
        // note of this turn that was listed before the turn was known.
        return seenAt == 0 && (shownAt ?? 0) >= before - Self.activityClockSlack
    }

    func isRunningAtHost(_ session: SessionSummary, profile: String) -> Bool {
        hostRunning[profile]?.contains(Self.durableID(for: session)) == true
    }

    /// Hermes' flag came from activity, not a mark, and Desktop had the chat
    /// when that activity landed. Desktop doesn't clear the flag for a reply
    /// it shows live, so its record answers for it. Both times are the host's.
    func desktopSawFlaggedActivity(_ session: SessionSummary, profile: String, now: Date = Date()) -> Bool {
        guard !isExplicitlyUnread(session, profile: profile, now: now),
              let seenThrough = desktopSeenTime(for: session, profile: profile),
              let activity = session.lastActivityAt else { return false }
        return activity <= seenThrough
    }

    /// Hermes' shared flag, with Conduit's own recent write taking precedence.
    func serverUnread(_ session: SessionSummary, profile: String, now: Date = Date()) -> Bool {
        let id = Self.durableID(for: session)
        if let pending = pendingServerValues[Self.key(profile, id)],
           now.timeIntervalSince(pending.writtenAt) < Self.pendingServerValueLifetime {
            return pending.unread
        }
        return session.isUnread == true
    }

    /// Whether reading the row here should write Hermes' read watermark, so
    /// the user's other devices and Desktop see it read too (issue 3492):
    /// Hermes flags it, or it has never been tracked (`last_read_at` NULL,
    /// which Hermes reports as read and no other device can follow). Not on
    /// a gateway without the flag, nor again for a read already shared
    /// through the row's latest activity or within `readShareInterval`. A
    /// read only hidden here (`recordLocalRead`) still goes to Hermes.
    func readNeedsSharing(_ session: SessionSummary, profile: String, now: Date = Date()) -> Bool {
        let key = Self.key(profile, Self.durableID(for: session))
        if let pending = pendingServerValues[key],
           now.timeIntervalSince(pending.writtenAt) < Self.pendingServerValueLifetime,
           !pending.localOnly {
            // A write on its way speaks for the row.
            return pending.unread
        }
        // Hermes' own flag: a read only hidden here still goes to Hermes.
        if session.isUnread == true { return true }
        guard session.isUnread == false else { return false }
        // Tracked: a watermark covers the activity, or Hermes would flag it.
        if let watermark = session.readWatermark, watermark > 0 { return false }
        guard let shared = sharedReads[key] else { return true }
        if now.timeIntervalSince(shared.at) < Self.readShareInterval { return false }
        guard let activity = session.lastActivityAt, let through = shared.activity else { return true }
        return activity > through
    }

    func isMarkedUnread(_ session: SessionSummary, profile: String) -> Bool {
        ledger.markedUnread[profile]?.contains(Self.durableID(for: session)) == true
    }

    /// Unread because someone chose it: marked on this device, a mark Conduit
    /// just wrote, or Hermes' explicit mark (`last_read_at` = 0, which is what
    /// "Mark as unread" stores). Organic unread, activity newer than a real
    /// watermark, is not a mark: looking at the chat clears it.
    func isExplicitlyUnread(_ session: SessionSummary, profile: String, now: Date = Date()) -> Bool {
        if isMarkedUnread(session, profile: profile) { return true }
        if let pending = pendingServerValues[Self.key(profile, Self.durableID(for: session))],
           now.timeIntervalSince(pending.writtenAt) < Self.pendingServerValueLifetime {
            return pending.unread
        }
        return session.isUnread == true && session.readWatermark == 0
    }

    func locallyUnread(_ session: SessionSummary, profile: String) -> Bool {
        let id = Self.durableID(for: session)
        if ledger.markedUnread[profile]?.contains(id) == true { return true }
        guard let count = session.messageCount,
              let seen = ledger.seenCounts[profile]?[id] else { return false }
        return count > seen && !onlyHiddenRowsSinceSeen(session, profile: profile)
    }

    /// Whether every row added since the user last had the chat is one the
    /// chat doesn't show: a workstream's wake, a silence marker, a
    /// background turn's tool rows, a compaction's summary (#3594). Needs
    /// the host's answer for the count listed now and the time it was seen.
    func onlyHiddenRowsSinceSeen(_ session: SessionSummary, profile: String) -> Bool {
        let id = Self.durableID(for: session)
        guard let entry = lastVisible[profile]?[id], entry.answers(session),
              let seenAt = ledger.seenTimes[profile]?[id] else { return false }
        guard let visibleAt = entry.at else { return true }
        return visibleAt <= seenAt + Self.activityClockSlack
    }

    /// Chats whose listed count is past what the user saw and that the host
    /// hasn't been asked about at this count: the ones `lastVisible` can
    /// keep read. Only those whose seen time is known. Also a chat the host
    /// last said was running, until it says otherwise, and a `working` chat
    /// Hermes flags, that was unread before its turn or that moved without
    /// ever being opened here, to learn whether an earlier reply in it is
    /// unseen.
    func needsLastVisible(_ sessions: [SessionSummary], profile: String,
                          working: Set<String> = []) -> [SessionSummary] {
        let due = sessions.filter { session in
            let id = Self.durableID(for: session)
            guard let count = session.messageCount, session.lastActivityAt != nil,
                  ledger.markedUnread[profile]?.contains(id) != true else { return false }
            if hostRunning[profile]?.contains(id) == true { return true }
            if working.contains(id), session.isUnread == true || unreadBeforeTurn[profile]?[id] != nil { return true }
            if working.contains(id), ledger.seenTimes[profile]?[id] == nil,
               let seen = ledger.seenCounts[profile]?[id], count > seen { return true }
            guard let seen = ledger.seenCounts[profile]?[id], count > seen,
                  ledger.seenTimes[profile]?[id] != nil else { return false }
            return lastVisible[profile]?[id]?.answers(session) != true
        }
        // Chats asked again only because they run go last, so a batch full of
        // them can't keep another chat from being asked about.
        let again = { (session: SessionSummary) in
            hostRunning[profile]?.contains(Self.durableID(for: session)) == true
        }
        return due.filter { !again($0) } + due.filter(again)
    }

    /// Folds in the host's answer (durable id → `LastVisible`). An answer for
    /// a chat in `running` isn't final: it isn't kept as a read, and the chat
    /// is asked about again.
    mutating func recordLastVisible(_ values: [String: LastVisible], profile: String,
                                    running: Set<String> = []) {
        var current = lastVisible[profile] ?? [:]
        var shown = lastShownAt[profile] ?? [:]
        var live = hostRunning[profile] ?? []
        for (id, value) in values {
            current[id] = running.contains(id) ? nil : value
            shown[id] = value.at
            if running.contains(id) { live.insert(id) } else { live.remove(id) }
        }
        if hostRunning[profile] ?? [] != live { hostRunning[profile] = live }
        if shown.count > ChatReadLedger.maxSeenCountsPerProfile {
            let listed = Set(ledger.seenCounts[profile]?.keys.map { $0 } ?? [])
            shown = shown.filter { listed.contains($0.key) }
        }
        if lastShownAt[profile] != shown { lastShownAt[profile] = shown }
        if current.count > ChatReadLedger.maxSeenCountsPerProfile {
            let listed = Set(ledger.seenCounts[profile]?.keys.map { $0 } ?? [])
            current = current.filter { listed.contains($0.key) }
        }
        if lastVisible[profile] != current { lastVisible[profile] = current }
    }

    /// The host didn't say whether these chats (durable ids) still run: the
    /// read failed or left them out. Only the live registry holds them now.
    mutating func forgetHostRunning(_ ids: Set<String>, profile: String) {
        guard let live = hostRunning[profile], !live.isDisjoint(with: ids) else { return }
        hostRunning[profile] = live.subtracting(ids)
    }

    /// The latest time Desktop had this conversation, under any of its ids.
    func desktopSeenTime(for session: SessionSummary, profile: String) -> TimeInterval? {
        guard let views = desktopSeenThrough[profile], !views.isEmpty else { return nil }
        let ids = [session.id, session.storedSessionId, session.lineageRootId].compactMap { $0 } + session.alternateIds
        return ids.compactMap { views[$0] }.max()
    }

    /// When the user last saw the chat, here, on another device (Hermes'
    /// watermark) or on Desktop: the replies since are the unread ones
    /// (issue 5670). Nil when nothing says.
    func lastSeen(_ session: SessionSummary, profile: String) -> TimeInterval? {
        let seenAt = max(ledger.seenTimes[profile]?[Self.durableID(for: session)] ?? 0, session.readWatermark ?? 0,
                         desktopSeenTime(for: session, profile: profile) ?? 0)
        return seenAt > 0 ? seenAt : nil
    }

    // MARK: Updating

    /// Folds a fresh listing in: seeds unknown rows as read, adopts counts for
    /// chats the user just had on screen, and retires pending server values
    /// the listing now confirms (or that have lapsed).
    ///
    /// Returns the durable ids of rows whose latest activity the user saw
    /// here (it landed before they left the chat). Hermes flags such a row
    /// unread on its own, since its activity postdates the read watermark
    /// written when the chat opened, so the caller clears that flag.
    ///
    /// `followsRewinds`: a listed count below the seen one lowers it (a
    /// rewind took rows back, issue 3629), so a reply that regrows it shows.
    /// Only where the host's last shown row can be asked for this profile:
    /// a listing that under-reported and recovers is told from a new reply
    /// by that answer alone, so without it the seen count stays put. Off
    /// unless the caller says so, so a new caller can't light false dots.
    ///
    /// `turnsOpen`: the durable ids with a turn running or waiting on the
    /// user, where a running turn's dot is held; nil where it isn't.
    @discardableResult
    mutating func observe(_ sessions: [SessionSummary], profile: String, followsRewinds: Bool = false,
                          turnsOpen: Set<String>? = nil, now: Date = Date()) -> Set<String> {
        var seenThrough = Set<String>()
        var counts = ledger.seenCounts[profile] ?? [:]
        var listed = Set<String>()
        for session in sessions {
            let id = Self.durableID(for: session)
            listed.insert(id)
            let key = Self.key(profile, id)
            if let count = session.messageCount {
                if counts[id] == nil {
                    counts[id] = count
                    firstListedAt[profile, default: [:]][id] = session.lastActivityAt
                } else if followsRewinds, let seen = counts[id], count < seen,
                          ledger.seenTimes[profile]?[id] != nil, session.lastActivityAt != nil {
                    // Rows left the chat (an undo, retry or edit rewinds it,
                    // issue 3629): the seen count follows it down, so a reply
                    // that brings the count back to where it was still shows.
                    // A listing that under-reported and recovers is kept read
                    // by the host's last shown row (`lastVisible`), which the
                    // seen time and the activity time let it ask for.
                    counts[id] = count
                }
                // Not an else: a rewind still owes Hermes the pending
                // acknowledgement below when its activity is old enough.
                if let seenAt = seenPendingRefresh[key] {
                    // Without a timestamp a newer reply can't be ruled out:
                    // leave it unread rather than swallow it.
                    let activityIsNewer = session.lastActivityAt.map {
                        $0 > seenAt.timeIntervalSince1970 + Self.activityClockSlack
                    } ?? true
                    if !activityIsNewer {
                        counts[id] = max(count, counts[id] ?? 0)
                        seenThrough.insert(id)
                    }
                }
                // Hermes' watermark covers the latest activity: the chat
                // was read through it here or on another device (issue 3492).
                if session.isUnread == false, let watermark = session.readWatermark, watermark > 0,
                   let activity = session.lastActivityAt, activity <= watermark {
                    counts[id] = max(count, counts[id] ?? 0)
                }
                // Only rows the chat doesn't show came in since it was seen.
                // Hermes flagged it for the same rows, so its flag is cleared
                // too (the caller), and the user's other devices read it.
                if onlyHiddenRowsSinceSeen(session, profile: profile) {
                    counts[id] = max(count, counts[id] ?? 0)
                    seenThrough.insert(id)
                } else if let entry = lastVisible[profile]?[id], !entry.answers(session) {
                    // The chat moved since the host answered: that answer is spent.
                    lastVisible[profile]?[id] = nil
                }
                // Desktop had the chat when its latest activity landed, so
                // everything in it was on a screen. Both times are the host's.
                if let seenThrough = desktopSeenTime(for: session, profile: profile),
                   let activity = session.lastActivityAt, activity <= seenThrough {
                    counts[id] = max(count, counts[id] ?? 0)
                }
            }
            if let pending = pendingServerValues[key], session.isUnread == pending.unread {
                // Hermes holds the value now. A confirmed mark no longer
                // needs its local stand-in, so reading the chat on Desktop
                // clears it here too.
                if pending.unread { clearMark(session, profile: profile) }
                pendingServerValues[key] = nil
                lastWriteAttempts[key] = nil
            }
        }
        pendingServerValues = pendingServerValues.filter {
            now.timeIntervalSince($0.value.writtenAt) < Self.pendingServerValueLifetime
        }
        seenPendingRefresh = seenPendingRefresh.filter {
            now.timeIntervalSince($0.value) < Self.seenPendingRefreshLifetime
        }
        lastWriteAttempts = lastWriteAttempts.filter {
            now.timeIntervalSince($0.value) < Self.passiveRewriteInterval
        }
        if sharedReads.count > Self.maxSharedReads {
            sharedReads = sharedReads.filter { now.timeIntervalSince($0.value.at) < Self.sharedReadLifetime }
        }
        if counts.count > ChatReadLedger.maxSeenCountsPerProfile {
            counts = counts.filter { listed.contains($0.key) }
        }
        if ledger.seenCounts[profile] != counts {
            ledger.seenCounts[profile] = counts
        }
        if let times = ledger.seenTimes[profile], times.count > counts.count {
            let kept = times.filter { counts[$0.key] != nil }
            if kept != times { ledger.seenTimes[profile] = kept }
        }
        if let first = firstListedAt[profile], first.count > counts.count {
            firstListedAt[profile] = first.filter { counts[$0.key] != nil }
        }
        if let turnsOpen { noteUnreadBeforeTurns(sessions, profile: profile, turnsOpen: turnsOpen, now: now) }
        return seenThrough
    }

    /// Remembers which chats are unread while no turn is open in them.
    private mutating func noteUnreadBeforeTurns(_ sessions: [SessionSummary], profile: String,
                                                turnsOpen: Set<String>, now: Date) {
        var before = unreadBeforeTurn[profile] ?? [:]
        for session in sessions {
            let id = Self.durableID(for: session)
            guard !turnsOpen.contains(id) else { continue }
            before[id] = isUnread(session, profile: profile, now: now) ? session.lastActivityAt ?? .infinity : nil
        }
        if before.count > ChatReadLedger.maxSeenCountsPerProfile {
            let listed = Set(sessions.map(Self.durableID(for:)))
            before = before.filter { listed.contains($0.key) }
        }
        if unreadBeforeTurn[profile] ?? [:] != before { unreadBeforeTurn[profile] = before }
    }

    /// The user is looking at this conversation: everything in it is seen,
    /// including whatever the next listing reports for it. `restamp` moves
    /// the seen moment to `date` even when it was set moments ago: leaving
    /// a chat after a turn finished in it counts that turn as seen.
    mutating func markSeen(_ session: SessionSummary, profile: String, at date: Date = Date(), restamp: Bool = false) {
        let id = Self.durableID(for: session)
        if let count = session.messageCount {
            let seen = max(count, ledger.seenCounts[profile]?[id] ?? 0)
            if ledger.seenCounts[profile]?[id] != seen {
                ledger.seenCounts[profile, default: [:]][id] = seen
            }
            // Whole seconds: a restamp within the same second doesn't rewrite the ledger.
            let seenAt = date.timeIntervalSince1970.rounded(.down)
            if ledger.seenTimes[profile]?[id] ?? -.infinity < seenAt {
                ledger.seenTimes[profile, default: [:]][id] = seenAt
            }
        }
        let key = Self.key(profile, id)
        if !restamp, let stamped = seenPendingRefresh[key], date.timeIntervalSince(stamped) < Self.seenRestampInterval {
            // Recent enough: keep the state unchanged.
        } else {
            seenPendingRefresh[key] = date
        }
        unreadBeforeTurn[profile]?[id] = nil
        clearMark(session, profile: profile)
    }

    /// Records that the user viewed or replied in a hidden Bot Chat under
    /// `sessionIDs` at `date`, so delivered notifications from before that
    /// moment clear from the app icon badge (#4366).
    mutating func markBotChatSeen(sessionIDs: some Sequence<String>, at date: Date = Date()) {
        let seenAt = date.timeIntervalSince1970
        for raw in sessionIDs {
            let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { continue }
            if ledger.botChatSeenTimes[id] ?? -.infinity < seenAt {
                ledger.botChatSeenTimes[id] = seenAt
            }
        }
        if ledger.botChatSeenTimes.count > ChatReadLedger.maxSeenCountsPerProfile {
            let newest = ledger.botChatSeenTimes.sorted { $0.value > $1.value }.prefix(ChatReadLedger.maxSeenCountsPerProfile)
            ledger.botChatSeenTimes = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
        }
    }

    /// The latest time this device saw or replied in a Bot Chat under any of
    /// `sessionIDs` (seconds since 1970).
    func botChatSeenTime(for sessionIDs: some Sequence<String>) -> TimeInterval? {
        sessionIDs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .compactMap { ledger.botChatSeenTimes[$0] }
            .max()
    }

    /// Keeps a Bot Chat's read for the user's other devices until it's sent.
    mutating func keepUnsentBotRead(_ bot: String, at date: Date) {
        let name = bot.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let at = date.timeIntervalSince1970
        guard !name.isEmpty, ledger.unsentBotReads[name] ?? -.infinity < at else { return }
        ledger.unsentBotReads[name] = at
    }

    /// Keeps a room's read for the user's other devices until it's sent.
    mutating func keepUnsentRoomRead(_ roomID: String, seq: Int) {
        let id = roomID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, seq >= 0, seq > ledger.unsentRoomReads[id] ?? Int.min else { return }
        ledger.unsentRoomReads[id] = seq
    }

    /// The host has these: one read again since they were sent still waits.
    mutating func settleUnsentReads(bots: [String: TimeInterval], rooms: [String: Int]) {
        for (name, at) in bots where ledger.unsentBotReads[name] ?? .infinity <= at { ledger.unsentBotReads[name] = nil }
        for (id, seq) in rooms where ledger.unsentRoomReads[id] ?? .max <= seq { ledger.unsentRoomReads[id] = nil }
    }

    /// Records that the user had hosted room `roomID`'s log on screen up to
    /// event `seq` (issue 4349). Only ever moves forward.
    mutating func markRoomSeen(roomID: String, seq: Int) {
        let id = roomID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, seq > ledger.roomSeenSeqs[id] ?? Int.min else { return }
        ledger.roomSeenSeqs[id] = seq
        if ledger.roomSeenSeqs.count > ChatReadLedger.maxSeenCountsPerProfile {
            let newest = ledger.roomSeenSeqs.sorted { $0.value > $1.value }.prefix(ChatReadLedger.maxSeenCountsPerProfile)
            ledger.roomSeenSeqs = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
        }
    }

    /// The newest event of room `roomID`'s log the user had on screen.
    func roomSeenSeq(_ roomID: String) -> Int? {
        ledger.roomSeenSeqs[roomID.trimmingCharacters(in: .whitespacesAndNewlines)]
    }

    mutating func markUnread(_ session: SessionSummary, profile: String) {
        let id = Self.durableID(for: session)
        seenPendingRefresh[Self.key(profile, id)] = nil
        if ledger.markedUnread[profile]?.contains(id) != true {
            ledger.markedUnread[profile, default: []].append(id)
        }
    }

    mutating func clearMark(_ session: SessionSummary, profile: String) {
        let id = Self.durableID(for: session)
        ledger.markedUnread[profile]?.removeAll { $0 == id }
        if ledger.markedUnread[profile]?.isEmpty == true {
            ledger.markedUnread[profile] = nil
        }
    }

    /// Records a write about to be sent and returns its generation.
    @discardableResult
    mutating func recordServerWrite(_ session: SessionSummary, profile: String, unread: Bool, at date: Date = Date()) -> UInt64 {
        writeGeneration &+= 1
        lastWriteAttempts[Self.key(profile, Self.durableID(for: session))] = date
        if !unread {
            sharedReads[Self.key(profile, Self.durableID(for: session))] = SharedRead(
                activity: session.lastActivityAt,
                at: date,
                generation: writeGeneration
            )
        }
        pendingServerValues[Self.key(profile, Self.durableID(for: session))] = PendingServerValue(
            unread: unread,
            writtenAt: date,
            generation: writeGeneration
        )
        return writeGeneration
    }

    /// The chat is on screen but its read write is held back: hide Hermes'
    /// stale flag locally for a while without sending anything.
    mutating func recordLocalRead(_ session: SessionSummary, profile: String, at date: Date = Date()) {
        writeGeneration &+= 1
        pendingServerValues[Self.key(profile, Self.durableID(for: session))] = PendingServerValue(
            unread: false,
            writtenAt: date,
            generation: writeGeneration,
            localOnly: true
        )
    }

    /// Whether passive catch-up may write the flag again for this row.
    func mayRewritePassively(_ session: SessionSummary, profile: String, now: Date = Date()) -> Bool {
        guard let last = lastWriteAttempts[Self.key(profile, Self.durableID(for: session))] else { return true }
        return now.timeIntervalSince(last) >= Self.passiveRewriteInterval
    }

    /// A write that failed no longer speaks for the row, unless a newer
    /// write has replaced it since.
    mutating func discardServerWrite(_ session: SessionSummary, profile: String, generation: UInt64) {
        let key = Self.key(profile, Self.durableID(for: session))
        // A listing may have retired the pending value already (an untracked
        // row reads `unread: false` either way): the shared read still goes.
        if sharedReads[key]?.generation == generation { sharedReads[key] = nil }
        guard pendingServerValues[key]?.generation == generation else { return }
        pendingServerValues[key] = nil
    }

    /// Folds in what the host reported Desktop had; the next listing
    /// applies it. Each chat keeps its latest time.
    mutating func recordDesktopViews(_ views: [String: TimeInterval], profile: String) {
        var current = desktopSeenThrough[profile] ?? [:]
        for (id, seenThrough) in views where seenThrough > (current[id] ?? -.infinity) {
            current[id] = seenThrough
        }
        if current.count > ChatReadLedger.maxSeenCountsPerProfile {
            let newest = current.sorted { $0.value > $1.value }.prefix(ChatReadLedger.maxSeenCountsPerProfile)
            current = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
        }
        if desktopSeenThrough[profile] != current {
            desktopSeenThrough[profile] = current
        }
    }

    /// Another host's Desktop record never applies to this one's chats.
    mutating func forgetDesktopViews() {
        if !desktopSeenThrough.isEmpty { desktopSeenThrough = [:] }
    }

    /// Forget a deleted conversation.
    mutating func forget(_ session: SessionSummary, profile: String) {
        let id = Self.durableID(for: session)
        let key = Self.key(profile, id)
        ledger.seenCounts[profile]?[id] = nil
        ledger.seenTimes[profile]?[id] = nil
        lastVisible[profile]?[id] = nil
        lastShownAt[profile]?[id] = nil
        hostRunning[profile]?.remove(id)
        unreadBeforeTurn[profile]?[id] = nil
        firstListedAt[profile]?[id] = nil
        clearMark(session, profile: profile)
        pendingServerValues[key] = nil
        seenPendingRefresh[key] = nil
        lastWriteAttempts[key] = nil
        sharedReads[key] = nil
        let ids = [session.id, session.storedSessionId, session.lineageRootId].compactMap { $0 } + session.alternateIds
        for id in ids where desktopSeenThrough[profile]?[id] != nil {
            desktopSeenThrough[profile]?[id] = nil
        }
    }
}
