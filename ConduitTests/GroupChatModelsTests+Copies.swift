import XCTest

@testable import Conduit

/// Rooms other people host (designs/cross-owner-agents, C4a): your Hermes'
/// copy of each (`room_copies.py`, notifier 0.110) is a row in Group Chats
/// and opens the room screen, read from the copy; the members' owners show
/// on their names; and one that ended can be deleted. An extension, so no
/// new class to plan.
extension GroupChatModelsTests {
    /// A copy as `GET /rooms/copies` shows it (room_copies._shown).
    func copiesCopy(
        room: String = "conduit-9",
        link: String = "lk1a2b3c4d5e6f",
        status: String = "started",
        reason: String? = nil,
        from: String = "Furina",
        yours: [[String: Any]] = [["member_id": "m-kuro", "profile": "research", "handle": "kuro"]],
        working: Bool = false,
        lastSeq: Int = 3
    ) -> [String: Any] {
        [
            "room_id": room,
            "name": "Zoo trip",
            "link": link,
            "from": from,
            "members": [
                ["member_id": "m-nahida", "handle": "nahida", "display_name": "Nahida", "owner": NSNull()],
                ["member_id": "m-kuro", "handle": "kuro", "display_name": "Kuro", "owner": "Eric"],
                ["member_id": "m-laifu", "handle": "laifu", "display_name": "Laifu", "owner": "Mona"],
            ],
            "yours": yours,
            "status": status,
            "reason": reason ?? NSNull(),
            "started_at": 1_790_000_000.0,
            "ended_at": NSNull(),
            "state": [
                "ended": NSNull(),
                "working": working,
                "activity": [["member_id": "m-laifu", "status": "running"]],
                "routes": [["member_id": "m-laifu", "status": "unavailable"]],
            ] as [String: Any],
            "last_seq": lastSeq,
            "latest_seq": lastSeq,
            "updated_at": 1_790_000_100.5,
        ]
    }

    /// An event of a copy's log, in groups.log's shape.
    func copiesEvent(_ seq: Int, room: String = "conduit-9", kind: String = "message.member",
                             actor: [String: Any] = ["kind": "member", "id": "m-laifu"],
                             text: String = "hi") -> [String: Any] {
        ["room_id": room, "seq": seq, "event_id": "ev-\(seq)", "kind": kind, "actor": actor,
         "authority_epoch": 1, "payload": ["text": text, "thread_id": "main"], "created_at": 1_790_000_000.0 + Double(seq)]
    }

    func testCopiesListReadsHostMembersYoursAndState() async throws {
        let client = RoomCopiesClient { path, method, body, _ in
            XCTAssertEqual(path, "/api/plugins/conduit_push/rooms/copies", "the list takes no profile")
            XCTAssertEqual(method, "GET")
            XCTAssertNil(body)
            return ["ok": true, "copies": [
                self.copiesCopy(working: true),
                // One without a room id, Link or name is left out.
                ["room_id": "", "link": "lk", "name": "x", "status": "started"],
                ["room_id": "r", "name": "x", "status": "started"],
                ["room_id": "r", "link": "lk", "name": "", "status": "started"],
            ]]
        }
        let copies = try await client.copies()
        XCTAssertEqual(copies.count, 1)
        let copy = try XCTUnwrap(copies.first)
        XCTAssertEqual(copy.id, "lk1a2b3c4d5e6f/conduit-9")
        XCTAssertEqual(copy.name, "Zoo trip")
        XCTAssertEqual(copy.from, "Furina")
        XCTAssertEqual(copy.members.map(\.memberID), ["m-nahida", "m-kuro", "m-laifu"])
        XCTAssertEqual(copy.members.map(\.owner), [nil, "Eric", "Mona"])
        XCTAssertEqual(copy.yours, [RoomCopy.Agent(memberID: "m-kuro", profile: "research", handle: "kuro")])
        XCTAssertEqual(copy.status, "started")
        XCTAssertFalse(copy.isOver)
        XCTAssertEqual(copy.lastSeq, 3)
        XCTAssertEqual(copy.updatedAt, 1_790_000_100.5)

        // The room screen's room: your agent is yours, by its profile; the
        // others are on another Hermes, each with its owner, the host for
        // its own.
        let room = copy.room
        XCTAssertEqual(room.roomID, "conduit-9")
        XCTAssertEqual(room.members.map(\.isPeer), [true, false, true])
        XCTAssertEqual(room.members.map(\.owner), ["Furina", nil, "Mona"])
        XCTAssertEqual(room.members.map(\.profile), [nil, "research", nil])
        XCTAssertFalse(room.isDisbanded)
        // Without a name for the host's Link, its own agents have no owner.
        let unnamed = try XCTUnwrap(RoomCopiesClient.copy(copiesCopy(from: "")))
        XCTAssertNil(unnamed.room.members[0].owner)

        XCTAssertEqual(copy.out, [:], "an older plugin names nobody out")

        // Who's out, as the home said (plugin 0.166): out of the To row and
        // @mentions; a reason this app predates is left as in.
        var object = copiesCopy()
        object["out"] = ["m-laifu": "removed", "m-nahida": "gone"]
        let told = try XCTUnwrap(RoomCopiesClient.copy(object))
        XCTAssertEqual(told.out, ["m-laifu": .removed])
        XCTAssertEqual(told.room.members.map(\.out), [nil, nil, .removed])
        XCTAssertEqual(GroupRoomRecipients.pickable(told.room.members).compactMap(\.handle), ["nahida", "kuro"])

        // In it with none of your agents (Just me): read it, post in it, leave it.
        XCTAssertFalse(told.justMe)
        var alone = copiesCopy()
        alone["yours"] = [[String: Any]]()
        alone["just_me"] = true
        let justMe = try XCTUnwrap(RoomCopiesClient.copy(alone))
        XCTAssertTrue(justMe.justMe)
        XCTAssertEqual(RoomLeaveText.leaveMessage(justMe), AppLocalization.string(
            "You stop getting this room, and \(justMe.from) is told. Your copy of it stays until you delete it.", table: .rooms))

        XCTAssertThrowsError(try RoomCopiesClient.parseList(["ok": false, "copies": [[String: Any]]()]))
        XCTAssertThrowsError(try RoomCopiesClient.parseList(["ok": true]))
    }

