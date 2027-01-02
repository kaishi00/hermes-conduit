//
//  SidebarLayoutTests+V2Filters.swift
//  Conduit
//
//  The V2 Chats filters combine: Unread with Chat lists unread chats, two
//  sources list either, Starred narrows the rest to starred chats (#757).
//  Covers what a selection lists, how it is saved, what the menu counts
//  beside each filter, and how stars are kept.
//

import Combine
import XCTest
@testable import Conduit

extension SidebarLayoutTests {
    private func filterRow(
        _ id: String,
        source: SessionSource,
        at time: TimeInterval? = nil,
        archived: Bool = false
    ) -> SessionSummary {
        SessionSummary(
            id: id,
            alternateIds: [],
            title: id,
            model: "Hermes",
            updatedLabel: "now",
            lastActivityAt: time,
            profile: "default",
            source: source,
            isActive: false,
            isArchived: archived,
            lineageRootId: nil
        )
    }

    /// Chats newest first, as the listing gives them.
    private var filterChats: [SessionSummary] {
        [
            filterRow("chat-new", source: .chat, at: 500),
            filterRow("voice", source: .voice, at: 400),
            filterRow("telegram", source: .telegram, at: 300),
            filterRow("chat-old", source: .chat, at: 100),
            filterRow("chat-archived", source: .chat, at: 50, archived: true)
        ]
    }

    /// Cron runs come in their own list.
    private var filterRuns: [SessionSummary] {
        [
            filterRow("run-new", source: .cron, at: 450),
            filterRow("run-old", source: .cron, at: 200),
            filterRow("run-archived", source: .cron, at: 10, archived: true)
        ]
    }

    private func filterIDs(
        _ selection: V2FilterSelection,
        unread: Set<String> = [],
        working: Set<String> = [],
        starred: Set<String> = [],
        done: Set<String> = []
    ) -> [String] {
        selection.rows(
            everything: filterChats.filter { !$0.isArchived },
            sessions: filterChats,
            cronSessions: filterRuns,
            category: \.source,
            hasStatus: { filter, session in
                switch filter {
                case .unread: return unread.contains(session.id)
                case .running: return working.contains(session.id)
                case .starred: return starred.contains(session.id)
                case .done: return done.contains(session.id)
                case .inProgress: return !done.contains(session.id)
                default: return false
                }
            }
        ).map(\.id)
    }

    func testV2FiltersUnreadAndChatListUnreadChats() {
        let selection = V2FilterSelection(filters: [.unread, .source(.chat)])
        XCTAssertEqual(filterIDs(selection, unread: ["chat-old", "voice", "telegram"]), ["chat-old"])
    }

    /// Issue 3899: a dashboard is a filter of its own group, saved by id,
    /// that sits out when it isn't offered and leaves the others' counts
    /// narrowed to it.
    func testV2DashboardFiltersRoundTripAndSitOutWhenNotOffered() {
        let mac = UUID(), vps = UUID()
        let selection = V2FilterSelection(filters: [.dashboard(vps), .source(.chat), .unread])
        XCTAssertEqual(V2FilterSelection(rawValue: selection.rawValue), selection)
        XCTAssertEqual(selection.dashboards, [vps])
        XCTAssertEqual(selection.sources, [.source(.chat)], "not a source")
        XCTAssertTrue(selection.flattens, "Unread still flattens")
        XCTAssertFalse(V2FilterSelection(filters: [.dashboard(vps)]).flattens, "a dashboard alone is a browse")
        XCTAssertEqual(selection.keepingDashboards(in: [mac]).dashboards, [], "a dashboard not offered sits out")
        XCTAssertEqual(selection.withoutDashboards, V2FilterSelection(filters: [.source(.chat), .unread]))
        XCTAssertEqual(selection.facet(.dashboard(mac)), V2FilterSelection(filters: [.dashboard(mac), .source(.chat), .unread]),
                       "a dashboard counts its own among the other choices")
        XCTAssertEqual(selection.facet(.running), V2FilterSelection(filters: [.dashboard(vps), .source(.chat), .running]),
                       "the others count within the chosen dashboards")
        XCTAssertEqual(V2SessionFilter(rawValue: "dashboard.not-a-uuid"), .all)
    }

    /// Issue 4364: Filter › Dashboards narrows the list to the chosen
    /// dashboards' rows, alone and after a source or status filter; a row
    /// with no dashboard of its own is the screen's.
    func testV2DashboardFiltersNarrowTheRowsToTheChosenDashboards() {
        let mac = UUID(), vps = UUID()
        func onVPS(_ row: SessionSummary) -> SessionSummary {
            var row = row
            row.combinedDashboardID = vps
            return row
        }
        let rows = [
            filterRow("mac-chat", source: .chat, at: 500),
            onVPS(filterRow("vps-chat", source: .chat, at: 400)),
            onVPS(filterRow("vps-telegram", source: .telegram, at: 300)),
            filterRow("mac-telegram", source: .telegram, at: 200)
        ]
        func ids(_ rows: [SessionSummary]) -> [String] { rows.map(\.id) }

        XCTAssertEqual(ids(V2ChatsView.rows(rows, onDashboards: [], screen: mac)), ids(rows), "none chosen keeps every row")
        XCTAssertEqual(ids(V2ChatsView.rows(rows, onDashboards: [vps], screen: mac)), ["vps-chat", "vps-telegram"])
        XCTAssertEqual(ids(V2ChatsView.rows(rows, onDashboards: [mac], screen: mac)), ["mac-chat", "mac-telegram"],
                       "the screen's own rows carry no dashboard")
        XCTAssertEqual(ids(V2ChatsView.rows(rows, onDashboards: [mac, vps], screen: mac)), ids(rows))
        XCTAssertEqual(ids(V2ChatsView.rows(rows, onDashboards: [mac], screen: nil)), [],
                       "with no dashboard on screen, a row of none is no chosen one's")

        // After a source filter, and after a status filter.
        let chats = V2FilterSelection(filters: [.source(.chat)]).rows(
            everything: rows, sessions: rows, cronSessions: [], category: \.source,
            hasStatus: { _, _ in false }
        )
        XCTAssertEqual(ids(V2ChatsView.rows(chats, onDashboards: [vps], screen: mac)), ["vps-chat"])
        let unread = V2FilterSelection(filters: [.unread]).rows(
            everything: rows, sessions: rows, cronSessions: [], category: \.source,
            hasStatus: { filter, session in filter == .unread && session.id.hasSuffix("telegram") }
        )
        XCTAssertEqual(ids(V2ChatsView.rows(unread, onDashboards: [mac], screen: mac)), ["mac-telegram"])
    }

    func testV2FiltersTwoSourcesListEither() {
        XCTAssertEqual(
            filterIDs(V2FilterSelection(filters: [.source(.chat), .source(.telegram)])),
            ["chat-new", "telegram", "chat-old"]
        )
    }

    func testV2FiltersScheduledWeavesRunsInByRecency() {
        XCTAssertEqual(filterIDs(V2FilterSelection(filters: [.scheduled])), ["run-new", "run-old"])
        XCTAssertEqual(
            filterIDs(V2FilterSelection(filters: [.source(.chat), .scheduled])),
            ["chat-new", "run-new", "run-old", "chat-old"]
        )
    }

    func testV2FiltersStatusesListRowsWithAnyOfThem() {
        XCTAssertEqual(
            filterIDs(V2FilterSelection(filters: [.unread, .running]), unread: ["telegram"], working: ["chat-new"]),
            ["chat-new", "telegram"]
        )
        // A status with no source chosen looks through everything.
        XCTAssertEqual(filterIDs(V2FilterSelection(filters: [.unread]), unread: ["voice"]), ["voice"])
    }

    func testV2FiltersVoiceIsASourceLikeTheOthers() {
        XCTAssertEqual(filterIDs(V2FilterSelection(filters: [.voice])), ["voice"])
        XCTAssertEqual(filterIDs(V2FilterSelection(filters: [.voice, .unread]), unread: ["chat-new"]), [])
    }

    func testV2StarredNarrowsWhateverElseIsChosen() {
        let starred: Set<String> = ["chat-old", "telegram", "chat-archived"]
        // Alone it looks through everything, archived chats left out.
        XCTAssertEqual(filterIDs(V2FilterSelection(filters: [.starred]), starred: starred), ["telegram", "chat-old"])
        // Starred and Unread: starred chats that are unread, not either.
        XCTAssertEqual(
            filterIDs(V2FilterSelection(filters: [.starred, .unread]), unread: ["chat-new", "chat-old"], starred: starred),
            ["chat-old"]
        )
        // Statuses still list any of theirs within the starred ones.
        XCTAssertEqual(
            filterIDs(
                V2FilterSelection(filters: [.starred, .unread, .running]),
                unread: ["chat-old"],
                working: ["telegram", "chat-new"],
                starred: starred
            ),
            ["telegram", "chat-old"]
        )
        XCTAssertEqual(filterIDs(V2FilterSelection(filters: [.starred, .source(.chat)]), starred: starred), ["chat-old"])
        XCTAssertEqual(filterIDs(V2FilterSelection(filters: [.starred])), [])
        // A starred run shows under Starred alone, not only under Scheduled.
        XCTAssertEqual(
            filterIDs(V2FilterSelection(filters: [.starred]), starred: ["run-old", "chat-new", "run-archived"]),
            ["chat-new", "run-old"]
        )
    }

    func testV2StarredFlattensSavesAndCountsWithinTheRest() {
        let selection = V2FilterSelection(filters: [.unread, .starred, .source(.chat)])
        XCTAssertTrue(V2FilterSelection(filters: [.starred]).flattens, "Starred lists every starred chat, sections open")
        XCTAssertEqual(selection.rawValue, "starred,unread,source.chat")
        XCTAssertEqual(V2FilterSelection(rawValue: selection.rawValue), selection)
        XCTAssertEqual(selection.statuses, [.unread])
        XCTAssertEqual(selection.sources, [.source(.chat)])
        XCTAssertEqual(selection.emptyStateFilter, .starred)
        // Starred counts the starred rows among what's chosen; every other
        // count stays within the starred ones.
        XCTAssertEqual(V2FilterSelection(filters: [.unread]).facet(.starred), V2FilterSelection(filters: [.unread, .starred]))
        XCTAssertEqual(selection.facet(.running), V2FilterSelection(filters: [.running, .starred, .source(.chat)]))
        XCTAssertEqual(selection.facet(.voice), V2FilterSelection(filters: [.unread, .starred, .voice]))
    }

    func testV2FiltersInProgressAndDoneNarrowTheRestAndTogetherListBoth() {
        let done: Set<String> = ["chat-old", "run-new"]
        XCTAssertEqual(filterIDs(V2FilterSelection(filters: [.done]), done: done), ["run-new", "chat-old"],
                       "Done looks through every chat, cron runs included, as Starred does")
        XCTAssertEqual(filterIDs(V2FilterSelection(filters: [.inProgress]), done: done),
                       ["chat-new", "voice", "telegram", "run-old"])
        XCTAssertEqual(filterIDs(V2FilterSelection(filters: [.inProgress, .source(.chat)]), done: done), ["chat-new"])
        XCTAssertEqual(filterIDs(V2FilterSelection(filters: [.done, .unread]), unread: ["chat-new", "chat-old"], done: done),
                       ["chat-old"], "Done narrows a status")
        XCTAssertEqual(filterIDs(V2FilterSelection(filters: [.inProgress, .done]), done: done).count, 6,
                       "the two together list both")
        let selection = V2FilterSelection(rawValue: "done,unread")
        XCTAssertEqual(selection, V2FilterSelection(filters: [.done, .unread]))
        XCTAssertTrue(selection.flattens)
        XCTAssertEqual(selection.withoutProgress, V2FilterSelection(filters: [.unread]))
        XCTAssertEqual(V2FilterSelection(filters: [.inProgress]).emptyStateFilter, .inProgress)
        XCTAssertEqual(selection.facet(.inProgress), V2FilterSelection(filters: [.inProgress, .unread]),
                       "In progress counts beside the other groups, not beside Done")
    }

