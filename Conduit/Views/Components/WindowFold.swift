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
    /// left then right as the screen has them (Conduit ships no
    /// right-to-left language, so the leading column is the left one),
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
    /// view lays out as if there were none. The Artifacts panel's least
    /// width, the narrowest column the split layout draws.
    static let minimumHalf: CGFloat = 300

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

extension View {
    /// Keeps `fold` set to where the fold crosses this view, active or
    /// not, and nil where there is none (WindowFold.reading). For a screen
    /// laid out by its own stacks rather than the shell's columns: the
    /// Tasks board pages its columns either side of a book's crease.
    func readsWindowFold(_ fold: Binding<WindowFold?>) -> some View {
        background {
            GeometryReader { proxy in
                Color.clear
                    .onChange(of: WindowFold.reading(proxy), initial: true) { _, reading in
                        if fold.wrappedValue != reading { fold.wrappedValue = reading }
                    }
            }
        }
    }
}

/// A chat's lower half while a Duo is half open as a laptop (issue 3593,
/// mockups D and E1): the transcript keeps above the crease, and the bar
/// under it (the waiting card, the docks and the composer) fills from the
/// crease down, so no row scrolls through the fold and nothing a finger
/// uses sits on it. With the keyboard up there's no room under the crease
/// and the chat lays out as it always did, the composer above the keyboard.
struct ChatFoldDeck: Equatable {
    /// From the view's top edge to the crease's.
    let upper: CGFloat
    /// The crease and the margins iOS keeps clear around it.
    let crease: CGFloat
    /// From the crease's bottom edge to the view's.
    let lower: CGFloat

    /// The bar's height: from the crease's top edge down.
    var height: CGFloat { crease + lower }

    /// Under this much room below the crease (the keyboard up, a fold near
    /// the bottom edge) the chat keeps its usual layout.
    static let minimumLower: CGFloat = 160
    /// Nor when the transcript would get less than this above it.
    static let minimumUpper: CGFloat = 200

    /// The deck for a view `height` tall that `fold` crosses (in that
    /// view's coordinates); nil unless it's half open as a laptop with room
    /// either side.
    /// Held like a laptop with the transcript's room above the crease,
    /// whether or not the keyboard leaves room for a deck under it: a card
    /// shown in the deck stays in the bar while the keyboard is up, so a
    /// field in it keeps its focus and its draft.
    static func isLaptop(fold: WindowFold?) -> Bool {
        guard let fold, fold.splitsTopAndBottom else { return false }
        return fold.frame.minY.rounded(.down) >= minimumUpper
    }

    static func make(height: CGFloat, fold: WindowFold?) -> ChatFoldDeck? {
        guard let fold, fold.splitsTopAndBottom else { return nil }
        let upper = fold.frame.minY.rounded(.down)
        let lower = (height - fold.frame.maxY).rounded(.down)
        guard upper >= minimumUpper, lower >= minimumLower else { return nil }
        return ChatFoldDeck(upper: upper, crease: height - upper - lower, lower: lower)
    }
}

extension View {
    /// Keeps `deck` set to this view's ChatFoldDeck: a chat reads it on its
    /// whole area, the bar's anchored at that area's bottom.
    func readsChatFoldDeck(_ deck: Binding<ChatFoldDeck?>) -> some View {
        background {
            GeometryReader { proxy in
                Color.clear
                    .onChange(of: ChatFoldDeck.make(height: proxy.size.height, fold: WindowFold.reading(proxy)), initial: true) { _, made in
                        if deck.wrappedValue != made { deck.wrappedValue = made }
                    }
            }
        }
    }

    /// `readsChatFoldDeck`, and `laptop`: ChatFoldDeck.isLaptop, with or
    /// without room for the deck.
    func readsChatFoldDeck(_ deck: Binding<ChatFoldDeck?>, laptop: Binding<Bool>) -> some View {
        readsChatFoldDeck(deck)
        // The posture from an area the keyboard doesn't shrink: the fold
        // only reads where it crosses the area, and the chat's own ends at
        // the keyboard's top, which can be at the crease or above it.
        .background {
            GeometryReader { proxy in
                Color.clear
                    .onChange(of: ChatFoldDeck.isLaptop(fold: WindowFold.reading(proxy)), initial: true) { _, isLaptop in
                        if laptop.wrappedValue != isLaptop { laptop.wrappedValue = isLaptop }
                    }
            }
            .ignoresSafeArea(.keyboard)
        }
    }

    /// A chat's bottom bar standing as the deck under a laptop's crease:
    /// the crease's line over it, the bar's own content at the bottom, and
    /// an opaque ground the whole way, so the transcript neither shows nor
    /// takes a tap under it. Without a deck, the bar as it is.
    func chatFoldDeck(_ deck: ChatFoldDeck?) -> some View {
        modifier(ChatFoldDeckFrame(deck: deck))
    }
}