    func testACopysRowSaysWhoHostsItAndHowItStands() throws {
        func line(_ object: [String: Any]) throws -> String {
            RoomCopyText.line(for: try XCTUnwrap(RoomCopiesClient.copy(object)))
        }
        let host = "Furina"
        let count = 3
        let members = AppLocalization.string("\(count) members")
        let hostedBy = AppLocalization.string("Hosted by \(host)", table: .rooms)
        let elsewhere = AppLocalization.string("Hosted elsewhere", table: .rooms)
        XCTAssertEqual(try line(copiesCopy()), AppLocalization.string("\(hostedBy) · \(members)"))
        XCTAssertEqual(try line(copiesCopy(working: true)), AppLocalization.string("Hosted by \(host) · working…", table: .rooms))
        XCTAssertEqual(try line(copiesCopy(from: "")), AppLocalization.string("\(elsewhere) · \(members)"))
        XCTAssertEqual(try line(copiesCopy(from: "", working: true)), AppLocalization.string("Hosted elsewhere · working…", table: .rooms))
        XCTAssertEqual(try line(copiesCopy(status: "ended", reason: "disbanded")), AppLocalization.string("Ended"))
        XCTAssertEqual(try line(copiesCopy(status: "left", yours: [])), AppLocalization.string("Your agents left", table: .rooms))
        var leftAlone = copiesCopy(status: "left", yours: [])
        leftAlone["just_me"] = true
        XCTAssertEqual(try line(leftAlone), AppLocalization.string("You left", table: .rooms), "a Just me guest brought no agents")
        // Taken out, the room goes on without them: it didn't end.
        XCTAssertEqual(try line(copiesCopy(status: "ended", reason: "removed", yours: [])),
                       AppLocalization.string("\(host) took your agents out", table: .rooms))
        XCTAssertEqual(try line(copiesCopy(status: "ended", reason: "removed", from: "", yours: [])),
                       AppLocalization.string("Your agents were taken out", table: .rooms))
        XCTAssertTrue(try XCTUnwrap(RoomCopiesClient.copy(copiesCopy(status: "ended"))).isOver)
        XCTAssertTrue(try XCTUnwrap(RoomCopiesClient.copy(copiesCopy(status: "left"))).isOver)

        // In the composer's place, when it can't be posted in.
        let copy = try XCTUnwrap(RoomCopiesClient.copy(copiesCopy()))
        XCTAssertEqual(RoomCopyText.readOnly(for: copy, canPost: false),
                       AppLocalization.string("Hosted by \(host). Update the Conduit plugin on your Hermes to post in it.", table: .rooms))
        XCTAssertEqual(RoomCopyText.readOnly(for: copy, canPost: true),
                       AppLocalization.string("Hosted by \(host). You can read it here.", table: .rooms))
        XCTAssertEqual(RoomCopyText.host(for: copy), AppLocalization.string("Hosted by \(host)", table: .rooms))
        XCTAssertEqual(RoomCopyText.hostName(for: copy), "Furina")
    }

    @MainActor
    func testAnInviteWithACopyIsNotListed() async throws {
        let routes = CopiesRoutes(copies: [copiesCopy()])
        routes.invites = [
            ["room_id": "conduit-9", "link": "lk1a2b3c4d5e6f", "name": "Zoo trip", "status": "started", "from": "Furina",
             "joined": [["profile": "research", "display_name": "Kuro"]],
             "gone": [["profile": "writer", "handle": "quill", "display_name": "Quill", "reason": "left"]]],
            ["room_id": "conduit-8", "link": "lk1a2b3c4d5e6f", "name": "Picnic", "status": "waiting", "from": "Furina"],
        ]
        let appState = try copiesAppState(routes)
        copiesConnect(appState)
        appState.applyNotifierPluginReport(copiesPluginReport)
        await appState.refreshGroupChatSupport()
        await copiesWait("the copies read", until: { appState.linkedRoomCopyRows.count == 1 })
        XCTAssertEqual(appState.linkedRoomInviteRows.map(\.roomID), ["conduit-8"], "the copy is the room now")
        XCTAssertEqual(appState.linkedRoomInvite("lk1a2b3c4d5e6f/conduit-9")?.gone.map(\.profile), ["writer"])
    }

    @MainActor
    func testAnInviteThatStartedReadsTheCopiesSoTheRoomShows() async throws {
        // Eric's guest phone (2026-11-07): joined, the room started on the
        // host and the guest's Hermes made its copy, but Group Chats kept the
        // old copies until Bots Home loaded again.
        let routes = CopiesRoutes(copies: [])
        routes.invites = [
            ["room_id": "conduit-9", "link": "lk1a2b3c4d5e6f", "name": "Zoo trip", "status": "joined", "from": "Furina",
             "joined": [["profile": "research", "display_name": "Kuro"]]],
        ]
        let appState = try copiesAppState(routes)
        copiesConnect(appState)
        appState.applyNotifierPluginReport(copiesPluginReport)
        await appState.refreshGroupChatSupport()
        await copiesWait("the invites read", until: { appState.linkedRoomInviteRows.count == 1 })
        XCTAssertEqual(appState.linkedRoomCopyRows.count, 0)

        routes.invites[0]["status"] = "started"
        routes.copies = [copiesCopy()]
        let reads = routes.copiesReads
        await appState.refreshLinkedRoomInvites()
        XCTAssertEqual(routes.copiesReads, reads + 1, "a started invite with no copy reads the copies")
        XCTAssertEqual(appState.linkedRoomCopyRows.count, 1)
        XCTAssertEqual(appState.linkedRoomInviteRows.count, 0, "the copy is the room now")

        await appState.refreshLinkedRoomInvites()
        XCTAssertEqual(routes.copiesReads, reads + 1, "its copy is there: no more copies reads")
    }

    @MainActor
    func testBotsHomesTalkingTickReadsTheCopiesSoACopysRingFollowsItsWork() async throws {
        let routes = CopiesRoutes(copies: [copiesCopy(working: true)])
        let appState = try copiesAppState(routes)
        copiesConnect(appState)
        appState.applyNotifierPluginReport(copiesPluginReport)
        await appState.refreshGroupChatSupport()
        await copiesWait("the copies read", until: { appState.linkedRoomCopyRows.first?.state.working == true })

        routes.copies = [copiesCopy(working: false)]
        let reads = routes.copiesReads
        await appState.refreshTalkingRoomsIfDue(every: .seconds(12))
        XCTAssertEqual(routes.copiesReads, reads + 1, "the tick reads the copies too")
        XCTAssertEqual(appState.linkedRoomCopyRows.first?.state.working, false, "its ring goes when its work does")
    }

    /// A dictation Retry in an open room hosted elsewhere: the words reach
    /// the draft its composer reads, kept by the copy's Link too.
    @MainActor
    func testRetriedDictationWordsReachAnOpenCopysDraft() async throws {
        let routes = CopiesRoutes(copies: [copiesCopy(lastSeq: 1)])
        routes.events = [copiesEvent(1)]
        let appState = try copiesAppState(routes)
        copiesConnect(appState)
        appState.applyNotifierPluginReport(copiesPluginReport)
        await appState.refreshGroupChatSupport()
        await appState.openRoomCopy(try XCTUnwrap(appState.linkedRoomCopyRows.first))
        let surface = try XCTUnwrap(appState.activeRoomSurface)
        appState.saveActiveRoomDraft("half a thought")

        XCTAssertTrue(appState.appendToRoomDraft("and the rest", dashboardID: surface.dashboardID, roomID: surface.room.roomID))
        XCTAssertEqual(appState.activeRoomDraft(), "half a thought and the rest")
    }

