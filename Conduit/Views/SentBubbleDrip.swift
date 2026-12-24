//
//  SentBubbleDrip.swift
//  Conduit
//
//  A sent message leaves the composer on a short liquid thread
//  (Eric, 2026-12-24).
//

import Observation
import SwiftUI
import UIKit

/// A message sent from here drips out of the composer: its row slides up
/// from behind it to where the transcript put it, trailing a thread that
/// stretches, snaps, and melts back into the bubble and the composer. The
/// desktop app draws the same (`src/renderer/src/state/sendMotion.ts`).
///
/// Only drawn: the row's layer moves, over whatever the transcript does. The
/// offset stays TranscriptScroller's alone, so its one move of a sent message
/// to the top (#1436, #3962) is the same with this or without it. Under Reduce
/// Motion the row fades in where it belongs.
///
/// One per chat or room on screen: the composer says where it is
/// (`SentBubbleOrigin`), the screen that a message was sent, and the
/// transcript plays it (`stage`). It reaches the composer through the
/// environment by its type (Observable only for that: nothing redraws for
/// it), so a transcript's rows have no value of it to miss.
@MainActor
@Observable
final class SentBubbleDrip {
    /// The transcript that plays it.
    @ObservationIgnored weak var stage: SentBubbleDripStage?
    /// The composer's box, as it stands on screen.
    @ObservationIgnored weak var origin: UIView?
    /// The row sent and not played yet: the screen may hear of the send
    /// before the transcript has the row, or after. Not for long: a row
    /// drawn later than that was scrolled to, not sent just now.
    var sentRow: String? {
        guard let waiting, now() - waiting.at < Self.patience else { return nil }
        return waiting.row
    }
    nonisolated static let patience: TimeInterval = 0.6

    @ObservationIgnored private var waiting: (row: String, at: TimeInterval)?
    @ObservationIgnored private var lastSent: String?
    @ObservationIgnored private let now: () -> TimeInterval

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.now = now
    }

    /// The message drawn as `row` was sent from here. Once per message: a
    /// retry keeps its row.
    func sent(row: String) {
        guard row != lastSent else { return }
        lastSent = row
        waiting = (row, now())
        stage?.drip(row: row)
    }

    /// `row` is on its way, or can't be.
    func played(row: String) {
        if waiting?.row == row { waiting = nil }
    }

    /// Another conversation: what was sent in the last one isn't shown here.
    func forget() {
        waiting = nil
    }
}

/// A message the person just sent from a composer, by the row it's drawn as.
/// The send itself says so: every other row that lands at the end (a queued
/// message whose turn starts, another app's, one that waited for its chat,
/// a call's words) looks the same by then.
struct SentBubbleDeparture {
    let row: String
    var at: TimeInterval = ProcessInfo.processInfo.systemUptime

    /// Around a composer's own send, and what that send goes through.
    @TaskLocal static var isUnderWay = false

    /// The row, while it's news: a room opened again with a message still
    /// waiting to be retried isn't a send.
    func freshRow(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> String? {
        now - at < SentBubbleDrip.patience ? row : nil
    }
}

@MainActor
protocol SentBubbleDripStage: AnyObject {
    func drip(row: String)
}

/// Behind a composer's box, its size: where a sent bubble comes from.
struct SentBubbleOrigin: UIViewRepresentable {
    @Environment(SentBubbleDrip.self) private var drip: SentBubbleDrip?

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        if let drip, drip.origin !== view { drip.origin = view }
    }
}

/// Behind a sent bubble, its size: what the thread hangs from. Drawn only
/// while the message is this phone's own row (`isLocal`, a room's message on
/// its way), so no other message carries a view for it.
struct SentBubbleMark: UIViewRepresentable {
    final class Mark: UIView {}

    static func isLocal(_ id: String) -> Bool { id.hasPrefix("local-") }

    func makeUIView(context: Context) -> Mark {
        let view = Mark()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ view: Mark, context: Context) {}

    @MainActor
    static func find(in view: UIView) -> UIView? {
        if view is Mark { return view }
        for subview in view.subviews {
            if let found = find(in: subview) { return found }
        }
        return nil
    }
}

/// The thread's shape and timing, apart from the views that draw it.
enum SentBubbleThread {
    /// The row's slide: slow to leave, as if held, then away.
    static let duration: CFTimeInterval = 0.44
    static let curve = UnitCurve.bezier(startControlPoint: .init(x: 0.45, y: 0), endControlPoint: .init(x: 0.12, y: 1))
    static var timing: CAMediaTimingFunction { CAMediaTimingFunction(controlPoints: 0.45, 0, 0.12, 1) }
    /// How far the bubble is from the composer when the thread snaps.
    static let snap: CGFloat = 44
    /// How long the snapped ends take to melt back.
    static let melt: CFTimeInterval = 0.17
    /// The composer's corners, which the thread stays clear of.
    static let corner: CGFloat = 30

