//
//  LocalLiveJobNoticeTests.swift
//  ConduitTests
//
//  A Local Live call that runs its own agent (Live > Local) has the fast
//  model on the front: a background job's result is news to it and must be
//  said, once, as the call's own turn. A Local Live call that hands each
//  utterance to Hermes (hermes_turns) still drops it: Hermes' reply is the
//  call's own turn and a notice said as well would be said twice.
//
//  The route itself is a pure function of what AppState reads off the call,
//  so these tests drive that same function rather than re-deciding here.
//

import AVFAudio
import XCTest
@testable import Conduit

@MainActor
final class LocalLiveJobNoticeTests: XCTestCase {
    private func settle(until done: () -> Bool, limit: Duration = .seconds(10)) async {
        let deadline = ContinuousClock.now.advanced(by: limit)
        while !done(), ContinuousClock.now < deadline { await Task.yield() }
    }

    private func makeSupervisor() -> VoiceBackgroundJobSupervisor {
        VoiceBackgroundJobSupervisor(backend: FakeVoiceJobBackend().backend, pollInterval: .seconds(3_600))
    }

    /// Availability the test opens by hand, so a call can be caught with no
    /// session yet: the window the microphone prompt and the handshake keep
    /// open (`start()` asks before it makes one).
    @MainActor
    private final class GatedAvailability {
        private var opened = false

        func wait() async {
            while !opened { await Task.yield() }
        }

        func open() { opened = true }
    }

    private static let model = "qwen3.8-omni-flash-realtime"

    /// A Local Live call on the real session seam, driven by a fake socket.
    private func makeLocalLiveController(
        agent: Bool,
        supervisor: VoiceBackgroundJobSupervisor,
        notificationCenter: NotificationCenter = NotificationCenter(),
        availability: (@MainActor () async throws -> GeminiLiveAvailability)? = nil
    ) -> (controller: GeminiLiveConversationController, session: LocalLiveSession,
          input: FakeGeminiLiveInput, tools: GeminiLiveToolBridge,
          sockets: () -> [FakeGeminiLiveSocket]) {
        let availability = availability ?? { .available(model: LocalLiveJobNoticeTests.model) }
        var sockets: [FakeGeminiLiveSocket] = []
        let session = LocalLiveSession(
            client: FakeLocalLiveConnection(),
            openSocket: { request in
                let socket = FakeGeminiLiveSocket(url: request.url!)
                sockets.append(socket)
                return socket
            },
            setupTimeout: .seconds(10),
            readinessTimeout: .seconds(60),
            keepaliveInterval: .seconds(3_600),
            reconnectDelay: { _ in }
        )
        if agent {
            session.agentSetup = { .init(instructions: "Be brief.", functions: []) }
        }
        let input = FakeGeminiLiveInput()
        let tools = GeminiLiveToolBridge(supervisor: supervisor, webSearch: nil, holdsJobCalls: false)
        let controller = GeminiLiveConversationController(
            makeSession: { session },
            availability: availability,
            tools: tools,
            input: input,
            output: FakeGeminiLiveOutput(),
            now: Date.init,
            headsetMute: HeadsetMicrophoneMute(system: FakeSystemInputMute()),
            notificationCenter: notificationCenter
        )
        return (controller, session, input, tools, { sockets })
    }

    /// The frame types the call has sent so far.
    private func frameTypes(_ socket: FakeGeminiLiveSocket) -> [String] {
        socket.sent.map { $0["type"] as? String ?? "" }
    }

    /// The server's setup and readiness check, as the app drives them.
    private func makeReady(_ session: LocalLiveSession, _ socket: FakeGeminiLiveSocket) async throws {
        socket.deliver(["type": "session.updated"])
        await settle(until: { frameTypes(socket).contains("response.create") })
        let check = try XCTUnwrap(socket.sent.last { $0["type"] as? String == "response.create" })
        let response = try XCTUnwrap(check["response"] as? [String: Any])
        let item = try XCTUnwrap((response["input"] as? [[String: Any]])?.first)
        let content = try XCTUnwrap((item["content"] as? [[String: Any]])?.first)
        let marker = try XCTUnwrap(content["text"] as? String)
        socket.deliver(["type": "conduit.turn", "turn_id": "ready", "text": marker])
        await settle(until: { session.state == .ready })
        // The check's response ends, so the call's own turns can go (issue 2524).
        socket.deliver(["type": "response.done"])
    }

    /// The call's own turns that carry `text`.
    private func turns(_ socket: FakeGeminiLiveSocket, containing text: String) -> [String] {
        socket.sent.compactMap { frame in
            guard frame["type"] as? String == "conversation.item.create",
                  let item = frame["item"] as? [String: Any],
                  let content = (item["content"] as? [[String: Any]])?.first,
                  let said = content["text"] as? String,
                  said.contains(text) else { return nil }
            return said
        }
    }

