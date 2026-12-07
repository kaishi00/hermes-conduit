//
//  SVGDiagramTests.swift
//  ConduitTests
//
//  Unit and WebKit-backed tests for fenced `svg` block validation, security
//  isolation, dark/light theme `currentColor` handling, Markdown routing,
//  budgeting, selection, and rendering (issues #3823, #3573).
//

import SwiftUI
import UIKit
import WebKit
import XCTest
@testable import Conduit

final class SVGDiagramTests: XCTestCase {
    private let issue3823SVG = """
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 200 60">
      <rect x="5" y="20" width="40" height="10" rx="4" fill="#888"/>
      <text x="60" y="30">label</text>
    </svg>
    """

    private let issue3573SVG = """
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 240 80">
      <rect x="10" y="20" width="90" height="40" rx="5" fill="#ddd"/>
      <rect x="140" y="20" width="90" height="40" rx="5" fill="#ddd"/>
      <path d="M100 40 H140" stroke="#333" stroke-width="2"/>
      <text x="55" y="45" text-anchor="middle">Input</text>
      <text x="185" y="45" text-anchor="middle">Output</text>
    </svg>
    """

    override func tearDown() {
        super.tearDown()
        MainActor.assumeIsolated {
            SVGBlockViewMemory.reset()
        }
    }

    // MARK: - Validation & Preparation

    func testValidatesIssueExamplesAndBuildsBase64DataURL() throws {
        let prepared3823 = try XCTUnwrap(SVGDiagram.validated(issue3823SVG))
        XCTAssertTrue(prepared3823.dataURL(foregroundColor: "#1b1d22").hasPrefix("data:image/svg+xml;base64,"))
        XCTAssertNotNil(SVGDiagram.validated(issue3573SVG))
    }

    func testInjectsMissingNamespaceOnRootTagOnly() throws {
        let noNamespace = "<svg viewBox=\"0 0 100 40\"><text>xmlns=\"fake\"</text><rect width=\"10\" height=\"10\"/></svg>"
        let prepared = try XCTUnwrap(SVGDiagram.validated(noNamespace))
        XCTAssertTrue(prepared.namedSVG.hasPrefix("<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 100 40\">"))

        // Attribute value containing "xmlns" must not suppress namespace injection.
        let trickyAttr = "<svg data-note=\"xmlns=foo\" viewBox=\"0 0 10 10\"><rect width=\"5\" height=\"5\"/></svg>"
        let preparedTricky = try XCTUnwrap(SVGDiagram.validated(trickyAttr))
        XCTAssertTrue(preparedTricky.namedSVG.hasPrefix("<svg xmlns=\"http://www.w3.org/2000/svg\" data-note=\"xmlns=foo\""))

        // Existing xmlns is not duplicated.
        let existing = try XCTUnwrap(SVGDiagram.validated(issue3823SVG))
        let count = existing.namedSVG.components(separatedBy: "xmlns=").count - 1
        XCTAssertEqual(count, 1)
    }

