import SwiftUI
import XCTest
@testable import Conduit

private let folder = CodeWorkspace(dashboard: UUID(), baseURL: "https://example.invalid/team",
                                   profile: "A & B", folder: "/work/Docs + CLI")!
private let row = CodeShell(id: "t1", root: folder.folder, title: "Terminal", exited: false)

private func frame(_ type: String, _ end: Int, _ output: [UInt8] = [], start: Int = 0,
                   shell: String = row.id, title: String = row.title, root: String = folder.folder) -> Data {
    try! JSONSerialization.data(withJSONObject: [
        "type": type, "start": start, "end": end, "b64": Data(output).base64EncodedString(),
        "terminal": ["id": shell, "root": root, "title": title, "exited": false]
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
    var holdSend = false
    var sendReply: CheckedContinuation<Void, Error>?
    func send(_ text: String) async throws {
        if holdSend {
            holdSend = false
            try await withCheckedThrowingContinuation { sendReply = $0 }
        }
        sent.append(text)
    }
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
    var workspace = folder
    /// What New Session's answer names, when it isn't `row`.
    var created: CodeShell?
    /// The folder a shell's socket names, when it isn't the row's own.
    var helloRoot: String?
    var shortcutAccount: String?
    var ownsShortcuts = true
    var shortcutDefaults: UserDefaults?
    var current = true
    var connectionIdentity: ObjectIdentifier?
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
    var endGate: CodeEndGate?

    func rename(_ shell: CodeShell, title: String) async throws -> CodeShell {
        if refuse { throw CodeFailure.unavailable }
        renamed.append(title)
        if holdRename { await withCheckedContinuation { renameReply = $0 } }
        renameReturned = true
        return CodeShell(id: shell.id, root: shell.root, title: title, exited: false)
    }

    func end(_ shell: CodeShell) async throws {
        if refuse { throw CodeFailure.unavailable }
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
        if let created { rows.append(created); return created }
        return row
    }
    func open(id: String, since: Int) async throws -> CodeSocket {
        if failOpen { throw CodeFailure.disconnected }
        let shell = try XCTUnwrap(rows.first { $0.id == id })
        offsets.append(since)
        let socket = ScratchSocket()
        let text = Array("ok".utf8)
        socket.frames = [frame("hello", max(2, since), shell: id, title: shell.title,
                               root: helloRoot ?? shell.root), frame("output", 2, text, shell: id)]
        sockets.append(socket)
        return socket
    }
}

final class CodeTerminalTests: XCTestCase {
    func testWorkspaceIdentityUsesExactFolderBytes() throws {
        let composed = "/a/café"
        let decomposed = "/a/cafe\u{301}"
        XCTAssertEqual(composed, decomposed)
        let one = try XCTUnwrap(CodeWorkspace(dashboard: folder.dashboard, baseURL: folder.baseURL,
                                              profile: folder.profile, folder: composed))
        let two = try XCTUnwrap(CodeWorkspace(dashboard: folder.dashboard, baseURL: folder.baseURL,
                                              profile: folder.profile, folder: decomposed))
        XCTAssertNotEqual(one, two)
        XCTAssertEqual(Set([one, two]).count, 2)
        XCTAssertTrue(two.folder.utf8.elementsEqual(decomposed.utf8))
        XCTAssertNotEqual(try one.listPath(), try two.listPath())
    }

    func testTrailingSpaceBelongsToTheWorkspace() throws {
        let spaced = try XCTUnwrap(CodeWorkspace(dashboard: folder.dashboard, baseURL: folder.baseURL,
                                                 profile: folder.profile, folder: folder.folder + " "))
        XCTAssertNotEqual(spaced, folder)
        XCTAssertNotEqual(spaced.shortcutKey, folder.shortcutKey)
        XCTAssertEqual(try spaced.listPath(), try folder.listPath() + "%20")
    }

    @MainActor
    func testChatTerminalRefusesFoldersTheHostWouldTrim() throws {
        let name = "CodeChatFolder-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let app = AppState(defaults: defaults, loadSavedConnection: false)
        let saved = SavedDashboard(id: folder.dashboard, label: "Home", normalizedURL: folder.baseURL,
                                   username: "one")
        app.savedDashboardRegistry = SavedDashboardRegistry(activeDashboardID: saved.id, dashboards: [saved])
        app.activeProfile = folder.profile
        app.activeSessionId = "test-chat"
        app.showLogin = false

        var runtime = app.runtime
        runtime.cwd = folder.folder
        app.setRuntime(runtime)
        XCTAssertEqual(app.codeWorkspace, folder)

        runtime.cwd = folder.folder + " "
        app.setRuntime(runtime)
        XCTAssertEqual(app.chatWorkspaceFolder, folder.folder)
        XCTAssertNil(app.codeWorkspace)
    }

    func testDiscoveryDistinguishesUnavailableFromConnectionFailure() {
        guard case .unavailable = CodeResumeDiscoveryStatus(failure: CodeFailure.unavailable) else {
            return XCTFail("A connected host can decline terminals")
        }
        guard case .disconnected = CodeResumeDiscoveryStatus(failure: URLError(.notConnectedToInternet)) else {
            return XCTFail("A transport failure should remain retryable")
        }
    }

    @MainActor
    func testBotChatOpeningParksTheViewerButPreservesOwnershipAndReplayOffset() async throws {
        let name = "CodeHostScope-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let app = AppState(defaults: defaults, loadSavedConnection: false)
        let saved = SavedDashboard(id: folder.dashboard, label: "Home", normalizedURL: folder.baseURL,
                                   username: "one")
        app.savedDashboardRegistry = SavedDashboardRegistry(activeDashboardID: saved.id, dashboards: [saved])
        app.activeProfile = folder.profile
        app.showLogin = false

        let scope = try XCTUnwrap(app.codeResumeScope)
        let host = ScratchHost()
        let viewer = CodeSession(host: host, resuming: row)
        var bytes = Data()
        viewer.draw = { bytes.append($0) }
        viewer.activate(true)
        await settle { viewer.phase == .live && bytes == Data("ok".utf8) }

        let generation = app.beginExplicitChatViewportTransition()
        app.noteChatScreenOpening(.botChat("Another bot"), generation: generation)
        XCTAssertTrue(app.chatScreenAwaitsAnotherChat)
        XCTAssertNil(app.codeResumeScope)
        XCTAssertEqual(app.codeResumeOwner, scope)
        viewer.activate(false)
        XCTAssertEqual(viewer.selected?.id, row.id)
        XCTAssertTrue(host.sockets.first?.cancelled == true)

        app.finishChatViewportTransition(generation: generation)
        XCTAssertEqual(app.codeResumeScope, scope)
        viewer.activate(true)
        await settle { viewer.phase == .live && host.offsets.count == 2 }
        XCTAssertEqual(host.offsets, [0, 2])
        XCTAssertEqual(bytes, Data("ok".utf8))
        XCTAssertEqual(host.creations, 0)
        viewer.activate(false)

        app.activeProfile = "different"
        XCTAssertNotEqual(app.codeResumeOwner, scope)
        app.activeProfile = folder.profile
        // Another account signs in to the same dashboard.
        app.prepareInteractiveSignIn(dashboardID: saved.id)
        CodeAccounts(defaults: defaults).connected(saved.id, passwordUser: "two")
        XCTAssertNotEqual(app.codeResumeOwner, scope)
        app.showLogin = true
        XCTAssertNil(app.codeResumeOwner)
    }

    func testDiscoveryTargetsOnlyExactRunningHostRowsWithoutChatFolder() throws {
        let scope = CodeResumeScope(dashboard: folder.dashboard, baseURL: folder.baseURL, profile: folder.profile)
        let query = try XCTUnwrap(URLComponents(string: scope.listPath)?.queryItems)
        XCTAssertEqual(query.map(\.name), [DashboardPath.conduitProfileParameter])
        XCTAssertEqual(query.first?.value, folder.profile)
        let remote = CodeShell(id: "t2", root: "/another/project", title: "Claude Code", exited: false)
        let rows = [row, remote,
                    CodeShell(id: "", root: "/other", title: "Empty", exited: false),
                    CodeShell(id: "t3", root: "/closed", title: "Closed", exited: true),
                    CodeShell(id: "t4", root: "../other", title: "Relative", exited: false),
                    CodeShell(id: "t5", root: "/one", title: "Ambiguous", exited: false),
                    CodeShell(id: "t5", root: "/two", title: "Ambiguous", exited: false)]
        let targets = scope.targets(rows)
        XCTAssertEqual(targets.map(\.id), ["t1", "t2"])
        XCTAssertEqual(targets.last?.workspace.folder, "/another/project")
        XCTAssertEqual(targets.last?.workspace.profile, scope.profile)
        XCTAssertEqual(targets.last?.shell.title, "Claude Code")
        let twoEncodings = scope.targets([CodeShell(id: "z", root: "/a/café", title: "A", exited: false)])
        let another = scope.targets([CodeShell(id: "z", root: "/a/cafe\u{301}", title: "A", exited: false)])
        XCTAssertEqual(twoEncodings.count, 1)
        XCTAssertEqual(another.count, 1)
        XCTAssertNotEqual(twoEncodings.first?.workspace, another.first?.workspace)
    }

    func testPickingTheShownResumeShellAgainKeepsItsViewer() throws {
        let scope = CodeResumeScope(dashboard: folder.dashboard, baseURL: folder.baseURL, profile: folder.profile)
        let picked = CodeResumeTarget(scope: scope, workspace: folder, shell: row)
        let sameFolder = scope.targets([row, CodeShell(id: "t2", root: row.root, title: "Other", exited: false)])
        let otherFolder = scope.targets([row, CodeShell(id: "t3", root: "/other", title: "Other", exited: false)])
        XCTAssertTrue(picked.canReuseViewer(for: picked, showing: row.id))
        // An in-page switch to another shell in the same folder keeps the viewer and takes that target.
        XCTAssertTrue(picked.canReuseViewer(for: sameFolder.last!, showing: "t2"))
        // The host renamed the shell: same id and root, a new title, still the shown shell's viewer.
        let retitled = CodeResumeTarget(scope: scope, workspace: folder,
                                        shell: CodeShell(id: row.id, root: row.root, title: "Renamed", exited: false))
        XCTAssertNotEqual(retitled.shell.title, picked.shell.title)
        XCTAssertTrue(picked.canReuseViewer(for: retitled, showing: row.id))
        XCTAssertFalse(picked.canReuseViewer(for: picked, showing: "t2"))
        XCTAssertFalse(picked.canReuseViewer(for: picked, showing: nil))
        XCTAssertFalse(picked.canReuseViewer(for: otherFolder.last!, showing: "t3"))
        XCTAssertFalse(picked.canReuseViewer(for: CodeResumeTarget(
            scope: CodeResumeScope(dashboard: folder.dashboard, baseURL: folder.baseURL,
                                   profile: folder.profile, account: "two"),
            workspace: folder, shell: row), showing: row.id))
    }

    func testTheResumePickerTellsAFencedMomentFromADisconnect() {
        // Owned host and profile, connected: discovery runs.
        XCTAssertEqual(CodeResumePickerAvailability(ownsScope: true, fencedOff: false, connected: true), .ready)
        // The connection fence is up for a moment (a chat is opening) while the same host and profile are
        // still owned: the picker waits it out instead of saying "Disconnected" with a Retry that can't work.
        XCTAssertEqual(CodeResumePickerAvailability(ownsScope: true, fencedOff: true, connected: true), .fenced)
        XCTAssertEqual(CodeResumePickerAvailability(ownsScope: true, fencedOff: true, connected: false), .fenced)
        // No connection, or another dashboard, profile or account took the screen over: disconnected.
        XCTAssertEqual(CodeResumePickerAvailability(ownsScope: true, fencedOff: false, connected: false), .disconnected)
        XCTAssertEqual(CodeResumePickerAvailability(ownsScope: false, fencedOff: false, connected: true), .disconnected)
        XCTAssertEqual(CodeResumePickerAvailability(ownsScope: false, fencedOff: true, connected: true), .disconnected)
    }

    @MainActor
    func testConfirmedEndOutlivesItsPageAndPausesAnotherViewerOfTheShell() async throws {
        let gate = CodeEndGate()
        let host = ScratchHost()
        host.endGate = gate
        let key = CodeEndGate.key(row, host.workspace)
        var first: CodeSession? = await attached(host)
        host.holdEnd = true
        first!.end(row.id)
        await settle { host.endReply != nil }
        XCTAssertTrue(gate.isPending(key))
        XCTAssertFalse(first!.acceptsInput)
        // The page that asked for the End goes away while the host still answers.
        first!.activate(false)
        first = nil
        let second = CodeSession(host: host, resuming: row)
        second.activate(true)
        await settle { second.phase == .live }
        XCTAssertFalse(second.acceptsInput, "another viewer pauses input while the shell's End is out")
        XCTAssertNil(second.actionError)
        XCTAssertEqual(host.creations, 0)
        host.endReply?.resume(throwing: CodeFailure.unavailable)
        await settle { second.actionError == .end }
        XCTAssertFalse(gate.isPending(key))
        XCTAssertTrue(second.acceptsInput)
        XCTAssertEqual(second.selected?.id, row.id)
        XCTAssertEqual(host.creations, 0)
        second.activate(false)
    }

    @MainActor
    func testEndWithAGateKeepsARefusedTabAndClearsAfterSuccess() async throws {
        let gate = CodeEndGate()
        let host = ScratchHost()
        host.endGate = gate
        let key = CodeEndGate.key(row, host.workspace)
        let model = await attached(host)
        host.holdEnd = true
        model.end(row.id)
        await settle { host.endReply != nil }
        XCTAssertTrue(gate.isPending(key))
        XCTAssertTrue(model.ending)
        XCTAssertFalse(model.acceptsInput)
        host.endReply?.resume(throwing: CodeFailure.unavailable)
        await settle { model.actionError == .end }
        XCTAssertFalse(gate.isPending(key))
        XCTAssertFalse(model.ending)
        XCTAssertTrue(model.acceptsInput)
        XCTAssertEqual(model.tabs, [row])
        XCTAssertEqual(model.selected, row)
        host.holdEnd = false
        model.end(row.id)
        await settle { model.phase == .choosing }
        XCTAssertFalse(gate.isPending(key))
        XCTAssertNil(model.selected)
        model.activate(false)
    }

    @MainActor
    func testEndWithAGateRefusedWhileAwayIsShownOnReturn() async throws {
        let gate = CodeEndGate()
        let host = ScratchHost()
        host.endGate = gate
        let key = CodeEndGate.key(row, host.workspace)
        let model = await attached(host)
        host.holdEnd = true
        model.end(row.id)
        await settle { host.endReply != nil }
        model.activate(false)
        host.endReply?.resume(throwing: CodeFailure.unavailable)
        await settle { !gate.isPending(key) }
        XCTAssertNil(model.actionError)
        model.activate(true)
        await settle { model.actionError == .end && model.acceptsInput }
        XCTAssertEqual(model.tabs, [row])
        XCTAssertEqual(model.selected, row)
        model.activate(false)
    }

    @MainActor
    func testStoredRefusalIsShownWhenReturningToAnExitedShell() async throws {
        let gate = CodeEndGate()
        let host = ScratchHost()
        host.endGate = gate
        let key = CodeEndGate.key(row, host.workspace)
        let model = await attached(host)
        host.sockets.last?.deliver(frame("exit", 2))
        await settle { model.phase == .ended }
        model.activate(false)
        XCTAssertTrue(gate.begin(key))
        gate.finish(key, refused: true)
        model.activate(true)
        await settle { model.actionError == .end }
        XCTAssertEqual(model.phase, .ended)
        XCTAssertEqual(model.selected, row)
        XCTAssertFalse(gate.takeRefusal(key))
        model.activate(false)
    }

    @MainActor
    func testAdoptedEndPauseDropsQueuedInputInSiblingViewer() async throws {
        let gate = CodeEndGate()
        let host = ScratchHost()
        host.endGate = gate
        let one = await attached(host)
        let two = await attached(host)
        let socket = try XCTUnwrap(host.sockets.last)
        socket.holdSend = true
        two.input("before")
        await settle { socket.sendReply != nil }
        two.input("queued")
        host.holdEnd = true
        one.end(row.id)
        await settle { host.endReply != nil }
        XCTAssertFalse(two.acceptsInput)
        socket.sendReply?.resume(returning: ())
        await settle { socket.sent.count == 1 }
        XCTAssertEqual(socket.sent.filter { $0.contains("\"type\":\"input\"") }.count, 1)
        XCTAssertFalse(socket.sent.contains { $0.contains("queued") })
        host.endReply?.resume()
        await settle { one.phase == .choosing }
        one.activate(false)
        two.activate(false)
    }

    @MainActor
    func testStoredRefusalIsShownWhenSwitchingBackToAnExitedTab() async throws {
        let gate = CodeEndGate()
        let host = ScratchHost()
        host.endGate = gate
        let model = await attached(host)
        host.sockets.last?.deliver(frame("exit", 2))
        await settle { model.phase == .ended }
        let other = CodeShell(id: "t2", root: folder.folder, title: "Other", exited: false)
        host.rows.append(other)
        model.showPicker()
        await settle { model.phase == .choosing }
        model.choose(other)
        await settle { model.phase == .live }
        let key = CodeEndGate.key(row, host.workspace)
        XCTAssertTrue(gate.begin(key))
        gate.finish(key, refused: true)
        model.switchTab(row.id)
        await settle { model.actionError == .end }
        XCTAssertEqual(model.phase, .ended)
        XCTAssertEqual(model.selected, row)
        XCTAssertFalse(gate.takeRefusal(key))
        model.activate(false)
    }

    @MainActor
    func testGateKeyNamesTheDashboardAndATornDownSessionDropsItsWatcher() async throws {
        let gate = CodeEndGate()
        let host = ScratchHost()
        host.endGate = gate
        let other = try XCTUnwrap(CodeWorkspace(dashboard: UUID(), baseURL: folder.baseURL,
                                                profile: folder.profile, folder: folder.folder))
        let otherProfile = try XCTUnwrap(CodeWorkspace(dashboard: folder.dashboard, baseURL: folder.baseURL,
                                                       profile: "other", folder: folder.folder))
        XCTAssertNotEqual(CodeEndGate.key(row, folder), CodeEndGate.key(row, other))
        XCTAssertNotEqual(CodeEndGate.key(row, folder), CodeEndGate.key(row, otherProfile))
        var model: CodeSession? = await attached(host)
        XCTAssertEqual(gate.watcherCount, 1)
        model?.activate(false)
        model = nil
        XCTAssertEqual(gate.watcherCount, 0)
    }

    @MainActor
    func testResumeFromSecondClientOpensSameShellAndReplaysWithoutCreating() async throws {
        let host = ScratchHost()
        let first = await attached(host)
        let handset = CodeSession(host: host, resuming: row)
        var output = Data()
        handset.draw = { output.append($0) }
        handset.activate(true)
        await settle { handset.phase == .live && output == Data("ok".utf8) }
        XCTAssertEqual(handset.selected?.id, first.selected?.id)
        XCTAssertEqual(handset.selected?.root, first.selected?.root)
        XCTAssertEqual(host.offsets, [0, 0])
        XCTAssertEqual(host.creations, 0)
        XCTAssertTrue(host.ended.isEmpty)
        handset.activate(false)
        first.activate(false)
    }

    @MainActor
    func testStaleResumeDoesNotCreateOrSwitchToAnotherShell() async {
        let host = ScratchHost()
        host.rows = []
        host.failOpen = true
        let handset = CodeSession(host: host, resuming: row)
        handset.activate(true)
        await settle { handset.phase == .disconnected }
        XCTAssertEqual(handset.selected?.id, row.id)
        XCTAssertTrue(host.sockets.isEmpty)
        XCTAssertEqual(host.creations, 0)
        handset.activate(false)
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
        for path in ["", ".", "~/work", "relative", "/a/../b"] {
            XCTAssertNil(CodeWorkspace(dashboard: UUID(), baseURL: "https://example.invalid", profile: "dev", folder: path))
        }
    }

    func testReconnectUsesBytesAndIgnoresOverlappingReplay() throws {
        var cursor = CodeCursor()
        func take(_ data: Data) throws -> Data? {
            try cursor.consume(JSONDecoder().decode(CodeFrame.self, from: data), shell: row)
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
    func testTerminalHistoryStaysPutWhileOutputArrives() throws {
        let session = CodeSession(host: ScratchHost())
        let display = CodeDisplay()
        display.bind(session)
        let view = display.view
        func append(_ lines: Range<Int>) throws {
            let output = lines.map { "tool output \($0)\r\n" }.joined()
            let draw = try XCTUnwrap(session.draw)
            draw(Data(output.utf8))
        }

        try append(0..<120)
        let initialTail = view.contentOffset.y
        XCTAssertGreaterThan(initialTail, view.bounds.height)

        // UIKit touch scrolling changes the view's pixel offset independently
        // of SwiftTerm's logical terminal buffer position.
        let reading = initialTail - view.bounds.height
        view.setContentOffset(CGPoint(x: 0, y: reading), animated: false)
        XCTAssertEqual(view.contentOffset.y, reading, accuracy: 1)
        try append(120..<129)
        XCTAssertEqual(view.contentOffset.y, reading, accuracy: 1)

        let latest = max(0, view.contentSize.height - view.bounds.height)
        view.setContentOffset(CGPoint(x: 0, y: latest), animated: false)
        try append(129..<140)
        XCTAssertGreaterThan(view.contentOffset.y, latest)
        XCTAssertGreaterThanOrEqual(view.contentOffset.y + 1, view.contentSize.height - view.bounds.height)
        view.setContentOffset(CGPoint(x: 0, y: 90), animated: false)
        view.jumpToLatestOutput()
        XCTAssertEqual(view.contentOffset.y, view.contentSize.height - view.bounds.height, accuracy: 1)
    }

    @MainActor
    func testAlternateScreenDoesNotInheritScrolledNormalViewport() throws {
        let session = CodeSession(host: ScratchHost())
        let display = CodeDisplay()
        display.bind(session)
        let view = display.view
        let draw = try XCTUnwrap(session.draw)
        draw(Data(String(repeating: "tool output\r\n", count: 100).utf8))
        view.setContentOffset(CGPoint(x: 0, y: 80), animated: false)
        XCTAssertEqual(view.contentOffset.y, 80, accuracy: 1)
        draw(Data("\u{1b}[?1049h\u{1b}[Hfull-screen tool".utf8))
        XCTAssertTrue(view.getTerminal().isCurrentBufferAlternate)
        XCTAssertEqual(view.contentOffset.y, 0, accuracy: 1)
        draw(Data("\u{1b}[?1049l".utf8))
        XCTAssertFalse(view.getTerminal().isCurrentBufferAlternate)
        XCTAssertGreaterThan(view.contentOffset.y, view.bounds.height)
    }

    @MainActor
    func testAlternateScreenRoundTripInOneChunkRestoresLatestNormalOutput() {
        let view = CodeTerminalView.fresh(frame: CGRect(x: 0, y: 0, width: 360, height: 440))
        defer { view.retire() }
        view.feedOutput(Data(String(repeating: "history\r\n", count: 120).utf8))
        let originalTail = view.contentOffset.y
        XCTAssertGreaterThan(originalTail, view.bounds.height)
        view.setContentOffset(CGPoint(x: 0, y: 80), animated: false)
        view.feedOutput(Data("\u{1b}[?1049h\u{1b}[Hfull-screen\u{1b}[?1049l".utf8))
        XCTAssertFalse(view.getTerminal().isCurrentBufferAlternate)
        XCTAssertEqual(view.contentOffset.y, originalTail, accuracy: 1)
    }

    @MainActor
    func testFullScrollbackKeepsVisibleRetainedRows() throws {
        let view = CodeTerminalView.fresh(frame: CGRect(x: 0, y: 0, width: 360, height: 440))
        defer { view.retire() }
        let terminal = view.getTerminal()
        terminal.changeHistorySize(40)
        let pitch = view.getOptimalFrameSize().height / CGFloat(terminal.rows)
        func append(_ lines: Range<Int>) {
            view.feedOutput(Data(lines.map { "line \($0)\r\n" }.joined().utf8))
        }
        append(0..<(40 + terminal.rows - 1))
        XCTAssertNotNil(terminal.getScrollInvariantLine(row: 0))
        let readingRow = 25
        let fraction = pitch / 3
        let visible = try XCTUnwrap(terminal.getScrollInvariantLine(row: readingRow)).translateToString(trimRight: true)
        XCTAssertEqual(visible, "line 25")
        view.setContentOffset(CGPoint(x: 0, y: CGFloat(readingRow) * pitch + fraction), animated: false)
        append((40 + terminal.rows - 1)..<(40 + terminal.rows + 3))
        XCTAssertNil(terminal.getScrollInvariantLine(row: 3))
        XCTAssertNotNil(terminal.getScrollInvariantLine(row: 4))
        XCTAssertEqual(terminal.getScrollInvariantLine(row: readingRow)?.translateToString(trimRight: true), visible)
        XCTAssertEqual(view.contentOffset.y, CGFloat(readingRow - 4) * pitch + fraction, accuracy: 1)
    }

    @MainActor
    func testTemporarySurfaceCannotTakeTheVisibleTerminal() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let terminal = CodeTerminalView.fresh(frame: CGRect(x: 0, y: 0, width: 360, height: 440))
        defer { terminal.retire() }
        terminal.feedOutput(Data("retained\r\n".utf8))

        func mount(acceptsInput: Bool) -> UIWindow {
            let window = UIWindow(windowScene: scene)
            window.frame = terminal.bounds
            window.rootViewController = UIHostingController(rootView:
                CodeTerminalSurface(view: terminal, acceptsInput: acceptsInput, pointSize: 13))
            window.isHidden = false
            window.layoutIfNeeded()
            window.rootViewController?.view.layoutIfNeeded()
            return window
        }

        let original = mount(acceptsInput: true)
        defer { original.isHidden = true }
        XCTAssertTrue(terminal.window === original)
        XCTAssertTrue(terminal.acceptsInput)

        // During an app switch SwiftUI can mount another copy before the
        // first leaves its window. Both refer to the same tab's buffer.
        let temporary = mount(acceptsInput: false)
        XCTAssertTrue(terminal.window === original)
        XCTAssertTrue(terminal.acceptsInput)
        temporary.isHidden = true
        temporary.rootViewController = nil
        XCTAssertTrue(terminal.window === original)

        // A later real mount must still get that buffer once the first is gone.
        original.rootViewController = nil
        XCTAssertNil(terminal.window)
        let next = mount(acceptsInput: false)
        defer { next.isHidden = true }
        XCTAssertTrue(terminal.window === next)
        XCTAssertFalse(terminal.acceptsInput)
        XCTAssertTrue(CodeSearch(terminal: terminal.getTerminal()).text.contains("retained"))
    }

    @MainActor
    func testAWaitingSurfaceTakesTheTerminalOnceTheFirstIsGone() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let terminal = CodeTerminalView.fresh(frame: CGRect(x: 0, y: 0, width: 360, height: 440))
        defer { terminal.retire() }
        func mount(acceptsInput: Bool) -> (UIWindow, CodeTerminalSurface.Mount) {
            let window = UIWindow(windowScene: scene)
            window.frame = terminal.bounds
            window.isHidden = false
            let mount = CodeTerminalSurface.Mount(frame: window.bounds)
            mount.terminal = terminal
            mount.pointSize = 13
            mount.acceptsInput = acceptsInput
            window.addSubview(mount)
            return (window, mount)
        }
        let (original, first) = mount(acceptsInput: false)
        let (replacement, second) = mount(acceptsInput: true)
        defer { original.isHidden = true; replacement.isHidden = true }
        XCTAssertTrue(terminal.superview === first)

        // Nothing else asks the replacement to look again.
        first.removeFromSuperview()
        for _ in 0..<100 where terminal.superview !== second { await Task.yield() }
        XCTAssertTrue(terminal.superview === second)
        XCTAssertTrue(terminal.window === replacement)
        XCTAssertTrue(terminal.acceptsInput)
    }

    @MainActor
    func testForegroundReopensAtLastDrawnByteInSameTerminal() async throws {
        let host = ScratchHost()
        let session = CodeSession(host: host)
        let display = CodeDisplay()
        display.bind(session)
        session.activate(true)
        await settle { session.phase == .choosing }
        session.choose(row)
        await settle { session.phase == .live }
        let view = display.view
        let bytes = Array("\r\nexisting output".utf8)
        let previousEnd = 2 + bytes.count
        let first = try XCTUnwrap(host.sockets.first)
        first.deliver(frame("output", previousEnd, bytes, start: 2))
        await settle { CodeSearch(terminal: view.getTerminal()).text.contains("existing output") }

        session.activate(false)
        XCTAssertTrue(first.cancelled)
        XCTAssertTrue(display.view === view)
        session.activate(true)
        await settle { session.phase == .live && host.sockets.count == 2 }
        XCTAssertEqual(host.offsets, [0, previousEnd])
        let next = Array("\r\nmissed output".utf8)
        host.sockets[1].deliver(frame("output", previousEnd + next.count, next, start: previousEnd))
        await settle { CodeSearch(terminal: view.getTerminal()).text.contains("missed output") }
        let snapshot = CodeSearch(terminal: view.getTerminal()).text
        XCTAssertTrue(snapshot.contains("existing output"))
        XCTAssertTrue(display.view === view)
        XCTAssertEqual(host.creations, 0)
        XCTAssertTrue(host.ended.isEmpty)
        session.activate(false)
    }

    @MainActor
    func testResumedPageReattachesAtLastDrawnByteAfterTheHostConnectsAndReturns() async throws {
        let host = ScratchHost()
        host.current = false
        let session = CodeSession(host: host, resuming: row)
        let display = CodeDisplay()
        display.bind(session)
        // The page holds off while the host isn't ready, then attaches the picked shell.
        XCTAssertTrue(host.offsets.isEmpty)
        host.current = true
        session.activate(true)
        await settle { session.phase == .live }
        XCTAssertEqual(session.selected?.id, row.id)
        let view = display.view
        let bytes = Array("\r\nresumed output".utf8)
        let previousEnd = 2 + bytes.count
        let first = try XCTUnwrap(host.sockets.first)
        first.deliver(frame("output", previousEnd, bytes, start: 2))
        await settle { CodeSearch(terminal: view.getTerminal()).text.contains("resumed output") }

        // A dropped connection stops the reader; its return reattaches the same
        // shell at the last drawn byte in the retained viewer.
        host.current = false
        session.activate(false)
        XCTAssertTrue(first.cancelled)
        XCTAssertTrue(display.view === view)
        host.current = true
        session.activate(true)
        await settle { session.phase == .live && host.sockets.count == 2 }
        XCTAssertEqual(host.offsets, [0, previousEnd])
        XCTAssertEqual(session.selected?.id, row.id)
        XCTAssertEqual(host.creations, 0)
        XCTAssertTrue(host.ended.isEmpty)
        let next = Array("\r\nmissed output".utf8)
        host.sockets[1].deliver(frame("output", previousEnd + next.count, next, start: previousEnd))
        await settle { CodeSearch(terminal: view.getTerminal()).text.contains("missed output") }
        XCTAssertTrue(CodeSearch(terminal: view.getTerminal()).text.contains("resumed output"))
        XCTAssertTrue(display.view === view)
        session.activate(false)
    }

    @MainActor
    func testPageWaitsForReadinessAndReattachesOnLiveBridgeReplacement() async throws {
        let host = ScratchHost()
        host.current = false
        let session = CodeSession(host: host, resuming: row)
        let display = CodeDisplay()
        display.bind(session)
        defer { session.activate(false) }
        let bridges = [NSObject(), NSObject()]
        var watch = CodePageWatch(host: host, eligible: true)
        XCTAssertFalse(watch.watching)
        var edges: [Bool] = []
        func refresh() {
            let next = CodePageWatch(host: host, eligible: true)
            next.transition(from: watch) { visible in
                edges.append(visible)
                session.activate(visible)
            }
            watch = next
        }
        host.current = true
        host.connectionIdentity = ObjectIdentifier(bridges[0])
        refresh()
        await settle { session.phase == .live }
        let first = try XCTUnwrap(host.sockets.first)
        let bytes = Array("\r\nbridge output".utf8)
        let end = 2 + bytes.count
        first.deliver(frame("output", end, bytes, start: 2))
        await settle { CodeSearch(terminal: display.view.getTerminal()).text.contains("bridge output") }
        refresh()
        XCTAssertEqual(edges, [true])
        host.connectionIdentity = ObjectIdentifier(bridges[1])
        refresh()
        XCTAssertTrue(first.cancelled)
        await settle { host.offsets.count == 2 && session.phase == .live }
        XCTAssertEqual(edges, [true, false, true])
        XCTAssertEqual(host.offsets, [0, end])
        XCTAssertEqual(session.selected?.id, row.id)
        XCTAssertEqual(host.creations, 0)
        XCTAssertTrue(host.ended.isEmpty)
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

    @MainActor
    func testPagingScrollsLocalScrollbackWithoutSendingInput() async throws {
        let host = ScratchHost()
        let model = await attached(host)
        let display = CodeDisplay()
        display.bind(model)
        let draw = try XCTUnwrap(model.draw)
        draw(Data(String(repeating: "line\r\n", count: 120).utf8))
        let view = display.view
        let latest = max(0, view.contentSize.height - view.bounds.height)
        XCTAssertGreaterThan(latest, view.bounds.height)
        let page = view.bounds.height

        view.setContentOffset(CGPoint(x: 0, y: latest), animated: false)
        display.page(up: true)
        XCTAssertEqual(view.contentOffset.y, latest - page, accuracy: 1)
        display.page(up: false)
        XCTAssertEqual(view.contentOffset.y, latest, accuracy: 1)

        // Paging stops at the first and last screenful of scrollback.
        view.setContentOffset(CGPoint(x: 0, y: 0), animated: false)
        display.page(up: true)
        XCTAssertEqual(view.contentOffset.y, 0, accuracy: 1)
        view.setContentOffset(CGPoint(x: 0, y: latest), animated: false)
        display.page(up: false)
        XCTAssertEqual(view.contentOffset.y, latest, accuracy: 1)

        await Task.yield()
        XCTAssertFalse(host.sockets.flatMap(\.sent).contains { $0.contains("\"type\":\"input\"") })
        model.activate(false)
    }

    @MainActor
    func testPagingSendsKeysOnlyToALiveAlternateScreen() async throws {
        let host = ScratchHost()
        let model = await attached(host)
        let display = CodeDisplay()
        display.bind(model)
        let view = display.view
        let socket = try XCTUnwrap(host.sockets.first)
        view.acceptsInput = true
        let draw = try XCTUnwrap(model.draw)
        draw(Data(String(repeating: "output\r\n", count: 120).utf8))
        draw(Data("\u{1b}[?1049h\u{1b}[Hfull-screen".utf8))
        XCTAssertTrue(view.getTerminal().isCurrentBufferAlternate)

        display.page(up: true)
        display.page(up: false)
        await settle { socket.sent.filter { $0.contains("\"type\":\"input\"") }.count == 2 }
        let keys = try socket.sent
            .map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
            .filter { $0["type"] as? String == "input" }
            .compactMap { $0["data"] as? String }
        XCTAssertEqual(keys, ["\u{1b}[5~", "\u{1b}[6~"])

        // A dropped connection gets no Page Up or Page Down either.
        socket.cancel()
        await settle { model.phase == .disconnected }
        display.page(up: true)
        display.page(up: false)
        await Task.yield()
        XCTAssertEqual(socket.sent.filter { $0.contains("\"type\":\"input\"") }.count, 2)

        // Reconnecting and then ending the shell stops the keys too, while
        // its normal scrollback still pages locally.
        model.resume()
        await settle { model.phase == .live && host.sockets.count == 2 }
        let resumed = try XCTUnwrap(host.sockets.last)
        resumed.deliver(frame("exit", 2))
        await settle { model.phase == .ended }
        display.page(up: true)
        await Task.yield()
        XCTAssertEqual(resumed.sent.filter { $0.contains("\"type\":\"input\"") }.count, 0)

        draw(Data("\u{1b}[?1049l".utf8))
        XCTAssertFalse(view.getTerminal().isCurrentBufferAlternate)
        let latest = max(0, view.contentSize.height - view.bounds.height)
        XCTAssertGreaterThan(latest, view.bounds.height)
        view.setContentOffset(CGPoint(x: 0, y: latest), animated: false)
        display.page(up: true)
        XCTAssertEqual(view.contentOffset.y, latest - view.bounds.height, accuracy: 1)
        XCTAssertEqual(resumed.sent.filter { $0.contains("\"type\":\"input\"") }.count, 0)
        model.activate(false)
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
    func testCodeTabReturnKeepsOnlyTheLiveTerminalsFocus() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let host = ScratchHost()
        let session = CodeSession(host: host)
        let display = CodeDisplay()
        display.bind(session)
        session.activate(true)
        await settle { session.phase == .choosing }
        session.choose(row)
        await settle { session.phase == .live }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        let terminal = display.view
        window.rootViewController?.view.addSubview(terminal)
        window.makeKeyAndVisible()
        defer { window.isHidden = true; session.activate(false) }

        func leaveTab(focused: Bool) {
            terminal.acceptsInput = true
            if focused { XCTAssertTrue(terminal.becomeFirstResponder()) }
            terminal.acceptsInput = false
            terminal.acceptsInput = false // A second view update must not erase the edge.
            XCTAssertFalse(terminal.isFirstResponder)
            display.rememberTabFocus()
        }

        leaveTab(focused: true)
        terminal.acceptsInput = true
        XCTAssertTrue(display.takePausedFocus())
        XCTAssertFalse(display.takePausedFocus())
        leaveTab(focused: false)
        XCTAssertFalse(display.takePausedFocus(), "An explicit hide stays hidden")
        leaveTab(focused: true)
        host.current = false
        XCTAssertFalse(display.takePausedFocus(), "A stale owner cannot restore focus")
        host.current = true
        XCTAssertFalse(display.takePausedFocus())
        leaveTab(focused: true)
        let other = ScratchHost()
        other.shortcutAccount = "other"
        let replacement = CodeSession(host: other)
        display.bind(replacement)
        display.bind(session)
        XCTAssertFalse(display.takePausedFocus(), "A replacement session cannot inherit the pending focus")
        leaveTab(focused: true)
        session.showPicker()
        XCTAssertFalse(display.takePausedFocus(), "Never transfer focus to another terminal")
    }

    @MainActor
    func testKeyboardReturnRemembersOnlyTheFocusedTerminalOnce() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let host = ScratchHost()
        let session = CodeSession(host: host)
        let display = CodeDisplay()
        display.bind(session)
        session.activate(true)
        await settle { session.phase == .choosing }
        session.choose(row)
        await settle { session.phase == .live }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        let terminal = display.view
        window.rootViewController?.view.addSubview(terminal)
        window.makeKeyAndVisible()
        defer { window.isHidden = true; session.activate(false) }
        terminal.acceptsInput = true

        XCTAssertTrue(terminal.becomeFirstResponder())
        display.rememberFocus(in: scene, typing: true)
        terminal.acceptsInput = false
        XCTAssertFalse(terminal.isFirstResponder)
        XCTAssertTrue(display.takePausedFocus())
        XCTAssertFalse(display.takePausedFocus())

        terminal.acceptsInput = true
        display.rememberFocus(in: scene, typing: true)
        XCTAssertFalse(display.takePausedFocus(), "A deliberate hide must stick")
        XCTAssertTrue(terminal.becomeFirstResponder())
        display.rememberFocus(in: scene, typing: false)
        XCTAssertFalse(display.takePausedFocus())
        display.rememberFocus(in: scene, typing: true)
        session.showPicker()
        XCTAssertFalse(display.takePausedFocus(), "Leaving the selected shell discards its focus")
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
        // SwiftTerm posts a UIKit scroller resize for the font change.
        // Complete that before simulating a user dragging the settled view.
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { done.resume() }
        }
        first.feed(text: String(repeating: "first terminal\r\n", count: 100))
        first.setContentOffset(CGPoint(x: 0, y: 100), animated: false)
        XCTAssertEqual(first.contentOffset.y, 100, accuracy: 1)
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
        XCTAssertEqual(display.view.contentOffset.y, 0, accuracy: 1)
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
        XCTAssertEqual(first.contentOffset.y, 100, accuracy: 1)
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
        await settle { model.phase == .choosing }
        XCTAssertEqual(host.ended, [row.id])
        XCTAssertTrue(host.sockets[0].cancelled)
        XCTAssertNil(model.selected)
        XCTAssertTrue(model.tabs.isEmpty)
        XCTAssertEqual(host.offsets, [0])
        model.activate(false)
    }

    @MainActor
    func testEndBlocksInputAndARefusalKeepsTheTab() async throws {
        let host = ScratchHost()
        let model = await attached(host)
        let socket = try XCTUnwrap(host.sockets.first)
        host.holdEnd = true
        model.end(row.id)
        await settle { host.endReply != nil }
        XCTAssertTrue(model.ending)
        XCTAssertFalse(model.acceptsInput)
        model.input("blocked")
        model.detach()
        model.showPicker()
        XCTAssertEqual(model.selected, row)
        host.endReply?.resume(throwing: CodeFailure.unavailable)
        await settle { !model.ending }
        XCTAssertEqual(model.actionError, .end)
        XCTAssertEqual(model.tabs, [row])
        XCTAssertTrue(model.acceptsInput)
        XCTAssertFalse(socket.cancelled)
        model.input("after")
        await settle { socket.sent.contains { $0.contains("after") } }
        XCTAssertFalse(socket.sent.contains { $0.contains("blocked") })
        XCTAssertEqual(host.ended, [row.id])
        model.activate(false)
    }

    @MainActor
    func testRefusedEndAfterLeavingCodeReattaches() async {
        let host = ScratchHost()
        let model = await attached(host)
        host.holdEnd = true
        model.end(row.id)
        await settle { host.endReply != nil }
        model.activate(false)
        model.activate(true)
        XCTAssertEqual(host.sockets.count, 1)
        host.endReply?.resume(throwing: CodeFailure.unavailable)
        await settle { model.acceptsInput }
        XCTAssertEqual(model.actionError, .end)
        XCTAssertEqual(host.sockets.count, 2)
        XCTAssertEqual(host.offsets, [0, 2])
        XCTAssertEqual(host.ended, [row.id])
        model.activate(false)
    }

    @MainActor
    func testEndRefusedWhileAwaySaysSoOnReturn() async {
        let host = ScratchHost()
        let model = await attached(host)
        host.holdEnd = true
        model.end(row.id)
        await settle { host.endReply != nil }
        model.activate(false)
        host.endReply?.resume(throwing: CodeFailure.unavailable)
        await settle { !model.ending }
        XCTAssertNil(model.actionError)
        model.activate(true)
        XCTAssertEqual(model.actionError, .end)
        await settle { model.acceptsInput }
        XCTAssertEqual(model.tabs, [row])
        XCTAssertEqual(host.ended, [row.id])
        model.activate(false)
    }

    @MainActor
    func testRenameReplyAfterHostChangeClearsRenaming() async {
        let host = ScratchHost()
        let model = await attached(host)
        host.holdRename = true
        model.rename(row.id, to: "Late")
        await settle { host.renameReply != nil }
        host.current = false
        host.renameReply?.resume()
        await settle { host.renameReturned && !model.renaming }
        XCTAssertEqual(model.selected?.title, row.title)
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

extension CodeTerminalTests {
    @MainActor
    func testShortcutsSurviveRestartAndReconcileOnlySuccessfulLists() async throws {
        let suite = "CodeSessions." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = ScratchHost()
        let first = CodeSession(host: host, defaults: defaults)
        first.activate(true)
        await settle { first.phase == .choosing }
        first.choose(row)
        await settle { first.phase == .live }
        first.togglePin(row)
        first.detach()
        await settle { first.phase == .choosing }
        XCTAssertTrue(first.tabs.isEmpty)
        first.activate(false)
        let next = CodeSession(host: host, defaults: defaults)
        next.activate(true)
        await settle { next.phase == .choosing }
        XCTAssertTrue(next.pinned(row))
        XCTAssertEqual(next.recentShells, [row])
        XCTAssertEqual(host.sockets.count, 1)
        next.choose(row)
        await settle { next.phase == .live }
        next.toggleHidden(row)
        await settle { next.phase == .choosing }
        XCTAssertTrue(next.tabs.isEmpty)
        XCTAssertTrue(next.recentShells.isEmpty)
        next.choose(row)
        XCTAssertNil(next.selected)
        next.activate(false)
        let restored = CodeSession(host: host, defaults: defaults)
        restored.activate(true)
        await settle { restored.phase == .choosing }
        XCTAssertTrue(restored.hidden(row))
        restored.toggleHidden(row)
        XCTAssertEqual(restored.recentShells, [row])
        restored.forget(row)
        XCTAssertFalse(restored.pinned(row))
        XCTAssertTrue(restored.recentShells.isEmpty)
        XCTAssertNil(defaults.data(forKey: folder.shortcutKey))
        restored.togglePin(row)
        restored.activate(false)
        host.refuse = true
        restored.activate(true)
        await settle { restored.phase == .unavailable }
        XCTAssertTrue(restored.pinned(row))
        host.refuse = false
        host.rows = []
        restored.resume()
        await settle { restored.phase == .choosing }
        XCTAssertFalse(restored.pinned(row))
        restored.choose(row)
        XCTAssertNil(restored.selected)
        XCTAssertEqual(host.creations, 0)
        XCTAssertTrue(host.ended.isEmpty)
        XCTAssertTrue(host.sockets.allSatisfy { $0.sent.isEmpty })
        restored.activate(false)
    }

    @MainActor
    func testResumedPageAndChatReloadSharedPinsWithoutCrossingAccounts() async throws {
        let suite = "CodeResume." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = ScratchHost()
        host.shortcutAccount = "one"
        let chat = CodeSession(host: host, defaults: defaults)
        chat.activate(true)
        await settle { chat.phase == .choosing }
        chat.activate(false)
        let resumed = CodeSession(host: host, resuming: row, defaults: defaults)
        resumed.activate(true)
        await settle { resumed.phase == .live }
        resumed.togglePin(row)
        resumed.activate(false)
        chat.activate(true)
        await settle { chat.phase == .choosing }
        XCTAssertTrue(chat.pinned(row))
        XCTAssertEqual(chat.recentShells, [row])
        let other = ScratchHost()
        other.shortcutAccount = "two"
        let foreign = CodeSession(host: other, defaults: defaults)
        foreign.activate(true)
        await settle { foreign.phase == .choosing }
        XCTAssertFalse(foreign.pinned(row))
        XCTAssertTrue(foreign.recentShells.isEmpty)
        XCTAssertNotEqual(CodeCommandStore(dashboard: folder.dashboard, scope: host.shortcutScope).file,
                          CodeCommandStore(dashboard: folder.dashboard, scope: other.shortcutScope).file)
        XCTAssertEqual(host.creations, 0)
        chat.activate(false)
        foreign.activate(false)
    }

    func testShortcutScopeAndProtectedCommandRoundTrip() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let rowDashboard = UUID()
        func workspace(_ profile: String, _ folder: String) throws -> CodeWorkspace {
            try XCTUnwrap(CodeWorkspace(dashboard: rowDashboard, baseURL: "https://example.invalid",
                                         profile: profile, folder: folder))
        }
        let a = try workspace("one", "/café")
        let b = try workspace("one", "/cafe\u{301}")
        let c = try workspace("two", "/café")
        XCTAssertEqual(Set([a, b, c]).count, 3)
        XCTAssertEqual(Set([a.shortcutKey, b.shortcutKey, c.shortcutKey]).count, 3)
        let store = CodeCommandStore(workspace: a, directory: directory)
        var custom = CodeCommand(name: "Status", text: "git status")
        try store.save([custom])
        XCTAssertEqual(try CodeCommandStore(workspace: a, directory: directory).read(), [custom])
        XCTAssertTrue(try CodeCommandStore(workspace: b, directory: directory).read().isEmpty)
        XCTAssertTrue(try CodeCommandStore(workspace: c, directory: directory).read().isEmpty)
        custom.text = "git status --short"
        try store.save([custom])
        XCTAssertEqual(try store.read(), [custom])
        try store.save([])
        XCTAssertTrue(try store.read().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.file.path))
        // Removing the dashboard takes its commands, and only its own.
        try store.save([custom])
        let elsewhere = try XCTUnwrap(CodeWorkspace(dashboard: UUID(), baseURL: "https://example.invalid",
                                                    profile: "one", folder: "/café"))
        let kept = CodeCommandStore(workspace: elsewhere, directory: directory)
        try kept.save([custom])
        CodeCommandStore.forget(rowDashboard, in: directory)
        XCTAssertTrue(try store.read().isEmpty)
        XCTAssertEqual(try kept.read(), [custom])
    }

    @MainActor
    func testCommandInsertIsSingleLineExplicitAndBoundToLiveConnection() async throws {
        let host = ScratchHost()
        let model = await attached(host)
        let target = try XCTUnwrap(model.insertionTarget)
        for invalid in ["", "\n", "ls\r", "foo\u{2028}bar", "ls\u{1b}", "\t", "a\u{0}b"] {
            let command = CodeCommand(name: "Invalid", text: invalid)
            XCTAssertFalse(command.valid)
            model.insert(command, target: target, bracketed: false)
        }
        for command in CodeCommand.presets { model.insert(command, target: target, bracketed: false) }
        let socket = try XCTUnwrap(host.sockets.first)
        await settle { socket.sent.count == CodeCommand.presets.count }
        let sent = try socket.sent.map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: String])["data"] }
        XCTAssertEqual(sent.compactMap { $0 }, ["claude --resume", "claude --continue", "tmux ls", "tmux attach", "tmux attach -t ", "tmux new-session -A -s "])
        model.activate(false)
        model.activate(true)
        await settle { model.phase == .live }
        model.insert(CodeCommand.presets[0], target: target, bracketed: true)
        model.insert(CodeCommand.presets[2], target: try XCTUnwrap(model.insertionTarget), bracketed: true)
        let next = try XCTUnwrap(host.sockets.last)
        await settle { !next.sent.isEmpty }
        XCTAssertEqual(next.sent.count, 1)
        let message = try XCTUnwrap(next.sent.first)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(message.utf8)) as? [String: String])
        XCTAssertEqual(payload["type"], "input")
        XCTAssertEqual(payload["data"], "\u{1b}[200~tmux ls\u{1b}[201~")
        model.activate(false)
    }
}

