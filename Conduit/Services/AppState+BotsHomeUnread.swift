import Foundation

/// Which faces on Bots Home wear the gold unread dot (issue 4349): a bot
/// whose Bot Chat has a reply the user hasn't seen, and a
/// hosted group room with messages since the user last had it on screen.
/// The app icon's number counts the same ones (AppState+AppIconBadge), as
/// it counts what the Chats list's Unread shows.
///
/// A Bot Chat is read up to the moment it was last on screen or sent to
/// (`ChatReadLedger.botChatSeenTimes`, noted by `noteBotChatSeen`), against
/// the time of its newest activity the roster lists. A room is read up to
/// the newest event of its log shown (`ChatReadLedger.roomSeenSeqs`),
/// against the newest `groups.list` gives. A bot or room this device has
/// no watermark for yet is seeded as read, so a fresh install or this
/// update doesn't light up every face. What's read on the user's other
/// devices moves the same watermarks (AppState+BotsReadSync, issue 5584).
extension AppState {
    /// Whether `bot`'s Bot Chat has a reply the user hasn't seen. A bot of
    /// another combined dashboard is read from that dashboard's own read
    /// state, kept connected or as saved.
    func isBotChatUnread(_ bot: BotProfile, dashboardID: UUID? = nil) -> Bool {
        let far = dashboardID.flatMap { $0 == activeDashboardID ? nil : $0 }
        // A hidden bot's face (under Hidden) wears none, as the number leaves it out.
        guard !bot.isHiddenByMeta else { return false }
        guard let lastActive = Self.botChatActivity(bot) else { return false }
        let ids = botChatReadIDs(bot, dashboardID: far)
        guard !ids.isEmpty else { return false }
        if let shown = chatShownOnScreen, !shownChatIsCovered, farChatDashboardID == far, ids.contains(shown) {
            return false
        }
        guard let seenAt = botsHomeReadState(dashboardID: far).botChatSeenTime(for: ids) else { return false }
        return lastActive > seenAt + ChatReadState.activityClockSlack
    }

    /// Whether hosted room `room` has messages the user hasn't had on
    /// screen. A room someone else hosts (a copy) has no log of this
    /// dashboard's to read, and stays without a dot.
    func isGroupRoomUnread(_ room: GroupRoom) -> Bool {
        guard let latest = room.latestSeq else { return false }
        // Open here, not another dashboard's room of the same id.
        if roomShownOnScreen == room.roomID, farRoomRuntime == nil { return false }
        guard let seen = chatReadState.roomSeenSeq(room.roomID) else { return false }
        return latest > seen
    }

    /// Whether another combined dashboard's hosted room has messages the
    /// user hasn't had on screen, from that dashboard's own read state. Its
    /// copies of rooms someone else hosts wear none, as here.
    func isCombinedRoomUnread(_ tile: CombinedRoomTile) -> Bool {
        guard case .hosted(let room) = tile.kind, let latest = room.latestSeq else { return false }
        if tile.dashboardID == activeDashboardID { return isGroupRoomUnread(room) }
        if roomShownOnScreen == room.roomID, activeRoomSurface?.dashboardID == tile.dashboardID { return false }
        guard let seen = botsHomeReadState(dashboardID: tile.dashboardID).roomSeenSeq(room.roomID) else { return false }
        return latest > seen
    }

    /// The bots and rooms that wear a dot on Bots Home, for the app icon's
    /// number: each one's ids as its pushes name it (a Bot Chat's sessions,
    /// a room's `room:` id). A bot hidden from Bots Home's grid (Hidden)
    /// isn't counted, as the Chats list's leaving out isn't.
    func botsHomeUnreadChats() -> [[String]] {
        var chats: [[String]] = shownBotRoster
            .filter { !$0.isHiddenByMeta && isBotChatUnread($0) }
            .map { Array(botChatReadIDs($0, dashboardID: nil)).sorted() }
        chats += shownGroupRooms.filter { isGroupRoomUnread($0) }.map { ["room:\($0.roomID)"] }
        for (dashboardID, kept) in combinedDashboardBots where dashboardID != activeDashboardID {
            chats += kept.bots
                .filter { isBotChatUnread($0, dashboardID: dashboardID) }
                .map { Array(botChatReadIDs($0, dashboardID: dashboardID)).sorted() }
        }
        chats += otherCombinedDashboardsRoomTiles.filter { isCombinedRoomUnread($0) }.map { ["room:\($0.roomID)"] }
        return chats.filter { !$0.isEmpty }
    }

