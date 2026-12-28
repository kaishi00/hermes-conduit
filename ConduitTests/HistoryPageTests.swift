import XCTest
@testable import Conduit

/// The plugin's history page (#1525): what Conduit asks for, and that what it
/// puts together is Hermes' page row for row.
final class HistoryPageTests: XCTestCase {
    func testTheBodyCarriesTheTailQuery() throws {
        let body = try XCTUnwrap(HistoryPage.body(
            sessionId: "s1",
            query: PersistedTranscriptPagination.tailQuery(offset: 0),
            known: ["a", "b"]
        ))
        XCTAssertEqual(body["session_id"] as? String, "s1")
        XCTAssertEqual(body["limit"] as? Int, PersistedTranscriptPagination.pageSize)
        XCTAssertEqual(body["offset"] as? Int, 0)
        XCTAssertEqual(body["order"] as? String, "latest")
        XCTAssertEqual(body["include_compacted"] as? Bool, true)
        XCTAssertEqual(body["inline_images"] as? Bool, false)
        XCTAssertEqual(body["known"] as? [String], ["a", "b"])
    }

    func testTheLegacyReadGoesToHermesRoute() {
        XCTAssertNil(HistoryPage.body(sessionId: "s1", query: PersistedTranscriptPagination.legacyQuery, known: []))
    }

