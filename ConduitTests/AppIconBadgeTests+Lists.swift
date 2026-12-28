import XCTest
@testable import Conduit

/// The app icon's number counts only what the Chats list's Unread and
/// Needs you list (issue 4295). An extension, so no new class to plan.
extension NotificationCopyTests {
    private func badgeRow(_ id: String, profile: String, title: String = "Plans", source: SessionSource = .chat,
                          unread: Bool = true) -> SessionSummary {
        var row = SessionSummary(id: id, alternateIds: [], title: title, model: "Hermes", updatedLabel: "now",
                                 profile: profile, source: source, isActive: false, isArchived: false, lineageRootId: nil)
        row.isUnread = unread
        return row
    }

    private func badgeIDs(_ chats: [AppIconBadge.Chat]) -> Set<String> {
        Set(chats.flatMap(\.ids))
    }

    /// An unread row the list never shows (here a bot's Bot Chat, which
    /// stays behind its bot) left the number at 1 with nothing to open.
    @MainActor
    func testTheBadgeCountsOnlyTheRowsTheChatsListShows() {
        let defaults = makeScratchDefaults("BadgeListedRows")
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let profile = appState.activeProfile
        let atlas = BotProfile(name: "atlas", botTitle: nil, displayName: "atlas", profileDescription: "", model: nil,
                               provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false,
                               appearanceColor: nil,
                               canonicalSession: BotCanonicalSession(id: "bot-chat", resolvedID: nil, lastActive: nil, preview: nil),
                               lastActive: nil)
        appState.botModePhase = .available
        appState.botRoster = [atlas]
        appState.sessions = [
            badgeRow("listed", profile: profile),
            badgeRow("read", profile: profile, unread: false),
            badgeRow("bot-chat", profile: profile, title: "Bot Chat"),
        ]

        XCTAssertEqual(appState.chatListUnreadRows(in: defaults).map(\.id), ["listed"])
        XCTAssertEqual(badgeIDs(appState.appIconBadgeKnownChats(mode: .chats, defaults: defaults)), ["listed"])
        XCTAssertTrue(appState.appIconBadgeKnownChats(mode: .needsYou, defaults: defaults).isEmpty,
                      "Needs you only counts no unread row")
    }

    /// A source Filter ▸ Sources leaves out of Chats leaves the number too,
    /// as it leaves the list's Unread; a pinned chat of it stays in both.
    @MainActor
    func testTheBadgeLeavesOutWhatFilterSourcesHides() {
        let defaults = makeScratchDefaults("BadgeHiddenSources")
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let profile = appState.activeProfile
        appState.sessions = [
            badgeRow("chat", profile: profile),
            badgeRow("telegram", profile: profile, source: .telegram),
        ]
        XCTAssertEqual(badgeIDs(appState.appIconBadgeKnownChats(mode: .chats, defaults: defaults)), ["chat", "telegram"])

        defaults.set(
            HiddenChatSources.setting(
                [.telegram],
                dashboard: AppState.dashboardPreferenceBucket(appState.activeDashboardID),
                profile: profile,
                in: nil
            ),
            forKey: HiddenChatSources.key
        )
        XCTAssertEqual(appState.chatListUnreadRows(in: defaults).map(\.id), ["chat"])
        XCTAssertEqual(badgeIDs(appState.appIconBadgeKnownChats(mode: .chats, defaults: defaults)), ["chat"])

        // Pinned, it stays in Chats past the hidden source, and so in the number.
        appState.pinnedSessionIDs = ["telegram"]
        XCTAssertEqual(Set(appState.chatListUnreadRows(in: defaults).map(\.id)), ["chat", "telegram"])
        XCTAssertEqual(badgeIDs(appState.appIconBadgeKnownChats(mode: .chats, defaults: defaults)), ["chat", "telegram"])
    }

