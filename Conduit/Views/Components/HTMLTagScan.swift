import Foundation

/// Where a framed page's `<head>`, `<html>` and `</body>` are, as the HTML
/// parser would find them: outside comments, outside raw text (a script's or
/// a style's source, a title's or a textarea's text), outside quoted
/// attribute values and outside a `<template>`'s content. A `<head>` written
/// inside any of those is text, and a prelude put there would land in the
/// middle of the page's own script, or show as text (Yelan audit 4902).
/// Nothing after a `<plaintext>` is a tag. desktop's `scanTags` in
/// `src/shared/pageTheme.ts` reads pages the same way.
struct HTMLTagScan {
    /// Where the first `<head>` tag ends.
    private(set) var head: String.Index?
    /// Where the first `<html>` tag ends.
    private(set) var html: String.Index?
    /// Where the last `</body>` tag starts.
    private(set) var bodyClose: String.Index?
    /// Where a `<plaintext>` tag starts: the rest of the page is its text,
    /// so a script added after it would show as text.
    private(set) var plaintext: String.Index?

    /// Elements whose content is text up to their own closing tag.
    private static let rawText: Set<String> = [
        "script", "style", "textarea", "title", "xmp", "iframe", "noembed", "noframes", "noscript",
    ]
    /// Elements whose content the parser reads as SVG or MathML, where a
    /// `title` or a `style` is no raw text.
    private static let foreign: Set<String> = ["svg", "math"]
    /// Elements inside SVG or MathML whose content is HTML again (the
    /// parser's integration points): a script in a `foreignObject` is raw
    /// text as anywhere in HTML.
    private static let integration: [String: Set<String>] = [
        "svg": ["foreignobject", "desc", "title"],
        "math": ["mi", "mo", "mn", "ms", "mtext", "annotation-xml"],
    ]
    /// HTML tags that end SVG or MathML content where they stand (the
    /// parser's breakout tags). A start tag always does. Of end tags, `</p>`,
    /// `</br>` and `</body>` always do; another does only when it closes an
    /// HTML element of its name that is open outside the SVG, and the parser
    /// ignores one that closes nothing, so the SVG stays open (issue 4973).
    private static let breakout: Set<String> = [
        "b", "big", "blockquote", "body", "br", "center", "code", "dd", "div", "dl", "dt", "em", "embed",
        "h1", "h2", "h3", "h4", "h5", "h6", "head", "hr", "i", "img", "li", "listing", "menu", "meta",
        "nobr", "ol", "p", "pre", "ruby", "s", "small", "span", "strong", "strike", "sub", "sup", "table",
        "tt", "u", "ul", "var",
    ]

    /// Breakout end tags the parser takes out of SVG whatever is open.
    private static let alwaysOpen: Set<String> = ["p", "br", "body"]
    /// Breakout elements that never stay open.
    private static let void: Set<String> = ["br", "embed", "hr", "img", "meta"]