extension CodeTerminalTests {
    @MainActor
    func testRestoreSurvivingTabsOnlyAfterListWithoutOpeningSockets() async throws {
        let suite = "CodeRestore." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = ScratchHost()
        let other = CodeShell(id: "t2", root: folder.folder, title: "Second", exited: false)
        host.rows = [row, other]
        let first = CodeSession(host: host, defaults: defaults)
        first.activate(true)
        await settle { first.phase == .choosing }
        first.choose(other)
        await settle { first.phase == .live }
        first.newTerminal()
        first.newTerminal()
        await settle { first.phase == .live }
        XCTAssertEqual(host.creations, 1)
        XCTAssertEqual(first.tabs, [other, row])
        first.moveTab(row.id, by: -1)
        first.activate(false)
        let next = CodeSession(host: host, defaults: defaults)
        next.activate(true)
        await settle { next.phase == .choosing }
        XCTAssertEqual(next.tabs, [row, other])
        XCTAssertNil(next.selected)
        next.activate(false)
        host.rows = [CodeShell(id: row.id, root: "/other", title: "Wrong", exited: false), other]
        let partial = CodeSession(host: host, defaults: defaults)
        partial.activate(true)
        await settle { partial.phase == .choosing }
        XCTAssertEqual(partial.tabs, [other])
        XCTAssertTrue(partial.missingSessions)
        partial.activate(false)
        host.rows = []
        let lost = CodeSession(host: host, defaults: defaults)
        lost.activate(true)
        await settle { lost.phase == .choosing }
        XCTAssertTrue(lost.tabs.isEmpty)
        XCTAssertTrue(lost.missingSessions)
        XCTAssertEqual(host.sockets.count, 2)
        XCTAssertEqual(host.creations, 1)
        XCTAssertTrue(host.sockets.allSatisfy { $0.sent.isEmpty })
        lost.activate(false)
    }
}