    /// A project Filter ▸ Projects leaves out (Home standing for the chats
    /// in none) leaves the number too; a pinned chat stays in both.
    @MainActor
    func testTheBadgeLeavesOutWhatFilterProjectsHides() {
        let defaults = makeScratchDefaults("BadgeHiddenProjects")
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let profile = appState.activeProfile
        let inWork = badgeRow("in-work", profile: profile)
        appState.supportsProjects = true
        appState.projects = [
            ProjectSummary(id: "home", title: "Home", isHome: true, sessionCount: 0, previewSessions: []),
            ProjectSummary(id: "work", title: "Work", isHome: false, sessionCount: 1, previewSessions: [inWork]),
        ]
        appState.sessions = [inWork, badgeRow("loose", profile: profile)]
        XCTAssertEqual(badgeIDs(appState.appIconBadgeKnownChats(mode: .chats, defaults: defaults)), ["in-work", "loose"])

        let bucket = AppState.dashboardPreferenceBucket(appState.activeDashboardID)
        func hide(_ ids: Set<String>) {
            defaults.set(HiddenChatProjects.setting(ids, dashboard: bucket, profile: profile, in: nil),
                         forKey: HiddenChatProjects.key)
        }
        hide(["work"])
        XCTAssertEqual(appState.chatListUnreadRows(in: defaults).map(\.id), ["loose"])
        XCTAssertEqual(badgeIDs(appState.appIconBadgeKnownChats(mode: .chats, defaults: defaults)), ["loose"])

        hide(["work", HiddenChatProjects.noProject])
        XCTAssertTrue(appState.appIconBadgeKnownChats(mode: .chats, defaults: defaults).isEmpty,
                      "Home hidden leaves out the chats in no project")

        appState.pinnedSessionIDs = ["loose"]
        XCTAssertEqual(appState.chatListUnreadRows(in: defaults).map(\.id), ["loose"])
        XCTAssertEqual(badgeIDs(appState.appIconBadgeKnownChats(mode: .chats, defaults: defaults)), ["loose"])
    }

    /// Pulse's own chat is a card on the Pulse screen, not a Chats row, so
    /// it counts in neither.
    @MainActor
    func testTheBadgeLeavesOutPulsesOwnChat() {
        let defaults = makeScratchDefaults("BadgePulseHome")
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let profile = appState.activeProfile
        let pulse = badgeRow("pulse", profile: profile, title: "Pulse")
        appState.sessions = [badgeRow("chat", profile: profile), pulse]
        XCTAssertEqual(badgeIDs(appState.appIconBadgeKnownChats(mode: .chats, defaults: defaults)), ["chat", "pulse"])

        appState.pulseHomeChatID = "pulse"
        XCTAssertTrue(appState.isPulseHomeChat(pulse), "the feed names it Pulse's chat")
        XCTAssertEqual(appState.chatListUnreadRows(in: defaults).map(\.id), ["chat"])
        XCTAssertEqual(badgeIDs(appState.appIconBadgeKnownChats(mode: .chats, defaults: defaults)), ["chat"])
    }

    /// A Pulse push with no end-to-end encryption carries no Pulse mark, so
    /// its chat, here or on another combined dashboard, leaves it out.
    @MainActor
    func testTheBadgeLeavesOutAKeylessPulsePush() {
        let appState = AppState(defaults: makeScratchDefaults("BadgeKeylessPulse"), loadSavedConnection: false)
        let home = UUID(), far = UUID()
        appState.savedDashboardRegistry = SavedDashboardRegistry(activeDashboardID: home, dashboards: [
            SavedDashboard(id: home, label: "Home", normalizedURL: "https://home.example"),
            SavedDashboard(id: far, label: "Work", normalizedURL: "https://work.example"),
        ])
        appState.pulseHomeChatID = "pulse"
        appState.combinedDashboardPulse[far] = CombinedDashboardPulse(
            bridge: ObjectIdentifier(appState), unseen: 0, homeChatID: "far-pulse", profile: nil, at: Date())
        func done(_ id: String, on dashboard: UUID, profile: String? = nil) -> Bool {
            appState.appIconBadgeKnowsDone(
                AppIconBadge.Chat(ids: [id], waits: false),
                target: ConduitNotificationTarget(profile: profile, sessionId: id, dashboardID: dashboard, type: "response.ready"))
        }
        XCTAssertTrue(done("pulse", on: home))
        XCTAssertTrue(done("far-pulse", on: far))
        XCTAssertFalse(done("chat", on: home))
        XCTAssertFalse(done("pulse", on: far), "another dashboard's chat of that id")
        XCTAssertFalse(done("pulse", on: home, profile: "atlas"), "another profile's chat of that id")
        XCTAssertFalse(done("far-pulse", on: far, profile: "atlas"))
    }

