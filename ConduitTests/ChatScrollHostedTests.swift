import Combine
import SwiftUI
import UIKit
import XCTest
@testable import Conduit

/// Runs the real ChatView in a window and checks the transcript's collection
/// view itself (#1533, the transcript rewrite): where the content actually
/// sits after SwiftUI, the rows' hosting controllers and UIKit have laid it
/// out.
@MainActor
final class ChatScrollHostedTests: XCTestCase {
    private var window: UIWindow?
    private var host: UIViewController?
    private var appState: AppState?
    private var savedReplyStartPreference: Any?
    private var savedDripPatience: TimeInterval?

    override func setUp() {
        super.setUp()
        // These tests follow a reply to its end. Stopping at the start of a
        // long reply (#1256, on by default) has its own test below and in
        // TranscriptScrollerTests.
        savedReplyStartPreference = UserDefaults.standard.object(forKey: ChatReplyStartPreference.key)
        UserDefaults.standard.set(false, forKey: ChatReplyStartPreference.key)
        // On a slow CI Mac the keyboard kept the main thread busy for four
        // seconds after a send, longer than a sent message waits to leave
        // its composer, so it was just there. SentBubbleDripTests holds the
        // wait itself.
        savedDripPatience = SentBubbleDrip.patience
        SentBubbleDrip.patience = 30
    }

