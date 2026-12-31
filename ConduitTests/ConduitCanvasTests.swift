//
//  ConduitCanvasTests.swift
//  ConduitTests
//

import XCTest
@testable import Conduit

final class ConduitCanvasTests: XCTestCase {
    func testCanvasDirectiveExtractsValidIDs() {
        let text = "Opening the live diagram:\n::canvas{id=\"farm-net-9f2a1b0c\"}\nDone."
        XCTAssertEqual(ConduitCanvasDirective.extractIDs(in: text), ["farm-net-9f2a1b0c"])
    }

    func testCanvasDocDecodesHostPayload() throws {
        let raw = """
        {
          "id": "farm-net-9f2a1b0c",
          "title": "Farm Network",
          "rev": 4,
          "layout": "LR",
          "theme": "technical",
          "world": {"width": 1600, "height": 1000},
          "session_id": "s1",
          "auto_enrich": true,
          "snapshots": [{"name": "healthy-baseline", "rev": 2}],
          "can_undo": true,
          "can_redo": false,
          "recent_actors": {"r720": "hermes", "zumab0": "live"}
        }
        """
        let doc = try ConduitCanvasDoc.decode(from: Data(raw.utf8))
        XCTAssertEqual(doc.id, "farm-net-9f2a1b0c")
        XCTAssertEqual(doc.rev, 4)
        XCTAssertTrue(doc.autoEnrich)
        XCTAssertEqual(doc.snapshots.first?.name, "healthy-baseline")
        XCTAssertEqual(doc.recentActors?["r720"], "hermes")
    }

    func testHtmlShellEmbedsRuntimeAndBridge() {
        let html = ConduitCanvasResources.htmlShell(runtimeJS: "/* test-runtime */", light: false)
        XCTAssertTrue(html.contains("/* test-runtime */"))
        XCTAssertTrue(html.contains("ConduitCanvasRuntime.mount"))
        XCTAssertTrue(html.contains("window.webkit.messageHandlers.conduitCanvas"))
    }
}
