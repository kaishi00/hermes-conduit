//
//  CallSideChatTests.swift
//  ConduitTests
//
//  A live call started from a long chat runs its requests in a side chat,
//  the chat staying its home (notifier issue 1247).
//

import XCTest
@testable import Conduit

@MainActor
final class CallSideChatTests: XCTestCase {
    func testAChatIsLongOnceItCompressedOrPastAQuarterOfItsWindow() {
        XCTAssertTrue(CallSideChat.isLong(contextUsed: 1_000, contextMax: 200_000, compressions: 1), "compressed once")
        XCTAssertTrue(CallSideChat.isLong(contextUsed: 50_000, contextMax: 200_000, compressions: nil))
        XCTAssertFalse(CallSideChat.isLong(contextUsed: 49_999, contextMax: 200_000, compressions: 0))
        XCTAssertFalse(CallSideChat.isLong(contextUsed: 0, contextMax: 0, compressions: nil), "no reading is no reason")
    }

    func testACallFromHermesAnsweredInItsChatAlwaysJoinsIt() {
        XCTAssertFalse(CallSideChat.applies(to: .hermesCall))
        XCTAssertTrue(CallSideChat.applies(to: .composer))
        XCTAssertTrue(CallSideChat.applies(to: .screenQuestion))
        XCTAssertTrue(CallSideChat.applies(to: .wakePhrase))
    }

