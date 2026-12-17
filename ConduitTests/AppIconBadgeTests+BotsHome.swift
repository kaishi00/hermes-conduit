import XCTest
@testable import Conduit

/// Bots Home's unread dots (issue 4349): a Bot Chat with a reply not seen
/// here and a hosted room with messages since it was last on screen wear
/// one, start read when first seen, and count in the app icon's number.
/// An extension, so no new class to plan.
extension NotificationCopyTests {
    private func unreadBot(lastActive: Double?, hidden: Bool = false) -> BotProfile {
        BotProfile(name: "atlas", botTitle: nil, displayName: "Atlas", profileDescription: "", model: nil,
                   provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: hidden,
                   appearanceColor: nil,
                   canonicalSession: BotCanonicalSession(id: "bot-canon", resolvedID: "bot-tip",
                                                         lastActive: lastActive, preview: nil),
                   lastActive: lastActive)
    }

    private func unreadRoom(latestSeq: Int?) -> GroupRoom {
        GroupRoom(roomID: "room-1", name: "Trip planning", members: [], authorityGatewayID: "gw",
                  authorityEpoch: 1, revision: 1, createdAt: 0, updatedAt: 0, disbandedAt: nil,
                  latestSeq: latestSeq)
    }

    @MainActor
    private func unreadAppState(_ name: String) -> (AppState, UserDefaults) {
        let defaults = makeScratchDefaults(name)
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let dashboardID = UUID()
        appState.savedDashboardRegistry = SavedDashboardRegistry(
            activeDashboardID: dashboardID,
            dashboards: [SavedDashboard(id: dashboardID, label: "Home", normalizedURL: "https://home.example")]
        )
        appState.chatReadStateDashboardID = dashboardID
        appState.isSceneActive = true
        appState.showSidebar = false
        appState.botModePhase = .available
        appState.sessions = []
        return (appState, defaults)
    }

    @MainActor
    func testABotChatStartsReadThenWearsTheDotForANewerReplyUntilOpened() {
        let (appState, defaults) = unreadAppState("BotsHomeUnreadBot")
        var clock = Date(timeIntervalSince1970: 1_000)
        appState.chatReadStateNow = { clock }
        appState.botRoster = [unreadBot(lastActive: 1_000)]

        XCTAssertFalse(appState.isBotChatUnread(appState.botRoster[0]), "No watermark yet: no dot")
        appState.seedBotsHomeReadBaselines(bots: appState.botRoster)
        XCTAssertFalse(appState.isBotChatUnread(appState.botRoster[0]), "First seen starts read")

        // A scheduled report lands while the user is elsewhere.
        appState.botRoster = [unreadBot(lastActive: 1_100)]
        XCTAssertTrue(appState.isBotChatUnread(appState.botRoster[0]))
        XCTAssertTrue(appState.appIconBadgeKnownChats(mode: .chats, defaults: defaults)
            .contains { $0.ids.contains("bot-canon") }, "The badge counts what wears the dot")
        XCTAssertFalse(appState.appIconBadgeKnownChats(mode: .needsYou, defaults: defaults)
            .contains { $0.ids.contains("bot-canon") }, "Needs you only leaves it out")

        // A second seed never moves a watermark that's there.
        appState.seedBotsHomeReadBaselines(bots: appState.botRoster)
        XCTAssertTrue(appState.isBotChatUnread(appState.botRoster[0]))

        // Opening the Bot Chat reads it.
        clock = Date(timeIntervalSince1970: 1_200)
        appState.noteBotChatSession("bot-tip", profile: "atlas")
        appState.activeSessionId = "bot-tip"
        appState.noteActiveChatSeen()
        appState.activeSessionId = "other-chat"
        XCTAssertFalse(appState.isBotChatUnread(appState.botRoster[0]))
        XCTAssertFalse(appState.appIconBadgeKnownChats(mode: .chats, defaults: defaults)
            .contains { $0.ids.contains("bot-canon") })
    }