    func testChatDoneMarksFollowTheConversationPerProfile() {
        let compacted = SessionSummary(
            id: "chat-2", alternateIds: ["chat-1"], title: "chat", model: "Hermes", updatedLabel: "now",
            lastActivityAt: nil, profile: "default", source: .chat, isActive: false, isArchived: false,
            lineageRootId: "chat-1"
        )
        let original = filterRow("chat-1", source: .chat)
        let dashboard = UUID()
        var marks = ChatDoneMarks().setting(compacted, done: true, profile: "default", dashboardID: dashboard)
        XCTAssertEqual(ChatDoneMarks.ids(for: compacted), ["chat-1", "chat-2"], "the lineage root first")
        XCTAssertTrue(marks.isDone(original, profile: "default"), "a compacted chat keeps its mark")
        XCTAssertFalse(marks.isDone(original, profile: "work"), "marks are per profile")
        marks = marks.setting(original, done: false, profile: "default", dashboardID: dashboard)
        XCTAssertFalse(marks.isDone(compacted, profile: "default"))

        let read = ChatDoneMarks.marks(from: ["done": [
            ["ids": ["chat-1", "chat-2"], "at": 1_000.0, "by": "agent"],
            ["ids": [], "at": 1.0, "by": "user"],
            ["ids": ["x"]]
        ]])
        XCTAssertEqual(read, [ChatDoneMarks.Mark(ids: ["chat-1", "chat-2"], at: Date(timeIntervalSince1970: 1_000), byAgent: true)])
        XCTAssertNil(ChatDoneMarks.marks(from: ["error": "nope"]))
        marks = marks.replacing(read ?? [], profile: "default", dashboardID: dashboard)
        XCTAssertTrue(marks.isDone(compacted, profile: "default"))
        let other = marks.replacing([], profile: "work", dashboardID: UUID())
        XCTAssertFalse(other.isDone(compacted, profile: "default"), "another dashboard's read drops this one's marks")
        XCTAssertEqual(ChatDoneMarks.readPath(profile: "my bot"), "/api/plugins/conduit_push/chats/done?profile=my%20bot")
        XCTAssertEqual(ChatDoneMarks.savePath(profile: "default"), "/api/plugins/conduit_push/chats/done")
        XCTAssertEqual(ChatDoneMarks.body(for: compacted, done: true)["ids"] as? [String], ["chat-1", "chat-2"])
    }

    func testChatMutesFollowTheConversationAndEnd() {
        let compacted = SessionSummary(
            id: "chat-2", alternateIds: ["chat-1"], title: "chat", model: "Hermes", updatedLabel: "now",
            lastActivityAt: nil, profile: "default", source: .chat, isActive: false, isArchived: false,
            lineageRootId: "chat-1"
        )
        let original = filterRow("chat-1", source: .chat)
        let other = filterRow("chat-9", source: .chat)
        let dashboard = UUID()
        let now = Date(timeIntervalSince1970: 1_000_000)
        var mutes = ChatMutes().setting(compacted, duration: .oneHour, profile: "default", dashboardID: dashboard, now: now)
        XCTAssertEqual(mutes.mute(for: original, profile: "default", now: now)?.until, now.addingTimeInterval(3600),
                       "a compacted chat keeps its mute")
        XCTAssertNil(mutes.mute(for: other, profile: "default", now: now))
        XCTAssertNil(mutes.mute(for: original, profile: "work", now: now), "mutes are per profile")
        XCTAssertNil(mutes.mute(for: original, profile: "default", now: now.addingTimeInterval(3600)), "a timed mute ends")
        mutes = mutes.setting(original, duration: .untilUnmuted, profile: "default", dashboardID: dashboard, now: now)
        XCTAssertNotNil(mutes.mute(for: compacted, profile: "default", now: now.addingTimeInterval(1e9)))
        XCTAssertNil(mutes.mute(for: compacted, profile: "default", now: now)?.until)
        mutes = mutes.setting(original, duration: nil, profile: "default", dashboardID: dashboard, now: now)
        XCTAssertNil(mutes.mute(for: compacted, profile: "default", now: now), "unmuted")

        XCTAssertEqual(ChatMutes.Duration.allCases.map(\.seconds), [900, 3600, 10800, 28800, 86400, nil])
        XCTAssertEqual(ChatMutes.body(for: compacted, duration: .threeHours)["mute_s"] as? Int, 10800)
        XCTAssertEqual(ChatMutes.body(for: compacted, duration: .eightHours)["mute_s"] as? Int, 28800)
        XCTAssertEqual(ChatMutes.body(for: compacted, duration: .fifteenMinutes)["mute_s"] as? Int, 900)
        XCTAssertTrue(ChatMutes.body(for: compacted, duration: .untilUnmuted)["mute_s"] is NSNull)
        XCTAssertEqual(ChatMutes.body(for: compacted, duration: nil)["mute_s"] as? Int, 0)
        XCTAssertEqual(ChatMutes.body(for: compacted, duration: nil)["session_ids"] as? [String], ["chat-2", "chat-1"],
                       "the chat's own ids")
        let branch = SessionSummary(
            id: "branch-1", alternateIds: [], title: "branch", model: "Hermes", updatedLabel: "now",
            lastActivityAt: nil, profile: "default", source: .chat, isActive: false, isArchived: false,
            lineageRootId: "chat-1"
        )
        XCTAssertEqual(ChatMutes.ids(for: branch), ["branch-1"], "never the lineage root")
        let branchMuted = ChatMutes().setting(branch, duration: .oneHour, profile: "default", dashboardID: dashboard, now: now)
        XCTAssertNotNil(branchMuted.mute(for: branch, profile: "default", now: now))
        XCTAssertNil(branchMuted.mute(for: original, profile: "default", now: now), "muting a branch leaves its parent")
        // A compaction's tip that keeps the old id only as its lineage root
        // finds a mute set before the compaction through the plugin's answer,
        // which names every session the chat ran under.
        let tip = SessionSummary(
            id: "chat-3", alternateIds: [], title: "chat", model: "Hermes", updatedLabel: "now",
            lastActivityAt: nil, profile: "default", source: .chat, isActive: false, isArchived: false,
            lineageRootId: "chat-1"
        )
        let answered = ChatMutes().replacing([ChatMutes.Mute(ids: ["chat-1", "chat-3"], until: nil)], profile: "default",
                                             dashboardID: dashboard)
        XCTAssertNotNil(answered.mute(for: tip, profile: "default", now: now))
        XCTAssertEqual(ChatMutes.path(profile: "my bot"), "/api/plugins/conduit_push/notifications/muted-chats?profile=my%20bot")

        let read = ChatMutes.mutes(from: ["chats": [
            ["session_ids": ["chat-1"], "until": 5.0, "remaining_s": 60],
            ["session_ids": ["chat-5"], "until": NSNull(), "remaining_s": NSNull()],
            ["session_ids": [String](), "remaining_s": 1],
            ["session_ids": ["x"], "remaining_s": "soon"]
        ]], now: now)
        XCTAssertEqual(read, [
            ChatMutes.Mute(ids: ["chat-1"], until: now.addingTimeInterval(60)),
            ChatMutes.Mute(ids: ["chat-5"], until: nil)
        ], "the time left, on this device's clock")
        XCTAssertNil(ChatMutes.mutes(from: ["error": "nope"]))
        let replaced = ChatMutes().replacing(read ?? [], profile: "default", dashboardID: dashboard)
        XCTAssertNotNil(replaced.mute(for: compacted, profile: "default", now: now))
        XCTAssertTrue(replaced.hasRead("Default", dashboardID: dashboard))
        XCTAssertNil(replaced.replacing([], profile: "work", dashboardID: UUID()).mute(for: compacted, profile: "default", now: now),
                     "another dashboard's read drops this one's mutes")
    }

    func testRoomMutesFollowTheRoomAndEnd() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        var mutes = RoomMutes().setting("trip", duration: .threeHours, now: now)
        XCTAssertEqual(mutes.mute(for: "trip", now: now)?.until, now.addingTimeInterval(10800))
        XCTAssertNil(mutes.mute(for: "other", now: now))
        XCTAssertNil(mutes.mute(for: "trip", now: now.addingTimeInterval(10800)), "a timed mute ends")
        mutes = mutes.setting("trip", duration: .untilUnmuted, now: now)
        XCTAssertNotNil(mutes.mute(for: "trip", now: now.addingTimeInterval(1e9)))
        XCTAssertNil(mutes.mute(for: "trip", now: now)?.until)
        mutes = mutes.setting("trip", duration: nil, now: now)
        XCTAssertNil(mutes.mute(for: "trip", now: now), "unmuted")

