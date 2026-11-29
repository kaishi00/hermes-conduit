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

final class InlineTextPicture: NSTextAttachment {
    let pictureURL: URL
    let altText: String
    let side: CGFloat

    init(url: URL, altText: String, font: UIFont) {
        self.pictureURL = url
        self.altText = altText
        self.side = ceil(font.lineHeight)
        super.init(data: nil, ofType: nil)
        // From the descender to about the ascender: the line's own height,
        // so the line never grows for it.
        bounds = CGRect(x: 0, y: floor(font.descender), width: side, height: side)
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
    nonisolated(unsafe) private static var failed: Set<URL> = []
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
        return !failed.contains(url)
    }

    /// Whether the picture is ready to draw, or has failed: the text drawing
    /// it has nothing more to wait for.
    static func isSettled(_ url: URL) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return failed.contains(url) || BoundedRemoteImage.cachedImage(url, maxPixelSize: maxPixelSize) != nil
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
        let hasFailed = failed.contains(url)
        let starts = !hasFailed && loading.insert(url).inserted
        lock.unlock()
        if hasFailed { return symbol(side: side) }
        if starts {
            Task.detached(priority: .utility) {
                let outcome = await BoundedRemoteImage.load(url, maxPixelSize: maxPixelSize)
                lock.lock()
                loading.remove(url)
                if case .image = outcome {} else { failed.insert(url) }
                lock.unlock()
                await MainActor.run {
                    NotificationCenter.default.post(name: didChange, object: url)
                }
            }
        }
        return blank(side: side)
    }

    /// The URLs of the pictures `text` draws that are still loading.
    static func pendingURLs(in text: NSAttributedString) -> Set<URL> {
        var urls: Set<URL> = []
        guard text.length > 0 else { return urls }
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length), options: []) { value, _, _ in
            if let picture = value as? InlineTextPicture, !isSettled(picture.pictureURL) {
                urls.insert(picture.pictureURL)
            }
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

    private static func blank(side: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat.preferred()
        format.opaque = false
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in }
    }

    private static func symbol(side: CGFloat) -> UIImage? {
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
        failed = []
        lock.unlock()
        fitted.removeAllObjects()
    }

    static func markFailedForTesting(_ url: URL) {
        lock.lock()
        failed.insert(url)
        lock.unlock()
    }
    #endif
}

/// Calls back once each picture a text draws in its lines arrives or fails,
/// while that text is the one shown. Main thread only.
final class InlineTextPictureWatch {
    private var pending: Set<URL> = []
    private var observer: NSObjectProtocol?
    private var changed: (() -> Void)?

    /// Watches `text`'s pictures still loading, in place of the last text's.
    func watch(_ text: NSAttributedString, changed: @escaping () -> Void) {
        pending = InlineTextPictures.pendingURLs(in: text)
        self.changed = changed
        if pending.isEmpty {
            stop()
        } else if observer == nil {
            observer = NotificationCenter.default.addObserver(
                forName: InlineTextPictures.didChange,
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let url = note.object as? URL else { return }
                self?.arrived(url)
            }
        }
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        pending = []
        changed = nil
    }

    private func arrived(_ url: URL) {
        guard pending.remove(url) != nil else { return }
        let changed = changed
        if pending.isEmpty { stop() }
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
            guard InlineTextPictures.pendingURLs(in: attributedText).isEmpty == false else { return }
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