    private func makeSupervisor() -> (VoiceBackgroundJobSupervisor, FakeVoiceJobBackend) {
        let fake = FakeVoiceJobBackend()
        let supervisor = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600), threadWaitInterval: .milliseconds(5))
        supervisor.liveCallTranscript = { [] }
        return (supervisor, fake)
    }

    func testTheNextAttachWithNoChatTakesThePendingHome() {
        let (supervisor, _) = makeSupervisor()
        let home = VoiceThreadTarget(runtimeSessionID: "rt-home", storedSessionID: "st-home", title: "Trip")
        supervisor.pendingSideChat = home
        supervisor.attachLiveThread(nil)
        XCTAssertNil(supervisor.liveThread, "the call isn't attached to its home")
        XCTAssertEqual(supervisor.sideChatHome, home)
        XCTAssertNil(supervisor.pendingSideChat)

        // An attach to a chat drops a pending home; hanging up forgets the home.
        supervisor.pendingSideChat = home
        let chat = VoiceThreadTarget(runtimeSessionID: "rt-chat", storedSessionID: nil, title: "Other")
        supervisor.attachLiveThread(chat)
        XCTAssertNil(supervisor.sideChatHome)
        XCTAssertNil(supervisor.pendingSideChat)
        supervisor.pendingSideChat = home
        supervisor.attachLiveThread(nil)
        supervisor.detachLiveThread()
        XCTAssertNil(supervisor.sideChatHome)
    }

    func testTheFirstRequestMakesTheSideChatOnTheHomesBotWithItsContext() async {
        let (supervisor, fake) = makeSupervisor()
        supervisor.pendingSideChat = VoiceThreadTarget(runtimeSessionID: "rt-bot", storedSessionID: "st-bot", title: "Furina", profile: "furina")
        supervisor.attachLiveThread(nil)
        supervisor.beginLiveCall()
        supervisor.noteSideChatContext("User: plan the week\nAssistant: Here's the week.")
        var adopted: [VoiceThreadTarget] = []
        supervisor.onCallChatAdopted = { adopted.append($0) }

        _ = await supervisor.startJob(instructions: "book the dentist", joinsCall: true)

        XCTAssertEqual(fake.createdProfiles, ["furina"], "the home's bot does the work")
        XCTAssertEqual(adopted.map(\.runtimeSessionID), ["rt-1"], "the side chat takes the call's later requests")
        let prompt = fake.submissions.first?.1 ?? ""
        XCTAssertTrue(prompt.hasPrefix("[Background job started from a Conduit voice conversation."), "the job's mark leads")
        XCTAssertTrue(prompt.contains("book the dentist\n\n[This call started in the chat \"Furina\""))
        XCTAssertTrue(prompt.hasSuffix("User: plan the week\nAssistant: Here's the week."))
        XCTAssertNil(supervisor.sideChatContext, "sent once")
        XCTAssertEqual(supervisor.takeSideChatContextForTurn(), "")
    }

    func testAScheduledRunsCallTakesTheChatItsFirstRequestMakesAsItsOwn() async {
        // Hermes keeps a scheduled job's run read-only (issue 4376): the run
        // seeds the call, and the chat the first request makes is the call's.
        let (supervisor, fake) = makeSupervisor()
        supervisor.pendingSideChat = VoiceThreadTarget(runtimeSessionID: "rt-run", storedSessionID: "cron_ab12_20261211_101500",
                                                       title: "Call watch: bridge traffic")
        supervisor.pendingSideChatTakesNoTurns = true
        supervisor.attachLiveThread(nil)
        XCTAssertTrue(supervisor.sideChatHomeTakesNoTurns)
        XCTAssertFalse(supervisor.pendingSideChatTakesNoTurns, "taken by the attach")
        supervisor.beginLiveCall()
        supervisor.noteSideChatContext("Assistant: Traffic is heavy on the bridge.")
        var adopted: [VoiceThreadTarget] = []
        supervisor.onCallChatAdopted = { adopted.append($0) }

        _ = await supervisor.startJob(instructions: "check the traffic again", joinsCall: true)

        XCTAssertEqual(adopted.map(\.runtimeSessionID), ["rt-1"])
        let prompt = fake.submissions.first?.1 ?? ""
        XCTAssertTrue(prompt.contains("check the traffic again\n\n[This call was placed by the scheduled job run \"Call watch: bridge traffic\", whose chat takes no messages"))
        XCTAssertTrue(prompt.hasSuffix("Assistant: Traffic is heavy on the bridge."))
        XCTAssertFalse(fake.submissions.contains { $0.0 == "rt-run" }, "nothing goes to the run")

        supervisor.detachLiveThread()
        XCTAssertFalse(supervisor.sideChatHomeTakesNoTurns, "forgotten with the home")
        // A pending home let go of takes its flag with it.
        supervisor.pendingSideChat = VoiceThreadTarget(runtimeSessionID: "rt-run", storedSessionID: nil, title: "Run")
        supervisor.pendingSideChatTakesNoTurns = true
        supervisor.pendingSideChat = nil
        XCTAssertFalse(supervisor.pendingSideChatTakesNoTurns)
    }

    /// Notifier issue 1785: a long Bot Chat call's side chat is kept with
    /// the Bot Chat it came from and the call's id, and the call's end is
    /// said only when it hangs up, not when the job is kept.
    func testASideChatJobIsKeptWithTheBotChatAndItsCallUntilHangUp() async {
        let (supervisor, fake) = makeSupervisor()
        let home = VoiceThreadTarget(runtimeSessionID: "rt-bot", storedSessionID: "st-bot",
                                      title: "Bot Chat", profile: "furina")
        supervisor.pendingSideChat = home
        supervisor.attachLiveThread(nil)
        supervisor.beginLiveCall()
        let call = supervisor.liveCallID?.uuidString
        XCTAssertNotNil(call)
        _ = await supervisor.startJob(instructions: "start the report", joinsCall: true)
        XCTAssertEqual(fake.createdProfiles, ["furina"])
        XCTAssertEqual(fake.keptChats, ["st-bot"], "the home Bot Chat, not the side chat")
        XCTAssertEqual(fake.keptCalls, [call], "the call's own id")
        XCTAssertTrue(fake.leftChats.isEmpty, "the call is still on: its end waits for the hang-up")
        supervisor.detachLiveThread()
        XCTAssertEqual(fake.leftChats.map(\.1), ["st-bot"])
        XCTAssertEqual(fake.leftChats.first?.0, "furina")
        XCTAssertEqual(fake.leftCalls, [call])
        supervisor.detachLiveThread()
        XCTAssertEqual(fake.leftChats.count, 1, "said once")
    }

    func testAContinuingSideChatsJobStillNamesTheHomeBotChat() async {
        let (supervisor, fake) = makeSupervisor()
        fake.botChat = true
        let home = VoiceThreadTarget(runtimeSessionID: "rt-bot", storedSessionID: "st-bot",
                                      title: "Bot Chat", profile: "furina")
        let side = VoiceThreadTarget(runtimeSessionID: "rt-side", storedSessionID: "st-side", title: "", profile: "furina")
        supervisor.pendingSideChat = home
        supervisor.pendingSideChatContinuing = side
        supervisor.attachLiveThread(nil)
        supervisor.beginLiveCall()
        XCTAssertEqual(supervisor.liveThread, side)
        XCTAssertEqual(supervisor.callHome, home)
        let call = supervisor.liveCallID?.uuidString
        XCTAssertEqual(fake.keptChats, ["st-bot"], "the home Bot Chat, not the side chat")
        XCTAssertEqual(fake.keptCalls, [call])
        XCTAssertTrue(fake.leftChats.isEmpty)

        // The bridge sends ordinary requests through the thread-turn path.
        let turn = supervisor.startThreadTurn(request: "check the report")
        XCTAssertNotNil(turn.jobID)
        XCTAssertTrue(fake.workstreamSends.isEmpty)
        XCTAssertTrue(fake.leftChats.isEmpty)

        supervisor.detachLiveThread()
        XCTAssertEqual(fake.leftChats.map(\.1), ["st-bot"])
        XCTAssertEqual(fake.leftCalls, [call])
    }

    /// A Local Live call makes its side chat without a job: it is adopted
    /// with the home Bot Chat and call id, once, and leaves at hang-up. A
    /// job-backed call chat already kept by `keep()` is not adopted again.
    func testALocalLivesSideChatAdoptsWithTheHomeBotChatAndCall() async {
        let (supervisor, fake) = makeSupervisor()
        fake.botChat = true
        let home = VoiceThreadTarget(runtimeSessionID: "rt-bot", storedSessionID: "st-bot",
                                      title: "Bot Chat", profile: "furina")
        supervisor.pendingSideChat = home
        supervisor.beginLiveCall()
        supervisor.attachLiveThread(nil)
        let call = supervisor.liveCallID?.uuidString
        let side = VoiceThreadTarget(runtimeSessionID: "rt-side", storedSessionID: "st-side",
                                     title: "Call watch", profile: "furina")
        supervisor.noteAdoptedSideChat(side)
        supervisor.noteAdoptedSideChat(side)
        XCTAssertEqual(fake.keptChats, ["st-bot"], "adopted once")
        XCTAssertEqual(fake.keptCalls, [call])
        // A replacement side chat made after this one is deleted adopts with
        // the same home and call; the home's hold is sent once, at hang-up.
        let replacement = VoiceThreadTarget(runtimeSessionID: "rt-side2", storedSessionID: "st-side2",
                                             title: "Call watch", profile: "furina")
        supervisor.noteAdoptedSideChat(replacement)
        XCTAssertEqual(fake.keptChats, ["st-bot", "st-bot"])
        XCTAssertEqual(fake.keptCalls, [call, call])
        XCTAssertTrue(fake.leftChats.isEmpty)
        supervisor.detachLiveThread()
        XCTAssertEqual(fake.leftChats.map(\.1), ["st-bot"])
        XCTAssertEqual(fake.leftCalls, [call])

        let (jobbed, jobbedFake) = makeSupervisor()
        jobbedFake.botChat = true
        jobbed.pendingSideChat = home
        jobbed.attachLiveThread(nil)
        jobbed.beginLiveCall()
        _ = await jobbed.startJob(instructions: "start the report", joinsCall: true)
        XCTAssertEqual(jobbedFake.keptChats, ["st-bot"])
        jobbed.noteAdoptedSideChat(side)
        XCTAssertEqual(jobbedFake.keptChats, ["st-bot"], "its call chat job already kept it")
    }

    func testAScheduledRunsCallKeepsItsJobWithNoChat() async {
        let (supervisor, fake) = makeSupervisor()
        let run = VoiceThreadTarget(runtimeSessionID: "rt-run", storedSessionID: "cron_1",
                                    title: "Call watch", profile: "furina")
        supervisor.pendingSideChat = run
        supervisor.pendingSideChatTakesNoTurns = true
        supervisor.attachLiveThread(nil)
        supervisor.beginLiveCall()
        XCTAssertNil(supervisor.callHome)
        _ = await supervisor.startJob(instructions: "check the bridge", joinsCall: true)
        XCTAssertEqual(fake.createdProfiles, ["furina"])
        XCTAssertEqual(fake.keptChats, [nil])
        XCTAssertEqual(fake.keptCalls, [nil])
        XCTAssertTrue(fake.leftChats.isEmpty, "no chat to leave")
        // Its later requests run in its own chat but keep no chat either.
        _ = await supervisor.startJob(instructions: "check it again", joinsCall: true)
        XCTAssertEqual(fake.keptChats, [nil, nil])
        XCTAssertEqual(fake.keptCalls, [nil, nil])
        XCTAssertTrue(fake.leftChats.isEmpty, "no chat to leave")
    }

    func testACallKeptWithANonBotChatLongChatNamesThatChat() async {
        let (supervisor, fake) = makeSupervisor()
        let home = VoiceThreadTarget(runtimeSessionID: "rt-trip", storedSessionID: "st-trip",
                                      title: "Trip", profile: "default")
        supervisor.pendingSideChat = home
        supervisor.attachLiveThread(nil)
        supervisor.beginLiveCall()
        let call = supervisor.liveCallID?.uuidString
        _ = await supervisor.startJob(instructions: "check the hotel", joinsCall: true)
        XCTAssertEqual(fake.createdProfiles, ["default"])
        XCTAssertEqual(fake.keptChats, ["st-trip"])
        XCTAssertEqual(fake.keptCalls, [call])
        XCTAssertTrue(fake.leftChats.isEmpty)
        supervisor.detachLiveThread()
        XCTAssertEqual(fake.leftChats.map(\.1), ["st-trip"])
        XCTAssertEqual(fake.leftCalls, [call])
    }

    /// #5060: a boundary reset releases the Bot Chat's hold through the
    /// outgoing backend before clearing it, and a later live teardown doesn't
    /// send the leave a second time.
    func testABoundaryResetReleasesTheKeptBotChatHoldOnce() async {
        let (supervisor, fake) = makeSupervisor()
        let home = VoiceThreadTarget(runtimeSessionID: "rt-bot", storedSessionID: "st-bot",
                                      title: "Bot Chat", profile: "furina")
        supervisor.pendingSideChat = home
        supervisor.attachLiveThread(nil)
        supervisor.beginLiveCall()
        let call = supervisor.liveCallID?.uuidString
        _ = await supervisor.startJob(instructions: "start the report", joinsCall: true)
        XCTAssertEqual(fake.keptChats, ["st-bot"])
        XCTAssertTrue(fake.leftChats.isEmpty)

        supervisor.reset()
        XCTAssertEqual(fake.leftChats.map(\.1), ["st-bot"], "reset tells the Bot Chat its hold is released")
        XCTAssertEqual(fake.leftChats.first?.0, "furina")
        XCTAssertEqual(fake.leftCalls, [call])
        supervisor.detachLiveThread()
        XCTAssertEqual(fake.leftChats.count, 1, "the later live teardown doesn't send it again")
    }

    func testASideChatCallThatHangsUpDuringTheSubmitLeavesItsBotChatAtOnce() async {
        let (supervisor, fake) = makeSupervisor()
        let home = VoiceThreadTarget(runtimeSessionID: "rt-bot", storedSessionID: "st-bot",
                                      title: "Bot Chat", profile: "furina")
        supervisor.pendingSideChat = home
        supervisor.attachLiveThread(nil)
        supervisor.beginLiveCall()
        let call = supervisor.liveCallID?.uuidString
        fake.onSubmit = { [weak supervisor] _ in supervisor?.detachLiveThread() }
        _ = await supervisor.startJob(instructions: "start the report", joinsCall: true)
        XCTAssertEqual(fake.keptChats, ["st-bot"])
        XCTAssertEqual(fake.keptCalls, [call])
        XCTAssertEqual(fake.leftChats.map(\.1), ["st-bot"])
        XCTAssertEqual(fake.leftCalls, [call])
    }

    /// The call's own side chat is listed as the Bot Chat's workstream once
    /// adopted; its requests must still run as the call's own turns (whose
    /// replies it speaks), never through the Work panel's workstream send.
    func testACallsOwnSideChatIsNotSentThroughTheWorkstreamRoute() async {
        let (supervisor, fake) = makeSupervisor()
        let home = VoiceThreadTarget(runtimeSessionID: "rt-bot", storedSessionID: "st-bot",
                                      title: "Bot Chat", profile: "furina")
        supervisor.pendingSideChat = home
        supervisor.attachLiveThread(nil)
        supervisor.beginLiveCall()
        _ = await supervisor.startJob(instructions: "start the report", joinsCall: true)
        guard let side = supervisor.liveThread else { return XCTFail("no side chat adopted") }
        fake.workstreamChats = Set([side.runtimeSessionID, side.storedSessionID].compactMap { $0 })

        let sent = await supervisor.sendToWorkstream("check the report")
        XCTAssertNil(sent, "the call's own chat, not a workstream's")
        _ = await supervisor.startJob(instructions: "check the report", joinsCall: true)
        XCTAssertTrue(fake.workstreamSends.isEmpty)
        XCTAssertEqual(fake.created, 2, "the request still becomes the call's own job")

        // A call that goes on in the last call's side chat is its own chat too.
        let (continued, continuedFake) = makeSupervisor()
        let sideChat = VoiceThreadTarget(runtimeSessionID: "rt-side", storedSessionID: "st-side", title: "", profile: "furina")
        continued.pendingSideChat = home
        continued.pendingSideChatContinuing = sideChat
        continued.attachLiveThread(nil)
        continued.beginLiveCall()
        continuedFake.workstreamChats = ["rt-side", "st-side"]
        let continuedSent = await continued.sendToWorkstream("check the report")
        XCTAssertNil(continuedSent)
        _ = await continued.startJob(instructions: "check the report", joinsCall: true)
        XCTAssertTrue(continuedFake.workstreamSends.isEmpty)
    }

    /// Deleting the call's own side chat mid-call leaves the home Bot Chat's
    /// hold armed until the call hangs up: the next request makes a new side
    /// chat on the same call (#1785, DeepSeek's review).
    func testDeletingTheSideChatMidCallKeepsTheBotChatsHoldUntilHangUp() async {
        let (supervisor, fake) = makeSupervisor()
        let home = VoiceThreadTarget(runtimeSessionID: "rt-bot", storedSessionID: "st-bot",
                                      title: "Bot Chat", profile: "furina")
        supervisor.pendingSideChat = home
        supervisor.attachLiveThread(nil)
        supervisor.beginLiveCall()
        _ = await supervisor.startJob(instructions: "start the report", joinsCall: true)
        guard let side = supervisor.liveThread else { return XCTFail("no side chat adopted") }

        supervisor.noteChatDeleted(Set([side.runtimeSessionID, side.storedSessionID].compactMap { $0 }))
        XCTAssertNil(supervisor.liveThread)
        XCTAssertTrue(fake.leftChats.isEmpty, "the call is still on: its Bot Chat stays held")
        supervisor.detachLiveThread()
        XCTAssertEqual(fake.leftChats.map(\.1), ["st-bot"])
    }

    func testACallWithNoHomeSendsNoContext() async {
        let (supervisor, fake) = makeSupervisor()
        supervisor.attachLiveThread(nil)
        supervisor.beginLiveCall()
        supervisor.noteSideChatContext("User: hello")
        XCTAssertNil(supervisor.sideChatContext, "only a call with a home keeps it")
        _ = await supervisor.startJob(instructions: "check the server", joinsCall: true)
        XCTAssertFalse((fake.submissions.first?.1 ?? "").contains("This call started in"))
    }

    func testLocalLivesFirstSideChatTurnCarriesTheContextOnce() {
        let (supervisor, _) = makeSupervisor()
        supervisor.pendingSideChat = VoiceThreadTarget(runtimeSessionID: "rt-home", storedSessionID: nil, title: "")
        supervisor.attachLiveThread(nil)
        supervisor.noteSideChatContext("User: hi")
        XCTAssertEqual(supervisor.takeSideChatContextForTurn(),
                       "\n\n[This call started in the chat, which is long, so its requests run here. Its latest messages, for context only:]\nUser: hi")
        XCTAssertEqual(supervisor.takeSideChatContextForTurn(), "")
    }

    func testASideChatCallsSaveNamesItsSideChatWithItsChat() {
        let withChat = VoiceTranscriptSaveRequest(callID: "c", engine: .gptLive, sessionID: nil, title: nil, turns: [],
                                                  chatID: "st-home", sideChatID: "st-side")
        XCTAssertEqual(withChat.sideChatID, "st-side")
        // Kept in the outbox and read back.
        let data = try? JSONEncoder().encode(withChat)
        let decoded = data.flatMap { try? JSONDecoder().decode(VoiceTranscriptSaveRequest.self, from: $0) }
        XCTAssertEqual(decoded?.sideChatID, "st-side")
    }

    func testARequestWhoseTurnFailsWhileItGoesPutsTheTurnsBack() async {
        // The turn failed before submit returned: the call adopts no chat, so
        // the home's turns stay for its next request (issue 4376).
        let (supervisor, fake) = makeSupervisor()
        let home = VoiceThreadTarget(runtimeSessionID: "rt-run", storedSessionID: nil, title: "Traffic check")
        supervisor.pendingSideChat = home
        supervisor.pendingSideChatTakesNoTurns = true
        supervisor.attachLiveThread(nil)
        supervisor.beginLiveCall()
        supervisor.noteSideChatContext("Assistant: the bridge is closed")
        let failure = TurnFailure(kind: .generic, layer: "gateway", code: "provider_error", retryable: true,
                                  provider: nil, model: nil, detail: "Provider error", ref: nil, resetAt: nil, textIsForPeople: false)
        fake.onSubmit = { id in
            supervisor.observe(.messageComplete(sessionId: id, messageId: nil, content: "", reasoning: nil), turnFailure: failure)
        }
        _ = await supervisor.startJob(instructions: "check the traffic again", joinsCall: true)

        guard case .failed? = supervisor.jobs.first?.status else { return XCTFail("the failed turn is the job's failure") }
        XCTAssertTrue((fake.submissions.first?.1 ?? "").contains("the bridge is closed"), "the first request carried them")
        XCTAssertEqual(supervisor.sideChatHome, home, "no chat adopted")
        XCTAssertEqual(supervisor.sideChatContext, "Assistant: the bridge is closed", "back for the next request")
    }

    func testARequestCancelledWhileItGoesPutsTheTurnsBack() async {
        // Hermes took it, but the call stopped it before submit returned: the
        // call adopts no chat, so its next request carries the home's turns.
        let (supervisor, fake) = makeSupervisor()
        let home = VoiceThreadTarget(runtimeSessionID: "rt-run", storedSessionID: nil, title: "Traffic check")
        supervisor.pendingSideChat = home
        supervisor.pendingSideChatTakesNoTurns = true
        supervisor.attachLiveThread(nil)
        supervisor.beginLiveCall()
        supervisor.noteSideChatContext("Assistant: the bridge is closed")
        fake.duringSubmit = { [weak supervisor] in
            guard let supervisor, let id = supervisor.jobs.first?.id else { return }
            _ = await supervisor.cancel(jobID: id)
        }
        var adopted: [VoiceThreadTarget] = []
        supervisor.onCallChatAdopted = { adopted.append($0) }
        _ = await supervisor.startJob(instructions: "check the traffic again", joinsCall: true)

        XCTAssertEqual(supervisor.jobs.first?.status, .cancelled)
        XCTAssertEqual(adopted, [], "no chat adopted")
        XCTAssertEqual(fake.cancelled.count, 2, "the cancel is repeated once the turn exists")
        XCTAssertEqual(Set(fake.cancelled).count, 1, "both stop the same turn")
        XCTAssertEqual(supervisor.sideChatHome, home, "no chat adopted")
        XCTAssertEqual(supervisor.sideChatContext, "Assistant: the bridge is closed", "back for the next request")
    }

    func testAResetWhileTheRequestGoesNeverHandsItsTurnsToTheNextCall() async {
        // The call ends mid-submit and a new one starts on the same home:
        // the retired call's turns are never put back into the new one.
        let (supervisor, fake) = makeSupervisor()
        let home = VoiceThreadTarget(runtimeSessionID: "rt-run", storedSessionID: nil, title: "Traffic check")
        supervisor.pendingSideChat = home
        supervisor.pendingSideChatTakesNoTurns = true
        supervisor.attachLiveThread(nil)
        supervisor.beginLiveCall()
        supervisor.noteSideChatContext("Assistant: the bridge is closed")
        fake.duringSubmit = { [weak supervisor] in
            guard let supervisor else { return }
            supervisor.reset()
            supervisor.pendingSideChat = home
            supervisor.pendingSideChatTakesNoTurns = true
            supervisor.attachLiveThread(nil)
            supervisor.beginLiveCall()
        }
        _ = await supervisor.startJob(instructions: "check the traffic again", joinsCall: true)

        XCTAssertEqual(supervisor.sideChatHome, home, "the new call is on the same home")
        XCTAssertNil(supervisor.sideChatContext, "the retired call's turns stay out")
    }

    func testAResetWhileTheReportGoesNeverHandsItsTurnsToTheNextCall() async {
        let (supervisor, fake) = makeSupervisor()
        let home = VoiceThreadTarget(runtimeSessionID: "rt-run", storedSessionID: nil, title: "Traffic check")
        supervisor.pendingSideChat = home
        supervisor.pendingSideChatTakesNoTurns = true
        supervisor.attachLiveThread(nil)
        supervisor.beginLiveCall()
        supervisor.noteSideChatContext("Assistant: the bridge is closed")
        fake.onSurfaceReport = { [weak supervisor] in
            guard let supervisor else { return }
            supervisor.reset()
            supervisor.pendingSideChat = home
            supervisor.pendingSideChatTakesNoTurns = true
            supervisor.attachLiveThread(nil)
            supervisor.beginLiveCall()
        }
        _ = await supervisor.startJob(instructions: "check the traffic again", joinsCall: true)

        XCTAssertTrue(fake.submissions.isEmpty, "nothing is sent")
        XCTAssertEqual(supervisor.sideChatHome, home, "the new call is on the same home")
        XCTAssertNil(supervisor.sideChatContext, "the retired call's turns stay out")
    }

    func testTurnsPutBackReachOnlyTheHomeTheyCameFrom() {
        let (supervisor, _) = makeSupervisor()
        let home = VoiceThreadTarget(runtimeSessionID: "rt-home", storedSessionID: nil, title: "Trip")
        supervisor.pendingSideChat = home
        supervisor.attachLiveThread(nil)
        supervisor.noteSideChatContext("User: hi")
        let taken = supervisor.sideChatContext
        _ = supervisor.takeSideChatContextForTurn()
        supervisor.putBackSideChatContext(taken, from: home)
        XCTAssertEqual(supervisor.sideChatContext, "User: hi", "the same home gets them back")

        // A newer call from another long chat never gets a late put-back.
        _ = supervisor.takeSideChatContextForTurn()
        let other = VoiceThreadTarget(runtimeSessionID: "rt-other", storedSessionID: nil, title: "Work")
        supervisor.pendingSideChat = other
        supervisor.attachLiveThread(nil)
        supervisor.putBackSideChatContext(taken, from: home)
        XCTAssertNil(supervisor.sideChatContext)
        supervisor.putBackSideChatContext(taken, from: nil)
        XCTAssertNil(supervisor.sideChatContext)
    }

    func testAScreenshotBeforeTheFirstRequestSendsTheUserToTheChat() {
        let (supervisor, _) = makeSupervisor()
        supervisor.pendingSideChat = VoiceThreadTarget(runtimeSessionID: "rt-home", storedSessionID: nil, title: "Trip")
        supervisor.attachLiveThread(nil)
        supervisor.beginLiveCall()
        // A photo waits on the call's chat, which a side chat call doesn't have yet.
        supervisor.notePhotoShared(attachmentURI: "file:///photo.jpg", seenByModel: false)
        XCTAssertEqual(supervisor.pendingChatContext, [])
        supervisor.noteScreenshotInAnotherChat(attachmentURI: "file:///shot.png")
        XCTAssertEqual(supervisor.pendingChatContext, [VoiceBackgroundJobSupervisor.screenshotInAnotherChatPrompt])
        // Removed before the call heard of it: the note goes, with nothing to take back.
        supervisor.retractScreenshotNote(attachmentURI: "file:///shot.png", inInstructions: true)
        XCTAssertEqual(supervisor.pendingChatContext, [])

        // A call with neither a chat nor a home hears nothing.
        supervisor.detachLiveThread()
        supervisor.attachLiveThread(nil)
        supervisor.noteScreenshotInAnotherChat(attachmentURI: "file:///other.png")
        XCTAssertEqual(supervisor.pendingChatContext, [])
    }

    // MARK: - Where a new call attaches (issue 3808)

    private func makeAppState(capable: Bool = true, contextUsed: Int = 0) -> AppState {
        let appState = AppState(defaults: makeScratchDefaults("CallSideChatTests"), loadSavedConnection: false)
        appState.notifierPlugin.state = .reported(version: "9.0.0", capabilities: capable ? [CallSideChat.capability] : [])
        appState.activeSessionId = "rt-home"
        appState.updateChatRuntimeState {
            $0.contextMax = 200_000
            $0.contextUsed = contextUsed
        }
        return appState
    }

    private let home = VoiceThreadTarget(runtimeSessionID: "rt-home", storedSessionID: "st-home", title: "Trip")

    func testALongChatOnScreenSendsTheCallToASideChat() async {
        let appState = makeAppState(contextUsed: 60_000)
        let attached = await appState.liveCallAttachment(from: home, source: .composer)
        XCTAssertNil(attached, "the call attaches to no chat")
        XCTAssertEqual(appState.voiceBackgroundJobSupervisor.pendingSideChat, home, "the chat is its home")
    }

    func testAHostThatCantRecapKeepsTheCallInTheChat() async {
        let appState = makeAppState(capable: false, contextUsed: 60_000)
        let attached = await appState.liveCallAttachment(from: home, source: .composer)
        XCTAssertEqual(attached, home)
        XCTAssertNil(appState.voiceBackgroundJobSupervisor.pendingSideChat)
    }

    func testACallFromHermesOrAChatOffScreenJoinsIt() async {
        let appState = makeAppState(contextUsed: 60_000)
        let answered = await appState.liveCallAttachment(from: home, source: .hermesCall)
        XCTAssertEqual(answered, home)
        XCTAssertNil(appState.voiceBackgroundJobSupervisor.pendingSideChat)

        appState.activeSessionId = "rt-other"
        let offScreen = await appState.liveCallAttachment(from: home, source: .composer)
        XCTAssertEqual(offScreen, home, "only the chat on screen's ring is read")
        XCTAssertNil(appState.voiceBackgroundJobSupervisor.pendingSideChat)
    }

    func testACallFromAScheduledRunNeverJoinsIt() async {
        // On any host, long or short: the run takes no messages (issue 4376).
        let appState = makeAppState(capable: false)
        appState.pendingHermesCall = HermesCallOpening(kind: .done, title: "Call watch: bridge traffic", result: "Heavy traffic.",
                                                       ringID: "ring-1", scheduled: true)
        let attached = await appState.liveCallAttachment(from: home, source: .hermesCall)
        XCTAssertNil(attached)
        XCTAssertEqual(appState.voiceBackgroundJobSupervisor.pendingSideChat, home, "the run is the call's home")
        XCTAssertTrue(appState.voiceBackgroundJobSupervisor.pendingSideChatTakesNoTurns)

        // A call from a chat Hermes ran in still joins it.
        appState.pendingHermesCall = HermesCallOpening(kind: .done, title: "Build", result: "Green", ringID: "ring-2")
        let joined = await appState.liveCallAttachment(from: home, source: .hermesCall)
        XCTAssertEqual(joined, home)
        XCTAssertNil(appState.voiceBackgroundJobSupervisor.pendingSideChat)
        XCTAssertFalse(appState.voiceBackgroundJobSupervisor.pendingSideChatTakesNoTurns)
    }

    func testAPictureWaitingKeepsTheCallInTheChat() async throws {
        let appState = makeAppState(contextUsed: 60_000)
        let url = try AttachmentStaging.destination(for: "Screenshot.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let shot = Attachment(id: UUID().uuidString, name: "Screenshot.png", uri: url.absoluteString, mimeType: "image/png", kind: .image)
        appState.setPendingScreenshot(shot, forSession: "rt-home")
        appState.voiceBackgroundJobSupervisor.pendingSideChat = home

        let attached = await appState.liveCallAttachment(from: home, source: .composer)
        XCTAssertEqual(attached, home, "the picture goes with the call's first request")
        XCTAssertNil(appState.voiceBackgroundJobSupervisor.pendingSideChat, "an earlier home is let go")
    }

    private static func compressed(_ count: Int) -> SessionUsageReadout {
        var usage = SessionUsage()
        usage.compressions = count
        return .loaded(usage)
    }

    func testCompressionsReadWithinTheWaitSendTheCallToASideChat() async {
        let appState = makeAppState(contextUsed: 1_000)
        appState.openChatUsageForTesting = { CallSideChatTests.compressed(2) }
        let attached = await appState.liveCallAttachment(from: home, source: .composer)
        XCTAssertNil(attached, "a chat that compressed is long, however full its ring")
        XCTAssertEqual(appState.voiceBackgroundJobSupervisor.pendingSideChat, home)
    }

    func testAChatSwitchedDuringTheWaitJoinsTheCall() async {
        let appState = makeAppState(contextUsed: 1_000)
        appState.openChatUsageForTesting = { [weak appState] in
            appState?.activeSessionId = "rt-other"
            return CallSideChatTests.compressed(2)
        }
        let attached = await appState.liveCallAttachment(from: home, source: .composer)
        XCTAssertEqual(attached, home, "the chat on screen now isn't the one asked about")
        XCTAssertNil(appState.voiceBackgroundJobSupervisor.pendingSideChat)
    }

    func testAPictureStagedDuringTheWaitKeepsTheCallInTheChat() async throws {
        let appState = makeAppState(contextUsed: 1_000)
        let url = try AttachmentStaging.destination(for: "Screenshot.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let shot = Attachment(id: UUID().uuidString, name: "Screenshot.png", uri: url.absoluteString, mimeType: "image/png", kind: .image)
        appState.openChatUsageForTesting = { [weak appState] in
            appState?.setPendingScreenshot(shot, forSession: "rt-home")
            return CallSideChatTests.compressed(2)
        }
        let attached = await appState.liveCallAttachment(from: home, source: .composer)
        XCTAssertEqual(attached, home, "the picture goes with the call's first request")
        XCTAssertNil(appState.voiceBackgroundJobSupervisor.pendingSideChat)
    }

    func testAShortChatWithNoUsageReadJoinsIt() async {
        // Not connected: the usage read answers nil at once, so no compressions.
        let appState = makeAppState(contextUsed: 1_000)
        let attached = await appState.liveCallAttachment(from: home, source: .composer)
        XCTAssertEqual(attached, home)
        XCTAssertNil(appState.voiceBackgroundJobSupervisor.pendingSideChat)
    }

    // MARK: - Where a resumed call's requests run (issue 3916)

    private func makeResumeAppState(capable: Bool = true) -> AppState {
        let appState = AppState(defaults: makeScratchDefaults("CallSideChatTests"), loadSavedConnection: false)
        appState.notifierPlugin.state = .reported(
            version: "9.0.0",
            capabilities: capable ? [CallSideChat.capability, CallSideChat.resumeCapability] : []
        )
        return appState
    }

    func testAResumedCallFromALongHomeRunsInASideChat() async {
        let appState = makeResumeAppState()
        appState.chatUsageForTesting = { _ in CallSideChatTests.compressed(2) }
        let sideChat = await appState.resumedCallWantsSideChat(home, profile: "default")
        XCTAssertTrue(sideChat, "a home that compressed is long, even off screen")
    }

    func testAResumedCallFromAShortHomeJoinsIt() async {
        let appState = makeResumeAppState()
        appState.chatUsageForTesting = { _ in CallSideChatTests.compressed(0) }
        let sideChat = await appState.resumedCallWantsSideChat(home, profile: "default")
        XCTAssertFalse(sideChat)
    }

    func testAHostThatCantRecapAResumedCallJoinsTheHome() async {
        let appState = makeResumeAppState(capable: false)
        appState.chatUsageForTesting = { _ in CallSideChatTests.compressed(2) }
        let sideChat = await appState.resumedCallWantsSideChat(home, profile: "default")
        XCTAssertFalse(sideChat)
    }

    func testAHomeWithNoStoredIDJoinsTheCall() async {
        let appState = makeResumeAppState()
        appState.chatUsageForTesting = { _ in CallSideChatTests.compressed(2) }
        let runtimeOnly = VoiceThreadTarget(runtimeSessionID: "rt-home", storedSessionID: nil, title: "Trip")
        let sideChat = await appState.resumedCallWantsSideChat(runtimeOnly, profile: "default")
        XCTAssertFalse(sideChat, "the recap names the home by its stored id")
    }

    func testABotChatsResumedCallJoinsItsHome() async {
        let appState = makeResumeAppState()
        appState.chatUsageForTesting = { _ in CallSideChatTests.compressed(2) }
        let botHome = VoiceThreadTarget(runtimeSessionID: "rt-bot", storedSessionID: "st-bot",
                                        title: "Furina", profile: "furina")
        let sideChat = await appState.resumedCallWantsSideChat(botHome, profile: "default")
        XCTAssertFalse(sideChat, "the call's row is on this profile, the home on its bot's")
    }

    func testAHomeDeletedDuringTheUsageWaitJoinsTheCall() async {
        let appState = makeResumeAppState()
        appState.chatUsageForTesting = { [weak appState] _ in
            appState?.voiceBackgroundJobSupervisor.noteChatDeleted(["st-home"])
            return CallSideChatTests.compressed(2)
        }
        let sideChat = await appState.resumedCallWantsSideChat(home, profile: "default")
        XCTAssertFalse(sideChat, "a deleted chat is no home")
    }

    func testAResumedCallsRecordingNamesItsHomeAndTakesTheHomesTurnsForItsSideChat() {
        let appState = makeResumeAppState()
        appState.pendingVoiceResume = (sessionID: "row-1", context: VoiceResumeContext(summary: nil, recent: []))
        appState.pendingResumeSideChatContext = "User: where were we?"
        appState.voiceBackgroundJobSupervisor.pendingSideChat = home
        appState.voiceBackgroundJobSupervisor.attachLiveThread(nil)

        appState.beginVoiceCallRecordingForTesting(engine: .gptLive, turns: [])

        XCTAssertEqual(appState.voiceCallRecorder?.recapChatID, "st-home", "the row's saves name the home")
        XCTAssertEqual(appState.voiceBackgroundJobSupervisor.sideChatContext, "User: where were we?",
                       "the new side chat starts with the home's latest turns")
        appState.finishVoiceCallRecording()
    }

    func testAJoinedResumedCallNamesNoRecapHome() {
        let appState = makeResumeAppState()
        appState.pendingVoiceResume = (sessionID: "row-1", context: VoiceResumeContext(summary: nil, recent: []))
        appState.voiceBackgroundJobSupervisor.attachLiveThread(home)

        appState.beginVoiceCallRecordingForTesting(engine: .gptLive, turns: [])

        XCTAssertNil(appState.voiceCallRecorder?.recapChatID, "a joined resume has no side chat to recap")
        XCTAssertNil(appState.voiceBackgroundJobSupervisor.sideChatContext)
        appState.finishVoiceCallRecording()
    }

    // MARK: - A call from a long chat goes on in its last side chat (Eric, 2026-12-13)

    private let side = VoiceThreadTarget(runtimeSessionID: "rt-side", storedSessionID: "st-side", title: "")

    func testTheLastSideChatIsTheHomesWithinTheHourOnItsDashboardAndProfile() {
        let now = Date(timeIntervalSince1970: 10_000)
        let record = CallSideChat.Record(home: home, side: side, dashboard: "d", profile: "default", endedAt: now.addingTimeInterval(-600))
        let records = CallSideChat.keeping(record, in: [])
        let byRuntime = VoiceThreadTarget(runtimeSessionID: "rt-home", storedSessionID: nil, title: "Trip")
        XCTAssertEqual(CallSideChat.latest(in: records, home: byRuntime, dashboard: "d", profile: "default", now: now)?.side, side)
        XCTAssertNil(CallSideChat.latest(in: records, home: home, dashboard: "e", profile: "default", now: now), "another dashboard's")
        XCTAssertNil(CallSideChat.latest(in: records, home: home, dashboard: "d", profile: "work", now: now), "another profile's")
        XCTAssertNil(CallSideChat.latest(in: records, home: home, dashboard: "d", profile: "default",
                                         now: now.addingTimeInterval(CallSideChat.continueWindow)), "past the hour")
        let other = VoiceThreadTarget(runtimeSessionID: "rt-other", storedSessionID: "st-other", title: "")
        XCTAssertNil(CallSideChat.latest(in: records, home: other, dashboard: "d", profile: "default", now: now))
        // A newer call's side chat replaces the home's earlier one.
        let newer = CallSideChat.Record(home: home, side: other, dashboard: "d", profile: "default", endedAt: now)
        let kept = CallSideChat.keeping(newer, in: records)
        XCTAssertEqual(kept.count, 1)
        XCTAssertEqual(CallSideChat.latest(in: kept, home: home, dashboard: "d", profile: "default", now: now)?.side, other)
    }

    func testAnAttachGoingOnInTheLastSideChatTakesItAsTheCallsChatWithNoContext() {
        let (supervisor, _) = makeSupervisor()
        supervisor.pendingSideChat = home
        supervisor.pendingSideChatContext = "User: hi"
        supervisor.pendingSideChatContinuing = side
        supervisor.attachLiveThread(nil)
        XCTAssertEqual(supervisor.liveThread, side, "the requests go on in the side chat")
        XCTAssertEqual(supervisor.callHome, home, "the long chat stays the call's home")
        XCTAssertNil(supervisor.sideChatContext, "the side chat has the home's turns already")
        XCTAssertNil(supervisor.pendingSideChatContinuing)

        // A scheduled run's call keeps no side chat to go on in.
        supervisor.detachLiveThread()
        supervisor.pendingSideChat = home
        supervisor.pendingSideChatTakesNoTurns = true
        supervisor.pendingSideChatContinuing = side
        supervisor.attachLiveThread(nil)
        XCTAssertNil(supervisor.liveThread)
        XCTAssertNil(supervisor.callHome)
    }

    func testACallAgainFromALongChatGoesOnInTheLastCallsSideChat() async {
        let appState = makeAppState(contextUsed: 60_000)
        appState.chatUsageForTesting = { _ in nil }
        let supervisor = appState.voiceBackgroundJobSupervisor
        supervisor.pendingSideChat = home
        supervisor.attachLiveThread(nil)
        appState.beginVoiceCallRecordingForTesting(engine: .localLive, turns: [])
        // The first request made the side chat.
        appState.noteVoiceCallSideChat(side)
        appState.finishVoiceCallRecording()
        supervisor.detachLiveThread()

        let attached = await appState.liveCallAttachment(from: home, source: .composer)
        XCTAssertNil(attached)
        XCTAssertEqual(supervisor.pendingSideChat, home)
        XCTAssertEqual(supervisor.pendingSideChatContinuing, side, "the call goes on in the side chat")

        supervisor.attachLiveThread(nil)
        appState.beginVoiceCallRecordingForTesting(engine: .localLive, turns: [])
        XCTAssertEqual(appState.voiceCallRecorder?.chatID, "st-home", "kept with its home")
        XCTAssertEqual(appState.voiceCallRecorder?.sideChatID, "st-side", "and recapped there from the side chat")
        appState.finishVoiceCallRecording()
    }

    /// A call from a long chat keeps its side chat as its home's: the
    /// adopted chat is noted for the home, not taken as the call's own. A
    /// scheduled run's call takes its own chat (issue 4376).
    func testKeepVoiceCallWithAdoptedChatDispatchesASideChatAndAScheduledRun() {
        let appState = makeAppState(contextUsed: 60_000)
        appState.chatUsageForTesting = { _ in nil }
        let supervisor = appState.voiceBackgroundJobSupervisor
        supervisor.pendingSideChat = home
        supervisor.attachLiveThread(nil)
        appState.beginVoiceCallRecordingForTesting(engine: .localLive, turns: [])
        appState.keepVoiceCallWithAdoptedChat(side)
        XCTAssertEqual(appState.callSideChatInUse?.side, side, "kept for its home's next call")
        XCTAssertEqual(appState.voiceCallRecorder?.sideChatID, "st-side")
        XCTAssertEqual(appState.voiceCallRecorder?.chatID, "st-home")
        XCTAssertEqual(appState.voiceCallAttachment?.thread, home, "the call stays attached to its home, not the adopted side chat")
        appState.finishVoiceCallRecording()
        supervisor.detachLiveThread()

        let scheduled = makeAppState(contextUsed: 60_000)
        scheduled.chatUsageForTesting = { _ in nil }
        let run = scheduled.voiceBackgroundJobSupervisor
        run.pendingSideChat = home
        run.pendingSideChatTakesNoTurns = true
        run.attachLiveThread(nil)
        scheduled.beginVoiceCallRecordingForTesting(engine: .localLive, turns: [])
        scheduled.keepVoiceCallWithAdoptedChat(side)
        XCTAssertNil(scheduled.callSideChatInUse, "a scheduled run's own chat isn't a side chat")
        XCTAssertNil(scheduled.voiceCallRecorder?.sideChatID)
        XCTAssertEqual(scheduled.voiceCallAttachment?.thread, side, "the run's call takes the chat as its own")
        scheduled.finishVoiceCallRecording()
    }

    func testACallSavingNothingStillKeepsItsSideChatAtHangUp() async {
        let appState = makeAppState(contextUsed: 60_000)
        appState.chatUsageForTesting = { _ in nil }
        let supervisor = appState.voiceBackgroundJobSupervisor
        supervisor.pendingSideChat = home
        supervisor.attachLiveThread(nil)
        // No recorder (Save calls off): the first request's side chat is noted all the same.
        appState.noteVoiceCallSideChat(side)
        XCTAssertNil(appState.voiceCallRecorder)
        // Every mode's hang-up lets go of the home.
        supervisor.detachLiveThread()
        XCTAssertNil(appState.callSideChatInUse)

        _ = await appState.liveCallAttachment(from: home, source: .composer)
        XCTAssertEqual(supervisor.pendingSideChatContinuing, side, "kept at hang-up, saved or not")
    }

    func testASideChatThatCompressedIsntGoneOnIn() async {
        let appState = makeAppState(contextUsed: 60_000)
        let supervisor = appState.voiceBackgroundJobSupervisor
        supervisor.pendingSideChat = home
        supervisor.attachLiveThread(nil)
        appState.beginVoiceCallRecordingForTesting(engine: .gptLive, turns: [])
        appState.noteVoiceCallSideChat(side)
        appState.finishVoiceCallRecording()
        supervisor.detachLiveThread()

        appState.chatUsageForTesting = { _ in CallSideChatTests.compressed(1) }
        _ = await appState.liveCallAttachment(from: home, source: .composer)
        XCTAssertEqual(supervisor.pendingSideChat, home)
        XCTAssertNil(supervisor.pendingSideChatContinuing, "a long side chat would pause the call: a new one")

        appState.chatUsageForTesting = { _ in .nothingYet }
        _ = await appState.liveCallAttachment(from: home, source: .composer)
        XCTAssertNil(supervisor.pendingSideChatContinuing, "a side chat Hermes no longer has is gone: a new one")
    }

    func testAKeptChatWithNoStoredIDIsNamedByHermesLiveRowAtHangUp() async {
        let appState = makeAppState()
        appState.hostStoredChatIDForTesting = { thread, _, _ in thread.runtimeSessionID == "rt-new" ? "st-new" : nil }
        let chat = VoiceThreadTarget(runtimeSessionID: "rt-new", storedSessionID: nil, title: "Márta", profile: "marta")
        appState.voiceBackgroundJobSupervisor.attachLiveThread(chat)
        appState.beginVoiceCallRecordingForTesting(engine: .localLive, turns: [])
        let recorder = appState.voiceCallRecorder
        XCTAssertNil(recorder?.chatID, "the device has no stored id for it")
        appState.finishVoiceCallRecording()
        for _ in 0..<50 where recorder?.chatID == nil { await Task.yield() }
        XCTAssertEqual(recorder?.chatID, "st-new")
        XCTAssertEqual(recorder?.chatProfile, "marta", "saved in the bot's profile, where the chat is")
        // Issue 4475: a call again within the window goes on in that row,
        // as one whose stored id the device knew at hang-up does.
        XCTAssertEqual(appState.lastChatCall?.chatID, "st-new")
        XCTAssertTrue(appState.lastChatCall?.recorder === recorder)
        // The next call's start finds the id too, so it matches that row.
        XCTAssertEqual(appState.voiceCallChatID(for: chat, profile: "default"), "st-new")
    }

    /// Issue 4520: a call again within the window goes on in the row the
    /// hang-up's lookup named, also when the stored id is the runtime id
    /// itself (the identity index records no such mapping, so the next
    /// start finds no stored id and matches by the runtime id).
    func testACallAgainAfterTheHangUpsLookupGoesOnAsThatCall() async {
        let appState = makeAppState()
        appState.hostStoredChatIDForTesting = { thread, _, _ in thread.runtimeSessionID }
        let chat = VoiceThreadTarget(runtimeSessionID: "rt-same", storedSessionID: nil, title: "Márta", profile: "marta")
        let supervisor = appState.voiceBackgroundJobSupervisor
        supervisor.attachLiveThread(chat)
        appState.beginVoiceCallRecordingForTesting(engine: .localLive, turns: [])
        let first = appState.voiceCallRecorder
        appState.finishVoiceCallRecording()
        for _ in 0..<50 where appState.lastChatCall == nil { await Task.yield() }
        XCTAssertEqual(first?.chatID, "rt-same")
        XCTAssertTrue(appState.lastChatCall?.recorder === first)

        // As a call does: the hang-up lets the chat go, the next call takes it again.
        supervisor.detachLiveThread()
        supervisor.attachLiveThread(chat)
        appState.beginVoiceCallRecordingForTesting(engine: .localLive, turns: [])
        XCTAssertNotNil(appState.voiceCallRecorder)
        XCTAssertFalse(appState.voiceCallRecorder === first)
        XCTAssertEqual(appState.voiceCallRecorder?.callID, first?.callID, "the call again goes on as the first")
        XCTAssertNil(appState.lastChatCall)
    }

    /// Issue 4520: a newer call begun before the hang-up's lookup returns
    /// is the one a call again goes on as: the late lookup names the first
    /// call's row but doesn't put that call back in its place.
    func testALateLookupDoesntBringTheLastCallBackOverANewerOne() async {
        let appState = makeAppState()
        final class Lookup {
            var held: CheckedContinuation<Void, Never>?
            var asked = 0
        }
        let lookup = Lookup()
        appState.hostStoredChatIDForTesting = { _, _, _ in
            lookup.asked += 1
            guard lookup.asked == 1 else { return nil }
            await withCheckedContinuation { lookup.held = $0 }
            return "st-new"
        }
        let chat = VoiceThreadTarget(runtimeSessionID: "rt-new", storedSessionID: nil, title: "Márta", profile: "marta")
        appState.voiceBackgroundJobSupervisor.attachLiveThread(chat)
        appState.beginVoiceCallRecordingForTesting(engine: .localLive, turns: [])
        let first = appState.voiceCallRecorder
        appState.finishVoiceCallRecording()
        for _ in 0..<50 where lookup.held == nil { await Task.yield() }
        XCTAssertNotNil(lookup.held, "the lookup is out")

        appState.beginVoiceCallRecordingForTesting(engine: .localLive, turns: [])
        let second = appState.voiceCallRecorder
        XCTAssertFalse(second === first)
        lookup.held?.resume()
        for _ in 0..<50 where first?.chatID == nil { await Task.yield() }
        XCTAssertEqual(first?.chatID, "st-new", "the first call's row is still named")
        XCTAssertNil(appState.lastChatCall, "the newer call stays the one to go on as")
        XCTAssertTrue(appState.voiceCallRecorder === second)
    }

    /// Issue 4475: the hang-up asks the call's own client, taken as the call
    /// began, for its chat's stored id, not whatever is on screen by then.
    func testTheHangUpAsksTheCallsOwnClientForItsChatsStoredID() async {
        let appState = makeAppState()
        let callClient = HermesClient(connection: HermesConnection(baseUrl: "https://call.example", ticket: "t"), profile: "default")
        appState.client = callClient
        appState.isConnected = true
        var asked: HermesClient?
        appState.hostStoredChatIDForTesting = { _, _, client in
            asked = client
            return "st-new"
        }
        let chat = VoiceThreadTarget(runtimeSessionID: "rt-new", storedSessionID: nil, title: "Márta", profile: "marta")
        appState.voiceBackgroundJobSupervisor.attachLiveThread(chat)
        appState.beginVoiceCallRecordingForTesting(engine: .localLive, turns: [])
        let recorder = appState.voiceCallRecorder
        appState.client = HermesClient(connection: HermesConnection(baseUrl: "https://other.example", ticket: "t"), profile: "default")
        appState.finishVoiceCallRecording()
        for _ in 0..<50 where recorder?.chatID == nil { await Task.yield() }
        XCTAssertEqual(recorder?.chatID, "st-new")
        XCTAssertTrue(asked === callClient, "the call's own client")
    }

    /// #4652's review: a chat that names no profile is looked up in the
    /// call's, also when the screen has switched to another profile of the
    /// same dashboard before the hang-up.
    func testTheHangUpLooksUpAChatWithNoProfileInTheCallsProfile() async {
        let appState = makeAppState()
        appState.activeProfile = "marta"
        var askedProfile: String?
        appState.hostStoredChatIDForTesting = { _, profile, _ in
            askedProfile = profile
            return "st-new"
        }
        let chat = VoiceThreadTarget(runtimeSessionID: "rt-new", storedSessionID: nil, title: "Márta", profile: nil)
        appState.voiceBackgroundJobSupervisor.attachLiveThread(chat)
        appState.beginVoiceCallRecordingForTesting(engine: .localLive, turns: [])
        let recorder = appState.voiceCallRecorder
        XCTAssertEqual(recorder?.profile, "marta")
        appState.activeProfile = "default"
        appState.finishVoiceCallRecording()
        for _ in 0..<50 where recorder?.chatID == nil { await Task.yield() }
        XCTAssertEqual(recorder?.chatID, "st-new")
        XCTAssertEqual(askedProfile, "marta", "the call's profile, not the one on screen now")
    }
}