    /// A room someone else hosts draws its pictures and files only once
    /// your own host keeps them (plugin 0.149+, `room-files-linked`): its
    /// messages name the home's paths, which your host reads from its copy.
    @MainActor
    func testACopysRoomFilesReadOnlyWhereYourHostKeepsThem() async throws {
        let routes = CopiesRoutes(copies: [copiesCopy(lastSeq: 1)])
        routes.events = [copiesEvent(1)]
        let appState = try copiesAppState(routes)
        copiesConnect(appState)
        var report = copiesPluginReport
        let reads = [GroupRoomFilesClient.pictureCapability, GroupRoomFilesClient.readCapability]
        report["capabilities"] = (report["capabilities"] as? [String] ?? []) + reads
        appState.applyNotifierPluginReport(report)
        await appState.refreshGroupChatSupport()
        await appState.openRoomCopy(try XCTUnwrap(appState.linkedRoomCopyRows.first))
        XCTAssertNotNil(appState.activeRoomSurface?.copy)
        XCTAssertNil(appState.roomFilePicturesResolver, "a 0.143 host doesn't keep another host's files")
        XCTAssertNil(appState.roomFileReadsResolver)

        report["capabilities"] = (report["capabilities"] as? [String] ?? []) + [GroupRoomFilesClient.linkedCapability]
        appState.applyNotifierPluginReport(report)
        let pictures = try XCTUnwrap(appState.roomFilePicturesResolver, "your host reads the home's paths from its copy")
        XCTAssertTrue(appState.roomFileReadsResolver === pictures)
    }

    @MainActor
    func testCopyGapKeepsRosterFromEitherPageAndRetriesAFailedTail() async throws {
        for (inDelta, fail) in [(true, false), (false, false), (true, true), (false, true)] {
            let routes = CopiesRoutes(copies: [copiesCopy(lastSeq: 1)])
            routes.events = [copiesEvent(1)]
            routes.people = ["ok": true, "people": [[String: Any]]()]
            let app = try copiesAppState(routes)
            copiesConnect(app)
            app.applyNotifierPluginReport(copiesPluginReport)
            await app.refreshGroupChatSupport()
            let copy = try XCTUnwrap(app.linkedRoomCopyRows.first)
            await app.openRoomCopy(copy)
            defer { app.closeGroupRoom() }
            await copiesWait("opening people", until: { !routes.peopleReads.isEmpty })
            let before = routes.peopleReads.count
            routes.events = [copiesEvent(3, kind: inDelta ? "room.members_changed" : "room.updated")]
            routes.replacementTail = [copiesEvent(4, kind: (inDelta || fail) ? "room.updated" : "room.members_changed")]
            routes.failTail = fail
            await app.pollActiveRoom()
            await copiesWait("gap people", until: { !app.activeRoomPeopleRereading })
            XCTAssertEqual(routes.peopleReads.count, before + 1)
            if fail {
                XCTAssertEqual(app.activeRoomReplay.cursor, 1)
                routes.failTail = false
                routes.events = [copiesEvent(3, kind: "room.updated")]
                await app.pollActiveRoom()
                XCTAssertEqual(routes.peopleReads.count, before + 1)
            }
            XCTAssertEqual(app.activeRoomReplay.cursor, 4)
        }
    }

    @MainActor
    func testACopyOpensFromItsLogAndPollsAfterTheCursor() async throws {
        let routes = CopiesRoutes(copies: [copiesCopy(lastSeq: 2)])
        routes.events = [copiesEvent(1, kind: "message.user", actor: ["kind": "user", "id": "furina"]), copiesEvent(2)]
        let appState = try copiesAppState(routes)
        copiesConnect(appState)
        appState.applyNotifierPluginReport(copiesPluginReport)
        await appState.refreshGroupChatSupport()
        let copy = try XCTUnwrap(appState.linkedRoomCopyRows.first)

        await appState.openRoomCopy(copy)
        let surface = try XCTUnwrap(appState.activeRoomSurface)
        XCTAssertEqual(surface.copy?.id, copy.id)
        XCTAssertEqual(surface.room.name, "Zoo trip")
        XCTAssertEqual(appState.activeRoomReplay.events.map(\.seq), [1, 2])
        XCTAssertEqual(routes.logReads.first?.since, 0, "the tail: from the last seq less the window")
        XCTAssertEqual(routes.logReads.first?.limit, GroupRoomReplay.tailWindow)
        XCTAssertTrue(appState.isPollingActiveRoom)

        // A tick reads after the cursor and adopts what's new.
        routes.events.append(copiesEvent(3, text: "more"))
        routes.copies = [copiesCopy(lastSeq: 3)]
        await appState.pollActiveRoom()
        XCTAssertEqual(routes.logReads.last?.since, 2)
        XCTAssertEqual(appState.activeRoomReplay.events.map(\.seq), [1, 2, 3])

        // Nothing goes to the gateway from it: no send.
        let sent = await appState.sendGroupRoomMessage("hello")
        XCTAssertFalse(sent)
        XCTAssertFalse(appState.canQuoteIntoRoom(), "no composer to quote or mention into")
        await appState.disbandActiveRoom()
        XCTAssertNotNil(appState.activeRoomSurface, "a room someone else hosts isn't yours to disband")

        appState.closeGroupRoom()
        XCTAssertNil(appState.activeRoomSurface)
    }

