import Combine
import Foundation
import UserNotifications

/// The number on Conduit's app icon (issue 3458): the chats waiting on the
/// user, as AppIconBadge counts them. Counted again whenever the Chats
/// list, its read state, Needs you or the scene changes, and handed to the
/// Notification Service Extension (AppIconBadge.ledger), which counts each
/// push in while Conduit isn't running.
extension AppState {
    /// What moves the number: the list on screen and its read state, All's
    /// rows and whether All is on, every dashboard's waits, the other
    /// combined dashboards' chats, and what the list leaves out (the bots,
    /// the projects and whether Hermes has them, the scheduled runs, Filter ▸ Projects and
    /// Filter ▸ Sources, the pins that keep a chat in past them, and which
    /// chat is Pulse's).
    func appIconBadgeChanges() -> AnyCancellable {
        let runtime = $runtimeOnScreen
            .map { runtime in
                Publishers.CombineLatest4(runtime.$sessions, runtime.$chatReadState, runtime.$allProfilesCatalog, runtime.$allProfilesChatsSettings)
                    .map { _ in () }
            }
            .switchToLatest()
        // A turn starting or ending moves which chats read as unread.
        let turns = $runtimeOnScreen.map { $0.$liveSessionStatusIndex.removeDuplicates().map { _ in () } }
            .switchToLatest()
        let waits = Publishers.CombineLatest(needsYou.$items, needsYou.$otherDashboards).map { _ in () }
            .merge(with: turns)
        // Another combined dashboard's chats, read in place here (issue 3480),
        // and which of them is its Pulse's, which All leaves out.
        let far = $combinedDashboardChats.map { _ in () }.merge(with: $combinedDashboardPulse.map { _ in () },
                                                                $combinedDashboardBots.map { _ in () },
                                                                $combinedDashboardRooms.map { _ in () },
                                                                // Its workstreams, which its chats leave out.
                                                                $combinedDashboardBotWork.map { _ in () })
        // Bots Home's rooms, whose unread dots it counts (issue 4349).
        let rooms = $runtimeOnScreen.map { $0.$groupRooms.map { _ in () } }.switchToLatest()
        // Which chat is Pulse's, which the list leaves out: the feed's here
        // (a chat remembered across launches counts again from
        // `storePulseHomes`), and another dashboard's in `far`.
        let listed = shownBotRosterChanged.merge(with: shownBot.$projects.map { _ in () },
                                                 shownBot.$supportsProjects.map { _ in () },
                                                 $pinnedSessionIDs.map { _ in () },
                                                 pulseHomeChatIDValues.map { _ in () })
        // A write can come from any thread; read on the main one.
        let leftOut = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .map { _ in Self.appIconBadgeLeftOut() }
            .prepend(Self.appIconBadgeLeftOut())
            .removeDuplicates()
            .dropFirst()
            .map { _ in () }
        // The scheduled runs the list shows, whose read state leaves their
        // notifications out (issue 4703).
        let cron = $cronSessions.map { _ in () }
        return runtime.merge(with: waits, far, listed, leftOut, rooms, cron)
            .sink { [weak self] _ in self?.scheduleAppIconBadgeRefresh() }
    }

    /// Filter ▸ Projects' and Filter ▸ Sources' choices as stored, to see
    /// when one changes among the many writes to the defaults.
    private static func appIconBadgeLeftOut() -> [NSObject?] {
        [HiddenChatProjects.key, HiddenChatSources.key].map { UserDefaults.standard.object(forKey: $0) as? NSObject }
    }

    /// Counts again a moment from now: a burst of changes counts once.
    /// Detached, so a change made in another dashboard's scope (a far
    /// chat's) still counts the dashboard on screen's list.
    func scheduleAppIconBadgeRefresh() {
        appIconBadgeRefresh?.cancel()
        appIconBadgeRefresh = Task.detached { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            // The tabs' dots come from the same chats and waits (issue 5543).
            self?.refreshTabMarks()
            await self?.refreshAppIconBadge()
        }
    }