    /// Starts a job the way the call does, through its own `start_job`. Once
    /// `beginCall()` has run and the availability gate is open, the bridge
    /// knows the job is this call's. One started before that, while `start()`
    /// is still parked, is forgotten when `beginCall()` clears the call's own
    /// jobs, so its notice is an earlier call's carried over, like a job
    /// started directly on the supervisor, which the #4091 gate withholds.
    private func startAJob(through tools: GeminiLiveToolBridge) async {
        _ = await tools.handle(
            .init(id: UUID().uuidString, name: "start_job", arguments: ["instructions": "check the mail"])
        )
    }

    /// Finishes the job a `startAJob` started. Split from the start so a test
    /// can start it before a reconnect or an ending, and complete it after.
    private func finishAJob(_ supervisor: VoiceBackgroundJobSupervisor) {
        supervisor.observe(.messageComplete(sessionId: "st-1", messageId: nil, content: "3 unread.", reasoning: nil))
    }

    /// What AppState's `onNoticePending` does for this call, from the values
    /// it reads: the route decides, and only its `deliverAsUpdate` branch can
    /// settle a notice.
    private func handlePendingNotice(
        _ controller: GeminiLiveConversationController,
        supervisor: VoiceBackgroundJobSupervisor,
        configuredAgent: Bool
    ) {
        switch LocalLiveNoticeHandling.forCall(
            runsAgentTurns: controller.sessionRunsAgentTurns,
            sessionIsReady: controller.sessionIsReady,
            configuredAgent: configuredAgent
        ) {
        case .deliverAsUpdate:
            controller.deliverPendingJobUpdates()
        case .drop:
            supervisor.dropPendingNotices()
        }
    }

    // MARK: Routing

    func testTheRouteFollowsTheReadyConnectionAndOnlyUsesTheSettingBeforeThat() {
        // A ready connection is the truth: a call keeps the mode it
        // connected with, even if Settings was switched mid-conversation.
        XCTAssertEqual(LocalLiveNoticeHandling.forCall(runsAgentTurns: true, sessionIsReady: true, configuredAgent: true), .deliverAsUpdate)
        XCTAssertEqual(LocalLiveNoticeHandling.forCall(runsAgentTurns: true, sessionIsReady: true, configuredAgent: false), .deliverAsUpdate)
        XCTAssertEqual(LocalLiveNoticeHandling.forCall(runsAgentTurns: false, sessionIsReady: true, configuredAgent: true), .drop)
        XCTAssertEqual(LocalLiveNoticeHandling.forCall(runsAgentTurns: false, sessionIsReady: true, configuredAgent: false), .drop)

        // Before that, Settings says what the connection that arrives will
        // be. Agent mode keeps the notice for it; Classic drops it as it
        // always did (Hermes' own reply is the Classic turn).
        XCTAssertEqual(LocalLiveNoticeHandling.forCall(runsAgentTurns: false, sessionIsReady: false, configuredAgent: true), .deliverAsUpdate)
        XCTAssertEqual(LocalLiveNoticeHandling.forCall(runsAgentTurns: false, sessionIsReady: false, configuredAgent: false), .drop)
    }

    func testALocalLiveSessionSaysWhetherItsConnectionRunsAgentTurns() async throws {
        let agent = makeLocalLiveController(agent: true, supervisor: makeSupervisor())
        await agent.controller.start()
        await settle(until: { agent.sockets().isEmpty == false })
        let agentSocket = try XCTUnwrap(agent.sockets().first)
        XCTAssertFalse(agent.controller.sessionIsReady, "connecting: nothing can be sent yet")
        try await makeReady(agent.session, agentSocket)
        XCTAssertTrue(agent.session.runsAgentTurns)
        XCTAssertTrue(agent.controller.sessionRunsAgentTurns)
        XCTAssertTrue(agent.controller.sessionIsReady)
        agent.controller.stop()

        let plain = makeLocalLiveController(agent: false, supervisor: makeSupervisor())
        await plain.controller.start()
        await settle(until: { plain.sockets().isEmpty == false })
        let plainSocket = try XCTUnwrap(plain.sockets().first)
        try await makeReady(plain.session, plainSocket)
        XCTAssertFalse(plain.session.runsAgentTurns)
        XCTAssertFalse(plain.controller.sessionRunsAgentTurns)
        XCTAssertTrue(plain.controller.sessionIsReady)
        plain.controller.stop()
    }

    // MARK: Delivery

