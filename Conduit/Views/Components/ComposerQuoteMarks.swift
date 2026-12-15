import SwiftUI
import UIKit

/// The passages waiting in a composer as quotes, marked where they stand in
/// their replies (desktop issue 1672): each lit behind its words, with its
/// chip's number before it. A tap on the number opens that quote's comment,
/// as a tap on its chip does. A composer publishes its quotes as they
/// change; the reply's text blocks (registered as for pinned passages,
/// #1147) redraw their marks. Two composers on screen (an iPad's chat
/// beside another) each keep their own.
@MainActor
enum ComposerQuoteMarks {
    struct Mark: Equatable {
        let messageID: String
        let passage: String
        let number: Int
        /// The composer that holds it, which opens its comment.
        let owner: UUID
        /// The block it was selected in and which of its matches: no other
        /// block's copy is marked.
        var occurrence: QuoteOccurrence? = nil
    }

    private static var marksByOwner: [UUID: [Mark]] = [:]
    private static var openers: [UUID: (Int) -> Void] = [:]
    private static let hosts = NSHashTable<SelectableTextViewHostView>.weakObjects()

    static func register(_ host: SelectableTextViewHostView) {
        hosts.add(host)
        host.refreshQuoteMarks()
    }

    /// `owner`'s quotes now: only passages selected in a reply are marked.
    /// Nil (or no passage) takes its marks away.
    static func publish(owner: UUID, reference: ComposerReplyReference?, open: @escaping (Int) -> Void) {
        let marks = (reference?.quotes ?? []).enumerated().compactMap { index, quote -> Mark? in
            guard quote.isPassage, let messageID = quote.messageID else { return nil }
            return Mark(messageID: messageID, passage: quote.text, number: index + 1, owner: owner, occurrence: quote.occurrence)
        }
        guard marksByOwner[owner] ?? [] != marks else {
            openers[owner] = marks.isEmpty ? nil : open
            return
        }
        marksByOwner[owner] = marks.isEmpty ? nil : marks
        openers[owner] = marks.isEmpty ? nil : open
        for host in hosts.allObjects { host.refreshQuoteMarks() }
    }

    static func marks(inMessage messageID: String) -> [Mark] {
        marksByOwner.values.flatMap { $0.filter { $0.messageID == messageID } }
    }

    /// Draws the marks of the reply's other blocks on screen again.
    static func refreshBlocks(inMessage messageID: String, except host: SelectableTextViewHostView) {
        // Once: a block it redraws whose words changed too doesn't redraw
        // them all again.
        guard !refreshingBlocks else { return }
        refreshingBlocks = true
        defer { refreshingBlocks = false }
        for other in hosts.allObjects where other !== host && other.replyMessageID == messageID {
            other.refreshQuoteMarks()
        }
    }

    private static var refreshingBlocks = false

    /// Whether a block of the reply on screen has these words now.
    static func showsBlock(_ key: String, inMessage messageID: String) -> Bool {
        hosts.allObjects.contains { $0.replyMessageID == messageID && $0.window != nil && $0.quoteBlockKey == key }
    }

    static func open(_ mark: Mark) {
        openers[mark.owner]?(mark.number)
    }
}

