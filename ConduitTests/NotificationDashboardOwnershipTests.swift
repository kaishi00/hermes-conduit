//
//  NotificationDashboardOwnershipTests.swift
//  Conduit
//
//  Push/relay dashboard ownership (#148 / B3): the collision matrix that
//  keeps a push from dashboard A from ever acting against active dashboard
//  B. Covers the pure ownership resolution, the APNs payload's dashboard_id
//  parsing (valid, absent, and malformed), and the fail-closed integration
//  through AppState.openNotificationTarget.
//

import XCTest
@testable import Conduit

@MainActor
final class NotificationDashboardOwnershipTests: XCTestCase {

    private var defaultsSuite: String!
    private var defaults: UserDefaults!
    private var backend: InMemoryKeychainBackend!

    /// No-switch stage 2: which pushes for another combined dashboard open
    /// their chat in place, and which still switch (a room's, a call's,
    /// its Pulse's, a Bot Chat's, an approval for a chat its list lacks).
    func testWhichPushesFromAnotherCombinedDashboardOpenInPlace() {
        let listed = [SessionSummary(id: "chat", alternateIds: [], title: "Chat", model: "m", updatedLabel: "",
                                     lastActivityAt: 1, profile: "default", source: .chat, isActive: false, isArchived: false)]
        func opens(_ target: ConduitNotificationTarget) -> Bool {
            AppState.farNotificationChat(target, listed: listed, botChats: ["bot-chat"], pulseHomes: ["pulse"])?.id == "chat"
        }
        func target(_ id: String, type: String? = "response.ready", decision: PendingDecisionPayload? = nil,
                    call: HermesCallRequest? = nil, room: String? = nil) -> ConduitNotificationTarget {
            ConduitNotificationTarget(profile: "default", sessionId: id, type: type, decision: decision, call: call, roomID: room)
        }
        XCTAssertTrue(opens(target("chat")), "a reply")
        XCTAssertFalse(opens(target("newer")), "a chat newer than its last read switches")
        XCTAssertTrue(opens(target("chat", type: "approval.needed",
                                   decision: .approval(sessionKey: "chat", description: "rm", choices: ["once"]))),
                      "an approval in a chat it lists")
        XCTAssertFalse(opens(target("hidden", type: "approval.needed",
                                    decision: .approval(sessionKey: "hidden", description: "rm", choices: ["once"]))),
                       "an approval for a chat it doesn't list (a room's)")
        XCTAssertFalse(opens(target("chat", room: "room-1")), "a room's")
        XCTAssertFalse(opens(target("chat", type: HermesCallRequest.type,
                                    call: HermesCallRequest(id: "", kind: .done, title: nil, sessionIDs: ["chat"]))),
                       "a call's")
        XCTAssertEqual(AppState.farNotificationChat(
            target("chat", type: HermesCallRequest.type, call: HermesCallRequest(id: "", kind: .done, title: nil, sessionIDs: ["chat"])),
            listed: listed, botChats: [], pulseHomes: [], callsInPlace: true
        )?.id, "chat", "a call's where its voice can start there, which the caller checks")
        XCTAssertNil(AppState.farNotificationChat(
            target("chat", type: HermesCallRequest.type, call: HermesCallRequest(id: "", kind: .done, title: nil, sessionIDs: ["chat"]),
                   room: "room-1"),
            listed: listed, botChats: [], pulseHomes: [], callsInPlace: true
        ), "a room's call still switches")
        XCTAssertFalse(opens(target("pulse")), "its Pulse")
        XCTAssertNil(AppState.farNotificationChat(target("chat"), listed: listed, botChats: [], pulseHomes: ["pulse", "chat"]),
                     "its Pulse as any source names it")
        XCTAssertNil(AppState.farNotificationChat(target("chat"), listed: listed, botChats: ["chat"], pulseHomes: []),
                     "a Bot Chat")
        XCTAssertNil(AppState.farNotificationChat(
            ConduitNotificationTarget(profile: "atlas", sessionId: "chat", type: "response.ready"),
            listed: listed, botChats: [], pulseHomes: []
        ), "a push for another profile than the listed chat's switches")
        XCTAssertEqual(AppState.farNotificationChat(
            ConduitNotificationTarget(profile: nil, sessionId: "chat", type: "response.ready"),
            listed: listed, botChats: [], pulseHomes: []
        )?.id, "chat", "a push naming no profile opens the chat on its own")
    }

    override func setUp() {
        super.setUp()
        defaultsSuite = "NotificationDashboardOwnershipTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuite)!
        backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
    }

