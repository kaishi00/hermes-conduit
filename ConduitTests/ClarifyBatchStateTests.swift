//
//  ClarifyBatchStateTests.swift
//  Conduit
//
//  End-to-end batch clarification lifecycle against a real AppState: per
//  question locking via the gateway's `remaining` list, failure isolation,
//  expiration, replay dedupe, and `pending_clarify` restore on resume.
//

import XCTest
@testable import Conduit

@MainActor
final class ClarifyBatchStateTests: XCTestCase {

    // MARK: - Fixtures

    /// The batch shape Hermes 0.21+ emits for one `clarify` invocation that
    /// asks two questions plus a free-text note.
    private func makeBatchActivity(requestId: String = "req-batch") -> ClarifyActivity {
        ClarifyActivity(
            requestId: requestId,
            questions: [
                ClarifyQuestion(
                    id: "environment",
                    question: "Which environment?",
                    choices: [ClarifyChoice(label: "staging", value: "staging"), ClarifyChoice(label: "prod", value: "prod")]
                ),
                ClarifyQuestion(
                    id: "tests",
                    question: "Which tests should run?",
                    choices: [ClarifyChoice(label: "unit", value: "unit"), ClarifyChoice(label: "ui", value: "ui")],
                    multiSelect: true
                ),
                ClarifyQuestion(id: "notes", question: "Any additional notes?", choices: [])
            ]
        )
    }