extension SelectableTextViewHostView {
    /// Draws this block's quote marks again: after the quotes change, the
    /// block shows another reply, or its size changes.
    func refreshQuoteMarks() {
        for view in quoteMarkViews { view.removeFromSuperview() }
        quoteMarkViews = []
        guard let replyMessageID, window != nil else { return }
        let marks = ComposerQuoteMarks.marks(inMessage: replyMessageID)
        guard !marks.isEmpty else { return }
        // A picture drawn in a link's words reads as its alt text, as the
        // passage was copied (InlineTextPicture), as the pin flash reads it.
        let readable = InlineTextPictures.readable(displayedAttributedText)
        let text = readable?.string ?? displayedText
        func drawn(_ ranges: [NSRange]) -> [NSRange] {
            guard let readable else { return ranges }
            return InlineTextPictures.drawnRanges(ranges, offsets: readable.drawnOffsets)
        }
        let tint = UIColor(Color.conduitAccent)
        let block = PinnedPassageMatch.blockKey(text)
        // Words changed (a reply streaming): a quote selected in this block
        // falls back to its words in the others, which draw again.
        let keyChanged = quoteMarksBlockKey.map { $0 != block } ?? false
        quoteMarksBlockKey = block
        if keyChanged { ComposerQuoteMarks.refreshBlocks(inMessage: replyMessageID, except: self) }
        for mark in marks {
            // Selected in one block: that place in it, and nothing in any
            // other block, a copy of it or a line of it (issue 4524, #4654's
            // review). Two blocks with the very same words share a key, so
            // both are marked. A block whose words changed since (a reply
            // still streaming then) is no longer there: the passage is
            // looked for as if no block were named.
            var occurrence: Int?
            if let selected = mark.occurrence {
                if selected.block == block {
                    occurrence = selected.index
                } else if ComposerQuoteMarks.showsBlock(selected.block, inMessage: replyMessageID) {
                    continue
                }
            }
            // A composer's quote keeps its short lines (`Yes`, `No`) where
            // each is a whole line, as the pin flash doesn't.
            let ranges = drawn(PinnedPassageMatch.ranges(of: mark.passage, in: text, occurrence: occurrence, keepsShortLines: true))
            guard !ranges.isEmpty else { continue }
            let rects = passageRects(for: ranges)
            guard let first = rects.first else { continue }
            for rect in rects {
                let light = UIView(frame: rect.insetBy(dx: -1, dy: 0))
                light.backgroundColor = tint.withAlphaComponent(0.22)
                light.layer.cornerRadius = 3
                light.layer.cornerCurve = .continuous
                light.isUserInteractionEnabled = false
                insertSubview(light, at: 0)
                quoteMarkViews.append(light)
            }
            // The number goes where the passage starts: on the block that
            // holds its first line, when it runs across several.
            let head = mark.passage.split(whereSeparator: \.isNewline).first.map(String.init) ?? mark.passage
            // One line: the ranges just found (its showing in this block).
            // A longer passage's first line is looked for as it reads, a
            // short one inside a longer line too (occurrence 0: the first).
            guard head == mark.passage
                    || !PinnedPassageMatch.ranges(of: head, in: text, occurrence: 0, keepsShortLines: true).isEmpty
            else { continue }
            let badge = QuoteMarkBadge(number: mark.number, tint: tint) { ComposerQuoteMarks.open(mark) }
            let size = badge.intrinsicContentSize
            badge.frame = CGRect(
                x: min(max(0, first.minX - size.width / 2), max(0, bounds.width - size.width)),
                y: max(0, first.minY - size.height / 2),
                width: size.width,
                height: size.height
            )
            addSubview(badge)
            quoteMarkViews.append(badge)
        }
    }

    /// The key of this block's words as a quote names them.
    var quoteBlockKey: String {
        PinnedPassageMatch.blockKey(InlineTextPictures.readable(displayedAttributedText)?.string ?? displayedText)
    }

    /// This block and which of its matches of `passage` a selection starting
    /// at `location` (in the drawn text) is, so a copy in another block isn't
    /// marked too (#4654's review); nil when the block doesn't hold it.
    func quoteOccurrence(of passage: String, at location: Int) -> QuoteOccurrence? {
        let readable = InlineTextPictures.readable(displayedAttributedText)
        let text = readable?.string ?? displayedText
        let matches = PinnedPassageMatch.wholeRanges(of: passage, in: text)
        guard !matches.isEmpty else { return nil }
        let drawnMatches = matches.map { match in
            readable.flatMap { InlineTextPictures.drawnRanges([match], offsets: $0.drawnOffsets).first } ?? match
        }
        // The match the selection starts at; else the first after it.
        let index = drawnMatches.firstIndex { $0.location == location }
            ?? drawnMatches.firstIndex { NSMaxRange($0) > location } ?? 0
        return QuoteOccurrence(block: PinnedPassageMatch.blockKey(text), index: index)
    }

    /// A size change moves the words: the marks follow once layout settles.
    func quoteMarksNeedLayout() {
        guard let replyMessageID, !ComposerQuoteMarks.marks(inMessage: replyMessageID).isEmpty || !quoteMarkViews.isEmpty else { return }
        Task { @MainActor [weak self] in self?.refreshQuoteMarks() }
    }
}

/// A quote's number on its passage, a tap away from its comment.
private final class QuoteMarkBadge: UIButton {
    private let onTap: () -> Void

    init(number: Int, tint: UIColor, onTap: @escaping () -> Void) {
        self.onTap = onTap
        super.init(frame: .zero)
        var configuration = UIButton.Configuration.filled()
        configuration.baseBackgroundColor = tint
        configuration.baseForegroundColor = .white
        configuration.cornerStyle = .capsule
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 1, leading: 5, bottom: 1, trailing: 5)
        var title = AttributedString(String(number))
        // Scales with the text size, as the chips' numbers do.
        title.font = UIFontMetrics(forTextStyle: .caption2).scaledFont(for: UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .bold))
        configuration.attributedTitle = title
        self.configuration = configuration
        accessibilityLabel = AppLocalization.string("Quote \(String(number))")
        accessibilityHint = AppLocalization.string("Add or change its comment")
        addAction(UIAction { [weak self] _ in
            Haptics.selection()
            self?.onTap()
        }, for: .primaryActionTriggered)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// A small mark, with room around it for a finger.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: -10, dy: -10).contains(point)
    }
}
