//
//  AppStateMoveSessionTests.swift
//  Conduit
//
//  "Move to Project" re-homes a conversation's workspace through
//  `session.workspace.move`. The gateway looks the row up by its DURABLE
//  stored key, so a live catalog row (runtime `id`, durable
//  `storedSessionId`) must send the stored key. A gateway without the RPC
//  must stop offering the action without losing the project tree.
//
//  These ride on AppStateDecisionFenceTests (same parked fake-socket
//  harness) instead of a new XCTestCase class: the local gate's plan is at
//  its class cap (see scripts/plan-tests.py validate).
//

import XCTest
@testable import Conduit

extension AppStateDecisionFenceTests {

    private func makeMoveAppState() -> AppState {
        let defaults = makeScratchDefaults("AppStateMoveSessionTests")
        return AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
    }

    private func installMoveClient(
        _ appState: AppState,
        socket: ClarifyFakeSocket,
        transport: ClarifyFakeTransport
    ) async throws -> HermesClient {
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        let client = HermesClient(
            connection: connection,
            profile: "default",
            transportFactory: { transport }
        )
        transport.nextSocket = { socket }
        appState.connection = connection
        appState.client = client
        let connectTask = Task { try await client.connect() }
        transport.open(socket)
        _ = try await connectTask.value
        appState.isConnected = true
        return client
    }

    private func liveSession() -> SessionSummary {
        SessionSummary(
            id: "runtime-1",
            storedSessionId: "stored-1",
            alternateIds: ["stored-1"],
            title: "Wrong folder",
            model: "Hermes",
            updatedLabel: "now",
            profile: "default",
            source: .chat,
            isActive: true,
            isArchived: false,
            lineageRootId: nil
        )
    }

    private var projectTree: [String: Any] { [
        "projects": [
            ["id": "home", "label": "Home", "is_no_project": true, "session_count": 1],
            ["id": "p1", "label": "Skunkworks", "path": "/work/skunkworks", "session_count": 0]
        ],
        "active_id": NSNull(),
        "scoped_session_ids": []
    ] }

    /// Waits for the next RPC on `socket` and returns its decoded request.
    private func nextRequest(
        on socket: ClarifyFakeSocket,
        _ phase: String,
        during start: () -> Void
    ) async throws -> [String: Any] {
        let sent = ClarifyGate()
        socket.onSend = { sent.signal() }
        start()
        try await sent.wait(phase)
        socket.onSend = nil
        return try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
    }

