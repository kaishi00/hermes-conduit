//
//  AppState+ChatOnScreen.swift
//  Conduit
//
//  Holds the open chat as on screen on the host while its reply runs, so
//  that reply sends no push (ChatOnScreen.swift), and clears the chat's
//  notifications from this device once it's on screen (#1579).
//

import Foundation
import UserNotifications
#if canImport(UIKit) && !os(watchOS)
import UIKit
#endif

@MainActor
extension AppState {
    /// The chat on screen now: the open, live one, with Conduit active and
    /// neither the list nor a group room covering it. Nil when the plugin
    /// doesn't take reports. Held under the profile whose turns run in it: a
    /// Bot Chat's bot, whose reply hooks read their own profile's holds, so
    /// one held under the workspace's profile never quieted its replies.
    var chatOnScreenClaim: ChatOnScreen.Claim? {
        guard chatOnScreenSender != nil || ChatOnScreen.isTaken(by: notifierPlugin),
              let sessionID = chatShownOnScreen else { return nil }
        return ChatOnScreen.Claim(profile: persistedTailProfile(for: sessionID), sessionIDs: chatOwnSessionIDs(for: sessionID))
    }

    /// The open chat's id while it's on screen: Conduit active, the chat
    /// live, and neither the list, a group room nor another bot's chat on
    /// its way (`botChatCoversOpenChat`) covering it.
    var chatShownOnScreen: String? {
        guard isSceneActive, !showSidebar, activeRoomSurface == nil, !botChatCoversOpenChat,
              let sessionID = activeSessionId, !sessionID.isEmpty,
              composerChatOnScreen == .live(sessionID) else { return nil }
        return sessionID
    }

    /// The open group room's id while it's on screen: Conduit active, the
    /// list (or a Bot Chat on its way) not covering it, a screen of it showing (not a hidden tab or a
    /// page pushed over it), and its messages read from Hermes since it
    /// opened (a failed read leaves an old or empty transcript). Its bots'
    /// replies and failed turns name the room (issue 2064), so reading it
    /// clears them.
    var roomShownOnScreen: String? {
        guard isSceneActive, !showSidebar, roomSurfaceShows, !botChatCoversOpenChat, let roomID = activeRoomSurface?.room.roomID,
              activeRoomSurface?.copy == nil, activeRoomLogRead == roomID else { return nil }
        return roomID
    }

    /// Whether a sheet covers the chat or room on screen, so what it shows
    /// hasn't been read yet.
    var shownChatIsCovered: Bool {
        isModalSheetPresented || chatCoveredBySheet || botScreenSheetsOpen > 0 || sessionUsageSheetsOpen > 0
            || presentedFeedReport != nil || livePagesWidgetSheetOpen
    }

