//
//  WindowFold.swift
//  Conduit
//
//  Where an iPhone Duo's fold crosses a view (issue 3593). Half open, the
//  inner screen's crease is a division region (iOS 27.1): held like a book
//  it runs top to bottom, held like a laptop side to side. Nothing a finger
//  uses may sit on it, so a layout puts its columns, or its content and its
//  controls, on either side. Fully open the region is inactive and a
//  layout may span it; closed, or on any other device or an older iOS,
//  there is none and every layout is what it was.
//
//  Layout reads the region, never the hinge (Apple: the hinge's angle is
//  for effects, not layout). There is no posture value: book and laptop
//  are the region's direction.
//

import SwiftUI

/// The fold where it crosses a view, in that view's coordinates.
struct WindowFold: Equatable {
    /// The crease and the margins iOS keeps clear of controls around it.
    let frame: CGRect
    /// Half open: the crease is in use, and nothing a finger uses may sit
    /// on it. Fully open it's inactive, and a layout may span it.
    let isActive: Bool

    /// Held like a book: the crease runs top to bottom, splitting the view
    /// into a leading and a trailing half.
    var splitsSideBySide: Bool { isActive && frame.height > frame.width }

    /// Held like a laptop: the crease runs side to side, the content above
    /// and the controls below.
    var splitsTopAndBottom: Bool { isActive && frame.width > frame.height }

    /// The halves a view `width` wide has either side of a book's crease,
    /// when both are wide enough for a column of their own (`minimum`);
    /// nil when the fold isn't half open as a book, or misses the view.
    func sideBySideHalves(width: CGFloat, minimum: CGFloat = WindowFold.minimumHalf) -> Halves? {
        guard splitsSideBySide else { return nil }
        let leading = frame.minX.rounded(.down)
        let trailing = (width - frame.maxX).rounded(.down)
        guard leading >= minimum, trailing >= minimum else { return nil }
        return Halves(leading: leading, crease: width - leading - trailing, trailing: trailing)
    }

    /// The narrowest half a column goes into: under it the fold sits near
    /// the view's edge (a column beside the one the fold crosses), and the
    /// view lays out as if there were none.
    static let minimumHalf: CGFloat = 280

    /// A view's width either side of a book's crease.
    struct Halves: Equatable {
        let leading: CGFloat
        /// The crease and its margins, between the two.
        let crease: CGFloat
        let trailing: CGFloat
    }
}

extension WindowFold {
    /// The fold where it crosses the view `proxy` measures, active or not,
    /// or nil where there is none (any device but a Duo's inner screen,
    /// before iOS 27.1).
    @MainActor
    static func reading(_ proxy: GeometryProxy) -> WindowFold? {
        if #available(iOS 27.1, *) {
            let regions = proxy.reservedRegions(kind: .division, options: .includeInactive)
            guard let region = regions.first(where: \.isActive) ?? regions.first else { return nil }
            return WindowFold(frame: region.frame, isActive: region.isActive)
        }
        return nil
    }
}

private struct WindowFoldReader: ViewModifier {
    @Binding var fold: WindowFold?

    func body(content: Content) -> some View {
        content.background {
            GeometryReader { proxy in
                let reading = WindowFold.reading(proxy)
                Color.clear
                    .onChange(of: reading, initial: true) { _, reading in
                        if fold != reading { fold = reading }
                    }
            }
        }
    }
}

extension View {
    /// Keeps `fold` to where the fold crosses this view, as iOS moves it
    /// (half open, fully open, closed, turned).
    func readsWindowFold(_ fold: Binding<WindowFold?>) -> some View {
        modifier(WindowFoldReader(fold: fold))
    }
}

/// What stands over a book's crease between two columns: the line between
/// them, centred, with the crease's margins either side of it. Nothing to
/// drag: the columns meet at the fold whatever the user dragged.
struct V2FoldCrease: View {
    let width: CGFloat

    var body: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.08))
            .frame(width: 1)
            .frame(width: max(1, width))
            .ignoresSafeArea(edges: .vertical)
            .accessibilityHidden(true)
    }
}

/// Whether the open chat's Work or Artifacts panel wants a half of a Duo
/// half open as a book: the shell sets the list aside for it, so the chat
/// and its panel meet at the crease (issue 3593, mockup B). Only the tab
/// on screen answers.
struct V2ChatPanelWantsFoldHalfKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

private struct V2PanelTakesFoldHalfKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// A Duo half open as a book with the list beside the chat: a chat's
    /// panel opens beside it by taking the list's half, never as a sheet.
    var v2PanelTakesFoldHalf: Bool {
        get { self[V2PanelTakesFoldHalfKey.self] }
        set { self[V2PanelTakesFoldHalfKey.self] = newValue }
    }
}
