import SwiftUI
import UIKit

/// A chat answer's consecutive headings, paragraphs and lists, drawn in one
/// text view instead of one per block and list item. A row builds every
/// text view it holds as it scrolls in, so a long answer that mounted a
/// dozen of them now mounts a few. Each paragraph keeps the font, spacing
/// and indent its own block view gave it, so the answer looks the same.
enum MarkdownProseRun {
    /// One step of the answer's block stack: a single block in its own
    /// view, or a run of prose blocks sharing one.
    struct Piece: Identifiable, Equatable {
        let blocks: Range<Int>
        let isRun: Bool
        /// Two or more pictures in a row, drawn as one grid of tiles
        /// (issue 1801).
        var isPictures = false
        var id: Int { blocks.lowerBound }
    }

    /// Spacing the block views put between and around prose blocks.
    enum Spacing {
        static let betweenBlocks: CGFloat = 10
        static let betweenListItems: CGFloat = 7
        static let paragraphLineSpacing: CGFloat = 4
        static let listItemLineSpacing: CGFloat = 3
        static let listMarkerToText: CGFloat = 9

        static func aboveHeading(level: Int) -> CGFloat {
            level <= 2 ? 6 : 2
        }
    }

    /// Whether a block can join a run. Quotes and callouts draw a card and
    /// task lists draw checkbox symbols, so they keep their own views.
    static func joins(_ block: MarkdownBlock) -> Bool {
        switch block {
        case .heading, .paragraph:
            true
        case .unorderedList(let items, _), .orderedList(let items, _, _):
            !items.contains { MarkdownParser.taskItem($0) != nil }
        default:
            false
        }
    }

    /// The runs worth joining: consecutive joinable blocks that would
    /// otherwise mount more than one text view.
    static func ranges(in blocks: [MarkdownBlock]) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var start: Int?

        func close(at end: Int) {
            guard let runStart = start else { return }
            start = nil
            if textViewCount(blocks[runStart..<end]) > 1 {
                ranges.append(runStart..<end)
            }
        }