    /// With Read replies aloud on, a copy's opening tail isn't read; the
    /// messages after it are, the first message of an empty copy included,
    /// and after a failed open only those after the retried tail.
    @MainActor
    func testACopysOpeningTailMarksWhereNewMessagesStart() async throws {
        let routes = CopiesRoutes(copies: [copiesCopy(lastSeq: 0)])
        routes.events = []
        let appState = try copiesAppState(routes, readRepliesAloud: true)
        var queued: [String] = []
        appState.roomReadAloudQueueOverride = { id, _ in queued.append(id) }
        copiesConnect(appState)
        appState.applyNotifierPluginReport(copiesPluginReport)
        await appState.refreshGroupChatSupport()
        await appState.openRoomCopy(try XCTUnwrap(appState.linkedRoomCopyRows.first))
        XCTAssertEqual(appState.activeRoomReplay.events, [])
        XCTAssertTrue(appState.activeRoomCopyTailRead, "an empty copy's first message is new")
        routes.events = [copiesEvent(1, text: "first")]
        routes.copies = [copiesCopy(lastSeq: 1)]
        await appState.pollActiveRoom()
        XCTAssertEqual(queued, [AppState.roomReadAloudID(roomID: "conduit-9", eventID: "ev-1")])
        routes.events.append(copiesEvent(2, text: "second"))
        routes.copies = [copiesCopy(lastSeq: 2)]
        await appState.pollActiveRoom()
        XCTAssertEqual(queued.count, 2)
        XCTAssertEqual(queued.last, AppState.roomReadAloudID(roomID: "conduit-9", eventID: "ev-2"))
        appState.closeGroupRoom()

        // A failed opening read: nothing is new until the tail comes, and
        // the tail itself isn't read.
        let failing = CopiesRoutes(copies: [copiesCopy(lastSeq: 2)])
        failing.events = [copiesEvent(1), copiesEvent(2)]
        failing.failingLogReads = 1
        let other = try copiesAppState(failing, readRepliesAloud: true)
        var otherQueued: [String] = []
        other.roomReadAloudQueueOverride = { id, _ in otherQueued.append(id) }
        copiesConnect(other)
        other.applyNotifierPluginReport(copiesPluginReport)
        await other.refreshGroupChatSupport()
        await other.openRoomCopy(try XCTUnwrap(other.linkedRoomCopyRows.first))
        XCTAssertFalse(other.activeRoomCopyTailRead)
        await other.pollActiveRoom()
        XCTAssertTrue(other.activeRoomCopyTailRead)
        XCTAssertEqual(other.activeRoomReplay.events.map(\.seq), [1, 2])
        XCTAssertEqual(otherQueued, [], "the retried tail isn't read aloud")
        failing.events.append(copiesEvent(3, text: "after"))
        failing.copies = [copiesCopy(lastSeq: 3)]
        await other.pollActiveRoom()
        XCTAssertEqual(otherQueued, [AppState.roomReadAloudID(roomID: "conduit-9", eventID: "ev-3")])
        other.closeGroupRoom()
    }

    @MainActor
    func testAFailedOpeningReadReadsTheTailAgainNotTheFirstEvents() async throws {
        let routes = CopiesRoutes(copies: [copiesCopy(lastSeq: 300)])
        routes.events = (1...300).map { copiesEvent($0) }
        routes.failingLogReads = 1
        let appState = try copiesAppState(routes)
        copiesConnect(appState)
        appState.applyNotifierPluginReport(copiesPluginReport)
        await appState.refreshGroupChatSupport()
        await appState.openRoomCopy(try XCTUnwrap(appState.linkedRoomCopyRows.first))
        XCTAssertEqual(appState.activeRoomReplay.events, [])
        XCTAssertTrue(appState.isPollingActiveRoom)

        await appState.pollActiveRoom()
        XCTAssertEqual(routes.logReads.last?.since, 300 - GroupRoomReplay.tailWindow)
        XCTAssertEqual(appState.activeRoomReplay.events.last?.seq, 300)
        XCTAssertNil(appState.errorMessage)
        appState.closeGroupRoom()
    }

    @MainActor
    func testACopysStateIsTheRoomsDriverStatus() async throws {
        let routes = CopiesRoutes(copies: [copiesCopy(working: true)])
        let appState = try copiesAppState(routes)
        copiesConnect(appState)
        appState.applyNotifierPluginReport(copiesPluginReport)
        await appState.refreshGroupChatSupport()
        await appState.openRoomCopy(try XCTUnwrap(appState.linkedRoomCopyRows.first))

        let driver = try XCTUnwrap(appState.activeRoomDriverStatus)
        XCTAssertTrue(driver.working)
        XCTAssertEqual(driver.pendingApprovals, [], "the home's approvals never come")
        XCTAssertEqual(appState.activeRoomResponder?.memberID, "m-laifu")
        XCTAssertEqual(appState.activeRoomResponderState, .responding, "its turn is running")
        let laifu = try XCTUnwrap(appState.activeRoomSurface?.room.members.first { $0.memberID == "m-laifu" })
        XCTAssertEqual(driver.routeStatus(for: laifu), .unreachable)

        // A tick the log brings nothing in reads the copy again.
        routes.copies = [copiesCopy(working: false)]
        let reads = routes.copiesReads
        await appState.pollActiveRoom()
        XCTAssertEqual(routes.copiesReads, reads + 1)
        XCTAssertEqual(appState.activeRoomDriverStatus?.working, false)
    }

    @MainActor
    func testAnEndedCopyStopsPolling() async throws {
        let routes = CopiesRoutes(copies: [copiesCopy()])
        let appState = try copiesAppState(routes)
        copiesConnect(appState)
        appState.applyNotifierPluginReport(copiesPluginReport)
        await appState.refreshGroupChatSupport()
        await appState.openRoomCopy(try XCTUnwrap(appState.linkedRoomCopyRows.first))
        XCTAssertTrue(appState.isPollingActiveRoom)

        routes.copies = [copiesCopy(status: "ended", reason: "disbanded")]
        await appState.pollActiveRoom()
        XCTAssertEqual(appState.activeRoomSurface?.copy?.status, "ended")
        XCTAssertFalse(appState.isPollingActiveRoom, "nothing more comes")

        // Opened again once it ended, it isn't polled.
        await appState.openRoomCopy(try XCTUnwrap(appState.linkedRoomCopyRows.first))
        XCTAssertNotNil(appState.activeRoomSurface)
        XCTAssertFalse(appState.isPollingActiveRoom)
    }

    @MainActor
    func testYourApprovalsInACopyShowInItsRoom() async throws {
        let routes = CopiesRoutes(copies: [copiesCopy()])
        let approval: [String: Any] = [
            "run_id": "run_a1", "request_id": "req-1", "room_id": "conduit-9", "link": "lk1a2b3c4d5e6f",
            "room": "Zoo trip", "from": "Furina", "agent": ["profile": "research", "handle": "kuro", "display_name": "Kuro"],
            "description": "Run a shell command", "command": "ls", "choices": ["once", "deny"], "session_key": NSNull(),
        ]
        var elsewhere = approval
        elsewhere["room_id"] = "conduit-1"
        elsewhere["run_id"] = "run_b2"
        routes.approvals = [approval, elsewhere]
        let appState = try copiesAppState(routes)
        copiesConnect(appState)
        appState.applyNotifierPluginReport(copiesPluginReport)
        await appState.refreshGroupChatSupport()
        XCTAssertEqual(appState.activeRoomCopyApprovals, [], "no room open")
        await appState.openRoomCopy(try XCTUnwrap(appState.linkedRoomCopyRows.first))
        XCTAssertEqual(appState.activeRoomCopyApprovals.map(\.id), ["run_a1/req-1"], "only this room's")
        XCTAssertEqual(appState.activeRoomPendingApprovals, [], "no card of the home's")

        // Answered here, it stays gone though a read still lists it.
        let answered = await appState.answerLinkedRoomApproval(appState.activeRoomCopyApprovals[0], choice: "once")
        XCTAssertEqual(answered, .sent)
        await appState.pollActiveRoom()
        XCTAssertEqual(routes.approvals.count, 2, "the plugin still lists it")
        XCTAssertEqual(appState.activeRoomCopyApprovals, [])
        XCTAssertEqual(appState.linkedRoomApprovalRows.map(\.id), ["run_b2/req-1"])
    }

