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
}