    func testAcceptsXMLDeclarationCommentsAndDoctype() throws {
        let wrapped = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!-- leading comment -->
        <!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd">
        <svg viewBox="0 0 100 40">
          <title>  Signal   Flow  </title>
          <rect width="100" height="40" fill="currentColor"/>
        </svg>
        <!-- trailing comment -->
        """
        let prepared = try XCTUnwrap(SVGDiagram.validated(wrapped))
        XCTAssertEqual(prepared.title, "Signal Flow")
        let themed = prepared.themedSVG(foregroundColor: "#f4f5f8")
        XCTAssertTrue(themed.hasPrefix("<?xml version=\"1.0\""))
        XCTAssertTrue(themed.contains("<style>:where(:root:not([color])){color:#f4f5f8}</style>"))
        XCTAssertTrue(themed.hasSuffix("<!-- trailing comment -->"))
    }

    func testThemeColorInjectionRespectsLightDarkAndDiagramOwnColor() throws {
        let currentColorSVG = "<svg viewBox=\"0 0 40 40\"><rect width=\"40\" height=\"40\" fill=\"currentColor\"/></svg>"
        let prepared = try XCTUnwrap(SVGDiagram.validated(currentColorSVG))

        let lightSVG = prepared.themedSVG(foregroundColor: "#1b1d22")
        XCTAssertTrue(lightSVG.contains("<style>:where(:root:not([color])){color:#1b1d22}</style><rect"))

        let darkSVG = prepared.themedSVG(foregroundColor: "#f4f5f8")
        XCTAssertTrue(darkSVG.contains("<style>:where(:root:not([color])){color:#f4f5f8}</style><rect"))

        // A diagram with its own root color attribute keeps it untouched; the
        // injected rule is guarded by `:where(:root:not([color]))`.
        let ownColorSVG = "<svg color=\"#ff0000\" viewBox=\"0 0 40 40\"><rect width=\"40\" height=\"40\" fill=\"currentColor\"/></svg>"
        let preparedOwn = try XCTUnwrap(SVGDiagram.validated(ownColorSVG))
        let themedOwn = preparedOwn.themedSVG(foregroundColor: "#f4f5f8")
        XCTAssertTrue(themedOwn.contains("color=\"#ff0000\""))
        XCTAssertTrue(themedOwn.contains(":where(:root:not([color]))"))
    }

    func testExtractsAndCapsRootTitleOnly() throws {
        let longText = String(repeating: "a", count: 200)
        let withLongTitle = "<svg viewBox=\"0 0 10 10\"><title>\(longText)</title></svg>"
        XCTAssertEqual(try XCTUnwrap(SVGDiagram.validated(withLongTitle)).title.count, SVGDiagram.maxTitleLength)

        let cdataTitle = "<svg viewBox=\"0 0 10 10\"><title><![CDATA[  Circuit   Diagram  ]]></title></svg>"
        XCTAssertEqual(try XCTUnwrap(SVGDiagram.validated(cdataTitle)).title, "Circuit Diagram")

        let nestedTitleOnly = "<svg viewBox=\"0 0 10 10\"><g><title>Inner</title></g></svg>"
        XCTAssertEqual(try XCTUnwrap(SVGDiagram.validated(nestedTitleOnly)).title, "")
    }

    // MARK: - Size, Shape, XML & Entity Guards

    func testRejectsEmptyNonSVGIncompleteSelfClosingAndMalformedBlocks() {
        XCTAssertNil(SVGDiagram.validated(""))
        XCTAssertNil(SVGDiagram.validated("   \n\t  "))
        XCTAssertNil(SVGDiagram.validated("not an svg at all"))
        XCTAssertNil(SVGDiagram.validated("<svg viewBox=\"0 0 10 10\"><rect width=\"5\"")) // streaming/incomplete
        XCTAssertNil(SVGDiagram.validated("<svg viewBox=\"0 0 10 10\"/>")) // self-closing
        XCTAssertNil(SVGDiagram.validated("<svg><rect></svg>")) // malformed XML
        XCTAssertNil(SVGDiagram.validated("<svg></svg><svg></svg>")) // two roots
        XCTAssertNil(SVGDiagram.validated("<svg xmlns=\"http://www.w3.org/1999/xhtml\"><rect/></svg>")) // wrong ns
    }

    func testEnforcesUTF8ByteCap() {
        let prefix = "<svg xmlns=\"http://www.w3.org/2000/svg\"><text>"
        let suffix = "</text></svg>"
        let overhead = prefix.utf8.count + suffix.utf8.count
        let budget = SVGDiagram.maxBytes - overhead

        // Multi-byte UTF-8 ("é" is 2 bytes) plus 1 ASCII byte if odd so `exact`
        // lands strictly on `SVGDiagram.maxBytes` and `tooBig` is +1 byte over.
        let fittingPairs = budget / 2
        let pad = budget % 2 == 1 ? "x" : ""
        let exact = prefix + String(repeating: "é", count: fittingPairs) + pad + suffix
        XCTAssertEqual(exact.utf8.count, SVGDiagram.maxBytes)
        XCTAssertNotNil(SVGDiagram.validated(exact))

        let tooBig = prefix + String(repeating: "é", count: fittingPairs) + pad + "x" + suffix
        XCTAssertEqual(tooBig.utf8.count, SVGDiagram.maxBytes + 1)
        XCTAssertNil(SVGDiagram.validated(tooBig))
    }

    func testRejectsXMLEntityDeclarationBillionLaughs() {
        let billionLaughs = """
        <?xml version="1.0"?>
        <!DOCTYPE svg [
          <!ENTITY lol "lol">
          <!ENTITY lol2 "&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;">
        ]>
        <svg xmlns="http://www.w3.org/2000/svg"><text>&lol2;</text></svg>
        """
        XCTAssertNil(SVGDiagram.validated(billionLaughs))
    }

    func testRejectsExcessiveNestingDepth() {
        let depth = SVGDiagram.maxElementDepth + 5
        let deep = "<svg>" + String(repeating: "<g>", count: depth) + String(repeating: "</g>", count: depth) + "</svg>"
        XCTAssertNil(SVGDiagram.validated(deep))
    }

    func testPathologicalNearMaxSizeInputFinishesQuickly() {
        // Many `<svg` substrings inside a comment/text near the 200 KB cap must
        // not trigger quadratic scanning.
        let body = String(repeating: "<svg ", count: 38_000)
        let input = "<svg>" + body
        let start = CFAbsoluteTimeGetCurrent()
        XCTAssertNil(SVGDiagram.validated(input))
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTAssertLessThan(elapsed, 0.5)
    }

    // MARK: - `<use>` Expansion Guard (Desktop #1201 parity)

    func testAllowsOrdinaryUseReuse() {
        let icons = (0..<40).map { i in "<use href=\"#dot\" x=\"\(i * 5)\"/>" }.joined()
        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 200 40">
          <defs><g id="dot"><circle r="2"/><circle r="1"/></g></defs>
          \(icons)
        </svg>
        """
        XCTAssertNotNil(SVGDiagram.validated(svg))

        // `<use>` with no href draws nothing and adds nothing.
        let bareUse = "<svg xmlns=\"http://www.w3.org/2000/svg\"><use/></svg>"
        XCTAssertNotNil(SVGDiagram.validated(bareUse))
    }

