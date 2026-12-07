//
//  SVGDiagram.swift
//  Conduit
//
//  Validation and data-URL preparation for fenced `svg` blocks in Markdown
//  (issues #3823, #3573; parity with hermes-conduit-desktop#1201, #1246).
//
//  An `svg` fence is untrusted model output. The security boundary is that it
//  is only ever drawn as `<img src="data:image/svg+xml;base64,...">` inside an
//  isolated WebKit page (never inline SVG markup in the DOM), where WebKit
//  disables scripts, event handlers, foreignObject execution, and external
//  resource fetches.
//
//  What this validator guards against is DoS and malformed markup before an
//  image is created:
//  - size > 200 KB UTF-8 bytes
//  - incomplete or non-`<svg>` root shape (keeps streaming / plain text blocks
//    as normal code blocks without invoking XMLParser)
//  - malformed XML or deep nesting
//  - XML `<!ENTITY` declarations (billion-laughs DTD expansion)
//  - `<use>` reference bombs (cycles, non-verbatim references, or > 10,000
//    added element instances)
//

import Foundation

enum SVGDiagram {
    /// Maximum SVG source size accepted for drawing, in UTF-8 bytes. Larger
    /// blocks stay regular (sliced) code blocks, matching Desktop #1201.
    static let maxBytes = 200 * 1024

    /// Maximum element instances `<use>` elements may add over the document's
    /// own elements (matching Desktop #1201).
    static let maxUseInstances = 10_000

    /// Maximum `<use>` indirection depth before treating as a cycle/refusal.
    static let maxUseDepth = 128

    /// Maximum XML element nesting depth accepted by the structural guard.
    static let maxElementDepth = 512

    /// Maximum length of the extracted `<title>` used for accessibility.
    static let maxTitleLength = 120

    static let svgNamespace = "http://www.w3.org/2000/svg"
    static let xlinkNamespace = "http://www.w3.org/1999/xlink"

    struct Validated: Equatable {
        /// Trimmed SVG source with `xmlns="http://www.w3.org/2000/svg"`
        /// ensured on the root `<svg>` start tag.
        let namedSVG: String
        /// UTF-8 byte offset in `namedSVG` immediately after the root `<svg>`
        /// start tag's closing `>`.
        let rootTagEndUTF8Offset: Int
        /// Plain text from the root's first direct `<title>` child, whitespace
        /// collapsed and capped at `maxTitleLength` characters; empty if absent.
        let title: String

        /// Returns the SVG with a zero-specificity `:where(:root:not([color]))`
        /// `<style>` injected right after the root start tag so diagrams using
        /// `currentColor` follow the app's light/dark theme without overriding
        /// any `color` the diagram sets itself (Desktop #1246).
        func themedSVG(foregroundColor: String) -> String {
            let style = "<style>:where(:root:not([color])){color:\(foregroundColor)}</style>"
            let utf8 = namedSVG.utf8
            let splitIndex = utf8.index(utf8.startIndex, offsetBy: rootTagEndUTF8Offset)
            return String(namedSVG[..<splitIndex]) + style + String(namedSVG[splitIndex...])
        }

        /// Base64 `data:image/svg+xml` URL safe to place inside an `<img>`
        /// `src` attribute without HTML/JS escaping hazards.
        func dataURL(foregroundColor: String) -> String {
            let encoded = Data(themedSVG(foregroundColor: foregroundColor).utf8).base64EncodedString()
            return "data:image/svg+xml;base64,\(encoded)"
        }
    }

    private final class CachedValidation {
        let value: Validated?
        init(_ value: Validated?) { self.value = value }
    }