    func testHeldRowsGoBackInPlace() throws {
        let response: [String: Any] = [
            "session_id": "stored-s1",
            "messages": [["conduit_known": "a"], ["id": 3, "content": "new"] as [String: Any]],
            "row_digests": ["a", "c"],
            "pagination": ["limit": 120, "offset": 0, "order": "latest", "returned": 2] as [String: Any],
        ]
        let held: [String: Any] = ["a": ["id": 1, "content": "old"] as [String: Any]]
        let rebuilt = try XCTUnwrap(HistoryPage.rebuild(response, held: held, sessionID: "s1"))
        let rows = try XCTUnwrap(rebuilt.page["messages"] as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["id"] as? Int }, [1, 3])
        XCTAssertNil(rebuilt.page["row_digests"], "The page reads as Hermes' answer")
        XCTAssertEqual(rebuilt.page["session_id"] as? String, "stored-s1")
        XCTAssertNotNil(rebuilt.page["pagination"])
        XCTAssertEqual(rebuilt.kept.digests, ["a", "c"])
        XCTAssertEqual(rebuilt.kept.sessionID, "s1")
    }

    func testAFingerprintThePhoneDoesNotHoldReadsHermesRoute() {
        let response: [String: Any] = ["messages": [["conduit_known": "z"]], "row_digests": ["z"]]
        XCTAssertNil(HistoryPage.rebuild(response, held: [:], sessionID: "s1"))
        let mismatched: [String: Any] = ["messages": [["id": 1]], "row_digests": []]
        XCTAssertNil(HistoryPage.rebuild(mismatched, held: [:], sessionID: "s1"))
    }

    func testOnlyTheRouteRefusingReadsHermesRouteInstead() {
        XCTAssertTrue(HistoryPage.readsHermesRouteInstead(after: DashboardTicketBridgeError.http(status: 404, detail: "")))
        XCTAssertTrue(HistoryPage.readsHermesRouteInstead(after: DashboardTicketBridgeError.http(status: 501, detail: "")))
        XCTAssertTrue(HistoryPage.readsHermesRouteInstead(after: DashboardTicketBridgeError.http(status: 500, detail: "")))
        XCTAssertFalse(HistoryPage.readsHermesRouteInstead(after: DashboardTicketBridgeError.http(status: 0, detail: "")))
        for status in [502, 503, 504] {
            XCTAssertTrue(HistoryPage.readsHermesRouteInstead(after: DashboardTicketBridgeError.http(status: status, detail: "")),
                          "\(status): the profile's plugin process couldn't run, and Hermes' own route can")
        }
        XCTAssertFalse(HistoryPage.readsHermesRouteInstead(after: DashboardTicketBridgeError.http(status: 429, detail: "")))
        XCTAssertFalse(HistoryPage.readsHermesRouteInstead(after: DashboardTicketBridgeError.notReady))
    }

    func testOnlyAHostThatCantServeTheRouteIsLeftForTheRun() {
        XCTAssertTrue(HistoryPage.isRefusedForScope(DashboardTicketBridgeError.http(status: 501, detail: "")))
        XCTAssertFalse(HistoryPage.isRefusedForScope(DashboardTicketBridgeError.http(status: 403, detail: "")),
                       "An auth proxy's 403 for a lapsed sign-in isn't the route refusing")
        XCTAssertFalse(HistoryPage.isRefusedForScope(DashboardTicketBridgeError.http(status: 404, detail: "")),
                       "Hermes' own missing chat passes through as a 404")
        XCTAssertFalse(HistoryPage.isRefusedForScope(DashboardTicketBridgeError.http(status: 0, detail: "")))
    }

    func testAPluginThatCantRunOrNeverAnswersIsLeftForAWhile() {
        for status in [502, 503, 504] {
            XCTAssertTrue(HistoryPage.pausesScope(after: DashboardTicketBridgeError.http(status: status, detail: ""), waited: 0.1))
        }
        for error in [DashboardTicketBridgeError.http(status: 0, detail: ""), .notReady] {
            XCTAssertTrue(HistoryPage.pausesScope(after: error, waited: 12))
            XCTAssertFalse(HistoryPage.pausesScope(after: error, waited: 0.5), "A dropped link says nothing about the plugin")
        }
        XCTAssertFalse(HistoryPage.pausesScope(after: DashboardTicketBridgeError.http(status: 404, detail: ""), waited: 12))
        XCTAssertFalse(HistoryPage.pausesScope(after: CancellationError(), waited: 12))
    }

    /// Issue 5559: the gateway answers 502 for a profile whose plugin process
    /// can't start, and that profile's chats still open, from Hermes' route.
    @MainActor
    func testAProfileWhosePluginCantRunReadsItsChatFromHermes() async throws {
        let dashboard = SavedDashboard(id: UUID(), label: "One", normalizedURL: "https://one.example")
        let app = AppState(
            defaults: makeScratchDefaults("HistoryPageTests"),
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: dashboard.id, dashboards: [dashboard]),
            clearSessionPresentationCache: {}
        )
        app.notifierPlugin = NotifierPluginStatus(state: .reported(
            version: NotifierPluginStatus.recommendedVersion, capabilities: [HistoryPage.capability]
        ))
        let bridge = DashboardTicketBridge(baseURL: "https://one.example", dashboardID: nil)
        bridge.webViewCanRun = { false }
        bridge.backgroundIssuedCookies = [try XCTUnwrap(HTTPCookie(properties: [
            .name: "session", .value: "test", .domain: "one.example", .path: "/"
        ]))]
        var paths: [String] = []
        bridge.loadWithoutPageForTesting = { request in
            let url = try XCTUnwrap(request.url)
            paths.append(url.path)
            let cannotRun = url.path == HistoryPage.path
            let answer = try XCTUnwrap(HTTPURLResponse(
                url: url, statusCode: cannotRun ? 502 : 200, httpVersion: "HTTP/1.1", headerFields: nil
            ))
            let body: [String: Any] = cannotRun
                ? ["detail": "plugin 'conduit_push' could not run in this profile's plugin host"]
                : ["session_id": "s1", "messages": [["id": 1, "role": "user", "content": "Hi"]]]
            return (try JSONSerialization.data(withJSONObject: body), answer)
        }

        let opened = await app.persistedTranscriptOutcome(sessionId: "s1", profile: "newer", using: bridge)
        guard case .hydrated = opened else { return XCTFail("The chat opens from Hermes' route") }
        XCTAssertEqual(paths.count, 2)
        XCTAssertEqual(paths.first, HistoryPage.path)

        // The next open doesn't ask the plugin first, and voice reads the
        // chat too.
        paths = []
        let again = await app.persistedTranscriptOutcome(sessionId: "s1", profile: "newer", using: bridge)
        guard case .hydrated = again else { return XCTFail("The chat opens again") }
        let voice = await app.voiceHistoryRead(
            sessionId: "s1", profile: "newer", query: PersistedTranscriptPagination.tailQuery(offset: 0), using: bridge
        )
        guard case .page = voice else { return XCTFail("Voice reads the chat") }
        XCTAssertEqual(paths.count, 2)
        XCTAssertFalse(paths.contains(HistoryPage.path))

        // Another profile's plugin is still asked, and this one's again once
        // the pause is over.
        paths = []
        _ = await app.persistedTranscriptOutcome(sessionId: "s2", profile: "older", using: bridge)
        XCTAssertEqual(paths.first, HistoryPage.path)
        paths = []
        app.historyPagePausedScopes = app.historyPagePausedScopes.mapValues { _ in .distantPast }
        _ = await app.persistedTranscriptOutcome(sessionId: "s1", profile: "newer", using: bridge)
        XCTAssertEqual(paths.first, HistoryPage.path)
    }
}
