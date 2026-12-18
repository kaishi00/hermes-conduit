import XCTest
@testable import Conduit

private let folder = CodeWorkspace(dashboard: UUID(), baseURL: "https://example.invalid/team",
                                   profile: "A & B", folder: "/work/Docs + CLI")!
private let row = CodeShell(id: "t1", root: folder.folder, title: "Terminal", exited: false)

private func frame(_ type: String, _ end: Int, _ output: [UInt8] = [], start: Int = 0,
                   shell: String = row.id, title: String = row.title) -> Data {
    try! JSONSerialization.data(withJSONObject: [
        "type": type, "start": start, "end": end, "b64": Data(output).base64EncodedString(),
        "terminal": ["id": shell, "root": folder.folder, "title": title, "exited": false]
    ])
}

@MainActor
private final class ScratchSocket: CodeSocket {
    var sent: [String] = []
    var cancelled = false
    var frames: [Data] = []
    private var waiting: CheckedContinuation<Data, Error>?
    func read() async throws -> Data {
        if !frames.isEmpty { return frames.removeFirst() }
        return try await withCheckedThrowingContinuation { waiting = $0 }
    }
    func send(_ text: String) async throws { sent.append(text) }
    func deliver(_ data: Data) {
        guard let waiting else { frames.append(data); return }
        self.waiting = nil
        waiting.resume(returning: data)
    }
    func cancel() {
        cancelled = true
        waiting?.resume(throwing: CancellationError())
        waiting = nil
    }
}

@MainActor
private final class ScratchHost: CodeHost {
    let workspace = folder
    var current = true
    var creations = 0
    var holdCreate = false
    var createReply: CheckedContinuation<CodeShell, Never>?
    var offsets: [Int] = []
    var sockets: [ScratchSocket] = []
    var refuse = false
    var rows = [row]
    var renamed: [String] = []
    var ended: [String] = []
    var failOpen = false
    var holdRename = false
    var renameReply: CheckedContinuation<Void, Never>?
    var renameReturned = false
    var holdEnd = false
    var endReply: CheckedContinuation<Void, Error>?

    func rename(_ shell: CodeShell, title: String) async throws -> CodeShell {
        if refuse { throw CodeFailure.unavailable }
        renamed.append(title)
        if holdRename { await withCheckedContinuation { renameReply = $0 } }
        renameReturned = true
        return CodeShell(id: shell.id, root: shell.root, title: title, exited: false)
    }

    func end(_ shell: CodeShell) async throws {
        if refuse { throw CodeFailure.refused }
        ended.append(shell.id)
        if holdEnd { try await withCheckedThrowingContinuation { endReply = $0 } }
    }

    func list() async throws -> [CodeShell] {
        if refuse { throw CodeFailure.unavailable }
        return rows
    }
    func create() async throws -> CodeShell {
        creations += 1
        if holdCreate { return await withCheckedContinuation { createReply = $0 } }
        return row
    }
    func open(id: String, since: Int) async throws -> CodeSocket {
        if failOpen { throw CodeFailure.disconnected }
        let shell = try XCTUnwrap(rows.first { $0.id == id })
        offsets.append(since)
        let socket = ScratchSocket()
        let text = Array("ok".utf8)
        socket.frames = [frame("hello", 2, shell: id, title: shell.title), frame("output", 2, text, shell: id)]
        sockets.append(socket)
        return socket
    }
}

final class CodeTerminalTests: XCTestCase {
    @MainActor
    func testCanonicalFolderChangePublishesAndBlocksStaleDispatch() throws {
        let a = "/work/caf\u{e9}", b = "/work/cafe\u{301}"
        XCTAssertEqual(a, b)
        let suite = "CodeTerminalTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppState(defaults: defaults, loadSavedConnection: false)
        app.setRuntime(RuntimeState(cwd: a))
        app.setRuntime(RuntimeState(cwd: b))
        XCTAssertTrue(app.runtime.cwd.utf8.elementsEqual(b.utf8))
        func workspace(_ path: String) throws -> CodeWorkspace {
            try XCTUnwrap(CodeWorkspace(dashboard: folder.dashboard, baseURL: folder.baseURL,
                                        profile: folder.profile, folder: path))
        }
        let old = try workspace(a), moved = try workspace(b)
        XCTAssertEqual(Set([old, moved]).count, 2)
        let dispatch = CodeDispatch()
        XCTAssertThrowsError(try dispatch.beforeSend(current: old == moved))
        XCTAssertFalse(dispatch.attempted)
        try dispatch.beforeSend(current: true)
        XCTAssertThrowsError(try dispatch.beforeSend(current: moved == old))
        XCTAssertTrue(dispatch.attempted, "A rejected retry cannot rule out a previous send")
    }

