import XCTest

@testable import Conduit

/// Taking agents out of rooms over Links (designs/cross-owner-agents, C4b):
/// your agents leave a room someone else hosts, all of them or one, you take
/// another person's agent out of a room you host, and Group Info says who
/// left or was taken out. An extension, so no new class to plan; the routes
/// stand-in is the copies' (GroupChatModelsTests+Copies.swift).
extension GroupChatModelsTests {
    /// The plugin's answer once it takes agents out too.
    private var leavePluginReport: [String: Any] {
        var report = copiesPluginReport
        report["capabilities"] = (report["capabilities"] as? [String] ?? []) + [RoomLeaveClient.capability]
        return report
    }

    /// An AppState with the copies read, on a plugin that reports `report`.
    @MainActor
    private func leaveAppState(
        _ routes: CopiesRoutes, room: GroupRoom? = nil, report: [String: Any]? = nil
    ) async throws -> AppState {
        let appState = try copiesAppState(routes, room: room)
        copiesConnect(appState)
        appState.applyNotifierPluginReport(report ?? leavePluginReport)
        await appState.refreshGroupChatSupport()
        return appState
    }

    /// Your own room, with your Nahida and Mona's Laifu.
    private var leaveOwnRoom: GroupRoom {
        GroupRoom(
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
    }

    /// GET /rooms/people for the own room, with Laifu `status`.
    private func leaveOwnPeople(laifu status: String) -> [String: Any] {
        ["ok": true, "room_id": "conduit-5", "home": NSNull(), "members": [
            ["member_id": "m-nahida", "handle": "nahida", "display_name": "Nahida", "owner": NSNull(), "status": "in"],
            ["member_id": "m-laifu", "handle": "laifu", "display_name": "Laifu", "owner": "Mona", "status": status],
        ]]
    }

    func testPeopleSayWhoIsOutAndWhoIsYours() {
        let people = RoomPeople.people(["ok": true, "members": [
            ["member_id": "m-nahida", "owner": NSNull(), "status": "in"],
            ["member_id": "m-kuro", "status": "left"],
            ["member_id": "m-laifu", "owner": " Mona ", "status": "removed"],
            ["member_id": "m-quill", "owner": "", "status": "gone somewhere"],
            ["member_id": "", "owner": "Mona"],
        ]])
        XCTAssertEqual(people, [
            "m-nahida": RoomPerson(owner: nil, isYours: true, out: nil),
            "m-kuro": RoomPerson(owner: nil, isYours: true, out: .left),
            "m-laifu": RoomPerson(owner: "Mona", isYours: false, out: .removed),
            "m-quill": RoomPerson(owner: nil, isYours: false, out: nil),
        ])
        XCTAssertEqual(RoomPeople.people(["ok": false, "members": [["member_id": "m-kuro"]]]), [:])
    }

    func testAMemberThatsOutSaysSoBesideWhoseItIs() throws {
        let copy = try XCTUnwrap(RoomCopiesClient.copy(copiesCopy(status: "left", yours: [])))
        let people = [
            "m-kuro": RoomPerson(owner: nil, isYours: true, out: .left),
            "m-laifu": RoomPerson(owner: "Mona", isYours: false, out: .removed),
        ]
        let members = GroupRoomTurns.members(copy.room.members, people: people)
        let yours = AppLocalization.string("Your agent", table: .rooms)
        let left = AppLocalization.string("Left the room", table: .rooms)
        let mona = AppLocalization.string("Mona's agent")
        let takenOut = AppLocalization.string("Taken out", table: .rooms)
        XCTAssertEqual(members.map { GroupRoomTurns.ownerLine(of: $0) }, [
            AppLocalization.string("Furina's agent"),
            // Once yours left, the copy lists it as the host's, as Eric's:
            // the plugin's people say it's yours.
            AppLocalization.string("\(yours) · \(left)"),
            AppLocalization.string("\(mona) · \(takenOut)"),
        ])
        XCTAssertNil(GroupRoomTurns.shownOwner(of: members[1]), "yours shows no owner")
        // Renamed by your roster, it's still out.
        let bot = BotProfile(
            name: "nahida", botTitle: "Kusanali", displayName: "Nahida", profileDescription: "",
            model: nil, provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false,
            appearanceColor: nil, canonicalSession: nil, lastActive: nil
        )
        let out = GroupRoomTurns.members(
            leaveOwnRoom.members, people: ["m-nahida": RoomPerson(owner: nil, isYours: true, out: .left)])
        let renamed = GroupRoomTurns.members(out, namedBy: [bot])
        XCTAssertNotEqual(renamed[0].displayName, "Nahida", "renamed")
        XCTAssertEqual(renamed.map(\.out), [.left, nil])
    }

    func testTheInvitesWordThatOneLeftOutlastsAnOlderPeopleRead() throws {
        // The copy not read again since: Kuro is still listed as yours.
        let copy = try XCTUnwrap(RoomCopiesClient.copy(copiesCopy()))
        let gone = [RoomInvite.Agent(profile: "research", displayName: "Kuro", handle: "kuro", reason: "left")]
        let stale = ["m-kuro": RoomPerson(owner: nil, isYours: true, out: nil)]
        let members = GroupRoomTurns.members(GroupRoomTurns.members(copy.room.members, gone: gone), people: stale)
        let kuro = try XCTUnwrap(members.first { $0.memberID == "m-kuro" })
        XCTAssertEqual(kuro.out, .left)
        XCTAssertFalse(kuro.isPeer)
    }

    private func auditEvent(_ seq: Int, _ kind: String = "room.members_changed") -> GroupEvent {
        GroupEvent(roomID: "conduit-5", seq: seq, eventID: "audit:\(seq)", kind: kind,
                   actor: GroupActor(kind: "user", id: "eric", profile: nil, displayName: nil, connectionID: nil),
                   authorityEpoch: 1, payload: [:], createdAt: 0)
    }

    private func auditRoom(revision: Int, linked: Bool = true) -> GroupRoom {
        let room = leaveOwnRoom
        return GroupRoom(roomID: room.roomID, name: room.name,
                         members: linked ? room.members : [room.members[0]],
                         authorityGatewayID: "gw-a", authorityEpoch: 1, revision: revision,
                         createdAt: 0, updatedAt: 0, disbandedAt: nil, latestSeq: 0)
    }

    @MainActor
    func testGapReadsPeopleOnceEvenWhenOnlyTheDiscardedPageChangedMembers() async throws {
        let routes = CopiesRoutes(copies: [])
        routes.people = leaveOwnPeople(laifu: "in")
        let app = try await leaveAppState(routes, room: leaveOwnRoom)
        await app.openGroupRoom(leaveOwnRoom)
        defer { app.closeGroupRoom() }
        await copiesWait("opening people", until: { app.activeRoomPeople["m-laifu"] != nil })
        let before = routes.peopleReads.count
        routes.ownEvents = [auditEvent(3)]
        routes.tail = [auditEvent(4, "room.updated")]
        routes.people = ["ok": false]
        await app.pollActiveRoomNow(epoch: app.groupRoomEpoch)
        await copiesWait("failed roster read", until: { !app.activeRoomPeopleRereading })
        XCTAssertEqual(app.activeRoomReplay.cursor, 4)
        XCTAssertEqual(routes.peopleReads.count, before + 1)
        XCTAssertTrue(app.activeRoomPeopleReadFailed)
        routes.ownEvents = []
        routes.people = leaveOwnPeople(laifu: "removed")
        await app.pollActiveRoomNow(epoch: app.groupRoomEpoch)
        await copiesWait("retry", until: { !app.activeRoomPeopleRereading })
        XCTAssertEqual(routes.peopleReads.count, before + 2)
        XCTAssertFalse(app.activeRoomPeopleReadFailed)
        await app.pollActiveRoomNow(epoch: app.groupRoomEpoch)
        XCTAssertFalse(app.activeRoomPeopleRereading)
        XCTAssertEqual(routes.peopleReads.count, before + 2)
    }

    @MainActor
    func testFirstLinkedPersonInGapOrSendReadsOnceEvenWithoutRosterEvent() async throws {
        for send in [false, true] {
            let routes = CopiesRoutes(copies: [])
            let local = auditRoom(revision: 1, linked: false)
            let app = try await leaveAppState(routes, room: local)
            await app.openGroupRoom(local)
            defer { app.closeGroupRoom() }
            routes.ownState = auditRoom(revision: 2)
            routes.people = leaveOwnPeople(laifu: "in")
            let event = auditEvent(3, send ? "message.user" : "room.updated")
            routes.ownEvents = [event]
            if send {
                routes.sent = event
                await app.sendGroupRoomMessage("hello")
            } else {
                await app.pollActiveRoomNow(epoch: app.groupRoomEpoch)
            }
            await copiesWait("first linked person", until: { !app.activeRoomPeopleRereading })
            XCTAssertEqual(app.activeRoomPeople["m-laifu"]?.owner, "Mona")
            XCTAssertEqual(routes.peopleReads.count, 1)
            XCTAssertEqual(app.activeRoomReplay.cursor, 3)
            routes.sent = auditEvent(6, "message.user")
            routes.ownEvents = [event, auditEvent(6, "message.user")]
            await app.sendGroupRoomMessage("again")
            XCTAssertEqual(app.activeRoomReplay.cursor, 6)
            XCTAssertFalse(app.activeRoomPeopleRereading)
            XCTAssertEqual(routes.peopleReads.count, 1, "our own message is not a missing attribution")
            routes.sent = auditEvent(9, "message.user")
            routes.ownEvents = [auditEvent(8), auditEvent(9, "message.user")]
            await app.sendGroupRoomMessage("third")
            await copiesWait("send tail roster", until: { !app.activeRoomPeopleRereading })
            XCTAssertEqual(routes.peopleReads.count, 2)
        }
    }

    @MainActor
    func testFirstLinkQueuesBehindPreviousVisitsReadEvenWhenTailFails() async throws {
        let routes = CopiesRoutes(copies: [])
        routes.people = leaveOwnPeople(laifu: "in")
        let app = try await leaveAppState(routes, room: leaveOwnRoom)
        await app.openGroupRoom(leaveOwnRoom)
        defer { app.closeGroupRoom() }
        await copiesWait("opening people", until: { app.activeRoomPeople["m-laifu"] != nil })
        var held: CheckedContinuation<Void, Never>?
        routes.holdPeople = { await withCheckedContinuation { held = $0 } }
        routes.ownEvents = [auditEvent(1)]
        await app.pollActiveRoomNow(epoch: app.groupRoomEpoch)
        await copiesWait("previous read", until: { held != nil })
        routes.holdPeople = nil
        let before = routes.peopleReads.count
        routes.ownEvents = []
        let local = auditRoom(revision: 2, linked: false)
        routes.ownState = local
        await app.openGroupRoom(local)
        routes.ownState = auditRoom(revision: 3)
        routes.ownEvents = [auditEvent(5, "room.updated")]
        routes.failTail = true
        await app.pollActiveRoomNow(epoch: app.groupRoomEpoch)
        XCTAssertTrue(app.activeRoomPeopleRereadWanted)
        XCTAssertEqual(routes.peopleReads.count, before)
        held?.resume()
        await copiesWait("queued read", until: { !app.activeRoomPeopleRereading })
        XCTAssertEqual(routes.peopleReads.count, before + 1)
        XCTAssertEqual(app.activeRoomPeople["m-laifu"]?.owner, "Mona")
    }

    @MainActor
    func testFailedGapTailKeepsRosterRefreshEvenIfNextPageOmitsIt() async throws {
        let routes = CopiesRoutes(copies: [])
        routes.people = leaveOwnPeople(laifu: "in")
        let app = try await leaveAppState(routes, room: leaveOwnRoom)
        await app.openGroupRoom(leaveOwnRoom)
        defer { app.closeGroupRoom() }
        await copiesWait("opening people", until: { app.activeRoomPeople["m-laifu"] != nil })
        let before = routes.peopleReads.count
        routes.ownEvents = [auditEvent(3)]
        routes.failTail = true
        await app.pollActiveRoomNow(epoch: app.groupRoomEpoch)
        await copiesWait("roster despite lost tail", until: { !app.activeRoomPeopleRereading })
        await app.pollActiveRoomNow(epoch: app.groupRoomEpoch)
        XCTAssertFalse(app.activeRoomPeopleRereading, "the same failed gap must not restart a successful read")
        // Another roster change behind the same hole is news (issue 5139).
        routes.ownEvents = [auditEvent(3), auditEvent(5)]
        await app.pollActiveRoomNow(epoch: app.groupRoomEpoch)
        await copiesWait("the second roster change", until: { !app.activeRoomPeopleRereading })
        XCTAssertEqual(routes.peopleReads.count, before + 2)
        await app.pollActiveRoomNow(epoch: app.groupRoomEpoch)
        XCTAssertFalse(app.activeRoomPeopleRereading)
        routes.failTail = false
        routes.ownEvents = []
        await app.pollActiveRoomNow(epoch: app.groupRoomEpoch)
        XCTAssertEqual(routes.peopleReads.count, before + 2)
    }

    @MainActor
    func testAnOwnHermesMarkReadsOnlyARoomOfItsDashboard() async throws {
        let routes = CopiesRoutes(copies: [])
        routes.people = leaveOwnPeople(laifu: "in")
        let app = try await leaveAppState(routes, room: leaveOwnRoom)
        await app.openGroupRoom(leaveOwnRoom)
        defer { app.closeGroupRoom() }
        await copiesWait("opening people", until: { app.activeRoomPeople["m-laifu"] != nil })
        let before = routes.peopleReads.count
        await app.refreshActiveRoomPeople(ofDashboard: UUID().uuidString)
        await app.refreshActiveRoomPeople(ofDashboard: "")
        XCTAssertEqual(routes.peopleReads.count, before)
        let own = try XCTUnwrap(app.activeRoomSurface?.dashboardID.uuidString)
        await app.refreshActiveRoomPeople(ofDashboard: own)
        XCTAssertEqual(routes.peopleReads.count, before + 1)
    }

    @MainActor
    func testNewerMembersAnswerSurvivesOpenAndGapStateReads() async throws {
        let routes = CopiesRoutes(copies: [])
        let app = try await leaveAppState(routes, room: leaveOwnRoom)
        defer { app.closeGroupRoom() }
        let second = auditRoom(revision: 2)
        routes.duringStateRead = { [weak app] in app?.adoptChangedRoom(second) }
        await app.openGroupRoom(leaveOwnRoom)
        XCTAssertEqual(app.activeRoomSurface?.room, second)
        let third = auditRoom(revision: 3)
        routes.duringStateRead = { [weak app] in app?.adoptChangedRoom(third) }
        routes.ownEvents = [auditEvent(3)]
        await app.pollActiveRoomNow(epoch: app.groupRoomEpoch)
        XCTAssertEqual(app.activeRoomSurface?.room, third)
    }

    @MainActor
    func testFarMembersAnswerUpdatesHostedRoomButNotItsNamesakeCopy() throws {
        let app = try copiesAppState(CopiesRoutes(copies: []))
        copiesConnect(app)
        let far = UUID()
        let connection = HermesConnection(baseUrl: "https://far.example", ticket: "test")
        let kept = KeptDashboardRuntime(
            client: HermesClient(connection: connection, profile: "default"),
            bridge: DashboardTicketBridge(baseURL: connection.baseUrl, dashboardID: far),
            connection: connection, keptAt: Date())
        app.keptDashboardRuntimes[far] = kept
        defer { app.activeRoomSurface = nil; app.keptDashboardRuntimes[far] = nil }
        let changed = auditRoom(revision: 2)
        kept.runtime.groupRooms = [leaveOwnRoom]
        app.activeRoomSurface = AppState.GroupRoomSurface(dashboardID: far, room: leaveOwnRoom)
        XCTAssertTrue(app.farRoomRuntime === kept.runtime)
        XCTAssertNotEqual(app.activeDashboardID, far)
        app.adoptChangedRoom(changed, onRuntime: kept.runtime, dashboardID: far)
        XCTAssertEqual(app.activeRoomSurface?.room, changed)
        XCTAssertEqual(kept.runtime.groupRooms, [changed])
        let copy = try XCTUnwrap(RoomCopiesClient.copy(copiesCopy(room: changed.roomID)))
        let surface = AppState.GroupRoomSurface(dashboardID: far, room: leaveOwnRoom, copy: copy)
        app.activeRoomSurface = surface
        app.adoptChangedRoom(changed, onRuntime: kept.runtime, dashboardID: far)
        XCTAssertEqual(app.activeRoomSurface, surface)
    }

    @MainActor
    func testFormerAndOutMemberQuoteKeepsThreadWithoutRecipient() throws {
        let app = try copiesAppState(CopiesRoutes(copies: []))
        app.activeRoomSurface = AppState.GroupRoomSurface(dashboardID: UUID(), room: leaveOwnRoom)
        var former = leaveOwnRoom.members[0]
        former.isFormer = true
        var out = leaveOwnRoom.members[1]
        out.out = .left
        for member in [former, out] {
            app.roomQuoteRequest = nil
            let bubble = GroupMemberBubble(member: member, name: "Author", text: "hello", members: [member],
                                           timestamp: nil, roomEventID: "post", roomThreadID: "thread")
            bubble.quoteButton(text: "hello").quote(in: app)
            guard case .reply(let reply)? = app.roomQuoteRequest?.content else { return XCTFail("missing reply") }
            XCTAssertEqual(reply.threadID, "thread")
            XCTAssertNil(app.roomRecipientRequest)
        }
    }
    @MainActor
    func testARosterChangeInTheLogReadsThePeopleAgain() async throws {
        // Issue 4795: a room.members_changed a poll brings reads who's in
        // again, so owner chips and Group Info follow the new roster.
        let routes = CopiesRoutes(copies: [])
        routes.people = leaveOwnPeople(laifu: "in")
        let appState = try await leaveAppState(routes, room: leaveOwnRoom)
        await appState.openGroupRoom(leaveOwnRoom)
        await copiesWait("the people read", until: { appState.activeRoomPeople["m-laifu"]?.owner == "Mona" })
        let asked = routes.peopleReads.count
        routes.people = leaveOwnPeople(laifu: "removed")
        routes.ownEvents = [GroupEvent(
            roomID: "conduit-5", seq: 1, eventID: "members:1", kind: "room.members_changed",
            actor: GroupActor(kind: "user", id: "eric", profile: nil, displayName: nil, connectionID: nil),
            authorityEpoch: 1, payload: [:], createdAt: 0
        )]
        await appState.pollActiveRoomNow(epoch: appState.groupRoomEpoch)
        await copiesWait("the people read again", until: { routes.peopleReads.count > asked })
        appState.closeGroupRoom()
    }

    @MainActor
    func testATakeOutStillOnItsWayReadsThePeopleAgain() async throws {
        let routes = CopiesRoutes(copies: [])
        routes.people = leaveOwnPeople(laifu: "in")
        let appState = try await leaveAppState(routes, room: leaveOwnRoom)
        await appState.openGroupRoom(leaveOwnRoom)
        await copiesWait("the people read", until: { appState.activeRoomPeople["m-laifu"]?.owner == "Mona" })
        let laifu = try XCTUnwrap(appState.activeRoomMembers.first { $0.memberID == "m-laifu" })

        routes.refusesLeaving = "The mailbox didn't answer"
        routes.leavingStatus = 504
        routes.people = leaveOwnPeople(laifu: "removed")
        let result = await appState.takeOut(laifu)
        XCTAssertEqual(result, .sending(AppLocalization.string("Your Hermes is still sending this. The room shows it once it has.", table: .rooms)))
        XCTAssertEqual(appState.activeRoomPeople["m-laifu"]?.out, .removed, "who's in is read again")
        appState.closeGroupRoom()
    }

    @MainActor
    func testARoomOfOnlyYourOwnHermesIsReadFromThePeopleAndForgottenWithTheRoom() async throws {
        // Multi-instance plan, Rooms 1: Group Info offers no room choices where every Hermes is yours.
        let routes = CopiesRoutes(copies: [])
        var own = leaveOwnPeople(laifu: "in")
        own["own_hermes"] = true
        routes.people = own
        let appState = try await leaveAppState(routes, room: leaveOwnRoom)
        await appState.openGroupRoom(leaveOwnRoom)
        await copiesWait("the people read", until: { appState.activeRoomOwnHermes == true })
        appState.closeGroupRoom()
        XCTAssertNil(appState.activeRoomOwnHermes, "forgotten with the room")

        // Another person's Hermes in it (or a plugin before 0.169, which doesn't say): choices as before.
        routes.people = leaveOwnPeople(laifu: "in")
        await appState.openGroupRoom(leaveOwnRoom)
        await copiesWait("the people read", until: { appState.activeRoomPeople["m-laifu"]?.owner == "Mona" })
        XCTAssertEqual(appState.activeRoomOwnHermes, false)
        routes.people = ["ok": true, "room_id": "conduit-5", "home": NSNull(), "members": [[String: Any]](),
                         "own_hermes": false]
        await appState.refreshActiveRoomPeople()
        XCTAssertEqual(appState.activeRoomOwnHermes, false)

        // Opened again straight from an own room, without closing it: the last room's answer doesn't carry over.
        routes.people = own
        await appState.refreshActiveRoomPeople()
        XCTAssertEqual(appState.activeRoomOwnHermes, true)
        routes.people = leaveOwnPeople(laifu: "in")
        routes.peopleDelays = [.milliseconds(400)]
        let asked = routes.peopleReads.count
        await appState.openGroupRoom(leaveOwnRoom)
        await copiesWait("the new read asked", until: { routes.peopleReads.count > asked })
        XCTAssertNil(appState.activeRoomOwnHermes, "reset on open, while the new read waits")
        await copiesWait("the people read", until: { appState.activeRoomOwnHermes == false })
        appState.closeGroupRoom()
    }

    @MainActor
    func testARoomWhosePeopleCantBeReadIsNotYourOwnHermes() async throws {
        // Issue 2405: a failed people read, a plugin without room invites,
        // and a room with no linked people all settle it as false: the
        // owner's rules hold and Group Info offers the room choices.
        let routes = CopiesRoutes(copies: [])
        routes.people = ["ok": false]
        let appState = try await leaveAppState(routes, room: leaveOwnRoom)
        await appState.openGroupRoom(leaveOwnRoom)
        await copiesWait("the failed people read", until: { appState.activeRoomOwnHermes == false })
        appState.closeGroupRoom()

        var withoutInvites = copiesPluginReport
        withoutInvites["capabilities"] = (withoutInvites["capabilities"] as? [String] ?? [])
            .filter { $0 != RoomDraftsClient.capability }
        let noInvites = try await leaveAppState(CopiesRoutes(copies: []), room: leaveOwnRoom, report: withoutInvites)
        await noInvites.openGroupRoom(leaveOwnRoom)
        await copiesWait("no people read to wait for", until: { noInvites.activeRoomOwnHermes == false })
        noInvites.closeGroupRoom()

        let own = leaveOwnRoom
        let mine = GroupRoom(
            roomID: own.roomID, name: own.name, members: own.members.filter { $0.memberID != "m-laifu" },
            authorityGatewayID: "gw-a", authorityEpoch: 1, revision: 1, createdAt: 0, updatedAt: 0,
            disbandedAt: nil, latestSeq: 0
        )
        let local = try await leaveAppState(CopiesRoutes(copies: []), room: mine)
        await local.openGroupRoom(mine)
        await copiesWait("a room with no linked people", until: { local.activeRoomOwnHermes == false })
        local.closeGroupRoom()
    }

    func testGroupInfoOffersRoomChoicesOnlyOnceTheRoomIsKnownNotToBeOnlyYourOwnHermes() {
        let yours = GroupMember(memberID: "m-furina", profile: "furina", handle: "furina", displayName: "Furina",
                                target: nil, extra: [:])
        let theirs = GroupMember(memberID: "m-laifu", profile: nil, handle: "laifu", displayName: "Laifu",
                                 target: ["kind": .string("peer")], extra: [:])
        XCTAssertTrue(GroupRoomTurns.offersChoices(canSet: true, members: [yours, theirs], ownHermes: false))
        XCTAssertFalse(GroupRoomTurns.offersChoices(canSet: true, members: [yours, theirs], ownHermes: true),
                       "every Hermes is yours")
        XCTAssertFalse(GroupRoomTurns.offersChoices(canSet: true, members: [yours, theirs], ownHermes: nil),
                       "not before the people read lands")
        XCTAssertFalse(GroupRoomTurns.offersChoices(canSet: true, members: [yours], ownHermes: false),
                       "no one else's agents")
        XCTAssertFalse(GroupRoomTurns.offersChoices(canSet: false, members: [yours, theirs], ownHermes: false))
    }

    func testAMemberThatsOutIsntOfferedToMentionOrAddress() {
        var kuro = GroupMember(memberID: "m-kuro", profile: nil, handle: "kuro", displayName: "Kuro",
                               target: ["kind": .string("peer")], extra: [:])
        kuro.out = .left
        let nahida = leaveOwnRoom.members[0]
        XCTAssertEqual(MentionAutocomplete.roomCandidates([kuro, nahida]).map(\.tag), ["nahida", "all"])
        XCTAssertEqual(GroupRoomRecipients.pickable([kuro, nahida]).map(\.handle), ["nahida"])
        // Nor offered a Mention or a Reply on its bubble and pill (issue 4792),
        // as a member taken out isn't.
        XCTAssertFalse(kuro.isAddressable)
        XCTAssertTrue(nahida.isAddressable)
        var former = nahida
        former.isFormer = true
        XCTAssertFalse(former.isAddressable)
    }

    @MainActor
    func testLeavingARoomSomeoneElseHostsTakesOutAllYourAgents() async throws {
        let routes = CopiesRoutes(copies: [copiesCopy()])
        let appState = try await leaveAppState(routes)
        let copy = try XCTUnwrap(appState.linkedRoomCopyRows.first)
        await appState.openRoomCopy(copy)
        XCTAssertTrue(appState.canLeaveActiveRoom)
        XCTAssertTrue(appState.isPollingActiveRoom)

        // The plugin's copy, once the home took them out.
        routes.copies = [copiesCopy(status: "left", yours: [])]
        routes.people = ["ok": true, "room_id": "conduit-9", "home": "Furina", "members": [
            ["member_id": "m-nahida", "owner": "Furina", "status": "in"],
            ["member_id": "m-kuro", "owner": NSNull(), "status": "left"],
            ["member_id": "m-laifu", "owner": "Mona", "status": "in"],
        ]]
        let generation = appState.linkedRosterGeneration
        let result = await appState.leaveActiveRoom()
        XCTAssertEqual(result, .done)
        XCTAssertNotEqual(appState.linkedRosterGeneration, generation, "a roster read from before the leave is dropped (issue 2347)")
        XCTAssertEqual(routes.leaves.count, 1)
        let body = try XCTUnwrap(routes.leaves.first)
        XCTAssertEqual(body["link"] as? String, "lk1a2b3c4d5e6f")
        XCTAssertEqual(body["room_id"] as? String, "conduit-9")
        XCTAssertTrue(body["agents"] is NSNull, "all of yours still in")

        XCTAssertEqual(appState.activeRoomSurface?.copy?.status, "left", "the copy stays, ended for you")
        XCTAssertFalse(appState.canLeaveActiveRoom)
        XCTAssertFalse(appState.isPollingActiveRoom, "nothing more comes")
        XCTAssertEqual(appState.linkedRoomInvite(copy.id)?.status, "left")
        XCTAssertEqual(appState.linkedRoomInvite(copy.id)?.gone.map(\.profile), ["research"])
        let kuro = try XCTUnwrap(appState.activeRoomMembers.first { $0.memberID == "m-kuro" })
        XCTAssertEqual(kuro.out, .left)
        XCTAssertTrue(kuro.isYours)
    }

    @MainActor
    func testTakingOneOfYourAgentsOutOfACopySendsItsProfile() async throws {
        let routes = CopiesRoutes(copies: [copiesCopy()])
        let appState = try await leaveAppState(routes)
        await appState.openRoomCopy(try XCTUnwrap(appState.linkedRoomCopyRows.first))
        let members = appState.activeRoomMembers
        let kuro = try XCTUnwrap(members.first { $0.memberID == "m-kuro" })
        let laifu = try XCTUnwrap(members.first { $0.memberID == "m-laifu" })
        XCTAssertTrue(appState.canTakeOut(kuro))
        XCTAssertFalse(appState.canTakeOut(laifu), "only the host takes others out")

        let generation = appState.linkedRosterGeneration
        let result = await appState.takeOut(kuro)
        XCTAssertEqual(result, .done)
        XCTAssertNotEqual(appState.linkedRosterGeneration, generation, "a roster read from before the take out is dropped")
        XCTAssertEqual(routes.leaves.first?["agents"] as? [String], ["research"])
        XCTAssertEqual(routes.removes.count, 0)
        XCTAssertFalse(routes.peopleReads.isEmpty, "who's in is read again")
    }

    @MainActor
    func testTakingAnotherPersonsAgentOutOfYourRoomRemovesIt() async throws {
        let routes = CopiesRoutes(copies: [])
        routes.people = leaveOwnPeople(laifu: "in")
        let appState = try await leaveAppState(routes, room: leaveOwnRoom)
        await appState.openGroupRoom(leaveOwnRoom)
        await copiesWait("the people read", until: { appState.activeRoomPeople["m-laifu"]?.owner == "Mona" })
        let nahida = try XCTUnwrap(appState.activeRoomMembers.first { $0.memberID == "m-nahida" })
        let laifu = try XCTUnwrap(appState.activeRoomMembers.first { $0.memberID == "m-laifu" })
        XCTAssertFalse(appState.canTakeOut(nahida), "your own agents leave by the room's own means")
        XCTAssertTrue(appState.canTakeOut(laifu))
        XCTAssertFalse(appState.canLeaveActiveRoom, "you host it")

        routes.people = leaveOwnPeople(laifu: "removed")
        let generation = appState.linkedRosterGeneration
        let result = await appState.takeOut(laifu)
        XCTAssertEqual(result, .done)
        XCTAssertNotEqual(appState.linkedRosterGeneration, generation, "a roster read from before the take out is dropped")
        XCTAssertEqual(routes.removes.count, 1)
        XCTAssertEqual(routes.removes.first?["room_id"] as? String, "conduit-5")
        XCTAssertEqual(routes.removes.first?["member"] as? String, "m-laifu")
        XCTAssertEqual(routes.leaves.count, 0)

        let out = try XCTUnwrap(appState.activeRoomMembers.first { $0.memberID == "m-laifu" })
        XCTAssertEqual(out.out, .removed)
        let mona = AppLocalization.string("Mona's agent")
        let takenOut = AppLocalization.string("Taken out", table: .rooms)
        XCTAssertEqual(GroupRoomTurns.ownerLine(of: out), AppLocalization.string("\(mona) · \(takenOut)"))
        XCTAssertFalse(appState.canTakeOut(out), "it's out already")
        appState.closeGroupRoom()
    }

    @MainActor
    func testARefusedLeaveKeepsTheRoomAsItWas() async throws {
        let refusal = "The room's home isn't answering"
        let routes = CopiesRoutes(copies: [copiesCopy()])
        routes.refusesLeaving = refusal
        let appState = try await leaveAppState(routes)
        await appState.openRoomCopy(try XCTUnwrap(appState.linkedRoomCopyRows.first))

        let generation = appState.linkedRosterGeneration
        let result = await appState.leaveActiveRoom()
        XCTAssertEqual(result, .refused(AppLocalization.string("Could not leave this room: \(refusal)", table: .rooms)))
        XCTAssertEqual(appState.linkedRosterGeneration, generation, "a refused leave changed nothing")
        XCTAssertEqual(appState.activeRoomSurface?.copy?.status, "started")
        XCTAssertTrue(appState.canLeaveActiveRoom)
        XCTAssertTrue(appState.isPollingActiveRoom)

        let kuro = try XCTUnwrap(appState.activeRoomMembers.first { $0.memberID == "m-kuro" })
        let refused = await appState.takeOut(kuro)
        XCTAssertEqual(refused, .refused(AppLocalization.string("Could not take this agent out: \(refusal)", table: .rooms)))
        appState.closeGroupRoom()
    }

    @MainActor
    func testALeaveStillOnItsWayReadsTheRoomAgain() async throws {
        let routes = CopiesRoutes(copies: [copiesCopy()])
        routes.refusesLeaving = "The mailbox didn't answer"
        routes.leavingStatus = 504
        routes.invites = [["room_id": "conduit-9", "link": "lk1a2b3c4d5e6f", "name": "Zoo trip", "status": "started",
                           "from": "Furina", "joined": [["profile": "research", "handle": "kuro", "display_name": "Kuro"]]]]
        let appState = try await leaveAppState(routes)
        let copy = try XCTUnwrap(appState.linkedRoomCopyRows.first)
        await appState.openRoomCopy(copy)

        // Your Hermes took them out; telling the home is what waits.
        routes.copies = [copiesCopy(status: "left", yours: [])]
        routes.invites = [routes.leftInvite]
        let result = await appState.leaveActiveRoom()
        XCTAssertEqual(result, .sending(AppLocalization.string("Your Hermes is still sending this. The room shows it once it has.", table: .rooms)))
        XCTAssertEqual(appState.activeRoomSurface?.copy?.status, "left", "the copy is read again")
        XCTAssertEqual(appState.linkedRoomInvite(copy.id)?.status, "left", "and its invite")
        XCTAssertFalse(appState.canLeaveActiveRoom)
    }

    @MainActor
    func testYourAgentsThatLeftAreYoursFromTheInviteBeforeThePeopleRead() async throws {
        let routes = CopiesRoutes(copies: [copiesCopy(status: "left", yours: [])])
        routes.invites = [routes.leftInvite]
        let appState = try await leaveAppState(routes)
        await appState.openRoomCopy(try XCTUnwrap(appState.linkedRoomCopyRows.first))
        XCTAssertEqual(appState.activeRoomPeople, [:], "the people read failed")

        let kuro = try XCTUnwrap(appState.activeRoomMembers.first { $0.memberID == "m-kuro" })
        XCTAssertTrue(kuro.isYours)
        XCTAssertEqual(kuro.out, .left)
        let yours = AppLocalization.string("Your agent", table: .rooms)
        let left = AppLocalization.string("Left the room", table: .rooms)
        XCTAssertEqual(GroupRoomTurns.ownerLine(of: kuro), AppLocalization.string("\(yours) · \(left)"))
        XCTAssertNil(GroupRoomTurns.shownOwner(of: kuro), "not the host's name for you")
        let laifu = try XCTUnwrap(appState.activeRoomMembers.first { $0.memberID == "m-laifu" })
        XCTAssertFalse(laifu.isYours)
        XCTAssertNil(laifu.out)
    }

    @MainActor
    func testAnOlderPeopleReadAnsweringLaterIsDropped() async throws {
        let routes = CopiesRoutes(copies: [])
        routes.people = leaveOwnPeople(laifu: "in")
        routes.peopleDelays = [.milliseconds(400)]
        let appState = try await leaveAppState(routes, room: leaveOwnRoom)
        await appState.openGroupRoom(leaveOwnRoom)
        // The opening read is asked and waits, with Laifu still in.
        await copiesWait("the opening read asked", until: { routes.peopleReads.count == 1 })

        routes.people = leaveOwnPeople(laifu: "removed")
        let laifu = try XCTUnwrap(appState.activeRoomMembers.first { $0.memberID == "m-laifu" })
        let result = await appState.takeOut(laifu)
        XCTAssertEqual(result, .done)
        XCTAssertEqual(appState.activeRoomPeople["m-laifu"]?.out, .removed)

        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(appState.activeRoomPeople["m-laifu"]?.out, .removed, "the older read doesn't put it back in")
        appState.closeGroupRoom()
    }

    @MainActor
    func testNothingIsTakenOutOfARoomThatsOverOrOnAnOlderPlugin() async throws {
        let older = CopiesRoutes(copies: [copiesCopy()])
        let olderState = try await leaveAppState(older, report: copiesPluginReport)
        await olderState.openRoomCopy(try XCTUnwrap(olderState.linkedRoomCopyRows.first))
        XCTAssertFalse(olderState.canLeaveActiveRoom)
        XCTAssertFalse(olderState.canTakeOut(try XCTUnwrap(olderState.activeRoomMembers.first { $0.memberID == "m-kuro" })))
        olderState.closeGroupRoom()

        let routes = CopiesRoutes(copies: [copiesCopy(status: "ended", reason: "disbanded")])
        let appState = try await leaveAppState(routes)
        await appState.openRoomCopy(try XCTUnwrap(appState.linkedRoomCopyRows.first))
        XCTAssertFalse(appState.canLeaveActiveRoom)
        XCTAssertFalse(appState.canTakeOut(try XCTUnwrap(appState.activeRoomMembers.first { $0.memberID == "m-kuro" })))
        let result = await appState.leaveActiveRoom()
        guard case .refused = result else { return XCTFail("left a room that's over") }
        XCTAssertEqual(routes.leaves.count, 0, "nothing is sent")
    }

    @MainActor
    func testAnEndedCopyWhoseOpeningReadFailedIsPolledUntilItsTailComes() async throws {
        let routes = CopiesRoutes(copies: [copiesCopy(status: "ended", reason: "disbanded")])
        routes.events = (1...3).map { copiesEvent($0) }
        routes.failingLogReads = 1
        let appState = try await leaveAppState(routes)
        await appState.openRoomCopy(try XCTUnwrap(appState.linkedRoomCopyRows.first))
        XCTAssertEqual(appState.activeRoomReplay.events, [])
        XCTAssertTrue(appState.isPollingActiveRoom, "its tail is read again")

        await appState.pollActiveRoom()
        XCTAssertEqual(appState.activeRoomReplay.events.last?.seq, 3)
        XCTAssertFalse(appState.isPollingActiveRoom, "then nothing more comes")
        appState.closeGroupRoom()
    }

    @MainActor
    func testLeavingBeforeTheTailCameKeepsPollingUntilItDoes() async throws {
        let routes = CopiesRoutes(copies: [copiesCopy()])
        routes.events = (1...3).map { copiesEvent($0) }
        routes.failingLogReads = 1
        let appState = try await leaveAppState(routes)
        await appState.openRoomCopy(try XCTUnwrap(appState.linkedRoomCopyRows.first))
        XCTAssertEqual(appState.activeRoomReplay.events, [])

        routes.copies = [copiesCopy(status: "left", yours: [])]
        let result = await appState.leaveActiveRoom()
        XCTAssertEqual(result, .done)
        XCTAssertTrue(appState.isPollingActiveRoom, "its tail hasn't come")

        await appState.pollActiveRoom()
        XCTAssertEqual(appState.activeRoomReplay.events.last?.seq, 3)
        XCTAssertFalse(appState.isPollingActiveRoom)
        appState.closeGroupRoom()
    }

    @MainActor
    func testDeletingACopyReadsItsInviteAgainEvenWhenOneWasRead() async throws {
        let routes = CopiesRoutes(copies: [copiesCopy(status: "ended", reason: "disbanded")])
        routes.invites = [["room_id": "conduit-9", "link": "lk1a2b3c4d5e6f", "name": "Zoo trip", "status": "ended",
                           "from": "Furina", "joined": [["profile": "research", "handle": "kuro", "display_name": "Kuro"]]]]
        let appState = try await leaveAppState(routes)
        let copy = try XCTUnwrap(appState.linkedRoomCopyRows.first)
        XCTAssertNotNil(appState.linkedRoomInvite(copy.id))
        // Since that read, another of yours turned out to have left.
        routes.invites = [["room_id": "conduit-9", "link": "lk1a2b3c4d5e6f", "name": "Zoo trip", "status": "ended",
                           "from": "Furina", "joined": [["profile": "research", "handle": "kuro", "display_name": "Kuro"]],
                           "gone": [["profile": "writer", "handle": "quill", "display_name": "Quill", "reason": "left"]]]]

        let result = await appState.deleteLinkedRoomCopy(copy)
        XCTAssertEqual(result, .deleted)
        XCTAssertEqual(routes.deletes, [
            "/api/plugins/conduit_push/rooms/sessions?room_id=conduit-9&profile=research",
            "/api/plugins/conduit_push/rooms/sessions?room_id=conduit-9&profile=writer",
            "/api/plugins/conduit_push/rooms/copies?room_id=conduit-9",
        ])
    }

    @MainActor
    func testAnEndedCopyWithAgentsStillListedIsntDeletedWhenItsInviteCantBeRead() async throws {
        // One of yours could have left before it ended: only its invite says.
        let routes = CopiesRoutes(copies: [copiesCopy(status: "ended", reason: "disbanded")])
        routes.failsInvites = true
        let appState = try await leaveAppState(routes)
        let copy = try XCTUnwrap(appState.linkedRoomCopyRows.first)

        let result = await appState.deleteLinkedRoomCopy(copy)
        guard case .refused = result else { return XCTFail("deleted without knowing whose chats to delete") }
        XCTAssertEqual(routes.deletes, [])
        XCTAssertEqual(appState.linkedRoomCopyRows.map(\.id), [copy.id])
    }
}