    /// How far down its slide a row still is, from 1 to 0.
    static func left(after elapsed: CFTimeInterval) -> CGFloat {
        1 - CGFloat(curve.value(at: min(1, max(0, elapsed / duration))))
    }

    /// Whether it lets go: far enough, or where it stays, however near the
    /// composer that is.
    static func snaps(gap: CGFloat, elapsed: CFTimeInterval) -> Bool {
        gap >= snap || elapsed >= duration
    }

    /// Where the thread stands between a bubble and the composer, both in one
    /// view's coordinates: near the bubble's outer end, over the composer.
    /// Nil where there is no room for one.
    static func stand(bubble: CGRect, composer: CGRect, rightToLeft: Bool) -> (x: CGFloat, half: CGFloat)? {
        let half = min(bubble.width / 2 - 12, 34)
        guard half > 4 else { return nil }
        let inward = min(bubble.width / 2, 64)
        let foot = half * 1.1
        let least = max(bubble.minX + half, composer.minX + corner + foot)
        let most = min(bubble.maxX - half, composer.maxX - corner - foot)
        guard least <= most else { return nil }
        let wanted = rightToLeft ? bubble.minX + inward : bubble.maxX - inward
        return (min(most, max(least, wanted)), half)
    }

    /// The thread's outline: whole while `melted` is nil, thinner the further
    /// the bubble is; after it snapped its two ends, `melted` (0 to 1) of the
    /// way back. Nil with nothing to draw.
    static func path(bubble: CGRect, composer: CGRect, melted: CGFloat?, rightToLeft: Bool) -> CGPath? {
        guard let (x, half) = stand(bubble: bubble, composer: composer, rightToLeft: rightToLeft) else { return nil }
        let gap = composer.minY - bubble.maxY
        guard gap >= 0 else { return nil }
        let path = CGMutablePath()
        // Under the bubble's rim and the composer's, which it grows out of.
        let from = bubble.maxY - 1.5
        let to = composer.minY + 2
        guard let melted else {
            let stretch = min(1, gap / snap)
            let waist = half * (0.92 - 0.86 * stretch * stretch * (3 - 2 * stretch))
            let top = half * (1 - 0.2 * stretch)
            let foot = half * (1.1 - 0.2 * stretch)
            let middle = bubble.maxY + gap * 0.52
            let above = bubble.maxY + gap * 0.12
            let below = composer.minY - gap * 0.06
            path.move(to: CGPoint(x: x - top, y: from))
            path.addCurve(
                to: CGPoint(x: x - waist, y: middle),
                control1: CGPoint(x: x - top * 0.7, y: above), control2: CGPoint(x: x - waist, y: middle - gap * 0.24)
            )
            path.addCurve(
                to: CGPoint(x: x - foot, y: to),
                control1: CGPoint(x: x - waist, y: middle + gap * 0.24), control2: CGPoint(x: x - foot * 0.75, y: below)
            )
            path.addLine(to: CGPoint(x: x + foot, y: to))
            path.addCurve(
                to: CGPoint(x: x + waist, y: middle),
                control1: CGPoint(x: x + foot * 0.75, y: below), control2: CGPoint(x: x + waist, y: middle + gap * 0.24)
            )
            path.addCurve(
                to: CGPoint(x: x + top, y: from),
                control1: CGPoint(x: x + waist, y: middle - gap * 0.24), control2: CGPoint(x: x + top * 0.7, y: above)
            )
            path.closeSubpath()
            return path
        }
        let left = pow(1 - min(1, max(0, melted)), 2)
        guard left > 0.02 else { return nil }
        func bead(_ reach: CGFloat, _ y: CGFloat, _ tip: CGFloat) {
            path.move(to: CGPoint(x: x - reach, y: y))
            path.addCurve(
                to: CGPoint(x: x, y: tip),
                control1: CGPoint(x: x - reach * 0.35, y: y), control2: CGPoint(x: x - reach * 0.42, y: tip)
            )
            path.addCurve(
                to: CGPoint(x: x + reach, y: y),
                control1: CGPoint(x: x + reach * 0.42, y: tip), control2: CGPoint(x: x + reach * 0.35, y: y)
            )
            path.closeSubpath()
        }
        bead(half * 0.65, from, bubble.maxY + snap * 0.4 * left)
        bead(half * 0.8, to, composer.minY - snap * 0.34 * left)
        return path
    }
}

/// Plays one message's drip in a transcript's view: the row's slide, which
/// Core Animation runs, and the thread, drawn a frame at a time to it.
@MainActor
final class SentBubbleDripPlayer: NSObject {
    static let slideKey = "sentBubbleDrip"

