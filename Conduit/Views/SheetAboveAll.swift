//
//  SheetAboveAll.swift
//  Conduit
//
//  A root sheet that also shows while another sheet is up.
//

import SwiftUI
import UIKit

extension View {
    /// A sheet the app opens from outside (a Link invite, a room invite or
    /// approval whose notification was tapped, a sign-in code link), shown
    /// even while another sheet is already up. A root view's own `.sheet`
    /// can't present then, so the item would wait unseen until that sheet
    /// closed. With nothing else up it's SwiftUI's own sheet; with a sheet up
    /// it goes over the topmost one, which stays underneath.
    func sheetAboveAll<Item: Identifiable, Sheet: View>(
        item: Binding<Item?>,
        @ViewBuilder content: @escaping (Item) -> Sheet
    ) -> some View {
        modifier(SheetAboveAll(item: item, sheet: content))
    }

    /// Attaches a long-press context menu only when `shown` is true, so a long
    /// press never pops an empty menu.
    @ViewBuilder
    func conduitContextMenu<Items: View>(when shown: Bool, @ViewBuilder menuItems: () -> Items) -> some View {
        if shown {
            contextMenu(menuItems: menuItems)
        } else {
            self
        }
    }

    /// Attaches a long-press context menu only when `value` is non-nil.
    @ViewBuilder
    func conduitContextMenu<Value, Items: View>(for value: Value?, @ViewBuilder menuItems: (Value) -> Items) -> some View {
        if let value {
            contextMenu { menuItems(value) }
        } else {
            self
        }
    }
}

private struct SheetAboveAll<Item: Identifiable, Sheet: View>: ViewModifier {
    @Binding var item: Item?
    let sheet: (Item) -> Sheet
    @State private var host = SheetAboveAllHost()
    /// What the root sheet shows. It keeps showing it when a newer item goes
    /// over the top: swapping or dropping it there would take down whatever
    /// is stacked above it (UIKit dismisses a sheet with all above it).
    @State private var rootItem: Item?

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(
                get: { rootItem },
                set: { shown in
                    guard shown == nil else { rootItem = shown; return }
                    // Closed: the item is done with, unless a newer one took its place.
                    let gone = rootItem.map { AnyHashable($0.id) }
                    rootItem = nil
                    if item.map({ AnyHashable($0.id) }) == gone { item = nil }
                }
            )) { shown in
                sheet(shown)
            }
            .onChange(of: item.map { AnyHashable($0.id) }, initial: true) { _, id in
                follow(id)
            }
    }

    private func follow(_ id: AnyHashable?) {
        guard let id, let item else {
            host.close()
            rootItem = nil
            return
        }
        // Back to the one the root sheet still shows (the one over it closed).
        guard rootItem.map({ AnyHashable($0.id) }) != id else { return }
        switch host.route(for: id) {
        case .root:
            rootItem = item
        case .overTop:
            guard host.shownID != id else { return }
            let binding = $item
            let root = $rootItem
            host.show(id: id, kind: String(describing: Item.self), view: sheet(item)) { tookDown in
                guard binding.wrappedValue.map({ AnyHashable($0.id) }) == id else { return }
                // The sheet under it closed (its own Done, say) and UIKit took
                // this one down with it: nothing answered it, so it's still the
                // item and shows again, now over whatever is left (issue 2348).
                guard !tookDown else { return follow(id) }
                // Closed over there (swiped down, or the sheet dismissed itself):
                // the item is done with, unless a newer one took its place. One
                // the root sheet still shows becomes the item again.
                binding.wrappedValue = root.wrappedValue
            }
        }
    }
}

/// Where each item shows, decided once when it arrives, and the controller
/// that holds one shown over another sheet. Not observed: nothing on screen
/// reads it.
@MainActor
final class SheetAboveAllHost {
    enum Route { case root, overTop }

    private var decided: (id: AnyHashable, route: Route)?
    private weak var controller: UIViewController?
    private(set) var shownID: AnyHashable?

