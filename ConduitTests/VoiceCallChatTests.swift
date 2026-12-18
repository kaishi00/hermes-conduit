//
//  VoiceCallChatTests.swift
//  ConduitTests
//
//  An unattached live call keeps its requests in the chat its first one
//  made (#1250).
//

import XCTest
@testable import Conduit

@MainActor
extension VoiceConversationControllerTests {
    /// An unattached live call: no chat until its first ordinary job.
    private func makeUnattachedCall() -> (VoiceBackgroundJobSupervisor, FakeVoiceJobBackend) {
        let fake = FakeVoiceJobBackend()
        let supervisor = VoiceBackgroundJobSupervisor(
            backend: fake.backend,
            pollInterval: .seconds(3_600),
            threadWaitInterval: .milliseconds(5)
        )
        supervisor.liveCallTranscript = { [] }
        supervisor.beginLiveCall()
        return (supervisor, fake)
    }

    private func waitForCallChat(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async -> Bool {
        for _ in 0..<400 where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
        if condition() { return true }
        XCTFail("Timed out waiting for the condition", file: file, line: line)
        return false
    }

    func testAnUnattachedCallsFirstOrdinaryJobBecomesTheCallsChat() async {
        let (supervisor, fake) = makeUnattachedCall()
        var adopted: [VoiceThreadTarget] = []
        supervisor.onCallChatAdopted = { adopted.append($0) }

        _ = await supervisor.startJob(instructions: "plan the trip to Lisbon", joinsCall: true)

        XCTAssertEqual(fake.created, 1)
        XCTAssertEqual(supervisor.liveThread?.runtimeSessionID, "rt-1")
        XCTAssertEqual(supervisor.liveThread?.storedSessionID, "st-1")
        XCTAssertEqual(supervisor.liveThread?.title, "plan the trip to Lisbon")
        XCTAssertEqual(adopted.map(\.runtimeSessionID), ["rt-1"])
        XCTAssertEqual(supervisor.callChatJobID, supervisor.jobs.first?.id)

        // The next request is that chat's next turn, once the job is done.
        fake.threadBusy = true
        let next = supervisor.startThreadTurn(request: "and book the hotel")
        XCTAssertNotNil(next.jobID)
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertTrue(fake.threadSubmissions.isEmpty, "it waits for the job running in the chat")
        fake.threadBusy = false
        supervisor.observe(.messageComplete(sessionId: "rt-1", messageId: nil, content: "Here's the plan.", reasoning: nil))
        XCTAssertEqual(supervisor.jobs.first?.status, .finished)
        guard await waitForCallChat({ !fake.threadSubmissions.isEmpty }) else { return }
        XCTAssertEqual(fake.threadSubmissions.first?.0, "rt-1")
        XCTAssertEqual(fake.threadSubmissions.first?.1, "(voice) and book the hotel")
        XCTAssertEqual(fake.created, 1, "no second session")

        // The turn's own reply is the turn's, not the finished job's.
        supervisor.observe(.messageComplete(sessionId: "rt-1", messageId: nil, content: "Booked.", reasoning: nil))
        XCTAssertEqual(supervisor.jobs.last?.status, .finished)
        XCTAssertEqual(supervisor.jobs.last?.result, "Booked.")
        XCTAssertEqual(supervisor.jobs.first?.result, "Here's the plan.")
    }

    func testOnlyOrdinaryWorkInARunningUnattachedCallMakesTheCallsChat() async {
        // Background, quick or another profile's work: still a job of its own.
        let (supervisor, fake) = makeUnattachedCall()
        _ = await supervisor.startJob(instructions: "research flights in the background")
        XCTAssertNil(supervisor.liveThread)
        fake.profileTargets = ["fam": .other("fam")]
        _ = await supervisor.startJob(instructions: "check the lights", profile: "fam", joinsCall: true)
        XCTAssertNil(supervisor.liveThread, "another profile's job is never the call's chat")

        // Classic and other callers outside a live call never attach.
        let fakeClassic = FakeVoiceJobBackend()
        let classic = VoiceBackgroundJobSupervisor(backend: fakeClassic.backend, pollInterval: .seconds(3_600))
        _ = await classic.startJob(instructions: "check the server", joinsCall: true)
        XCTAssertNil(classic.liveThread)

        // A failed start leaves the call unattached.
        let (failing, failingFake) = makeUnattachedCall()
        failingFake.submitError = URLError(.notConnectedToInternet)
        _ = await failing.startJob(instructions: "check the server", joinsCall: true)
        XCTAssertNil(failing.liveThread)

        // A call attached to a chat keeps it.
        let (attached, _) = makeUnattachedCall()
        let chat = VoiceThreadTarget(runtimeSessionID: "rt-chat", storedSessionID: "st-chat", title: "Build")
        attached.attachLiveThread(chat)
        _ = await attached.startJob(instructions: "check the server", joinsCall: true)
        XCTAssertEqual(attached.liveThread, chat)

        // Hanging up lets go of it.
        let (ended, _) = makeUnattachedCall()
        _ = await ended.startJob(instructions: "check the server", joinsCall: true)
        XCTAssertNotNil(ended.liveThread)
        ended.detachLiveThread()
        XCTAssertNil(ended.liveThread)
        XCTAssertNil(ended.callChatJobID)
    }

    func testHangingUpLetsGoOfTheCallsChatRequest() async {
        // Still running at hang-up: its reply is the chat's, never a later
        // call's notice, and the chat's events aren't its any more.
        let (supervisor, _) = makeUnattachedCall()
        _ = await supervisor.startJob(instructions: "plan the trip", joinsCall: true)
        supervisor.detachLiveThread()
        XCTAssertEqual(supervisor.jobs.first?.isDetachedThreadTurn, true)
        XCTAssertEqual(supervisor.jobs.first?.status, .running, "a request Hermes took isn't cancelled")
        XCTAssertTrue(supervisor.listedJobs.isEmpty, "a later call doesn't list it")
        XCTAssertNil(supervisor.backgroundJob(numbered: 1), "nor reach it by number")

        supervisor.beginLiveCall()
        supervisor.observe(.messageComplete(sessionId: "rt-1", messageId: "m1", content: "Plan.", reasoning: nil))
        XCTAssertNil(supervisor.takePendingNotice(), "a later call doesn't hear it")
    }

    func testAReplayedReplyOfTheCallsChatRequestIsNotTypedContext() async {
        let (supervisor, fake) = makeUnattachedCall()
        _ = await supervisor.startJob(instructions: "plan the trip", joinsCall: true)
        supervisor.observe(.messageComplete(sessionId: "rt-1", messageId: "m1", content: "Plan.", reasoning: nil))
        _ = supervisor.takePendingNotice()
        fake.threadPrompt = "plan the trip"

        // A reconnect replays it.
        supervisor.observe(.messageComplete(sessionId: "rt-1", messageId: "m1", content: "Plan.", reasoning: nil))

        XCTAssertNil(supervisor.takePendingChatContext())
    }

    func testALateReplyOfThePollSettledCallsChatRequestIsNotTheNextTurns() async {
        let (supervisor, fake) = makeUnattachedCall()
        supervisor.liveCallReadsReplies = true
        _ = await supervisor.startJob(instructions: "plan the trip", joinsCall: true)
        fake.threadBusy = true
        let next = supervisor.startThreadTurn(request: "and book the hotel")
        XCTAssertNotNil(next.jobID)
        // The first request's completion is missed: the poll settles it.
        fake.threadReply = "Plan."
        await supervisor.pollOnce()
        fake.threadBusy = false
        await supervisor.pollOnce()
        XCTAssertEqual(supervisor.jobs.first?.status, .finished)
        guard await waitForCallChat({ !fake.threadSubmissions.isEmpty }) else { return }

        // A reconnect replays that completion after the next turn is sent.
        supervisor.observe(.messageComplete(sessionId: "rt-1", messageId: "m1", content: "Plan.", reasoning: nil))
        XCTAssertEqual(supervisor.jobs.first(where: { $0.id == next.jobID })?.status.isActive, true, "the old reply isn't the new turn's")

        supervisor.observe(.messageComplete(sessionId: "rt-1", messageId: "m2", content: "Booked.", reasoning: nil))
        XCTAssertEqual(supervisor.jobs.first(where: { $0.id == next.jobID })?.result, "Booked.")
    }

    func testCancellingTheCallsChatRequestLetsTheNextTurnGoIn() async {
        let (supervisor, fake) = makeUnattachedCall()
        _ = await supervisor.startJob(instructions: "plan the trip", joinsCall: true)
        guard let first = supervisor.jobs.first?.id else { return XCTFail("no job") }
        XCTAssertNotNil(supervisor.startThreadTurn(request: "and book the hotel").jobID)
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(fake.threadSubmissions.isEmpty, "it waits for the first request")

        _ = await supervisor.cancel(jobID: first)

        guard await waitForCallChat({ !fake.threadSubmissions.isEmpty }) else { return }
        XCTAssertEqual(fake.threadSubmissions.first?.0, "rt-1")
    }

    func testAReplayedReplyWithNoIdOfTheCallsChatRequestIsNotTheNextTurns() async {
        let (supervisor, fake) = makeUnattachedCall()
        _ = await supervisor.startJob(instructions: "plan the trip", joinsCall: true)
        supervisor.observe(.messageComplete(sessionId: "rt-1", messageId: nil, content: "Plan.", reasoning: nil))
        let next = supervisor.startThreadTurn(request: "and book the hotel")
        guard await waitForCallChat({ !fake.threadSubmissions.isEmpty }) else { return }

        supervisor.observe(.messageComplete(sessionId: "rt-1", messageId: nil, content: "Plan.", reasoning: nil))
        XCTAssertEqual(supervisor.jobs.first(where: { $0.id == next.jobID })?.status.isActive, true)
        supervisor.observe(.messageComplete(sessionId: "rt-1", messageId: nil, content: "Booked.", reasoning: nil))
        XCTAssertEqual(supervisor.jobs.first(where: { $0.id == next.jobID })?.result, "Booked.")
    }

    func testAFirstRequestLeftRunningAtHangUpDoesNotCountAgainstTheNextCall() async {
        let (supervisor, _) = makeUnattachedCall()
        _ = await supervisor.startJob(instructions: "plan the trip", joinsCall: true)
        XCTAssertEqual(supervisor.activeJobCount, 1)
        supervisor.detachLiveThread()
        XCTAssertEqual(supervisor.activeJobCount, 0)
    }

    func testANewRequestWaitsOnTheCallsChatRequestsQuestion() async {
        let (supervisor, fake) = makeUnattachedCall()
        _ = await supervisor.startJob(instructions: "clean the logs", joinsCall: true)
        let approval = ApprovalActivity(
            sessionId: "rt-1",
            command: "rm -rf /var/log/old",
            description: "Delete old logs",
            choices: nil,
            allowPermanent: false,
            smartDenied: false,
            status: .pending,
            choice: nil,
            error: nil
        )
        supervisor.observe(.approval(sessionId: "rt-1", activity: approval))
        XCTAssertEqual(supervisor.jobs.first?.status, .needsInput)

        let next = supervisor.startThreadTurn(request: "and the caches")
        XCTAssertNil(next.jobID, "Hermes is paused in the chat until the user answers")
        XCTAssertTrue(fake.threadSubmissions.isEmpty)
    }

    func testTheCallsChatRequestCountsAsOneOfTheChatsThree() async {
        let (supervisor, fake) = makeUnattachedCall()
        fake.threadBusy = true
        _ = await supervisor.startJob(instructions: "plan the trip", joinsCall: true)
        XCTAssertNotNil(supervisor.startThreadTurn(request: "and book the hotel").jobID)
        XCTAssertNotNil(supervisor.startThreadTurn(request: "and the car").jobID)
        let fourth = supervisor.startThreadTurn(request: "and the dinner")
        XCTAssertNil(fourth.jobID, "three in flight with the first request")
        XCTAssertNotNil(fourth.refusal)
    }

    func testTheCallsChatRequestsResultIsToldAsTheChatsReply() async {
        let (supervisor, _) = makeUnattachedCall()
        _ = await supervisor.startJob(instructions: "plan the trip", joinsCall: true)
        supervisor.observe(.messageComplete(sessionId: "rt-1", messageId: "m1", content: "Here's the plan.", reasoning: nil))
        guard case .submit(let prompt, _)? = supervisor.takePendingNotice() else { return XCTFail("the result is handed back") }
        XCTAssertTrue(prompt.hasPrefix("[The reply came in the chat;"))
    }

    func testARequestSaidWhileTheCallsChatIsMadeJoinsThatChat() async {
        let (supervisor, fake) = makeUnattachedCall()
        fake.parksCreate = true
        var firstID: UUID?
        let first = Task { await supervisor.startJob(instructions: "plan the trip", joinsCall: true) { firstID = $0 } }
        await fake.createParked.waitUntil(1)
        XCTAssertNotNil(firstID)
        var secondID: UUID?
        let second = Task { await supervisor.startJob(instructions: "and book the hotel", joinsCall: true) { secondID = $0 } }
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(secondID, "it waits for the chat being made")
        fake.releaseCreate()
        _ = await first.value
        _ = await second.value

        XCTAssertEqual(fake.created, 1, "one chat for both")
        XCTAssertEqual(supervisor.liveThread?.runtimeSessionID, "rt-1")
        XCTAssertEqual(supervisor.jobs.first { $0.id == secondID }?.isThreadTurn, true, "the second is the chat's next turn")
    }

    func testAFirstJobThatFinishesStartingAfterTheHangUpAttachesNothing() async {
        let (supervisor, fake) = makeUnattachedCall()
        fake.parksCreate = true
        var firstID: UUID?
        let first = Task { await supervisor.startJob(instructions: "plan the trip", joinsCall: true) { firstID = $0 } }
        await fake.createParked.waitUntil(1)
        XCTAssertNotNil(firstID)
        supervisor.detachLiveThread()
        fake.releaseCreate()
        _ = await first.value
        XCTAssertNil(supervisor.liveThread)
        XCTAssertNil(supervisor.callChatJobID)
        XCTAssertTrue(supervisor.listedJobs.isEmpty, "the ended call's first request isn't the next call's job")

        // The next call makes its own chat.
        supervisor.beginLiveCall()
        _ = await supervisor.startJob(instructions: "check the server", joinsCall: true)
        XCTAssertEqual(supervisor.liveThread?.runtimeSessionID, "rt-2")
    }

    func testARequestWaitingForTheCallsChatAtHangUpGoesToItOnceFree() async {
        let (supervisor, fake) = makeUnattachedCall()
        supervisor.holdBackgroundTime = { _ in {} }
        fake.parksCreate = true
        let first = Task { await supervisor.startJob(instructions: "plan the trip", joinsCall: true) }
        await fake.createParked.waitUntil(1)
        let second = Task { await supervisor.startJob(instructions: "and book the hotel", joinsCall: true) }
        try? await Task.sleep(for: .milliseconds(20))
        supervisor.detachLiveThread()
        fake.releaseCreate()
        _ = await first.value
        let reply = await second.value

        XCTAssertEqual(reply, "The call ended; Hermes takes this request in the chat once it's free.")
        XCTAssertEqual(fake.created, 1, "no chat of its own")
        XCTAssertNil(supervisor.liveThread, "the ended call attaches nothing")
        // The queue looked at it and held it.
        guard await waitForCallChat({ supervisor.threadTurnsHeldPasses > 0 }) else { return }
        XCTAssertTrue(fake.threadSubmissions.isEmpty, "the first request still runs there")

        // Issue 3185: it goes in after the request that made the chat.
        supervisor.observe(.messageComplete(sessionId: "rt-1", messageId: nil, content: "Planned.", reasoning: nil))
        guard await waitForCallChat({ fake.threadSubmissions.count == 1 }) else { return }
        XCTAssertEqual(fake.threadSubmissions.first?.1, "(voice) and book the hotel")
        XCTAssertNil(supervisor.takePendingNotice())
        supervisor.reset()
    }

    func testTheCallsChatJobTakesFollowUpsWhileItRuns() async {
        let (supervisor, _) = makeUnattachedCall()
        _ = await supervisor.startJob(instructions: "plan the trip", joinsCall: true)
        let jobID = supervisor.jobs.first?.id
        XCTAssertEqual(supervisor.threadFollowUpTarget(), jobID)

        supervisor.observe(.messageComplete(sessionId: "rt-1", messageId: nil, content: "Done.", reasoning: nil))
        XCTAssertNil(supervisor.threadFollowUpTarget(), "a finished job takes no follow-up")
    }

    func testATurnTypedInTheCallsChatAfterItsJobReachesTheCall() async {
        let (supervisor, fake) = makeUnattachedCall()
        _ = await supervisor.startJob(instructions: "plan the trip", joinsCall: true)
        supervisor.observe(.messageComplete(sessionId: "rt-1", messageId: "m1", content: "Plan.", reasoning: nil))
        _ = supervisor.takePendingNotice()
        fake.threadPrompt = "make it three days"

        supervisor.observe(.messageComplete(sessionId: "rt-1", messageId: "m2", content: "Three days it is.", reasoning: nil))

        XCTAssertTrue(supervisor.takePendingChatContext()?.contains("Three days it is.") == true)
        XCTAssertEqual(supervisor.jobs.first?.result, "Plan.", "the settled job keeps its own result")
    }

    func testTheCallsChatLearnsItsStoredIDWithItsJob() async {
        let (supervisor, fake) = makeUnattachedCall()
        fake.storedIDs = false
        var adopted: [VoiceThreadTarget] = []
        supervisor.onCallChatAdopted = { adopted.append($0) }
        _ = await supervisor.startJob(instructions: "plan the trip", joinsCall: true)
        XCTAssertNil(supervisor.liveThread?.storedSessionID)

        fake.liveRows = [LiveSessionStatus(runtimeSessionId: "rt-1", storedSessionId: "st-late", status: "working")]
        await supervisor.pollOnce()

        XCTAssertEqual(supervisor.liveThread?.storedSessionID, "st-late")
        XCTAssertEqual(adopted.map(\.storedSessionID), [nil, "st-late"])
    }

    func testGeminiStartJobInAnUnattachedCallGoesToTheChatOfTheFirst() async {
        let (supervisor, fake) = makeUnattachedCall()
        let bridge = GeminiLiveToolBridge(supervisor: supervisor)

        _ = await bridge.handle(GeminiLiveProtocol.FunctionCall(id: "call_1", name: "start_job", arguments: ["instructions": "plan the trip"]))
        XCTAssertEqual(supervisor.liveThread?.runtimeSessionID, "rt-1")
        supervisor.observe(.messageComplete(sessionId: "rt-1", messageId: nil, content: "Plan.", reasoning: nil))
        _ = bridge.pendingUpdates()

        _ = await bridge.handle(GeminiLiveProtocol.FunctionCall(id: "call_2", name: "start_job", arguments: ["instructions": "and book the hotel"]))
        guard await waitForCallChat({ !fake.threadSubmissions.isEmpty }) else { return }
        XCTAssertEqual(fake.threadSubmissions.first?.0, "rt-1")
        XCTAssertEqual(fake.created, 1)

        // Asked-for background work still runs apart.
        _ = await bridge.handle(GeminiLiveProtocol.FunctionCall(id: "call_3", name: "start_job", arguments: ["instructions": "research flights in the background"]))
        XCTAssertEqual(fake.created, 2)
        XCTAssertEqual(supervisor.liveThread?.runtimeSessionID, "rt-1")
    }

    func testGeminiBackgroundWorkFirstLeavesTheCallUnattached() async {
        let (supervisor, fake) = makeUnattachedCall()
        let bridge = GeminiLiveToolBridge(supervisor: supervisor)

        _ = await bridge.handle(GeminiLiveProtocol.FunctionCall(id: "call_1", name: "start_job", arguments: ["instructions": "Quick: what's on my calendar"]))
        XCTAssertNil(supervisor.liveThread, "quick work runs apart")
        _ = await bridge.handle(GeminiLiveProtocol.FunctionCall(id: "call_2", name: "start_job", arguments: ["instructions": "plan the trip"]))
        XCTAssertEqual(supervisor.liveThread?.runtimeSessionID, "rt-2", "the first ordinary request makes the chat")
        XCTAssertEqual(fake.created, 2)
    }

    func testGPTLiveDelegationsInAnUnattachedCallGoToTheChatOfTheFirst() async {
        let (supervisor, fake) = makeUnattachedCall()
        let bridge = GPTLiveDelegationBridge(supervisor: supervisor)

        _ = await bridge.handleDelegation(id: "del_1", request: "plan the trip")
        XCTAssertEqual(supervisor.liveThread?.runtimeSessionID, "rt-1")

        // While it runs, a correction goes into it, as into the only job (#472).
        _ = await bridge.handleDelegation(id: "del_2", request: "make it Porto", userWords: "wait, make it Porto")
        XCTAssertEqual(fake.redirects.first?.0, "rt-1")
        XCTAssertEqual(fake.created, 1)

        supervisor.observe(.messageComplete(sessionId: "rt-1", messageId: nil, content: "Plan.", reasoning: nil))
        _ = await bridge.handleDelegation(id: "del_3", request: "book the hotel", userWords: "book the hotel")
        guard await waitForCallChat({ !fake.threadSubmissions.isEmpty }) else { return }
        XCTAssertEqual(fake.threadSubmissions.first?.0, "rt-1")
        XCTAssertEqual(fake.created, 1, "no second session")

        _ = await bridge.handleDelegation(id: "del_4", request: "research flights in the background")
        XCTAssertEqual(fake.created, 2, "asked-for background work still runs apart")
    }

    // MARK: Watch calls the iPhone runs jobs for

    func testAWatchRequestSaidWhileTheFirstStartsJoinsItsChat() async {
        let fake = FakeVoiceJobBackend()
        let base = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600), threadWaitInterval: .milliseconds(5))
        let watch = WatchCallJobSupervisor(base)
        fake.parksCreate = true
        let first = Task { await watch.startJob(instructions: "plan the trip", profile: nil, joinsCall: true, onJobCreated: nil) }
        await fake.createParked.waitUntil(1)
        let second = Task { await watch.startJob(instructions: "and book the hotel", profile: nil, joinsCall: true, onJobCreated: nil) }
        try? await Task.sleep(for: .milliseconds(20))
        fake.releaseCreate()
        _ = await first.value
        _ = await second.value

