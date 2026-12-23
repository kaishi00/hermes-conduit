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

    func testARunningTurnSaysNothingBecauseItsOwnRowAtTheEndSpeaks() {
        // The thinking, working and streaming rows already say Hermes is
        // busy at the transcript's end; a glyph there would double them.
        XCTAssertEqual(resolve(.init(hasRows: true, isSynchronizing: true, liveTurnRunning: true)), .hidden)
        XCTAssertEqual(resolve(.init(hasRows: true, liveTurnRunning: true, isStale: true)), .hidden)
        XCTAssertEqual(
            resolve(.init(hasRows: true, liveTurnRunning: true, confirmedAt: now.addingTimeInterval(-1))),
            .hidden
        )
    }

    func testTheOfflineBannerAndAnOpenErrorAreNotRepeated() {
        XCTAssertEqual(resolve(.init(hasRows: true, offlineBannerShown: true, savedCopyOnScreen: true)), .hidden)
        XCTAssertEqual(resolve(.init(hasRows: true, openFailed: true, isStale: true)), .hidden)
    }

    func testAFailedOpenOverRowsOffersARetryWhenAnotherTryCanHelp() {
        // A restore that failed for now keeps the chat and says so, with a
        // Retry, instead of leaving only a red line or walking out.
        XCTAssertEqual(
            resolve(.init(hasRows: true, openFailed: true, openFailedRetryable: true)),
            .couldNotRestore
        )
        // Outranks the checking and stale states the failure leaves behind.
        XCTAssertEqual(
            resolve(.init(hasRows: true, openFailed: true, openFailedRetryable: true,
                          isSynchronizing: true, isStale: true)),
            .couldNotRestore
        )
    }

    func testAFailedOpenThatRetryingCannotFixStaysQuiet() {
        // Gone, refused or a Kanban worker's: the error says it.
        XCTAssertEqual(resolve(.init(hasRows: true, openFailed: true, openFailedRetryable: false)), .hidden)
    }

    func testARetryableFailureNeedsRowsAndGivesWayToTheBannerAndALiveTurn() {
        XCTAssertEqual(resolve(.init(hasRows: false, openFailed: true, openFailedRetryable: true)), .hidden)
        XCTAssertEqual(
            resolve(.init(hasRows: true, offlineBannerShown: true, openFailed: true, openFailedRetryable: true)),
            .hidden
        )
        XCTAssertEqual(
            resolve(.init(hasRows: true, openFailed: true, openFailedRetryable: true, liveTurnRunning: true)),
            .hidden
        )
    }

    func testAStaleChatThatIsNotBeingCheckedCouldNotBeChecked() {
        XCTAssertEqual(resolve(.init(hasRows: true, isStale: true)), .couldNotCheck)
    }

    func testStaleOutranksARecentConfirmation() {
        // A confirmation from before a failed read proves nothing now.
        let input = ChatFreshness.Inputs(hasRows: true, isStale: true, confirmedAt: now.addingTimeInterval(-1))
        XCTAssertEqual(resolve(input), .couldNotCheck)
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

    func testEachResultRingsTheButtonAsItReads() {
        XCTAssertEqual(ChatFreshness.hidden.outline, .none)
        XCTAssertEqual(ChatFreshness.checking.outline, .arc)
        XCTAssertEqual(ChatFreshness.upToDate.outline, .success)
        XCTAssertEqual(ChatFreshness.couldNotCheck.outline, .failure)
        XCTAssertEqual(ChatFreshness.couldNotRestore.outline, .failure)
    }

    func testTheOutlineGrowsFromTheArcToAFullCircle() {
        let steps = stride(from: 0.0, through: ChatFreshness.outlineGrowth, by: 0.05)
            .map { ChatFreshness.outlineLength(progress: ChatFreshness.outlineProgress(elapsed: $0)) }
        XCTAssertEqual(steps.first, ChatFreshness.arcLength, "no jump from the arc")
        XCTAssertEqual(steps, steps.sorted())
        XCTAssertEqual(ChatFreshness.outlineLength(progress: ChatFreshness.outlineProgress(elapsed: 60)), 1, accuracy: 1e-9)
        XCTAssertEqual(ChatFreshness.outlineProgress(elapsed: -1), 0)
    }

    func testAResultNeverDrawsTheOtherResultsColour() {
        for progress in [0.0, 0.5, 1] {
            XCTAssertEqual(ChatFreshness.Outline.failure.opacity(of: .success, progress: progress), 0)
            XCTAssertEqual(ChatFreshness.Outline.success.opacity(of: .failure, progress: progress), 0)
            XCTAssertEqual(ChatFreshness.Outline.arc.opacity(of: .success, progress: progress), 0)
        }
        XCTAssertEqual(ChatFreshness.Outline.failure.opacity(of: .failure, progress: 1), 1)
    }

    func testWhatOneChatShowsNeverShowsOnAnother() {
        let paced = ChatFreshnessShown(conversation: "a", state: .upToDate)
        XCTAssertEqual(paced.state(for: "a"), .upToDate)
        XCTAssertEqual(paced.state(for: "b"), .hidden)
    }
}
