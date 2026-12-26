import SwiftUI
import UIKit
import XCTest
@testable import Conduit

/// The thread a sent message leaves the composer on (SentBubbleDrip): its
/// shape, its timing, and which messages it's for. ChatScrollHostedTests
/// plays one in the real chat.
@MainActor
final class SentBubbleDripTests: XCTestCase {
    private let composer = CGRect(x: 14, y: 700, width: 362, height: 60)

    private func bubble(gap: CGFloat, width: CGFloat = 200) -> CGRect {
        CGRect(x: 372 - width, y: 700 - gap - 43, width: width, height: 43)
    }

    /// The thread's width halfway between the bubble and the composer.
    private func waist(_ gap: CGFloat) throws -> CGFloat {
        let path = try XCTUnwrap(SentBubbleThread.path(bubble: bubble(gap: gap), composer: composer, melted: nil, rightToLeft: false))
        let y = 700 - gap * 0.48
        return CGFloat(stride(from: CGFloat(0), to: 390, by: 0.25).filter { path.contains(CGPoint(x: $0, y: y)) }.count) / 4
    }

    func testTheThreadThinsAsTheBubbleLeaves() throws {
        XCTAssertGreaterThan(try waist(6), try waist(22))
        XCTAssertGreaterThan(try waist(22), try waist(SentBubbleThread.snap))
        XCTAssertGreaterThan(try waist(SentBubbleThread.snap), 1, "still whole as it snaps")
    }

    func testItsEndsMeltBackOnceItSnapped() throws {
        let start = try XCTUnwrap(SentBubbleThread.path(bubble: bubble(gap: 60), composer: composer, melted: 0, rightToLeft: false))
        XCTAssertFalse(start.contains(CGPoint(x: 308, y: 670)), "nothing between them any more")
        let later = try XCTUnwrap(SentBubbleThread.path(bubble: bubble(gap: 60), composer: composer, melted: 0.5, rightToLeft: false))
        XCTAssertFalse(start.contains(CGPoint(x: 308, y: 684)))
        XCTAssertTrue(start.contains(CGPoint(x: 308, y: 690)))
        XCTAssertFalse(later.contains(CGPoint(x: 308, y: 690)))
        XCTAssertNil(SentBubbleThread.path(bubble: bubble(gap: 60), composer: composer, melted: 1, rightToLeft: false))
    }

    func testThereIsNoThreadBehindTheComposerOrFromATinyBubble() {
        XCTAssertNil(SentBubbleThread.path(bubble: bubble(gap: -10), composer: composer, melted: nil, rightToLeft: false))
        XCTAssertNil(SentBubbleThread.path(bubble: bubble(gap: 10, width: 28), composer: composer, melted: nil, rightToLeft: false))
    }

    /// The resting composer has the voice button beside it, so it ends
    /// before the bubble does; the thread keeps to its straight edge.
    func testTheThreadStandsOnTheComposerAndMirrors() throws {
        let short = CGRect(x: 16, y: 700, width: 290, height: 52)
        let sent = bubble(gap: 10)
        let place = try XCTUnwrap(SentBubbleThread.stand(bubble: sent, composer: short, rightToLeft: false))
        XCTAssertLessThanOrEqual(place.x + place.half, short.maxX - SentBubbleThread.corner + 0.01)
        XCTAssertGreaterThanOrEqual(place.x - place.half, sent.minX)
        let mirrored = CGRect(x: 390 - sent.maxX, y: sent.minY, width: sent.width, height: sent.height)
        let left = try XCTUnwrap(SentBubbleThread.stand(bubble: mirrored, composer: composer, rightToLeft: true))
        let right = try XCTUnwrap(SentBubbleThread.stand(bubble: sent, composer: composer, rightToLeft: false))
        XCTAssertEqual(left.x, 390 - right.x, accuracy: 0.01)
    }

    /// It comes out from behind the composer, then only ever moves away.
    func testTheBubbleComesOutAndPullsAway() {
        XCTAssertLessThan(SentBubbleThread.gap(after: 0, height: 43, resting: 400), -43, "all of it starts behind the composer")
        XCTAssertEqual(SentBubbleThread.gap(after: SentBubbleThread.emerge, height: 43, resting: 400), SentBubbleThread.hang, accuracy: 0.01)
        XCTAssertEqual(SentBubbleThread.gap(after: SentBubbleThread.letGo, height: 43, resting: 400), SentBubbleThread.snap, accuracy: 0.01)
        XCTAssertEqual(SentBubbleThread.travelled(sinceLetGo: 0), 0, accuracy: 0.001)
        XCTAssertEqual(SentBubbleThread.travelled(sinceLetGo: SentBubbleThread.travel), 1, accuracy: 0.001)
        var gap = -CGFloat.infinity
        var travelled: CGFloat = 0
        for step in 0...40 {
            let nextGap = SentBubbleThread.gap(after: Double(step) / 100, height: 43, resting: 400)
            XCTAssertGreaterThanOrEqual(nextGap, gap)
            gap = nextGap
            let next = SentBubbleThread.travelled(sinceLetGo: Double(step) / 100)
            XCTAssertGreaterThanOrEqual(next, travelled - 0.0001)
            XCTAssertLessThanOrEqual(next, 1)
            travelled = next
        }
    }