    override func tearDown() {
        KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend())
        backend = nil
        defaults.removePersistentDomain(forName: defaultsSuite)
        super.tearDown()
    }

    // MARK: - Ownership matrix (pure)

    private let dashboardA = UUID()
    private let dashboardB = UUID()

    private func resolve(
        _ target: UUID?,
        malformed: Bool = false,
        active: UUID?,
        saved: [UUID]
    ) -> NotificationDashboardOwnership.Outcome {
        NotificationDashboardOwnership.resolve(
            targetDashboardID: target,
            hasMalformedDashboardID: malformed,
            activeDashboardID: active,
            savedDashboardIDs: saved
        )
    }

    func testPushFromActiveDashboardRoutes() {
        XCTAssertEqual(
            resolve(dashboardA, active: dashboardA, saved: [dashboardA, dashboardB]),
            .route
        )
    }

    func testPushFromKnownOtherDashboardSwitchesFirst() {
        XCTAssertEqual(
            resolve(dashboardB, active: dashboardA, saved: [dashboardA, dashboardB]),
            .switchFirst(dashboardID: dashboardB)
        )
    }

    func testPushFromUnknownDashboardFailsClosed() {
        let unknown = UUID()
        XCTAssertEqual(
            resolve(unknown, active: dashboardA, saved: [dashboardA, dashboardB]),
            .failClosed(.unrecognizedDashboard)
        )
    }

    func testMalformedDashboardIdentityFailsClosed() {
        XCTAssertEqual(
            resolve(nil, malformed: true, active: dashboardA, saved: [dashboardA]),
            .failClosed(.unrecognizedDashboard)
        )
    }

    func testLegacyUnscopedPushRoutesWithAtMostOneSavedDashboard() {
        XCTAssertEqual(resolve(nil, active: dashboardA, saved: [dashboardA]), .route)
        XCTAssertEqual(resolve(nil, active: nil, saved: []), .route)
    }

    func testLegacyUnscopedPushFailsClosedWithMultipleDashboards() {
        XCTAssertEqual(
            resolve(nil, active: dashboardA, saved: [dashboardA, dashboardB]),
            .failClosed(.unscopedPush)
        )
    }

    func testUnscopedPushFailsClosedEvenWhenActiveIsNil() {
        // "Do not guess based on current active dashboard" holds when nothing
        // is active either: several saved dashboards, no ownership evidence.
        XCTAssertEqual(
            resolve(nil, active: nil, saved: [dashboardA, dashboardB]),
            .failClosed(.unscopedPush)
        )
    }

    func testKnownDashboardSwitchesFirstWhenNothingIsActive() {
        XCTAssertEqual(
            resolve(dashboardA, active: nil, saved: [dashboardA, dashboardB]),
            .switchFirst(dashboardID: dashboardA)
        )
    }

    // MARK: - Payload parsing

    private func parsePayload(_ payload: [String: Any]) -> ConduitNotificationTarget? {
        PushNotificationService.parseNotificationTarget(
            from: ["conduit": payload]
        )
    }

    private func routingPayload(dashboardID: Any?) -> [String: Any] {
        var payload: [String: Any] = [
            "session_id": "runtime-1",
            "type": "response.ready",
        ]
        if let dashboardID { payload["dashboard_id"] = dashboardID }
        return payload
    }

    func testPayloadWithValidDashboardIDParsesUUID() throws {
        let target = try XCTUnwrap(parsePayload(routingPayload(dashboardID: dashboardA.uuidString)))
        XCTAssertEqual(target.dashboardID, dashboardA)
        XCTAssertFalse(target.hasMalformedDashboardID)
    }

    func testPayloadWithoutDashboardIDIsUnscoped() throws {
        let target = try XCTUnwrap(parsePayload(routingPayload(dashboardID: nil)))
        XCTAssertNil(target.dashboardID)
        XCTAssertFalse(target.hasMalformedDashboardID)
    }

    func testPayloadWithMalformedDashboardIDIsMarkedUnrecognized() throws {
        let target = try XCTUnwrap(parsePayload(routingPayload(dashboardID: "not-a-uuid")))
        XCTAssertNil(target.dashboardID)
        XCTAssertTrue(target.hasMalformedDashboardID)
    }

    func testDashboardIDReadsFromNestedRoutingStubToo() throws {
        let payload: [String: Any] = [
            "session_id": "runtime-1",
            "dashboard_id": dashboardB.uuidString,
        ]
        let direct = PushNotificationService.parseNotificationTarget(from: ["conduit": payload])
        let nested = PushNotificationService.parseNotificationTarget(from: ["body": ["conduit": payload]])
        XCTAssertEqual(direct?.dashboardID, dashboardB)
        XCTAssertEqual(nested?.dashboardID, dashboardB)
    }

    func testTheBotsNameRidesBesideTheProfileItRoutesBy() throws {
        let named = try XCTUnwrap(PushNotificationService.parseNotificationTarget(from: ["body": ["conduit": [
            "session_id": "runtime-1", "profile": "default", "profile_name": " Nova ",
        ]]]))
        XCTAssertEqual(named.profile, "default")
        XCTAssertEqual(named.profileName, "Nova")
        let unnamed = try XCTUnwrap(PushNotificationService.parseNotificationTarget(from: ["conduit": [
            "session_id": "runtime-1", "profile": "default", "profile_name": "  ",
        ]]))
        XCTAssertNil(unnamed.profileName)
    }

    // MARK: - Fail-closed integration

    private func makeAppState(registry: SavedDashboardRegistry) -> AppState {
        AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: registry,
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
    }

    private func decisionTarget(dashboardID: UUID?, malformed: Bool = false) -> ConduitNotificationTarget {
        ConduitNotificationTarget(
            profile: "default",
            sessionId: "runtime-1",
            dashboardID: dashboardID,
            hasMalformedDashboardID: malformed,
            type: "approval.needed",
            decision: .approval(sessionKey: "default", description: "Run?", choices: ["once"])
        )
    }

    func testOpenNotificationTargetFailsClosedForUnknownDashboardWithoutRecording() async {
        let saved = SavedDashboard(id: dashboardA, label: "Mac", normalizedURL: "https://mac.tailnet.ts.net")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: dashboardA, dashboards: [saved]))
        appState.messages = []

        let opened = await appState.openNotificationTarget(decisionTarget(dashboardID: UUID()))

        XCTAssertFalse(opened)
        XCTAssertNotNil(appState.errorMessage)
        // The decision card was never recorded into any dashboard's state.
        XCTAssertTrue(appState.messages.isEmpty)
        XCTAssertFalse(appState.isConnected)
    }

    func testOpenNotificationTargetFailsClosedForUnscopedPushWithMultipleDashboards() async {
        let savedA = SavedDashboard(id: dashboardA, label: "Mac", normalizedURL: "https://mac.tailnet.ts.net")
        let savedB = SavedDashboard(id: dashboardB, label: "VPS", normalizedURL: "https://hermes.example.com")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: dashboardA, dashboards: [savedA, savedB]))

        let opened = await appState.openNotificationTarget(decisionTarget(dashboardID: nil))

        XCTAssertFalse(opened)
        XCTAssertNotNil(appState.errorMessage)
        XCTAssertEqual(appState.activeDashboardID, dashboardA, "The active dashboard must not change on a fail-closed push")
    }

    func testOpenNotificationTargetFailsClosedForMalformedDashboardID() async {
        let saved = SavedDashboard(id: dashboardA, label: "Mac", normalizedURL: "https://mac.tailnet.ts.net")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: dashboardA, dashboards: [saved]))

        let opened = await appState.openNotificationTarget(decisionTarget(dashboardID: nil, malformed: true))

        XCTAssertFalse(opened)
        XCTAssertNotNil(appState.errorMessage)
    }

    /// #789: a push that can never open here is final, so the route doesn't
    /// retry it and repeat the error.
    func testUnknownDashboardOpenIsFinal() async {
        let saved = SavedDashboard(id: dashboardA, label: "Mac", normalizedURL: "https://mac.tailnet.ts.net")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: dashboardA, dashboards: [saved]))

        let outcome = await appState.openNotificationTargetOutcome(decisionTarget(dashboardID: UUID()))

        XCTAssertEqual(outcome, .failed)
    }

    /// #789: a switch that ends on the sign-in screen waits on the user, so
    /// the route doesn't retry it.
    func testSwitchThatNeedsSignInIsFinal() async {
        let savedA = SavedDashboard(id: dashboardA, label: "Mac", normalizedURL: "https://mac.tailnet.ts.net")
        let savedB = SavedDashboard(id: dashboardB, label: "VPS", normalizedURL: "https://hermes.example.com")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: dashboardA, dashboards: [savedA, savedB]))

        let outcome = await appState.openNotificationTargetOutcome(decisionTarget(dashboardID: dashboardB))

        XCTAssertEqual(outcome, .failed)
        XCTAssertTrue(appState.showLogin)
        XCTAssertNotNil(appState.errorMessage)
    }

    /// #789: a push for the dashboard on screen that fails only because the
    /// connection isn't up yet is retried once it is.
    func testActiveDashboardOpenWithoutConnectionIsRetried() async {
        let saved = SavedDashboard(id: dashboardA, label: "Mac", normalizedURL: "https://mac.tailnet.ts.net")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: dashboardA, dashboards: [saved]))

        let outcome = await appState.openNotificationTargetOutcome(decisionTarget(dashboardID: dashboardA))

        XCTAssertEqual(outcome, .retry)
        XCTAssertNil(appState.errorMessage)
    }

    /// A notification from another saved dashboard tapped during a call
    /// stays on the dashboard in use: the switch would end the call, so the
    /// tap waits for the call to end, and says so over the screen (the
    /// composer's error line doesn't show during a call). A tapped
    /// notification is gone, unlike a chat link, which says to end the call
    /// first.
    func testPushFromAnotherDashboardDuringACallOpensWhenItEnds() async {
        let savedA = SavedDashboard(id: dashboardA, label: "Mac", normalizedURL: "https://mac.tailnet.ts.net")
        let savedB = SavedDashboard(id: dashboardB, label: "VPS", normalizedURL: "https://hermes.example.com")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: dashboardA, dashboards: [savedA, savedB]))
        appState.isNativeHermesCallActive = true

        let outcome = await appState.openNotificationTargetOutcome(decisionTarget(dashboardID: dashboardB))

        XCTAssertEqual(outcome, .afterCall, "the route opens it once the call ends")
        XCTAssertEqual(appState.activeDashboardID, dashboardA)
        XCTAssertEqual(
            appState.pinSyncNotice?.message,
            AppLocalization.string("This notification opens in the other workspace when the call ends.")
        )
        XCTAssertNil(appState.errorMessage, "nothing stale for the composer to show later")
    }

    /// A feed report's push from another saved dashboard, tapped during a
    /// call, switches nothing: it opens once the call ends, as a room
    /// invite does, and says so (#4396).
    func testFeedReportFromAnotherDashboardDuringACallOpensWhenItEnds() async {
        let savedA = SavedDashboard(id: dashboardA, label: "Mac", normalizedURL: "https://mac.tailnet.ts.net")
        let savedB = SavedDashboard(id: dashboardB, label: "VPS", normalizedURL: "https://hermes.example.com")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: dashboardA, dashboards: [savedA, savedB]))
        appState.isNativeHermesCallActive = true

        let outcome = await appState.openFeedReport(FeedReportTarget(
            feedID: "f_0123456789abcdef", reportID: "r_0123456789abcdef", dashboardID: dashboardB))

        XCTAssertEqual(outcome, .afterCall)
        XCTAssertEqual(appState.activeDashboardID, dashboardA, "the call keeps Conduit where it is")
        let refusal = AppLocalization.string("This report opens when the call ends.")
        XCTAssertEqual(appState.pinSyncNotice?.message, refusal)
        XCTAssertNil(appState.errorMessage, "nothing stale for the composer to show later")
    }

    /// A call that starts as the report's switch is about to run keeps the
    /// switch from running, and the tap still waits for the call even when
    /// it ended before the route went on: no "Could not connect" (#4396).
    func testFeedReportWhoseSwitchACallRefusedWaitsEvenOnceTheCallEnded() async {
        let savedA = SavedDashboard(id: dashboardA, label: "Mac", normalizedURL: "https://mac.tailnet.ts.net")
        let savedB = SavedDashboard(id: dashboardB, label: "VPS", normalizedURL: "https://hermes.example.com")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: dashboardA, dashboards: [savedA, savedB]))
        // Main-actor jobs run in order: this one runs as the route waits for
        // its switch's job (queued after it), raising a call the switch then
        // sees, and queues the call's end ahead of the route's going on.
        Task { @MainActor in
            appState.isNativeHermesCallActive = true
            Task { @MainActor in appState.isNativeHermesCallActive = false }
        }

        let outcome = await appState.openFeedReport(FeedReportTarget(
            feedID: "f_0123456789abcdef", reportID: "r_0123456789abcdef", dashboardID: dashboardB))

        XCTAssertFalse(appState.isVoiceCallInProgress, "the call ended before the route went on")
        XCTAssertEqual(outcome, .afterCall)
        XCTAssertEqual(appState.activeDashboardID, dashboardA)
        XCTAssertEqual(appState.pinSyncNotice?.message, AppLocalization.string("This report opens when the call ends."))
        XCTAssertNil(appState.errorMessage)
    }

    /// A tap waiting for a call opens once there's no call and Conduit is on
    /// screen: not during a launch that never reached the screen (a waiting
    /// tap is restored at every launch, a background one too), and not
    /// while Conduit is away.
    func testCallWaitEndsOnlyWithNoCallAndConduitOnScreen() {
        let saved = SavedDashboard(id: dashboardA, label: "Mac", normalizedURL: "https://mac.tailnet.ts.net")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: dashboardA, dashboards: [saved]))
        XCTAssertFalse(appState.callWaitCanEnd, "launched, never on screen")
        appState.handleScenePhase(.active)
        XCTAssertTrue(appState.callWaitCanEnd)
        appState.isNativeHermesCallActive = true
        XCTAssertFalse(appState.callWaitCanEnd, "a call")
        appState.isNativeHermesCallActive = false
        appState.handleScenePhase(.background)
        XCTAssertFalse(appState.callWaitCanEnd, "away")
    }

    /// With V2 off the drawer shell draws no notice: a refusal is on its
    /// error line, as before, and goes once the call is over, so the tap's
    /// switch, which locks the composer and shows the line, doesn't say it.
    func testWithoutV2ARefusalLeavesTheErrorLineOnceTheCallIsOver() {
        let saved = SavedDashboard(id: dashboardA, label: "Mac", normalizedURL: "https://mac.tailnet.ts.net")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: dashboardA, dashboards: [saved]))
        let refusal = AppLocalization.string("End the call to open a chat in another profile.")

        appState.showCallRefusal(refusal, drawsNotices: false)
        XCTAssertEqual(appState.errorMessage, refusal)
        XCTAssertNil(appState.pinSyncNotice)
        appState.clearCallRefusal()
        XCTAssertNil(appState.errorMessage)

        // An error said since stays.
        appState.showCallRefusal(refusal, drawsNotices: false)
        appState.errorMessage = "Something else"
        appState.clearCallRefusal()
        XCTAssertEqual(appState.errorMessage, "Something else")

        // V2 says it in the notice and leaves the error line alone.
        appState.errorMessage = nil
        appState.showCallRefusal(refusal, drawsNotices: true)
        XCTAssertNil(appState.errorMessage)
        XCTAssertEqual(appState.pinSyncNotice?.message, refusal)
        appState.clearCallRefusal()
        XCTAssertEqual(appState.pinSyncNotice?.message, refusal)
    }

    /// A call from Hermes on another saved dashboard still switches to open
    /// its own chat while its call runs: answering it leaves any other call.
    func testCallFromHermesOnAnotherDashboardStillSwitchesDuringItsCall() async {
        let savedA = SavedDashboard(id: dashboardA, label: "Mac", normalizedURL: "https://mac.tailnet.ts.net")
        let savedB = SavedDashboard(id: dashboardB, label: "VPS", normalizedURL: "https://hermes.example.com")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: dashboardA, dashboards: [savedA, savedB]))
        appState.isNativeHermesCallActive = true
        let target = ConduitNotificationTarget(
            profile: "default",
            sessionId: "runtime-1",
            dashboardID: dashboardB,
            type: HermesCallRequest.type,
            call: HermesCallRequest(id: "", kind: .done, title: "Deploy", sessionIDs: ["runtime-1"])
        )

        _ = await appState.openNotificationTargetOutcome(target)

        XCTAssertEqual(appState.activeDashboardID, dashboardB, "the switch went ahead")
        XCTAssertEqual(
            appState.errorMessage,
            AppLocalization.string("Could not connect to that dashboard to open this notification.")
        )
    }
}