    @MainActor
    func testAnApprovalWithoutItsLinkShowsOnlyWhereItsRoomIdIsOne() async throws {
        // Room ids are only unique per host: two Links' rooms can share one.
        let routes = CopiesRoutes(copies: [copiesCopy(), copiesCopy(link: "lk9z8y7x6w5v4u")])
        routes.approvals = [[
            "run_id": "run_a1", "request_id": "req-1", "room_id": "conduit-9", "link": NSNull(),
            "room": "Zoo trip", "from": "Furina", "agent": ["profile": "research", "handle": "kuro"],
            "description": "Run a shell command", "command": "ls", "choices": ["once", "deny"], "session_key": NSNull(),
        ]]
        let appState = try copiesAppState(routes)
        copiesConnect(appState)
        appState.applyNotifierPluginReport(copiesPluginReport)
        await appState.refreshGroupChatSupport()
        XCTAssertEqual(appState.linkedRoomCopyRows.count, 2)
        await appState.openRoomCopy(appState.linkedRoomCopyRows[0])
        XCTAssertEqual(appState.activeRoomCopyApprovals, [], "it could be either room's")

        routes.copies = [copiesCopy()]
        await appState.refreshGroupChatSupport()
        await appState.openRoomCopy(try XCTUnwrap(appState.linkedRoomCopyRows.first))
        XCTAssertEqual(appState.activeRoomCopyApprovals.map(\.id), ["run_a1/req-1"], "the only room with that id")
    }

    @MainActor
    func testOwnersComeFromPeopleInYourOwnRoom() async throws {
        let routes = CopiesRoutes(copies: [])
        routes.people = ["ok": true, "room_id": "conduit-5", "home": NSNull(), "members": [
            ["member_id": "m-nahida", "handle": "nahida", "display_name": "Nahida", "owner": NSNull(), "status": "in"],
            ["member_id": "m-laifu", "handle": "laifu", "display_name": "Laifu", "owner": "Mona", "status": "in"],
        ]]
        let room = GroupRoom(
            roomID: "conduit-5", name: "Picnic",
            members: [
                GroupMember(memberID: "m-nahida", profile: "nahida", handle: "nahida", displayName: "Nahida",
                            target: ["kind": .string("local")], extra: [:]),
                GroupMember(memberID: "m-laifu", profile: nil, handle: "laifu", displayName: "Laifu",
                            target: ["kind": .string("peer")], extra: [:]),
            ],
            authorityGatewayID: "gw-a", authorityEpoch: 1, revision: 1, createdAt: 0, updatedAt: 0,
            disbandedAt: nil, latestSeq: 0
        )
        let appState = try copiesAppState(routes, room: room)
        copiesConnect(appState)
        appState.applyNotifierPluginReport(copiesPluginReport)
        await appState.refreshGroupChatSupport()
        await appState.openGroupRoom(room)
        await copiesWait("the owners read", until: {
            appState.activeRoomPeople["m-laifu"] == RoomPerson(owner: "Mona", isYours: false, out: nil)
        })
        XCTAssertEqual(routes.peopleReads, ["/api/plugins/conduit_push/rooms/people?room_id=conduit-5"])
        XCTAssertEqual(appState.activeRoomMembers.map(\.owner), [nil, "Mona"])
        XCTAssertEqual(appState.activeRoomMembers.map { GroupRoomTurns.ownerLine(of: $0) },
                       [AppLocalization.string("Your agent", table: .rooms), AppLocalization.string("Mona's agent")])

        // A room of only your own agents reads nobody.
        appState.closeGroupRoom()
        XCTAssertEqual(appState.activeRoomPeople, [:])
    }

    func testAnotherPersonsAgentIsNamedWithItsOwner() throws {
        let copy = try XCTUnwrap(RoomCopiesClient.copy(copiesCopy()))
        let members = copy.room.members
        let name = "Laifu"
        let owner = "Mona"
        XCTAssertEqual(members[2].displayName, name)
        XCTAssertEqual(GroupRoomTurns.shownOwner(of: members[2]), owner)
        XCTAssertNil(GroupRoomTurns.shownOwner(of: members[1]), "your own agent shows no owner")
        XCTAssertNil(GroupRoomTurns.shownOwner(of: nil))
        XCTAssertEqual(GroupRoomTurns.ownerLine(of: members[0]), AppLocalization.string("Furina's agent"))
        XCTAssertEqual(GroupRoomTurns.ownerLine(of: members[1]), AppLocalization.string("Your agent", table: .rooms))
        let unnamed = try XCTUnwrap(RoomCopiesClient.copy(copiesCopy(from: ""))).room.members[0]
        XCTAssertEqual(GroupRoomTurns.ownerLine(of: unnamed), AppLocalization.string("On another Hermes", table: .rooms))
        // Renamed by your roster, it keeps its owner.
        XCTAssertEqual(GroupRoomTurns.members(members, namedBy: []).map(\.owner), ["Furina", nil, "Mona"])
        // A room of only your own Hermes draws every bot as yours: no owner
        // chip, and Group Info names the Hermes it lives on.
        XCTAssertNil(GroupRoomTurns.shownOwner(of: members[2], ownHermes: true))
        XCTAssertEqual(GroupRoomTurns.ownerLine(of: members[0], ownHermes: true),
                       AppLocalization.string("Your agent, on \("Furina")", table: .rooms))
        XCTAssertEqual(GroupRoomTurns.ownerLine(of: members[1], ownHermes: true), AppLocalization.string("Your agent", table: .rooms))
        XCTAssertEqual(GroupRoomTurns.ownerLine(of: unnamed, ownHermes: true),
                       AppLocalization.string("Your agent, on your other Hermes", table: .rooms))
        XCTAssertEqual(RoomLeaveText.takeOutOwnMessage("Laifu"),
                       AppLocalization.string("\("Laifu") stops taking part, and your other Hermes is told.", table: .rooms))
    }

