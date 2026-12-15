import XCTest
@testable import Conduit

private let folder = CodeWorkspace(dashboard: UUID(), baseURL: "https://example.invalid/team",
                                   profile: "A & B", folder: "/work/Docs + CLI")!
private let row = CodeShell(id: "t1", root: folder.folder, title: "Terminal", exited: false)

private func frame(_ type: String, _ end: Int, _ output: [UInt8] = [], start: Int = 0,
                   shell: String = row.id) -> Data {
    try! JSONSerialization.data(withJSONObject: [
        "type": type, "start": start, "end": end, "b64": Data(output).base64EncodedString(),
        "terminal": ["id": shell, "root": folder.folder, "title": "Terminal", "exited": false]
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
    var offsets: [Int] = []
    var sockets: [ScratchSocket] = []
    var refuse = false

    func list() async throws -> [CodeShell] {
        if refuse { throw CodeFailure.unavailable }
        return [row]
    }
    func create() async throws -> CodeShell {
        creations += 1
        return row
    }
    func open(id: String, since: Int) async throws -> CodeSocket {
        XCTAssertEqual(id, row.id)
        offsets.append(since)
        let socket = ScratchSocket()
        let text = Array("ok".utf8)
        socket.frames = [frame("hello", 2), frame("output", 2, text)]
        sockets.append(socket)
        return socket
    }
}

final class CodeTerminalTests: XCTestCase {
    func testFolderAndProfileNeverFallBack() throws {
        XCTAssertEqual(try folder.listPath(),
                       "/api/plugins/conduit_push/terminals?conduit_profile=A%20%26%20B&root=%2Fwork%2FDocs%20%2B%20CLI")
        let query = folder.socketQuery(ticket: "test", id: row.id, since: 8)
        XCTAssertEqual(query.map(\.name), ["ticket", "conduit_profile", "id", "since"])
        XCTAssertEqual(query.compactMap(\.value), ["test", "A & B", row.id, "8"])
        XCTAssertFalse(CodeShell(id: "t1", root: "/other", title: "Terminal", exited: false).matches(folder))
        for path in ["", ".", "~/work", "relative", "/a/../b"] {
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
}