    private func respond(on socket: ClarifyFakeSocket, to request: [String: Any], with body: [String: Any]) throws {
        var response: [String: Any] = ["jsonrpc": "2.0", "id": try XCTUnwrap(request["id"] as? Int)]
        response.merge(body) { _, new in new }
        socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)))
    }

    private func loadMoveProjects(_ appState: AppState, socket: ClarifyFakeSocket) async throws {
        var refresh: Task<Void, Never>?
        let request = try await nextRequest(on: socket, "the projects.tree request") {
            refresh = Task { await appState.refreshProjects() }
        }
        XCTAssertEqual(request["method"] as? String, "projects.tree")
        try respond(on: socket, to: request, with: ["result": projectTree])
        await refresh?.value
    }

    func testMoveSendsTheDurableStoredKeyAndReloadsProjects() async throws {
        let appState = makeMoveAppState()
        let socket = ClarifyFakeSocket()
        let transport = ClarifyFakeTransport()
        _ = try await installMoveClient(appState, socket: socket, transport: transport)
        try await loadMoveProjects(appState, socket: socket)

        XCTAssertEqual(appState.projectMoveTargets.map(\.id), ["p1"], "Home has no folder to move into")
        let target = try XCTUnwrap(appState.projectMoveTargets.first)

        var move: Task<Bool, Never>?
        let request = try await nextRequest(on: socket, "the workspace move request") {
            move = Task { await appState.moveSession(self.liveSession(), to: target) }
        }
        XCTAssertEqual(request["method"] as? String, "session.workspace.move")
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["session_key"] as? String, "stored-1", "the gateway looks rows up by the stored key")
        XCTAssertEqual(params["cwd"] as? String, "/work/skunkworks")

        let reload = try await nextRequest(on: socket, "the project tree reload after the move") {
            try? respond(on: socket, to: request, with: ["result": ["cwd": "/work/skunkworks"]])
        }
        XCTAssertEqual(reload["method"] as? String, "projects.tree")
        try respond(on: socket, to: reload, with: ["result": projectTree])

        let moved = await move?.value
        XCTAssertEqual(moved, true)
        XCTAssertNil(appState.errorMessage)
        XCTAssertEqual(
            appState.pinSyncNotice?.message, "Moved to Skunkworks.",
            "the row stays where it is in Chats, so the move says it landed"
        )
    }

    /// Hermes files a chat in a project by id (`project_id`, which Hermes
    /// Desktop sets) over its folder, so a folder move clears that filing;
    /// an unfiled chat, or a Hermes whose snapshot has no `project_id`, gets
    /// no write at all.
    func testAFolderMoveClearsOnlyAFilingHermesKeepsById() async throws {
        let appState = makeMoveAppState()
        let snapshotPath = "/api/sessions/stored-1/mutation-snapshot?profile=bob"
        func run(snapshot: Result<[String: Any], Error>) async throws -> [(String, String, [String: Any]?)] {
            var calls: [(String, String, [String: Any]?)] = []
            try await appState.releaseProjectFiling("stored-1", profile: "bob") { path, method, body in
                calls.append((path, method, body))
                if method == "GET" {
                    XCTAssertEqual(path, snapshotPath)
                    return try snapshot.get()
                }
                return ["ok": true, "project_id": NSNull()]
            }
            return calls
        }

        let filed = try await run(snapshot: .success(["runtime_revision": 4, "project_id": "p_old"]))
        let patch = try XCTUnwrap(filed.last)
        XCTAssertEqual(patch.1, "PATCH")
        XCTAssertEqual(patch.0, "/api/sessions/stored-1?profile=bob")
        XCTAssertEqual(patch.2?["project_membership"] as? [String: String], ["state": "auto"])
        XCTAssertEqual(patch.2?["expected_revision"] as? Int, 4)
        XCTAssertEqual(patch.2?["profile"] as? String, "bob")

        let detached = try await run(snapshot: .success(["runtime_revision": 4, "project_id": ""]))
        XCTAssertEqual(detached.last?.1, "PATCH", "a chat taken out of every project follows its folder again too")

        let unfiled = try await run(snapshot: .success(["runtime_revision": 4, "project_id": NSNull()]))
        XCTAssertEqual(unfiled.map(\.1), ["GET"], "an unfiled chat already follows its folder")
        let older = try await run(snapshot: .success(["runtime_revision": 4]))
        XCTAssertEqual(older.map(\.1), ["GET"], "an older Hermes keeps no filing")
        let noRoute = try await run(snapshot: .failure(DashboardTicketBridgeError.http(status: 404, detail: "Not Found")))
        XCTAssertEqual(noRoute.map(\.1), ["GET"], "a Hermes without the snapshot route keeps no filing")
        do {
            _ = try await run(snapshot: .failure(DashboardTicketBridgeError.http(status: 500, detail: "Internal Server Error")))
            XCTFail("a failed read must not let the move say it landed")
        } catch {}
    }

    /// A Bot Chat opened under another profile is moved in that profile,
    /// so its filing is cleared there, not in the profile on screen.
    func testABotChatsFilingIsClearedInItsOwnProfile() {
        let appState = makeMoveAppState()
        let client = HermesClient(connection: HermesConnection(baseUrl: "https://127.0.0.1:1", ticket: "t"), profile: "default")
        client.noteSessionProfile("atlas", for: ["bot-chat-1", "stored-bot"])

        XCTAssertEqual(appState.filingProfile(for: "stored-bot", open: "bot-chat-1", client: client), "atlas")
        XCTAssertEqual(appState.filingProfile(for: "stored-x", open: "bot-chat-1", client: client), "atlas", "the open id names it when the stored key doesn't")
        XCTAssertEqual(appState.filingProfile(for: "stored-1", open: "chat-1", client: client), appState.activeProfile)
    }

    func testMissingMoveRPCHidesTheActionButKeepsProjects() async throws {
        let appState = makeMoveAppState()
        let socket = ClarifyFakeSocket()
        let transport = ClarifyFakeTransport()
        _ = try await installMoveClient(appState, socket: socket, transport: transport)
        try await loadMoveProjects(appState, socket: socket)
        let target = try XCTUnwrap(appState.projectMoveTargets.first)

        var move: Task<Bool, Never>?
        let request = try await nextRequest(on: socket, "the workspace move request") {
            move = Task { await appState.moveSession(self.liveSession(), to: target) }
        }
        try respond(on: socket, to: request, with: [
            "error": ["code": -32601, "message": "Method not found: session.workspace.move"]
        ])

        let moved = await move?.value
        XCTAssertEqual(moved, false)
        XCTAssertTrue(appState.supportsProjects, "the project tree still works on this gateway")
        XCTAssertFalse(appState.supportsSessionWorkspaceMove)
        XCTAssertTrue(appState.projectMoveTargets.isEmpty, "the action is no longer offered")
        XCTAssertEqual(
            appState.pinSyncNotice?.message,
            "Update Hermes to move conversations between projects.",
            "the refusal shows over the Chats list, where the move started"
        )
        XCTAssertNil(appState.errorMessage)
    }

    func testFailedMoveShowsANoticeOverTheChatsList() async throws {
        let appState = makeMoveAppState()
        let socket = ClarifyFakeSocket()
        let transport = ClarifyFakeTransport()
        let client = try await installMoveClient(appState, socket: socket, transport: transport)
        try await loadMoveProjects(appState, socket: socket)
        let target = try XCTUnwrap(appState.projectMoveTargets.first)

        var move: Task<Bool, Never>?
        let request = try await nextRequest(on: socket, "the workspace move request") {
            move = Task { await appState.moveSession(self.liveSession(), to: target) }
        }
        try respond(on: socket, to: request, with: [
            "error": ["code": -32000, "message": "folder is not writable"]
        ])

        let moved = await move?.value
        XCTAssertEqual(moved, false)
        let notice = try XCTUnwrap(appState.pinSyncNotice?.message, "a failed move from a Chats row is shown there")
        XCTAssertTrue(notice.hasPrefix("Could not move this conversation to Skunkworks"), notice)
        XCTAssertNil(appState.errorMessage, "errorMessage only shows inside an open chat")
        XCTAssertTrue(appState.supportsSessionWorkspaceMove, "a host error keeps the action")
        XCTAssertNil(appState.sessionMutationID)
        client.disconnect()
    }

    func testNewConnectionProbesTheMoveRPCAgain() async throws {
        let appState = makeMoveAppState()
        let socket = ClarifyFakeSocket()
        let transport = ClarifyFakeTransport()
        let first = try await installMoveClient(appState, socket: socket, transport: transport)
        try await loadMoveProjects(appState, socket: socket)
        let target = try XCTUnwrap(appState.projectMoveTargets.first)

        var move: Task<Bool, Never>?
        let request = try await nextRequest(on: socket, "the workspace move request") {
            move = Task { await appState.moveSession(self.liveSession(), to: target) }
        }
        try respond(on: socket, to: request, with: [
            "error": ["code": -32601, "message": "Method not found: session.workspace.move"]
        ])
        _ = await move?.value
        XCTAssertFalse(appState.supportsSessionWorkspaceMove)

        // A reconnect builds a new client; the gateway behind it may have
        // been upgraded in place, so the suppression must not carry over.
        let second = try await installMoveClient(appState, socket: ClarifyFakeSocket(), transport: ClarifyFakeTransport())
        first.disconnect()
        XCTAssertTrue(appState.supportsSessionWorkspaceMove)
        XCTAssertEqual(appState.projectMoveTargets.map(\.id), ["p1"])
        second.disconnect()
    }

    func testDisconnectedAppOffersNoMoveTargets() async throws {
        let appState = makeMoveAppState()
        let socket = ClarifyFakeSocket()
        let transport = ClarifyFakeTransport()
        let client = try await installMoveClient(appState, socket: socket, transport: transport)
        try await loadMoveProjects(appState, socket: socket)
        XCTAssertFalse(appState.projectMoveTargets.isEmpty)
        let target = try XCTUnwrap(appState.projectMoveTargets.first)

        appState.isConnected = false
        XCTAssertFalse(appState.supportsSessionWorkspaceMove)
        XCTAssertTrue(appState.projectMoveTargets.isEmpty, "a stale project list must not offer a move")
        let moved = await appState.moveSession(liveSession(), to: target)
        XCTAssertFalse(moved)
        XCTAssertEqual(
            appState.pinSyncNotice?.message,
            "Reconnect to Hermes to move this conversation.",
            "a refused move is explained over the Chats list"
        )
        client.disconnect()
    }

    func testKnownProjectComesFromTreePreviews() async throws {
        let appState = makeMoveAppState()
        let socket = ClarifyFakeSocket()
        let transport = ClarifyFakeTransport()
        let client = try await installMoveClient(appState, socket: socket, transport: transport)
        var tree = projectTree
        tree["projects"] = [
            ["id": "p1", "label": "Skunkworks", "path": "/work/skunkworks", "session_count": 1,
             "preview_sessions": [["id": "stored-1", "title": "Wrong folder"]]]
        ]
        var refresh: Task<Void, Never>?
        let request = try await nextRequest(on: socket, "the projects.tree request") {
            refresh = Task { await appState.refreshProjects() }
        }
        try respond(on: socket, to: request, with: ["result": tree])
        await refresh?.value

        XCTAssertEqual(appState.knownProjectID(for: liveSession()), "p1")

        // A new tree replaces the answer, and with two projects holding the
        // chat the first listed one (more conversations first) wins.
        tree["projects"] = [
            ["id": "p1", "label": "Skunkworks", "path": "/work/skunkworks", "session_count": 1,
             "preview_sessions": [["id": "stored-1", "title": "Wrong folder"]]],
            ["id": "p2", "label": "Atlas", "path": "/work/atlas", "session_count": 3,
             "preview_sessions": [["id": "runtime-1", "title": "Wrong folder"]]]
        ]
        let second = try await nextRequest(on: socket, "the second projects.tree request") {
            refresh = Task { await appState.refreshProjects() }
        }
        try respond(on: socket, to: second, with: ["result": tree])
        await refresh?.value

        XCTAssertEqual(appState.projects.map(\.id).first, "p2")
        XCTAssertEqual(appState.knownProjectID(for: liveSession()), "p2")
        client.disconnect()
    }

    // MARK: - New Project across a reconnect (issue 1688)

    private var treeWithAtlas: [String: Any] {
        var tree = projectTree
        tree["projects"] = (tree["projects"] as? [[String: Any]] ?? [])
            + [["id": "p_2", "label": "Atlas", "path": "/work/atlas", "session_count": 0]]
        return tree
    }

    /// Starts a create on the first client, answers its check read, and
    /// returns the task with the `projects.create` request it sent.
    private func startCreate(
        _ appState: AppState,
        socket: ClarifyFakeSocket
    ) async throws -> (Task<AppState.ProjectCreateOutcome, Never>, [String: Any]) {
        var create: Task<AppState.ProjectCreateOutcome, Never>?
        let check = try await nextRequest(on: socket, "the check read before the create") {
            create = Task { await appState.createProject(name: "Atlas", folders: ["/work/atlas"], idea: "") }
        }
        XCTAssertEqual(check["method"] as? String, "projects.tree")
        let request = try await nextRequest(on: socket, "the projects.create request") {
            try? respond(on: socket, to: check, with: ["result": projectTree])
        }
        XCTAssertEqual(request["method"] as? String, "projects.create")
        return (try XCTUnwrap(create), request)
    }

    func testACreateHermesAnsweredStaysMadeWhenAReconnectReplacesTheClient() async throws {
        let appState = makeMoveAppState()
        let socket = ClarifyFakeSocket()
        let first = try await installMoveClient(appState, socket: socket, transport: ClarifyFakeTransport())
        try await loadMoveProjects(appState, socket: socket)
        let (create, request) = try await startCreate(appState, socket: socket)

        // A quiet reconnect lands while the create is in flight.
        let newSocket = ClarifyFakeSocket()
        let second = try await installMoveClient(appState, socket: newSocket, transport: ClarifyFakeTransport())
        let reload = try await nextRequest(on: newSocket, "the list read through the new client") {
            try? respond(on: socket, to: request, with: ["result": [
                "project": ["id": "p_2", "label": "Atlas", "path": "/work/atlas", "session_count": 0]
            ]])
        }
        XCTAssertEqual(reload["method"] as? String, "projects.tree")
        try respond(on: newSocket, to: reload, with: ["result": treeWithAtlas])

        let outcome = await create.value
        XCTAssertEqual(outcome, .created, "Hermes answered the create, so it was made")
        XCTAssertTrue(appState.projects.contains { $0.id == "p_2" })
        first.disconnect()
        second.disconnect()
    }

    func testAFailedCreateIsFoundThroughTheClientAReconnectInstalled() async throws {
        let appState = makeMoveAppState()
        let socket = ClarifyFakeSocket()
        let first = try await installMoveClient(appState, socket: socket, transport: ClarifyFakeTransport())
        try await loadMoveProjects(appState, socket: socket)
        let (create, request) = try await startCreate(appState, socket: socket)

        let newSocket = ClarifyFakeSocket()
        let second = try await installMoveClient(appState, socket: newSocket, transport: ClarifyFakeTransport())
        let reload = try await nextRequest(on: newSocket, "the list read through the new client") {
            try? respond(on: socket, to: request, with: ["error": ["code": -32000, "message": "connection lost"]])
        }
        XCTAssertEqual(reload["method"] as? String, "projects.tree")
        // The made one is found, and finishing it reads the list again
        // through the same new client.
        let finishRead = try await nextRequest(on: newSocket, "the list read that finishes the found project") {
            try? respond(on: newSocket, to: reload, with: ["result": treeWithAtlas])
        }
        XCTAssertEqual(finishRead["method"] as? String, "projects.tree")
        try respond(on: newSocket, to: finishRead, with: ["result": treeWithAtlas])

        let outcome = await create.value
        XCTAssertEqual(outcome, .created, "the project Hermes made anyway is this one")
        first.disconnect()
        second.disconnect()
    }
}