    /// Writes the ledger the extension counts from under a background task:
    /// the write holds a `flock` on a file in the App Group, and iOS kills an
    /// app suspended while it holds one (0xdead10cc, build 301). A task iOS
    /// refuses, or one that expires mid-write, leaves the old exposure for
    /// that write only; the lock wait is bounded at 100 ms.
    private func persistAppIconBadgeLedger(_ ledger: AppIconBadge.Ledger) async {
        let endBackground = BackgroundTaskHold.begin("conduit.appIconBadge.ledger")
        defer { endBackground() }
        await AppIconBadge.persistLedger(ledger)
    }

    func refreshAppIconBadge() async {
        let mode = AppIconBadge.mode
        let center = UNUserNotificationCenter.current()
        guard mode != .off else {
            await persistAppIconBadgeLedger(AppIconBadge.Ledger())
            await setAppIconBadge(0, center: center)
            return
        }
        // Permission given before Conduit asked for badges (a step timer's
        // card asked for alerts and sounds only) has no Badges switch in
        // iOS Settings: asking again adds it, with no prompt.
        let settings = await center.notificationSettings()
        guard !Task.isCancelled else { return }
        if settings.authorizationStatus == .authorized, settings.badgeSetting == .notSupported {
            _ = try? await center.requestAuthorization(options: [.alert, .badge, .sound])
        }
        let known = appIconBadgeKnownChats(mode: mode)
        let delivered = await center.deliveredNotifications()
        guard !Task.isCancelled else { return }
        let records = PushNotificationService.e2eKeyStore.records()
        let deliveredChats = delivered.compactMap { notification in
            AppIconBadge.chat(userInfo: notification.request.content.userInfo, mode: mode).map { (chat: $0, at: notification.date) }
        }
        var counted: [AppIconBadge.Chat] = []
        var cleared: [[String]] = []
        for notification in delivered {
            let userInfo = notification.request.content.userInfo
            guard let chat = AppIconBadge.chat(userInfo: userInfo, mode: mode) else { continue }
            counted.append(chat)
            if appIconBadgeKnowsDone(
                chat,
                target: PushNotificationService.readChatTarget(from: userInfo, records: records),
                deliveredAt: notification.date,
                newestDeliveredAt: AppIconBadge.newestDelivery(of: chat, in: deliveredChats)
            ) {
                cleared.append(chat.ids)
            }
        }
        await persistAppIconBadgeLedger(AppIconBadge.Ledger(known: known, cleared: cleared))
        await setAppIconBadge(
            AppIconBadge.count(known: known, delivered: counted, cleared: cleared,
                               pulseDue: AppIconBadge.pulseDue().values.reduce(0, +), mode: mode),
            center: center
        )
    }

    /// What a dashboard's Pulse feed says is urgent or due, for Urgent and
    /// due only (notifier issue 2086); nil from a plugin that doesn't say,
    /// or for one with no Pulse. One Hermes saved as two dashboards has one
    /// count.
    func notePulseDue(_ count: Int?, dashboardID: UUID?) {
        var changed = AppIconBadge.notePulseDue(count, dashboardID: dashboardID?.uuidString)
        if count != nil {
            for twin in combinedHermesTwins(of: dashboardID) {
                changed = AppIconBadge.notePulseDue(nil, dashboardID: twin.uuidString) || changed
            }
        }
        // Counted again under Urgent and due only even so: a push shown over
        // Conduit already noted its count, without moving the icon.
        if changed || (count != nil && AppIconBadge.mode == .urgent) { scheduleAppIconBadgeRefresh() }
    }

    /// Under Urgent and due only, reads Pulse's feed for its count on tabs
    /// that don't read it, and the other combined dashboards'.
    func readPulseDueForBadge() async {
        guard AppIconBadge.mode == .urgent else { return }
        if showsPulseScreen, !pulseFeedIsFresh(within: Self.combinedDashboardPulseMaxAge) { await refreshPulseFeed() }
        await readOtherCombinedDashboardsPulse()
    }

