//
//  NotificationClearTests.swift
//  ConduitTests
//
//  Cross-device notification clear (W11 wire contract, section 3): parsing
//  the background clear payload, matching delivered notifications by
//  thread/session/room/request id, the dashboard and gateway ownership
//  gate, and the foreground Needs-you waiting reconciliation. Pure
//  Foundation/XCTest so it also compiles on the macOS smoke build.
//

import XCTest
import UserNotifications
@testable import Conduit

@MainActor
final class NotificationClearTests: XCTestCase {
    private let dashboardA = UUID()
    private let dashboardB = UUID()

    private func target(
        _ session: String,
        durable: String? = nil,
        dashboard: UUID?,
        gateway: String? = nil,
        malformed: Bool = false,
        type: String? = "response.ready",
        decision: PendingDecisionPayload? = nil,
        call: HermesCallRequest? = nil,
        room: String? = nil,
        profile: String? = "default"
    ) -> ConduitNotificationTarget {
        ConduitNotificationTarget(
            profile: profile,
            sessionId: session,
            durableSessionID: durable,
            dashboardID: dashboard,
            hasMalformedDashboardID: malformed,
            relayGatewayID: gateway,
            type: type,
            decision: decision,
            call: call,
            roomID: room
        )
    }

    private func entry(
        _ identifier: String,
        _ target: ConduitNotificationTarget?,
        thread: String? = nil,
        decisionRequestID: String? = nil
    ) -> NotificationClear.Delivered {
        (
            identifier: identifier,
            target: target,
            threadID: thread,
            decisionRequestID: decisionRequestID
        )
    }

    private func parsedClear(
        _ clear: [String: Any],
        dashboard: Any? = nil,
        gateway: String? = nil
    ) -> NotificationClearTarget? {
        var routing: [String: Any] = ["type": "notifications.clear", "clear": clear]
        if let dashboard { routing["dashboard_id"] = dashboard }
        if let gateway { routing["gateway_id"] = gateway }
        return NotificationClearTarget.parse(from: ["conduit": routing])
    }

    func testOnlyWellFormedScopedWaitingClearsWakeNeedsYouRead() {
        let gateways: [UUID: Set<String>] = [dashboardA: ["gw-a"], dashboardB: ["gw-b"]]
        func wakes(kind: String = "waiting", dashboard: Any? = nil, gateway: Any? = nil,
                   sessions: [String] = ["same-session"]) -> Bool {
            var routing: [String: Any] = ["type": "notifications.clear",
                                          "clear": ["kind": kind, "session_ids": sessions]]
            if let dashboard { routing["dashboard_id"] = dashboard }
            if let gateway { routing["gateway_id"] = gateway }
            return NotificationClearTarget.requestsNeedsYouRefresh(from: ["conduit": routing], dashboardGateways: gateways)
        }
        XCTAssertTrue(wakes(dashboard: dashboardA.uuidString))
        XCTAssertTrue(wakes(dashboard: dashboardB.uuidString, gateway: "gw-b"))
        XCTAssertTrue(wakes(gateway: "gw-a"))
        XCTAssertFalse(wakes()) // no fallback to the active dashboard for an unscoped hint
        XCTAssertFalse(wakes(kind: "completion", dashboard: dashboardA.uuidString))
        XCTAssertFalse(wakes(dashboard: UUID().uuidString, gateway: "gw-a"))
        XCTAssertFalse(wakes(dashboard: dashboardA.uuidString, gateway: "gw-b"))
        XCTAssertFalse(wakes(gateway: "unknown"))
        XCTAssertFalse(wakes(dashboard: "not-a-uuid", gateway: "gw-a"))
        XCTAssertFalse(wakes(dashboard: 17, gateway: "gw-a"))
        XCTAssertFalse(wakes(dashboard: dashboardA.uuidString, gateway: 17))
        XCTAssertFalse(wakes(dashboard: dashboardA.uuidString, sessions: []))
    }

