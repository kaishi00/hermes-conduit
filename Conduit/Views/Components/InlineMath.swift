//
//  InlineMath.swift
//  Conduit
//
//  A formula inside a sentence, `$E=mc^2$` or `\(E=mc^2\)`, drawn in the line
//  with the words around it (issue 3572). A formula block (`$$…$$`, `\[…\]` on
//  lines of their own) draws in its own page instead (MarkupBlock).
//
//  The formula is typeset on the phone (SwiftMath), as the text is laid out,
//  so the line takes its size from the first frame and nothing loads. One it
//  can't read keeps its source as written, delimiters and all. Copy, a pinned
//  passage and VoiceOver read the formula's source.
//

import SwiftMath
import UIKit

/// One formula found in a paragraph's text.
struct InlineMathSpan: Hashable, Sendable {
    /// What's typeset: the text between the delimiters.
    let latex: String
    /// The formula as the reply wrote it, delimiters included: what Copy
    /// gives, and what shows when it can't be typeset.
    let written: String
    /// `$$…$$` inside a sentence: typeset in display style.
    let display: Bool
}

/// The formula a character of the parsed text stands for.
enum InlineMathAttribute: AttributedStringKey {
    typealias Value = InlineMathSpan
    static let name = "ConduitInlineMath"
}

/// A picture or formula drawn in a line that reads as text: Copy, a pinned
/// passage and VoiceOver give `readableText` where it's drawn.
protocol InlineTextReadable: NSTextAttachment {
    var readableText: String { get }
}

/// Finds the formulas in a paragraph's text before Foundation parses it, so
/// its Markdown (a `\(` escape, `*` and `_` read as emphasis) never reaches
/// them: each becomes one mark character, which gets its formula back as
/// `InlineMathAttribute` once parsed (as InlinePictureMarks marks pictures).
///
/// A single dollar opens a formula only with a character other than a space
/// right after it, and closes one only with a character other than a space
/// right before it and no letter or digit right after it, on the same line,
/// so "$5 and $10" and "$HOME and $PATH" stay text (Pandoc's rule, with
/// letters too). `\$` is a dollar. `\(…\)` may run across a line break.
/// Code spans stay as written. The desktop reads the same rule
/// (hermes-conduit-desktop `state/replyMath.ts`).
enum InlineMathMarks {
    /// Private-use characters ReplyHTML's (E000–EFFF) and InlinePictureMarks'
    /// (F100–F8FF) marks don't use.
    static let base: UInt32 = 0xF000
    static let maximum = 0x100

    /// The key the bridge marks a formula's character with until it's drawn.
    static let pending = NSAttributedString.Key("ConduitInlineMathPending")

    private static let dollar: UInt16 = 0x24
    private static let backslash: UInt16 = 0x5C
    private static let newline: UInt16 = 0x0A

    /// `source` with each formula marked, and the formulas; nil when it has
    /// none.
    static func marking(_ source: String) -> (text: String, spans: [InlineMathSpan])? {
        guard source.contains("$") || source.contains("\\(") else { return nil }
        // Text already holding a mark's character would be read as one.
        guard !source.unicodeScalars.contains(where: { $0.value >= base && $0.value < base + UInt32(maximum) }) else { return nil }
        let found = spans(in: source)
        guard !found.isEmpty else { return nil }
        let ns = source as NSString
        let result = NSMutableString(string: source)
        // Marked from the end, so no range moves before it's used.
        for (index, span) in found.enumerated().reversed() {
            guard let scalar = Unicode.Scalar(base + UInt32(index)) else { return nil }
            result.replaceCharacters(in: span.range, with: String(Character(scalar)))
        }
        let marked = found.map { InlineMathSpan(latex: $0.latex, written: ns.substring(with: $0.range), display: $0.display) }
        return (result as String, marked)
    }