    func testRejectsLayeredUseExpansionBomb() {
        func bomb(attribute: String, extraNS: String = "") -> String {
            var defs = "<g id=\"u0\"><rect width=\"1\" height=\"1\"/></g>"
            for level in 1...5 {
                let uses = (0..<10).map { _ in "<use \(attribute)=\"#u\(level - 1)\"/>" }.joined()
                defs += "<g id=\"u\(level)\">\(uses)</g>"
            }
            return "<svg xmlns=\"http://www.w3.org/2000/svg\"\(extraNS)><defs>\(defs)</defs><use \(attribute)=\"#u5\"/></svg>"
        }

        XCTAssertNil(SVGDiagram.validated(bomb(attribute: "href")))
        XCTAssertNil(SVGDiagram.validated(
            bomb(attribute: "xlink:href", extraNS: " xmlns:xlink=\"http://www.w3.org/1999/xlink\"")
        ))
        XCTAssertNil(SVGDiagram.validated(
            bomb(attribute: "xl:href", extraNS: " xmlns:xl=\"http://www.w3.org/1999/xlink\"")
        ))
    }

    func testUseExpansionBoundaryAndBothHrefAttributesCountOnce() {
        // Group `g` has 100 elements (1 <g> + 99 <rect>).
        // 100 `<use>` elements referencing `#g` add 100 * 100 = 10,000 instances (exact cap).
        let rects = String(repeating: "<rect/>", count: 99)
        let uses100 = String(repeating: "<use href=\"#g\"/>", count: 100)
        let atCap = "<svg><defs><g id=\"g\">\(rects)</g></defs>\(uses100)</svg>"
        XCTAssertNotNil(SVGDiagram.validated(atCap))

        // One more `<use>` adds 10,100 > 10,000 -> refused.
        let overCap = "<svg><defs><g id=\"g\">\(rects)</g></defs>\(uses100)<use href=\"#g\"/></svg>"
        XCTAssertNil(SVGDiagram.validated(overCap))

        // A `<use>` setting both `href` and `xlink:href` counts its target once,
        // not twice (SVG 2 precedence).
        let both = String(repeating: "<use href=\"#g\" xlink:href=\"#g\"/>", count: 100)
        let bothAtCap = "<svg xmlns:xlink=\"http://www.w3.org/1999/xlink\"><defs><g id=\"g\">\(rects)</g></defs>\(both)</svg>"
        XCTAssertNotNil(SVGDiagram.validated(bothAtCap))
    }

