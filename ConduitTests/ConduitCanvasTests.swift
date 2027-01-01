//
//  ConduitCanvasTests.swift
//  ConduitTests
//

import XCTest
import UIKit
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
        XCTAssertTrue(html.contains("onPin: function"))
        XCTAssertTrue(html.contains("onSelect: null"))
        let selection = ConduitCanvasResources.htmlShell(runtimeJS: "", selectable: true)
        XCTAssertTrue(selection.contains("onPin: null"))
        XCTAssertTrue(selection.contains("onSelect: function"))
        XCTAssertFalse(selection.contains("type: 'pin'"))
        for shell in [html, selection] {
            // ResizeObserver runs only when the shared renderer has a viewport callback.
            XCTAssertTrue(shell.contains("onView: function"))
            XCTAssertFalse(shell.contains("__conduitViewport"))
        }
    }

    @MainActor
    func testExportConsumesOneRequestAcrossRepeatedViewUpdates() {
        let coordinator = ConduitCanvasWebView.Coordinator(onPin: nil, onExportedPng: nil)
        XCTAssertFalse(coordinator.consumeExport(false))
        XCTAssertTrue(coordinator.consumeExport(true))
        XCTAssertFalse(coordinator.consumeExport(true))
        XCTAssertFalse(coordinator.consumeExport(false))
        XCTAssertTrue(coordinator.consumeExport(true))
    }

    @MainActor
    func testLiveCanvasCaptionsUseTheSelectedLanguage() throws {
        for language in AppLanguage.selectable where language != .system && language != .source {
            let path = try XCTUnwrap(Bundle.main.path(forResource: language.rawValue, ofType: "lproj"))
            let bundle = try XCTUnwrap(Bundle(path: path))
            let expected = bundle.localizedString(forKey: "Saved by Local Live", value: "missing", table: "Chat")
            XCTAssertEqual(LiveCanvasStatus.savedByLive.caption(language: language), expected)
            let format = bundle.localizedString(forKey: "Agent read revision %@", value: "missing", table: "Chat")
            XCTAssertEqual(LiveCanvasStatus.read(42).caption(language: language), String(format: format, "42"))
        }
    }

    @MainActor
    func testCanvasReusesLocalizedCallPhasesAndKeepsFailuresCompact() {
        func caption(_ phase: GeminiLiveConversationController.Phase, compact: Bool = true) -> String {
            GeminiLiveVoiceSheet.statusText(for: phase, engine: .local, microphoneMuted: true,
                                             speakerMuted: true, compact: compact)
        }
        XCTAssertEqual(caption(.listening), AppLocalization.string("Microphone muted", table: .voice))
        XCTAssertEqual(caption(.speaking), AppLocalization.string("Speaking, silenced", table: .voice))
        XCTAssertEqual(caption(.reconnecting), AppLocalization.string("Reconnecting…"))
        XCTAssertEqual(caption(.failed("Details")), AppLocalization.string("Failed"))
        XCTAssertEqual(caption(.failed("Details"), compact: false), "Details")
    }
}

