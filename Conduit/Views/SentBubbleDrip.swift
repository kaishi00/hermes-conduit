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

/// A message sent from here drips out of the composer: its bubble comes up
/// from behind it, hangs on a thread that stretches and snaps, then flies to
/// where the transcript put its row. The desktop app draws the same
/// (`src/renderer/src/state/sendMotion.ts`).
///
/// Until it lands the bubble is a picture on the composer itself, so it rides
/// down with the keyboard, and passes over the bars between the composer and
/// the chat (drawn in the transcript, the thread was gone in a few frames as
/// the composer dropped, and hidden behind a workstream's bar: Eric on
/// Gridania, 2026-12-24). The offset stays TranscriptScroller's alone, so its
/// one move of a sent message to the top (#1436, #3962) is the same with this
/// or without it. Under Reduce Motion the row fades in where it belongs.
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
    /// A hosted test gives it longer: a CI Mac's keyboard can hold the main
    /// thread for seconds right after a send.
    nonisolated(unsafe) static var patience: TimeInterval = 0.6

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

/// Behind a composer's box, its size: where a sent bubble comes from, and
/// what carries it until it lands.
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
    /// The bubble comes up from behind the composer and stops just over it.
    static let emerge: CFTimeInterval = 0.2
    /// It hangs there, pulling the thread long, until the thread snaps.
    static let letGo: CFTimeInterval = 0.38
    /// From there to its row's place.
    static let travel: CFTimeInterval = 0.4
    /// Its row shows under it before the picture goes.
    static let settle: CFTimeInterval = 0.12
    /// How far over the composer the bubble stops first.
    static let hang: CGFloat = 14
    /// How far it has pulled away when the thread snaps.
    static let snap: CGFloat = 44
    /// How long the snapped ends take to melt back.
    static let melt: CFTimeInterval = 0.18
    /// The size it comes out at, a drop still filling.
    static let smallest: CGFloat = 0.7
    /// The composer's corners, which the thread stays clear of.
    static let corner: CGFloat = 30

    /// How much of itself the bubble has come out with, from 0 to 1.
    static func emerged(after elapsed: CFTimeInterval) -> CGFloat {
        1 - pow(1 - CGFloat(min(1, max(0, elapsed / emerge))), 3)
    }

    /// The bubble's distance over the composer until it lets go, less than 0
    /// while it's behind it. `resting` is that distance at its row's place: a
    /// message that stays close by isn't pulled further than it goes.
    static func gap(after elapsed: CFTimeInterval, height: CGFloat, resting: CGFloat) -> CGFloat {
        let hidden = height + 4
        guard elapsed >= emerge else { return -hidden + (hidden + hang) * emerged(after: elapsed) }
        let pulled = CGFloat(min(1, (elapsed - emerge) / (letGo - emerge)))
        return hang + (min(snap, max(hang, resting)) - hang) * pulled * pulled
    }

    /// How far the bubble is on its way to its row's place, from 0 to 1.
    static func travelled(sinceLetGo elapsed: CFTimeInterval) -> CGFloat {
        let left = 1 - CGFloat(min(1, max(0, elapsed / travel)))
        return 1 - left * left * left * (1 + 3 * (1 - left))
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

/// One message on its way out of the composer: a picture of its bubble and
/// the thread, on the composer, while its row waits unseen.
@MainActor
final class SentBubbleFlight {
    /// Hides the row until `end`, which the player always comes to, frames
    /// or none (`longest`).
    static let awayKey = "sentBubbleAway"
    /// Past this the message is just shown, wherever its bubble was.
    static let longest: CFTimeInterval = 2

    private(set) weak var cell: UIView?
    private weak var mark: UIView?
    private weak var origin: UIView?
    private weak var view: UIView?
    /// The bubble in its cell, kept for a row Hermes confirms on the way,
    /// which draws without its mark from then on.
    private var bubbleInCell: CGRect
    /// Ends at the composer's edge: what is below it is still inside.
    private let window = UIView()
    private let thread = CAShapeLayer()
    private let bubble = UIView()
    private var elapsed: CFTimeInterval = 0
    private var lastFrame: CFTimeInterval?
    /// When the thread snapped, and how far over the composer.
    private var letGo: (at: CFTimeInterval, gap: CGFloat)?
    private var letsGoEarly = false
    private var rowIsBack = false
    /// The row is on its own: its cell went to another row, or the player
    /// stopped, also in the middle of `step` (its picture's layout pass).
    private var hasEnded = false

    init(cell: UIView, mark: UIView, origin: UIView, view: UIView) {
        self.cell = cell
        self.mark = mark
        self.origin = origin
        self.view = view
        bubbleInCell = mark.convert(mark.bounds, to: cell)
        let away = CABasicAnimation(keyPath: "opacity")
        away.fromValue = 0
        away.toValue = 0
        // Not by a time of its own: one that ran out while the app hung
        // showed the message twice.
        away.fillMode = .forwards
        away.isRemovedOnCompletion = false
        cell.layer.add(away, forKey: Self.awayKey)
        window.isUserInteractionEnabled = false
        window.accessibilityElementsHidden = true
        window.clipsToBounds = true
        window.layer.addSublayer(thread)
        window.addSubview(bubble)
    }

    /// Another message comes out behind this one: it lets go now.
    func makeWay() { letsGoEarly = true }

    /// Half a screen of words doesn't hang from a thread: it moves up with
    /// the chat, as it is.
    static func canHang(_ height: CGFloat, in view: UIView) -> Bool { height <= view.bounds.height / 2 }

    private func findBubble(in cell: UIView) {
        if let mark, mark.isDescendant(of: cell) { bubbleInCell = mark.convert(mark.bounds, to: cell) }
    }

    /// Draws one frame. False once the row is on its own.
    func step(_ now: CFTimeInterval) -> Bool {
        guard !hasEnded, let cell, let origin, let view, cell.window != nil, origin.window != nil else { return false }
        // The first frame after the row was drawn, so there is something to
        // take a picture of. The row can have grown since the send (a photo
        // that finished loading): the transcript's own pass goes first, so
        // it's measured and drawn at one size and place. That pass can give
        // this cell to another row (`end`).
        if lastFrame == nil {
            view.layoutIfNeeded()
            findBubble(in: cell)
            guard !hasEnded, Self.canHang(bubbleInCell.height, in: view), takePicture(of: cell, onto: origin) else { return false }
        }
        // Sending keeps the main thread busy: a frame that comes late goes on
        // from where the last one was, rather than skip the thread.
        elapsed += min(1.0 / 30, max(0, now - (lastFrame ?? now)))
        lastFrame = now

        findBubble(in: cell)
        let composer = Self.shown(origin, in: view)
        // The row's place, from the composer's corner.
        var place = cell.convert(bubbleInCell, to: view)
        place.origin.x -= composer.minX
        place.origin.y += Self.scrollStillToShow(of: cell) - composer.minY

        let size = bubble.bounds.size
        let gap = SentBubbleThread.gap(after: elapsed, height: size.height, resting: -place.maxY)
        if letGo == nil, elapsed >= SentBubbleThread.letGo || (letsGoEarly && elapsed >= SentBubbleThread.emerge) {
            letGo = (elapsed, gap)
        }
        var bottom = -gap
        if let letGo {
            bottom = -letGo.gap + (place.maxY + letGo.gap) * SentBubbleThread.travelled(sinceLetGo: elapsed - letGo.at)
        }
        let box = CGRect(origin: .zero, size: origin.bounds.size)
        let out = CGRect(x: place.minX, y: bottom - size.height, width: size.width, height: size.height)
        let rightToLeft = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let grown = SentBubbleThread.smallest + (1 - SentBubbleThread.smallest) * SentBubbleThread.emerged(after: elapsed)
        let holds = SentBubbleThread.stand(bubble: out, composer: box, rightToLeft: rightToLeft)?.x ?? out.midX

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let up = -window.frame.minY
        bubble.transform = CGAffineTransform(scaleX: grown, y: grown)
        bubble.center = CGPoint(
            x: holds + (out.midX - holds) * grown - window.frame.minX,
            y: out.maxY - out.height * grown / 2 + up
        )
        thread.contentsScale = view.traitCollection.displayScale
        thread.position = CGPoint(x: -window.frame.minX, y: up)
        thread.fillColor = UIColor.conduitUserBubbleShade.resolvedColor(with: view.traitCollection).cgColor
        thread.path = SentBubbleThread.path(
            bubble: out, composer: box,
            melted: letGo.map { CGFloat((elapsed - $0.at) / SentBubbleThread.melt) }, rightToLeft: rightToLeft
        )
        CATransaction.commit()

        guard let letGo else { return true }
        let landed = elapsed - letGo.at - SentBubbleThread.travel
        if landed >= 0, !rowIsBack {
            rowIsBack = true
            let back = CABasicAnimation(keyPath: "opacity")
            back.fromValue = 0
            back.toValue = 1
            back.duration = SentBubbleThread.settle
            cell.layer.add(back, forKey: Self.awayKey)
        }
        return landed < SentBubbleThread.settle
    }

    /// The row shows, wherever the bubble was.
    func end() {
        // Once: its cell can carry another message by the second time.
        guard !hasEnded else { return }
        hasEnded = true
        // Its fade in too, a frame short of done: nothing covers it now.
        cell?.layer.removeAnimation(forKey: Self.awayKey)
        window.removeFromSuperview()
    }

    private func takePicture(of cell: UIView, onto origin: UIView) -> Bool {
        let source: UIView = (cell as? TranscriptCell)?.hosting?.view ?? cell
        let area = cell.convert(bubbleInCell, to: source)
        guard area.width > 0, area.height > 0 else { return false }
        let format = UIGraphicsImageRendererFormat(for: cell.traitCollection)
        format.opaque = false
        // The layers as they are: drawing the hierarchy after its updates
        // would commit the transcript's pass halfway (#3872).
        let picture = UIGraphicsImageRenderer(size: area.size, format: format).image { context in
            context.cgContext.translateBy(x: -area.minX, y: -area.minY)
            source.layer.render(in: context.cgContext)
        }
        // Drawing a layer first lays out what waits for it, the transcript
        // too, whose pass can give this cell to another row (`end`): nothing
        // would take the picture off the composer again.
        guard !hasEnded else { return false }
        let image = UIImageView(image: picture)
        image.frame = CGRect(origin: .zero, size: area.size)
        image.layer.cornerRadius = min(21, area.height / 2)
        image.layer.cornerCurve = .continuous
        image.clipsToBounds = true
        bubble.bounds = image.frame
        bubble.addSubview(image)
        let reach: CGFloat = 3000
        window.frame = CGRect(x: -reach / 2, y: -reach, width: reach, height: reach + 3)
        origin.addSubview(window)
        return true
    }

    /// How far the transcript still shows from its offset, while a bar's or
    /// the keyboard's animation moves it (`applyInsets`): Core Animation runs
    /// that one. Its own scrolling sets the offset frame by frame.
    private static func scrollStillToShow(of cell: UIView) -> CGFloat {
        guard let layer = cell.superview?.layer, let shown = layer.presentation(),
              layer.animationKeys()?.contains(where: { $0.hasPrefix("bounds") }) == true else { return 0 }
        return layer.bounds.minY - shown.bounds.minY
    }

    /// Where `origin` shows now: the composer is on its way down as the
    /// keyboard goes, and comes to rest after a send.
    static func shown(_ origin: UIView, in view: UIView) -> CGRect {
        guard let layer = origin.layer.presentation(), let into = view.layer.presentation() else {
            return origin.convert(origin.bounds, to: view)
        }
        return layer.convert(layer.bounds, to: into)
    }
}

/// Plays the messages sent from a transcript's composer, a frame at a time.
@MainActor
final class SentBubbleDripPlayer: NSObject {
    private var flights: [SentBubbleFlight] = []
    private(set) var link: CADisplayLink?
    private weak var scene: UIWindowScene?
    /// A message is on its way.
    var isPlaying: Bool { !flights.isEmpty }

    override init() {
        super.init()
        // iOS stops drawing frames for an app that's left, and drops its
        // layers' animations: a message on its way then would hang over its
        // own row until the app is back.
        NotificationCenter.default.addObserver(
            self, selector: #selector(sceneLeft(_:)), name: UIScene.willDeactivateNotification, object: nil
        )
    }

    @objc private func sceneLeft(_ note: Notification) {
        if let scene = note.object as? UIScene, scene === self.scene { stop() }
    }

    /// Takes the message drawn in `cell`, a row of the transcript in `view`,
    /// out of the composer at `origin`. False when the bubble or the composer
    /// isn't laid out yet.
    @discardableResult
    func play(cell: UIView, origin: UIView?, in view: UIView, reduceMotion: Bool) -> Bool {
        if reduceMotion {
            stop()
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = 0.14
            cell.layer.add(fade, forKey: SentBubbleFlight.awayKey)
            return true
        }
        // Sent as the app is left, or from outside it: it's just there.
        guard let scene = view.window?.windowScene, scene.activationState == .foregroundActive else { return true }
        // The row's SwiftUI makes the mark as it draws.
        cell.layoutIfNeeded()
        // That can run the transcript's own pass, which plays the message
        // waiting for it: this one, already on its way.
        guard !flights.contains(where: { $0.cell === cell }) else { return true }
        guard let origin, origin.window != nil, !origin.bounds.isEmpty,
              let mark = SentBubbleMark.find(in: cell), !mark.bounds.isEmpty else { return false }
        guard SentBubbleFlight.canHang(mark.bounds.height, in: view) else { return true }
        self.scene = scene
        flights.forEach { $0.makeWay() }
        let flight = SentBubbleFlight(cell: cell, mark: mark, origin: origin, view: view)
        flights.append(flight)
        // By the clock, not by a frame: iOS can stop sending those, and the
        // message would stay hidden under its own picture (seen on a
        // simulator just booted).
        DispatchQueue.main.asyncAfter(deadline: .now() + SentBubbleFlight.longest) { [weak self, weak flight] in
            guard let self, let flight, self.flights.contains(where: { $0 === flight }) else { return }
            flight.end()
            self.flights.removeAll { $0 === flight }
            if self.flights.isEmpty { self.rest() }
        }
        if link == nil {
            let link = CADisplayLink(target: self, selector: #selector(draw(_:)))
            link.add(to: .main, forMode: .common)
            self.link = link
        }
        return true
    }

    /// Every message at its row's place, now.
    func stop() {
        flights.forEach { $0.end() }
        flights = []
        rest()
    }

    /// A cell given to another row doesn't stay away for the last one's.
    func forget(_ cell: UIView) {
        flights.filter { $0.cell === cell }.forEach { $0.end() }
        flights.removeAll { $0.cell === cell }
        cell.layer.removeAnimation(forKey: SentBubbleFlight.awayKey)
        if flights.isEmpty { rest() }
    }

    private func rest() {
        link?.invalidate()
        link = nil
    }

    @objc private func draw(_ link: CADisplayLink) {
        // Over a copy, never inside a change to `flights`: a flight's first
        // frame can run the transcript's layout pass, which comes back here
        // for each cell it takes (`forget`). Swift ends the app when that
        // reads `flights` while `removeAll` holds it (issue 5467).
        for flight in flights where !flight.step(link.targetTimestamp) {
            flight.end()
            flights.removeAll { $0 === flight }
        }
        if flights.isEmpty { rest() }
    }
}
