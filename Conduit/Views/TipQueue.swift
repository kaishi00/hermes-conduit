import SwiftUI
import TipKit

/// Conduit's tips take turns (Eric, 2026-12-05: the avatar shape's tip never
/// showed for him, under the plugin update notice). A tip's card shows only
/// when its place is ready (TipQueue.placeReady: TipKit would show the tip,
/// its tab is the one shown with nothing pushed over it, and nothing covers
/// its window's main screen: a banner over its top, such as the plugin update
/// notice, Needs you, a crash report's offer, Hermes' settings changes or a
/// calendar change, or a call's screen) and no tip ahead of it in `order` has
/// a ready place. Until then its TipView isn't drawn, so TipKit never counts
/// it as seen under a banner. Covering is each window's own, so a banner in
/// one window doesn't hold a tip in another. Conduit for desktop's tips
/// (`state/tips.ts`) take turns in the same order.
@MainActor
@Observable
final class TipQueue {
    static let shared = TipQueue()

    /// Every tip, in the order they take turns when two could show: the one
    /// in a panel the person opened first, then the Workstreams guide's
    /// offer in the chat (WorkstreamsGuide), then those in the Bots list.
    nonisolated static let order: [String] = [
        HelperModelTip.id, WorkstreamsGuide.id, BotsHomeGesturesTip().id, AvatarShapeTip().id
    ]

    /// Ready places, by tip id, each with how many places hold it.
    private var ready: [String: Int] = [:]
    /// A guide is open in the chat: the tips wait.
    private var guideOpen = false

    func setGuideOpen(_ isOpen: Bool) {
        if guideOpen != isOpen { guideOpen = isOpen }
    }

    /// Whether `id`'s card shows now (its place still has to be ready).
    func shows(_ id: String) -> Bool {
        !guideOpen && Self.turn(ready: Set(ready.keys)) == id
    }

    func setReady(_ id: String, _ isReady: Bool) {
        ready[id, default: 0] += isReady ? 1 : -1
        if ready[id, default: 0] <= 0 { ready[id] = nil }
    }

    /// The tip whose turn it is of those with a ready place. A tip missing
    /// from `order` goes after those in it.
    nonisolated static func turn(ready: Set<String>) -> String? {
        order.first(where: ready.contains) ?? ready.sorted().first
    }

    /// Whether a place can show its tip: TipKit would show it, its tab is
    /// shown (a visited tab stays made behind it at no opacity), nothing is
    /// pushed over its root, and nothing covers its window's main screen.
    /// Outside the V2 shell (the drawer), the shell's defaults read as
    /// shown and uncovered, so only covering holds a tip there.
    nonisolated static func placeReady(shouldDisplay: Bool, tabActive: Bool, rootCovered: Bool, screenCovered: Bool) -> Bool {
        shouldDisplay && tabActive && !rootCovered && !screenCovered
    }

    /// Whether a bot's Work panel can show a tip in its open list: that list
    /// is the one shown, its tab too, and no banner lies over it. Only the
    /// panel beside a chat lies under one: the Bot Overview's sheet is above.
    nonisolated static func panelReady(openListShown: Bool, tabActive: Bool, besideChat: Bool, screenCovered: Bool) -> Bool {
        openListShown && tabActive && !(besideChat && screenCovered)
    }
}

private struct TipsCoveredKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Something covers this window's main screen: a banner over its top
    /// (RootView's overlay taking any height) or a call's screen. Tips wait
    /// (TipQueue).
    var tipsCovered: Bool {
        get { self[TipsCoveredKey.self] }
        set { self[TipsCoveredKey.self] = newValue }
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
    @Environment(\.tipsCovered) private var screenCovered
    /// What TipKit says of the tip now.
    @State private var shouldDisplay = false
    /// What this place told the queue: ready or not.
    @State private var told = false

    private var placeReady: Bool {
        TipQueue.placeReady(shouldDisplay: shouldDisplay, tabActive: shell.isTabActive,
                            rootCovered: shell.isRootCovered, screenCovered: screenCovered)
    }

    func body(content: Content) -> some View {
        // The ZStack stays while the card waits, so its task and its
        // disappearance still tell the queue; the zero-size clear keeps it
        // from collapsing to nothing when the card isn't drawn.
        ZStack(alignment: .top) {
            Color.clear.frame(width: 0, height: 0).allowsHitTesting(false)
            if placeReady, TipQueue.shared.shows(tip.id) {
                content
            }
        }
        // The task only records TipKit's answer: its copy of this view keeps
        // the environment it started with, so the queue is told from
        // onChange, which reads the cover and the tab as they are now.
        .task {
            for await should in tip.shouldDisplayUpdates {
                shouldDisplay = should
            }
        }
        .onChange(of: placeReady) { _, ready in tell(ready) }
        .onDisappear { tell(false) }
    }

    private func tell(_ ready: Bool) {
        guard ready != told else { return }
        told = ready
        TipQueue.shared.setReady(tip.id, ready)
    }
}
