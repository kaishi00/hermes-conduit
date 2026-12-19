//
//  HeldMenuButton.swift
//  Conduit
//
//  A menu that holds still while it's open (issue 4891).
//

import SwiftUI
import UIKit

/// A long menu over `label` that holds still while it's open. UIKit scrolls
/// an open menu back to the top whenever its items change, and SwiftUI's
/// `Menu` hands it new items on every redraw of a view that reads a busy
/// list, so the lower items of such a menu couldn't be reached (issue
/// 4891). SwiftUI's `Menu` doesn't say when it opens or closes, so this is
/// UIKit's own menu: its items are built when it opens, from `items` as
/// they are then, and left alone while it's up. A pick that keeps it open
/// only redraws its checkmarks (`HeldMenu.Refresh`), with the titles and
/// counts it opened with, and the scroll position stays put.
///
/// The SwiftUI `label` draws the button as before; a clear UIKit button over
/// it takes the taps, VoiceOver's included, and anchors the menu.
struct HeldMenuButton<Label: View>: View {
    let accessibilityLabel: String
    let accessibilityValue: String
    let items: (@escaping HeldMenu.Refresh) -> [UIMenuElement]
    let label: Label

    init(
        accessibilityLabel: String,
        accessibilityValue: String = "",
        items: @escaping (@escaping HeldMenu.Refresh) -> [UIMenuElement],
        @ViewBuilder label: () -> Label
    ) {
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityValue = accessibilityValue
        self.items = items
        self.label = label()
    }

    var body: some View {
        label
            .accessibilityHidden(true)
            .overlay {
                HeldMenuButtonRepresentable(
                    accessibilityLabel: accessibilityLabel,
                    accessibilityValue: accessibilityValue,
                    items: items
                )
            }
    }
}

enum HeldMenu {
    /// Brings the open menu's checkmarks up to date after a pick that keeps
    /// it open: the picked item's id and its new state. Its titles stay as
    /// they opened.
    typealias Refresh = (_ pickedID: String, _ isOn: Bool) -> Void

    /// A checkable item. A pick runs `set`, then `refresh`, unless the pick
    /// closes the menu (`keepsOpen` false), which needs none.
    static func toggle(
        id: String,
        title: String,
        systemImage: String?,
        isOn: Bool,
        keepsOpen: Bool = true,
        refresh: @escaping Refresh,
        set: @escaping (Bool) -> Void
    ) -> UIAction {
        UIAction(
            title: title,
            image: systemImage.flatMap { UIImage(systemName: $0) },
            identifier: UIAction.Identifier(id),
            attributes: keepsOpen ? .keepsMenuPresented : [],
            state: isOn ? .on : .off
        ) { action in
            // The item as drawn: a copy the refresh made carries the state
            // the last pick left.
            let on = action.state != .on
            set(on)
            if keepsOpen { refresh(id, on) }
        }
    }

    /// A plain item, which closes the menu.
    static func button(
        title: String,
        systemImage: String?,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> UIAction {
        UIAction(
            title: title,
            image: systemImage.flatMap { UIImage(systemName: $0) },
            attributes: disabled ? .disabled : []
        ) { _ in action() }
    }

    /// Items under a heading, or a plain divided group without one.
    static func section(_ title: String? = nil, _ children: [UIMenuElement]) -> UIMenu {
        UIMenu(title: title ?? "", options: .displayInline, children: children)
    }

    /// A submenu, its items built each time it opens: a pick there can't
    /// redraw the menu behind it without scrolling that to the top, so the
    /// submenu reads its picks afresh when it's opened again instead.
    static func submenu(_ title: String, systemImage: String?, _ children: @escaping () -> [UIMenuElement]) -> UIMenu {
        UIMenu(
            title: title,
            image: systemImage.flatMap { UIImage(systemName: $0) },
            children: [UIDeferredMenuElement.uncached { done in done(children()) }]
        )
    }

    /// The checkmarks of `elements` by item id, in this menu and its
    /// sections (a submenu builds its own as it opens).
    static func states(in elements: [UIMenuElement]) -> [String: UIMenuElement.State] {
        var states: [String: UIMenuElement.State] = [:]
        for element in elements {
            if let action = element as? UIAction, !action.identifier.rawValue.isEmpty {
                states[action.identifier.rawValue] = action.state
            } else if let menu = element as? UIMenu, menu.options.contains(.displayInline) {
                states.merge(Self.states(in: menu.children)) { $1 }
            }
        }
        return states
    }

    /// Whether `id` is one of `menu`'s own items, in it or its sections, not
    /// a submenu's.
    static func holds(_ id: String, in menu: UIMenu) -> Bool {
        menu.children.contains { element in
            if let action = element as? UIAction { return action.identifier.rawValue == id }
            if let sub = element as? UIMenu, sub.options.contains(.displayInline) { return holds(id, in: sub) }
            return false
        }
    }

    /// `menu` with its own items' checkmarks set from `states`, titles kept.
    /// UIKit draws an open menu's checkmarks again only for new items, so
    /// each is a copy; its submenus are left as they are, as a new one
    /// would scroll the menu to the top.
    static func restated(_ menu: UIMenu, _ states: [String: UIMenuElement.State]) -> UIMenu {
        menu.replacingChildren(menu.children.map { element in
            if let action = element as? UIAction, let state = states[action.identifier.rawValue],
               let copy = action.copy() as? UIAction {
                copy.state = state
                return copy
            }
            if let sub = element as? UIMenu, sub.options.contains(.displayInline) {
                return restated(sub, states)
            }
            return element
        })
    }
}

private struct HeldMenuButtonRepresentable: UIViewRepresentable {
    let accessibilityLabel: String
    let accessibilityValue: String
    let items: (@escaping HeldMenu.Refresh) -> [UIMenuElement]

