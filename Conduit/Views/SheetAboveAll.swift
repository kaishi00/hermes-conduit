//
//  SheetAboveAll.swift
//  Conduit
//
//  A root sheet that also shows while another sheet is up.
//

import Observation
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
        preferredColorScheme: ColorScheme? = nil,
        @ViewBuilder content: @escaping (Item) -> Sheet
    ) -> some View {
        modifier(SheetAboveAll(item: item, preferredColorScheme: preferredColorScheme, sheet: content))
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

/// Root SwiftUI environment values propagated into an `.overTop`
/// `UIHostingController`, which otherwise starts with a fresh SwiftUI root
/// environment disconnected from `ConduitApp`.
struct SheetAboveAllEnvironment: Equatable {
    var locale: Locale
    /// `nil` when following System appearance (leaves UIKit's
    /// `overrideUserInterfaceStyle` at `.unspecified` so live system Light/Dark
    /// switches still propagate).
    var preferredColorScheme: ColorScheme?
    var conduitAccent: ConduitAccent
    var conduitBackgroundOwner: ConduitBackgroundOwner?

    var userInterfaceStyle: UIUserInterfaceStyle {
        switch preferredColorScheme {
        case .dark: return .dark
        case .light: return .light
        case nil: return .unspecified
        @unknown default: return .unspecified
        }
    }
}

@MainActor
final class SheetAboveAllEnvironmentBox: ObservableObject {
    @Published var environment: SheetAboveAllEnvironment
    let closer = SheetAboveAllCloser()

    init(_ environment: SheetAboveAllEnvironment) {
        self.environment = environment
    }
}

/// Closes the `.overTop` sheet a view is in, safe to call again; there's none in any other
/// (`@Environment(SheetAboveAllCloser.self) var closer: SheetAboveAllCloser?`). SwiftUI's own `dismiss()`, called
/// while that sheet is already going, goes on to close the sheet under it.
@MainActor
@Observable
final class SheetAboveAllCloser {
    /// The sheet this is for, once it's made.
    @ObservationIgnored weak var controller: UIViewController?

    /// Closes this sheet and whatever is over it, never the one under it: nothing once it's going or gone.
    func close() {
        guard let controller, !controller.isBeingDismissed, let under = controller.presentingViewController else { return }
        under.dismiss(animated: true)
    }
}

private struct SheetAboveAllRoot<Content: View>: View {
    @ObservedObject var box: SheetAboveAllEnvironmentBox
    let content: Content

    var body: some View {
        content
            .environment(\.locale, box.environment.locale)
            .preferredColorScheme(box.environment.preferredColorScheme)
            .environment(\.conduitAccent, box.environment.conduitAccent)
            .environment(\.conduitBackgroundOwner, box.environment.conduitBackgroundOwner)
            .environment(box.closer)
            .tint(.conduitAccent)
    }
}

/// Hosting controller for `.overTop` presentations: tracks dismissal through
/// UIKit lifecycle (`viewDidDisappear` gated on actual dismissal) and
/// `UIAdaptivePresentationControllerDelegate` instead of SwiftUI `onDisappear`
/// (which can fire on child navigation or nested presentation).
@MainActor
final class SheetAboveAllHostingController<Content: View>: UIHostingController<Content>, UIAdaptivePresentationControllerDelegate {
    private var onDismiss: (() -> Void)?
    private var hasNotifiedDismiss = false

    init(rootView: Content, onDismiss: @escaping () -> Void) {
        self.onDismiss = onDismiss
        super.init(rootView: rootView)
    }

    @available(*, unavailable)
    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        handleDismissalIfGone(
            isBeingDismissed: isBeingDismissed,
            hasPresenter: presentingViewController != nil
        )
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        notifyDismissedIfNeeded()
    }

    func handleDismissalIfGone(isBeingDismissed: Bool, hasPresenter: Bool) {
        if isBeingDismissed || !hasPresenter {
            notifyDismissedIfNeeded()
        }
    }

    private func notifyDismissedIfNeeded() {
        guard !hasNotifiedDismiss else { return }
        hasNotifiedDismiss = true
        let callback = onDismiss
        onDismiss = nil
        callback?()
    }
}