    override func tearDown() {
        if let savedDripPatience { SentBubbleDrip.patience = savedDripPatience }
        // Stop streaming, remove the hosted view synchronously and drain
        // until SwiftUI has torn it down, so no deferred work from this
        // suite lands in the next one (the reason the deleted follow
        // correction suite tore down the same way).
        appState?.setStreamingTextForTesting("")
        if let window {
            window.isHidden = true
            window.rootViewController = nil
            host?.view.removeFromSuperview()
            let deadline = Date().addingTimeInterval(1.5)
            while Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.05))
                if let host, host.view.subviews.isEmpty { break }
            }
        }
        window = nil
        host = nil
        appState = nil
        if let savedReplyStartPreference {
            UserDefaults.standard.set(savedReplyStartPreference, forKey: ChatReplyStartPreference.key)
        } else {
            UserDefaults.standard.removeObject(forKey: ChatReplyStartPreference.key)
        }
        super.tearDown()
    }

    private struct Mounted {
        let appState: AppState
        let host: UIViewController
        let scrollView: UIScrollView
        let layout: TranscriptLayout
        let scroller: TranscriptScroller
        /// Draws the same chat at another text size.
        let setTextSize: (ChatTextSize) -> Void
    }

    private static func transcript(_ range: Range<Int>) -> [ChatMessage] {
        range.map { index in
            ChatMessage(
                id: "hosted-\(index)",
                role: index % 2 == 0 ? .user : .assistant,
                content: index % 3 == 0
                    ? "Short message \(index)."
                    : String(repeating: "Message \(index) has a few lines of ordinary prose. ", count: 4 + index % 5),
                timestamp: "2026-01-01T00:00:00Z"
            )
        }
    }

    /// Puts `host` in a window of a phone's size.
    private func show(_ host: UIViewController, appState: AppState, inScene: Bool) throws {
        let scene = inScene ? try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first) : nil
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = host
        window.makeKeyAndVisible()
        self.window = window
        self.host = host
        self.appState = appState
        if let scene {
            // Just booted, the simulator may still be bringing the app forward.
            XCTAssertTrue(
                PerformanceFixtureWait.eventually(pumpingLayoutOf: host.view) { scene.activationState == .foregroundActive },
                "the app must be in front to draw frames"
            )
        }
    }

    /// `inScene`: in the test host's scene, where Core Animation runs a
    /// layer's animations (it drops them in a window that has none).
    /// `sends`: an open chat whose composer sends, to a Hermes that takes
    /// whatever it's given.
    private func mount(
        _ messages: [ChatMessage], composerRests: Bool = false, inScene: Bool = false, sends: Bool = false,
        draft: ComposerDraft? = nil,
        operating: (inout ChatResumeLifecycleOperations) -> Void = { _ in }
    ) throws -> Mounted {
        let suiteName = "chat-scroll-hosted"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        var operations = ChatResumeLifecycleOperations.live
        if sends { operations.sendPrompt = { _, _, _ in .accepted } }
        operating(&operations)
        let appState = AppState(defaults: defaults, loadSavedConnection: false, chatResumeLifecycleOperations: operations)
        if sends {
            let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
            appState.connection = connection
            appState.client = HermesClient(connection: connection, profile: "default")
            appState.sessions = [SessionSummary(
                id: "sends", alternateIds: [], title: "Sends", model: "Hermes", updatedLabel: "now",
                profile: "default", source: .chat, isActive: false, isArchived: false, lineageRootId: nil
            )]
            appState.activeSessionId = "sends"
            appState.isConnected = true
        }
        appState.messages = messages
        if let draft { appState.composerDraftStore.save(draft, for: appState.composerDraftKeyOnScreen) }

        let host = UIHostingController(
            rootView: Self.chat(appState, composerRests: composerRests, textSize: DormancyHarnessEnvironment.pinnedChatTextSize)
        )
        try show(host, appState: appState, inScene: inScene)

        var collectionView: TranscriptCollectionView?
        XCTAssertTrue(
            PerformanceFixtureWait.eventually(pumpingLayoutOf: host.view) {
                collectionView = Self.find(TranscriptCollectionView.self, in: host.view)
                return collectionView?.window != nil && (collectionView?.bounds.height ?? 0) > 0
            },
            "the chat must draw its transcript's collection view"
        )
        let found = try XCTUnwrap(collectionView)
        let controller = try XCTUnwrap(found.delegate as? TranscriptViewController)
        settle(host.view)
        return Mounted(
            appState: appState, host: host, scrollView: found, layout: controller.layout, scroller: controller.scroller,
            setTextSize: { size in host.rootView = ChatScrollHostedTests.chat(appState, composerRests: composerRests, textSize: size) }
        )
    }

    private static func chat(_ appState: AppState, composerRests: Bool, textSize: ChatTextSize) -> some View {
        DormancyHarnessEnvironment.applying(
            ChatView(chatTextSizeOverride: textSize)
                .environment(\.v2ComposerRests, composerRests)
                .environmentObject(appState)
        )
    }

    private static func find<T: UIView>(_ type: T.Type, in view: UIView) -> T? {
        if let match = view as? T { return match }
        for subview in view.subviews {
            if let match = find(type, in: subview) { return match }
        }
        return nil
    }

    /// Pumps layout and the run loop long enough for rows to measure.
    private func settle(_ view: UIView, seconds: TimeInterval = 0.6) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            view.setNeedsLayout()
            view.layoutIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
    }

    /// Waits until `value` has stayed the same through 25 turns with a layout
    /// each, and returns it. Counted in turns, not seconds: on a busy Mac a
    /// fixed wait can end while an animation is still under way, and what's
    /// read then is no place to measure from.
    private func atRest<Value: Equatable>(
        _ view: UIView, _ what: String, file: StaticString = #filePath, line: UInt = #line, _ value: () -> Value
    ) -> Value {
        var last = value()
        var still = 0
        let rested = PerformanceFixtureWait.eventually(pumpingLayoutOf: view) {
            let now = value()
            still = now == last ? still + 1 : 0
            last = now
            return still >= 25
        }
        XCTAssertTrue(rested, "\(what) comes to rest", file: file, line: line)
        return last
    }

    /// Waits until a message just sent has moved up to the top, and returns
    /// the offset it rests at. The move is animated.
    private struct NeverLanded: Error {}

    private func landedOffset(
        of id: String, in mounted: Mounted, _ recorder: ScrollRecorder, file: StaticString = #filePath, line: UInt = #line
    ) throws -> CGFloat {
        let top = mounted.scrollView.adjustedContentInset.top + TranscriptScroller.replyStartTopGap
        guard PerformanceFixtureWait.eventually(pumpingLayoutOf: mounted.host.view, {
            self.screenY(of: id, in: mounted).map { abs($0 - top) <= 2 } ?? false
        }) else {
            XCTFail("the sent message never came to the top\n\(recorder.dump())", file: file, line: line)
            throw NeverLanded()
        }
        let offset = atRest(mounted.host.view, "the sent message", file: file, line: line) { mounted.scrollView.contentOffset.y }
        let rowTop = try XCTUnwrap(screenY(of: id, in: mounted), "the user's message is laid out", file: file, line: line)
        XCTAssertEqual(rowTop, top, accuracy: 2, "the sent message sits at the top\n\(recorder.dump())", file: file, line: line)
        assertAtLatest(mounted, "the room makes the stop the bottom", file: file, line: line)
        return offset
    }

    private func maxOffset(_ scrollView: UIScrollView) -> CGFloat {
        max(
            -scrollView.adjustedContentInset.top,
            scrollView.contentSize.height + scrollView.adjustedContentInset.bottom - scrollView.bounds.height
        )
    }

    private func assertAtLatest(
        _ mounted: Mounted,
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let distance = maxOffset(mounted.scrollView) - mounted.scrollView.contentOffset.y
        XCTAssertLessThanOrEqual(abs(distance), 1, "\(message) (distance \(distance))", file: file, line: line)
    }

    /// `assertAtLatest` while a reply streams in. Its text comes out a few
    /// characters at a time, and its row reports each growth while UIKit
    /// lays out its cell, after the collection view's own pass, so the pass
    /// that follows the growth comes after it: TranscriptViewController
    /// queues it on the main queue at once, and `settle` can end between
    /// the two. Checked from a block queued after that pass, once no row's
    /// growth still owes one.
    private func assertAtLatestWhileStreaming(
        _ mounted: Mounted,
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let checked = expectation(description: "checked after the queued pass")
        func check(_ attempt: Int) {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // Text that came out after this block was queued owes a
                    // pass queued after it: check after that one.
                    if mounted.scrollView.layer.needsLayout(), attempt < 5 {
                        check(attempt + 1)
                        return
                    }
                    self.assertAtLatest(mounted, message, file: file, line: line)
                    checked.fulfill()
                }
            }
        }
        check(0)
        wait(for: [checked], timeout: 2)
    }

    /// What a finger would do: begin a drag, move the content, let go.
    private func browse(_ mounted: Mounted, to offsetY: CGFloat) {
        mounted.scroller.userDragBegan()
        mounted.scrollView.contentOffset.y = offsetY
        mounted.scroller.userDragEnded()
        settle(mounted.host.view, seconds: 0.3)
    }

    /// Screen position (relative to the viewport top) of a row.
    private func screenY(of id: String, in mounted: Mounted) -> CGFloat? {
        mounted.layout.rowFrame(id).map { $0.minY - mounted.scrollView.contentOffset.y }
    }

    /// Records every offset and content-size change the scroll view goes
    /// through, and whether the scroller made the offset change, so a
    /// failure says which side moved the transcript.
    private final class ScrollRecorder {
        struct Change {
            let time: CFTimeInterval
            let text: String
            let isOffset: Bool
            let byScroller: Bool
            var distance: CGFloat = 0
        }

        private(set) var changes: [Change] = []
        private var observations: [NSKeyValueObservation] = []
        private let start = CACurrentMediaTime()

        init(_ scrollView: UIScrollView) {
            observations = [
                scrollView.observe(\.contentOffset, options: [.old, .new]) { [weak self] view, change in
                    guard let self, change.oldValue != change.newValue else { return }
                    let stack = Thread.callStackSymbols
                    let byScroller = stack.contains { $0.contains("TranscriptScroller") }
                    let writer = byScroller ? "scroller" : Self.writer(in: stack)
                    // Clamped like TranscriptScrollSurface.maxOffsetY.
                    let max = Swift.max(
                        -view.adjustedContentInset.top,
                        view.contentSize.height + view.adjustedContentInset.bottom - view.bounds.height
                    )
                    self.record(
                        String(
                            format: "offset %.1f -> %.1f (max %.1f) by %@",
                            change.oldValue?.y ?? .nan, change.newValue?.y ?? .nan, max, writer
                        ),
                        isOffset: true,
                        byScroller: byScroller,
                        distance: abs((change.newValue?.y ?? 0) - (change.oldValue?.y ?? 0))
                    )
                },
                scrollView.observe(\.bounds, options: [.old, .new]) { [weak self] _, change in
                    guard let self, change.oldValue != change.newValue else { return }
                    self.record(
                        String(
                            format: "bounds y %.1f h %.1f -> y %.1f h %.1f",
                            change.oldValue?.origin.y ?? .nan, change.oldValue?.height ?? .nan,
                            change.newValue?.origin.y ?? .nan, change.newValue?.height ?? .nan
                        ),
                        isOffset: false,
                        byScroller: false
                    )
                },
                scrollView.observe(\.contentSize, options: [.old, .new]) { [weak self] _, change in
                    guard let self, change.oldValue != change.newValue else { return }
                    self.record(
                        String(
                            format: "contentSize %.1f -> %.1f",
                            change.oldValue?.height ?? .nan, change.newValue?.height ?? .nan
                        ),
                        isOffset: false,
                        byScroller: false
                    )
                },
            ]
        }

        private static func writer(in stack: [String]) -> String {
            // The first frame below the KVO machinery that is not UIKit's own
            // setter names who moved the scroll view.
            let frames = stack.dropFirst(1).filter {
                !$0.contains("NSKeyValue") && !$0.contains("Foundation")
                    && !$0.contains("ScrollRecorder") && !$0.contains("setContentOffset")
                    && !$0.contains("setBounds")
            }
            return frames.prefix(4)
                .map { frame -> String in
                    let parts = frame.split(separator: " ", omittingEmptySubsequences: true)
                    guard parts.count > 3 else { return frame }
                    return "\(parts[1]):\(parts[3])"
                }
                .joined(separator: " < ")
        }

        private func record(_ text: String, isOffset: Bool, byScroller: Bool, distance: CGFloat = 0) {
            changes.append(Change(
                time: CACurrentMediaTime() - start,
                text: text,
                isOffset: isOffset,
                byScroller: byScroller,
                distance: distance
            ))
        }

        func mark() -> Int { changes.count }

        func offsetChanges(since mark: Int) -> [Change] {
            changes[mark...].filter(\.isOffset)
        }

        func dump(since mark: Int = 0) -> String {
            changes[mark...].map { String(format: "%7.3f %@", $0.time, $0.text) }.joined(separator: "\n")
        }

        deinit {
            observations.forEach { $0.invalidate() }
        }
    }

    /// Geometry read straight from the scroll view (no KVO), with the
    /// scroller's view of it, for the CI log.
    private func checkpoint(_ label: String, _ mounted: Mounted, _ recorder: ScrollRecorder) {
        let view = mounted.scrollView
        print(String(
            format: "[ChatScrollHostedTests] %@: offset %.1f max %.1f content %.1f bounds %.1f insets %.1f/%.1f mode %@ layoutCallbacks %ld recorded %ld",
            label,
            view.contentOffset.y,
            maxOffset(view),
            view.contentSize.height,
            view.bounds.height,
            view.adjustedContentInset.top,
            view.adjustedContentInset.bottom,
            String(describing: mounted.scroller.mode),
            TranscriptPerf.layoutMetricsChangedCalls,
            recorder.mark()
        ))
    }

    /// Rows whose real heights are far from the layout's estimates: long
    /// code blocks and lists between ordinary prose.
    private static func uneven(_ range: Range<Int>) -> [ChatMessage] {
        range.map { index in
            let content: String
            switch index % 7 {
            case 2:
                content = "```swift\n" + (0..<(30 + index % 20)).map { "let value\($0) = compute(\($0))" }
                    .joined(separator: "\n") + "\n```"
            case 5:
                content = (0..<(12 + index % 9)).map { "- Item \($0) of a long list in message \(index)" }
                    .joined(separator: "\n")
            default:
                content = String(repeating: "Message \(index) is ordinary prose. ", count: 2 + index % 6)
            }
            return ChatMessage(
                id: "uneven-\(index)",
                role: index % 2 == 0 ? .user : .assistant,
                content: content,
                timestamp: "2026-01-01T00:00:00Z"
            )
        }
    }

    // MARK: - Tests

    func testOpensOnTheLatestMessage() throws {
        let mounted = try mount(Self.transcript(0..<120))
        XCTAssertGreaterThan(mounted.scrollView.contentSize.height, mounted.scrollView.bounds.height * 3)
        assertAtLatest(mounted, "a long chat opens on its latest message")
        XCTAssertTrue(mounted.scroller.isFollowingLatest)
    }

    func testNewMessagesAndStreamingStayOnTheLatestMessage() throws {
        let mounted = try mount(Self.transcript(0..<120))

        mounted.appState.messages.append(contentsOf: Self.transcript(120..<122))
        settle(mounted.host.view)
        assertAtLatest(mounted, "an appended reply is followed")

        for tick in 1...8 {
            mounted.appState.setStreamingTextForTesting(String(
                repeating: "Streaming line \(tick) grows the live bubble. ",
                count: tick * 3
            ))
            settle(mounted.host.view, seconds: 0.1)
            assertAtLatestWhileStreaming(mounted, "streaming growth tick \(tick) is followed")
        }
    }

    func testARowThatGrowsOnItsOwnIsLaidOutAndFollowedRightAfter() throws {
        // A row whose content grows by itself (a reply's text coming out, a
        // picture arriving) reports it from inside its cell's layout, after
        // the collection view's own pass. The transcript asks for the next
        // pass at once, on the main queue, so a block queued after the
        // report runs after that pass. The run loop is only polled, so it
        // drains the main queue before Core Animation's commit, the other
        // thing that would lay the rows out.
        let mounted = try mount(Self.transcript(0..<40))
        let collectionView = try XCTUnwrap(mounted.scrollView as? UICollectionView)
        let lastID = try XCTUnwrap(mounted.layout.rows.last?.id)
        let cell = try XCTUnwrap(
            collectionView.visibleCells.compactMap { $0 as? TranscriptCell }.first { $0.hostedRowID == lastID },
            "the latest row is on screen"
        )
        let hosting = try XCTUnwrap(cell.hosting)
        let root = hosting.rootView
        let before = try XCTUnwrap(mounted.layout.rowFrame(lastID))

        // The row's content grows by 120 pt, measured as its cell measures
        // it and reported as its geometry observer reports it.
        hosting.rootView = TranscriptCellRoot(
            rowID: root.rowID,
            content: AnyView(VStack(spacing: 0) {
                root.content
                Color.clear.frame(height: 120)
            }),
            rowEnvironment: root.rowEnvironment,
            appState: root.appState,
            resized: root.resized
        )
        let grown = hosting.sizeThatFits(in: CGSize(width: mounted.layout.itemWidth, height: .greatestFiniteMagnitude))
        root.resized(grown)

        final class Ran { var value = false }
        let checked = Ran()
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let height = mounted.layout.rowFrame(lastID).map { $0.maxY - $0.minY } ?? 0
                XCTAssertEqual(
                    height, before.maxY - before.minY + 120, accuracy: 1,
                    "the row is laid out at its new height right after its report"
                )
                let distance = self.maxOffset(collectionView) - collectionView.contentOffset.y
                XCTAssertLessThanOrEqual(abs(distance), 1, "and the reader is at its new end (distance \(distance))")
                checked.value = true
            }
        }
        let deadline = Date().addingTimeInterval(2)
        while !checked.value, Date() < deadline {
            _ = CFRunLoopRunInMode(.defaultMode, 0, true)
        }
        XCTAssertTrue(checked.value, "the block queued after the report ran")
    }

    func testTheBlankWatchFindsRowsOnScreenThatNoCellDraws() throws {
        // Issue 1942: a chat that showed its title and composer and none of
        // its rows. The watch finds nothing while the rows on screen are
        // drawn, and finds the rows, and why each cell draws nothing, once
        // none is.
        let mounted = try mount(Self.transcript(0..<40))
        let collectionView = try XCTUnwrap(mounted.scrollView as? TranscriptCollectionView)
        XCTAssertNil(TranscriptBlankWatch.finding(in: collectionView, layout: mounted.layout), "the rows on screen are drawn")

        let cells = collectionView.visibleCells.compactMap { $0 as? TranscriptCell }
        XCTAssertFalse(cells.isEmpty)
        for cell in cells { cell.hosting?.view.isHidden = true }
        defer { for cell in cells { cell.hosting?.view.isHidden = false } }
        let finding = try XCTUnwrap(TranscriptBlankWatch.finding(in: collectionView, layout: mounted.layout), "no row on screen is drawn")
        XCTAssertFalse(finding.rowsOnScreen.isEmpty)
        XCTAssertTrue(finding.cells.allSatisfy { $0.hasSuffix("view hidden") }, "\(finding.cells)")
        let lines = TranscriptBlankWatch.describe(finding, collectionView: collectionView, scroller: mounted.scroller)
        XCTAssertEqual(lines.count, 4)
        for line in lines {
            XCTAssertEqual(ChatViewportTrace.sanitized(line), line, "only the relay's characters: \(line)")
        }
    }

    func testTheBlankWatchLogsItsLayoutCheckBeforeItSavesTheTrace() throws {
        // The second blank check in a row logs what the transcript held and
        // whether a layout pass drew the rows, then saves: the saved trace
        // copies the recorder as it stands, so both must be in it. Drawn
        // again, the next check says so, once.
        let mounted = try mount(Self.transcript(0..<40))
        let collectionView = try XCTUnwrap(mounted.scrollView as? TranscriptCollectionView)
        let controller = try XCTUnwrap(collectionView.delegate as? TranscriptViewController)
        var blankLinesAtSave: [String]?
        var saves = 0
        func blankLines() -> [String] {
            ChatViewportTrace.shared.entries.map(\.text).filter { $0.hasPrefix("blank screen") }
        }
        let before = blankLines().count
        let watch = TranscriptBlankWatch(controller: controller) {
            saves += 1
            blankLinesAtSave = Array(blankLines().dropFirst(before))
        }

        let cells = collectionView.visibleCells.compactMap { $0 as? TranscriptCell }
        XCTAssertFalse(cells.isEmpty)
        for cell in cells { cell.hosting?.view.isHidden = true }
        watch.check()
        XCTAssertEqual(saves, 0, "one blank check isn't a blank screen")
        watch.check()
        for cell in cells { cell.hosting?.view.isHidden = false }

        XCTAssertEqual(saves, 1)
        let saved = try XCTUnwrap(blankLinesAtSave)
        XCTAssertEqual(saved.count, 5, "\(saved)")
        XCTAssertTrue(
            saved.last?.hasPrefix("blank screen after a layout pass: ") == true,
            "the layout check is in the saved trace: \(saved)"
        )
        // Whole, with the time a trace puts before each line.
        let time = String(format: "%.3f ", CFAbsoluteTimeGetCurrent())
        for line in saved {
            XCTAssertLessThanOrEqual(time.count + line.count, ChatViewportTrace.maxLineLength, line)
        }

        // Off screen, nothing is checked: the count starts over without
        // saying the rows were drawn, and a save takes two fresh checks.
        for cell in cells { cell.hosting?.view.isHidden = true }
        let frame = collectionView.frame
        collectionView.frame.size.height = 0
        watch.check()
        collectionView.frame = frame
        collectionView.layoutIfNeeded()
        let afterSkip = blankLines().count
        XCTAssertFalse(blankLines().dropFirst(before).contains { $0.hasPrefix("blank screen drawn again") }, "a skipped check isn't a recovery")
        let shown = collectionView.visibleCells.compactMap { $0 as? TranscriptCell }
        for cell in shown { cell.hosting?.view.isHidden = true }
        watch.check()
        XCTAssertEqual(saves, 1, "one fresh blank check isn't a blank screen")
        watch.check()
        XCTAssertEqual(saves, 2)
        for cell in shown + cells { cell.hosting?.view.isHidden = false }

        watch.check()
        XCTAssertEqual(blankLines().dropFirst(afterSkip).last, "blank screen drawn again after 2 checks")
        XCTAssertEqual(blankLines().dropFirst(before).filter { $0.hasPrefix("blank screen drawn again") }.count, 1)

        // Long row ids keep their tails, so four fit a line.
        XCTAssertEqual(TranscriptBlankWatch.shortID("0123456789abcdefghij"), "abcdefghij")
        let longRows = (0..<4).map { TranscriptRowFrame(id: "a-long-stored-row-id-\($0)-abcdefghij", minY: 12_345, maxY: 23_456) }
        let longLines = TranscriptBlankWatch.describe(
            .init(rowsOnScreen: longRows, cells: (0..<4).map { "abcdefghi\($0) view h 1234.5" }),
            collectionView: collectionView, scroller: mounted.scroller
        )
        for line in longLines.suffix(2) {
            XCTAssertLessThanOrEqual(time.count + line.count, ChatViewportTrace.maxLineLength, line)
            XCTAssertEqual(line.components(separatedBy: ", ").count, 4, line)
        }
    }

    func testARunningReplyOpenedAgainShowsWhatWasWrittenAtOnce() throws {
        // Opening a chat whose reply is still running seeds the live bubble
        // with everything written so far. It must not be typed out again:
        // only its newest characters fade in.
        let mounted = try mount(Self.transcript(0..<40))
        let transcriptOnly = mounted.scrollView.contentSize.height
        mounted.appState.setStreamingTextForTesting(String(
            repeating: "Everything the reply wrote before the chat was opened again. ",
            count: 50
        ))
        // The first sample is taken once the bubble is laid out well past a
        // first line (the reply is about 70 lines), however long a busy
        // simulator takes to get there. Typed out, it would only be a few
        // hundred points in and keep growing.
        let deadline = Date().addingTimeInterval(5)
        repeat {
            settle(mounted.host.view, seconds: 0.05)
        } while mounted.scrollView.contentSize.height <= transcriptOnly + 600 && Date() < deadline
        settle(mounted.host.view, seconds: 0.1)
        let shownAtOnce = mounted.scrollView.contentSize.height
        settle(mounted.host.view, seconds: 1.0)
        let shownLater = mounted.scrollView.contentSize.height
        XCTAssertLessThan(
            shownLater - shownAtOnce,
            80,
            "the written reply showed at once (\(shownAtOnce) then \(shownLater) pt)"
        )
        assertAtLatest(mounted, "the reopened reply is followed")
    }

    func testAReaderScrolledUpIsNotMovedByNewMessages() throws {
        let mounted = try mount(Self.transcript(0..<120))
        browse(mounted, to: mounted.scrollView.contentOffset.y - 1500)
        XCTAssertEqual(mounted.scroller.mode, .browsing)
        let topRow = try XCTUnwrap(mounted.scroller.topVisibleMessageID)
        let before = try XCTUnwrap(screenY(of: topRow, in: mounted))

        mounted.appState.messages.append(contentsOf: Self.transcript(120..<124))
        mounted.appState.setStreamingTextForTesting(String(repeating: "More streamed text. ", count: 40))
        settle(mounted.host.view)

        let after = try XCTUnwrap(screenY(of: topRow, in: mounted))
        XCTAssertEqual(after, before, accuracy: 1, "the row being read stays where it was")
        XCTAssertEqual(mounted.scroller.mode, .browsing)
    }

    func testLoadingEarlierMessagesKeepsTheReaderInPlace() throws {
        try loadEarlierMessages(stall: .none)
    }

    /// A busy main thread between the transcript landing and the layout
    /// that shows the prepended page.
    func testLoadingEarlierMessagesHoldsThroughAStallBeforeTheLayout() throws {
        try loadEarlierMessages(stall: .beforeLayout)
    }

    /// A busy main thread right after the scroller moves the reader past
    /// the page, before the page's rows measure.
    func testLoadingEarlierMessagesHoldsThroughAStallAfterTheLayout() throws {
        try loadEarlierMessages(stall: .afterLayout)
    }

    private enum Stall {
        case none
        case beforeLayout
        case afterLayout
    }

    private func loadEarlierMessages(
        stall: Stall,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let mounted = try mount(Self.transcript(40..<120))
        browse(mounted, to: mounted.scrollView.contentOffset.y - 1200)
        let topRow = try XCTUnwrap(mounted.scroller.topVisibleMessageID)
        let before = try XCTUnwrap(screenY(of: topRow, in: mounted))
        let recorder = ScrollRecorder(mounted.scrollView)

        var stalled = false
        var landed = false
        var stallSubscription: AnyCancellable?
        var stallObservation: NSKeyValueObservation?
        switch stall {
        case .none:
            break
        case .beforeLayout:
            // The scroller publishes its new rows as the transcript lands;
            // the collection view lays them out in a later pass.
            stallSubscription = mounted.scroller.objectWillChange.sink { _ in
                guard !stalled, landed else { return }
                stalled = true
                Thread.sleep(forTimeInterval: 1)
            }
        case .afterLayout:
            // The first jump of more than a page is the scroller moving the
            // reader down past the prepended page.
            let offsetBefore = mounted.scrollView.contentOffset.y
            let page = mounted.scrollView.bounds.height
            stallObservation = mounted.scrollView.observe(\.contentOffset, options: [.new]) { _, change in
                guard !stalled, let offset = change.newValue, offset.y > offsetBefore + page else { return }
                stalled = true
                Thread.sleep(forTimeInterval: 1)
            }
        }
        ChatViewportTrace.shared.reset()
        landed = true
        mounted.appState.messages = Self.transcript(0..<120)
        // The stall takes a second out of the settle; the rest still gets
        // the usual layout passes.
        settle(mounted.host.view, seconds: stall == .none ? 0.6 : 1.6)
        stallSubscription?.cancel()
        stallObservation?.invalidate()

        let trace = { "offsets:\n\(recorder.dump())\nscroller:\n\(ChatViewportTrace.shared.dump())" }
        XCTAssertEqual(
            stalled, stall != .none, "the main thread stalled where the test meant it to",
            file: file, line: line
        )
        let after = try XCTUnwrap(
            screenY(of: topRow, in: mounted),
            "the reader's row \(topRow) has no frame after the prepend\n\(trace())",
            file: file, line: line
        )
        XCTAssertEqual(
            after, before, accuracy: 2, "the prepend lands above without moving the reader\n\(trace())",
            file: file, line: line
        )
    }

    func testScrollingDoesNotReevaluateTheChat() throws {
        let mounted = try mount(Self.transcript(0..<120))
        let start = mounted.scrollView.contentOffset.y
        let bodiesBefore = TranscriptPerf.chatViewBodyEvaluations

        mounted.scroller.userDragBegan()
        for step in 1...20 {
            mounted.scrollView.contentOffset.y = start - CGFloat(step) * 90
            settle(mounted.host.view, seconds: 0.03)
        }
        mounted.scroller.userDragEnded()
        settle(mounted.host.view, seconds: 0.3)
        XCTAssertTrue(mounted.scroller.chrome.inputs.showsJumpToLatest)

        // Back down to the latest message, which follows again.
        mounted.scroller.userDragBegan()
        for step in (0..<20).reversed() {
            mounted.scrollView.contentOffset.y = step == 0
                ? maxOffset(mounted.scrollView)
                : start - CGFloat(step) * 90
            settle(mounted.host.view, seconds: 0.03)
        }
        mounted.scroller.userDragEnded()
        settle(mounted.host.view, seconds: 0.3)
        XCTAssertTrue(mounted.scroller.chrome.inputs.isFollowingLatest)
        XCTAssertFalse(mounted.scroller.chrome.inputs.showsJumpToLatest)

        // Leaving and returning to the latest message, and the jump button
        // coming and going, re-render only the button: a chat re-render
        // re-ran every row, a hitch at the start of each scroll.
        XCTAssertEqual(TranscriptPerf.chatViewBodyEvaluations - bodiesBefore, 0)
    }

    func testJumpToLatestReturnsToTheBottomAndFollowsAgain() throws {
        let mounted = try mount(Self.transcript(0..<120))
        // Within three viewports, so the jump animates and gets its final pin.
        browse(mounted, to: maxOffset(mounted.scrollView) - mounted.scrollView.bounds.height * 2)
        XCTAssertEqual(mounted.scroller.mode, .browsing)
        mounted.scroller.explicitLatestRequested(animated: true)
        XCTAssertTrue(mounted.scroller.latestAnimationInFlight, "a short jump animates")
        // The scroller pins once more when the animation has landed.
        settle(mounted.host.view, seconds: TranscriptScroller.latestAnimationDuration + 0.4)
        assertAtLatest(mounted, "the jump lands on the latest message")

        mounted.appState.messages.append(contentsOf: Self.transcript(120..<121))
        settle(mounted.host.view)
        assertAtLatest(mounted, "and following resumes")
    }

    /// Eric's report: send, leave the screen alone, and when the turn
    /// completes the transcript sits past its end. Completion removes the
    /// turn's partial rows and live rows and appends one settled reply, so
    /// the content shrinks under a pinned offset.
    func testTurnCompletionThatShrinksTheContentStaysOnTheLatestMessage() throws {
        let mounted = try mount(Self.uneven(0..<60))
        let recorder = ScrollRecorder(mounted.scrollView)
        let appState = mounted.appState

        appState.messages.append(ChatMessage(id: "turn-user", role: .user, content: "Do the thing.", timestamp: "2026-01-01T00:00:00Z"))
        settle(mounted.host.view, seconds: 0.2)
        for step in 0..<4 {
            appState.messages.append(ChatMessage(
                id: "turn-reasoning-\(step)",
                role: .reasoning,
                content: String(repeating: "Thinking about step \(step). ", count: 30),
                timestamp: "2026-01-01T00:00:00Z"
            ))
            appState.messages.append(ChatMessage(
                id: "turn-partial-\(step)",
                role: .partial,
                content: String(repeating: "Working on step \(step) of the task with plenty of detail. ", count: 12),
                timestamp: "2026-01-01T00:00:00Z"
            ))
            settle(mounted.host.view, seconds: 0.15)
        }
        appState.setStreamingTextForTesting(String(repeating: "The final answer streams in with several lines. ", count: 30))
        settle(mounted.host.view, seconds: 0.3)
        checkpoint("completion before", mounted, recorder)
        assertAtLatestWhileStreaming(mounted, "the live turn is followed")

        let mark = recorder.mark()
        // finalizeStreamingCompletion: partials out, one settled reply in,
        // live text cleared, all in one update.
        appState.messages.removeAll { $0.role == .partial }
        appState.messages.append(ChatMessage(
            id: "turn-final",
            role: .assistant,
            content: "Done.",
            timestamp: "2026-01-01T00:00:00Z"
        ))
        appState.setStreamingTextForTesting("")
        checkpoint("completion published", mounted, recorder)
        settle(mounted.host.view, seconds: 0.6)
        checkpoint("completion after", mounted, recorder)
        print("[ChatScrollHostedTests] completion trace:\n\(recorder.dump(since: mark))")
        assertAtLatest(mounted, "a completed turn leaves no empty space under it\n\(recorder.dump(since: mark))")
        XCTAssertTrue(mounted.scroller.isFollowingLatest)
    }

    /// Issue #3872: removing rows in bulk while following with a reply room
    /// armed shrank `contentSize` inside `layoutSubviews()`, where UIKit's
    /// `performWhileAnimatingAutomaticContentOffsetAdjustments:` started a
    /// `UIScrollViewScrollAnimation` toward the new bottom; the scroller's
    /// direct `contentOffset` pin then shifted that animation's endpoints by
    /// the shrink delta and drove the transcript several screens up into old
    /// history while still `.following`.
    func testBulkRowRemovalWhileFollowingWithReplyRoomStaysAtTheEndWithoutScrollAnimation() throws {
        UserDefaults.standard.set(true, forKey: ChatReplyStartPreference.key)
        let mounted = try mount(Self.uneven(0..<86))
        let appState = mounted.appState
        appState.messages.append(ChatMessage(
            id: "turn-user",
            role: .user,
            content: "Do the thing.",
            timestamp: "2026-01-01T00:00:00Z"
        ))
        settle(mounted.host.view, seconds: 0.8)
        appState.setStreamingTextForTesting("Working on it briefly...")
        settle(mounted.host.view, seconds: 0.3)
        XCTAssertTrue(mounted.scroller.isFollowingLatest)

        let recorder = ScrollRecorder(mounted.scrollView)
        ChatViewportTrace.shared.reset()
        let mark = recorder.mark()

        // Resync shape from the #3872 00:50 trace: trim 13 old rows from the
        // top, mutate 5, append settled replies and clear the live stream.
        var next = Array(appState.messages.dropFirst(13))
        for i in max(0, next.count - 5)..<next.count {
            let message = next[i]
            next[i] = ChatMessage(
                id: message.id,
                role: message.role,
                content: message.content + " [stored]",
                timestamp: message.timestamp
            )
        }
        next.append(ChatMessage(
            id: "stored-a",
            role: .assistant,
            content: String(repeating: "Final reply line. ", count: 15),
            timestamp: "2026-01-01T00:00:01Z"
        ))
        next.append(ChatMessage(
            id: "stored-b",
            role: .assistant,
            content: String(repeating: "Extra note. ", count: 10),
            timestamp: "2026-01-01T00:00:02Z"
        ))
        appState.messages = next
        appState.setStreamingTextForTesting("")

        // Real run loop only (no forced layout): any stray scroll animation
        // runs to completion here.
        turnRunLoop(seconds: 1.5)
        let unasked = recorder.offsetChanges(since: mark).filter { !$0.byScroller && $0.distance > 1 }
        let jumps = ChatViewportTrace.shared.entries.map(\.text).filter { $0.hasPrefix("jump ") }
        assertAtLatest(mounted, "bulk row removal with reply room stays at the end\n\(recorder.dump(since: mark))")
        XCTAssertTrue(mounted.scroller.isFollowingLatest)
        XCTAssertTrue(unasked.isEmpty, "UIKit must not write contentOffset during shrink:\n\(recorder.dump(since: mark))")
        XCTAssertTrue(jumps.isEmpty, "no unasked jump trace logged: \(jumps)")
    }

    /// Issue #3872: bulk row removal while following without a reply room
    /// shrinks `contentSize` during diffable snapshot application; UIKit must
    /// not clamp `contentOffset` behind the scroller's back and log a jump.
    func testBulkRowRemovalWhileFollowingHasNoUnaskedOffsetWrites() throws {
        let mounted = try mount(Self.uneven(0..<86))
        let recorder = ScrollRecorder(mounted.scrollView)
        let appState = mounted.appState
        ChatViewportTrace.shared.reset()
        let mark = recorder.mark()

        var next = Array(appState.messages.dropFirst(13))
        for i in max(0, next.count - 5)..<next.count {
            let message = next[i]
            next[i] = ChatMessage(
                id: message.id,
                role: message.role,
                content: message.content + " updated",
                timestamp: message.timestamp
            )
        }
        next.append(contentsOf: Self.uneven(86..<89))
        appState.messages = next

        turnRunLoop(seconds: 1.0)
        let unasked = recorder.offsetChanges(since: mark).filter { !$0.byScroller && $0.distance > 1 }
        let jumps = ChatViewportTrace.shared.entries.map(\.text).filter { $0.hasPrefix("jump ") }
        assertAtLatest(mounted, "bulk row removal stays at the end\n\(recorder.dump(since: mark))")
        XCTAssertTrue(mounted.scroller.isFollowingLatest)
        XCTAssertTrue(unasked.isEmpty, "UIKit must not clamp contentOffset during shrink:\n\(recorder.dump(since: mark))")
        XCTAssertTrue(jumps.isEmpty, "no unasked jump trace logged: \(jumps)")
    }

    /// #1436: with Long replies on, the user's message moves to the top of
    /// the viewport once it is sent, and its reply streams into the room
    /// under it: nothing moves while it grows, nor once it outgrows the
    /// screen, where the reader is left browsing, nor when the turn
    /// completes. Each appended step row first lays out at an estimate
    /// taller than its measured height, so the content can shrink under the
    /// stop while the reply still fits (#1256, #1313).
    func testAReplyStreamsUnderTheUsersMessageAtTheTopWithoutMoving() throws {
        UserDefaults.standard.set(true, forKey: ChatReplyStartPreference.key)
        let mounted = try mount(Self.uneven(0..<60))
        let recorder = ScrollRecorder(mounted.scrollView)
        let appState = mounted.appState

        appState.messages.append(ChatMessage(id: "turn-user", role: .user, content: "Do the thing.", timestamp: "2026-01-01T00:00:00Z"))
        // The room is laid out and the message moves up, animated.
        let landed = try landedOffset(of: "turn-user", in: mounted, recorder)
        checkpoint("landed", mounted, recorder)
        XCTAssertTrue(mounted.scroller.isFollowingLatest)

        let mark = recorder.mark()
        for step in 0..<4 {
            appState.messages.append(ChatMessage(
                id: "turn-partial-\(step)",
                role: .partial,
                content: String(repeating: "Working on step \(step) of the task with plenty of detail. ", count: 12),
                timestamp: "2026-01-01T00:00:00Z"
            ))
            settle(mounted.host.view, seconds: 0.15)
            XCTAssertEqual(
                mounted.scrollView.contentOffset.y,
                landed,
                accuracy: 1,
                "step \(step) streams in without moving the reader\n\(recorder.dump(since: mark))"
            )
        }
        let answer = String(repeating: "The final answer streams in with several lines. ", count: 30)
        appState.setStreamingTextForTesting(answer)
        settle(mounted.host.view, seconds: 0.3)
        checkpoint("hold", mounted, recorder)

        XCTAssertEqual(mounted.scrollView.contentOffset.y, landed, accuracy: 1, "the answer doesn't move the reader\n\(recorder.dump(since: mark))")
        XCTAssertEqual(mounted.scroller.mode, .browsing, "the reader is left browsing at the stop")
        XCTAssertGreaterThan(maxOffset(mounted.scrollView) - mounted.scrollView.contentOffset.y, 40, "the reply runs on below")

        let completionMark = recorder.mark()
        appState.messages.removeAll { $0.role == .partial }
        appState.messages.append(ChatMessage(id: "turn-final", role: .assistant, content: answer, timestamp: "2026-01-01T00:00:00Z"))
        appState.setStreamingTextForTesting("")
        settle(mounted.host.view, seconds: 0.6)
        checkpoint("hold after completion", mounted, recorder)
        XCTAssertEqual(mounted.scrollView.contentOffset.y, landed, accuracy: 1, "completion leaves the reader at the stop\n\(recorder.dump(since: completionMark))")
        XCTAssertEqual(mounted.scroller.mode, .browsing)
    }

    private func collectionCell(_ id: String, in mounted: Mounted) -> TranscriptCell? {
        (mounted.scrollView as? UICollectionView)?.visibleCells.compactMap { $0 as? TranscriptCell }.first { $0.hostedRowID == id }
    }

    /// A message sent from here comes out of the composer (SentBubbleDrip):
    /// its row waits while its bubble comes, and the chat's own move is the
    /// one any other message gets (#3962). A queued message whose turn starts
    /// moves the chat too, and doesn't come out of the composer.
    func testASentMessageLeavesTheComposerAndTheChatMovesTheSame() throws {
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled, "the row only fades in")
        UserDefaults.standard.set(true, forKey: ChatReplyStartPreference.key)
        let mounted = try mount(Self.uneven(0..<60), inScene: true)
        let appState = mounted.appState
        let controller = try XCTUnwrap(mounted.scrollView.delegate as? TranscriptViewController)
        let gap = mounted.scrollView.adjustedContentInset.top + TranscriptScroller.replyStartTopGap

        /// Whether the row waited for its bubble, and the most the
        /// offset ever went back up by.
        func land(_ id: String, sentHere: Bool) -> (slid: Bool, back: CGFloat) {
            appState.messages.append(ChatMessage(id: id, role: .user, content: "Do the thing.", timestamp: "2026-01-01T00:00:00Z"))
            appState.requestChatScrollToLatest(leavingComposer: sentHere ? id : nil)
            var slid = false
            var back: CGFloat = 0
            var furthest = mounted.scrollView.contentOffset.y
            for _ in 0..<50 {
                settle(mounted.host.view, seconds: 0.02)
                let cell = (mounted.scrollView as? UICollectionView)?.visibleCells
                    .compactMap { $0 as? TranscriptCell }.first { $0.hostedRowID == id }
                if cell?.layer.animation(forKey: SentBubbleFlight.awayKey) != nil { slid = true }
                back = max(back, furthest - mounted.scrollView.contentOffset.y)
                furthest = max(furthest, mounted.scrollView.contentOffset.y)
            }
            return (slid, back)
        }

        let other = land("local-queued-1", sentHere: false)
        XCTAssertFalse(other.slid, "a queued message doesn't come out of the composer as its turn starts")
        XCTAssertEqual(try XCTUnwrap(screenY(of: "local-queued-1", in: mounted)), gap, accuracy: 2)
        appState.messages.append(ChatMessage(id: "reply", role: .assistant, content: "Done.", timestamp: "2026-01-01T00:00:00Z"))
        settle(mounted.host.view)

        let sent = land("local-1", sentHere: true)
        XCTAssertTrue(sent.slid, "the sent message comes out of the composer")
        XCTAssertEqual(sent.back, other.back, accuracy: 1, "the chat moves as it does without the drip")
        XCTAssertEqual(try XCTUnwrap(screenY(of: "local-1", in: mounted)), gap, accuracy: 2, "and lands where it does without it")
        XCTAssertTrue(mounted.scroller.isFollowingLatest)
        settle(mounted.host.view, seconds: 0.5)
        XCTAssertFalse(controller.dripPlayer.isPlaying, "nothing is left of the thread")
        let landed = collectionCell("local-1", in: mounted)
        XCTAssertNotNil(landed)
        XCTAssertNil(landed?.layer.animation(forKey: SentBubbleFlight.awayKey), "the message itself shows")
    }

    /// The composer's own Send, with the keyboard up: the bubble rides on
    /// the composer as the keyboard goes, and its row isn't seen meanwhile
    /// (it flashed in place first: Eric on Gridania, 2026-12-24).
    func testTheComposersSendCarriesItsBubble() throws {
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled, "the row only fades in")
        UserDefaults.standard.set(true, forKey: ChatReplyStartPreference.key)
        let mounted = try mount(Self.uneven(0..<24), composerRests: true, inScene: true, sends: true)
        let controller = try XCTUnwrap(mounted.scrollView.delegate as? TranscriptViewController)
        let field = try XCTUnwrap(Self.find(ReturnKeyTextView.self, in: mounted.host.view))
        // The keyboard and the haptics once before: their first time in a
        // new process holds the main thread for seconds.
        field.becomeFirstResponder()
        settle(mounted.host.view, seconds: 1)
        Haptics.medium()
        self.window?.endEditing(true)
        settle(mounted.host.view, seconds: 1)
        let typing = try XCTUnwrap(Self.find(ReturnKeyTextView.self, in: mounted.host.view))
        typing.becomeFirstResponder()
        typing.insertText("Yeah, let's do that")
        settle(mounted.host.view, seconds: 1)
        let origin = try XCTUnwrap(controller.sentDrip?.origin)
        var rode = false
        var rowID: String?
        // Noted, and asserted at the end: a failure in here holds the main
        // thread for seconds, and the bubble with it.
        var seenTwice: String?
        Self.withoutConsoleLog {
            typing.commandReturnKeyCommandPressed()
            let start = Date()
            while Date().timeIntervalSince(start) < 10, rowID == nil || controller.dripPlayer.isPlaying || !rode {
                settle(mounted.host.view, seconds: 0.016)
                rowID = mounted.appState.messages.last { $0.role == .user && SentBubbleMark.isLocal($0.id) }?.id
                guard let rowID, controller.dripPlayer.isPlaying else { continue }
                rode = true
                if seenTwice == nil, let cell = collectionCell(rowID, in: mounted) {
                    seenTwice = Self.seenTwice(cell, pictureOn: origin, in: mounted.host.view)
                }
            }
        }
        XCTAssertNil(seenTwice, "the row isn't seen twice")
        XCTAssertTrue(rode, "the sent message comes out of the composer")
        XCTAssertNotNil(collectionCell(try XCTUnwrap(rowID), in: mounted), "the message itself shows")
        try assertNothingIsLeftOfTheDrip(in: mounted)
    }

    /// Runs `body` with the system's log not copied to the console. Under a
    /// test runner each line is written there by the thread that logs it, and
    /// the keyboard, made anew after a send, writes hundreds: with the console
    /// behind, that held the main thread for up to 11 seconds. An app that's
    /// installed has no such console. A hold of the app's own still counts.
    private static func withoutConsoleLog(_ body: () -> Void) {
        fflush(nil)
        let console = dup(STDERR_FILENO)
        let nowhere = open("/dev/null", O_WRONLY)
        if console >= 0, nowhere >= 0 { dup2(nowhere, STDERR_FILENO) }
        defer {
            fflush(nil)
            if console >= 0 { dup2(console, STDERR_FILENO); close(console) }
            if nowhere >= 0 { close(nowhere) }
        }
        body()
    }

    /// Where a sent message shows both in its row and as the picture on its
    /// way there; nil while it's seen once. The row waits unseen until the
    /// picture has landed, and from then on the picture covers it exactly:
    /// its fade in can be over some frames before the picture goes.
    private static func seenTwice(_ cell: UIView, pictureOn origin: UIView, in view: UIView) -> String? {
        let fade = cell.layer.animation(forKey: SentBubbleFlight.awayKey) as? CABasicAnimation
        if let shows = fade?.toValue as? NSNumber, shows.doubleValue == 0 { return nil }
        guard let picture = find(UIImageView.self, in: origin) else { return "the row shows, and its picture isn't there to cover it" }
        guard let mark = SentBubbleMark.find(in: cell) else { return "the row shows without its bubble" }
        let row = SentBubbleFlight.shown(mark, in: view)
        let onIt = SentBubbleFlight.shown(picture, in: view)
        let apart = max(abs(row.minX - onIt.minX), abs(row.minY - onIt.minY), abs(row.maxX - onIt.maxX), abs(row.maxY - onIt.maxY))
        return apart <= 2 ? nil : "the row shows at \(row), its picture at \(onIt)"
    }

    /// iOS can stop drawing frames while a bubble is on its way: the message
    /// still shows, once, a moment later, and at once when the app is left.
    func testAMessageWhoseFramesStopStillLands() throws {
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled, "the row only fades in")
        UserDefaults.standard.set(true, forKey: ChatReplyStartPreference.key)
        let mounted = try mount(Self.uneven(0..<24), inScene: true)
        let player = try XCTUnwrap(mounted.scrollView.delegate as? TranscriptViewController).dripPlayer

        func sendAndFreeze(_ id: String) throws {
            mounted.appState.messages.append(ChatMessage(id: id, role: .user, content: "Do the thing.", timestamp: "2026-01-01T00:00:00Z"))
            mounted.appState.requestChatScrollToLatest(leavingComposer: id)
            for _ in 0..<100 where !player.isPlaying { settle(mounted.host.view, seconds: 0.01) }
            try XCTUnwrap(player.link, "the message is on its way").isPaused = true
            settle(mounted.host.view, seconds: 0.3)
            XCTAssertTrue(player.isPlaying)
        }
        func assertLanded(_ id: String, line: UInt = #line) {
            XCTAssertFalse(player.isPlaying, line: line)
            XCTAssertNil(player.link, line: line)
            let cell = collectionCell(id, in: mounted)
            XCTAssertNotNil(cell, line: line)
            XCTAssertNil(cell?.layer.animation(forKey: SentBubbleFlight.awayKey), "the message itself shows", line: line)
        }

        try sendAndFreeze("local-1")
        settle(mounted.host.view, seconds: SentBubbleFlight.longest + 0.3)
        assertLanded("local-1")

        try sendAndFreeze("local-2")
        NotificationCenter.default.post(name: UIScene.willDeactivateNotification, object: window?.windowScene)
        assertLanded("local-2")
    }

    /// Photos nothing has decoded yet, as large as a phone takes them.
    private func coldPhotos(_ count: Int) throws -> [Attachment] {
        try (0..<count).map { index in
            let size = index % 2 == 0 ? CGSize(width: 3024, height: 4032) : CGSize(width: 4032, height: 3024)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let data = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.7) { context in
                for stripe in 0..<24 {
                    UIColor(hue: CGFloat((stripe + index * 5) % 24) / 24, saturation: 0.7, brightness: 0.9, alpha: 1).setFill()
                    context.fill(CGRect(x: 0, y: size.height * CGFloat(stripe) / 24, width: size.width, height: size.height / 24 + 1))
                }
            }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("drip-\(UUID().uuidString).jpg")
            try data.write(to: url)
            addTeardownBlock { try? FileManager.default.removeItem(at: url) }
            return Attachment(
                id: UUID().uuidString, name: "photo-\(index).jpg", uri: url.absoluteString, mimeType: "image/jpeg", kind: .image
            )
        }
    }

    /// Sends a message, and draws its bubble's first frame with the
    /// transcript scrolled `by` and not laid out since, as a frame can find
    /// it: that frame then runs the transcript's pass,
    /// whose cells for the rows coming in go through the player.
    private func drawFirstFrame(photos: Int, scrolledBy distance: CGFloat) throws -> Mounted {
        UserDefaults.standard.set(true, forKey: ChatReplyStartPreference.key)
        let mounted = try mount(Self.uneven(0..<60), inScene: true)
        let collectionView = try XCTUnwrap(mounted.scrollView as? UICollectionView)
        // Rows made ready ahead would come in without asking for a cell.
        collectionView.isPrefetchingEnabled = false
        let controller = try XCTUnwrap(collectionView.delegate as? TranscriptViewController)
        let player = controller.dripPlayer
        let files = try coldPhotos(photos)
        mounted.appState.messages.append(ChatMessage(
            id: "local-1", role: .user, content: "Do the thing.", timestamp: "2026-01-01T00:00:00Z",
            attachments: files.isEmpty ? nil : files
        ))
        mounted.appState.requestChatScrollToLatest()
        settle(mounted.host.view)
        func rows() -> Set<String> { Set(collectionView.visibleCells.compactMap { ($0 as? TranscriptCell)?.hostedRowID }) }
        let before = rows()
        XCTAssertTrue(before.contains("local-1"))

        // From here to the end nothing else gets a turn of the run loop. The
        // scroller leaves the offset where it's put.
        mounted.scroller.userDragBegan()
        try XCTUnwrap(controller.sentDrip).sent(row: "local-1")
        let link = try XCTUnwrap(player.link, "the message is on its way")
        collectionView.contentOffset.y += distance
        XCTAssertEqual(rows(), before, "the pass still waits")
        player.perform(NSSelectorFromString("draw:"), with: link)
        XCTAssertFalse(rows().isSubset(of: before), "the frame ran it, and other rows came in")
        mounted.scroller.userDragEnded()
        return mounted
    }

    private func assertNothingIsLeftOfTheDrip(in mounted: Mounted, line: UInt = #line) throws {
        let controller = try XCTUnwrap(mounted.scrollView.delegate as? TranscriptViewController)
        XCTAssertFalse(controller.dripPlayer.isPlaying, line: line)
        XCTAssertNil(controller.dripPlayer.link, line: line)
        XCTAssertEqual(try XCTUnwrap(controller.sentDrip?.origin, line: line).subviews.count, 0, "no picture stays on the composer", line: line)
        for case let cell as TranscriptCell in (mounted.scrollView as? UICollectionView)?.visibleCells ?? [] {
            XCTAssertNil(cell.layer.animation(forKey: SentBubbleFlight.awayKey), "every row shows", line: line)
        }
    }

    /// Conduit 2.8.0 closed as a message was sent: its bubble's picture ran
    /// the transcript's pass, which came back to the player for a cell while
    /// it was going through its flights (issue 5467).
    func testAPhotosBubblePictureCanLayOutTheTranscript() throws {
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled, "the row only fades in")
        let mounted = try drawFirstFrame(photos: 1, scrolledBy: -400)
        settle(mounted.host.view, seconds: SentBubbleFlight.longest + 0.3)
        try assertNothingIsLeftOfTheDrip(in: mounted)
    }

    func testThreePhotosBubblePictureCanLayOutTheTranscript() throws {
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled, "the row only fades in")
        let mounted = try drawFirstFrame(photos: 3, scrolledBy: -400)
        settle(mounted.host.view, seconds: SentBubbleFlight.longest + 0.3)
        try assertNothingIsLeftOfTheDrip(in: mounted)
    }

    /// Words alone, and the pass takes the message's own cell for another
    /// row: the message ends there and then, and its picture doesn't stay on
    /// the composer.
    func testASentBubbleWhoseOwnCellGoesInItsPictureEnds() throws {
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled, "the row only fades in")
        let mounted = try drawFirstFrame(photos: 0, scrolledBy: -3000)
        // Now, not after `longest`: that shows the message whatever happened.
        try assertNothingIsLeftOfTheDrip(in: mounted)
    }

    /// Three photos through the composer's own Send, the run loop alone
    /// driving layout and frames as in the app: they go up once each, the
    /// message is sent once and shows once.
    func testThreePhotosSentFromTheComposerGoOnce() throws {
        try sendFromTheComposer(photos: 3)
    }

    func testOnePhotoSentFromTheComposerGoesOnce() throws {
        try sendFromTheComposer(photos: 1)
    }

    private func sendFromTheComposer(photos: Int) throws {
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled, "the row only fades in")
        UserDefaults.standard.set(true, forKey: ChatReplyStartPreference.key)
        final class Sent {
            var uploads: [String] = []
            var prompts = 0
        }
        let sent = Sent()
        let files = try coldPhotos(photos)
        let mounted = try mount(
            Self.uneven(0..<24), composerRests: true, inScene: true, sends: true,
            draft: ComposerDraft(text: "What are these?", attachments: files)
        ) { operations in
            operations.uploadAttachment = { _, _, file in
                sent.uploads.append(file.id)
                return nil
            }
            operations.sendPrompt = { _, _, _ in
                sent.prompts += 1
                return .accepted
            }
        }
        let appState = mounted.appState
        let controller = try XCTUnwrap(mounted.scrollView.delegate as? TranscriptViewController)
        func turn(until done: () -> Bool, seconds: TimeInterval) -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while !done(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.004)) }
            return done()
        }
        let field = try XCTUnwrap(Self.find(ReturnKeyTextView.self, in: mounted.host.view))
        field.becomeFirstResponder()
        XCTAssertTrue(turn(until: { field.text == "What are these?" }, seconds: 20), "the draft is in the composer")
        _ = turn(until: { false }, seconds: 1)
        field.commandReturnKeyCommandPressed()

        var rode = false
        XCTAssertTrue(turn(until: {
            if controller.dripPlayer.isPlaying { rode = true }
            return sent.prompts > 0 && rode && !controller.dripPlayer.isPlaying
        }, seconds: 20), "sent, and the bubble landed")
        _ = turn(until: { false }, seconds: 1)
        XCTAssertEqual(sent.uploads, files.map(\.id), "each photo goes up once")
        XCTAssertEqual(sent.prompts, 1, "the message is sent once")
        let rows = appState.messages.filter { $0.role == .user && SentBubbleMark.isLocal($0.id) }
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.attachments?.count, photos)
        try assertNothingIsLeftOfTheDrip(in: mounted)
    }

    /// A short reply ends well above the composer, in the room under the
    /// message, and the turn completing doesn't move it either.
    func testAShortReplyStaysInTheRoomUnderTheUsersMessage() throws {
        UserDefaults.standard.set(true, forKey: ChatReplyStartPreference.key)
        let mounted = try mount(Self.uneven(0..<60))
        let recorder = ScrollRecorder(mounted.scrollView)
        let appState = mounted.appState

        appState.messages.append(ChatMessage(id: "turn-user", role: .user, content: "Say hi.", timestamp: "2026-01-01T00:00:00Z"))
        let landed = try landedOffset(of: "turn-user", in: mounted, recorder)
        let mark = recorder.mark()
        appState.setStreamingTextForTesting("Hi there.")
        settle(mounted.host.view, seconds: 0.3)
        appState.messages.append(ChatMessage(id: "turn-final", role: .assistant, content: "Hi there.", timestamp: "2026-01-01T00:00:00Z"))
        appState.setStreamingTextForTesting("")
        settle(mounted.host.view, seconds: 0.6)
        checkpoint("short reply done", mounted, recorder)
        XCTAssertEqual(mounted.scrollView.contentOffset.y, landed, accuracy: 1, "nothing moved\n\(recorder.dump(since: mark))")
        XCTAssertTrue(mounted.scroller.isFollowingLatest)
        assertAtLatest(mounted, "the room is still there, so no empty space past the bottom")
    }

    /// A finished run of steps shows as one collapsed line. Its other
    /// steps draw nothing, so they must not add the transcript's row
    /// spacing each: the reply sits one spacing below the line, not seven.
    func testACollapsedRunOfStepsSitsOneRowSpacingAboveTheReply() throws {
        let steps = (0..<7).map { index in
            ChatMessage(
                id: "step-\(index)",
                role: .tool,
                content: "",
                timestamp: "2026-01-01T00:00:0\(index)Z",
                tool: ToolActivity(id: "step-\(index)", name: "web_search", input: #"{"query": "q\#(index)"}"#, output: "ok", status: .complete)
            )
        }
        let messages = [ChatMessage(id: "ask", role: .user, content: "Look it up.", timestamp: "2026-01-01T00:00:00Z")]
            + steps
            + [ChatMessage(id: "reply", role: .assistant, content: "Here it is.", timestamp: "2026-01-01T00:00:09Z")]
        let mounted = try mount(messages)
        settle(mounted.host.view, seconds: 0.4)

        let header = try XCTUnwrap(mounted.layout.rowFrame("step-0"), "the run's line is laid out")
        let reply = try XCTUnwrap(mounted.layout.rowFrame("reply"), "the reply is laid out")
        XCTAssertGreaterThan(header.maxY - header.minY, 1, "the run shows as one line")
        XCTAssertEqual(
            reply.minY - header.maxY,
            ChatStepStyle.transcriptRowSpacing,
            accuracy: 1,
            "one row spacing between the collapsed run and the reply"
        )
    }

    /// Eric's report: opening a Thinking or tool row at the bottom of the
    /// chat jumped far down. A row growing in place (as an opening one does)
    /// after the reader taps it keeps its top where it was.
    func testOpeningARowAtTheBottomKeepsItsTopStill() throws {
        let mounted = try mount(Self.uneven(0..<60))
        let recorder = ScrollRecorder(mounted.scrollView)
        assertAtLatest(mounted, "opens on the latest message")
        let lastID = "uneven-59"
        let before = try XCTUnwrap(screenY(of: lastID, in: mounted))

        let mark = recorder.mark()
        mounted.scroller.userWillToggleRow()
        mounted.appState.messages[59] = ChatMessage(
            id: lastID,
            role: .assistant,
            content: String(repeating: "What the opened row reveals, line after line. ", count: 120),
            timestamp: "2026-01-01T00:00:00Z"
        )
        // Past the settle check, which must leave a reader this far from
        // the bottom where they are.
        settle(mounted.host.view, seconds: TranscriptScroller.disclosureSettleDelay + 0.4)
        checkpoint("opened", mounted, recorder)

        let after = try XCTUnwrap(screenY(of: lastID, in: mounted))
        XCTAssertEqual(after, before, accuracy: 1, "the tapped row stays put\n\(recorder.dump(since: mark))")
        XCTAssertEqual(mounted.scroller.mode, .browsing)
        XCTAssertTrue(mounted.scroller.showsJumpToLatest)
    }

    /// Eric's report (build 246): a Thinking row opened in place drew over
    /// the rows under it, and closing it left its open height empty, until a
    /// scroll or another visit laid the chat out again. A row opened and
    /// closed by its own state (no new rows, no forced layout, only the run
    /// loop turning as on a phone) takes its new height in its cell, and the
    /// row under it follows.
    func testARowOpenedAndClosedInPlaceTakesItsHeightAndMovesTheRowsUnder() throws {
        let mounted = try mount(Self.transcript(0..<40))
        let collectionView = try XCTUnwrap(mounted.scrollView as? UICollectionView)
        // A row in the middle of the screen, with one under it on screen.
        let cells = collectionView.visibleCells.compactMap { $0 as? TranscriptCell }.sorted { $0.frame.minY < $1.frame.minY }
        XCTAssertGreaterThanOrEqual(cells.count, 3)
        let cell = cells[cells.count / 2]
        let id = try XCTUnwrap(cell.hostedRowID)
        let hosting = try XCTUnwrap(cell.hosting)
        let root = hosting.rootView
        let model = OpeningRowState()
        hosting.rootView = TranscriptCellRoot(
            rowID: root.rowID,
            content: AnyView(OpeningRow(model: model, content: root.content)),
            rowEnvironment: root.rowEnvironment,
            appState: root.appState,
            resized: root.resized
        )
        turnRunLoop(seconds: 0.6)

        func frames() -> (cell: CGRect, below: CGRect?) {
            let visible = collectionView.visibleCells.compactMap { $0 as? TranscriptCell }
            let mine = visible.first { $0.hostedRowID == id }?.frame ?? .null
            let below = visible.filter { $0.frame.minY > mine.minY }.min { $0.frame.minY < $1.frame.minY }?.frame
            return (mine, below)
        }
        let closed = frames()

        model.toggle(true)
        turnRunLoop(seconds: 1.0)
        let opened = frames()
        XCTAssertEqual(opened.cell.height, closed.cell.height + OpeningRow.openHeight, accuracy: 1, "the opened row's cell takes its height")
        XCTAssertEqual(opened.below?.minY ?? 0, opened.cell.maxY, accuracy: 1, "the row under it moves down")

        model.toggle(false)
        turnRunLoop(seconds: 1.0)
        let shut = frames()
        XCTAssertEqual(shut.cell.height, closed.cell.height, accuracy: 1, "the closed row's cell gives its height back")
        XCTAssertEqual(shut.below?.minY ?? 0, shut.cell.maxY, accuracy: 1, "the row under it moves back up")
    }

    /// The run loop turning as on a phone: no layout forced.
    private func turnRunLoop(seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
    }

    /// A tester's report: at the bottom of a chat, a band of empty space
    /// (~126 pt) sat between the last reply and the composer. The composer
    /// is a bar the transcript insets for, so the latest row ends one row
    /// spacing (and the stack's old 1 pt) above it, with the resting V2
    /// composer and the stacked one alike.
    func testTheLatestReplyEndsJustAboveTheRestingComposer() throws {
        try assertLatestReplyEndsJustAboveTheComposer(composerRests: true)
    }

    func testTheLatestReplyEndsJustAboveTheStackedComposer() throws {
        try assertLatestReplyEndsJustAboveTheComposer(composerRests: false)
    }

    private func assertLatestReplyEndsJustAboveTheComposer(composerRests: Bool) throws {
        let count = 40
        let mounted = try mount(Self.transcript(0..<count), composerRests: composerRests)
        // Scrolled to the very bottom, whoever placed the offset: this
        // measures the layout under the latest row, not the follow logic.
        let view = mounted.scrollView
        for _ in 0..<3 {
            view.contentOffset.y = maxOffset(view)
            settle(mounted.host.view, seconds: 0.3)
        }
        XCTAssertEqual(view.contentOffset.y, maxOffset(view), accuracy: 1, "still at the very bottom when measured")

        let last = try XCTUnwrap(mounted.layout.rowFrame("hosted-\(count - 1)"), "the latest row is laid out")
        let rowBottom = last.maxY - view.contentOffset.y
        let composerTop = view.bounds.height - view.adjustedContentInset.bottom
        if composerRests {
            XCTAssertGreaterThan(view.adjustedContentInset.bottom, 40, "the transcript insets for the resting composer")
        } else {
            XCTAssertLessThanOrEqual(view.adjustedContentInset.bottom, 1, "the stacked composer sits below the transcript")
        }
        XCTAssertLessThan(composerTop - rowBottom, 30, "no band of empty space above the composer")
        XCTAssertEqual(
            composerTop - rowBottom,
            ChatStepStyle.transcriptRowSpacing,
            accuracy: 2,
            "one row spacing between the latest reply and the composer"
        )
    }

    /// Issue #302: the transcript bounced on its own until touched. With no
    /// input and nothing new arriving, the offset must not move at all.
    func testAnIdleTranscriptHoldsStill() throws {
        let mounted = try mount(Self.uneven(0..<90))
        let recorder = ScrollRecorder(mounted.scrollView)
        mounted.appState.messages.append(contentsOf: Self.uneven(90..<93))
        mounted.appState.setStreamingTextForTesting(String(repeating: "Streaming with ```code``` and *emphasis*. ", count: 20))
        settle(mounted.host.view)
        mounted.appState.setStreamingTextForTesting("")
        mounted.appState.messages.append(contentsOf: Self.uneven(93..<94))
        settle(mounted.host.view)
        assertAtLatest(mounted, "following after the burst\n\(recorder.dump())")

        checkpoint("idle before", mounted, recorder)
        let mark = recorder.mark()
        // Layout passes keep running, as frames do on a device; nothing new
        // arrives and nothing touches the screen.
        settle(mounted.host.view, seconds: 1.5)
        checkpoint("idle after", mounted, recorder)
        // A sub-point settle is not a bounce; #302 moved 100-250 pt.
        let moves = recorder.offsetChanges(since: mark).filter { $0.distance > 1 }
        print("[ChatScrollHostedTests] idle trace:\n\(recorder.dump())")
        XCTAssertTrue(moves.isEmpty, "the transcript moved on its own:\n\(recorder.dump(since: mark))")
    }

    /// A row draws in a hosting controller of its own and inherits nothing
    /// from the chat: a change to the chat's text size reaches the rows
    /// already drawn (TranscriptView's update, TranscriptCell's
    /// updateEnvironment), so they draw, and measure, at the new size.
    func testAChangeToTheChatsTextSizeReachesTheRowsDrawn() throws {
        let messages = Self.transcript(0..<12)
        let mounted = try mount(messages)
        let collectionView = try XCTUnwrap(mounted.scrollView as? UICollectionView)
        let id = try XCTUnwrap(messages.last?.id)
        let before = try XCTUnwrap(mounted.layout.rowFrame(id))

        mounted.setTextSize(.largest)
        settle(mounted.host.view)

        // Its frame is what its cell measures now, not the guess every row
        // starts on at a new text size, which doesn't read the size.
        let index = try XCTUnwrap(mounted.layout.rows.firstIndex { $0.id == id })
        let cell = try XCTUnwrap(collectionView.cellForItem(at: IndexPath(item: index, section: 0)) as? TranscriptCell)
        let hosting = try XCTUnwrap(cell.hosting)
        let measured = hosting.sizeThatFits(in: CGSize(width: cell.bounds.width, height: .greatestFiniteMagnitude)).height
        let after = try XCTUnwrap(mounted.layout.rowFrame(id))
        XCTAssertEqual(
            after.maxY - after.minY + TranscriptLayout.rowGap,
            measured,
            accuracy: 1,
            "the latest row's frame must be its cell's measurement"
        )
        XCTAssertGreaterThan(
            after.maxY - after.minY,
            before.maxY - before.minY + 4,
            "the latest row, drawn before the change, must draw at the larger text"
        )
    }

    /// A row's sheet presents from the row's own hosting controller, so a
    /// cell given to another row while one is up keeps that controller
    /// aside, still in the transcript and the window, until it closes.
    func testACellGivenToAnotherRowWhileASheetIsUpKeepsTheRowUntilItCloses() throws {
        let mounted = try mount(Self.transcript(0..<120))
        let collectionView = try XCTUnwrap(mounted.scrollView as? UICollectionView)
        let controller = try XCTUnwrap(collectionView.delegate as? TranscriptViewController)
        // Every row's controller so far, the cells waiting for reuse included.
        let rows = controller.children.compactMap { $0 as? UIHostingController<TranscriptCellRoot> }
        let presenting = try XCTUnwrap(
            collectionView.visibleCells.compactMap { ($0 as? TranscriptCell)?.hosting }.first,
            "a row is on screen"
        )
        let sheet = UIViewController()
        presenting.present(sheet, animated: false)
        XCTAssertTrue(
            PerformanceFixtureWait.eventually { sheet.view.window != nil && controller.presentedViewController === sheet },
            "the row presents its sheet"
        )

        // The cells are given to the first rows.
        browse(mounted, to: -collectionView.adjustedContentInset.top)
        let parked = rows.filter { $0.view.superview?.superview?.superview as? TranscriptCell == nil }
        XCTAssertFalse(parked.isEmpty, "cells were given to other rows while the sheet was up")
        for hosting in parked {
            XCTAssertTrue(hosting.parent === controller, "a row's controller stays in the transcript while the sheet is up")
            XCTAssertNotNil(hosting.view.window, "and in the window")
        }
        for case let cell as TranscriptCell in collectionView.visibleCells {
            XCTAssertTrue(cell.hosting?.parent === controller, "the rows given the cells draw in controllers of their own")
        }
        XCTAssertTrue(presenting.parent === controller)
        XCTAssertNotNil(sheet.view.window, "the sheet stays up")

        sheet.dismiss(animated: false)
        XCTAssertTrue(
            PerformanceFixtureWait.eventually(pumpingLayoutOf: collectionView) { parked.allSatisfy { $0.parent == nil } },
            "the controllers kept aside go once the sheet closes"
        )
        XCTAssertTrue(parked.allSatisfy { $0.view.superview == nil })
    }

    // MARK: - Group rooms

    /// A room event: the user's message, or Research Buddy's.
    private static func roomEvent(seq: Int, eventID: String, fromMember: Bool, text: String) -> GroupEvent {
        GroupEvent(
            roomID: "room-1",
            seq: seq,
            eventID: eventID,
            kind: fromMember ? "message.member" : "message.user",
            actor: fromMember
                ? GroupActor(kind: "member", id: "researcher", profile: "researcher",
                             displayName: "Research Buddy", connectionID: nil)
                : GroupActor(kind: "user", id: "human", profile: nil, displayName: nil, connectionID: nil),
            authorityEpoch: nil,
            payload: ["text": .string(text), "thread_id": .string("main")],
            createdAt: Double(seq)
        )
    }

    /// The gateway's log, the id the send went out under, and the send held
    /// until the test lets it land.
    private final class RoomGateway {
        var events: [GroupEvent] = []
        var sentEventID: String?
        var release: CheckedContinuation<Void, Never>?

        func land() {
            release?.resume()
            release = nil
        }
    }

    /// A room of twelve messages on GroupChatView, open and settled.
    /// `inScene` as in `mount`.
    private func mountRoom(
        inScene: Bool = false, composerRests: Bool = false,
        sizeCategory: ContentSizeCategory = DormancyHarnessEnvironment.pinnedSizeCategory
    ) throws -> (mounted: Mounted, gateway: RoomGateway) {
        let suiteName = "chat-scroll-hosted-room"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        let member = GroupMember(
            memberID: "researcher", profile: "researcher", handle: "research-buddy",
            displayName: "Research Buddy", target: nil, extra: [:]
        )
        let room = GroupRoom(
            roomID: "room-1", name: "Planning", members: [member], authorityGatewayID: "gw-a",
            authorityEpoch: 1, revision: 1, createdAt: 0, updatedAt: 0, disbandedAt: nil, latestSeq: 12
        )
        let gateway = RoomGateway()
        gateway.events = (1...12).map { seq in
            Self.roomEvent(
                seq: seq, eventID: "room-e\(seq)", fromMember: seq % 2 == 0,
                text: String(repeating: "Message \(seq) in the room has a few lines of ordinary prose. ", count: 4)
            )
        }
        let operations = GroupChatLifecycleOperations(
            capabilities: { _ in
                GroupCapabilities(
                    protocolVersion: 2, driverReady: true, authorityGatewayID: "gw-a", features: [],
                    methods: GroupWire.requiredMethods, maxLogLimit: 500
                )
            },
            list: { _ in ([room], nil) },
            state: { _, _ in (room, nil) },
            log: { _, _, sinceSeq, _ in
                let latest = gateway.events.last?.seq ?? 0
                return GroupLogPage(
                    events: gateway.events.filter { $0.seq > sinceSeq }, cursor: latest, latestSeq: latest,
                    hasMore: false, authorityGatewayID: "gw-a", authorityEpoch: 1
                )
            },
            send: { _, _, eventID, text, _ in
                gateway.sentEventID = eventID
                await withCheckedContinuation { gateway.release = $0 }
                let event = Self.roomEvent(
                    seq: (gateway.events.last?.seq ?? 0) + 1,
                    eventID: GroupRoomOutbox.serverEventID(forClientEventID: eventID),
                    fromMember: false, text: text
                )
                gateway.events.append(event)
                return GroupSendResult(event: event, accepted: true, driverStarted: false)
            }
        )
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: .live,
            groupChatOperations: operations,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://groups.example", ticket: "groups-test"),
            profile: "default"
        )
        appState.isConnected = true
        _ = appState.adoptDashboard(forNormalizedURL: "https://groups.example")
        Task {
            await appState.refreshGroupChatSupport()
            await appState.openGroupRoom(room)
        }
        XCTAssertTrue(
            PerformanceFixtureWait.eventually { appState.activeRoomReplay.events.count == 12 },
            "the room opens with its log"
        )

        let host = UIHostingController(rootView: DormancyHarnessEnvironment.applying(
            GroupChatView().environment(\.v2ComposerRests, composerRests).environmentObject(appState),
            sizeCategory: sizeCategory
        ))
        try show(host, appState: appState, inScene: inScene)
        var collectionView: TranscriptCollectionView?
        XCTAssertTrue(
            PerformanceFixtureWait.eventually(pumpingLayoutOf: host.view) {
                collectionView = Self.find(TranscriptCollectionView.self, in: host.view)
                return collectionView?.window != nil && (collectionView?.bounds.height ?? 0) > 0
            },
            "the room must draw its transcript's collection view"
        )
        let found = try XCTUnwrap(collectionView)
        let controller = try XCTUnwrap(found.delegate as? TranscriptViewController)
        settle(host.view)
        let mounted = Mounted(
            appState: appState, host: host, scrollView: found, layout: controller.layout,
            scroller: controller.scroller, setTextSize: { _ in }
        )
        return (mounted, gateway)
    }

    /// At the largest system size, Chat text size at its largest made a short
    /// draft taller than the height the field was given, and it ran over the
    /// To row and the buttons. What's under the field is the buttons, whose
    /// size is capped, so it stays the same however tall the words are.
    func testARoomsDraftStaysClearOfItsButtonsAtTheLargestSizes() throws {
        func find(_ view: UIView) -> ReturnKeyTextView? {
            (view as? ReturnKeyTextView) ?? view.subviews.lazy.compactMap { find($0) }.first
        }
        defer { UserDefaults.standard.removeObject(forKey: ChatTypography.preferenceKey) }
        for composerRests in [false, true] {
            UserDefaults.standard.removeObject(forKey: ChatTypography.preferenceKey)
            let (mounted, gateway) = try mountRoom(inScene: true, composerRests: composerRests, sizeCategory: .accessibilityExtraExtraExtraLarge)
            defer {
                gateway.land()
                mounted.appState.closeGroupRoom()
            }
            let view: UIView = mounted.host.view
            func under() -> CGFloat {
                guard let field = find(view) else { return -1 }
                return view.bounds.maxY - field.convert(field.bounds, to: view).maxY
            }
            /// The field's place once its card's animations are over.
            func rested(_ what: String) -> (under: CGFloat, size: CGSize) {
                let place = atRest(view, "the field, \(what), rests: \(composerRests)") {
                    [under(), find(view)?.bounds.width ?? 0, find(view)?.bounds.height ?? 0]
                }
                return (place[0], CGSize(width: place[1], height: place[2]))
            }
            XCTAssertTrue(PerformanceFixtureWait.eventually(pumpingLayoutOf: view) { find(view) != nil })
            find(view)?.insertText("A draft")
            let (short, size) = rested("a short draft")
            let (width, height) = (size.width, size.height)
            XCTAssertGreaterThan(short, 40, "the buttons are under it")

            find(view)?.insertText(" for the room, longer than one line.")
            UserDefaults.standard.set(ChatTextSize.largest.rawValue, forKey: ChatTypography.preferenceKey)
            XCTAssertTrue(PerformanceFixtureWait.eventually(pumpingLayoutOf: view) { (find(view)?.bounds.height ?? 0) > height * 2 }, "the draft grew")
            XCTAssertEqual(rested("a longer draft").under, short, accuracy: 1, "rests: \(composerRests)")

            // With a keyboard's height gone those few words scroll, and the
            // full editor's button takes its 32 pt beside them.
            mounted.host.additionalSafeAreaInsets.bottom = 336
            XCTAssertTrue(PerformanceFixtureWait.eventually(pumpingLayoutOf: view, cap: 5) {
                find(view)?.isScrollEnabled == true && abs((find(view)?.bounds.width ?? 0) - (width - 32)) < 1
            }, "the full editor is in reach, rests: \(composerRests)")

            // A long draft with a keyboard's height gone, then a navigation
            // bar's too: it scrolls, a line of it shows, and the buttons
            // stay above the keyboard.
            find(view)?.insertText(String(repeating: " More of the draft.", count: 20))
            for bar: CGFloat in [0, 96] {
                mounted.host.additionalSafeAreaInsets = UIEdgeInsets(top: bar, left: 0, bottom: 336, right: 0)
                let place = "bar \(bar), rests: \(composerRests)"
                // The field shrinks over a few passes as the room's height
                // comes in, so its last place counts.
                let last = rested(place).under
                XCTAssertEqual(find(view)?.isScrollEnabled, true, place)
                XCTAssertLessThanOrEqual(find(view)?.bounds.height ?? 0, ComposerPasteTextView.tallest, place)
                XCTAssertGreaterThanOrEqual(find(view)?.bounds.height ?? 0, find(view)?.font?.lineHeight ?? .infinity, place)
                XCTAssertEqual(last, short + 336, accuracy: 1, "keyboard, \(place)")
            }
        }
    }

    func testShortRoomKeepsSendAboveTheKeyboard() throws {
        try checkShortRoom(large: false)
    }

    func testShortRoomKeepsSendAboveTheKeyboardAtTheLargestSizes() throws {
        try checkShortRoom(large: true)
    }

    private func checkShortRoom(large: Bool) throws {
        let key = ChatTypography.preferenceKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        let size: ChatTextSize = large ? .largest : .default
        UserDefaults.standard.set(size.rawValue, forKey: key)
        for rests in [false, true] {
            let (mounted, gateway) = try mountRoom(
                inScene: true, composerRests: rests, sizeCategory: large ? .accessibilityExtraExtraExtraLarge : .large
            )
            defer { gateway.land(); mounted.appState.closeGroupRoom() }
            let host = mounted.host
            let window = try XCTUnwrap(host.view.window)
            window.rootViewController = nil
            window.rootViewController = UINavigationController(rootViewController: host)
            window.layoutIfNeeded()
            let view: UIView = host.view
            func field() -> ReturnKeyTextView? { Self.find(ReturnKeyTextView.self, in: view) }
            XCTAssertTrue(PerformanceFixtureWait.eventually(pumpingLayoutOf: window) { field() != nil })
            func frame(_ label: String) -> CGRect {
                atRest(window, label) {
                    guard let text = field() else { return CGRect.zero }
                    return text.convert(text.bounds, to: view)
                }
            }
            field()?.insertText("A")
            let short = frame("one letter")
            let clearance = view.safeAreaLayoutGuide.layoutFrame.maxY - short.maxY
            XCTAssertGreaterThan(clearance, 44)
            let draft = String(repeating: " Some more words for the room.", count: 30)
            field()?.insertText(draft)
            // A keyboard's height, then turn the window sideways. Account for
            // the scene's own insets rather than assuming one phone model.
            for available: CGFloat in [344, 292, 180] {
                host.additionalSafeAreaInsets = .zero
                if available == 180 {
                    window.frame = CGRect(x: 0, y: 0, width: 844, height: 390)
                }
                _ = frame("before the keyboard")
                let inset = view.safeAreaLayoutGuide.layoutFrame.height - available
                XCTAssertGreaterThan(inset, 0)
                host.additionalSafeAreaInsets.bottom = inset
                let label = "room \(available), large \(large), rests \(rests)"
                let box = frame(label)
                let safe = view.safeAreaLayoutGuide.layoutFrame
                let text = try XCTUnwrap(field())
                print("ROOM5606 \(label) window \(view.bounds) safe \(safe) field \(box) line \(text.font?.lineHeight ?? 0) clearance \(safe.maxY-box.maxY) reference \(clearance)")
                func snap(_ stage: String) {
                    let fmt = UIGraphicsImageRendererFormat()
                    fmt.scale = 1
                    let image = UIGraphicsImageRenderer(size: safe.size, format: fmt).image { ctx in
                        ctx.cgContext.translateBy(x: -safe.minX, y: -safe.minY)
                        let drawn = view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
                        XCTAssertTrue(drawn)
                    }
                    guard let data = image.jpegData(compressionQuality: 0.85) else { return XCTFail() }
                    let enc = data.base64EncodedString()
                    for index in stride(from: 0, to: enc.count, by: 3000) {
                        print("W115PIC \(stage)-\(rests)-\(name.contains("Repeat"))-\(large)-\(Int(available)) \(index / 3000) \(enc.dropFirst(index).prefix(3000)) END")
                    }
                }
                if !name.contains("Repeat") { snap("room") }
                XCTAssertEqual(safe.height, available, accuracy: 1, label)
                XCTAssertEqual(safe.maxY - box.maxY, clearance, accuracy: 1, label)
                XCTAssertTrue(text.isScrollEnabled, label)
                XCTAssertGreaterThanOrEqual(box.height, try XCTUnwrap(text.font).lineHeight, label)
                XCTAssertEqual(text.text, "A" + draft, label)
                if available != 180 {
                    // Expand editor takes the last 32 pt beside the field.
                    XCTAssertEqual(box.width, short.width - 32, accuracy: 1, label)
                } else {
                    XCTAssertGreaterThan(view.bounds.width, view.bounds.height, label)
                }
                if available == 180, large {
                    // The one-line floor plus the buttons leaves too little
                    // room for To. The card itself must scroll, not just the
                    // draft. Check both ends, and a notice above To as well.
                    var parent = text.superview
                    while let current = parent, !(current is UIScrollView) { parent = current.superview }
                    let bar = try XCTUnwrap(parent as? UIScrollView, label)
                    XCTAssertTrue(bar.isScrollEnabled, label)
                    XCTAssertEqual(bar.keyboardDismissMode, .none, label)
                    let controller = try XCTUnwrap(mounted.scrollView.delegate as? TranscriptViewController)
                    let origin = try XCTUnwrap(controller.sentDrip?.origin)
                    XCTAssertFalse(origin.isDescendant(of: bar), "the flying bubble must escape the scroll clip")
                    XCTAssertTrue(origin.convert(origin.bounds, to: view).contains(CGPoint(x: box.midX, y: box.midY)))
                    let top = -bar.adjustedContentInset.top
                    let bottom = maxOffset(bar)
                    XCTAssertGreaterThan(bottom, top, label)
                    bar.setContentOffset(CGPoint(x: 0, y: top), animated: false)
                    let raised = frame("To in reach")
                    if !name.contains("Repeat") { snap("recipient") }
                    XCTAssertGreaterThanOrEqual(raised.minY - safe.minY, 44, label)
                    bar.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
                    XCTAssertEqual(frame("back to Send").maxY, box.maxY, accuracy: 1, label)
                    text.selectedRange = NSRange(location: 0, length: 0)
                    text.insertText("/help ")
                    _ = frame("slash notice")
                    XCTAssertGreaterThan(maxOffset(bar), bottom, label)
                    bar.setContentOffset(CGPoint(x: 0, y: top), animated: false)
                    XCTAssertGreaterThan(frame("notice in reach").minY, raised.minY, label)
                    if !name.contains("Repeat") { snap("notice") }
                    XCTAssertEqual(text.text, "/help A" + draft, label)
                }
            }
        }
    }

    func testARoomOffersTheFullEditorForWhatItsFieldCantShow() {
        XCTAssertFalse(GroupRoomComposer.showsExpand(draft: "A\nB\nC", fieldScrolls: false))
        XCTAssertTrue(GroupRoomComposer.showsExpand(draft: "A\nB\nC", fieldScrolls: true))
        XCTAssertTrue(GroupRoomComposer.showsExpand(draft: "A\nB\nC\nD", fieldScrolls: false))
        XCTAssertTrue(GroupRoomComposer.showsExpand(draft: String(repeating: "a", count: 241), fieldScrolls: false))
    }

    func testARoomsFieldTakesAChatsHeightOrLessOfAShortRoom() {
        XCTAssertEqual(GroupRoomComposer.fieldMaximum(visibleHeight: nil), ComposerPasteTextView.tallest)
        XCTAssertEqual(GroupRoomComposer.fieldMaximum(visibleHeight: 750), ComposerPasteTextView.tallest)
        XCTAssertEqual(GroupRoomComposer.fieldMaximum(visibleHeight: 400), 160)
        // The smallest iPhone, its keyboard up: six lines at the default size.
        let line = UIFont.preferredFont(forTextStyle: .body, in: .large, from: nil).lineHeight
        XCTAssertGreaterThanOrEqual(GroupRoomComposer.fieldMaximum(visibleHeight: 340), ceil(line * 6))
    }

    /// A group room draws on the same transcript (#1533): GroupChatView's
    /// rows on the collection view, the room opened at its end, and a sent
    /// message drawn under the id its event will have, so the event takes
    /// its row in place when the send lands, still at the end.
    func testARoomDrawsOnTheTranscriptAndASendLandsInPlace() throws {
        let (mounted, gateway) = try mountRoom()
        let appState = mounted.appState
        defer {
            // A send still held lands in a room already left.
            gateway.land()
            appState.closeGroupRoom()
        }
        XCTAssertNotNil(mounted.layout.rowFrame("room-e1"), "the room's events are the transcript's rows")
        XCTAssertNotNil(mounted.layout.rowFrame("room-e12"))
        XCTAssertGreaterThan(mounted.scrollView.contentSize.height, mounted.scrollView.bounds.height * 1.5)
        assertAtLatest(mounted, "a room opens at its end")
        XCTAssertTrue(mounted.scroller.isFollowingLatest)

        Task { await appState.sendGroupRoomMessage("Plan the trip for the weekend.") }
        XCTAssertTrue(
            PerformanceFixtureWait.eventually(pumpingLayoutOf: mounted.host.view) {
                gateway.release != nil && appState.pendingRoomMessage != nil
            },
            "the message goes out"
        )
        settle(mounted.host.view)
        let clientID = try XCTUnwrap(gateway.sentEventID)
        let landedID = GroupRoomOutbox.serverEventID(forClientEventID: clientID)
        XCTAssertNotNil(mounted.layout.rowFrame(landedID), "the message on its way is drawn under its event's id")
        XCTAssertNil(mounted.layout.rowFrame(clientID))
        assertAtLatest(mounted, "a send goes to the end")

        gateway.land()
        XCTAssertTrue(
            PerformanceFixtureWait.eventually(pumpingLayoutOf: mounted.host.view) {
                appState.activeRoomReplay.events.count == 13 && appState.pendingRoomMessage == nil
                    && !appState.activeRoomSendInFlight
            },
            "the send lands"
        )
        settle(mounted.host.view)
        XCTAssertNotNil(mounted.layout.rowFrame(landedID), "the event took the row in place")
        assertAtLatest(mounted, "the room stays at its end")
        XCTAssertTrue(mounted.scroller.isFollowingLatest)
    }

    /// A room starts a sent message's drip by a path of its own
    /// (`pendingRoomMessage` with `composerDeparture`): the row waits for its
    /// bubble, then shows, also when the room confirms the message midway
    /// (issue 5374).
    func testAMessageSentInARoomLeavesTheComposer() throws {
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled, "the row only fades in")
        let (mounted, gateway) = try mountRoom(inScene: true)
        let appState = mounted.appState
        defer {
            // A send still held lands in a room already left.
            gateway.land()
            appState.closeGroupRoom()
        }
        let player = try XCTUnwrap(mounted.scrollView.delegate as? TranscriptViewController).dripPlayer

        func send(_ text: String, confirmedMidway: Bool, line: UInt = #line) throws {
            gateway.sentEventID = nil
            let count = appState.activeRoomReplay.events.count
            // As the composer sends it.
            Task {
                await SentBubbleDeparture.$isUnderWay.withValue(true) { _ = await appState.sendGroupRoomMessage(text) }
            }
            XCTAssertTrue(
                PerformanceFixtureWait.eventually(pumpingLayoutOf: mounted.host.view) { player.isPlaying && gateway.release != nil },
                "the message comes out of the composer", line: line
            )
            let row = GroupRoomOutbox.serverEventID(forClientEventID: try XCTUnwrap(gateway.sentEventID, line: line))
            XCTAssertNotNil(collectionCell(row, in: mounted)?.layer.animation(forKey: SentBubbleFlight.awayKey),
                            "the row waits for its bubble", line: line)
            if confirmedMidway { gateway.land() }
            settle(mounted.host.view, seconds: SentBubbleFlight.longest + 0.3)
            XCTAssertFalse(player.isPlaying, "nothing is left of the thread", line: line)
            gateway.land()
            XCTAssertTrue(
                PerformanceFixtureWait.eventually(pumpingLayoutOf: mounted.host.view) {
                    appState.activeRoomReplay.events.count == count + 1 && !appState.activeRoomSendInFlight
                },
                "the send lands", line: line
            )
            settle(mounted.host.view)
            let landed = collectionCell(row, in: mounted)
            XCTAssertNotNil(landed, line: line)
            XCTAssertNil(landed?.layer.animation(forKey: SentBubbleFlight.awayKey), "the message itself shows", line: line)
        }

        try send("Plan the trip.", confirmedMidway: false)
        try send("And the hotel.", confirmedMidway: true)
    }

    /// A row draws inside its cell's top and bottom, so a card folding
    /// never draws its text over the rows under it (an App Store review of
    /// build 259, 2026-11-13), and past its sides, so a bubble's shadow
    /// isn't cut off.
    func testACellClipsItsRowAboveAndBelowOnly() {
        let cell = TranscriptCell(frame: CGRect(x: 0, y: 0, width: 300, height: 120))
        let container = cell.rowContainer
        XCTAssertTrue(container.clipsToBounds)
        XCTAssertTrue(container.isDescendant(of: cell.contentView))
        XCTAssertEqual(container.frame.minY, 0)
        XCTAssertEqual(container.frame.height, cell.contentView.bounds.height)
        XCTAssertLessThan(container.frame.minX, 0, "the row's shadow reaches past the cell's side")
        cell.frame.size.height = 400
        cell.layoutIfNeeded()
        XCTAssertEqual(container.frame.height, 400, "the clip follows the cell's height")
    }

    /// Inside a `contentSize` update, where UIKit clamps the offset, UIKit's
    /// own write is dropped and traced while the scroller's write lands
    /// (#4069). The view's test hook holds the update open, as UIKit's own
    /// `setContentSize:` does.
    func testAScrollerWriteLandsInsideAContentSizeUpdateWhileUIKitWriteIsTraced() {
        let view = TranscriptCollectionView(
            frame: CGRect(x: 0, y: 0, width: 390, height: 500),
            collectionViewLayout: TranscriptLayout()
        )
        view.didLayout = {}
        view.contentSize = CGSize(width: 390, height: 2_000)
        view.contentOffset = CGPoint(x: 0, y: 200)
        ChatViewportTrace.shared.reset()
        var landedInside: CGFloat?
        view.simulatingContentSizeUpdateForTesting {
            view.contentOffset = CGPoint(x: 0, y: 40)
            view.setContentOffsetY(120, animated: false)
            landedInside = view.contentOffset.y
        }
        let lines = ChatViewportTrace.shared.lines()
        ChatViewportTrace.shared.reset()
        XCTAssertEqual(landedInside, 120, "the scroller's write landed inside the update")
        XCTAssertEqual(view.contentOffset.y, 120)
        XCTAssertTrue(
            lines.contains { $0.contains("dropped UIKit offset y=40") },
            "UIKit's own write is traced: \(lines)"
        )
    }

    /// Every row on screen draws inside its cell's clip, at the cell's width,
    /// so the clip above actually holds the row.
    func testARowOnScreenDrawsInsideItsCellsClip() throws {
        let mounted = try mount(Self.transcript(0..<20))
        let collectionView = try XCTUnwrap(mounted.scrollView as? UICollectionView)
        let cells = collectionView.visibleCells.compactMap { $0 as? TranscriptCell }
        XCTAssertFalse(cells.isEmpty, "rows are on screen")
        for cell in cells {
            let row = try XCTUnwrap(cell.hosting?.view, "the cell hosts a row")
            XCTAssertTrue(row.superview === cell.rowContainer, "the row is inside the clip")
            XCTAssertEqual(row.frame.width, cell.contentView.bounds.width, accuracy: 0.5, "at the cell's width")
            XCTAssertEqual(cell.rowContainer.frame.height, cell.contentView.bounds.height, accuracy: 0.5)
        }
    }
}

