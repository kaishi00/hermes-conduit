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
    /// the projects and whether Hermes has them, Filter ▸ Projects and
    /// Filter ▸ Sources, the pins that keep a chat in past them, and which
    /// chat is Pulse's).
    func appIconBadgeChanges() -> AnyCancellable {
        let runtime = $runtimeOnScreen
            .map { runtime in
                Publishers.CombineLatest4(runtime.$sessions, runtime.$chatReadState, runtime.$allProfilesCatalog, runtime.$allProfilesChatsSettings)
                    .map { _ in () }
            }
            .switchToLatest()
        let waits = Publishers.CombineLatest(needsYou.$items, needsYou.$otherDashboards).map { _ in () }
        // Another combined dashboard's chats, read in place here (issue 3480),
        // and which of them is its Pulse's, which All leaves out.
        let far = $combinedDashboardChats.map { _ in () }.merge(with: $combinedDashboardPulse.map { _ in () })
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
        return runtime.merge(with: waits, far, listed, leftOut)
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
            await self?.refreshAppIconBadge()
        }
    }

    func refreshAppIconBadge() async {
        let mode = AppIconBadge.mode
        let center = UNUserNotificationCenter.current()
        guard mode != .off else {
            await AppIconBadge.persistLedger(AppIconBadge.Ledger())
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
        var counted: [AppIconBadge.Chat] = []
        var cleared: [[String]] = []
        for notification in delivered {
            let userInfo = notification.request.content.userInfo
            guard let chat = AppIconBadge.chat(userInfo: userInfo, mode: mode) else { continue }
            counted.append(chat)
            if appIconBadgeKnowsDone(chat, target: PushNotificationService.readChatTarget(from: userInfo, records: records)) {
                cleared.append(chat.ids)
            }
        }
        await AppIconBadge.persistLedger(AppIconBadge.Ledger(known: known, cleared: cleared))
        await setAppIconBadge(
            AppIconBadge.count(known: known, delivered: counted, cleared: cleared, mode: mode),
            center: center
        )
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
    /// dashboard on screen's, and All's other profiles' when All is on (as
    /// `profilesWithUnread`). Only for leaving a notification out; what
    /// the number counts as unread is the list's Unread (`chatListUnreadRows`).
    private var appIconBadgeRows: [SessionSummary] {
        let others = isAllProfilesChatsOn && allProfilesCatalog.dashboardID == activeDashboardID
            ? allProfilesCatalog.sessions : []
        return sessions + others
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
    /// Unread lists (not under Needs you only) and what Needs you lists,
    /// and nothing else, so the number never counts a chat no list shows
    /// (issue 4295): not a Bot Chat's, a workstream's or a hidden bot's
    /// row, nor one Filter ▸ Projects or Sources leaves out.
    /// `defaults` is the list's store (V2ShownUpdates' `.standard`), so the
    /// list and the number read the same Filter ▸ choices.
    func appIconBadgeKnownChats(mode: AppIconBadge.Mode, defaults: UserDefaults = .standard) -> [AppIconBadge.Chat] {
        var chats = appIconBadgeWaits.map { item in
            AppIconBadge.Chat(ids: item.sessionIDs + (item.roomID.map { ["room:\($0)"] } ?? []), waits: true)
        }
        if mode == .chats {
            chats += chatListUnreadRows(in: defaults).map { AppIconBadge.Chat(ids: Self.ids($0), waits: false) }
        }
        return chats.filter { !$0.ids.isEmpty }
    }

    /// Whether a notification still in Notification Center is for a chat
    /// this device knows is read, or a wait it knows was answered: a chat
    /// read on another device keeps its notification here (only this
    /// device clears its own), and an answered wait's stays too.
    private func appIconBadgeKnowsDone(_ chat: AppIconBadge.Chat, target: ConduitNotificationTarget?) -> Bool {
        guard let target else { return false }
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
        // has it read, as this phone reads its chats in place without switching (issue 3480). A dashboard
        // this phone keeps no list of, and a push it can't place, stay counted.
        switch ownership {
        case .route:
            return AppIconBadge.isRead(chat, rows: appIconBadgeRows.map { (Self.ids($0), isSessionUnread($0)) })
        case .switchFirst(let dashboardID):
            guard let far = combinedDashboardChats[dashboardID]?.sessions else { return false }
            return AppIconBadge.isRead(chat, rows: far.map { (Self.ids($0), isFarSessionUnread($0, in: dashboardID)) })
        case .failClosed:
            return false
        }
    }
}

extension AppIconBadge.Mode {
    var title: String {
        switch self {
        case .chats: return AppLocalization.string("Unread chats", table: .settings)
        case .needsYou: return AppLocalization.string("Needs you only", table: .settings)
        case .off: return AppLocalization.string("Off")
        }
    }

    var caption: String {
        switch self {
        case .chats:
            return AppLocalization.string("Counts the chats with a reply you haven't seen or an approval or question waiting on you.", table: .settings)
        case .needsYou:
            return AppLocalization.string("Counts the chats with an approval or question waiting on you.", table: .settings)
        case .off:
            return AppLocalization.string("Conduit's icon shows no number.", table: .settings)
        }
    }
}