// MARK: - Relay gateway discriminator (decision routing)

extension NotificationDashboardOwnershipTests {

    private func payloadFor(
        dashboard: UUID,
        gateway: String,
        requestID: String
    ) -> [String: Any] {
        [
            "session_id": "default",
            "profile": "default",
            "dashboard_id": dashboard.uuidString,
            "gateway_id": gateway,
            "type": "input.needed",
            "decision": [
                "kind": "clarify",
                "request_id": requestID,
                "question": "Which?",
                "choices": ["Red", "Blue"],
            ],
        ]
    }

    func testIdenticalRequestIDsOnTwoDashboardsRetainTheirOwnDiscriminators() throws {
        // One relay, two gateways (GA->dashboard A, GB->dashboard B), both
        // dashboards using profile/session "default" and minting the SAME
        // plugin request id: each pushed card must retain and echo ITS OWN
        // gateway discriminator.
        let service = PushNotificationService()
        let gatewayA = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        let gatewayB = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        let requestID = PendingDecisionPayload.relayRequestPrefix + "same-request"

        let pushA = parsePayload(payloadFor(dashboard: dashboardA, gateway: gatewayA, requestID: requestID))
        let pushB = parsePayload(payloadFor(dashboard: dashboardB, gateway: gatewayB, requestID: requestID))
        let targetA = try XCTUnwrap(pushA)
        let targetB = try XCTUnwrap(pushB)

        // Distinct targets (never collapse into one navigation identity)...
        XCTAssertNotEqual(targetA.id, targetB.id)
        XCTAssertEqual(targetA.dashboardID, dashboardA)
        XCTAssertEqual(targetB.dashboardID, dashboardB)
        // ...and each retains its own discriminator for the SAME request id.
        XCTAssertEqual(targetA.relayGatewayID, gatewayA)
        XCTAssertEqual(targetB.relayGatewayID, gatewayB)

        // Receiving A's push retains A's discriminator for the shared id.
        service.receiveNotificationPayload(["conduit": payloadFor(dashboard: dashboardA, gateway: gatewayA, requestID: requestID)])
        XCTAssertEqual(service.relayGatewayID(forRequestID: requestID), gatewayA)
        // Receiving B's push afterwards retargets the retention to B: the
        // most recently RECEIVED push for a request id owns the echo. A's
        // answer came first in the matrix, so ordering is user-driven; the
        // discriminator always matches the card the user last received.
        service.receiveNotificationPayload(["conduit": payloadFor(dashboard: dashboardB, gateway: gatewayB, requestID: requestID)])
        XCTAssertEqual(service.relayGatewayID(forRequestID: requestID), gatewayB)
    }

