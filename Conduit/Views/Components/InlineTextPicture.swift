//
//  InlineTextPicture.swift
//  Conduit
//
//  A web picture inside a link's words, `[![T3](…/favicon.png) Open in T3](…)`,
//  drawn in the line as an icon the line's height (issue 3485). The text keeps
//  its size while the picture loads: the attachment takes a square the line's
//  height from the start, the picture fitted inside it once it arrives. A
//  picture that won't load draws a small picture symbol in its place, and the
//  next time the text is made it keeps its alt text, as before.
//

import UIKit

final class InlineTextPicture: NSTextAttachment, InlineTextReadable {
    let pictureURL: URL
    let altText: String
    let side: CGFloat

    var readableText: String { altText }

    init(url: URL, altText: String, font: UIFont) {
        self.pictureURL = url
        self.altText = altText
        self.side = font.ascender - font.descender
        super.init(data: nil, ofType: nil)
        // From the descender to the ascender: the font's own box, so the
        // line never grows for it.
        bounds = CGRect(x: 0, y: font.descender, width: side, height: side)
        // TextKit 2 asks `image(for:…)` instead of a view, in the text view
        // and in the canvas that draws it until touched alike.
        allowsTextAttachmentView = false
        accessibilityLabel = altText.isEmpty ? nil : altText
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func image(
        for bounds: CGRect,
        attributes: [NSAttributedString.Key: Any],
        location: any NSTextLocation,
        textContainer: NSTextContainer?
    ) -> UIImage? {
        InlineTextPictures.image(for: pictureURL, side: side)
    }

    override func image(
        forBounds imageBounds: CGRect,
        textContainer: NSTextContainer?,
        characterIndex charIndex: Int
    ) -> UIImage? {
        InlineTextPictures.image(for: pictureURL, side: side)
    }

    /// Two texts made from the same Markdown compare equal, so a text made
    /// again (a streaming reply, a row drawn again) isn't laid out again.
    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? InlineTextPicture else { return false }
        return other.pictureURL == pictureURL && other.altText == altText && other.side == side
    }

    override var hash: Int {
        var hasher = Hasher()
        hasher.combine(pictureURL)
        hasher.combine(altText)
        hasher.combine(side)
        return hasher.finalize()
    }
}

/// Loads and keeps the pictures inline text draws, and tells the text drawing
/// them when one arrives or fails.
enum InlineTextPictures {
    /// Posted on the main thread when a picture arrives or fails; `object` is
    /// its URL.
    static let didChange = Notification.Name("ConduitInlineTextPictureDidChange")

    /// Enough pixels for an icon the height of the largest chat text.
    static let maxPixelSize: CGFloat = 192

    private static let lock = NSLock()
    nonisolated(unsafe) private static var loading: Set<URL> = []
    /// When each failed: a failure is kept a while, so a picture that won't
    /// load isn't asked for on every draw, then tried again (a phone back
    /// online gets its icons).
    nonisolated(unsafe) private static var failed: [URL: Date] = [:]
    static let failureLifetime: TimeInterval = 300