/// A row that opens and closes by its own state, as Thinking and the tool
/// cards do: in an animation, its extra part fading in and out.
@MainActor
private final class OpeningRowState: ObservableObject {
    @Published var expanded = false

    func toggle(_ expanded: Bool) {
        withAnimation(ConduitMotion.response) { self.expanded = expanded }
    }
}

private struct OpeningRow: View {
    static let openHeight: CGFloat = 300
    @ObservedObject var model: OpeningRowState
    let content: AnyView

    var body: some View {
        VStack(spacing: 0) {
            content
            if model.expanded {
                Color.orange.frame(height: Self.openHeight)
                    .transition(.opacity)
            }
        }
    }
}

extension ChatScrollHostedTests {
    func testShortRoomRepeatDefault() throws { try checkShortRoom(large: false) }
    func testShortRoomRepeatLarge() throws { try checkShortRoom(large: true) }
    func testRoomKeyboardProbe() throws {
        let (m, gateway) = try mountRoom(inScene: true, composerRests: true)
        defer { gateway.land(); m.appState.closeGroupRoom() }
        let view: UIView = m.host.view
        let field = try XCTUnwrap(Self.find(ReturnKeyTextView.self, in: view))
        XCTAssertTrue(field.becomeFirstResponder())
        defer { field.resignFirstResponder() }
        field.insertText(String(repeating: "Long room draft. ", count: 42))
        let up = PerformanceFixtureWait.eventually(pumpingLayoutOf: view, cap: 5) {
            view.keyboardLayoutGuide.layoutFrame.height > 100
        }
        let frame = atRest(view, "keyboard") { field.convert(field.bounds, to: view) }
        let keyboard = view.keyboardLayoutGuide.layoutFrame
        print("ROOM5606 software keyboard \(up) guide \(keyboard) field \(frame) focus \(field.isFirstResponder)")
        XCTAssertTrue(field.isFirstResponder)
        XCTAssertTrue(field.isScrollEnabled)
        if up {
            XCTAssertGreaterThanOrEqual(keyboard.minY - frame.maxY, 44)
            let host = m.host
            host.additionalSafeAreaInsets.top = keyboard.minY - view.safeAreaInsets.top - 150
            _ = atRest(view, "keyboard up") { field.convert(field.bounds, to: view) }
            var parent = field.superview
            while let current = parent, !(current is UIScrollView) { parent = current.superview }
            let bar = try XCTUnwrap(parent as? UIScrollView)
            XCTAssertEqual(bar.keyboardDismissMode, .none)
            let start = bar.contentOffset.y
            let top = -bar.adjustedContentInset.top
            print("ROOM5606 keyboard scroll start \(start) top \(top) max \(maxOffset(bar)) mode \(bar.keyboardDismissMode.rawValue)")
            XCTAssertGreaterThan(maxOffset(bar), top)
            bar.setContentOffset(CGPoint(x: 0, y: top), animated: false)
            settle(view)
            XCTAssertTrue(field.isFirstResponder)
            XCTAssertGreaterThan(view.keyboardLayoutGuide.layoutFrame.height, 100)
            XCTAssertEqual(bar.contentOffset.y, top, accuracy: 1)
        }
    }
}