    func testEnforcesUseDepthLimitEvenWhenTargetsAreMemoizedInDocumentOrder() {
        // Build a linear chain of `<use>` definitions in document order so each
        // earlier node is memoized before the next references it. Total added
        // instances stay well below 10,000 (~8,385), so only `maxUseDepth` can
        // reject the 129-link chain.
        func chainedSVG(depth: Int) -> String {
            var defs = "<rect id=\"u0\"/>"
            for i in 1...depth {
                defs += "<use id=\"u\(i)\" href=\"#u\(i - 1)\"/>"
            }
            return "<svg xmlns=\"http://www.w3.org/2000/svg\"><defs>\(defs)</defs></svg>"
        }

        XCTAssertNotNil(SVGDiagram.validated(chainedSVG(depth: SVGDiagram.maxUseDepth)))
        XCTAssertNil(SVGDiagram.validated(chainedSVG(depth: SVGDiagram.maxUseDepth + 1)))
    }

    func testRejectsUseCyclesAndNonVerbatimReferences() {
        let selfRef = "<svg><use id=\"a\" href=\"#a\"/></svg>"
        XCTAssertNil(SVGDiagram.validated(selfRef))

        let mutualCycle = "<svg><defs><g id=\"a\"><use href=\"#b\"/></g><g id=\"b\"><use href=\"#a\"/></g></defs><use href=\"#a\"/></svg>"
        XCTAssertNil(SVGDiagram.validated(mutualCycle))

        let badRefs = [
            " #target",
            "#target ",
            "#tar\nget",
            "#tar\tget",
            "#tar\rget",
            "#%74arget",
            "https://evil.example/a.svg#target",
            "#missing",
            "",
            "target"
        ]
        for ref in badRefs {
            let escaped = ref
                .replacingOccurrences(of: "\n", with: "&#10;")
                .replacingOccurrences(of: "\t", with: "&#9;")
                .replacingOccurrences(of: "\r", with: "&#13;")
            let svg = "<svg><defs><rect id=\"target\"/></defs><use href=\"\(escaped)\"/></svg>"
            XCTAssertNil(SVGDiagram.validated(svg), "reference \(ref.debugDescription) must be rejected")
        }
    }

    // MARK: - Security Boundary & Isolation

