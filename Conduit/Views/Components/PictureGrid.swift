import SwiftUI

/// Two or more pictures in one message, as one mosaic of a fixed shape
/// whatever the pictures' own (issue 1801; the mosaic since desktop issue
/// 1161, Eric chose it 2026-12-03): two side by side, three as one wide over
/// two, four as 2 × 2, and past four the fourth tile says "+N" for itself and
/// the rest and opens the viewer's grid of every picture. A tap on any other
/// tile opens the picture viewer there.
enum PictureGrid {
    /// Space between tiles.
    static let spacing: CGFloat = 2
    /// Tiles shown at most; the last one shown carries the "+N".
    static let maxShown = 4
    /// The widest a mosaic gets, however wide the chat.
    static let maxWidth: CGFloat = 300
    /// The mosaic's outer corners (`pictureMosaicClip`).
    static let cornerRadius: CGFloat = 14
    /// Each tile's own corners, inside the mosaic.
    static let tileCornerRadius: CGFloat = 3

    /// Where each tile goes for a width.
    struct Plan: Equatable {
        let size: CGSize
        let frames: [CGRect]
    }

    /// The mosaic of `count` pictures (the first `maxShown` of them) in
    /// `width`, at most `maxWidth` wide. Without a width (a view asking for
    /// its ideal size) it is `maxWidth`, so a bubble that hugs its ideal
    /// width, as a group room's does, still gives it its full size.
    static func plan(count: Int, width: CGFloat?) -> Plan {
        let shown = shownCount(count)
        guard shown > 0 else { return Plan(size: .zero, frames: []) }
        let offered = width.flatMap { $0.isFinite ? max($0, 0) : nil } ?? maxWidth
        let w = max(1, min(maxWidth, offered).rounded(.down))
        let half = ((w - spacing) / 2).rounded(.down)
        let right = w - half - spacing
        switch shown {
        case 1:
            let h = (w * 3 / 4).rounded()
            return Plan(size: CGSize(width: w, height: h), frames: [CGRect(x: 0, y: 0, width: w, height: h)])
        case 2:
            let h = (w * 3 / 5).rounded()
            return Plan(size: CGSize(width: w, height: h), frames: [
                CGRect(x: 0, y: 0, width: half, height: h),
                CGRect(x: half + spacing, y: 0, width: right, height: h),
            ])
        case 3:
            let h = (w * 3 / 4).rounded()
            let top = ((h - spacing) * 3 / 5).rounded()
            let bottom = h - spacing - top
            return Plan(size: CGSize(width: w, height: h), frames: [
                CGRect(x: 0, y: 0, width: w, height: top),
                CGRect(x: 0, y: top + spacing, width: half, height: bottom),
                CGRect(x: half + spacing, y: top + spacing, width: right, height: bottom),
            ])
        default:
            let below = half + spacing
            return Plan(size: CGSize(width: w, height: w), frames: [
                CGRect(x: 0, y: 0, width: half, height: half),
                CGRect(x: half + spacing, y: 0, width: right, height: half),
                CGRect(x: 0, y: below, width: half, height: w - below),
                CGRect(x: half + spacing, y: below, width: right, height: w - below),
            ])
        }
    }

    /// How many of `count` pictures get a tile.
    static func shownCount(_ count: Int) -> Int { min(max(count, 0), maxShown) }

    /// The "+N" on the last tile shown: the pictures without a tile, and
    /// the one under the badge, which the badge covers (seven say "+4", as
    /// on the desktop). Nil when every picture has a tile of its own.
    static func moreCount(total: Int) -> Int? {
        total > maxShown ? total - maxShown + 1 : nil
    }
}

/// Lays its subviews out as `PictureGrid` plans, each proposed its tile.
struct PictureGridLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        PictureGrid.plan(count: subviews.count, width: proposal.width).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let plan = PictureGrid.plan(count: subviews.count, width: proposal.width ?? bounds.width)
        for (index, subview) in subviews.enumerated() {
            guard plan.frames.indices.contains(index) else {
                // Past the tiles shown: nothing to draw.
                subview.place(at: bounds.origin, proposal: .zero)
                continue
            }
            let frame = plan.frames[index]
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                proposal: ProposedViewSize(width: frame.width, height: frame.height)
            )
        }
    }
}

extension View {
    /// Rounds a picture mosaic's outer corners, its tiles meeting square
    /// inside it.
    func pictureMosaicClip() -> some View {
        clipShape(RoundedRectangle(cornerRadius: PictureGrid.cornerRadius, style: .continuous))
    }
}

/// A tile's backing while its picture loads or when it won't: the tile's
/// shape, with a spinner or a symbol in it.
struct PictureTilePlaceholder: View {
    enum Kind { case loading, unavailable, attached }

    let state: Kind
    var onAccent = false

    var body: some View {
        RoundedRectangle(cornerRadius: PictureGrid.tileCornerRadius, style: .continuous)
            .fill(onAccent ? Color.white.opacity(0.13) : Color.primary.opacity(0.05))
            .overlay {
                switch state {
                case .loading:
                    ProgressView().tint(onAccent ? .white : nil)
                case .unavailable, .attached:
                    Image(systemName: state == .attached ? "photo" : "photo.badge.exclamationmark")
                        .scaledFont(.title3)
                        .foregroundStyle(onAccent ? Color.white.opacity(0.85) : Color.secondary)
                }
            }
    }
}

/// A loaded picture filling its mosaic tile, cropped, never stretched.
struct PictureTileImage: View {
    let image: UIImage
    var onAccent = false

    var body: some View {
        Color.clear
            .overlay {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            }
            .clipShape(RoundedRectangle(cornerRadius: PictureGrid.tileCornerRadius, style: .continuous))
            .overlay {
                if onAccent {
                    RoundedRectangle(cornerRadius: PictureGrid.tileCornerRadius, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.22), lineWidth: 1)
                }
            }
    }
}

/// The "+N" over the last tile shown when a message has more pictures
/// than tiles. Taps go through to the tile, which opens the viewer's grid
/// of every picture.
struct PictureGridMoreBadge: ViewModifier {
    let more: Int?

    func body(content: Content) -> some View {
        if let moreCount = more {
            content
                .overlay {
                    RoundedRectangle(cornerRadius: PictureGrid.tileCornerRadius, style: .continuous)
                        .fill(Color.black.opacity(0.5))
                        .overlay {
                            Text(verbatim: "+\(moreCount)")
                                .scaledFont(.title2.weight(.semibold))
                                .foregroundStyle(.white)
                        }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .accessibilityValue(Text("\(moreCount) more images"))
        } else {
            content
        }
    }
}