private struct SheetAboveAll<Item: Identifiable, Sheet: View>: ViewModifier {
    @Binding var item: Item?
    let preferredColorScheme: ColorScheme?
    let sheet: (Item) -> Sheet
    @Environment(\.locale) private var locale
    @Environment(\.conduitAccent) private var conduitAccent
    @Environment(\.conduitBackgroundOwner) private var conduitBackgroundOwner
    @State private var host = SheetAboveAllHost()
    /// What the root sheet shows. It keeps showing it when a newer item goes
    /// over the top: swapping or dropping it there would take down whatever
    /// is stacked above it (UIKit dismisses a sheet with all above it).
    @State private var rootItem: Item?

    private var currentEnvironment: SheetAboveAllEnvironment {
        SheetAboveAllEnvironment(
            locale: locale,
            preferredColorScheme: preferredColorScheme,
            conduitAccent: conduitAccent,
            conduitBackgroundOwner: conduitBackgroundOwner
        )
    }

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(
                get: { rootItem },
                set: { shown in
                    guard shown == nil else { rootItem = shown; return }
                    // Closed: the item is done with, unless a newer one took its place.
                    item = SheetAboveAllBinding.afterRootClosed(root: rootItem, current: item)
                    rootItem = nil
                }
            )) { shown in
                sheet(shown)
            }
            .onChange(of: currentEnvironment, initial: true) { _, env in
                host.updateEnvironment(env)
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
            host.show(
                id: id,
                kind: String(describing: Item.self),
                environment: currentEnvironment,
                view: sheet(item)
            ) { tookDown in
                guard SheetAboveAllBinding.tookDown(current: binding.wrappedValue, closing: id) else { return }
                // The sheet under it closed (its own Done, say) and UIKit took
                // this one down with it: nothing answered it, so it's still the
                // item and shows again, now over whatever is left (issue 2348).
                guard !tookDown else { return follow(id) }
                // Closed over there (swiped down, or the sheet dismissed itself):
                // the item is done with, unless a newer one took its place. One
                // the root sheet still shows becomes the item again.
                binding.wrappedValue = SheetAboveAllBinding.afterOverTopClosed(current: binding.wrappedValue, closing: id, root: root.wrappedValue)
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

    private struct LiveSheet {
        weak var controller: UIViewController?
        let environmentBox: SheetAboveAllEnvironmentBox
    }

    private(set) var decided: (id: AnyHashable, route: Route)?
    private weak var controller: UIViewController?
    /// Every live `.overTop` controller and its environment box, including any
    /// controller deliberately retained beneath a newer modal after `close()`.
    /// Entries are removed only when their controller dismisses or presentation
    /// aborts.
    private var liveSheets: [UUID: LiveSheet] = [:]
    /// Those `close()` is taking down: nobody closed them, so an item back before one has gone shows again.
    private var letGo: Set<UUID> = []
    private(set) var shownID: AnyHashable?

    var trackedSheetCount: Int {
        liveSheets.values.filter { $0.controller != nil }.count
    }

    func registerLiveSheet(
        token: UUID,
        controller: UIViewController,
        environmentBox: SheetAboveAllEnvironmentBox,
        asCurrentFor id: AnyHashable? = nil
    ) {
        liveSheets[token] = LiveSheet(controller: controller, environmentBox: environmentBox)
        if let id {
            self.controller = controller
            self.shownID = id
        }
    }

    func unregisterLiveSheet(token: UUID) {
        liveSheets.removeValue(forKey: token)
    }

    /// Updates the environment propagated into every currently live `.overTop`
    /// sheet (including any retained under a newer modal).
    func updateEnvironment(_ environment: SheetAboveAllEnvironment) {
        liveSheets = liveSheets.filter { $0.value.controller != nil }
        for entry in liveSheets.values {
            entry.environmentBox.environment = environment
            entry.controller?.overrideUserInterfaceStyle = environment.userInterfaceStyle
        }
    }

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
        environment: SheetAboveAllEnvironment,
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
        let sheetToken = UUID()
        let box = SheetAboveAllEnvironmentBox(environment)
        let wrapped = SheetAboveAllRoot(box: box, content: view)
        let hosting = SheetAboveAllHostingController(rootView: wrapped) { [weak self] in
            // Runs once however it closed: swipe-down, its own dismiss,
            // close(), or the sheet under it closing.
            let under = below
            Task { @MainActor in
                let tookDown = under.map { $0.presentingViewController == nil || $0.isBeingDismissed } ?? false
                Self.showing.remove(key)
                self?.unregisterLiveSheet(token: sheetToken)
                let wasLetGo = self?.letGo.remove(sheetToken) != nil
                // Its item came back meanwhile: where it shows is decided anew.
                if wasLetGo, let self, self.shownID == nil, self.decided?.id == id { self.decided = nil }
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
                    closed(tookDown || wasLetGo)
                }
            }
        }
        box.closer.controller = hosting
        hosting.overrideUserInterfaceStyle = environment.userInterfaceStyle
        hosting.presentationController?.delegate = hosting
        Self.showing.insert(key)
        registerLiveSheet(token: sheetToken, controller: hosting, environmentBox: box)
        controller = hosting
        shownID = id
        func present(retrying: Bool) {
            // The top again: what was going may have gone, or another sheet come.
            guard self.controller === hosting else {
                Self.showing.remove(key)
                self.unregisterLiveSheet(token: sheetToken)
                return
            }
            guard let top = Self.topPresenter() else {
                // No window to show it in: forget it, so it can show again.
                Self.showing.remove(key)
                self.unregisterLiveSheet(token: sheetToken)
                self.controller = nil
                self.shownID = nil
                self.decided = nil
                closed(false)
                return
            }
            // Only a sheet can take it down by closing; the window's root can't.
            below = top.presentingViewController != nil ? top : nil
            top.present(hosting, animated: true)
            hosting.presentationController?.delegate = hosting
            // UIKit refuses a presentation it can't make now (no callback,
            // no dismissal): try once more from the top, then forget it.
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard hosting.presentingViewController == nil, !hosting.isBeingPresented else { return }
                guard let self, self.controller === hosting else {
                    Self.showing.remove(key)
                    self?.unregisterLiveSheet(token: sheetToken)
                    return
                }
                if retrying { return present(retrying: false) }
                Self.showing.remove(key)
                self.unregisterLiveSheet(token: sheetToken)
                self.controller = nil
                self.shownID = nil
                self.decided = nil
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
        // Its entry in `liveSheets` stays connected to environment updates
        // until the controller actually dismisses.
        if let controller, controller.presentingViewController != nil, !controller.isBeingDismissed,
           controller.presentedViewController == nil {
            if let token = liveSheets.first(where: { $0.value.controller === controller })?.key { letGo.insert(token) }
            controller.dismiss(animated: true)
        }
        controller = nil
    }

    /// The topmost presented controller of the main window, whose root has
    /// these sheets, or its root when nothing is presented.
    static func topPresenter() -> UIViewController? { WindowInUse.mainTopViewController }
}

/// What the item binding becomes when a sheet closes, kept pure so it can be tested.
enum SheetAboveAllBinding {
    /// A root sheet closed: its item is done with, unless a newer one took its place.
    static func afterRootClosed<Item: Identifiable>(root: Item?, current: Item?) -> Item? {
        let gone = root.map { AnyHashable($0.id) }
        return current.map { AnyHashable($0.id) } == gone ? nil : current
    }

    /// Whether this closing sheet is still the binding's item (a newer one keeps its own).
    static func tookDown<Item: Identifiable>(current: Item?, closing id: AnyHashable) -> Bool {
        current.map { AnyHashable($0.id) } == id
    }

    /// An over-top sheet closed: the item is done with, unless a newer one took its
    /// place; the one the root sheet still shows is handed back as the item again.
    static func afterOverTopClosed<Item: Identifiable>(current: Item?, closing id: AnyHashable, root: Item?) -> Item? {
        guard tookDown(current: current, closing: id) else { return current }
        return root
    }
}
