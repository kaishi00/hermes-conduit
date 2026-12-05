import SwiftUI
import TipKit

/// Conduit's tips take turns (Eric, 2026-12-05: the avatar shape's tip never
/// showed for him, under the plugin update notice). A tip's card shows only
/// when TipKit would show it, its place is on screen (its tab shown, nothing
/// pushed over it), no tip ahead of it in
/// `order` is showing, and nothing lies over the main screen's top (the
/// plugin update notice, a Needs you banner, a crash report's offer, Hermes'
/// settings changes, a calendar change, a call's screen). Until then its TipView isn't drawn,
/// so TipKit never counts it as seen under a banner. Conduit for desktop's
/// tips (`state/tips.ts`) take turns in the same order.
@MainActor
@Observable
final class TipQueue {
    static let shared = TipQueue()

    /// Every tip, in the order they take turns when two could show.
    nonisolated static let order: [String] = [BotsHomeGesturesTip().id, AvatarShapeTip().id]

    /// Something covers the main screen: a banner over its top (RootView's
    /// overlay taking any height) or a call's screen over all of it.
    var mainScreenCovered = false

    /// Tips TipKit would show now whose place is on screen, by id, each with
    /// how many places hold it.
    private var ready: [String: Int] = [:]

    /// Whether `id`'s card shows now.
    func shows(_ id: String) -> Bool {
        Self.turn(ready: Set(ready.filter { $0.value > 0 }.keys), covered: mainScreenCovered) == id
    }

    func setReady(_ id: String, _ isReady: Bool) {
        ready[id, default: 0] += isReady ? 1 : -1
        if ready[id, default: 0] <= 0 { ready[id] = nil }
    }

    /// The tip whose turn it is of those `ready`, or nil while the main
    /// screen is covered. A tip missing from `order` goes after those in it.
    nonisolated static func turn(ready: Set<String>, covered: Bool) -> String? {
        guard !covered else { return nil }
        return order.first(where: ready.contains) ?? ready.sorted().first
    }
}

extension View {
    /// Draws this tip's card (a TipView of `tip`) only in its turn (TipQueue).
    func queuedTip<T: Tip>(_ tip: T) -> some View {
        modifier(QueuedTip(tip: tip))
    }
}

private struct QueuedTip<T: Tip>: ViewModifier {
    let tip: T
    @Environment(\.v2Shell) private var shell
    /// What TipKit says of the tip now.
    @State private var shouldDisplay = false
    /// What this place told the queue: ready or not.
    @State private var told = false

    /// The place is on screen: its tab is the one shown (a visited tab stays
    /// made behind it, at no opacity) and nothing is pushed over its root.
    private var placeShown: Bool { shell.isTabActive && !shell.isRootCovered }

    func body(content: Content) -> some View {
        // The ZStack stays while the card waits, so its task and its
        // disappearance still tell the queue; the zero-size clear keeps it
        // from collapsing to nothing when the card isn't drawn.
        ZStack(alignment: .top) {
            Color.clear.frame(width: 0, height: 0).allowsHitTesting(false)
            if placeShown, TipQueue.shared.shows(tip.id) {
                content
            }
        }
        .task {
            for await should in tip.shouldDisplayUpdates {
                shouldDisplay = should
                tell(should && placeShown)
            }
        }
        .onChange(of: placeShown) { _, shown in tell(shouldDisplay && shown) }
        .onDisappear { tell(false) }
    }

    private func tell(_ ready: Bool) {
        guard ready != told else { return }
        told = ready
        TipQueue.shared.setReady(tip.id, ready)
    }
}
