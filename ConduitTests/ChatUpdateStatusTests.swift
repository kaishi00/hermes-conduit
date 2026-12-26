import XCTest
@testable import Conduit

final class ChatUpdateStatusTests: XCTestCase {
    func testOnlyAnUnexpiredReadShowsConfirmation() {
        let now = ContinuousClock.now
        XCTAssertEqual(ChatUpdateStatus.resolve(now: now), .hidden)
        XCTAssertEqual(ChatUpdateStatus.resolve(confirmedUntil: now + .milliseconds(1), now: now), .confirmed)
        XCTAssertEqual(ChatUpdateStatus.resolve(confirmedUntil: now, now: now), .hidden)
    }

    func testCheckingAndStalenessTakePrecedenceOverAnEarlierRead() {
        let now = ContinuousClock.now
        let deadline = now + .seconds(1)
        XCTAssertEqual(ChatUpdateStatus.resolve(checking: true, stale: true, confirmedUntil: deadline, now: now), .checking)
        XCTAssertEqual(ChatUpdateStatus.resolve(stale: true, confirmedUntil: deadline, now: now), .failed)
    }

    func testAnExistingFailureGetsAJumpRingButNotAnotherGlyph() {
        for status in [ChatUpdateStatus.offline, .restoreFailed] {
            XCTAssertEqual(ChatUpdateStatus.resolve(reportedFailure: status, checking: true, stale: true), status)
            XCTAssertFalse(status.showsGlyph)
        }
        XCTAssertTrue(ChatUpdateStatus.failed.showsGlyph)
    }

    func testOpenErrorOrRunningTurnDoesNotGainAnotherStatus() {
        XCTAssertEqual(ChatUpdateStatus.resolve(hasOtherStatus: true, checking: true, stale: true), .hidden)
    }

    @MainActor
    func testStartingATurnDiscardsThePreviousRead() {
        let chat = ChatState()
        chat.chatUpdateRead = .init(dashboard: nil, conversation: .init(profile: "default", sessionID: "one"))
        chat.turnState = .running
        chat.turnState = .idle
        XCTAssertNil(chat.chatUpdateRead)
    }

    func testReadBelongsToItsDashboardProfileAndConversation() {
        let dashboard = UUID()
        let conversation = ChatScrollSessionKey(profile: "default", sessionID: "one")
        let now = ContinuousClock.now
        let read = ChatUpdateStatus.Read(dashboard: dashboard, conversation: conversation, now: now)
        XCTAssertEqual(read.deadline(dashboard: dashboard, conversation: conversation), now + .seconds(3))
        XCTAssertNil(read.deadline(dashboard: UUID(), conversation: conversation))
        XCTAssertNil(read.deadline(dashboard: dashboard, conversation: .init(profile: "other", sessionID: "one")))
        XCTAssertNil(read.deadline(dashboard: dashboard, conversation: .init(profile: "default", sessionID: "two")))
    }
}