    /// What changes which chat is Pulse's counts the number again: the feed's, the chat
    /// remembered across launches (no `pulseHomeChatID` change to follow
    /// then) and another combined dashboard's Pulse, which All leaves out.
    @MainActor
    func testTheBadgeCountsAgainWhenPulsesChatChanges() {
        let defaults = makeScratchDefaults("BadgePulseRecount")
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.savedDashboardRegistry.activeDashboardID = UUID()
        func recounts(_ change: () -> Void) -> Bool {
            appState.appIconBadgeRefresh?.cancel()
            appState.appIconBadgeRefresh = nil
            change()
            defer { appState.appIconBadgeRefresh?.cancel() }
            return appState.appIconBadgeRefresh != nil
        }

        XCTAssertNil(appState.pulseHomeChatID)
        XCTAssertTrue(recounts { appState.pulseHomeChatID = "feed-pulse" }, "the feed names one")
        XCTAssertTrue(recounts { appState.pulseHomeChatID = nil }, "the feed names none")
        XCTAssertTrue(recounts { appState.rememberPulseHome("pulse", profile: nil) }, "a chat remembered")
        XCTAssertTrue(recounts { appState.rememberPulseHome("pulse", profile: "atlas") }, "its profile")
        XCTAssertTrue(recounts { appState.rememberPulseHome(nil, profile: nil) }, "forgotten, as when the plugin drops Pulse")
        XCTAssertTrue(recounts {
            appState.combinedDashboardPulse[UUID()] = CombinedDashboardPulse(
                bridge: ObjectIdentifier(appState), unseen: 0, homeChatID: "far-pulse", profile: nil, at: Date())
        }, "another dashboard's Pulse chat")
    }

    /// Issue 4366: hidden Bot Chats (`hidden=1`) aren't in `sessions` or
    /// `allProfilesCatalog.sessions`, so opening or replying in a Bot Chat
    /// must mark its delivered notifications seen and clear the badge, while a
    /// newer reply arriving later still counts until seen again.
    @MainActor
    func testBadgeClearsHiddenBotChatAfterOpeningAndRecountsOnNewerReply() {
        let defaults = makeScratchDefaults("BadgeHiddenBotChat")
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let dashboardID = UUID()
        let dashboard = SavedDashboard(
            id: dashboardID,
            label: "Home",
            normalizedURL: "https://home.example"
        )
        appState.savedDashboardRegistry = SavedDashboardRegistry(activeDashboardID: dashboardID, dashboards: [dashboard])
        appState.chatReadStateDashboardID = dashboardID
        appState.isSceneActive = true
        appState.showSidebar = false

        var clock = Date(timeIntervalSince1970: 1_000)
        appState.chatReadStateNow = { clock }

        let atlas = BotProfile(
            name: "atlas", botTitle: nil, displayName: "Atlas", profileDescription: "", model: nil,
            provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false,
            appearanceColor: nil,
            canonicalSession: BotCanonicalSession(id: "bot-canon", resolvedID: "bot-tip", lastActive: 1_000, preview: nil),
            lastActive: 1_000
        )
        appState.botModePhase = .available
        appState.botRoster = [atlas]
        // Hidden Bot Chat is NOT in `appState.sessions`.
        appState.sessions = []

        let deliveredChat = AppIconBadge.Chat(ids: ["bot-canon"], waits: false)
        let target = ConduitNotificationTarget(
            profile: "atlas",
            sessionId: "bot-canon",
            dashboardID: dashboardID,
            type: "response.ready"
        )

        XCTAssertFalse(
            appState.appIconBadgeKnowsDone(deliveredChat, target: target, deliveredAt: Date(timeIntervalSince1970: 1_000)),
            "An unopened hidden Bot Chat notification stays counted"
        )

        // Opening the Bot Chat (under its resolved tip ID) marks all its IDs seen.
        clock = Date(timeIntervalSince1970: 1_010)
        appState.noteBotChatSession("bot-tip", profile: "atlas")
        appState.activeSessionId = "bot-tip"
        appState.noteActiveChatSeen()

        XCTAssertTrue(
            appState.appIconBadgeKnowsDone(deliveredChat, target: target, deliveredAt: Date(timeIntervalSince1970: 1_000)),
            "Opening the Bot Chat marks its delivered notification done and clears the badge"
        )

        // Leave the Bot Chat; a newer reply lands at t=1050.
        appState.activeSessionId = "other-chat"
        appState.botRoster = [BotProfile(
            name: "atlas", botTitle: nil, displayName: "Atlas", profileDescription: "", model: nil,
            provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false,
            appearanceColor: nil,
            canonicalSession: BotCanonicalSession(id: "bot-canon", resolvedID: "bot-tip", lastActive: 1_050, preview: nil),
            lastActive: 1_050
        )]
        XCTAssertFalse(
            appState.appIconBadgeKnowsDone(deliveredChat, target: target, deliveredAt: Date(timeIntervalSince1970: 1_050)),
            "A newer reply after the last seen time counts again on the badge"
        )

        // Replying in the Bot Chat stamps a newer seen watermark and clears it.
        clock = Date(timeIntervalSince1970: 1_060)
        if let botIDs = appState.botChatBadgeSessionIDs(for: "bot-tip") {
            appState.noteBotChatSeen(sessionIDs: botIDs)
        }
        XCTAssertTrue(
            appState.appIconBadgeKnowsDone(deliveredChat, target: target, deliveredAt: Date(timeIntervalSince1970: 1_050)),
            "Replying in the Bot Chat clears the newer delivered notification"
        )
    }