    @MainActor
    func testDeletingAnEndedCopyForgetsEachAgentsChatsThenTheCopy() async throws {
        let routes = CopiesRoutes(copies: [copiesCopy(status: "ended", reason: "disbanded")])
        routes.events = [copiesEvent(1)]
        routes.invites = [
            ["room_id": "conduit-9", "link": "lk1a2b3c4d5e6f", "name": "Zoo trip", "status": "ended", "from": "Furina",
             "reason": "disbanded",
             "joined": [["profile": "research", "display_name": "Kuro"]],
             "gone": [["profile": "default", "handle": "quill", "display_name": "Quill", "reason": "left"]]],
        ]
        let appState = try copiesAppState(routes)
        copiesConnect(appState)
        appState.applyNotifierPluginReport(copiesPluginReport)
        await appState.refreshGroupChatSupport()
        let copy = try XCTUnwrap(appState.linkedRoomCopyRows.first)
        await appState.openRoomCopy(copy)
        // What the phone keeps of it goes too, and closing its room screen
        // doesn't keep it again.
        let dashboardID = try XCTUnwrap(appState.activeDashboardID)
        let route = AppState.KeptRoute.groupRoomLog(copy.id)
        let store = appState.offlineChatCache
        defer { store.removeDashboard(dashboardID) }
        appState.keepOpenRoomOnPhone()
        store.waitForPendingWrites()
        XCTAssertNotNil(store.keptAnswer(route, dashboardID: dashboardID, profile: AppState.KeptRoute.everyProfile))

        let result = await appState.deleteLinkedRoomCopy(copy)
        XCTAssertEqual(result, .deleted)
        store.waitForPendingWrites()
        XCTAssertNil(store.keptAnswer(route, dashboardID: dashboardID, profile: AppState.KeptRoute.everyProfile))
        XCTAssertEqual(routes.deletes, [
            "/api/plugins/conduit_push/rooms/sessions?room_id=conduit-9&profile=research",
            "/api/plugins/conduit_push/rooms/sessions?room_id=conduit-9",
            "/api/plugins/conduit_push/rooms/copies?room_id=conduit-9",
        ], "each agent's chats (the default profile's without a profile), then the copy")
        XCTAssertEqual(appState.linkedRoomCopyRows, [])
        XCTAssertEqual(appState.linkedRoomInviteRows, [], "its ended invite doesn't take its row back")
        XCTAssertNil(appState.activeRoomSurface, "its room screen closes")
    }

    /// A joined room opened offline on the phone's events reads who's who
    /// once Hermes is back, as opening it online does.
    @MainActor
    func testACopyOpenedOfflineReadsItsPeopleOnceConnected() async throws {
        let routes = CopiesRoutes(copies: [copiesCopy(lastSeq: 1)])
        routes.events = [copiesEvent(1)]
        routes.people = ["ok": true, "people": [[String: Any]]()]
        let appState = try copiesAppState(routes)
        copiesConnect(appState)
        appState.applyNotifierPluginReport(copiesPluginReport)
        await appState.refreshGroupChatSupport()
        let dashboardID = try XCTUnwrap(appState.activeDashboardID)
        let store = appState.offlineChatCache
        defer { store.removeDashboard(dashboardID) }
        let copy = try XCTUnwrap(appState.linkedRoomCopyRows.first)
        await appState.openRoomCopy(copy)
        await copiesWait("opening people", until: { !routes.peopleReads.isEmpty })
        appState.isConnected = false
        appState.closeGroupRoom()
        store.waitForPendingWrites()

        await appState.openRoomCopy(copy)
        XCTAssertNotNil(appState.activeRoomSavedAt)
        XCTAssertEqual(appState.activeRoomReplay.events.map(\.seq), [1])
        let reads = routes.peopleReads.count

        appState.isConnected = true
        await appState.pollActiveRoom()
        XCTAssertNil(appState.activeRoomSavedAt)
        await copiesWait("people once connected", until: { routes.peopleReads.count > reads })
        appState.closeGroupRoom()

        // On a connection still up that doesn't answer, it opens on them too.
        routes.failingLogReads = 1
        await appState.openRoomCopy(copy)
        XCTAssertEqual(appState.activeRoomReplay.events.map(\.seq), [1])
        XCTAssertNotNil(appState.activeRoomSavedAt)
        XCTAssertNil(appState.errorMessage)
        await appState.pollActiveRoom()
        XCTAssertNil(appState.activeRoomSavedAt)
        appState.closeGroupRoom()
    }

    @MainActor
    func testARefusedDeleteKeepsTheCopy() async throws {
        let routes = CopiesRoutes(copies: [copiesCopy(status: "left", yours: [])])
        routes.refusesSessionDeletes = true
        routes.invites = [
            ["room_id": "conduit-9", "link": "lk1a2b3c4d5e6f", "name": "Zoo trip", "status": "left", "from": "Furina",
             "gone": [["profile": "research", "handle": "kuro", "display_name": "Kuro", "reason": "left"]]],
        ]
        let appState = try copiesAppState(routes)
        copiesConnect(appState)
        appState.applyNotifierPluginReport(copiesPluginReport)
        await appState.refreshGroupChatSupport()
        let copy = try XCTUnwrap(appState.linkedRoomCopyRows.first)

        let result = await appState.deleteLinkedRoomCopy(copy)
        XCTAssertEqual(result, .refused(AppLocalization.string("Could not delete this room: \(CopiesRoutes.going)", table: .rooms)))
        XCTAssertEqual(routes.deletes.count, 1, "the copy isn't deleted after a refusal")
        XCTAssertEqual(appState.linkedRoomCopyRows.map(\.id), [copy.id])
    }

    @MainActor
    func testDeletingALeftCopyReadsItsInviteForTheAgentsThatLeft() async throws {
        let routes = CopiesRoutes(copies: [copiesCopy(status: "left", yours: [])])
        let appState = try copiesAppState(routes)
        copiesConnect(appState)
        appState.applyNotifierPluginReport(copiesPluginReport)
        await appState.refreshGroupChatSupport()
        let copy = try XCTUnwrap(appState.linkedRoomCopyRows.first)
        // The invite comes after the last read: only it says who left.
        routes.invites = [
            ["room_id": "conduit-9", "link": "lk1a2b3c4d5e6f", "name": "Zoo trip", "status": "left", "from": "Furina",
             "gone": [["profile": "research", "handle": "kuro", "display_name": "Kuro", "reason": "left"]]],
        ]

        let result = await appState.deleteLinkedRoomCopy(copy)
        XCTAssertEqual(result, .deleted)
        XCTAssertEqual(routes.deletes, [
            "/api/plugins/conduit_push/rooms/sessions?room_id=conduit-9&profile=research",
            "/api/plugins/conduit_push/rooms/copies?room_id=conduit-9",
        ])
    }