extension CodeTerminalTests {
    @MainActor
    func testHiddenResumedShellIsNotMissingAfterRelaunch() async throws {
        let suite = "CodeHidden." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = ScratchHost()
        let folderPage = CodeSession(host: host, defaults: defaults)
        folderPage.activate(true)
        await settle { folderPage.phase == .choosing }
        folderPage.choose(row)
        await settle { folderPage.phase == .live }
        folderPage.activate(false)

        let resumed = CodeSession(host: host, resuming: row, defaults: defaults)
        resumed.activate(true)
        await settle { resumed.phase == .live }
        resumed.toggleHidden(row)
        await settle { resumed.phase == .choosing }
        resumed.activate(false)

        let restored = CodeSession(host: host, defaults: defaults)
        restored.activate(true)
        await settle { restored.phase == .choosing }
        XCTAssertTrue(restored.tabs.isEmpty)
        XCTAssertEqual(restored.shells, [row])
        XCTAssertTrue(restored.hidden(row))
        XCTAssertFalse(restored.missingSessions)
        XCTAssertEqual(host.sockets.count, 2)
        restored.activate(false)

        // Back to Chat Terminal must reconcile the retained page too.
        folderPage.activate(true)
        await settle { folderPage.phase == .choosing }
        XCTAssertNil(folderPage.selected)
        XCTAssertTrue(folderPage.tabs.isEmpty)
        folderPage.switchTab(row.id)
        XCTAssertNil(folderPage.selected)
        XCTAssertEqual(host.sockets.count, 2)
        folderPage.activate(false)
    }