    func makeUIView(context: Context) -> HeldMenuUIButton {
        HeldMenuUIButton()
    }

    /// The label's whole size, so its taps and VoiceOver's frame are the
    /// button's: an empty button's own size would be next to nothing.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: HeldMenuUIButton, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? uiView.bounds.width, height: proposal.height ?? uiView.bounds.height)
    }

    /// Only the next opening reads the new items; an open menu stays as it is.
    func updateUIView(_ button: HeldMenuUIButton, context: Context) {
        button.items = items
        button.accessibilityLabel = accessibilityLabel
        button.accessibilityValue = accessibilityValue.isEmpty ? nil : accessibilityValue
        button.toolTip = accessibilityLabel
    }
}

final class HeldMenuUIButton: UIButton {
    var items: (@escaping HeldMenu.Refresh) -> [UIMenuElement] = { _ in [] }
    /// Whether the menu is up, from UIKit's own open and close.
    private(set) var isMenuOpen = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        showsMenuAsPrimaryAction = true
        // The order the items are listed in, wherever the button sits.
        preferredMenuElementOrder = .fixed
        isAccessibilityElement = true
        accessibilityTraits = .button
        // Built afresh each time it opens.
        menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] done in
            guard let self else { return done([]) }
            done(self.items { [weak self] id, on in self?.refreshOpenMenu(pickedID: id, isOn: on) })
        }])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// No size of its own: it takes the label's (sizeThatFits).
    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: UIView.noIntrinsicMetric)
    }

    /// Where VoiceOver's double tap lands: the middle of the button, on
    /// screen. Inside SwiftUI's overlay UIKit's own answer came back as
    /// infinity, which a double tap can't land on.
    override var accessibilityActivationPoint: CGPoint {
        get { UIAccessibility.convertToScreenCoordinates(CGRect(x: bounds.midX, y: bounds.midY, width: 0, height: 0), in: self).origin }
        set { super.accessibilityActivationPoint = newValue }
    }

    /// The open menu's checkmarks after a pick, from the items as they are
    /// now (a filter picked can untick All), once the pick's own writes
    /// land, so the next run loop pass. Only the menu the pick was in is
    /// redrawn: redrawing the one behind an open submenu scrolls it to the
    /// top. The redrawn one is held where it was (pinningRows).
    private func refreshOpenMenu(pickedID: String, isOn: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isMenuOpen else { return }
            var states = HeldMenu.states(in: self.items { [weak self] id, on in self?.refreshOpenMenu(pickedID: id, isOn: on) })
            states[pickedID] = isOn ? .on : .off
            self.pinningRows {
                self.contextMenuInteraction?.updateVisibleMenu { menu in
                    HeldMenu.holds(pickedID, in: menu) ? HeldMenu.restated(menu, states) : menu
                }
            }
        }
    }

    /// UIKit draws a changed menu in a new list, from the top, then scrolls
    /// the picked row to the middle. This puts the new list back where the
    /// old one was: a row the old one showed sits where it sat. Only lists
    /// that `update` brought are moved, and only one matching an old list's
    /// shape; a later iOS that draws menus another way finds none and the
    /// menu centres the pick again.
    private func pinningRows(_ update: () -> Void) {
        let before = Self.openLists(in: window).map { list in
            (list: list, shape: Self.shape(list), rows: list.indexPathsForVisibleItems.sorted().compactMap { path in
                Self.rowY(list, path).map { (path, $0) }
            })
        }
        update()
        for fresh in Self.openLists(in: window) where !before.contains(where: { $0.list === fresh }) {
            let freshShape = Self.shape(fresh)
            guard let old = before.last(where: { $0.shape == freshShape }), !old.rows.isEmpty else { continue }
            let (path, y) = old.rows[old.rows.count / 2]
            UIView.performWithoutAnimation {
                // Rows above are estimated until drawn, so it can take a few passes.
                for _ in 0..<5 {
                    fresh.layoutIfNeeded()
                    guard let now = Self.rowY(fresh, path), abs(now - y) >= 0.5 else { break }
                    fresh.contentOffset.y += now - y
                }
            }
        }
    }

    private static func openLists(in window: UIWindow?) -> [UICollectionView] {
        var lists: [UICollectionView] = []
        func walk(_ view: UIView) {
            if let list = view as? UICollectionView { lists.append(list) }
            view.subviews.forEach(walk)
        }
        window?.windowScene?.windows.forEach(walk)
        return lists
    }

    private static func shape(_ list: UICollectionView) -> [Int] {
        (0..<list.numberOfSections).map { list.numberOfItems(inSection: $0) }
    }

    private static func rowY(_ list: UICollectionView, _ path: IndexPath) -> CGFloat? {
        list.layoutAttributesForItem(at: path).map { $0.frame.minY - list.contentOffset.y }
    }

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        willDisplayMenuFor configuration: UIContextMenuConfiguration,
        animator: UIContextMenuInteractionAnimating?
    ) {
        super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
        isMenuOpen = true
    }

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        willEndFor configuration: UIContextMenuConfiguration,
        animator: UIContextMenuInteractionAnimating?
    ) {
        super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
        isMenuOpen = false
    }
}