    /// Memoizes validation by raw block source so `MarkdownBlockView`,
    /// `MarkdownRichContentPolicy`, `MarkdownSelectionCoordinator`, and
    /// `MarkupBlock` share one parse per unique block.
    private static let cache: NSCache<NSString, CachedValidation> = {
        let cache = NSCache<NSString, CachedValidation>()
        cache.countLimit = 128
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    /// Returns whether `source` is a valid, safe-to-draw SVG picture.
    static func isDrawable(_ source: String) -> Bool {
        validated(source) != nil
    }

    /// Validates `source` and returns its prepared representation, or `nil`
    /// when the block should remain a normal code block.
    static func validated(_ source: String) -> Validated? {
        let byteCount = source.utf8.count
        guard byteCount > 0, byteCount <= maxBytes else { return nil }

        let key = source as NSString
        if let cached = cache.object(forKey: key) {
            return cached.value
        }

        let result = computeValidated(source)
        cache.setObject(CachedValidation(result), forKey: key, cost: byteCount)
        return result
    }

    // MARK: - Validation Pipeline

    private static func computeValidated(_ source: String) -> Validated? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let bytes = Array(trimmed.utf8)
        guard bytes.count <= maxBytes,
              let root = rootTagRange(in: bytes),
              endsWithClosingSVG(in: bytes, after: root.end) else {
            return nil
        }

        let hasNamespace = declaresDefaultNamespace(in: bytes, rootStart: root.start, rootEnd: root.end)
        let namedSVG: String
        let rootTagEndOffset: Int
        if hasNamespace {
            namedSVG = trimmed
            rootTagEndOffset = root.end
        } else {
            let insertion = " xmlns=\"\(svgNamespace)\""
            let utf8 = trimmed.utf8
            let insertIndex = utf8.index(utf8.startIndex, offsetBy: root.start + 4)
            namedSVG = String(trimmed[..<insertIndex]) + insertion + String(trimmed[insertIndex...])
            rootTagEndOffset = root.end + insertion.utf8.count
        }

        guard let title = parseAndGuard(namedSVG) else { return nil }
        return Validated(namedSVG: namedSVG, rootTagEndUTF8Offset: rootTagEndOffset, title: title)
    }