    /// A chat or a group room on screen has been read: its notifications
    /// leave this device's Notification Center, and the Watch's with the
    /// iPhone's (#1579; a room's, issue 2064). Other devices keep theirs.
    func clearShownChatNotifications() {
        // The room on screen's dot on Bots Home goes with them (issue 4349).
        noteShownRoomSeen()
        // A sheet over the chat (Settings, a voice sheet, the chat's own
        // Artifacts or Rename, the bot's screen, Usage Details) hides it:
        // what arrives meanwhile hasn't been read. Closing it clears
        // (V2Shell, V2ConversationScreen, RootView, and the bot's screen and
        // Usage Details themselves).
        let sessionID = chatShownOnScreen
        let roomID = roomShownOnScreen
        // A new chat- or room-open reports its read once; leaving allows
        // reporting it again when opened afresh. Chat and room keys are
        // prefixed separately so one never hides the other's report.
        if sessionID == nil, notificationClearReportKey?.hasPrefix("chat|") == true {
            notificationClearReportKey = nil
        }
        if roomID == nil, notificationClearReportKey?.hasPrefix("room|") == true {
            notificationClearReportKey = nil
        }
        guard !shownChatIsCovered, sessionID != nil || roomID != nil else { return }
        // A launch in the background counts the scene active until its
        // first phase change: nobody has read anything then.
        #if canImport(UIKit) && !os(watchOS)
        guard UIApplication.shared.applicationState == .active else {
            // The scene can report active before UIKit does: try once more
            // when it does. One observer at a time, registered before this
            // returns so the notice can't slip past it.
            guard ReadChatClearRetry.observer == nil else { return }
            ReadChatClearRetry.observer = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    if let observer = ReadChatClearRetry.observer {
                        NotificationCenter.default.removeObserver(observer)
                        ReadChatClearRetry.observer = nil
                    }
                    self?.clearShownChatNotifications()
                }
            }
            return
        }
        #endif
        let sessionIDs = sessionID.map { shownChatNotificationSessionIDs(for: $0) } ?? []
        // Another combined dashboard's chat read here in place clears its
        // own dashboard's notifications, not the screen's (issue 4703).
        let activeDashboardID = shownChatNotificationsDashboardID
        let savedDashboardIDs = savedDashboardRegistry.dashboards.map(\.id)
        let gatewayIDs = activeDashboardID.map { relayGatewayIDs(of: $0) } ?? []
        // Tell the host this chat or room was read (deduped once per open),
        // so the other paired devices clear its completion notifications too.
        reportShownChatRead(sessionID: sessionID, sessionIDs: sessionIDs, dashboardID: activeDashboardID)
        reportShownRoomRead(roomID: roomID, dashboardID: activeDashboardID)
        let center = UNUserNotificationCenter.current()
        Task { @MainActor in
            let delivered = await center.deliveredNotifications()
            // A sheet that opened while the list was read covers the chat
            // now: its closing clears instead.
            guard !delivered.isEmpty, !self.shownChatIsCovered else { return }
            // The keys are read once for every notification on the list.
            let records = PushNotificationService.e2eKeyStore.records()
            let read = ReadChatNotifications.identifiers(
                of: delivered.map {
                    (identifier: $0.request.identifier,
                     target: PushNotificationService.readChatTarget(from: $0.request.content.userInfo, records: records))
                },
                sessionIDs: sessionIDs,
                roomID: roomID,
                activeDashboardID: activeDashboardID,
                savedDashboardIDs: savedDashboardIDs,
                activeDashboardGatewayIDs: gatewayIDs
            )
            if !read.isEmpty {
                center.removeDeliveredNotifications(withIdentifiers: read)
                self.scheduleAppIconBadgeRefresh()
            }
        }
    }

    /// Reports a completed chat read to the host plugin's clear route so
    /// the user's other devices clear their completion notifications. A chat
    /// on the active dashboard goes through this dashboard's bridge; a far
    /// chat reports on its own dashboard through its kept connection and its
    /// own profile. At most once per chat-open (dashboard, profile and sorted
    /// ids). Errors, including a host without the route (404), are ignored;
    /// the local clear already happened. Internal so the far destination
    /// seam is testable.
    func reportShownChatRead(sessionID: String?, sessionIDs: Set<String>, dashboardID: UUID?) {
        guard let sessionID, !sessionIDs.isEmpty,
              let currentDashboardID = activeDashboardID,
              let dashboardID else { return }
        let isFar = dashboardID != currentDashboardID
        let profile: String
        if isFar {
            guard farChatDashboardID == dashboardID else { return }
            profile = farBotChatProfile(in: dashboardID) ?? farChat?.profile
                ?? persistedTailProfile(for: sessionID)
        } else {
            guard farChatDashboardID == nil else { return }
            profile = persistedTailProfile(for: sessionID)
        }
        let ids = Array(sessionIDs.sorted().prefix(ChatOnScreen.maximumIDs))
        guard !ids.isEmpty else { return }
        let key = NotificationClear.chatReportKey(dashboardID: dashboardID, profile: profile, sessionIDs: ids)
        let path = DashboardPath.withProfile(NotificationClear.reportPath, profile: profile)
        sendNotificationClearReport(
            dashboardID: dashboardID,
            path: path,
            body: NotificationClear.chatReadReportBody(sessionIDs: ids),
            key: key
        )
    }

    /// Reports a completed group-room read to the host plugin's clear route
    /// so the other paired devices clear the room's completion notifications.
    /// A room on the active dashboard goes through this dashboard's bridge;
    /// a far room opened in place reports on its own dashboard through its
    /// kept connection. At most once per room-open. `GroupRoomSurface` has no
    /// profile field (a hosted room may have several of your agents), so a
    /// far room prefers that dashboard's bot profile and otherwise both use
    /// the active profile. Errors, including a host without the route (404),
    /// are ignored. Internal so the far destination seam is testable.
    func reportShownRoomRead(roomID: String?, dashboardID: UUID?) {
        guard let roomID, !roomID.isEmpty,
              let surface = activeRoomSurface, surface.room.roomID == roomID,
              let currentDashboardID = activeDashboardID,
              let dashboardID, surface.dashboardID == dashboardID else { return }
        let isFar = dashboardID != currentDashboardID
        if !isFar, dashboardID != currentDashboardID { return }
        let profile = isFar
            ? (farBotChatProfile(in: dashboardID) ?? (farChatDashboardID == dashboardID ? farChat?.profile : nil) ?? activeProfile)
            : activeProfile
        let key = NotificationClear.roomReportKey(dashboardID: dashboardID, profile: profile, roomID: roomID)
        let path = DashboardPath.withProfile(NotificationClear.reportPath, profile: profile)
        sendNotificationClearReport(
            dashboardID: dashboardID,
            path: path,
            body: NotificationClear.roomReadReportBody(roomID: roomID),
            key: key
        )
    }

    /// Sends one read report to the host's clear route at most once per key.
    /// Uses `notificationClearReportSender` when a test injected it;
    /// otherwise the POST goes over the dashboard's bridge — the active one,
    /// or a far chat's kept connection. A thrown error resets the key so a
    /// later pass can retry while that chat/room is still on screen.
    /// Internal so the seam, dedupe and retry are testable.
    func sendNotificationClearReport(
        dashboardID: UUID,
        path: String,
        body: [String: Any],
        key: String
    ) {
        guard notificationClearReportKey != key else { return }
        let send: (String, [String: Any]) async throws -> Void
        if let notificationClearReportSender {
            send = notificationClearReportSender
        } else if let bridge = notificationClearBridge(for: dashboardID) {
            let timeout = NotificationClear.reportTimeoutMilliseconds
            send = { path, body in
                _ = try await bridge.requestJSON(path: path, method: "POST", body: body,
                                                 timeoutMilliseconds: timeout)
            }
        } else {
            return
        }
        notificationClearReportKey = key
        Task { @MainActor in
            do {
                try await send(path, body)
            } catch {
                // Let a later pass retry this still-open chat/room's report.
                if notificationClearReportKey == key { notificationClearReportKey = nil }
            }
        }
    }

    /// The bridge for a report: the dashboard on screen's, or a far
    /// dashboard's kept one (nil once it was let go). Internal so tests pin
    /// the far bridge choice.
    func notificationClearBridge(for dashboardID: UUID) -> DashboardTicketBridge? {
        if dashboardID == activeDashboardID { return dashboardTicketBridge }
        return keptDashboardRuntimes[dashboardID]?.bridge
    }

    /// The ids a shown chat's notifications go by. A far chat's come from
    /// its own dashboard's rows, never the screen's, so an id the screen's
    /// dashboard gives another chat can't clear one of the far dashboard's
    /// (issue 4703).
    func shownChatNotificationSessionIDs(for sessionID: String) -> Set<String> {
        guard let far = farChatDashboardID, far != activeDashboardID else {
            return chatOwnSessionIDs(for: sessionID).union(botChatBadgeSessionIDs(for: sessionID) ?? [])
        }
        // As the screen's chats do: a chat resumed under a new runtime id
        // the far list may not show yet is known by its durable id too, read
        // from the far runtime's own identity index.
        let farRuntime = keptDashboardRuntimes[far]?.runtime
        // A Bot Chat's resume records under its bot's profile, not the
        // dashboard's.
        let bot = farRuntime?.botChatSessionProfiles[ChatScrollIdentityNormalization.sessionID(sessionID) ?? sessionID]
        let durable = (bot ?? farChat?.profile).flatMap { profile in
            farRuntime?.conversationIdentityIndex.durableID(forRuntime: sessionID, profile: profile)
        }
        // The voice aliases are the phone's, not a dashboard's, so they stay
        // out: one learned on the screen's dashboard could name a far chat.
        let seeds = [sessionID, durable].compactMap { $0 }
        let rows = (combinedDashboardChats[far]?.sessions ?? []) + (farRuntime?.sessions ?? [])
        var ids = Self.ownSessionIDs(for: seeds, in: rows)
        // A far Bot Chat goes by its kept copy's ids and its bot's canonical
        // session too, as the screen's Bot Chats do (botChatBadgeSessionIDs).
        let prefix = "\(far.uuidString)|"
        // The bot is the one the far runtime noted for this id; only when it
        // noted none, the one whose ids it shares (copied bots can share a
        // stored id, so a known owner is never overridden by an overlap).
        func owns(_ name: String, _ others: [String]) -> Bool {
            if let bot { return Self.profilesMatch(name, bot) }
            return !ids.isDisjoint(with: others)
        }
        for (key, copy) in farRuntime?.keptBotChatCopies ?? [:] where key.hasPrefix(prefix) {
            if owns(String(key.dropFirst(prefix.count)), Array(copy.sessionIDs)) { ids.formUnion(copy.sessionIDs) }
        }
        for profile in farBotRoster(in: far) {
            let canonical = [profile.canonicalSession?.id, profile.canonicalSession?.resolvedID]
                .compactMap(ChatScrollIdentityNormalization.sessionID)
            if owns(profile.name, canonical) { ids.formUnion(canonical) }
        }
        // And every id the far runtime noted for that bot.
        if let bot {
            for (id, owner) in farRuntime?.botChatSessionProfiles ?? [:] where Self.profilesMatch(owner, bot) {
                ids.insert(id)
            }
        }
        return ids
    }

    /// The dashboard whose notifications the chat or room on screen reads.
    var shownChatNotificationsDashboardID: UUID? {
        Self.shownChatNotificationsDashboardID(
            roomDashboardID: roomShownOnScreen == nil ? nil : activeRoomSurface?.dashboardID,
            farChatDashboardID: farChatDashboardID,
            activeDashboardID: activeDashboardID
        )
    }

    /// A room on screen reads its own dashboard's (a far chat can stay set
    /// under it); else a far chat its own (no-switch stage 2); else the one
    /// acting now.
    static func shownChatNotificationsDashboardID(
        roomDashboardID: UUID?, farChatDashboardID: UUID?, activeDashboardID: UUID?
    ) -> UUID? {
        roomDashboardID ?? farChatDashboardID ?? activeDashboardID
    }

    /// Brings the host's hold in line with what is on screen. Called on each
    /// change of the open chat, the list, a group room, the scene, the
    /// profile and the turn.
    func updateChatOnScreen() {
        // The suggestion row follows the same edges (AppState+Predictive.swift).
        updatePredictiveScreen()
        // So does clearing what the chat on screen already shows.
        clearShownChatNotifications()
        for action in chatOnScreenTracker.update(wanted: chatOnScreenClaim, turnRunning: turnState.isRunning) {
            switch action {
            case .startRenewing(let claim):
                chatOnScreenRenewal?.cancel()
                chatOnScreenRenewal = Task { @MainActor [weak self] in
                    var holding = false
                    while !Task.isCancelled {
                        guard let interval = self?.renewChatOnScreen(claim, holding: &holding) else { return }
                        do { try await Task.sleep(for: .seconds(interval)) } catch { return }
                    }
                }
            case .stopRenewing:
                chatOnScreenRenewal?.cancel()
                chatOnScreenRenewal = nil
            case .release(let claim):
                // A hold that already ran out (or was let go) needs nothing.
                guard let ends = chatOnScreenHoldEnds, ends > Date() else { continue }
                // Leaving for the background: the release still gets out.
                let end: (() -> Void)? = isSceneActive ? nil
                    : beginVoiceTranscriptBackgroundTask(named: "conduit.chatOnScreen.release")
                sendChatOnScreen(claim, holdSeconds: 0, then: end)
            }
        }
    }

    /// One renewal tick: holds the chat while someone used Conduit lately,
    /// lets it go once nobody has. Returns the wait before the next tick.
    private func renewChatOnScreen(_ claim: ChatOnScreen.Claim, holding: inout Bool) -> TimeInterval {
        // Low Power and Low Data Mode stretch the renewal like every other
        // timed read; the hold stretches with it.
        let interval = ChatOnScreen.renewalInterval(under: deviceConditions())
        // The chat's ids as they stand now: a stored id learned mid-turn
        // rides the next renewal. Nothing on screen holds nothing.
        // A turn Hermes took on its own (Predictive follow-ups) is watched
        // by someone sitting still: it holds too.
        if let current = chatOnScreenClaim,
           InteractionIdleState.shared.usedWithin(ChatOnScreen.engagedWindow)
            || (shownChat.predictiveFollowUpTurn != nil && shownChat.predictiveFollowUpTurn?.sessionID == activeSessionId) {
            sendChatOnScreen(current, holdSeconds: ChatOnScreen.holdSeconds(renewingEvery: interval))
            holding = true
        } else if holding {
            // A long turn left running unattended, or the chat no longer on
            // screen: its reply pushes.
            sendChatOnScreen(claim, holdSeconds: 0)
            holding = false
        }
        return interval
    }

    /// Sends after any report still on its way, so the last one sent is
    /// the one the host keeps. A report that fails is dropped: the reply
    /// then pushes, as before.
    private func sendChatOnScreen(_ claim: ChatOnScreen.Claim, holdSeconds: Int, then done: (() -> Void)? = nil) {
        let body = ChatOnScreen.body(device: ChatOnScreen.device, claim: claim, holdSeconds: holdSeconds)
        let path = DashboardPath.withProfile(ChatOnScreen.path, profile: claim.profile)
        let send: (String, [String: Any]) async throws -> Void
        if let chatOnScreenSender {
            send = chatOnScreenSender
        } else if let bridge = dashboardTicketBridge {
            send = { path, body in
                _ = try await bridge.requestJSON(path: path, method: "PUT", body: body,
                                                 timeoutMilliseconds: ChatOnScreen.timeoutMilliseconds)
            }
        } else {
            chatOnScreenHoldEnds = nil
            done?()
            return
        }
        // Counted from now. Kept when the report fails: an earlier hold may
        // still be running on the host, and a release it didn't need costs
        // nothing.
        chatOnScreenHoldEnds = holdSeconds > 0 ? Date().addingTimeInterval(TimeInterval(holdSeconds)) : nil
        let previous = chatOnScreenLastSend
        chatOnScreenLastSend = Task { @MainActor in
            await previous?.value
            try? await send(path, body)
            done?()
        }
    }
}

#if canImport(UIKit) && !os(watchOS)
/// The one pending "clear once UIKit says active" observer
/// (`clearShownChatNotifications`).
@MainActor
private enum ReadChatClearRetry {
    static var observer: NSObjectProtocol?
}
#endif