    @MainActor
    func testARoomStartsReadAndWearsTheDotForMessagesSinceItWasSeen() {
        let (appState, defaults) = unreadAppState("BotsHomeUnreadRoom")
        appState.groupRooms = [unreadRoom(latestSeq: 10)]
        appState.groupRoomsListed = true

        XCTAssertFalse(appState.isGroupRoomUnread(appState.groupRooms[0]), "No watermark yet: no dot")
        appState.seedBotsHomeReadBaselines(bots: [], rooms: appState.groupRooms)
        XCTAssertFalse(appState.isGroupRoomUnread(appState.groupRooms[0]), "First listed starts read")

        appState.groupRooms = [unreadRoom(latestSeq: 12)]
        XCTAssertTrue(appState.isGroupRoomUnread(appState.groupRooms[0]))
        XCTAssertTrue(appState.appIconBadgeKnownChats(mode: .chats, defaults: defaults)
            .contains { $0.ids == ["room:room-1"] })

        appState.updateChatReadState { $0.markRoomSeen(roomID: "room-1", seq: 12) }
        XCTAssertFalse(appState.isGroupRoomUnread(appState.groupRooms[0]))
        // A watermark only moves forward.
        appState.updateChatReadState { $0.markRoomSeen(roomID: "room-1", seq: 3) }
        XCTAssertEqual(appState.chatReadState.roomSeenSeq("room-1"), 12)
    }

    func testTheRoomWatermarkSurvivesTheLedgersSaveAndAnOldLedgerReadsWithout() throws {
        var state = ChatReadState()
        state.markRoomSeen(roomID: "room-1", seq: 7)
        let data = try JSONEncoder().encode(state.ledger)
        let decoded = try JSONDecoder().decode(ChatReadLedger.self, from: data)
        XCTAssertEqual(decoded.roomSeenSeqs, ["room-1": 7])
        let old = try JSONDecoder().decode(ChatReadLedger.self, from: Data(#"{"seenCounts":{}}"#.utf8))
        XCTAssertTrue(old.roomSeenSeqs.isEmpty)
    }

    @MainActor
    func testAReplySecondsAfterTheSeedStillWearsTheDot() {
        let (appState, _) = unreadAppState("BotsHomeUnreadSeedSlack")
        appState.chatReadStateNow = { Date(timeIntervalSince1970: 2_000) }
        appState.botRoster = [unreadBot(lastActive: 1_000)]
        appState.seedBotsHomeReadBaselines(bots: appState.botRoster)
        XCTAssertFalse(appState.isBotChatUnread(appState.botRoster[0]))
        // Both times are the host's, so no clock slack hides this one.
        appState.botRoster = [unreadBot(lastActive: 1_002)]
        XCTAssertTrue(appState.isBotChatUnread(appState.botRoster[0]))
    }

    @MainActor
    func testAHiddenBotIsntSeeded() {
        let (appState, _) = unreadAppState("BotsHomeUnreadHidden")
        appState.chatReadStateNow = { Date(timeIntervalSince1970: 1_000) }
        appState.botRoster = [unreadBot(lastActive: 1_000, hidden: true)]
        appState.seedBotsHomeReadBaselines(bots: appState.botRoster)
        // Its mark would tell the badge its delivered notifications were read.
        XCTAssertNil(appState.chatReadState.botChatSeenTime(for: ["bot-canon", "bot-tip"]))
        XCTAssertFalse(appState.isBotChatUnread(appState.botRoster[0]), "And it wears no dot")
    }

    @MainActor
    func testABotChatsActivityInMillisecondsReadsAsSeconds() {
        XCTAssertEqual(AppState.botChatActivity(unreadBot(lastActive: 1_700_000_000_000)), 1_700_000_000)
        XCTAssertEqual(AppState.botChatActivity(unreadBot(lastActive: 1_700_000_000)), 1_700_000_000)
        XCTAssertNil(AppState.botChatActivity(unreadBot(lastActive: nil)))
    }
}
