//
//  NavigationBarKeeper.swift
//  Conduit
//
//  Brings a chat's navigation bar back when a swipe back that was let go
//  (the stack's edge swipe, or iOS 18's zoom dismissals: its leading-edge
//  pan, swipe down and pinch) left it hidden. On iOS 27 a Bot Chat or a
//  room grown out of its portrait that started to shrink home and was let
//  go kept the bar the zoom had faded out (its alpha left at 0, the bar
//  itself not hidden), so its title, Back and ⋯ were gone until it was
//  reopened (Eric 2026-11-06: a group chat lost its top menus after some
//  scrolling; every let-go swipe on an iOS 27.2 simulator, none on 26.5).
//  A bar left hidden is shown again too.
//
//  It looks again when the app comes back to the front and when the page
//  changes size: on an iPhone Duo unfolded in landscape, a chat's list
//  toggle, Back and ⋯ (in the side status strip there) were sometimes gone
//  after a trip to another app until the view changed (issue 3590). iOS
//  lays a backgrounded app out again at other sizes for its snapshots, and
//  nothing put the bar back on the way in.
//

import SwiftUI
import UIKit

/// Put behind a pushed screen that always shows its navigation bar. Each
/// time one of its system back swipes ends, the app comes back to the
/// front or the screen changes size, once any transition has settled, a
/// screen still on top of its stack whose bar is hidden or faded out gets
/// the bar back. It never hides a bar, and leaves one a finished pop took away.
struct NavigationBarKeeper: UIViewRepresentable {
    func makeUIView(context: Context) -> KeeperView {
        KeeperView()
    }

    func updateUIView(_ view: KeeperView, context: Context) {}

    static func dismantleUIView(_ view: KeeperView, coordinator: ()) {
        view.stopWatching()
    }

    final class KeeperView: UIView {
        /// The swipes this view listens to, weakly: the zoom's go with the
        /// page, the stack's outlive it.
        private let watched = NSHashTable<UIGestureRecognizer>.weakObjects()
        private(set) weak var page: UIViewController?
        /// The page's stack, kept: while a zoom's dismissal runs, the page is
        /// out of it, so it has no navigationController when the finger
        /// lifts (iOS 27.2 simulator).
        private weak var navigation: UINavigationController?
        /// The size the page was last laid out at, so a new one looks again.
        private var laidOutSize: CGSize = .zero
        /// One look after a return or a resize, however many arrive at once;
        /// a return's look wins, for its trace line.
        private var pendingLook: (look: Look, work: DispatchWorkItem)?
        /// How long after a return or a resize the keeper looks: SwiftUI
        /// lays the bar out again on the same turns, and the look comes after.
        static let settleDelay: TimeInterval = 0.3

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isHidden = true
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { stopWatching() } else { watch() }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            // Laid out behind the page, the keeper takes its size: a fold,
            // a turn or a snapshot's size on the way back.
            let size = bounds.size
            guard size != laidOutSize else { return }
            let first = laidOutSize == .zero
            laidOutSize = size
            if !first, window != nil { lookSoon(.resized) }
        }

        @objc private func appBecameActive() {
            lookSoon(.cameBack)
        }

        /// Why the keeper looks, for its trace line.
        enum Look: String {
            case swipe = "after a back swipe"
            case cameBack = "on coming back to the app"
            case resized = "after a resize"
        }