    @MainActor
    func testValidatedTabsSurviveFailedSocketOpenWithoutRetryingCreate() async throws {
        for create in [false, true] {
            let suite = "CodeOpen." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let host = ScratchHost()
            host.failOpen = true
            if create { host.rows = [] }
            let first = CodeSession(host: host, defaults: defaults)
            first.activate(true)
            await settle { first.phase == .choosing }
            if create { first.newTerminal() } else { first.choose(row) }
            await settle { first.phase == .disconnected }
            XCTAssertEqual(first.tabs, [row])
            first.activate(false)

            host.rows = [row]
            host.failOpen = false
            let restored = CodeSession(host: host, defaults: defaults)
            restored.activate(true)
            await settle { restored.phase == .choosing }
            XCTAssertEqual(restored.tabs, [row])
            XCTAssertTrue(restored.recentShells.isEmpty)
            XCTAssertNil(restored.selected)
            XCTAssertTrue(host.sockets.isEmpty)
            XCTAssertEqual(host.creations, create ? 1 : 0)
            restored.activate(false)
        }
    }
}

extension CodeTerminalTests {
    /// A reconnect names no account, so it keeps the one last signed in. A
    /// sign-in names its own, or starts empty when it can't be named.
    @MainActor
    func testCodeAccountChangesOnlyWithASignIn() async throws {
        let suite = "CodeAccounts." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let accounts = CodeAccounts(defaults: defaults)
        let id = UUID()
        func signIn(provider: String? = nil, user: String? = nil, agent: String? = nil, password: String? = nil) throws -> String {
            accounts.signInStarted(id)
            XCTAssertNil(accounts[id])
            accounts.connected(id, provider: provider, user: user, agent: agent, passwordUser: password)
            let account = try XCTUnwrap(accounts[id])
            // Neither a relaunch nor a reconnect changes it.
            CodeAccounts(defaults: defaults).connected(id)
            XCTAssertEqual(accounts[id], account)
            return account
        }
        let alice = try signIn(password: "alice")
        XCTAssertFalse(alice.contains("alice"), "Only a digest is kept")
        let named = try [alice, signIn(password: "bob"), signIn(provider: "oauth", user: "alice"),
                         signIn(provider: "oauth", user: "bob"), signIn(provider: "another", user: "alice"),
                         signIn(provider: "oauth", user: "alice", agent: "agent")]
        XCTAssertEqual(Set(named).count, named.count)
        XCTAssertEqual(try signIn(password: "alice"), alice, "Signing in again finds the same shortcuts")
        // A browser session, a deployment token and a blank name can't be told
        // apart from another account's, so each sign-in starts empty.
        let unnamed = try [signIn(), signIn(), signIn(provider: "session-token"), signIn(provider: "oauth", user: " "),
                           signIn(password: " ")]
        XCTAssertEqual(Set(unnamed + named).count, unnamed.count + named.count)

        let other = UUID()
        accounts.connected(other, passwordUser: "alice")
        defaults.set(["tab"], forKey: CodeWorkspace.shortcutPrefix(id) + "saved.openTabs")
        defaults.set(["tab"], forKey: CodeWorkspace.shortcutPrefix(other) + "saved.openTabs")
        accounts.forget(id)
        XCTAssertNil(accounts[id])
        XCTAssertNil(defaults.stringArray(forKey: CodeWorkspace.shortcutPrefix(id) + "saved.openTabs"))
        XCTAssertNotNil(accounts[other])
        XCTAssertNotNil(defaults.stringArray(forKey: CodeWorkspace.shortcutPrefix(other) + "saved.openTabs"))
    }