    func testHostileSVGsEmitOnlyBase64ImageWithStrictCSPAndNoRawMarkup() {
        let hostileSVGs = [
            "<svg xmlns=\"http://www.w3.org/2000/svg\"><script>alert(1)</script><rect width=\"10\" height=\"10\"/></svg>",
            "<svg xmlns=\"http://www.w3.org/2000/svg\" onload=\"alert(1)\"><rect width=\"10\" height=\"10\"/></svg>",
            "<svg xmlns=\"http://www.w3.org/2000/svg\"><foreignObject width=\"100\" height=\"100\"><iframe xmlns=\"http://www.w3.org/1999/xhtml\" src=\"https://evil.example\"></iframe></foreignObject></svg>",
            "<svg xmlns=\"http://www.w3.org/2000/svg\"><image href=\"https://evil.example/leak.png\" width=\"10\" height=\"10\"/></svg>",
            "<svg xmlns=\"http://www.w3.org/2000/svg\"><style>@import url(https://evil.example/x.css);</style><rect width=\"10\" height=\"10\"/></svg>",
            "<svg xmlns=\"http://www.w3.org/2000/svg\"><text>&lt;/script&gt;&lt;script&gt;alert(1)&lt;/script&gt;</text></svg>"
        ]

        for hostile in hostileSVGs {
            let doc = MarkupDocument(kind: .svg, source: hostile, light: true, fontSize: 0)

            let inlinePage = MarkupHTML.page(doc, presentation: .inline)
            XCTAssertTrue(inlinePage.contains("Content-Security-Policy"))
            XCTAssertTrue(inlinePage.contains("default-src 'none'; img-src data:"))
            XCTAssertTrue(inlinePage.contains("<img id=\"diagram\" src=\"data:image/svg+xml;base64,"))
            XCTAssertFalse(inlinePage.contains("<svg"), "raw SVG markup must never enter the page DOM")
            XCTAssertFalse(inlinePage.contains("<foreignObject"))
            XCTAssertFalse(inlinePage.contains("<iframe"))
            XCTAssertFalse(inlinePage.contains("alert(1)"))
            XCTAssertFalse(inlinePage.contains("evil.example"))
            XCTAssertFalse(inlinePage.contains("cdn.jsdelivr.net"), "SVG draws offline with no CDN")

            let fullScreenPage = MarkupHTML.page(doc, presentation: .fullScreen)
            XCTAssertTrue(fullScreenPage.contains("default-src 'none'; img-src data:; style-src 'unsafe-inline'"))
            XCTAssertFalse(fullScreenPage.contains("<script"), "full-screen SVG page needs no JavaScript")
            XCTAssertTrue(fullScreenPage.contains("<img id=\"diagram\" src=\"data:image/svg+xml;base64,"))
            XCTAssertFalse(fullScreenPage.contains("<svg"))
        }
    }

    @MainActor
    func testWebViewConfigurationAndNavigationLockdownForSVG() {
        final class DummyHandler: NSObject, WKScriptMessageHandler {
            func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {}
        }

        let inlineConfig = MarkupWebView.webViewConfiguration(for: .svg, handler: DummyHandler())
        XCTAssertFalse(inlineConfig.websiteDataStore.isPersistent)
        XCTAssertFalse(inlineConfig.preferences.javaScriptCanOpenWindowsAutomatically)

        let fullScreenConfig = SafeMarkupWebView.webViewConfiguration(for: .svg)
        XCTAssertFalse(fullScreenConfig.websiteDataStore.isPersistent)
        XCTAssertFalse(fullScreenConfig.defaultWebpagePreferences.allowsContentJavaScript)
        XCTAssertFalse(fullScreenConfig.preferences.javaScriptCanOpenWindowsAutomatically)

        // Navigation lockdown: SVG never even allows jsDelivr CDN.
        XCTAssertTrue(MarkupHTML.allowsNavigation(to: URL(string: "about:blank"), kind: .svg))
        XCTAssertTrue(MarkupHTML.allowsNavigation(to: MarkupHTML.baseURL, kind: .svg))
        XCTAssertFalse(MarkupHTML.allowsNavigation(to: URL(string: MarkupHTML.mermaidScript.url), kind: .svg))
        XCTAssertFalse(MarkupHTML.allowsNavigation(to: URL(string: "https://example.com/"), kind: .svg))
        XCTAssertFalse(MarkupHTML.allowsNavigation(to: URL(string: "javascript:alert(1)"), kind: .svg))
        XCTAssertFalse(MarkupHTML.allowsNavigation(to: URL(string: "data:image/svg+xml;base64,PHN2Zz48L3N2Zz4="), kind: .svg))
        XCTAssertFalse(MarkupHTML.allowsNavigation(to: URL(string: "file:///etc/passwd"), kind: .svg))
    }

    // MARK: - Markdown Routing, Budget, Selection & Memory