    /// Seeds a read watermark for each bot of the roster just read, and
    /// each room just listed, that has none yet: what they hold now counts
    /// as read, as a chat row seen for the first time does. `dashboardID`
    /// names another combined dashboard's roster, seeded in its own
    /// runtime's read state.
    func seedBotsHomeReadBaselines(bots: [BotProfile], rooms: [GroupRoom] = [], dashboardID: UUID? = nil) {
        if let dashboardID, dashboardID != activeDashboardID {
            guard let runtime = keptDashboardRuntimes[dashboardID]?.runtime else { return }
            act(onRuntime: runtime) { seedBotsHomeReadBaselines(bots: bots, rooms: rooms, dashboardID: nil) }
            return
        }
        let state = chatReadState
        var botSeeds: [(ids: Set<String>, at: Date)] = []
        for bot in bots {
            // A hidden bot wears no dot, and its mark would tell the badge
            // its delivered notifications were read.
            guard !bot.isHiddenByMeta, let lastActive = Self.botChatActivity(bot) else { continue }
            let ids = botChatReadIDs(bot, dashboardID: nil)
            guard !ids.isEmpty, state.botChatSeenTime(for: ids) == nil else { continue }
            // Both times are the host's: the clock slack the check allows
            // is taken back, so any newer reply reads unread.
            botSeeds.append((ids, Date(timeIntervalSince1970: lastActive - ChatReadState.activityClockSlack)))
        }
        let roomSeeds: [(String, Int)] = rooms.compactMap { room in
            guard let latest = room.latestSeq, state.roomSeenSeq(room.roomID) == nil else { return nil }
            return (room.roomID, latest)
        }
        guard !botSeeds.isEmpty || !roomSeeds.isEmpty else { return }
        updateChatReadState { state in
            for seed in botSeeds { state.markBotChatSeen(sessionIDs: seed.ids, at: seed.at) }
            for (roomID, seq) in roomSeeds { state.markRoomSeen(roomID: roomID, seq: seq) }
        }
    }

    /// The open hosted room on screen has been read up to the newest event
    /// its log shows.
    func noteShownRoomSeen() {
        guard let roomID = roomShownOnScreen, !shownChatIsCovered, activeRoomReplay.roomID == roomID else { return }
        // A log with a gap hasn't shown what the gap holds yet.
        guard !activeRoomReplay.hasGap else { return }
        let seq = max(activeRoomReplay.sinceSeq, activeRoomReplay.events.last?.seq ?? 0)
        guard seq > 0 else { return }
        // Another combined dashboard's room is read in its own ledger.
        let write = { [self] in
            guard isRoomReadNew(roomID, seq: seq) else { return }
            noteRoomRead(roomID, seq: seq)
        }
        if let runtime = roomRuntimeToEnter {
            act(onRuntime: runtime) { write() }
        } else { write() }
    }

