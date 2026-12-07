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

        interaction.begin(first, owner: "chat-a")
        XCTAssertEqual(interaction.active, first)
        XCTAssertEqual(interaction.owner, "chat-a")
        interaction.begin(second, owner: "chat-b")
        XCTAssertEqual(interaction.active, second, "starting another page ends the first")
        XCTAssertEqual(interaction.owner, "chat-b")

        interaction.end(first)
        XCTAssertEqual(interaction.active, second, "the page that is no longer active ends nothing")
        interaction.end(second)
        XCTAssertNil(interaction.active)
        XCTAssertNil(interaction.owner)

        interaction.begin(first, owner: "chat-a")
        interaction.end(owner: "chat-b")
        XCTAssertEqual(interaction.active, first, "another chat's switch ends nothing")
        interaction.end(owner: "chat-a")
        XCTAssertNil(interaction.active)
        XCTAssertNil(interaction.owner)

        interaction.begin(first, owner: "chat-a")
        interaction.endAll()
        XCTAssertNil(interaction.active)
        XCTAssertNil(interaction.owner)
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