    func testRespondBodyEchoesDiscriminatorAndQuestionScoping() {
        // Discriminator + batch question scoping land in the wire body...
        let full = PushNotificationService.respondBody(
            requestID: "conduit-push-x",
            answer: "Red",
            questionID: "q0",
            relayGatewayID: "gw-A"
        )
        XCTAssertEqual(full, ["answer": "Red", "question_id": "q0", "gateway_id": "gw-A"])

        // ...and a legacy-shaped answer (no discriminator, no qid) keeps the
        // exact pre-discriminator body.
        let legacy = PushNotificationService.respondBody(
            requestID: "conduit-push-x",
            answer: "Red",
            questionID: nil,
            relayGatewayID: nil
        )
        XCTAssertEqual(legacy, ["answer": "Red"])
    }

    func testApprovalDecisionsNeverRetainARelayDiscriminator() {
        // Approvals answer through the gateway's approval.respond directly;
        // a relay discriminator must never be recorded for them.
        let service = PushNotificationService()
        service.receiveNotificationPayload([
            "conduit": [
                "session_id": "default",
                "gateway_id": "gw-A",
                "type": "approval.needed",
                "decision": [
                    "kind": "approval",
                    "session_key": "default",
                    "description": "Run?",
                    "choices": ["once"],
                ],
            ]
        ])
        XCTAssertNil(service.relayGatewayID(forRequestID: "anything"))
    }
}

// MARK: - The active dashboard's own relay gateways

/// A push whose relay gateway the active dashboard's host reported belongs
/// to that dashboard, even when its pairing was bound to another saved
/// entry (or one since removed). Switching away tore down the working
/// connection and left the other entry asking to sign in, so a Hermes call
/// answered in the background ended at "dashboard check".
extension NotificationDashboardOwnershipTests {

    private func resolve(
        _ target: UUID?,
        gateway: String?,
        known: Set<String>,
        malformed: Bool = false,
        active: UUID?,
        saved: [UUID]
    ) -> NotificationDashboardOwnership.Outcome {
        NotificationDashboardOwnership.resolve(
            targetDashboardID: target,
            hasMalformedDashboardID: malformed,
            activeDashboardID: active,
            savedDashboardIDs: saved,
            targetGatewayID: gateway,
            activeDashboardGatewayIDs: known
        )
    }