    /// Saved commands can still be read, and so copied, without a connection.
    @MainActor
    func testSavedCommandsAreReadableOfflineAndNeverWrittenWithoutAConnection() throws {
        let host = ScratchHost()
        host.shortcutAccount = UUID().uuidString
        defer { try? FileManager.default.removeItem(at: CodeCommandStore(dashboard: folder.dashboard, scope: host.shortcutScope).file) }
        let command = CodeCommand(name: "List", text: "tmux ls")
        try host.saveCommands([command])
        host.current = false
        XCTAssertEqual(try host.readCommands(), [command])
        XCTAssertThrowsError(try host.saveCommands([]))
        XCTAssertEqual(try host.readCommands(), [command])
        host.shortcutAccount = UUID().uuidString
        XCTAssertTrue(try host.readCommands().isEmpty)
    }
}

extension CodeTerminalTests {
    /// The host names a folder by its real path. A chat's folder that goes
    /// through a link, or ends in a slash, is still the one it answered for.
    @MainActor
    func testAFolderTheHostNamesByItsRealPathOpensKeepsAndResumesItsShell() async throws {
        for asked in ["/link", "/data/project/"] {
            let suite = "CodeLinked." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let host = ScratchHost()
            host.workspace = try XCTUnwrap(CodeWorkspace(dashboard: folder.dashboard, baseURL: folder.baseURL,
                                                         profile: folder.profile, folder: asked))
            host.rows = []
            host.created = CodeShell(id: "real", root: "/data/project", title: "project", exited: false)
            let page = CodeSession(host: host, defaults: defaults)
            page.activate(true)
            await settle { page.phase == .choosing }
            page.newTerminal()
            await settle { page.phase == .live }
            XCTAssertEqual(page.selected?.id, "real", asked)
            page.rename("real", to: "Build")
            await settle { page.selected?.title == "Build" }
            XCTAssertNil(page.actionError)
            page.activate(false)

            // Back in Code: the same shell, no second one.
            let back = CodeSession(host: host, defaults: defaults)
            back.activate(true)
            await settle { back.phase == .choosing }
            XCTAssertEqual(back.shells.map(\.id), ["real"], asked)
            XCTAssertEqual(back.tabs.map(\.id), ["real"], "Its tab is restored")
            XCTAssertFalse(back.missingSessions)
            back.choose(try XCTUnwrap(back.shells.first))
            await settle { back.phase == .live }
            XCTAssertEqual(host.creations, 1, asked)
            back.end("real")
            await settle { host.ended == ["real"] && !back.ending }
            back.activate(false)
        }
    }

