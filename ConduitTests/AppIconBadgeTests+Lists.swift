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
}