    /// Whether `url` failed lately. Call with the lock held.
    private static func hasFailedLately(_ url: URL) -> Bool {
        guard let when = failed[url] else { return false }
        if Date().timeIntervalSince(when) < failureLifetime { return true }
        failed[url] = nil
        return false
    }
    /// Each picture fitted to the square it's drawn in, by URL and side.
    private static let fitted: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 400
        return cache
    }()

    /// Whether `url` can be drawn in a line: a web picture that hasn't
    /// already failed to load, which keeps its alt text instead.
    static func canDraw(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return false }
        lock.lock(); defer { lock.unlock() }
        return !hasFailedLately(url)
    }

    /// Whether the picture is ready to draw, or has failed: the text drawing
    /// it has nothing more to wait for.
    static func isSettled(_ url: URL) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return hasFailedLately(url) || BoundedRemoteImage.cachedImage(url, maxPixelSize: maxPixelSize) != nil
    }

    /// What the attachment draws now: the picture fitted to its square, a
    /// picture symbol once it has failed, or nothing while it loads (which
    /// starts the load).
    static func image(for url: URL, side: CGFloat) -> UIImage? {
        let key = NSString(string: "\(side)\u{0}\(url.absoluteString)")
        if let image = fitted.object(forKey: key) { return image }
        if let picture = BoundedRemoteImage.cachedImage(url, maxPixelSize: maxPixelSize) {
            let image = fit(picture, side: side)
            fitted.setObject(image, forKey: key)
            return image
        }
        lock.lock()
        let hasFailed = hasFailedLately(url)
        let starts = !hasFailed && loading.insert(url).inserted
        lock.unlock()
        if hasFailed { return symbol(side: side) }
        if starts {
            Task.detached(priority: .utility) {
                let outcome = await BoundedRemoteImage.load(url, maxPixelSize: maxPixelSize)
                lock.lock()
                loading.remove(url)
                if case .image = outcome { failed[url] = nil } else { failed[url] = Date() }
                lock.unlock()
                await MainActor.run {
                    NotificationCenter.default.post(name: didChange, object: url)
                }
            }
        }
        return blank(side: side)
    }

    /// `text` read with each picture as its alt text, as Copy gives it, and
    /// for each of its UTF-16 offsets the drawn text's: a pinned passage
    /// (taken through Copy) is found in what the reply reads, and flashed
    /// where it's drawn. A formula drawn in a line reads as written
    /// (InlineTextMath). Nil when `text` draws neither.
    static func readable(_ text: NSAttributedString) -> (string: String, drawnOffsets: [Int])? {
        var pieces: [(range: NSRange, alt: String)] = []
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length), options: []) { value, range, _ in
            if let drawn = value as? any InlineTextReadable { pieces.append((range, drawn.readableText)) }
        }
        guard !pieces.isEmpty else { return nil }
        let drawn = text.string as NSString
        var string = ""
        var offsets: [Int] = []
        var cursor = 0
        func keep(upTo end: Int) {
            guard end > cursor else { return }
            string += drawn.substring(with: NSRange(location: cursor, length: end - cursor))
            offsets += Array(cursor..<end)
        }
        for piece in pieces {
            keep(upTo: piece.range.location)
            let altLength = (piece.alt as NSString).length
            for location in piece.range.location..<NSMaxRange(piece.range) {
                string += piece.alt
                offsets += Array(repeating: location, count: altLength)
            }
            cursor = NSMaxRange(piece.range)
        }
        keep(upTo: drawn.length)
        return (string, offsets)
    }

    /// `ranges` of the readable text, as ranges of the drawn text.
    static func drawnRanges(_ ranges: [NSRange], offsets: [Int]) -> [NSRange] {
        ranges.compactMap { range in
            guard range.length > 0, range.location < offsets.count, NSMaxRange(range) <= offsets.count else { return nil }
            let start = offsets[range.location]
            return NSRange(location: start, length: offsets[NSMaxRange(range) - 1] + 1 - start)
        }
    }

    /// The URLs of the pictures `text` draws.
    static func pictureURLs(in text: NSAttributedString) -> Set<URL> {
        var urls: Set<URL> = []
        guard text.length > 0 else { return urls }
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length), options: []) { value, _, _ in
            if let picture = value as? InlineTextPicture { urls.insert(picture.pictureURL) }
        }
        return urls
    }

    /// The picture fitted inside the square, its own shape kept.
    private static func fit(_ picture: UIImage, side: CGFloat) -> UIImage {
        let size = picture.size
        guard size.width > 0, size.height > 0 else { return blank(side: side) }
        let scale = min(side / size.width, side / size.height)
        let drawn = CGSize(width: size.width * scale, height: size.height * scale)
        let format = UIGraphicsImageRendererFormat.preferred()
        format.opaque = false
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            picture.draw(in: CGRect(
                x: (side - drawn.width) / 2,
                y: (side - drawn.height) / 2,
                width: drawn.width,
                height: drawn.height
            ))
        }
    }

    /// The blank and the symbol, by side: asked for on every draw while a
    /// picture loads or after it failed.
    private static let placeholders: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 40
        return cache
    }()

    private static func blank(side: CGFloat) -> UIImage {
        let key = NSString(string: "blank\u{0}\(side)")
        if let image = placeholders.object(forKey: key) { return image }
        let image = drawBlank(side: side)
        placeholders.setObject(image, forKey: key)
        return image
    }

    private static func drawBlank(side: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat.preferred()
        format.opaque = false
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in }
    }

    private static func symbol(side: CGFloat) -> UIImage? {
        let key = NSString(string: "symbol\u{0}\(side)")
        if let image = placeholders.object(forKey: key) { return image }
        guard let image = drawSymbol(side: side) else { return nil }
        placeholders.setObject(image, forKey: key)
        return image
    }

    private static func drawSymbol(side: CGFloat) -> UIImage? {
        let configuration = UIImage.SymbolConfiguration(pointSize: side * 0.7)
        guard let symbol = UIImage(systemName: "photo", withConfiguration: configuration)?
            .withTintColor(.secondaryLabel, renderingMode: .alwaysOriginal) else { return nil }
        let format = UIGraphicsImageRendererFormat.preferred()
        format.opaque = false
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            let size = symbol.size
            symbol.draw(in: CGRect(x: (side - size.width) / 2, y: (side - size.height) / 2, width: size.width, height: size.height))
        }
    }

    #if DEBUG
    static func resetForTesting() {
        lock.lock()
        loading = []
        failed = [:]
        lock.unlock()
        fitted.removeAllObjects()
    }

    static func markFailedForTesting(_ url: URL, at when: Date = Date()) {
        lock.lock()
        failed[url] = when
        lock.unlock()
    }
    #endif
}