    @MainActor
    func testShellsOfAnotherFolderAreStillRefused() async throws {
        let link = try XCTUnwrap(CodeWorkspace(dashboard: folder.dashboard, baseURL: folder.baseURL,
                                               profile: folder.profile, folder: "/link"))
        func shell(_ id: String, _ root: String) -> CodeShell { CodeShell(id: id, root: root, title: id, exited: false) }
        // Rows of several folders can't all be this one: only the exact path is.
        let mixed = [shell("a", "/data/project"), shell("b", "/third")]
        XCTAssertTrue(link.shells(mixed).isEmpty)
        XCTAssertEqual(link.shells(mixed + [shell("c", "/link")]).map(\.id), ["c"])
        XCTAssertTrue(link.shells([shell("a", "relative")]).isEmpty)
        XCTAssertTrue(link.shells([shell("", "/data/project")]).isEmpty)

        // The socket of a listed shell answers for another folder. An ended
        // shell elsewhere says nothing about where the running ones are.
        let host = ScratchHost()
        host.workspace = link
        host.rows = [shell("a", "/data/project"), CodeShell(id: "z", root: "/third", title: "z", exited: true)]
        host.helloRoot = "/third"
        let page = CodeSession(host: host)
        page.activate(true)
        await settle { page.phase == .choosing }
        page.choose(try XCTUnwrap(page.shells.first))
        await settle { page.phase == .disconnected }
        XCTAssertFalse(page.acceptsInput)
        page.activate(false)

        // A resumed shell's folder came from the host, so another isn't it.
        let resumed = ScratchHost()
        let viewer = CodeSession(host: resumed, resuming: row)
        viewer.activate(true)
        await settle { viewer.phase == .live }
        resumed.rows = [shell("moved", "/third")]
        viewer.showPicker()
        await settle { viewer.phase == .choosing }
        XCTAssertTrue(viewer.shells.isEmpty)
        XCTAssertEqual(host.creations + resumed.creations, 0)
        viewer.activate(false)
    }

