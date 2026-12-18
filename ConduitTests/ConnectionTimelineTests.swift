//
//  ConnectionTimelineTests.swift
//  ConduitTests
//
//  The Gateway Diagnostics launch timeline (#417). Extensions of existing
//  classes, so the CI planner gains no new class to schedule.
//

import XCTest
@testable import Conduit

extension ConnectionFailureTests {
    func testTimelineRecordsStepDurationsAndOffsets() {
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        var timeline = ConnectionTimeline(trigger: "cold launch, password sign-in", startedAt: start)
        timeline.record("Connecting", at: start.addingTimeInterval(0.1))
        timeline.record(
            "Socket open",
            since: start.addingTimeInterval(0.1),
            at: start.addingTimeInterval(0.6)
        )

        XCTAssertEqual(timeline.events.map(\.label), ["Connecting", "Socket open (0.50 s)"])
        XCTAssertEqual(timeline.events.count, 2)
        XCTAssertEqual(timeline.events.first?.offset ?? -1, 0.1, accuracy: 0.001)
        XCTAssertEqual(timeline.events.last?.offset ?? -1, 0.6, accuracy: 0.001)
        XCTAssertEqual(
            timeline.report,
            """
            Conduit connection timeline: cold launch, password sign-in
            +0.10 s   Connecting
            +0.60 s   Socket open (0.50 s)
            """
        )
    }

    /// A cold launch counts from the process start only when its sign-in
    /// began soon after it: a launch that waited for a dashboard pick, or
    /// a prewarmed process, counts from its own start.
    func testALaunchCountsFromTheProcessStartOnlyWhenItWasRecent() {
        let now = Date(timeIntervalSinceReferenceDate: 10_000)
        XCTAssertEqual(ProcessLaunch.timelineStart(processStartedAt: now.addingTimeInterval(-2), now: now), now.addingTimeInterval(-2))
        XCTAssertNil(ProcessLaunch.timelineStart(processStartedAt: now.addingTimeInterval(-ProcessLaunch.longestCounted - 1), now: now))
        XCTAssertNil(ProcessLaunch.timelineStart(processStartedAt: now.addingTimeInterval(1), now: now))
        XCTAssertNil(ProcessLaunch.timelineStart(processStartedAt: nil, now: now))
        let started = try? XCTUnwrap(ProcessLaunch.startedAt, "The kernel names this process's start")
        XCTAssertLessThanOrEqual(started ?? .distantFuture, Date())
    }

    /// A prewarmed process sat idle before anyone opened it, and a test
    /// isn't a launch: neither times the launch's timeline.
    func testAPrewarmedProcessDoesNotTimeTheLaunch() {
        XCTAssertTrue(ProcessLaunch.countsForTimeline([:]))
        XCTAssertFalse(ProcessLaunch.countsForTimeline(["ActivePrewarm": "1"]))
        XCTAssertFalse(ProcessLaunch.countsForTimeline(["XCTestConfigurationFilePath": "/tmp/x"]))
        XCTAssertTrue(ProcessLaunch.countsForTimeline(["ActivePrewarm": "0"]))
    }

    /// Counted from the process start, every step moves later by the time
    /// before the sign-in, which its first step marks.
    func testATimelineCountedFromTheLaunchMovesItsSteps() {
        let signIn = Date(timeIntervalSinceReferenceDate: 1_000)
        var timeline = ConnectionTimeline(trigger: "cold launch, password sign-in", startedAt: signIn)
        timeline.record("Ticket", at: signIn.addingTimeInterval(0.3))
        timeline.countFromLaunch(signIn.addingTimeInterval(-0.4))
        XCTAssertEqual(timeline.trigger, "cold launch, password sign-in, timed from the app's start")
        XCTAssertEqual(timeline.events.map(\.label), [ConnectionTimeline.signInStartsLabel, "Ticket"])
        XCTAssertEqual(timeline.events.map(\.offset)[0], 0.4, accuracy: 0.001)
        XCTAssertEqual(timeline.events.map(\.offset)[1], 0.7, accuracy: 0.001)
    }