        for (index, block) in blocks.enumerated() {
            if joins(block) {
                if start == nil { start = index }
            } else {
                close(at: index)
            }
        }
        close(at: blocks.count)
        return ranges
    }

    /// Whether a block is a picture that can share a grid: an image, but
    /// not a video, sound or document Hermes sent, which draws a card.
    static func isGridPicture(_ block: MarkdownBlock) -> Bool {
        guard case .image(let url, _) = block else { return false }
        guard url.hasPrefix("MEDIA:") else { return true }
        let path = url.dropFirst("MEDIA:".count).trimmingCharacters(in: .whitespacesAndNewlines)
        return GatewayMediaKind(path: path) == .image
    }

    /// Runs of two or more pictures in a row, each drawn as one grid of
    /// tiles instead of a stack of full pictures (issue 1801).
    static func pictureRanges(in blocks: [MarkdownBlock]) -> [Range<Int>] {
        pictureRanges(flags: blocks.map(isGridPicture))
    }

    /// Runs of two or more `true`s: the pictures of a list of blocks, or
    /// of a large document's chunks.
    static func pictureRanges(flags: [Bool]) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var start: Int?
        for index in 0...flags.count {
            if index < flags.count, flags[index] {
                if start == nil { start = index }
            } else if let runStart = start {
                start = nil
                if index - runStart > 1 { ranges.append(runStart..<index) }
            }
        }
        return ranges
    }

    /// What a block draws in a view that mounts its blocks one at a time,
    /// some of them only (a large document's window, a budgeted reply):
    /// itself, the grid of its run's pictures that are shown, or nothing,
    /// being in the grid drawn at the first of them shown.
    enum PictureSlot: Equatable {
        case single
        case grid(Range<Int>)
        case covered
    }

    static func pictureSlot(at index: Int, in ranges: [Range<Int>], shown: Range<Int>) -> PictureSlot {
        guard let range = ranges.first(where: { $0.contains(index) }) else { return .single }
        let visible = max(range.lowerBound, shown.lowerBound)..<max(min(range.upperBound, shown.upperBound), max(range.lowerBound, shown.lowerBound))
        guard index == visible.lowerBound else { return .covered }
        return visible.count > 1 ? .grid(visible) : .single
    }

    static func pieces(blockCount: Int, runs: [Range<Int>], pictures: [Range<Int>] = []) -> [Piece] {
        var pieces: [Piece] = []
        let groups = (runs.map { ($0, false) } + pictures.map { ($0, true) })
            .sorted { $0.0.lowerBound < $1.0.lowerBound }
        var remainingRuns = groups[...]
        var index = 0
        while index < blockCount {
            // Runs come sorted and apart from `ranges(in:)` and
            // `pictureRanges(in:)`; anything else is skipped rather than
            // allowed to stall the loop.
            while let run = remainingRuns.first, run.0.lowerBound < index || run.0.isEmpty {
                remainingRuns = remainingRuns.dropFirst()
            }
            if let (run, isPictures) = remainingRuns.first, run.lowerBound == index {
                let blocks = index..<min(run.upperBound, blockCount)
                pieces.append(Piece(blocks: blocks, isRun: !isPictures, isPictures: isPictures))
                index = blocks.upperBound
                remainingRuns = remainingRuns.dropFirst()
            } else {
                pieces.append(Piece(blocks: index..<(index + 1), isRun: false))
                index += 1
            }
        }
        return pieces
    }

    /// Space above the run, as a heading's own view had above it.
    static func topPadding(for firstBlock: MarkdownBlock) -> CGFloat {
        if case .heading(let level, _) = firstBlock {
            return Spacing.aboveHeading(level: level)
        }
        return 0
    }

    private static func textViewCount(_ blocks: ArraySlice<MarkdownBlock>) -> Int {
        blocks.reduce(0) { count, block in
            switch block {
            case .unorderedList(let items, _), .orderedList(let items, _, _):
                count + items.count
            default:
                count + 1
            }
        }
    }

    /// TextKit puts a paragraph's line spacing above its first line when
    /// another paragraph comes before it in the same text view, where the
    /// paragraph's own view began without it. The gaps take it back out.
    static func gap(_ spacing: CGFloat, above lineSpacing: CGFloat) -> CGFloat {
        max(1, spacing - lineSpacing)
    }

    /// Marks a character of the run's text that copies as something else:
    /// the line break between two blocks copies as a blank line, and the
    /// tab after a list marker as a space, as copying the blocks did.
    static let copiesAs = NSAttributedString.Key("ConduitProseRunCopiesAs")

    /// The text copying `text` gives: each marked character becomes what it
    /// copies as. A mark at either end is the separator beyond what was
    /// selected, which a block's own view ended at, so it copies as
    /// nothing. A picture drawn in the text copies as its alt text, and a
    /// formula as written (InlineTextMath). Text without marks comes back
    /// as it is.
    static func copyableText(_ text: NSAttributedString) -> NSAttributedString {
        var marks: [(range: NSRange, copy: String)] = []
        text.enumerateAttribute(copiesAs, in: NSRange(location: 0, length: text.length), options: []) { value, range, _ in
            guard let copy = value as? String else { return }
            // Neighbouring marks with the same copy come as one range.
            var count = range.length
            if range.location == 0 { count -= 1 }
            if NSMaxRange(range) == text.length, count > 0 { count -= 1 }
            marks.append((range, String(repeating: copy, count: count)))
        }
        // A picture drawn in a link's words copies as its alt text, as the
        // link read before it drew (issue 3485).
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length), options: []) { value, range, _ in
            guard let drawn = value as? any InlineTextReadable else { return }
            marks.append((range, String(repeating: drawn.readableText, count: range.length)))
        }
        guard !marks.isEmpty else { return text }
        marks.sort { $0.range.location < $1.range.location }
        let result = NSMutableAttributedString(attributedString: text)
        for mark in marks.reversed() {
            result.replaceCharacters(in: mark.range, with: mark.copy)
        }
        result.removeAttribute(copiesAs, range: NSRange(location: 0, length: result.length))
        result.enumerateAttribute(.attachment, in: NSRange(location: 0, length: result.length), options: []) { value, range, _ in
            if value is any InlineTextReadable { result.removeAttribute(.attachment, range: range) }
        }
        return result
    }

    /// What copying a text view's own selection gives, when it holds a run.
    @MainActor
    static func copiedSelection(in textView: UITextView) -> NSAttributedString? {
        guard let text = textView.attributedText else { return nil }
        let range = NSIntersectionRange(textView.selectedRange, NSRange(location: 0, length: text.length))
        guard range.length > 0 else { return nil }
        let selected = text.attributedSubstring(from: range)
        let copied = copyableText(selected)
        return copied === selected ? nil : copied
    }

    private struct Paragraph {
        let content: NSAttributedString
        let style: NSParagraphStyle
        /// Space under the paragraph's last line, before the next one.
        var spacingAfter: CGFloat = 0
        /// The last paragraph of a block: its line break copies as the
        /// blank line between blocks.
        var endsBlock = false
    }

    /// The list marker's font: the body size, semibold, as the list view's
    /// marker draws.
    static func listMarkerFont(chatTextSize: ChatTextAppearance) -> UIFont {
        let bodyFont = ChatTypography.font(for: .body, appearance: chatTextSize)
        return ChatTypography.styled(
            UIFont.systemFont(ofSize: bodyFont.pointSize, weight: .semibold),
            role: .body,
            style: chatTextSize.style
        )
    }

    /// How far each level of a nested list moves in: a fixed step of a
    /// bullet's text column, so a sub-list's marker sits under a bullet
    /// parent's text (a little left of a numbered parent's). The same in
    /// every view that draws a list.
    static func nestedListIndent(chatTextSize: ChatTextAppearance) -> CGFloat {
        ChatTypography.dimension(12, appearance: chatTextSize) + Spacing.listMarkerToText
    }

    /// Whether `block` is a list nested directly under the list `previous`
    /// (or the way back out of one): the two read as one outline, a list
    /// item's gap apart rather than a block's.
    static func continuesOutline(_ block: MarkdownBlock, after previous: MarkdownBlock?) -> Bool {
        guard let depth = block.listDepth, let previousDepth = previous?.listDepth else { return false }
        return depth > 0 || previousDepth > 0
    }

    /// A list item's marker and paragraph style, for a list drawn in a
    /// text view (a prose run, or a reply drawn as one selectable text):
    /// the marker sits right-aligned in its gutter, as the list view's
    /// trailing-aligned marker frame puts it, a tab takes the text to
    /// where that view's text column begins, and every wrapped line starts
    /// there too, so the marker hangs beside the text rather than leading
    /// its first line. A marker wider than its gutter ("10." at a large
    /// text size) moves its item's text along rather than past the next
    /// tab interval. The tab copies as the space after the marker.
    ///
    /// A nested list (`depth` 1 and in) moves its whole gutter in by
    /// `nestedListIndent` a level.
    static func listItemLayout(
        marker: String,
        ordered: Bool,
        depth: Int = 0,
        markerFont: UIFont,
        markerColor: UIColor,
        lineSpacing: CGFloat,
        chatTextSize: ChatTextAppearance
    ) -> (prefix: NSAttributedString, style: NSMutableParagraphStyle) {
        let leading = CGFloat(max(depth, 0)) * nestedListIndent(chatTextSize: chatTextSize)
        let markerAttributes: [NSAttributedString.Key: Any] = [
            .font: markerFont,
            .foregroundColor: markerColor
        ]
        let markerColumn = ChatTypography.dimension(ordered ? 24 : 12, appearance: chatTextSize)
        let markerWidth = (marker as NSString).size(withAttributes: markerAttributes).width
        let textStart = leading + max(markerColumn, markerWidth) + Spacing.listMarkerToText

        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        style.firstLineHeadIndent = leading + max(0, markerColumn - markerWidth)
        style.headIndent = textStart
        style.tabStops = [NSTextTab(textAlignment: .natural, location: textStart, options: [:])]
        style.defaultTabInterval = textStart

        let prefix = NSMutableAttributedString(string: marker, attributes: markerAttributes)
        var tabAttributes = markerAttributes
        tabAttributes[copiesAs] = " "
        prefix.append(NSAttributedString(string: "\t", attributes: tabAttributes))
        return (prefix, style)
    }

    /// The run's text. Each paragraph keeps its block view's line spacing,
    /// and the space under a block's or list item's last line makes up the
    /// gap the stack put between their views. Copying it through
    /// `copyableText` gives the text copying its blocks did: blocks a blank
    /// line apart, each list item with its marker and a space in front.
    @MainActor
    static func attributedText(
        for blocks: ArraySlice<MarkdownBlock>,
        references: MarkdownReferenceContext,
        foregroundStyle: Color,
        usesAccentSurface: Bool,
        chatTextSize: ChatTextAppearance
    ) -> NSAttributedString {
        let bodyFont = ChatTypography.font(for: .body, appearance: chatTextSize)
        let textColor = usesAccentSurface ? UIColor.white : UIColor(foregroundStyle)
        let markerColor = usesAccentSurface
            ? UIColor.white.withAlphaComponent(0.92)
            : UIColor(Color.conduitAccent)
        func inline(_ source: String, font: UIFont) -> NSAttributedString {
            InlineMarkdownContent.bridged(
                source: source,
                references: references,
                foregroundStyle: foregroundStyle,
                usesAccentSurface: usesAccentSurface,
                font: font,
                trailingCharacterOpacities: []
            )
        }

        func lineStyle(_ lineSpacing: CGFloat) -> NSMutableParagraphStyle {
            let style = NSMutableParagraphStyle()
            style.lineSpacing = lineSpacing
            return style
        }

        func listItems(_ items: [String], ordered: Bool, start: Int = 1, depth: Int) -> [Paragraph] {
            let markerFont = listMarkerFont(chatTextSize: chatTextSize)
            return items.enumerated().map { (index, item) -> Paragraph in
                let (prefix, style) = listItemLayout(
                    marker: ordered ? "\(start + index)." : "•",
                    ordered: ordered,
                    depth: depth,
                    markerFont: markerFont,
                    markerColor: markerColor,
                    lineSpacing: Spacing.listItemLineSpacing,
                    chatTextSize: chatTextSize
                )
                let content = NSMutableAttributedString(attributedString: prefix)
                content.append(inline(item, font: bodyFont))
                let isLast = index == items.count - 1
                return Paragraph(
                    content: content,
                    style: style,
                    spacingAfter: isLast
                        ? 0
                        : gap(Spacing.betweenListItems, above: Spacing.listItemLineSpacing)
                )
            }
        }

        var paragraphs: [Paragraph] = []
        var previousBlock: MarkdownBlock?
        for block in blocks {
            let blockParagraphs: [Paragraph]
            let inOutline = continuesOutline(block, after: previousBlock)
            previousBlock = block
            var gapAbove = inOutline ? Spacing.betweenListItems : Spacing.betweenBlocks
            switch block {
            case .heading(let level, let text):
                blockParagraphs = [Paragraph(
                    content: inline(text, font: MarkdownHeading.font(for: level, chatTextSize: chatTextSize)),
                    style: lineStyle(0)
                )]
                gapAbove += Spacing.aboveHeading(level: level)
            case .paragraph(let text):
                blockParagraphs = [Paragraph(
                    content: inline(text, font: bodyFont),
                    style: lineStyle(Spacing.paragraphLineSpacing)
                )]
            case .unorderedList(let items, let depth):
                blockParagraphs = listItems(items, ordered: false, depth: depth)
            case .orderedList(let items, let start, let depth):
                blockParagraphs = listItems(items, ordered: true, start: start, depth: depth)
            default:
                assertionFailure("only blocks that join a prose run reach its text")
                blockParagraphs = []
            }
            guard let first = blockParagraphs.first else { continue }
            if let above = paragraphs.indices.last {
                paragraphs[above].spacingAfter = gap(gapAbove, above: first.style.lineSpacing)
                // A nested list copies on the next line, as its items do.
                paragraphs[above].endsBlock = !inOutline
            }
            paragraphs.append(contentsOf: blockParagraphs)
        }

        let result = NSMutableAttributedString()
        for (index, paragraph) in paragraphs.enumerated() {
            let start = result.length
            result.append(paragraph.content)
            let isLast = index == paragraphs.count - 1
            if !isLast {
                let lastFont = paragraph.content.length > 0
                    ? paragraph.content.attribute(.font, at: paragraph.content.length - 1, effectiveRange: nil) as? UIFont
                    : nil
                var breakAttributes: [NSAttributedString.Key: Any] = [
                    .font: lastFont ?? bodyFont,
                    .foregroundColor: textColor
                ]
                if paragraph.endsBlock {
                    breakAttributes[copiesAs] = "\n\n"
                }
                result.append(NSAttributedString(string: "\n", attributes: breakAttributes))
            }
            let range = NSRange(location: start, length: result.length - start)
            guard range.length > 0 else { continue }
            result.addAttribute(.paragraphStyle, value: paragraph.style, range: range)
            if paragraph.spacingAfter > 0 {
                // Only the paragraph's last line gets the space under it: a
                // line break inside it stays as tight as in its own view.
                let lastLine = (result.string as NSString).paragraphRange(
                    for: NSRange(location: NSMaxRange(range) - 1, length: 0)
                )
                let spaced = (paragraph.style.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
                spaced.paragraphSpacing = paragraph.spacingAfter
                result.addAttribute(.paragraphStyle, value: spaced, range: NSIntersectionRange(lastLine, range))
            }
        }
        return NSAttributedString(attributedString: result)
    }
}

/// A run of prose blocks in one text view, as one selection segment.
struct MarkdownProseRunView: View {
    let text: NSAttributedString
    let topPadding: CGFloat
    let foregroundStyle: Color
    let usesAccentSurface: Bool
    let selectionCoordinator: MarkdownSelectionCoordinator?
    let selectionSegment: MarkdownSelectionSegmentDescriptor?
    @Environment(\.chatTextSize) private var chatTextSize

    var body: some View {
        SelectableTextView(
            attributedText: text,
            font: ChatTypography.font(for: .body, appearance: chatTextSize),
            textColor: usesAccentSurface ? .white : UIColor(foregroundStyle),
            linkColor: usesAccentSurface ? .white : .link,
            selectionCoordinator: selectionCoordinator,
            selectionSegment: selectionSegment,
            keepsParagraphStyles: true
        )
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, topPadding)
    }
}

/// Prose runs share one text view. Set by the chat, where answers mount and
/// unmount as the transcript scrolls; elsewhere every block keeps its own.
private struct MarkdownJoinsProseRunsKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var markdownJoinsProseRuns: Bool {
        get { self[MarkdownJoinsProseRunsKey.self] }
        set { self[MarkdownJoinsProseRunsKey.self] = newValue }
    }
}