extension ConduitCanvasTests {
    @MainActor
    func testLiveCanvasCommitsOnlyToAttachedChatAndRequiresRead() async throws {
        let canvas = LocalLiveCanvas()
        let doc: [String:Any] = ["id":"diagram-1", "rev":4, "title":"Graph", "nodes":[], "edges":[]]
        var writes = 0
        let path = ConduitCanvasResources.basePath
        await canvas.attach(sessionID:"chat&2") { url, body in
            if let body {
                writes += 1
                XCTAssertEqual(url, path + "/diagram-1/commit")
                XCTAssertEqual(body["base_rev"] as? Int, 4)
                XCTAssertEqual(body["actor"] as? String, "live")
                XCTAssertEqual(body["surface"] as? String, UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone")
                XCTAssertEqual(body["require_selected"] as? Bool, true)
                XCTAssertEqual(body["session_id"] as? String, "chat&2")
                return ["canvas":doc.merging(["rev":5]) { _,new in new }]
            }
            if url == path + "/diagram-1" { return ["canvas":doc] }
            XCTAssertEqual(url, path + "?session=chat%262")
            return ["active":doc]
        }
        let read = GeminiLiveProtocol.FunctionCall(id:"a", name:"conduit_canvas", arguments:["action":"read"])
        let write = GeminiLiveProtocol.FunctionCall(id:"b", name:"conduit_canvas", arguments:[
            "action":"commit", "actor":"hermes", "session_id":"unrelated", "canvas_id":"other",
            "ops":#"[{"op":"upsert_node","id":"box","label":"Queue"}]"#
        ])
        _ = await canvas.handle(write)
        XCTAssertEqual(writes,0)
        _ = await canvas.handle(read)
        _ = await canvas.handle(write)
        XCTAssertEqual(canvas.revision,5)
        XCTAssertEqual(canvas.status, .savedByLive)
        _ = await canvas.handle(write)
        XCTAssertEqual(writes,1)
        let stale = await canvas.handle(read)
        XCTAssertNotNil(stale["error"])
        XCTAssertEqual(canvas.revision,5)
        canvas.reset()
        _ = await canvas.handle(write)
        XCTAssertEqual(writes,1)
        XCTAssertTrue(canvas.document.isEmpty)
    }

    @MainActor
    func testNoLiveCanvasFallbackToAnotherChatsDiagram() async {
        let canvas = LocalLiveCanvas()
        await canvas.attach(sessionID:"blank") { _,_ in
            ["canvases":[["id":"unrelated","rev":3,"title":"Other","nodes":[],"edges":[]]]]
        }
        XCTAssertTrue(canvas.document.isEmpty)
    }
}

extension ConduitCanvasTests {
    @MainActor
    func testFamilyActionKeepsPartnerSeparateAndReusesPeople() async throws {
        let existing: [String:Any] = ["id":"p-rene","label":"René"]
        let graph: [String:Any] = ["layout":"TB","nodes":[existing],"edges":[]]
        let ops = try LocalLiveCanvas.familyOps(["person":"Rene","partner":"Jo","co_parent":"Sam",
                                               "children":#"["Pat","Alex"]"#],doc:graph)
        XCTAssertEqual(ops.filter { $0["op"] as? String == "upsert_node" }.count,4)
        let parents = ops.filter { $0["label"] as? String == "parent" }
        XCTAssertEqual(parents.count,4)
        XCTAssertEqual(Set(parents.compactMap { $0["from"] as? String }),["p-rene","p-sam"])
        XCTAssertTrue(ops.contains { $0["label"] as? String == "partner" && $0["edgeStyle"] as? String == "dashed" })
        XCTAssertThrowsError(try LocalLiveCanvas.familyOps(["person":"René","partner":"Rene"],doc:graph))
    }

    @MainActor
    func testCreateDuringCallReplacesOnlyThisSelection() async throws {
        let canvas = LocalLiveCanvas()
        let base = ConduitCanvasResources.basePath
        let blank:[String:Any] = ["id":"tree", "title":"New", "rev":1, "session_id":"chat", "nodes":[], "edges":[]]
        await canvas.attach(sessionID:"chat") { path,body in
            if body == nil { return ["active":blank.merging(["id":"old","rev":18]) { _,new in new }] }
            XCTAssertEqual(path,base)
            XCTAssertEqual(body?["session_id"] as? String,"chat")
            XCTAssertEqual(body?["layout"] as? String,"TB")
            XCTAssertNil(body?["canvas_id"])
            return ["canvas":blank]
        }
        XCTAssertEqual(canvas.revision,18)
        await canvas.create(title:"New",vertical:true)
        XCTAssertEqual(canvas.canvasID,"tree")
        XCTAssertEqual(canvas.revision,1)
    }
}

extension ConduitCanvasTests {
    @MainActor
    func testDelegationKeepsCallAvailableAndSendsOneSilentDelta() async throws {
        let canvas = LocalLiveCanvas()
        var updates = [String]()
        var delegated = false
        canvas.onContext = { updates.append($0) }
        await canvas.attach(sessionID:"attached") { path, body in
            if let body {
                XCTAssertTrue(path.hasSuffix("/tree/delegate"))
                XCTAssertEqual(body["session_id"] as? String,"attached")
                XCTAssertEqual(body["goal"] as? String,"Find the mayors")
                XCTAssertEqual(body["surface"] as? String, UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone")
                delegated = true
                return ["status":"queued"]
            }
            let node:[String:Any] = ["label":"Lee", "id":"p-lee", "updated_rev":2,
                                     "updated_by":"hermes","info":["badges":[["text":"Mayor"]]]]
            let doc:[String:Any] = ["id":"tree","rev":!delegated ? 1 : 2,"title":"City",
                                     "nodes":!delegated ? [] : [node],"edges":[]]
            return ["active":doc]
        }
        let result = await canvas.handle(.init(id:"a",name:"conduit_canvas",arguments:[
            "action":"delegate","session_id":"other","canvas_id":"other","goal":"Find the mayors"]))
        XCTAssertTrue(result["status"]?.contains("queued") == true)
        XCTAssertEqual(canvas.revision,1)
        let read = GeminiLiveProtocol.FunctionCall(id:"b",name:"conduit_canvas",arguments:["action":"read"])
        _ = await canvas.handle(read)
        _ = await canvas.handle(read)
        XCTAssertEqual(updates.count,1)
        XCTAssertTrue(updates.first?.contains("Mayor") == true)
        canvas.select("p-lee")
        let next = await canvas.handle(read)
        XCTAssertTrue(next["diagram"]?.contains(#""selected":"p-lee""#) == true)
    }
    @MainActor
    func testRelativesAndAmbiguousFirstNames() throws {
        var doc:[String:Any] = ["layout":"TB","nodes":[["id":"p-amy","label":"Amy Smith"]],"edges":[]]
        let ops = try LocalLiveCanvas.familyOps(["person":"Amy","mother":"Anne","father":"Sam","sister":"Lin"],doc:doc)
        XCTAssertEqual(ops.filter { $0["label"] as? String == "parent" }.count,2)
        XCTAssertEqual(ops.filter { $0["label"] as? String == "sibling" }.count,1)
        XCTAssertEqual(ops.filter { $0["op"] as? String == "upsert_node" }.count,3)
        doc["nodes"] = [["id":"p-a","label":"Amy Smith"],["id":"p-b","label":"Amy Jones"]]
        XCTAssertThrowsError(try LocalLiveCanvas.familyOps(["person":"Amy","mother":"Anne"],doc:doc))
    }
}

extension ConduitCanvasTests {
    private static let graph: [String: Any] = [
        "id": "graph-1", "title": "Graph", "session_id": "chat", "rev": 2,
        "layout": "TB", "nodes": [["id": "person", "label": "Ada"]], "edges": []
    ]

    func testCanvasDestinationsRequireStrictPagesOrExactMessageIDs() {
        let page = "https://docs.example.org/notes?q=1#plan"
        XCTAssertEqual(CanvasDestination(page), .page(URL(string: page)!))
        XCTAssertEqual(CanvasDestination("#123"), .message(123))
        XCTAssertEqual(CanvasDestination("#9007199254740991"), .message(9_007_199_254_740_991))
        for raw in ["http://example.org", "https:///missing", "//example.org", "javascript:alert(1)",
                    "https://someone@example.org", "https://a:b@example.org", "https://foo bar",
                    "https://example.org:0", "https://example.org:65536", "https://example.org/" + String(repeating:"x", count:2_048),
                    "file:///tmp/a", "conduit://session", "#", "#-1", "#0", "#1.2", "#12\n",
                    "#01", "#9007199254740992", "#1?x", "#+1"] {
            XCTAssertNil(CanvasDestination(raw), raw)
        }
    }

    @MainActor
    func testSelectedLinkFollowsRevisionAndDisappearsOnReset() async {
        let canvas = LocalLiveCanvas()
        var rev = 1
        var link = "https://example.org/about"
        await canvas.attach(sessionID: "chat") { _, _ in
            var doc = Self.graph
            doc["rev"] = rev
            doc["nodes"] = [["id": "node", "label": "Profile", "info": ["link": link]]]
            return ["active": doc]
        }
        XCTAssertNil(canvas.selectedLink)
        canvas.select("node")
        XCTAssertEqual(canvas.selectedLink, .page(URL(string: link)!))
        let read = GeminiLiveProtocol.FunctionCall(id: "r", name: "conduit_canvas", arguments: ["action":"read"])
        link = "#42"
        rev += 1
        _ = await canvas.handle(read)
        XCTAssertEqual(canvas.selectedLink, .message(42))
        link = "file:///tmp/unsafe"
        rev += 1
        _ = await canvas.handle(read)
        XCTAssertNil(canvas.selectedLink)
        canvas.reset()
        XCTAssertNil(canvas.selectedLink)
    }

    @MainActor
    func testSelectionChangeRejectsAllWritesIncludingHandoff() async {
        for action in ["family", "commit", "delegate"] {
            let canvas = LocalLiveCanvas()
            var doc = Self.graph
            var writes = [String]()
            await canvas.attach(sessionID: "chat") { path, body in
                if body != nil {
                    writes.append(path)
                    return ["canvas": doc]
                }
                return ["active": doc]
            }
            await canvas.create(title: "Graph", vertical: true)
            let read = GeminiLiveProtocol.FunctionCall(id: "r", name: "conduit_canvas", arguments: ["action":"read"])
            _ = await canvas.handle(read)
            doc["id"] = "other"
            let answer = await canvas.handle(.init(id: "w", name: "conduit_canvas", arguments: [
                "action":action, "person":"Alex", "goal":"Look up dates",
                "ops":#"[{"op":"remove","id":"person"}]"#
            ]))
            XCTAssertNotNil(answer["error"])
            XCTAssertTrue(canvas.selectionChanged)
            XCTAssertNil(canvas.finish())
            XCTAssertEqual(writes, [ConduitCanvasResources.basePath])
        }
    }

    @MainActor
    func testFinishPublishesVectorAndOnlyTheAuthoritativeRasterRevision() async throws {
        for scenario in ["image", "assetFailure", "renderFailure", "alreadyPublished", "switched"] {
            let canvas = LocalLiveCanvas()
            let base = ConduitCanvasResources.basePath
            let asset = "img_" + String(repeating:"a", count:32)
            var requests = [String]()
            var rendered = false
            var doc = Self.graph
            await canvas.attach(sessionID: "chat") { path, body in
                if path == base { return ["canvas": doc] }
                if path.contains("?session=") { return ["active": doc] }
                requests.append(path)
                if path.hasSuffix("/handoff") {
                    XCTAssertEqual(body?["session_id"] as? String, "chat")
                    XCTAssertEqual(body?["require_selected"] as? Bool, true)
                    var fresh = doc
                    fresh["rev"] = 8
                    fresh["nodes"] = [["id":"person", "label":"Ada", "image_id":asset]]
                    return ["canvas": fresh, "raster": scenario == "alreadyPublished"]
                }
                if path.hasSuffix(asset) {
                    if scenario == "assetFailure" { throw URLError(.notConnectedToInternet) }
                    return ["data_url":"data:image/png;base64,asset"]
                }
                XCTAssertEqual(path, base + "/graph-1/raster")
                XCTAssertEqual(body?["rev"] as? Int, 8)
                XCTAssertEqual(body?["png"] as? String, "data:image/png;base64,preview")
                return ["path":"ok"]
            }
            await canvas.create(title: "Graph", vertical: true)
            if scenario == "switched" { doc["id"] = "other" }
            let finish = try XCTUnwrap(canvas.finish { graph in
                rendered = true
                XCTAssertEqual(graph["rev"] as? Int, 8)
                XCTAssertEqual((graph["_assets"] as? [String: String])?[asset], "data:image/png;base64,asset")
                if scenario == "renderFailure" { throw URLError(.cannotDecodeContentData) }
                return "data:image/png;base64,preview"
            })
            XCTAssertFalse(canvas.attached)
            XCTAssertTrue(canvas.document.isEmpty)
            await finish.value
            XCTAssertEqual(rendered, ["image","renderFailure"].contains(scenario))
            XCTAssertEqual(requests.first, scenario == "switched" ? nil : base + "/graph-1/handoff")
            XCTAssertEqual(requests.contains(base + "/graph-1/raster"), scenario == "image")
            XCTAssertNil(canvas.finish())
        }
    }

    @MainActor
    func testHeadlessCanvasExportUsesBundledWebKitRenderer() async throws {
        let canvas = LocalLiveCanvas()
        var uploaded: String?
        await canvas.attach(sessionID: "chat") { path, body in
            if path.hasSuffix("/raster") {
                uploaded = body?["png"] as? String
                XCTAssertEqual(body?["rev"] as? Int, 2)
                return ["path": "ok"]
            }
            return [body == nil ? "active" : "canvas": Self.graph]
        }
        await canvas.create(title: "Graph", vertical: true)
        let task = try XCTUnwrap(canvas.finish())
        await task.value
        let url = try XCTUnwrap(uploaded)
        let png = try XCTUnwrap(Data(base64Encoded: String(url.dropFirst("data:image/png;base64,".count))))
        XCTAssertEqual(Array(png.prefix(8)), [137, 80, 78, 71, 13, 10, 26, 10])
        XCTAssertGreaterThan(png.count, 1024)
    }
}

extension ConduitCanvasTests {
    @MainActor
    func testLargeReadKeepsFocusUnderRelayLimitAndRefusesBlindEdit() async throws {
        let canvas = LocalLiveCanvas()
        let longText = String(repeating:"A", count:600)
        var doc = Self.graph
        doc["nodes"] = (0..<75).map { index -> [String: Any] in
            ["id":"node-\(index)", "label":"Person \(index)", "info":["note":longText]]
        }
        await canvas.attach(sessionID: "chat") { _, body in
            XCTAssertNil(body)
            return ["active":doc]
        }
        canvas.select("node-74")
        let result = await canvas.handle(.init(id:"read", name:"conduit_canvas", arguments:["action":"read"]))
        let output = LocalLiveProtocol.toolResult(callID:"read", result:result, speak:false)["output"] as? String
        XCTAssertLessThanOrEqual(try XCTUnwrap(output).count, 16_000)
        let raw = try XCTUnwrap(result["diagram"])
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String:Any])
        XCTAssertNotNil(parsed["partial"])
        XCTAssertEqual((parsed["focus"] as? [String:Any])?["person"] as? String,"Person 74")
        let edit = await canvas.handle(.init(id:"commit", name:"conduit_canvas", arguments:[
            "action":"commit", "ops":#"[{"op":"remove","id":"node-1"}]"#
        ]))
        XCTAssertNotNil(edit["error"])
    }

    @MainActor
    func testEndingDuringCommitWaitsForConfirmedEditBeforeHandoff() async throws {
        let canvas = LocalLiveCanvas()
        var handshake: Task<Void, Never>?
        var paths = [String]()
        let base = ConduitCanvasResources.basePath + "/graph-1"
        var doc = Self.graph
        await canvas.attach(sessionID: "chat", finishRequest: { path, _ in
            if path.contains("?session") { return ["active":doc] }
            paths.append(path)
            return ["canvas": doc, "raster": true]
        }) { path, body in
            if body == nil { return ["active":doc] }
            XCTAssertEqual(path, base + "/commit")
            XCTAssertTrue(body?["require_selected"] as? Bool == true)
            handshake = canvas.finish()
            doc["rev"] = 3
            return ["canvas":doc]
        }
        _ = await canvas.handle(.init(id:"f",name:"conduit_canvas",arguments:["action":"family","person":"Bob"]))
        let task = try XCTUnwrap(handshake)
        await task.value
        XCTAssertEqual(paths,[base + "/handoff"])
        XCTAssertFalse(canvas.attached)
        XCTAssertTrue(canvas.document.isEmpty)
    }
}

extension ConduitCanvasTests {
    @MainActor
    func testFamilyRelationsCannotOverwriteEachOtherOrDuplicateInReverse() throws {
        var doc = Self.graph
        let ops = try LocalLiveCanvas.familyOps(["person":"Ada", "partner":"李", "co_parent":"李"], doc:doc)
        let relations = ops.filter { $0["op"] as? String == "connect" }
        XCTAssertEqual(Set(relations.compactMap { $0["id"] as? String }).count, 2)
        let partner = try XCTUnwrap(ops.first { $0["op"] as? String == "upsert_node" })
        XCTAssertTrue(try XCTUnwrap(partner["id"] as? String).utf8.allSatisfy { $0 < 128 })
        doc["nodes"] = [["id":"person","label":"Ada"],partner]
        doc["edges"] = relations
        XCTAssertTrue(try LocalLiveCanvas.familyOps(["person":"李","partner":"Ada","co_parent":"Ada"],doc:doc).isEmpty)
    }
}

extension ConduitCanvasTests {
    @MainActor
    func testPortraitLimitCountsUniqueImagesInFirstUseOrder() async {
        let canvas = LocalLiveCanvas()
        let ids = (1...33).map { String(format: "img_%032x", $0) }
        let repeated = Array(repeating: ids[0], count: 40) + ids
        var doc = Self.graph
        doc["nodes"] = repeated.enumerated().map { ["id":"n-\($0.offset)", "label":"A", "image_id":$0.element] }
        var fetched = [String]()
        var reads = 0
        await canvas.attach(sessionID:"chat") { path, _ in
            if path.contains("/assets/image/") {
                fetched.append(String(path.split(separator: "/").last!))
                return ["data_url":"data:image/png;base64,sample"]
            }
            reads += 1
            // Stop the visible polling loop on the second tick.
            return reads <= 2 ? ["active":doc] : [:]
        }
        await canvas.follow()
        XCTAssertEqual(fetched, Array(ids.prefix(32)))
    }

    @MainActor
    func testFamilyLongNamesShareSlugButKeepDistinctReusableNodes() throws {
        let prefix = "Alexandria Dominique Lee"
        let first = prefix + " Wilson", second = prefix + " West"
        let args = ["person": first, "partner": second]
        var doc = Self.graph
        let ops = try LocalLiveCanvas.familyOps(args, doc:doc)
        let nodes = ops.filter { $0["op"] as? String == "upsert_node" }
        let ids = nodes.compactMap { $0["id"] as? String }
        XCTAssertEqual(Set(ids).count, 2)
        let partner = try XCTUnwrap(ids.last)
        XCTAssertNotNil(UUID(uuidString: String(partner.dropFirst(2))))
        doc["nodes"] = nodes
        doc["edges"] = ops.filter { $0["op"] as? String == "connect" }
        XCTAssertTrue(try LocalLiveCanvas.familyOps(args, doc: doc).isEmpty)
    }
}