    func testALocalLiveAgentCallSaysAFinishedJobsResultOnce() async throws {
        let supervisor = makeSupervisor()
        let call = makeLocalLiveController(agent: true, supervisor: supervisor)
        await call.controller.start()
        await settle(until: { call.sockets().isEmpty == false })
        let socket = try XCTUnwrap(call.sockets().first)
        try await makeReady(call.session, socket)
        await startAJob(through: call.tools)
        finishAJob(supervisor)

        handlePendingNotice(call.controller, supervisor: supervisor, configuredAgent: true)
        await settle(until: { turns(socket, containing: "3 unread.").count == 1 })
        XCTAssertEqual(turns(socket, containing: "3 unread.").count, 1, "the result is said once, on this call")
        XCTAssertTrue(supervisor.jobs.first?.outcomeDelivered == true, "settled only once the socket took it")

        handlePendingNotice(call.controller, supervisor: supervisor, configuredAgent: true)
        call.controller.flushPendingTextIfIdle()
        await settle(until: { false }, limit: .milliseconds(150))
        XCTAssertEqual(turns(socket, containing: "3 unread.").count, 1, "never said twice")
        call.controller.stop()
    }

    /// Issue 4091: a notice that lands while the call has no session at all
    /// (microphone prompt, the handshake) is an earlier call's, since no
    /// model can start one yet. It waits for the user's first words on the
    /// ready connection, then is said once - not dropped as if the call were
    /// Classic.
    func testANoticeArrivingBeforeTheAgentCallHasAConnectionIsKeptForTheReadyOne() async throws {
        let gate = GatedAvailability()
        let supervisor = makeSupervisor()
        let call = makeLocalLiveController(agent: true, supervisor: supervisor, availability: {
            await gate.wait()
            return .available(model: LocalLiveJobNoticeTests.model)
        })
        let starting = Task { await call.controller.start() }
        await settle(until: { call.controller.isActive })
        XCTAssertTrue(call.controller.isActive, "the call is up; the session isn't made yet")
        XCTAssertFalse(call.controller.sessionIsReady)
        XCTAssertFalse(call.controller.sessionRunsAgentTurns, "no session to ask")

        await startAJob(through: call.tools)
        finishAJob(supervisor)
        handlePendingNotice(call.controller, supervisor: supervisor, configuredAgent: true)
        XCTAssertFalse(supervisor.jobs.first?.outcomeDelivered == true, "kept, not spent")
        XCTAssertTrue(call.sockets().isEmpty)

        gate.open()
        await starting.value
        await settle(until: { call.sockets().isEmpty == false })
        let socket = try XCTUnwrap(call.sockets().first)
        try await makeReady(call.session, socket)

        // Ready, but the user hasn't spoken: an earlier call's notice waits.
        await settle(until: { false }, limit: .milliseconds(150))
        XCTAssertTrue(turns(socket, containing: "3 unread.").isEmpty)
        XCTAssertFalse(supervisor.jobs.first?.outcomeDelivered == true)

        // The user speaks: the kept notice goes out, once.
        socket.deliver(["type": "conversation.item.input_audio_transcription.completed", "transcript": "hello"])
        await settle(until: { false }, limit: .milliseconds(150))
        handlePendingNotice(call.controller, supervisor: supervisor, configuredAgent: true)
        await settle(until: { turns(socket, containing: "3 unread.").count == 1 })
        XCTAssertEqual(turns(socket, containing: "3 unread.").count, 1, "said once, on the call it was kept for")
        XCTAssertTrue(supervisor.jobs.first?.outcomeDelivered == true)
        call.controller.stop()
    }

    func testALocalLiveAgentCallKeepsTheResultUntilItsConnectionIsReady() async throws {
        let supervisor = makeSupervisor()
        let call = makeLocalLiveController(agent: true, supervisor: supervisor)
        await call.controller.start()
        await settle(until: { call.sockets().isEmpty == false })
        let socket = try XCTUnwrap(call.sockets().first)
        await startAJob(through: call.tools)
        finishAJob(supervisor)

        // Still connecting: nothing can be sent, so nothing is spent.
        XCTAssertFalse(call.session.isReady)
        handlePendingNotice(call.controller, supervisor: supervisor, configuredAgent: true)
        XCTAssertTrue(turns(socket, containing: "3 unread.").isEmpty)
        XCTAssertFalse(supervisor.jobs.first?.outcomeDelivered == true)

        // Ready: the result goes out then, once.
        try await makeReady(call.session, socket)
        call.controller.deliverPendingJobUpdates()
        await settle(until: { turns(socket, containing: "3 unread.").count == 1 })
        XCTAssertEqual(turns(socket, containing: "3 unread.").count, 1)
        call.controller.stop()
    }