    private func setAppIconBadge(_ count: Int, center: UNUserNotificationCenter) async {
        guard count != appIconBadgeShown else { return }
        do {
            try await center.setBadgeCount(count)
            appIconBadgeShown = count
        } catch {
            appIconBadgeShown = nil
        }
    }

    /// The rows whose read state says a notification's chat was read: the
    /// dashboard on screen's, its scheduled runs' (the Chats list lists
    /// them too, issue 4703), and All's other profiles' when All is on (as
    /// `profilesWithUnread`). Only for leaving a notification out; what
    /// the number counts as unread is the list's Unread (`chatListUnreadRows`).
    private var appIconBadgeRows: [SessionSummary] {
        let others = isAllProfilesChatsOn && allProfilesCatalog.dashboardID == activeDashboardID
            ? allProfilesCatalog.sessions : []
        return sessions + cronSessions + others
    }

    private static func ids(_ session: SessionSummary) -> [String] {
        [session.id, session.storedSessionId, session.lineageRootId].compactMap { $0 }
    }

    /// What Needs you lists: this dashboard's waits and the other combined
    /// dashboards'.
    private var appIconBadgeWaits: [NeedsYouItem] {
        needsYou.everyItem
    }

    /// The chats this device knows wait on the user: what the Chats list's
    /// Unread lists and what wears the unread dot on Bots Home (under Unread
    /// chats alone), and what Needs you lists, and nothing else, so the
    /// number never counts a chat nothing shows (issue 4295): not a
    /// workstream's or a hidden bot's row, nor one Filter ▸ Projects or
    /// Sources leaves out. Bot Chats and rooms count once Bots Home shows
    /// them unread (issue 4349).
    /// `defaults` is the list's store (V2ShownUpdates' `.standard`), so the
    /// list and the number read the same Filter ▸ choices.
    func appIconBadgeKnownChats(mode: AppIconBadge.Mode, defaults: UserDefaults = .standard) -> [AppIconBadge.Chat] {
        var chats = appIconBadgeWaits.map { item in
            AppIconBadge.Chat(ids: item.sessionIDs + (item.roomID.map { ["room:\($0)"] } ?? []), waits: true)
        }
        if mode == .chats {
            chats += chatListUnreadRows(in: defaults).map { AppIconBadge.Chat(ids: Self.ids($0), waits: false) }
            // And what wears the unread dot on Bots Home: Bot Chats and
            // hosted rooms (issue 4349).
            chats += botsHomeUnreadChats().map { AppIconBadge.Chat(ids: $0, waits: false) }
        }
        return chats.filter { !$0.ids.isEmpty }
    }