    /// The real host client, over the plugin's own answers for a linked folder.
    @MainActor
    func testTheDashboardHostTakesTheFolderThePluginAnswersWith() async throws {
        let suite = "CodeLinkedHost." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppState(defaults: defaults, loadSavedConnection: false)
        let saved = SavedDashboard(id: UUID(), label: "Home", normalizedURL: "https://code.invalid", username: "one")
        app.savedDashboardRegistry = SavedDashboardRegistry(activeDashboardID: saved.id, dashboards: [saved])
        app.activeSessionId = "test-chat"
        app.showLogin = false
        var runtime = app.runtime
        runtime.cwd = "/link"
        app.setRuntime(runtime)
        // The app may read other routes over the same bridge: answer by path.
        let held = HeldDashboardRequests(baseURL: saved.normalizedURL, dashboardID: saved.id)
        defer { held.shutdown() }
        app.installDashboardTicketBridgeForTesting(held.bridge)
        app.isConnected = true
        app.setNotifierPluginStateForTesting(.reported(version: "1.1.0", capabilities: ["terminals"]))
        let host = DashboardCodeHost(app: app, workspace: try XCTUnwrap(app.codeWorkspace))
        XCTAssertTrue(host.current)
        func answer(_ id: String, _ root: String) -> [String: Any] {
            ["id": id, "root": root, "title": "project", "created": 0, "exited": false, "exitCode": NSNull(), "end": 0]
        }

        let list = Task { try await host.list() }
        try await held.answer(["ok": true, "available": true, "reason": NSNull(), "enabled": true,
                               "terminals": [answer("t1", "/data/project")]], toPathEnding: "/terminals")
        let rows = try await list.value
        XCTAssertEqual(host.workspace.shells(rows).map(\.id), ["t1"])
        let shell = try XCTUnwrap(rows.first)

        let create = Task { try await host.create() }
        try await held.answer(["ok": true, "terminal": answer("t2", "/data/project")], toPathEnding: "/terminals")
        let created = try await create.value
        XCTAssertEqual(created.root, "/data/project")

        let rename = Task { try await host.rename(shell, title: "Build") }
        try await held.answer(["ok": true, "terminal": answer("t1", "/third")], toPathEnding: "/terminals/rename")
        do {
            _ = try await rename.value
            XCTFail("A renamed shell can't be in another folder")
        } catch { XCTAssertEqual(error as? CodeFailure, .invalid) }
        let sent = held.sent.filter { $0.path.contains("/terminals") }.map(\.method)
        XCTAssertEqual(sent, ["GET", "POST", "POST"], "Nothing is sent twice")
    }
}