    /// A reconnect is a new connection to the same mode: the next ready
    /// session says the result once, and only then is it settled.
    func testALocalLiveAgentCallSaysTheResultOnceOnTheConnectionAfterAReconnect() async throws {
        let supervisor = makeSupervisor()
        let call = makeLocalLiveController(agent: true, supervisor: supervisor)
        await call.controller.start()
        await settle(until: { call.sockets().isEmpty == false })
        let socket = try XCTUnwrap(call.sockets().first)
        try await makeReady(call.session, socket)
        // The job is this call's before the connection drops: membership
        // must survive the replacement.
        await startAJob(through: call.tools)

        // The socket drops mid-call.
        socket.close()
        await settle(until: { !call.session.isReady })
        await settle(until: { call.sockets().count > 1 })
        XCTAssertFalse(call.session.isReady, "the new socket is still handshaking")

        finishAJob(supervisor)
        handlePendingNotice(call.controller, supervisor: supervisor, configuredAgent: true)
        XCTAssertTrue(turns(socket, containing: "3 unread.").isEmpty, "never the dropped socket")
        XCTAssertFalse(supervisor.jobs.first?.outcomeDelivered == true, "kept while reconnecting")

        let next = try XCTUnwrap(call.sockets().last)
        try await makeReady(call.session, next)
        await settle(until: { turns(next, containing: "3 unread.").count == 1 })
        XCTAssertEqual(turns(next, containing: "3 unread.").count, 1)
        XCTAssertTrue(turns(socket, containing: "3 unread.").isEmpty)
        call.controller.stop()
    }

    /// A send the socket never took goes back in the queue, and its job is
    /// not settled: the next ready connection says it, once.
    func testALocalLiveAgentCallKeepsTheResultWhenTheSendFails() async throws {
        let supervisor = makeSupervisor()
        let call = makeLocalLiveController(agent: true, supervisor: supervisor)
        await call.controller.start()
        await settle(until: { call.sockets().isEmpty == false })
        let socket = try XCTUnwrap(call.sockets().first)
        try await makeReady(call.session, socket)
        await startAJob(through: call.tools)
        finishAJob(supervisor)

        // The next send on this socket fails, as a socket that went away does.
        socket.upgradeRefusal = GeminiLiveServerClose(code: 1006, reason: "gone", isHTTPStatus: false)
        handlePendingNotice(call.controller, supervisor: supervisor, configuredAgent: true)
        await settle(until: { call.controller.pendingTextTurnCountForTesting == 1 })
        // Claimed (outcomeDelivered) but in flight: the requeued turn keeps it.
        XCTAssertTrue(turns(socket, containing: "3 unread.").isEmpty)

        await settle(until: { call.sockets().count > 1 })
        let next = try XCTUnwrap(call.sockets().last)
        try await makeReady(call.session, next)
        await settle(until: { turns(next, containing: "3 unread.").count == 1 })
        XCTAssertEqual(turns(next, containing: "3 unread.").count, 1)
        call.controller.stop()
    }

    func testALocalLiveAgentCallHoldsTheResultWhileTheAudioIsPaused() async throws {
        struct AlarmRinging: Error {}
        let center = NotificationCenter()
        let supervisor = makeSupervisor()
        let call = makeLocalLiveController(agent: true, supervisor: supervisor, notificationCenter: center)
        await call.controller.start()
        await settle(until: { call.sockets().isEmpty == false })
        let socket = try XCTUnwrap(call.sockets().first)
        try await makeReady(call.session, socket)

        call.input.startError = AlarmRinging()
        call.input.stop()
        call.input.onInterrupted?()
        XCTAssertTrue(call.controller.isAudioPausedForTesting)

        await startAJob(through: call.tools)
        finishAJob(supervisor)
        handlePendingNotice(call.controller, supervisor: supervisor, configuredAgent: true)
        XCTAssertTrue(turns(socket, containing: "3 unread.").isEmpty, "nothing is said over the alarm")
        XCTAssertFalse(supervisor.jobs.first?.outcomeDelivered == true, "still pending, not spent")

        call.input.startError = nil
        AudioSessionInterruption.ended(shouldResume: true).post(on: center)
        await settle(until: { !call.controller.isAudioPausedForTesting })
        call.controller.deliverPendingJobUpdates()
        await settle(until: { turns(socket, containing: "3 unread.").count == 1 })
        XCTAssertEqual(turns(socket, containing: "3 unread.").count, 1)
        call.controller.stop()
    }