    /// `.switchFirst` checks the target far dashboard's own `keptBotChatCopies`
    /// rather than the on-screen dashboard's, so a far Bot Chat seen under one
    /// alias clears a delivered notification naming another alias kept in the
    /// far runtime.
    @MainActor
    func testBadgeSwitchFirstUsesFarRuntimesKeptBotChatCopies() {
        let defaults = makeScratchDefaults("BadgeFarBotChatCopies")
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let activeID = UUID()
        let farID = UUID()
        appState.savedDashboardRegistry = SavedDashboardRegistry(
            activeDashboardID: activeID,
            dashboards: [
                SavedDashboard(id: activeID, label: "Home", normalizedURL: "https://home.example"),
                SavedDashboard(id: farID, label: "Work", normalizedURL: "https://work.example"),
            ]
        )

        let farConnection = HermesConnection(baseUrl: "https://127.0.0.9:1", ticket: "far")
        let kept = KeptDashboardRuntime(
            client: HermesClient(connection: farConnection, profile: "default"),
            bridge: DashboardTicketBridge(baseURL: farConnection.baseUrl, dashboardID: farID),
            connection: farConnection,
            keptAt: Date()
        )
        kept.runtime.keptBotChatCopies["\(farID.uuidString)|atlas"] = AppState.KeptBotChatCopy(
            sessionIDs: ["far-bot-canon", "far-bot-tip"],
            transcript: OfflineCachedTranscript(
                sessionID: "far-bot-tip",
                title: "Atlas",
                savedAt: Date(timeIntervalSince1970: 2_000),
                messages: []
            )
        )
        var farRead = ChatReadState()
        farRead.markBotChatSeen(sessionIDs: ["far-bot-tip"], at: Date(timeIntervalSince1970: 2_010))
        kept.runtime.chatReadState = farRead
        appState.keptDashboardRuntimes[farID] = kept
        addTeardownBlock { @MainActor in appState.keptDashboardRuntimes[farID] = nil }

        // On-screen runtime has no keptBotChatCopies at all.
        XCTAssertTrue(appState.keptBotChatCopies.isEmpty)

        let farChat = AppIconBadge.Chat(ids: ["far-bot-canon"], waits: false)
        let farTarget = ConduitNotificationTarget(
            profile: "atlas",
            sessionId: "far-bot-canon",
            dashboardID: farID,
            type: "response.ready"
        )
        XCTAssertTrue(
            appState.appIconBadgeKnowsDone(farChat, target: farTarget, deliveredAt: Date(timeIntervalSince1970: 2_000)),
            "Far dashboard's keptBotChatCopies aliases bridge far-bot-canon to far-bot-tip's seen watermark"
        )
        XCTAssertFalse(
            appState.appIconBadgeKnowsDone(farChat, target: farTarget, deliveredAt: Date(timeIntervalSince1970: 2_050)),
            "A newer far notification after the far seen time still counts"
        )
    }

