import XCTest
@testable import Conduit

/// What the open chat says about reading its messages, and when.
final class ChatUpdateGateTests: XCTestCase {
    private let start = ContinuousClock.now
    private let one = ChatUpdateFacts.Chat(dashboard: UUID(), conversation: .init(profile: "default", sessionID: "one"))

    private func facts(checking: Bool = false, failed: Bool = false) -> ChatUpdateFacts {
        ChatUpdateFacts(chat: one, checking: checking, failed: failed)
    }

    private func at(_ milliseconds: Int) -> ContinuousClock.Instant { start + .milliseconds(milliseconds) }

    func testAnUpToDateChatSaysNothing() {
        var gate = ChatUpdateGate()
        XCTAssertNil(gate.step(facts(), now: at(0)), "Nothing to wait for either")
        XCTAssertEqual(gate.status, .hidden)
    }

    func testAQuickReadIsNeverShown() {
        var gate = ChatUpdateGate()
        XCTAssertEqual(gate.step(facts(checking: true), now: at(0)), .milliseconds(800))
        XCTAssertEqual(gate.step(facts(checking: true), now: at(700)), .milliseconds(100))
        XCTAssertEqual(gate.status, .hidden)
        XCTAssertEqual(gate.step(facts(), now: at(750)), .milliseconds(200))
        XCTAssertNil(gate.step(facts(), now: at(950)))
        XCTAssertEqual(gate.status, .hidden)
    }

    func testASlowReadShowsAndGoesOnceItsDone() {
        var gate = ChatUpdateGate()
        _ = gate.step(facts(checking: true), now: at(0))
        XCTAssertNil(gate.step(facts(checking: true), now: at(800)))
        XCTAssertEqual(gate.status, .checking)
        _ = gate.step(facts(), now: at(2_000))
        XCTAssertNil(gate.step(facts(), now: at(2_200)))
        XCTAssertEqual(gate.status, .hidden)
        XCTAssertEqual(gate.step(facts(checking: true), now: at(3_000)), .milliseconds(800), "The next read waits anew")
    }

    func testTwoReadsOfOneCheckNeitherBlinkNorWaitTwice() {
        var gate = ChatUpdateGate()
        _ = gate.step(facts(checking: true), now: at(0))
        _ = gate.step(facts(), now: at(500))
        XCTAssertEqual(gate.step(facts(checking: true), now: at(600)), .milliseconds(200))
        _ = gate.step(facts(checking: true), now: at(800))
        XCTAssertEqual(gate.status, .checking)
        _ = gate.step(facts(), now: at(900))
        XCTAssertEqual(gate.status, .checking)
        _ = gate.step(facts(checking: true), now: at(1_000))
        XCTAssertEqual(gate.status, .checking)
    }

    /// The timer that ends the first check ran late: the next read doesn't take over its wait.
    func testAReadAfterThePauseWaitsAnewWhenTheTimerIsLate() {
        for shown in [false, true] {
            var gate = ChatUpdateGate()
            let ended = shown ? 1_000 : 500
            _ = gate.step(facts(checking: true), now: at(0))
            _ = gate.step(facts(checking: true), now: at(ended - 1))
            _ = gate.step(facts(), now: at(ended))
            XCTAssertEqual(gate.status, shown ? .checking : .hidden)
            XCTAssertEqual(gate.step(facts(checking: true), now: at(ended + 400)), .milliseconds(800))
            XCTAssertEqual(gate.status, .hidden)
        }
    }

    func testAFailureWaitsForTheReadStillRunningAndStaysThroughItsRetry() {
        var gate = ChatUpdateGate()
        _ = gate.step(facts(checking: true, failed: true), now: at(0))
        XCTAssertEqual(gate.status, .hidden, "A read that may still put it right is running")
        _ = gate.step(facts(failed: true), now: at(300))
        XCTAssertNil(gate.step(facts(failed: true), now: at(500)))
        XCTAssertEqual(gate.status, .failed)
        XCTAssertNil(gate.step(facts(failed: true), now: at(90_000)), "It doesn't time out")
        _ = gate.step(facts(checking: true, failed: true), now: at(90_001))
        _ = gate.step(facts(checking: true, failed: true), now: at(95_000))
        XCTAssertEqual(gate.status, .failed)
        XCTAssertNil(gate.step(facts(), now: at(95_001)))
        XCTAssertEqual(gate.status, .hidden, "A read that worked takes it down at once")
    }

    func testAnotherChatOrAnotherStatusStartsOver() {
        for next in [
            ChatUpdateFacts(chat: .init(dashboard: one.dashboard, conversation: .init(profile: "default", sessionID: "two"))),
            ChatUpdateFacts(chat: .init(dashboard: one.dashboard, conversation: .init(profile: "other", sessionID: "one"))),
            ChatUpdateFacts(chat: .init(dashboard: UUID(), conversation: one.conversation)),
            ChatUpdateFacts()
        ] {
            for before in [facts(checking: true), facts(failed: true)] {
                var gate = ChatUpdateGate()
                _ = gate.step(before, now: at(0))
                _ = gate.step(before, now: at(800))
                XCTAssertNotEqual(gate.status, .hidden)
                XCTAssertNil(gate.step(next, now: at(801)))
                XCTAssertEqual(gate.status, .hidden)
            }
        }
    }

    @MainActor
    func testTheDisplayNeverSpeaksForAnotherChat() async {
        let display = ChatUpdateDisplay()
        await display.follow(facts(failed: true))
        XCTAssertEqual(display.status(for: facts(failed: true)), .failed)
        let two = ChatUpdateFacts(chat: .init(dashboard: one.dashboard, conversation: .init(profile: "default", sessionID: "two")), failed: true)
        XCTAssertEqual(display.status(for: two), .hidden, "Before the gate has even seen the move")
        XCTAssertEqual(display.status(for: ChatUpdateFacts()), .hidden)
    }

    /// A compaction under a running turn makes the rows stale with no read
    /// made, so nothing failed; a read that works takes a failure down.
    @MainActor
    func testStaleRowsAloneAreNotAFailedRead() {
        let chat = ChatState()
        chat.transcriptFreshnessIsStale = true
        XCTAssertFalse(chat.chatUpdateFailed)
        chat.chatUpdateFailed = true
        chat.transcriptFreshnessIsStale = false
        XCTAssertFalse(chat.chatUpdateFailed)
    }
}