    /// The longest formula typeset in a line, in UTF-16 units: a longer one
    /// stays as written, so no reply makes a picture too large to draw.
    static let maximumLength = 600
    /// How far past `\(` its close is looked for: twice `maximumLength`, room
    /// for the spaces around a formula that's as long as may be drawn.
    static let searchLength = 2 * maximumLength

    /// The link addresses in `text`, where a `$` is never a formula.
    static func linkDestinations(in text: String) -> [NSRange] {
        let whole = NSRange(location: 0, length: (text as NSString).length)
        var found: [NSRange] = []
        if text.contains("]("), let pattern = linkDestinationPattern {
            found += pattern.matches(in: text, range: whole).map {
                NSRange(location: $0.range.location + 1, length: $0.range.length - 1)
            }
        }
        // A reference definition's line, an autolink's `<…>` and a bare web
        // address are link addresses too (desktop's replyMath.ts). Bare means
        // the schemes the parser links bare, ftp too, as MarkdownTildes reads them.
        if text.contains("]:") {
            found += referenceDefinitions(in: text)
        }
        if text.contains("<"), let pattern = autolinkPattern {
            found += pattern.matches(in: text, range: whole).map(\.range)
        }
        if text.contains("://") || text.contains("www."), let pattern = bareAddressPattern {
            // It ends at a `)` it didn't open, as MarkdownTildes reads it:
            // `(https://example.com/)$x$` (issue 3612).
            let units = Array(text.utf16)
            found += pattern.matches(in: text, range: whole).map { match in
                var depth = 0
                var end = match.range.location
                while end < NSMaxRange(match.range) {
                    let unit = units[end]
                    // An escaped `\(` (or another escape) is the address's own;
                    // the pattern already ends a bare address before `\)` (issue 3591).
                    if unit == 0x5C, end + 1 < NSMaxRange(match.range) {
                        end += 2
                        continue
                    }
                    if unit == 0x28 { depth += 1 }
                    if unit == 0x29 {
                        if depth == 0 { break }
                        depth -= 1
                    }
                    end += 1
                }
                return NSRange(location: match.range.location, length: end - match.range.location)
            }
        }
        return found
    }
    /// The inline links' addresses, `](…)`: a formula holding a whole one
    /// would hide the link, so none may (issue 3591).
    static func inlineLinkDestinations(in text: String) -> [NSRange] {
        // A whole link, its `[label]` too: `](x)` with no label is text.
        guard text.contains("]("), let pattern = inlineLinkPattern else { return [] }
        return pattern.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)).map(\.range)
    }

    /// The reference definitions' lines the parser takes out of the text:
    /// one at the start, after a blank line, a heading or another definition. One
    /// that continues a paragraph is drawn as text, so its formulas draw
    /// (issue 3591).
    static func referenceDefinitions(in text: String) -> [NSRange] {
        guard let pattern = referenceDefinitionPattern else { return [] }
        let ns = text as NSString
        var found: [NSRange] = []
        for match in pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let start = match.range.location
            guard start > 0 else { found.append(match.range); continue }
            let previous = ns.lineRange(for: NSRange(location: start - 1, length: 0))
            let line = ns.substring(with: previous)
            if line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || line.range(of: #"^ {0,3}#{1,6}(?:[ \t]|$)"#, options: .regularExpression) != nil
                || line.range(of: #"^ {0,3}(?:(?:-[ \t]*){3,}|(?:\*[ \t]*){3,}|(?:_[ \t]*){3,})\n?$"#, options: .regularExpression) != nil
                || found.last.map({ NSLocationInRange($0.location, previous) }) == true {
                found.append(match.range)
            }
        }
        return found
    }

    /// An inline link's `(address "title")` after its `]`.
    private static let destination = #"\((?:[^()\s]|\([^()\s]*\))*(?:\s+"[^"\n]*")?\)"#
    /// A link's `[label]`: escapes, and brackets one level deep, as the
    /// parser takes them (`[the [main] branch]`, `[a\]b]`).
    private static let label = #"\[(?:\\.|[^\[\]\\\n]|\[(?:\\.|[^\[\]\\\n])*\])*\]"#
    private static let inlineLinkPattern = try? NSRegularExpression(pattern: label + destination)
    private static let linkDestinationPattern = try? NSRegularExpression(pattern: #"\]"# + destination)
    private static let referenceDefinitionPattern = try? NSRegularExpression(pattern: #"^ {0,3}\[(?!\^)[^\]\n]+\]:[^\n]*"#, options: .anchorsMatchLines)
    private static let autolinkPattern = try? NSRegularExpression(pattern: #"<[A-Za-z][A-Za-z0-9+.-]{1,31}:[^<>\s]*>"#)
    private static let bareAddressPattern = try? NSRegularExpression(pattern: #"\b(?:https?://|ftp://|www\.)(?:[^\s<$\\]|\\(?!\))|\$(?!\$))*"#)

    /// The formulas in `text`, outside its code spans and link addresses, at
    /// most `maximum`.
    static func spans(in text: String) -> [(range: NSRange, latex: String, display: Bool)] {
        let units = Array(text.utf16)
        // A link address keeps its own dollars: a formula may not open or
        // close inside one, though it may hold one (`$$\text{https://…}$$`).
        let code = ReplyHTML.codeSpans(in: text)
        let links = linkDestinations(in: text)
        let inlineLinks = inlineLinkDestinations(in: text)
        func inLink(_ at: Int) -> Bool { links.contains { NSLocationInRange(at, $0) } }
        /// Inside a code span or a link address: never a formula's start.
        func isExcluded(_ at: Int) -> Bool { inLink(at) || code.contains { NSLocationInRange(at, $0) } }
        /// A formula from `start` to `end` may not touch a code span, open or
        /// close inside a link address, or hold a whole inline link's.
        func holdsLink(_ start: Int, _ end: Int) -> Bool {
            inlineLinks.contains { start < $0.location && NSMaxRange($0) <= end }
        }
        func isRefused(_ start: Int, _ end: Int) -> Bool {
            inLink(start) || inLink(end - 1)
                || code.contains { start < NSMaxRange($0) && $0.location < end }
                || holdsLink(start, end)
        }
        // The close of a `$…$` refused for holding a whole link opens nothing:
        // it's that pair's, not the next formula's (`$$[docs](/help)$$ and
        // $$x$$`). Formulas inside its label are still read.
        var spentCloses: Set<Int> = []
        func isSpace(_ at: Int) -> Bool {
            guard at >= 0, at < units.count else { return true }
            guard let scalar = Unicode.Scalar(units[at]) else { return false }
            return scalar.properties.isWhitespace
        }
        func isWordCharacter(_ at: Int) -> Bool {
            guard at < units.count, let scalar = Unicode.Scalar(units[at]) else { return false }
            return scalar.properties.isAlphabetic || scalar.properties.numericType != nil
        }
        func string(_ start: Int, _ end: Int) -> String {
            String(decoding: units[start..<end], as: UTF16.self)
        }

        /// The close a formula opened before `start` takes, looking from
        /// `start` to the line's end: the first dollar decides (a pair of
        /// them for a display formula; a single one with no space before it
        /// and no dollar or word after it). Where the look stopped too.
        func scanClose(_ start: Int, double: Bool) -> (closing: Int?, stop: Int) {
            var cursor = start
            while cursor < units.count, units[cursor] != newline {
                if units[cursor] == backslash {
                    // A backslash ending the line is a line break, not an escape.
                    if cursor + 1 < units.count, units[cursor + 1] == newline { break }
                    cursor += 2
                    continue
                }
                if units[cursor] == dollar {
                    if double {
                        if cursor + 1 < units.count, units[cursor + 1] == dollar { return (cursor, cursor) }
                    } else if !isSpace(cursor - 1),
                              !(cursor + 1 < units.count && units[cursor + 1] == dollar),
                              !isWordCharacter(cursor + 1) {
                        return (cursor, cursor)
                    }
                    return (nil, cursor)
                }
                cursor += 1
            }
            return (nil, min(cursor, units.count))
        }

        var found: [(range: NSRange, latex: String, display: Bool)] = []
        var index = 0
        while index < units.count, found.count < maximum {
            if isExcluded(index) { index += 1; continue }
            let unit = units[index]
            if unit == backslash {
                if index + 1 < units.count, units[index + 1] == 0x28 {
                    // The close is looked for only as far as a formula may run,
                    // so a paragraph of unclosed `\(` stays linear.
                    let limit = min(units.count, index + 2 + searchLength + 2)
                    var close = index + 2
                    while close + 1 < limit, !(units[close] == backslash && units[close + 1] == 0x29) { close += 1 }
                    if close + 1 < limit {
                        let latex = string(index + 2, close)
                        let trimmed = latex.trimmingCharacters(in: .whitespacesAndNewlines)
                        let crossesBlankLine = latex.range(of: #"\n\s*\n"#, options: .regularExpression) != nil
                        if !trimmed.isEmpty, trimmed.utf16.count <= maximumLength, !crossesBlankLine, !isRefused(index, close + 2) {
                            found.append((NSRange(location: index, length: close + 2 - index), trimmed, false))
                            index = close + 2
                            continue
                        }
                    }
                }
                // An escaped character, `\$` included, is text.
                index += 2
                continue
            }
            guard unit == dollar else { index += 1; continue }
            let double = index + 1 < units.count && units[index + 1] == dollar
            let open = double ? 2 : 1
            if spentCloses.contains(index) { index += open; continue }
            let from = index + open
            // Only a single dollar needs a character other than a space
            // beside it: `$$ x+y $$` is a formula, `$ x$` isn't.
            guard from < units.count, units[from] != dollar, double || !isSpace(from) else { index += open; continue }
            let (closing, stop) = scanClose(from, double: double)
            let latex = closing.map { string(from, $0).trimmingCharacters(in: .whitespaces) } ?? ""
            guard let closing, !latex.isEmpty, latex.utf16.count <= maximumLength,
                  !isRefused(index, closing + open) else {
                if let closing, !latex.isEmpty, holdsLink(index, closing + open) { spentCloses.insert(closing) }
                // A label's own dollars stop the scan before the pair's close
                // (`$$[a $y$ b](/help)$$`, `$$x [a $y$ b](/help) $$`): the
                // scan goes on from the label's end, through the address, and
                // the first close it would take is the pair's. One in the
                // address (`$[a $y$ b](/x$?q)$(x)$`) leaves the dollar after
                // the link to open (issue 3624).
                if closing == nil, stop < units.count, units[stop] == dollar,
                   let link = inlineLinks.first(where: { from <= $0.location && NSLocationInRange(stop, $0) }),
                   let address = links.first(where: { NSLocationInRange($0.location, link) && NSMaxRange($0) == NSMaxRange(link) }),
                   stop < address.location,
                   let carried = scanClose(address.location, double: double).closing,
                   carried >= NSMaxRange(link) {
                    spentCloses.insert(carried)
                }
                index += open
                continue
            }
            found.append((NSRange(location: index, length: closing + open - index), latex, double))
            index = closing + open
        }
        return found
    }

    /// `attributed` with each mark carrying its formula as
    /// `InlineMathAttribute`; the bridge draws it (SelectableTextView).
    static func applying(_ spans: [InlineMathSpan], to attributed: AttributedString) -> AttributedString {
        let characters = attributed.characters
        var result = AttributedString()
        var segmentStart = characters.startIndex
        var index = characters.startIndex
        while index < characters.endIndex {
            let next = characters.index(after: index)
            let character = characters[index]
            if character.unicodeScalars.count == 1, let scalar = character.unicodeScalars.first,
               scalar.value >= base, scalar.value < base + UInt32(maximum),
               Int(scalar.value - base) < spans.count {
                result.append(attributed[segmentStart..<index])
                var mark = AttributedString(attributed[index..<next])
                mark[InlineMathAttribute.self] = spans[Int(scalar.value - base)]
                result.append(mark)
                segmentStart = next
            }
            index = next
        }
        result.append(attributed[segmentStart..<characters.endIndex])
        return result
    }

    /// Draws each formula the bridge marked `pending`: its typeset picture,
    /// in the run's font and color, or its source as written when it can't
    /// be typeset.
    static func place(in bridged: NSMutableAttributedString, defaultFont: UIFont, defaultColor: UIColor) {
        var marks: [(location: Int, span: InlineMathSpan)] = []
        bridged.enumerateAttribute(pending, in: NSRange(location: 0, length: bridged.length), options: []) { value, range, _ in
            guard let span = value as? InlineMathSpan else { return }
            // Two marks side by side with the same formula come as one range.
            for location in range.location..<NSMaxRange(range) { marks.append((location, span)) }
        }
        guard !marks.isEmpty else { return }
        for mark in marks.reversed() {
            var attributes = bridged.attributes(at: mark.location, effectiveRange: nil)
            attributes[pending] = nil
            let font = attributes[.font] as? UIFont ?? defaultFont
            let color = attributes[.foregroundColor] as? UIColor ?? defaultColor
            let replacement: NSAttributedString
            if let formula = InlineTextMath(span: mark.span, font: font, color: color) {
                attributes[.attachment] = formula
                replacement = NSAttributedString(string: "\u{FFFC}", attributes: attributes)
            } else {
                replacement = NSAttributedString(string: mark.span.written, attributes: attributes)
            }
            bridged.replaceCharacters(in: NSRange(location: mark.location, length: 1), with: replacement)
        }
    }
}

/// A formula drawn in a line: typeset once for its size, so the line is laid
/// out around it from the start, and drawn in the text's color as it's shown
/// (light or dark). Wider than its line, it's scaled down to fit.
final class InlineTextMath: NSTextAttachment, InlineTextReadable {
    let span: InlineMathSpan
    let fontSize: CGFloat
    let color: UIColor

    var readableText: String { span.written }

    /// Nil when the formula can't be typeset.
    init?(span: InlineMathSpan, font: UIFont, color: UIColor) {
        guard let metrics = InlineMathRenderer.metrics(latex: span.latex, fontSize: font.pointSize, display: span.display) else { return nil }
        self.span = span
        self.fontSize = font.pointSize
        self.color = color
        super.init(data: nil, ofType: nil)
        bounds = CGRect(x: 0, y: -metrics.baseline, width: metrics.size.width, height: metrics.size.height)
        // TextKit 2 asks `image(for:…)` instead of a view, in the text view
        // and in the canvas that draws it until touched alike.
        allowsTextAttachmentView = false
        accessibilityLabel = span.written
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private var typesetImage: UIImage? {
        InlineMathRenderer.image(
            latex: span.latex,
            fontSize: fontSize,
            display: span.display,
            color: color.resolvedColor(with: UITraitCollection.current)
        )
    }

    override func image(
        for bounds: CGRect,
        attributes: [NSAttributedString.Key: Any],
        location: any NSTextLocation,
        textContainer: NSTextContainer?
    ) -> UIImage? {
        typesetImage
    }

    override func image(
        forBounds imageBounds: CGRect,
        textContainer: NSTextContainer?,
        characterIndex charIndex: Int
    ) -> UIImage? {
        typesetImage
    }

    override func attachmentBounds(
        for attributes: [NSAttributedString.Key: Any],
        location: any NSTextLocation,
        textContainer: NSTextContainer?,
        proposedLineFragment: CGRect,
        position: CGPoint
    ) -> CGRect {
        fitted(to: proposedLineFragment.width)
    }

    override func attachmentBounds(
        for textContainer: NSTextContainer?,
        proposedLineFragment lineFrag: CGRect,
        glyphPosition position: CGPoint,
        characterIndex charIndex: Int
    ) -> CGRect {
        fitted(to: lineFrag.width)
    }

    /// The formula's bounds, scaled down to `width` when wider.
    func fitted(to width: CGFloat) -> CGRect {
        guard width > 0, bounds.width > width else { return bounds }
        let scale = width / bounds.width
        return CGRect(x: 0, y: bounds.minY * scale, width: width, height: bounds.height * scale)
    }

    /// Two texts made from the same Markdown compare equal, so a text made
    /// again (a streaming reply, a row drawn again) isn't laid out again.
    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? InlineTextMath else { return false }
        return other.span == span && other.fontSize == fontSize && other.color.isEqual(color)
    }

    override var hash: Int {
        var hasher = Hasher()
        hasher.combine(span)
        hasher.combine(fontSize)
        hasher.combine(color.hash)
        return hasher.finalize()
    }
}

/// Typesets formulas with SwiftMath and keeps what it made: each formula's
/// size by its source, size and style, and its picture by color too.
enum InlineMathRenderer {
    struct Metrics {
        let size: CGSize
        /// From the picture's foot up to the formula's baseline.
        let baseline: CGFloat
    }

    private final class MetricsBox {
        let value: Metrics?
        init(_ value: Metrics?) { self.value = value }
    }

    /// A formula drawn larger than this, in points, shows as written.
    static let maximumSide: CGFloat = 4096

    private static let lock = NSLock()
    private static let metricsCache: NSCache<NSString, MetricsBox> = {
        let cache = NSCache<NSString, MetricsBox>()
        cache.countLimit = 1000
        return cache
    }()
    private static let images: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 400
        return cache
    }()

    /// The formula's size and baseline, or nil when it can't be typeset.
    static func metrics(latex: String, fontSize: CGFloat, display: Bool) -> Metrics? {
        let key = NSString(string: "\(fontSize)\u{0}\(display)\u{0}\(latex)")
        if let box = metricsCache.object(forKey: key) { return box.value }
        let typeset = typeset(latex: latex, fontSize: fontSize, display: display, color: .black)
        metricsCache.setObject(MetricsBox(typeset?.metrics), forKey: key)
        if let typeset {
            images.setObject(typeset.image, forKey: imageKey(latex: latex, fontSize: fontSize, display: display, color: .black))
        }
        return typeset?.metrics
    }

    /// The formula drawn in `color` (already resolved for light or dark).
    static func image(latex: String, fontSize: CGFloat, display: Bool, color: UIColor) -> UIImage? {
        let key = imageKey(latex: latex, fontSize: fontSize, display: display, color: color)
        if let image = images.object(forKey: key) { return image }
        guard let image = typeset(latex: latex, fontSize: fontSize, display: display, color: color)?.image else { return nil }
        images.setObject(image, forKey: key)
        return image
    }

    private static func imageKey(latex: String, fontSize: CGFloat, display: Bool, color: UIColor) -> NSString {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return NSString(string: "\(fontSize)\u{0}\(display)\u{0}\(red),\(green),\(blue),\(alpha)\u{0}\(latex)")
    }

    private static func typeset(latex: String, fontSize: CGFloat, display: Bool, color: UIColor) -> (image: UIImage, metrics: Metrics)? {
        guard !latex.isEmpty, fontSize > 0 else { return nil }
        lock.lock(); defer { lock.unlock() }
        var math = MathImage(
            latex: latex,
            fontSize: fontSize,
            textColor: color,
            labelMode: display ? .display : .text,
            textAlignment: .left
        )
        let (error, image, layout) = math.asImage()
        guard error == nil, let image, let layout, image.size.width > 0, image.size.height > 0,
              image.size.width <= maximumSide, image.size.height <= maximumSide else { return nil }
        // Where MathImage put the baseline: centered in the picture, the
        // formula at least half the font size tall.
        let height = max(layout.ascent + layout.descent, fontSize / 2)
        let baseline = (image.size.height - height) / 2 + layout.descent
        return (image, Metrics(size: image.size, baseline: baseline))
    }
}