    private func makeAppState() -> (appState: AppState, cache: SessionPresentationCache) {
        let defaults = makeScratchDefaults("ClarifyBatchStateTests")
        let cache = SessionPresentationCache(defaults: defaults)
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {},
            sessionPresentationCache: cache
        )
        appState.activeSessionId = "stored-a"
        return (appState, cache)
    }

    private func installConnectedClient(
        _ appState: AppState,
        socket: ClarifyFakeSocket,
        transport: ClarifyFakeTransport
    ) async throws -> HermesClient {
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        let client = HermesClient(
            connection: connection,
            profile: "default",
            transportFactory: { transport }
        )
        transport.nextSocket = { socket }
        appState.connection = connection
        appState.client = client
        let connectTask = Task { try await client.connect() }
        transport.open(socket)
        _ = try await connectTask.value
        return client
    }

    /// Runs `respondToClarify` against a connected fake socket, answers the
    /// RPC with `result`, and returns the captured request frame.
    @discardableResult
    private func respond(
        appState: AppState,
        socket: ClarifyFakeSocket,
        requestId: String,
        questionId: String?,
        answer: String,
        result: [String: Any]
    ) async throws -> [String: Any] {
        let sent = ClarifyGate()
        socket.onSend = { sent.signal() }
        let task = Task {
            await appState.respondToClarify(
                requestId: requestId,
                questionId: questionId,
                answer: answer
            )
        }
        try await sent.wait("the clarify.respond request to be sent")
        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
        let id = try XCTUnwrap(request["id"] as? Int)
        let response: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": result]
        socket.deliver(String(decoding: try JSONSerialization.data(withJSONObject: response), as: UTF8.self))
        _ = await task.value
        return request
    }

    /// Same as `respond` but completes the RPC with a thrown error.
    private func respondFailing(
        appState: AppState,
        socket: ClarifyFakeSocket,
        requestId: String,
        questionId: String?,
        answer: String,
        error: RpcError
    ) async throws {
        let sent = ClarifyGate()
        socket.onSend = { sent.signal() }
        let task = Task {
            await appState.respondToClarify(
                requestId: requestId,
                questionId: questionId,
                answer: answer
            )
        }
        try await sent.wait("the clarify.respond request to be sent")
        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
        let id = try XCTUnwrap(request["id"] as? Int)
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "error": ["code": error.code ?? -1, "message": error.message]
        ]
        socket.deliver(String(decoding: try JSONSerialization.data(withJSONObject: response), as: UTF8.self))
        _ = await task.value
    }

    private func clarifyCard(in appState: AppState, requestId: String) -> ClarifyActivity? {
        appState.messages
            .first { $0.role == .clarify && $0.clarify?.requestId == requestId }?
            .clarify
    }

    // MARK: - Per-question locking

    func testAnsweringFirstBatchQuestionLocksOnlyThatQuestion() async throws {
        let (appState, _) = makeAppState()
        appState.messages = [
            ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "1", clarify: makeBatchActivity())
        ]
        let transport = ClarifyFakeTransport()
        let socket = ClarifyFakeSocket()
        try await installConnectedClient(appState, socket: socket, transport: transport)

        try await respond(
            appState: appState,
            socket: socket,
            requestId: "req-batch",
            questionId: "environment",
            answer: "staging",
            result: ["status": "ok", "remaining": ["tests", "notes"]]
        )

        let activity = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-batch"))
        XCTAssertEqual(activity.questions[0].status, .answered, "The answered question locks")
        XCTAssertEqual(activity.questions[0].answer, "staging")
        XCTAssertEqual(activity.questions[1].status, .pending, "The gateway's remaining list keeps other questions open")
        XCTAssertEqual(activity.questions[2].status, .pending)
        XCTAssertEqual(activity.status, .pending, "A partially answered batch must not read ANSWERED")
    }

    func testAnsweringFinalBatchQuestionCompletesRequest() async throws {
        let (appState, _) = makeAppState()
        var activity = makeBatchActivity()
        activity.questions[0].status = .answered
        activity.questions[0].answer = "staging"
        activity.questions[1].status = .answered
        activity.questions[1].answer = ClarifyQuestion.multiSelectAnswer(["unit"])
        appState.messages = [
            ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "1", clarify: activity)
        ]
        let transport = ClarifyFakeTransport()
        let socket = ClarifyFakeSocket()
        try await installConnectedClient(appState, socket: socket, transport: transport)

        let request = try await respond(
            appState: appState,
            socket: socket,
            requestId: "req-batch",
            questionId: "notes",
            answer: "none",
            result: ["status": "ok", "remaining": []]
        )

        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["request_id"] as? String, "req-batch")
        XCTAssertEqual(params["question_id"] as? String, "notes")
        XCTAssertEqual(params["answer"] as? String, "none")
        let settled = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-batch"))
        XCTAssertEqual(settled.questions.map(\.status), [.answered, .answered, .answered])
        XCTAssertEqual(settled.status, .answered, "The final answer completes the whole request")
    }

    func testAnsweredMultiSelectQuestionStoresWireAnswer() async throws {
        let (appState, _) = makeAppState()
        appState.messages = [
            ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "1", clarify: makeBatchActivity())
        ]
        let transport = ClarifyFakeTransport()
        let socket = ClarifyFakeSocket()
        try await installConnectedClient(appState, socket: socket, transport: transport)

        try await respond(
            appState: appState,
            socket: socket,
            requestId: "req-batch",
            questionId: "tests",
            answer: ClarifyQuestion.multiSelectAnswer(["ui", "unit"]),
            result: ["status": "ok", "remaining": ["environment", "notes"]]
        )

        let settled = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-batch"))
        XCTAssertEqual(settled.questions[1].status, .answered)
        // Wire answer round-trips into display form, mapped back to labels.
        XCTAssertEqual(settled.questions[1].resolvedAnswer, "unit, ui")
    }

    // MARK: - Failure isolation

    func testFailedRespondRestoresOnlyTheRelevantQuestion() async throws {
        let (appState, _) = makeAppState()
        var activity = makeBatchActivity()
        activity.questions[0].status = .answered
        activity.questions[0].answer = "staging"
        appState.messages = [
            ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "1", clarify: activity)
        ]
        let transport = ClarifyFakeTransport()
        let socket = ClarifyFakeSocket()
        try await installConnectedClient(appState, socket: socket, transport: transport)

        try await respondFailing(
            appState: appState,
            socket: socket,
            requestId: "req-batch",
            questionId: "tests",
            answer: ClarifyQuestion.multiSelectAnswer(["ui"]),
            error: RpcError(code: 4002, message: "unknown question_id 'tests'")
        )

        let settled = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-batch"))
        XCTAssertEqual(settled.questions[0].status, .answered, "A sibling's failed submit must not corrupt an answered question")
        XCTAssertEqual(settled.questions[0].answer, "staging")
        XCTAssertEqual(settled.questions[1].status, .error, "Only the failed question returns to an error/answerable state")
        XCTAssertEqual(settled.questions[1].error, "Hermes did not accept that answer.")
        XCTAssertEqual(settled.questions[2].status, .pending)
        XCTAssertEqual(settled.status, .pending, "The batch still needs input")
    }

    // MARK: - Expiration

    func testExpiredRespondOutcomeDoesNotAppearAnswered() async throws {
        let (appState, _) = makeAppState()
        appState.messages = [
            ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "1", clarify: makeBatchActivity())
        ]
        let transport = ClarifyFakeTransport()
        let socket = ClarifyFakeSocket()
        try await installConnectedClient(appState, socket: socket, transport: transport)

        try await respond(
            appState: appState,
            socket: socket,
            requestId: "req-batch",
            questionId: "environment",
            answer: "staging",
            result: ["status": "expired"]
        )

        let settled = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-batch"))
        XCTAssertEqual(settled.status, .expired, "The typed expired outcome must never read as success")
        XCTAssertTrue(settled.isExpired)
        XCTAssertEqual(settled.questions[0].status, .expired)
        XCTAssertEqual(settled.questions[1].status, .expired)
    }

    func testExpired4009ErrorResponseTearsDownTheRequest() async throws {
        let (appState, _) = makeAppState()
        appState.messages = [
            ChatMessage(id: "clarify-req-legacy", role: .clarify, content: "legacy", timestamp: "1", clarify: ClarifyActivity(requestId: "req-legacy", question: "Pick", choices: [ClarifyChoice(label: "a", value: "a")]))
        ]
        let transport = ClarifyFakeTransport()
        let socket = ClarifyFakeSocket()
        try await installConnectedClient(appState, socket: socket, transport: transport)

        try await respondFailing(
            appState: appState,
            socket: socket,
            requestId: "req-legacy",
            questionId: nil,
            answer: "a",
            error: RpcError(code: 4009, message: "no pending clarify request")
        )

        let settled = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-legacy"))
        XCTAssertEqual(settled.status, .expired)
        XCTAssertTrue(settled.isExpired)
        XCTAssertEqual(settled.questions[0].status, .expired)
    }

    func testClarifyExpireEventTearsDownOnlyTheMatchingRequest() async throws {
        let (appState, _) = makeAppState()
        appState.messages = [
            ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "1", clarify: makeBatchActivity()),
            ChatMessage(id: "clarify-req-other", role: .clarify, content: "other", timestamp: "2", clarify: ClarifyActivity(requestId: "req-other", question: "Other?", choices: [ClarifyChoice(label: "x", value: "x")]))
        ]

        appState.handleStreamEvent(.clarifyExpire(sessionId: "stored-a", requestId: "req-batch"))

        let expired = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-batch"))
        XCTAssertEqual(expired.status, .expired, "Expired questions stop presenting answer controls")
        XCTAssertEqual(expired.questions[1].status, .expired)
        XCTAssertNotNil(expired.error, "The card explains why the controls disappeared")
        let untouched = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-other"))
        XCTAssertEqual(untouched.status, .pending, "Request identity — not question text — decides what expires")
        XCTAssertNil(untouched.error)
    }

    func testInterruptedRequestCancelDoesNotClaimATimeout() async throws {
        let (appState, _) = makeAppState()
        appState.messages = [
            ChatMessage(id: "clarify-srq-1", role: .clarify, content: "q", timestamp: "1", clarify: ClarifyActivity(requestId: "srq-1", question: "Pick", choices: [ClarifyChoice(label: "a", value: "a")]))
        ]

        appState.handleStreamEvent(.clarifyExpire(sessionId: "stored-a", requestId: "srq-1", reason: "interrupted"))

        let expired = try XCTUnwrap(clarifyCard(in: appState, requestId: "srq-1"))
        XCTAssertEqual(expired.status, .expired)
        XCTAssertEqual(
            expired.error, AppLocalization.string("This question is no longer active."),
            "An interrupted turn must not read as Hermes timing out"
        )
    }

    func testAQuestionWrittenPastOrAnsweredElsewhereSaysSo() async throws {
        // Issue 3105: the plugin withdraws Hermes' card when the user writes instead, or answers on the phone's card.
        let (appState, _) = makeAppState()
        var mine = ClarifyActivity(requestId: "srq-mine", question: "Mine", choices: [ClarifyChoice(label: "a", value: "a")])
        mine.questions[0].status = .answered
        appState.messages = [
            ChatMessage(id: "clarify-srq-1", role: .clarify, content: "q", timestamp: "1", clarify: ClarifyActivity(requestId: "srq-1", question: "Pick", choices: [ClarifyChoice(label: "a", value: "a")])),
            ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "2", clarify: makeBatchActivity()),
            ChatMessage(id: "clarify-srq-mine", role: .clarify, content: "mine", timestamp: "3", clarify: mine)
        ]

        appState.handleStreamEvent(.clarifyExpire(sessionId: "stored-a", requestId: "srq-1", reason: "superseded"))
        appState.handleStreamEvent(.clarifyExpire(sessionId: "stored-a", requestId: "req-batch", reason: "resolved"))
        appState.handleStreamEvent(.clarifyExpire(sessionId: "stored-a", requestId: "srq-mine", reason: "resolved"))

        let written = try XCTUnwrap(clarifyCard(in: appState, requestId: "srq-1"))
        XCTAssertEqual(written.status, .expired)
        XCTAssertEqual(written.error, AppLocalization.string("You wrote a message instead, so Hermes stopped waiting for this question."))
        let elsewhere = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-batch"))
        XCTAssertEqual(elsewhere.status, .expired)
        XCTAssertEqual(elsewhere.error, AppLocalization.string("These questions were answered elsewhere."))
        // A replay of the question keeps its notice rather than the timeout's.
        appState.handleStreamEvent(.clarify(sessionId: "stored-a", activity: makeBatchActivity()))
        XCTAssertEqual(clarifyCard(in: appState, requestId: "req-batch")?.error, AppLocalization.string("These questions were answered elsewhere."))
        // Answered here: its card stays as it is.
        let answered = try XCTUnwrap(clarifyCard(in: appState, requestId: "srq-mine"))
        XCTAssertFalse(answered.isExpired)
        XCTAssertNil(answered.error)
    }

    /// A batch card's chat whose clarify sends go through `respond`, given
    /// the app state, the request id and the question id.
    private func makeClarifySendState(
        respond: @escaping (AppState, String, String?) async throws -> HermesClient.ClarifyResponseOutcome
    ) async throws -> AppState {
        final class Box { weak var appState: AppState? }
        let box = Box()
        var operations = ChatResumeLifecycleOperations.live
        operations.respondToClarification = { _, requestId, _, questionId, _, _ in
            try await respond(try XCTUnwrap(box.appState), requestId, questionId)
        }
        let defaults = makeScratchDefaults("ClarifyBatchStateTests")
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: operations,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        box.appState = appState
        appState.activeSessionId = "stored-a"
        appState.messages = [
            ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "1", clarify: makeBatchActivity())
        ]
        try await installConnectedClient(appState, socket: ClarifyFakeSocket(), transport: ClarifyFakeTransport())
        return appState
    }

    private func reportResolved(_ appState: AppState, _ requestId: String) {
        appState.handleStreamEvent(.clarifyExpire(sessionId: "stored-a", requestId: requestId, reason: "resolved"))
    }

    func testResolvedWhileAnAnswerIsSendingSettlesAsAnsweredElsewhereWhenTheSendFails() async throws {
        // Issue 3131: `resolved` lands while this device's answer is on its
        // way. The send owns the card until it ends; a refusal then reads as
        // answered elsewhere, not as an answer to send again or a timeout:
        // a generic failure, an older gateway's 4009 and the typed expiry.
        let refusals: [(String, () throws -> HermesClient.ClarifyResponseOutcome)] = [
            ("a generic failure", { throw RpcError(code: 5000, message: "internal error") }),
            ("RPC 4009", { throw RpcError(code: 4009, message: "no pending clarify request") }),
            ("the typed expiry", { .expired }),
            ("the turn ending", { .ended })
        ]
        for (label, refusal) in refusals {
            var sawSubmitting = false
            let appState = try await makeClarifySendState { appState, requestId, _ in
                self.reportResolved(appState, requestId)
                let card = try XCTUnwrap(appState.messages.last(where: { $0.clarify?.requestId == requestId })?.clarify)
                sawSubmitting = card.questions.first?.status == .submitting && !card.isExpired
                return try refusal()
            }

            // Its row on the Needs you list, whose copy of the questions the
            // settle keeps out of the chat (notifier#965, issue 3147).
            let listed = NeedsYouItem(
                waitID: "w1", profile: appState.activeProfile, kind: .question, sessionIDs: ["stored-a"],
                card: .clarifyBatch(requestId: "conduit-push-batch", questions: makeBatchActivity().questions)
            )
            appState.needsYou.apply([listed], profile: appState.activeProfile, dashboardID: appState.activeDashboardID) { _ in false }
            XCTAssertFalse(appState.needsYou.cardsHermesDrew.contains("conduit-push-batch"), label)

            await appState.respondToClarify(requestId: "req-batch", questionId: "environment", answer: "staging")

            XCTAssertTrue(sawSubmitting, "The send in flight owns the card while it is on its way (\(label))")
            XCTAssertTrue(appState.needsYou.cardsHermesDrew.contains("conduit-push-batch"),
                          "The settle left for the last send keeps the row's copy out (\(label))")
            appState.showWaitingQuestionCards()
            XCTAssertEqual(appState.messages.compactMap(\.clarify?.requestId), ["req-batch"], "nor is it drawn after (\(label))")
            let settled = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-batch"))
            XCTAssertTrue(settled.isExpired, label)
            XCTAssertEqual(settled.questions.map(\.status), [.expired, .expired, .expired], label)
            XCTAssertEqual(settled.error, AppLocalization.string("These questions were answered elsewhere."), label)
            XCTAssertTrue(appState.resolvedInFlightClarifyRequests.isEmpty, "The record ends with the request's last send (\(label))")
            XCTAssertTrue(appState.clarifySettlesOnLastSend.isEmpty, label)
            XCTAssertTrue(appState.liveClarifySubmissions.isEmpty, label)
        }
    }

    func testResolvedThenAFailedSendKeepsTheAnswerHermesTookFromASiblingSend() async throws {
        // #3144's review: two answers on their way, `resolved` lands, the
        // first send fails and the second is then accepted. The card waits
        // for the last send: the accepted answer stays, the rest read as
        // answered elsewhere.
        final class Gate {
            var entered = false
            var continuation: CheckedContinuation<Void, Never>?
            func release() {
                continuation?.resume()
                continuation = nil
            }
        }
        let gate = Gate()
        // A failed assert before the release still lets the second send
        // finish (#3146's review).
        defer { gate.release() }
        let appState = try await makeClarifySendState { appState, requestId, questionId in
            if questionId == "tests" {
                gate.entered = true
                await withCheckedContinuation { gate.continuation = $0 }
                return .accepted(remaining: nil)
            }
            self.reportResolved(appState, requestId)
            throw RpcError(code: 5000, message: "internal error")
        }
        let second = Task { @MainActor in
            await appState.respondToClarify(requestId: "req-batch", questionId: "tests", answer: "unit")
        }
        for _ in 0..<500 where gate.continuation == nil { await Task.yield() }
        XCTAssertTrue(gate.entered, "The second answer must be on its way")

        await appState.respondToClarify(requestId: "req-batch", questionId: "environment", answer: "staging")

        let waiting = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-batch"))
        XCTAssertFalse(waiting.isExpired, "A send still on its way keeps the card open")
        XCTAssertEqual(waiting.questions.map(\.status), [.submitting, .submitting, .pending])

        gate.release()
        await second.value

        let settled = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-batch"))
        XCTAssertTrue(settled.isExpired)
        XCTAssertEqual(settled.questions.map(\.status), [.expired, .answered, .expired])
        XCTAssertEqual(settled.questions[1].answer, ClarifyQuestion.multiSelectAnswer(["unit"]), "The answer Hermes took stays")
        XCTAssertEqual(settled.error, AppLocalization.string("These questions were answered elsewhere."))
        XCTAssertTrue(appState.clarifySettlesOnLastSend.isEmpty)
        XCTAssertTrue(appState.liveClarifySubmissions.isEmpty)
    }

    func testResolvedThenAFencedSendSettlesOnlyItsOwnDashboardAndProfilesCard() async throws {
        // #3144's review: a send fenced off after `resolved`. A reconnect of
        // the same dashboard and profile settles its card as answered
        // elsewhere; a switch to another profile leaves that profile's card
        // with the same request id alone.
        let reconnected = try await makeClarifySendState { appState, requestId, _ in
            self.reportResolved(appState, requestId)
            _ = try await self.installConnectedClient(appState, socket: ClarifyFakeSocket(), transport: ClarifyFakeTransport())
            throw RpcError(code: 5000, message: "internal error")
        }
        await reconnected.respondToClarify(requestId: "req-batch", questionId: "environment", answer: "staging")
        let settled = try XCTUnwrap(clarifyCard(in: reconnected, requestId: "req-batch"))
        XCTAssertEqual(settled.questions.map(\.status), [.expired, .expired, .expired])
        XCTAssertEqual(settled.error, AppLocalization.string("These questions were answered elsewhere."))
        XCTAssertTrue(reconnected.clarifySettlesOnLastSend.isEmpty)

        let switched = try await makeClarifySendState { appState, requestId, _ in
            self.reportResolved(appState, requestId)
            appState.activeProfile = "other"
            appState.messages = [
                ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "1", clarify: self.makeBatchActivity())
            ]
            throw RpcError(code: 5000, message: "internal error")
        }
        await switched.respondToClarify(requestId: "req-batch", questionId: "environment", answer: "staging")
        let untouched = try XCTUnwrap(clarifyCard(in: switched, requestId: "req-batch"))
        XCTAssertFalse(untouched.isExpired, "Another profile's card with the same id is not this send's")
        XCTAssertEqual(untouched.questions.map(\.status), [.pending, .pending, .pending])
        XCTAssertNil(untouched.error)
        XCTAssertTrue(switched.clarifySettlesOnLastSend.isEmpty)
    }

    /// desktop#2586: a card belongs to its dashboard and profile. While an
    /// answer of one is on its way, another dashboard's or profile's card
    /// with the same request id takes Hermes' word as if nothing were being
    /// sent, and is left alone when that answer settles; the first card
    /// still counts as being sent, for whoever goes back to it.
    func testAnAnswerOnItsWaySaysNothingAboutAnotherDashboardsOrProfilesCard() async throws {
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        addTeardownBlock { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }
        let mac = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://127.0.0.1:1")
        let vps = SavedDashboard(id: UUID(), label: "VPS", normalizedURL: "https://127.0.0.2:1")
        let moves: [(name: String, go: (AppState) -> Void, back: (AppState) -> Void)] = [
            ("another dashboard",
             { $0.savedDashboardRegistry = SavedDashboardRegistry(activeDashboardID: vps.id, dashboards: [mac, vps]) },
             { $0.savedDashboardRegistry = SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps]) }),
            ("another profile", { $0.activeProfile = "other" }, { $0.activeProfile = "default" })
        ]
        for move in moves {
            var sending = makeBatchActivity()
            sending.questions[0].status = .submitting
            let card = ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "1", clarify: sending)
            var elsewhere: [ClarifyQuestion.Status]?, home: [ClarifyQuestion.Status]?
            let appState = try await makeClarifySendState { appState, _, _ in
                move.go(appState)
                appState.messages = [card]
                appState.applyClarifyActivity(self.makeBatchActivity(), source: .authoritativeSnapshot)
                elsewhere = self.clarifyCard(in: appState, requestId: "req-batch")?.questions.map(\.status)
                move.back(appState)
                appState.messages = [card]
                appState.applyClarifyActivity(self.makeBatchActivity(), source: .authoritativeSnapshot)
                home = self.clarifyCard(in: appState, requestId: "req-batch")?.questions.map(\.status)
                // The answer settles while the other card is on screen, its
                // own first question being sent.
                move.go(appState)
                appState.messages = [card]
                appState.liveClarifySubmissions[appState.clarifySendKey("req-batch")] = 1
                appState.client = nil
                return .accepted(remaining: ["tests", "notes"])
            }
            move.back(appState)

            await appState.respondToClarify(requestId: "req-batch", questionId: "environment", answer: "staging")

            XCTAssertEqual(elsewhere, [.pending, .pending, .pending], move.name)
            XCTAssertEqual(home, [.submitting, .pending, .pending], move.name)
            XCTAssertEqual(clarifyCard(in: appState, requestId: "req-batch")?.questions.map(\.status), [.submitting, .pending, .pending],
                           "\(move.name): its card waits for its own answer")
            XCTAssertEqual(appState.liveClarifySubmissions, [appState.clarifySendKey("req-batch"): 1], move.name)
            XCTAssertTrue(appState.staleClarifyQuestionIds.isEmpty, move.name)
        }
    }

    func testResolvedOnAPartlyAnsweredBatchSaysTheRestWereAnsweredElsewhere() throws {
        // Issue 3131: one question answered here, the rest pending. Hermes'
        // `resolved` means another surface took the rest.
        let (appState, _) = makeAppState()
        var activity = makeBatchActivity()
        activity.questions[0].status = .answered
        activity.questions[0].answer = "staging"
        appState.messages = [
            ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "1", clarify: activity)
        ]

        appState.handleStreamEvent(.clarifyExpire(sessionId: "stored-a", requestId: "req-batch", reason: "resolved"))

        let settled = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-batch"))
        XCTAssertEqual(settled.questions.map(\.status), [.answered, .expired, .expired])
        XCTAssertEqual(settled.questions[0].answer, "staging", "This device's answer stays")
        XCTAssertEqual(settled.error, AppLocalization.string("These questions were answered elsewhere."))
    }

    // MARK: - Approval withdrawal (request.cancel)

    private func approvalCard(_ appState: AppState, _ requestId: String) -> ApprovalActivity? {
        appState.messages.last(where: { $0.approval?.requestId == requestId })?.approval
    }

    private func pendingApprovalMessage(_ requestId: String, status: ApprovalActivity.Status = .pending) -> ChatMessage {
        ChatMessage(
            id: "approval-\(requestId)", role: .approval, content: "d", timestamp: "1",
            approval: ApprovalActivity(
                sessionId: "stored-a", requestId: requestId, command: "rm -rf scratch", description: "d",
                allowPermanent: true, smartDenied: false, status: status
            )
        )
    }

    func testApprovalWithdrawnByTimeoutExpiresThePendingCard() throws {
        let (appState, _) = makeAppState()
        appState.messages = [pendingApprovalMessage("queue-1"), pendingApprovalMessage("queue-2")]

        appState.handleStreamEvent(.approvalWithdrawn(sessionId: "stored-a", requestId: "queue-1", reason: "timeout"))

        let expired = try XCTUnwrap(approvalCard(appState, "queue-1"))
        XCTAssertEqual(expired.status, .expired, "A withdrawn approval must stop offering Run / Reject")
        XCTAssertEqual(expired.error, AppLocalization.string("This approval is no longer active — Hermes timed it out and continued."))
        XCTAssertEqual(approvalCard(appState, "queue-2")?.status, .pending, "Only the withdrawn request changes")
    }

    func testApprovalResolvedElsewhereSaysSo() throws {
        let (appState, _) = makeAppState()
        appState.messages = [pendingApprovalMessage("queue-1")]

        appState.handleStreamEvent(.approvalWithdrawn(sessionId: "stored-a", requestId: "queue-1", reason: "resolved"))

        let settled = try XCTUnwrap(approvalCard(appState, "queue-1"))
        XCTAssertEqual(settled.status, .expired)
        XCTAssertEqual(settled.error, AppLocalization.string("This approval was answered elsewhere."))
    }

    func testApprovalWithdrawalLeavesThisDevicesInFlightAnswerAlone() throws {
        let (appState, _) = makeAppState()
        appState.messages = [pendingApprovalMessage("queue-1", status: .submitting)]

        // The gateway settles the request as soon as this device's own
        // approval.respond resolves the queue — possibly before the RPC reply.
        appState.handleStreamEvent(.approvalWithdrawn(sessionId: "stored-a", requestId: "queue-1", reason: "resolved"))

        XCTAssertEqual(approvalCard(appState, "queue-1")?.status, .submitting)
        XCTAssertNil(approvalCard(appState, "queue-1")?.error)
    }

    // MARK: - Masked input prompts

    private func inputPromptMessage(status: InputPromptActivity.Status) throws -> ChatMessage {
        var prompt = try XCTUnwrap(InputPromptActivity.from(
            requestId: "srq-sudo00000001", method: "sudo",
            params: ["session_id": .string("stored-a"), "command": .string("sudo ls")]
        ))
        prompt.status = status
        return ChatMessage(id: "input-prompt-srq-sudo00000001", role: .inputPrompt, content: prompt.title,
                           timestamp: "1", inputPrompt: prompt)
    }

    func testInputPromptFromAnotherProfileNeverSends() async throws {
        let (appState, _) = makeAppState()
        let socket = ClarifyFakeSocket()
        _ = try await installConnectedClient(appState, socket: socket, transport: ClarifyFakeTransport())
        var message = try inputPromptMessage(status: .pending)
        message.inputPrompt?.profile = appState.activeProfile + "-before-switch"
        appState.messages = [message]
        let sentBefore = socket.sentTexts.count

        await appState.respondToInputPrompt(messageId: message.id, value: "hunter2")

        XCTAssertEqual(appState.messages.first?.inputPrompt?.status, .expired)
        XCTAssertEqual(socket.sentTexts.count, sentBefore, "A card shown before a profile switch never sends its answer")
    }

    func testPendingInputPromptCountsAsAPendingDecision() throws {
        XCTAssertTrue(AppState.hasPendingDecision(in: [try inputPromptMessage(status: .pending)]),
                      "An answerable sudo card keeps an omitted `running` reading as active")
        XCTAssertTrue(AppState.hasPendingDecision(in: [try inputPromptMessage(status: .submitting)]))
        XCTAssertFalse(AppState.hasPendingDecision(in: [try inputPromptMessage(status: .submitted)]))
        XCTAssertFalse(AppState.hasPendingDecision(in: [try inputPromptMessage(status: .expired)]))
    }

    func testInputPromptWithdrawnMidSendSettlesAsWithdrawnNotSent() async throws {
        for sendFails in [false, true] {
            let (appState, _) = makeAppState()
            let socket = ClarifyFakeSocket()
            _ = try await installConnectedClient(appState, socket: socket, transport: ClarifyFakeTransport())
            socket.holdSendCompletion = true
            let message = try inputPromptMessage(status: .pending)
            appState.messages = [message]

            let answer = Task { @MainActor in
                await appState.respondToInputPrompt(messageId: message.id, value: "hunter2")
            }
            for _ in 0..<500 where socket.heldSendCount == 0 { await Task.yield() }
            XCTAssertEqual(socket.heldSendCount, 1, "The reply frame must be in flight")
            XCTAssertEqual(appState.messages.first?.inputPrompt?.status, .submitting)

            appState.handleStreamEvent(.inputPromptExpire(sessionId: "stored-a", requestId: "srq-sudo00000001", reason: "timeout"))
            XCTAssertEqual(appState.messages.first?.inputPrompt?.status, .submitting,
                           "The in-flight send owns the card until it completes")

            socket.releaseSends(error: sendFails ? URLError(.networkConnectionLost) : nil)
            await answer.value

            let settled = try XCTUnwrap(appState.messages.first?.inputPrompt)
            XCTAssertEqual(settled.status, .expired,
                           "A withdrawn request never reads as Sent (or as a retryable error) — sendFails=\(sendFails)")
            XCTAssertEqual(settled.error, AppLocalization.string("This request is no longer active — Hermes stopped waiting and continued."))
        }
    }

    private func openInputPromptSnapshot() -> SessionRuntimeSnapshot {
        SessionRuntimeSnapshot(object: [
            "open_requests": .array([.object([
                "id": .string("srq-sudo00000001"),
                "method": .string("sudo"),
                "params": .object(["session_id": .string("stored-a"), "command": .string("sudo ls")])
            ])])
        ])
    }

    /// Starts an answer, parks its send, connects a replacement client so
    /// the completion fails the ownership fence, then releases the send.
    /// Returns the replacement's socket.
    @discardableResult
    private func fenceOffInputPromptAnswer(_ appState: AppState) async throws -> ClarifyFakeSocket {
        let socket = ClarifyFakeSocket()
        _ = try await installConnectedClient(appState, socket: socket, transport: ClarifyFakeTransport())
        socket.holdSendCompletion = true
        let message = try inputPromptMessage(status: .pending)
        appState.messages = [message]

        let answer = Task { @MainActor in
            await appState.respondToInputPrompt(messageId: message.id, value: "hunter2")
        }
        for _ in 0..<500 where socket.heldSendCount == 0 { await Task.yield() }
        XCTAssertEqual(socket.heldSendCount, 1, "The reply frame must be in flight")

        let replacement = ClarifyFakeSocket()
        _ = try await installConnectedClient(appState, socket: replacement, transport: ClarifyFakeTransport())
        socket.releaseSends(error: nil)
        await answer.value
        XCTAssertEqual(appState.messages.first?.inputPrompt?.status, .submitting,
                       "A fenced-off completion leaves the card for the replacement client")
        return replacement
    }

    func testAuthoritativeReplayReArmsInputPromptWhoseAnswerWasFencedOff() async throws {
        let (appState, _) = makeAppState()
        let replacement = try await fenceOffInputPromptAnswer(appState)

        appState.handleStreamEvent(.sessionInfo(sessionId: "stored-a", snapshot: openInputPromptSnapshot()))

        let card = try XCTUnwrap(appState.messages.first?.inputPrompt)
        XCTAssertEqual(appState.messages.count, 1)
        XCTAssertEqual(card.status, .pending,
                       "The gateway still waits on this request and no send owns the card: it must be answerable again")
        XCTAssertTrue(card.isAnswerable)

        await appState.respondToInputPrompt(messageId: "input-prompt-srq-sudo00000001", value: "hunter2")
        XCTAssertEqual(appState.messages.first?.inputPrompt?.status, .submitted,
                       "The re-armed card answers through the client that owns it now")
        XCTAssertTrue(replacement.sentTexts.contains { $0.contains("srq-sudo00000001") })
    }

    /// A request withdrawn while this device's answer was in flight, whose
    /// completion then fails the ownership fence: no open-request replay
    /// will ever re-arm it, so the card settles as withdrawn instead of
    /// staying `.submitting`.
    func testInputPromptWithdrawnMidSendSettlesEvenWhenItsCompletionIsFencedOff() async throws {
        let (appState, _) = makeAppState()
        let socket = ClarifyFakeSocket()
        _ = try await installConnectedClient(appState, socket: socket, transport: ClarifyFakeTransport())
        socket.holdSendCompletion = true
        let message = try inputPromptMessage(status: .pending)
        appState.messages = [message]

        let answer = Task { @MainActor in
            await appState.respondToInputPrompt(messageId: message.id, value: "hunter2")
        }
        for _ in 0..<500 where socket.heldSendCount == 0 { await Task.yield() }
        XCTAssertEqual(socket.heldSendCount, 1, "The reply frame must be in flight")
        appState.handleStreamEvent(.inputPromptExpire(sessionId: "stored-a", requestId: "srq-sudo00000001", reason: "timeout"))

        _ = try await installConnectedClient(appState, socket: ClarifyFakeSocket(), transport: ClarifyFakeTransport())
        socket.releaseSends(error: nil)
        await answer.value

        let settled = try XCTUnwrap(appState.messages.first?.inputPrompt)
        XCTAssertEqual(settled.status, .expired, "A withdrawn request must not stay `.submitting` with no send to settle it")
        XCTAssertEqual(settled.error, AppLocalization.string("This request is no longer active — Hermes stopped waiting and continued."))
        XCTAssertFalse(AppState.hasPendingDecision(in: appState.messages))
    }

    /// A withdrawal that arrives after a fenced-off completion settles the
    /// card at once: no send is left to report it.
    func testInputPromptWithdrawnAfterItsAnswerWasFencedOffSettles() async throws {
        let (appState, _) = makeAppState()
        try await fenceOffInputPromptAnswer(appState)

        appState.handleStreamEvent(.inputPromptExpire(sessionId: "stored-a", requestId: "srq-sudo00000001", reason: "resolved"))

        let settled = try XCTUnwrap(appState.messages.first?.inputPrompt)
        XCTAssertEqual(settled.status, .expired)
        XCTAssertEqual(settled.error, AppLocalization.string("This request was answered elsewhere."))
    }

    func testStreamRedeliveryLeavesFencedOffInputPromptAlone() async throws {
        let (appState, _) = makeAppState()
        try await fenceOffInputPromptAnswer(appState)
        let replay = try XCTUnwrap(try inputPromptMessage(status: .pending).inputPrompt)

        appState.handleStreamEvent(.inputPrompt(sessionId: "stored-a", activity: replay))

        XCTAssertEqual(appState.messages.first?.inputPrompt?.status, .submitting,
                       "A one-shot re-delivery is not the gateway's current truth")
    }

    func testAuthoritativeReplayLeavesALiveInputPromptAnswerAlone() async throws {
        let (appState, _) = makeAppState()
        let socket = ClarifyFakeSocket()
        _ = try await installConnectedClient(appState, socket: socket, transport: ClarifyFakeTransport())
        socket.holdSendCompletion = true
        let message = try inputPromptMessage(status: .pending)
        appState.messages = [message]

        let answer = Task { @MainActor in
            await appState.respondToInputPrompt(messageId: message.id, value: "hunter2")
        }
        for _ in 0..<500 where socket.heldSendCount == 0 { await Task.yield() }
        XCTAssertEqual(socket.heldSendCount, 1, "The reply frame must be in flight")

        appState.handleStreamEvent(.sessionInfo(sessionId: "stored-a", snapshot: openInputPromptSnapshot()))
        XCTAssertEqual(appState.messages.first?.inputPrompt?.status, .submitting,
                       "The in-flight send owns the card until it completes")

        socket.releaseSends(error: nil)
        await answer.value
        XCTAssertEqual(appState.messages.first?.inputPrompt?.status, .submitted)
    }

    func testRebuiltInputPromptStaysSubmittingWhileItsAnswerIsInFlight() async throws {
        let (appState, _) = makeAppState()
        let socket = ClarifyFakeSocket()
        _ = try await installConnectedClient(appState, socket: socket, transport: ClarifyFakeTransport())
        socket.holdSendCompletion = true
        let message = try inputPromptMessage(status: .pending)
        appState.messages = [message]

        let answer = Task { @MainActor in
            await appState.respondToInputPrompt(messageId: message.id, value: "hunter2")
        }
        for _ in 0..<500 where socket.heldSendCount == 0 { await Task.yield() }
        XCTAssertEqual(socket.heldSendCount, 1, "The reply frame must be in flight")

        // A resume rebuild drops live-only input cards, then re-adds the
        // gateway's open requests.
        appState.messages = []
        appState.handleStreamEvent(.sessionInfo(sessionId: "stored-a", snapshot: openInputPromptSnapshot()))
        XCTAssertEqual(appState.messages.first?.inputPrompt?.status, .submitting,
                       "A request whose answer is in flight must not be answerable twice")

        socket.releaseSends(error: nil)
        await answer.value
        XCTAssertEqual(appState.messages.first?.inputPrompt?.status, .submitted)
    }

    func testMixedExpiredPendingClarifyStillAwaitsUserInputForHaptics() throws {
        let (appState, _) = makeAppState()
        var batch = makeBatchActivity()
        batch.questions[0].status = .expired
        batch.questions[2].status = .answered
        let activeMessage = ChatMessage(
            id: "clarify-req-batch",
            role: .clarify,
            content: "batch",
            timestamp: "1",
            clarify: batch
        )
        appState.messages = [activeMessage]
        XCTAssertTrue(appState.responseAwaitsUserInputForTesting,
                      "An answerable question must keep haptic completion suppressed despite an expired sibling")

        batch.isExpired = true
        appState.messages = [
            ChatMessage(
                id: "clarify-req-batch",
                role: .clarify,
                content: "batch",
                timestamp: "1",
                clarify: batch
            )
        ]
        XCTAssertFalse(appState.responseAwaitsUserInputForTesting,
                       "Request-level expiry makes every sibling inactive")
    }

    func testRetryableInputPromptStillAwaitsUserInput() throws {
        let (appState, _) = makeAppState()
        appState.messages = [try inputPromptMessage(status: .error)]
        XCTAssertTrue(appState.responseAwaitsUserInputForTesting,
                      "A failed send the user can retry is still a card waiting on them")
    }

    func testInputPromptCancelExpiresOnlyAnAnswerableCard() throws {
        let (appState, _) = makeAppState()
        appState.messages = [try inputPromptMessage(status: .pending)]
        appState.handleStreamEvent(.inputPromptExpire(sessionId: "stored-a", requestId: "srq-sudo00000001", reason: "interrupted"))
        XCTAssertEqual(appState.messages.first?.inputPrompt?.status, .expired)
        XCTAssertEqual(
            appState.messages.first?.inputPrompt?.error, AppLocalization.string("This request is no longer active."),
            "An interrupt must not claim Hermes carried on without the value"
        )

        appState.messages = [try inputPromptMessage(status: .pending)]
        appState.handleStreamEvent(.inputPromptExpire(sessionId: "stored-a", requestId: "srq-sudo00000001", reason: "resolved"))
        XCTAssertEqual(appState.messages.first?.inputPrompt?.error, AppLocalization.string("This request was answered elsewhere."))

        // A `.submitting` card with no send of this device behind it (its
        // send was fenced off) has nothing left to settle it: the
        // withdrawal does. An answer actually in flight still owns the
        // card (testInputPromptWithdrawnMidSendSettlesAsWithdrawnNotSent).
        appState.messages = [try inputPromptMessage(status: .submitting)]
        appState.handleStreamEvent(.inputPromptExpire(sessionId: "stored-a", requestId: "srq-sudo00000001"))
        XCTAssertEqual(appState.messages.first?.inputPrompt?.status, .expired)
    }

    // MARK: - Duplicate / replay identity

    func testLegacyScalarCardAnswersAtRequestLevelWithoutQuestionID() async throws {
        // A legacy scalar card's question id is minted locally ("q0"); the
        // wire frame must keep the legacy request-level shape the gateway
        // has always accepted, never a question_id the server cannot know.
        let (appState, _) = makeAppState()
        appState.messages = [
            ChatMessage(
                id: "clarify-req-legacy",
                role: .clarify,
                content: "Pick",
                timestamp: "1",
                clarify: ClarifyActivity(
                    requestId: "req-legacy",
                    question: "Pick",
                    choices: [ClarifyChoice(label: "a", value: "a")]
                )
            )
        ]
        let transport = ClarifyFakeTransport()
        let socket = ClarifyFakeSocket()
        try await installConnectedClient(appState, socket: socket, transport: transport)

        let request = try await respond(
            appState: appState,
            socket: socket,
            requestId: "req-legacy",
            questionId: "q0",
            answer: "a",
            result: ["status": "ok"]
        )

        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["request_id"] as? String, "req-legacy")
        XCTAssertNil(params["question_id"], "A synthetic qid must never ride the wire")
        let settled = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-legacy"))
        XCTAssertEqual(settled.questions[0].status, .answered)
        XCTAssertEqual(settled.status, .answered)
    }

    func testGatewayBatchQIDAlwaysRidesTheWireEvenWhenQ0() async throws {
        // A REAL gateway batch can mint "q0" as its first qid — the synthetic
        // marker, not the id value, decides the wire shape.
        let (appState, _) = makeAppState()
        var activity = ClarifyActivity(
            requestId: "req-real",
            questions: [ClarifyQuestion(id: "q0", question: "Real?", choices: [ClarifyChoice(label: "x", value: "x")])]
        )
        activity.questions[0].isSyntheticID = false
        appState.messages = [
            ChatMessage(id: "clarify-req-real", role: .clarify, content: "real", timestamp: "1", clarify: activity)
        ]
        let transport = ClarifyFakeTransport()
        let socket = ClarifyFakeSocket()
        try await installConnectedClient(appState, socket: socket, transport: transport)

        let request = try await respond(
            appState: appState,
            socket: socket,
            requestId: "req-real",
            questionId: "q0",
            answer: "x",
            result: ["status": "ok", "remaining": []]
        )

        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["question_id"] as? String, "q0", "A gateway-minted qid is addressed per question")
    }

    func testAcceptedOutcomeSettlesSiblingsTheGatewayNoLongerLists() async throws {
        // `remaining` is the gateway's authority on what is still open. A
        // sibling it no longer lists was locked by another surface; settle it
        // without claiming this device's answer text.
        let (appState, _) = makeAppState()
        appState.messages = [
            ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "1", clarify: makeBatchActivity())
        ]
        let transport = ClarifyFakeTransport()
        let socket = ClarifyFakeSocket()
        try await installConnectedClient(appState, socket: socket, transport: transport)

        try await respond(
            appState: appState,
            socket: socket,
            requestId: "req-batch",
            questionId: "environment",
            answer: "staging",
            result: ["status": "ok", "remaining": ["notes"]]
        )

        let settled = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-batch"))
        XCTAssertEqual(settled.questions[0].status, .answered)
        XCTAssertEqual(settled.questions[0].answer, "staging")
        XCTAssertEqual(settled.questions[1].status, .answered, "Absent from remaining ⇒ locked elsewhere")
        XCTAssertNil(settled.questions[1].answer, "The locked-elsewhere row must not display this device's answer text")
        XCTAssertEqual(settled.questions[2].status, .pending, "Still listed in remaining ⇒ stays answerable")
    }

    func testAcceptedAnswerLandsOnHermesCardWhenACopyAboveItGoes() async throws {
        // notifier#965: Hermes taking the answer takes away the plugin's copy
        // of the question (here one whose relay answer failed) sitting above
        // Hermes' card; the answer still lands on Hermes' card, and the row
        // below it is untouched.
        let (appState, _) = makeAppState()
        var copy = makeBatchActivity(requestId: "conduit-push-copy")
        copy.questions[0].status = .error
        copy.questions[0].error = "Couldn't send"
        appState.messages = [
            ChatMessage(id: "clarify-conduit-push-copy", role: .clarify, content: "copy", timestamp: "1", clarify: copy),
            ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "2", clarify: makeBatchActivity()),
            ChatMessage(id: "after", role: .assistant, content: "after", timestamp: "3")
        ]
        let transport = ClarifyFakeTransport()
        let socket = ClarifyFakeSocket()
        try await installConnectedClient(appState, socket: socket, transport: transport)

        try await respond(
            appState: appState,
            socket: socket,
            requestId: "req-batch",
            questionId: "environment",
            answer: "staging",
            result: ["status": "ok", "remaining": ["tests", "notes"]]
        )

        XCTAssertEqual(appState.messages.map(\.id), ["clarify-req-batch", "after"])
        let settled = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-batch"))
        XCTAssertEqual(settled.questions[0].status, .answered)
        XCTAssertEqual(settled.questions[0].answer, "staging")
        XCTAssertNil(appState.messages[1].clarify)
    }

    func testAnswerTakenElsewhereStillTakesTheCopyAway() async throws {
        // notifier#965 leftover: another surface answered Hermes' card
        // first. The card no longer holds the question, so its plugin copy
        // goes too, rather than come in beside the settled card. A turn that
        // ended does the same, and says the questions are no longer active
        // (issue 2942).
        let cases: [(HermesClient.ClarifyResponseOutcome, String)] = [
            (.answeredElsewhere, AppLocalization.string("These questions were answered elsewhere.")),
            (.ended, AppLocalization.string("These questions are no longer active.")),
        ]
        for (outcome, notice) in cases {
            var operations = ChatResumeLifecycleOperations.live
            operations.respondToClarification = { _, _, _, _, _, _ in outcome }
            let defaults = makeScratchDefaults("ClarifyBatchStateTests")
            let appState = AppState(
                defaults: defaults,
                loadSavedConnection: false,
                clearSessionPresentationCache: {},
                chatResumeLifecycleOperations: operations,
                sessionPresentationCache: SessionPresentationCache(defaults: defaults)
            )
            var copy = makeBatchActivity(requestId: "conduit-push-copy")
            copy.questions[0].status = .error
            appState.messages = [
                ChatMessage(id: "clarify-conduit-push-copy", role: .clarify, content: "copy", timestamp: "1", clarify: copy),
                ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "2", clarify: makeBatchActivity())
            ]
            try await installConnectedClient(appState, socket: ClarifyFakeSocket(), transport: ClarifyFakeTransport())

            await appState.respondToClarify(requestId: "req-batch", questionId: "environment", answer: "staging")

            XCTAssertEqual(appState.messages.map(\.id), ["clarify-req-batch"], "\(outcome): the copy goes")
            let settled = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-batch"))
            XCTAssertTrue(settled.isExpired)
            XCTAssertEqual(settled.error, notice)
        }
    }

    func testAcceptedOutcomeCannotResurrectAnExpiredRequest() async throws {
        // Expire lands while the respond RPC is in flight (reconnect race);
        // the accepted response that arrives afterwards must not flip the
        // expired card back to answered.
        let (appState, _) = makeAppState()
        appState.messages = [
            ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "1", clarify: makeBatchActivity())
        ]
        let transport = ClarifyFakeTransport()
        let socket = ClarifyFakeSocket()
        try await installConnectedClient(appState, socket: socket, transport: transport)

        let sent = ClarifyGate()
        socket.onSend = { sent.signal() }
        let task = Task {
            await appState.respondToClarify(
                requestId: "req-batch",
                questionId: "environment",
                answer: "staging"
            )
        }
        try await sent.wait("the clarify.respond request to be sent")
        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
        let id = try XCTUnwrap(request["id"] as? Int)

        // Expire arrives before the RPC response.
        appState.handleStreamEvent(.clarifyExpire(sessionId: "stored-a", requestId: "req-batch"))

        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "result": ["status": "ok", "remaining": []]
        ]
        socket.deliver(String(decoding: try JSONSerialization.data(withJSONObject: response), as: UTF8.self))
        _ = await task.value

        let settled = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-batch"))
        XCTAssertEqual(settled.status, .expired, "A late accepted outcome cannot make an expired request read as answered")
        XCTAssertTrue(settled.isExpired)
    }

    func testReplayAfterExpireKeepsQuestionsExpired() throws {
        let (appState, _) = makeAppState()
        appState.messages = [
            ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "1", clarify: makeBatchActivity())
        ]
        appState.handleStreamEvent(.clarifyExpire(sessionId: "stored-a", requestId: "req-batch"))
        appState.handleStreamEvent(.clarify(sessionId: "stored-a", activity: makeBatchActivity()))

        let settled = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-batch"))
        XCTAssertEqual(settled.status, .expired, "A replayed one-shot event must not re-arm an expired card")
        XCTAssertEqual(settled.questions[0].status, .expired)
        XCTAssertEqual(settled.questions[2].status, .expired)
        XCTAssertFalse(
            (settled.error ?? "").isEmpty,
            "The user-facing expiry explanation must survive the replay merge"
        )
    }

    func testAcceptedOutcomeWithOmittedRemainingSettlesOnlyTheSubmittedQuestion() async throws {
        // An omitted remaining field carries no sibling information: only
        // the question we submitted may be marked accepted.
        let (appState, _) = makeAppState()
        appState.messages = [
            ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "1", clarify: makeBatchActivity())
        ]
        let transport = ClarifyFakeTransport()
        let socket = ClarifyFakeSocket()
        try await installConnectedClient(appState, socket: socket, transport: transport)

        try await respond(
            appState: appState,
            socket: socket,
            requestId: "req-batch",
            questionId: "environment",
            answer: "staging",
            result: ["status": "ok"]
        )

        let settled = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-batch"))
        XCTAssertEqual(settled.questions[0].status, .answered)
        XCTAssertEqual(settled.questions[0].answer, "staging")
        XCTAssertEqual(settled.questions[1].status, .pending, "Omitted remaining must not infer siblings were answered elsewhere")
        XCTAssertEqual(settled.questions[2].status, .pending)
        XCTAssertEqual(settled.status, .pending)
    }

    func testLegacyScalarWirePayloadAnswersAtRequestLevelEndToEnd() async throws {
        // Integration path: raw legacy clarify payload → MessageNormalizer →
        // AppState card → respondToClarify → captured JSON-RPC frame. The
        // locally synthesized qid must never appear as question_id on the
        // wire — provenance (isSyntheticID), not the id string, decides.
        let (appState, _) = makeAppState()
        let activity = try XCTUnwrap(MessageNormalizer.clarifyActivity(from: [
            "request_id": .string("req-legacy"),
            "question": .string("Pick one"),
            "choices": .array([.string("a"), .string("b")])
        ]))
        XCTAssertTrue(activity.questions[0].isSyntheticID, "The scalar parser must flag its synthesized id")
        appState.messages = [
            ChatMessage(id: "clarify-req-legacy", role: .clarify, content: activity.displayQuestion, timestamp: "1", clarify: activity)
        ]
        let transport = ClarifyFakeTransport()
        let socket = ClarifyFakeSocket()
        try await installConnectedClient(appState, socket: socket, transport: transport)

        let request = try await respond(
            appState: appState,
            socket: socket,
            requestId: "req-legacy",
            questionId: "q0",
            answer: "a",
            result: ["status": "ok"]
        )

        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertNil(params["question_id"], "A wire-parsed legacy card must keep the request-level respond shape")
        XCTAssertEqual(params["answer"] as? String, "a")
        let settled = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-legacy"))
        XCTAssertEqual(settled.status, .answered)
    }

    func testDuplicateClarifyEventUpdatesInsteadOfDuplicating() async throws {
        let (appState, _) = makeAppState()
        appState.messages = [
            ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "1", clarify: makeBatchActivity())
        ]
        let transport = ClarifyFakeTransport()
        let socket = ClarifyFakeSocket()
        try await installConnectedClient(appState, socket: socket, transport: transport)

        try await respond(
            appState: appState,
            socket: socket,
            requestId: "req-batch",
            questionId: "environment",
            answer: "staging",
            result: ["status": "ok", "remaining": ["tests", "notes"]]
        )

        // A replayed one-shot event (WS replay buffer) carries all questions
        // as pending again. It must not duplicate the card nor unlock the
        // answer the gateway already accepted.
        appState.handleStreamEvent(.clarify(sessionId: "stored-a", activity: makeBatchActivity()))

        let cards = appState.messages.filter { $0.role == .clarify && $0.clarify?.requestId == "req-batch" }
        XCTAssertEqual(cards.count, 1, "Replay data for the same request_id must not create a second card")
        XCTAssertEqual(cards.first?.clarify?.questions[0].status, .answered, "A replayed pending event must not unlock an accepted answer")
        XCTAssertEqual(cards.first?.clarify?.questions[0].answer, "staging")
        XCTAssertEqual(cards.first?.clarify?.questions[1].status, .pending)
    }

    // MARK: - Resume: pending_clarify

    func testResumeRestoresPendingClarifyBatchWithLockedAnswers() throws {
        let (appState, _) = makeAppState()
        let result = SessionResumeResult(
            sessionId: "stored-a",
            messages: [],
            snapshot: SessionRuntimeSnapshot(object: [
                "running": .bool(true),
                "pending_clarify": .object([
                    "request_id": .string("req-batch"),
                    "questions": .array([
                        .object([
                            "qid": .string("environment"),
                            "question": .string("Which environment?"),
                            "choices": .array([.string("staging"), .string("prod")]),
                            "multi_select": .bool(false)
                        ]),
                        .object([
                            "qid": .string("notes"),
                            "question": .string("Any additional notes?"),
                            "choices": .array([])
                        ])
                    ]),
                    "answers": .object(["environment": .string("staging")])
                ])
            ])
        )

        XCTAssertTrue(appState.applyChatResume(result))

        let restored = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-batch"))
        XCTAssertEqual(restored.questions.count, 2)
        XCTAssertEqual(restored.questions[0].status, .answered, "Already locked answers restore as locked")
        XCTAssertEqual(restored.questions[0].answer, "staging")
        XCTAssertEqual(restored.questions[1].status, .pending, "Remaining questions stay answerable")
        XCTAssertEqual(restored.status, .pending)
    }

    func testResumeRestoresEveryOpenClarifyAsAnAnswerableCard() throws {
        let (appState, _) = makeAppState()
        func clarify(_ id: String, _ question: String) -> AnyCodable {
            .object([
                "request_id": .string(id),
                "question": .string(question),
                "choices": .array([.string("a"), .string("b")])
            ])
        }
        let result = SessionResumeResult(
            sessionId: "stored-a",
            messages: [],
            snapshot: SessionRuntimeSnapshot(object: [
                "running": .bool(true),
                "pending_clarify": clarify("srq-first0000001", "First?"),
                "open_clarifies": .array([clarify("srq-second000002", "Second?")])
            ])
        )

        XCTAssertTrue(appState.applyChatResume(result))

        let first = try XCTUnwrap(clarifyCard(in: appState, requestId: "srq-first0000001"))
        let second = try XCTUnwrap(
            clarifyCard(in: appState, requestId: "srq-second000002"),
            "A second open clarify must restore too, not only the oldest"
        )
        XCTAssertEqual(first.status, .pending)
        XCTAssertEqual(second.status, .pending)
        XCTAssertTrue(AppState.hasPendingDecision(in: appState.messages))
    }

    func testSessionInfoSnapshotAlsoRestoresPendingClarify() throws {
        // Some gateway generations carry pending_clarify on session.info
        // snapshots too; wherever it appears it is the same authoritative
        // restore contract.
        let (appState, _) = makeAppState()
        let snapshot = SessionRuntimeSnapshot(object: [
            "running": .bool(true),
            "pending_clarify": .object([
                "request_id": .string("req-info"),
                "questions": .array([
                    .object([
                        "qid": .string("environment"),
                        "question": .string("Which environment?"),
                        "choices": .array([.string("staging")])
                    ])
                ])
            ])
        ])

        appState.handleStreamEvent(.sessionInfo(sessionId: "stored-a", snapshot: snapshot))

        let restored = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-info"))
        XCTAssertEqual(restored.questions[0].status, .pending)
        XCTAssertEqual(restored.status, .pending)
    }

    func testResumeReplayUpdatesAnExistingPendingClarifyCardInPlace() throws {
        // A card answered on this device (persisted via the presentation
        // cache, as it would be in a live session), then a reconnect resume
        // reports the same pending request WITH the locked answer. The
        // snapshot's own answers[qid] — not local memory — is what keeps the
        // question locked across the resume.
        let (appState, cache) = makeAppState()
        var card = makeBatchActivity()
        card.questions[0].status = .answered
        card.questions[0].answer = "staging"
        cache.recordPendingDecision(
            ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "1", clarify: card),
            profile: appState.activeProfile,
            sessionIDs: ["stored-a"]
        )
        let result = SessionResumeResult(
            sessionId: "stored-a",
            messages: [],
            snapshot: SessionRuntimeSnapshot(object: [
                "running": .bool(true),
                "pending_clarify": .object([
                    "request_id": .string("req-batch"),
                    "questions": .array([
                        .object([
                            "qid": .string("environment"),
                            "question": .string("Which environment?"),
                            "choices": .array([.string("staging"), .string("prod")])
                        ]),
                        .object([
                            "qid": .string("notes"),
                            "question": .string("Any additional notes?"),
                            "choices": .array([])
                        ])
                    ]),
                    "answers": .object(["environment": .string("staging")])
                ])
            ])
        )

        XCTAssertTrue(appState.applyChatResume(result))

        let cards = appState.messages.filter { $0.role == .clarify && $0.clarify?.requestId == "req-batch" }
        XCTAssertEqual(cards.count, 1, "A reconnect resume must update, not duplicate, the existing card")
        XCTAssertEqual(cards.first?.clarify?.questions[0].status, .answered)
        XCTAssertEqual(cards.first?.clarify?.questions[0].answer, "staging")
        XCTAssertEqual(cards.first?.clarify?.questions[1].status, .pending)
    }

    // MARK: - Authoritative pending_clarify vs replayed stream events

    func testAuthoritativeSnapshotOverridesCachedSubmittingWhenGatewaySaysAnswered() throws {
        // Local q0 = submitting (RPC outcome unknown, previous process), and
        // the gateway's pending_clarify reports answers[q0] locked. The
        // server wins: q0 restores answered, not stuck on "Locking your
        // answer…".
        let (appState, cache) = makeAppState()
        var card = makeBatchActivity()
        card.questions[0].status = .submitting
        card.questions[0].answer = "staging"
        cache.recordPendingDecision(
            ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "1", clarify: card),
            profile: appState.activeProfile,
            sessionIDs: ["stored-a"]
        )
        let result = SessionResumeResult(
            sessionId: "stored-a",
            messages: [],
            snapshot: SessionRuntimeSnapshot(object: [
                "running": .bool(true),
                "pending_clarify": .object([
                    "request_id": .string("req-batch"),
                    "questions": .array([
                        .object([
                            "qid": .string("environment"),
                            "question": .string("Which environment?"),
                            "choices": .array([.string("staging"), .string("prod")])
                        ])
                    ]),
                    "answers": .object(["environment": .string("staging")])
                ])
            ])
        )

        XCTAssertTrue(appState.applyChatResume(result))

        let restored = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-batch"))
        XCTAssertEqual(restored.questions[0].status, .answered, "The gateway's locked answer outranks local .submitting")
        XCTAssertEqual(restored.questions[0].answer, "staging")
    }

    func testAuthoritativeSnapshotOverridesCachedSubmittingWhenGatewaySaysPending() throws {
        // Local q0 = submitting, but the gateway reports the question still
        // open (the answer never landed). The snapshot must reopen it —
        // never leave it spinning forever.
        let (appState, cache) = makeAppState()
        var card = makeBatchActivity()
        card.questions[0].status = .submitting
        card.questions[0].answer = ClarifyQuestion.multiSelectAnswer(["unit"])
        cache.recordPendingDecision(
            ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "1", clarify: card),
            profile: appState.activeProfile,
            sessionIDs: ["stored-a"]
        )
        let result = SessionResumeResult(
            sessionId: "stored-a",
            messages: [],
            snapshot: SessionRuntimeSnapshot(object: [
                "running": .bool(true),
                "pending_clarify": .object([
                    "request_id": .string("req-batch"),
                    "questions": .array([
                        .object([
                            "qid": .string("environment"),
                            "question": .string("Which environment?"),
                            "choices": .array([.string("staging"), .string("prod")])
                        ])
                    ])
                ])
            ])
        )

        XCTAssertTrue(appState.applyChatResume(result))

        let restored = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-batch"))
        XCTAssertEqual(restored.questions[0].status, .pending, "The gateway's open question must not stay stuck submitting")
        XCTAssertNil(restored.questions[0].answer)
    }

    func testReplayedOneShotEventStillPreservesLocalAnsweredState() throws {
        // The STREAM source keeps its defensive replay semantics: a stale
        // duplicate of clarify.request must not reopen a locally accepted
        // answer (only the authoritative snapshot may override local state).
        let (appState, _) = makeAppState()
        var live = makeBatchActivity()
        live.questions[0].status = .answered
        live.questions[0].answer = "staging"
        appState.messages = [
            ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "1", clarify: live)
        ]

        appState.handleStreamEvent(.clarify(sessionId: "stored-a", activity: makeBatchActivity()))

        let settled = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-batch"))
        XCTAssertEqual(settled.questions[0].status, .answered)
        XCTAssertEqual(settled.questions[0].answer, "staging")
    }

    func testRestoredSubmittingQuestionResetsWithoutUnlockingAnsweredSiblings() throws {
        // A .submitting question persisted before a crash has no knowable
        // outcome. An ambiguous resume resets only that question; answered
        // siblings stay locked.
        let (appState, cache) = makeAppState()
        var card = makeBatchActivity()
        card.questions[0].status = .answered
        card.questions[0].answer = "staging"
        card.questions[1].status = .submitting
        card.questions[1].answer = ClarifyQuestion.multiSelectAnswer(["unit"])
        cache.recordPendingDecision(
            ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "1", clarify: card),
            profile: appState.activeProfile,
            sessionIDs: ["stored-a"]
        )
        let result = SessionResumeResult(
            sessionId: "stored-a",
            messages: [],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
        )

        XCTAssertTrue(appState.applyChatResume(result))

        let restored = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-batch"))
        XCTAssertEqual(restored.questions[0].status, .answered, "Answered siblings survive the ambiguous resume")
        XCTAssertEqual(restored.questions[0].answer, "staging")
        XCTAssertEqual(restored.questions[1].status, .pending, "An in-flight question resets to answerable")
        XCTAssertNil(restored.questions[1].answer)
    }

    // MARK: - Retryable errors stay unresolved decisions

    func testErroredClarifySurvivesPendingDecisionPersistence() throws {
        // A .error question remains answerable, so it must be persisted and
        // restored as an unresolved decision — never pruned as completed.
        let (appState, cache) = makeAppState()
        var card = makeBatchActivity()
        card.questions[0].status = .answered
        card.questions[0].answer = "staging"
        card.questions[1].status = .error
        card.questions[1].error = "Hermes did not accept that answer."
        card.questions[2].status = .error
        card.questions[2].error = "Hermes did not accept that answer."
        cache.recordPendingDecision(
            ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "1", clarify: card),
            profile: appState.activeProfile,
            sessionIDs: ["stored-a"]
        )
        XCTAssertTrue(
            SessionPresentationCache.isPendingDecision(card),
            "A partially answered batch with retryable errors is still unresolved"
        )

        let restored = cache.merge(
            [],
            profile: appState.activeProfile,
            sessionIDs: ["stored-a"],
            includePendingClarifications: true
        )
        let restoredCard = try XCTUnwrap(restored.first { $0.clarify?.requestId == "req-batch" }?.clarify)
        XCTAssertEqual(restoredCard.questions[0].status, .answered)
        XCTAssertEqual(restoredCard.questions[1].status, .error, "The retryable question must survive as answerable")
        XCTAssertEqual(restoredCard.questions[2].status, .error)
    }

    func testSingleQuestionErroredClarifySurvivesPendingDecisionPersistence() throws {
        let (appState, cache) = makeAppState()
        let card = ClarifyActivity(
            requestId: "req-solo",
            question: "Pick",
            choices: [ClarifyChoice(label: "a", value: "a")],
            status: .error,
            error: "Hermes did not accept that answer."
        )
        XCTAssertTrue(SessionPresentationCache.isPendingDecision(card))
        cache.recordPendingDecision(
            ChatMessage(id: "clarify-req-solo", role: .clarify, content: "Pick", timestamp: "1", clarify: card),
            profile: appState.activeProfile,
            sessionIDs: ["stored-a"]
        )
        let restored = cache.merge(
            [],
            profile: appState.activeProfile,
            sessionIDs: ["stored-a"],
            includePendingClarifications: true
        )
        XCTAssertEqual(restored.first { $0.clarify?.requestId == "req-solo" }?.clarify?.questions[0].status, .error)
    }

    func testMixedExpiredAndPendingBatchSurvivesPendingDecisionPersistence() throws {
        let (appState, cache) = makeAppState()
        var card = makeBatchActivity()
        card.questions[0].status = .expired
        card.questions[1].status = .pending
        card.questions[2].status = .answered
        card.questions[2].answer = "done"
        let message = ChatMessage(
            id: "clarify-req-batch",
            role: .clarify,
            content: "batch",
            timestamp: "1",
            clarify: card
        )

        XCTAssertEqual(card.status, .expired)
        XCTAssertEqual(card.presentationStatus, .pending)
        XCTAssertTrue(card.needsAnswer)
        XCTAssertTrue(SessionPresentationCache.isPendingDecision(card))
        XCTAssertEqual(
            SessionPresentationCache.pendingDecisionKey(for: message),
            "clarify:req-batch"
        )

        cache.recordPendingDecision(message, profile: appState.activeProfile, sessionIDs: ["stored-a"])
        let restored = cache.merge(
            [],
            profile: appState.activeProfile,
            sessionIDs: ["stored-a"],
            includePendingClarifications: true
        )
        let restoredCard = try XCTUnwrap(restored.first { $0.clarify?.requestId == "req-batch" }?.clarify)
        XCTAssertEqual(restoredCard.questions[0].status, .expired)
        XCTAssertEqual(restoredCard.questions[1].status, .pending)

        card.isExpired = true
        XCTAssertFalse(card.needsAnswer)
        XCTAssertFalse(SessionPresentationCache.isPendingDecision(card))
    }

    func testResolvedClarifyIsNotRestoredAsAnswerable() throws {
        let (appState, cache) = makeAppState()
        let answered = ClarifyActivity(
            requestId: "req-done",
            question: "Pick",
            choices: [ClarifyChoice(label: "a", value: "a")],
            status: .answered,
            answer: "a"
        )
        let expired = ClarifyActivity(
            requestId: "req-gone",
            question: "Later",
            choices: [ClarifyChoice(label: "b", value: "b")],
            status: .expired
        )
        XCTAssertFalse(SessionPresentationCache.isPendingDecision(answered))
        XCTAssertFalse(SessionPresentationCache.isPendingDecision(expired))
        for card in [answered, expired] {
            cache.recordPendingDecision(
                ChatMessage(id: "clarify-\(card.requestId)", role: .clarify, content: "x", timestamp: "1", clarify: card),
                profile: appState.activeProfile,
                sessionIDs: ["stored-a"]
            )
        }
        let restored = cache.merge(
            [],
            profile: appState.activeProfile,
            sessionIDs: ["stored-a"],
            includePendingClarifications: true
        )
        XCTAssertFalse(restored.contains { $0.clarify?.requestId == "req-done" && $0.clarify?.status == .pending })
        XCTAssertFalse(restored.contains { $0.clarify?.requestId == "req-gone" && $0.clarify?.status == .pending })
    }

    // MARK: - Card layout (visible question text placement)

    func testSingleQuestionCardLayoutCarriesQuestionTextInHeader() {
        // One-question native clarify: the question text appears exactly
        // once — in the header — and rows render controls only.
        let activity = ClarifyActivity(
            requestId: "req-solo",
            question: "Which environment should I use?",
            choices: [ClarifyChoice(label: "Staging", value: "staging")]
        )
        let layout = ClarifyCardLayout(questionCount: activity.questions.count)
        XCTAssertEqual(layout, .singleQuestion)
        XCTAssertEqual(layout.headerText(for: activity), "Which environment should I use?")
        XCTAssertFalse(layout.rowsShowTitles, "The row must not duplicate the header question")
    }

    func testSingleQuestionRelayCardLayoutCarriesQuestionTextInHeader() {
        // One-question push/relay clarify normalizes through the same
        // convenience path and must render its visible question text too.
        let activity = ClarifyActivity(
            requestId: "conduit-push-abc123",
            question: "Which color?",
            choices: [ClarifyChoice(label: "Red", value: "Red")]
        )
        let layout = ClarifyCardLayout(questionCount: activity.questions.count)
        XCTAssertEqual(layout.headerText(for: activity), "Which color?")
        XCTAssertFalse(layout.rowsShowTitles)
    }

    func testBatchCardLayoutRendersSummaryOnceAndRowTitles() {
        let activity = makeBatchActivity()
        let layout = ClarifyCardLayout(questionCount: activity.questions.count)
        XCTAssertEqual(layout, .batch)
        let header = layout.headerText(for: activity)
        XCTAssertTrue(header.contains("3"), header)
        XCTAssertFalse(
            activity.questions.contains { $0.question == header },
            "The batch summary is its own line, never a copy of a question"
        )
        XCTAssertTrue(layout.rowsShowTitles, "Each batch row must carry its own question title")
        // The summary text appears only via headerText — a second render
        // would duplicate it.
        XCTAssertEqual([layout.headerText(for: activity)].filter { $0 == header }.count, 1)
    }

    // MARK: - Push/live supersede correlation

    func testFullBatchPushCardSupersededByMatchingLiveBatch() {
        // The new notifier relays the SAME question set the gateway asked,
        // so a live event with identical texts supersedes the push copy.
        let pushed = ClarifyActivity(
            requestId: "conduit-push-batch1",
            questions: [
                ClarifyQuestion(id: "environment", question: "Which environment?", choices: []),
                ClarifyQuestion(id: "tests", question: "Which tests?", choices: [])
            ]
        )
        let live = ClarifyActivity(
            requestId: "gateway-rid-1",
            questions: [
                ClarifyQuestion(id: "environment", question: "Which environment?", choices: []),
                ClarifyQuestion(id: "tests", question: "Which tests?", choices: [])
            ]
        )
        XCTAssertTrue(AppState.pushCardSupersededBy(pushed, live: live))
        // A different question count is a different request even when every
        // pushed text happens to appear in the live batch.
        XCTAssertFalse(AppState.pushCardSupersededBy(pushed, live: makeBatchActivity()))
    }

    func testSinglePushCardMatchingOnlyOneBatchQuestionIsNotSuperseded() {
        // A genuine single-question push card (real qid from the batch
        // payload) whose text happens to match one question of a live batch
        // is a DIFFERENT request — it must survive. (A synthetic-id card is
        // by definition the legacy collapsed copy and keeps the loose
        // first-question correlation.)
        let pushed = ClarifyActivity(
            requestId: "conduit-push-other",
            questions: [
                ClarifyQuestion(id: "tests", question: "Which tests should run?", choices: [ClarifyChoice(label: "unit", value: "unit")])
            ]
        )
        XCTAssertFalse(pushed.questions[0].isSyntheticID)
        let live = makeBatchActivity()
        XCTAssertFalse(AppState.pushCardSupersededBy(pushed, live: live))
    }

    func testLegacyCollapsedPushCardStillSupersedesByFirstQuestion() {
        // The old notifier reduces a batch to question 1: its lone synthetic
        // card must still supersede a live batch containing that question.
        let pushed = ClarifyActivity(
            requestId: "conduit-push-old",
            question: "Which environment?",
            choices: [ClarifyChoice(label: "staging", value: "staging")]
        )
        XCTAssertTrue(pushed.questions[0].isSyntheticID)
        XCTAssertTrue(AppState.pushCardSupersededBy(pushed, live: makeBatchActivity()))
    }

    func testSessionAuthorityOneQuestionCardSupersedesThePushedBatch() {
        // Hermes' gateway listener (the session authority) asks a batch one
        // question per card, each a scalar prompt with its own id, so the
        // plugin's batch copy meets one-question cards in turn: each is the
        // batch's card, or every question shows twice.
        let pushed = ClarifyActivity(
            requestId: "conduit-push-batch1",
            questions: [
                ClarifyQuestion(id: "q0", question: "Which environment?", choices: []),
                ClarifyQuestion(id: "q1", question: "Which tests?", choices: [])
            ]
        )
        let first = ClarifyActivity(requestId: "a1b2c3d4e5", question: "Which environment?", choices: [])
        let second = ClarifyActivity(requestId: "f6a7b8c9d0", question: "Which tests?", choices: [])
        XCTAssertTrue(first.questions[0].isSyntheticID)
        XCTAssertTrue(AppState.pushCardSupersededBy(pushed, live: first))
        XCTAssertTrue(AppState.pushCardSupersededBy(pushed, live: second))
        XCTAssertTrue(AppState.hermesCardHoldsQuestion(pushed, in: [ChatMessage(
            id: "clarify-f6a7b8c9d0", role: .clarify, content: "Which tests?", timestamp: "1", clarify: second
        )]))
        // A question the batch doesn't ask is another request's card.
        let other = ClarifyActivity(requestId: "0000000000", question: "Which branch?", choices: [])
        XCTAssertFalse(AppState.pushCardSupersededBy(pushed, live: other))
    }

    func testMessagingSkipHintStillMatchesThePushedQuestion() {
        // A messaging chat's card ends with Hermes' typed-"skip" hint on a
        // line of its own; the question above it is still the pushed one.
        let pushed = ClarifyActivity(
            requestId: "conduit-push-one",
            questions: [ClarifyQuestion(id: "q0", question: "Which environment?", choices: [])]
        )
        let live = ClarifyActivity(
            requestId: "a1b2c3d4e5",
            question: "Which environment?\nReply \"skip\" to skip this question.",
            choices: []
        )
        XCTAssertTrue(AppState.pushCardSupersededBy(pushed, live: live))
        // A longer question that only starts with the same words isn't it.
        let longer = ClarifyActivity(requestId: "b1", question: "Which environment? And which region?", choices: [])
        XCTAssertFalse(AppState.pushCardSupersededBy(pushed, live: longer))
        // Nor is one with another line of its own below the same words.
        let another = ClarifyActivity(requestId: "c1", question: "Which environment?\nExclude production?", choices: [])
        XCTAssertFalse(AppState.pushCardSupersededBy(pushed, live: another))
        let batch = ClarifyActivity(
            requestId: "conduit-push-batch2",
            questions: [
                ClarifyQuestion(id: "q0", question: "Which environment?", choices: []),
                ClarifyQuestion(id: "q1", question: "Which tests?", choices: [])
            ]
        )
        XCTAssertFalse(AppState.pushCardSupersededBy(batch, live: another))
        // A line of its own that merely says skip, unquoted, isn't the hint.
        let skipWord = ClarifyActivity(requestId: "e1", question: "Which environment?\nDon't skip production?", choices: [])
        XCTAssertFalse(AppState.pushCardSupersededBy(batch, live: skipWord))
        // Two pushed questions never both match one live question.
        let doubled = ClarifyActivity(
            requestId: "conduit-push-batch3",
            questions: [
                ClarifyQuestion(id: "q0", question: "Which environment?", choices: []),
                ClarifyQuestion(id: "q1", question: "Which environment?", choices: [])
            ]
        )
        let liveBatch = ClarifyActivity(
            requestId: "f1",
            questions: [
                ClarifyQuestion(id: "q0", question: "Which environment?", choices: []),
                ClarifyQuestion(id: "q1", question: "Which tests?", choices: [])
            ]
        )
        XCTAssertFalse(AppState.pushCardSupersededBy(doubled, live: liveBatch))
        // The hint in another language still names "skip".
        let korean = ClarifyActivity(requestId: "d1", question: "Which environment?\n이 질문을 건너뛰려면 \"skip\"이라고 답장하세요.", choices: [])
        XCTAssertTrue(AppState.pushCardSupersededBy(pushed, live: korean))
    }

    func testRedactedPlaceholderPushCardsAreNeverSupersededBeforeWaitingUpgrade() {
        // Notifier #1472 (`redact on`): pushed clarify cards carry placeholder
        // question text ("Question 1", "Question 2", …) and omit choices /
        // multi_select. Because Hermes 1.0 mints `q0`, `q1`, … independently
        // per clarification, equal non-synthetic qid sets at equal count do
        // NOT prove two cards are the same request. Never supersede a redacted
        // push card before `/waiting` upgrades it in place with real question
        // text (`shouldUpgradePendingClarify`).
        let redactedSingle = ClarifyActivity(
            requestId: "conduit-push-redacted-1",
            questions: [ClarifyQuestion(id: "q0", question: "Question 1", choices: [])]
        )
        let liveSingleMatchingQid = ClarifyActivity(
            requestId: "gw-1",
            questions: [ClarifyQuestion(id: "q0", question: "Which environment?", choices: [ClarifyChoice(label: "prod", value: "prod")])]
        )
        let liveSingleDifferentQid = ClarifyActivity(
            requestId: "gw-2",
            questions: [ClarifyQuestion(id: "branch", question: "Which branch?", choices: [])]
        )
        let liveSingleSynthetic = ClarifyActivity(
            requestId: "gw-3",
            question: "Which environment?",
            choices: []
        )
        let unrelatedHistory = ClarifyActivity(
            requestId: "history-old-1",
            questions: [ClarifyQuestion(
                id: "q0",
                question: "An earlier completed question?",
                choices: [],
                status: .answered,
                answer: "yes",
                isSyntheticID: true
            )]
        )
        XCTAssertTrue(AppState.isRedactedClarifyPlaceholder(redactedSingle))
        XCTAssertFalse(
            AppState.pushCardSupersededBy(redactedSingle, live: liveSingleMatchingQid),
            "Matching qid alone must not supersede a redacted placeholder before /waiting supplies real text"
        )
        XCTAssertFalse(AppState.pushCardSupersededBy(redactedSingle, live: liveSingleDifferentQid))
        XCTAssertFalse(AppState.pushCardSupersededBy(redactedSingle, live: liveSingleSynthetic))
        XCTAssertFalse(AppState.pushCardSupersededBy(redactedSingle, live: unrelatedHistory))
        XCTAssertFalse(AppState.pushCardSupersededBy(redactedSingle, live: makeBatchActivity()))

        // Unrelated 2-question live batch reusing Hermes 1.0's `q0`/`q1` qids
        // must never delete the user's pending redacted 2-question batch.
        let redactedBatch = ClarifyActivity(
            requestId: "conduit-push-redacted-batch",
            questions: [
                ClarifyQuestion(id: "q0", question: "Question 1", choices: []),
                ClarifyQuestion(id: "q1", question: "Question 2", choices: []),
            ]
        )
        let liveBatchSameQids = ClarifyActivity(
            requestId: "gw-batch-1",
            questions: [
                ClarifyQuestion(id: "q0", question: "Which environment?", choices: [ClarifyChoice(label: "staging", value: "staging")]),
                ClarifyQuestion(id: "q1", question: "Which tests?", choices: [ClarifyChoice(label: "unit", value: "unit")], multiSelect: true),
            ]
        )
        let liveBatchDifferentQids = ClarifyActivity(
            requestId: "gw-batch-2",
            questions: [
                ClarifyQuestion(id: "environment", question: "Which environment?", choices: []),
                ClarifyQuestion(id: "region", question: "Which region?", choices: []),
            ]
        )
        XCTAssertTrue(AppState.isRedactedClarifyPlaceholder(redactedBatch))
        XCTAssertFalse(
            AppState.pushCardSupersededBy(redactedBatch, live: liveBatchSameQids),
            "Hermes 1.0 mints q0/q1 independently per batch, so equal qid sets must not supersede a redacted card"
        )
        XCTAssertFalse(AppState.pushCardSupersededBy(redactedBatch, live: liveBatchDifferentQids))
        XCTAssertFalse(AppState.pushCardSupersededBy(redactedBatch, live: unrelatedHistory))
        XCTAssertFalse(AppState.pushCardSupersededBy(redactedBatch, live: makeBatchActivity()))
        XCTAssertFalse(AppState.hermesCardHoldsQuestion(redactedBatch, in: [
            ChatMessage(id: "clarify-gw-batch-1", role: .clarify, content: "Which environment?", timestamp: "1", clarify: liveBatchSameQids)
        ]))

        // Once `/waiting` upgrades the redacted card with real question text,
        // `shouldUpgradePendingClarify` approves the upgrade and normal
        // unredacted text-matching handles supersession.
        let upgradedBatch = ClarifyActivity(
            requestId: "conduit-push-redacted-batch",
            questions: [
                ClarifyQuestion(id: "q0", question: "Which environment?", choices: [ClarifyChoice(label: "staging", value: "staging")]),
                ClarifyQuestion(id: "q1", question: "Which tests?", choices: [ClarifyChoice(label: "unit", value: "unit")], multiSelect: true),
            ]
        )
        XCTAssertTrue(AppState.shouldUpgradePendingClarify(redactedBatch, with: upgradedBatch))
        XCTAssertTrue(AppState.pushCardSupersededBy(upgradedBatch, live: liveBatchSameQids))

        // Legacy scalar redacted placeholders (synthetic qid) also stay
        // unsuperseded until `/waiting` upgrades them with real question text.
        for placeholder in [
            "Hermes needs your answer. Open Conduit for details.",
            "Hermes has a question — open Conduit to answer",
        ] {
            let scalarRedacted = ClarifyActivity(requestId: "conduit-push-scalar", question: placeholder, choices: [])
            XCTAssertTrue(AppState.isRedactedClarifyPlaceholder(scalarRedacted), placeholder)
            XCTAssertFalse(AppState.pushCardSupersededBy(scalarRedacted, live: unrelatedHistory), placeholder)
            XCTAssertFalse(AppState.pushCardSupersededBy(scalarRedacted, live: liveSingleSynthetic), placeholder)
            XCTAssertFalse(AppState.pushCardSupersededBy(scalarRedacted, live: liveBatchSameQids), placeholder)
        }
    }

    func testShowWaitingQuestionCardsUpgradesOrRetiresRedactedPushCardsAfterRestore() throws {
        // 1. Upgrade in place: a redacted push card already in memory + cache
        // is upgraded with real question text, choices, and multi_select when
        // `/waiting` arrives without a matching Hermes live card.
        do {
            let (appState, cache) = makeAppState()
            let requestId = "conduit-push-redacted-upgrade"
            let redactedQuestions = [
                ClarifyQuestion(id: "q0", question: "Question 1", choices: []),
                ClarifyQuestion(id: "q1", question: "Question 2", choices: []),
            ]
            let redactedPayload = PendingDecisionPayload.clarifyBatch(
                requestId: requestId,
                questions: redactedQuestions
            )
            appState.recordNotificationDecision(
                redactedPayload,
                sessionIDs: ["stored-a"],
                cacheSessionIDs: ["stored-a"],
                profile: appState.activeProfile
            )
            appState.messages = cache.merge(
                [],
                profile: appState.activeProfile,
                sessionIDs: ["stored-a"],
                includePendingClarifications: true
            )
            let originalMessage = try XCTUnwrap(appState.messages.first(where: { $0.clarify?.requestId == requestId }))
            XCTAssertEqual(originalMessage.clarify?.questions.map(\.question), ["Question 1", "Question 2"])
            XCTAssertEqual(originalMessage.clarify?.questions.map(\.choices.count), [0, 0])

            let unredactedQuestions = [
                ClarifyQuestion(
                    id: "q0",
                    question: "Which environment?",
                    choices: [ClarifyChoice(label: "staging", value: "staging"), ClarifyChoice(label: "prod", value: "prod")]
                ),
                ClarifyQuestion(
                    id: "q1",
                    question: "Which tests?",
                    choices: [ClarifyChoice(label: "unit", value: "unit"), ClarifyChoice(label: "ui", value: "ui")],
                    multiSelect: true
                ),
            ]
            let waitingItem = NeedsYouItem(
                waitID: "w-upgrade",
                profile: appState.activeProfile,
                kind: .question,
                sessionIDs: ["stored-a"],
                card: .clarifyBatch(requestId: requestId, questions: unredactedQuestions)
            )
            appState.needsYou.apply([waitingItem], profile: appState.activeProfile, dashboardID: appState.activeDashboardID) { _ in false }
            appState.showWaitingQuestionCards()

            let upgradedMessage = try XCTUnwrap(appState.messages.first(where: { $0.clarify?.requestId == requestId }))
            XCTAssertEqual(upgradedMessage.id, originalMessage.id, "upgrade must preserve message identity in place")
            XCTAssertEqual(upgradedMessage.timestamp, originalMessage.timestamp)
            XCTAssertEqual(upgradedMessage.content, "Which environment?\nWhich tests?")
            XCTAssertEqual(upgradedMessage.clarify?.questions.map(\.question), ["Which environment?", "Which tests?"])
            XCTAssertEqual(upgradedMessage.clarify?.questions[0].choices.map(\.value), ["staging", "prod"])
            XCTAssertEqual(upgradedMessage.clarify?.questions[1].multiSelect, true)

            let cachedMerged = cache.merge(
                [],
                profile: appState.activeProfile,
                sessionIDs: ["stored-a"],
                includePendingClarifications: true
            )
            let cachedCard = try XCTUnwrap(cachedMerged.first(where: { $0.clarify?.requestId == requestId })?.clarify)
            XCTAssertEqual(cachedCard.questions.map(\.question), ["Which environment?", "Which tests?"])
            XCTAssertEqual(cachedCard.questions[1].multiSelect, true)
        }

        // 2. Retire when Hermes' own live card already holds the question:
        // during BotMode notification restore, the redacted placeholder
        // deliberately stays unsuperseded until `/waiting` supplies real text,
        // at which point `showWaitingQuestionCards()` retires the copy from
        // both memory and cache while preserving Hermes' live card.
        do {
            let (appState, cache) = makeAppState()
            let requestId = "conduit-push-redacted-retire"
            let redactedQuestions = [
                ClarifyQuestion(id: "q0", question: "Question 1", choices: []),
                ClarifyQuestion(id: "q1", question: "Question 2", choices: []),
            ]
            let unredactedQuestions = [
                ClarifyQuestion(
                    id: "q0",
                    question: "Which environment?",
                    choices: [ClarifyChoice(label: "staging", value: "staging")]
                ),
                ClarifyQuestion(
                    id: "q1",
                    question: "Which tests?",
                    choices: [ClarifyChoice(label: "unit", value: "unit")],
                    multiSelect: true
                ),
            ]
            let liveActivity = ClarifyActivity(requestId: "gw-live-batch", questions: unredactedQuestions)
            let liveMessage = ChatMessage(
                id: "clarify-gw-live-batch",
                role: .clarify,
                content: "Which environment?",
                timestamp: "1",
                clarify: liveActivity
            )
            appState.recordNotificationDecision(
                .clarifyBatch(requestId: requestId, questions: redactedQuestions),
                sessionIDs: ["stored-a"],
                cacheSessionIDs: ["stored-a"],
                profile: appState.activeProfile
            )
            appState.messages = cache.merge(
                [liveMessage],
                profile: appState.activeProfile,
                sessionIDs: ["stored-a"],
                includePendingClarifications: true
            )
            // Bounded transient window before `/waiting`: redacted copy is not
            // prematurely dropped by q0/q1 matching alone.
            XCTAssertEqual(appState.messages.compactMap(\.clarify?.requestId), ["gw-live-batch", requestId])

            let waitingItem = NeedsYouItem(
                waitID: "w-retire",
                profile: appState.activeProfile,
                kind: .question,
                sessionIDs: ["stored-a"],
                card: .clarifyBatch(requestId: requestId, questions: unredactedQuestions)
            )
            appState.needsYou.apply([waitingItem], profile: appState.activeProfile, dashboardID: appState.activeDashboardID) { _ in false }
            appState.showWaitingQuestionCards()

            XCTAssertEqual(
                appState.messages.compactMap(\.clarify?.requestId),
                ["gw-live-batch"],
                "showWaitingQuestionCards must retire the redacted push copy once /waiting confirms Hermes' card holds the question"
            )
            XCTAssertTrue(appState.needsYou.cardsHermesDrew.contains(requestId))
            let cachedAfterRetire = cache.merge(
                [],
                profile: appState.activeProfile,
                sessionIDs: ["stored-a"],
                includePendingClarifications: true
            )
            XCTAssertTrue(
                cachedAfterRetire.compactMap(\.clarify?.requestId).isEmpty,
                "retired redacted push copy must also be removed from SessionPresentationCache"
            )
        }
    }

    func testClarifyCardUpgradePreservesNonEmptyTypedDraftsWithoutOverridingLeaveBlank() {
        let upgradedQuestions = [
            ClarifyQuestion(id: "env", question: "Which environment?", choices: [ClarifyChoice(label: "prod", value: "prod")]),
            ClarifyQuestion(id: "region", question: "Which region?", choices: [ClarifyChoice(label: "us", value: "us")]),
            ClarifyQuestion(id: "tests", question: "Which tests?", choices: [ClarifyChoice(label: "unit", value: "unit")]),
            ClarifyQuestion(id: "notes", question: "Notes?", choices: []),
        ]
        // Before `/waiting` upgraded the redacted card, all four fields were free-text.
        let previousFreeText: Set<String> = ["env", "region", "tests", "notes"]
        let updated = ClarifyCard.ownAnswerFieldsPreservingTypedDrafts(
            currentOwnAnswerFields: [],
            previousFreeTextIDs: previousFreeText,
            questions: upgradedQuestions,
            customAnswers: [
                "env": "staging-eu",      // user typed a draft before choices arrived
                "region": "   ",          // blank / Leave blank -> must stay unselected
                "tests": "integration",   // user already picked a choice -> keep choice
                "notes": "keep free text" // still free-text -> no need for ownAnswerFields
            ],
            multiSelections: [
                "tests": ["unit"]
            ]
        )
        XCTAssertEqual(updated, ["env"])

        // Once the user taps Leave blank (`customAnswers["env"] = ""`, `ownAnswerFields.remove("env")`),
        // a later call does not re-enable ownAnswerFields.
        let afterLeaveBlank = ClarifyCard.ownAnswerFieldsPreservingTypedDrafts(
            currentOwnAnswerFields: [],
            previousFreeTextIDs: previousFreeText,
            questions: upgradedQuestions,
            customAnswers: ["env": ""],
            multiSelections: [:]
        )
        XCTAssertTrue(afterLeaveBlank.isEmpty)
    }

    func testShouldUpgradePendingClarifyUpgradesOnlyPendingRedactedOrChoiceLessCards() {
        let redacted = ClarifyActivity(
            requestId: "conduit-push-r1",
            questions: [
                ClarifyQuestion(id: "env", question: "Question 1", choices: []),
                ClarifyQuestion(id: "tests", question: "Question 2", choices: []),
            ]
        )
        let full = ClarifyActivity(
            requestId: "conduit-push-r1",
            questions: [
                ClarifyQuestion(id: "env", question: "Which environment?", choices: [ClarifyChoice(label: "staging", value: "staging")]),
                ClarifyQuestion(id: "tests", question: "Which tests?", choices: [ClarifyChoice(label: "unit", value: "unit")], multiSelect: true),
            ]
        )
        XCTAssertTrue(AppState.shouldUpgradePendingClarify(redacted, with: full))
        XCTAssertFalse(AppState.shouldUpgradePendingClarify(full, with: redacted))
        XCTAssertFalse(AppState.shouldUpgradePendingClarify(full, with: full))

        // An unredacted free-text card is NEVER downgraded by an incoming
        // redacted placeholder even when the redacted card carries choices.
        let unredactedFreeText = ClarifyActivity(
            requestId: "conduit-push-r1",
            questions: [ClarifyQuestion(id: "env", question: "Which environment?", choices: [])]
        )
        let redactedWithChoices = ClarifyActivity(
            requestId: "conduit-push-r1",
            questions: [ClarifyQuestion(id: "env", question: "Question 1", choices: [ClarifyChoice(label: "prod", value: "prod")])]
        )
        XCTAssertFalse(AppState.shouldUpgradePendingClarify(unredactedFreeText, with: redactedWithChoices))
        // Conversely, a legacy pre-#1472 redacted payload that kept choices
        // while replacing question text with "Question 1" MUST upgrade once
        // `/waiting` supplies real question text.
        let fullSingle = ClarifyActivity(
            requestId: "conduit-push-r1",
            questions: [ClarifyQuestion(id: "env", question: "Which environment?", choices: [ClarifyChoice(label: "prod", value: "prod")])]
        )
        XCTAssertTrue(AppState.shouldUpgradePendingClarify(redactedWithChoices, with: fullSingle))

        // Already-answered or expired cards are never overwritten.
        var answered = redacted
        answered.questions[0].status = .answered
        XCTAssertFalse(AppState.shouldUpgradePendingClarify(answered, with: full))
        var expired = redacted
        expired.isExpired = true
        XCTAssertFalse(AppState.shouldUpgradePendingClarify(expired, with: full))

        // A real `/waiting` card whose question text happens to be "Question 1"
        // (or "Question 1"/"Question 2" in a batch) WITH choices is NOT a
        // redacted placeholder and must still upgrade a pending redacted card.
        let redactedSingle = ClarifyActivity(
            requestId: "conduit-push-q1",
            questions: [ClarifyQuestion(id: "q0", question: "Question 1", choices: [])]
        )
        let realQuestionOneWithChoices = ClarifyActivity(
            requestId: "conduit-push-q1",
            questions: [ClarifyQuestion(
                id: "q0",
                question: "Question 1",
                choices: [ClarifyChoice(label: "a", value: "a"), ClarifyChoice(label: "b", value: "b")]
            )]
        )
        XCTAssertTrue(AppState.isRedactedClarifyPlaceholder(redactedSingle))
        XCTAssertFalse(AppState.isRedactedClarifyPlaceholder(realQuestionOneWithChoices))
        XCTAssertTrue(AppState.shouldUpgradePendingClarify(redactedSingle, with: realQuestionOneWithChoices))

        let realBatchWithChoices = ClarifyActivity(
            requestId: "conduit-push-r1",
            questions: [
                ClarifyQuestion(id: "env", question: "Question 1", choices: [ClarifyChoice(label: "a", value: "a"), ClarifyChoice(label: "b", value: "b")]),
                ClarifyQuestion(id: "tests", question: "Question 2", choices: []),
            ]
        )
        XCTAssertFalse(AppState.isRedactedClarifyPlaceholder(realBatchWithChoices))
        XCTAssertTrue(AppState.shouldUpgradePendingClarify(redacted, with: realBatchWithChoices))
    }


    // MARK: - Relay per-question outcomes (push transport)

    /// A batch push card with gateway qids — the shape the batch-capable
    /// notifier pushes and Conduit's notification parser produces.
    private func makeRelayBatchCard(requestId: String = "conduit-push-batch1") -> ClarifyActivity {
        ClarifyActivity(
            requestId: requestId,
            questions: [
                ClarifyQuestion(id: "environment", question: "Which environment?", choices: [ClarifyChoice(label: "staging", value: "staging"), ClarifyChoice(label: "prod", value: "prod")]),
                ClarifyQuestion(id: "tests", question: "Which tests?", choices: [ClarifyChoice(label: "unit", value: "unit"), ClarifyChoice(label: "ui", value: "ui")], multiSelect: true),
                ClarifyQuestion(id: "notes", question: "Any additional notes?", choices: [])
            ]
        )
    }

    func testDuplicateQidAnswerSettlesOnlyThatQuestionAsAnsweredElsewhere() async throws {
        let (appState, _) = makeAppState()
        appState.messages = [
            ChatMessage(id: "clarify-relay", role: .clarify, content: "relay", timestamp: "1", clarify: makeRelayBatchCard())
        ]
        appState.relayQuestionResponder = { _, _, _ in
            PushNotificationService.RelayQuestionOutcome.questionAlreadyLocked
        }

        await appState.respondToClarify(requestId: "conduit-push-batch1", questionId: "environment", answer: "prod")

        let settled = try XCTUnwrap(clarifyCard(in: appState, requestId: "conduit-push-batch1"))
        XCTAssertEqual(settled.questions[0].status, .answered, "A locked qid settles as answered elsewhere")
        XCTAssertNil(settled.questions[0].answer, "…without displaying this device's rejected text")
        XCTAssertEqual(settled.questions[1].status, .pending, "A locked qid never retires its open siblings")
        XCTAssertEqual(settled.questions[2].status, .pending)
        XCTAssertFalse(settled.isExpired)
    }

    func testReleasedDecisionRetiresTheWholePushedCard() async throws {
        // The relay RELEASED the decision (Hermes resolved natively): the
        // entire card goes inactive — unanswered questions expire, no
        // sibling stays answerable — even though the release reason is
        // different from a plain timeout.
        let (appState, _) = makeAppState()
        appState.messages = [
            ChatMessage(id: "clarify-relay", role: .clarify, content: "relay", timestamp: "1", clarify: makeRelayBatchCard())
        ]
        appState.relayQuestionResponder = { _, _, _ in
            PushNotificationService.RelayQuestionOutcome.decisionReleased
        }

        await appState.respondToClarify(requestId: "conduit-push-batch1", questionId: "environment", answer: "staging")

        let settled = try XCTUnwrap(clarifyCard(in: appState, requestId: "conduit-push-batch1"))
        XCTAssertEqual(settled.status, .expired)
        XCTAssertTrue(settled.isExpired)
        XCTAssertEqual(settled.questions[0].status, .expired)
        XCTAssertEqual(settled.questions[1].status, .expired)
        XCTAssertEqual(settled.questions[2].status, .expired)
        // Hermes' own card was answered: never "Hermes timed them out"
        // (notifier#965).
        XCTAssertEqual(settled.error, AppLocalization.string("These questions were answered elsewhere."))
    }

    func testRelayQuestionNoLongerActiveDoesNotClaimATimeout() async throws {
        // A gone decision may have timed out or been answered elsewhere:
        // the card says only that it's no longer active (notifier#965).
        let (appState, _) = makeAppState()
        appState.messages = [
            ChatMessage(id: "clarify-relay", role: .clarify, content: "relay", timestamp: "1", clarify: makeRelayBatchCard())
        ]
        appState.relayQuestionResponder = { _, _, _ in
            PushNotificationService.RelayQuestionOutcome.noLongerActive
        }

        await appState.respondToClarify(requestId: "conduit-push-batch1", questionId: "environment", answer: "staging")

        let settled = try XCTUnwrap(clarifyCard(in: appState, requestId: "conduit-push-batch1"))
        XCTAssertEqual(settled.status, .expired)
        XCTAssertEqual(settled.error, AppLocalization.string("These questions are no longer active."))
    }

    func testRelayAnswerWithOmittedRemainingSettlesOnlyTheSubmittedQuestion() async throws {
        let (appState, _) = makeAppState()
        appState.messages = [
            ChatMessage(id: "clarify-relay", role: .clarify, content: "relay", timestamp: "1", clarify: makeRelayBatchCard())
        ]
        appState.relayQuestionResponder = { _, _, _ in
            PushNotificationService.RelayQuestionOutcome.locked(remaining: nil)
        }

        await appState.respondToClarify(requestId: "conduit-push-batch1", questionId: "tests", answer: ClarifyQuestion.multiSelectAnswer(["unit"]))

        let settled = try XCTUnwrap(clarifyCard(in: appState, requestId: "conduit-push-batch1"))
        XCTAssertEqual(settled.questions[1].status, .answered)
        XCTAssertEqual(settled.questions[0].status, .pending, "An omitted remaining list carries no sibling information")
        XCTAssertEqual(settled.questions[2].status, .pending)
    }

    func testRelayAnswerWithExplicitRemainingSettlesAbsentSiblings() async throws {
        let (appState, _) = makeAppState()
        appState.messages = [
            ChatMessage(id: "clarify-relay", role: .clarify, content: "relay", timestamp: "1", clarify: makeRelayBatchCard())
        ]
        appState.relayQuestionResponder = { _, _, _ in
            PushNotificationService.RelayQuestionOutcome.locked(remaining: ["notes"])
        }

        await appState.respondToClarify(requestId: "conduit-push-batch1", questionId: "environment", answer: "staging")

        let settled = try XCTUnwrap(clarifyCard(in: appState, requestId: "conduit-push-batch1"))
        XCTAssertEqual(settled.questions[0].status, .answered)
        XCTAssertEqual(settled.questions[0].answer, "staging")
        XCTAssertEqual(settled.questions[1].status, .answered, "Absent from an explicit remaining list ⇒ locked elsewhere")
        XCTAssertNil(settled.questions[1].answer)
        XCTAssertEqual(settled.questions[2].status, .pending, "Still listed in remaining ⇒ stays answerable")
    }

    // MARK: - Forms

    func testOnlySeveralQuestionsWithATypedOneMakeAForm() {
        XCTAssertTrue(makeBatchActivity().isForm, "Several questions, one of them typed")
        var choicesOnly = makeBatchActivity()
        choicesOnly.questions.removeLast()
        XCTAssertFalse(choicesOnly.isForm, "Choices only keep the card that answers each one")
        let single = ClarifyActivity(requestId: "req-solo", question: "Leaving from?", choices: [])
        XCTAssertFalse(single.isForm, "A question on its own keeps its card")
    }

    func testFormFieldAnswersComeFromWhatWasFilledIn() {
        let form = makeBatchActivity()
        let environment = form.questions[0], tests = form.questions[1], notes = form.questions[2]
        XCTAssertEqual(environment.formAnswer(picked: ["prod"], typed: ""), "prod")
        XCTAssertEqual(environment.formAnswer(picked: [], typed: " eu-west "), "eu-west", "Something else: the user's own words")
        XCTAssertEqual(environment.formAnswer(picked: [], typed: ""), "", "Left blank")
        XCTAssertEqual(
            tests.formAnswer(picked: ["ui", "unit"], typed: ""),
            ClarifyQuestion.multiSelectAnswer(["unit", "ui"]),
            "A multi-select's picks go in choice order"
        )
        XCTAssertEqual(
            tests.formAnswer(picked: ["ui"], typed: "smoke"),
            ClarifyQuestion.multiSelectAnswer(["ui", "smoke"]),
            "Its own words go after the picks"
        )
        XCTAssertEqual(tests.formAnswer(picked: [], typed: "  "), "", "Nothing picked or typed is blank, not an empty list")
        XCTAssertEqual(notes.formAnswer(picked: [], typed: "Window seat\n"), "Window seat")
    }

    func testFormSendsEveryFieldInOrderWithBlanksEmpty() async throws {
        let (appState, _) = makeAppState()
        appState.messages = [
            ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "1", clarify: makeBatchActivity())
        ]
        let transport = ClarifyFakeTransport()
        let socket = ClarifyFakeSocket()
        try await installConnectedClient(appState, socket: socket, transport: transport)
        // The gateway takes each answer as it comes, the last one closing
        // the request.
        var open = ["environment", "tests", "notes"]
        socket.onSend = { [unowned socket] in
            guard let request = (try? JSONSerialization.jsonObject(with: Data((socket.sentTexts.last ?? "").utf8))) as? [String: Any],
                  request["method"] as? String == "clarify.respond",
                  let id = request["id"] as? Int,
                  let questionID = (request["params"] as? [String: Any])?["question_id"] as? String else { return }
            open.removeAll { $0 == questionID }
            let response: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": ["status": "ok", "remaining": open]]
            socket.deliver(String(decoding: try! JSONSerialization.data(withJSONObject: response), as: UTF8.self))
        }

        await appState.respondToClarifyForm(requestId: "req-batch", answers: ["environment": "staging", "notes": "  "])

        let sent = socket.sentTexts
            .compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
            .filter { $0["method"] as? String == "clarify.respond" }
            .compactMap { $0["params"] as? [String: Any] }
        XCTAssertEqual(sent.compactMap { $0["question_id"] as? String }, ["environment", "tests", "notes"], "One at a time, in order")
        XCTAssertEqual(sent.compactMap { $0["answer"] as? String }, ["staging", "", ""], "A blank goes as empty, even a multi-select's")
        let settled = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-batch"))
        XCTAssertEqual(settled.status, .answered)
        XCTAssertEqual(settled.questions[0].answer, "staging")
        XCTAssertTrue(settled.questions[1].isSkipped)
        XCTAssertTrue(settled.questions[2].isSkipped)
        XCTAssertFalse(settled.questions[0].isSkipped)
    }

    func testFormRetrySendsOnlyTheFieldThatFailed() async throws {
        let (appState, _) = makeAppState()
        appState.messages = [
            ChatMessage(id: "clarify-relay", role: .clarify, content: "relay", timestamp: "1", clarify: makeRelayBatchCard())
        ]
        var sent: [String] = []
        var failsTests = true
        appState.relayQuestionResponder = { _, questionID, answer in
            sent.append("\(questionID)=\(answer)")
            if questionID == "tests", failsTests {
                failsTests = false
                throw URLError(.timedOut)
            }
            return .locked(remaining: nil)
        }
        let answers = ["environment": "prod", "notes": "Window seat"]

        await appState.respondToClarifyForm(requestId: "conduit-push-batch1", answers: answers)

        XCTAssertEqual(sent, ["environment=prod", "tests=", "notes=Window seat"], "A failed field doesn't hold up the rest")
        let failed = try XCTUnwrap(clarifyCard(in: appState, requestId: "conduit-push-batch1"))
        XCTAssertEqual(failed.questions.map(\.status), [.answered, .error, .answered])

        await appState.respondToClarifyForm(requestId: "conduit-push-batch1", answers: answers)

        XCTAssertEqual(sent.last, "tests=", "Send again goes with only what is still open")
        XCTAssertEqual(sent.count, 4)
        let settled = try XCTUnwrap(clarifyCard(in: appState, requestId: "conduit-push-batch1"))
        XCTAssertEqual(settled.status, .answered)
        XCTAssertTrue(settled.questions[1].isSkipped)
    }

    func testFormStopsSendingOnceHermesStopsWaiting() async throws {
        let (appState, _) = makeAppState()
        appState.messages = [
            ChatMessage(id: "clarify-relay", role: .clarify, content: "relay", timestamp: "1", clarify: makeRelayBatchCard())
        ]
        var sent: [String] = []
        appState.relayQuestionResponder = { _, questionID, _ in
            sent.append(questionID)
            return .decisionReleased
        }

        await appState.respondToClarifyForm(requestId: "conduit-push-batch1", answers: ["environment": "prod"])

        XCTAssertEqual(sent, ["environment"], "The rest of the form went with the request")
        XCTAssertEqual(clarifyCard(in: appState, requestId: "conduit-push-batch1")?.status, .expired)
    }

    func testFormDoesNotSendAFieldAnotherDeviceAnswered() async throws {
        let (appState, _) = makeAppState()
        appState.messages = [
            ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "1", clarify: makeBatchActivity())
        ]
        let transport = ClarifyFakeTransport()
        let socket = ClarifyFakeSocket()
        try await installConnectedClient(appState, socket: socket, transport: transport)
        // Another device answers "tests" while the form sends its first field.
        var open = ["environment", "tests", "notes"]
        socket.onSend = { [unowned socket] in
            guard let request = (try? JSONSerialization.jsonObject(with: Data((socket.sentTexts.last ?? "").utf8))) as? [String: Any],
                  request["method"] as? String == "clarify.respond",
                  let id = request["id"] as? Int,
                  let questionID = (request["params"] as? [String: Any])?["question_id"] as? String else { return }
            open.removeAll { $0 == questionID || $0 == "tests" }
            let response: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": ["status": "ok", "remaining": open]]
            socket.deliver(String(decoding: try! JSONSerialization.data(withJSONObject: response), as: UTF8.self))
        }

        await appState.respondToClarifyForm(
            requestId: "req-batch",
            answers: ["environment": "staging", "tests": ClarifyQuestion.multiSelectAnswer(["ui"]), "notes": "Window seat"]
        )

        let sent = socket.sentTexts
            .compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
            .filter { $0["method"] as? String == "clarify.respond" }
            .compactMap { ($0["params"] as? [String: Any])?["question_id"] as? String }
        XCTAssertEqual(sent, ["environment", "notes"], "Hermes no longer waited on tests")
        let settled = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-batch"))
        XCTAssertEqual(settled.status, .answered)
        XCTAssertEqual(settled.questions[1].status, .answered)
        XCTAssertNil(settled.questions[1].answer, "Answered on the other device, not with this form's picks")
        XCTAssertEqual(settled.questions[2].answer, "Window seat")
    }

    func testFormStopsOnceHermesHasEveryAnswer() async throws {
        let (appState, _) = makeAppState()
        appState.messages = [
            ChatMessage(id: "clarify-relay", role: .clarify, content: "relay", timestamp: "1", clarify: makeRelayBatchCard())
        ]
        var sent: [String] = []
        appState.relayQuestionResponder = { _, questionID, _ in
            sent.append(questionID)
            // The rest were answered on another device meanwhile.
            return .locked(remaining: [])
        }

        await appState.respondToClarifyForm(requestId: "conduit-push-batch1", answers: ["environment": "prod", "notes": "Window seat"])

        XCTAssertEqual(sent, ["environment"], "Nothing more goes once Hermes has every answer")
        let settled = try XCTUnwrap(clarifyCard(in: appState, requestId: "conduit-push-batch1"))
        XCTAssertEqual(settled.status, .answered, "Answered, not expired")
        XCTAssertEqual(settled.questions.map(\.status), [.answered, .answered, .answered])
        XCTAssertEqual(settled.questions[0].answer, "prod")
        XCTAssertNil(settled.questions[1].answer)
        XCTAssertNil(settled.questions[2].answer)
        XCTAssertNil(settled.error)
    }

    /// A question Hermes named by its id may go blank (Skip, a form's blank
    /// field, a spoken "skip"); a legacy single-question card, whose id is
    /// made up here, answers through a shape that takes no blank (#3080).
    func testALegacyCardsQuestionCannotBeLeftBlank() async throws {
        let (appState, _) = makeAppState()
        let legacy = ClarifyActivity(requestId: "conduit-push-legacy1", questions: [
            ClarifyQuestion(id: "q-local", question: "Which environment?", choices: [ClarifyChoice(label: "staging", value: "staging")], isSyntheticID: true)
        ])
        XCTAssertFalse(legacy.mayLeaveBlank(legacy.questions[0]))
        XCTAssertTrue(makeRelayBatchCard().mayLeaveBlank(makeRelayBatchCard().questions[0]))
        appState.messages = [
            ChatMessage(id: "clarify-legacy", role: .clarify, content: "relay", timestamp: "1", clarify: legacy)
        ]
        var sent: [String] = []
        appState.relayQuestionResponder = { _, questionID, answer in
            sent.append("\(questionID)=\(answer)")
            return .locked(remaining: nil)
        }

        await appState.respondToClarify(requestId: "conduit-push-legacy1", answer: nil)
        await appState.skipRemainingClarify(requestId: "conduit-push-legacy1")

        XCTAssertTrue(sent.isEmpty, "A legacy card's question waits for an answer")
        XCTAssertEqual(clarifyCard(in: appState, requestId: "conduit-push-legacy1")?.questions[0].status, .pending)

        appState.messages = [
            ChatMessage(id: "clarify-relay", role: .clarify, content: "relay", timestamp: "1", clarify: makeRelayBatchCard())
        ]
        await appState.respondToClarify(requestId: "conduit-push-batch1", questionId: "environment", answer: nil)

        XCTAssertEqual(sent, ["environment="])
        let form = try XCTUnwrap(clarifyCard(in: appState, requestId: "conduit-push-batch1"))
        XCTAssertTrue(form.questions[0].isSkipped, "Shown as Skipped")
        XCTAssertEqual(form.questions[1].status, .pending)
    }

    /// Any card's question can be skipped with its Skip button, and Skip
    /// all skips every one still open: each goes empty, as a form's blank
    /// field does, so Hermes goes on without it.
    func testAnyQuestionCanBeSkippedAndSkipAllSkipsTheRest() async throws {
        let (appState, _) = makeAppState()
        var choicesOnly = makeRelayBatchCard()
        choicesOnly.questions.removeLast()
        choicesOnly.questions.append(ClarifyQuestion(id: "region", question: "Which region?", choices: [ClarifyChoice(label: "east", value: "east"), ClarifyChoice(label: "west", value: "west")]))
        XCTAssertFalse(choicesOnly.isForm)
        appState.messages = [
            ChatMessage(id: "clarify-relay", role: .clarify, content: "relay", timestamp: "1", clarify: choicesOnly)
        ]
        var sent: [String] = []
        appState.relayQuestionResponder = { _, questionID, answer in
            sent.append("\(questionID)=\(answer)")
            return .locked(remaining: nil)
        }

        await appState.respondToClarify(requestId: "conduit-push-batch1", questionId: "environment", answer: nil)

        XCTAssertEqual(sent, ["environment="])
        var card = try XCTUnwrap(clarifyCard(in: appState, requestId: "conduit-push-batch1"))
        XCTAssertTrue(card.questions[0].isSkipped, "Shown as Skipped")
        XCTAssertTrue(card.questions.dropFirst().allSatisfy { $0.status == .pending })

        await appState.skipRemainingClarify(requestId: "conduit-push-batch1")

        XCTAssertEqual(sent, ["environment="] + card.questions.dropFirst().map { "\($0.id)=" }, "Only the questions still open, in order")
        card = try XCTUnwrap(clarifyCard(in: appState, requestId: "conduit-push-batch1"))
        XCTAssertTrue(card.questions.allSatisfy(\.isSkipped))

        // A form with nothing filled in, which Send can't send, is declined
        // with Skip all too.
        appState.messages = [
            ChatMessage(id: "clarify-form", role: .clarify, content: "relay", timestamp: "1", clarify: makeRelayBatchCard(requestId: "conduit-push-form1"))
        ]
        sent = []
        await appState.skipRemainingClarify(requestId: "conduit-push-form1")
        XCTAssertEqual(sent, ["environment=", "tests=", "notes="])
        XCTAssertTrue(try XCTUnwrap(clarifyCard(in: appState, requestId: "conduit-push-form1")).questions.allSatisfy(\.isSkipped))
    }

    /// Skip all shows for two open questions that may go blank, and on a
    /// form for its last one too, whose field has no Skip of its own (#3099
    /// review).
    func testSkipAllShowsForAFormsLastOpenField() {
        var form = makeRelayBatchCard()
        XCTAssertTrue(form.isForm)
        XCTAssertTrue(form.offersSkipAll)
        for index in form.questions.indices.dropLast() { form.questions[index].status = .answered }
        XCTAssertTrue(form.offersSkipAll, "One blank field left")
        form.questions[form.questions.count - 1].status = .answered
        XCTAssertFalse(form.offersSkipAll)

        var choicesOnly = makeRelayBatchCard()
        choicesOnly.questions.removeLast()
        choicesOnly.questions.append(ClarifyQuestion(id: "region", question: "Which region?", choices: [ClarifyChoice(label: "east", value: "east"), ClarifyChoice(label: "west", value: "west")]))
        XCTAssertFalse(choicesOnly.isForm)
        XCTAssertTrue(choicesOnly.offersSkipAll)
        for index in choicesOnly.questions.indices.dropLast() { choicesOnly.questions[index].status = .answered }
        XCTAssertFalse(choicesOnly.offersSkipAll, "One left has its own Skip")
    }

    // MARK: - Model helpers

    func testMultiSelectAnswerSerializationRoundTrips() throws {
        let wire = ClarifyQuestion.multiSelectAnswer(["unit", "ui"])
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(wire.utf8)) as? [String])
        XCTAssertEqual(decoded, ["unit", "ui"], "The wire form is a JSON array string, exactly what Hermes' batch parser accepts")
    }

    /// Issue 2570: a form keeps sending after another chat opens, and every
    /// answer still names the card's chat and its profile, never the chat
    /// on screen now.
    func testFormAnswersGoToTheCardsChatAfterAnotherChatOpens() async throws {
        final class Box { weak var appState: AppState? }
        let box = Box()
        var addressed: [(question: String?, session: String?, profile: String?)] = []
        var operations = ChatResumeLifecycleOperations.live
        operations.respondToClarification = { _, _, _, questionId, sessionId, profile in
            addressed.append((questionId, sessionId, profile))
            // The user opens another chat while the first answer goes.
            box.appState?.activeSessionId = "stored-b"
            box.appState?.messages = []
            let open = ["environment", "tests", "notes"].filter { id in !addressed.contains { $0.question == id } }
            return .accepted(remaining: open)
        }
        let defaults = makeScratchDefaults("ClarifyBatchStateTests")
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: operations,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        box.appState = appState
        appState.activeSessionId = "stored-a"
        appState.messages = [
            ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "1", clarify: makeBatchActivity())
        ]
        try await installConnectedClient(appState, socket: ClarifyFakeSocket(), transport: ClarifyFakeTransport())
        let cardProfile = appState.presentationProfile(for: "stored-a")

        await appState.respondToClarifyForm(requestId: "req-batch", answers: ["environment": "staging", "notes": "Window seat"])

        XCTAssertEqual(addressed.map(\.question), ["environment", "tests", "notes"], "The form keeps sending off screen")
        XCTAssertEqual(addressed.map(\.session), ["stored-a", "stored-a", "stored-a"], "Every answer names the card's chat")
        XCTAssertTrue(addressed.allSatisfy { $0.profile == cardProfile }, "…under the card's own profile")
        XCTAssertTrue(appState.liveClarifySubmissions.isEmpty, "Nothing is left counted as on its way")
    }

    /// Issue 2571: a relay answer still on its way keeps its question
    /// waiting, and when it was re-tapped anyway, the second send's late
    /// "already locked" never blanks the first answer the relay took.
    func testARelayAnswerOnItsWayKeepsItsWaitAndALateDuplicateKeepsTheAnswer() async throws {
        let (appState, _) = makeAppState()
        appState.messages = [
            ChatMessage(id: "clarify-relay", role: .clarify, content: "relay", timestamp: "1", clarify: makeRelayBatchCard())
        ]
        let firstSent = ClarifyGate(), releaseFirst = ClarifyGate()
        let secondSent = ClarifyGate(), releaseSecond = ClarifyGate()
        var calls = 0
        appState.relayQuestionResponder = { _, _, _ in
            calls += 1
            if calls == 1 {
                firstSent.signal()
                try await releaseFirst.wait("the first answer to be released")
                return .locked(remaining: nil)
            }
            secondSent.signal()
            try await releaseSecond.wait("the second answer to be released")
            return .questionAlreadyLocked
        }

        let first = Task { await appState.respondToClarify(requestId: "conduit-push-batch1", questionId: "environment", answer: "prod") }
        try await firstSent.wait("the first answer to be sent")
        XCTAssertEqual(appState.liveClarifySubmissions[appState.clarifySendKey("conduit-push-batch1")], 1)
        XCTAssertEqual(clarifyCard(in: appState, requestId: "conduit-push-batch1")?.questions[0].status, .submitting)

        // An earlier build's reopen offered the question again; the user
        // answers it a second time.
        appState.messages[0].clarify?.questions[0].status = .pending
        let second = Task { await appState.respondToClarify(requestId: "conduit-push-batch1", questionId: "environment", answer: "prod") }
        try await secondSent.wait("the second answer to be sent")
        XCTAssertEqual(appState.liveClarifySubmissions[appState.clarifySendKey("conduit-push-batch1")], 2)

        releaseFirst.signal()
        await first.value
        releaseSecond.signal()
        await second.value

        let settled = try XCTUnwrap(clarifyCard(in: appState, requestId: "conduit-push-batch1"))
        XCTAssertEqual(settled.questions[0].status, .answered)
        XCTAssertEqual(settled.questions[0].answer, "prod", "The answer the relay took stays shown")
        XCTAssertNil(appState.liveClarifySubmissions[appState.clarifySendKey("conduit-push-batch1")])
    }

    /// Issue 2571, gateway side: Hermes' resume still lists a question this
    /// process is answering, and it stays submitting rather than offered
    /// again; once nothing is on its way, the resume's word wins as before.
    func testAResumeKeepsAQuestionThisProcessIsStillAnswering() throws {
        let (appState, _) = makeAppState()
        var sending = makeBatchActivity()
        sending.questions[0].status = .submitting
        appState.messages = [
            ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "1", clarify: sending)
        ]
        appState.liveClarifySubmissions[appState.clarifySendKey("req-batch")] = 1

        appState.applyClarifyActivity(makeBatchActivity(), source: .authoritativeSnapshot)

        XCTAssertEqual(clarifyCard(in: appState, requestId: "req-batch")?.questions[0].status, .submitting)
        XCTAssertEqual(clarifyCard(in: appState, requestId: "req-batch")?.questions[1].status, .pending)

        appState.liveClarifySubmissions = [:]
        appState.applyClarifyActivity(makeBatchActivity(), source: .authoritativeSnapshot)

        XCTAssertEqual(clarifyCard(in: appState, requestId: "req-batch")?.questions[0].status, .pending)
    }

    /// #2601's review: an answer whose connection was replaced while it
    /// went settles nothing, and its question goes back to answerable
    /// rather than read Sending with nothing sending it. A form stopped by
    /// the takeover puts back the questions it never sent too.
    func testAnAnswerFencedOffByANewConnectionCanBeGivenAgain() async throws {
        final class Box { weak var appState: AppState? }
        let box = Box()
        var sent: [String?] = []
        var operations = ChatResumeLifecycleOperations.live
        operations.respondToClarification = { _, _, _, questionId, _, _ in
            sent.append(questionId)
            // The connection is replaced while the answer goes; a resume
            // on the new one kept the question's wait meanwhile.
            box.appState?.client = nil
            return .accepted(remaining: ["tests", "notes"])
        }
        let defaults = makeScratchDefaults("ClarifyBatchStateTests")
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: operations,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        box.appState = appState
        appState.activeSessionId = "stored-a"
        appState.messages = [
            ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "1", clarify: makeBatchActivity())
        ]
        try await installConnectedClient(appState, socket: ClarifyFakeSocket(), transport: ClarifyFakeTransport())

        await appState.respondToClarify(requestId: "req-batch", questionId: "environment", answer: "staging")

        XCTAssertEqual(sent, ["environment"])
        XCTAssertEqual(clarifyCard(in: appState, requestId: "req-batch")?.questions[0].status, .pending,
                       "The fenced answer's question can be answered again")
        XCTAssertTrue(appState.liveClarifySubmissions.isEmpty)

        sent = []
        try await installConnectedClient(appState, socket: ClarifyFakeSocket(), transport: ClarifyFakeTransport())
        await appState.respondToClarifyForm(requestId: "req-batch", answers: ["environment": "staging", "notes": "Window seat"])

        XCTAssertEqual(sent, ["environment"], "The rest isn't the replaced connection's to send")
        let card = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-batch"))
        XCTAssertEqual(card.questions.map(\.status), [.pending, .pending, .pending],
                       "Neither the fenced answer nor the unsent ones read Sending")
        XCTAssertTrue(appState.liveClarifySubmissions.isEmpty)
    }

    /// #2636's review: two answers of one card both fenced off. Whichever
    /// settles first waits on the other, and neither is left Sending.
    func testTwoFencedAnswersOfOneCardBothGoBackToAnswerable() throws {
        for lastIsFenced in [true, false] {
            let appState = makeAppState().appState
            var activity = makeBatchActivity()
            activity.questions[0].status = .submitting
            activity.questions[1].status = .submitting
            appState.messages = [
                ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "1", clarify: activity)
            ]
            let first = activity.questions[0].id
            let second = activity.questions[1].id
            appState.liveClarifySubmissions[appState.clarifySendKey("req-batch")] = 2

            // The first fenced send settles while the second is on its way.
            appState.endClarifySubmission(appState.clarifySendKey("req-batch"))
            appState.rearmStaleClarifyQuestions(appState.clarifySendKey("req-batch"), questionIds: [first])
            XCTAssertEqual(clarifyCard(in: appState, requestId: "req-batch")?.questions[0].status, .submitting,
                           "It waits while another send of its card is on its way")

            appState.endClarifySubmission(appState.clarifySendKey("req-batch"))
            if lastIsFenced {
                appState.rearmStaleClarifyQuestions(appState.clarifySendKey("req-batch"), questionIds: [second])
            }
            let card = try XCTUnwrap(clarifyCard(in: appState, requestId: "req-batch"))
            XCTAssertEqual(card.questions[0].status, .pending, "lastIsFenced: \(lastIsFenced)")
            if lastIsFenced {
                XCTAssertEqual(card.questions[1].status, .pending)
            }
            XCTAssertTrue(appState.staleClarifyQuestionIds.isEmpty)
            XCTAssertTrue(appState.liveClarifySubmissions.isEmpty)
        }
    }

    /// #2601's review: a form's answers count as on their way for the whole
    /// form, so a resume between two of its sends doesn't offer the rest.
    func testAFormCountsAsOnItsWayBetweenItsSends() async throws {
        final class Box { weak var appState: AppState? }
        let box = Box()
        var counts: [Int?] = []
        var operations = ChatResumeLifecycleOperations.live
        operations.respondToClarification = { _, requestId, _, questionId, _, _ in
            counts.append(box.appState.flatMap { $0.liveClarifySubmissions[$0.clarifySendKey(requestId)] })
            let open = ["environment", "tests", "notes"].drop { $0 != questionId }.dropFirst()
            return .accepted(remaining: Array(open))
        }
        let defaults = makeScratchDefaults("ClarifyBatchStateTests")
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: operations,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        box.appState = appState
        appState.activeSessionId = "stored-a"
        appState.messages = [
            ChatMessage(id: "clarify-req-batch", role: .clarify, content: "batch", timestamp: "1", clarify: makeBatchActivity())
        ]
        try await installConnectedClient(appState, socket: ClarifyFakeSocket(), transport: ClarifyFakeTransport())

        await appState.respondToClarifyForm(requestId: "req-batch", answers: ["environment": "staging", "notes": "Window seat"])

        XCTAssertEqual(counts, [2, 2, 2], "The form's own count stays while each answer goes")
        XCTAssertTrue(appState.liveClarifySubmissions.isEmpty, "…and goes with its last one")
    }

    func testRequestStatusDerivation() {
        var activity = makeBatchActivity()
        XCTAssertEqual(activity.status, .pending)

        activity.questions[0].status = .answered
        XCTAssertEqual(activity.status, .pending, "One locked sub-question never marks the card ANSWERED")

        activity.questions[1].status = .submitting
        XCTAssertEqual(activity.status, .submitting)

        activity.questions[1].status = .answered
        activity.questions[2].status = .answered
        XCTAssertEqual(activity.status, .answered)

        activity.questions[2].status = .error
        XCTAssertEqual(activity.status, .error, "An all-errored card reads TRY AGAIN")

        activity.questions[2].status = .pending
        activity.isExpired = true
        XCTAssertEqual(activity.status, .expired, "Expiry outranks every other state")
    }
}