    func testScopedWaitingClearWakesEmptyNotificationCenterAndCoalescesBurst() async throws {
        let defaults = makeScratchDefaults("NeedsYouClearWake")
        let host = SavedDashboard(id: UUID(), label: "Synthetic", normalizedURL: "https://needs-you.invalid")
        let app = AppState(defaults: defaults, loadSavedConnection: false,
                           dashboardRegistry: SavedDashboardRegistry(activeDashboardID: host.id, dashboards: [host]),
                           clearSessionPresentationCache: {}, sessionPresentationCache: SessionPresentationCache(defaults: defaults))
        app.notifierPlugin = NotifierPluginStatus(state: .reported(version: "0.316.0", capabilities: [NeedsYouStore.capability]))
        app.isConnected = true
        let held = HeldDashboardRequests(baseURL: "http://127.0.0.1:1", dashboardID: host.id)
        defer { held.shutdown() }
        app.dashboardTicketBridge = held.bridge
        let delivered = await UNUserNotificationCenter.current().deliveredNotifications()
        XCTAssertTrue(delivered.isEmpty, "run on the fresh disposable test simulator")
        let push: [AnyHashable: Any] = ["conduit": ["type": "notifications.clear", "dashboard_id": host.id.uuidString,
                                                   "clear": ["kind": "waiting", "session_ids": ["synthetic-chat"]]]]
        let removed = await app.handleNotificationClearPush(push)
        XCTAssertFalse(removed, "no delivered notification was removed")
        _ = try await held.requests(1, method: "GET", path: NeedsYouStore.path)
        let removedAgain = await app.handleNotificationClearPush(push)
        let removedThird = await app.handleNotificationClearPush(push)
        XCTAssertFalse(removedAgain)
        XCTAssertFalse(removedThird)
        for _ in 0..<100 { await Task.yield() }
        XCTAssertEqual(held.sent.filter { $0.path == NeedsYouStore.path }.count, 1, "never overlap a held read")
        try await held.answer(["waiting": [], "questions": []], toPathEnding: NeedsYouStore.path)
        _ = try await held.requests(2, method: "GET", path: NeedsYouStore.path)
        try await held.answer(["waiting": [], "questions": []], toPathEnding: NeedsYouStore.path)
        for _ in 0..<1_000 where app.needsYou.isReading {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(app.needsYou.isReading)
        XCTAssertEqual(held.sent.filter { $0.path == NeedsYouStore.path }.count, 2, "burst queues only one extra pass")
    }

    // MARK: - Parsing the background clear push

    func testBackgroundClearPayloadParsesEveryField() throws {
        let routing: [String: Any] = [
            "type": "notifications.clear",
            "gateway_id": "gw-1",
            "dashboard_id": dashboardA.uuidString,
            "clear": [
                "kind": "waiting",
                "thread": "5d671a3554c84fb7",
                "session_ids": ["s-1", "stored-1"],
                "chat": "chat-root",
                "slot": "0123456789abcdef",
                "request_id": "conduit-push-abc123",
                "room": "room-1",
            ],
        ]
        XCTAssertTrue(NotificationClearTarget.isClearPush(["conduit": routing]))
        XCTAssertFalse(NotificationClearTarget.isClearPush(["conduit": ["type": "response.ready"]]))
        XCTAssertNil(NotificationClearTarget.parse(from: ["conduit": ["type": "notifications.clear"]]))

        let clear = try XCTUnwrap(NotificationClearTarget.parse(from: ["conduit": routing]))
        XCTAssertEqual(clear.kind, .waiting)
        XCTAssertEqual(clear.thread, "5d671a3554c84fb7")
        XCTAssertEqual(clear.sessionIDs, ["s-1", "stored-1"])
        XCTAssertEqual(clear.chat, "chat-root")
        XCTAssertEqual(clear.slot, "0123456789abcdef")
        XCTAssertEqual(clear.requestID, "conduit-push-abc123")
        XCTAssertEqual(clear.roomID, "room-1")
        XCTAssertEqual(clear.dashboardID, dashboardA)
        XCTAssertFalse(clear.hasMalformedDashboardID)
        XCTAssertEqual(clear.gatewayID, "gw-1")
        XCTAssertFalse(clear.isMalformed)
    }

    func testMalformedClearFieldsAreMarkedAndMatchNothing() throws {
        let cases: [[String: Any]] = [
            ["kind": "other", "session_ids": ["s-1"]],
            ["kind": "completion"],
            ["kind": "completion", "session_ids": "s-1"],
            ["kind": "completion", "session_ids": []],
            ["kind": "completion", "session_ids": ["s-1", "  "]],
            ["kind": "completion", "session_ids": ["s-1"], "slot": "NOTHEX"],
            ["kind": "completion", "session_ids": ["s-1"], "slot": "0123456789abcde"],
            ["kind": "completion", "session_ids": ["s-1"], "request_id": "abc"],
            ["kind": "completion", "session_ids": ["s-1"], "room": "-bad"],
            ["kind": "completion", "session_ids": (0..<17).map { "s-\($0)" }],
        ]
        let delivered = [entry("reply", target("s-1", dashboard: dashboardA))]
        for dict in cases {
            let clear = try XCTUnwrap(parsedClear(dict, dashboard: dashboardA.uuidString))
            XCTAssertTrue(clear.isMalformed, "\(dict)")
            XCTAssertEqual(
                NotificationClear.identifiers(
                    of: delivered, clear: clear, activeDashboardID: dashboardA,
                    savedDashboardIDs: [dashboardA], activeDashboardGatewayIDs: []
                ),
                [],
                "\(dict)"
            )
        }
        let badDashboard = try XCTUnwrap(parsedClear(
            ["kind": "completion", "session_ids": ["s-1"]], dashboard: "not-a-uuid"
        ))
        XCTAssertTrue(badDashboard.hasMalformedDashboardID)
        XCTAssertNil(badDashboard.dashboardID)
        XCTAssertEqual(
            NotificationClear.identifiers(
                of: [entry("reply", target("s-1", dashboard: dashboardA))],
                clear: badDashboard, activeDashboardID: dashboardA,
                savedDashboardIDs: [dashboardA], activeDashboardGatewayIDs: []
            ),
            []
        )
    }

    // MARK: - Completion clears

    func testCompletionClearMatchesThreadSessionDurableChatAndRoomOnly() throws {
        let delivered: [NotificationClear.Delivered] = [
            entry("thread-match", target("s-other", dashboard: dashboardA), thread: "thread-1"),
            entry("runtime-id", target("s-1", dashboard: dashboardA, type: "turn.failed")),
            entry("durable-id", target("rt-old", durable: "s-1", dashboard: dashboardA,
                                       type: "background_task.finished")),
            entry("chat-root", target("chat-root", dashboard: dashboardA)),
            entry("room", target("hidden-1", dashboard: dashboardA, room: "room-1")),
            entry("approval", target("s-1", dashboard: dashboardA, type: "approval.needed")),
            entry("question", target("s-1", dashboard: dashboardA, type: "input.needed",
                                     decision: .clarify(requestId: "conduit-push-abc123", question: "Q?", choices: ["Yes"]))),
            entry("call", target("s-1", dashboard: dashboardA, type: HermesCallRequest.type,
                                 call: HermesCallRequest(id: "call-1", kind: .done, title: nil, sessionIDs: ["s-1"]))),
            entry("other-dashboard", target("s-1", dashboard: dashboardB)),
        ]
        let clear = try XCTUnwrap(parsedClear([
            "kind": "completion",
            "thread": "thread-1",
            "session_ids": ["s-1"],
            "chat": "chat-root",
            "room": "room-1",
        ], dashboard: dashboardA.uuidString))

        let removed = NotificationClear.identifiers(
            of: delivered, clear: clear, activeDashboardID: dashboardA,
            savedDashboardIDs: [dashboardA, dashboardB], activeDashboardGatewayIDs: []
        )
        XCTAssertEqual(Set(removed), ["thread-match", "runtime-id", "durable-id", "chat-root", "room"],
                       "waiting/decision/call notifications are never completion clears")
    }

    func testCompletionClearByRoomAloneAndByThreadAlone() throws {
        let delivered: [NotificationClear.Delivered] = [
            entry("room", target("hidden", dashboard: dashboardA, room: "room-1")),
            entry("other-room", target("hidden", dashboard: dashboardA, room: "room-2")),
            entry("thread", target("s-e2e", dashboard: dashboardA), thread: "5d671a3554c84fb7"),
            entry("other-thread", target("s-e2e", dashboard: dashboardA), thread: "0000000000000000"),
        ]
        let roomClear = try XCTUnwrap(parsedClear(
            ["kind": "completion", "room": "room-1"], dashboard: dashboardA.uuidString
        ))
        XCTAssertEqual(
            NotificationClear.identifiers(
                of: delivered, clear: roomClear, activeDashboardID: dashboardA,
                savedDashboardIDs: [dashboardA], activeDashboardGatewayIDs: []
            ),
            ["room"]
        )
        let threadClear = try XCTUnwrap(parsedClear(
            ["kind": "completion", "thread": "5d671a3554c84fb7"], dashboard: dashboardA.uuidString
        ))
        XCTAssertEqual(
            NotificationClear.identifiers(
                of: delivered, clear: threadClear, activeDashboardID: dashboardA,
                savedDashboardIDs: [dashboardA], activeDashboardGatewayIDs: []
            ),
            ["thread"]
        )
    }

    /// An E2E pairing's clear carries the scoped thread token as `thread`,
    /// matching the alert push's `aps.thread-id` even with no session id.
    func testE2EClearTokenThreadMatchesTheAlertPushesThread() throws {
        let clear = try XCTUnwrap(parsedClear([
            "kind": "completion",
            "slot": "0123456789abcdef",
            "thread": "5d671a3554c84fb7",
        ], dashboard: dashboardA.uuidString))
        let delivered: [NotificationClear.Delivered] = [
            entry("sealed-reply", target("s-1", dashboard: dashboardA), thread: "5d671a3554c84fb7"),
            entry("another-slot", target("s-1", dashboard: dashboardA), thread: "a1b2c3d4e5f60718"),
        ]
        XCTAssertEqual(
            NotificationClear.identifiers(
                of: delivered, clear: clear, activeDashboardID: dashboardA,
                savedDashboardIDs: [dashboardA], activeDashboardGatewayIDs: []
            ),
            ["sealed-reply"],
            "slot notifications match only through the scoped thread id"
        )
    }

    // MARK: - Waiting clears

    func testWaitingClearWithRequestIDMatchesOnlyThatClarify() throws {
        let oldDecision: PendingDecisionPayload = .clarify(
            requestId: "conduit-push-old1", question: "Old?", choices: ["Yes", "No"]
        )
        let newDecision: PendingDecisionPayload = .clarify(
            requestId: "conduit-push-new2", question: "New?", choices: ["Yes", "No"]
        )
        let delivered: [NotificationClear.Delivered] = [
            entry("old-question", target("s-1", dashboard: dashboardA, type: "input.needed",
                                         decision: oldDecision), thread: "thread-chat"),
            entry("old-question-noted", target("s-1", dashboard: dashboardA, type: "input.needed"),
                  thread: "thread-chat", decisionRequestID: "conduit-push-old1"),
            entry("new-question", target("s-1", dashboard: dashboardA, type: "input.needed",
                                         decision: newDecision), thread: "thread-chat"),
            entry("approval", target("s-1", dashboard: dashboardA, type: "approval.needed",
                                     decision: .approval(sessionKey: "s-1", description: "rm", choices: ["once", "deny"])),
                  thread: "thread-chat"),
            entry("completion", target("s-1", dashboard: dashboardA), thread: "thread-chat"),
        ]
        let clear = try XCTUnwrap(parsedClear([
            "kind": "waiting",
            "request_id": "conduit-push-old1",
            "session_ids": ["s-1"],
            "thread": "thread-chat",
        ], dashboard: dashboardA.uuidString))

        let removed = NotificationClear.identifiers(
            of: delivered, clear: clear, activeDashboardID: dashboardA,
            savedDashboardIDs: [dashboardA], activeDashboardGatewayIDs: []
        )
        XCTAssertEqual(Set(removed), ["old-question", "old-question-noted"],
                       "request_id never falls back to clearing a newer question or approval in the chat")
    }

    func testWaitingClearWithoutRequestIDMatchesApprovalAndQuestionBySessionOrRoom() throws {
        let delivered: [NotificationClear.Delivered] = [
            entry("approval", target("s-1", dashboard: dashboardA, type: "approval.needed")),
            entry("question", target("s-1", durable: "stored-1", dashboard: dashboardA, type: "input.needed")),
            entry("room-approval", target("hidden", dashboard: dashboardA, type: "approval.needed", room: "room-1")),
            entry("other-session", target("s-2", dashboard: dashboardA, type: "input.needed")),
            entry("completion", target("s-1", dashboard: dashboardA)),
            entry("call", target("s-1", dashboard: dashboardA, type: HermesCallRequest.type)),
        ]
        let clear = try XCTUnwrap(parsedClear([
            "kind": "waiting",
            "session_ids": ["s-1", "stored-1"],
            "room": "room-1",
        ], dashboard: dashboardA.uuidString))

        let removed = NotificationClear.identifiers(
            of: delivered, clear: clear, activeDashboardID: dashboardA,
            savedDashboardIDs: [dashboardA], activeDashboardGatewayIDs: []
        )
        XCTAssertEqual(Set(removed), ["approval", "question", "room-approval"])
    }

    // MARK: - Dashboard and gateway ownership gate

    func testClearDashboardAndGatewayGate() throws {
        let delivered: [NotificationClear.Delivered] = [
            entry("on-a", target("s-1", dashboard: dashboardA, gateway: "gw-a")),
            entry("on-b", target("s-1", dashboard: dashboardB, gateway: "gw-b")),
            entry("on-b-same-gw", target("s-1", dashboard: dashboardB, gateway: "gw-a")),
            entry("legacy", target("s-1", dashboard: nil)),
            entry("legacy-gw-a", target("s-1", dashboard: nil, gateway: "gw-a")),
            entry("malformed", target("s-1", dashboard: nil, malformed: true)),
        ]
        func ids(_ clear: NotificationClearTarget, saved: [UUID] = [dashboardA, dashboardB],
                 active: UUID? = dashboardA, gateways: Set<String> = ["gw-a"]) -> [String] {
            NotificationClear.identifiers(
                of: delivered, clear: clear, activeDashboardID: active,
                savedDashboardIDs: saved, activeDashboardGatewayIDs: gateways
            )
        }

        let clearA = try XCTUnwrap(parsedClear(
            ["kind": "completion", "session_ids": ["s-1"]], dashboard: dashboardA.uuidString, gateway: "gw-a"
        ))
        XCTAssertEqual(Set(ids(clearA)), ["on-a"], "matching dashboard and gateway only")
        XCTAssertEqual(Set(ids(clearA, saved: [dashboardA, dashboardB], active: dashboardA, gateways: ["gw-b"])),
                       ["on-a"], "clear names its own gateway, not the active one")

        let unknown = UUID()
        let clearUnknown = try XCTUnwrap(parsedClear(
            ["kind": "completion", "session_ids": ["s-1"]], dashboard: unknown.uuidString
        ))
        XCTAssertEqual(ids(clearUnknown), [], "an unknown clear dashboard matches nothing")

        let clearMalformed = try XCTUnwrap(parsedClear(
            ["kind": "completion", "session_ids": ["s-1"]], dashboard: "not-a-uuid"
        ))
        XCTAssertEqual(ids(clearMalformed), [])

        // Legacy unscoped notification matches only when the clear names
        // the one saved dashboard.
        let clearASingle = try XCTUnwrap(parsedClear(
            ["kind": "completion", "session_ids": ["s-1"]], dashboard: dashboardA.uuidString
        ))
        XCTAssertEqual(Set(ids(clearASingle, saved: [dashboardA])), ["on-a", "legacy", "legacy-gw-a"],
                       "single saved dashboard accepts legacy unscoped notifications")
        XCTAssertFalse(ids(clearASingle, saved: [dashboardA, dashboardB]).contains("legacy"),
                       "several saved dashboards never guess a legacy unscoped notification")

        // Gateway mismatch rejects even with a matching dashboard.
        let clearAGatewayB = try XCTUnwrap(parsedClear(
            ["kind": "completion", "session_ids": ["s-1"]], dashboard: dashboardA.uuidString, gateway: "gw-b"
        ))
        XCTAssertEqual(ids(clearAGatewayB), [], "both naming gateways must match")

        // Gateway-only clear.
        let clearGatewayA = try XCTUnwrap(parsedClear(
            ["kind": "completion", "session_ids": ["s-1"]], gateway: "gw-a"
        ))
        XCTAssertEqual(Set(ids(clearGatewayA, saved: [dashboardA])), ["on-a", "on-b-same-gw", "legacy", "legacy-gw-a"],
                       "at most one saved dashboard lets a gateway-only clear place legacy notifications")
        XCTAssertEqual(Set(ids(clearGatewayA, saved: [dashboardA, dashboardB])), ["on-a", "on-b-same-gw", "legacy-gw-a"],
                       "with several saved dashboards, only matching gateway notifications clear")

        // Legacy clear with neither id: read-clear ownership against the
        // active dashboard, including the active host's gateway shortcut.
        let legacyClear = try XCTUnwrap(parsedClear(["kind": "completion", "session_ids": ["s-1"]]))
        XCTAssertEqual(Set(ids(legacyClear)), ["on-a", "legacy-gw-a", "on-b-same-gw"],
                       "active dashboard and active host gateway route; another dashboard fails closed")
        XCTAssertEqual(Set(ids(legacyClear, saved: [dashboardA], active: dashboardA, gateways: [])),
                       ["on-a", "legacy", "legacy-gw-a"])
    }

    // MARK: - Foreground waiting reconciliation

    func testStaleWaitingReconcileKeepsListedWaitsAndRemovesGoneOnes() throws {
        let open: [NotificationClear.OpenWait] = [
            NotificationClear.OpenWait(profile: "default", kind: .approval, sessionIDs: ["s-1"]),
            NotificationClear.OpenWait(profile: "default", kind: .question, sessionIDs: ["s-1"],
                                       requestID: "conduit-push-open1"),
        ]
        let delivered: [NotificationClear.Delivered] = [
            entry("approval-listed", target("s-1", dashboard: dashboardA, type: "approval.needed")),
            entry("approval-listed-durable", target("rt-2", durable: "s-1", dashboard: dashboardA,
                                                    type: "approval.needed")),
            entry("question-listed", target("s-1", dashboard: dashboardA, type: "input.needed",
                                            decision: .clarify(requestId: "conduit-push-open1", question: "Q?", choices: ["Yes"]))),
            entry("question-listed-noted", target("s-1", dashboard: dashboardA, type: "input.needed"),
                  decisionRequestID: "conduit-push-open1"),
            entry("approval-answered", target("s-2", dashboard: dashboardA, type: "approval.needed")),
            entry("question-answered", target("s-1", dashboard: dashboardA, type: "input.needed",
                                              decision: .clarify(requestId: "conduit-push-old2", question: "Q?", choices: ["Yes"]))),
            entry("other-dashboard", target("s-2", dashboard: dashboardB, type: "approval.needed")),
            entry("other-profile", target("s-2", dashboard: dashboardA, type: "approval.needed", profile: "furina")),
            entry("completion", target("s-2", dashboard: dashboardA)),
            entry("call", target("s-2", dashboard: dashboardA, type: HermesCallRequest.type)),
        ]

        let stale = NotificationClear.staleWaitingIdentifiers(
            of: delivered, open: open, dashboardID: dashboardA, profiles: ["default"],
            savedDashboardIDs: [dashboardA, dashboardB]
        )
        XCTAssertEqual(Set(stale), ["approval-answered", "question-answered"],
                       "listed waits stay; answered/expired ones go; other dashboards/profiles and non-waits are untouched")
    }

    func testStaleWaitingReconcileClearsNothingForUnavailableOrUnauthoritativeList() throws {
        let delivered: [NotificationClear.Delivered] = [
            entry("approval", target("s-2", dashboard: dashboardA, type: "approval.needed")),
        ]
        XCTAssertEqual(
            NotificationClear.staleWaitingIdentifiers(
                of: delivered, open: [], dashboardID: dashboardA, profiles: ["default"],
                savedDashboardIDs: [dashboardA], isAuthoritative: false
            ),
            [],
            "a failed or cached-only list clears nothing"
        )
        XCTAssertEqual(
            NotificationClear.staleWaitingIdentifiers(
                of: delivered, open: [], dashboardID: dashboardA, profiles: [],
                savedDashboardIDs: [dashboardA]
            ),
            [],
            "no covered profiles clears nothing"
        )
        XCTAssertEqual(
            NotificationClear.staleWaitingIdentifiers(
                of: delivered, open: [], dashboardID: dashboardA, profiles: ["default"],
                savedDashboardIDs: [dashboardA]
            ),
            ["approval"],
            "an authoritative empty list clears the profile's waiting notifications"
        )
    }

    func testStaleWaitingReconcileKeepsUncertainQuestionsButClearsKnownOldOnes() {
        let open: [NotificationClear.OpenWait] = [
            NotificationClear.OpenWait(profile: "default", kind: .question, sessionIDs: ["s-1"],
                                       requestID: "conduit-push-open1"),
            NotificationClear.OpenWait(profile: "default", kind: .question, sessionIDs: ["s-2"],
                                       requestID: nil),
        ]
        let delivered: [NotificationClear.Delivered] = [
            // Older note without decision_request; open question has a known id.
            entry("unknown-delivered", target("s-1", dashboard: dashboardA, type: "input.needed")),
            // Older plugin waiting row without card/request id and an older note.
            entry("legacy-both-missing", target("s-2", dashboard: dashboardA, type: "input.needed")),
            // Delivered id known, open wait has no id: cannot prove they differ.
            entry("known-delivered-missing-open",
                  target("s-2", dashboard: dashboardA, type: "input.needed",
                         decision: .clarify(requestId: "conduit-push-old3", question: "Old?", choices: ["Yes"])),
                  decisionRequestID: "conduit-push-old3"),
            // Both known and different in the same session: the old question goes.
            entry("old-known-question",
                  target("s-1", dashboard: dashboardA, type: "input.needed",
                         decision: .clarify(requestId: "conduit-push-old2", question: "Old?", choices: ["Yes"])),
                  decisionRequestID: "conduit-push-old2"),
        ]
        XCTAssertEqual(
            NotificationClear.staleWaitingIdentifiers(
                of: delivered, open: open, dashboardID: dashboardA, profiles: ["default"],
                savedDashboardIDs: [dashboardA]
            ),
            ["old-known-question"],
            "uncertain missing-id questions are preserved; a known old question with a different listed id clears"
        )
    }

    func testClarifyRequestIDRecoveredFromOriginalPayloadWhenNoteLacksIt() throws {
        let routing: [String: Any] = [
            "type": "input.needed",
            "session_id": "s-1",
            "dashboard_id": dashboardA.uuidString,
            "profile": "default",
            "decision": [
                "kind": "clarify",
                "request_id": "conduit-push-old1",
                "question": "Old?",
                "choices": ["Yes", "No"],
            ],
        ]
        let original = PushNotificationService.parseNotificationTarget(
            from: ["conduit": routing], records: [], knownGatewayIDs: [], keysProvisioned: false
        )
        XCTAssertEqual(original?.decisionRequestID, "conduit-push-old1")

        // An older extension note has no decision_request and its note target
        // carries no decision card.
        let note = ReadChatHint.note([
            "session_id": "s-1",
            "type": "input.needed",
            "dashboard_id": dashboardA.uuidString,
            "profile": "default",
        ])
        let notedTarget = PushNotificationService.readChatTarget(from: [ReadChatHint.userInfoKey: note], records: [])
        XCTAssertEqual(notedTarget?.sessionId, "s-1")
        XCTAssertNil(notedTarget?.decisionRequestID)

        let recovered = NotificationClear.decisionRequestID(
            noted: nil, target: notedTarget, originalTarget: { original }
        )
        XCTAssertEqual(recovered, "conduit-push-old1")
        XCTAssertEqual(
            NotificationClear.decisionRequestID(
                noted: " conduit-push-noted2 ", target: notedTarget,
                originalTarget: { XCTFail("the note's request id is used first"); return nil }
            ),
            "conduit-push-noted2"
        )

        // The recovered id matches the still-listed question and keeps it.
        let delivered: [NotificationClear.Delivered] = [(
            identifier: "question", target: original, threadID: nil, decisionRequestID: recovered
        )]
        let open = [NotificationClear.OpenWait(
            profile: "default", kind: .question, sessionIDs: ["s-1"], requestID: "conduit-push-old1"
        )]
        XCTAssertEqual(
            NotificationClear.staleWaitingIdentifiers(
                of: delivered, open: open, dashboardID: dashboardA, profiles: ["default"],
                savedDashboardIDs: [dashboardA]
            ),
            []
        )
    }

    func testReconcileWindowExcludesNotificationsDeliveredAfterReadStarted() {
        let started = Date(timeIntervalSince1970: 1_000)
        let rows: [(id: String, date: Date)] = [
            ("before", started.addingTimeInterval(-1)),
            ("at-start", started),
            ("after", started.addingTimeInterval(0.001)),
        ]
        let eligible = NotificationClear.itemsDeliveredAtOrBefore(rows, started) { $0.date }
        XCTAssertEqual(eligible.map(\.id), ["before", "at-start"],
                       "a wait alert arriving while the list read is in flight is left for the next pass")
    }

    func testEmptySessionIDsWithRequestOrRoomAreValidAndMatch() throws {
        let question = entry(
            "question",
            target("s-1", dashboard: dashboardA, type: "input.needed",
                    decision: .clarify(requestId: "conduit-push-old1", question: "Q?", choices: ["Yes"])),
            decisionRequestID: "conduit-push-old1"
        )
        let room = entry("room-reply", target("hidden", dashboard: dashboardA, room: "room-1"))

        let waiting = try XCTUnwrap(parsedClear([
            "kind": "waiting",
            "session_ids": [],
            "request_id": "conduit-push-old1",
        ], dashboard: dashboardA.uuidString))
        XCTAssertFalse(waiting.isMalformed)
        XCTAssertTrue(waiting.sessionIDs.isEmpty)
        XCTAssertEqual(
            NotificationClear.identifiers(
                of: [question, room], clear: waiting, activeDashboardID: dashboardA,
                savedDashboardIDs: [dashboardA], activeDashboardGatewayIDs: []
            ),
            ["question"]
        )

        let completion = try XCTUnwrap(parsedClear([
            "kind": "completion",
            "session_ids": [],
            "room": "room-1",
        ], dashboard: dashboardA.uuidString))
        XCTAssertFalse(completion.isMalformed)
        XCTAssertEqual(
            NotificationClear.identifiers(
                of: [question, room], clear: completion, activeDashboardID: dashboardA,
                savedDashboardIDs: [dashboardA], activeDashboardGatewayIDs: []
            ),
            ["room-reply"]
        )
    }

    func testReconcileReadMustStillOwnDashboardRuntimeSceneAndNotBeSuperseded() {
        XCTAssertTrue(NotificationClear.readIsStillCurrent(
            isSceneActive: true, dashboardMatches: true, runtimeMatches: true
        ))
        XCTAssertFalse(NotificationClear.readIsStillCurrent(
            isSceneActive: true, dashboardMatches: false, runtimeMatches: true
        ), "a dashboard switch invalidates the read")
        XCTAssertFalse(NotificationClear.readIsStillCurrent(
            isSceneActive: true, dashboardMatches: true, runtimeMatches: false
        ), "a replaced bridge or generation invalidates the read")
        XCTAssertFalse(NotificationClear.readIsStillCurrent(
            isSceneActive: false, dashboardMatches: true, runtimeMatches: true
        ), "leaving the scene invalidates the read")
        XCTAssertFalse(NotificationClear.readIsStillCurrent(
            isSceneActive: true, dashboardMatches: true, runtimeMatches: true, superseded: true
        ), "a loop broken by a switch is never reconciled")
    }

    func testReadReportBodiesMatchTheWireShape() {
        XCTAssertEqual(
            NotificationClear.chatReadReportBody(sessionIDs: ["s-2", "s-1"]) as NSDictionary,
            ["session_ids": ["s-2", "s-1"], "kind": "completion"]
        )
        XCTAssertEqual(
            NotificationClear.roomReadReportBody(roomID: "room-1") as NSDictionary,
            ["kind": "completion", "room": "room-1"]
        )
    }

    func testRoomCompletionClearMatchesRoomAndReportKeysSeparateChatsAndRooms() throws {
        let clear = try XCTUnwrap(parsedClear(
            ["kind": "completion", "room": "room-1"], dashboard: dashboardA.uuidString
        ))
        let delivered: [NotificationClear.Delivered] = [
            entry("room-reply", target("hidden-1", dashboard: dashboardA, room: "room-1")),
            entry("other-room", target("hidden-2", dashboard: dashboardA, room: "room-2")),
            entry("approval", target("hidden-1", dashboard: dashboardA, type: "approval.needed", room: "room-1")),
        ]
        XCTAssertEqual(
            NotificationClear.identifiers(
                of: delivered, clear: clear, activeDashboardID: dashboardA,
                savedDashboardIDs: [dashboardA], activeDashboardGatewayIDs: []
            ),
            ["room-reply"]
        )

        let chatA = NotificationClear.chatReportKey(dashboardID: dashboardA, profile: "default",
                                                    sessionIDs: ["b", "a"])
        let chatB = NotificationClear.chatReportKey(dashboardID: dashboardA, profile: "default",
                                                    sessionIDs: ["a", "b"])
        XCTAssertEqual(chatA, chatB, "chat report key sorts its session ids")
        let roomKey = NotificationClear.roomReportKey(dashboardID: dashboardA, profile: "default", roomID: "room-1")
        XCTAssertTrue(chatA.hasPrefix("chat|"))
        XCTAssertTrue(roomKey.hasPrefix("room|"))
        XCTAssertNotEqual(chatA, roomKey)
        XCTAssertNotEqual(
            roomKey,
            NotificationClear.roomReportKey(dashboardID: dashboardA, profile: "default", roomID: "room-2")
        )
    }

    func testStaleWaitingReconcileHandlesLegacyNotesWithoutProfile() {
        let legacyNote = entry("note-approval", target("s-2", dashboard: dashboardA, type: "approval.needed", profile: nil))
        XCTAssertEqual(
            NotificationClear.staleWaitingIdentifiers(
                of: [legacyNote], open: [], dashboardID: dashboardA, profiles: ["default"],
                savedDashboardIDs: [dashboardA], profilesAreComplete: false
            ),
            [],
            "a note with no profile isn't cleared while another profile's read may be stale"
        )
        XCTAssertEqual(
            NotificationClear.staleWaitingIdentifiers(
                of: [legacyNote], open: [], dashboardID: dashboardA, profiles: ["default"],
                savedDashboardIDs: [dashboardA], profilesAreComplete: true
            ),
            ["note-approval"]
        )
    }

    func testStaleWaitingReconcileClearsNotedProfileWhenAnotherProfileReadFails() {
        let profiledNote = entry("note-profiled", target("s-2", dashboard: dashboardA, type: "approval.needed", profile: "default"))
        let otherProfile = entry("note-other", target("s-3", dashboard: dashboardA, type: "approval.needed", profile: "furina"))
        XCTAssertEqual(
            NotificationClear.staleWaitingIdentifiers(
                of: [profiledNote, otherProfile], open: [], dashboardID: dashboardA, profiles: ["default"],
                savedDashboardIDs: [dashboardA], profilesAreComplete: false
            ),
            ["note-profiled"],
            "a note carrying its profile reconciles against that profile's clean read without every profile"
        )
    }

    // MARK: - Extension note keeps the clarify request

    func testReadChatHintStoresClarifyDecisionRequestAndStillNeedsSession() throws {
        let routing: [String: Any] = [
            "session_id": "rt-1",
            "type": "input.needed",
            "decision": ["request_id": "conduit-push-abc123"],
        ]
        let noted = ReadChatHint.note(routing, decisionRequestID: "conduit-push-abc123")
        XCTAssertEqual(noted["decision_request"], "conduit-push-abc123")
        XCTAssertNil(ReadChatHint.note(routing)["decision_request"], "default args keep the old note shape")
        XCTAssertNil(ReadChatHint.note(routing, decisionRequestID: "   ")["decision_request"])

        let userInfo: [AnyHashable: Any] = [ReadChatHint.userInfoKey: noted]
        let read = try XCTUnwrap(ReadChatHint.read(userInfo))
        XCTAssertEqual(read["decision_request"] as? String, "conduit-push-abc123")
        XCTAssertEqual(PushNotificationService.readChatTarget(from: userInfo, records: [])?.sessionId, "rt-1")
        XCTAssertNil(ReadChatHint.read([ReadChatHint.userInfoKey: ["decision_request": "conduit-push-abc123"]]),
                     "a note still requires the chat's session id")
    }
}

@MainActor
private final class NotificationClearReportRecorder {
    var reports: [(path: String, body: [String: Any])] = []
    var failNext = false