    /// Whether a notification still in Notification Center is for a chat
    /// this device knows is read, or a wait it knows was answered: a chat
    /// read on another device keeps its notification here (only this
    /// device clears its own), and an answered wait's stays too.
    /// Hidden Bot Chat sessions (`hidden=1`) are excluded from `sessions` and
    /// `allProfilesCatalog.sessions`, so their completion is checked against
    /// bot roster / kept bot chats / the read ledger's Bot Chat seen watermarks
    /// (#4366).
    /// `newestDeliveredAt`: its chat's newest one's, as a Bot Chat or group
    /// chat done by one of its notifications is left out whole.
    func appIconBadgeKnowsDone(
        _ chat: AppIconBadge.Chat,
        target: ConduitNotificationTarget?,
        deliveredAt: Date? = nil,
        newestDeliveredAt: Date? = nil
    ) -> Bool {
        guard let target else { return false }
        let deliveredAt = newestDeliveredAt ?? deliveredAt
        let ownership = NotificationDashboardOwnership.resolve(
            targetDashboardID: target.dashboardID,
            hasMalformedDashboardID: target.hasMalformedDashboardID,
            activeDashboardID: activeDashboardID,
            savedDashboardIDs: savedDashboardRegistry.dashboards.map(\.id),
            targetGatewayID: target.relayGatewayID,
            activeDashboardGatewayIDs: activeDashboardRelayGatewayIDs
        )
        if chat.waits {
            // Answered: a dashboard whose waits were read names none for it.
            let read: Bool
            switch ownership {
            case .route: read = needsYou.dashboardID != nil && needsYou.dashboardID == activeDashboardID
            case .switchFirst(let dashboardID): read = needsYou.otherDashboards[dashboardID] != nil
            case .failClosed: read = false
            }
            return read && !appIconBadgeWaits.contains { chat.shares($0.sessionIDs) }
        }
        // Read: the list on screen has the chat, and it isn't unread; or another combined dashboard's list
        // has it read, as this phone reads its chats in place without switching (issue 3480). Hidden Bot
        // Chats aren't in those session lists, so check their roster/kept/read-ledger state too (#4366).
        // A dashboard this phone keeps no list of, and a push it can't place, stay counted.
        switch ownership {
        case .route:
            // Pulse's chat shows as its cards: a push with no end-to-end
            // encryption has no Pulse mark, so its chat says so.
            if showsPulseScreen, let home = pulseHomeChat, chat.shares([home]),
               target.profile.map({ profilesMatch($0, pulseHomeProfile) }) ?? true { return true }
            // A held dot isn't a read: its reply's notification stays.
            if AppIconBadge.isRead(chat, rows: appIconBadgeRows.map {
                (Self.ids($0), hasUnseenActivity($0))
            }) {
                return true
            }
            if appIconBadgeRoomIsRead(chat, rooms: groupRooms, askedAt: shownRuntime.groupRoomsAskedAt,
                                      readState: chatReadState, deliveredAt: deliveredAt) { return true }
            return appIconBadgeBotChatIsDone(
                chat,
                dashboardID: activeDashboardID,
                roster: botRoster,
                readState: chatReadState,
                registry: botChatSessionProfiles,
                keptCopies: keptBotChatCopies,
                shownOnScreen: farChatDashboardID == nil ? chatShownOnScreen : nil,
                deliveredAt: deliveredAt
            )
        case .switchFirst(let dashboardID):
            let farPulseProfile = combinedDashboardPulse[dashboardID]?.profile
                ?? pulseRememberedProfiles[dashboardID.uuidString] ?? Self.pulseDefaultProfile
            if chat.shares(Array(farPulseHomes(in: dashboardID))),
               target.profile.map({ profilesMatch($0, farPulseProfile) }) ?? true { return true }
            let farRows = (combinedDashboardChats[dashboardID]?.sessions ?? []).map {
                (Self.ids($0), isFarSessionUnread($0, in: dashboardID))
            }
            if AppIconBadge.isRead(chat, rows: farRows) {
                return true
            }
            let farRuntime = keptDashboardRuntimes[dashboardID]?.runtime
            let farReadState = farRuntime?.chatReadState ?? ChatReadState(ledger: storedChatReadLedger(dashboardID: dashboardID))
            let farRooms = combinedDashboardRooms[dashboardID]
            if appIconBadgeRoomIsRead(chat, rooms: farRooms?.rooms ?? [], askedAt: farRooms?.roomsAskedAt,
                                      readState: farReadState, deliveredAt: deliveredAt) { return true }
            return appIconBadgeBotChatIsDone(
                chat,
                dashboardID: dashboardID,
                roster: farBotRoster(in: dashboardID),
                readState: farReadState,
                registry: farRuntime?.botChatSessionProfiles ?? [:],
                keptCopies: farRuntime?.keptBotChatCopies ?? [:],
                shownOnScreen: farChatDashboardID == dashboardID ? chatShownOnScreen : nil,
                deliveredAt: deliveredAt
            )
        case .failClosed:
            return false
        }
    }

    /// Whether a delivered notification is a group chat's that has been read
    /// up to its newest message, on another device perhaps (issue 5584). Only
    /// by a list asked for since: an older one hasn't its message.
    private func appIconBadgeRoomIsRead(
        _ chat: AppIconBadge.Chat, rooms: [GroupRoom], askedAt: Date?, readState: ChatReadState, deliveredAt: Date?
    ) -> Bool {
        guard let askedAt, let deliveredAt, deliveredAt < askedAt else { return false }
        let its = rooms.filter { chat.shares(["room:\($0.roomID)"]) }
        return !its.isEmpty && its.allSatisfy { room in
            guard let latest = room.latestSeq, let seen = readState.roomSeenSeq(room.roomID) else { return false }
            return latest <= seen
        }
    }