    private weak var view: UIView?
    private weak var cell: UIView?
    private weak var mark: UIView?
    /// The bubble in its cell, kept for a row Hermes confirms mid-thread,
    /// which draws without its mark from then on.
    private var bubbleInCell: CGRect = .zero
    private weak var origin: UIView?
    private let thread = CAShapeLayer()
    private var link: CADisplayLink?
    private var rise: CGFloat = 0
    private var began: CFTimeInterval = 0
    private var snapped: CFTimeInterval?
    /// The thread is under way.
    var isPlaying: Bool { link != nil }

    /// Slides `cell` up from the composer's edge, in `view`. Both the row and
    /// its thread are drawn in the transcript, so a bar between it and the
    /// composer covers them as they pass. False when the bubble or the
    /// composer isn't laid out yet.
    @discardableResult
    func play(cell: UIView, origin: UIView?, in view: UIView, reduceMotion: Bool) -> Bool {
        if reduceMotion {
            stop()
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = 0.14
            cell.layer.add(fade, forKey: Self.slideKey)
            return true
        }
        // The row's SwiftUI makes the mark as it draws.
        cell.layoutIfNeeded()
        guard let origin, origin.window != nil, !origin.bounds.isEmpty,
              let mark = SentBubbleMark.find(in: cell), !mark.bounds.isEmpty else { return false }
        stop()
        let composer = shown(origin, in: view)
        let bubble = mark.convert(mark.bounds, to: view)
        // It starts tucked behind the composer's edge. A row already under
        // the edge comes up with the transcript's own move.
        rise = max(0, composer.minY + 4 - bubble.minY)
        began = CACurrentMediaTime()
        if rise > 0 {
            let slide = CABasicAnimation(keyPath: "transform.translation.y")
            slide.fromValue = rise
            slide.toValue = 0
            slide.isAdditive = true
            slide.duration = SentBubbleThread.duration
            slide.timingFunction = SentBubbleThread.timing
            slide.beginTime = cell.layer.convertTime(began, from: nil)
            slide.fillMode = .backwards
            cell.layer.add(slide, forKey: Self.slideKey)
        }
        self.view = view
        self.cell = cell
        self.mark = mark
        bubbleInCell = mark.convert(mark.bounds, to: cell)
        self.origin = origin
        thread.path = nil
        thread.contentsScale = view.traitCollection.displayScale
        // Behind the rows, so the message's time stays readable over it.
        view.layer.insertSublayer(thread, at: 0)
        let link = CADisplayLink(target: self, selector: #selector(draw(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
        return true
    }

    /// Takes the thread away at once. The row finishes its slide.
    func stop() {
        link?.invalidate()
        link = nil
        snapped = nil
        thread.removeFromSuperlayer()
    }

    /// A cell given to another row doesn't slide, or hang, for the last one's.
    func forget(_ cell: UIView) {
        cell.layer.removeAnimation(forKey: Self.slideKey)
        if cell === self.cell { stop() }
    }

    @objc private func draw(_ link: CADisplayLink) {
        guard let view, let cell, let origin, origin.window != nil, cell.window != nil else { return stop() }
        if let mark, mark.isDescendant(of: cell) { bubbleInCell = mark.convert(mark.bounds, to: cell) }
        // Where the row is as this frame shows: its place, and what is left
        // of its slide then.
        let now = link.targetTimestamp
        var bubble = cell.convert(bubbleInCell, to: view)
        bubble.origin.y += rise * SentBubbleThread.left(after: now - began) + scrollStillToShow(of: cell)
        let composer = shown(origin, in: view)
        if snapped == nil, SentBubbleThread.snaps(gap: composer.minY - bubble.maxY, elapsed: now - began) { snapped = now }
        let melted = snapped.map { CGFloat((now - $0) / SentBubbleThread.melt) }
        if let melted, melted >= 1 { return stop() }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        thread.fillColor = UIColor.conduitUserBubbleShade.resolvedColor(with: view.traitCollection).cgColor
        thread.path = SentBubbleThread.path(
            bubble: bubble, composer: composer, melted: melted,
            rightToLeft: view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        )
        CATransaction.commit()
    }

    /// How far the transcript still shows from its offset, while a bar's or
    /// the keyboard's animation moves it (`applyInsets`): Core Animation runs
    /// that one. Its own scrolling sets the offset frame by frame.
    private func scrollStillToShow(of cell: UIView) -> CGFloat {
        guard let layer = cell.superview?.layer, let shown = layer.presentation(),
              layer.animationKeys()?.contains(where: { $0.hasPrefix("bounds") }) == true else { return 0 }
        return layer.bounds.minY - shown.bounds.minY
    }

    /// Where `origin` shows now: the composer is on its way down as the
    /// keyboard goes, and comes to rest after a send.
    private func shown(_ origin: UIView, in view: UIView) -> CGRect {
        guard let layer = origin.layer.presentation(), let into = view.layer.presentation() else {
            return origin.convert(origin.bounds, to: view)
        }
        return layer.convert(layer.bounds, to: into)
    }
}
