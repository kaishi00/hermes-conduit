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

    /// The Chats list's Group Chats (desktop#2649) wear Bots Home's dot,
    /// and its Mark all as read clears it.
    @MainActor
    func testTheChatsListsGroupChatsWearTheDotUntilMarkedRead() {
        let (appState, _) = unreadAppState("ChatsListGroupChats")
        appState.groupChatPhase = .available
        appState.groupRoomsListed = true
        appState.groupRooms = [unreadRoom(latestSeq: 5)]
        appState.seedBotsHomeReadBaselines(bots: [], rooms: appState.groupRooms)
        XCTAssertEqual(appState.chatListGroupChats(openRoomID: "room-1").map(\.isUnread), [false])
        XCTAssertEqual(appState.chatListGroupChats(openRoomID: "room-1").map(\.isOpen), [true])

        appState.groupRooms = [unreadRoom(latestSeq: 8)]
        XCTAssertEqual(appState.chatListGroupChats(openRoomID: nil).map(\.isUnread), [true])
        appState.markChatListGroupChatsRead()
        XCTAssertEqual(appState.chatListGroupChats(openRoomID: nil).map(\.isUnread), [false])
        XCTAssertFalse(appState.isGroupRoomUnread(appState.groupRooms[0]), "Bots Home's dot goes with it")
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

    // MARK: - The tabs' dots (issue 5543)

    @MainActor
    func testTheTabsShareOutWhatIsUnreadAndWhatWaits() {
        let (appState, defaults) = unreadAppState("TabMarks")
        appState.chatReadStateNow = { Date(timeIntervalSince1970: 1_000) }
        appState.botRoster = [unreadBot(lastActive: 1_000)]
        appState.seedBotsHomeReadBaselines(bots: appState.botRoster)
        XCTAssertEqual(appState.currentTabMarks(defaults: defaults), [:])

        appState.botRoster = [unreadBot(lastActive: 1_100)]
        XCTAssertEqual(appState.currentTabMarks(defaults: defaults), [.bots: .unread])

        // An ordinary chat's wait is Sessions'; the Bot Chat's outranks its unread reply.
        let chat = NeedsYouItem(waitID: "w1", profile: "atlas", kind: .question, sessionIDs: ["chat"])
        let botChat = NeedsYouItem(waitID: "w2", profile: "atlas", kind: .approval, sessionIDs: ["bot-tip"])
        func wait(_ items: [NeedsYouItem]) {
            appState.needsYou.apply(items, profile: "atlas", dashboardID: appState.activeDashboardID) { _ in false }
        }
        wait([chat])
        XCTAssertEqual(appState.currentTabMarks(defaults: defaults), [.bots: .unread, .chats: .needsYou])
        wait([botChat])
        XCTAssertEqual(appState.currentTabMarks(defaults: defaults), [.bots: .needsYou])

        // A copied profile's chat can share the Bot Chat's id: it isn't this bot's.
        appState.needsYou.apply([NeedsYouItem(waitID: "w5", profile: "copy", kind: .question, sessionIDs: ["bot-tip"])],
                                profile: "copy", dashboardID: appState.activeDashboardID) { _ in false }
        wait([])
        XCTAssertEqual(appState.currentTabMarks(defaults: defaults), [.bots: .unread, .chats: .needsYou])
        appState.needsYou.apply([], profile: "copy", dashboardID: appState.activeDashboardID) { _ in false }

        // A workstream's and a group chat's are Bots' whatever their chat.
        var work = NeedsYouItem(waitID: "w3", profile: "atlas", kind: .workstream, sessionIDs: ["hidden"])
        work.work = "W3"
        wait([work])
        XCTAssertEqual(appState.currentTabMarks(defaults: defaults), [.bots: .needsYou])
        wait([NeedsYouItem(waitID: "w4", profile: "atlas", kind: .approval, sessionIDs: ["x"], roomID: "room-1")])
        XCTAssertEqual(appState.currentTabMarks(defaults: defaults), [.bots: .needsYou])

        // Answered: back to the unread reply.
        wait([])
        XCTAssertEqual(appState.currentTabMarks(defaults: defaults), [.bots: .unread])
    }

    @MainActor
    func testTasksWearsTheDotWhileATaskIsBlockedOnAnyBoard() throws {
        let (appState, defaults) = unreadAppState("TabMarksTasks")
        func boards(_ blocked: Int) throws -> [KanbanBoardMetadata] {
            let json = #"{"boards":[{"slug":"default","counts":{"review":2,"done":4}},{"slug":"home","counts":{"blocked":\#(blocked)}},{"slug":"old"}],"current":"default"}"#
            return try JSONDecoder().decode(KanbanBoardsResponse.self, from: Data(json.utf8)).boards
        }
        appState.noteKanbanBoards(try boards(1), dashboardID: appState.activeDashboardID)
        XCTAssertEqual(appState.currentTabMarks(defaults: defaults), [.tasks: .needsYou])
        // Another combined dashboard's board, shown in place, changes nothing.
        appState.noteKanbanBoards(try boards(0), dashboardID: UUID())
        XCTAssertEqual(appState.currentTabMarks(defaults: defaults), [.tasks: .needsYou])
        // Hermes' review lane has its own reviewer: no dot.
        appState.noteKanbanBoards(try boards(0), dashboardID: appState.activeDashboardID)
        XCTAssertEqual(appState.currentTabMarks(defaults: defaults), [:])
    }

    func testAWaitInBotsShowsOnSessionsWhileBotsIsHidden() {
        let marks: [V2Tab: TabMark] = [.bots: .needsYou, .chats: .unread]
        let all: [V2Tab] = [.bots, .chats, .tasks, .places, .settings]
        XCTAssertEqual(TabMark.shown(on: .chats, marks: marks, dotted: [], bar: all), .unread)
        XCTAssertEqual(TabMark.shown(on: .bots, marks: marks, dotted: [], bar: all), .needsYou)
        XCTAssertEqual(TabMark.shown(on: .places, marks: marks, dotted: [.places], bar: all), .unread)
        XCTAssertNil(TabMark.shown(on: .tasks, marks: marks, dotted: [.places], bar: all))
        XCTAssertEqual(TabMark.shown(on: .chats, marks: marks, dotted: [], bar: [.chats, .tasks]), .needsYou)
    }
}