    /// Ending: the call is closing, so the notice stays pending for Hermes
    /// to report rather than going out into a goodbye.
    func testALocalLiveAgentCallHoldsTheResultWhileItIsEnding() async throws {
        let supervisor = makeSupervisor()
        let call = makeLocalLiveController(agent: true, supervisor: supervisor)
        await call.controller.start()
        await settle(until: { call.sockets().isEmpty == false })
        let socket = try XCTUnwrap(call.sockets().first)
        try await makeReady(call.session, socket)

        // The job is this call's and running before the goodbye begins.
        await startAJob(through: call.tools)
        call.controller.requestEnd()
        XCTAssertTrue(call.controller.isEnding)
        finishAJob(supervisor)
        handlePendingNotice(call.controller, supervisor: supervisor, configuredAgent: true)
        XCTAssertNotNil(supervisor.jobs.first, "a real job, not a refused start")
        XCTAssertTrue(turns(socket, containing: "3 unread.").isEmpty)
        XCTAssertFalse(supervisor.jobs.first?.outcomeDelivered == true)
        XCTAssertEqual(call.controller.pendingTextTurnCountForTesting, 0, "not even queued for a call that is closing")
        call.controller.stop()
    }

    func testALocalLiveHermesTurnCallDropsTheNoticeWithoutSayingIt() async throws {
        let supervisor = makeSupervisor()
        let call = makeLocalLiveController(agent: false, supervisor: supervisor)
        await call.controller.start()
        await settle(until: { call.sockets().isEmpty == false })
        let socket = try XCTUnwrap(call.sockets().first)
        try await makeReady(call.session, socket)
        await startAJob(through: call.tools)
        finishAJob(supervisor)

        handlePendingNotice(call.controller, supervisor: supervisor, configuredAgent: false)
        await settle(until: { false }, limit: .milliseconds(150))
        XCTAssertTrue(turns(socket, containing: "3 unread.").isEmpty)
        XCTAssertTrue(supervisor.jobs.first?.outcomeDelivered == true, "consumed, as Classic always did")
        XCTAssertNil(supervisor.takePendingNotice(), "dropped, not left for another call")

        // A drop is not a queue: reconnecting doesn't replay it.
        socket.close()
        await settle(until: { call.sockets().count > 1 })
        let next = try XCTUnwrap(call.sockets().last)
        try await makeReady(call.session, next)
        call.controller.deliverPendingJobUpdates()
        await settle(until: { false }, limit: .milliseconds(150))
        XCTAssertTrue(turns(next, containing: "3 unread.").isEmpty, "never said on the next connection either")
        call.controller.stop()
    }

    /// Classic, still connecting: dropped as before — Hermes' reply is the
    /// Classic turn, so there is nothing to keep for it.
    func testALocalLiveClassicCallStillConnectingDropsTheNotice() async throws {
        let gate = GatedAvailability()
        let supervisor = makeSupervisor()
        let call = makeLocalLiveController(agent: false, supervisor: supervisor, availability: {
            await gate.wait()
            return .available(model: LocalLiveJobNoticeTests.model)
        })
        let starting = Task { await call.controller.start() }
        await settle(until: { call.controller.isActive })
        XCTAssertFalse(call.controller.sessionIsReady, "no session yet")

        await startAJob(through: call.tools)
        finishAJob(supervisor)
        handlePendingNotice(call.controller, supervisor: supervisor, configuredAgent: false)
        XCTAssertTrue(supervisor.jobs.first?.outcomeDelivered == true, "consumed")
        XCTAssertNil(supervisor.takePendingNotice())

        gate.open()
        await starting.value
        await settle(until: { call.sockets().isEmpty == false })
        let socket = try XCTUnwrap(call.sockets().first)
        try await makeReady(call.session, socket)
        await settle(until: { false }, limit: .milliseconds(150))
        XCTAssertTrue(turns(socket, containing: "3 unread.").isEmpty, "never said on a Classic call")
        call.controller.stop()
    }

    func testLocalLiveAgentSetupPassesCallbackWhenHermesCallsSupportedAndUsesSpeakerProfile() {
        let suite = "LocalLiveJobNoticeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }

        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.connection = HermesConnection(baseUrl: "https://example.com", ticket: "test-ticket")
        appState.setLocalLiveAgent(true)

        // Without Hermes Calls support, callback tool is absent.
        let withoutCallback = appState.localLiveAgentSetup()
        XCTAssertFalse(withoutCallback?.functions.contains { $0.name == GeminiLiveToolBridge.callMeWhenDoneDeclaration.name } ?? true)

        // With Hermes Calls supported, Local Live agent mode exposes the callback tool like Gemini/Grok.
        appState.setNotifierPluginStateForTesting(.reported(version: "0.48.0", capabilities: ["hermes-calls"]))
        let withCallback = appState.localLiveAgentSetup()
        XCTAssertTrue(withCallback?.functions.contains { $0.name == GeminiLiveToolBridge.callMeWhenDoneDeclaration.name } ?? false)

        // Verify Local Live client follows voiceCallSpeakerProfile (Bot Chat parity).
        appState.liveCallSpeaker = "atlas"
        XCTAssertEqual(appState.voiceCallSpeakerProfile, "atlas")
        appState.liveCallSpeaker = nil
    }

