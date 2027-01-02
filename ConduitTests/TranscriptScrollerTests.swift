import Combine
import XCTest
@testable import Conduit

/// Stands in for the transcript's collection view: rows stacked from the
/// top of the content, each with a frame, as the layout gives every row
/// one. Like UIKit, an offset set is not clamped and reports back as a
/// scroll before it returns. Row changes, and the room the scroller asks
/// for, take effect at the next pass (`layOut`).
@MainActor
private final class FakeTranscriptSurface: TranscriptScrollSurface {
    weak var scroller: TranscriptScroller?
    var contentOffsetY: CGFloat = 0
    private(set) var contentHeight: CGFloat = 0
    var viewportHeight: CGFloat = 800
    var insetTop: CGFloat = 0
    var insetBottom: CGFloat = 0
    var isTracking = false
    var isDecelerating = false
    private(set) var reservedContentHeight: CGFloat = 0
    private(set) var rowsHeight: CGFloat = 0
    /// The room the scroller asked for last, laid out at the next pass.
    private(set) var askedReserve: CGFloat = 0
    var sets: [(y: CGFloat, animated: Bool)] = []
    /// The rows in transcript order, with their heights.
    private var transcript: [(id: String, height: CGFloat)]
    private var frames: [TranscriptRowFrame] = []

    init(ids: [String] = (0..<10).map { "m\($0)" }, rowHeight: CGFloat = 400) {
        transcript = ids.map { ($0, rowHeight) }
        stack()
    }

    func setContentOffsetY(_ y: CGFloat, animated: Bool) {
        sets.append((y, animated))
        contentOffsetY = y
        scroller?.surfaceScrolled()
    }

    func frame(ofRow id: String) -> TranscriptRowFrame? {
        frames.first { $0.id == id }
    }

    func rows(crossing band: ClosedRange<CGFloat>) -> [TranscriptRowFrame] {
        frames.filter { $0.maxY > band.lowerBound && $0.minY < band.upperBound }
    }

    func reserveContentHeight(_ height: CGFloat) {
        askedReserve = height
    }

    /// The layout's pass: the rows stacked, the content at least the room
    /// asked for, and the scroller's callback inside it.
    func layOut() {
        stack()
        scroller?.layoutChanged()
    }

    /// A bar above or below the transcript changed height (the composer,
    /// Predictive's chips, the keyboard): the insets change in a pass of
    /// their own.
    func insetsChanged() {
        scroller?.layoutChanged()
    }

    /// The bar under the transcript changes height as
    /// TranscriptViewController.applyInsets applies it: a bar giving back
    /// height first lets the scroller grow its room, laid out at once; then
    /// the inset, where UIKit pulls an offset past the new end back to it;
    /// then the pass that applies it.
    func applyBottomInset(_ bottom: CGFloat) {
        if scroller?.bottomInsetWillShrink(to: bottom) == true { layOut() }
        insetBottom = bottom
        let end = max(-insetTop, contentHeight + insetBottom - viewportHeight)
        if contentOffsetY > end {
            contentOffsetY = end
            scroller?.surfaceScrolled()
        }
        scroller?.layoutChanged()
        scroller?.bottomInsetApplied()
    }

    /// The user moved the content with a finger, then let go.
    func userScroll(to y: CGFloat) {
        isTracking = true
        scroller?.userDragBegan()
        contentOffsetY = y
        scroller?.surfaceScrolled()
        isTracking = false
        scroller?.userDragEnded()
    }

    /// A fling moved the content to `y`, and is still moving.
    func fling(to y: CGFloat) {
        isDecelerating = true
        contentOffsetY = y
        scroller?.surfaceScrolled()
    }

    /// The fling came to rest (scrollViewDidEndDecelerating).
    func flingRests() {
        isDecelerating = false
        scroller?.surfaceScrolled()
    }

    func contains(_ id: String) -> Bool {
        transcript.contains { $0.id == id }
    }

    func setHeight(_ id: String, _ height: CGFloat) {
        guard let index = transcript.firstIndex(where: { $0.id == id }) else { return XCTFail("no row \(id)") }
        transcript[index].height = height
    }

    func append(_ id: String, height: CGFloat) {
        transcript.append((id, height))
    }

    func insert(_ ids: [String], height: CGFloat, at index: Int) {
        transcript.insert(contentsOf: ids.map { ($0, height) }, at: index)
    }

    func remove(_ id: String) {
        transcript.removeAll { $0.id == id }
    }

    /// The row becomes another (a reply streaming in settling into the
    /// chat's own row), in the same place.
    func replace(_ id: String, with newID: String, height: CGFloat? = nil) {
        guard let index = transcript.firstIndex(where: { $0.id == id }) else { return XCTFail("no row \(id)") }
        transcript[index] = (newID, height ?? transcript[index].height)
    }

    func replaceAll(_ ids: [String], height: CGFloat) {
        transcript = ids.map { ($0, height) }
    }

    /// Where the row's top sits under the visible top.
    func top(of id: String) -> CGFloat? {
        frame(ofRow: id).map { $0.minY - contentOffsetY - insetTop }
    }

    private func stack() {
        var y: CGFloat = 0
        frames = transcript.map { row in
            defer { y += row.height }
            return TranscriptRowFrame(id: row.id, minY: y, maxY: y + row.height)
        }
        reservedContentHeight = askedReserve
        rowsHeight = y
        contentHeight = max(y, reservedContentHeight)
    }
}

/// TranscriptScroller's rules, ported rule by rule from the tests of the
/// lazy stack's scroll engine it replaced (#1533, the transcript rewrite).
/// The rules that existed only for the lazy stack (rows without frames,
/// SwiftUI's own offset writes, cards announcing their height) have no
/// port: every row has a frame here.
@MainActor
final class TranscriptScrollerTests: XCTestCase {
    private var clock: TimeInterval = 100
    private var events: [TranscriptScrollerEvent] = []
    /// Every scroller a test makes, alive until the test ends. The fake
    /// surface holds its scroller weakly (as the real one does), so a test
    /// that keeps only the surface would otherwise talk to a freed scroller
    /// and pass without testing anything.
    private var scrollers: [TranscriptScroller] = []
    /// Work the scroller scheduled for later, run by the test when it
    /// chooses.
    private var scheduled: [(delay: TimeInterval, body: @MainActor () -> Void)] = []

    private let keyA = ChatScrollSessionKey(profile: "p", sessionID: "a")
    private let keyB = ChatScrollSessionKey(profile: "p", sessionID: "b")

    override func setUp() {
        super.setUp()
        clock = 100
        events = []
        scrollers = []
        scheduled = []
    }