    init(_ document: String) {
        let page = Bytes(document)
        func index(_ offset: Int) -> String.Index {
            document.utf8.index(document.utf8.startIndex, offsetBy: offset)
        }
        var template = 0
        // The open SVG, MathML and integration-point elements, innermost
        // last, each with the space its content is read in ("svg", "math"
        // or "html").
        var nesting: [(name: String, space: String)] = []
        // How many of each name are on it, so a closing tag that matches
        // none never searches it.
        var nested: [String: Int] = [:]
        func pop(to depth: Int) {
            for entry in nesting[depth...] { nested[entry.name, default: 1] -= 1 }
            nesting.removeSubrange(depth...)
        }
        // How many HTML elements of each breakout name are open outside
        // SVG and MathML, so an end tag that closes none leaves SVG open.
        var openHTML: [String: Int] = [:]
        var at = 0
        while at < page.count {
            guard page[at] == 0x3C else {
                at += 1
                continue
            }
            // A comment.
            if page.starts(with: "<!--", at: at) {
                guard let end = page.commentEnd(at) else { break }
                at = end
                continue
            }
            // In SVG or MathML a CDATA section is text up to its `]]>`.
            if (nesting.last?.space ?? "html") != "html", page.starts(with: "<![CDATA[", at: at) {
                guard let end = page.firstIndex(of: "]]>", from: at + 9) else { break }
                at = end + 3
                continue
            }
            // A doctype, a bogus comment or a processing instruction: up to the next `>`.
            if at + 1 < page.count, page[at + 1] == 0x21 || page[at + 1] == 0x3F {
                guard let close = page.firstIndex(of: 0x3E, from: at + 2) else { break }
                at = close + 1
                continue
            }
            var cursor = at + 1
            let closing = cursor < page.count && page[cursor] == 0x2F
            if closing { cursor += 1 }
            // A `<` not starting a tag is text.
            guard cursor < page.count, Bytes.isLetter(page[cursor]) else {
                at += 1
                continue
            }
            let nameStart = cursor
            while !page.endsName(cursor) { cursor += 1 }
            let name = page.lowercased(nameStart..<cursor)
            guard let tagged = page.tagEnd(from: cursor) else { break }
            let end = tagged.end
            let selfClosing = tagged.selfClosing
            if name == "template" { template = closing ? max(0, template - 1) : template + 1 }
            // A breakout tag ends the SVG or MathML it stands in, an end tag
            // that closes an open HTML element too (`<p><svg>…</p>` leaves the
            // SVG at `</p>`, `<svg></span>` stays in it).
            if Self.breakout.contains(name), (nesting.last?.space ?? "html") != "html",
               !closing || Self.alwaysOpen.contains(name) || openHTML[name, default: 0] > 0 {
                let depth = (nesting.lastIndex(where: { $0.space == "html" }) ?? -1) + 1
                pop(to: depth)
            }
            // The element's own space decides raw text; its content's goes on the stack.
            let space = nesting.last?.space ?? "html"
            let foreign = space != "html"
            if !foreign, Self.breakout.contains(name), !Self.void.contains(name) {
                if closing {
                    openHTML[name] = max(0, openHTML[name, default: 0] - 1)
                } else if !selfClosing {
                    openHTML[name, default: 0] += 1
                }
            }
            if closing {
                if nested[name, default: 0] > 0, let open = nesting.lastIndex(where: { $0.name == name }) { pop(to: open) }
            } else if !selfClosing {
                if Self.foreign.contains(name) {
                    nesting.append((name, name))
                    nested[name, default: 0] += 1
                } else if foreign, Self.integration[space]?.contains(name) == true {
                    nesting.append((name, "html"))
                    nested[name, default: 0] += 1
                }
            }
            let topLevel = template == 0 && nesting.isEmpty && !foreign
            switch (name, closing) {
            case ("head", false) where head == nil && topLevel: head = index(end)
            case ("html", false) where html == nil && topLevel: html = index(end)
            case ("body", true) where template == 0: bodyClose = index(at)
            default: break
            }
            if !closing, !foreign, name == "plaintext" {
                plaintext = index(at)
                break
            }
            if !closing, !foreign, Self.rawText.contains(name) {
                // One never closed runs to the end.
                guard let close = name == "script" ? page.scriptEnd(from: end) : page.rawTextEnd(from: end, name: name) else { break }
                at = close
                continue
            }
            at = end
        }
    }

    /// Where a leading doctype ends. Only a byte order mark, HTML whitespace
    /// and comments (bogus ones such as `<?xml …?>` too) may precede it, read
    /// as the scan reads them; a doctype after them still leads (Yelan audit
    /// 4903). Other Unicode whitespace starts the body. The doctype ends at
    /// its first `>`, as the parser ends it even inside a quoted identifier.
    static func leadingDoctypeEnd(in document: String) -> String.Index? {
        let page = Bytes(document)
        var at = page.starts(with: "\u{FEFF}", at: 0) ? 3 : 0
        while at < page.count {
            if Bytes.isSpace(page[at]) {
                at += 1
                continue
            }
            guard page[at] == 0x3C else { return nil }
            if page.startsCaseFolded(with: "<!doctype", at: at) {
                guard let close = page.firstIndex(of: 0x3E, from: at + 9) else { return nil }
                return document.utf8.index(document.utf8.startIndex, offsetBy: close + 1)
            }
            if page.starts(with: "<!--", at: at) {
                guard let end = page.commentEnd(at) else { return nil }
                at = end
                continue
            }
            if at + 1 < page.count, page[at + 1] == 0x21 || page[at + 1] == 0x3F {
                guard let close = page.firstIndex(of: 0x3E, from: at + 2) else { return nil }
                at = close + 1
                continue
            }
            return nil
        }
        return nil
    }
}

/// A page's UTF-8 bytes, read the way the HTML tokenizer reads them.
private struct Bytes {
    let bytes: [UInt8]
    var count: Int { bytes.count }

    init(_ document: String) {
        bytes = Array(document.utf8)
    }

    subscript(_ offset: Int) -> UInt8 { bytes[offset] }

    static func lower(_ byte: UInt8) -> UInt8 {
        (byte >= 0x41 && byte <= 0x5A) ? byte | 0x20 : byte
    }

    static func isLetter(_ byte: UInt8) -> Bool {
        let low = lower(byte)
        return low >= 0x61 && low <= 0x7A
    }