    func testTimelineFailureNamesTheKindNeverTheServerText() {
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        var timeline = ConnectionTimeline(trigger: "reconnect", startedAt: start)
        timeline.record(
            "Chat history",
            since: start,
            error: DashboardTicketBridgeError.http(status: 503, detail: "upstream secret.example.ts.net down"),
            at: start.addingTimeInterval(1.25)
        )
        timeline.record(
            "Socket open",
            since: start,
            error: HermesError.timeout("WebSocket connection"),
            at: start.addingTimeInterval(15)
        )

        XCTAssertEqual(timeline.events.map(\.label), [
            "Chat history failed after 1.25 s: HTTP 503",
            "Socket open failed after 15.00 s: timed out"
        ])
        XCTAssertFalse(timeline.report.contains("secret"), "Server text and hosts must never reach a pasteable report")
    }

    /// Why a socket dropped, for Last connection: the keepalive's own
    /// close wins over the code its cancel leaves behind, then the
    /// gateway's close code, then the network's error.
    func testDropDescriptionNamesWhoEndedTheSocket() {
        XCTAssertEqual(
            HermesClient.dropDescription(ownCause: "keepalive pings unanswered", closeCode: .goingAway,
                                         error: URLError(.networkConnectionLost), quietFor: 50.5),
            "keepalive pings unanswered; nothing heard for 50.50 s"
        )
        XCTAssertEqual(
            HermesClient.dropDescription(ownCause: nil, closeCode: .internalServerError,
                                         error: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTCONN)), quietFor: 3),
            "closed by the gateway, code 1011; nothing heard for 3.00 s"
        )
        XCTAssertEqual(
            HermesClient.dropDescription(ownCause: nil, closeCode: .invalid,
                                         error: NSError(domain: NSPOSIXErrorDomain, code: Int(ECONNRESET)), quietFor: 12),
            "network: \(NSPOSIXErrorDomain) \(ECONNRESET) (connection reset); nothing heard for 12.00 s"
        )
    }

    func testDropHistoryListsTheLastTenWithTheirCauses() throws {
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        var history = ConnectionDropHistory()
        XCTAssertNil(history.report(timeZone: utc), "Nothing to show before the first drop")
        let start = Date(timeIntervalSince1970: 3_600)
        history.record(connectedFor: 185, cause: "keepalive pings unanswered; nothing heard for 50.00 s", at: start)
        history.record(connectedFor: nil, cause: nil, at: start.addingTimeInterval(200))
        XCTAssertTrue(history.addCauseToLastDrop("closed by the gateway, code 1011; nothing heard for 2.00 s"))
        XCTAssertFalse(history.addCauseToLastDrop("anything"), "A drop's cause is set once")
        XCTAssertEqual(history.report(timeZone: utc), """
        Conduit connection drops since launch: 2
        01:00:00, open 3m 5s: keepalive pings unanswered; nothing heard for 50.00 s
        01:03:20: closed by the gateway, code 1011; nothing heard for 2.00 s
        """)

        for offset in 0..<ConnectionDropHistory.maximumDrops {
            history.record(connectedFor: 40, cause: nil, at: start.addingTimeInterval(400 + Double(offset)))
        }
        XCTAssertEqual(history.total, 12)
        XCTAssertEqual(history.drops.count, ConnectionDropHistory.maximumDrops)
        let report = try XCTUnwrap(history.report(timeZone: utc))
        XCTAssertTrue(report.hasPrefix("Conduit connection drops since launch: 12\n"))
        XCTAssertTrue(report.hasSuffix("01:06:49, open 40s: cause not reported\n(only the last 10 listed)"))
    }

    func testTimelineSummariesCoverBridgeAndGatewayErrors() {
        XCTAssertEqual(ConnectionTimeline.summary(of: DashboardTicketBridgeError.notReady), "dashboard page not ready")
        XCTAssertEqual(ConnectionTimeline.summary(of: DashboardTicketBridgeError.signInRequired), "sign-in required")
        XCTAssertEqual(ConnectionTimeline.summary(of: RpcError(code: 4007, message: "session not found")), "gateway error 4007")
        XCTAssertEqual(ConnectionTimeline.summary(of: URLError(.timedOut)), "network error \(URLError.Code.timedOut.rawValue) (timed out)")
        XCTAssertEqual(ConnectionTimeline.summary(of: URLError(.badURL)), "network error \(URLError.Code.badURL.rawValue)")
        XCTAssertEqual(
            ConnectionTimeline.summary(of: NSError(domain: NSPOSIXErrorDomain, code: Int(ECONNRESET))),
            "\(NSPOSIXErrorDomain) \(ECONNRESET) (connection reset)"
        )
        XCTAssertEqual(ConnectionTimeline.summary(of: CancellationError()), "cancelled")
    }

    func testSummaryLineSaysWhenTheChatWasReadyAndWhatWentWrong() {
        let utc = TimeZone(identifier: "UTC")!
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var held = ConnectionTimeline(trigger: "back in the app after 8.00 s away", startedAt: start)
        held.record("Connection check", since: start, at: start.addingTimeInterval(0.2))
        held.record(ConnectionTimeline.chatCurrentLabel, at: start.addingTimeInterval(0.4))
        XCTAssertEqual(held.chatReadyOffset ?? 0, 0.4, accuracy: 0.001)
        XCTAssertTrue(held.summaryLine(timeZone: utc).hasSuffix(
            "back in the app after 8.00 s away: chat ready +0.40 s, socket kept"
        ))

        var reopened = ConnectionTimeline(trigger: "back in the app after 300.00 s away", startedAt: start)
        reopened.record("Ticket", since: start, error: URLError(.timedOut), at: start.addingTimeInterval(1))
        reopened.record(ConnectionTimeline.errorShownLabel, at: start.addingTimeInterval(1))
        reopened.record("Socket open", since: start, at: start.addingTimeInterval(2))
        reopened.record("Chat ready", at: start.addingTimeInterval(3.5))
        XCTAssertTrue(reopened.summaryLine(timeZone: utc).hasSuffix(
            ": chat ready +3.50 s, new socket, 1 step failed, 1 error shown"
        ))

        var stuck = ConnectionTimeline(trigger: "reconnect", startedAt: start)
        stuck.record("Reconnecting", at: start)
        stuck.record("Socket open", since: start, error: URLError(.timedOut), at: start.addingTimeInterval(3))
        XCTAssertFalse(stuck.openedSocket, "A socket that failed to open is no new socket")
        XCTAssertTrue(stuck.summaryLine(timeZone: utc).hasSuffix("reconnect: chat not ready, 1 step failed"))
    }

    func testHistoryKeepsTheLastTimelinesAndOneCopyOfEach() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var history = ConnectionTimelineHistory()
        XCTAssertFalse(history.keep(ConnectionTimeline(trigger: "reconnect", startedAt: start)), "No steps, nothing to keep")

        var first = ConnectionTimeline(trigger: "back in the app", startedAt: start)
        first.record("Connection check", at: start.addingTimeInterval(0.1))
        XCTAssertTrue(history.keep(first))
        XCTAssertFalse(history.keep(first), "The same steps again change nothing")
        // Kept when Conduit left, then again with the steps since.
        first.record("Chat ready", at: start.addingTimeInterval(0.5))
        XCTAssertTrue(history.keep(first))
        XCTAssertEqual(history.timelines, [first])

        for index in 1...ConnectionTimelineHistory.maximumTimelines {
            var next = ConnectionTimeline(trigger: "reconnect", startedAt: start.addingTimeInterval(Double(index) * 60))
            next.record("Reconnecting", at: next.startedAt)
            history.keep(next)
        }
        XCTAssertEqual(history.timelines.count, ConnectionTimelineHistory.maximumTimelines)
        XCTAssertFalse(history.timelines.contains(first), "The oldest goes first")

        let current = history.timelines.last
        let report = try? XCTUnwrap(history.report(excluding: current, timeZone: TimeZone(identifier: "UTC")!))
        XCTAssertEqual(report?.components(separatedBy: "\n").count, ConnectionTimelineHistory.maximumTimelines,
                       "A heading, then every timeline but the one showing in full above")
        XCTAssertEqual(history.steps(excluding: current)?.components(separatedBy: "\n\n").count,
                       ConnectionTimelineHistory.maximumTimelines - 1)
        XCTAssertNil(ConnectionTimelineHistory().report(excluding: nil))
    }

    func testHistoryComesBackFromItsFile() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("connection-history-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = ConnectionTimelineHistoryStore(url: url)
        XCTAssertEqual(store.load(), ConnectionTimelineHistory(), "No file yet")

        let start = Date(timeIntervalSince1970: 1_800_000_000.25)
        var timeline = ConnectionTimeline(trigger: "back in the app after 61.00 s away", startedAt: start)
        timeline.record("Socket open", since: start, at: start.addingTimeInterval(0.8))
        timeline.record("Chat ready", at: start.addingTimeInterval(1.9))
        var history = ConnectionTimelineHistory()
        history.keep(timeline)
        store.save(history)
        store.waitForWrites()

        let read = ConnectionTimelineHistoryStore(url: url).load()
        XCTAssertEqual(read.timelines.map(\.report), [timeline.report])
        // The same timeline kept again after a relaunch replaces its copy.
        var again = read
        XCTAssertFalse(again.keep(try XCTUnwrap(read.timelines.first)))
    }

    func testTimelineStopsRecordingAfterItsWindow() {
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        var timeline = ConnectionTimeline(trigger: "back in the app", startedAt: start)
        timeline.record("Connection check", at: start.addingTimeInterval(1))
        timeline.record(
            "Chat list, 40 rows",
            at: start.addingTimeInterval(ConnectionTimeline.recordingWindow + 1)
        )
        timeline.record(
            "Chat list, 41 rows",
            at: start.addingTimeInterval(ConnectionTimeline.recordingWindow + 3_600)
        )

        XCTAssertEqual(timeline.events.map(\.label), ["Connection check"])
        XCTAssertEqual(timeline.droppedEvents, 0, "Ordinary use after the window must not grow a count")
        XCTAssertTrue(timeline.stepsAfterWindow)
        XCTAssertTrue(timeline.report.hasSuffix("(recording stopped 120 s after the start)"))
        XCTAssertFalse(timeline.isRecording(at: start.addingTimeInterval(ConnectionTimeline.recordingWindow + 1)))
    }

    func testOnlySlowOrFailedRequestsGetAStep() {
        let slow = ConnectionTimeline.slowRequest
        XCTAssertFalse(ConnectionTimeline.listsRequest("session.context_breakdown", took: slow - 0.01, error: nil))
        XCTAssertTrue(ConnectionTimeline.listsRequest("session.context_breakdown", took: slow, error: nil))
        XCTAssertTrue(
            ConnectionTimeline.listsRequest("commands.catalog", took: 0.01, error: HermesError.timeout("commands.catalog")),
            "A failed request is listed however quickly it failed"
        )
        XCTAssertFalse(
            ConnectionTimeline.listsRequest("commands.catalog", took: 5, error: CancellationError()),
            "A request Conduit cancelled never ran to an answer"
        )
        // The resume has its own step, and the keepalive its own report.
        XCTAssertFalse(ConnectionTimeline.listsRequest("session.resume", took: 5, error: nil))
        XCTAssertFalse(ConnectionTimeline.listsRequest("gateway.ping", took: 5, error: HermesError.timeout("gateway.ping")))
        // Other reads send it too, and the "Running chats" step has no time.
        XCTAssertTrue(ConnectionTimeline.listsRequest("session.active_list", took: 5, error: nil))
    }

    func testTimelineCapsItsEvents() {
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        var timeline = ConnectionTimeline(trigger: "reconnect", startedAt: start)
        for index in 0..<(ConnectionTimeline.maximumEvents + 5) {
            timeline.record("Step \(index)", at: start.addingTimeInterval(Double(index) / 100))
        }

        XCTAssertEqual(timeline.events.count, ConnectionTimeline.maximumEvents)
        XCTAssertEqual(timeline.droppedEvents, 5)
        XCTAssertTrue(timeline.report.hasSuffix("(5 more steps not recorded)"))
        XCTAssertFalse(timeline.stepsAfterWindow)

        var oneOver = ConnectionTimeline(trigger: "reconnect", startedAt: start)
        for index in 0...ConnectionTimeline.maximumEvents {
            oneOver.record("Step \(index)", at: start.addingTimeInterval(Double(index) / 100))
        }
        XCTAssertTrue(oneOver.report.hasSuffix("(1 more step not recorded)"))
    }
}