    func send(path: String, body: [String: Any]) async throws {
        if failNext {
            failNext = false
            throw URLError(.timedOut)
        }
        reports.append((path: path, body: body))
    }
}

/// Read-report seam: dedupe per open, retry after a thrown error, and the
/// distinct chat/room payloads and keys. The other read-clear tests live in
/// NotificationClearTests; this uses ChatOnScreenTests' AppState fixture.
extension ChatOnScreenTests {
    func testReadReportsUseTheSeamDedupePerOpenAndRetryAfterFailure() async throws {
        let appState = makeQuietAppState()
        let recorder = NotificationClearReportRecorder()
        appState.notificationClearReportSender = { path, body in
            try await recorder.send(path: path, body: body)
        }
        let dashboard = UUID()
        let profile = "atlas"
        let path = DashboardPath.withProfile(NotificationClear.reportPath, profile: profile)
        let chatBody = NotificationClear.chatReadReportBody(sessionIDs: ["s-1"])
        let chatKey = NotificationClear.chatReportKey(dashboardID: dashboard, profile: profile, sessionIDs: ["s-1"])

        // A failed report releases the key so a later pass can retry.
        recorder.failNext = true
        appState.sendNotificationClearReport(dashboardID: dashboard, path: path, body: chatBody, key: chatKey)
        for _ in 0..<200 {
            if appState.notificationClearReportKey == nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNil(appState.notificationClearReportKey, "a thrown report releases its dedupe key")
        XCTAssertTrue(recorder.reports.isEmpty)

        appState.sendNotificationClearReport(dashboardID: dashboard, path: path, body: chatBody, key: chatKey)
        for _ in 0..<200 {
            if recorder.reports.count >= 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let first = try XCTUnwrap(recorder.reports.first)
        XCTAssertEqual(first.path, path)
        XCTAssertEqual(first.body as NSDictionary, chatBody as NSDictionary)
        XCTAssertEqual(appState.notificationClearReportKey, chatKey)

        // The same chat-open's key is sent once.
        appState.sendNotificationClearReport(dashboardID: dashboard, path: path, body: chatBody, key: chatKey)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(recorder.reports.count, 1)

        // A room report uses its own key and a room-only body.
        let roomBody = NotificationClear.roomReadReportBody(roomID: "room-1")
        let roomKey = NotificationClear.roomReportKey(dashboardID: dashboard, profile: profile, roomID: "room-1")
        appState.sendNotificationClearReport(dashboardID: dashboard, path: path, body: roomBody, key: roomKey)
        for _ in 0..<200 {
            if recorder.reports.count >= 2 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let second = try XCTUnwrap(recorder.reports.last)
        XCTAssertEqual(second.path, path)
        XCTAssertEqual(second.body as NSDictionary, roomBody as NSDictionary)
        XCTAssertEqual(appState.notificationClearReportKey, roomKey)
        XCTAssertNotEqual(chatKey, roomKey)
    }

    func testFarChatAndRoomReportsUseTheirKeptDashboardsProfilePathAndBridge() async throws {
        let suite = "NotificationClearFarReports.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let active = SavedDashboard(id: UUID(), label: "Here",
                                    normalizedURL: "https://here-\(UUID().uuidString.lowercased()).invalid")
        let far = SavedDashboard(id: UUID(), label: "Far",
                                 normalizedURL: "https://far-\(UUID().uuidString.lowercased()).invalid")
        var registry = SavedDashboardRegistry(activeDashboardID: active.id, dashboards: [active, far])
        registry.dashboards = registry.dashboards.map { var dashboard = $0; dashboard.combined = true; return dashboard }
        let appState = AppState(
            defaults: defaults, loadSavedConnection: false, dashboardRegistry: registry,
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        let held = HeldDashboardRequests(baseURL: far.normalizedURL, dashboardID: far.id)
        addTeardownBlock { @MainActor in held.shutdown() }
        let activeHeld = HeldDashboardRequests(baseURL: active.normalizedURL, dashboardID: active.id)
        addTeardownBlock { @MainActor in activeHeld.shutdown() }
        appState.dashboardTicketBridge = activeHeld.bridge
        let bridge = held.bridge
        let connection = HermesConnection(baseUrl: far.normalizedURL, ticket: "t")
        let kept = KeptDashboardRuntime(
            client: HermesClient(connection: connection, profile: "default", keepaliveInterval: nil, monitorsPath: false),
            bridge: bridge, connection: connection, keptAt: Date()
        )
        appState.keptDashboardRuntimes[far.id] = kept
        addTeardownBlock { @MainActor in appState.keptDashboardRuntimes[far.id] = nil }
        appState.farChat = FarChatOwner(dashboardID: far.id, profile: "work")

        appState.reportShownChatRead(sessionID: "s-1", sessionIDs: ["s-1"], dashboardID: far.id)
        try await held.waitForRequests(1, method: "POST")
        let chat = try XCTUnwrap(held.requests(method: "POST").first)
        XCTAssertEqual(chat.path, NotificationClear.reportPath)
        XCTAssertEqual(chat.query, "profile=work", "the far chat reports under its own profile")
        XCTAssertEqual(try JSONSerialization.jsonObject(with: XCTUnwrap(chat.body)) as? NSDictionary,
                       NotificationClear.chatReadReportBody(sessionIDs: ["s-1"]) as NSDictionary)
        try await held.answer([:], status: 200, toMethod: "POST")
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(appState.notificationClearReportKey,
                       NotificationClear.chatReportKey(dashboardID: far.id, profile: "work", sessionIDs: ["s-1"]))
        XCTAssertTrue(appState.notificationClearBridge(for: far.id) === bridge, "the kept dashboard's bridge")
        XCTAssertTrue(appState.notificationClearBridge(for: active.id) === activeHeld.bridge)
        XCTAssertTrue(activeHeld.sent.isEmpty, "the far report doesn't go over the active dashboard's bridge")

        appState.notificationClearReportKey = nil
        let room = GroupRoom(roomID: "room-1", name: "Planning", members: [], authorityGatewayID: "gw-far",
                             authorityEpoch: 1, revision: 1, createdAt: 0, updatedAt: 0, disbandedAt: nil, latestSeq: 0)
        appState.setActiveRoomSurfaceForTesting(AppState.GroupRoomSurface(dashboardID: far.id, room: room))
        appState.reportShownRoomRead(roomID: "room-1", dashboardID: far.id)
        try await held.waitForRequests(2, method: "POST")
        let roomReport = try XCTUnwrap(held.requests(method: "POST").last)
        XCTAssertEqual(roomReport.path, NotificationClear.reportPath)
        XCTAssertEqual(roomReport.query, "profile=work", "the far room reports under its dashboard's profile")
        XCTAssertEqual(try JSONSerialization.jsonObject(with: XCTUnwrap(roomReport.body)) as? NSDictionary,
                       NotificationClear.roomReadReportBody(roomID: "room-1") as NSDictionary)
        try await held.answer([:], status: 200, toMethod: "POST")
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(appState.notificationClearReportKey,
                       NotificationClear.roomReportKey(dashboardID: far.id, profile: "work", roomID: "room-1"))
        appState.setActiveRoomSurfaceForTesting(nil)

        // Let the kept runtime go: a far report has nowhere to go and isn't sent.
        appState.keptDashboardRuntimes[far.id] = nil
        appState.notificationClearReportKey = nil
        XCTAssertNil(appState.notificationClearBridge(for: far.id))
        appState.reportShownChatRead(sessionID: "s-2", sessionIDs: ["s-2"], dashboardID: far.id)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertNil(appState.notificationClearReportKey, "a far chat without its kept runtime reports nothing")
        XCTAssertEqual(held.requests(method: "POST").count, 2)
        XCTAssertTrue(activeHeld.sent.isEmpty, "the active dashboard's bridge is never the fallback")
    }

    func testPendingVoiceCallLeftsFlushOneDashboardKeepOtherHostsAndDropMovedOrExpired() async throws {
        let suite = "PendingVoiceCallLefts.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let a = SavedDashboard(id: UUID(), label: "A",
                               normalizedURL: "https://a-\(UUID().uuidString.lowercased()).invalid")
        let b = SavedDashboard(id: UUID(), label: "B",
                               normalizedURL: "https://b-\(UUID().uuidString.lowercased()).invalid")
        var registry = SavedDashboardRegistry(activeDashboardID: a.id, dashboards: [a, b])
        registry.dashboards = registry.dashboards.map { var dashboard = $0; dashboard.combined = true; return dashboard }
        let appState = AppState(
            defaults: defaults, loadSavedConnection: false, dashboardRegistry: registry,
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        let heldA = HeldDashboardRequests(baseURL: a.normalizedURL, dashboardID: a.id)
        let heldB = HeldDashboardRequests(baseURL: b.normalizedURL, dashboardID: b.id)
        addTeardownBlock { @MainActor in heldA.shutdown(); heldB.shutdown() }
        appState.dashboardTicketBridge = heldA.bridge
        appState.notifierPlugin = NotifierPluginStatus(
            state: .reported(version: "0.316.0", capabilities: [BotWorkstreamsClient.callEndedCapability])
        )
        let connectionB = HermesConnection(baseUrl: b.normalizedURL, ticket: "t")
        let keptB = KeptDashboardRuntime(
            client: HermesClient(connection: connectionB, profile: "default", keepaliveInterval: nil, monitorsPath: false),
            bridge: heldB.bridge, connection: connectionB, keptAt: Date()
        )
        keptB.runtime.notifierPlugin.state = .unknown
        appState.combinedDashboardPluginCapabilities[b.id] = try XCTUnwrap(KeptPluginReport(
            bridge: ObjectIdentifier(heldB.bridge),
            response: ["ok": true, "version": "0.316.0", "capabilities": [BotWorkstreamsClient.callEndedCapability]]
        ))
        appState.keptDashboardRuntimes[b.id] = keptB
        addTeardownBlock { @MainActor in appState.keptDashboardRuntimes[b.id] = nil }

        appState.pendingVoiceCallLefts = [
            PendingVoiceCallLeft(dashboard: a.id, origin: a.normalizedURL, profile: "default",
                                 chat: "chat-a", call: "call-a", at: Date()),
            PendingVoiceCallLeft(dashboard: b.id, origin: b.normalizedURL, profile: "default",
                                 chat: "chat-b", call: "call-b", at: Date()),
        ]
        appState.flushPendingVoiceCallLefts(for: a.id)
        try await heldA.waitForRequests(1, method: "POST")
        let postA = try XCTUnwrap(heldA.requests(method: "POST").first)
        XCTAssertEqual(postA.path, BotWorkstreamsClient.path + "/call-ended")
        XCTAssertEqual(try JSONSerialization.jsonObject(with: XCTUnwrap(postA.body)) as? NSDictionary,
                       ["chat": "chat-a", "call": "call-a"] as NSDictionary)
        XCTAssertEqual(appState.pendingVoiceCallLefts.map(\.dashboard), [b.id],
                       "flushing A keeps B's queued release on another host")
        XCTAssertTrue(heldB.sent.isEmpty)
        try await heldA.answer(["ok": true], status: 200, toMethod: "POST")
        try await Task.sleep(for: .milliseconds(20))

        appState.ensureKeptPluginReport(for: b.id)
        try await heldB.waitForRequests(1, method: "POST")
        let postB = try XCTUnwrap(heldB.requests(method: "POST").first)
        XCTAssertEqual(postB.path, BotWorkstreamsClient.path + "/call-ended")
        XCTAssertEqual(try JSONSerialization.jsonObject(with: XCTUnwrap(postB.body)) as? NSDictionary,
                       ["chat": "chat-b", "call": "call-b"] as NSDictionary)
        try await heldB.answer(["ok": true], status: 200, toMethod: "POST")
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(appState.pendingVoiceCallLefts.isEmpty)

        // Moved host: the queued release is dropped without a send.
        appState.pendingVoiceCallLefts = [
            PendingVoiceCallLeft(dashboard: a.id, origin: "https://moved.invalid", profile: "default",
                                 chat: "chat-x", call: nil, at: Date()),
        ]
        appState.flushPendingVoiceCallLefts(for: a.id)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(appState.pendingVoiceCallLefts.isEmpty)
        XCTAssertEqual(heldA.requests(method: "POST").count, 1)

        // Expired past the two-hour hold: dropped without a send.
        appState.pendingVoiceCallLefts = [
            PendingVoiceCallLeft(dashboard: a.id, origin: a.normalizedURL, profile: "default",
                                 chat: "chat-old", call: nil, at: Date(timeIntervalSinceNow: -3 * 60 * 60)),
        ]
        appState.flushPendingVoiceCallLefts(for: a.id)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(appState.pendingVoiceCallLefts.isEmpty)
        XCTAssertEqual(heldA.requests(method: "POST").count, 1)
    }

    func testFailedCallReleaseRedrivesOnceOnReplacementBridge() async throws {
        let suite = "CallReleaseRetry.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = SavedDashboard(id: UUID(), label: "Here", normalizedURL: "https://retry.invalid")
        let app = AppState(
            defaults: defaults, loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: host.id, dashboards: [host]),
            clearSessionPresentationCache: {}, sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        let old = HeldDashboardRequests(baseURL: host.normalizedURL, dashboardID: host.id)
        let next = HeldDashboardRequests(baseURL: host.normalizedURL, dashboardID: host.id)
        defer { old.shutdown(); next.shutdown() }
        app.notifierPlugin.state = .reported(version: "0.316.0", capabilities: [BotWorkstreamsClient.callEndedCapability])
        app.dashboardTicketBridge = nil
        for _ in 0..<2 { app.voiceCallLeftChat(profile: "default", chat: "chat", call: "call") }
        XCTAssertEqual(app.pendingVoiceCallLefts.count, 1)
        app.dashboardTicketBridge = old.bridge
        app.flushPendingVoiceCallLefts(for: host.id)
        try await old.waitForRequests(1, method: "POST")
        XCTAssertTrue(app.pendingVoiceCallLefts.isEmpty, "on its way, off the queue")
        // The same release queues again (no bridge to take it) while its
        // first send is still out: that send's failure mustn't add another.
        app.dashboardTicketBridge = nil
        app.voiceCallLeftChat(profile: "default", chat: "chat", call: "call")
        XCTAssertEqual(app.pendingVoiceCallLefts.count, 1)
        try await old.answer(["ok": false], toMethod: "POST")
        old.shutdown() // the delayed second attempt on this bridge fails too
        app.dashboardTicketBridge = next.bridge
        try await next.waitForRequests(1, method: "POST")
        let sent = try XCTUnwrap(next.requests(method: "POST").first)
        XCTAssertEqual(sent.path, BotWorkstreamsClient.path + "/call-ended")
        XCTAssertEqual(try JSONSerialization.jsonObject(with: XCTUnwrap(sent.body)) as? NSDictionary,
                       ["chat": "chat", "call": "call"] as NSDictionary)
        XCTAssertGreaterThan(app.voiceCallLeftsSending, 0)
        try await next.answer(["ok": true], toMethod: "POST")
        // A cap, not a timing: the send is over once nothing is on its way.
        for _ in 0..<1_000 where app.voiceCallLeftsSending > 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(app.voiceCallLeftsSending, 0)
        XCTAssertTrue(app.pendingVoiceCallLefts.isEmpty, "delivered, not put back")
        app.flushPendingVoiceCallLefts(for: host.id)
        XCTAssertEqual(app.voiceCallLeftsSending, 0, "nothing left to send")
        XCTAssertTrue(app.pendingVoiceCallLefts.isEmpty)
        XCTAssertEqual(next.requests(method: "POST").count, 1)
    }

    func testASlowedWaitingReadPassesTheReadStartCutoffToReconcile() async throws {
        let appState = makeQuietAppState()
        appState.notifierPlugin = NotifierPluginStatus(
            state: .reported(version: "0.316.0", capabilities: [NeedsYouStore.capability])
        )
        appState.isConnected = true
        let held = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        addTeardownBlock { @MainActor in held.shutdown() }
        appState.dashboardTicketBridge = held.bridge
        var cutoffs: [Date] = []
        appState.waitingReconcileDeliveredBeforeProbe = { cutoffs.append($0) }

        let began = Date()
        let pass = Task { @MainActor in await appState.refreshNeedsYou(force: true) }
        try await held.waitForRequests(1)
        XCTAssertEqual(held.sent.first?.path, NeedsYouStore.path)
        // A waiting alert delivered while the /waiting read is still out.
        try await Task.sleep(for: .milliseconds(30))
        let deliveredWhileRead = Date()
        try await held.answer(["waiting": [], "questions": []])
        await pass.value

        XCTAssertEqual(cutoffs.count, 1)
        let cutoff = try XCTUnwrap(cutoffs.first)
        XCTAssertGreaterThanOrEqual(cutoff, began)
        XCTAssertLessThan(cutoff, deliveredWhileRead,
                          "the reconcile cutoff is readStarted, captured before the slowed read answered")
    }
}