    /// A scheduled run's chat, which the Chats list lists beside the rest,
    /// read here leaves its notification out of the number; unread, it
    /// stays (issue 4703).
    @MainActor
    func testBadgeLeavesOutAReadScheduledRunsNotification() {
        let defaults = makeScratchDefaults("BadgeReadCronRun")
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let dashboardID = UUID()
        appState.savedDashboardRegistry = SavedDashboardRegistry(
            activeDashboardID: dashboardID,
            dashboards: [SavedDashboard(id: dashboardID, label: "Home", normalizedURL: "https://home.example")]
        )
        let profile = appState.activeProfile
        appState.sessions = []
        appState.cronSessions = [badgeRow("cron-run", profile: profile, title: "Morning digest", source: .cron, unread: false)]
        let chat = AppIconBadge.Chat(ids: ["cron-run"], waits: false)
        let target = ConduitNotificationTarget(
            profile: profile,
            sessionId: "cron-run",
            dashboardID: dashboardID,
            type: "response.ready"
        )
        XCTAssertTrue(appState.appIconBadgeKnowsDone(chat, target: target),
                      "A read scheduled run's notification leaves the number")

        appState.cronSessions = [badgeRow("cron-run", profile: profile, title: "Morning digest", source: .cron)]
        XCTAssertFalse(appState.appIconBadgeKnowsDone(chat, target: target),
                       "An unread scheduled run's notification still counts")
    }

    /// A change to the scheduled runs alone counts the number again.
    @MainActor
    func testAScheduledRunsChangeCountsTheBadgeAgain() {
        let defaults = makeScratchDefaults("BadgeCronRecount")
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        // The run is seen first, so the change below moves no read state:
        // only the scheduled runs' own watch can count again.
        appState.cronSessions = [badgeRow("cron-run", profile: appState.activeProfile, source: .cron, unread: false)]
        let changes = appState.appIconBadgeChanges()
        defer { changes.cancel() }
        appState.appIconBadgeRefresh?.cancel()
        appState.appIconBadgeRefresh = nil
        appState.cronSessions = [badgeRow("cron-run", profile: appState.activeProfile, title: "Renamed", source: .cron,
                                          unread: false)]
        XCTAssertNotNil(appState.appIconBadgeRefresh, "A scheduled run's change schedules a count")
        appState.appIconBadgeRefresh?.cancel()
    }