extension DashboardTicketBridgeTests {
    func testBridgeReportsAnEndedPageProcessToTheTimeline() {
        let bridge = DashboardTicketBridge(baseURL: "https://example.com")
        var events: [String] = []
        bridge.onPageEvent = { events.append($0) }

        bridge.webViewWebContentProcessDidTerminate(bridge.webView)

        XCTAssertEqual(events, ["Dashboard page process ended"])
        bridge.invalidate()
    }

    @MainActor
    func testTheLastSendTapIsTracedWithoutItsWords() {
        // Issue 4716: a Send that went nowhere says where it stopped, by
        // state alone, never the message's words.
        XCTAssertEqual(
            SendTrace.tapLabel(hasText: true, attachments: 1, screenshot: false, waitsForChat: true, stagingDrop: false),
            "Send tapped: text, 1 file, chat not ready"
        )
        XCTAssertEqual(
            SendTrace.tapLabel(hasText: false, attachments: 2, screenshot: true, waitsForChat: false, stagingDrop: true),
            "Send tapped: no text, 2 files, a screenshot, a drop still staging"
        )
        let trace = SendTrace()
        trace.note("before any tap")
        XCTAssertNil(trace.timeline, "nothing is traced before the first tap")
        trace.begin("Send tapped: text")
        trace.note("Held: files wait until the chat is ready")
        XCTAssertEqual(trace.timeline?.events.map(\.label), ["Send tapped: text", "Held: files wait until the chat is ready"])
        XCTAssertTrue(trace.timeline?.report.hasPrefix("Conduit connection timeline: last Send tap") == true)
        let earlier = trace.begin("Send tapped: no text, 1 file")
        XCTAssertEqual(trace.timeline?.events.count, 1, "each tap starts its own trace")
        trace.begin("Send tapped: text")
        SendTrace.$sending.withValue(earlier) { trace.note("Left the composer") }
        XCTAssertEqual(trace.timeline?.events.map(\.label), ["Send tapped: text"], "an earlier tap's send writes nothing here")
        // A message waiting for its chat keeps its tap until it goes.
        let waitingID = UUID()
        trace.noteWaiting(waitingID)
        let waitingTap = trace.tap(waiting: waitingID)
        trace.begin("Send tapped: text, chat not ready")
        SendTrace.$sending.withValue(waitingTap) { trace.note("Left the composer") }
        XCTAssertEqual(trace.timeline?.events.count, 1, "a waiting message's delivery writes only into its own tap's trace")
        XCTAssertEqual(trace.tap(waiting: UUID()), -1, "a message saved before a relaunch belongs to no tap")
        // Kept again for a reconnect while a later tap began: it keeps its own tap.
        let again = UUID()
        SendTrace.$sending.withValue(waitingTap) { trace.noteWaiting(again) }
        XCTAssertEqual(trace.tap(waiting: again), waitingTap)
        // A requeue joining a message a later tap already left waiting keeps that tap.
        let joined = UUID()
        let latest = trace.begin("Send tapped: text, chat not ready")
        trace.noteWaiting(joined)
        SendTrace.$sending.withValue(waitingTap) { trace.noteWaiting(joined) }
        XCTAssertEqual(trace.tap(waiting: joined), latest)
        // A message handed back to the draft leaves no owner behind.
        trace.noteWaiting(joined)
        trace.forgetWaiting(joined)
        XCTAssertEqual(trace.tap(waiting: joined), -1)
        // A send the composer didn't make (a voice turn, a link) writes nothing into the tap's trace.
        trace.noteSend("Message failed")
        XCTAssertEqual(trace.timeline?.events.count, 1)
        SendTrace.$sending.withValue(latest) { trace.noteSend("Hermes took the message: accepted") }
        XCTAssertEqual(trace.timeline?.events.last?.label, "Hermes took the message: accepted")
        XCTAssertTrue(trace.timeline?.report.contains("last Send tap, ") == true, "the trace carries its tap's clock time")
    }
}