    @MainActor
    func testALeftCopyIsntDeletedWhenItsInviteCantBeRead() async throws {
        let routes = CopiesRoutes(copies: [copiesCopy(status: "left", yours: [])])
        routes.failsInvites = true
        let appState = try copiesAppState(routes)
        copiesConnect(appState)
        appState.applyNotifierPluginReport(copiesPluginReport)
        await appState.refreshGroupChatSupport()
        let copy = try XCTUnwrap(appState.linkedRoomCopyRows.first)

        let result = await appState.deleteLinkedRoomCopy(copy)
        guard case .refused = result else { return XCTFail("deleted without knowing whose chats to delete") }
        XCTAssertEqual(routes.deletes, [], "its agents' chats would stay behind")
        XCTAssertEqual(appState.linkedRoomCopyRows.map(\.id), [copy.id])
    }

    @MainActor
    func testACopyStillGoingCantBeDeleted() async throws {
        let routes = CopiesRoutes(copies: [copiesCopy()])
        let appState = try copiesAppState(routes)
        copiesConnect(appState)
        appState.applyNotifierPluginReport(copiesPluginReport)
        await appState.refreshGroupChatSupport()
        let copy = try XCTUnwrap(appState.linkedRoomCopyRows.first)
        XCTAssertTrue(appState.canDeleteRoomCopies)

        let result = await appState.deleteLinkedRoomCopy(copy)
        XCTAssertEqual(result, .notOver)
        XCTAssertEqual(routes.deletes, [], "nothing is sent")
        XCTAssertEqual(appState.linkedRoomCopyRows.count, 1)
    }

    // MARK: - Helpers

    /// An AppState on defaults of its own, connected to a gateway that
    /// hosts Group Chats with `room`, whose plugin's rooms routes are
    /// `routes`.
    @MainActor
    func copiesAppState(_ routes: CopiesRoutes, room: GroupRoom? = nil,
                        chatResume: ChatResumeLifecycleOperations = .live,
                        readRepliesAloud: Bool = false) throws -> AppState {
        let suite = "GroupChatModelsTests.copies.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        if readRepliesAloud { defaults.set(true, forKey: ReadRepliesAloud.preferenceKey) }
        let operations = GroupChatLifecycleOperations(
            capabilities: { _ in
                GroupCapabilities(protocolVersion: 2, driverReady: true, authorityGatewayID: "gw-a", features: [],
                                  methods: ["groups.list", "groups.create", "groups.state", "groups.send", "groups.log", "groups.disband"],
                                  maxLogLimit: 500)
            },
            list: { _ in (room.map { [$0] } ?? [], nil) },
            state: { _, _ in
                guard let room else { throw URLError(.fileDoesNotExist) }
                let snapshot = routes.ownState ?? room
                routes.duringStateRead?()
                return (snapshot, nil)
            },
            log: { _, _, _, limit in
                if limit != nil, routes.failTail { throw URLError(.timedOut) }
                let events = limit == nil ? routes.ownEvents : (routes.tail ?? routes.ownEvents)
                let latest = events.last?.seq ?? 0
                return GroupLogPage(events: events, cursor: latest, latestSeq: latest, hasMore: false,
                                    authorityGatewayID: "gw-a", authorityEpoch: 1)
            },
            send: { _, _, _, _, _ in
                guard let event = routes.sent else { throw URLError(.badServerResponse) }
                return GroupSendResult(event: event, accepted: true, driverStarted: false)
            },
            roomRoute: { path, method, body, timeout in try await routes.answer(path, method, body, timeout) }
        )
        return AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: chatResume,
            groupChatOperations: operations,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
    }

    @MainActor
    func copiesConnect(_ appState: AppState, url: String = "https://groups.example") {
        appState.client = HermesClient(
            connection: HermesConnection(baseUrl: url, ticket: "groups-test"),
            profile: "default"
        )
        appState.isConnected = true
        _ = appState.adoptDashboard(forNormalizedURL: url)
    }

    /// The plugin's answer once it keeps copies and forgets room chats.
    var copiesPluginReport: [String: Any] {
        ["ok": true, "version": "0.110.0", "capabilities": [
            RoomInvitesClient.capability, RoomApprovalsClient.capability,
            RoomCopiesClient.capability, RoomCopiesClient.forgetCapability,
        ]]
    }

    /// Waits until `condition` holds, failing after a few seconds.
    @MainActor
    func copiesWait(
        _ what: String, until condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line
    ) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), "timed out: \(what)", file: file, line: line)
    }
}

/// The plugin's rooms routes behind an AppState for the copies: the copies,
/// their log, the invites, approvals and people, and the deletes, leaves
/// and removes, kept in order.
@MainActor
final class CopiesRoutes {
    static let going = "This room is still going here; leave it first"

    var copies: [[String: Any]]
    /// The copy's log, for every room.
    var events: [[String: Any]] = []
    /// Your own room's log (`groups.log`).
    var ownEvents: [GroupEvent] = []
    var ownState: GroupRoom?
    var duringStateRead: (() -> Void)?
    var tail: [GroupEvent]?
    var failTail = false
    var sent: GroupEvent?
    var invites: [[String: Any]] = []
    var approvals: [[String: Any]] = []
    var people: [String: Any] = ["ok": false]
    /// Deleting an agent's chats is refused.
    var refusesSessionDeletes = false
    /// The invites read fails.
    var failsInvites = false
    /// The next this many log reads fail.
    var failingLogReads = 0
    var replacementTail: [[String: Any]]?
    private(set) var copiesReads = 0
    private(set) var logReads: [(since: Int, limit: Int)] = []
    private(set) var peopleReads: [String] = []
    private(set) var deletes: [String] = []
    /// POST /rooms/leave's and /rooms/drafts/remove's bodies.
    private(set) var leaves: [[String: Any]] = []
    private(set) var removes: [[String: Any]] = []
    /// Leaving and taking out are refused with this, at this status.
    var refusesLeaving: String?
    var leavingStatus = 409
    /// What `GET /rooms/looks` answers; the next this many fail, and the
    /// next ones each wait this long.
    var looks: [String: Any] = ["ok": false]
    var failingLooksReads = 0
    var looksDelays: [Duration] = []
    private(set) var looksReads = 0
    /// `PUT /rooms/looks`'s bodies; the next this many fail.
    private(set) var looksPuts: [[String: Any]] = []
    var failingLooksPuts = 0
    /// The next PUTs each wait this long.
    var looksPutDelays: [Duration] = []
    /// The next people reads each wait this long, answering what the people
    /// were when they were asked.
    var peopleDelays: [Duration] = []
    var holdPeople: (() async -> Void)?
    /// What `GET /rooms/copies/messages` lists, oldest first.
    var posts: [[String: Any]] = []
    /// What a post is answered: its status and error (sending until set).
    var postStatus = "sending"
    var postError: String?
    /// The next posts fail with a 502.
    var failingPosts = 0
    /// The next post list reads fail with a 502.
    var failingPostLists = 0
    /// POST /rooms/copies/messages's bodies.
    private(set) var postBodies: [[String: Any]] = []
    private(set) var postListReads = 0
    /// What `GET /rooms/chats` lists, and `PUT /rooms/chats`'s bodies.
    var roomChats: [[String: Any]] = []
    private(set) var roomChatPuts: [[String: Any]] = []
    /// The reads of a chat's own record (`GET /api/sessions/{id}`), and
    /// what they fail with (the chat is there until set).
    private(set) var sessionReads: [String] = []
    var sessionError: Error?
    /// The invite a leave answers.
    var leftInvite: [String: Any] = [
        "room_id": "conduit-9", "link": "lk1a2b3c4d5e6f", "name": "Zoo trip", "status": "left", "from": "Furina",
        "gone": [["profile": "research", "handle": "kuro", "display_name": "Kuro", "reason": "left"]],
    ]