    func testLocalLiveAvailabilityTeardownInvalidatesBothInitialAndFallbackPersonaWrite() async throws {
        let suite = "LocalLiveJobNoticeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }

        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.connection = HermesConnection(baseUrl: "https://example.com", ticket: "test-ticket")
        appState.setLocalLiveAgent(true)
        appState.setLocalLivePersonalityEnabled(true)

        // Normal Bot Chat workspace fallback keeps the single claim valid and writes the persona.
        appState.liveCallBot = "atlas"
        appState.liveCallSpeaker = "atlas"
        var checkedSpeakers: [String] = []
        let fallbackResult = try await appState.resolveLocalLiveAvailability(
            status: {
                let speaker = appState.voiceCallSpeakerProfile
                checkedSpeakers.append(speaker)
                if speaker == "atlas" {
                    return SpeechServerVoiceStatus(unavailable: "No bot server")
                }
                return SpeechServerVoiceStatus(
                    response: ["available": true, "model_name": LocalLiveJobNoticeTests.model],
                    dashboardBaseURL: nil
                )
            },
            personality: { "Workspace SOUL" },
            webSearchAvailable: { false },
            prepareHostTools: {}
        )
        XCTAssertEqual(checkedSpeakers, ["atlas", appState.voiceCallProfile])
        if case .available(let model) = fallbackResult {
            XCTAssertEqual(model, LocalLiveJobNoticeTests.model)
        } else {
            XCTFail("expected available fallback result, got \(fallbackResult)")
        }
        XCTAssertEqual(appState.localLivePersonality, "Workspace SOUL")

        // Teardown during the initial check must invalidate BOTH the initial attempt and the retry.
        appState.localLivePersonality = nil
        appState.liveCallBot = "atlas"
        appState.liveCallSpeaker = "atlas"
        var attempts = 0
        _ = try await appState.resolveLocalLiveAvailability(
            status: {
                attempts += 1
                if attempts == 1 {
                    appState.closeLocalLiveConversation()
                    return SpeechServerVoiceStatus(unavailable: "Cancelled by teardown")
                }
                return SpeechServerVoiceStatus(
                    response: ["available": true, "model_name": LocalLiveJobNoticeTests.model],
                    dashboardBaseURL: nil
                )
            },
            personality: { "Stale SOUL after teardown" },
            webSearchAvailable: { true },
            prepareHostTools: {}
        )
        XCTAssertEqual(attempts, 2, "availabilityAsCallSpeaker retries once after teardown")
        XCTAssertNil(appState.localLivePersonality, "teardown must invalidate the retry's persona write too")
    }

    func testBackgroundVoiceInactivityGuardExcludesForegroundCarPlayAndNativeCalls() {
        let suite = "LocalLiveJobNoticeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }

        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        XCTAssertFalse(appState.shouldGuardBackgroundVoiceInactivity, "foreground is never guarded")

        _ = appState.handleScenePhase(.background)
        XCTAssertTrue(appState.shouldGuardBackgroundVoiceInactivity, "unpresented background call is guarded")

        appState.setCarPlayVoiceSurfaceActive(true)
        XCTAssertFalse(appState.shouldGuardBackgroundVoiceInactivity, "CarPlay surface is never auto-ended")
        appState.setCarPlayVoiceSurfaceActive(false)
        XCTAssertTrue(appState.shouldGuardBackgroundVoiceInactivity)

        appState.setNativeHermesCallAnswered(true)
        XCTAssertFalse(appState.shouldGuardBackgroundVoiceInactivity, "native CallKit call is never auto-ended")
        appState.setNativeHermesCallAnswered(false)
        XCTAssertTrue(appState.shouldGuardBackgroundVoiceInactivity)

        _ = appState.handleScenePhase(.active)
        XCTAssertFalse(appState.shouldGuardBackgroundVoiceInactivity, "returning to foreground disarms the guard")
    }

    // MARK: Poll-settled job replies (#5189)