/// What someone saved in a folder, as Code leaves it on the device.
struct SavedCodeFixture {
    let store: CodeCommandStore
    let scope: String
    let defaults: UserDefaults

    init(_ dashboard: UUID, account: String, folder: String = "/work", defaults: UserDefaults,
         directory: URL = URL.applicationSupportDirectory) throws {
        let workspace = try XCTUnwrap(CodeWorkspace(dashboard: dashboard, baseURL: "https://example.invalid",
                                                    profile: "default", folder: folder))
        scope = workspace.shortcutKey + ".owner." + CodeShortcuts.digest(account)
        store = CodeCommandStore(dashboard: dashboard, scope: scope, directory: directory)
        self.defaults = defaults
        try store.save([CodeCommand(name: "List", text: "tmux ls")])
        defaults.set(["tab"], forKey: scope + ".openTabs")
        defaults.set(true, forKey: scope + ".commands")
    }

    var kept: Bool { FileManager.default.fileExists(atPath: store.file.path) && defaults.object(forKey: scope + ".openTabs") != nil }
    var gone: Bool {
        !FileManager.default.fileExists(atPath: store.file.path)
            && !defaults.dictionaryRepresentation().keys.contains { $0.hasPrefix(scope) }
    }
}

extension CodeTerminalTests {
    private func scratch() throws -> (defaults: UserDefaults, directory: URL) {
        let name = "CodeLeft." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: directory)
        }
        return (defaults, directory)
    }

    func testWhatAnUnnamedSignInSavedGoesOnceTheNextOneWorks() throws {
        let (defaults, directory) = try scratch()
        let accounts = CodeAccounts(defaults: defaults, directory: directory)
        let id = UUID(), other = UUID()
        func save(_ dashboard: UUID, _ folder: String = "/work") throws -> SavedCodeFixture {
            try SavedCodeFixture(dashboard, account: try XCTUnwrap(accounts[dashboard]), folder: folder,
                                 defaults: defaults, directory: directory)
        }
        accounts.connected(id, passwordUser: "alice")
        let alice = try save(id)
        accounts.connected(other)
        let elsewhere = try save(other)
        accounts.signInStarted(id)
        accounts.connected(id)
        let browser = [try save(id), try save(id, "/work2")]
        // Build 316 left no note beside the file: the folder is known by its tabs.
        defaults.removeObject(forKey: browser[1].scope + ".commands")

        // A reconnect and a relaunch are no sign-in.
        accounts.connected(id)
        CodeAccounts(defaults: defaults, directory: directory).connected(id)
        XCTAssertTrue(browser.allSatisfy(\.kept))
        // Neither does the account signed in now ever go.
        accounts.signInSucceeded(id)
        XCTAssertTrue(browser.allSatisfy(\.kept))

        accounts.signInStarted(id)
        accounts.connected(id)
        XCTAssertTrue(browser.allSatisfy(\.kept), "Nothing goes before the new sign-in has worked")
        let current = try save(id)
        CodeAccounts(defaults: defaults, directory: directory).signInSucceeded(id)
        XCTAssertTrue(browser.allSatisfy(\.gone))
        XCTAssertTrue(current.kept)
        XCTAssertTrue(alice.kept, "A named account finds its own again")
        XCTAssertTrue(elsewhere.kept, "Another dashboard isn't touched")

        accounts.signInStarted(id)
        accounts.connected(id, passwordUser: "alice")
        accounts.signInSucceeded(id)
        XCTAssertTrue(current.gone)
        XCTAssertTrue(alice.kept)
        XCTAssertEqual(alice.scope, try save(id).scope)
        accounts.forget(id)
        XCTAssertNil(accounts[id])
        XCTAssertTrue(elsewhere.kept)
    }

    func testAFailedSignInGivesTheAccountBeforeItBack() throws {
        let (defaults, directory) = try scratch()
        let accounts = CodeAccounts(defaults: defaults, directory: directory)
        let id = UUID()
        accounts.connected(id)
        let before = try XCTUnwrap(accounts[id])
        let browser = try SavedCodeFixture(id, account: before, defaults: defaults, directory: directory)
        accounts.signInStarted(id)
        accounts.connected(id, provider: "oauth", user: "bob")
        accounts.signInFailed(id, backTo: before)
        XCTAssertEqual(accounts[id], before)
        accounts.connected(id)
        accounts.signInSucceeded(id)
        XCTAssertTrue(browser.kept)
        // The next one that works still clears it.
        accounts.signInStarted(id)
        accounts.connected(id, provider: "oauth", user: "bob")
        accounts.signInSucceeded(id)
        XCTAssertTrue(browser.gone)
    }

    /// An answer that comes after another sign-in saves nothing for the last one.
    @MainActor
    func testAPageOfAnEarlierSignInSavesNothingMore() async throws {
        let (defaults, _) = try scratch()
        let host = ScratchHost()
        host.shortcutAccount = "sign-in.one"
        host.shortcutDefaults = defaults
        host.holdEnd = true
        let other = CodeShell(id: "pinned", root: folder.folder, title: "Pinned", exited: false)
        host.rows.append(other)
        let page = CodeSession(host: host, defaults: defaults)
        page.activate(true)
        await settle { page.phase == .choosing }
        page.togglePin(other)
        page.choose(row)
        await settle { page.phase == .live }
        XCTAssertNotNil(defaults.data(forKey: host.shortcutScope))
        page.end(row.id)
        await settle { host.endReply != nil }
        host.ownsShortcuts = false
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(host.shortcutScope) { defaults.removeObject(forKey: key) }
        host.endReply?.resume()
        await settle { !page.ending }
        page.activate(false)
        XCTAssertFalse(defaults.dictionaryRepresentation().keys.contains { $0.hasPrefix(host.shortcutScope) })
    }

    @MainActor
    func testSavedCommandsAreNotedForTheirAccount() throws {
        let (defaults, _) = try scratch()
        let host = ScratchHost()
        host.shortcutAccount = UUID().uuidString
        host.shortcutDefaults = defaults
        let note = host.shortcutScope + ".commands"
        try host.saveCommands([CodeCommand(name: "List", text: "tmux ls")])
        XCTAssertTrue(defaults.bool(forKey: note))
        defaults.removeObject(forKey: note)
        _ = CodeSession(host: host, defaults: defaults)
        XCTAssertTrue(defaults.bool(forKey: note), "A file build 316 left is noted once its folder opens")
        try host.saveCommands([])
        XCTAssertNil(defaults.object(forKey: note))
        try host.saveCommands([])
    }
}

/// The Code tab itself, on screen: what makes its terminal page start over.
extension CodeTerminalTests {
    /// A page keeps the folder and the sign-in it was made for, so one that
    /// outlived either could only say "Disconnected" (issue 5519).
    @MainActor
    func testTheTabsPageStartsOverForAnotherFolderAndForAnotherSignIn() async throws {
        let name = "CodeTabPage." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let app = AppState(defaults: defaults, loadSavedConnection: false)
        let saved = SavedDashboard(id: UUID(), label: "Home", normalizedURL: "https://code.invalid", username: "one")
        app.savedDashboardRegistry = SavedDashboardRegistry(activeDashboardID: saved.id, dashboards: [saved])
        app.activeSessionId = "test-chat"
        app.showLogin = false
        CodeAccounts(defaults: defaults).connected(saved.id, passwordUser: "one")
        func chatIn(_ folder: String) {
            var runtime = app.runtime
            runtime.cwd = folder
            app.setRuntime(runtime)
        }
        chatIn("/first")
        let held = HeldDashboardRequests(baseURL: saved.normalizedURL, dashboardID: saved.id)
        defer { held.shutdown() }
        app.installDashboardTicketBridgeForTesting(held.bridge)
        app.isConnected = true
        app.setNotifierPluginStateForTesting(.reported(version: "1.1.0", capabilities: ["terminals"]))

        // A window outside a scene draws nothing.
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 700)
        window.rootViewController = UIHostingController(
            rootView: CodeTab(appState: app, chooseWorkspace: {}).environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        /// The folder of each list a page asked the host for, oldest first.
        func listed() -> [String] {
            held.sent.filter { $0.method == "GET" && $0.path.hasSuffix("/terminals") }.compactMap { sent in
                URLComponents(string: "?" + (sent.query ?? ""))?.queryItems?.first { $0.name == "root" }?.value
            }
        }
        /// Waits for the page's next list and answers it, so the page is at
        /// rest with no shell before the next change.
        func expect(_ folders: [String], _ why: String) async throws {
            for _ in 0..<1_000 where listed().count < folders.count { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(listed(), folders, why)
            try await held.answer(["ok": true, "available": true, "reason": NSNull(), "enabled": true, "terminals": []],
                                  toPathEnding: "/terminals")
        }

        try await expect(["/first"], "The page lists its chat's folder")
        chatIn("/second")
        try await expect(["/first", "/second"], "A chat in another folder gets a page of its own")
        app.prepareInteractiveSignIn(dashboardID: saved.id)
        CodeAccounts(defaults: defaults).connected(saved.id, passwordUser: "two")
        app.objectWillChange.send()
        try await expect(["/first", "/second", "/second"], "Another sign-in gets a page of its own in the same folder")
        chatIn("/first")
        try await expect(["/first", "/second", "/second", "/first"], "And the first folder one again")
    }
}