// MARK: - Test doubles (mirrors the HermesClientTests fakes; internal to the
// ConduitTests target so AppStateDecisionFenceTests can reuse them)

final class ClarifyGate: @unchecked Sendable {
    private let lock = NSLock()
    private var signalled = false
    private var continuation: CheckedContinuation<Bool, Never>?

    func signal() {
        lock.lock()
        signalled = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: false)
    }

    func wait(
        _ phase: String,
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let timedOut = await withCheckedContinuation { continuation in
            lock.lock()
            if signalled {
                lock.unlock()
                continuation.resume(returning: false)
                return
            }
            self.continuation = continuation
            lock.unlock()
            Task<Void, Never>.detached(priority: .userInitiated) {
                try? await Task.sleep(for: .seconds(timeout))
                self.fireDeadline()
            }
        }
        if timedOut {
            XCTFail("Timed out after \(timeout)s waiting for \(phase)", file: file, line: line)
            throw ClarifyTestTimedOut(phase: phase)
        }
    }

    private func fireDeadline() {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        let signalled = self.signalled
        lock.unlock()
        if !signalled {
            continuation?.resume(returning: true)
        }
    }
}

private struct ClarifyTestTimedOut: Error {
    let phase: String
}

final class ClarifyFakeSocket: HermesWebSocket {
    var closeCode: URLSessionWebSocketTask.CloseCode = .invalid
    private(set) var sentTexts: [String] = []
    var onSend: (() -> Void)?
    private var receiveContinuation: CheckedContinuation<URLSessionWebSocketTask.Message, Error>?