    // MARK: - Single-Pass Root Shape & Namespace Scanner

    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x0C
    }

    private static func skipWhitespace(_ bytes: [UInt8], from index: Int) -> Int {
        var i = index
        while i < bytes.count && isASCIIWhitespace(bytes[i]) { i += 1 }
        return i
    }

    private static func matches(_ bytes: [UInt8], at index: Int, ascii literal: [UInt8]) -> Bool {
        guard index >= 0, index + literal.count <= bytes.count else { return false }
        for offset in 0..<literal.count where bytes[index + offset] != literal[offset] {
            return false
        }
        return true
    }

    private static func find(_ literal: [UInt8], in bytes: [UInt8], from start: Int) -> Int? {
        guard !literal.isEmpty, start >= 0, start + literal.count <= bytes.count else { return nil }
        let lastStart = bytes.count - literal.count
        var i = start
        while i <= lastStart {
            if matches(bytes, at: i, ascii: literal) { return i }
            i += 1
        }
        return nil
    }

    /// Returns the index just past the closing `>` of the markup construct
    /// starting at `from`, skipping quoted attribute values and DOCTYPE `[...]`
    /// brackets. Single linear pass, no backtracking.
    private static func markupEnd(in bytes: [UInt8], from start: Int) -> Int? {
        var quote: UInt8 = 0
        var bracketDepth = 0
        var i = start
        while i < bytes.count {
            let b = bytes[i]
            if quote != 0 {
                if b == quote { quote = 0 }
            } else if b == 0x22 || b == 0x27 { // " or '
                quote = b
            } else if b == 0x5B { // [
                bracketDepth += 1
            } else if b == 0x5D { // ]
                bracketDepth = max(0, bracketDepth - 1)
            } else if b == 0x3E && bracketDepth == 0 { // >
                return i + 1
            }
            i += 1
        }
        return nil
    }

    private static let commentOpen: [UInt8] = Array("<!--".utf8)
    private static let commentClose: [UInt8] = Array("-->".utf8)
    private static let piOpen: [UInt8] = Array("<?".utf8)
    private static let piClose: [UInt8] = Array("?>".utf8)
    private static let declOpen: [UInt8] = Array("<!".utf8)
    private static let svgOpenLower: [UInt8] = Array("<svg".utf8)

    /// Finds the byte range `[start, end)` of the root `<svg ...>` start tag
    /// after optional XML declaration, processing instructions, comments, and
    /// DOCTYPE. Rejects self-closing `<svg .../>`.
    private static func rootTagRange(in bytes: [UInt8]) -> (start: Int, end: Int)? {
        var i = skipWhitespace(bytes, from: 0)
        while i < bytes.count {
            if matches(bytes, at: i, ascii: commentOpen) {
                guard let close = find(commentClose, in: bytes, from: i + 4) else { return nil }
                i = skipWhitespace(bytes, from: close + 3)
            } else if matches(bytes, at: i, ascii: piOpen) {
                guard let close = find(piClose, in: bytes, from: i + 2) else { return nil }
                i = skipWhitespace(bytes, from: close + 2)
            } else if matches(bytes, at: i, ascii: declOpen) {
                guard let end = markupEnd(in: bytes, from: i + 2) else { return nil }
                i = skipWhitespace(bytes, from: end)
            } else {
                break
            }
        }

        // XML element names are case-sensitive (`<svg`), followed by whitespace or `>`.
        guard matches(bytes, at: i, ascii: svgOpenLower),
              i + 4 < bytes.count else {
            return nil
        }
        let next = bytes[i + 4]
        guard isASCIIWhitespace(next) || next == 0x3E else { return nil } // whitespace or '>'

        guard let end = markupEnd(in: bytes, from: i + 4) else { return nil }
        // Reject self-closing `<svg .../>` (must have a body ending in `</svg>`).
        var beforeClose = end - 2
        while beforeClose > i && isASCIIWhitespace(bytes[beforeClose]) { beforeClose -= 1 }
        guard beforeClose >= i && bytes[beforeClose] != 0x2F else { return nil } // '/'

        return (start: i, end: end)
    }

    /// Returns whether `bytes` ends with `</svg>` (after `rootEnd`), ignoring
    /// trailing whitespace and trailing `<!-- ... -->` comments.
    private static func endsWithClosingSVG(in bytes: [UInt8], after rootEnd: Int) -> Bool {
        var end = bytes.count
        while end > rootEnd {
            while end > rootEnd && isASCIIWhitespace(bytes[end - 1]) { end -= 1 }
            if end >= rootEnd + 3 && matches(bytes, at: end - 3, ascii: commentClose) {
                // Find the matching `<!--` scanning backwards from `end - 3`.
                var scan = end - 3 - commentOpen.count
                var foundOpen: Int?
                while scan >= rootEnd {
                    if matches(bytes, at: scan, ascii: commentOpen) {
                        foundOpen = scan
                        break
                    }
                    scan -= 1
                }
                guard let open = foundOpen else { return false }
                end = open
            } else {
                break
            }
        }

        // Expect `</svg` followed by optional whitespace and `>`.
        guard end > rootEnd, bytes[end - 1] == 0x3E else { return false } // '>'
        var j = end - 2
        while j >= rootEnd && isASCIIWhitespace(bytes[j]) { j -= 1 }
        let closeStart = j - 4 // `</svg` is 5 bytes
        guard closeStart >= rootEnd else { return false }
        return bytes[closeStart] == 0x3C && // '<'
            bytes[closeStart + 1] == 0x2F && // '/'
            bytes[closeStart + 2] == 0x73 && // 's'
            bytes[closeStart + 3] == 0x76 && // 'v'
            bytes[closeStart + 4] == 0x67    // 'g'
    }

    /// Checks whether the root `<svg ...>` start tag already declares an
    /// `xmlns` attribute, parsing attributes one by one so quoted values cannot
    /// masquerade as an attribute name.
    private static func declaresDefaultNamespace(in bytes: [UInt8], rootStart: Int, rootEnd: Int) -> Bool {
        let xmlnsBytes: [UInt8] = Array("xmlns".utf8)
        var i = rootStart + 4
        while i < rootEnd {
            while i < rootEnd && isASCIIWhitespace(bytes[i]) { i += 1 }
            if i >= rootEnd || bytes[i] == 0x3E || bytes[i] == 0x2F { break }

            let nameStart = i
            while i < rootEnd && !isASCIIWhitespace(bytes[i]) && bytes[i] != 0x3D && bytes[i] != 0x3E && bytes[i] != 0x2F {
                i += 1
            }
            let nameEnd = i
            let isXmlns = (nameEnd - nameStart == xmlnsBytes.count) && matches(bytes, at: nameStart, ascii: xmlnsBytes)

            while i < rootEnd && isASCIIWhitespace(bytes[i]) { i += 1 }
            if i < rootEnd && bytes[i] == 0x3D { // '='
                if isXmlns { return true }
                i += 1
                while i < rootEnd && isASCIIWhitespace(bytes[i]) { i += 1 }
                if i < rootEnd && (bytes[i] == 0x22 || bytes[i] == 0x27) {
                    let quote = bytes[i]
                    i += 1
                    while i < rootEnd && bytes[i] != quote { i += 1 }
                    if i < rootEnd { i += 1 }
                } else {
                    while i < rootEnd && !isASCIIWhitespace(bytes[i]) && bytes[i] != 0x3E { i += 1 }
                }
            } else if i == nameStart {
                i += 1
            }
        }
        return false
    }

    // MARK: - `<use>` Reference Rule (Desktop #1201)

    /// Returns the element id when `reference` is plainly `#` followed by an id
    /// containing no C0 controls, ASCII space, DEL, or `%`; otherwise `nil`.
    static func plainReferenceId(_ reference: String) -> String? {
        guard reference.hasPrefix("#"), reference.count > 1 else { return nil }
        for scalar in reference.unicodeScalars.dropFirst() {
            let v = scalar.value
            if v <= 0x20 || v == 0x7F || v == 0x25 { // C0, space, DEL, '%'
                return nil
            }
        }
        return String(reference.dropFirst())
    }

    // MARK: - XMLParser Structural Guard & Title Extraction

    /// Parses `svg` with `XMLParser` (no browsing context, external entities
    /// disabled, `<!ENTITY` declarations rejected), validates `<use>` expansion
    /// against `maxUseInstances`, and returns the root `<title>` text (or `""`).
    /// Returns `nil` if the SVG is malformed or fails any guard.
    private static func parseAndGuard(_ svg: String) -> String? {
        let delegate = SVGParserDelegate()
        let parser = XMLParser(data: Data(svg.utf8))
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate

        guard parser.parse(),
              !delegate.rejected,
              !delegate.nodes.isEmpty,
              delegate.openStack.isEmpty else {
            return nil
        }

        guard let added = countAddedUseInstances(nodes: delegate.nodes, byId: delegate.byId),
              added <= maxUseInstances else {
            return nil
        }

        return delegate.normalizedTitle()
    }

    /// Computes how many extra element instances `<use>` elements add over the
    /// document's own elements, memoized per node (linear in document size).
    /// Also tracks the longest remaining `<use>` indirection chain inside each
    /// memoized node so a cache hit still enforces `maxUseDepth`.
    /// Returns `nil` when any `<use>` has a non-verbatim or missing target,
    /// contains a cycle, exceeds `maxUseDepth`, or exceeds `maxUseInstances`.
    private static func countAddedUseInstances(nodes: [SVGNode], byId: [String: Int]) -> Int? {
        struct NodeCost {
            let weight: Int
            let maxUseDepth: Int
        }

        let limit = nodes.count + maxUseInstances
        var memo = Array<NodeCost?>(repeating: nil, count: nodes.count)
        var visiting = Set<Int>()

        func walk(_ index: Int, useDepth: Int) -> NodeCost? {
            if useDepth > maxUseDepth { return nil }
            if let known = memo[index] {
                guard useDepth + known.maxUseDepth <= maxUseDepth else { return nil }
                return known
            }
            if visiting.contains(index) { return nil }

            visiting.insert(index)
            defer { visiting.remove(index) }

            let node = nodes[index]
            var total = 1
            var deepestUse = 0
            for child in node.children {
                guard let childCost = walk(child, useDepth: useDepth) else { return nil }
                total += childCost.weight
                if total > limit { return nil }
                if childCost.maxUseDepth > deepestUse { deepestUse = childCost.maxUseDepth }
            }

            if node.isUse {
                // Every href attribute present must be a plain `#id` naming an
                // element in this document verbatim.
                if let direct = node.directHref {
                    guard let id = plainReferenceId(direct), byId[id] != nil else { return nil }
                }
                for xlinkHref in node.xlinkHrefs {
                    guard let id = plainReferenceId(xlinkHref), byId[id] != nil else { return nil }
                }

                // SVG 2: `href` takes precedence over `xlink:href`, drawn once.
                if let effective = node.directHref ?? node.xlinkHrefs.first,
                   let id = plainReferenceId(effective),
                   let targetIndex = byId[id] {
                    guard let targetCost = walk(targetIndex, useDepth: useDepth + 1) else { return nil }
                    let branchDepth = 1 + targetCost.maxUseDepth
                    guard useDepth + branchDepth <= maxUseDepth else { return nil }
                    total += targetCost.weight
                    if total > limit { return nil }
                    if branchDepth > deepestUse { deepestUse = branchDepth }
                }
            }

            let cost = NodeCost(weight: total, maxUseDepth: deepestUse)
            memo[index] = cost
            return cost
        }

        guard let rootCost = walk(0, useDepth: 0) else { return nil }
        return rootCost.weight - nodes.count
    }

    private struct SVGNode {
        let isUse: Bool
        let directHref: String?
        let xlinkHrefs: [String]
        var children: [Int] = []
    }

    private final class SVGParserDelegate: NSObject, XMLParserDelegate {
        var nodes: [SVGNode] = []
        var byId: [String: Int] = [:]
        var openStack: [Int] = []
        var rejected = false

        private var prefixNamespaces: [String: [String]] = [:]
        private var foundRootTitle = false
        private var capturingTitleDepth: Int?
        private var titleBuffer = ""
        private static let maxRawTitleChars = 2_048

        func normalizedTitle() -> String {
            let collapsed = titleBuffer
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            return String(collapsed.prefix(SVGDiagram.maxTitleLength))
        }

        private func reject(_ parser: XMLParser) {
            rejected = true
            parser.abortParsing()
        }

        func parser(_ parser: XMLParser, didStartMappingPrefix prefix: String, toURI namespaceURI: String) {
            prefixNamespaces[prefix, default: []].append(namespaceURI)
        }

        func parser(_ parser: XMLParser, didEndMappingPrefix prefix: String) {
            if prefixNamespaces[prefix]?.isEmpty == false {
                prefixNamespaces[prefix]?.removeLast()
            }
        }

        func parser(
            _ parser: XMLParser,
            foundInternalEntityDeclarationWithName name: String,
            value: String?
        ) {
            reject(parser)
        }

        func parser(
            _ parser: XMLParser,
            foundExternalEntityDeclarationWithName name: String,
            publicID: String?,
            systemID: String?
        ) {
            reject(parser)
        }

        func parser(
            _ parser: XMLParser,
            foundUnparsedEntityDeclarationWithName name: String,
            publicID: String?,
            systemID: String?,
            notationName: String?
        ) {
            reject(parser)
        }

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            guard !rejected else { return }
            if openStack.count >= SVGDiagram.maxElementDepth {
                reject(parser)
                return
            }

            if nodes.isEmpty {
                guard elementName == "svg", namespaceURI == SVGDiagram.svgNamespace else {
                    reject(parser)
                    return
                }
            }

            let isUse = (elementName == "use" && namespaceURI == SVGDiagram.svgNamespace)
            var directHref: String?
            var xlinkHrefs: [String] = []
            if isUse {
                directHref = attributeDict["href"]
                for (key, value) in attributeDict {
                    guard let colon = key.firstIndex(of: ":") else { continue }
                    let local = key[key.index(after: colon)...]
                    guard local == "href" else { continue }
                    let prefix = String(key[..<colon])
                    if prefixNamespaces[prefix]?.last == SVGDiagram.xlinkNamespace {
                        xlinkHrefs.append(value)
                    }
                }
            }

            let nodeIndex = nodes.count
            nodes.append(SVGNode(isUse: isUse, directHref: directHref, xlinkHrefs: xlinkHrefs))
            if let parentIndex = openStack.last {
                nodes[parentIndex].children.append(nodeIndex)
            }

            // First element declaring an id wins, matching DOM getElementById.
            let elementId = attributeDict["id"].flatMap { $0.isEmpty ? nil : $0 }
                ?? attributeDict["xml:id"].flatMap { $0.isEmpty ? nil : $0 }
            if let elementId, byId[elementId] == nil {
                byId[elementId] = nodeIndex
            }

            if openStack.count == 1,
               !foundRootTitle,
               elementName == "title",
               namespaceURI == SVGDiagram.svgNamespace {
                capturingTitleDepth = openStack.count + 1
                titleBuffer = ""
            }

            openStack.append(nodeIndex)
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            appendTitleText(string)
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            guard capturingTitleDepth != nil,
                  titleBuffer.count < Self.maxRawTitleChars,
                  let string = String(data: CDATABlock, encoding: .utf8) else { return }
            appendTitleText(string)
        }

        private func appendTitleText(_ string: String) {
            guard capturingTitleDepth != nil, titleBuffer.count < Self.maxRawTitleChars else { return }
            let remaining = Self.maxRawTitleChars - titleBuffer.count
            titleBuffer.append(contentsOf: string.prefix(remaining))
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            if let depth = capturingTitleDepth, openStack.count == depth {
                capturingTitleDepth = nil
                foundRootTitle = true
            }
            if !openStack.isEmpty {
                openStack.removeLast()
            }
        }

        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
            rejected = true
        }

        func parser(_ parser: XMLParser, validationErrorOccurred validationError: Error) {
            rejected = true
        }
    }
}