    /// Evaluates whether a delivered notification for a hidden Bot Chat is
    /// known to have been seen or replied to on this device (#4366).
    private func appIconBadgeBotChatIsDone(
        _ chat: AppIconBadge.Chat,
        dashboardID: UUID?,
        roster: [BotProfile],
        readState: ChatReadState,
        registry: [String: String],
        keptCopies: [String: KeptBotChatCopy],
        shownOnScreen: String?,
        deliveredAt: Date?
    ) -> Bool {
        struct BotGroup {
            var ids: Set<String> = []
            var lastActive: TimeInterval?
        }
        var groups: [String: BotGroup] = [:]
        func addID(_ raw: String?, to botKey: String) {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return }
            groups[botKey, default: BotGroup()].ids.insert(trimmed)
        }
        for bot in roster {
            let botKey = bot.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !botKey.isEmpty else { continue }
            addID(bot.canonicalSession?.id, to: botKey)
            addID(bot.canonicalSession?.resolvedID, to: botKey)
            if let lastActive = bot.canonicalSession?.lastActive {
                groups[botKey, default: BotGroup()].lastActive = max(groups[botKey]?.lastActive ?? -.infinity, lastActive)
            }
        }
        for (sessionID, owner) in registry {
            let botKey = owner.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !botKey.isEmpty else { continue }
            addID(sessionID, to: botKey)
        }
        if let dashboardID {
            let prefix = "\(dashboardID.uuidString)|"
            for (copyKey, copy) in keptCopies where copyKey.hasPrefix(prefix) {
                let botKey = String(copyKey.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !botKey.isEmpty else { continue }
                for id in copy.sessionIDs { addID(id, to: botKey) }
            }
        }
        let botRows: [(ids: [String], unread: Bool)] = groups.values.compactMap { group in
            guard !group.ids.isEmpty else { return nil }
            let unread: Bool
            if let shownOnScreen, !shownChatIsCovered, group.ids.contains(shownOnScreen) {
                unread = false
            } else if let seenAt = readState.botChatSeenTime(for: group.ids) {
                let coversDelivered = deliveredAt.map { seenAt >= $0.timeIntervalSince1970 } ?? true
                let coversActivity = group.lastActive.map { seenAt + ChatReadState.activityClockSlack >= $0 } ?? true
                unread = !(coversDelivered && coversActivity)
            } else {
                unread = true
            }
            return (ids: Array(group.ids), unread: unread)
        }
        if botRows.contains(where: { chat.shares($0.ids) }) {
            return AppIconBadge.isRead(chat, rows: botRows)
        }
        // Before the roster reloads after launch, a persisted Bot Chat seen
        // watermark in the read ledger still answers for its own session IDs.
        guard let seenAt = readState.botChatSeenTime(for: chat.ids) else { return false }
        return deliveredAt.map { seenAt >= $0.timeIntervalSince1970 } ?? true
    }
}

extension AppIconBadge.Mode {
    var title: String {
        switch self {
        case .chats: return AppLocalization.string("Unread chats", table: .settings)
        case .urgent: return AppLocalization.string("Urgent and due only", table: .settings)
        case .needsYou: return AppLocalization.string("Needs you only", table: .settings)
        case .off: return AppLocalization.string("Off")
        }
    }

    var caption: String {
        switch self {
        case .chats:
            return AppLocalization.string("Counts the chats with a reply you haven't seen or an approval or question waiting on you.", table: .settings)
        case .urgent:
            return AppLocalization.string("Counts the chats with an approval or question waiting on you, and the things Pulse brought up that are urgent, due today or overdue.", table: .settings)
        case .needsYou:
            return AppLocalization.string("Counts the chats with an approval or question waiting on you.", table: .settings)
        case .off:
            return AppLocalization.string("Conduit's icon shows no number.", table: .settings)
        }
    }
}