        XCTAssertEqual(fake.created, 1, "the second waits for the first's chat")
        XCTAssertEqual(watch.callChat?.runtimeSessionID, "rt-1")
    }

    func testAReplayedReplyOfAWatchCallsEarlierRequestIsNotTheNextOnes() async {
        let fake = FakeVoiceJobBackend()
        let base = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600), threadWaitInterval: .milliseconds(5))
        let watch = WatchCallJobSupervisor(base)
        _ = await watch.startJob(instructions: "plan the trip", profile: nil, joinsCall: true, onJobCreated: nil)
        base.observe(.messageComplete(sessionId: "rt-1", messageId: "m1", content: "Plan.", reasoning: nil))
        _ = await watch.startJob(instructions: "and book the hotel", profile: nil, joinsCall: true, onJobCreated: nil)
        guard await waitForCallChat({ base.jobs.last?.status == .running }) else { return }

        base.observe(.messageComplete(sessionId: "rt-1", messageId: "m1", content: "Plan.", reasoning: nil))
        XCTAssertEqual(base.jobs.last?.status, .running, "the replay isn't the hotel's reply")
        base.observe(.messageComplete(sessionId: "rt-1", messageId: "m2", content: "Booked.", reasoning: nil))
        XCTAssertEqual(base.jobs.map(\.result), ["Plan.", "Booked."])
    }

    func testAReplayedIdlessReplyOfAWatchCallsFirstRequestIsNotTheNextOnes() async {
        let fake = FakeVoiceJobBackend()
        let base = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600), threadWaitInterval: .milliseconds(5))
        let watch = WatchCallJobSupervisor(base)
        _ = await watch.startJob(instructions: "plan the trip", profile: nil, joinsCall: true, onJobCreated: nil)
        base.observe(.messageComplete(sessionId: "rt-1", messageId: nil, content: "Plan.", reasoning: nil))
        _ = await watch.startJob(instructions: "and book the hotel", profile: nil, joinsCall: true, onJobCreated: nil)
        guard await waitForCallChat({ base.jobs.last?.status == .running }) else { return }

        base.observe(.messageComplete(sessionId: "rt-1", messageId: nil, content: "Plan.", reasoning: nil))
        XCTAssertEqual(base.jobs.last?.status, .running, "the replay isn't the hotel's reply")
        base.observe(.messageComplete(sessionId: "rt-1", messageId: nil, content: "Booked.", reasoning: nil))
        XCTAssertEqual(base.jobs.map(\.result), ["Plan.", "Booked."])
    }

    func testAWatchCallsLaterOrdinaryJobsRunInTheChatItsFirstMade() async {
        let fake = FakeVoiceJobBackend()
        let base = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600), threadWaitInterval: .milliseconds(5))
        let watch = WatchCallJobSupervisor(base)

        _ = await watch.startJob(instructions: "plan the trip", profile: nil, joinsCall: true, onJobCreated: nil)
        XCTAssertEqual(watch.callChat?.runtimeSessionID, "rt-1")
        XCTAssertNil(base.liveThread, "the phone has no call to attach")

        // While the first runs, the next waits its turn in the same chat.
        _ = await watch.startJob(instructions: "and book the hotel", profile: nil, joinsCall: true, onJobCreated: nil)
        XCTAssertEqual(fake.created, 1)
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(fake.submissions.count, 1)
        XCTAssertEqual(base.jobs.last?.status, .starting)

        base.observe(.messageComplete(sessionId: "rt-1", messageId: nil, content: "Plan.", reasoning: nil))
        guard await waitForCallChat({ fake.submissions.count == 2 }) else { return }
        XCTAssertEqual(fake.submissions.last?.0, "rt-1")
        XCTAssertTrue(fake.submissions.last?.1.hasSuffix("and book the hotel") == true)
        guard await waitForCallChat({ base.jobs.last?.status == .running }) else { return }
        base.observe(.messageComplete(sessionId: "rt-1", messageId: nil, content: "Booked.", reasoning: nil))
        XCTAssertEqual(base.jobs.map(\.result), ["Plan.", "Booked."])

        // Work kept apart still gets a chat of its own.
        _ = await watch.startJob(instructions: "research flights in the background", profile: nil, joinsCall: false, onJobCreated: nil)
        XCTAssertEqual(fake.created, 2)
        XCTAssertEqual(watch.callChat?.runtimeSessionID, "rt-1")
    }

    /// Eric 2026-12-10, issue 4309: a Watch call to a bot goes into that
    /// bot's Bot Chat. Its first ordinary request is that chat's next turn,
    /// once a turn typed there has ended, its later ones follow it there,
    /// and no chat is made; work kept apart still gets one of its own.
    func testAWatchCallsRequestsRunInTheBotsBotChat() async {
        let fake = FakeVoiceJobBackend()
        let base = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600), threadWaitInterval: .milliseconds(5))
        let watch = WatchCallJobSupervisor(base)
        let botChat = VoiceThreadTarget(runtimeSessionID: "bot-tip", storedSessionID: "bot-tip", title: "Bot Chat")
        var lookups = 0
        watch.findBotChat = {
            lookups += 1
            return botChat
        }
        fake.busyThreads = ["bot-tip"]

        _ = await watch.startJob(instructions: "plan the trip", profile: nil, joinsCall: true, onJobCreated: nil)
        XCTAssertEqual(watch.callChat, botChat)
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(fake.submissions.count, 0, "a turn typed in the Bot Chat goes first")
        fake.busyThreads = []
        guard await waitForCallChat({ fake.submissions.count == 1 }) else { return }
        XCTAssertEqual(fake.submissions.first?.0, "bot-tip")
        XCTAssertTrue(fake.submissions.first?.1.hasSuffix("plan the trip") == true)
        guard await waitForCallChat({ base.jobs.first?.status == .running }) else { return }
        XCTAssertEqual(base.jobs.first?.requestTaken, true, "Hermes took it: a later error isn't a refusal")
        base.observe(.messageComplete(sessionId: "bot-tip", messageId: nil, content: "Plan.", reasoning: nil))

        _ = await watch.startJob(instructions: "and book the hotel", profile: nil, joinsCall: true, onJobCreated: nil)
        guard await waitForCallChat({ fake.submissions.count == 2 }) else { return }
        XCTAssertEqual(fake.submissions.last?.0, "bot-tip")
        XCTAssertEqual(fake.created, 0, "no chat is made for the call")
        XCTAssertEqual(lookups, 1, "found once, for the first request")

        _ = await watch.startJob(instructions: "research flights in the background", profile: nil, joinsCall: false, onJobCreated: nil)
        XCTAssertEqual(fake.created, 1)
        XCTAssertEqual(watch.callChat, botChat)
    }

    /// A hang-up while the Bot Chat is looked up: the request it then makes
    /// waits for a busy Bot Chat as the call's other waiting requests do,
    /// with a hang-up's deadline and background time.
    func testAWatchRequestWhoseCallEndsDuringTheBotChatLookupWaitsAsAfterAHangUp() async {
        let fake = FakeVoiceJobBackend()
        let base = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600), threadWaitInterval: .milliseconds(5))
        var holds = 0
        base.holdBackgroundTime = { _ in
            holds += 1
            return {}
        }
        let watch = WatchCallJobSupervisor(base)
        var live = true
        watch.callIsLive = { live }
        let botChat = VoiceThreadTarget(runtimeSessionID: "bot-tip", storedSessionID: "bot-tip", title: "Bot Chat")
        watch.findBotChat = {
            // The call ends while Hermes answers the lookup.
            live = false
            base.continuedJobsCallEnded()
            return botChat
        }
        fake.busyThreads = ["bot-tip"]
        _ = await watch.startJob(instructions: "plan the trip", profile: nil, joinsCall: true, onJobCreated: nil)
        XCTAssertNotNil(base.jobs.first?.waitsSinceHangUp)
        XCTAssertTrue(base.hasRequestWaitingSinceHangUp)
        XCTAssertEqual(holds, 1)
        fake.busyThreads = []
        guard await waitForCallChat({ fake.submissions.count == 1 }) else { return }
        XCTAssertEqual(fake.submissions.first?.0, "bot-tip")
    }

    /// The Bot Chat refused the call's first request: the call's later
    /// requests go to a chat of its own, as for a bot with none, rather than
    /// failing the same way for the rest of the call.
    func testAWatchCallWhoseBotChatRefusedItsFirstRequestMakesAChatOfItsOwn() async {
        let fake = FakeVoiceJobBackend()
        let base = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600), threadWaitInterval: .milliseconds(5))
        let watch = WatchCallJobSupervisor(base)
        var lookups = 0
        watch.findBotChat = {
            lookups += 1
            return VoiceThreadTarget(runtimeSessionID: "bot-tip", storedSessionID: "bot-tip", title: "Bot Chat")
        }
        fake.submitError = RpcError(code: 4009, message: "session busy")
        _ = await watch.startJob(instructions: "plan the trip", profile: nil, joinsCall: true, onJobCreated: nil)
        guard await waitForCallChat({
            if case .failed = base.jobs.first?.status { return true }
            return false
        }) else { return }
        fake.submitError = nil
        _ = await watch.startJob(instructions: "and book the hotel", profile: nil, joinsCall: true, onJobCreated: nil)
        XCTAssertEqual(fake.created, 1, "a chat of the call's own")
        XCTAssertEqual(watch.callChat?.runtimeSessionID, "rt-1")
        XCTAssertEqual(lookups, 1, "the Bot Chat isn't tried again")
    }

    /// The Bot Chat was deleted under the call's first request: the next
    /// request makes the call a chat of its own, and that chat is kept for
    /// the rest of the call, never thrown away for the deleted Bot Chat's
    /// failed request.
    func testAWatchCallWhoseBotChatIsDeletedKeepsTheChatItMakesNext() async {
        let fake = FakeVoiceJobBackend()
        let base = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600), threadWaitInterval: .milliseconds(5))
        let watch = WatchCallJobSupervisor(base)
        watch.findBotChat = {
            VoiceThreadTarget(runtimeSessionID: "bot-tip", storedSessionID: "bot-tip", title: "Bot Chat")
        }
        fake.threadRuntimeError = RpcError(code: 4001, message: "session not found")
        _ = await watch.startJob(instructions: "plan the trip", profile: nil, joinsCall: true, onJobCreated: nil)
        guard await waitForCallChat({ base.jobs.first?.status.isActive == false }) else { return }
        base.noteChatDeleted(["bot-tip"])
        fake.threadRuntimeError = nil

        _ = await watch.startJob(instructions: "and book the hotel", profile: nil, joinsCall: true, onJobCreated: nil)
        XCTAssertEqual(fake.created, 1, "a chat of the call's own")
        XCTAssertEqual(watch.callChat?.runtimeSessionID, "rt-1")
        base.observe(.messageComplete(sessionId: "rt-1", messageId: nil, content: "Booked.", reasoning: nil))

        _ = await watch.startJob(instructions: "and the car", profile: nil, joinsCall: true, onJobCreated: nil)
        XCTAssertEqual(fake.created, 1, "the call's own chat is kept")
        XCTAssertEqual(watch.callChat?.runtimeSessionID, "rt-1")
    }

    /// A profile switch while the Bot Chat is looked up resets the jobs: the
    /// request starts nothing, on the old profile or the new one.
    func testAWatchRequestWhoseJobsResetDuringTheBotChatLookupStartsNothing() async {
        let fake = FakeVoiceJobBackend()
        let base = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600), threadWaitInterval: .milliseconds(5))
        let watch = WatchCallJobSupervisor(base)
        watch.findBotChat = {
            base.reset()
            return nil
        }
        _ = await watch.startJob(instructions: "plan the trip", profile: nil, joinsCall: true, onJobCreated: nil)
        XCTAssertEqual(fake.created, 0)
        XCTAssertTrue(base.jobs.isEmpty)
    }

    /// A bot with no Bot Chat yet (or a lookup that failed) keeps a chat of
    /// the call's own: a Watch call never makes the bot's forever chat.
    func testAWatchCallToABotWithNoBotChatMakesAChatOfItsOwn() async {
        let fake = FakeVoiceJobBackend()
        let base = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600), threadWaitInterval: .milliseconds(5))
        let watch = WatchCallJobSupervisor(base)
        watch.findBotChat = { nil }
        _ = await watch.startJob(instructions: "plan the trip", profile: nil, joinsCall: true, onJobCreated: nil)
        XCTAssertEqual(fake.created, 1)
        XCTAssertEqual(watch.callChat?.runtimeSessionID, "rt-1")
    }

    func testCancellingAJobWaitingForTheCallsChatLeavesTheRunningOneAlone() async {
        let fake = FakeVoiceJobBackend()
        let base = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600), threadWaitInterval: .milliseconds(5))
        let watch = WatchCallJobSupervisor(base)
        _ = await watch.startJob(instructions: "plan the trip", profile: nil, joinsCall: true, onJobCreated: nil)
        _ = await watch.startJob(instructions: "and book the hotel", profile: nil, joinsCall: true, onJobCreated: nil)
        guard let waiting = base.jobs.last?.id else { return XCTFail("no job") }

        _ = await base.cancel(jobID: waiting)

        XCTAssertTrue(fake.cancelled.isEmpty, "the first request keeps running")
        XCTAssertEqual(base.jobs.first?.status, .running)
        base.observe(.messageComplete(sessionId: "rt-1", messageId: nil, content: "Plan.", reasoning: nil))
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(fake.submissions.count, 1, "the cancelled request never goes in")
    }

    /// Issue 3271: a Watch call's request still waiting for its busy chat
    /// when the call ends is kept as long as a phone call's, with the
    /// background time to send it, and dropped past that.
    func testAWatchRequestWaitingPastTheHangUpIsKeptOnlyAsLongAsAPhoneCallsTurn() async {
        let fake = FakeVoiceJobBackend()
        let base = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600), threadWaitInterval: .milliseconds(5))
        var holds = 0
        var released = 0
        base.holdBackgroundTime = { _ in
            holds += 1
            return { released += 1 }
        }
        let watch = WatchCallJobSupervisor(base)
        _ = await watch.startJob(instructions: "plan the trip", profile: nil, joinsCall: true, onJobCreated: nil)
        _ = await watch.startJob(instructions: "and book the hotel", profile: nil, joinsCall: true, onJobCreated: nil)
        XCTAssertEqual(base.jobs.last?.status, .starting, "it waits for the first")
        XCTAssertFalse(base.hasRequestWaitingSinceHangUp)

        base.continuedJobsCallEnded()
        XCTAssertNotNil(base.jobs.last?.waitsSinceHangUp)
        XCTAssertTrue(base.hasRequestWaitingSinceHangUp, "a hand-back waits for it")
        XCTAssertEqual(holds, 1, "Conduit may leave the screen with the call")

        base.now = { Date().addingTimeInterval(VoiceBackgroundJobSupervisor.hangUpSendLimit + 1) }
        guard await waitForCallChat({ base.jobs.last?.status == .cancelled }) else { return }
        guard await waitForCallChat({ released == 1 }) else { return }
        XCTAssertEqual(fake.submissions.count, 1, "the chat never came free: it never went in")
        XCTAssertFalse(base.hasRequestWaitingSinceHangUp)
    }

    /// Issue 3271: a Watch call's opening request brings the chat its
    /// recent lines only once Hermes took it, a lost acknowledgement
    /// included; a refused one brings none.
    func testAWatchCallsOpeningLinesCountAsSentOnlyOnceHermesTookThem() async {
        let marker = WatchBridgeDelegation.contextMarker
        let heard = "Assistant: Sure, I can plan the trip for you."
        let fake = FakeVoiceJobBackend()
        let base = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600), threadWaitInterval: .milliseconds(5))
        let watch = WatchCallJobSupervisor(base)
        fake.submitError = RpcError(code: 4009, message: "session busy")
        _ = await watch.startJob(instructions: "plan the trip" + marker + heard + "\nUser: plan the trip\n", profile: nil, joinsCall: true, onJobCreated: nil)
        XCTAssertEqual(base.jobs.first?.requestSent, true)
        XCTAssertEqual(base.jobs.first?.requestTaken, false, "refused: the chat never got its lines")
        XCTAssertNil(watch.callChat)

        // A lost acknowledgement after Hermes started the turn.
        fake.onSubmit = { id in base.observe(.messageStart(sessionId: id)) }
        _ = await watch.startJob(instructions: "plan the trip" + marker + heard + "\nUser: plan the trip\n", profile: nil, joinsCall: true, onJobCreated: nil)
        XCTAssertEqual(base.jobs.last?.requestTaken, true)
        guard let chat = watch.callChat else { return XCTFail("no call chat") }
        fake.submitError = nil
        fake.onSubmit = nil
        base.observe(.messageComplete(sessionId: chat.runtimeSessionID, messageId: nil, content: "Planned.", reasoning: nil))

        _ = await watch.startJob(instructions: "and book the hotel" + marker + heard + "\nUser: and book the hotel\n", profile: nil, joinsCall: true, onJobCreated: nil)
        guard await waitForCallChat({ fake.submissions.count == 3 }) else { return }
        XCTAssertEqual(
            fake.submissions.last?.1,
            VoiceBackgroundJobSupervisor.jobPrompt(for: "and book the hotel" + marker + "User: and book the hotel"),
            "the chat holds the opening request's lines"
        )
    }

    // MARK: A call's chat deleted mid-call (issue 1797)

    /// A call started from a chat: attached first, then begun, as AppState does.
    func testASideChatWhoseFirstRequestAnEarlierCallLeftPausedSaysSo() async {
        let (supervisor, _) = makeUnattachedCall()
        // The call's first request made its chat (a side chat's first) and paused there.
        _ = await supervisor.startJob(instructions: "clean the logs", joinsCall: true)
        let approval = ApprovalActivity(
            sessionId: "rt-1",
            command: "rm -rf /var/log/old",
            description: "Delete old logs",
            choices: nil,
            allowPermanent: false,
            smartDenied: false,
            status: .pending,
            choice: nil,
            error: nil
        )
        supervisor.observe(.approval(sessionId: "rt-1", activity: approval))
        XCTAssertEqual(supervisor.jobs.first?.status, .needsInput)
        supervisor.detachLiveThread()
        let made = VoiceThreadTarget(runtimeSessionID: "rt-1", storedSessionID: "st-1", title: "Logs")
        XCTAssertTrue(supervisor.chatWaitsOnInput(made), "a next call there couldn't answer it, so it isn't gone on in")
        XCTAssertFalse(supervisor.chatWaitsOnInput(VoiceThreadTarget(runtimeSessionID: "rt-2", storedSessionID: "st-2", title: "Other")))
    }

    func testAChatAnEarlierCallLeftPausedOnAnApprovalSaysSo() async {
        let (supervisor, fake) = makeAttachedCall()
        let chat = VoiceThreadTarget(runtimeSessionID: "rt-chat", storedSessionID: "st-chat", title: "Build")
        XCTAssertNotNil(supervisor.startThreadTurn(request: "clean the logs").jobID)
        // Hermes' events count once the turn is sent.
        guard await waitForCallChat({ !fake.threadSubmissions.isEmpty }) else { return }
        XCTAssertFalse(supervisor.chatWaitsOnInput(chat))
        let approval = ApprovalActivity(
            sessionId: "rt-chat",
            command: "rm -rf /var/log/old",
            description: "Delete old logs",
            choices: nil,
            allowPermanent: false,
            smartDenied: false,
            status: .pending,
            choice: nil,
            error: nil
        )
        supervisor.observe(.approval(sessionId: "rt-chat", activity: approval))
        XCTAssertEqual(supervisor.jobs.first?.status, .needsInput)
        supervisor.detachLiveThread()
        XCTAssertTrue(supervisor.chatWaitsOnInput(chat), "a next call there couldn't answer it, so it isn't gone on in")
    }

    private func makeAttachedCall() -> (VoiceBackgroundJobSupervisor, FakeVoiceJobBackend) {
        let fake = FakeVoiceJobBackend()
        let supervisor = VoiceBackgroundJobSupervisor(
            backend: fake.backend,
            pollInterval: .seconds(3_600),
            threadWaitInterval: .milliseconds(5)
        )
        supervisor.liveCallTranscript = { [] }
        supervisor.attachLiveThread(VoiceThreadTarget(runtimeSessionID: "rt-chat", storedSessionID: "st-chat", title: "Build"))
        supervisor.beginLiveCall()
        return (supervisor, fake)
    }

    func testACallWhoseChatIsDeletedHereGoesOnInANewChat() async {
        let (supervisor, fake) = makeAttachedCall()
        supervisor.noteChatDeleted(["st-other"])
        XCTAssertEqual(supervisor.liveThread?.runtimeSessionID, "rt-chat", "another chat's delete leaves it")

        supervisor.noteChatDeleted(["st-chat"])
        XCTAssertNil(supervisor.liveThread, "the call lets go of the deleted chat")
        XCTAssertTrue(fake.leftChats.isEmpty, "nothing to archive: the chat is gone")
        XCTAssertEqual(supervisor.deletedLiveThread?.runtimeSessionID, "rt-chat", "Local Live makes its new chat on its bot")
        XCTAssertTrue(supervisor.isDeletedChat(VoiceThreadTarget(runtimeSessionID: "rt-2", storedSessionID: "st-chat", title: "")),
                      "a pin by its stored id is the deleted chat under a new runtime too")

        // Unlike a hang-up, the call stays open to a new chat: its next
        // request makes one and the call goes on there.
        _ = await supervisor.startJob(instructions: "check the server", joinsCall: true)
        XCTAssertEqual(fake.created, 1)
        XCTAssertEqual(supervisor.liveThread?.runtimeSessionID, "rt-1")
        XCTAssertEqual(supervisor.callChatJobID, supervisor.jobs.last?.id)
        supervisor.detachLiveThread()
        XCTAssertNil(supervisor.deletedLiveThread, "hanging up forgets it")
    }

    /// Issue 3147: another combined dashboard's chat can share an id with
    /// the call's. Deleted there, the call keeps its chat; the id is gone
    /// only on the dashboard it was deleted on.
    func testAChatDeletedOnAnotherDashboardLeavesTheCallsChatUnderItsId() {
        let (supervisor, _) = makeAttachedCall()
        var callsDashboard = "mac"
        supervisor.callDashboard = { callsDashboard }
        let chat = VoiceThreadTarget(runtimeSessionID: "rt-chat", storedSessionID: "st-chat", title: "Build")

        supervisor.noteChatDeleted(["st-chat"], dashboard: "vps")
        XCTAssertEqual(supervisor.liveThread?.runtimeSessionID, "rt-chat", "the VPS's chat under its id isn't the call's")
        XCTAssertFalse(supervisor.isDeletedChat(chat))
        XCTAssertNil(supervisor.deletedLiveThread)

        // A call there never pins the chat deleted there.
        callsDashboard = "vps"
        XCTAssertTrue(supervisor.isDeletedChat(chat))
        callsDashboard = "mac"

        supervisor.noteChatDeleted(["st-chat"], dashboard: "mac")
        XCTAssertNil(supervisor.liveThread, "deleted on its own dashboard, the call lets go of it")
        XCTAssertTrue(supervisor.isDeletedChat(chat))
    }

    func testABotChatCallWhoseChatIsDeletedGoesOnInANewChatOnItsBot() async {
        let fake = FakeVoiceJobBackend()
        let supervisor = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600), threadWaitInterval: .milliseconds(5))
        supervisor.liveCallTranscript = { [] }
        supervisor.attachLiveThread(VoiceThreadTarget(runtimeSessionID: "rt-bot", storedSessionID: "st-bot",
                                                      title: "Bot Chat", profile: "furina"))
        supervisor.beginLiveCall()
        supervisor.noteChatDeleted(["st-bot"])

        _ = await supervisor.startJob(instructions: "check the backups", joinsCall: true)
        XCTAssertEqual(fake.createdProfiles, ["furina"], "still the bot's work")
        XCTAssertEqual(supervisor.liveThread?.runtimeSessionID, "rt-1", "its chat is the call's new one")
        XCTAssertEqual(supervisor.liveThread?.profile, "furina")
    }

    func testAQuestionFromADeletedCallChatIsNeverSaid() async {
        let (supervisor, _) = makeUnattachedCall()
        _ = await supervisor.startJob(instructions: "clean the logs", joinsCall: true)
        let approval = ApprovalActivity(
            sessionId: "rt-1",
            command: "rm -rf /var/log/old",
            description: "Delete old logs",
            choices: nil,
            allowPermanent: false,
            smartDenied: false,
            status: .pending,
            choice: nil,
            error: nil
        )
        supervisor.observe(.approval(sessionId: "rt-1", activity: approval))
        XCTAssertEqual(supervisor.jobs.first?.status, .needsInput)

        supervisor.noteChatDeleted(["rt-1", "st-1"])
        XCTAssertNil(supervisor.liveThread)
        XCTAssertNil(supervisor.takePendingNotice(), "its chat is gone: the call is not asked about it")
        XCTAssertTrue(supervisor.jobsWaitingOnApproval.isEmpty, "a bare yes is not taken for it")
    }

    func testATurnWaitingOnApprovalInADeletedChatIsLetGo() async {
        let (supervisor, _) = makeAttachedCall()
        XCTAssertNotNil(supervisor.startThreadTurn(request: "clean the logs").jobID)
        guard await waitForCallChat({ supervisor.jobs.first?.threadTurnSubmitted == true }) else { return }
        let approval = ApprovalActivity(
            sessionId: "rt-chat",
            command: "rm -rf /var/log/old",
            description: "Delete old logs",
            choices: nil,
            allowPermanent: false,
            smartDenied: false,
            status: .pending,
            choice: nil,
            error: nil
        )
        supervisor.observe(.approval(sessionId: "rt-chat", activity: approval))
        XCTAssertEqual(supervisor.jobs.first?.status, .needsInput)

        supervisor.noteChatDeleted(["st-chat"])
        XCTAssertTrue(supervisor.jobsWaitingOnApproval.isEmpty, "a bare yes is not taken for the deleted chat")
        XCTAssertNil(supervisor.takePendingNotice(), "nor is the call asked about it")
    }

    func testAGeminiCallsAskThreadAfterItsChatIsDeletedMakesANewChat() async {
        let (supervisor, fake) = makeAttachedCall()
        let bridge = GeminiLiveToolBridge(supervisor: supervisor)
        supervisor.noteChatDeleted(["st-chat"])

        // The call's tools still offer ask_thread: it starts the job whose chat the call takes.
        _ = await bridge.handle(GeminiLiveProtocol.FunctionCall(id: "call_1", name: "ask_thread", arguments: ["request": "check the server"]))
        XCTAssertEqual(fake.created, 1)
        XCTAssertTrue(fake.threadSubmissions.isEmpty)
        XCTAssertEqual(supervisor.liveThread?.runtimeSessionID, "rt-1")
    }

    func testAChatDeletedWhileItsJobStartsIsNeverTheCallsChat() async {
        let fake = FakeVoiceJobBackend()
        let supervisor = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600), threadWaitInterval: .milliseconds(5))
        supervisor.liveCallTranscript = { [] }
        supervisor.beginLiveCall()
        fake.onSubmit = { _ in supervisor.noteChatDeleted(["st-1"]) }
        _ = await supervisor.startJob(instructions: "plan the trip", joinsCall: true)
        XCTAssertNil(supervisor.liveThread)

        let base = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600), threadWaitInterval: .milliseconds(5))
        let watch = WatchCallJobSupervisor(base)
        fake.onSubmit = { _ in base.noteChatDeleted(["st-2"]) }
        _ = await watch.startJob(instructions: "plan the trip", profile: nil, joinsCall: true, onJobCreated: nil)
        XCTAssertNil(watch.callChat)
    }

    func testACallWhoseChatWasDeletedInDesktopGoesOnInANewChat() async {
        let (supervisor, fake) = makeAttachedCall()
        fake.threadRuntimeError = RpcError(code: 4001, message: "session not found")
        XCTAssertNotNil(supervisor.startThreadTurn(request: "check the server").jobID)
        guard await waitForCallChat({ supervisor.jobs.first?.status.isActive == false }) else { return }
        guard case .failed? = supervisor.jobs.first?.status else {
            return XCTFail("\(String(describing: supervisor.jobs.first?.status))")
        }
        XCTAssertTrue(fake.threadSubmissions.isEmpty)
        XCTAssertNil(supervisor.liveThread, "Hermes has no session for it: the call lets go of it")

        fake.threadRuntimeError = nil
        _ = await supervisor.startJob(instructions: "check the server", joinsCall: true)
        XCTAssertEqual(fake.created, 1)
        XCTAssertEqual(supervisor.liveThread?.runtimeSessionID, "rt-1", "the next request's chat is the call's")

        // A resume that fails for another reason keeps the chat.
        let (other, otherFake) = makeAttachedCall()
        otherFake.threadRuntimeError = URLError(.timedOut)
        _ = other.startThreadTurn(request: "check the server")
        guard await waitForCallChat({ other.jobs.first?.status.isActive == false }) else { return }
        XCTAssertEqual(other.liveThread?.runtimeSessionID, "rt-chat")
    }

    func testAWatchRequestRunningInADeletedChatIsLetGo() async {
        let fake = FakeVoiceJobBackend()
        let base = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600), threadWaitInterval: .milliseconds(5))
        let watch = WatchCallJobSupervisor(base)
        _ = await watch.startJob(instructions: "plan the trip", profile: nil, joinsCall: true, onJobCreated: nil)
        base.observe(.messageComplete(sessionId: "rt-1", messageId: nil, content: "Plan.", reasoning: nil))
        _ = await watch.startJob(instructions: "and book the hotel", profile: nil, joinsCall: true, onJobCreated: nil)
        guard await waitForCallChat({ base.jobs.last?.status == .running }) else { return }
        let continued = base.jobs.last?.id

        base.noteChatDeleted(["st-1"])
        XCTAssertEqual(base.jobs.first { $0.id == continued }?.isDetachedThreadTurn, true,
                       "its end isn't said to the call, as at a hang-up")
    }

    func testAWatchCallWhoseChatIsDeletedGoesOnInANewChat() async {
        let fake = FakeVoiceJobBackend()
        let base = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600), threadWaitInterval: .milliseconds(5))
        let watch = WatchCallJobSupervisor(base)
        _ = await watch.startJob(instructions: "plan the trip", profile: nil, joinsCall: true, onJobCreated: nil)
        XCTAssertEqual(watch.callChat?.runtimeSessionID, "rt-1")
        base.observe(.messageComplete(sessionId: "rt-1", messageId: nil, content: "Plan.", reasoning: nil))

        base.noteChatDeleted(["st-1"])
        _ = await watch.startJob(instructions: "and book the hotel", profile: nil, joinsCall: true, onJobCreated: nil)
        XCTAssertEqual(fake.created, 2, "the deleted chat isn't resumed: a new one is made")
        XCTAssertEqual(watch.callChat?.runtimeSessionID, "rt-2")

        // Deleted in Desktop: the request that finds it gone fails, the next makes a chat.
        base.observe(.messageComplete(sessionId: "rt-2", messageId: nil, content: "Booked.", reasoning: nil))
        fake.threadRuntimeError = RpcError(code: 4001, message: "session not found")
        _ = await watch.startJob(instructions: "and the car", profile: nil, joinsCall: true, onJobCreated: nil)
        guard await waitForCallChat({ base.jobs.last?.status.isActive == false }) else { return }
        fake.threadRuntimeError = nil
        _ = await watch.startJob(instructions: "and the car", profile: nil, joinsCall: true, onJobCreated: nil)
        XCTAssertEqual(fake.created, 3)
        XCTAssertEqual(watch.callChat?.runtimeSessionID, "rt-3")
    }

    /// A Watch call's chat resumed on another runtime follows it, so a
    /// delete naming only that one (no stored id, a legacy gateway) is the
    /// chat's delete (issue 1797).
    func testAWatchCallsChatResumedOnANewRuntimeIsStillFoundDeleted() async {
        let fake = FakeVoiceJobBackend()
        fake.storedIDs = false
        let base = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600), threadWaitInterval: .milliseconds(5))
        let watch = WatchCallJobSupervisor(base)
        _ = await watch.startJob(instructions: "plan the trip", profile: nil, joinsCall: true, onJobCreated: nil)
        XCTAssertEqual(watch.callChat?.runtimeSessionID, "rt-1")
        base.observe(.messageComplete(sessionId: "rt-1", messageId: nil, content: "Plan.", reasoning: nil))

        fake.threadRuntime = "rt-1b"
        _ = await watch.startJob(instructions: "and book the hotel", profile: nil, joinsCall: true, onJobCreated: nil)
        guard await waitForCallChat({ base.jobs.last?.requestSent == true }) else { return }
        base.observe(.messageComplete(sessionId: "rt-1b", messageId: nil, content: "Booked.", reasoning: nil))
        fake.threadRuntime = nil

        base.noteChatDeleted(["rt-1b"])
        _ = await watch.startJob(instructions: "and the car", profile: nil, joinsCall: true, onJobCreated: nil)
        XCTAssertEqual(fake.created, 2, "the deleted chat isn't resumed: a new one is made")
        XCTAssertEqual(watch.callChat?.runtimeSessionID, "rt-2")
    }
}