    func testPushFromActiveHostsGatewayRoutesWhateverDashboardItWasBoundTo() {
        // Bound to another saved entry for the same host.
        XCTAssertEqual(
            resolve(dashboardB, gateway: "gw-1", known: ["gw-1"], active: dashboardA, saved: [dashboardA, dashboardB]),
            .route
        )
        // Bound to an entry since removed.
        XCTAssertEqual(
            resolve(UUID(), gateway: "gw-1", known: ["gw-1"], active: dashboardA, saved: [dashboardA]),
            .route
        )
        // Paired before dashboard scoping, with two saved.
        XCTAssertEqual(
            resolve(nil, gateway: "gw-1", known: ["gw-1"], active: dashboardA, saved: [dashboardA, dashboardB]),
            .route
        )
    }

    func testPushFromAnotherGatewayKeepsTheOwnershipRule() {
        XCTAssertEqual(
            resolve(dashboardB, gateway: "gw-2", known: ["gw-1"], active: dashboardA, saved: [dashboardA, dashboardB]),
            .switchFirst(dashboardID: dashboardB)
        )
        XCTAssertEqual(
            resolve(dashboardB, gateway: nil, known: ["gw-1"], active: dashboardA, saved: [dashboardA, dashboardB]),
            .switchFirst(dashboardID: dashboardB)
        )
        // A malformed binding still fails closed, and with nothing active
        // there is no host that reported anything.
        XCTAssertEqual(
            resolve(nil, gateway: "gw-1", known: ["gw-1"], malformed: true, active: dashboardA, saved: [dashboardA]),
            .failClosed(.unrecognizedDashboard)
        )
        XCTAssertEqual(
            resolve(dashboardB, gateway: "gw-1", known: ["gw-1"], active: nil, saved: [dashboardA, dashboardB]),
            .switchFirst(dashboardID: dashboardB)
        )
    }

