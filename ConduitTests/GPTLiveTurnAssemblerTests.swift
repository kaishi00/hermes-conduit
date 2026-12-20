import XCTest
@testable import Conduit

final class GPTLiveTurnAssemblerTests: XCTestCase {
    func testSpeechStartFlushesTheSpentTailBeforeTheNextTurn() {
        var turns = GPTLiveProtocol.TurnAssembler(keepsUserTurnAcrossAssistantSpeech: true)
        _ = turns.receive(.inputTranscript("Compare them"), now: 1)
        _ = turns.receive(.delegation(id: "one", text: ""), now: 2)
        _ = turns.receive(.inputTranscript(" please"), now: 2.1)
        XCTAssertEqual(turns.receive(.speechStarted, now: 2.2), [
            .turnDone(role: "user", transcript: " please"), .speechStarted])
        _ = turns.receive(.inputTranscript("New question"), now: 2.3)
        _ = turns.receive(.outputTranscript("Okay"), now: 2.4)
        XCTAssertEqual(turns.flushUserTurn(), .turnDone(role: "user", transcript: "New question"))
    }

    func testSpentTailEndsBeforeImmediateFollowUpAndReplayCannotCloseTheNewQuestion() {
        var turns = GPTLiveProtocol.TurnAssembler(keepsUserTurnAcrossAssistantSpeech: true)
        let first = GPTLiveProtocol.ServerEvent.delegation(id: "one", text: "")
        _ = turns.receive(.inputTranscript("Compare them"), now: 1)
        _ = turns.receive(first, now: 2)
        _ = turns.receive(.inputTranscript(" please"), now: 2.1)
        XCTAssertEqual(turns.receive(.outputTranscript("Sure"), now: 2.3), [
            .turnDone(role: "user", transcript: " please"), .outputTranscript("Sure")])
        _ = turns.receive(.inputTranscript("Now the route"), now: 2.5)
        XCTAssertEqual(turns.receive(first, now: 2.6), [])
        XCTAssertEqual(turns.flushUserTurn(), .turnDone(role: "user", transcript: "Now the route"))
    }

    func testPhoneKeepsTheWholeQuestionAcrossAssistantSpeech() {
        var turns = GPTLiveProtocol.TurnAssembler(keepsUserTurnAcrossAssistantSpeech: true)
        XCTAssertEqual(turns.receive(.inputTranscript("Am I aller")), [.inputTranscript("Am I aller")])
        XCTAssertEqual(turns.receive(.outputTranscript("Let me check.")), [.outputTranscript("Let me check.")])
        XCTAssertTrue(turns.hasOpenUserTurn)
        XCTAssertEqual(turns.receive(.speechStarted), [.speechStarted])
        XCTAssertEqual(turns.receive(.inputTranscript("gic to")), [
            .turnDone(role: "assistant", transcript: "Let me check."), .inputTranscript("gic to"),
        ])
        XCTAssertEqual(turns.receive(.outputTranscript("Okay.")), [.outputTranscript("Okay.")])
        _ = turns.receive(.inputTranscript(" peanuts?"))
        XCTAssertEqual(turns.flushUserTurn(), .turnDone(role: "user", transcript: "Am I allergic to peanuts?"))
        XCTAssertNil(turns.flushUserTurn())
    }

    func testUserQuietAndDelegationEndOnlyTheirUserTurn() {
        var turns = GPTLiveProtocol.TurnAssembler(keepsUserTurnAcrossAssistantSpeech: true)
        _ = turns.receive(.inputTranscript("What was my first address?"))
        _ = turns.receive(.outputTranscript("I think it was "))
        XCTAssertEqual(turns.flushUserTurn(), .turnDone(role: "user", transcript: "What was my first address?"))
        XCTAssertTrue(turns.hasOpenAssistantTurn)
        XCTAssertEqual(turns.receive(.inputTranscript("And my second?")), [
            .turnDone(role: "assistant", transcript: "I think it was "), .inputTranscript("And my second?"),
        ])
        _ = turns.receive(.outputTranscript("I'll look it up."))
        let delegation = GPTLiveProtocol.ServerEvent.delegation(id: "dlg_1", text: "")
        XCTAssertEqual(turns.receive(delegation), [.turnDone(role: "user", transcript: "And my second?"), delegation])
        XCTAssertEqual(turns.flushAssistantTurn(), .turnDone(role: "assistant", transcript: "I'll look it up."))
        XCTAssertFalse(turns.hasOpenTurn)
    }

    func testExplicitCompletionReplacesOnlyItsSpeakersPendingText() {
        var turns = GPTLiveProtocol.TurnAssembler(keepsUserTurnAcrossAssistantSpeech: true)
        _ = turns.receive(.inputTranscript("I was born in Rom"))
        _ = turns.receive(.outputTranscript("Okay."))
        let final = GPTLiveProtocol.ServerEvent.turnDone(role: "user", transcript: "I was born in Rome.")
        XCTAssertEqual(turns.receive(final), [final])
        XCTAssertFalse(turns.hasOpenUserTurn)
        XCTAssertTrue(turns.hasOpenAssistantTurn)
        _ = turns.receive(.inputTranscript("What do you remember?"))
        XCTAssertEqual(turns.flushUserTurn(), .turnDone(role: "user", transcript: "What do you remember?"))
    }

    func testClosingFlushesEachOpenSpeakerOnce() {
        var turns = GPTLiveProtocol.TurnAssembler(keepsUserTurnAcrossAssistantSpeech: true)
        _ = turns.receive(.inputTranscript("Hello"))
        _ = turns.receive(.outputTranscript("Hi"))
        let ended = GPTLiveProtocol.ServerEvent.sessionClosed(reason: nil)
        XCTAssertEqual(turns.receive(ended), [
            .turnDone(role: "user", transcript: "Hello"), .turnDone(role: "assistant", transcript: "Hi"), ended,
        ])
        XCTAssertFalse(turns.hasOpenTurn)
    }

    func testWatchDefaultStillFinishesUserWhenAssistantStarts() {
        var turns = GPTLiveProtocol.TurnAssembler()
        _ = turns.receive(.inputTranscript("Hello"))
        XCTAssertEqual(turns.openTurnQuietInterval, GPTLiveProtocol.TurnAssembler.userQuietInterval)
        XCTAssertEqual(turns.receive(.outputTranscript("Hi")), [
            .turnDone(role: "user", transcript: "Hello"), .outputTranscript("Hi"),
        ])
        XCTAssertEqual(turns.openTurnQuietInterval, GPTLiveProtocol.TurnAssembler.quietInterval)
        XCTAssertEqual(turns.flush(), .turnDone(role: "assistant", transcript: "Hi"))
    }
}
