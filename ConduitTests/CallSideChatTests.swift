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
}