    init(copies: [[String: Any]]) {
        self.copies = copies
    }

    func answer(_ path: String, _ method: String, _ body: [String: Any]?, _ timeout: Int?) async throws -> [String: Any] {
        if path.hasPrefix(RoomChatsClient.path) {
            guard method == "PUT", let body else { return ["ok": true, "chats": roomChats] }
            roomChatPuts.append(body)
            let chat: [String: Any] = ["room_id": body["room_id"] ?? "", "chat_id": body["chat_id"] ?? "", "notes_seq": 0]
            roomChats.removeAll { $0["room_id"] as? String == body["room_id"] as? String }
            roomChats.append(chat)
            return ["ok": true, "chat": chat]
        }
        if path.hasPrefix("/api/sessions/"), method == "GET" {
            sessionReads.append(path)
            if let sessionError { throw sessionError }
            return ["id": "chat-old"]
        }
        if method == "DELETE" {
            deletes.append(path)
            if path.hasPrefix(RoomCopiesClient.sessionsPath) {
                if refusesSessionDeletes { throw DashboardTicketBridgeError.http(status: 409, detail: Self.going) }
                return ["ok": true, "deleted": 1, "kept": 0]
            }
            let room = URLComponents(string: path)?.queryItems?.first { $0.name == "room_id" }?.value
            copies.removeAll { $0["room_id"] as? String == room }
            return ["ok": true, "room_id": room ?? "", "forgotten": true]
        }
        if path.hasPrefix("\(RoomCopiesClient.path)/log") {
            let items = URLComponents(string: path)?.queryItems ?? []
            let since = Int(items.first { $0.name == "since_seq" }?.value ?? "") ?? -1
            let limit = Int(items.first { $0.name == "limit" }?.value ?? "") ?? -1
            logReads.append((since, limit))
            if failingLogReads > 0 {
                failingLogReads -= 1
                throw DashboardTicketBridgeError.http(status: 502, detail: "Bad gateway")
            }
            if since == 0, failTail { throw URLError(.timedOut) }
            let events = since == 0 ? (replacementTail ?? self.events) : self.events
            let page = Array(events.filter { ($0["seq"] as? Int ?? 0) > since }.prefix(limit))
            let latest = events.compactMap { $0["seq"] as? Int }.max() ?? 0
            let cursor = (page.last?["seq"] as? Int) ?? since
            return ["ok": true, "events": page, "cursor": cursor, "latest_seq": latest, "has_more": cursor < latest,
                    "authority": ["gateway_id": "gw-home", "epoch": 1]]
        }
        if path.hasPrefix(RoomPostsClient.path) {
            if method == "GET" {
                postListReads += 1
                if failingPostLists > 0 {
                    failingPostLists -= 1
                    throw DashboardTicketBridgeError.http(status: 502, detail: "Bad gateway")
                }
                return ["ok": true, "messages": posts]
            }
            postBodies.append(body ?? [:])
            if failingPosts > 0 {
                failingPosts -= 1
                throw DashboardTicketBridgeError.http(status: 502, detail: "Bad gateway")
            }
            let eventID = body?["event_id"] as? String ?? ""
            let post: [String: Any] = [
                "event_id": eventID, "text": body?["text"] ?? "", "status": postStatus, "seq": NSNull(),
                "error": postError ?? NSNull(), "created_at": 1_790_000_200.0,
            ]
            posts.removeAll { $0["event_id"] as? String == eventID }
            posts.append(post)
            return ["ok": true, "message": post]
        }
        if path.hasPrefix(RoomLooksUpload.path), method == "PUT" {
            looksPuts.append(body ?? [:])
            if !looksPutDelays.isEmpty {
                try await Task.sleep(for: looksPutDelays.removeFirst())
            }
            if failingLooksPuts > 0 {
                failingLooksPuts -= 1
                throw DashboardTicketBridgeError.http(status: 502, detail: "Bad gateway")
            }
            return ["ok": true]
        }
        if path.hasPrefix(RoomLooksUpload.path), method == "GET" {
            looksReads += 1
            let answer = looks
            if !looksDelays.isEmpty {
                try await Task.sleep(for: looksDelays.removeFirst())
            }
            if failingLooksReads > 0 {
                failingLooksReads -= 1
                throw DashboardTicketBridgeError.http(status: 502, detail: "Bad gateway")
            }
            return answer
        }
        if path.hasPrefix(RoomPeople.path) {
            peopleReads.append(path)
            let answer = people
            await holdPeople?()
            if !peopleDelays.isEmpty {
                try await Task.sleep(for: peopleDelays.removeFirst())
            }
            return answer
        }
        switch (path, method) {
        case (RoomCopiesClient.path, "GET"):
            copiesReads += 1
            return ["ok": true, "copies": copies]
        case (RoomDraftsClient.path, "GET"):
            let starts: [String: Any] = ["available": true, "reason": NSNull()]
            return ["ok": true, "drafts": [[String: Any]](), "starts": starts]
        case (RoomInvitesClient.path, "GET"):
            if failsInvites { throw DashboardTicketBridgeError.http(status: 502, detail: "Bad gateway") }
            return ["ok": true, "invites": invites]
        case (RoomApprovalsClient.path, "GET"):
            return ["ok": true, "approvals": approvals]
        case (RoomLeaveClient.leavePath, "POST"):
            leaves.append(body ?? [:])
            if let refusesLeaving { throw DashboardTicketBridgeError.http(status: leavingStatus, detail: refusesLeaving) }
            return ["ok": true, "invite": leftInvite]
        case (RoomLeaveClient.removePath, "POST"):
            removes.append(body ?? [:])
            if let refusesLeaving { throw DashboardTicketBridgeError.http(status: leavingStatus, detail: refusesLeaving) }
            return ["ok": true, "draft": ["room_id": body?["room_id"] ?? ""]]
        case ("\(RoomApprovalsClient.path)/answer", "POST"):
            // Taken, though the list still has it for a read.
            return ["ok": true, "approval": body ?? [:]]
        default:
            throw URLError(.fileDoesNotExist)
        }
    }
}