    func testMarkdownCodePresentationRoutesValidSVGAndFallsBackOtherwise() {
        XCTAssertEqual(MarkdownBlockView.codePresentation(language: "svg", source: issue3823SVG), .svg)
        XCTAssertEqual(MarkdownBlockView.codePresentation(language: "SVG", source: issue3823SVG), .svg)
        XCTAssertEqual(MarkdownBlockView.codePresentation(language: "svg", source: "not svg"), .code)
        XCTAssertEqual(MarkdownBlockView.codePresentation(language: "svg", source: "<svg><rect>"), .code)

        let oversized = "<svg>" + String(repeating: "<rect/>", count: 35_000) + "</svg>"
        XCTAssertGreaterThan(oversized.utf8.count, SVGDiagram.maxBytes)
        XCTAssertEqual(MarkdownBlockView.codePresentation(language: "svg", source: oversized), .slicedCode)
    }

    func testRichUnitsWebPageUnitsAndSelectionPlanStayInSyncForSVG() {
        let validBlock = MarkdownBlock.code(language: "svg", source: issue3823SVG)
        let invalidBlock = MarkdownBlock.code(language: "svg", source: "not valid svg")

        XCTAssertEqual(MarkdownRichContentPolicy.richUnits(validBlock), MarkdownRichContentPolicy.diagramUnits)
        XCTAssertEqual(MarkdownRichContentPolicy.webPageUnits(validBlock), MarkdownRichContentPolicy.diagramUnits)

        XCTAssertEqual(MarkdownRichContentPolicy.richUnits(invalidBlock), 1)
        XCTAssertEqual(MarkdownRichContentPolicy.webPageUnits(invalidBlock), 0)

        let blocks: [MarkdownBlock] = [
            .paragraph("Before"),
            validBlock,
            invalidBlock,
            .paragraph("After")
        ]
        let descriptors = MarkdownSelectionSegmentPlan.descriptors(for: blocks)
        let counted = blocks.reduce(0) { $0 + MarkdownSelectionSegmentPlan.segmentCount(of: $1) }
        XCTAssertEqual(descriptors.count, counted)
        XCTAssertEqual(MarkdownSelectionSegmentPlan.segmentCount(of: validBlock), 0)
        XCTAssertEqual(MarkdownSelectionSegmentPlan.segmentCount(of: invalidBlock), 1)
    }

    func testHeightKeySeparatesSVGMapsAndIgnoresTheme() {
        let svgLight = MarkupDocument(kind: .svg, source: issue3823SVG, light: true, fontSize: 0)
        let svgDark = MarkupDocument(kind: .svg, source: issue3823SVG, light: false, fontSize: 0)
        let mermaidSameSource = MarkupDocument(kind: .mermaid, source: issue3823SVG, light: true, fontSize: 0)

        XCTAssertEqual(MarkupBlock.heightKey(for: svgLight), MarkupBlock.heightKey(for: svgDark))
        XCTAssertNotEqual(MarkupBlock.heightKey(for: svgLight), MarkupBlock.heightKey(for: mermaidSameSource))
    }

    @MainActor
    func testShowSourceMemoryPersistsAsDigestAndEvictsPastLimit() {
        SVGBlockViewMemory.reset()
        XCTAssertFalse(SVGBlockViewMemory.showsSource(for: issue3823SVG))
        let initialRevision = SVGBlockViewMemory.shared.revision

        SVGBlockViewMemory.setShowsSource(true, for: issue3823SVG)
        XCTAssertTrue(SVGBlockViewMemory.showsSource(for: issue3823SVG))
        XCTAssertEqual(SVGBlockViewMemory.shared.revision, initialRevision + 1)
        XCTAssertEqual(SVGBlockViewMemory.storedKeys(), [SVGBlockViewMemory.digest(for: issue3823SVG)])
        XCTAssertFalse(SVGBlockViewMemory.storedKeys().contains(issue3823SVG), "memo stores digests, not raw SVG sources")

        SVGBlockViewMemory.setShowsSource(false, for: issue3823SVG)
        XCTAssertFalse(SVGBlockViewMemory.showsSource(for: issue3823SVG))
        XCTAssertEqual(SVGBlockViewMemory.shared.revision, initialRevision + 2)

        for i in 0..<(SVGBlockViewMemory.limit + 10) {
            SVGBlockViewMemory.setShowsSource(true, for: "<svg id=\"s\(i)\"></svg>")
        }
        XCTAssertEqual(SVGBlockViewMemory.storedKeyCount(), SVGBlockViewMemory.limit)
        XCTAssertFalse(SVGBlockViewMemory.showsSource(for: "<svg id=\"s0\"></svg>"))
        XCTAssertTrue(SVGBlockViewMemory.showsSource(for: "<svg id=\"s\(SVGBlockViewMemory.limit + 9)\"></svg>"))
    }

