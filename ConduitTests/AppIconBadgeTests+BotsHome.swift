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

    /// Issue 5584: a Bot Chat and a room read here are sent to the host,
    /// and what was read on another device puts their dots out here.
    @MainActor
    func testReadsAreSharedWithTheUsersOtherDevices() async throws {
        let (appState, _) = unreadAppState("BotsReadSync")
        let held = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        defer { held.shutdown() }
        appState.installDashboardTicketBridgeForTesting(held.bridge)
        let clock = Date(timeIntervalSince1970: 1_200)
        appState.chatReadStateNow = { clock }
        appState.botRoster = [unreadBot(lastActive: 1_000)]
        appState.groupRooms = [unreadRoom(latestSeq: 5)]
        appState.seedBotsHomeReadBaselines(bots: appState.botRoster, rooms: appState.groupRooms)
        XCTAssertTrue(appState.chatReadState.ledger.unsentBotReads.isEmpty, "what's only seeded isn't shared")
        XCTAssertTrue(appState.chatReadState.ledger.unsentRoomReads.isEmpty)

        // A plugin without the route is asked nothing; the read waits.
        appState.noteBotChatSession("bot-tip", profile: "atlas")
        appState.activeSessionId = "bot-tip"
        appState.noteActiveChatSeen()
        appState.activeSessionId = "other-chat"
        XCTAssertEqual(appState.chatReadState.ledger.unsentBotReads, ["atlas": 1_200])
        await appState.syncBotsRead(on: appState.runtimeOnScreen)
        XCTAssertFalse(held.sent.contains { $0.path == BotsReadSync.path })

        appState.notifierPlugin = NotifierPluginStatus(state: .reported(
            version: NotifierPluginStatus.recommendedVersion, capabilities: [BotsReadSync.capability]))
        appState.updateChatReadState { $0.keepUnsentRoomRead("room-1", seq: 5) }
        let sent = Task { await appState.syncBotsRead(on: appState.runtimeOnScreen) }
        // The Bot Chat's open also tells the host to clear its notifications
        // on the other devices (`notifications/clear`), before this.
        let requests = try await held.requests(1, method: "POST", path: BotsReadSync.path)
        let request = try XCTUnwrap(requests.first)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.body)) as? [String: Any])
        XCTAssertEqual(body["bots"] as? [String: Double], ["atlas": 0], "how long ago, not when")
        XCTAssertEqual(body["rooms"] as? [String: Int], ["room-1": 5])
        try await held.answer(["ok": true, "bots": ["atlas": 1_200], "rooms": ["room-1": 5]], toPathEnding: "/bots/read")
        await sent.value
        XCTAssertTrue(appState.chatReadState.ledger.unsentBotReads.isEmpty, "the host has them")
        XCTAssertTrue(appState.chatReadState.ledger.unsentRoomReads.isEmpty)

        // Both get something new, read on the Mac.
        appState.botRoster = [unreadBot(lastActive: 1_300)]
        appState.groupRooms = [unreadRoom(latestSeq: 8)]
        XCTAssertTrue(appState.isBotChatUnread(appState.botRoster[0]))
        XCTAssertTrue(appState.isGroupRoomUnread(appState.groupRooms[0]))
        let read = Task { await appState.syncBotsRead(on: appState.runtimeOnScreen) }
        try await held.answer(["ok": true, "bots": ["atlas": 1_400], "rooms": ["room-1": 8]], toPathEnding: "/bots/read")
        await read.value
        XCTAssertFalse(appState.isBotChatUnread(appState.botRoster[0]))
        XCTAssertFalse(appState.isGroupRoomUnread(appState.groupRooms[0]))
    }

    /// What a sheet covers reads here as before, but isn't shared.
    @MainActor
    func testABotChatUnderASheetIsntShared() {
        let (appState, _) = unreadAppState("BotsReadCovered")
        appState.botRoster = [unreadBot(lastActive: 1_000)]
        appState.noteBotChatSession("bot-tip", profile: "atlas")
        appState.chatCoveredBySheet = true
        appState.activeSessionId = "bot-tip"
        appState.noteActiveChatSeen()
        XCTAssertNotNil(appState.chatReadState.botChatSeenTime(for: ["bot-tip"]))
        XCTAssertTrue(appState.chatReadState.ledger.unsentBotReads.isEmpty)
        appState.chatCoveredBySheet = false
        // Nor is a saved copy still on its way.
        appState.savedBotChatOpens = 1
        appState.noteActiveChatSeen()
        XCTAssertTrue(appState.chatReadState.ledger.unsentBotReads.isEmpty)
        appState.savedBotChatOpens = 0
        appState.noteActiveChatSeen()
        XCTAssertEqual(Array(appState.chatReadState.ledger.unsentBotReads.keys), ["atlas"])
    }

    /// A Bot Chat left while its saved copy showed reads on this device only;
    /// left live, its read goes with the lists a switch keeps.
    @MainActor
    func testLeavingASavedCopyIsntSharedAndASwitchKeepsALiveOnesRead() throws {
        let (appState, _) = unreadAppState("BotsReadLeft")
        appState.botRoster = [unreadBot(lastActive: 1_000)]
        appState.noteBotChatSession("bot-tip", profile: "atlas")
        let dashboardID = try XCTUnwrap(appState.activeDashboardID)
        appState.offlineChatPresentation = OfflineChatPresentation(
            dashboardID: dashboardID, profile: "default",
            snapshot: OfflineChatSnapshot(lastSessionID: nil, sessions: [], transcripts: []),
            displayedTranscript: nil)
        XCTAssertTrue(appState.showsOfflineChatCopy)
        appState.noteChatLeft("bot-tip")
        XCTAssertNotNil(appState.chatReadState.botChatSeenTime(for: ["bot-tip"]))
        XCTAssertTrue(appState.chatReadState.ledger.unsentBotReads.isEmpty)
        appState.offlineChatPresentation = nil
        appState.noteChatLeft("bot-tip")
        let kept = DashboardRuntime(keepingListsOf: appState.runtimeOnScreen, profile: "default")
        XCTAssertEqual(Array(kept.chatReadState.ledger.unsentBotReads.keys), ["atlas"])
    }

    /// A Bot Chat's older notification, read since, doesn't clear a newer
    /// one from the app icon's number while the roster hasn't its reply.
    @MainActor
    func testAnOlderBotChatNotificationDoesntClearANewerOne() {
        let (appState, _) = unreadAppState("BotsReadNewest")
        appState.botRoster = [unreadBot(lastActive: 100)]
        appState.updateChatReadState { $0.markBotChatSeen(sessionIDs: ["bot-tip"], at: Date(timeIntervalSince1970: 110)) }
        func done(newest: TimeInterval) -> Bool {
            appState.appIconBadgeKnowsDone(
                AppIconBadge.Chat(ids: ["bot-tip"], waits: false),
                target: ConduitNotificationTarget(profile: "atlas", sessionId: "bot-tip",
                                                  dashboardID: appState.activeDashboardID, type: "response.ready"),
                deliveredAt: Date(timeIntervalSince1970: 100),
                newestDeliveredAt: Date(timeIntervalSince1970: newest))
        }
        XCTAssertTrue(done(newest: 100))
        XCTAssertFalse(done(newest: 120))
    }

    /// Two notifications of a resumed chat share no id but a third's.
    func testTheNewestNotificationOfAChatIsFoundThroughTheOnesBetween() {
        func chat(_ ids: String...) -> AppIconBadge.Chat { AppIconBadge.Chat(ids: ids, waits: false) }
        let delivered = [(chat: chat("live-a"), at: Date(timeIntervalSince1970: 100)),
                         (chat: chat("live-a", "stored"), at: Date(timeIntervalSince1970: 110)),
                         (chat: chat("live-b", "stored"), at: Date(timeIntervalSince1970: 120)),
                         (chat: chat("other"), at: Date(timeIntervalSince1970: 130))]
        XCTAssertEqual(AppIconBadge.newestDelivery(of: chat("live-a"), in: delivered), Date(timeIntervalSince1970: 120))
        XCTAssertNil(AppIconBadge.newestDelivery(of: chat("gone"), in: delivered))
    }

    /// A room read elsewhere leaves the app icon's number, its notification
    /// here included, once a list asked for since says nothing is newer.
    @MainActor
    func testARoomReadElsewhereLeavesTheBadge() {
        let (appState, _) = unreadAppState("BotsReadBadge")
        appState.groupRooms = [unreadRoom(latestSeq: 8)]
        appState.updateChatReadState { $0.markRoomSeen(roomID: "room-1", seq: 5) }
        appState.runtimeOnScreen.groupRoomsAskedAt = Date(timeIntervalSince1970: 2_000)
        func done(at seconds: TimeInterval, newest: TimeInterval? = nil) -> Bool {
            appState.appIconBadgeKnowsDone(
                AppIconBadge.Chat(ids: ["room:room-1"], waits: false),
                target: ConduitNotificationTarget(profile: nil, sessionId: "room:room-1",
                                                  dashboardID: appState.activeDashboardID, type: "response.ready"),
                deliveredAt: Date(timeIntervalSince1970: seconds),
                newestDeliveredAt: newest.map { Date(timeIntervalSince1970: $0) })
        }
        XCTAssertFalse(done(at: 1_900))
        appState.takeUpBotsRead(BotsReadSync.Reads(rooms: ["room-1": 8]), on: appState.runtimeOnScreen)
        XCTAssertTrue(done(at: 1_900))
        XCTAssertFalse(done(at: 2_100), "the list is older than this one's message")
        XCTAssertFalse(done(at: 1_900, newest: 2_100), "nor does an older one clear the room for it")
    }

    /// Another combined dashboard's bots follow its own host's reads, in its
    /// own ledger: the dashboard on screen's are left alone.
    @MainActor
    func testACombinedDashboardsReadsAreItsOwn() async throws {
        let (appState, _) = unreadAppState("BotsReadFar")
        let far = UUID()
        let held = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        defer { held.shutdown() }
        let connection = HermesConnection(baseUrl: "http://127.0.0.1:1", ticket: "held")
        let kept = KeptDashboardRuntime(client: HermesClient(connection: connection, profile: "default"),
                                        bridge: held.bridge, connection: connection, keptAt: Date())
        appState.keptDashboardRuntimes[far] = kept
        kept.runtime.notifierPlugin = NotifierPluginStatus(state: .reported(
            version: NotifierPluginStatus.recommendedVersion, capabilities: [BotsReadSync.capability]))
        appState.botRoster = [unreadBot(lastActive: 1_000)]
        kept.runtime.botRoster = [unreadBot(lastActive: 1_000)]
        appState.seedBotsHomeReadBaselines(bots: appState.botRoster)
        appState.seedBotsHomeReadBaselines(bots: kept.runtime.botRoster, dashboardID: far)
        let screens = appState.chatReadState
        kept.runtime.botRoster = [unreadBot(lastActive: 1_300)]
        XCTAssertTrue(appState.isBotChatUnread(kept.runtime.botRoster[0], dashboardID: far))

        let read = Task { await appState.syncBotsRead(on: kept.runtime) }
        try await held.answer(["ok": true, "bots": ["atlas": 1_400], "rooms": [String: Int]()], toPathEnding: "/bots/read")
        await read.value
        XCTAssertFalse(appState.isBotChatUnread(kept.runtime.botRoster[0], dashboardID: far))
        XCTAssertEqual(appState.chatReadState, screens)
    }

    /// What the host keeps only moves a watermark forward, and one this
    /// device hasn't seeded yet is left to its seed. A read made while its
    /// send was out still waits.
    @MainActor
    func testTheHostsReadsOnlyMoveForward() {
        let (appState, _) = unreadAppState("BotsReadForward")
        appState.botRoster = [unreadBot(lastActive: 1_000)]
        appState.groupRooms = [unreadRoom(latestSeq: 5)]
        let older = BotsReadSync.Reads(bots: ["atlas": 900], rooms: ["room-1": 3])
        appState.takeUpBotsRead(older, on: appState.runtimeOnScreen)
        XCTAssertNil(appState.chatReadState.roomSeenSeq("room-1"))
        XCTAssertNil(appState.chatReadState.botChatSeenTime(for: ["bot-canon"]))

        appState.seedBotsHomeReadBaselines(bots: appState.botRoster, rooms: appState.groupRooms)
        let seeded = appState.chatReadState
        appState.takeUpBotsRead(older, on: appState.runtimeOnScreen)
        XCTAssertEqual(appState.chatReadState, seeded, "older than what's here")

        appState.updateChatReadState {
            $0.keepUnsentBotRead("Atlas", at: Date(timeIntervalSince1970: 1_100))
            $0.keepUnsentRoomRead("room-1", seq: 6)
            $0.settleUnsentReads(bots: ["atlas": 1_050], rooms: ["room-1": 5])
        }
        XCTAssertEqual(appState.chatReadState.ledger.unsentBotReads, ["atlas": 1_100])
        XCTAssertEqual(appState.chatReadState.ledger.unsentRoomReads, ["room-1": 6])
        XCTAssertNil(BotsReadSync.Reads(["error": "no"]), "not the route's answer")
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