        XCTAssertEqual(RoomMutes.body(roomID: "trip", duration: .eightHours)["mute_s"] as? Int, 28800)
        XCTAssertTrue(RoomMutes.body(roomID: "trip", duration: .untilUnmuted)["mute_s"] is NSNull)
        XCTAssertEqual(RoomMutes.body(roomID: "trip", duration: nil)["mute_s"] as? Int, 0)
        XCTAssertEqual(RoomMutes.body(roomID: "trip", duration: nil)["room_id"] as? String, "trip")
        XCTAssertEqual(RoomMutes.path(profile: "my bot"),
                       "/api/plugins/conduit_push/rooms/muted?profile=my%20bot")
        let read = RoomMutes.mutes(from: ["rooms": [
            ["room_id": "trip", "remaining_s": 60],
            ["room_id": "quiet", "remaining_s": NSNull()],
            ["room_id": "", "remaining_s": 1],
            ["room_id": "soon", "remaining_s": "later"]
        ]], now: now)
        XCTAssertEqual(read, [
            RoomMutes.Mute(roomID: "trip", until: now.addingTimeInterval(60)),
            RoomMutes.Mute(roomID: "quiet", until: nil)
        ], "the time left, on this device's clock")
        XCTAssertNil(RoomMutes.mutes(from: ["error": "nope"]))
    }

    /// An AppState that offers Done (V2 on, a plugin with the route) over a
    /// bridge whose requests wait for the test to answer them.
    @MainActor
    private func chatDoneAppState() throws -> (AppState, HeldDashboardRequests) {
        let standard = UserDefaults.standard
        let savedShell = standard.object(forKey: V2ShellPreference.key)
        standard.set(true, forKey: V2ShellPreference.key)
        addTeardownBlock {
            if let savedShell {
                standard.set(savedShell, forKey: V2ShellPreference.key)
            } else {
                standard.removeObject(forKey: V2ShellPreference.key)
            }
        }
        let appState = AppState(defaults: makeScratchDefaults("ChatDoneMarks"), loadSavedConnection: false)
        appState.notifierPlugin = NotifierPluginStatus(state: .reported(
            version: NotifierPluginStatus.recommendedVersion, capabilities: [ChatDoneMarks.capability]))
        let held = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        appState.dashboardTicketBridge = held.bridge
        XCTAssertTrue(appState.chatDoneAvailable)
        return (appState, held)
    }

    @MainActor
    private func untilChatDone(_ condition: @MainActor () -> Bool, _ message: String,
                               file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), message, file: file, line: line)
    }

    /// A read that went out before a mark can't take it away, and the
    /// write's answer reads the marks again.
    @MainActor
    func testADoneMarkOutlivesAReadSentBeforeIt() async throws {
        let (appState, held) = try chatDoneAppState()
        defer { held.shutdown() }
        let chat = filterRow("chat-1", source: .chat)
        appState.refreshChatDoneMarks(profiles: [appState.activeProfile])
        try await held.waitForRequests(1)
        appState.setSessionDone(chat, done: true)
        XCTAssertTrue(appState.isSessionDone(chat), "marked at once")
        try await held.waitForRequests(2)
        XCTAssertEqual(held.sent.map(\.method), ["GET", "POST"])

        try await held.answer(["done": [Any]()], at: 0)
        try await untilChatDone({ appState.chatDoneMarksReads.isEmpty }, "the early read answered")
        XCTAssertTrue(appState.isSessionDone(chat), "the read from before the mark is dropped")

        try await held.answer(["ok": true])
        try await held.waitForRequests(3)
        XCTAssertEqual(held.sent.last?.method, "GET", "the write's answer reads the marks again")
        try await held.answer(["done": [Any]()])
        try await untilChatDone({ !appState.isSessionDone(chat) }, "a mark the host doesn't keep goes, as the host has it")
    }

    /// Writes for one profile go out one at a time, in the order made.
    @MainActor
    func testDoneMarkWritesGoOutInTheOrderMade() async throws {
        let (appState, held) = try chatDoneAppState()
        defer { held.shutdown() }
        let chat = filterRow("chat-1", source: .chat)
        appState.setSessionDone(chat, done: true)
        appState.setSessionDone(chat, done: false)
        XCTAssertFalse(appState.isSessionDone(chat), "the last one shows")
        try await held.waitForRequests(1)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(held.sent.count, 1, "the second waits for the first")
        try await held.answer(["ok": true])
        try await held.waitForRequests(2)
        XCTAssertEqual(held.sent.map(\.method), ["POST", "POST"])
        try await held.answer(["ok": true])
        try await held.waitForRequests(3)
        XCTAssertEqual(held.sent.last?.method, "GET", "then one read, once both are answered")
    }

    /// The read interval holds only while a read of this dashboard's marks
    /// for the profile is kept: marks another dashboard's read dropped are
    /// read again at once, even after this dashboard's marks are back.
    @MainActor
    func testDoneMarksAnotherDashboardDroppedAreReadAgainAtOnce() async throws {
        let (appState, held) = try chatDoneAppState()
        defer { held.shutdown() }
        let profile = appState.activeProfile
        appState.refreshChatDoneMarks(profiles: [profile])
        try await held.waitForRequests(1)
        try await held.answer(["done": [Any]()])
        try await untilChatDone({ appState.chatDoneMarksReads.isEmpty }, "read")
        XCTAssertTrue(appState.chatDoneMarks.hasRead(profile, dashboardID: appState.activeDashboardID))

        appState.refreshChatDoneMarks(profiles: [profile])
        XCTAssertTrue(appState.chatDoneMarksReads.isEmpty, "within the interval: not read again")

        // Another dashboard's read dropped them; this one's marks came back
        // with another profile's read.
        appState.chatDoneMarks = ChatDoneMarks()
            .replacing([], profile: "elsewhere", dashboardID: UUID())
            .replacing([], profile: "work", dashboardID: appState.activeDashboardID)
        XCTAssertFalse(appState.chatDoneMarks.hasRead(profile, dashboardID: appState.activeDashboardID))
        appState.refreshChatDoneMarks(profiles: [profile])
        XCTAssertFalse(appState.chatDoneMarksReads.isEmpty, "read again at once")
        try await held.waitForRequests(2)
    }

    /// An AppState that offers Mute (a plugin with the route) over a bridge
    /// whose requests wait for the test.
    @MainActor
    private func chatMuteAppState() throws -> (AppState, HeldDashboardRequests) {
        let (appState, held) = try chatDoneAppState()
        appState.notifierPlugin = NotifierPluginStatus(state: .reported(
            version: NotifierPluginStatus.recommendedVersion, capabilities: [ChatDoneMarks.capability, ChatMutes.capability]))
        XCTAssertTrue(appState.chatMuteAvailable)
        return (appState, held)
    }

    /// Issue 3032: mute writes and reads fenced as Done marks are. A write's
    /// answer replaces what showed at once; writes go one at a time; a read
    /// from before a write is dropped, and read again when the write's
    /// answer came while it was out.
    @MainActor
    func testChatMuteWritesAndReadsAreFencedAsDoneMarksAre() async throws {
        let (appState, held) = try chatMuteAppState()
        defer { held.shutdown() }
        let chat = filterRow("chat-1", source: .chat)
        let mutedByHost: [String: Any] = ["chats": [["session_ids": ["chat-1"], "until": NSNull(), "remaining_s": NSNull()]]]

        // A read goes out, then a mute: shown at once.
        appState.refreshChatMutes(profiles: [appState.activeProfile], force: true)
        try await held.waitForRequests(1)
        appState.setSessionMute(chat, duration: .oneHour)
        XCTAssertNotNil(appState.sessionMute(chat)?.until, "muted at once, for an hour")
        try await held.waitForRequests(2)
        XCTAssertEqual(held.sent.map(\.method), ["GET", "PUT"])
        // The write's answer replaces it: the host kept it until unmuted.
        try await held.answer(mutedByHost, at: 1)
        try await untilChatDone({ appState.sessionMute(chat)?.until == nil && appState.sessionMute(chat) != nil },
                                "the host's answer shows")
        // The read from before the write is dropped, and read again.
        try await held.answer(["chats": [Any]()], at: 0)
        try await held.waitForRequests(3)
        XCTAssertEqual(held.sent.last?.method, "GET")
        XCTAssertNotNil(appState.sessionMute(chat), "the dropped read took nothing away")
        try await held.answer(mutedByHost)
        try await untilChatDone({ appState.chatMutesReads.isEmpty }, "read again")
        XCTAssertNotNil(appState.sessionMute(chat))

        // Two writes: the second waits for the first, the last one shows.
        appState.setSessionMute(chat, duration: nil)
        appState.setSessionMute(chat, duration: .fifteenMinutes)
        XCTAssertNotNil(appState.sessionMute(chat)?.until)
        try await held.waitForRequests(4)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(held.sent.count, 4, "the second waits for the first")
        try await held.answer(["chats": [Any]()])
        try await held.waitForRequests(5)
        XCTAssertEqual(held.sent.last?.method, "PUT")
        XCTAssertNotNil(appState.sessionMute(chat), "the first's answer doesn't replace the second's mute")

        // Signed in again before the answer: it isn't this bridge's.
        let other = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        defer { other.shutdown() }
        appState.dashboardTicketBridge = other.bridge
        try await held.answer(["chats": [Any]()])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNotNil(appState.sessionMute(chat), "an answer from the bridge before is dropped")
    }

    /// Another combined dashboard's chat is marked done and muted on its
    /// own dashboard, through that dashboard's kept bridge: the screen's
    /// chat under the same id, and the screen's plugin, are left alone.
    @MainActor
    func testAFarChatsDoneMarkAndMuteAreKeptOnItsOwnDashboard() async throws {
        let (appState, held) = try chatMuteAppState()
        defer { held.shutdown() }
        let far = UUID()
        let farHeld = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        defer { farHeld.shutdown() }
        let connection = HermesConnection(baseUrl: "http://127.0.0.1:1", ticket: "held")
        let kept = KeptDashboardRuntime(client: HermesClient(connection: connection, profile: "default"),
                                        bridge: farHeld.bridge, connection: connection, keptAt: Date())
        appState.keptDashboardRuntimes[far] = kept
        let screenChat = filterRow("chat-1", source: .chat)
        var chat = screenChat
        chat.combinedDashboardID = far

        // Its plugin's report decides, not the screen's.
        XCTAssertFalse(appState.canMarkSessionDone(chat))
        XCTAssertFalse(appState.canMuteSession(chat))
        appState.setSessionDone(chat, done: true)
        XCTAssertFalse(appState.isSessionDone(chat))
        kept.runtime.notifierPlugin = NotifierPluginStatus(state: .reported(
            version: NotifierPluginStatus.recommendedVersion, capabilities: [ChatDoneMarks.capability, ChatMutes.capability]))
        XCTAssertTrue(appState.canMarkSessionDone(chat))
        XCTAssertTrue(appState.canMuteSession(chat))

        appState.setSessionDone(chat, done: true)
        XCTAssertTrue(appState.isSessionDone(chat), "marked at once")
        XCTAssertFalse(appState.isSessionDone(screenChat), "the screen's chat under its id isn't")
        try await farHeld.waitForRequests(1)
        XCTAssertEqual(farHeld.sent.map(\.method), ["POST"])
        try await farHeld.answer(["ok": true])
        try await farHeld.waitForRequests(2)
        XCTAssertEqual(farHeld.sent.last?.method, "GET", "the write's answer reads its dashboard's marks again")
        try await farHeld.answer(["done": [["ids": ["chat-1"], "at": 1, "by": "user"]]])
        try await untilChatDone({ appState.chatDoneMarksReads.isEmpty }, "read")
        XCTAssertTrue(appState.isSessionDone(chat))
        XCTAssertEqual(appState.chatDoneMarks, ChatDoneMarks(), "the screen's marks are untouched")

        appState.setSessionMute(chat, duration: .oneHour)
        XCTAssertNotNil(appState.sessionMute(chat)?.until, "muted at once")
        XCTAssertNil(appState.sessionMute(screenChat))
        try await farHeld.waitForRequests(3)
        XCTAssertEqual(farHeld.sent.last?.method, "PUT")
        try await farHeld.answer(["chats": [["session_ids": ["chat-1"], "until": NSNull(), "remaining_s": NSNull()]]])
        try await untilChatDone({ appState.sessionMute(chat) != nil && appState.sessionMute(chat)?.until == nil },
                                "its host's answer shows")
        XCTAssertEqual(appState.chatMutes, ChatMutes())
        XCTAssertTrue(held.sent.isEmpty, "nothing went to the dashboard on screen")

        // Its list's read brings both, each at its interval.
        appState.refreshFarChatMarks(far, profiles: ["default"], force: true)
        try await farHeld.waitForRequests(5)
        XCTAssertEqual(farHeld.sent.suffix(2).map(\.method), ["GET", "GET"])
        try await farHeld.answer(["done": [["ids": ["chat-1"], "at": 1, "by": "user"]]], toPathEnding: "/chats/done")
        try await farHeld.answer(["chats": [["session_ids": ["chat-1"], "until": NSNull(), "remaining_s": NSNull()]]],
                                 toPathEnding: "/muted-chats")
        try await untilChatDone({ appState.chatDoneMarksReads.isEmpty && appState.chatMutesReads.isEmpty }, "both read")
        // The poll's pass inside their interval reads neither; past it, both
        // again (#3322's review, issue 3324).
        let readAt = Date()
        appState.refreshFarChatMarks(far, profiles: ["default"], now: readAt.addingTimeInterval(20))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(farHeld.sent.count, 5, "a pass inside the interval reads nothing")
        appState.refreshFarChatMarks(far, profiles: ["default"],
                                     now: readAt.addingTimeInterval(AppState.farChatMarksReadInterval + 1))
        try await farHeld.waitForRequests(7)
        XCTAssertEqual(farHeld.sent.suffix(2).map(\.method), ["GET", "GET"], "past it, both are read again")
        try await farHeld.answer(["done": [["ids": ["chat-1"], "at": 1, "by": "user"]]], toPathEnding: "/chats/done")
        try await farHeld.answer(["chats": [["session_ids": ["chat-1"], "until": NSNull(), "remaining_s": NSNull()]]],
                                 toPathEnding: "/muted-chats")
        try await untilChatDone({ appState.chatDoneMarksReads.isEmpty && appState.chatMutesReads.isEmpty }, "read again")

        // The filters follow the list's rows: this dashboard's plugin, or a
        // combined one's whose rows it shows.
        appState.notifierPlugin = NotifierPluginStatus(state: .reported(
            version: NotifierPluginStatus.recommendedVersion, capabilities: []))
        XCTAssertFalse(appState.chatDoneAvailable)
        XCTAssertFalse(appState.chatDoneFilterAvailable, "outside the combined group its rows aren't listed")
        XCTAssertFalse(appState.canMarkSessionDone(screenChat), "this dashboard's chat still isn't marked")
        XCTAssertTrue(appState.canMarkSessionDone(chat))

        // Dropped: its row keeps the marks read last, and offers no change.
        // Through the drop itself, which lets its profiles list go: a row
        // spelling its profile in another case still finds the marks read
        // under the list's spelling (#3230's review, issue 3252).
        var spelled = chat
        spelled.profile = "Default"
        appState.dropKeptDashboardRuntime(far)
        XCTAssertNil(appState.keptDashboardRuntimes[far])
        XCTAssertFalse(appState.canMarkSessionDone(chat))
        XCTAssertFalse(appState.canMuteSession(chat))
        XCTAssertTrue(appState.isSessionDone(chat))
        XCTAssertNotNil(appState.sessionMute(chat))
        XCTAssertTrue(appState.isSessionDone(spelled), "its Done dim stays whatever case the row spells")
        XCTAssertNotNil(appState.sessionMute(spelled), "and so does its bell")
        // Out of the group: its marks go.
        appState.dropFarChatMarksOutsideTheGroup()
        XCTAssertTrue(appState.farChatDoneMarks.isEmpty)
        XCTAssertTrue(appState.farChatMutes.isEmpty)

        // Kept again, then its bridge swapped while a mute write is out
        // (#3230's review, issue 3252): the write's answer isn't the new
        // connection's, so the mutes are read again through it.
        let firstHeld = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        defer { firstHeld.shutdown() }
        let swapHeld = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        defer { swapHeld.shutdown() }
        let capabilities = NotifierPluginStatus(state: .reported(
            version: NotifierPluginStatus.recommendedVersion, capabilities: [ChatDoneMarks.capability, ChatMutes.capability]))
        let keptAgain = KeptDashboardRuntime(client: HermesClient(connection: connection, profile: "default"),
                                             bridge: firstHeld.bridge, connection: connection, keptAt: Date())
        keptAgain.runtime.notifierPlugin = capabilities
        appState.keptDashboardRuntimes[far] = keptAgain
        XCTAssertTrue(appState.canMuteSession(chat))
        appState.setSessionMute(chat, duration: .oneHour)
        try await firstHeld.waitForRequests(1)
        XCTAssertEqual(firstHeld.sent.last?.method, "PUT")
        let swapped = KeptDashboardRuntime(client: HermesClient(connection: connection, profile: "default"),
                                           bridge: swapHeld.bridge, connection: connection, keptAt: Date())
        swapped.runtime.notifierPlugin = capabilities
        appState.keptDashboardRuntimes[far] = swapped
        try await firstHeld.answer(["chats": [["session_ids": ["chat-1"], "until": NSNull(), "remaining_s": NSNull()]]])
        try await swapHeld.waitForRequests(1)
        XCTAssertEqual(swapHeld.sent.first?.method, "GET", "read again through the connection kept now")
        try await swapHeld.answer(["chats": [Any]()])
        try await untilChatDone({ appState.sessionMute(chat) == nil }, "what the host keeps now shows")
        XCTAssertTrue(held.sent.isEmpty, "nothing went to the dashboard on screen")
    }

    /// #3230's review (issue 3252): the Done filters follow rows that can
    /// carry a mark. A combined dashboard kept with Done marks offers them
    /// while All lists its rows; All off, or its connection let go,
    /// withholds them when the screen's own plugin has none.
    @MainActor
    func testTheDoneFilterFollowsAFarDashboardOnlyWhileAllListsItsRows() async throws {
        let (appState, held) = try chatDoneAppState()
        defer { held.shutdown() }
        let screen = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "http://127.0.0.1:1")
        let farDashboard = SavedDashboard(id: UUID(), label: "VPS", normalizedURL: "http://127.0.0.1:2")
        var registry = SavedDashboardRegistry(activeDashboardID: screen.id, dashboards: [screen, farDashboard])
        registry.dashboards = registry.dashboards.map { dashboard in
            var dashboard = dashboard
            dashboard.combined = true
            return dashboard
        }
        appState.savedDashboardRegistry = registry
        XCTAssertTrue(appState.isInCombinedGroup(screen.id))
        appState.notifierPlugin = NotifierPluginStatus(state: .reported(
            version: NotifierPluginStatus.recommendedVersion, capabilities: []))
        XCTAssertFalse(appState.chatDoneAvailable)
        let farHeld = HeldDashboardRequests(baseURL: "http://127.0.0.1:2")
        defer { farHeld.shutdown() }
        let connection = HermesConnection(baseUrl: "http://127.0.0.1:2", ticket: "held")
        let kept = KeptDashboardRuntime(client: HermesClient(connection: connection, profile: "default"),
                                        bridge: farHeld.bridge, connection: connection, keptAt: Date())
        kept.runtime.notifierPlugin = NotifierPluginStatus(state: .reported(
            version: NotifierPluginStatus.recommendedVersion, capabilities: [ChatDoneMarks.capability]))
        appState.keptDashboardRuntimes[farDashboard.id] = kept

        appState.setAllProfilesChatsOn(true)
        XCTAssertTrue(appState.isAllProfilesChatsOn)
        XCTAssertTrue(appState.chatDoneFilterAvailable, "All lists its rows, which carry its marks")
        appState.setAllProfilesChatsOn(false)
        XCTAssertFalse(appState.chatDoneFilterAvailable, "All off lists none of its rows")
        appState.setAllProfilesChatsOn(true)
        XCTAssertTrue(appState.chatDoneFilterAvailable)
        appState.dropKeptDashboardRuntime(farDashboard.id)
        XCTAssertFalse(appState.chatDoneFilterAvailable, "no connection kept that keeps Done marks")
    }

    /// Another combined dashboard's chat is starred under its own
    /// dashboard on this phone, and its read flag is Hermes' there, set
    /// through that dashboard's kept bridge: the screen's chat under the
    /// same id keeps its own star and read state.
    @MainActor
    func testAFarChatsStarAndReadFlagAreKeptOnItsOwnDashboard() async throws {
        let (appState, held) = try chatMuteAppState()
        defer { held.shutdown() }
        let far = UUID()
        let farHeld = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        defer { farHeld.shutdown() }
        let connection = HermesConnection(baseUrl: "http://127.0.0.1:1", ticket: "held")
        appState.keptDashboardRuntimes[far] = KeptDashboardRuntime(
            client: HermesClient(connection: connection, profile: "default"),
            bridge: farHeld.bridge, connection: connection, keptAt: Date())
        let screenChat = filterRow("chat-1", source: .chat)
        var chat = screenChat
        chat.combinedDashboardID = far
        appState.combinedDashboardChats[far] = CombinedDashboardChats(
            bridge: ObjectIdentifier(farHeld.bridge), profiles: ["default"], sessions: [chat], at: Date())
        let farScope = AppState.dashboardPreferenceBucket(far)
        let screenScope = AppState.dashboardPreferenceBucket(appState.dashboardIDOnScreen)

        // No visible stars is not an empty sync store. Only the far dashboard
        // keeps the unstar, until its host acknowledges that exact change.
        func assertFarUnstar(line: UInt = #line) throws {
            let saved = SessionStars(defaults: appState.defaults, scope: farScope)
            XCTAssertEqual(appState.farSessionStarsByDashboard[far], saved, line: line)
            XCTAssertTrue(saved.idsByProfile.isEmpty, line: line)
            XCTAssertFalse(saved.isStarred(screenChat, profile: "DEFAULT"), line: line)
            XCTAssertNil(appState.defaults.object(forKey: SessionStars.storageKey(scope: farScope)), line: line)
            let records = saved.sharedChatStarRecords(for: "default")
            let unstar = try XCTUnwrap(records[screenChat.id], line: line)
            XCTAssertFalse(unstar.starred, line: line)
            XCTAssertGreaterThan(unstar.updatedAt, 0, line: line)
            var expected = SessionStars()
            expected.applySharedChatStarRecords([screenChat.id: unstar], profile: "Default")
            XCTAssertEqual(saved, expected, "only the original profile's unstar survives", line: line)
            XCTAssertEqual(appState.sessionStars, SessionStars(), line: line)
            XCTAssertEqual(SessionStars(defaults: appState.defaults, scope: screenScope), SessionStars(), line: line)
        }

        // Its star: this phone's, under its dashboard.
        XCTAssertFalse(appState.isSessionStarred(chat))
        appState.toggleSessionStarred(chat)
        XCTAssertTrue(appState.isSessionStarred(chat))
        XCTAssertFalse(appState.isSessionStarred(screenChat), "the screen's chat under its id isn't")
        XCTAssertEqual(appState.sessionStars, SessionStars(), "the screen's stars are untouched")
        XCTAssertTrue(SessionStars(defaults: appState.defaults, scope: farScope).isStarred(screenChat, profile: "default"),
                      "where its own list reads it once it's on screen")
        appState.toggleSessionStarred(chat)
        XCTAssertFalse(appState.isSessionStarred(chat))
        // A star kept under another spelling of its profile is still its star.
        var stars = SessionStars()
        stars.set(screenChat, starred: true, profile: "Default")
        stars.save(to: appState.defaults, scope: farScope)
        appState.farSessionStarsByDashboard = [:]
        XCTAssertTrue(appState.isSessionStarred(chat))
        appState.toggleSessionStarred(chat)
        XCTAssertFalse(appState.isSessionStarred(chat))
        try assertFarUnstar()
        // Deleted there: its star goes from its own dashboard's, however
        // its profile is spelled, and the screen's stars stay.
        appState.toggleSessionStarred(chat)
        XCTAssertTrue(appState.isSessionStarred(chat))
        XCTAssertTrue(SessionStars(defaults: appState.defaults, scope: farScope).isStarred(screenChat, profile: "default"))
        XCTAssertNil(appState.defaults.object(forKey: SessionStars.tombstoneStorageKey(scope: farScope)))
        appState.dropFarSessionStar(screenChat, profile: "DEFAULT", in: far)
        XCTAssertFalse(appState.isSessionStarred(chat))
        try assertFarUnstar()
        XCTAssertEqual(appState.sessionStars, SessionStars())
        // Out of the group (issue 3252): only the copy read for its rows
        // goes; its stars stay on this phone for when it's back.
        appState.toggleSessionStarred(chat)
        XCTAssertNotNil(appState.farSessionStarsByDashboard[far])
        XCTAssertFalse(appState.isInCombinedGroup(far))
        appState.dropFarChatMarksOutsideTheGroup()
        XCTAssertNil(appState.farSessionStarsByDashboard[far], "the copy read for its rows goes")
        XCTAssertTrue(SessionStars(defaults: appState.defaults, scope: farScope).isStarred(screenChat, profile: "default"),
                      "its stars stay in its own dashboard's defaults")
        XCTAssertTrue(appState.isSessionStarred(chat), "read again from them")
        appState.toggleSessionStarred(chat)
        XCTAssertFalse(appState.isSessionStarred(chat))

        // Its read flag: shown at once, written on its own dashboard.
        XCTAssertFalse(appState.isSessionUnread(chat))
        appState.markSessionUnread(chat)
        XCTAssertTrue(appState.isSessionUnread(chat), "shown at once")
        XCTAssertFalse(appState.isSessionUnread(screenChat))
        XCTAssertNotNil(appState.combinedDashboardChats[far]?.seededAt, "a list read from before can't put the old flag back")
        try await farHeld.answer([String: Any](), toPathEnding: "/mutation-snapshot")
        try await farHeld.waitForRequests(1, method: "PATCH")
        XCTAssertEqual(farHeld.requests(method: "PATCH").count, 1)
        XCTAssertTrue(farHeld.requests(method: "PATCH").last?.path.hasSuffix("/api/sessions/chat-1") ?? false)
        try await farHeld.answer(toMethod: "PATCH")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(appState.isSessionUnread(chat))

        // Refused: the row goes back.
        appState.markSessionRead(chat)
        XCTAssertFalse(appState.isSessionUnread(chat))
        try await farHeld.answer([String: Any](), toPathEnding: "/mutation-snapshot")
        try await farHeld.waitForRequests(2, method: "PATCH")
        try await farHeld.answer(["detail": "no"], status: 500, toMethod: "PATCH")
        try await untilChatDone({ appState.isSessionUnread(chat) }, "the refused change goes back")

        // Marking a nest read (as Mark All Read does) reaches a far row on
        // its own dashboard, after the write before it.
        appState.markSessionNestRead([chat])
        XCTAssertFalse(appState.isSessionUnread(chat))
        try await farHeld.answer([String: Any](), toPathEnding: "/mutation-snapshot")
        try await farHeld.waitForRequests(3, method: "PATCH")
        XCTAssertEqual(farHeld.requests(method: "PATCH").count, 3)
        try await farHeld.answer(toMethod: "PATCH")
        try await untilChatDone({ appState.farReadFlagWriteTail[far] == nil }, "the write ends")
        XCTAssertFalse(appState.isSessionUnread(chat))

        // Two changes before the first is answered: the row keeps showing
        // the later one over the earlier one's answer, and when the later
        // one is refused it goes back to the flag Hermes took last.
        appState.markSessionUnread(chat)
        appState.markSessionRead(chat)
        XCTAssertFalse(appState.isSessionUnread(chat))
        try await farHeld.answer([String: Any](), toPathEnding: "/mutation-snapshot")
        try await farHeld.waitForRequests(4, method: "PATCH")
        // Issue 3252: the second change's requests wait for the first
        // write's answer, so the two never cross on the way.
        XCTAssertNotNil(appState.farReadFlagWriteTail[far], "the first write is on its way")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(farHeld.requests(method: "PATCH").count, 4, "the second change waits for the first's answer")
        XCTAssertEqual(farHeld.sent.filter { $0.path.hasSuffix("/mutation-snapshot") }.count, 4,
                       "the second change's snapshot read waits too")
        try await farHeld.answer(toMethod: "PATCH")
        try await farHeld.answer([String: Any](), toPathEnding: "/mutation-snapshot")
        try await farHeld.waitForRequests(5, method: "PATCH")
        XCTAssertFalse(appState.isSessionUnread(chat), "the earlier answer doesn't put its flag back over the later change")
        try await farHeld.answer(["detail": "no"], status: 500, toMethod: "PATCH")
        try await untilChatDone({ appState.isSessionUnread(chat) }, "back to the flag Hermes took last")
        try await untilChatDone({ appState.farReadFlagWriteTail[far] == nil }, "the writes end")
        XCTAssertTrue(appState.farReadFlagChanges.isEmpty)
        XCTAssertTrue(held.sent.isEmpty, "nothing went to the dashboard on screen")

        // Not connected: nothing changes.
        appState.keptDashboardRuntimes[far] = nil
        appState.markSessionRead(chat)
        XCTAssertTrue(appState.isSessionUnread(chat))
        XCTAssertEqual(farHeld.requests(method: "PATCH").count, 5)
    }

    /// Issue 3767: a read made on another combined dashboard's row settles
    /// the chat on its own dashboard too. Its mark lives in that dashboard's
    /// own ledger, so the far write clears it there and records the flag on
    /// its way, and a switch back reads the chat the user just read, never
    /// the mark it left behind. The mirror holds too: a mark made from its
    /// far row is kept in that dashboard's ledger.
    @MainActor
    func testAReadMadeOnAFarRowSettlesItsOwnDashboardsLedger() async throws {
        let (appState, held) = try chatMuteAppState()
        defer { held.shutdown() }
        let far = UUID()
        let farHeld = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        defer { farHeld.shutdown() }
        let connection = HermesConnection(baseUrl: "http://127.0.0.1:1", ticket: "held")
        // Its own dashboard's runtime, with what it showed before the switch.
        let lists = DashboardRuntime(keepingListsOf: appState.runtimeOnScreen, profile: "default")
        appState.keptDashboardRuntimes[far] = KeptDashboardRuntime(
            client: HermesClient(connection: connection, profile: "default"),
            bridge: farHeld.bridge, connection: connection, keptAt: Date(), runtime: lists)
        var chat = filterRow("chat-1", source: .chat)
        chat.messageCount = 4
        lists.sessions = [chat]

        // Marked unread on its own dashboard: the phone's mark there, and
        // Hermes' flag written through its kept connection.
        appState.act(onRuntime: lists) { appState.markSessionUnread(chat) }
        XCTAssertTrue(appState.act(onRuntime: lists) { appState.isSessionUnread(chat) })
        XCTAssertEqual(appState.storedChatReadLedger(dashboardID: far).markedUnread["default"], ["chat-1"])
        // The write first asks for its mutation snapshot; answer it, leaving
        // any other read waiting, so the PATCH itself can go out.
        try await farHeld.answer([String: Any](), toPathEnding: "/mutation-snapshot")
        try await farHeld.waitForRequests(1, method: "PATCH")
        XCTAssertEqual(farHeld.requests(method: "PATCH").count, 1)
        try await farHeld.answer(toMethod: "PATCH")
        // Its list read the flag since: the stale unread the far write's
        // pending value has to outrank on the switch back.
        chat.isUnread = true
        lists.sessions = [chat]
        let screenLedger = appState.chatReadState.ledger

        // Its row on the dashboard on screen, marked read.
        var farRow = chat
        farRow.combinedDashboardID = far
        appState.combinedDashboardChats[far] = CombinedDashboardChats(
            bridge: ObjectIdentifier(farHeld.bridge), profiles: ["default"], sessions: [farRow], at: Date())
        XCTAssertTrue(appState.isSessionUnread(farRow))
        appState.markSessionRead(farRow)
        XCTAssertFalse(appState.isSessionUnread(farRow))
        try await farHeld.answer([String: Any](), toPathEnding: "/mutation-snapshot")
        try await farHeld.waitForRequests(2, method: "PATCH")
        XCTAssertEqual(farHeld.requests(method: "PATCH").count, 2)
        try await farHeld.answer(toMethod: "PATCH")

        // Its own dashboard's ledger is read now, saved under its own key:
        // the mark gone and what it listed seen. The screen's is untouched.
        XCTAssertFalse(appState.act(onRuntime: lists) { appState.isSessionUnread(chat) },
                       "its own dashboard reads it too")
        let farLedger = appState.storedChatReadLedger(dashboardID: far)
        XCTAssertFalse(farLedger.markedUnread["default"]?.contains("chat-1") ?? false)
        XCTAssertEqual(farLedger.seenCounts["default"]?["chat-1"], 4)
        XCTAssertEqual(appState.chatReadState.ledger, screenLedger, "the screen's own ledger isn't written over")

        // The mirror: marked unread from its far row, its own dashboard's
        // ledger keeps the mark, as a mark made there would.
        var other = filterRow("chat-2", source: .chat)
        other.messageCount = 6
        other.combinedDashboardID = far
        appState.combinedDashboardChats[far] = CombinedDashboardChats(
            bridge: ObjectIdentifier(farHeld.bridge), profiles: ["default"], sessions: [chat, other], at: Date())
        XCTAssertFalse(appState.isSessionUnread(other))
        appState.markSessionUnread(other)
        XCTAssertTrue(appState.isSessionUnread(other))
        try await farHeld.answer([String: Any](), toPathEnding: "/mutation-snapshot")
        try await farHeld.waitForRequests(3, method: "PATCH")
        try await farHeld.answer(toMethod: "PATCH")
        XCTAssertTrue(appState.storedChatReadLedger(dashboardID: far).markedUnread["default"]?.contains("chat-2") ?? false,
                      "its own dashboard's ledger keeps the mark")
        XCTAssertEqual(appState.chatReadState.ledger, screenLedger, "the screen's own ledger keeps no mark of it")

        // A mark its dashboard kept under another spelling of its profile is
        // the same chat's: the read clears it there, not a second bucket.
        var third = filterRow("chat-3", source: .chat)
        third.messageCount = 2
        appState.act(onRuntime: lists) {
            appState.updateChatReadState { $0.markUnread(third, profile: "Default") }
        }
        var thirdRow = third
        thirdRow.combinedDashboardID = far
        appState.markSessionRead(thirdRow)
        try await farHeld.answer([String: Any](), toPathEnding: "/mutation-snapshot")
        try await farHeld.waitForRequests(4, method: "PATCH")
        try await farHeld.answer(toMethod: "PATCH")
        let farLedgerAfter = appState.storedChatReadLedger(dashboardID: far)
        XCTAssertNil(farLedgerAfter.markedUnread["Default"], "the mark under its other spelling goes")
        XCTAssertEqual(farLedgerAfter.seenCounts["Default"]?["chat-3"], 2)
        XCTAssertEqual(appState.chatReadState.ledger, screenLedger, "nor does any of it reach the screen's")

        // A refused read stops speaking for its row there too: its pending
        // value goes, and the row is unread again as Hermes still has it.
        var fourth = filterRow("chat-4", source: .chat)
        fourth.messageCount = 3
        fourth.isUnread = true
        var fourthRow = fourth
        fourthRow.combinedDashboardID = far
        appState.combinedDashboardChats[far] = CombinedDashboardChats(
            bridge: ObjectIdentifier(farHeld.bridge), profiles: ["default"], sessions: [chat, other, fourthRow], at: Date())
        XCTAssertTrue(appState.isSessionUnread(fourthRow))
        appState.markSessionRead(fourthRow)
        XCTAssertFalse(appState.isSessionUnread(fourthRow))
        try await farHeld.answer([String: Any](), toPathEnding: "/mutation-snapshot")
        try await farHeld.waitForRequests(5, method: "PATCH")
        try await farHeld.answer(["detail": "no"], status: 500, toMethod: "PATCH")
        try await untilChatDone({ appState.farReadFlagWriteTail[far] == nil }, "the refused write ends")
        XCTAssertTrue(appState.act(onRuntime: lists) { appState.isSessionUnread(fourth) },
                      "the refused value no longer speaks for it")
        XCTAssertTrue(appState.isSessionUnread(fourthRow), "back to Hermes' flag, still unread")

        // A switch back takes up its own read state: the chat the user read
        // stuck, the one marked unread there shows unread.
        appState.loadDashboardLists(dashboardID: far)
        appState.showKeptLists(of: lists)
        XCTAssertEqual(appState.chatReadState.ledger, appState.storedChatReadLedger(dashboardID: far))
        XCTAssertFalse(appState.isSessionUnread(chat), "the read on its far row stuck there")
        var otherHere = other
        otherHere.combinedDashboardID = nil
        XCTAssertTrue(appState.isSessionUnread(otherHere), "the mark made on its far row is there too")
    }

    /// Issue 3767's review: a dashboard signed in quietly showed no lists, so
    /// a switch takes its saved read state up directly, a flag write still on
    /// its way included; showKeptLists never carries it.
    @MainActor
    func testAQuietlySignedInDashboardsPendingReadIsTakenUpOnTheSwitch() throws {
        let (appState, held) = try chatMuteAppState()
        defer { held.shutdown() }
        let far = UUID()
        var chat = filterRow("chat-1", source: .chat)
        chat.messageCount = 4
        // Taken up after a read made through its far row: the ledger's read,
        // with the write still out, and its last list still saying unread.
        var state = ChatReadState()
        state.markSeen(chat, profile: "default")
        _ = state.recordServerWrite(chat, profile: "default", unread: false)
        chat.isUnread = true

        // The switch loads its saved ledger, which no longer holds the mark:
        // the stale flag would show until its Hermes takes the read.
        appState.loadDashboardLists(dashboardID: far)
        XCTAssertTrue(appState.chatReadState.serverUnread(chat, profile: "default"))
        // Its runtime's own state comes with it, the pending write included.
        appState.adoptKeptChatReadState(state, dashboardID: far)
        XCTAssertEqual(appState.chatReadState, state)
        XCTAssertFalse(appState.isSessionUnread(chat))
    }

    /// Issue 3768: the read ledger is saved per dashboard. Another combined
    /// dashboard's chat opened in place is read on that dashboard's runtime,
    /// which saves under its own dashboard, so the dashboard on screen's
    /// saved read history (a chat seen here, a mark made here) stays: through
    /// the far read, through a switch's loading another ledger and back, and
    /// at the next launch. Before, the kept runtime's near-empty ledger was
    /// written over the app's one.
    @MainActor
    func testAFarScopesReadLeavesTheScreensSavedReadLedger() throws {
        let (appState, held) = try chatMuteAppState()
        defer { held.shutdown() }
        var seenChat = filterRow("chat-1", source: .chat)
        seenChat.messageCount = 5
        var markedChat = filterRow("chat-3", source: .chat)
        markedChat.messageCount = 2
        var farChat = filterRow("chat-2", source: .chat)
        farChat.messageCount = 3
        let far = UUID()
        farChat.combinedDashboardID = far
        let screen = appState.dashboardIDOnScreen

        // Read on the dashboard on screen: one seen, one marked unread. Only
        // this phone tracks either.
        appState.updateChatReadState { state in
            state.markSeen(seenChat, profile: "default")
            state.markUnread(markedChat, profile: "default")
        }
        let screenLedger = appState.chatReadState.ledger
        XCTAssertTrue(appState.isSessionUnread(markedChat))
        XCTAssertEqual(appState.storedChatReadLedger(dashboardID: screen), screenLedger)

        // The other dashboard signs in quietly beside the screen: its runtime
        // starts from its dashboard's saved ledger, empty here.
        let farHeld = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        defer { farHeld.shutdown() }
        let connection = HermesConnection(baseUrl: "http://127.0.0.1:1", ticket: "held")
        let kept = KeptDashboardRuntime(
            client: HermesClient(connection: connection, profile: "default"),
            bridge: farHeld.bridge, connection: connection, keptAt: Date(),
            readLedger: appState.storedChatReadLedger(dashboardID: far))
        kept.runtime.sessions = [farChat]
        appState.keptDashboardRuntimes[far] = kept
        XCTAssertEqual(kept.runtime.chatReadState, ChatReadState())

        // One of its chats opens in place and is left: the open's read
        // bookkeeping, and its list's observation, run in its runtime's scope.
        appState.act(onRuntime: kept.runtime) {
            appState.observeChatReadState()
            appState.noteChatLeft(farChat.id)
        }
        let farLedger = appState.storedChatReadLedger(dashboardID: far)
        XCTAssertEqual(kept.runtime.chatReadState.ledger, farLedger,
                       "the far read is saved under its own dashboard")
        XCTAssertEqual(farLedger.seenCounts["default"]?["chat-2"], 3)
        XCTAssertEqual(appState.storedChatReadLedger(dashboardID: screen), screenLedger,
                       "the dashboard on screen's saved read history is not written over")
        XCTAssertEqual(appState.chatReadState.ledger, screenLedger, "nor the one in memory")

        // A switch reads the other dashboard's ledger, and back this one's.
        appState.loadDashboardLists(dashboardID: far)
        XCTAssertEqual(appState.chatReadState.ledger, farLedger)
        appState.loadDashboardLists(dashboardID: screen)
        XCTAssertEqual(appState.chatReadState.ledger, screenLedger)
        XCTAssertTrue(appState.isSessionUnread(markedChat))

        // The next launch seeds from the dashboard selected's own ledger.
        let relaunched = AppState(defaults: appState.defaults, loadSavedConnection: false)
        XCTAssertEqual(relaunched.chatReadState.ledger, screenLedger)
        XCTAssertTrue(relaunched.isSessionUnread(markedChat), "the mark made on this phone is kept")
    }

    /// Issue 3768: a ledger a build before it kept for the whole app is the
    /// first dashboard to read one's, as the stars are: it moves to that
    /// dashboard's key once. A launch with no dashboard to own it (one that
    /// couldn't read the saved ones yet) seeds from it where it lies, and
    /// leaves it for the dashboard adopted after.
    @MainActor
    func testAReadLedgerKeptForTheWholeAppMovesToTheFirstDashboardsOwnKey() throws {
        let defaults = makeScratchDefaults("ChatReadLedger")
        var state = ChatReadState()
        var chat = filterRow("chat-1", source: .chat)
        chat.messageCount = 5
        state.markSeen(chat, profile: "default")
        let legacy = state.ledger
        XCTAssertFalse(legacy.seenCounts.isEmpty)
        defaults.set(try JSONEncoder().encode(legacy), forKey: AppState.legacyChatReadLedgerKey)

        // No dashboard selected: read where it lies, not moved to no
        // dashboard's key, which would strand it.
        let unselected = AppState(defaults: defaults, loadSavedConnection: false)
        XCTAssertEqual(unselected.chatReadState.ledger, legacy, "launch seeds from it all the same")
        XCTAssertEqual(unselected.storedChatReadLedger(dashboardID: nil), legacy)
        let lying = try XCTUnwrap(defaults.data(forKey: AppState.legacyChatReadLedgerKey))
        XCTAssertEqual(try JSONDecoder().decode(ChatReadLedger.self, from: lying), legacy,
                       "left where it lies")
        XCTAssertNil(defaults.data(forKey: AppState.chatReadLedgerKey(scope: "unscoped")))

        // The dashboard adopted after takes it.
        let id = UUID()
        // As the other tests launch with a saved dashboard: the keychain is
        // the in-memory one, and no connect is retried for real.
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        addTeardownBlock { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }
        let home = SavedDashboard(id: id, label: "Home", normalizedURL: "http://127.0.0.1:1")
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: id, dashboards: [home]),
            clearSessionPresentationCache: {},
            reconnectScheduler: { _, _ in {} },
            sessionPresentationCache: SessionPresentationCache(defaults: defaults))
        XCTAssertEqual(appState.chatReadState.ledger, legacy,
                       "the dashboard's launch seeds from it")
        XCTAssertNil(defaults.data(forKey: AppState.legacyChatReadLedgerKey), "moved")
        let moved = try XCTUnwrap(defaults.data(forKey: AppState.chatReadLedgerKey(
            scope: AppState.dashboardPreferenceBucket(id))))
        XCTAssertEqual(try JSONDecoder().decode(ChatReadLedger.self, from: moved), legacy)
        XCTAssertEqual(appState.storedChatReadLedger(dashboardID: id), legacy,
                       "read from its own key after")
    }

    /// Issue 3768: a combined dashboard kept through a switch carries its
    /// read state with its lists, so a switch back shows where its own
    /// ledger is, a chat of its read in place since included.
    @MainActor
    func testAKeptDashboardCarriesItsReadStateThroughASwitchBack() throws {
        let (appState, held) = try chatMuteAppState()
        defer { held.shutdown() }
        var chat = filterRow("chat-1", source: .chat)
        chat.messageCount = 5
        appState.updateChatReadState { $0.markSeen(chat, profile: "default") }
        let ledger = appState.chatReadState.ledger

        // Switched away from while connected: its runtime keeps what the
        // screen showed, read state included.
        let outgoing = UUID()
        let connection = HermesConnection(baseUrl: "http://127.0.0.1:1", ticket: "held")
        let kept = DashboardRuntime(keepingListsOf: appState.runtimeOnScreen, profile: "default")
        XCTAssertEqual(kept.chatReadState.ledger, ledger)
        appState.keptDashboardRuntimes[outgoing] = KeptDashboardRuntime(
            client: HermesClient(connection: connection, profile: "default"),
            bridge: held.bridge, connection: connection, keptAt: Date(), runtime: kept)

        // Another dashboard's ledger on screen meanwhile, and one of the
        // kept one's chats left read in its scope.
        var farChat = filterRow("chat-2", source: .chat)
        farChat.messageCount = 3
        farChat.combinedDashboardID = outgoing
        kept.sessions = [farChat]
        appState.loadDashboardLists(dashboardID: UUID())
        XCTAssertEqual(appState.chatReadState, ChatReadState())
        appState.act(onRuntime: kept) { appState.noteChatLeft(farChat.id) }
        let keptLedger = kept.chatReadState.ledger
        XCTAssertEqual(keptLedger.seenCounts["default"]?["chat-2"], 3)
        XCTAssertEqual(keptLedger.seenCounts["default"]?["chat-1"], 5,
                       "what it showed when left stays")

        // Taken up again: the screen reads where its own ledger is.
        appState.showKeptLists(of: kept)
        XCTAssertEqual(appState.chatReadState.ledger, keptLedger)
        XCTAssertEqual(appState.storedChatReadLedger(dashboardID: outgoing), keptLedger)
    }

    /// Issue 3768's review: a switch selects the target before the boundary
    /// clears the outgoing dashboard's open chat and rows. Their last read
    /// bookkeeping (the chat left, a cron run observed as the list clears)
    /// is the outgoing dashboard's, and writes its ledger, not the target's,
    /// which loads once they're gone.
    @MainActor
    func testASwitchLoadsTheTargetsReadLedgerAfterTheOutgoingRowsClear() throws {
        let defaults = makeScratchDefaults("ChatReadSwitch")
        let homeID = UUID()
        let awayID = UUID()
        let home = SavedDashboard(id: homeID, label: "Home", normalizedURL: "http://127.0.0.1:1")
        let away = SavedDashboard(id: awayID, label: "Away", normalizedURL: "http://127.0.0.1:2")
        // The target's ledger knows the chat a cron run of the outgoing
        // one's is listed under, seen to 5 there.
        var awayState = ChatReadState()
        var awayChat = filterRow("chat-2", source: .chat)
        awayChat.messageCount = 5
        awayState.markSeen(awayChat, profile: "default")
        let awayScope = AppState.dashboardPreferenceBucket(awayID)
        defaults.set(try JSONEncoder().encode(awayState.ledger),
                     forKey: AppState.chatReadLedgerKey(scope: awayScope))
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        addTeardownBlock { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(
                activeDashboardID: homeID, dashboards: [home, away]),
            clearSessionPresentationCache: {},
            reconnectScheduler: { _, _ in {} },
            sessionPresentationCache: SessionPresentationCache(defaults: defaults))
        XCTAssertEqual(appState.chatReadStateDashboardID, homeID)

        // The outgoing dashboard's: a chat open, a cron run listed.
        var chat = filterRow("chat-1", source: .chat)
        chat.messageCount = 5
        var cronChat = filterRow("chat-2", source: .chat)
        cronChat.messageCount = 20
        appState.sessions = [chat]
        appState.cronSessions = [cronChat]
        appState.activeSessionId = "chat-1"
        let homeLedger = appState.chatReadState.ledger
        XCTAssertEqual(homeLedger.seenCounts["default"]?["chat-2"], 20)

        // The switch selects the target while the outgoing rows are still
        // the screen's.
        appState.readStateWaitsForOutgoingRows = true
        appState.selectDashboardTarget(awayID)
        XCTAssertEqual(appState.dashboardIDOnScreen, awayID)
        XCTAssertEqual(appState.chatReadState.ledger, homeLedger, "the target's ledger waits")

        // The boundary clears them: the chat left, then the list, with the
        // cron run observed still.
        appState.activeSessionId = nil
        appState.sessions = []
        XCTAssertEqual(appState.storedChatReadLedger(dashboardID: awayID), awayState.ledger,
                       "the outgoing dashboard's last reads don't land in the target's ledger")
        XCTAssertEqual(appState.storedChatReadLedger(dashboardID: homeID),
                       appState.chatReadState.ledger, "they go to its own")
        appState.cronSessions = []

        // Cleared: the target's ledger loads, and the screen saves under it.
        appState.readStateWaitsForOutgoingRows = false
        appState.loadChatReadState(dashboardID: awayID)
        XCTAssertEqual(appState.chatReadState.ledger, awayState.ledger)
        XCTAssertEqual(appState.chatReadStateDashboardID, awayID)
        appState.updateChatReadState { $0.markUnread(chat, profile: "default") }
        XCTAssertEqual(appState.storedChatReadLedger(dashboardID: awayID),
                       appState.chatReadState.ledger)
        XCTAssertNotEqual(appState.storedChatReadLedger(dashboardID: homeID),
                          appState.chatReadState.ledger)
    }

    /// Issue 3032: a timed mute that ends takes its bell with it then, not
    /// at the next read.
    @MainActor
    func testATimedMuteEndsOnTheRowWhenItEnds() async throws {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let chat = filterRow("chat-1", source: .chat)
        let mutes = ChatMutes().replacing([
            ChatMutes.Mute(ids: ["chat-1"], until: now.addingTimeInterval(60)),
            ChatMutes.Mute(ids: ["chat-2"], until: now.addingTimeInterval(600)),
            ChatMutes.Mute(ids: ["chat-3"], until: nil),
        ], profile: "default", dashboardID: nil)
        XCTAssertEqual(mutes.nextEnd(after: now), now.addingTimeInterval(60))
        XCTAssertEqual(mutes.nextEnd(after: now.addingTimeInterval(60)), now.addingTimeInterval(600))
        XCTAssertNil(mutes.nextEnd(after: now.addingTimeInterval(600)), "until unmuted never ends")
        let later = mutes.droppingEnded(at: now.addingTimeInterval(60))
        XCTAssertNil(later.mute(for: chat, profile: "default", now: now))
        XCTAssertNotNil(later.mute(for: filterRow("chat-3", source: .chat), profile: "default", now: now))

        let (appState, held) = try chatMuteAppState()
        defer { held.shutdown() }
        appState.chatMutes = ChatMutes().replacing([ChatMutes.Mute(ids: ["chat-1"], until: Date().addingTimeInterval(0.3))],
                                                   profile: appState.activeProfile, dashboardID: appState.activeDashboardID)
        XCTAssertNotNil(appState.sessionMute(chat))
        var published = 0
        let changes = appState.$chatMutes.dropFirst().sink { _ in published += 1 }
        defer { changes.cancel() }
        try await untilChatDone({ published > 0 }, "published when it ends")
        XCTAssertNil(appState.sessionMute(chat))
        XCTAssertNil(appState.chatMutesEnd, "nothing left to end")
    }

    func testSessionStarsFollowTheConversationPerProfile() throws {
        let compacted = SessionSummary(
            id: "chat-2", alternateIds: ["chat-1"], title: "chat", model: "Hermes", updatedLabel: "now",
            lastActivityAt: nil, profile: "default", source: .chat, isActive: false, isArchived: false,
            lineageRootId: "chat-1"
        )
        let original = filterRow("chat-1", source: .chat)
        var stars = SessionStars()
        stars.set(original, starred: true, profile: "default")
        XCTAssertTrue(stars.isStarred(original, profile: "default"))
        XCTAssertTrue(stars.isStarred(compacted, profile: "default"), "A compacted chat keeps its star")
        XCTAssertFalse(stars.isStarred(original, profile: "work"), "Stars are per profile")

        // Starring twice keeps one entry; unstarring by either id clears it.
        stars.set(compacted, starred: true, profile: "default")
        XCTAssertEqual(stars.idsByProfile["default"], ["chat-1"])
        stars.set(compacted, starred: false, profile: "default")
        XCTAssertFalse(stars.isStarred(original, profile: "default"))
        XCTAssertTrue(stars.idsByProfile.isEmpty)

        let suite = "SessionStarsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        stars.set(original, starred: true, profile: "work")
        stars.save(to: defaults)
        XCTAssertEqual(SessionStars(defaults: defaults), stars)
        stars.forget(profile: "work")
        stars.save(to: defaults)
        XCTAssertNil(defaults.data(forKey: SessionStars.storageKey))
    }

    func testV2AllHidesProjectChatsExceptWhileSearching() {
        let inMainList: (SessionSummary) -> Bool = { $0.id != "chat-old" }
        let rows = filterChats.filter { !$0.isArchived }
        XCTAssertEqual(
            V2ChatsView.allRows(rows, searching: false, inMainList: inMainList).map(\.id),
            ["chat-new", "voice", "telegram"]
        )
        // A search finds a project's chat too (#708).
        XCTAssertEqual(
            V2ChatsView.allRows(rows, searching: true, inMainList: inMainList).map(\.id),
            ["chat-new", "voice", "telegram", "chat-old"]
        )
    }

    func testV2SearchPreviewNamesTheProject() {
        XCTAssertEqual(V2ChatsView.searchPreview("Last reply", projectTitle: "Website"), "Website · Last reply")
        XCTAssertEqual(V2ChatsView.searchPreview("", projectTitle: "Website"), "Website")
        XCTAssertEqual(V2ChatsView.searchPreview("Last reply", projectTitle: nil), "Last reply")
    }

    func testV2FiltersSaveAsOneValue() {
        let selection = V2FilterSelection(filters: [.source(.chat), .unread, .scheduled])
        XCTAssertEqual(selection.rawValue, "unread,scheduled,source.chat")
        XCTAssertEqual(V2FilterSelection(rawValue: selection.rawValue), selection)
        // A single filter an earlier build saved reads as itself, "all" as none.
        XCTAssertEqual(V2FilterSelection(rawValue: "voice"), V2FilterSelection(filters: [.voice]))
        XCTAssertEqual(V2FilterSelection(rawValue: "all"), .empty)
        XCTAssertEqual(V2FilterSelection(rawValue: ""), .empty)
        XCTAssertEqual(V2FilterSelection.empty.rawValue, "all")
        XCTAssertEqual(V2FilterSelection(rawValue: "unread, bogus"), V2FilterSelection(filters: [.unread]))
    }

    func testV2FiltersAllClearsTheRest() {
        XCTAssertTrue(V2FilterSelection.empty.contains(.all))
        let selection = V2FilterSelection.empty.setting(.unread, on: true).setting(.source(.chat), on: true)
        XCTAssertFalse(selection.contains(.all))
        XCTAssertTrue(selection.contains(.unread))
        XCTAssertEqual(selection.setting(.unread, on: false), V2FilterSelection(filters: [.source(.chat)]))
        XCTAssertEqual(selection.setting(.all, on: true), .empty)
        XCTAssertEqual(selection.setting(.all, on: false), selection, "All can't be turned off")
    }

    func testV2FiltersMenuCountsBesideWhatIsChosen() {
        let selection = V2FilterSelection(filters: [.unread, .source(.telegram)])
        // With Unread on, Chat counts unread chats, whatever source is chosen.
        XCTAssertEqual(selection.facet(.source(.chat)), V2FilterSelection(filters: [.unread, .source(.chat)]))
        // A status counts within the chosen sources.
        XCTAssertEqual(selection.facet(.running), V2FilterSelection(filters: [.running, .source(.telegram)]))
        XCTAssertEqual(selection.facet(.all), .empty)
    }

    func testV2FiltersLiveOnesSitOutWithoutLiveStatus() {
        let selection = V2FilterSelection(filters: [.running, .needsApproval, .unread, .voice])
        XCTAssertEqual(selection.withoutLive, V2FilterSelection(filters: [.unread, .voice]))
        XCTAssertTrue(V2FilterSelection(filters: [.running]).withoutLive.isEmpty)
        XCTAssertTrue(selection.flattens)
        XCTAssertFalse(V2FilterSelection(filters: [.voice, .scheduled]).flattens, "Sources keep the list nested")
        XCTAssertEqual(selection.emptyStateFilter, .unread)
        XCTAssertEqual(V2FilterSelection(filters: [.scheduled]).emptyStateFilter, .scheduled)
    }

    func testV2FiltersMergeKeepsEachListsOrder() {
        let merged = V2FilterSelection.mergedByRecency(
            [filterRow("a", source: .chat, at: 30), filterRow("c", source: .chat, at: 10), filterRow("e", source: .chat, at: 5)],
            [filterRow("x", source: .cron, at: 20), filterRow("t", source: .cron, at: 5), filterRow("y", source: .cron)]
        )
        // Ties keep the first list first; a run without a time goes last.
        XCTAssertEqual(merged.map(\.id), ["a", "x", "c", "e", "t", "y"])
    }

    @MainActor
    func testVoiceButtonRecentsAreTheNewestInListOrderOnTies() {
        let sessions = [
            filterRow("old", source: .chat, at: 10),
            filterRow("untimed", source: .chat),
            filterRow("tie-first", source: .chat, at: 40),
            filterRow("newest", source: .chat, at: 90),
            filterRow("tie-second", source: .chat, at: 40),
            filterRow("middle", source: .chat, at: 20)
        ]
        XCTAssertEqual(V2VoiceButton.mostRecent(sessions, limit: 3).map(\.id), ["newest", "tie-first", "tie-second"])
        // The whole list comes back newest first; no time counts as oldest.
        XCTAssertEqual(
            V2VoiceButton.mostRecent(sessions, limit: 6).map(\.id),
            ["newest", "tie-first", "tie-second", "middle", "old", "untimed"]
        )
        XCTAssertEqual(V2VoiceButton.mostRecent(Array(sessions.prefix(2)), limit: 3).map(\.id), ["old", "untimed"])
        XCTAssertTrue(V2VoiceButton.mostRecent([], limit: 3).isEmpty)
    }

    /// What a voice button shows is read once per AppState publish; the
    /// button redraws only when it differs, so a publish that changes
    /// nothing it shows (a chat opening under a push) leaves it alone.
    @MainActor
    func testVoiceButtonInputsChangeOnlyWithWhatTheButtonShows() {
        let state = AppState(
            defaults: makeScratchDefaults("VoiceButtonInputs"),
            loadSavedConnection: false,
            chatResumeLifecycleOperations: .live
        )
        state.sessions = [
            filterRow("old", source: .chat, at: 10),
            filterRow("newest", source: .chat, at: 90),
            filterRow("middle", source: .chat, at: 20),
            filterRow("oldest", source: .chat, at: 5)
        ]
        func inputs(_ context: V2VoiceContext) -> V2VoiceButtonInputs {
            V2VoiceButtonInputs(appState: state, context: context)
        }
        let home = inputs(.home)
        XCTAssertEqual(home.recentChats.map(\.id), ["newest", "middle", "old"])
        XCTAssertTrue(home.callableBots.isEmpty)
        XCTAssertEqual(home.conversationCallLabel, "")
        // Only Home lists recents; only the chat names its call.
        let chat = inputs(.conversation)
        XCTAssertTrue(chat.recentChats.isEmpty)
        XCTAssertFalse(chat.conversationCallLabel.isEmpty)

        // A publish that changes nothing the button shows.
        state.errorMessage = "Something else went wrong"
        XCTAssertEqual(inputs(.home), home)
        // A new most recent chat is shown.
        state.sessions.append(filterRow("brand-new", source: .chat, at: 120))
        XCTAssertNotEqual(inputs(.home), home)
        XCTAssertEqual(inputs(.home).recentChats.map(\.id), ["brand-new", "newest", "middle"])

        // Bots Home's menu keeps a bot's name and label, not what else its
        // row carries (its preview, when it last talked).
        func bot(_ name: String, _ lastActive: Double?, preview: String? = nil) -> BotProfile {
            BotProfile(name: name, botTitle: nil, displayName: name, profileDescription: "", model: nil,
                       provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false,
                       appearanceColor: nil,
                       canonicalSession: preview.map { BotCanonicalSession(id: "\(name)-chat", resolvedID: nil, lastActive: nil, preview: $0) },
                       lastActive: lastActive)
        }
        state.botRoster = [bot("atlas", 10), bot("furina", 30)]
        let bots = inputs(.bots)
        XCTAssertEqual(bots.callableBots.map(\.id), ["furina", "atlas"])
        XCTAssertTrue(bots.recentChats.isEmpty)
        state.botRoster = [bot("atlas", 10, preview: "On it."), bot("furina", 35)]
        XCTAssertEqual(inputs(.bots), bots)
        state.botRoster = [bot("atlas", 40), bot("furina", 35)]
        XCTAssertEqual(inputs(.bots).callableBots.map(\.id), ["atlas", "furina"])

        // A project's page: the button reads its folder only.
        func project(_ path: String?, count: Int) -> V2VoiceContext {
            .project(ProjectSummary(
                id: "p1", title: "Site", primaryPath: path, icon: nil, colorHex: nil,
                isHome: false, sessionCount: count, previewSessions: []
            ))
        }
        XCTAssertTrue(project("/srv/site", count: 2).isSameVoiceButton(as: project(" /srv/site ", count: 9)))
        XCTAssertFalse(project("/srv/site", count: 2).isSameVoiceButton(as: project(nil, count: 2)))
        XCTAssertFalse(project("/srv/site", count: 2).isSameVoiceButton(as: .home))
        XCTAssertEqual(inputs(project("/srv/site", count: 2)), inputs(project("/srv/other", count: 3)))
    }

    func testChatsListGivesEveryRowOfANestItsOwnItem() {
        func node(_ id: String, _ children: [SessionNesting.Node] = []) -> SessionNesting.Node {
            SessionNesting.Node(session: filterRow(id, source: .chat), children: children)
        }
        let nodes = [
            node("call", [node("job", [node("job-of-job")]), node("job-2")]),
            node("chat"),
            node("closed", [node("hidden")])
        ]
        let items = V2ChatsListItem.items(nodes, expanded: ["call"])

        // One item per List row, in list order: an open nest lists its
        // descendants depth first, a closed one only its "3 jobs" line.
        XCTAssertEqual(
            items.map(\.id),
            ["call", "nest:call", "job", "job-of-job", "job-2", "chat", "closed", "nest:closed"]
        )
        XCTAssertEqual(Set(items.map(\.id)).count, items.count)

        var children: [(id: String, depth: Int, parent: String, isLast: Bool)] = []
        var nests: [(key: String, isExpanded: Bool)] = []
        for item in items {
            switch item.kind {
            case .session: break
            case .nest(_, let key, let isExpanded): nests.append((key, isExpanded))
            case .child(let session, let depth, let parentTitle, let isLast):
                children.append((session.id, depth, parentTitle, isLast))
            }
        }
        XCTAssertEqual(nests.map(\.key), ["call", "closed"])
        XCTAssertEqual(nests.map(\.isExpanded), [true, false])
        XCTAssertEqual(children.map(\.depth), [0, 1, 0])
        XCTAssertEqual(children.map(\.parent), ["call", "call", "call"])
        // Only the nest's last row draws the hairline that closes it.
        XCTAssertEqual(children.map(\.isLast), [false, false, true])

        XCTAssertEqual(V2ChatsListItem.leaf(filterRow("pinned", source: .chat)).id, "pinned")

        // A nest opens by its stored id, which outlives the runtime id the
        // row is listed under.
        var reconciled = filterRow("runtime", source: .chat)
        reconciled.storedSessionId = "stored"
        let renamed = [SessionNesting.Node(session: reconciled, children: [node("its-job")])]
        XCTAssertEqual(
            V2ChatsListItem.items(renamed, expanded: ["stored"]).map(\.id),
            ["stored", "nest:stored", "its-job"]
        )
        XCTAssertEqual(V2ChatsListItem.items(renamed, expanded: ["runtime"]).map(\.id), ["stored", "nest:stored"])
    }

    func testCompactionKeepsTheListedConversationAndItsDisclosure() {
        var root = filterRow("root", source: .chat)
        root.profile = "work"
        var tip = filterRow("tip", source: .chat)
        tip.profile = root.profile
        tip.lineageRootId = root.id
        var clone = root
        clone.profile = "home"
        func scope(_ row: SessionSummary) -> String { (row.profile ?? "") + "|" }
        for all in [false, true] {
            let prefix: (SessionSummary) -> String = { all ? scope($0) : "" }
            let before = V2ChatRowIdentities([root], scope: prefix)
            let original = before.id(root, scope: prefix(root))
            for catalog in [[tip], [tip, root], [root, tip]] {
                let identities = V2ChatRowIdentities(catalog + (all ? [clone] : []), scope: prefix)
                func key(_ row: SessionSummary) -> String { identities.id(row, scope: prefix(row)) }
                XCTAssertEqual(key(tip), original)
                if catalog.count > 1 { XCTAssertNotEqual(key(root), key(tip)) }
                if all { XCTAssertNotEqual(key(clone), key(tip)) }
                let child = filterRow("job", source: .chat)
                let nodes = [SessionNesting.Node(session: tip, children: [.init(session: child, children: [])])]
                let expanded = SessionNesting.ancestorKeys(of: child.id, in: nodes, key: key).keys
                XCTAssertEqual(expanded, [original])
                XCTAssertEqual(V2ChatsListItem.order([nodes], expanded: expanded, rowID: key),
                               [original, "nest:" + original, key(child)])
                let pinned = V2ChatsListItem.leaf(tip, id: key(tip))
                XCTAssertEqual(pinned.id, original)
                guard case .session(let node) = pinned.kind else { return XCTFail("Expected chat") }
                XCTAssertEqual(node.session.id, "tip")
            }
        }
    }

    func testRetainedRootKeepsItsExpandedJobsAndDurableSegmentID() {
        var tip = filterRow("a-tip", source: .chat)
        tip.lineageRootId = "root"
        let job = filterRow("job", source: .chat)
        for runtime in ["z-before", "z-after"] {
            var root = filterRow(runtime, source: .chat)
            root.storedSessionId = "root"
            for rows in [[root, tip, job], [tip, job, root]] {
                let keys = V2ChatRowIdentities(rows, scope: { _ in "" })
                func row(_ session: SessionSummary) -> String { keys.id(session, scope: "") }
                func disclosure(_ session: SessionSummary) -> String { keys.disclosureID(session, scope: "") }
                XCTAssertEqual(row(tip), "root")
                XCTAssertEqual(row(root), "#segment:root")
                XCTAssertNotEqual(disclosure(root), disclosure(tip))
                // The root's jobs open under its own key, which a runtime-id
                // rotation leaves alone.
                XCTAssertEqual(disclosure(root), "root#root:root")
                let nodes = SessionNesting.group(rows) { $0.id == job.id ? "root" : nil }
                let order = V2ChatsListItem.order([nodes], expanded: [disclosure(root)], rowID: row, disclosureID: disclosure)
                XCTAssertEqual(order.filter { $0 != row(tip) }, ["#segment:root", "nest:" + disclosure(root), "job"])
                XCTAssertEqual(SessionNesting.ancestorKeys(of: job.id, in: nodes, key: disclosure).keys, [disclosure(root)])
            }
        }
    }

    func testALatestSegmentsJobsStayOpenWhenItsRetainedRootComesAndGoes() {
        var tip = filterRow("a-tip", source: .chat)
        tip.lineageRootId = "root"
        let job = filterRow("job", source: .chat)
        // The jobs name the latest segment, so they nest under its row.
        let parents: (SessionSummary) -> String? = { $0.id == job.id ? tip.id : nil }
        var keysSeen: [String] = []
        for runtime in ["z-before", "z-after"] {
            var root = filterRow(runtime, source: .chat)
            root.storedSessionId = "root"
            for rows in [[tip, job], [root, tip, job], [tip, job, root]] {
                let keys = V2ChatRowIdentities(rows, scope: { _ in "" })
                let key = keys.disclosureID(tip, scope: "")
                keysSeen.append(key)
                if rows.contains(where: { $0.id == root.id }) {
                    XCTAssertNotEqual(keys.disclosureID(root, scope: ""), key, "the root's own jobs open apart from the tip's")
                }
                let nests = SessionNesting.group(rows, parentKeyOf: parents)
                let order = V2ChatsListItem.order([nests], expanded: [key], rowID: { keys.id($0, scope: "") }, disclosureID: { keys.disclosureID($0, scope: "") })
                XCTAssertTrue(order.contains("nest:" + key), "\(rows.map(\.id)): the tip still draws its nest")
                XCTAssertTrue(order.contains(job.id), "\(rows.map(\.id)): the expanded nest still lists its job")
                XCTAssertEqual(SessionNesting.ancestorKeys(of: job.id, in: nests, key: { keys.disclosureID($0, scope: "") }).keys, [key])
            }
        }
        XCTAssertEqual(Set(keysSeen).count, 1, "one key across the root appearing, going and its runtime id rotating: \(keysSeen)")
    }

    func testRootAndTipJobsOpenUnderDistinctControls() {
        var tip = filterRow("a-tip", source: .chat)
        tip.lineageRootId = "root"
        let rootJob = filterRow("root-job", source: .chat)
        let tipJob = filterRow("tip-job", source: .chat)
        var rootKeys: [String] = []
        for runtime in ["z-before", "z-after"] {
            var root = filterRow(runtime, source: .chat)
            root.storedSessionId = "root"
            let rows = [root, tip, rootJob, tipJob]
            let keys = V2ChatRowIdentities(rows, scope: { _ in "" })
            let rootKey = keys.disclosureID(root, scope: "")
            let tipKey = keys.disclosureID(tip, scope: "")
            rootKeys.append(rootKey)
            XCTAssertNotEqual(rootKey, tipKey)
            let nests = SessionNesting.group(rows) { session in
                session.id == rootJob.id ? "root" : (session.id == tipJob.id ? tip.id : nil)
            }
            func order(_ expanded: String) -> [String] {
                V2ChatsListItem.order([nests], expanded: [expanded], rowID: { keys.id($0, scope: "") }, disclosureID: { keys.disclosureID($0, scope: "") })
            }
            XCTAssertTrue(order(rootKey).contains(rootJob.id))
            XCTAssertFalse(order(rootKey).contains(tipJob.id))
            XCTAssertTrue(order(tipKey).contains(tipJob.id))
            XCTAssertFalse(order(tipKey).contains(rootJob.id))
        }
        XCTAssertEqual(Set(rootKeys).count, 1, "the root's key survives its runtime id rotating: \(rootKeys)")
    }

    func testVoiceListsTheChatsCallsWereKeptWithOrStartedFrom() {
        let calls: Set<String> = ["chat-old", "chat-archived", "telegram"]
        let hasCalls: (SessionSummary) -> Bool = { calls.contains($0.id) }
        let rows = V2FilterSelection(filters: [.voice]).rows(
            everything: filterChats.filter { !$0.isArchived },
            sessions: filterChats,
            cronSessions: filterRuns,
            category: \.source,
            hasVoiceCalls: hasCalls,
            hasStatus: { _, _ in false }
        ).map(\.id)
        XCTAssertEqual(rows, ["voice", "telegram", "chat-old"], "listing order, archived chats still out")
        let chats = V2FilterSelection(filters: [.source(.chat)]).rows(
            everything: filterChats,
            sessions: filterChats,
            cronSessions: filterRuns,
            category: \.source,
            hasVoiceCalls: hasCalls,
            hasStatus: { _, _ in false }
        ).map(\.id)
        XCTAssertEqual(chats, ["chat-new", "chat-old"], "a chat with calls keeps its own source")
        XCTAssertEqual(
            SidebarSourceRows.rows(sessions: filterChats, cronSessions: filterRuns, source: .voice,
                                   category: \.source, isPinned: { _ in false }, hasVoiceCalls: hasCalls).map(\.id),
            ["voice", "telegram", "chat-old"]
        )
        // The filter menu's one walk agrees with listing each source's rows.
        let listing = SidebarSourceRows.sourcesWithRows(sessions: filterChats, category: \.source, hasVoiceCalls: hasCalls)
        for source in SessionSource.allCases where source != .cron {
            let rows = SidebarSourceRows.rows(sessions: filterChats, cronSessions: filterRuns, source: source,
                                              category: \.source, isPinned: { _ in false }, hasVoiceCalls: hasCalls)
            XCTAssertEqual(listing.contains(source), !rows.isEmpty, source.rawValue)
        }
    }

    @MainActor
    func testSetSessionMuteFailureDoesNotOverwriteErrorMessageAfterDashboardSwitch() async throws {
        let (appState, held) = try chatDoneAppState()
        defer { held.shutdown() }
        let dashA = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "http://127.0.0.1:1")
        let dashB = SavedDashboard(id: UUID(), label: "VPS", normalizedURL: "http://127.0.0.1:2")
        appState.savedDashboardRegistry = SavedDashboardRegistry(activeDashboardID: dashA.id, dashboards: [dashA, dashB])
        appState.notifierPlugin = NotifierPluginStatus(state: .reported(
            version: NotifierPluginStatus.recommendedVersion,
            capabilities: [ChatDoneMarks.capability, ChatMutes.capability]
        ))

        let chat = SessionSummary(
            id: "mute-switch-1",
            storedSessionId: "mute-switch-1",
            alternateIds: [],
            title: "Chat",
            model: "",
            updatedLabel: "",
            profile: "default",
            source: .chat,
            isActive: false,
            isArchived: false,
            lineageRootId: nil
        )
        let muteKey = appState.chatDoneMarksKey("default", dashboardID: dashA.id)
        appState.setSessionMute(chat, duration: .oneHour)
        let firstWrite = try XCTUnwrap(appState.chatMutesWriteTail[muteKey])
        try await held.waitForRequests(1, method: "PUT")

        // Switch active dashboard while dashA remains kept in combined runtimes
        // using the SAME bridge (`held.bridge`), so the bridge-identity check passes
        // and only the active-dashboard guard suppresses the stale error.
        let connection = HermesConnection(baseUrl: dashA.normalizedURL, ticket: "t")
        appState.keptDashboardRuntimes[dashA.id] = KeptDashboardRuntime(
            client: HermesClient(connection: connection, profile: "default"),
            bridge: held.bridge,
            connection: connection,
            keptAt: Date()
        )
        appState.savedDashboardRegistry.activeDashboardID = dashB.id
        appState.errorMessage = nil

        try await held.answer(["error": "failed"], status: 500, toMethod: "PUT")
        await firstWrite.value

        XCTAssertNil(appState.errorMessage, "mute failure for a non-active dashboard must not clobber active errorMessage")

        // Muting a combined/far dashboard's chat while it stays kept on screen MUST still surface its error.
        let farCapabilities = NotifierPluginStatus(state: .reported(
            version: NotifierPluginStatus.recommendedVersion,
            capabilities: [ChatDoneMarks.capability, ChatMutes.capability]
        ))
        appState.keptDashboardRuntimes[dashA.id]?.runtime.notifierPlugin = farCapabilities
        var farChat = chat
        farChat.combinedDashboardID = dashA.id
        appState.errorMessage = nil

        appState.setSessionMute(farChat, duration: .oneHour)
        let secondWrite = try XCTUnwrap(appState.chatMutesWriteTail[muteKey])
        try await held.waitForRequests(2, method: "PUT")
        try await held.answer(["error": "far failed"], status: 500, toMethod: "PUT")
        await secondWrite.value

        XCTAssertNotNil(appState.errorMessage, "mute failure on an active combined/far dashboard chat must surface errorMessage")
    }
}