    func testOpenFromActiveHostsGatewayStaysOnTheActiveDashboard() async {
        let savedA = SavedDashboard(id: dashboardA, label: "VPS", normalizedURL: "https://vps.tailnet.ts.net")
        let savedB = SavedDashboard(id: dashboardB, label: "VPS (old)", normalizedURL: "http://100.64.0.7:9119")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: dashboardA, dashboards: [savedA, savedB]))
        appState.recordRelayGatewayID("gw-1", for: dashboardA, profile: "default")
        let target = ConduitNotificationTarget(
            profile: "default",
            sessionId: "runtime-1",
            dashboardID: dashboardB,
            relayGatewayID: "gw-1",
            type: "call.requested"
        )

        let outcome = await appState.openNotificationTargetOutcome(target)

        // Routed here: only the connection isn't up in this test. A switch
        // to the other entry would end `.failed` on its sign-in, with an
        // error (testSwitchThatNeedsSignInIsFinal).
        XCTAssertEqual(outcome, .retry)
        XCTAssertEqual(appState.activeDashboardID, dashboardA)
        XCTAssertNil(appState.errorMessage)
    }

    func testPulseQuietForTodayIsOwnedAsATapOnThePushIs() {
        let savedA = SavedDashboard(id: dashboardA, label: "VPS", normalizedURL: "https://vps.tailnet.ts.net")
        let savedB = SavedDashboard(id: dashboardB, label: "Mac", normalizedURL: "https://mac.tailnet.ts.net")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: dashboardA, dashboards: [savedA, savedB]))
        appState.recordRelayGatewayID("gw-1", for: dashboardA, profile: "default")
        appState.recordRelayGatewayID("gw-2", for: dashboardB, profile: "default")
        // The host in use, by its gateway, whatever dashboard the pairing was bound to.
        XCTAssertEqual(appState.pulseQuietOwnership(PulseQuietTarget(dashboardID: dashboardB.uuidString, gatewayID: "gw-1")),
                       .route)
        // Another saved dashboard's push switches to it first, which only a tap with Conduit open does.
        XCTAssertEqual(appState.pulseQuietOwnership(PulseQuietTarget(dashboardID: dashboardB.uuidString, gatewayID: "gw-2")),
                       .switchFirst(dashboardID: dashboardB))
        // A dashboard no longer saved, or a push Conduit couldn't place with two saved: nothing goes quiet.
        XCTAssertEqual(appState.pulseQuietOwnership(PulseQuietTarget(dashboardID: UUID().uuidString, gatewayID: "gw-9")),
                       .failClosed(.unrecognizedDashboard))
        XCTAssertEqual(appState.pulseQuietOwnership(nil), .failClosed(.unscopedPush))
        // The gateways a saved dashboard still pairs through: the extension offers the button for no other.
        XCTAssertEqual(appState.knownRelayGatewayIDs, ["gw-1", "gw-2"])
        appState.removeDashboard(dashboardB)
        XCTAssertEqual(appState.knownRelayGatewayIDs, ["gw-1"])
    }

    func testAnApprovalAnsweredFromItsNotificationWaitsOnlyForItsOwnConnection() async {
        let savedA = SavedDashboard(id: dashboardA, label: "VPS", normalizedURL: "https://vps.tailnet.ts.net")
        let savedB = SavedDashboard(id: dashboardB, label: "Mac", normalizedURL: "https://mac.tailnet.ts.net")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: dashboardA, dashboards: [savedA, savedB]))
        appState.recordRelayGatewayID("gw-1", for: dashboardA, profile: "default")
        appState.recordRelayGatewayID("gw-2", for: dashboardB, profile: "default")
        // A dashboard this phone no longer has: nothing to send it through, and
        // no wait for a connection that can't come (issue 3548).
        let gone = ApprovalAnswerTarget(dashboardID: UUID().uuidString, gatewayID: "gw-9", profile: nil,
                                        sessionID: "sk-1", commandSHA: nil)
        let clock = ContinuousClock()
        let started = clock.now
        let unavailable = await appState.answerApprovalFromNotification(gone, approve: false, wait: .seconds(5),
                                                                        timeoutMilliseconds: 1_000)
        XCTAssertEqual(unavailable, .unavailable)
        XCTAssertLessThan(clock.now - started, .seconds(2))
        // Another saved dashboard's push goes only through the connection that
        // dashboard keeps: with none kept, it didn't go.
        let other = ApprovalAnswerTarget(dashboardID: dashboardB.uuidString, gatewayID: "gw-2", profile: nil,
                                         sessionID: "sk-1", commandSHA: nil)
        let failed = await appState.answerApprovalFromNotification(other, approve: false, wait: .zero,
                                                                   timeoutMilliseconds: 1_000)
        XCTAssertEqual(failed, .failed)
    }

    func testPulseQuietForTodayRetryDuringACallWaitsForItToEnd() async {
        let savedA = SavedDashboard(id: dashboardA, label: "VPS", normalizedURL: "https://vps.tailnet.ts.net")
        let savedB = SavedDashboard(id: dashboardB, label: "Mac", normalizedURL: "https://mac.tailnet.ts.net")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: dashboardA, dashboards: [savedA, savedB]))
        appState.recordRelayGatewayID("gw-1", for: dashboardA, profile: "default")
        appState.recordRelayGatewayID("gw-2", for: dashboardB, profile: "default")
        appState.showVoiceSheet = true
        let target = PulseQuietTarget(dashboardID: dashboardB.uuidString, gatewayID: "gw-2")
        let notifications = PushNotificationService.shared
        defer { _ = notifications.takePendingPulseQuiet(target) }
        let attempt = notifications.pulseQuietAttempt

        // Another saved dashboard's push, retried with Conduit open: a call keeps
        // Conduit where it is, and the retry waits for the call to end, saying
        // so over the screen (the composer's error line doesn't show during a call).
        let quieted = await appState.quietPulseForToday(target, switching: true, wait: .zero)

        XCTAssertFalse(quieted)
        XCTAssertEqual(appState.activeDashboardID, dashboardA)
        XCTAssertEqual(appState.pinSyncNotice?.message,
                       AppLocalization.string("Pulse goes quiet in the other workspace when the call ends.", table: .pulse))
        XCTAssertNil(appState.errorMessage, "nothing stale for the composer to show later")
        XCTAssertTrue(appState.isVoiceCallInProgress)
        XCTAssertEqual(notifications.pendingPulseQuiet, target)
        XCTAssertEqual(notifications.pulseQuietAttempt, attempt + 1)
    }

    func testRelayGatewayIDsAreKeptPerDashboardAndForgottenWithIt() {
        let savedA = SavedDashboard(id: dashboardA, label: "VPS", normalizedURL: "https://vps.tailnet.ts.net")
        let savedB = SavedDashboard(id: dashboardB, label: "Mac", normalizedURL: "https://mac.tailnet.ts.net")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: dashboardA, dashboards: [savedA, savedB]))

        appState.recordRelayGatewayID("gw-1", for: dashboardA, profile: "default")
        appState.recordRelayGatewayID("gw-1", for: dashboardA, profile: "default")
        appState.recordRelayGatewayID(" gw-2 ", for: dashboardA, profile: "work")
        appState.recordRelayGatewayID("", for: dashboardA, profile: "default")
        appState.recordRelayGatewayID("gw-3", for: dashboardB, profile: "default")

        XCTAssertEqual(appState.activeDashboardRelayGatewayIDs, ["gw-1", "gw-2"])
        XCTAssertEqual(appState.relayGatewayIDs(of: dashboardB), ["gw-3"])

        // A profile paired again (or a new host at the address) replaces
        // its old gateway rather than adding to it.
        appState.recordRelayGatewayID("gw-4", for: dashboardA, profile: "default")
        XCTAssertEqual(appState.activeDashboardRelayGatewayIDs, ["gw-4", "gw-2"])

        // A profile the host no longer pairs with this iPhone drops its id.
        appState.forgetRelayGatewayID(for: dashboardA, profile: "work")
        XCTAssertEqual(appState.activeDashboardRelayGatewayIDs, ["gw-4"])

        appState.removeDashboard(dashboardB)
        XCTAssertTrue(appState.relayGatewayIDs(of: dashboardB).isEmpty)
        XCTAssertEqual(appState.relayGatewayIDs(of: dashboardA), ["gw-4"])

        // Issue 2820: a re-cased profile keeps one spelling, and a profile
        // the host no longer lists keeps no gateway.
        appState.recordRelayGatewayID("gw-5", for: dashboardA, profile: "Work")
        appState.recordRelayGatewayID("gw-6", for: dashboardA, profile: "work")
        XCTAssertEqual(appState.relayGatewayIDs(of: dashboardA), ["gw-4", "gw-6"])
        XCTAssertEqual(appState.reportedRelayGatewayID(of: dashboardA, profile: "WORK"), "gw-6")
        appState.recordRelayGatewayID("gw-7", for: dashboardA, profile: "deleted")
        appState.forgetRelayGatewayIDs(of: dashboardA, keepingProfiles: [])
        XCTAssertEqual(appState.relayGatewayIDs(of: dashboardA), ["gw-4", "gw-6", "gw-7"], "an empty list says nothing")
        appState.forgetRelayGatewayIDs(of: dashboardA, keepingProfiles: ["default", "work"])
        XCTAssertEqual(appState.relayGatewayIDs(of: dashboardA), ["gw-4", "gw-6"])
    }

    func testSettingsListsTheActiveHostsPairingAsThisDashboards() {
        let pairing = RelayMetaInfo.Gateway(
            id: "gw-1", name: "VPS", pluginVersion: "0.53.1", pluginCapabilities: [],
            lastEventAt: nil, dashboardID: dashboardB.uuidString
        )
        let pairings = NotificationDashboardPairings(
            gateways: [pairing],
            activeDashboardID: dashboardA,
            savedDashboardIDs: [dashboardA, dashboardB],
            activeDashboardGatewayIDs: ["gw-1"]
        )
        XCTAssertEqual(pairings.thisDashboard.map(\.id), ["gw-1"])
        XCTAssertEqual(pairings.otherDashboardsCount, 0)
    }
}

extension NotificationDashboardOwnershipTests {
    func testRelayGatewayIDsAreForgottenWhenTheDashboardMoves() {
        var moving = SavedDashboard(id: dashboardA, label: "VPS", normalizedURL: "https://vps.tailnet.ts.net")
        moving.pendingURL = "https://other.tailnet.ts.net"
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: dashboardA, dashboards: [moving]))
        appState.recordRelayGatewayID("gw-1", for: dashboardA, profile: "default")
        NotifierPluginStatus.Remembered.remember("Family farm", for: dashboardA, in: defaults)
        NotifierPluginStatus.Remembered.remember(signInEndsOnRestart: true, for: dashboardA, in: defaults)

        appState.settlePendingDashboardMove(dashboardA)

        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: dashboardA)?.normalizedURL, "https://other.tailnet.ts.net")
        XCTAssertTrue(appState.relayGatewayIDs(of: dashboardA).isEmpty)
        // So is who managed the old host's plugin.
        XCTAssertNil(NotifierPluginStatus.Remembered.managedBy(for: dashboardA, in: defaults))
        // And whether its sign-ins ended on restart: the new host says for itself.
        XCTAssertFalse(NotifierPluginStatus.Remembered.signInEndsOnRestart(for: dashboardA, in: defaults))
    }
}