    func resume() {}

    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        self.closeCode = closeCode
        frameLock.lock()
        let continuation = receiveContinuation
        receiveContinuation = nil
        frameLock.unlock()
        continuation?.resume(throwing: URLError(.networkConnectionLost))
    }

    /// When true, send completions are held until `releaseSends` — lets a
    /// test land an event while a reply frame is still in flight.
    var holdSendCompletion = false
    private var heldCompletions: [@Sendable (Error?) -> Void] = []
    var heldSendCount: Int { heldCompletions.count }

    func releaseSends(error: Error? = nil) {
        let held = heldCompletions
        heldCompletions = []
        held.forEach { $0(error) }
    }

    /// A gateway without `approval.pending` until the first
    /// `approval.respond`: the queue read a card without a request id makes
    /// before it answers is refused at once (-32601, so the answer goes by
    /// session as before) and kept out of `sentTexts` and `onSend`, so a
    /// test about what follows keeps its frame positions.
    var refusesApprovalPendingBeforeRespond = false
    private var sawApprovalRespond = false

    /// A gateway that refuses every request at once (-32601), for a test
    /// about what a connection does whose steps would otherwise wait out
    /// their timeouts on a socket that never answers. Kept out of
    /// `sentTexts` and `onSend`.
    var refusesEveryRequest = false
    /// The requests `refusesEveryRequest` refused, for a test about where
    /// they went.
    private(set) var refusedTexts: [String] = []

    func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable (Error?) -> Void) {
        if case .string(let text) = message {
            let request = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
            let method = request?["method"] as? String
            if method == "approval.respond" { sawApprovalRespond = true }
            if refusesEveryRequest, let id = request?["id"] as? Int {
                refusedTexts.append(text)
                completionHandler(nil)
                deliver(String(
                    decoding: try! JSONSerialization.data(withJSONObject: [
                        "jsonrpc": "2.0",
                        "id": id,
                        "error": ["code": -32601, "message": "unknown method: \(method ?? "")"]
                    ]),
                    as: UTF8.self
                ))
                return
            }
            if refusesApprovalPendingBeforeRespond, !sawApprovalRespond,
               method == "approval.pending", let id = request?["id"] as? Int {
                completionHandler(nil)
                deliver(String(
                    decoding: try! JSONSerialization.data(withJSONObject: [
                        "jsonrpc": "2.0",
                        "id": id,
                        "error": ["code": -32601, "message": "unknown method: approval.pending"]
                    ]),
                    as: UTF8.self
                ))
                return
            }
            sentTexts.append(text)
            onSend?()
        }
        if holdSendCompletion {
            heldCompletions.append(completionHandler)
        } else {
            completionHandler(nil)
        }
    }

    /// Frames delivered while the client's receive loop was between
    /// receive() calls. Without the buffer such a frame was dropped and the
    /// RPC waiting on it timed out (the fix #274 made in HermesClientTests).
    /// The receive loop and the test deliver on different executors, so the
    /// buffer and the parked continuation are guarded together.
    private var bufferedFrames: [String] = []
    private let frameLock = NSLock()

    /// Whether the client's receive loop is waiting on this socket now, so
    /// a test's `cancel` reaches it (one before the loop's first receive
    /// would find nothing to fail).
    var hasWaitingReceive: Bool {
        frameLock.lock()
        defer { frameLock.unlock() }
        return receiveContinuation != nil
    }

    func receive() async throws -> URLSessionWebSocketTask.Message {
        try await withCheckedThrowingContinuation { continuation in
            frameLock.lock()
            if !bufferedFrames.isEmpty {
                let frame = bufferedFrames.removeFirst()
                frameLock.unlock()
                continuation.resume(returning: .string(frame))
                return
            }
            receiveContinuation = continuation
            frameLock.unlock()
        }
    }

    func deliver(_ text: String) {
        frameLock.lock()
        guard let continuation = receiveContinuation else {
            bufferedFrames.append(text)
            frameLock.unlock()
            return
        }
        receiveContinuation = nil
        frameLock.unlock()
        continuation.resume(returning: .string(text))
    }
}

final class ClarifyFakeTransport: HermesWebSocketTransport {
    var nextSocket: (() -> ClarifyFakeSocket)?
    private var openCallbacks: [ObjectIdentifier: () -> Void] = [:]
    private var earlyOpenRequests = Set<ObjectIdentifier>()

    func makeSocket(
        request: URLRequest,
        onOpen: @escaping (any HermesWebSocket) -> Void,
        onCloseBeforeOpen: @escaping (any HermesWebSocket) -> Void
    ) -> any HermesWebSocket {
        let socket = nextSocket?() ?? ClarifyFakeSocket()
        openCallbacks[ObjectIdentifier(socket)] = { onOpen(socket) }
        if earlyOpenRequests.remove(ObjectIdentifier(socket)) != nil,
           let callback = openCallbacks.removeValue(forKey: ObjectIdentifier(socket)) {
            callback()
        }
        return socket
    }

    func invalidate() {}

    func open(_ socket: ClarifyFakeSocket) {
        let key = ObjectIdentifier(socket)
        if let callback = openCallbacks.removeValue(forKey: key) {
            callback()
        } else {
            earlyOpenRequests.insert(key)
        }
    }
}
