//
//  HermesInboxAppStateTests.swift
//  ConduitTests
//
//  The automatic-refresh gate the queued Inbox reads use, once a server has
//  answered -32601 (HermesInbox.swift, AppState+HermesInbox.swift).
//

import XCTest
@testable import Conduit

@MainActor
final class HermesInboxAppStateTests: XCTestCase {
    func testAutomaticInboxRefreshStopsAfterAnUnsupportedAnswer() {
        let suite = "HermesInboxAppStateTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            XCTFail("Failed to create test UserDefaults suite")
            return
        }
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.isConnected = true

        // Before the first answer, an automatic read is still worth making.
        XCTAssertTrue(appState.hermesInboxAutoRefreshAllowed)

        // The coalesced task and the rerun loop both consult this gate after
        // their waits, so the -32601 answer stops them even when it lands late.
        appState.hermesInbox.enterScope(appState.hermesInboxScopeKey)
        appState.hermesInbox.applyUnsupported(inScope: appState.hermesInboxScopeKey)
        XCTAssertFalse(appState.hermesInboxAutoRefreshAllowed)
        XCTAssertTrue(appState.isHermesInboxUnsupported)

        // A live scope on another server is asked about again.
        appState.hermesInbox.enterScope(
            HermesInboxState.scopeKey(dashboardID: UUID(), profile: "default"),
            resetAvailability: true
        )
        XCTAssertTrue(appState.hermesInboxAutoRefreshAllowed)

        // And a dropped connection stops it too.
        appState.isConnected = false
        XCTAssertFalse(appState.hermesInboxAutoRefreshAllowed)
    }

    /// Issue 4615: with All profiles on, the Inbox reads the profile in use
    /// first, then All's others in order, each once whatever its spelling.
    func testInboxProfilesLeadWithTheOneInUseAndListEachOnce() {
        let suite = "HermesInboxAppStateTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            XCTFail("Failed to create test UserDefaults suite")
            return
        }
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.profiles = ["default", "atlas", "Nova", "nova"]
        appState.activeProfile = "atlas"
        XCTAssertEqual(appState.hermesInboxProfiles, ["atlas"], "All off: the profile in use alone")

        appState.allProfilesChatsSettings[dashboard: appState.activeDashboardID].isOn = true
        XCTAssertEqual(appState.hermesInboxProfiles, ["atlas", "default", "Nova"])

        appState.allProfilesChatsSettings[dashboard: appState.activeDashboardID].excluded = ["default"]
        XCTAssertEqual(appState.hermesInboxProfiles, ["atlas", "Nova"])
    }

    /// #4746's review: a count already saturated (the sum across profiles
    /// overflowed to Int.max) stays there on a +1, and a -1 never goes
    /// below zero.
    func testAnUnreadCountStepsWithoutOverflowOrGoingNegative() {
        XCTAssertEqual(HermesInboxState.stepped(Int.max, up: true), Int.max)
        XCTAssertEqual(HermesInboxState.stepped(2, up: true), 3)
        XCTAssertEqual(HermesInboxState.stepped(0, up: false), 0)
        XCTAssertEqual(HermesInboxState.stepped(Int.max, up: false), Int.max - 1)
    }

    /// Tapping a row (or Open in its menu) brings the run's chat forward:
    /// the shell pushes it once the list stops covering it (issue 4361).
    func testOpeningAnItemUncoversTheChat() {
        let suite = "HermesInboxAppStateTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            XCTFail("Failed to create test UserDefaults suite")
            return
        }
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.showSidebar = true

        appState.openHermesInboxItem(HermesInboxItem(
            sessionID: "cron_run_1",
            jobID: "job1",
            jobName: "Morning check",
            deliveredAt: Date(),
            preview: "All clear",
            unread: false,
            running: false
        ))

        XCTAssertFalse(appState.showSidebar)
    }

    func testMarkHermesInboxItemReadReturnsUnchangedWhenFailureLandsAfterScopeSwitch() async throws {
        let suite = "HermesInboxAppStateTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)

        let transport = InboxHangingTransport()
        let connection = HermesConnection(baseUrl: "https://inbox.example.test", ticket: "t")
        let client = HermesClient(
            connection: connection,
            profile: "default",
            transportFactory: { transport },
            keepaliveInterval: nil,
            monitorsPath: false
        )
        try await client.connect()
        defer { client.disconnect() }
        appState.client = client
        appState.isConnected = true

        let item = HermesInboxItem(
            sessionID: "cron_run_switch",
            jobID: "job1",
            jobName: "Brief",
            deliveredAt: Date(),
            preview: "Ready",
            unread: true,
            running: false
        )
        let initialScope = appState.hermesInboxScopeKey
        appState.hermesInbox.enterScope(initialScope)
        appState.hermesInbox.applyList(HermesInboxListResponse(items: [item], unreadCount: 1), inScope: initialScope)

        let markTask = Task {
            await appState.markHermesInboxItemRead(item.sessionID, read: true)
        }
        for _ in 0..<50 where transport.sentCount == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        // Switch profile scope while the inbox.read RPC is still in flight, then fail the socket.
        appState.activeProfile = "other"
        transport.failOpenSocket()

        let outcome = await markTask.value
        XCTAssertEqual(outcome, .unchanged, "a failure after switching scope must return .unchanged, not .failed")
    }

    // Delete Report (issue 5336).

    private func inboxRun(_ id: String, unread: Bool = false, running: Bool = false) -> HermesInboxItem {
        HermesInboxItem(sessionID: id, jobID: "job1", jobName: "Brief", deliveredAt: Date(), preview: "Ready",
                        unread: unread, running: running)
    }

    private func listing(_ items: [HermesInboxItem], in appState: AppState) {
        let scope = appState.hermesInboxScopeKey
        appState.hermesInbox.enterScope(scope)
        appState.hermesInbox.applyList(
            HermesInboxListResponse(items: items, unreadCount: items.filter(\.unread).count), inScope: scope
        )
    }

    func testDeletingAReportTakesOnlyItsRowOnceHermesHasDeletedIt() async {
        let appState = AppState(loadSavedConnection: false)
        listing([inboxRun("run_a", unread: true), inboxRun("run_b", unread: true)], in: appState)
        var deleted: [String] = []
        var listedAsHermesAnswered: [String] = []
        defer { appState.widgetSessionMutationRequestOverride = nil }
        appState.widgetSessionMutationRequestOverride = { path, method, _ in
            if method == "GET" { return ["runtime_revision": 3, "runtime_generation": 1] }
            deleted.append("\(method) \(path.prefix { $0 != "?" })")
            listedAsHermesAnswered = appState.inboxItems.map(\.sessionID)
            return ["ok": true]
        }

        let done = await appState.deleteHermesInboxItem(inboxRun("run_a", unread: true))

        XCTAssertTrue(done)
        XCTAssertEqual(deleted, ["DELETE /api/sessions/run_a"])
        XCTAssertEqual(listedAsHermesAnswered, ["run_a", "run_b"])
        XCTAssertEqual(appState.inboxItems.map(\.sessionID), ["run_b"])
        XCTAssertEqual(appState.hermesInbox.unreadCount, 1)
    }

    func testARefusedReportDeleteKeepsItsRowAndSaysWhy() async {
        let appState = AppState(loadSavedConnection: false)
        listing([inboxRun("run_a")], in: appState)
        appState.widgetSessionMutationRequestOverride = { _, method, _ in
            if method == "GET" { return ["runtime_revision": 3, "runtime_generation": 1] }
            throw DashboardTicketBridgeError.http(status: 403, detail: "permission_denied")
        }

        let done = await appState.deleteHermesInboxItem(inboxRun("run_a"))

        XCTAssertFalse(done)
        XCTAssertEqual(appState.inboxItems.map(\.sessionID), ["run_a"])
        XCTAssertNotNil(appState.pinSyncNotice)
    }

    func testAReportStillRunningIsNeverDeleted() async {
        let appState = AppState(loadSavedConnection: false)
        listing([inboxRun("run_a", running: true)], in: appState)
        var asked = false
        appState.widgetSessionMutationRequestOverride = { _, _, _ in
            asked = true
            return [:]
        }

        // The menu opened before the run was sent on, on a row not running yet.
        let done = await appState.deleteHermesInboxItem(inboxRun("run_a"))

        XCTAssertFalse(done)
        XCTAssertFalse(asked)
        XCTAssertNotNil(appState.pinSyncNotice)
    }

    func testADeletedReportGoesToTheProfileAndDashboardThatListedIt() {
        var run = inboxRun("run_a")
        run.profile = "rei"
        run.dashboardID = UUID()

        XCTAssertEqual(run.sessionRow.id, "run_a")
        XCTAssertEqual(run.sessionRow.profile, "rei")
        XCTAssertEqual(run.sessionRow.combinedDashboardID, run.dashboardID)
    }
}