extension NotificationDashboardOwnershipTests {
    func testRelayGatewayIDsAreForgottenOnSignOut() {
        let savedA = SavedDashboard(id: dashboardA, label: "VPS", normalizedURL: "https://vps.tailnet.ts.net")
        let savedB = SavedDashboard(id: dashboardB, label: "Mac", normalizedURL: "https://mac.tailnet.ts.net")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: dashboardA, dashboards: [savedA, savedB]))
        appState.recordRelayGatewayID("gw-1", for: dashboardA, profile: "default")
        appState.recordRelayGatewayID("gw-2", for: dashboardB, profile: "default")
        NotifierPluginStatus.Remembered.remember("Family farm", for: dashboardB, in: defaults)
        NotifierPluginStatus.Remembered.remember(signInEndsOnRestart: true, for: dashboardB, in: defaults)

        appState.signOutDashboard(dashboardB)

        XCTAssertTrue(appState.relayGatewayIDs(of: dashboardB).isEmpty)
        XCTAssertEqual(appState.relayGatewayIDs(of: dashboardA), ["gw-1"])
        // Signing out leaves the host as it was: who manages its plugin stays.
        XCTAssertEqual(NotifierPluginStatus.Remembered.managedBy(for: dashboardB, in: defaults), "Family farm")
        XCTAssertTrue(NotifierPluginStatus.Remembered.signInEndsOnRestart(for: dashboardB, in: defaults))
    }
}

/// A call from Hermes opens its chat from the list on hand when the list
/// already holds it, instead of reading the whole list again first.
extension NotificationDashboardOwnershipTests {
    private func listedRow(_ id: String, stored: String? = nil, alternates: [String] = []) -> SessionSummary {
        var row = SessionSummary(
            id: id,
            alternateIds: alternates,
            title: id,
            model: "Hermes",
            updatedLabel: "now",
            profile: "default",
            source: .chat,
            isActive: false,
            isArchived: false,
            lineageRootId: nil
        )
        row.storedSessionId = stored
        return row
    }

    func testACallsChatIsFoundInTheListOnHandByAnyIdItsRowAnswersTo() {
        let catalog = [listedRow("runtime-1", stored: "durable-1", alternates: ["alias-1"]), listedRow("other")]
        XCTAssertTrue(AppState.catalogListsSession("runtime-1", in: catalog))
        XCTAssertTrue(AppState.catalogListsSession(" durable-1 ", in: catalog), "ids are trimmed, as the identity index does")
        XCTAssertTrue(AppState.catalogListsSession("alias-1", in: catalog))
        XCTAssertFalse(AppState.catalogListsSession("unseen", in: catalog), "a chat the list lacks waits for the full read")
        XCTAssertFalse(AppState.catalogListsSession("", in: catalog))
        XCTAssertFalse(AppState.catalogListsSession("runtime-1", in: []))
    }

    func testANotificationWhoseChatIsListedSkipsTheFullListRead() {
        let catalog = [listedRow("runtime-1", stored: "durable-1")]
        let call = HermesCallRequest(id: "call-1", kind: .done, title: nil, sessionIDs: ["durable-1"])
        func target(_ id: String, durable: String? = nil, call: HermesCallRequest?) -> ConduitNotificationTarget {
            ConduitNotificationTarget(profile: nil, sessionId: id, durableSessionID: durable, type: call == nil ? nil : HermesCallRequest.type, call: call)
        }
        func needsRead(_ target: ConduitNotificationTarget) -> Bool {
            AppState.notificationOpenNeedsAuthoritativeRead(target: target, catalog: catalog)
        }
        XCTAssertFalse(needsRead(target("durable-1", call: call)))
        XCTAssertTrue(needsRead(target("unseen", call: call)), "a call whose chat the list lacks reads it again")
        XCTAssertFalse(needsRead(target("durable-1", call: nil)), "a plain notification whose chat is listed opens at once (issue 1724)")
        XCTAssertTrue(needsRead(target("runtime-1", call: nil)),
                      "a runtime id alone can name another conversation now, so the list is read first")
        XCTAssertFalse(needsRead(target("runtime-1", durable: "durable-1", call: nil)), "with its durable id on hand it opens at once")
        XCTAssertTrue(needsRead(target("unseen", call: nil)), "a chat the list lacks waits for the full read")
        XCTAssertTrue(needsRead(target("runtime-1", durable: "durable-new", call: call)),
                      "the route resolves to the payload's durable id, so a list without it is read again")
        XCTAssertFalse(needsRead(target("runtime-1", durable: "durable-1", call: call)))
        XCTAssertFalse(AppState.notificationOpenNeedsAuthoritativeRead(
            target: target("hidden-work", call: nil), catalog: catalog, isWorkstream: true),
            "a workstream is hidden from the list, so reading it can't find its row")
    }
}

/// A profile or dashboard picked by hand during a call asks first, since the
/// switch ends the call; with no call it goes at once (issue 2390).
extension NotificationDashboardOwnershipTests {
    func testAHandPickedSwitchAsksFirstOnlyDuringACall() {
        let savedA = SavedDashboard(id: dashboardA, label: "VPS", normalizedURL: "https://vps.tailnet.ts.net")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: dashboardA, dashboards: [savedA]))
        var pending: CallEndingSwitch?
        var switches = 0

        appState.switchEndingCall(to: "Mac", pending: &pending) { switches += 1 }
        XCTAssertEqual(switches, 1, "no call: the switch goes at once")
        XCTAssertNil(pending)

        appState.showVoiceSheet = true
        appState.switchEndingCall(to: "Mac", pending: &pending) { switches += 1 }
        XCTAssertEqual(switches, 1, "a call: nothing switches until the user answers")
        XCTAssertEqual(pending?.destination, "Mac")
        pending?.perform()
        XCTAssertEqual(switches, 2)

        // A minimised call counts too, as every surface does.
        appState.showVoiceSheet = false
        pending = nil
        appState.minimisedLiveVoice = .geminiLive
        appState.switchEndingCall(to: "Mac", pending: &pending) { switches += 1 }
        XCTAssertEqual(switches, 2)
        XCTAssertNotNil(pending)

        // The call asked about ends while the question is open: it closes
        // with nothing switched, so a call that starts next isn't ended by
        // the old answer (issue 2460).
        appState.closeCallEndingSwitchOnceCallsEnd(&pending)
        XCTAssertNotNil(pending, "the call still runs: the question stays")
        appState.minimisedLiveVoice = nil
        appState.closeCallEndingSwitchOnceCallsEnd(&pending)
        XCTAssertNil(pending)
        XCTAssertEqual(switches, 2)
    }
}