        private func lookSoon(_ asked: Look) {
            let look = pendingLook?.look == .cameBack ? .cameBack : asked
            pendingLook?.work.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.pendingLook = nil
                self?.afterTransition(look)
            }
            pendingLook = (look, work)
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleDelay, execute: work)
        }

        private func watch(retriesLeft: Int = SystemBackSwipeGate.GateView.retries) {
            guard window != nil else { return }
            guard let page = SystemBackSwipeGate.pushedPage(of: self) else {
                // Shown with its push: the stack may not hold the page yet.
                if retriesLeft > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + SystemBackSwipeGate.GateView.retryDelay) { [weak self] in
                        self?.watch(retriesLeft: retriesLeft - 1)
                    }
                }
                return
            }
            self.page = page
            if let navigation = page.navigationController { self.navigation = navigation }
            NotificationCenter.default.removeObserver(self, name: UIApplication.didBecomeActiveNotification, object: nil)
            NotificationCenter.default.addObserver(
                self, selector: #selector(appBecameActive),
                name: UIApplication.didBecomeActiveNotification, object: nil
            )
            for recognizer in SystemBackSwipeGate.systemBackSwipes(of: page) where !watched.contains(recognizer) {
                watched.add(recognizer)
                recognizer.addTarget(self, action: #selector(swipeChanged(_:)))
            }
            // The zoom adds its dismissals as the push ends, and the page is
            // on top of the stack only then: look again.
            page.transitionCoordinator?.animate(alongsideTransition: nil) { [weak self] _ in
                self?.watch(retriesLeft: 0)
            }
        }

        func stopWatching() {
            NotificationCenter.default.removeObserver(self, name: UIApplication.didBecomeActiveNotification, object: nil)
            pendingLook?.work.cancel()
            pendingLook = nil
            for recognizer in watched.allObjects {
                recognizer.removeTarget(self, action: #selector(swipeChanged(_:)))
            }
            watched.removeAllObjects()
        }

        /// Whether the keeper hears this swipe end.
        func watches(_ recognizer: UIGestureRecognizer) -> Bool {
            watched.contains(recognizer)
        }

        @objc private func swipeChanged(_ recognizer: UIGestureRecognizer) {
            switch recognizer.state {
            case .ended, .cancelled, .failed:
                swipeEnded()
            default:
                break
            }
        }

        /// The transition a swipe drives finishes or cancels after the
        /// finger lifts: look once it has.
        func swipeEnded() {
            DispatchQueue.main.async { [weak self] in self?.afterTransition(.swipe) }
        }

        /// Waits out a transition still running, then looks.
        private func afterTransition(_ look: Look, retriesLeft: Int = 20) {
            guard let navigation else { return }
            if let coordinator = navigation.transitionCoordinator {
                coordinator.animate(alongsideTransition: nil) { [weak self] _ in
                    // SwiftUI sets the bar as the transition ends too.
                    DispatchQueue.main.async { self?.restoreBar(look) }
                }
            } else if navigation.topViewController !== page, retriesLeft > 0 {
                // A zoom's dismissal takes the page out of the stack while
                // it runs and puts it back as it's let go: look again, for
                // about a second, before taking it for a finished pop.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    self?.afterTransition(look, retriesLeft: retriesLeft - 1)
                }
            } else {
                restoreBar(look)
            }
        }

        /// The page still on top of its stack with its bar hidden or faded
        /// out: the bar comes back. On a return to the app the bar's state
        /// is traced even when it's fine, so a report of missing buttons
        /// says whether the bar or its items went (issue 3590).
        func restoreBar(_ look: Look = .swipe) {
            guard let page, let navigation = page.navigationController ?? navigation,
                  navigation.topViewController === page else { return }
            let bar = navigation.navigationBar
            let hidden = navigation.isNavigationBarHidden
            let viewHidden = !hidden && bar.isHidden
            let faded = bar.alpha < 1
            let item = page.navigationItem
            // The bar's size and item counts, so a trace for issue 3590 shows
            // whether the items were gone as well as the bar.
            let shape = String(
                format: "%.0fx%.0f, %d leading and %d trailing items",
                bar.bounds.width, bar.bounds.height,
                item.leftBarButtonItems?.count ?? 0, item.rightBarButtonItems?.count ?? 0
            )
            guard hidden || viewHidden || faded else {
                if look == .cameBack {
                    ChatViewportTrace.shared.log("navigation bar shown on coming back: \(shape)")
                }
                return
            }
            let state = hidden ? "hidden" : viewHidden ? "view hidden" : String(format: "at alpha %.2f", bar.alpha)
            ChatViewportTrace.shared.log(
                look == .cameBack
                    ? "navigation bar \(state) \(look.rawValue), shown again: \(shape)"
                    : "navigation bar \(state) \(look.rawValue), shown again"
            )
            if hidden { navigation.setNavigationBarHidden(false, animated: false) }
            if viewHidden { bar.isHidden = false }
            bar.alpha = 1
        }
    }
}