    /// Runs the main run loop until every block already on the main queue
    /// has run: the queue is FIFO, so a marker queued now runs after them.
    private func drainMainQueue() {
        let drained = expectation(description: "earlier main-queue blocks ran")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 10)
    }

    private func runScheduled() {
        let bodies = scheduled
        scheduled = []
        bodies.forEach { $0.body() }
    }

    private func identity(_ sessionID: String) -> ChatScrollSessionIdentity {
        ChatScrollSessionIdentity(
            profile: "p",
            canonicalSessionID: sessionID,
            equivalentSessionIDs: [sessionID],
            isReconciling: false,
            settledRevision: 0
        )
    }

    private static func ids(_ range: Range<Int>) -> [String] {
        range.map { "m\($0)" }
    }

    private static func messages(_ range: Range<Int>) -> [ChatMessage] {
        range.map { index in
            ChatMessage(
                id: "m\(index)",
                role: index % 2 == 0 ? .user : .assistant,
                content: "Message \(index)",
                timestamp: "2026-01-01T00:00:00Z"
            )
        }
    }

    /// A scroller showing session "a" with ten messages, m0...m9, 400 pt
    /// each on a surface 800 pt tall: attached, it's at the end, 3200.
    private func makeScroller(
        surface providedSurface: FakeTranscriptSurface? = nil,
        reducedMotion: Bool = false,
        attached: Bool = true
    ) -> (TranscriptScroller, FakeTranscriptSurface) {
        let surface = providedSurface ?? FakeTranscriptSurface()
        let scroller = TranscriptScroller(
            now: { [unowned self] in self.clock },
            prefersReducedMotion: { reducedMotion },
            schedule: { [unowned self] delay, body in self.scheduled.append((delay, body)) }
        )
        scrollers.append(scroller)
        scroller.onEvent = { [unowned self] event in self.events.append(event) }
        surface.scroller = scroller
        scroller.renderedSessionChanged(
            to: keyA,
            identity: identity("a"),
            viaNotification: false,
            viewportTransitionGeneration: 1
        )
        scroller.transcriptChanged(
            messages: Self.messages(0..<10),
            transcriptRevision: 1,
            viewportTransitionGeneration: 1,
            isInitialSync: true
        )
        if attached { scroller.attach(surface) }
        return (scroller, surface)
    }

    // MARK: - Following

    func testFollowingPinsToTheEndInTheSameLayoutPass() {
        let (scroller, surface) = makeScroller()
        XCTAssertEqual(surface.contentOffsetY, 3200, "attaching lands on the latest message")

        surface.setHeight("m9", 1000)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 3800)
        XCTAssertTrue(surface.sets.allSatisfy { !$0.animated }, "following never animates")
        XCTAssertTrue(scroller.isFollowingLatest)
        XCTAssertFalse(scroller.showsJumpToLatest)
    }

    func testFollowingPinsWhenTheViewportShrinks() {
        let (_, surface) = makeScroller()
        surface.viewportHeight = 500
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 3500)
    }

    /// Predictive's chips appearing over the composer grow only the bottom
    /// inset (iOS 26's safe-area bar).
    func testFollowingPinsWhenTheBottomBarGrows() {
        let (scroller, surface) = makeScroller()
        surface.insetBottom = 52
        surface.insetsChanged()
        XCTAssertEqual(surface.contentOffsetY, 3252, "the reply's end stays above the chips")
        surface.insetBottom = 104
        surface.insetsChanged()
        XCTAssertEqual(surface.contentOffsetY, 3304)
        XCTAssertTrue(scroller.isFollowingLatest)
    }

    func testABottomBarGrowingLeavesABrowsingReaderAlone() {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 1000)
        surface.insetBottom = 52
        surface.insetsChanged()
        XCTAssertEqual(surface.contentOffsetY, 1000)
        XCTAssertEqual(scroller.mode, .browsing)
    }

    func testFollowingPinsWhenTheBottomBarShrinks() {
        let (scroller, surface) = makeScroller()
        surface.insetBottom = 52
        surface.insetsChanged()
        XCTAssertEqual(surface.contentOffsetY, 3252)
        surface.insetBottom = 0
        surface.insetsChanged()
        XCTAssertEqual(surface.contentOffsetY, 3200, "no empty space left where the chips were")
        XCTAssertTrue(scroller.isFollowingLatest)
    }

    /// A reader just above the end, browsing, when the bar shrinks under
    /// them: past the new end, but they didn't scroll there.
    func testABottomBarShrinkingLeavesABrowsingReaderBrowsing() {
        let surface = FakeTranscriptSurface()
        surface.insetBottom = 120
        let (scroller, _) = makeScroller(surface: surface)
        XCTAssertEqual(surface.contentOffsetY, 3320)
        surface.userScroll(to: 3250)
        XCTAssertEqual(scroller.mode, .browsing)
        surface.insetBottom = 0
        surface.insetsChanged()
        XCTAssertEqual(surface.contentOffsetY, 3200, "moved up to the new end: no empty space under the last message")
        XCTAssertEqual(scroller.mode, .browsing)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 3200, "and the next pass leaves them there")
        XCTAssertEqual(scroller.mode, .browsing)
    }

    /// A browsing reader 70 pt above the end drags while the bar shrinks
    /// 120 pt: letting go past the new end is the bar's doing, so they are
    /// moved up to it and stay browsing.
    func testABottomBarShrinkingUnderADragLeavesTheReaderBrowsing() {
        let surface = FakeTranscriptSurface()
        surface.insetBottom = 120
        let (scroller, _) = makeScroller(surface: surface)
        surface.userScroll(to: 3250)
        XCTAssertEqual(scroller.mode, .browsing)
        surface.isTracking = true
        scroller.userDragBegan()
        surface.insetBottom = 0
        surface.insetsChanged()
        XCTAssertEqual(surface.contentOffsetY, 3250, "a finger owns the offset")
        surface.isTracking = false
        scroller.userDragEnded()
        XCTAssertEqual(surface.contentOffsetY, 3200)
        XCTAssertEqual(scroller.mode, .browsing)
    }

    /// A following reader nudges the chat a little while the chips appear:
    /// letting go, they follow again, at the end above the chips.
    func testAFollowingReaderDraggingWhileTheBarGrowsFollowsAgain() {
        let (scroller, surface) = makeScroller()
        surface.isTracking = true
        scroller.userDragBegan()
        surface.contentOffsetY = 3190
        scroller.surfaceScrolled()
        surface.insetBottom = 52
        surface.insetsChanged()
        XCTAssertEqual(surface.contentOffsetY, 3190, "a finger owns the offset")
        surface.isTracking = false
        scroller.userDragEnded()
        XCTAssertTrue(scroller.isFollowingLatest)
        XCTAssertEqual(surface.contentOffsetY, 3252)
    }

    /// A following reader who scrolls well away while the chips appear stays
    /// where they went.
    func testAFollowingReaderScrollingAwayWhileTheBarGrowsStaysBrowsing() {
        let (scroller, surface) = makeScroller()
        surface.isTracking = true
        scroller.userDragBegan()
        surface.contentOffsetY = 1000
        scroller.surfaceScrolled()
        surface.insetBottom = 52
        surface.insetsChanged()
        surface.isTracking = false
        scroller.userDragEnded()
        XCTAssertEqual(scroller.mode, .browsing)
        XCTAssertEqual(surface.contentOffsetY, 1000)
    }

    /// Just past the near-bottom distance once the chips are counted, but
    /// within it as the chat was when the finger came down: follows again.
    func testAFollowingReaderIsMeasuredAgainstTheBarAtDragStart() {
        let (scroller, surface) = makeScroller()
        surface.isTracking = true
        scroller.userDragBegan()
        surface.contentOffsetY = 3170
        scroller.surfaceScrolled()
        surface.insetBottom = 52
        surface.insetsChanged()
        surface.isTracking = false
        scroller.userDragEnded()
        XCTAssertTrue(scroller.isFollowingLatest, "30 pt from the end it had; 82 pt from the new one")
        XCTAssertEqual(surface.contentOffsetY, 3252)
    }

    /// A browsing reader who drags back near the end while the chips appear
    /// follows again, the same as with no bar change.
    func testABrowsingReaderDraggingBackNearTheEndWhileTheBarGrowsFollows() {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 1000)
        surface.isTracking = true
        scroller.userDragBegan()
        surface.contentOffsetY = 3180
        scroller.surfaceScrolled()
        surface.insetBottom = 52
        surface.insetsChanged()
        surface.isTracking = false
        scroller.userDragEnded()
        XCTAssertTrue(scroller.isFollowingLatest, "20 pt from the end it had")
        XCTAssertEqual(surface.contentOffsetY, 3252)
    }

    /// A finger resting on the chat (no scroll) when the chips appear: the
    /// pin waits, and the lift takes it.
    func testABottomBarChangeUnderAFingerPinsWhenItLifts() {
        let (scroller, surface) = makeScroller()
        surface.isTracking = true
        surface.insetBottom = 52
        surface.insetsChanged()
        XCTAssertEqual(surface.contentOffsetY, 3200, "a finger owns the offset")
        surface.isTracking = false
        scroller.userDragEnded()
        XCTAssertEqual(surface.contentOffsetY, 3252)
        XCTAssertTrue(scroller.isFollowingLatest)
    }

    /// Chips appearing during a fling: the end they leave is taken once the
    /// fling rests.
    func testABottomBarChangeDuringAFlingPinsOnceItRests() {
        let (_, surface) = makeScroller()
        surface.isDecelerating = true
        surface.insetBottom = 52
        surface.insetsChanged()
        XCTAssertEqual(surface.contentOffsetY, 3200, "momentum owns the offset")
        surface.flingRests()
        XCTAssertEqual(surface.contentOffsetY, 3252)
    }

    func testFollowingRepairsAnOvershootWhenContentShrinks() {
        let (_, surface) = makeScroller()
        surface.setHeight("m9", 100)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 2900, "no empty space left under the last message")
    }

    /// UIKit never clamps the offset on its own: one left past the end
    /// (written by something else) is put back at once.
    func testFollowingPinsAnOffsetLeftPastTheEnd() {
        let (scroller, surface) = makeScroller()
        surface.contentOffsetY = 3300
        scroller.surfaceScrolled()
        XCTAssertEqual(surface.contentOffsetY, 3200)
        XCTAssertTrue(scroller.isFollowingLatest)
    }

    /// Issue #3872: an unasked upward move while following (no scroller write,
    /// no finger, fling or animated move) pins back on the same surface
    /// callback without waiting for another layout pass.
    func testFollowingPinsAnUnaskedUpwardMoveWithoutWaitingForLayout() {
        let (scroller, surface) = makeScroller()
        surface.contentOffsetY = 2625
        scroller.surfaceScrolled()
        XCTAssertEqual(surface.contentOffsetY, 3200, "a sub-screen unasked upward move pins back at once")
        XCTAssertTrue(scroller.isFollowingLatest)

        surface.contentOffsetY = 1200
        scroller.surfaceScrolled()
        XCTAssertEqual(surface.contentOffsetY, 3200, "a multi-screen unasked upward move pins back at once")
        XCTAssertTrue(scroller.isFollowingLatest)

        // Relatching near the end by a user drag still settles gently without
        // snapping until content moves.
        surface.userScroll(to: 1000)
        surface.userScroll(to: 3170)
        XCTAssertTrue(scroller.isFollowingLatest)
        XCTAssertEqual(surface.contentOffsetY, 3170)
        scroller.surfaceScrolled()
        XCTAssertEqual(surface.contentOffsetY, 3170, "an unchanged offset after relatching does not snap")
    }

    /// Issue #3872: an unasked upward move while following at a reply hold
    /// pins back to the hold without disarming it.
    func testFollowingPinsAnUnaskedUpwardMoveBackToReplyHold() {
        let (scroller, surface) = sendIntoHold()
        let hold = surface.contentOffsetY
        XCTAssertTrue(scroller.isFollowingLatest)
        XCTAssertTrue(scroller.replyHoldArmed)

        surface.contentOffsetY = hold - 1200
        scroller.surfaceScrolled()
        XCTAssertEqual(surface.contentOffsetY, hold, "returns to the stop")
        XCTAssertTrue(scroller.isFollowingLatest)
        XCTAssertTrue(scroller.replyHoldArmed, "moving upward does not disarm the hold")
    }

    func testFollowingLeavesARubberBandPastTheEndToTheFinger() {
        let (scroller, surface) = makeScroller()
        surface.isTracking = true
        surface.contentOffsetY = 3300
        scroller.surfaceScrolled()
        XCTAssertEqual(surface.contentOffsetY, 3300)
    }

    func testFollowingDoesNotFightAFingerOnTheScreen() {
        let (_, surface) = makeScroller()
        surface.isTracking = true
        surface.setHeight("m9", 1000)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 3200)
    }

    // MARK: - Opening and closing rows

    /// Eric's report: opening a Thinking or tool row at the end of the chat
    /// jumped far down. Following pinned the content's new end, so the
    /// tapped header went off the top and the end of the row showed.
    func testOpeningARowAtTheEndKeepsTheTappedRowStill() {
        let (scroller, surface) = makeScroller()
        let tappedTop = surface.top(of: "m9")
        scroller.userWillToggleRow("m9")
        surface.setHeight("m9", 1000)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 3200, "the row the reader tapped stays where it was")
        XCTAssertEqual(surface.top(of: "m9"), tappedTop)
        XCTAssertEqual(scroller.mode, .browsing)
        XCTAssertTrue(scroller.showsJumpToLatest)

        runScheduled()
        XCTAssertEqual(scroller.mode, .browsing, "the reader is reading what they opened")
        surface.append("m10", height: 400)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 3200, "new rows below do not pull them away")
    }

    func testOpeningAShortRowAtTheEndFollowsAgainOnceItHasOpened() {
        let (scroller, surface) = makeScroller()
        scroller.userWillToggleRow("m9")
        surface.setHeight("m9", 430)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 3200)

        runScheduled()
        XCTAssertTrue(scroller.isFollowingLatest, "still at the end, so still following")
        XCTAssertEqual(surface.contentOffsetY, 3230)
        surface.setHeight("m9", 800)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 3600)
    }

    func testOnlyTheLatestToggleSettles() {
        let (scroller, surface) = makeScroller()
        scroller.userWillToggleRow("m9")
        scroller.userWillToggleRow("m9")
        surface.setHeight("m9", 420)
        surface.layOut()
        runScheduled()
        XCTAssertTrue(scroller.isFollowingLatest)
        XCTAssertEqual(surface.sets.filter { $0.y == 3220 }.count, 1, "one settle, one pin")
    }

    /// A command after a toggle drops its settle: a reader the command left
    /// browsing stays browsing, even once rows under them shrink to within
    /// the near-bottom distance.
    func testACommandAfterAToggleCancelsItsSettle() {
        let (scroller, surface) = makeScroller()
        scroller.userWillToggleRow("m9")
        surface.setHeight("m9", 430)
        surface.layOut()
        scroller.explicitMessageRequested(id: "m7")
        XCTAssertEqual(surface.contentOffsetY, 2800)
        surface.setHeight("m9", 20)
        surface.layOut()
        XCTAssertEqual(surface.distanceFromBottom, 20)

        runScheduled()
        XCTAssertEqual(scroller.mode, .browsing, "the row the reader asked for is not undone by a pin")
        XCTAssertEqual(surface.contentOffsetY, 2800)
    }

    /// The reader taps a row whose top is above the screen (a long tool
    /// card's header just under the bar): it opens downward and stays
    /// still, rather than the first row starting on screen.
    func testOpeningARowThatStartsAboveTheScreenKeepsItStill() {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 2100)
        scroller.userWillToggleRow("m5")
        surface.setHeight("m5", 1000)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 2100)
        XCTAssertEqual(surface.top(of: "m5"), -100)
    }

    func testClosingARowAtTheEndLeavesNoEmptySpace() {
        let (scroller, surface) = makeScroller()
        scroller.userWillToggleRow("m8")
        surface.setHeight("m8", 100)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 2900, "the shorter content sits on the end")
        XCTAssertTrue(scroller.isFollowingLatest)
    }

    func testAToggleUnderAFingerChangesNothing() {
        let (scroller, surface) = makeScroller()
        surface.isTracking = true
        scroller.userWillToggleRow("m9")
        XCTAssertTrue(scroller.isFollowingLatest)
        XCTAssertTrue(scheduled.isEmpty)
    }

    // MARK: - Browsing

    /// A reader just above the end whose content shrinks (a row closing, a
    /// turn's live rows settling) is left over empty space that UIKit never
    /// closes on its own.
    func testABrowsingReaderLeftPastTheEndReturnsToTheLatestMessage() {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 3000)
        XCTAssertEqual(scroller.mode, .browsing)
        surface.setHeight("m8", 200)
        surface.setHeight("m9", 100)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 2700)
        XCTAssertTrue(scroller.isFollowingLatest)
    }

    func testDraggingAwayStopsFollowingAndNewRowsLeaveTheReaderAlone() {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 1000)
        XCTAssertEqual(scroller.mode, .browsing)
        XCTAssertTrue(scroller.showsJumpToLatest)

        surface.append("m10", height: 800)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 1000, "rows arriving below never move the reader")
        XCTAssertTrue(events.contains(.flushPersistence))
    }

    func testAPendingQuestionArrivingDoesNotMoveABrowsingReader() {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 1000)
        let pendingQuestion = ChatMessage(
            id: "clarify-pending",
            role: .clarify,
            content: "Continue?",
            timestamp: "2026-01-01T00:00:00Z",
            clarify: ClarifyActivity(
                requestId: "request-1",
                question: "Continue?",
                choices: [],
                status: .pending
            )
        )

        scroller.transcriptChanged(
            messages: Self.messages(0..<10) + [pendingQuestion],
            transcriptRevision: 2,
            viewportTransitionGeneration: 1
        )
        surface.append("clarify-pending", height: 300)
        surface.layOut()

        XCTAssertEqual(surface.contentOffsetY, 1000)
        XCTAssertEqual(scroller.mode, .browsing)
        XCTAssertTrue(scroller.showsJumpToLatest)
    }

    func testScrollingBackNearTheEndResumesFollowing() {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 1000)
        surface.userScroll(to: 3170)
        XCTAssertTrue(scroller.isFollowingLatest)
        XCTAssertFalse(scroller.showsJumpToLatest)

        surface.setHeight("m9", 800)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 3600)
    }

    /// Coming back down tells AppState, so a long chat can let go of its
    /// oldest loaded pages (issue 1828); following from the start doesn't.
    func testScrollingBackDownToTheLatestRowSaysSo() {
        let (scroller, surface) = makeScroller()
        XCTAssertFalse(events.contains(.reachedLatest))
        surface.userScroll(to: 1000)
        XCTAssertFalse(events.contains(.reachedLatest))
        surface.userScroll(to: 3170)
        XCTAssertTrue(scroller.isFollowingLatest)
        XCTAssertEqual(events.filter { $0 == .reachedLatest }.count, 1)
        XCTAssertEqual(
            events.filter { if case .browsingOlderRows = $0 { return true } else { return false } },
            [.browsingOlderRows(true), .browsingOlderRows(false)]
        )
    }

    func testAFlingThatReachesTheEndResumesFollowing() {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 1000)
        surface.fling(to: 3190)
        XCTAssertTrue(scroller.isFollowingLatest)

        surface.setHeight("m9", 800)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 3190, "no pin while the fling still moves")
        surface.isDecelerating = false
        surface.setHeight("m9", 900)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 3700)
    }

    func testAFlickAwayThatEndsNearTheEndStopsFollowingOnceItLeaves() {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 3180)
        XCTAssertTrue(scroller.isFollowingLatest, "let go within the relatch distance")

        surface.fling(to: 3150)
        XCTAssertEqual(scroller.mode, .browsing, "momentum carried the reader away")
        surface.fling(to: 2600)
        surface.flingRests()

        surface.setHeight("m9", 1000)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 2600, "new rows do not pull the reader back")
    }

    /// Dragged past the end and let go: the bounce carries the reader back
    /// up, away from the end, and never relatches while it moves; at rest
    /// at the end they follow.
    func testMomentumAwayFromTheEndNeverRelatchesWhileItMoves() {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 1000)
        surface.isTracking = true
        scroller.userDragBegan()
        surface.contentOffsetY = 3250
        scroller.surfaceScrolled()
        surface.isTracking = false
        surface.isDecelerating = true
        scroller.userDragEnded()

        surface.fling(to: 3230)
        XCTAssertEqual(scroller.mode, .browsing)
        surface.fling(to: 3200)
        XCTAssertEqual(scroller.mode, .browsing)
        surface.flingRests()
        XCTAssertTrue(scroller.isFollowingLatest)
    }

    func testTheTopRowOnScreenIsTrackedAndSavedWhileBrowsing() throws {
        let (scroller, surface) = makeScroller()
        events = []
        surface.userScroll(to: 1100)
        XCTAssertEqual(scroller.topVisibleMessageID, "m2")
        XCTAssertTrue(events.contains(.persistSnapshot(keyA)))

        let snapshot = try XCTUnwrap(scroller.renderedViewportSnapshot()?.snapshot)
        XCTAssertFalse(snapshot.followsLatest)
        XCTAssertEqual(snapshot.anchorSourceMessageID, "m2")
    }

    // MARK: - Rows changing height (cards, pictures, Load earlier)

    /// A reader browsing at 2000, with m5 at the visible top.
    private func browsingReader() -> (TranscriptScroller, FakeTranscriptSurface) {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 2000)
        XCTAssertEqual(scroller.mode, .browsing)
        surface.sets = []
        return (scroller, surface)
    }

    func testARowGrowingAboveTheReaderMovesThemByAsMuchInItsPass() {
        let (scroller, surface) = browsingReader()
        surface.setHeight("m2", 627)
        XCTAssertEqual(surface.contentOffsetY, 2000, "the offset moves in the layout pass, not before it")
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 2227)
        XCTAssertEqual(surface.sets.map(\.animated), [false])
        XCTAssertEqual(surface.top(of: "m5"), 0)
        XCTAssertEqual(scroller.mode, .browsing)
    }

    func testARowOnScreenGrowsBelowWhatTheReaderLooksAt() {
        let (_, surface) = browsingReader()
        surface.setHeight("m5", 627)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 2000)
        XCTAssertTrue(surface.sets.isEmpty)
    }

    /// A picture loading at the top of a tall row whose top is above the
    /// screen: the first row starting on screen stays still.
    func testARowGrowingAcrossTheTopKeepsTheFirstRowOnScreenStill() {
        let (_, surface) = makeScroller()
        surface.userScroll(to: 2100)
        surface.setHeight("m5", 627)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 2327)
        XCTAssertEqual(surface.top(of: "m6"), 300)
    }

    func testARowShrinkingAboveTheReaderMovesThemUpButNotPastTheTop() {
        let (_, surface) = makeScroller()
        surface.userScroll(to: 100)
        surface.setHeight("m0", 173)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 0, "held at the top")
    }

    func testARowGrowingAboveAReaderNearTheEndKeepsThemBrowsing() {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 3100)
        XCTAssertEqual(scroller.mode, .browsing, "100 pt from the end")
        surface.setHeight("m2", 627)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 3327)
        XCTAssertEqual(scroller.mode, .browsing, "still 100 pt from the end")
    }

    /// Rows under the reader shrink as much as one above them grows: the
    /// end is above where their row would put them, so they're at the
    /// latest message, following it.
    func testAGrowthWithNoRoomLeftTakesTheReaderToTheEndAndTheyFollow() {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 3100)
        surface.setHeight("m2", 627)
        surface.setHeight("m9", 100)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 3127)
        XCTAssertTrue(scroller.isFollowingLatest)
    }

    /// 60 pt above the end, a row above grows 10 pt as the last one shrinks
    /// 30: keeping the reader's row puts them 30 pt short of the end, near
    /// enough to follow again, and the pass ends at the end.
    func testAKeepThatLeavesTheReaderFollowingEndsThePassAtTheEnd() {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 3140)
        XCTAssertEqual(scroller.mode, .browsing, "60 pt from the end")
        surface.sets = []
        surface.setHeight("m2", 410)
        surface.setHeight("m9", 370)
        surface.layOut()
        XCTAssertTrue(scroller.isFollowingLatest)
        XCTAssertEqual(surface.sets.map(\.y), [3150, 3180], "the row kept, then the end")
        XCTAssertEqual(surface.sets.map(\.animated), [false, false])
        XCTAssertEqual(surface.distanceFromBottom, 0)
    }

    func testARowGrowingAboveTheReaderWhileRowsBelowShrinkStillMovesThem() {
        let (_, surface) = browsingReader()
        surface.setHeight("m2", 627)
        surface.setHeight("m9", 100)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 2227)
    }

    /// A picture or a card measuring during a fling: the offset moves in
    /// that pass and the fling goes on from there, so what's under it
    /// stays put.
    func testARowGrowingAboveTheReaderDuringAFlingMovesThemAtOnce() {
        let (scroller, surface) = browsingReader()
        surface.isDecelerating = true
        surface.setHeight("m2", 627)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 2227)
        XCTAssertEqual(surface.sets.map(\.animated), [false])
        XCTAssertEqual(scroller.mode, .browsing)
    }

    func testARowGrowingAboveTheReaderUnderAFingerMovesThemAtOnce() {
        let (_, surface) = browsingReader()
        surface.isTracking = true
        surface.setHeight("m2", 627)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 2227, "the row under the finger stays under it")
    }

    func testTwoRowsGrowingAboveTheReaderInOnePassAddUp() {
        let (_, surface) = browsingReader()
        surface.setHeight("m1", 500)
        surface.setHeight("m2", 527)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 2227)
    }

    func testRowsGrowingInSeparatePassesMoveTheReaderEachTime() {
        let (_, surface) = browsingReader()
        surface.setHeight("m1", 500)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 2100)
        surface.setHeight("m2", 527)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 2227)
    }

    func testGrowthBelowTheReaderNeverMovesThem() {
        let (_, surface) = browsingReader()
        surface.setHeight("m8", 627)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 2000)
        XCTAssertTrue(surface.sets.isEmpty)
    }

    /// Load earlier: the page lands above the reader, and the pass that
    /// lays it out moves the offset by its height, then by what its
    /// estimates were off as its rows measure. No hold, no time limit.
    func testEarlierMessagesKeepTheReaderOnTheSameRow() {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 500)
        scroller.transcriptChanged(
            messages: Self.messages(-5..<10),
            transcriptRevision: 2,
            viewportTransitionGeneration: 1
        )
        surface.insert(Self.ids(-5..<0), height: 120, at: 0)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 1100, "the offset grows by exactly the page's height")

        surface.setHeight("m-1", 70)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 1050)
        XCTAssertEqual(scroller.mode, .browsing)
    }

    /// The page can be laid out before its transcript reaches the
    /// scroller: the reader's row holds in that pass all the same.
    func testEarlierMessagesLaidOutBeforeTheirTranscriptKeepTheRow() {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 500)
        surface.insert(Self.ids(-5..<0), height: 120, at: 0)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 1100)
        scroller.transcriptChanged(
            messages: Self.messages(-5..<10),
            transcriptRevision: 2,
            viewportTransitionGeneration: 1
        )
        XCTAssertEqual(surface.contentOffsetY, 1100)
    }

    /// A reader at the top, the Load earlier row above their message: the
    /// page lands between the two, and the reader stays on their message,
    /// not on the row they tapped, which stays first.
    func testEarlierMessagesUnderTheLoadEarlierRowKeepTheReaderOnTheirMessage() {
        let surface = FakeTranscriptSurface(ids: [TranscriptRow.loadEarlierID] + Self.ids(0..<10))
        surface.setHeight(TranscriptRow.loadEarlierID, 44)
        surface.layOut()
        let (scroller, _) = makeScroller(surface: surface)
        surface.userScroll(to: 0)
        XCTAssertEqual(scroller.mode, .browsing)
        scroller.transcriptChanged(
            messages: Self.messages(-5..<10),
            transcriptRevision: 2,
            viewportTransitionGeneration: 1
        )
        surface.insert(Self.ids(-5..<0), height: 120, at: 1)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 600, "the offset grows by exactly the page's height")
        XCTAssertEqual(surface.top(of: "m0"), 44)
    }

    func testEarlierMessagesWhileFollowingStayAtTheEnd() {
        let (scroller, surface) = makeScroller()
        scroller.transcriptChanged(
            messages: Self.messages(-5..<10),
            transcriptRevision: 2,
            viewportTransitionGeneration: 1
        )
        surface.insert(Self.ids(-5..<0), height: 120, at: 0)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 3800)
        XCTAssertTrue(scroller.isFollowingLatest)
    }

    func testARowGrowingAboveTheReaderAsEarlierMessagesLandMovesThemByBoth() {
        let (_, surface) = browsingReader()
        surface.insert(Self.ids(-5..<0), height: 120, at: 0)
        surface.setHeight("m2", 627)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 2827)
    }

    /// The reader's row goes (a send waiting on screen becoming the chat's
    /// own row): the next row of their place stands in, and stays still.
    func testWhenTheReadersRowGoesTheNextOneStandsIn() {
        let (_, surface) = makeScroller()
        surface.userScroll(to: 500)
        XCTAssertEqual(surface.top(of: "m3"), 700)
        surface.remove("m2")
        surface.layOut()
        XCTAssertEqual(surface.top(of: "m3"), 700)
        XCTAssertEqual(surface.contentOffsetY, 100)
    }

    /// A reply filling the screen settles into the chat's own row, under a
    /// new id: the row above it stands in, so nothing moves.
    func testAReplyFillingTheScreenSettlingIntoItsRowMovesNothing() {
        let surface = FakeTranscriptSurface()
        surface.append("m10", height: 80)
        surface.append("streaming", height: 2000)
        surface.layOut()
        let (scroller, _) = makeScroller(surface: surface)
        surface.userScroll(to: 4500)
        XCTAssertEqual(scroller.mode, .browsing)
        surface.replace("streaming", with: "m11", height: 1990)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 4500)
        XCTAssertEqual(surface.top(of: "m10"), -500)
    }

    // MARK: - Session switches

    func testASessionSwitchLandsOnTheLatestMessageWithoutAnimation() {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 1000)

        scroller.renderedSessionChanged(
            to: keyB,
            identity: identity("b"),
            viaNotification: false,
            viewportTransitionGeneration: 2
        )
        XCTAssertTrue(scroller.isFollowingLatest)
        XCTAssertEqual(surface.contentOffsetY, 3200)

        scroller.transcriptChanged(
            messages: Self.messages(100..<140),
            transcriptRevision: 3,
            viewportTransitionGeneration: 2,
            activeSessionKey: keyB
        )
        surface.replaceAll(Self.ids(100..<140), height: 225)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 8200)
        XCTAssertTrue(surface.sets.allSatisfy { !$0.animated })
    }

    func testAnEquivalentSessionSpellingIsNotASwitch() {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 1000)
        let aliasIdentity = ChatScrollSessionIdentity(
            profile: "p",
            canonicalSessionID: "a",
            equivalentSessionIDs: ["a", "runtime-a"],
            isReconciling: false,
            settledRevision: 1
        )
        scroller.renderedSessionChanged(
            to: ChatScrollSessionKey(profile: "p", sessionID: "runtime-a"),
            identity: aliasIdentity,
            viaNotification: false,
            viewportTransitionGeneration: 1
        )
        XCTAssertEqual(scroller.mode, .browsing)
        XCTAssertEqual(surface.contentOffsetY, 1000)
    }

    func testASessionSwitchForgetsTheReadersRow() {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 1000)
        XCTAssertNotNil(scroller.anchor)
        XCTAssertEqual(scroller.topVisibleMessageID, "m2")
        scroller.renderedSessionChanged(
            to: keyB,
            identity: identity("b"),
            viaNotification: false,
            viewportTransitionGeneration: 2
        )
        XCTAssertNil(scroller.anchor)
        XCTAssertNil(scroller.topVisibleMessageID)
    }

    func testANotificationOpeningCancelsRestorationAndFollows() {
        let (scroller, surface) = makeScroller()
        scroller.restorationRequested(
            ChatResumeRestorationRequest(generation: 4, sessionKey: keyA, destination: .latest),
            transcriptRevision: 2
        )
        XCTAssertEqual(scroller.mode, .restoring)

        scroller.notificationHandoffBegan()
        XCTAssertNil(scroller.restoration)
        XCTAssertTrue(scroller.isFollowingLatest)
        XCTAssertTrue(events.contains(.cancelAutomaticRestoration))

        surface.setHeight("m9", 2400)
        surface.layOut()
        scroller.notificationHandoffFinished()
        XCTAssertEqual(surface.contentOffsetY, 5200)
    }

    // MARK: - Explicit commands

    func testTheJumpToLatestAnimatesOnlyAShortDistance() {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 2400)
        scroller.explicitLatestRequested(animated: true)
        XCTAssertEqual(surface.sets.last?.animated, true)

        surface.userScroll(to: 0)
        clock += 1
        scroller.explicitLatestRequested(animated: true)
        XCTAssertEqual(surface.sets.last?.animated, false, "a long jump snaps instead of sweeping")
        XCTAssertEqual(surface.contentOffsetY, 3200)
    }

    func testAnAnimatedJumpIsNotInterruptedAndGetsAFinalPin() {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 2400)
        scroller.explicitLatestRequested(animated: true)
        let setsAfterJump = surface.sets.count

        surface.setHeight("m9", 600)
        surface.layOut()
        XCTAssertEqual(surface.sets.count, setsAfterJump, "no pin mid-animation")

        clock += TranscriptScroller.latestAnimationDuration
        runScheduled()
        XCTAssertEqual(surface.contentOffsetY, 3400)
        XCTAssertEqual(surface.sets.last?.animated, false)
    }

    func testASendFromFarAwayLandsOnTheLatestMessage() {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 100)
        scroller.explicitLatestRequested(animated: false)
        XCTAssertTrue(scroller.isFollowingLatest)
        XCTAssertEqual(surface.contentOffsetY, 3200)
        XCTAssertTrue(events.contains(.cancelAutomaticRestoration))
    }

    func testATitleTapGoesToTheTop() {
        let (scroller, surface) = makeScroller()
        surface.insetTop = 60
        scroller.explicitTopRequested()
        XCTAssertEqual(surface.contentOffsetY, -60)
        XCTAssertEqual(scroller.mode, .browsing)

        surface.setHeight("m9", 900)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, -60)
    }

    func testATitleTapOnAShortChatKeepsFollowing() {
        // Kept here: the scroller holds its surface weakly.
        let surface = FakeTranscriptSurface(rowHeight: 60)
        let (scroller, _) = makeScroller(surface: surface)
        scroller.explicitTopRequested()
        XCTAssertTrue(scroller.isFollowingLatest)
        XCTAssertEqual(surface.contentOffsetY, 0)
    }

    func testAJumpToLatestDoesNotTakeTheTranscriptFromAFinger() {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 1000)
        surface.isTracking = true
        scroller.explicitLatestRequested(animated: false)
        XCTAssertEqual(surface.contentOffsetY, 1000)
        XCTAssertEqual(scroller.mode, .browsing)
    }

    /// The answerable question's row: at the top, browsing there, so later
    /// rows don't move it.
    func testAMessageRequestPutsItsRowAtTheTopWhileBrowsing() {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 1000)
        scroller.explicitMessageRequested(id: "m5")
        XCTAssertEqual(surface.contentOffsetY, 2000)
        XCTAssertEqual(scroller.mode, .browsing)
        XCTAssertEqual(scroller.topVisibleMessageID, "m5")

        surface.append("m10", height: 400)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 2000, "later rows don't move it")
    }

    /// A pinned note whose worked section only just opened: its row reaches
    /// the layout with the next pass, and the jump goes there then.
    func testAMessageRequestWaitsForItsRowToBeLaidOut() {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 1000)
        surface.remove("m5")
        surface.layOut()
        scroller.explicitMessageRequested(id: "m5")
        let before = surface.contentOffsetY
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, before, "not laid out yet")

        surface.insert(["m5"], height: 400, at: 5)
        surface.layOut()
        runScheduled()
        XCTAssertEqual(scroller.topVisibleMessageID, "m5")
        XCTAssertEqual(scroller.mode, .browsing)
    }

    /// The reader's own scroll drops a jump still waiting for its row.
    func testADragDropsAMessageRequestStillWaitingForItsRow() {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 1000)
        surface.remove("m5")
        surface.layOut()
        scroller.explicitMessageRequested(id: "m5")
        surface.userScroll(to: 400)
        let before = scroller.topVisibleMessageID
        surface.insert(["m5"], height: 400, at: 5)
        surface.layOut()
        runScheduled()
        XCTAssertEqual(scroller.topVisibleMessageID, before)
    }

    /// A jump still waiting for its row isn't replayed after the app went
    /// to the background or the chat closed.
    func testLeavingDropsAMessageRequestStillWaitingForItsRow() {
        for closing in [false, true] {
            let (scroller, surface) = makeScroller()
            surface.userScroll(to: 1000)
            surface.remove("m5")
            surface.layOut()
            scroller.explicitMessageRequested(id: "m5")
            if closing {
                scroller.viewDisappeared()
            } else {
                scroller.setPaused(true)
                scroller.setPaused(false)
            }
            let before = scroller.topVisibleMessageID
            surface.insert(["m5"], height: 400, at: 5)
            surface.layOut()
            runScheduled()
            XCTAssertEqual(scroller.topVisibleMessageID, before)
        }
    }

    /// Its row laid out, the jump is queued; closing the chat drops it too.
    func testClosingDropsAMessageRequestAlreadyQueued() {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 1000)
        surface.remove("m5")
        surface.layOut()
        scroller.explicitMessageRequested(id: "m5")
        surface.insert(["m5"], height: 400, at: 5)
        surface.layOut()
        let before = scroller.topVisibleMessageID
        scroller.viewDisappeared()
        runScheduled()
        XCTAssertEqual(scroller.topVisibleMessageID, before)
    }

    func testAMessageRequestDoesNotOverrideAFingerOnTheScreen() {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 1000)
        surface.isTracking = true
        scroller.explicitMessageRequested(id: "m5")
        XCTAssertEqual(surface.contentOffsetY, 1000)
        XCTAssertEqual(scroller.mode, .browsing)
    }

    // MARK: - Restoration

    private func anchorRequest(
        _ scroller: TranscriptScroller,
        row index: Int,
        generation: UInt64 = 9
    ) -> ChatResumeRestorationRequest {
        let target = scroller.targets[index]
        return ChatResumeRestorationRequest(
            generation: generation,
            sessionKey: keyA,
            destination: .snapshot(
                ChatScrollSnapshot(
                    anchorMessageID: target.semanticID,
                    followsLatest: false,
                    anchorMetadata: target.restorationMetadata,
                    anchorSourceMessageID: target.id
                )
            )
        )
    }

    private func messagesWithClarify(
        status: ClarifyQuestion.Status,
        answer: String? = nil
    ) -> [ChatMessage] {
        var messages = Self.messages(0..<10)
        messages[5] = ChatMessage(
            id: "m5",
            role: .clarify,
            content: "Continue?",
            timestamp: "2026-01-01T00:00:00Z",
            clarify: ClarifyActivity(
                requestId: "request-m5",
                question: "Continue?",
                choices: [],
                status: status,
                answer: answer
            )
        )
        return messages
    }

    private func pendingClarifyRequest(
        _ scroller: TranscriptScroller,
        row index: Int,
        fallbackRow fallbackIndex: Int,
        generation: UInt64 = 9
    ) -> ChatResumeRestorationRequest {
        let target = scroller.targets[index]
        let fallback = scroller.targets[fallbackIndex]
        return ChatResumeRestorationRequest(
            generation: generation,
            sessionKey: keyA,
            destination: .pendingClarify(
                messageID: target.id,
                fallbackSnapshot: ChatScrollSnapshot(
                    anchorMessageID: fallback.semanticID,
                    followsLatest: false,
                    anchorMetadata: fallback.restorationMetadata,
                    anchorSourceMessageID: fallback.id
                )
            )
        )
    }

    private func approvalMessage(status: ApprovalActivity.Status) -> ChatMessage {
        ChatMessage(
            id: "m5", role: .approval, content: "Run the deploy?", timestamp: "2026-01-01T00:00:00Z",
            approval: ApprovalActivity(
                sessionId: "a", command: "deploy", description: "Run the deploy?",
                choices: nil, allowPermanent: false, smartDenied: false, status: status
            )
        )
    }

    private func inputMessage(status: InputPromptActivity.Status) -> ChatMessage {
        ChatMessage(
            id: "m5", role: .inputPrompt, content: "Verification code", timestamp: "2026-01-01T00:00:00Z",
            inputPrompt: InputPromptActivity(requestId: "srq-m5", sessionId: "a", kind: .vaultCode, status: status)
        )
    }

    private func connectionMessage(status: ConnectionActivity.Status, settled: Bool = false) -> ChatMessage {
        // A connect card is live-only: ChatMessage's init doesn't take it.
        var row = ChatMessage(id: "m5", role: .connection, content: "Connect apps", timestamp: "2026-01-01T00:00:00Z")
        row.connection = ConnectionActivity(
            opID: "op-m5", sessionId: "a", seq: 1, deadline: nil, toolCallID: nil,
            targets: [], suggested: ["gmail"], settled: settled, status: status
        )
        return row
    }

    /// Every row has a frame, so a saved place is made as soon as it's
    /// asked for: no ticks, no reveal.
    func testRestorationPlacesTheSavedRowAtTheTopAtOnce() {
        let (scroller, surface) = makeScroller()
        surface.insetTop = 50
        scroller.restorationRequested(anchorRequest(scroller, row: 5), transcriptRevision: 1)
        XCTAssertEqual(surface.contentOffsetY, 1950, "row 2000 - inset 50")
        XCTAssertNil(scroller.restoration)
        XCTAssertEqual(events.last, .completeRestoration(generation: 9))
        XCTAssertEqual(scroller.mode, .browsing)
        XCTAssertEqual(scroller.topVisibleMessageID, "m5")

        surface.setHeight("m9", 1000)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 1950, "the restored place is not followed away")
    }

    func testRestorationNearTheEndFollows() {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 1000)
        scroller.restorationRequested(anchorRequest(scroller, row: 9), transcriptRevision: 1)
        XCTAssertTrue(scroller.isFollowingLatest)
        XCTAssertEqual(surface.contentOffsetY, 3200)
        XCTAssertEqual(scroller.topVisibleMessageID, "m9")
    }

    func testAPendingQuestionOverridesTheSavedPlace() {
        let (scroller, surface) = makeScroller()
        surface.insetTop = 50
        scroller.transcriptChanged(
            messages: messagesWithClarify(status: .pending),
            transcriptRevision: 2,
            viewportTransitionGeneration: 1
        )
        scroller.restorationRequested(pendingClarifyRequest(scroller, row: 5, fallbackRow: 2), transcriptRevision: 2)
        XCTAssertEqual(surface.contentOffsetY, 1950, "the pending question takes priority over m2")
        XCTAssertNil(scroller.restoration)
        XCTAssertEqual(scroller.topVisibleMessageID, "m5")
    }

    func testEveryWaitingDecisionOverridesTheSavedPlace() {
        let cards = [
            approvalMessage(status: .pending), approvalMessage(status: .error),
            inputMessage(status: .pending), inputMessage(status: .error),
            connectionMessage(status: .open), connectionMessage(status: .error),
        ]
        for card in cards {
            let (scroller, surface) = makeScroller()
            surface.insetTop = 50
            var messages = Self.messages(0..<10)
            messages[5] = card
            XCTAssertEqual(ChatResumeCoordinator.pendingClarifyMessageID(in: messages), "m5")
            scroller.transcriptChanged(messages: messages, transcriptRevision: 2, viewportTransitionGeneration: 1)
            scroller.restorationRequested(pendingClarifyRequest(scroller, row: 5, fallbackRow: 2), transcriptRevision: 2)
            XCTAssertEqual(surface.contentOffsetY, 1950, "the waiting card takes priority over m2")
            XCTAssertNil(scroller.restoration)
            XCTAssertEqual(scroller.topVisibleMessageID, "m5")
        }
    }

    /// An answer can land after reconciliation picked its card, but before
    /// the rows arrive at the scroller. That must still restore the fallback.
    func testADecisionNoLongerWaitingFallsBackToTheSavedPlace() {
        let cards: [(ChatMessage, ChatMessage)] = [
            (approvalMessage(status: .pending), approvalMessage(status: .submitting)),
            (approvalMessage(status: .pending), approvalMessage(status: .approved)),
            (approvalMessage(status: .pending), approvalMessage(status: .rejected)),
            (approvalMessage(status: .pending), approvalMessage(status: .expired)),
            (inputMessage(status: .pending), inputMessage(status: .submitting)),
            (inputMessage(status: .pending), inputMessage(status: .submitted)),
            (inputMessage(status: .pending), inputMessage(status: .skipped)),
            (inputMessage(status: .pending), inputMessage(status: .expired)),
            (connectionMessage(status: .open), connectionMessage(status: .sending)),
            (connectionMessage(status: .open), connectionMessage(status: .open, settled: true)),
        ]
        for (waiting, settled) in cards {
            let (scroller, surface) = makeScroller()
            surface.insetTop = 50
            var messages = Self.messages(0..<10)
            messages[5] = waiting
            scroller.transcriptChanged(messages: messages, transcriptRevision: 2, viewportTransitionGeneration: 1)
            scroller.restorationRequested(pendingClarifyRequest(scroller, row: 5, fallbackRow: 2), transcriptRevision: 3)
            XCTAssertEqual(scroller.mode, .restoring)

            messages[5] = settled
            scroller.transcriptChanged(messages: messages, transcriptRevision: 3, viewportTransitionGeneration: 1)
            XCTAssertEqual(surface.contentOffsetY, 750, "a card no longer waiting leaves the saved place")
            XCTAssertNil(scroller.restoration)
            XCTAssertEqual(scroller.topVisibleMessageID, "m2")
        }
    }

    func testASettledDecisionWithoutASavedPlaceFallsBackToLatest() {
        let (scroller, surface) = makeScroller()
        var messages = Self.messages(0..<10)
        messages[5] = approvalMessage(status: .approved)
        scroller.transcriptChanged(messages: messages, transcriptRevision: 2, viewportTransitionGeneration: 1)
        scroller.restorationRequested(
            ChatResumeRestorationRequest(
                generation: 9, sessionKey: keyA,
                destination: .pendingClarify(messageID: "m5", fallbackSnapshot: nil)
            ),
            transcriptRevision: 2
        )
        XCTAssertEqual(surface.contentOffsetY, 3200)
        XCTAssertTrue(scroller.isFollowingLatest)
        XCTAssertNil(scroller.restoration)
    }

    func testAnAnsweredQuestionFallsBackToTheSavedPlace() {
        let (scroller, surface) = makeScroller()
        surface.insetTop = 50
        scroller.transcriptChanged(
            messages: messagesWithClarify(status: .pending),
            transcriptRevision: 2,
            viewportTransitionGeneration: 1
        )
        // Asked for with the next transcript: it waits for those rows.
        scroller.restorationRequested(pendingClarifyRequest(scroller, row: 5, fallbackRow: 2), transcriptRevision: 3)
        XCTAssertEqual(scroller.mode, .restoring)

        scroller.transcriptChanged(
            messages: messagesWithClarify(status: .answered, answer: "yes"),
            transcriptRevision: 3,
            viewportTransitionGeneration: 1
        )
        XCTAssertEqual(surface.contentOffsetY, 750, "a resolved card doesn't replace the saved place")
        XCTAssertEqual(scroller.topVisibleMessageID, "m2")
    }

    func testAMissingQuestionFallsBackToTheSavedPlace() {
        let (scroller, surface) = makeScroller()
        let fallback = scroller.targets[2]
        scroller.restorationRequested(
            ChatResumeRestorationRequest(
                generation: 10,
                sessionKey: keyA,
                destination: .pendingClarify(
                    messageID: "missing-question",
                    fallbackSnapshot: ChatScrollSnapshot(
                        anchorMessageID: fallback.semanticID,
                        followsLatest: false,
                        anchorMetadata: fallback.restorationMetadata,
                        anchorSourceMessageID: fallback.id
                    )
                )
            ),
            transcriptRevision: 1
        )
        XCTAssertEqual(surface.contentOffsetY, 800, "m2 remains the fallback")
        XCTAssertEqual(scroller.topVisibleMessageID, "m2")
    }

    /// The transcript can name rows the layout hasn't drawn yet: the place
    /// waits for the pass that draws its row.
    func testRestorationWaitsForItsRowToBeDrawn() {
        let (scroller, surface) = makeScroller()
        scroller.transcriptChanged(
            messages: Self.messages(0..<14),
            transcriptRevision: 2,
            viewportTransitionGeneration: 1
        )
        scroller.restorationRequested(anchorRequest(scroller, row: 10), transcriptRevision: 2)
        XCTAssertEqual(scroller.mode, .restoring, "m10 has no frame yet")

        for id in Self.ids(10..<14) { surface.append(id, height: 400) }
        surface.layOut()
        XCTAssertNil(scroller.restoration)
        XCTAssertEqual(surface.contentOffsetY, 4000)
        XCTAssertEqual(scroller.mode, .browsing)
        XCTAssertEqual(events.last, .completeRestoration(generation: 9))
    }

    func testRestorationWaitsForTheRenderedTranscript() {
        let (scroller, surface) = makeScroller()
        scroller.restorationRequested(anchorRequest(scroller, row: 5), transcriptRevision: 2)
        XCTAssertEqual(surface.contentOffsetY, 3200, "nothing moves until revision 2 is drawn")
        XCTAssertEqual(scroller.mode, .restoring)

        scroller.transcriptChanged(
            messages: Self.messages(0..<10),
            transcriptRevision: 2,
            viewportTransitionGeneration: 1
        )
        XCTAssertEqual(surface.contentOffsetY, 2000)
        XCTAssertEqual(scroller.mode, .browsing)
    }

    func testRestorationToTheLatestMessageCompletesFollowing() {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 100)
        scroller.restorationRequested(
            ChatResumeRestorationRequest(generation: 3, sessionKey: keyA, destination: .latest),
            transcriptRevision: 1
        )
        XCTAssertNil(scroller.restoration)
        XCTAssertTrue(scroller.isFollowingLatest)
        XCTAssertEqual(surface.contentOffsetY, 3200)
        XCTAssertTrue(events.contains(.completeRestoration(generation: 3)))
    }

    func testDisappearingEndsAWaitingRestoration() {
        let (scroller, _) = makeScroller()
        scroller.restorationRequested(anchorRequest(scroller, row: 5), transcriptRevision: 2)
        XCTAssertEqual(scroller.mode, .restoring)
        scroller.viewDisappeared()
        XCTAssertNil(scroller.restoration)
        XCTAssertNotEqual(scroller.mode, .restoring)
    }

    /// The deadline doesn't count time in the background: a pause disarms
    /// it, so the timer that came due there does nothing when it runs on
    /// the return before the scroller hears of it, and the place is made
    /// on the return.
    func testRestorationWaitsOutTheBackground() {
        let (scroller, surface) = makeScroller()
        surface.insetTop = 50
        scroller.restorationRequested(anchorRequest(scroller, row: 5), transcriptRevision: 2)
        scroller.setPaused(true)
        scroller.transcriptChanged(
            messages: Self.messages(0..<10),
            transcriptRevision: 2,
            viewportTransitionGeneration: 1
        )
        clock += 60
        XCTAssertEqual(scheduled.map(\.delay), [TranscriptScroller.restorationDeadline])
        runScheduled()
        XCTAssertFalse(events.contains(.abandonRestoration(generation: 9)))
        XCTAssertFalse(scroller.showsJumpToLatest, "no jump button while restoring")
        XCTAssertEqual(scroller.mode, .restoring)

        scroller.setPaused(false)
        XCTAssertEqual(surface.contentOffsetY, 1950)
        XCTAssertEqual(events.last, .completeRestoration(generation: 9))
    }

    /// The return arms only the foreground time the place has left.
    func testTheRestorationDeadlineCountsOnlyForegroundTime() {
        let (scroller, _) = makeScroller()
        scroller.restorationRequested(anchorRequest(scroller, row: 5), transcriptRevision: 2)
        clock += 0.5
        scroller.setPaused(true)
        clock += 60
        runScheduled()
        XCTAssertEqual(scroller.mode, .restoring, "the deadline that came due in the background does nothing")

        scroller.setPaused(false)
        XCTAssertEqual(scheduled.map(\.delay), [TranscriptScroller.restorationDeadline - 0.5])
        runScheduled()
        XCTAssertNil(scroller.restoration)
        XCTAssertEqual(events.suffix(2), [.abandonRestoration(generation: 9), .persistSnapshot(keyA)])
    }

    func testAMissingMessageRequestDoesNotCancelRestoration() {
        let (scroller, _) = makeScroller()
        scroller.restorationRequested(anchorRequest(scroller, row: 5), transcriptRevision: 2)
        events = []
        scroller.explicitMessageRequested(id: "not-in-transcript")
        XCTAssertEqual(scroller.mode, .restoring)
        XCTAssertFalse(events.contains(.cancelAutomaticRestoration))
    }

    func testAValidMessageRequestCancelsRestoration() {
        let (scroller, surface) = makeScroller()
        scroller.restorationRequested(anchorRequest(scroller, row: 5), transcriptRevision: 2)
        events = []
        scroller.explicitMessageRequested(id: "m3")
        XCTAssertNil(scroller.restoration)
        XCTAssertEqual(scroller.mode, .browsing)
        XCTAssertTrue(events.contains(.cancelAutomaticRestoration))
        XCTAssertEqual(surface.contentOffsetY, 1200)
    }

    func testAMessageRequestWhilePausedDoesNotCancelRestoration() {
        let (scroller, _) = makeScroller()
        scroller.restorationRequested(anchorRequest(scroller, row: 5), transcriptRevision: 2)
        scroller.setPaused(true)
        events = []
        scroller.explicitMessageRequested(id: "m5")
        XCTAssertEqual(scroller.mode, .restoring)
        XCTAssertFalse(events.contains(.cancelAutomaticRestoration))
    }

    func testAReplacementRestorationPublishesItsGeneration() {
        let (scroller, _) = makeScroller()
        scroller.restorationRequested(anchorRequest(scroller, row: 5), transcriptRevision: 2)
        scroller.restorationRequested(
            ChatResumeRestorationRequest(generation: 12, sessionKey: keyA, destination: .latest),
            transcriptRevision: 2
        )
        XCTAssertEqual(scroller.mode, .restoring)
        XCTAssertEqual(scroller.renderInputs.renderedScrollScope?.restorationGeneration, 12)
    }

    func testRestorationForAnotherConversationIsAbandoned() {
        let (scroller, _) = makeScroller()
        scroller.restorationRequested(
            ChatResumeRestorationRequest(generation: 5, sessionKey: keyB, destination: .latest),
            transcriptRevision: 1
        )
        XCTAssertNil(scroller.restoration)
        XCTAssertEqual(events.last, .abandonRestoration(generation: 5))
    }

    func testRestorationGivesUpAtItsDeadline() {
        let (scroller, _) = makeScroller()
        scroller.restorationRequested(anchorRequest(scroller, row: 5), transcriptRevision: 2)
        XCTAssertEqual(scheduled.map(\.delay), [TranscriptScroller.restorationDeadline])
        runScheduled()
        XCTAssertNil(scroller.restoration)
        XCTAssertEqual(events.suffix(2), [.abandonRestoration(generation: 9), .persistSnapshot(keyA)])
        XCTAssertTrue(scroller.isFollowingLatest, "left at the end, following")
    }

    /// A saved place whose row isn't drawn by the deadline opens the chat
    /// at its end, not wherever the rows drawn so far left the viewport
    /// (issue 3317: a different spot mid-history on each slow open).
    func testAnAbandonedRestorationLandsAtTheEnd() {
        let (scroller, surface) = makeScroller()
        scroller.transcriptChanged(
            messages: Self.messages(0..<14),
            transcriptRevision: 2,
            viewportTransitionGeneration: 1
        )
        scroller.restorationRequested(anchorRequest(scroller, row: 10), transcriptRevision: 2)
        XCTAssertEqual(scroller.mode, .restoring, "m10 has no frame yet")
        surface.contentOffsetY = 1000
        runScheduled()
        XCTAssertNil(scroller.restoration)
        XCTAssertEqual(events.suffix(2), [.abandonRestoration(generation: 9), .persistSnapshot(keyA)],
                       "the place left is saved once the abandon lets the viewport go")
        XCTAssertTrue(scroller.isFollowingLatest)
        XCTAssertEqual(surface.contentOffsetY, 3200, "at the end, not mid-history")

        for id in Self.ids(10..<14) { surface.append(id, height: 400) }
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 4800, "the rows drawn after keep it at the end")
    }

    func testOnlyTheLatestRestorationsDeadlineActs() {
        let (scroller, _) = makeScroller()
        scroller.restorationRequested(anchorRequest(scroller, row: 5), transcriptRevision: 2)
        scroller.restorationRequested(anchorRequest(scroller, row: 6, generation: 10), transcriptRevision: 2)
        scheduled.removeFirst().body()
        XCTAssertEqual(scroller.restoration?.request.generation, 10, "the first request's deadline is stale")
        runScheduled()
        XCTAssertEqual(events.suffix(2), [.abandonRestoration(generation: 10), .persistSnapshot(keyA)])
    }

    func testADragCancelsRestoration() {
        let (scroller, surface) = makeScroller()
        scroller.restorationRequested(anchorRequest(scroller, row: 5), transcriptRevision: 2)
        surface.userScroll(to: 1500)
        XCTAssertNil(scroller.restoration)
        XCTAssertEqual(scroller.mode, .browsing)
        XCTAssertTrue(events.contains(.cancelAutomaticRestoration))
    }

    // MARK: - Background

    func testAPausedScrollerLeavesTheOffsetAloneAndCatchesUpOnReturn() {
        let (scroller, surface) = makeScroller()
        scroller.setPaused(true)
        surface.setHeight("m9", 1400)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 3200)

        scroller.setPaused(false)
        XCTAssertEqual(surface.contentOffsetY, 4200)
    }

    func testAJumpToLatestInTheBackgroundWaitsForTheForeground() {
        let (scroller, surface) = makeScroller()
        surface.userScroll(to: 1000)
        scroller.setPaused(true)
        scroller.explicitLatestRequested(animated: false)
        XCTAssertEqual(surface.contentOffsetY, 1000)
        XCTAssertTrue(scroller.isFollowingLatest)

        scroller.setPaused(false)
        XCTAssertEqual(surface.contentOffsetY, 3200)
    }

    func testASessionSwitchInTheBackgroundDoesNotScroll() {
        let (scroller, surface) = makeScroller()
        scroller.setPaused(true)
        let setsBefore = surface.sets.count
        scroller.renderedSessionChanged(
            to: keyB,
            identity: identity("b"),
            viaNotification: false,
            viewportTransitionGeneration: 2
        )
        XCTAssertEqual(surface.sets.count, setsBefore)

        surface.setHeight("m9", 1400)
        surface.layOut()
        scroller.setPaused(false)
        XCTAssertEqual(surface.contentOffsetY, 4200, "returning pins the new conversation")
    }

    func testChromeInputsFromUIKitCallbacksPublishOnTheNextTurn() {
        let (scroller, surface) = makeScroller()
        XCTAssertFalse(scroller.chrome.inputs.showsJumpToLatest)

        surface.userScroll(to: 1000)
        XCTAssertTrue(scroller.showsJumpToLatest)
        XCTAssertFalse(
            scroller.chrome.inputs.showsJumpToLatest,
            "a change made inside a UIKit callback must not publish during the SwiftUI update"
        )

        drainMainQueue()
        XCTAssertTrue(scroller.chrome.inputs.showsJumpToLatest)
        XCTAssertFalse(scroller.chrome.inputs.isFollowingLatest)

        scroller.explicitLatestRequested(animated: false)
        XCTAssertTrue(scroller.chrome.inputs.isFollowingLatest, "a command from SwiftUI publishes directly")
    }

    func testTrackedMessageVisibilityPublishesOnlyAtTheViewportsEdges() {
        let (scroller, surface) = makeScroller()
        scroller.trackMessageVisibility(of: "m5")
        XCTAssertEqual(scroller.chrome.inputs.visibilityTrackedMessageID, "m5")
        XCTAssertTrue(scroller.chrome.inputs.isVisibilityTrackedMessageOffscreen)

        surface.userScroll(to: 1900)
        drainMainQueue()
        XCTAssertFalse(scroller.chrome.inputs.isVisibilityTrackedMessageOffscreen)

        var sent = 0
        let watch = scroller.chrome.objectWillChange.sink { sent += 1 }
        defer { watch.cancel() }
        surface.userScroll(to: 1950)
        drainMainQueue()
        XCTAssertEqual(sent, 0, "a scroll that leaves the row on screen publishes nothing")

        surface.userScroll(to: 100)
        drainMainQueue()
        XCTAssertTrue(scroller.chrome.inputs.isVisibilityTrackedMessageOffscreen)

        scroller.trackMessageVisibility(of: nil)
        XCTAssertNil(scroller.chrome.inputs.visibilityTrackedMessageID)
        XCTAssertFalse(scroller.chrome.inputs.isVisibilityTrackedMessageOffscreen)
    }

    func testReduceMotionSnapsTheJumpToLatest() {
        let (scroller, surface) = makeScroller(reducedMotion: true)
        surface.userScroll(to: 2400)
        scroller.explicitLatestRequested(animated: true)
        XCTAssertEqual(surface.sets.last?.animated, false)
        XCTAssertEqual(surface.contentOffsetY, 3200)
    }

    /// Each offset the scroller writes is in the recorder with the rule
    /// that asked for it, and so is each change of mode.
    func testTheRecorderNamesTheRuleBehindEachWrite() {
        ChatViewportTrace.shared.reset()
        let (_, surface) = makeScroller()
        surface.userScroll(to: 2000)
        surface.setHeight("m2", 627)
        surface.layOut()
        let lines = ChatViewportTrace.shared.entries.map(\.text)
        XCTAssertTrue(lines.contains { $0.hasPrefix("write pin: 0.0 -> 3200.0") }, "\(lines)")
        XCTAssertTrue(lines.contains("mode following -> browsing"), "\(lines)")
        XCTAssertTrue(lines.contains { $0.hasPrefix("write keep row: 2000.0 -> 2227.0") }, "\(lines)")
    }

    // MARK: - Long replies stop at their start (#365)

    /// Session "a" at its end with the hold switched on, after a send of
    /// m10: the message is laid out at 4000...4080, so the hold stops at
    /// 3963, the message 37 pt below the viewport's top, and the room under
    /// it makes the content at least 3963 + 800 = 4763 tall. Nothing moves
    /// before the room is laid out: the reader is at the end, 3280.
    private func sendIntoHold(reducedMotion: Bool = false) -> (TranscriptScroller, FakeTranscriptSurface) {
        let (scroller, surface) = makeScroller(reducedMotion: reducedMotion)
        scroller.holdsRepliesAtStart = { true }
        scroller.transcriptChanged(
            messages: Self.messages(0..<11),
            transcriptRevision: 2,
            viewportTransitionGeneration: 1
        )
        scroller.explicitLatestRequested(animated: false, armsReplyHold: true)
        surface.append("m10", height: 80)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 3280, "nothing moves before the room is laid out")
        XCTAssertTrue(scroller.replyHoldArmed)
        XCTAssertEqual(scroller.replyRoomHeight, 4763)
        XCTAssertEqual(surface.askedReserve, 4763)
        return (scroller, surface)
    }

    /// The reply under the sent message, `height` tall so far, laid out
    /// with the room the scroller asked for.
    private func streamReply(_ surface: FakeTranscriptSurface, _ height: CGFloat) {
        if surface.contains("streaming") {
            surface.setHeight("streaming", height)
        } else {
            surface.append("streaming", height: height)
        }
        surface.layOut()
    }

    /// The landing's animation has had its time.
    private func finishLandingAnimation() {
        clock += TranscriptScroller.latestAnimationDuration + 0.1
        runScheduled()
    }

    /// The offsets the scroller wrote never went up: the hold is a stop.
    private func assertNeverMovedUp(_ surface: FakeTranscriptSurface, file: StaticString = #filePath, line: UInt = #line) {
        let offsets = surface.sets.map(\.y)
        XCTAssertEqual(offsets, offsets.sorted(), "an offset went up", file: file, line: line)
    }

    /// #1436: the sent message moves to the top once its room is laid out,
    /// in one animated move, and the reply streams into the room under it
    /// without moving anything; once it outgrows the screen the reader is
    /// left browsing at the same place.
    func testASentMessageMovesToTheTopAndALongReplyStopsThere() {
        let (scroller, surface) = sendIntoHold()
        surface.sets = []
        surface.layOut()
        XCTAssertEqual(surface.sets.map(\.y), [3963])
        XCTAssertEqual(surface.sets.map(\.animated), [true], "the move to the top animates")
        XCTAssertTrue(scroller.isFollowingLatest)
        finishLandingAnimation()
        XCTAssertEqual(surface.sets.count, 1)
        // The reply fills the room: nothing moves.
        streamReply(surface, 600)
        streamReply(surface, 683)
        XCTAssertEqual(surface.sets.count, 1)
        XCTAssertTrue(scroller.isFollowingLatest)
        XCTAssertFalse(scroller.showsJumpToLatest)
        // It runs past the screen: still nothing moves, and the reader is
        // left browsing at the stop.
        streamReply(surface, 700)
        XCTAssertTrue(scroller.isFollowingLatest, "within the near-bottom distance it is still following")
        streamReply(surface, 1100)
        XCTAssertEqual(scroller.mode, .browsing)
        XCTAssertTrue(scroller.showsJumpToLatest)
        XCTAssertTrue(scroller.replyHoldArmed, "armed until the reader is below the reply's start")
        streamReply(surface, 2000)
        XCTAssertEqual(surface.contentOffsetY, 3963)
        XCTAssertEqual(surface.sets.count, 1)
    }

    func testWithReduceMotionTheSentMessageSnapsToTheTop() {
        let (_, surface) = sendIntoHold(reducedMotion: true)
        surface.sets = []
        surface.layOut()
        XCTAssertEqual(surface.sets.map(\.y), [3963])
        XCTAssertEqual(surface.sets.map(\.animated), [false])
    }

    /// Long replies switched off while the room is there: it goes at once,
    /// and following goes to the end.
    func testSwitchingLongRepliesOffTakesTheRoomAway() {
        let (scroller, surface) = sendIntoHold()
        surface.layOut()
        finishLandingAnimation()
        scroller.holdsRepliesAtStart = { false }
        scroller.replyStartPreferenceChanged()
        XCTAssertEqual(scroller.replyRoomHeight, 0)
        XCTAssertEqual(surface.askedReserve, 0, "asked for at once")
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 3280)
        XCTAssertTrue(scroller.isFollowingLatest)
    }

    /// The room lags a pass behind a bar changing height (a keyboard
    /// opening, then closing): the reader stays at the stop instead of
    /// going down to the end and back.
    func testTheRoomLaggingBehindAKeyboardLeavesTheReaderAtTheStop() {
        let (scroller, surface) = sendIntoHold()
        surface.layOut()
        finishLandingAnimation()
        surface.sets = []
        surface.insetBottom = 300
        surface.insetsChanged()
        XCTAssertEqual(scroller.replyRoomHeight, 4463)
        surface.layOut()
        XCTAssertEqual(surface.contentHeight, 4463)
        surface.insetBottom = 0
        surface.insetsChanged()
        XCTAssertEqual(surface.contentOffsetY, 3963, "content shorter than the room for a pass")
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 3963)
        XCTAssertTrue(scroller.isFollowingLatest)
        XCTAssertTrue(surface.sets.isEmpty)
    }

    /// Chips appearing under a reply that fits in its room leave the
    /// message at the top: the room shrinks for them.
    func testABottomBarGrowingUnderTheRoomLeavesTheMessageAtTheTop() {
        let (scroller, surface) = sendIntoHold()
        surface.layOut()
        finishLandingAnimation()
        surface.sets = []
        surface.insetBottom = 52
        surface.insetsChanged()
        XCTAssertEqual(scroller.replyRoomHeight, 4711)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 3963)
        XCTAssertTrue(scroller.isFollowingLatest)
        XCTAssertTrue(surface.sets.isEmpty)
    }

    /// The composer coming to rest after a send (its controls row going,
    /// the keyboard going down) gives back height while the sent message
    /// glides to the top. UIKit pulls the offset back to the end as the
    /// inset changes, and against the room made for the taller bar that
    /// moved the message down by the height given back, until the pin
    /// after the glide put it back up: the chat jumped after each send
    /// (Eric, 2026-12-05; device traces show 54 pt down and up again). The
    /// room grows for the smaller bar before UIKit takes it.
    func testTheComposerComingToRestMidGlideLeavesTheMessageWhereItLands() {
        let (scroller, surface) = sendIntoHold()
        surface.applyBottomInset(54)
        XCTAssertEqual(scroller.replyRoomHeight, 4709)
        surface.sets = []
        surface.layOut()
        XCTAssertEqual(surface.sets.map(\.y), [3963])
        XCTAssertEqual(surface.sets.map(\.animated), [true])
        // Mid-glide, the composer comes to rest.
        surface.applyBottomInset(0)
        XCTAssertEqual(scroller.replyRoomHeight, 4763)
        XCTAssertEqual(surface.contentHeight, 4763, "the room is laid out before the inset applies")
        XCTAssertEqual(surface.contentOffsetY, 3963, "UIKit had nothing to pull back")
        finishLandingAnimation()
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 3963)
        XCTAssertEqual(surface.sets.count, 1, "one move: the glide")
        XCTAssertTrue(scroller.isFollowingLatest)
    }

    /// The same once the message has landed: the keyboard going down under
    /// a message at the top leaves it there, with no move down and back up.
    func testABottomBarShrinkingUnderTheRoomLeavesTheMessageAtTheTop() {
        let (scroller, surface) = sendIntoHold()
        surface.applyBottomInset(300)
        surface.layOut()
        finishLandingAnimation()
        XCTAssertEqual(surface.contentOffsetY, 3963)
        surface.sets = []
        surface.applyBottomInset(0)
        XCTAssertEqual(surface.contentOffsetY, 3963)
        XCTAssertTrue(surface.sets.isEmpty)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 3963)
        XCTAssertEqual(scroller.replyRoomHeight, 4763)
        XCTAssertTrue(surface.sets.isEmpty)
    }

    /// A message taller than a third of the screen stops with its last
    /// third showing, so the stop moves up as the bar under it gives back
    /// height. The room is made for that stop, and UIKit's pull back to the
    /// end lands there: the hold stays armed, rather than taking the reader
    /// for one who came back down past it (#3962 review).
    func testATallMessageKeepsItsStopAsTheBarShrinks() {
        let (scroller, surface) = makeScroller()
        scroller.holdsRepliesAtStart = { true }
        surface.applyBottomInset(120)
        scroller.transcriptChanged(
            messages: Self.messages(0..<11),
            transcriptRevision: 2,
            viewportTransitionGeneration: 1
        )
        scroller.explicitLatestRequested(animated: false, armsReplyHold: true)
        surface.append("m10", height: 600)
        surface.layOut()
        surface.layOut()
        finishLandingAnimation()
        // 4600 - (800 - 120) / 3
        XCTAssertEqual(surface.contentOffsetY, 4373.33, accuracy: 0.01)
        surface.applyBottomInset(0)
        XCTAssertEqual(scroller.replyRoomHeight, 5134)
        surface.layOut()
        // 4600 - 800 / 3
        XCTAssertEqual(surface.contentOffsetY, 4333.33, accuracy: 0.01)
        XCTAssertTrue(scroller.replyHoldArmed)
        XCTAssertEqual(scroller.replyRoomHeight, 5134)
        XCTAssertTrue(scroller.isFollowingLatest)
    }

    /// Issue 1546: a reader who scrolls up from the stop until none of the
    /// room shows takes it away, without anything on screen moving; back
    /// down, the end is the reply's last row, and a reply still streaming
    /// is followed until it outgrows the screen, then stops at its start.
    func testScrollingAwayFromTheRoomTakesItAway() {
        let (scroller, surface) = sendIntoHold()
        surface.layOut()
        finishLandingAnimation()
        streamReply(surface, 100)
        XCTAssertEqual(surface.contentOffsetY, 3963)
        surface.userScroll(to: 3000)
        XCTAssertEqual(scroller.replyRoomHeight, 0)
        XCTAssertEqual(surface.askedReserve, 0)
        surface.layOut()
        XCTAssertEqual(surface.contentHeight, 4180)
        XCTAssertEqual(surface.contentOffsetY, 3000, "nothing on screen moves")
        XCTAssertEqual(scroller.mode, .browsing)
        surface.userScroll(to: surface.maxOffsetY)
        XCTAssertEqual(surface.contentOffsetY, 3380, "the end is the reply's last row, not the stop")
        XCTAssertTrue(scroller.isFollowingLatest)
        XCTAssertTrue(scroller.replyHoldArmed)
        streamReply(surface, 300)
        XCTAssertEqual(surface.contentOffsetY, 3580, "a short reply is followed")
        streamReply(surface, 1200)
        XCTAssertEqual(surface.contentOffsetY, 3963, "a long one stops at its start")
        XCTAssertEqual(scroller.mode, .browsing)
    }

    /// The reader lets go within reach of the end the dropped room leaves,
    /// before the pass that lays it out: that pass has them follow again.
    func testLettingGoNearTheEndADroppedRoomLeavesFollowsAgain() {
        let (scroller, surface) = sendIntoHold()
        surface.layOut()
        finishLandingAnimation()
        streamReply(surface, 100)
        surface.userScroll(to: 3370)
        XCTAssertEqual(scroller.mode, .browsing, "measured against the room still laid out")
        surface.layOut()
        XCTAssertEqual(surface.contentHeight, 4180)
        XCTAssertTrue(scroller.isFollowingLatest)
        streamReply(surface, 300)
        XCTAssertEqual(surface.contentOffsetY, 3580, "the reply is followed")
    }

    /// Sent with Long replies off, then scrolled away from: switching it on
    /// brings no room back under a reader who has left it.
    func testARoomScrolledAwayFromWithLongRepliesOffDoesntComeBack() {
        let (scroller, surface) = makeScroller()
        scroller.holdsRepliesAtStart = { false }
        scroller.transcriptChanged(
            messages: Self.messages(0..<11),
            transcriptRevision: 2,
            viewportTransitionGeneration: 1
        )
        scroller.explicitLatestRequested(animated: false, armsReplyHold: true)
        surface.append("m10", height: 80)
        surface.layOut()
        streamReply(surface, 100)
        XCTAssertEqual(surface.contentOffsetY, 3380)
        surface.userScroll(to: 2000)
        scroller.holdsRepliesAtStart = { true }
        scroller.replyStartPreferenceChanged()
        XCTAssertEqual(scroller.replyRoomHeight, 0)
        XCTAssertEqual(surface.askedReserve, 0)
    }

    /// A reader who scrolls only a little, with part of the room still on
    /// screen, keeps it.
    func testScrollingWhileTheRoomShowsKeepsIt() {
        let (scroller, surface) = sendIntoHold()
        surface.layOut()
        finishLandingAnimation()
        streamReply(surface, 100)
        surface.userScroll(to: 3700)
        surface.layOut()
        XCTAssertEqual(scroller.replyRoomHeight, 4763)
        XCTAssertEqual(surface.contentHeight, 4763)
        XCTAssertEqual(surface.contentOffsetY, 3700)
    }

    /// The next send lands in the room the last reply left: nothing moves
    /// until the new message's own room is laid out.
    func testTheNextSendKeepsTheRoomUntilItsMessageIsLaidOut() {
        let (scroller, surface) = sendIntoHold()
        surface.layOut()
        finishLandingAnimation()
        streamReply(surface, 100)
        surface.replace("streaming", with: "m11")
        scroller.transcriptChanged(
            messages: Self.messages(0..<13),
            transcriptRevision: 3,
            viewportTransitionGeneration: 1
        )
        scroller.explicitLatestRequested(animated: false, armsReplyHold: true)
        XCTAssertEqual(scroller.replyRoomHeight, 4763, "the last reply's room stays")
        surface.sets = []
        surface.append("m12", height: 80)
        surface.layOut()
        XCTAssertTrue(surface.sets.isEmpty, "nothing moves before its room is laid out")
        XCTAssertEqual(scroller.replyRoomHeight, 4943)
        surface.layOut()
        XCTAssertEqual(surface.sets.map(\.y), [4143])
        XCTAssertEqual(surface.sets.map(\.animated), [true])
    }

    /// The send can reach the scroller before the sent message does. A
    /// reader at the last reply's stop goes to the end for the send, not to
    /// that stop, and the new message moves to the top once it has a frame
    /// and room.
    func testASendFromTheLastStopBeforeItsMessageArrivesLandsTheNewMessage() {
        let (scroller, surface) = sendIntoHold()
        streamReply(surface, 1120)
        XCTAssertEqual(surface.contentOffsetY, 3963)
        XCTAssertEqual(scroller.mode, .browsing)
        scroller.explicitLatestRequested(animated: false, armsReplyHold: true)
        XCTAssertEqual(surface.contentOffsetY, 4400)
        XCTAssertTrue(scroller.isFollowingLatest)
        surface.replace("streaming", with: "m11")
        scroller.transcriptChanged(
            messages: Self.messages(0..<13),
            transcriptRevision: 3,
            viewportTransitionGeneration: 1
        )
        surface.append("m12", height: 80)
        surface.layOut()
        XCTAssertEqual(scroller.replyRoomHeight, 5963)
        surface.sets = []
        surface.layOut()
        XCTAssertEqual(surface.sets.map(\.y), [5163])
        XCTAssertEqual(surface.sets.map(\.animated), [true])
    }

    func testClearingTheTranscriptDisarmsTheHoldAndItsRoom() {
        let (scroller, surface) = sendIntoHold()
        scroller.transcriptChanged(messages: [], transcriptRevision: 3, viewportTransitionGeneration: 1)
        XCTAssertFalse(scroller.replyHoldArmed)
        XCTAssertEqual(scroller.replyRoomHeight, 0)
        XCTAssertEqual(surface.askedReserve, 0)
    }

    /// A message taller than a third of the screen stops with its last
    /// third showing, so the reply still has the screen under it.
    func testATallMessageStopsWithItsLastThirdShowing() {
        let (scroller, surface) = makeScroller()
        scroller.holdsRepliesAtStart = { true }
        scroller.transcriptChanged(
            messages: Self.messages(0..<11),
            transcriptRevision: 2,
            viewportTransitionGeneration: 1
        )
        scroller.explicitLatestRequested(animated: false, armsReplyHold: true)
        surface.append("m10", height: 600)
        surface.layOut()
        streamReply(surface, 1400)
        // 4600 - 800 / 3
        XCTAssertEqual(surface.contentOffsetY, 4333.33, accuracy: 0.01)
        XCTAssertEqual(scroller.mode, .browsing)
    }

    func testDisarmingTheHoldTakesTheRoomAway() {
        let (scroller, surface) = sendIntoHold()
        scroller.explicitLatestRequested(animated: false)
        XCTAssertEqual(scroller.replyRoomHeight, 0)
        XCTAssertEqual(surface.askedReserve, 0, "asked for at once from a command")
    }

    func testABigChunkStopsAtTheReplyStartWithoutGoingPastIt() {
        let (scroller, surface) = sendIntoHold()
        surface.sets = []
        // One layout pass carries the reply well past a screen.
        streamReply(surface, 1120)
        XCTAssertEqual(surface.contentOffsetY, 3963)
        XCTAssertEqual(scroller.mode, .browsing)
        assertNeverMovedUp(surface)
    }

    func testWithTheSettingOffAReplyIsFollowedToItsEnd() {
        let (scroller, surface) = sendIntoHold()
        scroller.holdsRepliesAtStart = { false }
        streamReply(surface, 1920)
        XCTAssertEqual(surface.contentOffsetY, 5200)
        XCTAssertTrue(scroller.isFollowingLatest)
    }

    func testTheJumpToLatestGoesPastTheHoldAndFollowsTheEnd() {
        let (scroller, surface) = sendIntoHold()
        streamReply(surface, 1120)
        XCTAssertEqual(surface.contentOffsetY, 3963)
        scroller.explicitLatestRequested(animated: false)
        XCTAssertEqual(surface.contentOffsetY, 4400)
        streamReply(surface, 1920)
        XCTAssertEqual(surface.contentOffsetY, 5200)
        XCTAssertTrue(scroller.isFollowingLatest)
    }

    func testAReaderBackAtTheEndFollowsTheRestOfTheReply() {
        let (scroller, surface) = sendIntoHold()
        streamReply(surface, 1120)
        XCTAssertEqual(surface.contentOffsetY, 3963)
        // Read down to the end while it still streams: following again, to
        // the end this time.
        surface.userScroll(to: 4400)
        XCTAssertTrue(scroller.isFollowingLatest)
        surface.sets = []
        streamReply(surface, 1920)
        XCTAssertEqual(surface.contentOffsetY, 5200)
        XCTAssertTrue(scroller.isFollowingLatest)
        XCTAssertFalse(scroller.replyHoldArmed)
        assertNeverMovedUp(surface)
    }

    func testATurnStartedElsewhereStopsAtItsStartToo() {
        let (scroller, surface) = makeScroller()
        scroller.holdsRepliesAtStart = { true }
        // Another device sent m10; no send here.
        scroller.transcriptChanged(
            messages: Self.messages(0..<11),
            transcriptRevision: 2,
            viewportTransitionGeneration: 1
        )
        XCTAssertTrue(scroller.replyHoldArmed)
        surface.append("m10", height: 80)
        surface.layOut()
        streamReply(surface, 1120)
        XCTAssertEqual(surface.contentOffsetY, 3963)
        XCTAssertEqual(scroller.mode, .browsing)
    }

    /// The same latest user message under a new id (a refresh bringing
    /// the chat from Hermes' stored rows after a resume's) isn't a new turn:
    /// it doesn't arm the hold (#1648). A new message with the same text,
    /// the last one still there, does.
    func testTheLatestUserMessageUnderANewIDDoesNotArmTheHold() {
        let (scroller, surface) = makeScroller()
        scroller.holdsRepliesAtStart = { true }
        let rekeyed = Self.messages(0..<10).map { $0.withID("stored-\($0.id)") }
        scroller.transcriptChanged(
            messages: rekeyed,
            transcriptRevision: 2,
            viewportTransitionGeneration: 1
        )
        XCTAssertFalse(scroller.replyHoldArmed)

        let again = ChatMessage(id: "m10", role: .user, content: "Message 8", timestamp: "2026-01-01T00:00:00Z")
        scroller.transcriptChanged(
            messages: rekeyed + [again],
            transcriptRevision: 3,
            viewportTransitionGeneration: 1
        )
        XCTAssertTrue(scroller.replyHoldArmed)
        withExtendedLifetime(surface) {}
    }

    /// Text alone doesn't make it the same message: a stored row id that
    /// differs says it's a new one (the same words sent again).
    func testTheSameTextUnderADifferentStoredRowArmsTheHold() {
        let (scroller, surface) = makeScroller()
        scroller.holdsRepliesAtStart = { true }
        let stored = Self.messages(0..<10).enumerated().map { index, message -> ChatMessage in
            var row = message
            row.rowId = 100 + index
            return row
        }
        scroller.transcriptChanged(messages: stored, transcriptRevision: 2, viewportTransitionGeneration: 1)
        XCTAssertFalse(scroller.replyHoldArmed)

        var resent = stored
        let userIndex = resent.lastIndex(where: { $0.role == .user })!
        var newRow = resent[userIndex].withID("resent")
        newRow.rowId = 500
        resent[userIndex] = newRow
        scroller.transcriptChanged(messages: resent, transcriptRevision: 3, viewportTransitionGeneration: 1)
        XCTAssertTrue(scroller.replyHoldArmed)
        withExtendedLifetime(surface) {}
    }

    /// The same words at another time are another message: a rewind on
    /// another device that sends them again later arms the hold.
    func testTheSameTextAtAnotherTimeArmsTheHold() {
        let (scroller, surface) = makeScroller()
        scroller.holdsRepliesAtStart = { true }
        let shown = Self.messages(0..<10)
        scroller.transcriptChanged(messages: shown, transcriptRevision: 2, viewportTransitionGeneration: 1)
        XCTAssertFalse(scroller.replyHoldArmed)

        var later = shown
        var resent = shown[8].withID("12400.0")
        resent.timestamp = "2026-01-01T01:00:00Z"
        later[8] = resent
        scroller.transcriptChanged(messages: later, transcriptRevision: 3, viewportTransitionGeneration: 1)
        XCTAssertTrue(scroller.replyHoldArmed)
        withExtendedLifetime(surface) {}
    }

    /// A send's own row taken over by its stored row is the same message
    /// even when the phone's clock and Hermes' differ.
    func testASendsStoredRowAtAnotherClockDoesNotArmTheHoldAgain() {
        let (scroller, surface) = makeScroller()
        scroller.holdsRepliesAtStart = { true }
        let shown = Self.messages(0..<9)
        let sent = ChatMessage(id: "local-send", role: .user, content: "Message 9", timestamp: "2026-01-01T00:00:00Z")
        scroller.transcriptChanged(messages: shown + [sent], transcriptRevision: 2, viewportTransitionGeneration: 1)
        XCTAssertTrue(scroller.replyHoldArmed)
        scroller.explicitLatestRequested(animated: false)
        XCTAssertFalse(scroller.replyHoldArmed)

        var stored = sent.withID("12500.0")
        stored.timestamp = "2026-01-01T00:00:40Z"
        scroller.transcriptChanged(messages: shown + [stored], transcriptRevision: 4, viewportTransitionGeneration: 1)
        XCTAssertFalse(scroller.replyHoldArmed)
        withExtendedLifetime(surface) {}
    }

    /// A send's own row is new even with the words of the message it
    /// replaces: a retry takes the last message away and sends it again.
    func testASendRepeatingARemovedMessageArmsTheHold() {
        let (scroller, surface) = makeScroller()
        scroller.holdsRepliesAtStart = { true }
        let shown = Self.messages(0..<10)
        scroller.transcriptChanged(messages: shown, transcriptRevision: 2, viewportTransitionGeneration: 1)
        XCTAssertFalse(scroller.replyHoldArmed)

        var retried = Array(shown.prefix(8))
        retried.append(shown[8].withID("local-retry"))
        scroller.transcriptChanged(messages: retried, transcriptRevision: 3, viewportTransitionGeneration: 1)
        XCTAssertTrue(scroller.replyHoldArmed)
        withExtendedLifetime(surface) {}
    }

    func testOpeningAChatDoesNotArmTheHold() {
        let (scroller, surface) = makeScroller()
        scroller.holdsRepliesAtStart = { true }
        XCTAssertFalse(scroller.replyHoldArmed)
        surface.setHeight("m9", 1400)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 4200)
        XCTAssertTrue(scroller.isFollowingLatest)
    }

    /// A chat opened on its saved rows: Hermes' rows taking over are its
    /// first sync, so a turn started elsewhere since it was saved doesn't
    /// arm the hold, as when it opened on no rows (#1533). A turn after
    /// that does.
    func testHermesRowsAfterSavedOnesDoNotArmTheHold() {
        let (scroller, surface) = makeScroller()
        scroller.holdsRepliesAtStart = { true }
        scroller.transcriptChanged(
            messages: Self.messages(0..<10),
            transcriptRevision: 1,
            viewportTransitionGeneration: 1,
            isInitialSync: true,
            isProvisional: true
        )
        scroller.transcriptChanged(
            messages: Self.messages(0..<12),
            transcriptRevision: 2,
            viewportTransitionGeneration: 1
        )
        XCTAssertFalse(scroller.replyHoldArmed)

        scroller.transcriptChanged(
            messages: Self.messages(0..<13),
            transcriptRevision: 3,
            viewportTransitionGeneration: 1
        )
        XCTAssertTrue(scroller.replyHoldArmed)
        withExtendedLifetime(surface) {}
    }

    /// Saved rows that matched Hermes' leave without the rows drawn
    /// changing, and the view tells the scroller with the same rows: the
    /// next turn, one started elsewhere included, arms the hold (#1550
    /// review).
    func testSavedRowsThatMatchedHermesLeaveAndTheNextTurnArmsTheHold() {
        let (scroller, surface) = makeScroller()
        scroller.holdsRepliesAtStart = { true }
        scroller.transcriptChanged(
            messages: Self.messages(0..<10),
            transcriptRevision: 1,
            viewportTransitionGeneration: 1,
            isInitialSync: true,
            isProvisional: true
        )
        scroller.transcriptChanged(
            messages: Self.messages(0..<10),
            transcriptRevision: 2,
            viewportTransitionGeneration: 1
        )

        scroller.transcriptChanged(
            messages: Self.messages(0..<11),
            transcriptRevision: 3,
            viewportTransitionGeneration: 1
        )
        XCTAssertTrue(scroller.replyHoldArmed)
        withExtendedLifetime(surface) {}
    }

    func testTheTitleTapDisarmsTheHold() {
        let (scroller, _) = sendIntoHold()
        scroller.explicitTopRequested()
        XCTAssertFalse(scroller.replyHoldArmed)
    }

    func testASessionSwitchDisarmsTheHold() {
        let (scroller, _) = sendIntoHold()
        scroller.renderedSessionChanged(
            to: keyB,
            identity: identity("b"),
            viaNotification: false,
            viewportTransitionGeneration: 2
        )
        XCTAssertFalse(scroller.replyHoldArmed)
    }

    // MARK: - An unread chat opens at its latest reply (#365)

    /// Session "a" opened unread: its last turn is m8, a short message at
    /// 3200...3280, and m9, a reply of 1600 under it. The end is 4080; the
    /// hold stops at 3163.
    private func makeUnreadScroller(attached: Bool = true) -> (TranscriptScroller, FakeTranscriptSurface) {
        let surface = FakeTranscriptSurface()
        surface.setHeight("m8", 80)
        surface.setHeight("m9", 1600)
        surface.layOut()
        let (scroller, _) = makeScroller(surface: surface, attached: attached)
        scroller.holdsRepliesAtStart = { true }
        return (scroller, surface)
    }

    // A prompt, many steps and one visible answer. The newest page
    // draws more than Load earlier even when the prompt is off the page.
    private func unreadTail(_ count: Int) -> (TranscriptScroller, FakeTranscriptSurface, [ChatMessage]) {
        let rows = (0..<count).map { i in
            ChatMessage(id: "r\(i)", role: i == 0 ? .user : (i == count - 1 ? .assistant : .tool),
                        content: "Row \(i)", timestamp: "2026-01-01T00:00:00Z")
        }
        let tail = Array(rows.suffix(PersistedTranscriptPagination.pageSize))
        let surface = FakeTranscriptSurface(ids: tail.map(\.id), rowHeight: 40)
        surface.setHeight("r\(count - 1)", 1800)
        surface.layOut()
        let (scroller, _) = makeScroller(surface: surface, attached: false)
        scroller.holdsRepliesAtStart = { true }
        scroller.transcriptChanged(messages: tail, transcriptRevision: 2, viewportTransitionGeneration: 1, isInitialSync: true)
        scroller.attach(surface)
        return (scroller, surface, rows)
    }

    func testUnreadLandingRequestsOlderPagesOnlyUntilItsPromptArrives() {
        for count in [119, 120, 121, 181, 241] {
            let (scroller, surface, rows) = unreadTail(count)
            XCTAssertNil(scroller.renderInputs.earlierReplyStartGeneration, "no unread request yet")
            scroller.replyStartLandingRequested(viewportTransitionGeneration: 1)
            runScheduled()
            var start = max(0, count - PersistedTranscriptPagination.pageSize)
            while start > 0 {
                XCTAssertEqual(scroller.renderInputs.earlierReplyStartGeneration, 1, "rows: \(count)")
                let next = max(0, start - PersistedTranscriptPagination.pageSize)
                surface.insert(rows[next..<start].map(\.id), height: 40, at: 0)
                start = next
                scroller.transcriptChanged(messages: Array(rows[start...]), transcriptRevision: UInt64(count - start), viewportTransitionGeneration: 1)
                // Both orders: the landing may run before the new rows
                // have frames, when the old end is below the new stop.
                if count == 181 { runScheduled() }
                surface.layOut()
                runScheduled()
            }
            XCTAssertNil(scroller.renderInputs.earlierReplyStartGeneration)
            XCTAssertEqual(surface.contentOffsetY, 0, "rows: \(count)")
            XCTAssertEqual(scroller.mode, .browsing)
        }
    }

    func testUnreadPageSearchWaitsForForegroundAndYieldsToTheReader() {
        let (scroller, surface, rows) = unreadTail(121)
        scroller.setPaused(true)
        scroller.replyStartLandingRequested(viewportTransitionGeneration: 1)
        runScheduled()
        XCTAssertNil(scroller.renderInputs.earlierReplyStartGeneration)
        scroller.setPaused(false)
        XCTAssertEqual(scroller.renderInputs.earlierReplyStartGeneration, 1)
        surface.userScroll(to: 800)
        XCTAssertNil(scroller.earlierReplyStartGeneration)
        surface.insert(["r0"], height: 40, at: 0)
        scroller.transcriptChanged(messages: rows, transcriptRevision: 3, viewportTransitionGeneration: 1)
        surface.layOut()
        runScheduled()
        XCTAssertEqual(surface.contentOffsetY, 840, "keep the reader on the same row")
        XCTAssertFalse(scroller.replyHoldArmed)
    }

    func testAnUnreadReplyLandsWhereTheHoldStops() {
        let (scroller, surface) = makeUnreadScroller()
        XCTAssertEqual(surface.contentOffsetY, 4080)
        scroller.replyStartLandingRequested()
        XCTAssertEqual(scheduled.count, 1, "on the next turn")
        runScheduled()
        XCTAssertEqual(surface.contentOffsetY, 3163)
        XCTAssertEqual(scroller.mode, .browsing)
        XCTAssertTrue(scroller.replyHoldArmed)
        // The notification's handoff ends after the landing: it stays.
        scroller.notificationHandoffFinished()
        XCTAssertEqual(surface.contentOffsetY, 3163)
        XCTAssertEqual(scroller.mode, .browsing)
    }

    /// The user's m0, then replies at one a minute with no message of
    /// theirs, m1 to m9, 400 tall each (issue 5670).
    private func makeBackgroundReplies(steps: Set<Int> = [], timed: Bool = true) -> (TranscriptScroller, FakeTranscriptSurface) {
        let rows = (0..<10).map { i -> ChatMessage in
            var row = ChatMessage(id: "m\(i)", role: i == 0 ? .user : steps.contains(i) ? .tool : .assistant,
                                  content: "Row \(i)", timestamp: timed ? "\(1_000_000 + i * 60)" : "")
            // Hermes' words whose tool calls came next.
            if row.role == .assistant, steps.contains(i + 1) { row.aside = .beforeTool }
            return row
        }
        let surface = FakeTranscriptSurface()
        // A short question can land at zero. The fake's default 400 pt
        // instead puts its tail a third of the way down the 800 pt screen.
        surface.setHeight("m0", 60)
        surface.layOut()
        let (scroller, _) = makeScroller(surface: surface, attached: false)
        scroller.holdsRepliesAtStart = { true }
        scroller.transcriptChanged(messages: rows, transcriptRevision: 2, viewportTransitionGeneration: 1, isInitialSync: true)
        scroller.attach(surface)
        return (scroller, surface)
    }

    func testAnUnreadReplyToATallMessageKeepsItsTailAboveTheAnswer() {
        let (scroller, surface) = makeBackgroundReplies()
        surface.setHeight("m0", 400)
        surface.layOut()
        scroller.replyStartLandingRequested(.firstUnread(since: 1_000_000 + 5))
        runScheduled()
        XCTAssertEqual(surface.contentOffsetY, 400 - surface.viewportHeight / 3)
        XCTAssertEqual(scroller.mode, .browsing)
    }

    /// Replies that came with no message of the user's open at the first
    /// one they haven't read, not back at their last message.
    func testAnUnreadChatLandsAtItsFirstUnreadReply() {
        let (scroller, surface) = makeBackgroundReplies()
        scroller.replyStartLandingRequested(.firstUnread(since: 1_000_000 + 5 * 60 + 5))
        runScheduled()
        XCTAssertEqual(surface.contentOffsetY, surface.frame(ofRow: "m6")!.minY - 37)
        XCTAssertEqual(scroller.mode, .browsing)
        XCTAssertEqual(scroller.replyRoomHeight, 0)
    }

    /// Replies whose times Hermes left out land at the newest.
    func testUnreadRepliesWithNoTimesLandAtTheNewest() {
        let (scroller, surface) = makeBackgroundReplies(timed: false)
        surface.setHeight("m9", 1600)
        surface.layOut()
        scroller.replyStartLandingRequested(.firstUnread(since: 1_000_000))
        runScheduled()
        XCTAssertEqual(surface.contentOffsetY, surface.frame(ofRow: "m9")!.minY - 37)
    }

    /// Nothing read since their message: it lands there, the first reply
    /// under it.
    func testAFirstReplyUnreadLandsAtTheMessageItAnswers() {
        let (scroller, surface) = makeBackgroundReplies()
        scroller.replyStartLandingRequested(.firstUnread(since: 1_000_000 + 5))
        runScheduled()
        XCTAssertEqual(surface.contentOffsetY, 0)
        XCTAssertEqual(scroller.mode, .browsing)
    }

    /// Notes of the turn that answers them, read as it worked, don't make
    /// its reply another turn's.
    func testAReplyAfterReadNotesOfItsTurnLandsAtTheMessage() {
        let (scroller, surface) = makeBackgroundReplies(steps: [2, 4, 5, 6, 7, 8])
        scroller.replyStartLandingRequested(.firstUnread(since: 1_000_000 + 3 * 60 + 5))
        runScheduled()
        XCTAssertEqual(surface.contentOffsetY, 0)
    }

    /// A tapped reply push lands at the newest reply, read ones or not
    /// above it.
    func testAPushedReplyLandsAtTheNewest() {
        let (scroller, surface) = makeBackgroundReplies()
        surface.setHeight("m9", 1600)
        surface.layOut()
        scroller.replyStartLandingRequested()
        runScheduled()
        XCTAssertEqual(surface.contentOffsetY, surface.frame(ofRow: "m9")!.minY - 37)
    }

    /// With the user's message on an older page, a read reply in hand is
    /// enough: nothing older is asked for.
    func testAnUnreadLandingStopsLookingBackAtAReadReply() {
        let rows = (0..<120).map {
            ChatMessage(id: "r\($0)", role: .assistant, content: "Row \($0)", timestamp: "\(1_000_000 + $0 * 60)")
        }
        let surface = FakeTranscriptSurface(ids: rows.map(\.id), rowHeight: 40)
        let (scroller, _) = makeScroller(surface: surface, attached: false)
        scroller.holdsRepliesAtStart = { true }
        scroller.transcriptChanged(messages: rows, transcriptRevision: 2, viewportTransitionGeneration: 1, isInitialSync: true)
        scroller.attach(surface)
        scroller.replyStartLandingRequested(.firstUnread(since: 1_000_000 + 60 * 60 + 5), viewportTransitionGeneration: 1)
        XCTAssertNil(scroller.earlierReplyStartGeneration)
        runScheduled()
        XCTAssertEqual(surface.contentOffsetY, surface.frame(ofRow: "r61")!.minY - 37)
    }

    /// Landed at a reply with no user message loaded: a turn started
    /// elsewhere under it is new, and an older page's message isn't.
    func testATurnUnderALandingWithNoUserMessageIsNew() {
        for older in [true, false] {
            var rows = (0..<5).map {
                ChatMessage(id: "r\($0)", role: .assistant, content: "Row \($0)", timestamp: "\(1_000_000 + $0 * 60)")
            }
            let surface = FakeTranscriptSurface(ids: rows.map(\.id), rowHeight: 400)
            let (scroller, _) = makeScroller(surface: surface, attached: false)
            scroller.holdsRepliesAtStart = { true }
            scroller.transcriptChanged(messages: rows, transcriptRevision: 2, viewportTransitionGeneration: 1, isInitialSync: true)
            scroller.attach(surface)
            scroller.replyStartLandingRequested(.firstUnread(since: 1_000_000 + 2 * 60 + 5), viewportTransitionGeneration: 1)
            runScheduled()
            XCTAssertFalse(scroller.replyRoomArmed)

            let asked = ChatMessage(id: "u", role: .user, content: "Next", timestamp: "\(1_000_000 + (older ? -60 : 600))")
            rows.insert(asked, at: older ? 0 : rows.count)
            surface.insert(["u"], height: 40, at: older ? 0 : rows.count - 1)
            surface.layOut()
            scroller.transcriptChanged(messages: rows, transcriptRevision: 3, viewportTransitionGeneration: 1)
            XCTAssertEqual(scroller.replyRoomArmed, !older)
        }
    }

    /// An unread chat opened at its reply has no room under it: the reply
    /// is already there.
    func testAnUnreadLandingMakesNoRoom() {
        let (scroller, surface) = makeUnreadScroller()
        scroller.replyStartLandingRequested()
        runScheduled()
        XCTAssertEqual(scroller.replyRoomHeight, 0)
        XCTAssertEqual(surface.askedReserve, 0)
        XCTAssertEqual(surface.contentOffsetY, 3163)
    }

    func testAShortUnreadReplyStaysAtTheEnd() {
        let surface = FakeTranscriptSurface()
        surface.setHeight("m8", 80)
        surface.setHeight("m9", 300)
        surface.layOut()
        let (scroller, _) = makeScroller(surface: surface)
        scroller.holdsRepliesAtStart = { true }
        scroller.replyStartLandingRequested()
        runScheduled()
        XCTAssertEqual(surface.contentOffsetY, 2780)
        XCTAssertTrue(scroller.isFollowingLatest)
        XCTAssertTrue(scroller.replyHoldArmed, "the reply may still be running")
    }

    func testAReaderWhoScrolledBeforeTheLandingKeepsTheirPlace() {
        let (scroller, surface) = makeUnreadScroller()
        scroller.replyStartLandingRequested()
        surface.userScroll(to: 1000)
        runScheduled()
        XCTAssertEqual(surface.contentOffsetY, 1000)
        XCTAssertFalse(scroller.replyHoldArmed)
    }

    func testALandingSwitchedOffBeforeItRunsDoesNothing() {
        let (scroller, surface) = makeUnreadScroller()
        var on = true
        scroller.holdsRepliesAtStart = { on }
        scroller.replyStartLandingRequested()
        on = false
        runScheduled()
        XCTAssertTrue(scroller.isFollowingLatest)
        XCTAssertEqual(surface.contentOffsetY, 4080)
    }

    func testALeftChatForgetsItsLanding() {
        let (scroller, surface) = makeUnreadScroller()
        scroller.replyStartLandingRequested()
        runScheduled()
        XCTAssertEqual(surface.contentOffsetY, 3163)
        scroller.viewDisappeared()
        // A later notification for this chat takes it to the end again.
        scroller.notificationHandoffBegan()
        scroller.notificationHandoffFinished()
        XCTAssertEqual(surface.contentOffsetY, 4080)
        XCTAssertTrue(scroller.isFollowingLatest)
    }

    func testALeftChatKeepsAnArmedHold() {
        let (scroller, surface) = sendIntoHold()
        scroller.viewDisappeared()
        XCTAssertTrue(scroller.replyHoldArmed)
        // Back with the reply still running: it stops at its start.
        streamReply(surface, 1120)
        XCTAssertEqual(surface.contentOffsetY, 3963)
    }

    func testALandingBeforeTheTranscriptIsAttachedLandsWhenItIs() {
        let (scroller, surface) = makeUnreadScroller(attached: false)
        scroller.replyStartLandingRequested()
        runScheduled()
        XCTAssertEqual(surface.contentOffsetY, 0, "nothing to land on yet")
        scroller.attach(surface)
        XCTAssertEqual(surface.contentOffsetY, 3163)
        XCTAssertEqual(scroller.mode, .browsing)
    }

    func testABackgroundedLandingLandsOnResume() {
        let (scroller, surface) = makeUnreadScroller()
        scroller.setPaused(true)
        scroller.replyStartLandingRequested()
        runScheduled()
        XCTAssertEqual(surface.contentOffsetY, 4080)
        scroller.setPaused(false)
        XCTAssertEqual(surface.contentOffsetY, 3163)
        XCTAssertEqual(scroller.mode, .browsing)
    }

    func testANotificationOpenGoesPastAnArmedHold() {
        let (scroller, surface) = sendIntoHold()
        scroller.notificationHandoffBegan()
        XCTAssertFalse(scroller.replyHoldArmed)
        streamReply(surface, 1120)
        XCTAssertEqual(surface.contentOffsetY, 4400)
        XCTAssertTrue(scroller.isFollowingLatest)
    }

    func testTheLandingWaitsForTheSetting() {
        let (scroller, surface) = makeScroller()
        scroller.replyStartLandingRequested()
        XCTAssertTrue(scheduled.isEmpty)
        XCTAssertEqual(surface.contentOffsetY, 3200)
    }

    /// An unread chat left mid-turn asks for its landing as it opens, from
    /// its saved rows, and the view can hand the scroller that request
    /// before the switch the same open made: the switch keeps it (#1533).
    func testASwitchKeepsTheLandingItsOwnOpenAskedFor() {
        let (scroller, surface) = makeScroller()
        scroller.holdsRepliesAtStart = { true }
        scroller.replyStartLandingRequested(viewportTransitionGeneration: 2)
        scroller.renderedSessionChanged(
            to: keyB,
            identity: identity("b"),
            viaNotification: false,
            viewportTransitionGeneration: 2
        )
        scroller.transcriptChanged(
            messages: Self.messages(10..<20),
            transcriptRevision: 2,
            viewportTransitionGeneration: 2,
            isInitialSync: true
        )
        surface.replaceAll(Self.ids(10..<20), height: 400)
        surface.setHeight("m18", 80)
        surface.setHeight("m19", 1600)
        surface.layOut()
        runScheduled()
        XCTAssertEqual(surface.contentOffsetY, 3163, "it lands at the start of b's reply")
        XCTAssertEqual(scroller.mode, .browsing)
    }

    /// A landing an earlier open asked for doesn't follow the reader into
    /// the next chat they open before it ran.
    func testASwitchDropsALandingAnEarlierOpenAskedFor() {
        let (scroller, surface) = makeScroller()
        scroller.holdsRepliesAtStart = { true }
        scroller.replyStartLandingRequested(viewportTransitionGeneration: 1)
        scroller.renderedSessionChanged(
            to: keyB,
            identity: identity("b"),
            viaNotification: false,
            viewportTransitionGeneration: 2
        )
        scroller.transcriptChanged(
            messages: Self.messages(10..<20),
            transcriptRevision: 2,
            viewportTransitionGeneration: 2,
            isInitialSync: true
        )
        surface.replaceAll(Self.ids(10..<20), height: 400)
        surface.setHeight("m18", 80)
        surface.setHeight("m19", 1600)
        surface.layOut()
        runScheduled()
        XCTAssertTrue(scroller.isFollowingLatest)
        XCTAssertEqual(surface.contentOffsetY, 4080)
    }

    // MARK: - Group rooms (#1533)

    private static func eventIDs(_ range: Range<Int>) -> Set<String> {
        Set(range.map { "e\($0)" })
    }

    /// A group room's scroller, as GroupChatView sets it up: no session,
    /// ten events e0...e9 400 pt each on a surface 800 pt tall, told as the
    /// room's rows box tells it, with long replies stopping at their start.
    /// Attached, it's at the end, 3200.
    private func makeRoomScroller() -> (TranscriptScroller, FakeTranscriptSurface) {
        let surface = FakeTranscriptSurface(ids: (0..<10).map { "e\($0)" })
        let scroller = TranscriptScroller(
            now: { [unowned self] in self.clock },
            prefersReducedMotion: { false },
            schedule: { [unowned self] delay, body in self.scheduled.append((delay, body)) }
        )
        scrollers.append(scroller)
        surface.scroller = scroller
        scroller.roomTranscriptChanged(eventIDs: Self.eventIDs(0..<10), replyStart: nil)
        scroller.holdsRepliesAtStart = { true }
        scroller.attach(surface)
        XCTAssertEqual(surface.contentOffsetY, 3200)
        return (scroller, surface)
    }

    /// A member's message longer than the screen stops at its start, 37 pt
    /// under the top, and the reader is left browsing there: rows after it
    /// don't move them.
    func testARoomStopsAtTheStartOfALongNewMemberMessage() {
        let (scroller, surface) = makeRoomScroller()
        scroller.roomTranscriptChanged(eventIDs: Self.eventIDs(0..<11), replyStart: "e10")
        XCTAssertTrue(scroller.replyHoldArmed, "armed before the message is laid out")
        surface.append("e10", height: 1600)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 3963)
        XCTAssertEqual(scroller.mode, .browsing)
        XCTAssertTrue(scroller.showsJumpToLatest)
        scroller.roomTranscriptChanged(eventIDs: Self.eventIDs(0..<12), replyStart: nil)
        surface.append("e11", height: 400)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 3963)
    }

    /// One that fits is followed to its end; measured taller than its
    /// guess, it stops at its start then.
    func testAShortNewMemberMessageIsFollowedUntilItMeasuresLonger() {
        let (scroller, surface) = makeRoomScroller()
        scroller.roomTranscriptChanged(eventIDs: Self.eventIDs(0..<11), replyStart: "e10")
        surface.append("e10", height: 300)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 3500)
        XCTAssertTrue(scroller.isFollowingLatest)
        surface.setHeight("e10", 1600)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 3963)
        XCTAssertEqual(scroller.mode, .browsing)
    }

    /// After a message that fit, a member starting its turn (or a caption)
    /// is followed to the end, as the room did before: it isn't a message
    /// running past the screen.
    func testAMemberStartingItsTurnAfterAShortMessageIsFollowed() {
        let (scroller, surface) = makeRoomScroller()
        scroller.roomTranscriptChanged(eventIDs: Self.eventIDs(0..<11), replyStart: "e10")
        surface.append("e10", height: 750)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 3950)
        scroller.roomTranscriptChanged(eventIDs: Self.eventIDs(0..<11), replyStart: nil)
        XCTAssertFalse(scroller.replyHoldArmed)
        surface.append(GroupRoomTranscript.respondingID, height: 78)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 4028)
        XCTAssertTrue(scroller.isFollowingLatest)
    }

    /// The next member's message stops at its own start.
    func testALaterMemberMessageStopsAtItsOwnStart() {
        let (scroller, surface) = makeRoomScroller()
        scroller.roomTranscriptChanged(eventIDs: Self.eventIDs(0..<11), replyStart: "e10")
        surface.append("e10", height: 200)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 3400)
        scroller.roomTranscriptChanged(eventIDs: Self.eventIDs(0..<12), replyStart: "e11")
        surface.append("e11", height: 1600)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 4163)
        XCTAssertEqual(scroller.mode, .browsing)
    }

    /// A reader scrolled up stays where they are: the stop is armed, as a
    /// chat's hold is, but a browsing reader isn't pinned. Back at the end,
    /// below the message's start, they follow it.
    func testABrowsingReaderIsNotMovedByANewMemberMessage() {
        let (scroller, surface) = makeRoomScroller()
        surface.userScroll(to: 1000)
        XCTAssertEqual(scroller.mode, .browsing)
        scroller.roomTranscriptChanged(eventIDs: Self.eventIDs(0..<11), replyStart: "e10")
        XCTAssertTrue(scroller.replyHoldArmed)
        surface.append("e10", height: 1600)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 1000)
        surface.userScroll(to: 4800)
        XCTAssertTrue(scroller.isFollowingLatest)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 4800)
        XCTAssertFalse(scroller.replyHoldArmed, "below the message's start, the stop is gone")
    }

    /// A member message that arrives while a fling still moves a following
    /// room stops it at the message's start all the same, once the fling
    /// rests, as a chat's hold does.
    func testAMemberMessageDuringAFlingStopsAtItsStartOnceItRests() {
        let (scroller, surface) = makeRoomScroller()
        surface.fling(to: 3200)
        XCTAssertTrue(scroller.isFollowingLatest)
        scroller.roomTranscriptChanged(eventIDs: Self.eventIDs(0..<11), replyStart: "e10")
        XCTAssertTrue(scroller.replyHoldArmed, "armed while the fling moves")
        surface.append("e10", height: 1600)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 3200, "the pin waits for the fling")
        surface.flingRests()
        XCTAssertEqual(surface.contentOffsetY, 3963)
        XCTAssertEqual(scroller.mode, .browsing)
    }

    /// The jump button and a send go past the stop to the end, and the
    /// user's own message is followed.
    func testTheJumpAndASendGoPastARoomsStop() {
        let (scroller, surface) = makeRoomScroller()
        scroller.roomTranscriptChanged(eventIDs: Self.eventIDs(0..<11), replyStart: "e10")
        surface.append("e10", height: 1600)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 3963)
        scroller.explicitLatestRequested(animated: false)
        XCTAssertEqual(surface.contentOffsetY, 4800)
        XCTAssertTrue(scroller.isFollowingLatest)
        XCTAssertFalse(scroller.replyHoldArmed)
        scroller.roomTranscriptChanged(eventIDs: Self.eventIDs(0..<12), replyStart: nil)
        surface.append("e11", height: 100)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 4900)
    }

    func testWithTheSettingOffARoomFollowsAMemberMessageToItsEnd() {
        let (scroller, surface) = makeRoomScroller()
        scroller.holdsRepliesAtStart = { false }
        scroller.roomTranscriptChanged(eventIDs: Self.eventIDs(0..<11), replyStart: "e10")
        XCTAssertFalse(scroller.replyHoldArmed)
        surface.append("e10", height: 1600)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 4800)
        XCTAssertTrue(scroller.isFollowingLatest)
    }

    /// Long replies switched off (here or on another device) while a room
    /// is at a member message's stop: it goes on to the end at once, not at
    /// its next layout.
    func testSwitchingLongRepliesOffTakesARoomsStopAway() {
        let (scroller, surface) = makeRoomScroller()
        scroller.roomTranscriptChanged(eventIDs: Self.eventIDs(0..<11), replyStart: "e10")
        surface.append("e10", height: 790)
        surface.layOut()
        XCTAssertEqual(surface.contentOffsetY, 3963)
        XCTAssertTrue(scroller.isFollowingLatest, "within the near-bottom distance it is still following")
        scroller.holdsRepliesAtStart = { false }
        scroller.replyStartPreferenceChanged()
        XCTAssertEqual(surface.contentOffsetY, 3990)
        XCTAssertTrue(scroller.isFollowingLatest)
    }

    /// A "Replying to" card's tap: the message it quoted at the top, the
    /// room browsing there. Only the room's events are taken to.
    func testARoomTakesTheReaderToAQuotedMessage() {
        let (scroller, surface) = makeRoomScroller()
        scroller.explicitMessageRequested(id: "e3")
        XCTAssertEqual(surface.contentOffsetY, 1200)
        XCTAssertEqual(scroller.mode, .browsing)
        surface.append(GroupRoomTranscript.respondingID, height: 78)
        surface.layOut()
        scroller.explicitMessageRequested(id: GroupRoomTranscript.respondingID)
        XCTAssertEqual(surface.contentOffsetY, 1200)
    }
}