private struct ChatFoldDeckFrame: ViewModifier {
    let deck: ChatFoldDeck?

    /// One structure with a deck or without: the bar's content keeps its
    /// identity as the deck comes and goes, so the composer keeps its focus
    /// when a tap on it raises the keyboard, which takes the deck down.
    /// The ground takes the deck's taps; hidden, it takes none.
    func body(content: Content) -> some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(height: deck == nil ? 0 : 1)
                .frame(maxWidth: .infinity)
                .frame(height: deck.map { max(1, $0.crease) } ?? 0)
                .opacity(deck == nil ? 0 : 1)
                .accessibilityHidden(true)
            content
                .frame(maxHeight: deck == nil ? nil : .infinity, alignment: .bottom)
        }
        .frame(height: deck?.height, alignment: .top)
        .background {
            Rectangle()
                .fill(.background)
                .opacity(deck == nil ? 0 : 1)
                .ignoresSafeArea(edges: [.bottom, .horizontal])
        }
    }
}

private struct FoldSheetLowerKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

extension EnvironmentValues {
    /// A sheet's height detent that brings its top, and its grabber, to
    /// just under a laptop's crease (FoldSheetDetents.lower). Set by
    /// MainView (measuresFoldSheetLower) while a Duo is half open as a
    /// laptop; nil otherwise, and in a window MainView doesn't draw.
    var foldSheetLower: CGFloat? {
        get { self[FoldSheetLowerKey.self] }
        set { self[FoldSheetLowerKey.self] = newValue }
    }
}

/// A sheet's detents around a laptop's crease: its medium detent becomes
/// the half under the crease, so the sheet opens with its grabber and its
/// header under the fold rather than on it (issue 3593, stage 4b). The
/// other detents stay, and large is added; anywhere else, the detents as
/// given.
enum FoldSheetDetents {
    static func detents(_ detents: Set<PresentationDetent>, lower: CGFloat?) -> Set<PresentationDetent> {
        guard let lower, detents.contains(.medium) else { return detents }
        var adjusted = detents
        adjusted.remove(.medium)
        adjusted.insert(.height(lower))
        // The half under the crease is less than medium, so a sheet that only
        // opened half way can grow, and its field stays reachable at large text.
        adjusted.insert(.large)
        return adjusted
    }

    /// The detent that brings a sheet's top just under a laptop's crease,
    /// from an area the keyboard doesn't shrink, when there's room for a
    /// sheet's half there. iOS draws a sheet taller than its height detent
    /// by the bottom safe area and a few points more (`sheetOverhang`, the
    /// Duo simulator: .height(455) drew its top 41 pt higher), so the
    /// detent is the room down to the safe area's bottom, less those points.
    /// MainView's area ends at the safe area's bottom (the Duo simulator: the
    /// model picker, Context and the Tasks filter all opened at 496, the
    /// crease ending at 475).
    @MainActor
    static func lower(_ proxy: GeometryProxy) -> CGFloat? {
        let fold = WindowFold.reading(proxy)
        guard ChatFoldDeck.isLaptop(fold: fold), let fold else { return nil }
        let lower = (proxy.size.height - fold.frame.maxY - sheetOverhang).rounded(.down)
        return lower >= ChatFoldDeck.minimumLower ? lower : nil
    }

    /// What a sheet draws over its height detent besides the bottom safe area.
    static let sheetOverhang: CGFloat = 8
}

/// Measures the window for `foldSheetLower` and sets it on everything
/// under it, sheets presented from there included. MainView wears it
/// outside its sheets, so every sheet in either shell reads it.
private struct MeasuresFoldSheetLower: ViewModifier {
    @State private var lower: CGFloat?

    func body(content: Content) -> some View {
        content
            .environment(\.foldSheetLower, lower)
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onChange(of: FoldSheetDetents.lower(proxy), initial: true) { _, next in
                            if lower != next { lower = next }
                        }
                }
                .ignoresSafeArea(.keyboard)
            }
    }
}

private struct FoldAwareDetents: ViewModifier {
    @Environment(\.foldSheetLower) private var lower
    let detents: Set<PresentationDetent>

    func body(content: Content) -> some View {
        content.presentationDetents(FoldSheetDetents.detents(detents, lower: lower))
    }
}

extension View {
    /// `presentationDetents` with the medium detent under a laptop's
    /// crease (FoldSheetDetents).
    func foldAwareDetents(_ detents: Set<PresentationDetent>) -> some View {
        modifier(FoldAwareDetents(detents: detents))
    }

    /// Sets `foldSheetLower` from this view's window (MainView's body).
    func measuresFoldSheetLower() -> some View {
        modifier(MeasuresFoldSheetLower())
    }
}
