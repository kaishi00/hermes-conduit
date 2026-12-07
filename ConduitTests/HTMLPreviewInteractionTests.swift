//
//  HTMLPreviewInteractionTests.swift
//  ConduitTests
//
//  A `::preview` page touched in place (#3578): one at a time, and the web
//  view's touches follow that switch.
//

import WebKit
import XCTest
@testable import Conduit

@MainActor
final class HTMLPreviewInteractionTests: XCTestCase {
    func testOnlyOnePageIsTouchedAtATime() {
        let interaction = InlinePreviewInteraction()
        let first = UUID()
        let second = UUID()

        interaction.begin(first)
        XCTAssertEqual(interaction.active, first)
        interaction.begin(second)
        XCTAssertEqual(interaction.active, second, "starting another page ends the first")

        interaction.end(first)
        XCTAssertEqual(interaction.active, second, "the page that is no longer active ends nothing")
        interaction.end(second)
        XCTAssertNil(interaction.active)

        interaction.begin(first)
        interaction.endAll()
        XCTAssertNil(interaction.active)
    }

    func testWebViewInteractionFollowsThePage() {
        let view = WKWebView()

        HTMLPreviewWebView.apply(interactive: false, to: view)
        XCTAssertFalse(view.isUserInteractionEnabled)
        XCTAssertFalse(view.scrollView.isScrollEnabled)

        HTMLPreviewWebView.apply(interactive: true, to: view)
        XCTAssertTrue(view.isUserInteractionEnabled)
        XCTAssertTrue(view.scrollView.isScrollEnabled)

        HTMLPreviewWebView.apply(interactive: false, to: view)
        XCTAssertFalse(view.isUserInteractionEnabled)
        XCTAssertFalse(view.scrollView.isScrollEnabled)
    }
}