    /// Issue 5189: when the liveness poll settles a background job whose
    /// completion event never arrived, a Local Live agent call reads its
    /// saved reply and sends the actual outcome to the fast model instead of
    /// the canned "Open it in Conduit to read the result." pointer.
    func testALocalLiveAgentCallSpeaksTheReplyOfAPollSettledJob() async throws {
        let fake = FakeVoiceJobBackend()
        fake.threadReply = "Build 42 passed all 18 checks."
        let supervisor = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600))
        supervisor.liveCallReadsReplies = true

        let call = makeLocalLiveController(agent: true, supervisor: supervisor)
        await call.controller.start()
        await settle(until: { call.sockets().isEmpty == false })
        let socket = try XCTUnwrap(call.sockets().first)
        try await makeReady(call.session, socket)

        await startAJob(through: call.tools)
        // Listed idle in session.active_list without a message.complete event.
        fake.liveRows = [LiveSessionStatus(runtimeSessionId: "rt-1", storedSessionId: "st-1", status: "idle")]
        await supervisor.pollOnce()

        XCTAssertEqual(supervisor.jobs.first?.status, .finished)
        XCTAssertEqual(supervisor.jobs.first?.result, "Build 42 passed all 18 checks.")

        handlePendingNotice(call.controller, supervisor: supervisor, configuredAgent: true)
        await settle(until: { turns(socket, containing: "Build 42 passed all 18 checks.").count == 1 })
        XCTAssertEqual(turns(socket, containing: "Build 42 passed all 18 checks.").count, 1)
        XCTAssertTrue(turns(socket, containing: "Open it in Conduit").isEmpty)
        call.controller.stop()
    }

    /// Issue 5189: Local Live agent mode enables `liveCallReadsReplies` on
    /// open and clears it on close, Hermes-turns mode leaves it off, and
    /// releasing or stopping an inactive sibling mode (such as Grok Live on
    /// CarPlay disconnect) never clears Local Live's flag.
    func testLiveCallReadsRepliesFollowsLocalLiveAgentAndSurvivesSiblingTeardown() {
        let suite = "LocalLiveJobNoticeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }

        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.connection = HermesConnection(baseUrl: "https://example.com", ticket: "test-ticket")
        appState.isConnected = true
        appState.setLocalLiveEnabled(true)

        // Hermes-turns mode (agent off) drops job notices, so it does not read replies on poll.
        appState.setLocalLiveAgent(false)
        XCTAssertTrue(appState.openLocalLiveConversation())
        XCTAssertFalse(appState.voiceBackgroundJobSupervisor.liveCallReadsReplies)
        appState.closeLocalLiveConversation()

        // Agent mode reads replies on poll so the fast model speaks the job outcome.
        appState.setLocalLiveAgent(true)
        XCTAssertTrue(appState.openLocalLiveConversation())
        XCTAssertTrue(appState.voiceBackgroundJobSupervisor.liveCallReadsReplies)

        // Inactive sibling teardowns (e.g. CarPlay releasing Grok Live) must not clear it.
        appState.releaseCarPlayGrokLive()
        XCTAssertTrue(appState.voiceBackgroundJobSupervisor.liveCallReadsReplies)
        appState.stopGrokLiveConversation()
        XCTAssertTrue(appState.voiceBackgroundJobSupervisor.liveCallReadsReplies)

        appState.closeLocalLiveConversation()
        XCTAssertFalse(appState.voiceBackgroundJobSupervisor.liveCallReadsReplies)
    }

    /// Sibling live modes (Gemini, Qwen, GPT-Live) also read poll-settled
    /// job replies while a call is up and clear the flag when closed.
    func testOtherLiveModesEnableAndClearLiveCallReadsReplies() {
        let suite = "LocalLiveJobNoticeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }

        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.connection = HermesConnection(baseUrl: "https://example.com", ticket: "test-ticket")
        appState.isConnected = true

        XCTAssertTrue(appState.openGeminiLiveConversation())
        XCTAssertTrue(appState.voiceBackgroundJobSupervisor.liveCallReadsReplies)
        appState.closeGeminiLiveConversation()
        XCTAssertFalse(appState.voiceBackgroundJobSupervisor.liveCallReadsReplies)

        XCTAssertTrue(appState.openQwenLiveConversation())
        XCTAssertTrue(appState.voiceBackgroundJobSupervisor.liveCallReadsReplies)
        appState.closeQwenLiveConversation()
        XCTAssertFalse(appState.voiceBackgroundJobSupervisor.liveCallReadsReplies)

        XCTAssertTrue(appState.openGPTLiveConversation())
        XCTAssertTrue(appState.voiceBackgroundJobSupervisor.liveCallReadsReplies)
        appState.closeGPTLiveConversation()
        XCTAssertFalse(appState.voiceBackgroundJobSupervisor.liveCallReadsReplies)
    }

    /// A newer approval event arriving while `pollOnce()` awaits the saved
    /// reply must abort stale poll settlement rather than overwriting the
    /// job's `.needsInput` state with `.finished`.
    func testPollDoesNotOverwriteApprovalArrivingDuringReplyRead() async {
        let fake = FakeVoiceJobBackend()
        fake.threadReply = "Stale earlier reply."
        let supervisor = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600))
        supervisor.liveCallReadsReplies = true

        _ = await supervisor.startJob(instructions: "deploy the release")
        fake.liveRows = [LiveSessionStatus(runtimeSessionId: "rt-1", storedSessionId: "st-1", status: "idle")]
        fake.onLatestReply = {
            supervisor.observe(.approval(
                sessionId: "rt-1",
                activity: ApprovalActivity(
                    sessionId: "rt-1",
                    requestId: "req-1",
                    command: "deploy",
                    description: "Run deploy?",
                    choices: nil,
                    allowPermanent: false,
                    smartDenied: false,
                    status: .pending,
                    choice: nil,
                    error: nil
                )
            ))
        }

        await supervisor.pollOnce()

        XCTAssertEqual(supervisor.jobs.first?.status, .needsInput)
        XCTAssertEqual(supervisor.jobs.first?.waitingApproval?.requestId, "req-1")
        XCTAssertNil(supervisor.jobs.first?.result)
    }

    /// Toggling Local Live agent mode mid-handshake or before a reconnect
    /// reconciles `liveCallReadsReplies` from the committed session mode on
    /// readiness (and drops pending notices if the ready connection runs
    /// Hermes turns).
    func testSessionReadyAndReconnectReconcileCommittedLocalLiveMode() async throws {
        let supervisor = makeSupervisor()
        var configuredAgent = true
        var sockets: [FakeGeminiLiveSocket] = []
        let session = LocalLiveSession(
            client: FakeLocalLiveConnection(),
            openSocket: { request in
                let socket = FakeGeminiLiveSocket(url: request.url!)
                sockets.append(socket)
                return socket
            },
            setupTimeout: .seconds(10),
            readinessTimeout: .seconds(60),
            keepaliveInterval: .seconds(3_600),
            reconnectDelay: { _ in }
        )
        let tools = GeminiLiveToolBridge(supervisor: supervisor, webSearch: nil, holdsJobCalls: false)
        let controller = GeminiLiveConversationController(
            makeSession: { session },
            availability: { .available(model: LocalLiveJobNoticeTests.model) },
            tools: tools,
            input: FakeGeminiLiveInput(),
            output: FakeGeminiLiveOutput(),
            now: Date.init,
            headsetMute: HeadsetMicrophoneMute(system: FakeSystemInputMute()),
            notificationCenter: NotificationCenter()
        )
        let syncFlag: @MainActor () -> Void = {
            supervisor.liveCallReadsReplies = LocalLiveNoticeHandling.forCall(
                runsAgentTurns: controller.sessionRunsAgentTurns,
                sessionIsReady: controller.sessionIsReady,
                configuredAgent: configuredAgent
            ) == .deliverAsUpdate
        }
        session.agentSetup = {
            let setup: LocalLiveProtocol.AgentSetup? = configuredAgent ? .init(instructions: "Be brief.", functions: []) : nil
            syncFlag()
            return setup
        }
        controller.onSessionReady = {
            syncFlag()
            if !controller.sessionRunsAgentTurns {
                supervisor.dropPendingNotices()
            }
        }

        await controller.start()
        await settle(until: { !sockets.isEmpty })
        let firstSocket = try XCTUnwrap(sockets.first)
        XCTAssertTrue(supervisor.liveCallReadsReplies)

        // User turns agent mode off while the agent handshake is still in flight.
        configuredAgent = false
        syncFlag()
        XCTAssertFalse(supervisor.liveCallReadsReplies, "pre-ready sync read the toggled setting")

        // Readiness restores the flag from the committed agent connection.
        try await makeReady(session, firstSocket)
        XCTAssertTrue(controller.sessionRunsAgentTurns)
        XCTAssertTrue(supervisor.liveCallReadsReplies, "ready agent connection restores reply-reading")

        // Reconnect picks up the toggled-off Hermes-turns setting and drops pending notices.
        await startAJob(through: tools)
        finishAJob(supervisor)
        firstSocket.close()
        await settle(until: { sockets.count > 1 })
        let secondSocket = try XCTUnwrap(sockets.last)
        XCTAssertFalse(supervisor.liveCallReadsReplies, "reconnect agentSetup synced to Hermes turns")

        // Even if toggled back on mid-handshake, ready Hermes-turns connection stays off and drops the notice.
        configuredAgent = true
        syncFlag()
        XCTAssertTrue(supervisor.liveCallReadsReplies)
        try await makeReady(session, secondSocket)
        XCTAssertFalse(controller.sessionRunsAgentTurns)
        XCTAssertFalse(supervisor.liveCallReadsReplies, "ready Hermes-turns connection clears reply-reading")
        await settle(until: { false }, limit: .milliseconds(150))
        XCTAssertTrue(turns(secondSocket, containing: "3 unread.").isEmpty, "Hermes-turns connection dropped the notice before drain")
        controller.stop()
    }
}
