import SwiftUI
import TipKit

/// Conduit's tips take turns (Eric, 2026-12-05: the avatar shape's tip never
/// showed for him, under the plugin update notice). A tip's card shows only
/// when TipKit would show it, its place is on screen, no tip ahead of it in
/// `order` is showing, and nothing lies over the main screen's top (the
/// plugin update notice, a Needs you banner, a crash report's offer, Hermes'
/// settings changes, a calendar change). Until then its TipView isn't drawn,
/// so TipKit never counts it as seen under a banner. Conduit for desktop's
/// tips (`state/tips.ts`) take turns in the same order.
@MainActor
@Observable
final class TipQueue {
    static let shared = TipQueue()

    /// Every tip, in the order they take turns when two could show.
    nonisolated static let order: [String] = [BotsHomeGesturesTip().id, AvatarShapeTip().id]

    /// Something is drawn over the main screen's top (RootView's banners).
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
    @State private var isReady = false

    func body(content: Content) -> some View {
        // A zero-size anchor keeps the place's lifetime (and so its watch of
        // TipKit) while the card waits.
        ZStack(alignment: .top) {
            Color.clear.frame(width: 0, height: 0).allowsHitTesting(false)
            if TipQueue.shared.shows(tip.id) {
                content
            }
        }
        .task {
            for await shouldDisplay in tip.shouldDisplayUpdates {
                guard shouldDisplay != isReady else { continue }
                isReady = shouldDisplay
                TipQueue.shared.setReady(tip.id, shouldDisplay)
            }
        }
        .onDisappear {
            if isReady { TipQueue.shared.setReady(tip.id, false) }
            isReady = false
        }
    }
}