    /// The first try showed it for about four frames, which nobody saw
    /// (Eric on Gridania, 2026-12-24).
    func testTheThreadIsThereLongEnoughToSee() {
        let whole = (0...100).map { Double($0) / 100 }.filter {
            $0 < SentBubbleThread.letGo && SentBubbleThread.gap(after: $0, height: 43, resting: 400) > 0
        }
        XCTAssertGreaterThan(Double(whole.count) / 100, 0.25)
    }

    private final class Stage: SentBubbleDripStage {
        var played: [String] = []
        func drip(row: String) { played.append(row) }
    }

    /// The send can reach the screen before its row reaches the transcript,
    /// which then plays it with the pass that draws it, but a row first
    /// drawn long after (the reader scrolls down to it) stays still.
    func testASendWaitsForItsRowButNotForLong() {
        var now: TimeInterval = 100
        let drip = SentBubbleDrip(now: { now })
        let stage = Stage()
        drip.stage = stage
        drip.sent(row: "local-1")
        XCTAssertEqual(stage.played, ["local-1"])
        XCTAssertEqual(drip.sentRow, "local-1")
        now += SentBubbleDrip.patience + 0.1
        XCTAssertNil(drip.sentRow)

        drip.sent(row: "local-2")
        drip.played(row: "local-2")
        XCTAssertNil(drip.sentRow)
        // A retry of the same message doesn't leave the composer again.
        drip.sent(row: "local-2")
        XCTAssertEqual(stage.played, ["local-1", "local-2"])
        XCTAssertNil(drip.sentRow)
    }

    /// With Long replies off a message can come to rest closer to the
    /// composer than the thread's length: it isn't pulled past its place.
    func testAMessageThatStaysCloseByIsntPulledPastItsPlace() {
        XCTAssertEqual(SentBubbleThread.gap(after: SentBubbleThread.letGo, height: 43, resting: 20), 20, accuracy: 0.01)
        XCTAssertEqual(SentBubbleThread.gap(after: SentBubbleThread.letGo, height: 43, resting: -30), SentBubbleThread.hang, accuracy: 0.01)
    }

    /// A room opened again with a message still waiting for a retry shows
    /// it where it is.
    func testADepartureIsNewsOnlyForAMoment() {
        let left = SentBubbleDeparture(row: "user:1", at: 100)
        XCTAssertEqual(left.freshRow(now: 100.1), "user:1")
        XCTAssertNil(left.freshRow(now: 100.1 + SentBubbleDrip.patience))
    }

    /// Sent while the app isn't in front, or from outside a scene, a message
    /// is just there: its row never waits for frames iOS won't draw
    /// (issue 5374).
    func testAMessageSentWithNoSceneInFrontIsJustThere() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.windowScene = nil
        let transcript = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        let cell = UIView(frame: CGRect(x: 0, y: 300, width: 390, height: 60))
        let mark = SentBubbleMark.Mark(frame: CGRect(x: 200, y: 8, width: 170, height: 44))
        let composer = UIView(frame: CGRect(x: 16, y: 730, width: 358, height: 52))
        cell.addSubview(mark)
        transcript.addSubview(cell)
        window.addSubview(transcript)
        window.addSubview(composer)

        let player = SentBubbleDripPlayer()
        XCTAssertTrue(player.play(cell: cell, origin: composer, in: transcript, reduceMotion: false), "nothing to play again later")
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(player.link)
        XCTAssertNil(cell.layer.animation(forKey: SentBubbleFlight.awayKey), "the message itself shows")
    }

    private final class PlayingCell: UIView {
        var onLayout: (() -> Void)?
        override func layoutSubviews() {
            super.layoutSubviews()
            let played = onLayout
            onLayout = nil
            played?()
        }
    }

    /// Laying the row out can run the transcript's pass, which plays the
    /// message waiting for it: one bubble leaves the composer, not two.
    func testAMessageItsOwnLayoutPlaysLeavesOnce() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let transcript = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        let cell = PlayingCell(frame: CGRect(x: 0, y: 300, width: 390, height: 60))
        let mark = SentBubbleMark.Mark(frame: CGRect(x: 200, y: 8, width: 170, height: 44))
        let composer = UIView(frame: CGRect(x: 16, y: 730, width: 358, height: 52))
        cell.addSubview(mark)
        transcript.addSubview(cell)
        window.addSubview(transcript)
        window.addSubview(composer)
        window.isHidden = false
        defer { window.isHidden = true }
        XCTAssertTrue(
            PerformanceFixtureWait.eventually(pumpingLayoutOf: window) { scene.activationState == .foregroundActive },
            "the app must be in front to draw frames"
        )

        let player = SentBubbleDripPlayer()
        defer { player.stop() }
        cell.onLayout = { player.play(cell: cell, origin: composer, in: transcript, reduceMotion: false) }
        cell.setNeedsLayout()
        XCTAssertTrue(player.play(cell: cell, origin: composer, in: transcript, reduceMotion: false))
        XCTAssertNil(cell.onLayout, "its layout played it")
        player.perform(NSSelectorFromString("draw:"), with: try XCTUnwrap(player.link))
        XCTAssertEqual(composer.subviews.count, 1, "one picture on the composer")
    }

    func testOnlyThisPhonesOwnRowsCarryAMark() {
        XCTAssertTrue(SentBubbleMark.isLocal("local-1766600000.1"))
        XCTAssertFalse(SentBubbleMark.isLocal("8841"))
    }
}