/// Calls back each time a picture a text draws in its lines arrives or
/// fails, while that text is the one shown: a load a draw starts later (its
/// picture dropped from memory meanwhile) redraws it too. Main thread only.
final class InlineTextPictureWatch {
    private var urls: Set<URL> = []
    private var observer: NSObjectProtocol?
    private var changed: (() -> Void)?

    /// Watches `text`'s pictures, in place of the last text's.
    func watch(_ text: NSAttributedString, changed: @escaping () -> Void) {
        urls = InlineTextPictures.pictureURLs(in: text)
        self.changed = changed
        if urls.isEmpty {
            stop()
        } else if observer == nil {
            observer = NotificationCenter.default.addObserver(
                forName: InlineTextPictures.didChange,
                object: nil,
                // Posted on the main thread: run there at once.
                queue: nil
            ) { [weak self] note in
                guard let url = note.object as? URL else { return }
                self?.arrived(url)
            }
        }
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        urls = []
        changed = nil
    }

    private func arrived(_ url: URL) {
        guard urls.contains(url) else { return }
        changed?()
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }
}

extension UITextView {
    /// Each text view's watch, dropped with the text view.
    private static let inlinePictureWatches = NSMapTable<UITextView, InlineTextPictureWatch>.weakToStrongObjects()

    /// Redraws the text as each picture drawn in its lines arrives or fails;
    /// the text keeps its size, so only the drawing changes.
    func watchInlinePictures() {
        let watch: InlineTextPictureWatch
        if let existing = Self.inlinePictureWatches.object(forKey: self) {
            watch = existing
        } else {
            guard InlineTextPictures.pictureURLs(in: attributedText).isEmpty == false else { return }
            watch = InlineTextPictureWatch()
            Self.inlinePictureWatches.setObject(watch, forKey: self)
        }
        watch.watch(attributedText) { [weak self] in
            guard let self else { return }
            if let textLayoutManager = self.textLayoutManager {
                textLayoutManager.invalidateLayout(for: textLayoutManager.documentRange)
                self.setNeedsLayout()
                textLayoutManager.textViewportLayoutController.layoutViewport()
            } else {
                self.layoutManager.invalidateDisplay(forCharacterRange: NSRange(location: 0, length: self.textStorage.length))
            }
        }
    }
}

