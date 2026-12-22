import XCTest
@testable import Conduit

final class ChatFreshnessTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func resolve(_ input: ChatFreshness.Inputs) -> ChatFreshness {
        ChatFreshness.resolve(input, now: now)
    }

    func testAChatWithNoRowsSaysNothing() {
        // Its own opening and empty states speak; a second line would
        // double them.
        XCTAssertEqual(resolve(.init(hasRows: false, isSynchronizing: true)), .hidden)
        XCTAssertEqual(resolve(.init(hasRows: false, isStale: true)), .hidden)
    }

    func testASavedCopyOnScreenWhileHermesIsReachableIsBeingChecked() {
        // The case the line exists for: cached rows up, Hermes not yet heard.
        XCTAssertEqual(resolve(.init(hasRows: true, savedCopyOnScreen: true)), .checking)
    }

    func testARunningReadOverRowsIsBeingChecked() {
        XCTAssertEqual(resolve(.init(hasRows: true, isSynchronizing: true)), .checking)
    }

    func testCheckingOutranksStaleAndConfirmation() {
        let input = ChatFreshness.Inputs(
            hasRows: true, isSynchronizing: true, isStale: true,
            confirmedAt: now.addingTimeInterval(-1)
        )
        XCTAssertEqual(resolve(input), .checking)
    }

    func testTheOfflineBannerAndAnOpenErrorAreNotRepeated() {
        XCTAssertEqual(resolve(.init(hasRows: true, offlineBannerShown: true, savedCopyOnScreen: true)), .hidden)
        XCTAssertEqual(resolve(.init(hasRows: true, openFailed: true, isStale: true)), .hidden)
    }

    func testAStaleChatThatIsNotBeingCheckedMayBeBehind() {
        XCTAssertEqual(resolve(.init(hasRows: true, isStale: true)), .mayBeOutOfDate)
    }

    func testStaleOutranksARecentConfirmation() {
        // A confirmation from before a failed read proves nothing now.
        let input = ChatFreshness.Inputs(hasRows: true, isStale: true, confirmedAt: now.addingTimeInterval(-1))
        XCTAssertEqual(resolve(input), .mayBeOutOfDate)
    }

    func testAFreshConfirmationSaysUpToDateOnlyBriefly() {
        let confirmed = { (age: TimeInterval) -> ChatFreshness in
            self.resolve(.init(hasRows: true, confirmedAt: self.now.addingTimeInterval(-age)))
        }
        XCTAssertEqual(confirmed(0), .upToDate)
        XCTAssertEqual(confirmed(ChatFreshness.confirmationLinger - 0.1), .upToDate)
        XCTAssertEqual(confirmed(ChatFreshness.confirmationLinger), .hidden)
        XCTAssertEqual(confirmed(600), .hidden)
    }

    func testAConfirmationFromTheFutureIsNotProof() {
        XCTAssertEqual(resolve(.init(hasRows: true, confirmedAt: now.addingTimeInterval(30))), .hidden)
    }

    func testASettledChatWithNoConfirmationSaysNothing() {
        XCTAssertEqual(resolve(.init(hasRows: true)), .hidden)
    }
}
