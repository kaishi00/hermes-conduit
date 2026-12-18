//
//  HeldMenuContent.swift
//  Conduit
//
//  A menu's items held still while the menu is open (issue 4891).
//

import SwiftUI

/// A long menu's items, drawn again while the menu is open only when
/// `choices` change. UIKit takes any change to an open menu's items as a new
/// menu and scrolls it back to the top, so a menu that reads a busy list
/// (counts, unread marks, the sources it lists) jumped up every few seconds
/// and its lower items couldn't be reached (issue 4891). What the person
/// picks there (a filter, a source ticked off) is in `choices`, so their own
/// ticks still show at once; the rest catches up when the menu next opens.
///
/// The items say when the menu opens and closes, as UIKit draws them on
/// opening and takes them down on closing: `heldMenuOpen` counts the items
/// up, and the menu is open while any are. Closed, every draw passes
/// through.
struct HeldMenuContent<Content: View>: View, Equatable {
    enum Pass: Equatable {
        /// Closed: each draw differs from the last, so the items follow.
        case live(UUID)
        /// Open: equal while the person's choices stand.
        case held(AnyHashable)
    }

    let pass: Pass
    @EqualityIgnored var content: Content

    init(isOpen: Bool, choices: AnyHashable, @ViewBuilder content: () -> Content) {
        pass = isOpen ? .held(choices) : .live(UUID())
        self.content = content()
    }

    var body: some View { content }
}

extension View {
    /// Items held by HeldMenuContent, counted into `shownItems` while their
    /// menu shows them. Each item counts itself, so one a ticked choice
    /// takes away doesn't close the count while the rest stay up.
    func heldMenuOpen(_ shownItems: Binding<Int>) -> some View {
        onAppear { shownItems.wrappedValue += 1 }
            .onDisappear { shownItems.wrappedValue = max(0, shownItems.wrappedValue - 1) }
    }
}