    /// A chat changed on the host while Bots Home shows: the roster is read
    /// again, a burst of changes once, so a Bot Chat's new reply puts its
    /// dot on its face without leaving Bots Home.
    func scheduleBotsHomeRosterReread() {
        guard botsHomeShowing, isSceneActive, isConnected, botsHomeRosterReread == nil else { return }
        let runtime = shownRuntime
        botsHomeRosterReread = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard let self else { return }
            self.botsHomeRosterReread = nil
            guard !Task.isCancelled, self.botsHomeShowing, self.shownRuntime === runtime else { return }
            await self.refreshBotRoster()
        }
    }

    /// How often Bots Home reads what its dots need beyond the 12 s
    /// talking-rooms read, which only reads the rooms updated last.
    static let botsHomeUnreadEvery: TimeInterval = 60

    /// Once a minute, while Bots Home shows and, for its tab's dot
    /// (`runTabMarksPoll`), while it doesn't: the rooms listed again when
    /// the talking read isn't running or there are more than it reaches,
    /// so a quieter room's new messages still light its face, and the other combined
    /// dashboards' bots read again, as their chats' changes don't reread
    /// those rosters.
    func refreshBotsHomeUnreadIfDue(now: Date = Date()) async {
        guard isSceneActive, isConnected else { return }
        // Another dashboard on screen reads its own at once.
        if let at = botsHomeUnreadReadAt, botsHomeUnreadReadFor == dashboardIDOnScreen,
           now.timeIntervalSince(at) < Self.botsHomeUnreadEvery - 1 { return }
        botsHomeUnreadReadAt = now
        botsHomeUnreadReadFor = dashboardIDOnScreen
        // The own roster too: a change while Bots Home was hidden, one that
        // joined an older read, or a Hermes that sends no sessions.changed.
        // One that lists no bots isn't asked again for the tab's dot alone; its rooms
        // and the other dashboards' bots still are.
        if botsHomeShowing || botModePhase != .gatewayUnsupported { await refreshBotRoster() }
        // A first list that failed is asked for again too.
        if groupRoomsListed || groupChatPhase == .available,
           !groupRoomsListed || !botsHomeShowing || groupRooms.count > Self.talkingRoomsRead { await refreshGroupRooms() }
        if !combinedDashboardRooms.isEmpty { await readOtherCombinedDashboardsRooms() }
        if !combinedDashboardBots.isEmpty || keptDashboardRuntimes.keys.contains(where: { isInCombinedGroup($0) && $0 != activeDashboardID }) {
            await readOtherCombinedDashboardsBots(maxAge: Self.botsHomeUnreadEvery)
        }
        // After the lists: a bot or room first seen starts read, then takes
        // what the user read on their other devices (issue 5584).
        await syncBotsReadEverywhere()
    }

    /// A Bot Chat's newest activity, in seconds (a roster may list ms).
    static func botChatActivity(_ bot: BotProfile) -> TimeInterval? {
        guard let value = bot.canonicalSession?.lastActive, value > 0 else { return nil }
        return value > 10_000_000_000 ? value / 1000 : value
    }

    /// Every id `bot`'s Bot Chat goes by: the roster's canonical and live
    /// ids, the registry's, and the kept copy's, as the read ledger and its
    /// pushes name it.
    func botChatReadIDs(_ bot: BotProfile, dashboardID far: UUID?) -> Set<String> {
        var ids: Set<String> = []
        func add(_ raw: String?) {
            guard let id = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else { return }
            ids.insert(id)
        }
        add(bot.canonicalSession?.id)
        add(bot.canonicalSession?.resolvedID)
        let runtime = far.flatMap { keptDashboardRuntimes[$0]?.runtime }
        let registry = far == nil ? botChatSessionProfiles : runtime?.botChatSessionProfiles ?? [:]
        for (id, owner) in registry where Self.profilesMatch(owner, bot.name) { add(id) }
        if let dashboardID = far ?? activeDashboardID, let rpcBot = ChatResumeStore.rpcProfileName(bot.name) {
            let copies = far == nil ? keptBotChatCopies : runtime?.keptBotChatCopies ?? [:]
            if let kept = copies[Self.keptBotChatCopyKey(dashboardID: dashboardID, bot: rpcBot)] {
                kept.sessionIDs.forEach { add($0) }
            }
        }
        return ids
    }

    /// The read state a dashboard's Bots Home faces read: the one on
    /// screen's, or another combined dashboard's kept one, else as saved.
    private func botsHomeReadState(dashboardID far: UUID?) -> ChatReadState {
        guard let far else { return chatReadState }
        return keptDashboardRuntimes[far]?.runtime.chatReadState
            ?? ChatReadState(ledger: storedChatReadLedger(dashboardID: far))
    }
}
