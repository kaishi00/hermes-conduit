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
    /// Where a `<plaintext>` tag starts (or the enclosing template holding
    /// one): the rest of the page is its text, so a script added after it
    /// would show as text (or sit inert inside the template).
    private(set) var plaintext: String.Index?

    /// Elements whose content is text up to their own closing tag.
    private static let rawText: Set<String> = [
        "script", "style", "textarea", "title", "xmp", "iframe", "noembed", "noframes", "noscript",
    ]
    /// Elements whose content the parser reads as SVG or MathML, where a
    /// `title` or a `style` is no raw text.
    private static let foreign: Set<String> = ["svg", "math"]
    /// SVG elements whose content is HTML again (the parser's integration points).
    private static let svgIntegration: Set<String> = ["foreignobject", "desc", "title"]
    /// MathML text integration points: HTML content, except `mglyph` and
    /// `malignmark` stay MathML.
    private static let mathTextIntegration: Set<String> = ["mi", "mo", "mn", "ms", "mtext"]
    /// Whether an element in `space` is one of the parser's integration points.
    private static func integrationPoint(_ name: String, in space: String, attributes: [String: String]) -> Bool {
        if space == "svg" { return svgIntegration.contains(name) }
        guard space == "math" else { return false }
        if mathTextIntegration.contains(name) { return true }
        guard name == "annotation-xml" else { return false }
        guard let value = attributes["encoding"] else { return false }
        return htmlEncoding(value)
    }

    /// Decode only references that can spell either ASCII integration MIME
    /// type. HTML numeric references can omit the trailing semicolon.
    private static func htmlEncoding(_ value: String) -> Bool {
        var rest = value.utf8[...]
        var decoded: [UInt8] = []
        while let byte = rest.first {
            guard decoded.count < "application/xhtml+xml".utf8.count else { return false }
            rest = rest.dropFirst()
            if byte != 0x26 {
                decoded.append(Bytes.lower(byte))
            } else if rest.starts(with: "sol;".utf8) {
                decoded.append(0x2F)
                rest = rest.dropFirst(4)
            } else if rest.starts(with: "plus;".utf8) {
                decoded.append(0x2B)
                rest = rest.dropFirst(5)
            } else {
                guard rest.first == 0x23 else { return false }
                rest = rest.dropFirst()
                let hex = rest.first == 0x78 || rest.first == 0x58
                if hex { rest = rest.dropFirst() }
                let digits = rest.prefix { (48...57).contains($0) || (hex && (97...102).contains(Bytes.lower($0))) }
                guard let code = UInt8(String(decoding: digits, as: UTF8.self), radix: hex ? 16 : 10) else { return false }
                decoded.append(Bytes.lower(code))
                rest = rest[digits.endIndex...]
                if rest.first == 0x3B { rest = rest.dropFirst() }
            }
        }
        return decoded.elementsEqual("text/html".utf8) || decoded.elementsEqual("application/xhtml+xml".utf8)
    }
    /// HTML tags that end SVG or MathML content where they stand (the
    /// parser's breakout tags). A start tag always does. Of end tags, `</p>`,
    /// `</br>` and `</body>` always do; another does only when it closes an
    /// HTML element of its name that is open outside the SVG, and the parser
    /// ignores one that closes nothing, so the SVG stays open (issue 4973).
    /// Any open HTML element can be that ancestor, not only breakout names.
    private static let breakout: Set<String> = [
        "b", "big", "blockquote", "body", "br", "center", "code", "dd", "div", "dl", "dt", "em", "embed",
        "h1", "h2", "h3", "h4", "h5", "h6", "head", "hr", "i", "img", "li", "listing", "menu", "meta",
        "nobr", "ol", "p", "pre", "ruby", "s", "small", "span", "strong", "strike", "sub", "sup", "table",
        "tt", "u", "ul", "var",
    ]

    /// Breakout end tags the parser takes out of SVG whatever is open.
    private static let alwaysOpen: Set<String> = ["p", "br", "body"]
    /// HTML elements that never stay open.
    private static let void: Set<String> = [
        "area", "base", "basefont", "bgsound", "br", "col", "embed", "frame", "hr", "img", "input",
        "keygen", "link", "meta", "param", "source", "track", "wbr",
    ]
    /// Start tags allowed while the document's head is open; any other body
    /// content closes it.
    private static let headContent: Set<String> = [
        "base", "basefont", "bgsound", "link", "meta", "noframes", "noscript", "script", "style",
        "template", "title",
    ]
    /// HTML start tags whose "in body" rules close an open `<p>` in button
    /// scope before they go in (a block start, a heading). `li` and
    /// `dd`/`dt` close their own predecessor too, in `closeImplied`; `table`
    /// does this only outside quirks mode (see `standardsMode`).
    private static let pClose: Set<String> = [
        "address", "article", "aside", "blockquote", "center", "details", "dialog", "dir", "div", "dl",
        "fieldset", "figcaption", "figure", "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6",
        "header", "hgroup", "hr", "listing", "main", "menu", "nav", "ol", "p", "plaintext", "pre",
        "search", "section", "summary", "ul", "xmp",
    ]
    /// HTML elements that stop the parser's "in scope" search for an open
    /// `<p>` (the list is "in scope" plus button).
    private static let buttonScope: Set<String> = [
        "applet", "button", "caption", "html", "marquee", "object", "table", "td", "th",
    ]
    /// HTML "special" elements that stop a list item or term start's walk up
    /// the stack, minus address, div and p.
    private static let specialStop: Set<String> = [
        "applet", "area", "article", "aside", "base", "basefont", "bgsound", "blockquote", "body", "br",
        "button", "caption", "center", "col", "colgroup", "dd", "details", "dir", "dl", "dt", "embed",
        "fieldset", "figcaption", "figure", "footer", "form", "frame", "frameset", "h1", "h2", "h3", "h4",
        "h5", "h6", "head", "header", "hgroup", "hr", "html", "iframe", "img", "input", "keygen", "li",
        "link", "listing", "main", "marquee", "menu", "meta", "nav", "noembed", "noframes", "noscript",
        "object", "ol", "param", "plaintext", "pre", "script", "search", "section", "select", "source",
        "style", "summary", "table", "tbody", "td", "template", "textarea", "tfoot", "th", "thead",
        "title", "tr", "track", "ul", "wbr", "xmp",
    ]

    init(_ document: String) {
        let page = Bytes(document)
        func index(_ offset: Int) -> String.Index {
            document.utf8.index(document.utf8.startIndex, offsetBy: offset)
        }
        // Standards mode for the table-triggered paragraph close: a leading
        // doctype puts the page outside quirks mode. This is an approximation:
        // leadingDoctypeEnd reads any leading doctype as standards, while the
        // parser's quirks mode also includes legacy doctypes.
        let standardsMode = Self.leadingDoctypeEnd(in: document) != nil
        // Open HTML templates: the nesting depth and source start offset at
        // entry, so `</template>` restores both and elements inside a template
        // stay out of reach of the outer document (the parser scopes them to
        // the template). The start offset also places scripts before inert
        // template content that holds a `<plaintext>`.
        struct TemplateFrame {
            let depth: Int
            let start: Int
        }
        var templates: [TemplateFrame] = []
        // The innermost open template's source offset, or -1 with none. Compare
        // source offsets, not open-HTML stack lengths: a foreign ancestor can
        // be closed from inside a template and shrink the stack below an entry
        // length, while offsets stay valid for the surviving elements.
        func templateFloor() -> Int { templates.last?.start ?? -1 }
        // The open SVG, MathML and integration-point elements, innermost
        // last, each with the space its content is read in ("svg", "math"
        // or "html").
        var nesting: [(name: String, space: String)] = []
        // How many of each name are on it, so a closing tag that matches
        // none never searches it.
        var nested: [String: Int] = [:]
        // Where the SVG or MathML <template>s stand on it: a `</template>`
        // that closes none of them leaves the stack as it is, so a run of
        // them must not search it each time.
        var foreignTemplates: [Int] = []
        // HTML elements open outside SVG and MathML, oldest first, with the
        // nesting depth they belong to and the start tag's source offset.
        // Link same-name ancestors so unmatched closes and repeated head
        // checks don't walk a deeply nested document for every tag.
        var openHTML: [(name: String, depth: Int, start: Int, previous: Int?)] = []
        var lastHTML: [String: Int] = [:]
        func dropLastHTML() {
            let entry = openHTML.removeLast()
            lastHTML[entry.name] = entry.previous
        }
        func pop(to depth: Int) {
            for entry in nesting[depth...] { nested[entry.name, default: 1] -= 1 }
            nesting.removeSubrange(depth...)
            while let last = foreignTemplates.last, last >= depth { foreignTemplates.removeLast() }
            while let top = openHTML.last, top.depth > depth { dropLastHTML() }
        }
        func innermostHTMLDepth() -> Int {
            (nesting.lastIndex(where: { $0.space == "html" }) ?? -1) + 1
        }
        func closeHTML(_ name: String, at depth: Int) {
            if let open = lastHTML[name], openHTML[open].start >= templateFloor(), openHTML[open].depth == depth {
                while openHTML.count > open { dropLastHTML() }
            }
        }
        func hasOpenHTML(_ name: String) -> Bool {
            if let open = lastHTML[name], openHTML[open].start >= templateFloor() { return true }
            return false
        }
        // The parser's implied closes: a start tag drops the open element it
        // ends and everything inside it, unless a scoping or special element
        // stands in between (the walk stays inside the current template's
        // content). Look up the nearest target and intervening boundaries by
        // name rather than walking every open ancestor for each block start,
        // which makes a run of unclosed divs quadratic on the page thread.
        func closeImplied(_ names: [String], at depth: Int, stop: Set<String>) {
            var target = -1
            for name in names { target = max(target, lastHTML[name] ?? -1) }
            if target < 0 || openHTML[target].start < templateFloor() || openHTML[target].depth != depth { return }
            for boundary in stop where (lastHTML[boundary] ?? -1) > target { return }
            while openHTML.count > target { dropLastHTML() }
        }
        func atMathTextPoint() -> Bool {
            guard let top = nesting.last else { return false }
            guard top.space == "html", Self.mathTextIntegration.contains(top.name) else { return false }
            return openHTML.last?.depth != nesting.count
        }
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
            // The integration point itself is still foreign; only an HTML
            // child above it switches CDATA to bogus-comment tokenization.
            // WebKit keeps this reading directly under an SVG integration
            // point too; Electron/Chromium read that CDATA as a bogus comment
            // (desktop#2292 validates its insertion point for its platform).
            if !nesting.isEmpty, openHTML.last?.depth != nesting.count, page.starts(with: "<![CDATA[", at: at) {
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
            let closing: Bool
            if cursor < page.count, page[cursor] == 0x2F {
                cursor += 1
                if cursor < page.count, Bytes.isLetter(page[cursor]) {
                    closing = true
                } else {
                    // `</` not before a letter (or `</>`) is a bogus comment up to its `>`, not markup.
                    guard let close = page.firstIndex(of: 0x3E, from: cursor) else { break }
                    at = close + 1
                    continue
                }
            } else {
                // A `<` not starting a tag is text.
                guard cursor < page.count, Bytes.isLetter(page[cursor]) else {
                    at += 1
                    continue
                }
                closing = false
            }
            let nameStart = cursor
            while !page.endsName(cursor) { cursor += 1 }
            let name = page.lowercased(nameStart..<cursor)
            guard let tagged = page.tagEnd(from: cursor) else { break }
            let end = tagged.end
            let selfClosing = tagged.selfClosing
            let spaceBefore = nesting.last?.space ?? "html"
            let foreignBefore = spaceBefore != "html"
            let attrs: [String: String]
            if !closing, (name == "font" && foreignBefore) || (name == "annotation-xml" && spaceBefore == "math") {
                attrs = page.attributes(from: cursor, to: end)
            } else {
                attrs = [:]
            }
            // `</template>` closes a <template> of the SVG or MathML's own
            // when no HTML element opened since stands between, as any foreign
            // end tag does, and the HTML template around it stays open.
            var closesForeignTemplate = false
            if closing, name == "template", let open = foreignTemplates.last {
                closesForeignTemplate = open >= max(openHTML.last?.depth ?? 0, templates.last?.depth ?? 0)
            }
            if name == "template", !closesForeignTemplate {
                if !closing {
                    // HTML ignores the self-closing flag on <template/>; a
                    // foreign <template> is not an HTML template.
                    if !foreignBefore {
                        templates.append(TemplateFrame(depth: nesting.count, start: at))
                    }
                } else if let frame = templates.popLast() {
                    // `</template>` closes the parser's template scope
                    // wherever it stands: everything opened inside the
                    // template goes, including SVG/MathML ancestors and their
                    // HTML integration points. Compare start offsets so a
                    // stack shrunk by a foreign ancestor close cannot leave a
                    // stale length that keeps template-local elements open.
                    while let top = openHTML.last, top.start >= frame.start { dropLastHTML() }
                    // Closing a foreign ancestor while the template was open
                    // can leave the stack shallower than the frame's entry
                    // depth; restoring must never extend `nesting` past its
                    // current length.
                    pop(to: min(frame.depth, nesting.count))
                }
            }
            // A breakout tag ends the SVG or MathML it stands in, an end tag
            // that closes an open HTML element too (`<p><svg>…</p>` leaves the
            // SVG at `</p>`, `<svg></span>` stays in it).
            let fontBreakout = !closing && foreignBefore && name == "font" &&
                (attrs["color"] != nil || attrs["face"] != nil || attrs["size"] != nil)
            // In a template the parser ignores `</body>`.
            let leavesForeign = Self.alwaysOpen.contains(name) && (name != "body" || templates.isEmpty)
            let endBreakout = closing && (leavesForeign || (name != "template" && hasOpenHTML(name)))
            if foreignBefore, (!closing && (Self.breakout.contains(name) || fontBreakout)) || endBreakout {
                pop(to: innermostHTMLDepth())
            }
            // The element's own space decides raw text; its content's goes on the stack.
            let space = nesting.last?.space ?? "html"
            let foreign = space != "html"
            // mglyph and malignmark inside a MathML text integration point
            // are MathML elements, not HTML.
            let mathTextForeign = !closing && space == "html" && atMathTextPoint() &&
                (name == "mglyph" || name == "malignmark")
            if !foreign, !mathTextForeign {
                let depth = nesting.count
                if closing {
                    if name == "body" || name == "html" || name == "br" { closeHTML("head", at: depth) }
                    // `</template>` restored its own scope above; closing an
                    // outer template's element from inside is ignored.
                    if name != "template" { closeHTML(name, at: depth) }
                } else {
                    if name != "head", name != "html", !Self.headContent.contains(name) {
                        closeHTML("head", at: depth)
                    }
                    // Implied closes the parser applies before inserting the
                    // new element: a list item or term ends its predecessor,
                    // and a block start (or one of those) ends an open
                    // paragraph in button scope.
                    if name == "li" {
                        closeImplied(["li"], at: depth, stop: Self.specialStop)
                    } else if name == "dd" || name == "dt" {
                        closeImplied(["dd", "dt"], at: depth, stop: Self.specialStop)
                    }
                    if Self.pClose.contains(name) || (name == "table" && standardsMode) ||
                        name == "li" || name == "dd" || name == "dt" {
                        closeImplied(["p"], at: depth, stop: Self.buttonScope)
                    }
                    if !Self.void.contains(name), !Self.foreign.contains(name), !Self.rawText.contains(name) {
                        let previous = lastHTML.updateValue(openHTML.count, forKey: name)
                        openHTML.append((name, depth, at, previous))
                    }
                }
            }
            if closing {
                if nested[name, default: 0] > 0, name != "template" || closesForeignTemplate,
                   let open = nesting.lastIndex(where: { $0.name == name }) {
                    pop(to: open)
                }
            } else if !selfClosing {
                if mathTextForeign {
                    nesting.append((name, "math"))
                    nested[name, default: 0] += 1
                } else if Self.foreign.contains(name) {
                    nesting.append((name, name))
                    nested[name, default: 0] += 1
                } else if foreign, Self.integrationPoint(name, in: space, attributes: attrs) {
                    nesting.append((name, "html"))
                    nested[name, default: 0] += 1
                } else if foreign, name == "template" {
                    foreignTemplates.append(nesting.count)
                    nesting.append((name, space))
                    nested[name, default: 0] += 1
                }
            }
            let topLevel = templates.isEmpty && nesting.isEmpty && !foreign
            switch (name, closing) {
            case ("head", false) where head == nil && topLevel: head = index(end)
            case ("html", false) where html == nil && topLevel: html = index(end)
            case ("body", true) where templates.isEmpty && !foreignBefore: bodyClose = index(at)
            default: break
            }
            if !closing, !foreign, !mathTextForeign, name == "plaintext" {
                if templates.isEmpty {
                    plaintext = index(at)
                } else if let start = templates.first?.start {
                    plaintext = index(start)
                }
                break
            }
            if !closing, !foreign, !mathTextForeign, Self.rawText.contains(name) {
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
            if page.starts(with: "</", at: at) {
                let next = at + 2
                if next < page.count, Bytes.isLetter(page[next]) { return nil }
                guard let close = page.firstIndex(of: 0x3E, from: next) else { return nil }
                at = close + 1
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

    /// A tag's attributes, from the end of its name (`from`) up to `to` (past
    /// its `>`), read as the tokenizer reads them: whitespace and `/` separate
    /// names, quotes open a value only after `=`, and the first of duplicate
    /// names wins. Names are lowercased; values are returned as written.
    func attributes(from start: Int, to end: Int) -> [String: String] {
        var attributes: [String: String] = [:]
        var at = start
        let limit = min(end, count)
        while at < limit {
            while at < limit, Self.isSpace(bytes[at]) || bytes[at] == 0x2F { at += 1 }
            if at >= limit || bytes[at] == 0x3E { break }
            let nameStart = at
            while at < limit, !Self.isSpace(bytes[at]), bytes[at] != 0x3D, bytes[at] != 0x3E, bytes[at] != 0x2F {
                at += 1
            }
            if at == nameStart {
                at += 1
                continue
            }
            let name = lowercased(nameStart..<at)
            while at < limit, Self.isSpace(bytes[at]) { at += 1 }
            var value = ""
            if at < limit, bytes[at] == 0x3D {
                at += 1
                while at < limit, Self.isSpace(bytes[at]) { at += 1 }
                if at < limit, bytes[at] == 0x22 || bytes[at] == 0x27 {
                    let quote = bytes[at]
                    at += 1
                    let valueStart = at
                    while at < limit, bytes[at] != quote { at += 1 }
                    value = String(decoding: bytes[valueStart..<at], as: UTF8.self)
                    if at < limit { at += 1 }
                } else {
                    let valueStart = at
                    while at < limit, !Self.isSpace(bytes[at]), bytes[at] != 0x3E { at += 1 }
                    value = String(decoding: bytes[valueStart..<at], as: UTF8.self)
                }
            }
            if attributes[name] == nil { attributes[name] = value }
        }
        return attributes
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