extension NotificationDashboardOwnershipTests {
    private func pairing(_ id: UUID, dashboard: String?) -> RelayMetaInfo.Gateway {
        RelayMetaInfo.Gateway(id: id.uuidString.lowercased(), name: "Hermes", pluginVersion: nil, pluginCapabilities: [],
                              lastEventAt: nil, dashboardID: dashboard)
    }

    func testARemovedDashboardsPairingsAreDroppedAndNoSavedDashboardsAre() {
        let removedDashboard = UUID()
        let bound = pairing(UUID(), dashboard: removedDashboard.uuidString)
        let unboundReported = pairing(UUID(), dashboard: nil)
        let unboundUnknown = pairing(UUID(), dashboard: nil)
        let saved = pairing(UUID(), dashboard: dashboardA.uuidString)
        let reportedBySaved = pairing(UUID(), dashboard: removedDashboard.uuidString)
        let malformed = pairing(UUID(), dashboard: "not-a-dashboard")
        let shortID = RelayMetaInfo.Gateway(id: "gw-removed", name: "Hermes", pluginVersion: nil, pluginCapabilities: [],
                                            lastEventAt: nil, dashboardID: removedDashboard.uuidString)

        let toDrop = RemovedDashboardPairings.toDrop(
            gateways: [bound, unboundReported, unboundUnknown, saved, reportedBySaved, malformed, shortID],
            savedDashboardIDs: [dashboardA, dashboardB],
            savedGatewayIDs: [reportedBySaved.id],
            removedGatewayIDs: [unboundReported.id, saved.id]
        )

        // Bound to a dashboard no longer saved, or from before binding and
        // reported by the removed dashboard's host.
        XCTAssertEqual(toDrop, [bound.id, unboundReported.id, shortID.id])
    }

    /// Issue 2811: each DELETE asks again whether its pairing still goes, an
    /// id is the relay's own characters only, and a list row that didn't
    /// decode keeps a waiting pairing waiting.
    func testARemovedDashboardsPairingIsAskedAgainBeforeItGoes() throws {
        let removedDashboard = UUID()
        let bound = pairing(UUID(), dashboard: removedDashboard.uuidString)
        XCTAssertTrue(RemovedDashboardPairings.stillDrops(bound, savedDashboardIDs: [dashboardA],
                                                          savedGatewayIDs: [], removedGatewayIDs: []))
        XCTAssertFalse(RemovedDashboardPairings.stillDrops(bound, savedDashboardIDs: [dashboardA, removedDashboard],
                                                           savedGatewayIDs: [], removedGatewayIDs: []),
                       "saved again while the sweep ran")
        XCTAssertFalse(RemovedDashboardPairings.stillDrops(bound, savedDashboardIDs: [dashboardA],
                                                           savedGatewayIDs: [bound.id], removedGatewayIDs: []),
                       "its host reported it for a saved dashboard meanwhile")

        XCTAssertTrue(RemovedDashboardPairings.isRelayGatewayID(bound.id))
        XCTAssertTrue(RemovedDashboardPairings.isRelayGatewayID(bound.id.uppercased()))
        for id in ["", ".", "..", "a/b", "gw-removed", "١٢٣", String(repeating: "a", count: 81)] {
            XCTAssertFalse(RemovedDashboardPairings.isRelayGatewayID(id), id)
        }

        let json = #"{"version": "0.28.0", "capabilities": ["device-gateway-removal"], "gateways": [{"id": "abc-1", "name": "Hermes", "plugin_capabilities": []}, {"id": "abc-2", "name": 7}, {"name": "no id"}]}"#
        let meta = try JSONDecoder().decode(RelayMetaInfo.self, from: Data(json.utf8))
        XCTAssertEqual(meta.gateways.map(\.id), ["abc-1"])
        XCTAssertEqual(meta.undecodedGatewayIDs, ["abc-2"])
        XCTAssertFalse(meta.gatewayListIsPartial)

        // A row that isn't an object never spins the read. A decoder that
        // moves past it reads the rest; one that can't stops there and marks
        // the list cut short, so the rows after it aren't taken for gone.
        let cut = #"{"version": "0.28.0", "capabilities": [], "gateways": [{"id": "abc-1", "name": "Hermes", "plugin_capabilities": []}, "not-an-object", {"id": "abc-3", "name": "Later", "plugin_capabilities": []}]}"#
        let cutMeta = try JSONDecoder().decode(RelayMetaInfo.self, from: Data(cut.utf8))
        XCTAssertEqual(cutMeta.gateways.first?.id, "abc-1")
        XCTAssertTrue(cutMeta.undecodedGatewayIDs.isEmpty)
        XCTAssertEqual(cutMeta.gatewayListIsPartial, !cutMeta.gateways.map(\.id).contains("abc-3"),
                       "either the later row is read or the list says it was cut short")
    }

    /// Issue 2878: which waiting removed pairings a sweep forgets, from a
    /// complete list and from one cut short by a row that isn't an object.
    func testASweepForgetsOnlyTheRemovedPairingsTheListShowsGone() {
        let gone = UUID().uuidString.lowercased()
        let stillListed = UUID().uuidString.lowercased()
        let undecoded = UUID().uuidString.lowercased()
        let notTheRelays = "gw-removed"
        let removed: Set<String> = [gone, stillListed, undecoded, notTheRelays]

        XCTAssertEqual(
            RemovedDashboardPairings.forgotten(removed: removed, toDrop: [stillListed], undecoded: [undecoded], listPartial: false),
            [gone, notTheRelays],
            "a complete list: the one it doesn't have is gone; one to drop and one that didn't decode wait"
        )
        XCTAssertEqual(
            RemovedDashboardPairings.forgotten(removed: removed, toDrop: [stillListed], undecoded: [undecoded], listPartial: true),
            [notTheRelays],
            "a list cut short shows nothing gone, so a pairing listed after the bad row isn't forgotten undropped"
        )
    }

    func testRemovingADashboardKeepsItsPairingsUntilTheRelayDropsThem() {
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: dashboardA, dashboards: [
            SavedDashboard(id: dashboardA, label: "A", normalizedURL: "https://a.example"),
            SavedDashboard(id: dashboardB, label: "B", normalizedURL: "https://b.example"),
        ]))
        let gateway = UUID().uuidString.lowercased()
        appState.recordRelayGatewayID(gateway, for: dashboardB, profile: "default")

        appState.removeDashboard(dashboardB)

        XCTAssertTrue(appState.relayGatewayIDs(of: dashboardB).isEmpty)
        XCTAssertEqual(appState.removedRelayGatewayIDs, [gateway])
    }
}