private final class InboxHangingTransport: HermesWebSocketTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _sentCount = 0
    private var receiveContinuation: CheckedContinuation<URLSessionWebSocketTask.Message, Error>?

    var sentCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _sentCount
    }

    func makeSocket(
        request: URLRequest,
        onOpen: @escaping (any HermesWebSocket) -> Void,
        onCloseBeforeOpen: @escaping (any HermesWebSocket) -> Void
    ) -> any HermesWebSocket {
        InboxHangingSocket(
            onResume: { sock in onOpen(sock) },
            onSend: { [weak self] in
                self?.lock.lock()
                self?._sentCount += 1
                self?.lock.unlock()
            },
            onReceive: { [weak self] cont in
                self?.lock.lock()
                self?.receiveContinuation = cont
                self?.lock.unlock()
            }
        )
    }

    func failOpenSocket() {
        lock.lock()
        let cont = receiveContinuation
        receiveContinuation = nil
        lock.unlock()
        cont?.resume(throwing: URLError(.networkConnectionLost))
    }

    func invalidate() {
        failOpenSocket()
    }

    func handshakeStatus(for socket: any HermesWebSocket) -> Int? { nil }
    func refusedRedirectTarget(for socket: any HermesWebSocket) -> URL? { nil }
}

private final class InboxHangingSocket: HermesWebSocket {
    var closeCode: URLSessionWebSocketTask.CloseCode = .invalid
    private let onResume: (InboxHangingSocket) -> Void
    private let onSend: () -> Void
    private let onReceive: (CheckedContinuation<URLSessionWebSocketTask.Message, Error>) -> Void

    init(
        onResume: @escaping (InboxHangingSocket) -> Void,
        onSend: @escaping () -> Void,
        onReceive: @escaping (CheckedContinuation<URLSessionWebSocketTask.Message, Error>) -> Void
    ) {
        self.onResume = onResume
        self.onSend = onSend
        self.onReceive = onReceive
    }

    func resume() { onResume(self) }
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) { self.closeCode = closeCode }
    func receive() async throws -> URLSessionWebSocketTask.Message {
        try await withCheckedThrowingContinuation { onReceive($0) }
    }
    func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable (Error?) -> Void) {
        onSend()
        completionHandler(nil)
    }
}