    static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0C || byte == 0x0D
    }

    func lowercased(_ range: Range<Int>) -> String {
        String(decoding: bytes[range].map(Self.lower), as: UTF8.self)
    }

    func firstIndex(of byte: UInt8, from: Int) -> Int? {
        guard from < count else { return nil }
        return bytes[from...].firstIndex(of: byte)
    }

    func firstIndex(of text: String, from: Int) -> Int? {
        var at = from
        while let found = firstIndex(of: text.utf8.first!, from: at) {
            if starts(with: text, at: found) { return found }
            at = found + 1
        }
        return nil
    }

    func starts(with text: String, at: Int) -> Bool {
        let needle = Array(text.utf8)
        guard at + needle.count <= count else { return false }
        return bytes[at..<(at + needle.count)].elementsEqual(needle)
    }

    /// `text` is lowercase ASCII.
    func startsCaseFolded(with text: String, at: Int) -> Bool {
        let needle = Array(text.utf8)
        guard at + needle.count <= count else { return false }
        return bytes[at..<(at + needle.count)].map(Self.lower).elementsEqual(needle)
    }

    /// Whether the byte at `at` ends a tag name: HTML whitespace, `/`, `>` or the end.
    func endsName(_ at: Int) -> Bool {
        at >= count || Self.isSpace(bytes[at]) || bytes[at] == 0x2F || bytes[at] == 0x3E
    }

    /// Whether `<name` (or `</name` when `closing`) starts at `at`, the name ending there.
    func tag(_ name: String, closing: Bool, at: Int) -> Bool {
        let open = closing ? "</" : "<"
        return startsCaseFolded(with: open + name, at: at) && endsName(at + open.utf8.count + name.utf8.count)
    }

    /// Where a comment opened at `start` (`<!--`) ends, as the parser closes it:
    /// `<!-->` and `<!--->` at once, else at the first `-->` or `--!>`.
    func commentEnd(_ start: Int) -> Int? {
        var at = start + 4
        if at < count, bytes[at] == 0x3E { return at + 1 }
        if at + 1 < count, bytes[at] == 0x2D, bytes[at + 1] == 0x3E { return at + 2 }
        while at + 2 < count {
            if bytes[at] == 0x2D, bytes[at + 1] == 0x2D {
                if bytes[at + 2] == 0x3E { return at + 3 }
                if at + 3 < count, bytes[at + 2] == 0x21, bytes[at + 3] == 0x3E { return at + 4 }
            }
            at += 1
        }
        return nil
    }

    /// Where a tag whose name ends at `from` ends, past its `>`, as the parser
    /// reads its attributes: a quote opens a value only as the value's first
    /// character, so `a='` in an unquoted value is text. `selfClosing` only
    /// for a `/` right before the `>` outside a value (`x=a/>` isn't). `nil`
    /// when the tag is never closed.
    func tagEnd(from: Int) -> (end: Int, selfClosing: Bool)? {
        enum State { case tag, value, unquoted }
        var state = State.tag
        var cursor = from
        while cursor < count {
            let byte = bytes[cursor]
            switch state {
            case .value:
                if Self.isSpace(byte) { break }
                if byte == 0x22 || byte == 0x27 {
                    guard let close = firstIndex(of: byte, from: cursor + 1) else { return nil }
                    cursor = close
                    state = .tag
                } else if byte == 0x3E {
                    return (cursor + 1, false)
                } else {
                    state = .unquoted
                }
            case .unquoted:
                if byte == 0x3E { return (cursor + 1, false) }
                if Self.isSpace(byte) { state = .tag }
            case .tag:
                if byte == 0x3E { return (cursor + 1, cursor > from && bytes[cursor - 1] == 0x2F) }
                if byte == 0x3D { state = .value }
            }
            cursor += 1
        }
        return nil
    }

    /// Where an element's raw text that starts at `from` ends: its own closing
    /// tag (`</style>`, not `</styles`).
    func rawTextEnd(from: Int, name: String) -> Int? {
        var at = from
        while let open = firstIndex(of: 0x3C, from: at) {
            if tag(name, closing: true, at: open) { return open }
            at = open + 1
        }
        return nil
    }

    /// Where a script's text that starts at `from` ends, as the parser's
    /// script states read it: after a `<!--`, a `<script` starts a stretch
    /// where `</script>` only ends that stretch, until `-->` ends the escape
    /// (the old way of hiding a `document.write('<script>…</script>')` from
    /// browsers without scripts).
    func scriptEnd(from: Int) -> Int? {
        enum State { case data, escaped, doubleEscaped }
        var state = State.data
        var dashes = 0
        var at = from
        while at < count {
            let byte = bytes[at]
            if state == .data {
                if byte == 0x3C {
                    if tag("script", closing: true, at: at) { return at }
                    if starts(with: "<!--", at: at) {
                        state = .escaped
                        dashes = 2
                        at += 3
                    }
                }
                at += 1
                continue
            }
            if byte == 0x2D {
                dashes += 1
                at += 1
                continue
            }
            if byte == 0x3E, dashes >= 2 {
                state = .data
                dashes = 0
                at += 1
                continue
            }
            dashes = 0
            if byte == 0x3C {
                if state == .escaped {
                    if tag("script", closing: true, at: at) { return at }
                    if tag("script", closing: false, at: at) {
                        state = .doubleEscaped
                        at += "script".utf8.count
                    }
                } else if tag("script", closing: true, at: at) {
                    state = .escaped
                    at += "/script".utf8.count
                }
            }
            at += 1
        }
        return nil
    }
}