    // MARK: - Live SwiftUI & WebKit Rendering

    @MainActor
    func testMarkdownTextDrawsCompleteSVGAndWaitsWhileStreaming() {
        let settled = "Intro.\n\n```svg\n\(issue3823SVG)\n```"
        XCTAssertEqual(webViewCount(in: MarkdownText(source: settled)), 1)

        // Streaming tail waits to draw until the block settles or text follows.
        XCTAssertEqual(webViewCount(in: MarkdownText(source: settled, isStreaming: true)), 0)

        let followedWhileStreaming = "\(settled)\n\nFollowing text."
        XCTAssertEqual(webViewCount(in: MarkdownText(source: followedWhileStreaming, isStreaming: true)), 1)

        // Invalid SVG fence stays a code block with zero WKWebViews.
        let invalid = "Intro.\n\n```svg\nnot svg\n```"
        XCTAssertEqual(webViewCount(in: MarkdownText(source: invalid)), 0)

        // When toggled to Show Source in memory, no WKWebView is mounted.
        SVGBlockViewMemory.setShowsSource(true, for: issue3823SVG)
        XCTAssertEqual(webViewCount(in: MarkdownText(source: settled)), 0)
    }

    @MainActor
    func testIssue3823ViewBoxOnlySVGRendersAndReportsPositiveHeightInWebKit() {
        let doc = MarkupDocument(kind: .svg, source: issue3823SVG, light: true, fontSize: 0)
        var reportedHeight: CGFloat?
        var reportedFailure: String?
        let received = expectation(description: "WebKit reports SVG height")

        let view = MarkupWebView(document: doc) { event in
            switch event {
            case .height(let h):
                if reportedHeight == nil {
                    reportedHeight = h
                    received.fulfill()
                }
            case .failed(let detail):
                if reportedFailure == nil && reportedHeight == nil {
                    reportedFailure = detail ?? "failed"
                    received.fulfill()
                }
            }
        }

        let host = UIHostingController(rootView: view.frame(width: 340, height: 180))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.isHidden = false
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()

        wait(for: [received], timeout: 10.0)

        window.isHidden = true
        window.rootViewController = nil
        host.view.removeFromSuperview()

        XCTAssertNil(reportedFailure, "issue #3823 SVG must decode without error")
        XCTAssertGreaterThan(reportedHeight ?? 0, 10, "viewBox-only SVG must report a visible non-zero height")
    }

    // MARK: - Helpers

    @MainActor
    private func webViewCount(in view: some View) -> Int {
        let host = UIHostingController(rootView: view)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.isHidden = false
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        let count = Self.subviews(of: WKWebView.self, in: host.view).count

        window.isHidden = true
        window.rootViewController = nil
        host.view.removeFromSuperview()
        let deadline = Date().addingTimeInterval(1.5)
        while Date() < deadline, !host.view.subviews.isEmpty {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return count
    }

    @MainActor
    private static func subviews<Match: UIView>(of type: Match.Type, in view: UIView) -> [Match] {
        if let match = view as? Match { return [match] }
        return view.subviews.flatMap { subviews(of: type, in: $0) }
    }
}