/// Foundation's Markdown parse drops a picture's address when the picture
/// sits inside a link: `[![T3](…) Open in T3](…)` comes back as the link's
/// words "T3 Open in T3", with no `imageURL`. So each web picture in a
/// text is a mark in the text Foundation parses, its alt text between an
/// opening mark naming it and a closing mark, and gets its address back as
/// `imageURL` once parsed (as ReplyHTML marks a reply's text tags).
enum InlinePictureMarks {
    private static let openBase: UInt32 = 0xF100
    private static let maximum = 0x700
    private static let closeMark: Character = "\u{F8F1}"
    /// Stands in for an empty alt text, so the picture has a character to
    /// draw in; dropped where no link draws it.
    static let emptyAlt: Character = "\u{2060}"
    private static let picture = try? NSRegularExpression(
        pattern: #"!\[([^\]\n]*)\]\((https?://(?:[^\s()]|\([^\s()]*\))+)(?:\s+"[^"\n]*")?\)"#
    )

    /// `source` with each web picture marked, and the address each names;
    /// nil when it has none.
    static func marking(_ source: String) -> (text: String, urls: [URL])? {
        guard source.contains("![") else { return nil }
        // Text already holding a mark's character would be read as one.
        guard !source.unicodeScalars.contains(where: {
            (openBase..<openBase + UInt32(maximum)).contains($0.value) || $0 == closeMark.unicodeScalars.first!
        }) else { return nil }
        let ns = source as NSString
        let code = ReplyHTML.codeSpans(in: source)
        var urls: [URL] = []
        var replacements: [(range: NSRange, mark: String)] = []
        guard let picture else { return nil }
        for match in picture.matches(in: source, range: NSRange(location: 0, length: ns.length)) {
            if code.contains(where: { NSLocationInRange(match.range.location, $0) }) { continue }
            // `\![…](…)` is written as text.
            if match.range.location > 0, ns.character(at: match.range.location - 1) == 0x5C { continue }
            guard urls.count < maximum, let url = URL(string: ns.substring(with: match.range(at: 2))) else { continue }
            let alt = ns.substring(with: match.range(at: 1))
            let open = String(Character(Unicode.Scalar(openBase + UInt32(urls.count))!))
            replacements.append((match.range, open + (alt.isEmpty ? String(emptyAlt) : alt) + String(closeMark)))
            urls.append(url)
        }
        guard !urls.isEmpty else { return nil }
        let result = NSMutableString(string: source)
        for replacement in replacements.reversed() {
            result.replaceCharacters(in: replacement.range, with: replacement.mark)
        }
        return (result as String, urls)
    }

    /// The text `attributed` reads as, without the stand-in an empty alt
    /// text drew in (a word joiner a reply wrote stays).
    static func plainText(_ attributed: AttributedString) -> String {
        var text = ""
        for run in attributed.runs {
            let characters = attributed[run.range].characters
            // A formula reads as written (InlineMathMarks).
            if let math = run[InlineMathAttribute.self] {
                text += String(repeating: math.written, count: characters.count)
                continue
            }
            text += run.imageURL == nil ? String(characters) : String(characters.filter { $0 != emptyAlt })
        }
        return text
    }

    /// `attributed` without its marks, each picture's alt text carrying its
    /// address as `imageURL`.
    static func applying(_ urls: [URL], to attributed: AttributedString) -> AttributedString {
        let characters = attributed.characters
        var result = AttributedString()
        var current: Int?
        var segmentStart = characters.startIndex
        var index = characters.startIndex
        func flush(upTo end: AttributedString.Index) {
            guard segmentStart < end else { return }
            var piece = AttributedString(attributed[segmentStart..<end])
            if let current, current < urls.count {
                // An empty alt text outside a link has nothing to draw.
                if String(piece.characters) == String(emptyAlt), piece.runs.allSatisfy({ $0.link == nil }) { return }
                piece.imageURL = urls[current]
            }
            result.append(piece)
        }
        while index < characters.endIndex {
            let next = characters.index(after: index)
            let character = characters[index]
            if let scalar = character.unicodeScalars.first, character.unicodeScalars.count == 1 {
                if scalar.value >= openBase, scalar.value < openBase + UInt32(maximum) {
                    flush(upTo: index)
                    current = Int(scalar.value - openBase)
                    segmentStart = next
                } else if character == closeMark {
                    flush(upTo: index)
                    current = nil
                    segmentStart = next
                }
            }
            index = next
        }
        flush(upTo: characters.endIndex)
        return result
    }
}