    /// Another combined dashboard's chat read here in place clears its own
    /// dashboard's notifications, not the screen's (issue 4703).
    @MainActor
    func testAFarChatOnScreenClearsItsOwnDashboardsNotifications() {
        let defaults = makeScratchDefaults("BadgeFarChatClears")
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let activeID = UUID()
        let farID = UUID()
        appState.savedDashboardRegistry = SavedDashboardRegistry(
            activeDashboardID: activeID,
            dashboards: [
                SavedDashboard(id: activeID, label: "Home", normalizedURL: "https://home.example"),
                SavedDashboard(id: farID, label: "Work", normalizedURL: "https://work.example"),
            ]
        )
        XCTAssertEqual(appState.shownChatNotificationsDashboardID, activeID)

        appState.farChat = FarChatOwner(dashboardID: farID, profile: "default")
        addTeardownBlock { @MainActor in appState.farChat = nil }
        XCTAssertEqual(appState.shownChatNotificationsDashboardID, farID)

        // The far chat's ids come from its own dashboard's rows, not the
        // screen's, where the same runtime id is another chat's.
        var screenRow = badgeRow("runtime-1", profile: "default")
        screenRow.storedSessionId = "screen-stored"
        appState.sessions = [screenRow]
        XCTAssertEqual(appState.shownChatNotificationSessionIDs(for: "runtime-1"), ["runtime-1"])

        // Its own dashboard's rows and identity index name it: a row's stored
        // id, and the durable id a resume under a fresh runtime id recorded
        // before the far list shows it.
        let farConnection = HermesConnection(baseUrl: "https://127.0.0.9:1", ticket: "far")
        let kept = KeptDashboardRuntime(
            client: HermesClient(connection: farConnection, profile: "default"),
            bridge: DashboardTicketBridge(baseURL: farConnection.baseUrl, dashboardID: farID),
            connection: farConnection,
            keptAt: Date()
        )
        var farRow = badgeRow("runtime-1", profile: "default")
        farRow.storedSessionId = "far-stored"
        kept.runtime.sessions = [farRow]
        kept.runtime.conversationIdentityIndex.record(
            runtimeID: "resumed-1", durableID: "far-stored", profile: "default", source: .resume
        )
        kept.runtime.keptBotChatCopies["\(farID.uuidString)|atlas"] = AppState.KeptBotChatCopy(
            sessionIDs: ["far-bot-canon", "far-bot-tip"],
            transcript: OfflineCachedTranscript(sessionID: "far-bot-tip", title: "Atlas",
                                                savedAt: Date(timeIntervalSince1970: 2_000), messages: [])
        )
        appState.keptDashboardRuntimes[farID] = kept
        addTeardownBlock { @MainActor in appState.keptDashboardRuntimes[farID] = nil }
        XCTAssertEqual(appState.shownChatNotificationSessionIDs(for: "runtime-1"), ["runtime-1", "far-stored"])
        // A resume under a fresh id reaches the row through its durable id,
        // and so the row's old runtime id.
        XCTAssertEqual(appState.shownChatNotificationSessionIDs(for: "resumed-1"), ["resumed-1", "far-stored", "runtime-1"])
        // A far Bot Chat's kept copy names its other ids.
        XCTAssertEqual(appState.shownChatNotificationSessionIDs(for: "far-bot-tip"), ["far-bot-tip", "far-bot-canon"])
        // Resumed under a fresh id the copy doesn't name yet, the bot the far
        // runtime noted for it brings its copy's ids.
        kept.runtime.botChatSessionProfiles["far-bot-fresh"] = "atlas"
        XCTAssertEqual(appState.shownChatNotificationSessionIDs(for: "far-bot-fresh"),
                       ["far-bot-fresh", "far-bot-canon", "far-bot-tip"])
        // A copied bot sharing a stored id with it stays out once the owner
        // is known.
        kept.runtime.keptBotChatCopies["\(farID.uuidString)|scout"] = AppState.KeptBotChatCopy(
            sessionIDs: ["scout-runtime", "far-bot-canon"],
            transcript: OfflineCachedTranscript(sessionID: "scout-runtime", title: "Scout",
                                                savedAt: Date(timeIntervalSince1970: 2_000), messages: [])
        )
        // So does a roster bot whose canonical ids share one with it.
        kept.runtime.botRoster = [BotProfile(
            name: "scout", botTitle: nil, displayName: "Scout", profileDescription: "", model: nil,
            provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false, appearanceColor: nil,
            canonicalSession: BotCanonicalSession(id: "scout-canon", resolvedID: "far-bot-canon",
                                                  lastActive: nil, preview: nil),
            lastActive: nil
        )]
        XCTAssertEqual(appState.shownChatNotificationSessionIDs(for: "far-bot-fresh"),
                       ["far-bot-fresh", "far-bot-canon", "far-bot-tip"])
        // Its own roster entry's padded canonical ids join trimmed, and the
        // bot's other noted ids join too, as on screen.
        kept.runtime.botRoster.append(BotProfile(
            name: "atlas", botTitle: nil, displayName: "Atlas", profileDescription: "", model: nil,
            provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false, appearanceColor: nil,
            canonicalSession: BotCanonicalSession(id: " atlas-canon ", resolvedID: nil,
                                                  lastActive: nil, preview: nil),
            lastActive: nil
        ))
        kept.runtime.botChatSessionProfiles["far-bot-older"] = "atlas"
        XCTAssertEqual(appState.shownChatNotificationSessionIDs(for: "far-bot-fresh"),
                       ["far-bot-fresh", "far-bot-canon", "far-bot-tip", "atlas-canon", "far-bot-older"])
        // A phone-wide voice alias never joins a far chat's ids.
        _ = appState.voiceSessionAliases.learn(runtimeID: "runtime-1", storedID: "other-far-chat")
        XCTAssertFalse(appState.shownChatNotificationSessionIDs(for: "runtime-1").contains("other-far-chat"))

        // A room on screen reads its own dashboard's, though the far chat
        // stays set under it.
        XCTAssertEqual(
            AppState.shownChatNotificationsDashboardID(roomDashboardID: activeID, farChatDashboardID: farID,
                                                       activeDashboardID: activeID),
            activeID
        )

        let delivered: [(identifier: String, target: ConduitNotificationTarget?)] = [
            ("far", ConduitNotificationTarget(profile: "default", sessionId: "far-chat", dashboardID: farID, type: "response.ready")),
        ]
        XCTAssertEqual(
            ReadChatNotifications.identifiers(
                of: delivered, sessionIDs: ["far-chat"],
                activeDashboardID: appState.shownChatNotificationsDashboardID,
                savedDashboardIDs: [activeID, farID], activeDashboardGatewayIDs: []
            ),
            ["far"]
        )
    }
}