    /// The route for `id`: over the top when any sheet was up as it
    /// arrived. Kept while it shows, so the root sheet it becomes doesn't
    /// count as another sheet up.
    func route(for id: AnyHashable) -> Route {
        if let decided, decided.id == id { return decided.route }
        // A root sheet still showing an earlier item counts as a sheet up:
        // the new one goes over it, and it stays.
        let route: Route = Self.topPresenter()?.presentingViewController != nil ? .overTop : .root
        if shownID != nil, shownID != id { close() }
        decided = (id, route)
        return route
    }

    /// `closed` is told whether it went because the sheet it was shown over
    /// closed: UIKit dismisses a sheet with all above it, so the lower
    /// sheet's own Done takes this one down too, unanswered. Then it's
    /// called once that sheet has gone, so the item can show again.
    func show<Sheet: View>(
        id: AnyHashable,
        kind: String,
        view: Sheet,
        closed: @escaping @MainActor (_ tookDown: Bool) -> Void
    ) {
        // Each window's root has this modifier: the first to show an item
        // shows it, once.
        let key = "\(kind)|\(id)"
        guard !Self.showing.contains(key), let presenter = Self.topPresenter() else { return }
        // The sheet it goes over, once presented: gone or going when this
        // one disappears means it was taken down with it.
        weak var below: UIViewController?
        let hosting = UIHostingController(rootView: view.onDisappear { [weak self] in
            // Runs however it closed: by a swipe, its own dismiss, close(),
            // or the sheet under it closing.
            let under = below
            Task { @MainActor in
                let tookDown = under.map { $0.presentingViewController == nil || $0.isBeingDismissed } ?? false
                Self.showing.remove(key)
                // Gone, so the same item can show again; a newer one keeps its own.
                // (Its controller too, so the presentation check doesn't
                // take a quick swipe for a refusal and show it again.)
                if let self, self.shownID == id {
                    self.shownID = nil
                    self.decided = nil
                    self.controller = nil
                }
                // Shown again only once the sheet under it has finished going.
                if tookDown, let coordinator = under?.transitionCoordinator {
                    coordinator.animate(alongsideTransition: nil) { _ in Task { @MainActor in closed(true) } }
                } else {
                    closed(tookDown)
                }
            }
        })
        Self.showing.insert(key)
        controller = hosting
        shownID = id
        func present(retrying: Bool) {
            // The top again: what was going may have gone, or another sheet come.
            guard self.controller === hosting else {
                Self.showing.remove(key)
                return
            }
            guard let top = Self.topPresenter() else {
                // No window to show it in: forget it, so it can show again.
                Self.showing.remove(key)
                self.controller = nil
                self.shownID = nil
                self.decided = nil
                closed(false)
                return
            }
            // Only a sheet can take it down by closing; the window's root can't.
            below = top.presentingViewController != nil ? top : nil
            top.present(hosting, animated: true)
            // UIKit refuses a presentation it can't make now (no callback,
            // no onDisappear): try once more from the top, then forget it.
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard hosting.presentingViewController == nil, !hosting.isBeingPresented else { return }
                guard let self, self.controller === hosting else {
                    Self.showing.remove(key)
                    return
                }
                if retrying { return present(retrying: false) }
                Self.showing.remove(key)
                self.controller = nil
                self.shownID = nil
                closed(false)
            }
        }
        // One this replaced is still animating away (close()): present once it's gone.
        if let going = presenter.presentedViewController, going.isBeingDismissed,
           let coordinator = going.transitionCoordinator {
            coordinator.animate(alongsideTransition: nil) { _ in Task { @MainActor in present(retrying: true) } }
        } else {
            present(retrying: true)
        }
    }

    private static var showing: Set<String> = []

    /// Takes down the one shown over the top, if any, and forgets the route.
    func close() {
        decided = nil
        shownID = nil
        // Dismissing it would take down whatever came up over it too (a room
        // approval over an invite), so with something above it stays: the
        // person closes it themselves, and its item is no longer the binding's.
        if let controller, controller.presentingViewController != nil, !controller.isBeingDismissed,
           controller.presentedViewController == nil {
            controller.dismiss(animated: true)
        }
        controller = nil
    }

    /// The topmost presented controller of the active window, or its root
    /// when nothing is presented.
    static func topPresenter() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.session.role == .windowApplication }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let window = scene?.windows.first(where: \.isKeyWindow) ?? scene?.windows.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }
}