    @MainActor
    func testCreatingKeepsOwnershipUntilReplyEvenIfParkedTabTapped() async {
        let host = ScratchHost()
        let model = await attached(host)
        let other = CodeShell(id: "t2", root: folder.folder, title: "New", exited: false)
        model.showPicker()
        await settle { model.phase == .choosing }
        host.holdCreate = true
        model.newTerminal()
        await settle { host.createReply != nil }
        model.switchTab(row.id)
        XCTAssertNil(model.selected)
        host.rows.append(other)
        host.createReply?.resume(returning: other)
        await settle { model.phase == .live }
        XCTAssertEqual(model.selected, other)
        XCTAssertEqual(model.tabs, [row, other])
        model.switchTab(row.id)
        XCTAssertEqual(model.selected, row)
        model.switchTab(other.id)
        XCTAssertEqual(model.selected, other)
        model.activate(false)
    }

    @MainActor
    func testUnsentOrRefusedEndRestoresLatestSizeWithoutReplayingInput() async throws {
        for failure in [CodeFailure.notSent, .refused] {
            let host = ScratchHost()
            let model = await attached(host)
            host.holdEnd = true
            model.end(row.id)
            await settle { host.endReply != nil }
            model.resize(columns: 80, rows: 25)
            model.input("blocked")
            model.resize(columns: 120, rows: 39)
            let socket = try XCTUnwrap(host.sockets.first)
            XCTAssertTrue(socket.sent.isEmpty)
            host.endReply?.resume(throwing: failure)
            await settle { model.acceptsInput && !socket.sent.isEmpty }
            XCTAssertEqual(host.sockets.count, 1)
            XCTAssertEqual(socket.sent.count, 1)
            let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sent.first).utf8)) as? [String: Any])
            XCTAssertEqual(frame["cols"] as? Int, 120)
            XCTAssertEqual(frame["rows"] as? Int, 39)
            XCTAssertEqual(model.unsentStopID, failure == .notSent ? row.id : nil)
            XCTAssertEqual(model.actionError, failure == .refused ? .end : nil)
            model.activate(false)
        }
    }

    func testResetTitleIsValidForUnusualFolderNames() throws {
        for (name, expected) in [
            ("/", "/"), ("/tmp/  My\t\nWork  /", "My Work"), ("/tmp/ \n\t /", "Terminal"),
            ("/tmp/a\u{1b}b", "a b"), ("/tmp/\u{7f}", "Terminal"),
            ("/tmp/   " + String(repeating: "📚", count: 81), String(repeating: "📚", count: 80))
        ] {
            let workspace = try XCTUnwrap(CodeWorkspace(dashboard: folder.dashboard, baseURL: folder.baseURL,
                                                         profile: folder.profile, folder: name))
            XCTAssertEqual(workspace.defaultTitle, expected)
            XCTAssertEqual(CodeShell.validTitle(workspace.defaultTitle), expected)
            XCTAssertEqual(workspace.folder, name)
        }
    }

    func testFolderAndProfileNeverFallBack() throws {
        XCTAssertEqual(try folder.listPath(),
                       "/api/plugins/conduit_push/terminals?conduit_profile=A%20%26%20B&root=%2Fwork%2FDocs%20%2B%20CLI")
        let query = folder.socketQuery(ticket: "test", id: row.id, since: 8)
        XCTAssertEqual(query.map(\.name), ["ticket", "conduit_profile", "id", "since"])
        XCTAssertEqual(query.compactMap(\.value), ["test", "A & B", row.id, "8"])
        XCTAssertFalse(CodeShell(id: "t1", root: "/other", title: "Terminal", exited: false).matches(folder))
        for path in ["", ".", "~/work", "relative", "/a/../b", "/work ", "/work\n", "/work\u{1f}", "/work\u{a0}"] {
            XCTAssertNil(CodeWorkspace(dashboard: UUID(), baseURL: "https://example.invalid", profile: "dev", folder: path))
        }
    }

    func testReconnectUsesBytesAndIgnoresOverlappingReplay() throws {
        var cursor = CodeCursor()
        func take(_ data: Data) throws -> Data? {
            try cursor.consume(JSONDecoder().decode(CodeFrame.self, from: data), shell: row, workspace: folder)
        }
        XCTAssertThrowsError(try take(frame("output", 1, [1])))
        XCTAssertThrowsError(try take(frame("hello", 0, shell: "other")))
        XCTAssertNil(try take(frame("hello", 2)))
        XCTAssertEqual(cursor.end, 0)
        XCTAssertEqual(try take(frame("output", 2, [0xe2, 0x9c])), Data([0xe2, 0x9c]))
        cursor.reconnect()
        XCTAssertNil(try take(frame("hello", 3)))
        XCTAssertEqual(try take(frame("output", 3, [0xe2, 0x9c, 0x93])), Data([0x93]))
        XCTAssertNil(try take(frame("output", 3, [0x93])))
        XCTAssertThrowsError(try take(frame("output", 9, [1])))
        cursor.reconnect()
        XCTAssertEqual(try take(frame("hello", 10, start: 9)), Data([27, 99]))
        XCTAssertEqual(try take(frame("output", 10, [42])), Data([42]))
        XCTAssertNil(try take(frame("exit", 10)))
        XCTAssertTrue(cursor.exited)
    }

    func testPasteDoesNotSubmitOrInjectTerminalControls() {
        XCTAssertEqual(CodeCursor.paste("a\r\nb\u{1b}[201~", bracketed: false), "a  b [201~")
        XCTAssertEqual(CodeCursor.paste("a\nb", bracketed: true), "\u{1b}[200~a\nb\u{1b}[201~")
        XCTAssertNil(CodeCursor.paste(String(repeating: "a", count: 16385), bracketed: true))
    }

    @MainActor
    private func settle(_ check: () -> Bool) async {
        for _ in 0..<200 {
            if check() { return }
            await Task.yield()
        }
        XCTAssertTrue(check())
    }

    @MainActor
    func testExplicitStartResizeInputSwitchAndDetach() async throws {
        let host = ScratchHost()
        let model = CodeSession(host: host)
        var drawn = Data()
        model.draw = { drawn.append($0) }
        model.activate(true)
        await settle { model.phase == .choosing }
        XCTAssertEqual(host.creations, 0)
        XCTAssertTrue(host.sockets.isEmpty)
        model.resize(columns: 42, rows: 18)
        model.newTerminal()
        model.newTerminal()
        await settle { model.phase == .live && !drawn.isEmpty }
        let first = try XCTUnwrap(host.sockets.first)
        model.input("hello")
        model.input("\u{1b}")
        model.resize(columns: 81, rows: 12)
        await settle { first.sent.count == 4 }
        let sent = try first.sent.map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
        XCTAssertEqual(sent.compactMap { $0["data"] as? String }, ["hello", "\u{1b}"])
        XCTAssertEqual(sent.compactMap { $0["cols"] as? Int }, [42, 81])
        model.activate(false)
        model.input("hidden")
        XCTAssertTrue(first.cancelled)
        model.activate(true)
        await settle { model.phase == .live && host.sockets.last?.sent.count == 1 }
        XCTAssertEqual(host.creations, 1)
        XCTAssertEqual(host.offsets, [0, 2])
        XCTAssertEqual(drawn, Data("ok".utf8))
        XCTAssertEqual(first.sent.count, 4)
        XCTAssertTrue(host.sockets.last?.sent.first?.contains("resize") == true)
        model.detach()
        await settle { model.phase == .choosing }
        XCTAssertNil(model.selected)
        model.activate(false)
    }

    @MainActor
    func testPasteSizeAndQueueLimits() async throws {
        let host = ScratchHost()
        let model = CodeSession(host: host)
        model.activate(true)
        await settle { model.phase == .choosing }
        model.choose(row)
        await settle { model.phase == .live }
        let socket = try XCTUnwrap(host.sockets.first)
        let full = String(repeating: "é", count: 8192)
        XCTAssertEqual(full.utf8.count, 16_384)
        model.paste(full, bracketed: true)
        model.paste(full, bracketed: false)
        model.paste(full + "x", bracketed: true)
        model.paste(full + "x", bracketed: false)
        model.input(full + "x")
        model.input("done")
        await settle { socket.sent.last?.contains("done") == true }
        let messages = try socket.sent.map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
        XCTAssertEqual(messages.compactMap { $0["data"] as? String },
                       ["\u{1b}[200~\(full)\u{1b}[201~", full, "done"])

        // Without yielding to the sender, a paste must share the same 256 slots.
        for _ in 0..<256 { model.input("x") }
        XCTAssertEqual(model.phase, .live)
        model.paste("overflow", bracketed: true)
        XCTAssertEqual(model.phase, .disconnected)
        XCTAssertTrue(socket.cancelled)
        await Task.yield()
        XCTAssertEqual(socket.sent.count, 3)
    }

    @MainActor
    func testDisconnectAndExitPreserveOutputButRejectInput() async throws {
        let host = ScratchHost()
        let model = CodeSession(host: host)
        var drawn = Data()
        model.draw = { drawn.append($0) }
        model.activate(true)
        await settle { model.phase == .choosing }
        model.choose(row)
        await settle { model.phase == .live && !drawn.isEmpty }
        let first = try XCTUnwrap(host.sockets.first)
        first.cancel()
        await settle { model.phase == .disconnected }
        model.input("offline")
        model.paste("offline", bracketed: true)
        model.resume()
        await settle { model.phase == .live }
        let second = try XCTUnwrap(host.sockets.last)
        XCTAssertFalse(first === second)
        second.deliver(frame("exit", 2))
        await settle { model.phase == .ended }
        model.input("ended")
        model.paste("ended", bracketed: false)
        await Task.yield()
        XCTAssertTrue(first.sent.isEmpty && second.sent.isEmpty)
        XCTAssertEqual(host.offsets, [0, 2])
        XCTAssertEqual(model.selected, row)
        XCTAssertEqual(drawn, Data("ok".utf8))
    }

    #if os(iOS)
    @MainActor
    func testReadOnlyRendererAndLegacyMouseReports() async throws {
        let host = ScratchHost()
        let model = CodeSession(host: host)
        let display = CodeDisplay()
        display.bind(model)
        let view = display.view
        model.activate(true)
        await settle { model.phase == .choosing }
        model.choose(row)
        await settle { model.phase == .live }
        let socket = try XCTUnwrap(host.sockets.first)
        view.acceptsInput = true
        XCTAssertTrue(view.canBecomeFirstResponder)
        let terminal = view.getTerminal()
        view.feed(byteArray: Array("\u{1b}[?1000h".utf8)[...])
        XCTAssertFalse(view.allowMouseReporting)
        for column in [94, 95] {
            view.allowMouseReporting = true // SwiftTerm accessory button
            terminal.sendEvent(buttonFlags: 0, x: column, y: 0, pixelX: 0, pixelY: 0)
            XCTAssertFalse(view.allowMouseReporting)
        }
        view.feed(byteArray: Array("\u{1b}[?1006h".utf8)[...])
        terminal.sendEvent(buttonFlags: 0, x: 95, y: 0, pixelX: 0, pixelY: 0)
        await settle { socket.sent.contains { $0.contains("96;1M") } }
        let messages = try socket.sent.map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
        XCTAssertEqual(messages.compactMap { $0["data"] as? String }, ["\u{1b}[<0;96;1M"])

        view.acceptsInput = false
        XCTAssertTrue(view.isUserInteractionEnabled)
        XCTAssertTrue(view.isScrollEnabled)
        XCTAssertFalse(view.canBecomeFirstResponder)
        model.activate(false)
        XCTAssertTrue(view === display.view)
        XCTAssertTrue(view.terminalDelegate === display)
    }

    @MainActor
    func testOnlyRetiredRenderersAreReleased() async throws {
        let model = CodeSession(host: ScratchHost())
        weak var first: CodeTerminalView?
        weak var last: CodeTerminalView?
        autoreleasepool {
            let display = CodeDisplay()
            display.bind(model)
            first = display.view
            XCTAssertNotNil(first)
            display.reset(model)
            last = display.view
            XCTAssertNotNil(last)
        }
        // SwiftTerm schedules display and size callbacks on the main queue.
        for _ in 0..<100 where first != nil || last != nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNil(first)
        XCTAssertNil(last)
    }
    #endif

    @MainActor
    func testRefusalAndChangedHostDoNotWrite() async {
        let host = ScratchHost()
        let model = CodeSession(host: host)
        host.refuse = true
        model.activate(true)
        await settle { model.phase == .unavailable }
        model.newTerminal()
        XCTAssertEqual(host.creations, 0)
        host.refuse = false
        model.resume()
        await settle { model.phase == .choosing }
        model.choose(row)
        await settle { model.phase == .live }
        host.current = false
        model.input("blocked")
        await Task.yield()
        XCTAssertTrue(host.sockets[0].sent.isEmpty)
        model.activate(false)
    }

    func testTabNamesAndScopedMutationRoutes() throws {
        XCTAssertEqual(folder.renamePath, "/api/plugins/conduit_push/terminals/rename?conduit_profile=A%20%26%20B")
        XCTAssertEqual(try folder.endPath(id: "x&other=y"), folder.createPath + "&id=x%26other%3Dy")
        XCTAssertThrowsError(try folder.endPath(id: ""))
        XCTAssertEqual(folder.defaultTitle, "Docs + CLI")
        XCTAssertEqual(CodeShell.validTitle("  Build 🛠  "), "Build 🛠")
        XCTAssertNil(CodeShell.validTitle("  "))
        XCTAssertNil(CodeShell.validTitle("x\u{1b}y"))
        XCTAssertNil(CodeShell.validTitle(String(repeating: "a", count: 81)))
        XCTAssertNotNil(CodeShell.validTitle(String(repeating: "🧱", count: 80)))
    }

    func testTranscriptSearchUsesUnicodeOffsetsAndIgnoresCase() {
        let search = CodeSearch(data: Data("🧱Log\nlog".utf8))
        XCTAssertEqual(search.matches("LOG"), [NSRange(location: 2, length: 3), NSRange(location: 6, length: 3)])
        XCTAssertTrue(search.matches("").isEmpty)
        XCTAssertTrue(search.matches("other").isEmpty)
    }

    @MainActor
    func testSwitchRestoresBufferAndOffsetWithoutAnotherShell() async throws {
        let host = ScratchHost()
        let other = CodeShell(id: "t2", root: folder.folder, title: "Other", exited: false)
        host.rows.append(other)
        let model = CodeSession(host: host)
        let display = CodeDisplay()
        display.bind(model)
        model.activate(true)
        await settle { model.phase == .choosing }
        model.choose(row)
        await settle { model.phase == .live }
        let first = display.view
        first.acceptsInput = true
        XCTAssertEqual(display.lineKey(home: true), "\u{1b}[H")
        XCTAssertEqual(display.lineKey(home: false), "\u{1b}[F")
        first.feed(byteArray: Array("\u{1b}[?1h".utf8)[...])
        first.updatePointSize(17)
        XCTAssertTrue(first.getTerminal().applicationCursor)
        display.requestPaste("blocked\nsecond")
        XCTAssertTrue(display.confirmPaste)
        model.showPicker()
        await settle { model.phase == .choosing }
        XCTAssertFalse(display.confirmPaste)
        XCTAssertFalse(first.acceptsInput)
        XCTAssertTrue(host.sockets[0].cancelled)
        model.choose(other)
        await settle { model.phase == .live }
        XCTAssertFalse(display.view === first)
        display.sendPaste()
        display.send(source: first, data: Array("late-key".utf8)[...])
        model.input("current-key")
        await settle { host.sockets[1].sent.contains { $0.contains("current-key") } }
        XCTAssertFalse(host.sockets[1].sent.contains { $0.contains("late-key") })
        model.moveTab(other.id, by: -1)
        XCTAssertEqual(model.tabs.map(\.id), [other.id, row.id])
        model.input("queued-key")
        model.switchTab(row.id)
        await settle { model.phase == .live }
        model.input("back-on-first")
        await settle { host.sockets[2].sent.contains { $0.contains("back-on-first") } }
        XCTAssertFalse(host.sockets.flatMap { $0.sent }.contains { $0.contains("queued-key") })
        XCTAssertTrue(display.view === first)
        XCTAssertEqual(first.font.pointSize, 17)
        XCTAssertEqual(display.lineKey(home: true), "\u{1b}OH")
        XCTAssertEqual(display.lineKey(home: false), "\u{1b}OF")
        XCTAssertEqual(host.offsets, [0, 0, 2])
        XCTAssertTrue(host.sockets[1].cancelled)
        XCTAssertFalse(host.sockets[1].sent.contains { $0.contains("blocked") })
        XCTAssertEqual(host.creations, 0)
        model.detach()
        XCTAssertEqual(model.tabs, [other])
        XCTAssertTrue(host.ended.isEmpty)
        model.activate(false)
    }

    @MainActor
    func testReattachPicksUpSharedTitleWithoutDiscardingOutput() async throws {
        let host = ScratchHost()
        let model = CodeSession(host: host)
        model.activate(true)
        await settle { model.phase == .choosing }
        model.choose(row)
        await settle { model.phase == .live }
        model.activate(false)
        let renamed = CodeShell(id: row.id, root: row.root, title: "Desktop build", exited: false)
        host.rows = [renamed]
        model.activate(true)
        await settle { model.phase == .live }
        XCTAssertEqual(model.selected, renamed)
        XCTAssertEqual(model.tabs, [renamed])
        XCTAssertEqual(host.offsets, [0, 2])
        XCTAssertTrue(host.renamed.isEmpty)
        model.activate(false)
    }

    @MainActor
    func testRenameResetAndEndRequireCurrentLiveTab() async throws {
        let host = ScratchHost()
        let model = CodeSession(host: host)
        model.activate(true)
        await settle { model.phase == .choosing }
        model.choose(row)
        await settle { model.phase == .live }
        model.rename("wrong", to: "Ignore")
        model.end("wrong")
        model.rename(row.id, to: "  Build  ")
        await settle { !model.updating }
        XCTAssertEqual(model.tabs.first?.title, "Build")
        XCTAssertEqual(model.selected?.title, "Build")
        host.refuse = true
        model.rename(row.id, to: "Rejected")
        await settle { !model.updating }
        XCTAssertEqual(model.actionError, .rename)
        XCTAssertEqual(model.selected?.title, "Build")
        host.refuse = false
        model.rename(row.id, to: folder.defaultTitle)
        await settle { !model.updating }
        XCTAssertEqual(host.renamed, ["Build", folder.defaultTitle])
        host.current = false
        model.end(row.id)
        XCTAssertFalse(model.updating)
        host.current = true
        XCTAssertTrue(host.ended.isEmpty)
        model.end(row.id)
        model.end(row.id)
        await settle { model.endState == .draining }
        host.sockets[0].deliver(frame("exit", 2))
        await settle { model.phase == .ended }
        XCTAssertEqual(host.ended, [row.id])
        XCTAssertTrue(host.sockets[0].cancelled)
        model.activate(false)
        model.activate(true)
        XCTAssertEqual(model.phase, .ended)
        XCTAssertEqual(host.offsets, [0])
        model.activate(false)
    }

    @MainActor
    func testEndAcknowledgmentWaitsForFinalOutput() async throws {
        let host = ScratchHost()
        let model = await attached(host)
        let socket = host.sockets[0]
        var tail = Data()
        model.draw = { tail.append($0) }
        model.end(row.id)
        await settle { model.endState == .draining }
        XCTAssertFalse(socket.cancelled)
        XCTAssertFalse(model.acceptsInput)
        model.input("not sent")
        model.paste("ignored", bracketed: true)
        socket.deliver(frame("output", 6, Array("tail".utf8)))
        socket.deliver(frame("exit", 6))
        await settle { model.phase == .ended }
        XCTAssertNil(model.endState)
        XCTAssertEqual(tail, Data("tail".utf8))
        XCTAssertTrue(socket.sent.isEmpty)
        XCTAssertTrue(socket.cancelled)
    }

    @MainActor
    func testEndDistinguishesOffsetGapFromCompleteExit() async {
        let host = ScratchHost()
        let model = await attached(host)
        model.end(row.id)
        await settle { model.endState == .draining }
        host.sockets[0].deliver(frame("exit", 9))
        await settle { model.phase == .ended }
        XCTAssertEqual(model.endState, .incomplete)
        model.activate(false)
        model.activate(true)
        XCTAssertEqual(model.endState, .incomplete)
        XCTAssertEqual(host.offsets, [0])
    }

    @MainActor
    func testSocketLossDuringDrainKeepsIncompleteTranscriptReadOnly() async {
        let host = ScratchHost()
        let model = await attached(host)
        model.end(row.id)
        await settle { model.endState == .draining }
        host.sockets[0].cancel()
        await settle { model.phase == .ended }
        XCTAssertEqual(model.endState, .incomplete)
        XCTAssertFalse(model.acceptsInput)
        model.resume()
        XCTAssertEqual(host.offsets, [0])
    }

    @MainActor
    func testLeavingBeforeEndReplyDoesNotLoseConfirmedStop() async {
        let host = ScratchHost()
        host.holdEnd = true
        let model = await attached(host)
        model.end(row.id)
        await settle { host.endReply != nil }
        model.activate(false)
        model.activate(true)
        model.end(row.id)
        XCTAssertFalse(model.acceptsInput)
        host.endReply?.resume()
        await settle { model.phase == .ended }
        XCTAssertEqual(model.endState, .incomplete)
        XCTAssertEqual(host.ended, [row.id])
        XCTAssertEqual(host.offsets, [0])
    }

    @MainActor
    func testExitBeforeLostReplyRemainsAuthoritative() async {
        let host = ScratchHost()
        host.holdEnd = true
        let model = await attached(host)
        model.end(row.id)
        await settle { host.endReply != nil }
        host.sockets[0].deliver(frame("exit", 2))
        await settle { model.phase == .ended }
        host.endReply?.resume(throwing: CodeFailure.disconnected)
        await Task.yield()
        XCTAssertEqual(model.phase, .ended)
        XCTAssertNil(model.endState)
        XCTAssertNil(model.actionError)
    }

    @MainActor
    func testUnknownStopSurvivesStreamLossAndAReattachedLiveHello() async {
        let host = ScratchHost()
        host.holdEnd = true
        let model = await attached(host)
        model.end(row.id)
        await settle { host.endReply != nil }
        host.sockets[0].cancel()
        await settle { model.phase == .disconnected }
        host.failOpen = true
        host.endReply?.resume(throwing: CodeFailure.disconnected)
        await settle { model.endState == .uncertain && model.phase == .disconnected }
        host.rows = []
        model.showPicker()
        await settle { model.phase == .choosing }
        XCTAssertTrue(model.shells.isEmpty)
        model.switchTab(row.id)
        await settle { model.phase == .disconnected }
        XCTAssertEqual(model.endState, .uncertain)
        XCTAssertFalse(model.acceptsInput)
        XCTAssertTrue(model.canReconnect)
        host.failOpen = false
        host.rows = [row]
        model.resume()
        await settle { model.phase == .live }
        XCTAssertEqual(model.endState, .uncertain)
        XCTAssertFalse(model.canReconnect)
        XCTAssertFalse(model.acceptsInput)
        model.input("blocked")
        model.end(row.id)
        model.rename(row.id, to: "blocked")
        await Task.yield()
        XCTAssertTrue(host.sockets[1].sent.isEmpty)
        XCTAssertTrue(host.renamed.isEmpty)
        XCTAssertEqual(host.ended, [row.id])
        XCTAssertEqual(host.offsets, [0, 2])
        model.activate(false)
    }

    @MainActor
    func testRefusedEndAndAmbiguousEndAreDifferent() async {
        let host = ScratchHost()
        let model = await attached(host)
        host.refuse = true
        model.end(row.id)
        await settle { !model.updating }
        XCTAssertEqual(model.actionError, .end)
        XCTAssertTrue(model.acceptsInput)
        model.actionError = nil
        host.refuse = false
        host.holdEnd = true
        model.end(row.id)
        await settle { host.endReply != nil }
        host.endReply?.resume(throwing: CodeFailure.disconnected)
        await settle { model.endState == .uncertain }
        XCTAssertNil(model.actionError)
        XCTAssertFalse(model.acceptsInput)
        model.end(row.id)
        XCTAssertEqual(host.ended, [row.id])
        XCTAssertFalse(model.canReconnect)
        var tail = Data()
        model.draw = { tail.append($0) }
        model.resume()
        model.showPicker()
        XCTAssertEqual(model.pendingSwitch, .picker)
        model.pendingSwitch = nil
        XCTAssertFalse(host.sockets[0].cancelled)
        XCTAssertEqual(host.offsets, [0])
        host.sockets[0].deliver(frame("output", 6, Array("tail".utf8)))
        host.sockets[0].deliver(frame("exit", 6))
        await settle { model.phase == .ended }
        XCTAssertEqual(tail, Data("tail".utf8))
        XCTAssertNil(model.endState)
    }

    @MainActor
    func testUncertainTabStaysReadOnlyUntilExplicitDetachAndFreshSelection() async {
        let host = ScratchHost()
        let other = CodeShell(id: "t2", root: folder.folder, title: "Other", exited: false)
        host.rows.append(other)
        let model = await attached(host)
        model.showPicker()
        await settle { model.phase == .choosing }
        model.choose(other)
        await settle { model.acceptsInput }
        host.holdEnd = true
        model.end(other.id)
        await settle { host.endReply != nil }
        host.endReply?.resume(throwing: CodeFailure.disconnected)
        await settle { model.endState == .uncertain }

        model.switchTab(row.id)
        XCTAssertEqual(model.pendingSwitch, .tab(row.id))
        XCTAssertEqual(model.selected?.id, other.id)
        XCTAssertFalse(host.sockets[1].cancelled)
        model.switchTab(row.id, allowOutputLoss: true)
        await settle { model.acceptsInput }
        XCTAssertTrue(host.sockets[1].cancelled)
        XCTAssertNil(model.pendingSwitch)
        XCTAssertEqual(model.selected?.id, row.id)

        model.showPicker()
        await settle { model.phase == .choosing }
        model.choose(other)
        await settle { model.phase == .live }
        XCTAssertEqual(model.endState, .uncertain)
        XCTAssertFalse(model.acceptsInput)
        model.activate(false)
        model.activate(true)
        await settle { model.phase == .live }
        XCTAssertEqual(model.endState, .uncertain)
        XCTAssertFalse(model.acceptsInput)

        model.detach()
        await settle { model.phase == .choosing }
        model.choose(other)
        await settle { model.acceptsInput }
        XCTAssertEqual(model.selected?.id, other.id)
        XCTAssertNil(model.endState)
        XCTAssertEqual(host.ended, [other.id])
        model.activate(false)
    }

    @MainActor
    func testDetachDuringRenameIgnoresLateReplyEvenAfterReselectingSameID() async {
        let host = ScratchHost()
        let model = await attached(host)
        host.holdRename = true
        model.rename(row.id, to: "Late")
        await settle { host.renameReply != nil }
        XCTAssertTrue(model.updating)
        XCTAssertFalse(model.stopping)
        model.detach()
        XCTAssertTrue(host.sockets[0].cancelled)
        XCTAssertNil(model.selected)
        XCTAssertTrue(model.tabs.isEmpty)
        await settle { model.phase == .choosing }
        model.choose(row)
        await settle { model.acceptsInput }
        host.renameReply?.resume()
        await settle { host.renameReturned }
        XCTAssertEqual(model.selected, row)
        XCTAssertEqual(model.tabs, [row])
        XCTAssertNil(model.actionError)
        XCTAssertTrue(host.ended.isEmpty)
        model.activate(false)
    }

    @MainActor
    func testEndCancelledBeforeDispatchNeverReportsRefusalOrReplays() async {
        let host = ScratchHost()
        let model = await attached(host)
        model.end(row.id)
        model.activate(false)
        XCTAssertNil(model.actionError)
        model.activate(true)
        await settle { model.acceptsInput }
        XCTAssertEqual(model.unsentStopID, row.id)
        XCTAssertNil(model.actionError)
        XCTAssertTrue(host.ended.isEmpty)

        model.end(row.id)
        XCTAssertNil(model.unsentStopID)
        host.current = false
        await settle { !model.updating }
        XCTAssertNil(model.actionError)
        XCTAssertNil(model.endState)
        XCTAssertEqual(model.unsentStopID, row.id)
        XCTAssertTrue(host.ended.isEmpty)
        XCTAssertTrue(host.sockets.last?.cancelled == true)
        model.activate(false)
    }

    @MainActor
    func testUnsentStopNoticeIsPerShellAndClearsOnDismissDetachOrExit() async {
        let host = ScratchHost()
        let other = CodeShell(id: "t2", root: folder.folder, title: "Other", exited: false)
        host.rows.append(other)
        let model = await attached(host)
        model.end(row.id)
        model.activate(false, keepEndReader: true)
        model.activate(true)
        await settle { model.acceptsInput }
        model.showPicker()
        XCTAssertNil(model.unsentStopID)
        await settle { model.phase == .choosing }
        model.choose(other)
        await settle { model.acceptsInput }
        XCTAssertNil(model.unsentStopID)
        model.switchTab(row.id)
        await settle { model.acceptsInput }
        XCTAssertEqual(model.unsentStopID, row.id)
        model.dismissUnsentStop(row.id)
        XCTAssertNil(model.unsentStopID)

        model.end(row.id)
        model.activate(false)
        model.activate(true)
        await settle { model.acceptsInput }
        XCTAssertEqual(model.unsentStopID, row.id)
        model.detach()
        await settle { model.phase == .choosing }
        model.choose(row)
        await settle { model.acceptsInput }
        XCTAssertNil(model.unsentStopID)

        model.end(row.id)
        model.activate(false)
        model.activate(true)
        await settle { model.acceptsInput }
        XCTAssertEqual(model.unsentStopID, row.id)
        host.sockets.last?.deliver(frame("exit", 2))
        await settle { model.phase == .ended }
        XCTAssertNil(model.unsentStopID)
        XCTAssertTrue(host.ended.isEmpty)
    }

    @MainActor
    func testForegroundTabChangeRetainsOnlyReadSideThroughUncertainExit() async {
        let host = ScratchHost()
        host.holdEnd = true
        let model = await attached(host)
        let original = host.sockets[0]
        var output = Data()
        model.draw = { output.append($0) }
        model.end(row.id)
        await settle { host.endReply != nil }
        model.activate(false, keepEndReader: true)
        XCTAssertFalse(original.cancelled)
        host.endReply?.resume(throwing: CodeFailure.disconnected)
        await settle { model.endState == .uncertain }
        model.input("hidden")
        model.paste("hidden", bracketed: false)
        model.resize(columns: 41, rows: 19)
        original.deliver(frame("output", 6, Array("tail".utf8)))
        await settle { output == Data("tail".utf8) }
        model.activate(true)
        XCTAssertFalse(original.cancelled)
        XCTAssertEqual(host.offsets, [0])
        XCTAssertFalse(model.acceptsInput)
        model.activate(false, keepEndReader: true)
        original.deliver(frame("exit", 6))
        await settle { model.phase == .ended }
        XCTAssertTrue(original.cancelled)
        XCTAssertTrue(original.sent.isEmpty)
        XCTAssertNil(model.endState)
        XCTAssertEqual(host.ended, [row.id])
    }

    @MainActor
    func testBackgroundOrHostLossClosesAnAlreadyHiddenEndReader() async {
        for hostLost in [true, false] {
            let host = ScratchHost()
            let model = await attached(host)
            model.end(row.id)
            await settle { model.endState == .draining }
            model.activate(false, keepEndReader: true)
            XCTAssertFalse(host.sockets[0].cancelled)
            host.current = !hostLost
            model.activate(false, keepEndReader: hostLost)
            XCTAssertTrue(host.sockets[0].cancelled)
            XCTAssertEqual(model.phase, .ended)
            XCTAssertEqual(model.endState, .incomplete)
        }
    }

    @MainActor
    func testOrdinaryTabSwitchClosesLiveViewerAndTeardownClosesRetainedReader() async {
        let host = ScratchHost()
        var model: CodeSession? = await attached(host)
        model?.activate(false, keepEndReader: true)
        XCTAssertTrue(host.sockets[0].cancelled)
        model?.activate(true)
        await settle { model?.acceptsInput == true }
        model?.end(row.id)
        await settle { model?.endState == .draining }
        model?.activate(false, keepEndReader: true)
        XCTAssertFalse(host.sockets[1].cancelled)
        weak var owner = model
        model = nil
        await settle { owner == nil && host.sockets[1].cancelled }
    }

    @MainActor
    private func attached(_ host: ScratchHost) async -> CodeSession {
        let model = CodeSession(host: host)
        model.activate(true)
        await settle { model.phase == .choosing }
        model.choose(row)
        await settle { model.phase == .live }
        return model
    }

    @MainActor
    func testSearchJoinsSoftWrapsButPreservesHardBreaksAndLastRow() {
        let display = CodeDisplay()
        let terminal = display.view.getTerminal()
        terminal.resize(cols: 12, rows: 4)
        display.view.feed(text: "0123456789ne" + "edle\r\nne\r\nedle")
        let snapshot = CodeSearch(terminal: terminal)
        XCTAssertEqual(snapshot.matches("needle").count, 1)
        XCTAssertEqual(snapshot.matches("ne\nedle").count, 1)
        XCTAssertTrue(snapshot.text.hasSuffix("edle"))
    }
}
