import XCTest
import UIKit
@testable import Conduit

@MainActor
final class HermesClientTests: XCTestCase {

    override func setUp() {
        super.setUp()
        // A resume on the session authority keeps its chat's replay cursor
        // for the next socket; each test starts with none.
        ReplayCursors.shared.removeAll()
    }

    // MARK: - rpc() guard

    func testRPCGuardRejectsBeforeHandshake() async throws {
        // The handshake is held open (we never call transport.open), so the
        // socket is installed but `isConnected` is still false. `rpc()`'s
        // `isConnected` requirement must reject the call — the pre-fix
        // `closeCode == .invalid` check alone would have passed.
        let transport = FakeTransport()
        let socket = FakeSocket()
        let reachedResume = Gate()
        socket.onResume = { reachedResume.signal() }
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)

        let connectTask = Task { try? await client.connect() }
        try await reachedResume.wait("connect() to resume the socket (handshake pending)")  // connect() has installed + resumed the socket and is now suspended in the handshake

        do {
            try await client.healthCheck()
            XCTFail("Expected healthCheck to throw before the handshake completes")
        } catch HermesError.notConnected {
            // expected
        } catch {
            XCTFail("Expected .notConnected, got \(error)")
        }

        client.disconnect()  // resumes the suspended handshake so connect() unwinds
        try await awaitCompletion(of: connectTask, "connect() to unwind after disconnect()")
    }

    // MARK: - receive-failure teardown

    func testReceiveFailureOnOwningSocketTearsDown() async throws {
        let transport = FakeTransport()
        let socket = FakeSocket()
        let receivePending = Gate()
        socket.onReceivePending = { receivePending.signal() }
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        var didDisconnect = false
        client.onDisconnected = { didDisconnect = true }

        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete after the handshake")
        XCTAssertTrue(client.isConnected)
        try await receivePending.wait("the receive loop to suspend in socket.receive()")  // the receive loop is now suspended in socket.receive()

        socket.failReceive(URLError(.networkConnectionLost))
        await flushMainActor()       // let the catch run

        XCTAssertFalse(client.isConnected)
        XCTAssertTrue(didDisconnect)
        client.disconnect()
    }

    func testSupersededReceiveLoopDoesNotClobberNewConnection() async throws {
        let transport = FakeTransport()
        let socketA = FakeSocket()
        let aReceivePending = Gate()
        socketA.onReceivePending = { aReceivePending.signal() }
        transport.nextSocket = { socketA }
        let client = makeClient(transport: transport)
        var disconnectCount = 0
        client.onDisconnected = { disconnectCount += 1 }

        let connectA = Task { try? await client.connect() }
        transport.open(socketA)
        try await awaitCompletion(of: connectA, "connect A to complete after the handshake")
        XCTAssertTrue(client.isConnected)
        try await aReceivePending.wait("socket A's receive loop to suspend in socket.receive()")  // A's receive loop is suspended in socket.receive()

        // Same-instance reconnect (the latent scenario this PR hardens):
        // connect() tears down socketA → A's receive() errors → A's late catch
        // must be a no-op, not clobber the new connection.
        let socketB = FakeSocket()
        transport.nextSocket = { socketB }
        let connectB = Task { try? await client.connect() }
        transport.open(socketB)
        try await awaitCompletion(of: connectB, "connect B to complete after the handshake")
        await flushMainActor()  // let A's superseded catch run

        XCTAssertTrue(socketA.cancelled, "Reconnect should cancel the superseded socket")
        XCTAssertTrue(client.isConnected, "A superseded loop must not mark the new connection disconnected")
        XCTAssertEqual(disconnectCount, 0, "A superseded loop must not fire onDisconnected")
        client.disconnect()
    }

    func testSupersededLoopDropsStaleFrame() async throws {
        // The success path of receiveLoop is identity-guarded too: a frame
        // delivered to a superseded socket must not reach handleMessage.
        let transport = FakeTransport()
        let socketA = FakeSocket()
        socketA.cancelErrorsReceive = false  // keep A's receive suspended so a stale frame can arrive after supersession
        let aReceivePending = Gate()
        socketA.onReceivePending = { aReceivePending.signal() }
        transport.nextSocket = { socketA }
        let client = makeClient(transport: transport)
        var eventCount = 0
        client.onEvent = { _ in eventCount += 1 }

        let connectA = Task { try? await client.connect() }
        transport.open(socketA)
        try await awaitCompletion(of: connectA, "connect A to complete after the handshake")
        try await aReceivePending.wait("socket A's receive loop to suspend in socket.receive()")

        // Reconnect to B, then deliver a frame to the old socket A. The guard
        // must drop it (onEvent not fired for A's stale frame).
        let socketB = FakeSocket()
        transport.nextSocket = { socketB }
        let connectB = Task { try? await client.connect() }
        transport.open(socketB)
        try await awaitCompletion(of: connectB, "connect B to complete after the handshake")

        socketA.deliver(someEventJSON())
        await flushMainActor()

        XCTAssertEqual(eventCount, 0, "A stale frame on a superseded socket must be dropped")
        client.disconnect()
    }

    // MARK: - connect() teardown of the prior connection

    func testConnectInvalidatesPriorTransport() async throws {
        let transport = FakeTransport()
        let socketA = FakeSocket()
        transport.nextSocket = { socketA }
        let client = makeClient(transport: transport)

        let connectA = Task { try? await client.connect() }
        transport.open(socketA)
        try await awaitCompletion(of: connectA, "connect A to complete after the handshake")
        XCTAssertFalse(transport.invalidated)

        let socketB = FakeSocket()
        transport.nextSocket = { socketB }
        let connectB = Task { try? await client.connect() }
        transport.open(socketB)
        try await awaitCompletion(of: connectB, "connect B to complete after the handshake")

        XCTAssertTrue(transport.invalidated, "Reconnect must invalidate the prior transport/session")
        XCTAssertEqual(transport.socketsMade.count, 2)
        client.disconnect()
    }

    /// The Cloudflare service token rides only secure upgrades: an HTTPS
    /// dashboard yields wss:// with both headers; a plain-HTTP LAN dashboard
    /// yields ws:// with the credentials silently omitted.
    func testCloudflareServiceTokenRidesOnlySecureWebSocketUpgrades() async throws {
        let credentials = CloudflareAccessCredentials(clientID: "ws-id", clientSecret: "ws-secret")

        let secureTransport = FakeTransport()
        let secureSocket = FakeSocket()
        secureTransport.nextSocket = { secureSocket }
        let secureClient = HermesClient(
            connection: HermesConnection(baseUrl: "https://hermes.example", ticket: "ticket"),
            cloudflareAccess: credentials,
            transportFactory: { secureTransport }
        )
        let secureConnect = Task { try? await secureClient.connect() }
        secureTransport.open(secureSocket)
        try await awaitCompletion(of: secureConnect, "the secure connect to complete")
        let secureRequest = try XCTUnwrap(secureTransport.requestsMade.first)
        XCTAssertEqual(secureRequest.url?.scheme, "wss")
        XCTAssertEqual(secureRequest.value(forHTTPHeaderField: "CF-Access-Client-Id"), "ws-id")
        XCTAssertEqual(secureRequest.value(forHTTPHeaderField: "CF-Access-Client-Secret"), "ws-secret")
        secureClient.disconnect()

        let plainTransport = FakeTransport()
        let plainSocket = FakeSocket()
        plainTransport.nextSocket = { plainSocket }
        let plainClient = HermesClient(
            connection: HermesConnection(baseUrl: "http://192.168.1.50:9119", ticket: "ticket"),
            cloudflareAccess: credentials,
            transportFactory: { plainTransport }
        )
        let plainConnect = Task { try? await plainClient.connect() }
        plainTransport.open(plainSocket)
        try await awaitCompletion(of: plainConnect, "the plain-HTTP connect to complete")
        let plainRequest = try XCTUnwrap(plainTransport.requestsMade.first)
        XCTAssertEqual(plainRequest.url?.scheme, "ws", "Local ws:// connectivity must remain supported")
        XCTAssertNil(plainRequest.value(forHTTPHeaderField: "CF-Access-Client-Id"))
        XCTAssertNil(plainRequest.value(forHTTPHeaderField: "CF-Access-Client-Secret"))
        plainClient.disconnect()
    }

    func testConcurrentConnectSupersedesPriorWithoutHanging() async throws {
        // A second connect() while the first is still mid-handshake must resume
        // the first's open continuation (via the teardown, mirroring disconnect),
        // so the first connect() throws instead of hanging forever.
        let transport = FakeTransport()
        let socketA = FakeSocket()
        let aResumed = Gate()
        socketA.onResume = { aResumed.signal() }
        transport.nextSocket = { socketA }
        let client = makeClient(transport: transport)

        let connectA = Task { try? await client.connect() }
        try await aResumed.wait("connect A to resume its socket (handshake pending)")  // connectA has installed A and is suspended in the handshake (A is never opened)

        let socketB = FakeSocket()
        transport.nextSocket = { socketB }
        let connectB = Task { try? await client.connect() }
        transport.open(socketB)
        try await awaitCompletion(of: connectB, "connect B to complete after the handshake")

        // If the continuation were leaked this would time out (boundedly) and
        // fail the test instead of hanging the run.
        try await awaitCompletion(of: connectA, "superseded connect A to unwind after connect B")
        XCTAssertTrue(client.isConnected)
        client.disconnect()
    }

    // MARK: - session.resume transport bound (issue #106)

    func testProductionTransportRaisesWebSocketMessageLimit() {
        // URLSessionWebSocketTask's platform default receive limit closes the
        // socket with close code 1009 as soon as a single message exceeds it,
        // which is how resuming large sessions used to disconnect Conduit in
        // a loop. The production transport must install the explicit bounded
        // 64 MiB limit on the real socket (4 MiB still closed it on a tool
        // result carrying a video).
        let transport = URLSessionWebSocketTransport()
        defer { transport.invalidate() }
        let request = URLRequest(url: URL(string: "wss://gateway.example/api/ws")!)
        let socket = transport.makeSocket(
            request: request,
            onOpen: { _ in },
            onCloseBeforeOpen: { _ in }
        )

        let task = socket as? URLSessionWebSocketTask
        XCTAssertNotNil(task, "The production transport must produce a URLSessionWebSocketTask")
        XCTAssertEqual(task?.maximumMessageSize, URLSessionWebSocketTransport.maximumMessageSize)
        XCTAssertEqual(URLSessionWebSocketTransport.maximumMessageSize, 64 * 1024 * 1024)
        XCTAssertNotEqual(
            URLSessionWebSocketTransport.maximumMessageSize,
            1_048_576,
            "The limit must not remain at the platform default"
        )
    }

    func testLegacyResumeUsesDedicatedTimeoutBudget() {
        // The legacy full-transcript resume carries the largest ordinary
        // payload in the app, so it gets the bounded-but-generous 60 s
        // budget; the compact resume rides the ordinary 30 s request
        // timeout (issue #106 follow-up).
        XCTAssertEqual(HermesClient.resumeTimeout(omitMessages: true), HermesClient.requestTimeout)
        XCTAssertEqual(HermesClient.requestTimeout, 30)
        XCTAssertEqual(HermesClient.resumeTimeout(omitMessages: false), HermesClient.legacyResumeTimeout)
        XCTAssertEqual(HermesClient.legacyResumeTimeout, 60)
        XCTAssertGreaterThan(HermesClient.legacyResumeTimeout, HermesClient.requestTimeout)
    }

    func testOpenSessionRequestsCompactResumeWithoutTranscriptPayload() async throws {
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete after the handshake")

        let sent = Gate()
        socket.onSend = { sent.signal() }
        let openTask = Task<SessionResumeResult, Error> { try await client.openSession("sess-large") }
        try await sent.wait("the session.resume request to be sent")

        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
        XCTAssertEqual(request["method"] as? String, "session.resume")
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["session_id"] as? String, "sess-large")
        XCTAssertEqual(
            params["omit_messages"] as? Bool,
            true,
            "The compact resume must ask the gateway to omit the persisted transcript"
        )
        XCTAssertEqual(params["cols"] as? Int, 96)
        XCTAssertEqual(params["source"] as? String, "desktop")

        let id = try XCTUnwrap(request["id"] as? Int)
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "result": [
                "session_id": "sess-large",
                "messages": [Any](),
                "info": ["running": false]
            ]
        ]
        socket.deliver(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)!)

        let result = try await awaitResult(of: openTask, "the compact session.resume response")
        XCTAssertTrue(result.messages.isEmpty, "The compact response must carry no transcript")
        XCTAssertEqual(result.sessionId, "sess-large")
        client.disconnect()
    }

    func testFindBotChatSessionSendsExactTitleLookupOnBotProfile() async throws {
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete after the handshake")

        let sent = Gate()
        socket.onSend = { sent.signal() }
        let lookupTask = Task<[BotChatLookupRow], Error> { try await client.findBotChatSession(profile: "atlas") }
        try await sent.wait("the canonical-chat lookup to be sent")

        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
        XCTAssertEqual(request["method"] as? String, "session.list")
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["profile"] as? String, "atlas", "the lookup rides the BOT's profile")
        XCTAssertEqual(params["title"] as? String, "Bot Chat")
        XCTAssertEqual(params["include_hidden"] as? Bool, true, "canonical chats are born hidden")
        XCTAssertEqual(params["limit"] as? Int, 200)

        let id = try XCTUnwrap(request["id"] as? Int)
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "result": [
                "sessions": [[
                    "id": "stored-1",
                    "resolved_id": "runtime-1",
                    "title": "Bot Chat",
                    "root_title": "Bot Chat"
                ]]
            ]
        ]
        socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)))

        let rows = try await awaitResult(of: lookupTask, "the canonical-chat lookup response")
        XCTAssertEqual(rows.count, 1)
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.id, "stored-1")
        XCTAssertEqual(row.resolvedID, "runtime-1")
        XCTAssertTrue(row.isCanonicalTitle())
        client.disconnect()
    }

    func testCreateBotChatSessionSendsHiddenCanonicalCreateParams() async throws {
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete after the handshake")

        let sent = Gate()
        socket.onSend = { sent.signal() }
        let createTask = Task<(sessionId: String, storedSessionId: String?), Error> {
            try await client.createBotChatSession(profile: "atlas")
        }
        try await sent.wait("the canonical chat create to be sent")

        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
        XCTAssertEqual(request["method"] as? String, "session.create")
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["profile"] as? String, "atlas")
        XCTAssertEqual(params["title"] as? String, "Bot Chat")
        XCTAssertEqual(params["hidden"] as? Bool, true, "the canonical chat is born hidden")
        XCTAssertEqual(
            params["follow_profile_config"] as? Bool,
            true,
            "the runtime must always follow the profile's CURRENT config"
        )
        XCTAssertEqual(params["cols"] as? Int, 96)
        XCTAssertEqual(params["source"] as? String, "desktop")

        let id = try XCTUnwrap(request["id"] as? Int)
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "result": [
                "session_id": "runtime-new",
                "stored_session_id": "stored-new"
            ]
        ]
        socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)))

        let created = try await awaitResult(of: createTask, "the canonical chat create response")
        XCTAssertEqual(created.sessionId, "runtime-new")
        XCTAssertEqual(created.storedSessionId, "stored-new")
        client.disconnect()
    }

    func testProjectRenameAndDeleteAddressTheProjectID() async throws {
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete after the handshake")

        for (method, expected) in [("projects.update", ["id": "p1", "name": "Renamed"]), ("projects.delete", ["id": "p1"])] {
            let sent = Gate()
            socket.onSend = { sent.signal() }
            let task = Task<Void, Error> {
                if method == "projects.update" {
                    try await client.renameProject("p1", name: "Renamed")
                } else {
                    try await client.deleteProject("p1")
                }
            }
            try await sent.wait("the \(method) request to be sent")

            let request = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
            )
            XCTAssertEqual(request["method"] as? String, method)
            let params = try XCTUnwrap(request["params"] as? [String: Any])
            for (key, value) in expected {
                XCTAssertEqual(params[key] as? String, value, "\(method) \(key)")
            }

            let id = try XCTUnwrap(request["id"] as? Int)
            let response: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": ["projects": []]]
            socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)))
            try await awaitResult(of: task, "the \(method) response")
        }
        client.disconnect()
    }

    func testMoveSessionWorkspaceSendsStoredKeyAndProjectFolder() async throws {
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete after the handshake")

        let sent = Gate()
        socket.onSend = { sent.signal() }
        client.noteSessionProfile("atlas", for: ["stored-1"])
        let moveTask = Task<String, Error> {
            try await client.moveSessionWorkspace("stored-1", cwd: "/work/skunkworks")
        }
        try await sent.wait("the workspace move to be sent")

        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
        XCTAssertEqual(request["method"] as? String, "session.workspace.move")
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["session_key"] as? String, "stored-1")
        XCTAssertEqual(params["cwd"] as? String, "/work/skunkworks")
        XCTAssertEqual(params["profile"] as? String, "atlas", "a Bot Chat opened under another profile moves in that one")

        let id = try XCTUnwrap(request["id"] as? Int)
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "result": ["cwd": "/srv/work/skunkworks", "branch": "main", "git_repo_root": "/srv/work/skunkworks"]
        ]
        socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)))

        let moved = try await awaitResult(of: moveTask, "the workspace move response")
        XCTAssertEqual(moved, "/srv/work/skunkworks", "the gateway's resolved folder wins")
        client.disconnect()
    }

    func testSetSessionTitleCarriesExplicitProfileWhenGiven() async throws {
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete after the handshake")

        let sent = Gate()
        socket.onSend = { sent.signal() }
        let titleTask = Task<Void, Error> {
            try await client.setSessionTitle("runtime-new", title: "Bot Chat", profile: "atlas")
        }
        try await sent.wait("the canonical title write to be sent")

        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
        XCTAssertEqual(request["method"] as? String, "session.title")
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["session_id"] as? String, "runtime-new")
        XCTAssertEqual(params["title"] as? String, "Bot Chat")
        XCTAssertEqual(
            params["profile"] as? String, "atlas",
            "the bot title write is self-describing about the profile it addresses"
        )

        let id = try XCTUnwrap(request["id"] as? Int)
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "result": ["title": "Bot Chat"]
        ]
        socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)))

        _ = try await titleTask.value
        client.disconnect()
    }

    func testProfileScopedResumeCarriesExplicitProfile() async throws {
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete after the handshake")

        let sent = Gate()
        socket.onSend = { sent.signal() }
        let openTask = Task<SessionResumeResult, Error> {
            try await client.openSession("runtime-1", profile: "atlas")
        }
        try await sent.wait("the profile-scoped session.resume to be sent")

        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
        XCTAssertEqual(request["method"] as? String, "session.resume")
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["session_id"] as? String, "runtime-1")
        XCTAssertEqual(
            params["profile"] as? String, "atlas",
            "a bot chat's resume must open the bot profile's state.db"
        )

        let id = try XCTUnwrap(request["id"] as? Int)
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "result": ["session_id": "runtime-1", "messages": [Any]()]
        ]
        socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)))

        _ = try await awaitResult(of: openTask, "the profile-scoped resume response")
        client.disconnect()
    }

    /// A gateway serving several profiles on one socket finds a Bot Chat
    /// only under the profile a request names, so the requests after the
    /// resume (the reasoning switch, the send) name the bot's profile too;
    /// unnamed, Hermes answered `config.set` with `not_found`. A resume
    /// that names no profile keeps it; one under the client's own forgets it.
    func testRequestsAfterABotChatResumeNameTheBotsProfile() async throws {
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport, profile: "analyst")
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete after the handshake")

        func lastRequest() throws -> [String: Any] {
            try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
            )
        }
        func answer(_ request: [String: Any], _ result: [String: Any]) throws {
            let id = try XCTUnwrap(request["id"] as? Int)
            let response: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": result]
            socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)))
        }

        func expectSend() -> Gate {
            let gate = Gate()
            socket.onSend = { gate.signal() }
            return gate
        }

        var sent = expectSend()
        let openTask = Task<SessionResumeResult, Error> {
            try await client.openSession("runtime-1", profile: "atlas")
        }
        try await sent.wait("the bot chat's session.resume to be sent")
        try answer(try lastRequest(), [
            "session_id": "runtime-1", "stored_session_id": "stored-1", "session_key": "key-1", "messages": [Any]()
        ])
        _ = try await awaitResult(of: openTask, "the bot chat's resume response")
        XCTAssertEqual(client.sessionProfile(for: "runtime-1"), "atlas")
        XCTAssertEqual(client.sessionProfile(for: "stored-1"), "atlas")
        XCTAssertEqual(client.sessionProfile(for: "key-1"), "atlas", "every stored-id spelling is noted")

        // A fresh client on the same dashboard (a reconnect, or a profile switch) keeps it.
        let successor = makeClient(transport: FakeTransport(), profile: "analyst")
        successor.inheritSessionProfiles(from: client)
        XCTAssertEqual(successor.sessionProfile(for: "runtime-1"), "atlas")

        sent = expectSend()
        let reasoningTask = Task { try await client.setReasoning("runtime-1", effort: "high") }
        try await sent.wait("the reasoning config.set to be sent")
        let reasoning = try lastRequest()
        XCTAssertEqual(reasoning["method"] as? String, "config.set")
        let reasoningParams = try XCTUnwrap(reasoning["params"] as? [String: Any])
        XCTAssertEqual(
            reasoningParams["profile"] as? String, "atlas",
            "the bot chat's reasoning switch names the bot's profile, not the client's"
        )
        try answer(reasoning, ["key": "reasoning", "value": "high"])
        try await reasoningTask.value

        // The Model sheet's approval mode writes the bot's profile too, and
        // takes the mode Hermes says is in force.
        sent = expectSend()
        let approvalTask = Task { try await client.setApprovalMode("runtime-1", mode: "smart") }
        try await sent.wait("the approval mode config.set to be sent")
        let approval = try lastRequest()
        let approvalParams = try XCTUnwrap(approval["params"] as? [String: Any])
        XCTAssertEqual(approvalParams["key"] as? String, "approvals.mode")
        XCTAssertEqual(approvalParams["value"] as? String, "smart")
        XCTAssertEqual(approvalParams["session_id"] as? String, "runtime-1")
        XCTAssertEqual(approvalParams["profile"] as? String, "atlas", "the bot's profile's mode is the one written")
        try answer(approval, ["key": "approvals.mode", "value": "Manual"])
        let applied = try await approvalTask.value
        XCTAssertEqual(applied, "manual", "Hermes' answer is the mode in force")

        // Another chat keeps the client's own scope.
        sent = expectSend()
        let otherTask = Task { try await client.setReasoning("runtime-2", effort: "low") }
        try await sent.wait("another chat's config.set to be sent")
        let other = try lastRequest()
        XCTAssertEqual((other["params"] as? [String: Any])?["profile"] as? String, "analyst")
        try answer(other, ["key": "reasoning", "value": "low"])
        try await otherTask.value

        // Opened again naming no profile (a branch's reconcile), the resume
        // goes to the bot's profile and keeps it.
        sent = expectSend()
        let reopenTask = Task<SessionResumeResult, Error> {
            try await client.openSession("runtime-1", profile: nil)
        }
        try await sent.wait("the unnamed session.resume to be sent")
        let reopen = try lastRequest()
        XCTAssertEqual((reopen["params"] as? [String: Any])?["profile"] as? String, "atlas")
        try answer(reopen, ["session_id": "runtime-1", "messages": [Any]()])
        _ = try await awaitResult(of: reopenTask, "the unnamed resume response")
        XCTAssertEqual(client.sessionProfile(for: "runtime-1"), "atlas")

        sent = expectSend()
        let afterTask = Task { try await client.setReasoning("runtime-1", effort: "low") }
        try await sent.wait("the config.set after the unnamed resume to be sent")
        let after = try lastRequest()
        XCTAssertEqual((after["params"] as? [String: Any])?["profile"] as? String, "atlas")
        try answer(after, ["key": "reasoning", "value": "low"])
        try await afterTask.value

        // A blank profile is no profile: the resume still goes to the bot's.
        sent = expectSend()
        let blankTask = Task<SessionResumeResult, Error> {
            try await client.openSession("runtime-1", profile: "  ")
        }
        try await sent.wait("the blank-profile session.resume to be sent")
        let blank = try lastRequest()
        XCTAssertEqual((blank["params"] as? [String: Any])?["profile"] as? String, "atlas")
        try answer(blank, ["session_id": "runtime-1", "messages": [Any]()])
        _ = try await awaitResult(of: blankTask, "the blank-profile resume response")
        XCTAssertEqual(client.sessionProfile(for: "runtime-1"), "atlas")

        // A branch of it is made in the bot's profile and keeps it, on a
        // socket without the session authority too (issue 2281).
        sent = expectSend()
        let branchTask = Task {
            try await client.branchSession(
                parentSessionId: "runtime-1",
                messages: [SessionBranchMessage(role: .user, content: "Hi"), SessionBranchMessage(role: .assistant, content: "Hello")],
                title: "Branch of Bot Chat",
                cwd: nil
            )
        }
        try await sent.wait("the branch's session.create to be sent")
        let branch = try lastRequest()
        XCTAssertEqual(branch["method"] as? String, "session.create")
        XCTAssertEqual(
            (branch["params"] as? [String: Any])?["profile"] as? String, "atlas",
            "the branch names its parent's profile, not the client's"
        )
        try answer(branch, ["session_id": "runtime-branch", "stored_session_id": "stored-branch"])
        _ = try await awaitResult(of: branchTask, "the branch's create response")
        XCTAssertEqual(client.sessionProfile(for: "runtime-branch"), "atlas")
        XCTAssertEqual(client.sessionProfile(for: "stored-branch"), "atlas")

        // Opened again under the client's own profile, it takes that scope.
        sent = expectSend()
        let ownTask = Task<SessionResumeResult, Error> {
            try await client.openSession("runtime-1", profile: "analyst")
        }
        try await sent.wait("the client-profile session.resume to be sent")
        try answer(try lastRequest(), ["session_id": "runtime-1", "messages": [Any]()])
        _ = try await awaitResult(of: ownTask, "the client-profile resume response")
        XCTAssertNil(client.sessionProfile(for: "runtime-1"))
        client.disconnect()
    }

    /// A connect card names its chat only as the `owner`: its answers go to
    /// the profile the chat was opened under, as the gateway finds the
    /// session there and nowhere else (4001 not_found on the default one).
    func testConnectCardAnswersNameTheOwnerChatsProfile() async throws {
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete after the handshake")

        func lastRequest() throws -> [String: Any] {
            try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
            )
        }
        func answer(_ request: [String: Any], _ result: [String: Any]) throws {
            let id = try XCTUnwrap(request["id"] as? Int)
            let response: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": result]
            socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)))
        }
        func expectSend() -> Gate {
            let gate = Gate()
            socket.onSend = { gate.signal() }
            return gate
        }

        var sent = expectSend()
        let openTask = Task<SessionResumeResult, Error> {
            try await client.openSession("runtime-1", profile: "beverly")
        }
        try await sent.wait("the other profile's session.resume to be sent")
        try answer(try lastRequest(), ["session_id": "runtime-1", "stored_session_id": "stored-1", "messages": [Any]()])
        _ = try await awaitResult(of: openTask, "the other profile's resume response")

        func expectProfile(_ method: String, _ profile: String?, _ call: @escaping () async throws -> Void) async throws {
            let sent = expectSend()
            let task = Task { try await call() }
            try await sent.wait("\(method) to be sent")
            let request = try lastRequest()
            XCTAssertEqual(request["method"] as? String, method)
            let params = try XCTUnwrap(request["params"] as? [String: Any])
            XCTAssertEqual(params["profile"] as? String, profile, "\(method) names the owner chat's profile")
            try answer(request, ["status": "ok"])
            try await task.value
        }
        try await expectProfile("connection.respond", "beverly") {
            try await client.respondToConnection(opID: "op-1", sessionId: "runtime-1", targets: [["name": "mac-contacts", "action": "approve"]])
        }
        try await expectProfile("connectors.connect", "beverly") {
            try await client.reissueConnection(sessionId: "runtime-1", name: "mac-contacts")
        }
        try await expectProfile("connectors.operation.wake", "beverly") {
            try await client.wakeConnection(opID: "op-1", sessionId: "stored-1")
        }
        // A chat of the client's own profile still names none.
        try await expectProfile("connection.respond", nil) {
            try await client.respondToConnection(opID: "op-2", sessionId: "runtime-own", continues: true)
        }
        client.disconnect()
    }

    func testExplicitProfileInParamsWinsOverClientScope() async throws {
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport, profile: "analyst")
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete after the handshake")

        let sent = Gate()
        socket.onSend = { sent.signal() }
        let lookupTask = Task<[BotChatLookupRow], Error> { try await client.findBotChatSession(profile: "atlas") }
        try await sent.wait("the lookup to be sent")

        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(
            params["profile"] as? String, "atlas",
            "a caller-supplied profile is explicit intent and must beat the client's default scope"
        )

        let id = try XCTUnwrap(request["id"] as? Int)
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "result": ["sessions": [Any]()]
        ]
        socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)))

        let rows = try await awaitResult(of: lookupTask, "the lookup response")
        XCTAssertTrue(rows.isEmpty)
        client.disconnect()
    }

    func testBotRosterDecodesProfilesListEnvelope() async throws {
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete after the handshake")

        let sent = Gate()
        socket.onSend = { sent.signal() }
        let rosterTask = Task<BotRosterSnapshot, Error> { try await client.botRoster() }
        try await sent.wait("the profiles.list probe to be sent")

        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
        XCTAssertEqual(request["method"] as? String, "profiles.list")

        let id = try XCTUnwrap(request["id"] as? Int)
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "result": [
                "bot_mode_protocol": true,
                "profiles": [[
                    "name": "atlas",
                    "display_name": "Atlas",
                    "canonical_session": [
                        "id": "stored-1",
                        "resolved_id": "runtime-1"
                    ]
                ]]
            ]
        ]
        socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)))

        let snapshot = try await awaitResult(of: rosterTask, "the profiles.list response")
        XCTAssertTrue(snapshot.supportsBotProtocol)
        XCTAssertEqual(snapshot.bots.map(\.name), ["atlas"])
        let bot = try XCTUnwrap(snapshot.bots.first)
        XCTAssertEqual(bot.canonicalSessionID, "stored-1")
        client.disconnect()
    }

    func testSessionTitleReadIsSelfDescribingAboutProfile() async throws {
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete after the handshake")

        let sent = Gate()
        socket.onSend = { sent.signal() }
        let titleTask = Task<String?, Error> {
            try await client.sessionTitle("runtime-1", profile: "atlas")
        }
        try await sent.wait("the session.title read to be sent")

        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
        XCTAssertEqual(request["method"] as? String, "session.title")
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["session_id"] as? String, "runtime-1")
        XCTAssertEqual(
            params["profile"] as? String, "atlas",
            "the bot title read is self-describing about the profile it addresses"
        )

        let id = try XCTUnwrap(request["id"] as? Int)
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "result": ["title": "Bot Chat"]
        ]
        socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)))

        let title = try await awaitResult(of: titleTask, "the session.title response")
        XCTAssertEqual(title, "Bot Chat")
        client.disconnect()
    }

    func testAJobLivenessProbeOnTheDashboardReadsOnlyItsTitle() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        defer { client.disconnect() }
        let count = socket.sentTexts.count
        let probe = Task<Bool?, Error> { try await client.sessionRunning("rt-job", profile: "fam") }
        let params = try await answerRequest(on: socket, after: count, method: "session.title", result: ["title": "Router"])
        let running = try await awaitResult(of: probe, "the read-only job probe")

        XCTAssertNil(running, "a title proves existence, not whether its turn runs")
        XCTAssertEqual(params["session_id"] as? String, "rt-job")
        XCTAssertEqual(params["profile"] as? String, "fam")
        XCTAssertEqual(Set(params.keys), ["session_id", "profile"], "never resume or rebind the chat")
    }

    func testAJobLivenessProbeOnTheAuthorityRequiresAnExplicitRunningFlag() async throws {
        let cases: [([String: Any], Bool?)] = [
            (["running": true], true), (["running": false], false),
            (["info": ["running": false]], false), (["status": "idle", "title": "Router"], nil),
        ]
        for (answer, expected) in cases {
            let (client, socket) = try await authorityClient()
            defer { client.disconnect() }
            let count = socket.sentTexts.count
            let probe = Task<Bool?, Error> { try await client.sessionRunning("rt-job", profile: "fam") }
            let params = try await answerRequest(on: socket, after: count, method: "session.info", result: answer)
            let running = try await awaitResult(of: probe, "the authority job probe")

            XCTAssertEqual(running, expected)
            XCTAssertEqual(params["session_id"] as? String, "rt-job")
            XCTAssertEqual(params["profile"] as? String, "fam")
            XCTAssertEqual(Set(params.keys), ["session_id", "profile"])
        }
    }

    func testAJobLivenessProbePreservesSessionNotFoundOnBothGateways() async throws {
        for authority in [false, true] {
            let (client, socket) = try await (authority ? authorityClient() : connectedClientForServerRequests())
            defer { client.disconnect() }
            let count = socket.sentTexts.count
            let probe = Task<Bool?, Error> { try await client.sessionRunning("rt-gone", profile: "fam") }
            try await answerRequest(on: socket, after: count, method: authority ? "session.info" : "session.title",
                                    error: ["code": 4001, "message": "session not found"])
            do {
                _ = try await awaitResult(of: probe, "the missing-session refusal")
                XCTFail("a missing session must remain distinguishable from an unknown running state")
            } catch {
                XCTAssertTrue(HermesClient.isSessionNotFoundError(error))
            }
        }
    }

    func testSessionTitleReadOmitsProfileForOrdinarySessions() async throws {
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete after the handshake")

        let sent = Gate()
        socket.onSend = { sent.signal() }
        let titleTask = Task<String?, Error> {
            try await client.sessionTitle("ordinary-1")
        }
        try await sent.wait("the session.title read to be sent")

        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["session_id"] as? String, "ordinary-1")
        XCTAssertNil(
            params["profile"],
            "ordinary sessions keep the session-scoped default and carry no profile field"
        )

        let id = try XCTUnwrap(request["id"] as? Int)
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "result": ["title": "Fresh"]
        ]
        socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)))

        let title = try await awaitResult(of: titleTask, "the session.title response")
        XCTAssertEqual(title, "Fresh")
        client.disconnect()
    }

    func testOpenSessionLegacyCarriesTranscriptInResponse() async throws {
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete after the handshake")

        let sent = Gate()
        socket.onSend = { sent.signal() }
        let openTask = Task<SessionResumeResult, Error> { try await client.openSessionLegacy("sess-full") }
        try await sent.wait("the legacy session.resume request to be sent")

        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["session_id"] as? String, "sess-full")
        XCTAssertNil(params["omit_messages"], "The legacy resume must not suppress the transcript")
        XCTAssertEqual(
            params["inline_images"] as? Bool, false,
            "The transcript leaves out the copy of every picture stored in it (#652)"
        )

        let id = try XCTUnwrap(request["id"] as? Int)
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "result": [
                "session_id": "sess-full",
                "messages": [
                    ["role": "user", "content": "Hello", "timestamp": "2026-09-01T10:00:00Z"],
                    ["role": "assistant", "content": "Hi there", "timestamp": "2026-09-01T10:00:05Z"]
                ],
                "info": ["running": false]
            ]
        ]
        socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)))

        let result = try await awaitResult(of: openTask, "the legacy session.resume response")
        XCTAssertEqual(result.messages.map({ $0.role }), [.user, .assistant])
        XCTAssertEqual(result.messages.first?.content, "Hello")
        XCTAssertEqual(result.messages.first?.timestamp, "2026-09-01T10:00:00Z")
        client.disconnect()
    }

    func testLegacyResumeAppliesDisplayProjectionToPersistedRows() async throws {
        // REST hydration and the legacy `session.resume` transcript must
        // enforce the same Hermes display contract: synthetic rows tagged
        // with `display_kind` never become human user bubbles, and hidden
        // scaffolding disappears entirely.
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete after the handshake")

        let sent = Gate()
        socket.onSend = { sent.signal() }
        let openTask = Task<SessionResumeResult, Error> { try await client.openSessionLegacy("sess-display") }
        try await sent.wait("the legacy session.resume request to be sent")

        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
        let id = try XCTUnwrap(request["id"] as? Int)
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "result": [
                "session_id": "sess-display",
                "messages": [
                    ["role": "user", "content": "Ship the release.", "timestamp": "2026-09-01T10:00:00Z"],
                    [
                        "role": "user",
                        "content": "INTERNAL MODEL SCAFFOLD — do not render",
                        "display_kind": "hidden",
                        "timestamp": "2026-09-01T10:00:01Z"
                    ],
                    [
                        "role": "user",
                        "content": "[System note: Your previous turn was interrupted mid-run. Continuing.]",
                        "display_kind": "auto_continue",
                        "timestamp": "2026-09-01T10:00:02Z"
                    ],
                    [
                        "role": "user",
                        "content": "Background delegation report scaffold",
                        "display_kind": "async_delegation_complete",
                        "display_metadata": ["task_count": 2],
                        "timestamp": "2026-09-01T10:00:03Z"
                    ]
                ],
                "info": ["running": false]
            ]
        ]
        socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)))

        let result = try await awaitResult(of: openTask, "the legacy session.resume response")
        XCTAssertEqual(result.messages.map({ $0.role }), [.user, .system, .system])
        XCTAssertEqual(
            result.messages.map { $0.content },
            ["Ship the release.", "Resumed interrupted turn", "2 background agents finished"]
        )
        client.disconnect()
    }

    // MARK: - Delegate agent controls (#820)

    /// Runs one client call against a fake gateway that answers `result`,
    /// returning the request it sent and what the call returned.
    private func capturedCall<T: Sendable>(
        result: [String: Any],
        file: StaticString = #filePath,
        line: UInt = #line,
        _ call: @escaping @Sendable (HermesClient) async throws -> T
    ) async throws -> (request: [String: Any], value: T) {
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete", file: file, line: line)

        let sent = Gate()
        socket.onSend = { sent.signal() }
        let callTask = Task<T, Error> { try await call(client) }
        try await sent.wait("the request to be sent", file: file, line: line)

        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last, file: file, line: line).utf8)) as? [String: Any],
            file: file,
            line: line
        )
        let id = try XCTUnwrap(request["id"] as? Int, file: file, line: line)
        let response: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": result]
        socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)))

        let value = try await awaitResult(of: callTask, "the response", file: file, line: line)
        client.disconnect()
        return (request, value)
    }

    func testSteerSubagentAddressesTheAgentAndReadsQueued() async throws {
        let (request, queued) = try await capturedCall(result: ["status": "queued", "subagent_id": "sa-1", "text": "use the cache"]) {
            try await $0.steerSubagent(sessionId: "s1", subagentId: "sa-1", text: "use the cache")
        }
        XCTAssertEqual(request["method"] as? String, "subagent.steer")
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["session_id"] as? String, "s1")
        XCTAssertEqual(params["subagent_id"] as? String, "sa-1")
        XCTAssertEqual(params["text"] as? String, "use the cache")
        XCTAssertTrue(queued)

        let (_, rejected) = try await capturedCall(result: ["status": "rejected", "subagent_id": "sa-1"]) {
            try await $0.steerSubagent(sessionId: "s1", subagentId: "sa-1", text: "x")
        }
        XCTAssertFalse(rejected, "A rejected steer means the agent isn't running")

        do {
            _ = try await capturedCall(result: ["status": "delivered"]) {
                try await $0.steerSubagent(sessionId: "s1", subagentId: "sa-1", text: "x")
            }
            XCTFail("An unknown status must not read as a rejection")
        } catch HermesError.invalidResponse {}
    }

    func testInterruptSubagentReportsWhetherHermesFoundIt() async throws {
        let (request, found) = try await capturedCall(result: ["found": true, "subagent_id": "sa-1"]) {
            try await $0.interruptSubagent(sessionId: "s1", subagentId: "sa-1")
        }
        XCTAssertEqual(request["method"] as? String, "subagent.interrupt")
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["session_id"] as? String, "s1")
        XCTAssertEqual(params["subagent_id"] as? String, "sa-1")
        XCTAssertTrue(found)

        let (_, missing) = try await capturedCall(result: ["found": false, "subagent_id": "sa-1"]) {
            try await $0.interruptSubagent(sessionId: "s1", subagentId: "sa-1")
        }
        XCTAssertFalse(missing)

        do {
            _ = try await capturedCall(result: ["subagent_id": "sa-1"]) {
                try await $0.interruptSubagent(sessionId: "s1", subagentId: "sa-1")
            }
            XCTFail("A reply without found must not read as not found")
        } catch HermesError.invalidResponse {}
    }

    func testTailSubagentDecodesTheTranscriptEnd() async throws {
        let (request, tail) = try await capturedCall(result: ["subagent_id": "sa-1", "available": true, "text": "reading files\n", "truncated": true]) {
            try await $0.tailSubagent(sessionId: "s1", subagentId: "sa-1")
        }
        XCTAssertEqual(request["method"] as? String, "subagent.tail")
        XCTAssertEqual(tail, SubagentTail(available: true, text: "reading files\n", truncated: true))

        let (_, empty) = try await capturedCall(result: ["subagent_id": "sa-1", "available": false, "text": "", "truncated": false]) {
            try await $0.tailSubagent(sessionId: "s1", subagentId: "sa-1")
        }
        XCTAssertFalse(empty.available)
    }

    func testDelegationPauseReadsAndSetsTheSpawnPause() async throws {
        let (statusRequest, paused) = try await capturedCall(result: ["active": [], "paused": true, "max_spawn_depth": 2, "max_concurrent_children": 3]) {
            try await $0.delegationPaused()
        }
        XCTAssertEqual(statusRequest["method"] as? String, "delegation.status")
        XCTAssertTrue(paused)

        let (pauseRequest, state) = try await capturedCall(result: ["paused": false]) {
            try await $0.setDelegationPaused(false)
        }
        XCTAssertEqual(pauseRequest["method"] as? String, "delegation.pause")
        let params = try XCTUnwrap(pauseRequest["params"] as? [String: Any])
        XCTAssertEqual(params["paused"] as? Bool, false, "Unpausing must send paused: false, since Hermes defaults to pausing")
        XCTAssertFalse(state)
    }

    func testCredentialVaultCallsSendWhatHermesTakesAndReadItsMetadata() async throws {
        let (listRequest, items) = try await capturedCall(result: ["items": [
            ["id": "a1", "kind": "login", "label": "github.com", "origin": "https://github.com", "created_at": "2026-11-07T19:22:43.888123+00:00", "identifier": "me@example.com", "identifier_type": "email", "has_otp": true, "backend": "local"],
            ["id": "b2", "kind": "payment", "label": "Visa", "origin": NSNull(), "created_at": "2026-11-06T08:00:00+00:00", "backend": "bitwarden"],
            ["kind": "login", "label": "no id"],
        ] as [[String: Any]]]) {
            try await $0.vaultItems()
        }
        XCTAssertEqual(listRequest["method"] as? String, "vault.list")
        XCTAssertEqual(items.map(\.id), ["a1", "b2"], "A row without an id can't be removed and is left out")
        XCTAssertEqual(items[0].identifier, "me@example.com")
        XCTAssertTrue(items[0].hasOTP)
        XCTAssertTrue(items[0].isLocal)
        XCTAssertNotNil(items[0].createdAt, "Python's microseconds still parse")
        XCTAssertNil(items[0].shownOrigin, "A login named for its host doesn't repeat it")
        XCTAssertFalse(items[1].isLocal)
        XCTAssertNil(items[1].origin)

        let (sourcesRequest, sources) = try await capturedCall(result: ["sources": [
            ["name": "local", "display_name": "Hermes vault", "enabled": true, "needs_unlock": false, "unlocked": true, "installed": true],
            ["name": "bitwarden", "display_name": "Bitwarden", "enabled": true, "needs_unlock": true, "unlocked": false, "installed": true],
        ] as [[String: Any]]]) {
            try await $0.vaultSources()
        }
        XCTAssertEqual(sourcesRequest["method"] as? String, "vault.sources")
        XCTAssertEqual(CredentialVaultSnapshot(items: [], sources: sources).managers.map(\.name), ["bitwarden"])

        let (addRequest, id) = try await capturedCall(result: ["id": "c3"]) {
            try await $0.addVaultItem(kind: "login", label: "GitHub", origin: "https://github.com", secret: ["identifier_type": "email", "identifier": "me@example.com", "password": "hunter2"])
        }
        XCTAssertEqual(addRequest["method"] as? String, "vault.add")
        let addParams = try XCTUnwrap(addRequest["params"] as? [String: Any])
        XCTAssertEqual(addParams["kind"] as? String, "login")
        XCTAssertEqual(addParams["origin"] as? String, "https://github.com")
        XCTAssertEqual((addParams["secret"] as? [String: Any])?["password"] as? String, "hunter2")
        XCTAssertEqual(id, "c3")

        let (updateRequest, _) = try await capturedCall(result: ["id": "a1"]) {
            try await $0.updateVaultItem(id: "a1", revision: 2, label: "Work", origin: nil, secret: ["identifier": "me"])
        }
        XCTAssertEqual(updateRequest["method"] as? String, "vault.update")
        let updateParams = try XCTUnwrap(updateRequest["params"] as? [String: Any])
        XCTAssertEqual(updateParams["id"] as? String, "a1")
        XCTAssertEqual(updateParams["label"] as? String, "Work")
        XCTAssertEqual(updateParams["origin"] as? String, "", "An empty site removes the saved one")
        XCTAssertEqual(updateParams["expected_revision"] as? Int, 2)
        XCTAssertEqual(updateParams["secret"] as? [String: String], ["identifier": "me"])

        let (removeRequest, removed) = try await capturedCall(result: ["removed": true]) {
            try await $0.removeVaultItem(id: "a1")
        }
        XCTAssertEqual(removeRequest["method"] as? String, "vault.remove")
        XCTAssertEqual((removeRequest["params"] as? [String: Any])?["id"] as? String, "a1")
        XCTAssertTrue(removed)

        let (setRequest, _) = try await capturedCall(result: ["name": "bitwarden", "enabled": false]) {
            try await $0.setVaultSource("bitwarden", enabled: false)
        }
        XCTAssertEqual(setRequest["method"] as? String, "vault.source.set")
        XCTAssertEqual((setRequest["params"] as? [String: Any])?["enabled"] as? Bool, false)

        let (unlockRequest, _) = try await capturedCall(result: ["name": "bitwarden", "unlocked": true]) {
            try await $0.unlockVaultSource("bitwarden", password: "master")
        }
        XCTAssertEqual(unlockRequest["method"] as? String, "vault.unlock")
        XCTAssertEqual((unlockRequest["params"] as? [String: Any])?["password"] as? String, "master")

        let (lockRequest, _) = try await capturedCall(result: ["locked": true]) {
            try await $0.lockVaultSource("bitwarden")
        }
        XCTAssertEqual(lockRequest["method"] as? String, "vault.lock")
        XCTAssertEqual((lockRequest["params"] as? [String: Any])?["name"] as? String, "bitwarden")
    }

    // MARK: - prompt.submit outcome + session.active_list probe

    func testSendPromptReturnsTypedOutcomeFromGatewayStatus() async throws {
        // Upstream `prompt.submit` never rejects a busy session: it applies
        // the configured busy policy and reports steered/redirected/queued.
        // The client must surface that status instead of discarding it.
        for (gatewayStatus, expected) in [
            ("streaming", PromptSubmissionOutcome.accepted),
            ("steered", PromptSubmissionOutcome.steered),
            ("redirected", PromptSubmissionOutcome.redirected),
            ("queued", PromptSubmissionOutcome.queued)
        ] {
            let transport = FakeTransport()
            let socket = FakeSocket()
            transport.nextSocket = { socket }
            let client = makeClient(transport: transport)
            let connectTask = Task { try? await client.connect() }
            transport.open(socket)
            try await awaitCompletion(of: connectTask, "connect() to complete")

            let sent = Gate()
            socket.onSend = { sent.signal() }
            let submitTask = Task<PromptSubmissionOutcome, Error> {
                try await client.sendPrompt("sess-1", text: "Hello")
            }
            try await sent.wait("the prompt.submit request to be sent")

            let request = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
            )
            XCTAssertEqual(request["method"] as? String, "prompt.submit")
            let params = try XCTUnwrap(request["params"] as? [String: Any])
            XCTAssertEqual(params["session_id"] as? String, "sess-1")

            let id = try XCTUnwrap(request["id"] as? Int)
            let response: [String: Any] = [
                "jsonrpc": "2.0",
                "id": id,
                "result": ["status": gatewayStatus]
            ]
            socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)))

            let outcome = try await awaitResult(of: submitTask, "the prompt.submit response")
            XCTAssertEqual(outcome, expected)
            client.disconnect()
        }
    }

    func testSpokenTurnMarksVoiceTurnAndDropsItWhenTheGatewayRefusesTheKey() async throws {
        // Hermes routes `voice_turn: true` to `auxiliary.voice_chat`. A
        // gateway from before that slot rejects unknown keys with 4000
        // before running anything: the turn is resent once without the key,
        // and later spoken turns stop sending it.
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete")

        func nextRequest(_ phase: String, after send: () -> Void) async throws -> [String: Any] {
            let sent = Gate()
            socket.onSend = { sent.signal() }
            send()
            try await sent.wait(phase)
            return try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
            )
        }
        func deliver(_ response: [String: Any]) throws {
            socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)))
        }

        var submitTask: Task<PromptSubmissionOutcome, Error>?
        let first = try await nextRequest("the voice prompt.submit") {
            submitTask = Task { try await client.sendPrompt("sess-1", text: "Hi", surface: "voice-live", voiceTurn: true) }
        }
        var params = try XCTUnwrap(first["params"] as? [String: Any])
        XCTAssertEqual(params["voice_turn"] as? Bool, true)
        XCTAssertEqual(params["surface"] as? String, "voice-live")

        let firstID = try XCTUnwrap(first["id"] as? Int)
        let retry = try await nextRequest("the resend without voice_turn") {
            try? deliver([
                "jsonrpc": "2.0", "id": firstID,
                "error": [
                    "code": 4000,
                    "message": "invalid params for prompt.submit: voice_turn: Extra inputs are not permitted — the client and the Hermes backend are out of sync (different versions); run `hermes update` and restart both"
                ]
            ])
        }
        params = try XCTUnwrap(retry["params"] as? [String: Any])
        XCTAssertNil(params["voice_turn"])
        XCTAssertEqual(params["surface"] as? String, "voice-live")
        try deliver(["jsonrpc": "2.0", "id": try XCTUnwrap(retry["id"] as? Int), "result": ["status": "streaming"]])
        let outcome = try await awaitResult(of: try XCTUnwrap(submitTask), "the resent prompt.submit response")
        XCTAssertEqual(outcome, .accepted)

        let later = try await nextRequest("a later voice prompt.submit") {
            submitTask = Task { try await client.sendPrompt("sess-1", text: "Again", surface: "voice-live", voiceTurn: true) }
        }
        params = try XCTUnwrap(later["params"] as? [String: Any])
        XCTAssertNil(params["voice_turn"])
        try deliver(["jsonrpc": "2.0", "id": try XCTUnwrap(later["id"] as? Int), "result": ["status": "streaming"]])
        _ = try await awaitResult(of: try XCTUnwrap(submitTask), "the later prompt.submit response")
        client.disconnect()
    }

    func testASendRefusedForAConnectionThatNeverOpenedTheChatResumesItAndGoesAgain() async throws {
        // Hermes 0.23.6 takes a turn only from a connection that resumed the
        // chat; a new socket after a reconnect is refused "resume required"
        // and the message was lost (notifier issue 1433). The client resumes
        // the chat on this socket and sends the same message once more.
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete")
        // The session authority, which admits a send by its submission id.
        client.setSessionAuthorityForTesting(true)

        func nextRequest(_ phase: String, after send: () -> Void) async throws -> [String: Any] {
            let sent = Gate()
            socket.onSend = { sent.signal() }
            send()
            try await sent.wait(phase)
            return try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
            )
        }
        func deliver(_ response: [String: Any]) throws {
            socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)))
        }
        let refusal: [String: Any] = [
            "code": 4001, "message": "permission_denied",
            "data": ["reason": "permission_denied", "field": "subscription", "detail": "resume required"]
        ]

        var submitTask: Task<PromptSubmissionOutcome, Error>?
        let first = try await nextRequest("the prompt.submit") {
            submitTask = Task { try await client.sendPrompt("sess-1", text: "Still there?") }
        }
        XCTAssertEqual(first["method"] as? String, "prompt.submit")
        let resume = try await nextRequest("the session.resume on this socket") {
            try? deliver(["jsonrpc": "2.0", "id": try! XCTUnwrap(first["id"] as? Int), "error": refusal])
        }
        XCTAssertEqual(resume["method"] as? String, "session.resume")
        let resumeParams = try XCTUnwrap(resume["params"] as? [String: Any])
        XCTAssertEqual(resumeParams["session_id"] as? String, "sess-1")
        XCTAssertEqual(resumeParams["omit_messages"] as? Bool, true)
        let again = try await nextRequest("the same prompt.submit again") {
            try? deliver([
                "jsonrpc": "2.0", "id": try! XCTUnwrap(resume["id"] as? Int),
                "result": ["session_id": "sess-1", "running": false, "messages": []]
            ])
        }
        XCTAssertEqual(again["method"] as? String, "prompt.submit")
        let firstParams = try XCTUnwrap(first["params"] as? [String: Any])
        let againParams = try XCTUnwrap(again["params"] as? [String: Any])
        XCTAssertEqual(againParams["text"] as? String, "Still there?")
        XCTAssertNotNil(firstParams["submission_id"] as? String)
        XCTAssertEqual(againParams["submission_id"] as? String, firstParams["submission_id"] as? String,
                       "The same message under the same id, so it can never run twice")
        try deliver(["jsonrpc": "2.0", "id": try XCTUnwrap(again["id"] as? Int), "result": ["status": "streaming"]])
        let outcome = try await awaitResult(of: try XCTUnwrap(submitTask), "the resent prompt.submit response")
        XCTAssertEqual(outcome, .accepted)

        // Refused again after the resume: that refusal stands, with no third send.
        let later = try await nextRequest("a later prompt.submit") {
            submitTask = Task { try await client.sendPrompt("sess-1", text: "Hello?") }
        }
        let laterResume = try await nextRequest("its session.resume") {
            try? deliver(["jsonrpc": "2.0", "id": try! XCTUnwrap(later["id"] as? Int), "error": refusal])
        }
        let laterAgain = try await nextRequest("its one resend") {
            try? deliver([
                "jsonrpc": "2.0", "id": try! XCTUnwrap(laterResume["id"] as? Int),
                "result": ["session_id": "sess-1", "running": false, "messages": []]
            ])
        }
        try deliver(["jsonrpc": "2.0", "id": try XCTUnwrap(laterAgain["id"] as? Int), "error": refusal])
        do {
            _ = try await awaitResult(of: try XCTUnwrap(submitTask), "the second refusal")
            XCTFail("A refusal after the resume stands")
        } catch let error as RpcError {
            XCTAssertTrue(error.asksForResume)
        }
        XCTAssertEqual(socket.sentTexts.filter { $0.contains("\"prompt.submit\"") }.count, 4)
        client.disconnect()
    }

    func testALongPastesTitlePreviewIsDroppedWhenTheGatewayRefusesTheKey() async throws {
        // A message holding a long paste carries Desktop's `title_preview`
        // (#1515). A Hermes from before it refuses unknown keys with 4000:
        // the prompt is resent once without it, and later sends leave it out.
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete")

        func nextRequest(_ phase: String, after send: () -> Void) async throws -> [String: Any] {
            let sent = Gate()
            socket.onSend = { sent.signal() }
            send()
            try await sent.wait(phase)
            return try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
            )
        }
        func deliver(_ response: [String: Any]) throws {
            socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)))
        }

        var submitTask: Task<PromptSubmissionOutcome, Error>?
        let first = try await nextRequest("the prompt.submit with a title preview") {
            submitTask = Task { try await client.sendPrompt("sess-1", text: "@file:a.txt", titlePreview: "Stack trace") }
        }
        var params = try XCTUnwrap(first["params"] as? [String: Any])
        XCTAssertEqual(params["title_preview"] as? String, "Stack trace")

        let firstID = try XCTUnwrap(first["id"] as? Int)
        let retry = try await nextRequest("the resend without title_preview") {
            try? deliver([
                "jsonrpc": "2.0", "id": firstID,
                "error": [
                    "code": 4000,
                    "message": "invalid params for prompt.submit: title_preview: Extra inputs are not permitted"
                ]
            ])
        }
        params = try XCTUnwrap(retry["params"] as? [String: Any])
        XCTAssertNil(params["title_preview"])
        XCTAssertEqual(params["text"] as? String, "@file:a.txt")
        try deliver(["jsonrpc": "2.0", "id": try XCTUnwrap(retry["id"] as? Int), "result": ["status": "streaming"]])
        let outcome = try await awaitResult(of: try XCTUnwrap(submitTask), "the resent prompt.submit response")
        XCTAssertEqual(outcome, .accepted)

        let later = try await nextRequest("a later prompt.submit with a title preview") {
            submitTask = Task { try await client.sendPrompt("sess-1", text: "@file:b.txt", titlePreview: "More") }
        }
        params = try XCTUnwrap(later["params"] as? [String: Any])
        XCTAssertNil(params["title_preview"])
        try deliver(["jsonrpc": "2.0", "id": try XCTUnwrap(later["id"] as? Int), "result": ["status": "streaming"]])
        _ = try await awaitResult(of: try XCTUnwrap(submitTask), "the later prompt.submit response")
        client.disconnect()
    }

    func testASpokenTurnWithAPasteDropsEachKeyAnOldGatewayRefuses() async throws {
        // A Hermes from before both `voice_turn` and `title_preview` refuses
        // one key per answer: each refused key goes and the turn is resent,
        // so a spoken turn carrying a paste still sends (#1515 review).
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete")

        func nextRequest(_ phase: String, after send: () -> Void) async throws -> [String: Any] {
            let sent = Gate()
            socket.onSend = { sent.signal() }
            send()
            try await sent.wait(phase)
            return try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
            )
        }
        func refuse(_ request: [String: Any], key: String) throws {
            let response: [String: Any] = [
                "jsonrpc": "2.0", "id": try XCTUnwrap(request["id"] as? Int),
                "error": ["code": 4000, "message": "invalid params for prompt.submit: \(key): Extra inputs are not permitted"]
            ]
            socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)))
        }

        var submitTask: Task<PromptSubmissionOutcome, Error>?
        let first = try await nextRequest("the spoken prompt.submit") {
            submitTask = Task {
                try await client.sendPrompt("sess-1", text: "@file:a.txt", surface: "voice-live", voiceTurn: true, titlePreview: "Log")
            }
        }
        var params = try XCTUnwrap(first["params"] as? [String: Any])
        XCTAssertEqual(params["voice_turn"] as? Bool, true)
        XCTAssertEqual(params["title_preview"] as? String, "Log")

        let second = try await nextRequest("the resend without voice_turn") { try? refuse(first, key: "voice_turn") }
        params = try XCTUnwrap(second["params"] as? [String: Any])
        XCTAssertNil(params["voice_turn"])
        XCTAssertEqual(params["title_preview"] as? String, "Log")

        let third = try await nextRequest("the resend without title_preview") { try? refuse(second, key: "title_preview") }
        params = try XCTUnwrap(third["params"] as? [String: Any])
        XCTAssertNil(params["voice_turn"])
        XCTAssertNil(params["title_preview"])
        XCTAssertEqual(params["surface"] as? String, "voice-live")
        let accepted: [String: Any] = ["jsonrpc": "2.0", "id": try XCTUnwrap(third["id"] as? Int), "result": ["status": "streaming"]]
        socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: accepted), encoding: .utf8)))
        let outcome = try await awaitResult(of: try XCTUnwrap(submitTask), "the twice-resent prompt.submit response")
        XCTAssertEqual(outcome, .accepted)
        client.disconnect()
    }

    func testQueueMarksQueuedAndNeverResendsWithoutIt() async throws {
        // Queue (#842) carries `queued: true`: Hermes keeps the message as
        // the next turn. A gateway that refuses the key fails the send
        // rather than getting it without, which would steer or interrupt,
        // and later Queue sends fail at once. Ordinary sends never carry it.
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete")

        func nextRequest(_ phase: String, after send: () -> Void) async throws -> [String: Any] {
            let sent = Gate()
            socket.onSend = { sent.signal() }
            send()
            try await sent.wait(phase)
            return try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
            )
        }
        func deliver(_ response: [String: Any]) throws {
            socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)))
        }

        var submitTask: Task<PromptSubmissionOutcome, Error>?
        let plain = try await nextRequest("an ordinary prompt.submit") {
            submitTask = Task { try await client.sendPrompt("sess-1", text: "Hi") }
        }
        XCTAssertNil(try XCTUnwrap(plain["params"] as? [String: Any])["queued"])
        try deliver(["jsonrpc": "2.0", "id": try XCTUnwrap(plain["id"] as? Int), "result": ["status": "streaming"]])
        _ = try await awaitResult(of: try XCTUnwrap(submitTask), "the ordinary prompt.submit response")

        let first = try await nextRequest("a queued prompt.submit") {
            submitTask = Task { try await client.sendPrompt("sess-1", text: "Next", queued: true) }
        }
        XCTAssertEqual(try XCTUnwrap(first["params"] as? [String: Any])["queued"] as? Bool, true)
        try deliver(["jsonrpc": "2.0", "id": try XCTUnwrap(first["id"] as? Int), "result": ["status": "queued"]])
        let outcome = try await awaitResult(of: try XCTUnwrap(submitTask), "the queued prompt.submit response")
        XCTAssertEqual(outcome, .queued)

        let refused = try await nextRequest("a queued prompt.submit to a gateway without the key") {
            submitTask = Task { try await client.sendPrompt("sess-1", text: "Again", queued: true) }
        }
        let sentBefore = socket.sentTexts.count
        try deliver([
            "jsonrpc": "2.0", "id": try XCTUnwrap(refused["id"] as? Int),
            "error": [
                "code": 4000,
                "message": "invalid params for prompt.submit: queued: Extra inputs are not permitted"
            ]
        ])
        do {
            _ = try await awaitResult(of: try XCTUnwrap(submitTask), "the refused prompt.submit")
            XCTFail("A refused Queue must not be sent another way")
        } catch is HermesClient.QueueUnsupportedError {}
        XCTAssertEqual(socket.sentTexts.count, sentBefore, "Nothing is resent without the key")

        do {
            _ = try await client.sendPrompt("sess-1", text: "Once more", queued: true)
            XCTFail("Later Queue sends fail at once")
        } catch is HermesClient.QueueUnsupportedError {}
        XCTAssertEqual(socket.sentTexts.count, sentBefore)
        client.disconnect()
    }

    func testUnknownParamRefusalMatchesOnlyTheNamedKey() {
        XCTAssertTrue(RpcError(code: 4000, message: "invalid params for prompt.submit: voice_turn: Extra inputs are not permitted").refusesUnknownParam("voice_turn"))
        XCTAssertFalse(RpcError(code: 4000, message: "invalid params for prompt.submit: surface: Extra inputs are not permitted").refusesUnknownParam("voice_turn"))
        XCTAssertFalse(RpcError(code: 4090, message: "voice_turn busy").refusesUnknownParam("voice_turn"))
        // The session authority's contract refusal names the keys in data.fields.
        XCTAssertTrue(RpcError(code: 4001, message: "invalid_params", reason: "invalid_params", fields: ["queued"]).refusesUnknownParam("queued"))
        XCTAssertFalse(RpcError(code: 4001, message: "invalid_params", reason: "invalid_params", fields: ["text"]).refusesUnknownParam("queued"))
        XCTAssertFalse(RpcError(code: 4001, message: "queued", reason: "permission_denied").refusesUnknownParam("queued"))
    }

    func testActiveSessionsParsesRuntimeRegistryWithoutMutatingParams() async throws {
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete")

        let sent = Gate()
        socket.onSend = { sent.signal() }
        let probeTask = Task<[LiveSessionStatus], Error> { try await client.activeSessions() }
        try await sent.wait("the session.active_list request to be sent")

        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
        XCTAssertEqual(request["method"] as? String, "session.active_list")
        // The registry read is a read-only, argument-free query. Under the
        // default profile `scopeParams` collapses the empty `[:]` to nil, so
        // the wire request carries NO `params` key at all — no session id and
        // no focus/switch/resume parameters by construction.
        XCTAssertNil(
            request["params"],
            "session.active_list must be sent without session-selection or mutation parameters"
        )

        let id = try XCTUnwrap(request["id"] as? Int)
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "result": [
                "sessions": [
                    [
                        "id": "runtime-1",
                        "session_key": "stored-1",
                        "status": "working",
                        "last_active": 100.0
                    ],
                    [
                        "id": "runtime-2",
                        "session_key": "stored-2",
                        "status": "idle"
                    ],
                    // Missing the runtime id entirely: unmatchable, dropped.
                    ["session_key": "stored-broken", "status": "idle"]
                ]
            ]
        ]
        socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)))

        let rows = try await awaitResult(of: probeTask, "the session.active_list response")
        XCTAssertEqual(rows.count, 2, "Rows without a runtime id are dropped")
        XCTAssertEqual(rows.first?.runtimeSessionId, "runtime-1")
        XCTAssertEqual(rows.first?.storedSessionId, "stored-1")
        XCTAssertEqual(rows.first?.status, "working")
        XCTAssertTrue(rows.first?.isRunning == true)
        XCTAssertEqual(rows.last?.status, "idle")
        XCTAssertFalse(rows.last?.isRunning ?? true)
        client.disconnect()
    }

    func testActiveSessionsCarriesOnlyProfileContextForNonDefaultProfile() async throws {
        // A non-default profile adds the same gateway-context `profile` key
        // every other catalog read carries — still no session id and no
        // focus/switch/resume parameters.
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport, profile: "work")
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete")

        let sent = Gate()
        socket.onSend = { sent.signal() }
        let probeTask = Task<[LiveSessionStatus], Error> { try await client.activeSessions() }
        try await sent.wait("the session.active_list request to be sent")

        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
        XCTAssertEqual(request["method"] as? String, "session.active_list")
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(
            params["profile"] as? String, "work",
            "The profile key is gateway context, matching every other catalog read"
        )
        XCTAssertEqual(
            params.count, 1,
            "session.active_list must carry no session id and no focus/switch/resume parameters"
        )

        let id = try XCTUnwrap(request["id"] as? Int)
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "result": ["sessions": []]
        ]
        socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)))

        let rows = try await awaitResult(of: probeTask, "the session.active_list response")
        XCTAssertTrue(rows.isEmpty)
        client.disconnect()
    }

    // MARK: - clarify.respond

    /// Connects a client, sends the clarify.respond RPC produced by `send`,
    /// captures the outbound frame, and completes it with `result`.
    private func capturedClarifyRespond(
        result: [String: Any],
        questionId: String?,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> (request: [String: Any], outcome: HermesClient.ClarifyResponseOutcome) {
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete", file: file, line: line)

        let sent = Gate()
        socket.onSend = { sent.signal() }
        let respondTask = Task<HermesClient.ClarifyResponseOutcome, Error> {
            try await client.respondToClarification(
                requestId: "req-1",
                answer: "staging",
                questionId: questionId
            )
        }
        try await sent.wait("the clarify.respond request to be sent", file: file, line: line)

        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last, file: file, line: line).utf8)) as? [String: Any],
            file: file,
            line: line
        )
        let id = try XCTUnwrap(request["id"] as? Int, file: file, line: line)
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "result": result
        ]
        socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)))

        let outcome = try await awaitResult(of: respondTask, "the clarify.respond response", file: file, line: line)
        client.disconnect()
        return (request, outcome)
    }

    func testClarifyRespondForBatchQuestionSendsQuestionIDAndReportsRemaining() async throws {
        let (request, outcome) = try await capturedClarifyRespond(
            result: ["status": "ok", "remaining": ["qid-2", "qid-3"]],
            questionId: "environment"
        )
        XCTAssertEqual(request["method"] as? String, "clarify.respond")
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["request_id"] as? String, "req-1")
        XCTAssertEqual(params["answer"] as? String, "staging")
        XCTAssertEqual(
            params["question_id"] as? String, "environment",
            "A batch sub-question must address its gateway qid"
        )
        XCTAssertEqual(outcome, .accepted(remaining: ["qid-2", "qid-3"]))
        XCTAssertFalse(outcome.requestCompleted, "A non-empty remaining list means the request is still open")
    }

    func testClarifyRespondLastQuestionReportsCompletion() async throws {
        let (_, outcome) = try await capturedClarifyRespond(
            result: ["status": "ok", "remaining": []],
            questionId: "notes"
        )
        XCTAssertEqual(outcome, .accepted(remaining: []))
        XCTAssertTrue(outcome.requestCompleted, "An empty remaining list completes the request")
    }

    func testClarifyRespondWithoutQuestionIDOmitsParameterForRequestLevelAnswer() async throws {
        let (request, outcome) = try await capturedClarifyRespond(
            result: ["status": "ok"],
            questionId: nil
        )
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertNil(
            params["question_id"],
            "The legacy request-level response must not carry a question id"
        )
        XCTAssertEqual(
            outcome, .accepted(remaining: nil),
            "An omitted remaining field must stay nil — it is not an explicit empty list"
        )
        XCTAssertFalse(outcome.requestCompleted, "Omitted remaining carries no completion signal")
    }

    func testClarifyRespondExplicitEmptyRemainingIsDistinctFromOmitted() async throws {
        // `remaining: []` is the gateway's explicit completion confirmation;
        // an omitted field is silence. The outcome must model the difference.
        let (_, explicit) = try await capturedClarifyRespond(
            result: ["status": "ok", "remaining": []],
            questionId: "q0"
        )
        XCTAssertEqual(explicit, .accepted(remaining: []))
        XCTAssertTrue(explicit.requestCompleted)

        let (_, omitted) = try await capturedClarifyRespond(
            result: ["status": "ok"],
            questionId: "q0"
        )
        XCTAssertEqual(omitted, .accepted(remaining: nil))
        XCTAssertFalse(omitted.requestCompleted)
        XCTAssertNotEqual(explicit, omitted)
    }

    func testClarifyRespondExpiredStatusDoesNotReadAsSuccess() async throws {
        // The clarify bridge sets allow_expired, so a timed-out request
        // resolves as a SUCCESSFUL RPC whose status is "expired" — never
        // shown as an accepted answer.
        let (_, outcome) = try await capturedClarifyRespond(
            result: ["status": "expired"],
            questionId: "environment"
        )
        XCTAssertEqual(outcome, .expired)
        XCTAssertTrue(outcome.isExpired)
        XCTAssertFalse(outcome.requestCompleted)
    }

    // MARK: - approval.respond / pending_approval

    private func capturedApprovalRespond(
        requestId: String?,
        resultPayload: [String: Any],
        profile: String? = nil
    ) async throws -> (request: [String: Any], accepted: Bool) {
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete")

        let sent = Gate()
        socket.onSend = { sent.signal() }
        var receipts: [String] = []
        client.onEvent = { event in
            if case .jobPromptClosed(let session, let id, let approval, let continues) = event {
                XCTAssertEqual(session, "runtime-1")
                XCTAssertTrue(approval)
                XCTAssertEqual(continues, true)
                receipts.append(id)
            }
        }
        let respondTask = Task<Bool, Error> {
            try await client.respondToApproval(
                sessionId: "runtime-1",
                requestId: requestId,
                choice: "once",
                profile: profile
            )
        }
        try await sent.wait("the approval.respond request to be sent")
        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
        let id = try XCTUnwrap(request["id"] as? Int)
        let payload = try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": id, "result": resultPayload
        ]), encoding: .utf8))
        socket.deliver(payload)
        let accepted = try await awaitResult(of: respondTask, "the approval.respond response")
        client.disconnect()
        XCTAssertEqual(receipts, accepted ? [requestId].compactMap { $0 } : [])
        return (request, accepted)
    }

    private func capturedApprovalRespond(
        requestId: String?,
        resolved: Int?,
        profile: String? = nil
    ) async throws -> (request: [String: Any], accepted: Bool) {
        var payload: [String: Any] = [:]
        if let resolved { payload["resolved"] = resolved }
        return try await capturedApprovalRespond(requestId: requestId, resultPayload: payload, profile: profile)
    }

    func testExactIntValueRejectsNonIntegersAndTrappingDoubles() {
        XCTAssertEqual(HermesClient.exactIntValue(.number(0)), 0)
        XCTAssertEqual(HermesClient.exactIntValue(.number(42)), 42)
        XCTAssertEqual(HermesClient.exactIntValue(.number(-10)), -10)
        XCTAssertNil(HermesClient.exactIntValue(.number(1.5)))
        XCTAssertNil(HermesClient.exactIntValue(.number(1e300)))
        XCTAssertNil(HermesClient.exactIntValue(.number(-1e300)))
        XCTAssertNil(HermesClient.exactIntValue(.number(Double.infinity)))
        XCTAssertNil(HermesClient.exactIntValue(.number(-Double.infinity)))
        XCTAssertNil(HermesClient.exactIntValue(.number(Double.nan)))
        XCTAssertNil(HermesClient.exactIntValue(.string("42")))
        XCTAssertNil(HermesClient.exactIntValue(nil))
    }

    func testIntValueTruncatesInRangeNumbersAndRejectsTrappingDoubles() {
        XCTAssertEqual(AnyCodable.number(42).intValue, 42)
        XCTAssertEqual(AnyCodable.number(-10).intValue, -10)
        XCTAssertEqual(AnyCodable.number(12.7).intValue, 12, "Fractional counters keep truncating")
        XCTAssertNil(AnyCodable.number(1e100).intValue)
        XCTAssertNil(AnyCodable.number(-1e100).intValue)
        XCTAssertNil(AnyCodable.number(9.3e18).intValue)
        XCTAssertNil(AnyCodable.number(Double.infinity).intValue)
        XCTAssertNil(AnyCodable.number(Double.nan).intValue)
        XCTAssertNil(AnyCodable.string("42").intValue)

        let snapshot = SessionRuntimeSnapshot(object: [
            "context_used": .number(1e100),
            "context_max": .number(200_000),
        ])
        XCTAssertNil(snapshot.contextUsed, "An out-of-range gateway number degrades to unknown instead of crashing")
        XCTAssertEqual(snapshot.contextMax, 200_000)
    }

    func testApprovalRespondSendsRequestIdentityAndRejectsZeroResolved() async throws {
        let (request, accepted) = try await capturedApprovalRespond(requestId: "approval-2", resolved: 0)
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["request_id"] as? String, "approval-2")
        XCTAssertEqual(params["session_id"] as? String, "runtime-1")
        XCTAssertFalse(accepted, "A successful RPC that resolved no queue entry is a stale card")
    }

    func testApprovalRespondSendsExplicitProfile() async throws {
        let (request, accepted) = try await capturedApprovalRespond(
            requestId: "approval-profile",
            resolved: 1,
            profile: "bot-agent"
        )
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["profile"] as? String, "bot-agent")
        XCTAssertEqual(params["request_id"] as? String, "approval-profile")
        XCTAssertEqual(params["session_id"] as? String, "runtime-1")
        XCTAssertEqual(params["choice"] as? String, "once")
        XCTAssertTrue(accepted)
    }

    func testLegacyApprovalRespondOmitsRequestIdentity() async throws {
        let (request, accepted) = try await capturedApprovalRespond(requestId: nil, resolved: 1)
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertNil(params["request_id"])
        XCTAssertTrue(accepted)
    }

    func testLegacyApprovalRespondOmittedResolvedDefaultsToTrue() async throws {
        let (_, accepted) = try await capturedApprovalRespond(requestId: nil, resolved: nil)
        XCTAssertTrue(accepted, "Omitted resolved field in legacy response defaults to true")
    }

    func testIdentifiedApprovalRespondRequiresResolvedField() async throws {
        do {
            _ = try await capturedApprovalRespond(requestId: "approval-identified", resolved: nil)
            XCTFail("Expected invalidResponse when identified approval response omits resolved field")
        } catch let error as HermesError {
            guard case .invalidResponse = error else {
                XCTFail("Expected .invalidResponse error, got \(error)")
                return
            }
        }
    }

    func testIdentifiedApprovalRespondAcceptsPositiveResolved() async throws {
        let (request, accepted) = try await capturedApprovalRespond(requestId: "approval-3", resolved: 1)
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["request_id"] as? String, "approval-3")
        XCTAssertTrue(accepted)
    }

    func testApprovalRespondRejectsMalformedAndOutOfRangeResolved() async throws {
        for rawResolved in ["1e300", "-1e300", "1.5", "\"true\"", "9223372036854775808", "-1", "-100"] {
            let transport = FakeTransport()
            let socket = FakeSocket()
            transport.nextSocket = { socket }
            let client = makeClient(transport: transport)
            let connectTask = Task { try? await client.connect() }
            transport.open(socket)
            try await awaitCompletion(of: connectTask, "connect() to complete")

            let sent = Gate()
            socket.onSend = { sent.signal() }
            let respondTask = Task<Bool, Error> {
                try await client.respondToApproval(
                    sessionId: "runtime-1",
                    requestId: "approval-malformed",
                    choice: "once"
                )
            }
            try await sent.wait("the approval.respond request to be sent")
            let request = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
            )
            let id = try XCTUnwrap(request["id"] as? Int)
            socket.deliver("""
            {"jsonrpc": "2.0", "id": \(id), "result": {"resolved": \(rawResolved)}}
            """)
            do {
                _ = try await awaitResult(of: respondTask, "the approval.respond response")
                XCTFail("Expected invalidResponse error for resolved=\(rawResolved)")
            } catch let error as HermesError {
                guard case .invalidResponse = error else {
                    XCTFail("Expected .invalidResponse error for resolved=\(rawResolved), but got \(error)")
                    continue
                }
            }
            client.disconnect()
        }
    }

    func testApprovalRespondRejectsNonObjectRoots() async throws {
        for rawResult in ["\"ok\"", "42", "true", "null", "[]", "[{\"resolved\": 1}]"] {
            let transport = FakeTransport()
            let socket = FakeSocket()
            transport.nextSocket = { socket }
            let client = makeClient(transport: transport)
            let connectTask = Task { try? await client.connect() }
            transport.open(socket)
            try await awaitCompletion(of: connectTask, "connect() to complete")

            let sent = Gate()
            socket.onSend = { sent.signal() }
            let respondTask = Task<Bool, Error> {
                try await client.respondToApproval(
                    sessionId: "runtime-1",
                    requestId: "approval-non-object",
                    choice: "once"
                )
            }
            try await sent.wait("the approval.respond request to be sent")
            let request = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
            )
            let id = try XCTUnwrap(request["id"] as? Int)
            socket.deliver("""
            {"jsonrpc": "2.0", "id": \(id), "result": \(rawResult)}
            """)
            do {
                _ = try await awaitResult(of: respondTask, "the approval.respond response")
                XCTFail("Expected invalidResponse error for non-object result=\(rawResult)")
            } catch let error as HermesError {
                guard case .invalidResponse = error else {
                    XCTFail("Expected .invalidResponse error for non-object result=\(rawResult), but got \(error)")
                    continue
                }
            }
            client.disconnect()
        }
    }

    func testResumeSnapshotParsesPendingApprovalRequestIdentity() throws {
        let snapshot = SessionRuntimeSnapshot(object: [
            "pending_approval": .object([
                "request_id": .string("approval-resume"),
                "description": .string("Run deployment?"),
                "choices": .array([.string("once"), .string("deny")])
            ])
        ])
        XCTAssertEqual(snapshot.pendingApprovalPayload?["request_id"]?.stringValue, "approval-resume")
        let activity = snapshot.pendingApprovalPayload.flatMap {
            MessageNormalizer.approvalActivity(from: $0, sessionId: "runtime-2")
        }
        XCTAssertEqual(activity?.requestId, "approval-resume")
        XCTAssertEqual(activity?.sessionId, "runtime-2")
    }

    func testPendingApprovalsUsesSessionScopeAndParsesFullQueue() async throws {
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete")

        let sent = Gate()
        socket.onSend = { sent.signal() }
        let pendingTask = Task { try await client.pendingApprovals(sessionId: "runtime-queue") }
        try await sent.wait("the approval.pending request to be sent")
        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
        XCTAssertEqual(request["method"] as? String, "approval.pending")
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["session_id"] as? String, "runtime-queue")
        let id = try XCTUnwrap(request["id"] as? Int)
        let payload = try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": id, "result": ["approvals": [
                ["request_id": "approval-a", "description": "Run A?"],
                ["request_id": "approval-b", "description": "Run B?", "choices": ["once", "deny"]]
            ]]
        ]), encoding: .utf8))
        socket.deliver(payload)

        let approvals = try await awaitResult(of: pendingTask, "the approval.pending response")
        XCTAssertEqual(approvals.map(\.requestId), ["approval-a", "approval-b"])
        XCTAssertEqual(approvals.map(\.sessionId), ["runtime-queue", "runtime-queue"])
        XCTAssertEqual(HermesClient.pendingApprovalsTimeout, 3)
        client.disconnect()
    }

    func testPendingApprovalsSendsExplicitProfileInParameters() async throws {
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete")

        let sent = Gate()
        socket.onSend = { sent.signal() }
        let pendingTask = Task { try await client.pendingApprovals(sessionId: "bot-chat-1", profile: "custom-bot") }
        try await sent.wait("the approval.pending request to be sent")
        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
        XCTAssertEqual(request["method"] as? String, "approval.pending")
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["session_id"] as? String, "bot-chat-1")
        XCTAssertEqual(params["profile"] as? String, "custom-bot")
        let id = try XCTUnwrap(request["id"] as? Int)
        let payload = try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": id, "result": ["approvals": []]
        ]), encoding: .utf8))
        socket.deliver(payload)

        let approvals = try await awaitResult(of: pendingTask, "the approval.pending response")
        XCTAssertTrue(approvals.isEmpty)
        client.disconnect()
    }

    private func executePendingApprovals(
        rawResult: String
    ) async throws -> [ApprovalActivity] {
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete")

        let sent = Gate()
        socket.onSend = { sent.signal() }
        let pendingTask = Task { try await client.pendingApprovals(sessionId: "runtime-queue") }
        try await sent.wait("the approval.pending request to be sent")
        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
        let id = try XCTUnwrap(request["id"] as? Int)
        socket.deliver("""
        {"jsonrpc": "2.0", "id": \(id), "result": \(rawResult)}
        """)
        let approvals = try await awaitResult(of: pendingTask, "the approval.pending response")
        client.disconnect()
        return approvals
    }

    func testPendingApprovalsStructuralValidation() async throws {
        // Valid empty queue returns empty array
        let emptyQueue = try await executePendingApprovals(rawResult: "{\"approvals\": []}")
        XCTAssertTrue(emptyQueue.isEmpty)

        // Valid array with mixed elements tolerantly decodes valid rows
        let mixedQueue = try await executePendingApprovals(
            rawResult: "{\"approvals\": [42, \"invalid\", {\"request_id\": \"app-1\", \"description\": \"Valid item\"}, null]}"
        )
        XCTAssertEqual(mixedQueue.count, 1)
        XCTAssertEqual(mixedQueue.first?.requestId, "app-1")

        // Non-object root must throw invalidResponse
        for nonObject in ["\"ok\"", "42", "true", "null", "[]", "[{\"approvals\": []}]"] {
            do {
                _ = try await executePendingApprovals(rawResult: nonObject)
                XCTFail("Expected invalidResponse for non-object root: \(nonObject)")
            } catch let error as HermesError {
                guard case .invalidResponse = error else {
                    XCTFail("Expected .invalidResponse for \(nonObject), got \(error)")
                    continue
                }
            }
        }

        // Object missing "approvals" field must throw invalidResponse
        for missingApprovals in ["{}", "{\"other\": 123}", "{\"status\": \"ok\"}"] {
            do {
                _ = try await executePendingApprovals(rawResult: missingApprovals)
                XCTFail("Expected invalidResponse for missing approvals key: \(missingApprovals)")
            } catch let error as HermesError {
                guard case .invalidResponse = error else {
                    XCTFail("Expected .invalidResponse for \(missingApprovals), got \(error)")
                    continue
                }
            }
        }

        // Object where "approvals" is not an array (null, scalar, object) must throw invalidResponse
        for malformedApprovals in [
            "{\"approvals\": null}",
            "{\"approvals\": 42}",
            "{\"approvals\": \"none\"}",
            "{\"approvals\": true}",
            "{\"approvals\": {}}"
        ] {
            do {
                _ = try await executePendingApprovals(rawResult: malformedApprovals)
                XCTFail("Expected invalidResponse for non-array approvals: \(malformedApprovals)")
            } catch let error as HermesError {
                guard case .invalidResponse = error else {
                    XCTFail("Expected .invalidResponse for \(malformedApprovals), got \(error)")
                    continue
                }
            }
        }
    }

    // MARK: - The gateway listener's session authority (#1618)

    /// A client on a socket whose `gateway.ready` says the gateway's
    /// session authority answers it (the Webapp's listener).
    private func authorityClient(
        profile: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> (HermesClient, FakeSocket) {
        let (client, socket) = try await connectedClientForServerRequests(profile: profile, file: file, line: line)
        let before = socket.sentTexts.count
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "gateway.ready", "payload": ["session_authority": true]]
        ], to: socket, file: file, line: line)
        await waitForSends(before + 1, on: socket, file: file, line: line)
        let id = try XCTUnwrap(try sentFrame(socket, file: file, line: line)["id"] as? Int, file: file, line: line)
        try await deliverFrame(["jsonrpc": "2.0", "id": id, "result": [String: Any]()], to: socket, file: file, line: line)
        XCTAssertTrue(client.speaksSessionAuthority, file: file, line: line)
        return (client, socket)
    }

    /// Waits for the request after the first `count` frames, checks its
    /// method, answers it, and returns its params.
    @discardableResult
    private func answerRequest(
        on socket: FakeSocket,
        after count: Int,
        method: String,
        result: [String: Any] = [:],
        error: [String: Any]? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> [String: Any] {
        await waitForSends(count + 1, on: socket, file: file, line: line)
        let frame = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(socket.sentTexts[count].utf8)) as? [String: Any],
            file: file, line: line
        )
        XCTAssertEqual(frame["method"] as? String, method, file: file, line: line)
        let id = try XCTUnwrap(frame["id"] as? Int, file: file, line: line)
        var reply: [String: Any] = ["jsonrpc": "2.0", "id": id]
        if let error { reply["error"] = error } else { reply["result"] = result }
        try await deliverFrame(reply, to: socket, file: file, line: line)
        return frame["params"] as? [String: Any] ?? [:]
    }

    // MARK: - The reconnect replay ahead of a resume

    private func sentFrame(_ socket: FakeSocket, at index: Int) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(socket.sentTexts[index].utf8)) as? [String: Any])
    }

    /// A chat resumed on one socket, its events seen to seq 14, is resumed
    /// on the next socket after a `session.events.since` from that cursor,
    /// sent just ahead of the resume and never waited for; the same socket
    /// resumes it again without one.
    func testANewSocketSaysWhereTheChatsEventsStoodBeforeItResumesIt() async throws {
        ReplayCursors.shared.removeAll()
        defer { ReplayCursors.shared.removeAll() }
        let (first, firstSocket) = try await authorityClient()
        var before = firstSocket.sentTexts.count
        let opened = Task { try await first.openSession("local-1") }
        try await answerRequest(on: firstSocket, after: before, method: "session.resume", result: [
            "session_id": "local-1", "replay_epoch": "epoch-a", "last_sequence": 10, "messages": [Any]()
        ])
        _ = try await awaitResult(of: opened, "the first resume")
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "status.update", "session_id": "local-1", "seq": 14, "payload": [String: Any]()]
        ], to: firstSocket)
        XCTAssertEqual(ReplayCursors.shared.cursor(dashboard: "https://test.example", session: "local-1"),
                       ReplayCursor(epoch: "epoch-a", sequence: 14))

        // The same socket already holds the chat: a plain resume.
        before = firstSocket.sentTexts.count
        let again = Task { try await first.openSession("local-1") }
        try await answerRequest(on: firstSocket, after: before, method: "session.resume",
                                result: ["session_id": "local-1", "messages": [Any]()])
        _ = try await awaitResult(of: again, "the second resume on one socket")
        first.disconnect()

        let (second, socket) = try await authorityClient()
        before = socket.sentTexts.count
        let reopened = Task { try await second.openSession("local-1", profile: "analyst") }
        await waitForSends(before + 2, on: socket)
        let replay = try sentFrame(socket, at: before)
        XCTAssertEqual(replay["method"] as? String, "session.events.since")
        let params = try XCTUnwrap(replay["params"] as? [String: Any])
        XCTAssertEqual(params["session_id"] as? String, "local-1")
        XCTAssertEqual(params["profile"] as? String, "analyst", "the resume's own profile, as the resume names")
        XCTAssertEqual(params["last_seen"] as? Int, 14)
        XCTAssertEqual(params["replay_epoch"] as? String, "epoch-a")
        let resume = try sentFrame(socket, at: before + 1)
        XCTAssertEqual(resume["method"] as? String, "session.resume", "the resume goes without waiting for the replay")
        XCTAssertEqual((resume["params"] as? [String: Any])?["profile"] as? String, "analyst")
        // The replay's answer is no request's: dropped, the resume's lands.
        try await deliverFrame(["jsonrpc": "2.0", "id": try XCTUnwrap(replay["id"] as? Int),
                                "result": ["events": [Any](), "snapshot_required": false]], to: socket)
        try await deliverFrame(["jsonrpc": "2.0", "id": try XCTUnwrap(resume["id"] as? Int), "result": [
            "session_id": "local-1", "replay_epoch": "epoch-a", "last_sequence": 20, "messages": [Any]()
        ]], to: socket)
        _ = try await awaitResult(of: reopened, "the resume on the new socket")
        XCTAssertEqual(ReplayCursors.shared.cursor(dashboard: "https://test.example", session: "local-1"),
                       ReplayCursor(epoch: "epoch-a", sequence: 20))
        second.disconnect()
    }

    /// Without the session authority, or with no cursor kept, a resume is
    /// the only frame.
    func testAResumeWithNoCursorOrNoAuthoritySendsNoReplay() async throws {
        ReplayCursors.shared.removeAll()
        defer { ReplayCursors.shared.removeAll() }
        let (authority, authoritySocket) = try await authorityClient()
        var before = authoritySocket.sentTexts.count
        let fresh = Task { try await authority.openSession("local-2") }
        try await answerRequest(on: authoritySocket, after: before, method: "session.resume",
                                result: ["session_id": "local-2", "messages": [Any]()])
        _ = try await awaitResult(of: fresh, "a resume with no cursor")
        authority.disconnect()

        ReplayCursors.shared.note(ReplayCursor(epoch: "epoch-b", sequence: 3), dashboard: "https://test.example",
                                  session: "local-3")
        let (dashboard, dashboardSocket) = try await connectedClientForServerRequests()
        try await advertise(dashboardSocket, result: [:])
        XCTAssertFalse(dashboard.speaksSessionAuthority)
        before = dashboardSocket.sentTexts.count
        let plain = Task { try await dashboard.openSession("local-3") }
        try await answerRequest(on: dashboardSocket, after: before, method: "session.resume",
                                result: ["session_id": "local-3", "messages": [Any]()])
        _ = try await awaitResult(of: plain, "a resume on hermes dashboard")
        dashboard.disconnect()
    }

    func testReplayCursorsMoveForwardAndDropTheOldest() {
        let cursors = ReplayCursors()
        cursors.note(ReplayCursor(epoch: "e", sequence: 5), dashboard: "d", session: "s")
        cursors.advance(to: 3, dashboard: "d", session: "s")
        XCTAssertEqual(cursors.cursor(dashboard: "d", session: "s")?.sequence, 5, "never back")
        cursors.advance(to: 9, dashboard: "d", session: "s")
        XCTAssertEqual(cursors.cursor(dashboard: "d", session: "s")?.sequence, 9)
        cursors.advance(to: 4, dashboard: "d", session: "unseen")
        XCTAssertNil(cursors.cursor(dashboard: "d", session: "unseen"), "an event alone names no epoch")
        for index in 0..<ReplayCursors.capacity {
            cursors.note(ReplayCursor(epoch: "e", sequence: 1), dashboard: "d", session: "other-\(index)")
        }
        XCTAssertNil(cursors.cursor(dashboard: "d", session: "s"), "the oldest goes past the capacity")
        XCTAssertNotNil(cursors.cursor(dashboard: "d", session: "other-0"))
    }

    /// The chat used last is the one kept past the capacity.
    func testReplayCursorsDropTheChatUsedLongestAgo() {
        let cursors = ReplayCursors()
        cursors.note(ReplayCursor(epoch: "e", sequence: 1), dashboard: "d", session: "daily")
        for index in 0..<(ReplayCursors.capacity - 1) {
            cursors.note(ReplayCursor(epoch: "e", sequence: 1), dashboard: "d", session: "other-\(index)")
        }
        cursors.advance(to: 2, dashboard: "d", session: "daily")
        cursors.note(ReplayCursor(epoch: "e", sequence: 1), dashboard: "d", session: "newest")
        XCTAssertEqual(cursors.cursor(dashboard: "d", session: "daily")?.sequence, 2, "used since: kept")
        XCTAssertNil(cursors.cursor(dashboard: "d", session: "other-0"), "used longest ago: dropped")
    }

    /// A resume names its stored id under any of its names.
    func testASnapshotsIdsIncludeEveryNameOfItsStoredId() {
        let ids = HermesClient.snapshotSessionIDs([
            "session_id": AnyCodable.from("runtime"),
            "storedSessionId": AnyCodable.from("stored"),
            "session_key": AnyCodable.from("key"),
            "stored_session_id": AnyCodable.from("")
        ], asked: "asked")
        XCTAssertEqual(ids, ["asked", "runtime", "stored", "key"])
    }

    /// A chat's ids share one cursor: an event under the runtime id moves
    /// the one a return resumes by.
    func testAChatsIdsShareOneReplayCursor() {
        let cursors = ReplayCursors()
        cursors.note(ReplayCursor(epoch: "e", sequence: 5), dashboard: "d", sessions: ["asked", "runtime", "stored"])
        cursors.advance(to: 12, dashboard: "d", session: "runtime")
        XCTAssertEqual(cursors.cursor(dashboard: "d", session: "stored"), ReplayCursor(epoch: "e", sequence: 12))
        XCTAssertEqual(cursors.cursor(dashboard: "d", session: "asked")?.sequence, 12)
        cursors.note(ReplayCursor(epoch: "f", sequence: 2), dashboard: "d", sessions: ["stored"])
        XCTAssertEqual(cursors.cursor(dashboard: "d", session: "runtime"), ReplayCursor(epoch: "f", sequence: 2))
        cursors.note(ReplayCursor(epoch: "g", sequence: 1), dashboard: "d", sessions: ["runtime", "other"])
        cursors.advance(to: 7, dashboard: "d", session: "other")
        XCTAssertEqual(cursors.cursor(dashboard: "d", session: "stored")?.sequence, 7, "still one chat")
        XCTAssertNil(cursors.cursor(dashboard: "elsewhere", session: "stored"))
        cursors.note(ReplayCursor(epoch: "g", sequence: 4), dashboard: "d", sessions: ["runtime"])
        XCTAssertEqual(cursors.cursor(dashboard: "d", session: "runtime")?.sequence, 7,
                       "an older snapshot of the same epoch keeps the newer event's place")
        cursors.note(ReplayCursor(epoch: "h", sequence: 1), dashboard: "d", sessions: ["runtime"])
        XCTAssertEqual(cursors.cursor(dashboard: "d", session: "runtime"), ReplayCursor(epoch: "h", sequence: 1))
    }

    func testOnlyTheAuthorityReadyMarksTheSocketAsTheAuthority() async throws {
        let (dashboard, dashboardSocket) = try await connectedClientForServerRequests()
        try await advertise(dashboardSocket, result: [:])
        XCTAssertFalse(dashboard.speaksSessionAuthority, "hermes dashboard's ready names no session authority")
        dashboard.disconnect()

        let (authority, _) = try await authorityClient()
        XCTAssertTrue(authority.speaksSessionAuthority)
        authority.disconnect()
    }

    /// Desktop issue 987 and issue 4894: neither `hermes dashboard`'s
    /// `reload.mcp` contract nor the session authority's (Hermes 1.0.x) has
    /// `profile`, and both refuse the key, so a chat on another profile sends
    /// none to either; Hermes reloads the profile of the chat `session_id`
    /// names. The authority takes `always` since Hermes 1.0.4; an older one
    /// refuses it, and the reload goes again without it.
    func testReloadMCPNamesNoProfileOnEitherServer() async throws {
        let (dashboard, dashboardSocket) = try await connectedClientForServerRequests(profile: "analyst")
        try await advertise(dashboardSocket, result: [:])
        XCTAssertFalse(dashboard.speaksSessionAuthority)
        let before = dashboardSocket.sentTexts.count
        let reload = Task { try await dashboard.reloadMCP(sessionId: "runtime-1", confirm: true, always: true) }
        let params = try await answerRequest(
            on: dashboardSocket, after: before, method: "reload.mcp", result: ["status": "reloaded"]
        )
        _ = try await reload.value
        XCTAssertEqual(params["session_id"] as? String, "runtime-1")
        XCTAssertEqual(params["confirm"] as? Bool, true)
        XCTAssertEqual(params["always"] as? Bool, true)
        XCTAssertNil(params["profile"], "hermes dashboard refuses profile on reload.mcp")
        dashboard.disconnect()

        let (listener, listenerSocket) = try await authorityClient(profile: "analyst")
        var sent = listenerSocket.sentTexts.count
        let listenerReload = Task { try await listener.reloadMCP(sessionId: "runtime-1", confirm: true, always: true) }
        let listenerParams = try await answerRequest(
            on: listenerSocket, after: sent, method: "reload.mcp", result: ["status": "reloaded"]
        )
        _ = try await listenerReload.value
        XCTAssertEqual(listenerParams["session_id"] as? String, "runtime-1")
        XCTAssertEqual(listenerParams["confirm"] as? Bool, true)
        XCTAssertNil(listenerParams["profile"], "the authority refuses profile on reload.mcp (issue 4894)")
        XCTAssertEqual(listenerParams["always"] as? Bool, true, "the authority keeps always since Hermes 1.0.4")

        // An authority before 1.0.4 refuses always: the reload goes again without it.
        sent = listenerSocket.sentTexts.count
        let olderReload = Task { try await listener.reloadMCP(sessionId: "runtime-1", confirm: true, always: true) }
        try await answerRequest(on: listenerSocket, after: sent, method: "reload.mcp", error: [
            "code": 4001, "message": "invalid params", "data": ["reason": "invalid_params"]
        ])
        let again = try await answerRequest(
            on: listenerSocket, after: sent + 1, method: "reload.mcp", result: ["status": "reloaded"]
        )
        _ = try await olderReload.value
        XCTAssertNil(again["always"])
        XCTAssertNil(again["profile"])
        XCTAssertEqual(again["confirm"] as? Bool, true)

        // A refusal that names another key isn't about always: it stands.
        sent = listenerSocket.sentTexts.count
        let otherKey = Task { try await listener.reloadMCP(sessionId: "runtime-1", confirm: true, always: true) }
        try await answerRequest(on: listenerSocket, after: sent, method: "reload.mcp", error: [
            "code": 4001, "message": "invalid params", "data": ["reason": "invalid_params", "fields": ["rev"]]
        ])
        do {
            _ = try await otherKey.value
            XCTFail("a refusal naming another key goes no further")
        } catch is RpcError {}
        XCTAssertEqual(listenerSocket.sentTexts.count, sent + 1, "nothing resent")

        // Issue 4927: the authority's check naming always in data.fields goes again without it.
        sent = listenerSocket.sentTexts.count
        let named = Task { try await listener.reloadMCP(sessionId: "runtime-1", confirm: true, always: true) }
        try await answerRequest(on: listenerSocket, after: sent, method: "reload.mcp", error: [
            "code": 4001, "message": "invalid params", "data": ["reason": "invalid_params", "fields": ["always"]]
        ])
        let namedAgain = try await answerRequest(
            on: listenerSocket, after: sent + 1, method: "reload.mcp", result: ["status": "reloaded"]
        )
        _ = try await named.value
        XCTAssertNil(namedAgain["always"])

        // A verb the authority doesn't have: one request, and it throws.
        sent = listenerSocket.sentTexts.count
        let missing = Task { try await listener.reloadMCP(sessionId: "runtime-1", confirm: true, always: true) }
        try await answerRequest(on: listenerSocket, after: sent, method: "reload.mcp", error: [
            "code": -32601, "message": "method not found"
        ])
        do {
            _ = try await missing.value
            XCTFail("a missing verb goes no further")
        } catch is RpcError {}
        XCTAssertEqual(listenerSocket.sentTexts.count, sent + 1, "one reload.mcp")

        // A 4000 naming another key isn't about always either: it stands.
        sent = listenerSocket.sentTexts.count
        let otherParam = Task { try await listener.reloadMCP(sessionId: "runtime-1", confirm: true, always: true) }
        try await answerRequest(on: listenerSocket, after: sent, method: "reload.mcp", error: [
            "code": 4000, "message": "invalid params for reload.mcp: rev: Extra inputs are not permitted"
        ])
        do {
            _ = try await otherParam.value
            XCTFail("a 4000 naming another key goes no further")
        } catch is RpcError {}
        XCTAssertEqual(listenerSocket.sentTexts.count, sent + 1, "nothing resent")
        listener.disconnect()
    }

    func testAuthorityPromptCarriesASubmissionIDAndSteersNameTheTurn() async throws {
        let (client, socket) = try await authorityClient()

        var count = socket.sentTexts.count
        let submit = Task<PromptSubmissionOutcome, Error> { try await client.sendPrompt("sess-1", text: "Hello") }
        let prompt = try await answerRequest(on: socket, after: count, method: "prompt.submit", result: [
            "admission_id": "adm-1", "status": "queued", "sequence": 1, "execution_generation": 4
        ])
        XCTAssertFalse((prompt["submission_id"] as? String ?? "").isEmpty, "The authority admits a prompt by its own id")
        let receipt = try await awaitResult(of: submit, "the admission receipt")
        XCTAssertEqual(
            receipt,
            .accepted,
            "An admission receipt's queued is its place in line, not a held message"
        )

        count = socket.sentTexts.count
        let steer = Task<Void, Error> { try await client.steer("sess-1", text: "go left") }
        let steered = try await answerRequest(on: socket, after: count, method: "session.steer", result: ["status": "queued"])
        XCTAssertEqual(steered["execution_generation"] as? Int, 4, "A steer names the turn the receipt started")
        XCTAssertEqual(steered["text"] as? String, "go left")
        try await awaitResult(of: steer, "the steer")
        client.disconnect()
    }

    func testASendNotesItsAdmissionOnTheRequestsReceiptAndAHiddenOneNotesNothing() async throws {
        let (client, socket) = try await authorityClient()

        // A voice request's send: its receipt's admission is the request's.
        let receipt = SubmissionReceipt()
        var count = socket.sentTexts.count
        let submit = Task<PromptSubmissionOutcome, Error> {
            try await SubmissionReceipts.$current.withValue(receipt) {
                try await client.sendPrompt("sess-receipt", text: "Book it")
            }
        }
        _ = try await answerRequest(on: socket, after: count, method: "prompt.submit", result: [
            "admission_id": "adm-own", "status": "queued", "sequence": 1
        ])
        _ = try await awaitResult(of: submit, "the request's send")
        XCTAssertEqual(receipt.admission, "adm-own", "The send tells the request waiting on it its admission")

        // A hidden send under a request (Predictive follow-ups) is no turn
        // of the person's: it names nothing.
        let hiddenReceipt = SubmissionReceipt()
        count = socket.sentTexts.count
        let hidden = Task<PromptSubmissionOutcome, Error> {
            try await SubmissionReceipts.$current.withValue(hiddenReceipt) {
                try await client.sendPrompt("sess-receipt", text: "Suggest a follow-up", hidden: true)
            }
        }
        _ = try await answerRequest(on: socket, after: count, method: "prompt.submit", result: [
            "admission_id": "adm-hidden", "status": "queued", "sequence": 2
        ])
        _ = try await awaitResult(of: hidden, "the hidden send")
        XCTAssertNil(hiddenReceipt.admission, "A hidden send notes no admission")
        client.disconnect()
    }

    func testFreshVoiceCaptureDoesNotAdoptAnUnansweredCapturesSubmissionID() async throws {
        let (client, socket) = try await authorityClient()
        defer { client.disconnect() }
        let text = "Ouais, c'est bon, tu peux raccro"
        socket.failsNextSend = URLError(.networkConnectionLost)
        do {
            _ = try await client.sendPrompt("sess-capture", text: text, voiceTurn: true)
            XCTFail("A dropped socket must not claim success")
        } catch {}
        let dropped = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
        let previous = try XCTUnwrap((dropped["params"] as? [String: Any])?["submission_id"] as? String)
        let count = socket.sentTexts.count
        let next = Task<PromptSubmissionOutcome, Error> {
            try await client.sendPrompt("sess-capture", text: text, voiceTurn: true)
        }
        let sent = try await answerRequest(on: socket, after: count, method: "prompt.submit",
                                           result: ["status": "queued", "sequence": 2])
        XCTAssertNotEqual(try XCTUnwrap(sent["submission_id"] as? String), previous)
        _ = try await awaitResult(of: next, "a new capture")
    }

    func testOverlappingFollowUpsKeepTheirOwnReceiptsAndLaterRepeatsAreFresh() async throws {
        let (client, socket) = try await authorityClient()
        defer { client.disconnect() }
        let session = "compress-\(UUID().uuidString)"
        let first = HermesClient.PromptReceipt()
        let middle = HermesClient.PromptReceipt()
        let last = HermesClient.PromptReceipt()
        let start = socket.sentTexts.count
        let one = Task { try await client.sendPrompt(session, text: "first", queued: true, receipt: first) }
        await waitForSends(start + 1, on: socket)
        socket.failsNextSend = URLError(.networkConnectionLost)
        do {
            _ = try await client.sendPrompt(session, text: "middle", queued: true, receipt: middle)
            XCTFail("The middle send lost its reply")
        } catch {}
        let middleFrame = try sentFrame(socket, at: start + 1)
        let missing = try XCTUnwrap((middleFrame["params"] as? [String: Any])?["submission_id"] as? String)
        let three = Task { try await client.sendPrompt(session, text: "last", queued: true, receipt: last) }
        let third = try await answerRequest(on: socket, after: start + 2, method: "prompt.submit",
                                            result: ["admission_id": "third", "status": "queued"])
        _ = try await awaitResult(of: three, "third receipt")
        let initial = try await answerRequest(on: socket, after: start, method: "prompt.submit",
                                              result: ["admission_id": "first", "status": "queued"])
        _ = try await awaitResult(of: one, "first receipt")
        XCTAssertEqual(first.admissionID, "first")
        XCTAssertEqual(last.admissionID, "third")
        XCTAssertNil(middle.admissionID)
        XCTAssertEqual(middle.submissionID, missing)
        XCTAssertEqual(first.submissionID, initial["submission_id"] as? String)
        XCTAssertEqual(last.submissionID, third["submission_id"] as? String)
        XCTAssertEqual(Set([first.submissionID, middle.submissionID, last.submissionID].compactMap { $0 }).count, 3)
        XCTAssertEqual(socket.sentTexts.count, start + 3, "no automatic replay")
        let retry = Task { try await client.sendPrompt(session, text: "middle", queued: true) }
        let repeated = try await answerRequest(on: socket, after: start + 3, method: "prompt.submit",
                                               result: ["admission_id": "second", "status": "queued"])
        XCTAssertNotEqual(try XCTUnwrap(repeated["submission_id"] as? String), missing)
        _ = try await awaitResult(of: retry, "new send after intervening words")
    }

    func testAuthorityResendAfterAnUnansweredSendKeepsItsSubmissionID() async throws {
        let (client, socket) = try await authorityClient()
        socket.failsNextSend = URLError(.networkConnectionLost)
        do {
            _ = try await client.sendPrompt("sess-resend", text: "Book it")
            XCTFail("A send the socket dropped throws")
        } catch {}
        let dropped = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
        let firstID = try XCTUnwrap((dropped["params"] as? [String: Any])?["submission_id"] as? String)

        // The same words again: the same admission, if Hermes took the first.
        var count = socket.sentTexts.count
        let again = Task<PromptSubmissionOutcome, Error> { try await client.sendPrompt("sess-resend", text: "Book it") }
        let resent = try await answerRequest(on: socket, after: count, method: "prompt.submit",
                                             result: ["status": "queued", "sequence": 1])
        XCTAssertEqual(resent["submission_id"] as? String, firstID)
        _ = try await awaitResult(of: again, "the resend")

        // Answered: the next send of the same words is a new message.
        count = socket.sentTexts.count
        let next = Task<PromptSubmissionOutcome, Error> { try await client.sendPrompt("sess-resend", text: "Book it") }
        let fresh = try await answerRequest(on: socket, after: count, method: "prompt.submit",
                                            result: ["status": "queued", "sequence": 2])
        XCTAssertNotEqual(fresh["submission_id"] as? String, firstID)
        _ = try await awaitResult(of: next, "the next send")
        client.disconnect()
    }

    func testAuthorityBotChatCreateKeepsHiddenAndFollowsTheProfile() async throws {
        // Probed on the canary (notifier upstream test_bot_chat_create_and_redirect_in_conduits_shapes):
        // the authority's create takes hidden and follow_profile_config.
        let (client, socket) = try await authorityClient()
        let count = socket.sentTexts.count
        let create = Task<(sessionId: String, storedSessionId: String?), Error> {
            try await client.createBotChatSession(profile: "atlas")
        }
        let params = try await answerRequest(on: socket, after: count, method: "session.create", result: [
            "session_id": "local-bot", "stored_session_id": "local-bot", "revision": 0, "execution_generation": 0
        ])
        XCTAssertEqual(params["hidden"] as? Bool, true)
        XCTAssertEqual(params["follow_profile_config"] as? Bool, true)
        XCTAssertEqual(params["title"] as? String, "Bot Chat")
        XCTAssertEqual(params["profile"] as? String, "atlas")
        XCTAssertEqual(params["source"] as? String, "gui")
        XCTAssertNil(params["cols"], "the authority's create has no window width")
        let created = try await awaitResult(of: create, "the Bot Chat create")
        XCTAssertEqual(created.sessionId, "local-bot")
        client.disconnect()
    }

    func testDashboardPromptCarriesNoSubmissionID() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        try await advertise(socket, result: [:])
        let count = socket.sentTexts.count
        let submit = Task<PromptSubmissionOutcome, Error> { try await client.sendPrompt("sess-1", text: "Hello") }
        let prompt = try await answerRequest(on: socket, after: count, method: "prompt.submit", result: ["status": "queued"])
        XCTAssertNil(prompt["submission_id"], "hermes dashboard refuses keys it doesn't know")
        XCTAssertNil(prompt["attachments"], "Only the session authority accepts explicit attachments")
        let outcome = try await awaitResult(of: submit, "the prompt.submit response")
        XCTAssertEqual(outcome, .queued)
        client.disconnect()
    }

    /// Refresh models asks Hermes for every provider's live list (issue
    /// 1807); a plain read stays on Hermes' cache.
    func testRefreshModelsAsksHermesForLiveListsAndAPlainReadDoesNot() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        try await advertise(socket, result: [:])
        let providers: [String: Any] = ["providers": [["slug": "anthropic", "name": "Anthropic", "models": ["claude-sonnet-5-5"]]]]

        var count = socket.sentTexts.count
        let plain = Task { Self.modelIDs(try await client.modelOptionsAnswer(sessionId: "sess-1")) }
        let plainParams = try await answerRequest(on: socket, after: count, method: "model.options", result: providers)
        XCTAssertNil(plainParams["refresh"])
        XCTAssertEqual(plainParams["session_id"] as? String, "sess-1")
        _ = try await awaitResult(of: plain, "the plain read")

        count = socket.sentTexts.count
        let refresh = Task { Self.modelIDs(try await client.modelOptionsAnswer(sessionId: "sess-1", refresh: true)) }
        let refreshParams = try await answerRequest(on: socket, after: count, method: "model.options", result: providers)
        XCTAssertEqual(refreshParams["refresh"] as? Bool, true)
        XCTAssertEqual(refreshParams["explicit_only"] as? Bool, true)
        let answer = try await awaitResult(of: refresh, "the refresh")
        XCTAssertEqual(answer, ["claude-sonnet-5-5"])
        client.disconnect()
    }

    private static func modelIDs(_ answer: [String: Any]) -> [String] {
        AppState.modelProviders(in: answer).flatMap { $0.models.map(\.id) }
    }

    /// A Hermes that doesn't know the flag answers Refresh models from its
    /// cache rather than failing it.
    func testRefreshModelsOnAHermesWithoutTheFlagReadsAgainWithoutIt() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        try await advertise(socket, result: [:])
        var count = socket.sentTexts.count
        let refresh = Task { Self.modelIDs(try await client.modelOptionsAnswer(sessionId: "sess-1", refresh: true)) }
        try await answerRequest(on: socket, after: count, method: "model.options", error: [
            "code": 4000,
            "message": "invalid params for model.options: refresh: Extra inputs are not permitted"
        ])
        count += 1
        let again = try await answerRequest(on: socket, after: count, method: "model.options", result: ["providers": []])
        XCTAssertNil(again["refresh"])
        XCTAssertEqual(again["session_id"] as? String, "sess-1")
        XCTAssertEqual(again["explicit_only"] as? Bool, true)
        _ = try await awaitResult(of: refresh, "the read without the flag")
        client.disconnect()
    }

    /// Any other refusal of Refresh models stands: nothing is sent again.
    func testRefreshModelsRefusedForAnotherReasonFails() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        try await advertise(socket, result: [:])
        let count = socket.sentTexts.count
        let refresh = Task { Self.modelIDs(try await client.modelOptionsAnswer(refresh: true)) }
        try await answerRequest(on: socket, after: count, method: "model.options", error: [
            "code": 5033, "message": "provider probe failed"
        ])
        do {
            _ = try await awaitResult(of: refresh, "the refused refresh")
            XCTFail("The refusal stands")
        } catch is RpcError {}
        XCTAssertEqual(socket.sentTexts.count, count + 1)
        client.disconnect()
    }

    func testPromptSentBeforeTheReadyIsResentOnceInTheAuthorityShape() async throws {
        // The prompt goes before the socket's gateway.ready is read; the
        // authority refuses the dashboard's shape before admitting it.
        let (client, socket) = try await connectedClientForServerRequests()
        let submit = Task<PromptSubmissionOutcome, Error> { try await client.sendPrompt("sess-1", text: "Hello") }
        await waitForSends(1, on: socket)
        let first = try sentFrame(socket)
        XCTAssertEqual(first["method"] as? String, "prompt.submit")
        XCTAssertNil((first["params"] as? [String: Any])?["submission_id"])

        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "gateway.ready", "payload": ["session_authority": true]]
        ], to: socket)
        await waitForSends(2, on: socket)
        XCTAssertEqual(try sentFrame(socket)["method"] as? String, "client.capabilities")

        let firstID = try XCTUnwrap(first["id"] as? Int)
        try await deliverFrame([
            "jsonrpc": "2.0", "id": firstID,
            "error": ["code": 4001, "message": "invalid_params",
                      "data": ["reason": "invalid_params", "fields": ["submission_id"]]]
        ], to: socket)
        let resent = try await answerRequest(on: socket, after: 2, method: "prompt.submit", result: [
            "admission_id": "adm-1", "status": "started", "execution_generation": 1
        ])
        XCTAssertFalse((resent["submission_id"] as? String ?? "").isEmpty)
        let resentOutcome = try await awaitResult(of: submit, "the resent prompt")
        XCTAssertEqual(resentOutcome, .accepted)
        XCTAssertEqual(socket.sentTexts.count, 3, "Resent once, not again")
        client.disconnect()
    }

    func testCreateParamsFollowTheServer() {
        let picks: [String: Any] = ["model": "m", "reasoning_effort": "high", "fast": true, "profile": "p", "cwd": "/repo/app", "cwd_explicit": true]

        let authority = HermesClient.createParams(picks, authority: true)
        XCTAssertEqual(authority["source"] as? String, "gui")
        XCTAssertEqual(authority["reasoning"] as? String, "high")
        XCTAssertEqual(authority["service_tier"] as? String, "fast")
        XCTAssertEqual(authority["profile"] as? String, "p")
        XCTAssertEqual(authority["cwd"] as? String, "/repo/app")
        XCTAssertEqual(authority["cwd_explicit"] as? Bool, true)
        XCTAssertNil(authority["cols"])
        XCTAssertNil(authority["reasoning_effort"])
        XCTAssertNil(authority["fast"])

        let dashboard = HermesClient.createParams(picks, authority: false)
        XCTAssertEqual(dashboard["source"] as? String, "desktop")
        XCTAssertEqual(dashboard["cols"] as? Int, 96)
        XCTAssertEqual(dashboard["reasoning_effort"] as? String, "high")
        XCTAssertEqual(dashboard["fast"] as? Bool, true)
        XCTAssertEqual(dashboard["cwd"] as? String, "/repo/app")
        XCTAssertEqual(dashboard["cwd_explicit"] as? Bool, true)
        XCTAssertNil(dashboard["service_tier"])

        let identified = HermesClient.createParams(picks, authority: true, requestID: "req-create-1")
        XCTAssertEqual(identified["request_id"] as? String, "req-create-1")
        XCTAssertEqual(identified["source"] as? String, "gui")
        let dashboardWithID = HermesClient.createParams(picks, authority: false, requestID: "req-create-1")
        XCTAssertNil(dashboardWithID["request_id"],
                     "hermes dashboard's closed SessionCreateParams refuses request_id; only the authority's shape carries it")
    }

    /// #5019: a create that names its `request_id` (New Chat across a drop,
    /// #4284) waits for the socket's `gateway.ready` before it is built. Left
    /// early it went in the dashboard's shape, and since hermes-agent
    /// 6147d02961 the authority now makes a chat from that frame without the
    /// id, so the retry after a drop could not find the first chat.
    func testEarlyCreateWithRequestIDWaitsForReadyAndCarriesItToTheAuthority() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        let early = Task {
            try await client.createSession(requestID: "early-create-1")
        }
        await flushMainActor()
        XCTAssertEqual(socket.sentTexts.count, 0, "The early create waits for gateway.ready before going out")

        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "gateway.ready", "payload": ["session_authority": true]]
        ], to: socket)
        await waitForSends(2, on: socket)

        let create = try XCTUnwrap(socket.sentTexts.compactMap { text -> [String: Any]? in
            guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)),
                  let frame = object as? [String: Any],
                  frame["method"] as? String == "session.create" else { return nil }
            return frame
        }.first, "the waiting session.create")
        let params = try XCTUnwrap(create["params"] as? [String: Any])
        XCTAssertEqual(params["source"] as? String, "gui")
        XCTAssertEqual(params["request_id"] as? String, "early-create-1")
        XCTAssertNil(params["cols"], "It is built in the authority's shape, not the dashboard's")
        XCTAssertTrue(client.speaksSessionAuthority)

        try await deliverFrame([
            "jsonrpc": "2.0", "id": try XCTUnwrap(create["id"] as? Int),
            "result": ["session_id": "rt-early", "stored_session_id": "st-early"]
        ], to: socket)
        let created = try await awaitResult(of: early, "the early create's answer")
        XCTAssertEqual(created.sessionId, "rt-early")
        client.disconnect()
    }

    /// The other side of #5019: waiting for a dashboard's ready keeps its
    /// create in the dashboard's shape, with no `request_id` its closed
    /// contract would refuse.
    func testEarlyCreateWithRequestIDWaitsForDashboardReadyAndOmitsIt() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        let early = Task {
            try await client.createSession(requestID: "early-dashboard-1")
        }
        await flushMainActor()
        XCTAssertEqual(socket.sentTexts.count, 0, "The early create waits for gateway.ready before going out")

        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "gateway.ready", "payload": [String: Any]()]
        ], to: socket)
        await waitForSends(2, on: socket)

        let create = try XCTUnwrap(socket.sentTexts.compactMap { text -> [String: Any]? in
            guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)),
                  let frame = object as? [String: Any],
                  frame["method"] as? String == "session.create" else { return nil }
            return frame
        }.first, "the waiting session.create")
        let params = try XCTUnwrap(create["params"] as? [String: Any])
        XCTAssertEqual(params["source"] as? String, "desktop")
        XCTAssertEqual(params["cols"] as? Int, 96)
        XCTAssertNil(params["request_id"], "hermes dashboard refuses request_id on session.create")
        XCTAssertFalse(client.speaksSessionAuthority)

        try await deliverFrame([
            "jsonrpc": "2.0", "id": try XCTUnwrap(create["id"] as? Int),
            "result": ["session_id": "rt-dashboard", "stored_session_id": "st-dashboard"]
        ], to: socket)
        let created = try await awaitResult(of: early, "the early dashboard create's answer")
        XCTAssertEqual(created.sessionId, "rt-dashboard")
        client.disconnect()
    }

    func testNavigationDuringReadyWaitDoesNotWriteASupersededCreate() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        defer { client.disconnect() }
        var current = true
        let early = Task {
            try await client.createSession(requestID: "obsolete", stillCurrent: { current })
        }
        await flushMainActor()
        current = false
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "gateway.ready", "payload": ["session_authority": true]]
        ], to: socket)
        do {
            _ = try await awaitResult(of: early, "superseded create")
            XCTFail("The create outlived the screen that requested it")
        } catch is CancellationError {}
        XCTAssertFalse(socket.sentTexts.contains { $0.contains("session.create") })
    }

    /// A drop before `gateway.ready` fails the waiting create instead of
    /// leaving it suspended or sending a create on the dead socket.
    func testEarlyCreateWithRequestIDFailsWhenTheSocketDropsBeforeReady() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        let early = Task {
            try await client.createSession(requestID: "early-drop-1")
        }
        await flushMainActor()
        XCTAssertEqual(socket.sentTexts.count, 0)

        socket.failReceive(URLError(.networkConnectionLost))
        await flushMainActor()
        do {
            _ = try await awaitResult(of: early, "the dropped early create")
            XCTFail("The early create must fail with the socket")
        } catch HermesError.connectionClosed {}
        XCTAssertEqual(socket.sentTexts.count, 0, "No create went out on the dead socket")
        client.disconnect()
    }

    /// A server that never sends its ready, or a create cancelled while it waits, ends the wait
    /// with nothing sent (issue 5134).
    func testEarlyCreateWithRequestIDEndsAtItsDeadlineOrWhenCancelledWithNothingSent() async throws {
        for cancels in [false, true] {
            let (client, socket) = try await connectedClientForServerRequests()
            defer { client.disconnect() }
            client.gatewayReadyTimeout = cancels ? .seconds(60) : .milliseconds(20)
            let early = Task {
                try await client.createSession(requestID: "early-no-ready")
            }
            await flushMainActor()
            if cancels { early.cancel() }
            do {
                _ = try await awaitResult(of: early, "the create that never heard a ready")
                XCTFail("The create must not go out without the ready")
            } catch is CancellationError {
                XCTAssertTrue(cancels)
            } catch HermesError.timeout {
                XCTAssertFalse(cancels)
            }
            // A ready that comes after all finds nothing waiting to send.
            try await deliverFrame([
                "jsonrpc": "2.0", "method": "event",
                "params": ["type": "gateway.ready", "payload": ["session_authority": true]]
            ], to: socket)
            await flushMainActor()
            XCTAssertFalse(socket.sentTexts.contains { $0.contains("session.create") })
        }
    }

    func testCreateSessionWithCwdMarksCwdExplicitAndDropsItWhenTheGatewayRefusesTheKey() async throws {
        // Creating a chat inside a project must send `cwd_explicit: true` so
        // Hermes doesn't override the project folder with a named profile's
        // `terminal.cwd` or drop a remote/container folder (issue 3910). A
        // gateway predating `cwd_explicit` refuses the unknown key with 4000
        // before running anything: the create is resent once without it, and
        // later creates on the same socket leave it out.
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete")

        func nextRequest(_ phase: String, after send: () -> Void) async throws -> [String: Any] {
            let sent = Gate()
            socket.onSend = { sent.signal() }
            send()
            try await sent.wait(phase)
            return try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
            )
        }
        func deliver(_ payload: [String: Any]) throws {
            socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: payload), encoding: .utf8)))
        }

        // Plain create (no cwd) sends neither `cwd` nor `cwd_explicit`.
        var createTask: Task<(sessionId: String, storedSessionId: String?, profile: String?), Error>?
        let plain = try await nextRequest("plain session.create") {
            createTask = Task { try await client.createSession() }
        }
        let plainParams = try XCTUnwrap(plain["params"] as? [String: Any])
        XCTAssertNil(plainParams["cwd"])
        XCTAssertNil(plainParams["cwd_explicit"])
        try deliver([
            "jsonrpc": "2.0", "id": try XCTUnwrap(plain["id"] as? Int),
            "result": ["session_id": "rt-plain", "stored_session_id": "st-plain"]
        ])
        _ = try await awaitResult(of: try XCTUnwrap(createTask), "the plain session.create response")

        // Project create sends `cwd` and `cwd_explicit: true`.
        let first = try await nextRequest("project session.create") {
            createTask = Task { try await client.createSession(cwd: "/repo/app") }
        }
        var params = try XCTUnwrap(first["params"] as? [String: Any])
        XCTAssertEqual(params["cwd"] as? String, "/repo/app")
        XCTAssertEqual(params["cwd_explicit"] as? Bool, true)

        // Older gateway refuses `cwd_explicit` with 4000: resend once without it.
        let firstID = try XCTUnwrap(first["id"] as? Int)
        let retry = try await nextRequest("the resend without cwd_explicit") {
            try? deliver([
                "jsonrpc": "2.0", "id": firstID,
                "error": [
                    "code": 4000,
                    "message": "invalid params for session.create: cwd_explicit: Extra inputs are not permitted"
                ]
            ])
        }
        params = try XCTUnwrap(retry["params"] as? [String: Any])
        XCTAssertEqual(params["cwd"] as? String, "/repo/app")
        XCTAssertNil(params["cwd_explicit"])
        try deliver([
            "jsonrpc": "2.0", "id": try XCTUnwrap(retry["id"] as? Int),
            "result": ["session_id": "rt-1", "stored_session_id": "st-1"]
        ])
        let created = try await awaitResult(of: try XCTUnwrap(createTask), "the resent session.create response")
        XCTAssertEqual(created.sessionId, "rt-1")
        XCTAssertEqual(created.storedSessionId, "st-1")

        // Later project creates on the same socket skip `cwd_explicit` at once.
        let later = try await nextRequest("a later project session.create") {
            createTask = Task { try await client.createSession(cwd: "/repo/other") }
        }
        params = try XCTUnwrap(later["params"] as? [String: Any])
        XCTAssertEqual(params["cwd"] as? String, "/repo/other")
        XCTAssertNil(params["cwd_explicit"])
        try deliver([
            "jsonrpc": "2.0", "id": try XCTUnwrap(later["id"] as? Int),
            "result": ["session_id": "rt-2", "stored_session_id": "st-2"]
        ])
        _ = try await awaitResult(of: try XCTUnwrap(createTask), "the later session.create response")
        client.disconnect()
    }

    func testCreateSessionCarriesPreselectedModelAndProvider() async throws {
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete")

        let sent = Gate()
        socket.onSend = { sent.signal() }
        let createTask = Task {
            try await client.createSession(model: "qwen4-test", provider: "coder")
        }
        try await sent.wait("session.create with the preselected model")
        let request = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)
        ) as? [String: Any])
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["model"] as? String, "qwen4-test")
        XCTAssertEqual(params["provider"] as? String, "coder")

        socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": try XCTUnwrap(request["id"] as? Int),
            "result": ["session_id": "rt-preselected", "stored_session_id": "st-preselected"]
        ]), encoding: .utf8)))
        let created = try await awaitResult(of: createTask, "the preselected session.create response")
        XCTAssertEqual(created.sessionId, "rt-preselected")
        client.disconnect()
    }

    /// Issue 5040: from Hermes 1.0.7 the create's answer carries the chat's
    /// settings and no `session.info` comes before its first turn, so the
    /// chip read "Model" until then. The new chat takes them from the
    /// answer; an answer without any leaves them blank until session.info.
    func testANewChatShowsTheModelItsCreateAnswered() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        let appState = AppState(defaults: makeScratchDefaults("NewChatModel"), loadSavedConnection: false)
        appState.connection = HermesConnection(baseUrl: "https://test.example", ticket: "ticket")
        appState.client = client
        appState.isConnected = true

        func newChat(_ id: String, info: [String: Any]?) async throws {
            appState.runtime.model = "previous-model"
            appState.runtime.provider = "previous"
            appState.runtime.serviceTier = "ultrafast"
            appState.runtime.reasoningEffort = "low"
            let sentBefore = socket.sentTexts.count
            let creating = Task<String?, Error> {
                await appState.createAndReconcileSession(
                    using: client, profile: appState.activeProfile, token: appState.beginReconciliation()
                )
            }
            func createFrame() -> [String: Any]? {
                socket.sentTexts.dropFirst(sentBefore).lazy
                    .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
                    .first { $0["method"] as? String == "session.create" }
            }
            for _ in 0..<600 where createFrame() == nil { try await Task.sleep(for: .milliseconds(5)) }
            let create = try XCTUnwrap(createFrame(), "session.create")
            var result: [String: Any] = ["session_id": id, "stored_session_id": "stored-\(id)"]
            result["info"] = info
            try await deliverFrame(["jsonrpc": "2.0", "id": try XCTUnwrap(create["id"] as? Int), "result": result], to: socket)
            let created = try await awaitResult(of: creating, "the new chat")
            XCTAssertEqual(created, id)
        }

        try await newChat("rt-1", info: [
            "model": "qwen4-test", "provider": "coder", "reasoning_effort": "high", "fast": true, "service_tier": "fast"
        ])
        XCTAssertEqual(appState.runtime.model, "qwen4-test")
        XCTAssertEqual(appState.runtime.provider, "coder")
        XCTAssertEqual(appState.runtime.reasoningEffort, "high")
        XCTAssertTrue(appState.runtime.fast)
        XCTAssertEqual(appState.runtime.serviceTier, "fast")
        XCTAssertEqual(appState.sessions.first?.model, "qwen4-test", "its row in the list names it too")

        try await newChat("rt-2", info: nil)
        XCTAssertEqual(appState.runtime.model, "", "never the previous chat's")
        XCTAssertEqual(appState.runtime.provider, "")
        XCTAssertEqual(appState.runtime.serviceTier, "")
        client.disconnect()
    }

    func testBranchSessionWithCwdMarksCwdExplicitAndDropsItWhenTheGatewayRefusesTheKey() async throws {
        // A branch of a project chat is created in its folder like any other
        // (issue 4001, from 3910): the legacy `session.create` carries the
        // provenance too, so a named profile's `terminal.cwd` can't take it
        // elsewhere, and a gateway that refuses the key is resent once
        // without it and remembered.
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete")
        let branchMessages = [SessionBranchMessage(role: .user, content: "Hi")]

        func nextRequest(_ phase: String, after send: () -> Void) async throws -> [String: Any] {
            let sent = Gate()
            socket.onSend = { sent.signal() }
            send()
            try await sent.wait(phase)
            return try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
            )
        }
        func deliver(_ payload: [String: Any]) throws {
            socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: payload), encoding: .utf8)))
        }

        // A branch with no folder sends neither `cwd` nor `cwd_explicit`.
        var branchTask: Task<(sessionId: String, storedSessionId: String?, profile: String?), Error>?
        let plain = try await nextRequest("the branch's plain session.create") {
            branchTask = Task {
                try await client.branchSession(
                    parentSessionId: "parent-1", messages: branchMessages, title: "Branch", cwd: nil
                )
            }
        }
        let plainParams = try XCTUnwrap(plain["params"] as? [String: Any])
        XCTAssertNil(plainParams["cwd"])
        XCTAssertNil(plainParams["cwd_explicit"])
        try deliver([
            "jsonrpc": "2.0", "id": try XCTUnwrap(plain["id"] as? Int),
            "result": ["session_id": "rt-branch-plain"]
        ])
        _ = try await awaitResult(of: try XCTUnwrap(branchTask), "the plain branch response")

        // A project branch sends `cwd` and `cwd_explicit: true`.
        let first = try await nextRequest("the project branch's session.create") {
            branchTask = Task {
                try await client.branchSession(
                    parentSessionId: "parent-1", messages: branchMessages, title: "Branch", cwd: "/repo/app"
                )
            }
        }
        var params = try XCTUnwrap(first["params"] as? [String: Any])
        XCTAssertEqual(params["cwd"] as? String, "/repo/app")
        XCTAssertEqual(params["cwd_explicit"] as? Bool, true)

        // Older gateway refuses `cwd_explicit` with 4000: resend once without it.
        let firstID = try XCTUnwrap(first["id"] as? Int)
        let retry = try await nextRequest("the branch's resend without cwd_explicit") {
            try? deliver([
                "jsonrpc": "2.0", "id": firstID,
                "error": [
                    "code": 4000,
                    "message": "invalid params for session.create: cwd_explicit: Extra inputs are not permitted"
                ]
            ])
        }
        params = try XCTUnwrap(retry["params"] as? [String: Any])
        XCTAssertEqual(params["cwd"] as? String, "/repo/app")
        XCTAssertNil(params["cwd_explicit"])
        try deliver([
            "jsonrpc": "2.0", "id": try XCTUnwrap(retry["id"] as? Int),
            "result": ["session_id": "rt-branch-1"]
        ])
        _ = try await awaitResult(of: try XCTUnwrap(branchTask), "the resent branch response")

        // A later branch on the same socket leaves it out at once.
        let later = try await nextRequest("a later project branch's session.create") {
            branchTask = Task {
                try await client.branchSession(
                    parentSessionId: "parent-1", messages: branchMessages, title: "Branch", cwd: "/repo/other"
                )
            }
        }
        params = try XCTUnwrap(later["params"] as? [String: Any])
        XCTAssertEqual(params["cwd"] as? String, "/repo/other")
        XCTAssertNil(params["cwd_explicit"])
        try deliver([
            "jsonrpc": "2.0", "id": try XCTUnwrap(later["id"] as? Int),
            "result": ["session_id": "rt-branch-2"]
        ])
        _ = try await awaitResult(of: try XCTUnwrap(branchTask), "the later branch response")
        client.disconnect()
    }

    func testVoiceCorrectionsDistinguishAmbiguousDeliveryFromDefiniteRefusal() async throws {
        let (client, socket) = try await authorityClient()
        defer { client.disconnect() }
        let cases: [(voice: Bool, reply: [String: Any], ambiguous: Bool)] = [
            (true, ["status": "rejected", "execution_generation": 7], true),
            (true, ["status": "Rejected", "authority_epoch": "epoch"], true),
            (true, ["status": "rejected", "delivered": true], true),
            (true, ["status": "rejected", "execution_generation": 7, "delivered": 0], true),
            (true, ["status": "rejected", "execution_generation": 7, "delivered": false], false),
            (true, ["status": "rejected"], false),
            (false, ["status": "rejected", "execution_generation": 7], false),
        ]
        for (voice, reply, ambiguous) in cases {
            for method in ["session.steer", "session.redirect"] {
                let count = socket.sentTexts.count
                let request = Task<SessionRedirectOutcome, Error> {
                    if method == "session.steer" {
                        try await client.steer("sess-1", text: "change", voiceFollowUp: voice)
                        return .queued
                    }
                    return try await client.redirect("sess-1", text: "change", voiceFollowUp: voice)
                }
                try await answerRequest(on: socket, after: count, method: method, result: reply)
                do {
                    let outcome = try await awaitResult(of: request, method)
                    XCTAssertEqual(method, "session.redirect")
                    XCTAssertEqual(outcome, .rejected)
                    XCTAssertFalse(ambiguous)
                } catch HermesError.steerRejected {
                    XCTAssertEqual(method, "session.steer")
                    XCTAssertFalse(ambiguous)
                } catch HermesError.invalidResponse {
                    XCTAssertTrue(ambiguous)
                    XCTAssertTrue(VoiceBackgroundJobSupervisor.followUpMayHaveGone(HermesError.invalidResponse))
                }
                XCTAssertEqual(socket.sentTexts.count, count + 1)
            }
        }
    }

    func testStaleGenerationReadsTheSessionAgainAndSteersOnceMore() async throws {
        let (client, socket) = try await authorityClient()
        var count = socket.sentTexts.count
        let steer = Task<Void, Error> { try await client.steer("sess-1", text: "stop that") }
        try await answerRequest(on: socket, after: count, method: "session.steer", error: [
            "code": 4001, "message": "stale_generation", "data": ["reason": "stale_generation"]
        ])
        let resume = try await answerRequest(on: socket, after: count + 1, method: "session.resume", result: [
            "session_id": "sess-1", "running": true, "execution_generation": 7, "revision": 2
        ])
        XCTAssertNil(resume["inline_images"], "The authority refuses inline_images")
        let again = try await answerRequest(on: socket, after: count + 2, method: "session.steer", result: ["status": "queued"])
        XCTAssertEqual(again["execution_generation"] as? Int, 7)
        try await awaitResult(of: steer, "the second steer")

        // Nothing running: an interrupt has nothing to stop and goes no further.
        count = socket.sentTexts.count
        let interrupt = Task<Void, Error> { try await client.cancel("sess-1") }
        try await answerRequest(on: socket, after: count, method: "session.interrupt", error: [
            "code": 4001, "message": "stale_generation", "data": ["reason": "stale_generation"]
        ])
        try await answerRequest(on: socket, after: count + 1, method: "session.resume", result: [
            "session_id": "sess-1", "running": false, "execution_generation": 7
        ])
        try await awaitResult(of: interrupt, "the interrupt")
        XCTAssertEqual(socket.sentTexts.count, count + 2)
        client.disconnect()
    }

    func testCancelNamesTheTurnItStopped() async throws {
        let (client, socket) = try await authorityClient()
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "message.start", "session_id": "sess-1", "execution_generation": 5]
        ], to: socket)
        var count = socket.sentTexts.count
        var stop = Task<Int?, Error> { try await client.cancel("sess-1") }
        let first = try await answerRequest(on: socket, after: count, method: "session.interrupt", result: [:])
        XCTAssertEqual(first["execution_generation"] as? Int, 5)
        let stopped = try await awaitResult(of: stop, "the interrupt")
        XCTAssertEqual(stopped, 5)

        // A turn this socket never saw start: the stale refusal reads the
        // chat again, and the cancel names the turn it stopped there.
        count = socket.sentTexts.count
        stop = Task<Int?, Error> { try await client.cancel("sess-1") }
        try await answerRequest(on: socket, after: count, method: "session.interrupt", error: [
            "code": 4001, "message": "stale_generation", "data": ["reason": "stale_generation"]
        ])
        try await answerRequest(on: socket, after: count + 1, method: "session.resume", result: [
            "session_id": "sess-1", "running": true, "execution_generation": 9, "revision": 3
        ])
        let retried = try await answerRequest(on: socket, after: count + 2, method: "session.interrupt", result: [:])
        XCTAssertEqual(retried["execution_generation"] as? Int, 9)
        let restopped = try await awaitResult(of: stop, "the second interrupt")
        XCTAssertEqual(restopped, 9)

        // No turn runs after all: nothing was stopped, so no turn is named.
        count = socket.sentTexts.count
        stop = Task<Int?, Error> { try await client.cancel("sess-1") }
        try await answerRequest(on: socket, after: count, method: "session.interrupt", error: [
            "code": 4001, "message": "stale_generation", "data": ["reason": "stale_generation"]
        ])
        try await answerRequest(on: socket, after: count + 1, method: "session.resume", result: [
            "session_id": "sess-1", "running": false, "execution_generation": 9
        ])
        let none = try await awaitResult(of: stop, "the interrupt with nothing to stop")
        XCTAssertNil(none)

        // A turn that starts while the interrupt is in flight still runs:
        // the interrupt stopped the one before it.
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "message.start", "session_id": "sess-1", "execution_generation": 11]
        ], to: socket)
        count = socket.sentTexts.count
        stop = Task<Int?, Error> { try await client.cancel("sess-1") }
        await waitForSends(count + 1, on: socket)
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "message.start", "session_id": "sess-1", "execution_generation": 12]
        ], to: socket)
        let named = try await answerRequest(on: socket, after: count, method: "session.interrupt", result: [:])
        XCTAssertEqual(named["execution_generation"] as? Int, 11)
        let overtaken = try await awaitResult(of: stop, "the interrupt a newer turn overtook")
        XCTAssertEqual(overtaken, 11)
        XCTAssertEqual(client.runningTurnGeneration(for: "sess-1"), 12, "The newer turn still reads as running")
        client.disconnect()
    }

    func testEventsNameTheirTurnWhileDeliveredAndTheRunningTurnIsKnown() async throws {
        let (client, socket) = try await authorityClient()
        var seen: [Int?] = []
        var heardWithdrawal = false
        client.onEvent = { [weak client] event in
            if case .queuedMessageWithdrawn = event { heardWithdrawal = true }
            seen.append(client?.deliveringEventGeneration)
        }
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "message.start", "session_id": "sess-1", "execution_generation": 5]
        ], to: socket)
        XCTAssertEqual(seen, [5])
        XCTAssertNil(client.deliveringEventGeneration, "Only while the event is delivered")
        XCTAssertEqual(client.runningTurnGeneration(for: "sess-1"), 5)
        XCTAssertNil(client.runningTurnGeneration(for: "sess-2"))

        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "message.delta", "session_id": "sess-1", "execution_generation": 5,
                       "payload": ["text": "hi"]]
        ], to: socket)
        XCTAssertEqual(seen, [5, 5])
        XCTAssertEqual(client.runningTurnGeneration(for: "sess-1"), 5, "A delta leaves the turn running")

        // A background update behind it, replaced by a newer one: no turn's
        // end.
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "message.complete", "session_id": "sess-1", "admission_id": "adm-2",
                       "payload": ["text": "", "content": "", "admission_id": "adm-2", "outcome": "cancelled"]]
        ], to: socket)
        for _ in 0..<400 where !heardWithdrawal { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(heardWithdrawal, "the notice is read before the turn is checked")
        XCTAssertEqual(client.runningTurnGeneration(for: "sess-1"), 5, "A withdrawn message leaves the turn running")

        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "message.complete", "session_id": "sess-1", "execution_generation": 5,
                       "payload": ["text": "done"]]
        ], to: socket)
        XCTAssertNil(client.runningTurnGeneration(for: "sess-1"), "No turn runs after its end")
        client.disconnect()
    }

    /// A resume names the chat by its runtime and stored ids; its events
    /// name the runtime id alone. A turn's end and a discarded cut-off
    /// turn reach the stored id too, so a send by it never reads the chat
    /// as still running or held (#4778's review).
    func testEventsUnderTheRuntimeIdMoveTheFencesOfEveryNameTheResumeGave() async throws {
        let (client, socket) = try await authorityClient()
        let count = socket.sentTexts.count
        let open = Task<SessionResumeResult, Error> { try await client.openSession("chat-stored") }
        try await answerRequest(on: socket, after: count, method: "session.resume", result: [
            "session_id": "run-1", "stored_session_id": "chat-stored", "running": true,
            "execution_generation": 4, "revision": 1, "messages": [],
            "pending": [
                ["admission_id": "adm-1", "input_id": "sub-1", "text": "cut off", "status": "unknown", "sequence": 1,
                 "execution_generation": 3, "controls": [], "steering": false]
            ]
        ])
        _ = try await awaitResult(of: open, "the resume")
        XCTAssertEqual(client.runningTurnGeneration(for: "chat-stored"), 4)
        XCTAssertTrue(client.chatIsHeldByLostTurn("chat-stored"))

        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "session.info", "session_id": "run-1", "payload": ["pending": [Any]()]]
        ], to: socket)
        XCTAssertFalse(client.chatIsHeldByLostTurn("chat-stored"), "the discard reaches the stored id")
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "message.start", "session_id": "run-1", "execution_generation": 5]
        ], to: socket)
        XCTAssertEqual(client.runningTurnGeneration(for: "chat-stored"), 5, "the next turn's number too")
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "message.complete", "session_id": "run-1", "execution_generation": 5,
                       "payload": ["text": "done"]]
        ], to: socket)
        XCTAssertNil(client.runningTurnGeneration(for: "chat-stored"), "the turn's end reaches the stored id")
        XCTAssertNil(client.runningTurnGeneration(for: "run-1"))
        client.disconnect()
    }

    /// A stop under one of a chat's names ends the turn under all of them:
    /// an interrupt that went through, and a stale refusal whose reread
    /// finds nothing running (#4780's review).
    func testAStopUnderOneNameEndsTheTurnUnderEveryNameTheResumeGave() async throws {
        let (client, socket) = try await authorityClient()
        func resume(running: Bool, generation: Int) async throws {
            let count = socket.sentTexts.count
            let open = Task<SessionResumeResult, Error> { try await client.openSession("chat-stored") }
            try await answerRequest(on: socket, after: count, method: "session.resume", result: [
                "session_id": "run-1", "stored_session_id": "chat-stored", "running": running,
                "execution_generation": generation, "revision": 1, "messages": []
            ])
            _ = try await awaitResult(of: open, "the resume")
        }
        try await resume(running: true, generation: 4)
        XCTAssertEqual(client.runningTurnGeneration(for: "chat-stored"), 4)
        var count = socket.sentTexts.count
        var stop = Task<Int?, Error> { try await client.cancel("run-1") }
        try await answerRequest(on: socket, after: count, method: "session.interrupt", result: [:])
        let stoppedFirst = try await awaitResult(of: stop, "the interrupt")
        XCTAssertEqual(stoppedFirst, 4, "the stop reports the turn it named")
        XCTAssertNil(client.runningTurnGeneration(for: "chat-stored"), "stopped under the runtime id, ended under the stored id")

        try await resume(running: true, generation: 6)
        count = socket.sentTexts.count
        stop = Task<Int?, Error> { try await client.cancel("chat-stored") }
        try await answerRequest(on: socket, after: count, method: "session.interrupt", error: [
            "code": 4001, "message": "stale_generation", "data": ["reason": "stale_generation"]
        ])
        try await answerRequest(on: socket, after: count + 1, method: "session.resume", result: [
            "session_id": "run-1", "stored_session_id": "chat-stored", "running": false, "execution_generation": 6
        ])
        _ = try await awaitResult(of: stop, "the interrupt with nothing to stop")
        XCTAssertNil(client.runningTurnGeneration(for: "run-1"), "nothing runs under the runtime id either")
        XCTAssertNil(client.runningTurnGeneration(for: "chat-stored"))

        // A newer turn starts while the read after a refused stop is out:
        // the read's idle answer is about the older turn, and the newer one
        // keeps running under both names.
        try await resume(running: true, generation: 8)
        count = socket.sentTexts.count
        stop = Task<Int?, Error> { try await client.cancel("chat-stored") }
        try await answerRequest(on: socket, after: count, method: "session.interrupt", error: [
            "code": 4001, "message": "stale_generation", "data": ["reason": "stale_generation"]
        ])
        await waitForSends(count + 2, on: socket)
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "message.start", "session_id": "run-1", "execution_generation": 9]
        ], to: socket)
        try await answerRequest(on: socket, after: count + 1, method: "session.resume", result: [
            "session_id": "run-1", "stored_session_id": "chat-stored", "running": false, "execution_generation": 8
        ])
        let stopped = try await awaitResult(of: stop, "the interrupt that found the older turn idle")
        XCTAssertNil(stopped)
        XCTAssertEqual(client.runningTurnGeneration(for: "run-1"), 9)
        XCTAssertEqual(client.runningTurnGeneration(for: "chat-stored"), 9, "the newer turn runs under the stored id too")

        // A reread whose snapshot predates that start names the older turn;
        // its refusal ends that one only, and the newer turn keeps running
        // under both names.
        count = socket.sentTexts.count
        let steer = Task<Void, Error> { try await client.steer("chat-stored", text: "left") }
        try await answerRequest(on: socket, after: count, method: "session.steer", error: [
            "code": 4001, "message": "stale_generation", "data": ["reason": "stale_generation"]
        ])
        try await answerRequest(on: socket, after: count + 1, method: "session.resume", result: [
            "session_id": "run-1", "stored_session_id": "chat-stored", "running": true, "execution_generation": 8
        ])
        let retried = try await answerRequest(on: socket, after: count + 2, method: "session.steer", error: [
            "code": 4001, "message": "stale_generation", "data": ["reason": "stale_generation"]
        ])
        XCTAssertEqual(retried["execution_generation"] as? Int, 8, "the retry names Hermes' word")
        _ = try? await steer.value
        XCTAssertEqual(client.runningTurnGeneration(for: "run-1"), 9)
        XCTAssertEqual(client.runningTurnGeneration(for: "chat-stored"), 9, "the newer turn still runs under every name")
        client.disconnect()
    }

    func testAuthorityAnswersNameThePromptAndTheTurnThatAsked() async throws {
        let (client, socket) = try await authorityClient()
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": [
                "type": "approval.request", "session_id": "sess-1", "execution_generation": 3,
                "payload": ["prompt_id": "p-1", "execution_generation": 3, "command": "rm -rf build",
                            "description": "delete", "choices": ["once", "deny"]]
            ]
        ], to: socket)
        var count = socket.sentTexts.count
        let approve = Task<Bool, Error> {
            try await client.respondToApproval(sessionId: "sess-1", requestId: "p-1", choice: "once")
        }
        let approval = try await answerRequest(on: socket, after: count, method: "approval.respond", result: ["status": "resolved"])
        XCTAssertEqual(approval["prompt_id"] as? String, "p-1")
        XCTAssertEqual(approval["execution_generation"] as? Int, 3)
        XCTAssertEqual(approval["choice"] as? String, "once")
        XCTAssertNil(approval["request_id"])
        let resolved = try await awaitResult(of: approve, "the approval answer")
        XCTAssertTrue(resolved)

        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": [
                "type": "clarify.request", "session_id": "sess-1", "execution_generation": 3,
                "payload": ["prompt_id": "c-1", "execution_generation": 3, "question": "Which one?", "choices": ["A", "B"]]
            ]
        ], to: socket)
        count = socket.sentTexts.count
        let answer = Task<HermesClient.ClarifyResponseOutcome, Error> {
            try await client.respondToClarification(requestId: "c-1", answer: "A")
        }
        let clarify = try await answerRequest(on: socket, after: count, method: "clarify.respond", result: ["status": "resolved"])
        XCTAssertEqual(clarify["session_id"] as? String, "sess-1")
        XCTAssertEqual(clarify["prompt_id"] as? String, "c-1")
        XCTAssertEqual(clarify["execution_generation"] as? Int, 3)
        XCTAssertEqual(clarify["answer"] as? String, "A")
        XCTAssertNil(clarify["request_id"])
        let clarifyOutcome = try await awaitResult(of: answer, "the clarify answer")
        XCTAssertEqual(clarifyOutcome, .accepted(remaining: []))
        client.disconnect()
    }

    func testAuthorityRenameIsAMutationThatRetriesOnARevisionConflict() async throws {
        let (client, socket) = try await authorityClient()
        let count = socket.sentTexts.count
        let rename = Task<Void, Error> { try await client.setSessionTitle("sess-1", title: "Trip plans") }
        let first = try await answerRequest(on: socket, after: count, method: "session.mutate", error: [
            "code": 4001, "message": "revision_conflict",
            "data": ["reason": "revision_conflict", "revision": 5, "execution_generation": 2]
        ])
        XCTAssertEqual(first["operation"] as? String, "rename")
        XCTAssertEqual((first["payload"] as? [String: Any])?["title"] as? String, "Trip plans")
        XCTAssertEqual(first["expected_revision"] as? Int, 0)
        XCTAssertNil(first["expected_generation"], "A rename isn't fenced by the turn")
        let second = try await answerRequest(on: socket, after: count + 1, method: "session.mutate", result: ["revision": 6])
        XCTAssertEqual(second["expected_revision"] as? Int, 5, "The retry expects the revision the refusal named")
        XCTAssertNotEqual(second["request_id"] as? String, first["request_id"] as? String)
        try await awaitResult(of: rename, "the rename")
        client.disconnect()
    }

    func testAuthorityBranchKeepsRowsThroughTheReplyAndNamesTheTurn() async throws {
        let (client, socket) = try await authorityClient()
        // A resume's snapshot gives the fences the branch carries.
        let count = socket.sentTexts.count
        let resume = Task<SessionResumeResult, Error> { try await client.openSessionLegacy("sess-1") }
        let resumed = try await answerRequest(on: socket, after: count, method: "session.resume", result: [
            "session_id": "sess-1", "messages": [Any](), "running": false, "revision": 4, "execution_generation": 2
        ])
        XCTAssertNil(resumed["inline_images"], "The authority refuses inline_images")
        _ = try await awaitResult(of: resume, "the resume")

        let branch = Task<(sessionId: String, storedSessionId: String?, profile: String?), Error> {
            try await client.branchSession(
                parentSessionId: "sess-1",
                messages: [SessionBranchMessage(role: .user, content: "hi", rowId: 53),
                           SessionBranchMessage(role: .assistant, content: "hello", rowId: 54)],
                title: "Branch",
                cwd: nil
            )
        }
        let mutate = try await answerRequest(on: socket, after: count + 1, method: "session.mutate", result: [
            "session_id": "sess-1", "revision": 5, "execution_generation": 2, "operation": "branch",
            "branched_session_id": "sess-2", "copied_messages": 2
        ])
        XCTAssertEqual(mutate["operation"] as? String, "branch")
        XCTAssertEqual(mutate["expected_revision"] as? Int, 4)
        XCTAssertEqual(mutate["expected_generation"] as? Int, 2, "Hermes refuses a branch without the turn's generation")
        let payload = try XCTUnwrap(mutate["payload"] as? [String: Any])
        XCTAssertEqual(payload["through_message_id"] as? Int, 54)
        XCTAssertEqual(payload["title"] as? String, "Branch")
        let branched = try await awaitResult(of: branch, "the branch")
        XCTAssertEqual(branched.sessionId, "sess-2")
        client.disconnect()
    }

    func testAuthorityBranchFromAReplyWithNoRowAsksToReopenTheChat() async throws {
        let (client, socket) = try await authorityClient()
        let count = socket.sentTexts.count
        do {
            _ = try await client.branchSession(
                parentSessionId: "sess-1",
                messages: [SessionBranchMessage(role: .user, content: "hi", rowId: 53),
                           SessionBranchMessage(role: .assistant, content: "hello")],
                title: "Branch",
                cwd: nil
            )
            XCTFail("A branch point with no row can't be named on the authority")
        } catch is HermesClient.BranchPointUnknownError {
        }
        XCTAssertEqual(socket.sentTexts.count, count, "Nothing is sent without the reply's row")
        client.disconnect()
    }

    func testAuthorityModelPickAsksForConfirmationThenSendsItsToken() async throws {
        let (client, socket) = try await authorityClient()
        var count = socket.sentTexts.count
        let ask = Task<ModelSwitchOutcome, Error> {
            try await client.setModel("sess-1", model: "big", provider: "custom")
        }
        let first = try await answerRequest(on: socket, after: count, method: "session.mutate", result: [
            "session_id": "sess-1", "operation": "model", "status": "confirmation_required",
            "confirm_required": true, "confirm": "tok-1", "target_model": "big-resolved",
            "target_provider": "custom", "confirm_message": "LARGE CONTEXT MODEL SWITCH"
        ])
        XCTAssertEqual(first["operation"] as? String, "model")
        XCTAssertNotNil(first["expected_generation"], "Hermes refuses a model pick without the turn's generation")
        XCTAssertNil((first["payload"] as? [String: Any])?["confirm"])
        let asked = try await awaitResult(of: ask, "the guarded pick")
        XCTAssertTrue(asked.confirmRequired)
        XCTAssertEqual(asked.confirmMessage, "LARGE CONTEXT MODEL SWITCH")
        XCTAssertEqual(asked.model, "big-resolved", "Nothing applied yet: the target is named as Hermes resolved it")

        count = socket.sentTexts.count
        let confirm = Task<ModelSwitchOutcome, Error> {
            try await client.setModel("sess-1", model: "big", provider: "custom", confirmed: true)
        }
        let second = try await answerRequest(on: socket, after: count, method: "session.mutate", result: [
            "session_id": "sess-1", "revision": 3, "execution_generation": 2, "operation": "model",
            "model": "big-resolved", "provider": "custom"
        ])
        XCTAssertEqual((second["payload"] as? [String: Any])?["confirm"] as? String, "tok-1")
        let applied = try await awaitResult(of: confirm, "the confirmed pick")
        XCTAssertFalse(applied.confirmRequired)
        XCTAssertEqual(applied.model, "big-resolved")
        client.disconnect()
    }

    func testAnswersToPromptsThisSocketNeverSawReadThemFromTheResume() async throws {
        let (client, socket) = try await authorityClient()
        var count = socket.sentTexts.count
        let approve = Task<Bool, Error> {
            try await client.respondToApproval(sessionId: "sess-1", requestId: "p-9", choice: "deny")
        }
        try await answerRequest(on: socket, after: count, method: "session.resume", result: [
            "session_id": "sess-1", "messages": [Any](), "running": true, "revision": 1, "execution_generation": 6,
            "prompts": [["kind": "approval", "prompt_id": "p-9", "execution_generation": 6,
                         "command": "rm -rf x", "choices": ["once", "deny"]]]
        ])
        let approval = try await answerRequest(on: socket, after: count + 1, method: "approval.respond",
                                               result: ["status": "resolved", "prompt_id": "p-9"])
        XCTAssertEqual(approval["prompt_id"] as? String, "p-9")
        XCTAssertEqual(approval["execution_generation"] as? Int, 6)
        let resolved = try await awaitResult(of: approve, "the approval answer")
        XCTAssertTrue(resolved)

        count = socket.sentTexts.count
        let answer = Task<HermesClient.ClarifyResponseOutcome, Error> {
            try await client.respondToClarification(requestId: "c-9", answer: "a", sessionId: "sess-1")
        }
        try await answerRequest(on: socket, after: count, method: "session.resume", result: [
            "session_id": "sess-1", "messages": [Any](), "running": true, "revision": 1, "execution_generation": 6,
            "prompts": [["kind": "clarify", "prompt_id": "c-9", "execution_generation": 6,
                         "question": "Which one?", "choices": ["a", "b"]]]
        ])
        let clarify = try await answerRequest(on: socket, after: count + 1, method: "clarify.respond",
                                              result: ["status": "resolved", "prompt_id": "c-9"])
        XCTAssertEqual(clarify["prompt_id"] as? String, "c-9")
        XCTAssertEqual(clarify["execution_generation"] as? Int, 6)
        let clarifyOutcome = try await awaitResult(of: answer, "the clarify answer")
        XCTAssertEqual(clarifyOutcome, .accepted(remaining: []))

        // A prompt the resume no longer lists was answered elsewhere or ended.
        count = socket.sentTexts.count
        let late = Task<HermesClient.ClarifyResponseOutcome, Error> {
            try await client.respondToClarification(requestId: "c-gone", answer: "a", sessionId: "sess-1")
        }
        try await answerRequest(on: socket, after: count, method: "session.resume", result: [
            "session_id": "sess-1", "messages": [Any](), "running": false, "revision": 1,
            "execution_generation": 6, "prompts": [Any]()
        ])
        let lateOutcome = try await awaitResult(of: late, "the late answer")
        XCTAssertEqual(lateOutcome, .ended)
        XCTAssertEqual(socket.sentTexts.count, count + 1, "Nothing is answered for a prompt Hermes no longer waits on")
        client.disconnect()
    }

    func testAuthorityCompressMoveAndBusyModeTakeTheAuthorityShapes() async throws {
        let (client, socket) = try await authorityClient()
        var count = socket.sentTexts.count
        let compress = Task<SessionCompressResult, Error> {
            try await client.compressSession(sessionId: "sess-1", focusTopic: "names")
        }
        let compressed = try await answerRequest(on: socket, after: count, method: "session.mutate", result: [
            "session_id": "sess-1", "operation": "compress", "status": "noop",
            "summary": ["noop": true, "headline": "No changes from compression: 4 messages"]
        ])
        XCTAssertEqual(compressed["operation"] as? String, "compress")
        XCTAssertEqual((compressed["payload"] as? [String: Any])?["focus"] as? String, "names")
        XCTAssertNotNil(compressed["expected_generation"], "Hermes refuses a compress without the turn's generation")
        let compressResult = try await awaitResult(of: compress, "the compress")
        XCTAssertEqual(compressResult.summaryHeadline, "No changes from compression: 4 messages")
        XCTAssertFalse(compressResult.hasMessagesPayload, "No transcript came back, so none is cleared")

        count = socket.sentTexts.count
        let move = Task<String, Error> { try await client.moveSessionWorkspace("sess-1", cwd: "/work/trip") }
        let moved = try await answerRequest(on: socket, after: count, method: "session.mutate", result: [
            "session_id": "sess-1", "revision": 2, "execution_generation": 1, "operation": "workspace", "cwd": "/work/trip"
        ])
        XCTAssertEqual(moved["operation"] as? String, "workspace")
        XCTAssertEqual((moved["payload"] as? [String: Any])?["cwd"] as? String, "/work/trip")
        XCTAssertNotNil(moved["expected_generation"])
        let movedTo = try await awaitResult(of: move, "the move")
        XCTAssertEqual(movedTo, "/work/trip")

        // The authority answers the busy mode per chat, as it started: Settings
        // keeps it in the profile's config (AppState), and no socket call goes.
        count = socket.sentTexts.count
        do {
            _ = try await client.busyInputMode()
            XCTFail("The authority's busy mode is kept on the phone")
        } catch is HermesClient.BusyInputModeKeptOnPhone {}
        try await client.setBusyInputMode(.queue)
        XCTAssertEqual(socket.sentTexts.count, count, "No config.set busy on the authority")
        client.disconnect()
    }

    func testAuthorityAnswerForATurnThatEndedReadsAsNoLongerWaiting() async throws {
        let (client, socket) = try await authorityClient()
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": [
                "type": "clarify.request", "session_id": "sess-1", "execution_generation": 2,
                "payload": ["prompt_id": "c-2", "execution_generation": 2, "question": "Which?"]
            ]
        ], to: socket)
        var count = socket.sentTexts.count
        let stale = Task<HermesClient.ClarifyResponseOutcome, Error> {
            try await client.respondToClarification(requestId: "c-2", answer: "A")
        }
        try await answerRequest(on: socket, after: count, method: "clarify.respond", error: [
            "code": 4001, "message": "stale_generation", "data": ["reason": "stale_generation"]
        ])
        let staleOutcome = try await awaitResult(of: stale, "the stale answer")
        XCTAssertEqual(staleOutcome, .ended, "A turn that ended isn't a timeout")

        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": [
                "type": "clarify.request", "session_id": "sess-1", "execution_generation": 3,
                "payload": ["prompt_id": "c-3", "execution_generation": 3, "question": "Which?"]
            ]
        ], to: socket)
        count = socket.sentTexts.count
        let elsewhere = Task<HermesClient.ClarifyResponseOutcome, Error> {
            try await client.respondToClarification(requestId: "c-3", answer: "A")
        }
        try await answerRequest(on: socket, after: count, method: "clarify.respond",
                                result: ["status": "already_resolved", "prompt_id": "c-3"])
        let elsewhereOutcome = try await awaitResult(of: elsewhere, "the answer another surface beat")
        XCTAssertEqual(elsewhereOutcome, .answeredElsewhere, "Another surface's answer stands; this one wasn't taken")

        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": [
                "type": "approval.request", "session_id": "sess-1", "execution_generation": 3,
                "payload": ["prompt_id": "p-3", "execution_generation": 3, "command": "rm x"]
            ]
        ], to: socket)
        count = socket.sentTexts.count
        let beaten = Task<HermesClient.ApprovalResponseOutcome, Error> {
            try await client.respondToApprovalOutcome(sessionId: "sess-1", requestId: "p-3", choice: "once")
        }
        try await answerRequest(on: socket, after: count, method: "approval.respond",
                                result: ["status": "Already_Resolved", "prompt_id": "p-3"])
        let beatenOutcome = try await awaitResult(of: beaten, "the approval another surface beat")
        XCTAssertEqual(beatenOutcome, .answeredElsewhere, "Not a timeout: another surface answered it")
        client.disconnect()
    }

    func testAuthorityRetryAfterNoWordBackReadsAsNoLongerActiveNotAnotherSurfaces() async throws {
        let (client, socket) = try await authorityClient()
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": [
                "type": "approval.request", "session_id": "sess-1", "execution_generation": 4,
                "payload": ["prompt_id": "p-retry-4", "execution_generation": 4, "command": "rm x"]
            ]
        ], to: socket)
        // The first answer goes out and nothing comes back: Hermes may have
        // taken it.
        var count = socket.sentTexts.count
        let lost = Task<HermesClient.ApprovalResponseOutcome, Error> {
            try await client.respondToApprovalOutcome(sessionId: "sess-1", requestId: "p-retry-4", choice: "once")
        }
        await waitForSends(count + 1, on: socket)
        lost.cancel()
        do {
            _ = try await lost.value
            XCTFail("A cancelled answer throws")
        } catch {}
        // The retry hears already_resolved: this client's answer or a
        // timeout's, never another surface's.
        count = socket.sentTexts.count
        let retry = Task<HermesClient.ApprovalResponseOutcome, Error> {
            try await client.respondToApprovalOutcome(sessionId: "sess-1", requestId: "p-retry-4", choice: "once")
        }
        try await answerRequest(on: socket, after: count, method: "approval.respond",
                                result: ["status": "already_resolved", "prompt_id": "p-retry-4"])
        let retried = try await awaitResult(of: retry, "the retried approval")
        XCTAssertEqual(retried, .ended, "Neither approved nor another surface's")

        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": [
                "type": "clarify.request", "session_id": "sess-1", "execution_generation": 4,
                "payload": ["prompt_id": "c-retry-4", "execution_generation": 4, "question": "Which?"]
            ]
        ], to: socket)
        count = socket.sentTexts.count
        let lostAnswer = Task<HermesClient.ClarifyResponseOutcome, Error> {
            try await client.respondToClarification(requestId: "c-retry-4", answer: "A")
        }
        await waitForSends(count + 1, on: socket)
        lostAnswer.cancel()
        do {
            _ = try await lostAnswer.value
            XCTFail("A cancelled answer throws")
        } catch {}
        count = socket.sentTexts.count
        let retryAnswer = Task<HermesClient.ClarifyResponseOutcome, Error> {
            try await client.respondToClarification(requestId: "c-retry-4", answer: "A")
        }
        try await answerRequest(on: socket, after: count, method: "clarify.respond",
                                result: ["status": "already_resolved", "prompt_id": "c-retry-4"])
        let retriedAnswer = try await awaitResult(of: retryAnswer, "the retried answer")
        XCTAssertEqual(retriedAnswer, .ended)
        client.disconnect()
    }

    func testAuthorityMediaStaysWithItsSenderAndSubmission() async throws {
        let (client, socket) = try await authorityClient(profile: "default")
        let (other, otherSocket) = try await authorityClient(profile: "default")
        defer { client.disconnect(); other.disconnect() }
        let chat = "same-session"
        let media = HermesClient.PromptMedia(client, session: chat)
        let before = socket.sentTexts.count
        let clip = Task { try await client.attachMedia(chat, base64: "Y2xpcA==", filename: "only.mp4", media: media) }
        try await answerRequest(on: socket, after: before, method: "media.attach_bytes", result: [
            "path": "/synthetic/only.mp4", "mime": "video/mp4"
        ])
        _ = try await awaitResult(of: clip, "the staged clip")
        let otherBefore = otherSocket.sentTexts.count
        func refused(_ sender: HermesClient, _ session: String, hidden: Bool = false) async {
            do {
                _ = try await sender.sendPrompt(session, text: "unrelated", hidden: hidden, media: media)
                XCTFail("No other send can use this staging")
            } catch {
                XCTAssertTrue(error is HermesClient.MediaNotSent)
                XCTAssertFalse(AppState.isAmbiguousPromptDelivery(error))
            }
        }
        await refused(other, chat)
        await refused(client, "other-session")
        await refused(client, chat, hidden: true)
        client.noteSessionProfile("separate", for: [chat])
        await refused(client, chat)
        client.noteSessionProfile("default", for: [chat])
        XCTAssertEqual(otherSocket.sentTexts.count, otherBefore)
        XCTAssertEqual(socket.sentTexts.count, before + 1)
        let send = Task { try await client.sendPrompt(chat, text: "play", titlePreview: "title", media: media) }
        let first = try await answerRequest(on: socket, after: before + 1, method: "prompt.submit", error: [
            "code": 4000, "message": "invalid params for prompt.submit: title_preview: Extra inputs are not permitted"
        ])
        let again = try await answerRequest(on: socket, after: before + 2, method: "prompt.submit", result: ["status": "queued"])
        _ = try await awaitResult(of: send, "reshape")
        XCTAssertEqual(first["submission_id"] as? String, try XCTUnwrap(again["submission_id"] as? String))
        for params in [first, again] {
            XCTAssertEqual(params["attachments"] as? [[String: String]], [["path": "/synthetic/only.mp4", "mime": "video/mp4"]])
        }
        await refused(client, chat)
        XCTAssertEqual(socket.sentTexts.count, before + 3)
    }

    func testAuthorityPromptNamesTheChatsStagedPictures() async throws {
        let (client, socket) = try await authorityClient()
        var count = socket.sentTexts.count
        let media = HermesClient.PromptMedia(client, session: "sess-pics")
        let attach = Task<String?, Error> {
            try await client.attachImage("sess-pics", base64: "AAAA", filename: "a.png", media: media)
        }
        try await answerRequest(on: socket, after: count, method: "image.attach_bytes", result: [
            "attached": true, "path": "/h/cache/images/upload_a.png", "mime": "image/png"
        ])
        let path = try await awaitResult(of: attach, "the staged picture")
        XCTAssertEqual(path, "/h/cache/images/upload_a.png")
        count = socket.sentTexts.count
        let second = Task<String?, Error> {
            try await client.attachImage("sess-pics", base64: "BBBB", filename: "b.jpg", media: media)
        }
        try await answerRequest(on: socket, after: count, method: "image.attach_bytes", result: [
            "attached": true, "path": "/h/cache/images/upload_b.jpg", "mime": "image/jpeg"
        ])
        _ = try await awaitResult(of: second, "the second picture")
        // Taken back before the send: nothing to tell Hermes, and it isn't named.
        try await client.detachImage("sess-pics", path: "/h/cache/images/upload_b.jpg", media: media)
        XCTAssertEqual(socket.sentTexts.count, count + 1, "No image.detach on the authority")

        count = socket.sentTexts.count
        let send = Task<PromptSubmissionOutcome, Error> { try await client.sendPrompt("sess-pics", text: "look", media: media) }
        let sent = try await answerRequest(on: socket, after: count, method: "prompt.submit", result: ["status": "queued"])
        let attachments = try XCTUnwrap(sent["attachments"] as? [[String: String]])
        XCTAssertEqual(attachments, [["path": "/h/cache/images/upload_a.png", "mime": "image/png"]])
        _ = try await awaitResult(of: send, "the send")

        // The next message carries none.
        count = socket.sentTexts.count
        let next = Task<PromptSubmissionOutcome, Error> { try await client.sendPrompt("sess-pics", text: "again") }
        let nextSent = try await answerRequest(on: socket, after: count, method: "prompt.submit", result: ["status": "queued"])
        XCTAssertTrue(nextSent["attachments"] is NSNull, "Omission can adopt another send’s pending upload")
        _ = try await awaitResult(of: next, "the next send")
        client.disconnect()
    }

    func testAuthorityThatRefusesNoAttachmentsStillTakesTheWords() async throws {
        let (client, socket) = try await authorityClient()
        var count = socket.sentTexts.count
        let send = Task<PromptSubmissionOutcome, Error> { try await client.sendPrompt("sess-1", text: "hello") }
        let first = try await answerRequest(on: socket, after: count, method: "prompt.submit", error: [
            "code": 4001, "message": "invalid_params",
            "data": ["reason": "invalid_params", "fields": ["attachments"]]
        ])
        XCTAssertTrue(first["attachments"] is NSNull)
        let again = try await answerRequest(on: socket, after: count + 1, method: "prompt.submit", result: ["status": "queued"])
        _ = try await awaitResult(of: send, "the resent words")
        XCTAssertNil(again["attachments"])
        XCTAssertEqual(first["submission_id"] as? String, try XCTUnwrap(again["submission_id"] as? String))

        // Known from then on, so no later send pays the refusal again.
        count = socket.sentTexts.count
        let next = Task<PromptSubmissionOutcome, Error> { try await client.sendPrompt("sess-1", text: "again") }
        let nextSent = try await answerRequest(on: socket, after: count, method: "prompt.submit", result: ["status": "queued"])
        _ = try await awaitResult(of: next, "the next send")
        XCTAssertNil(nextSent["attachments"])
        client.disconnect()
    }

    func testARefusalAboutSomethingElseKeepsSayingNoAttachments() async throws {
        let (client, socket) = try await authorityClient()
        var count = socket.sentTexts.count
        let send = Task<PromptSubmissionOutcome, Error> { try await client.sendPrompt("sess-1", text: "hello") }
        // Names no field, and the words are refused without the key too.
        let refusal: [String: Any] = ["code": 4001, "message": "invalid_params", "data": ["reason": "invalid_params"]]
        let first = try await answerRequest(on: socket, after: count, method: "prompt.submit", error: refusal)
        XCTAssertTrue(first["attachments"] is NSNull)
        let again = try await answerRequest(on: socket, after: count + 1, method: "prompt.submit", error: refusal)
        XCTAssertNil(again["attachments"])
        do {
            _ = try await awaitResult(of: send, "the refused words")
            XCTFail("A send refused twice throws")
        } catch is RpcError {}

        // So the next one still says it has none, and takes no other's upload.
        count = socket.sentTexts.count
        let next = Task<PromptSubmissionOutcome, Error> { try await client.sendPrompt("sess-1", text: "again") }
        let nextSent = try await answerRequest(on: socket, after: count, method: "prompt.submit", result: ["status": "queued"])
        _ = try await awaitResult(of: next, "the next send")
        XCTAssertTrue(nextSent["attachments"] is NSNull)
        client.disconnect()
    }

    func testAuthorityRequestlessApprovalSendsNothing() async throws {
        let (client, socket) = try await authorityClient()
        let count = socket.sentTexts.count
        // Nothing says which of the chat's approvals an id-less card shows.
        let outcome = try await client.respondToApprovalOutcome(sessionId: "sess-1", choice: "once")
        XCTAssertEqual(outcome, .ended)
        XCTAssertEqual(socket.sentTexts.count, count, "Nothing was sent")
        client.disconnect()
    }

    func testAuthorityAnswerTheSocketRefusedIsNotReadAsTakenOnRetry() async throws {
        let (client, socket) = try await authorityClient()
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": [
                "type": "approval.request", "session_id": "sess-1", "execution_generation": 7,
                "payload": ["prompt_id": "p-unsent-7", "execution_generation": 7, "command": "rm z"]
            ]
        ], to: socket)
        // The socket refuses the frame: it never went out.
        socket.failsNextSend = URLError(.networkConnectionLost)
        do {
            _ = try await client.respondToApprovalOutcome(sessionId: "sess-1", requestId: "p-unsent-7", choice: "once")
            XCTFail("A refused send throws")
        } catch {}
        // Another surface answered meanwhile: not ours.
        let count = socket.sentTexts.count
        let retry = Task<HermesClient.ApprovalResponseOutcome, Error> {
            try await client.respondToApprovalOutcome(sessionId: "sess-1", requestId: "p-unsent-7", choice: "once")
        }
        try await answerRequest(on: socket, after: count, method: "approval.respond",
                                result: ["status": "already_resolved", "prompt_id": "p-unsent-7"])
        let retried = try await awaitResult(of: retry, "the retried approval")
        XCTAssertEqual(retried, .answeredElsewhere)
        client.disconnect()
    }

    func testAuthorityRetryOnANewClientReadsAPromptItsChatNoLongerListsAsNoLongerActive() async throws {
        let (client, socket) = try await authorityClient()
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": [
                "type": "approval.request", "session_id": "sess-1", "execution_generation": 5,
                "payload": ["prompt_id": "p-drop-5", "execution_generation": 5, "command": "rm x"]
            ]
        ], to: socket)
        let count = socket.sentTexts.count
        let lost = Task<HermesClient.ApprovalResponseOutcome, Error> {
            try await client.respondToApprovalOutcome(sessionId: "sess-1", requestId: "p-drop-5", choice: "once")
        }
        await waitForSends(count + 1, on: socket)
        lost.cancel()
        do {
            _ = try await lost.value
            XCTFail("A cancelled answer throws")
        } catch {}
        client.disconnect()

        // A reconnect builds a new client. The chat's resume no longer lists
        // the prompt while its turn runs on: an approval that timed out is
        // denied and the turn goes on too, so nothing says it was ours.
        let (fresh, freshSocket) = try await authorityClient()
        let freshCount = freshSocket.sentTexts.count
        let retry = Task<HermesClient.ApprovalResponseOutcome, Error> {
            try await fresh.respondToApprovalOutcome(sessionId: "sess-1", requestId: "p-drop-5", choice: "once")
        }
        try await answerRequest(on: freshSocket, after: freshCount, method: "session.resume", result: [
            "session_id": "sess-1", "messages": [Any](), "running": true, "revision": 1,
            "execution_generation": 5, "prompts": [Any]()
        ])
        let retried = try await awaitResult(of: retry, "the retried approval")
        XCTAssertEqual(retried, .ended, "A running turn doesn't say the answer was approved")
        fresh.disconnect()
    }

    func testAuthoritySendIntoARunningTurnReadsAsHeldForTheNextTurn() async throws {
        let (client, socket) = try await authorityClient()
        // An idle send: its own turn can start before the receipt comes back.
        var count = socket.sentTexts.count
        let idle = Task<PromptSubmissionOutcome, Error> { try await client.sendPrompt("sess-1", text: "first") }
        await waitForSends(count + 1, on: socket)
        let idleID = try XCTUnwrap(try sentFrame(socket)["id"] as? Int)
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "message.start", "session_id": "sess-1", "execution_generation": 1]
        ], to: socket)
        try await deliverFrame(["jsonrpc": "2.0", "id": idleID, "result": ["status": "queued", "sequence": 1]], to: socket)
        let idleOutcome = try await awaitResult(of: idle, "the idle send")
        XCTAssertEqual(idleOutcome, .accepted, "Its own turn starting first doesn't make it a held message")

        // The authority admits a send into the running turn as the next turn.
        count = socket.sentTexts.count
        let busy = Task<PromptSubmissionOutcome, Error> { try await client.sendPrompt("sess-1", text: "second") }
        try await answerRequest(on: socket, after: count, method: "prompt.submit", result: ["status": "queued", "sequence": 2])
        let busyOutcome = try await awaitResult(of: busy, "the send into the running turn")
        XCTAssertEqual(busyOutcome, .queued)

        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "message.complete", "session_id": "sess-1", "execution_generation": 1]
        ], to: socket)
        count = socket.sentTexts.count
        let after = Task<PromptSubmissionOutcome, Error> { try await client.sendPrompt("sess-1", text: "third") }
        try await answerRequest(on: socket, after: count, method: "prompt.submit", result: ["status": "queued", "sequence": 3])
        let afterOutcome = try await awaitResult(of: after, "the send after the turn ended")
        XCTAssertEqual(afterOutcome, .accepted)

        // A stopped turn: the next send starts its own, even before the
        // stopped turn's end arrives.
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "message.start", "session_id": "sess-1", "execution_generation": 2]
        ], to: socket)
        count = socket.sentTexts.count
        let stop = Task<Void, Error> { try await client.cancel("sess-1") }
        try await answerRequest(on: socket, after: count, method: "session.interrupt", result: [:])
        try await awaitResult(of: stop, "the interrupt")
        count = socket.sentTexts.count
        let afterStop = Task<PromptSubmissionOutcome, Error> { try await client.sendPrompt("sess-1", text: "fourth") }
        try await answerRequest(on: socket, after: count, method: "prompt.submit", result: ["status": "queued", "sequence": 4])
        let afterStopOutcome = try await awaitResult(of: afterStop, "the send after the interrupt")
        XCTAssertEqual(afterStopOutcome, .accepted)
        client.disconnect()
    }

    func testAuthorityQueueVerbsNameTheQueuedMessageInHermesShapes() async throws {
        // A named profile's connection: the verbs name it, since another
        // profile's chat is found only under its own (Send now in a Bot Chat
        // answered not_found without it).
        let (client, socket) = try await authorityClient(profile: "work")

        var count = socket.sentTexts.count
        let cancel = Task<QueuedPromptReceipt, Error> { try await client.cancelQueuedPrompt("sess-q", admissionID: "adm-2") }
        let cancelled = try await answerRequest(on: socket, after: count, method: "prompt.cancel", result: [
            "admission_id": "adm-2", "status": "terminal", "outcome": "cancelled", "sequence": 2
        ])
        XCTAssertEqual(cancelled as NSDictionary, ["session_id": "sess-q", "admission_id": "adm-2", "profile": "work"] as NSDictionary)
        let cancelReceipt = try await awaitResult(of: cancel, "the cancel")
        XCTAssertEqual(cancelReceipt.status, .terminal)
        XCTAssertEqual(cancelReceipt.outcome, "cancelled")

        count = socket.sentTexts.count
        let edit = Task<QueuedPromptReceipt, Error> {
            try await client.replaceQueuedPrompt("sess-q", admissionID: "adm-3", text: "new words", submissionID: "edit-1")
        }
        let edited = try await answerRequest(on: socket, after: count, method: "prompt.replace_queued", result: [
            "admission_id": "adm-4", "status": "queued", "sequence": 4
        ])
        XCTAssertEqual(edited as NSDictionary, [
            "session_id": "sess-q", "admission_id": "adm-3", "submission_id": "edit-1", "text": "new words", "profile": "work"
        ] as NSDictionary)
        let editReceipt = try await awaitResult(of: edit, "the edit")
        XCTAssertEqual(editReceipt.admissionID, "adm-4", "The edit is a new admission at the back of the line")

        count = socket.sentTexts.count
        let now = Task<QueuedPromptReceipt, Error> { try await client.sendQueuedPromptNow("sess-q", admissionID: "adm-4") }
        let steered = try await answerRequest(on: socket, after: count, method: "prompt.steer_queued", error: [
            "code": 4001, "message": "steer_unavailable",
            "data": ["reason": "steer_unavailable", "detail": "the running turn has no agent to take a steer yet"]
        ])
        XCTAssertEqual(steered as NSDictionary, ["session_id": "sess-q", "admission_id": "adm-4", "profile": "work"] as NSDictionary)
        do {
            _ = try await awaitResult(of: now, "the send now")
            XCTFail("Hermes refused it")
        } catch let error as RpcError {
            XCTAssertEqual(AppState.queueActionRefusal(error),
                           AppLocalization.string("Hermes can't take it into this reply yet. It stays queued."))
        }

        count = socket.sentTexts.count
        let discard = Task<QueuedPromptReceipt, Error> {
            try await client.discardLostPrompt("sess-q", admissionID: "adm-1", generation: 3)
        }
        let discarded = try await answerRequest(on: socket, after: count, method: "prompt.resolve_unknown", result: [
            "admission_id": "adm-1", "status": "terminal", "outcome": "interrupted", "execution_generation": 3
        ])
        XCTAssertEqual(discarded as NSDictionary, [
            "session_id": "sess-q", "admission_id": "adm-1", "execution_generation": 3, "profile": "work"
        ] as NSDictionary, "A discard names the lost turn by the generation it ran as")
        let discardReceipt = try await awaitResult(of: discard, "the discard")
        XCTAssertEqual(discardReceipt.outcome, "interrupted")
        client.disconnect()
    }

    func testAQueueVerbAWebappRefusesWithItsProfileGoesWithout() async throws {
        let (client, socket) = try await authorityClient(profile: "work")
        let count = socket.sentTexts.count
        let cancel = Task<QueuedPromptReceipt, Error> { try await client.cancelQueuedPrompt("sess-q", admissionID: "adm-2") }
        let first = try await answerRequest(on: socket, after: count, method: "prompt.cancel", error: [
            "code": 4001, "message": "invalid_params", "data": ["reason": "invalid_params"]
        ])
        XCTAssertEqual(first["profile"] as? String, "work")
        let again = try await answerRequest(on: socket, after: count + 1, method: "prompt.cancel", result: [
            "admission_id": "adm-2", "status": "terminal", "outcome": "cancelled", "sequence": 2
        ])
        XCTAssertEqual(again as NSDictionary, ["session_id": "sess-q", "admission_id": "adm-2"] as NSDictionary)
        let receipt = try await awaitResult(of: cancel, "the cancel")
        XCTAssertEqual(receipt.status, .terminal)

        // Remembered: the next queue verb goes without the profile at once.
        let next = socket.sentTexts.count
        let cancelAgain = Task<QueuedPromptReceipt, Error> { try await client.cancelQueuedPrompt("sess-q", admissionID: "adm-4") }
        let straight = try await answerRequest(on: socket, after: next, method: "prompt.cancel", result: [
            "admission_id": "adm-4", "status": "terminal", "outcome": "cancelled", "sequence": 3
        ])
        XCTAssertEqual(straight as NSDictionary, ["session_id": "sess-q", "admission_id": "adm-4"] as NSDictionary)
        _ = try await awaitResult(of: cancelAgain, "the second cancel")
        XCTAssertEqual(socket.sentTexts.count, next + 1, "Sent once, with no refused round trip")
        client.disconnect()
    }

    func testAQueueVerbRefusalNamingAnotherKeyStands() async throws {
        let (client, socket) = try await authorityClient(profile: "work")
        let count = socket.sentTexts.count
        let edit = Task<QueuedPromptReceipt, Error> {
            try await client.replaceQueuedPrompt("sess-q", admissionID: "adm-3", text: "new", submissionID: "edit-1")
        }
        _ = try await answerRequest(on: socket, after: count, method: "prompt.replace_queued", error: [
            "code": 4001, "message": "invalid_params", "data": ["reason": "invalid_params", "fields": ["submission_id"]]
        ])
        do {
            _ = try await awaitResult(of: edit, "the edit")
            XCTFail("The refusal stands")
        } catch let error as RpcError {
            XCTAssertEqual(error.fields, ["submission_id"])
        }
        XCTAssertEqual(socket.sentTexts.count, count + 1, "Not sent again without the profile")
        client.disconnect()
    }

    func testTheDashboardKeepsNoQueueSoItsVerbsSendNothing() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        try await advertise(socket, result: [:])
        let before = socket.sentTexts.count
        do {
            _ = try await client.cancelQueuedPrompt("sess-d", admissionID: "adm-1")
            XCTFail("hermes dashboard has no queue")
        } catch is HermesClient.QueueVerbsUnsupportedError {}
        let queue = try await client.queuedPrompts("sess-d")
        XCTAssertNil(queue)
        XCTAssertEqual(socket.sentTexts.count, before, "Nothing goes to a server without a queue")
        client.disconnect()
    }

    func testAuthorityResumeAndTurnStartNameTheChatsQueue() async throws {
        let (client, socket) = try await authorityClient()
        var seenAdmission: String?
        var started = false
        client.onEvent = { [weak client] event in
            if case .messageStart = event {
                started = true
                seenAdmission = client?.deliveringEventAdmissionID
            }
        }
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "message.start", "session_id": "sess-q", "execution_generation": 2,
                       "admission_id": "adm-2"]
        ], to: socket)
        XCTAssertTrue(started)
        XCTAssertEqual(seenAdmission, "adm-2", "A turn's start names the queued message it ran from")
        XCTAssertNil(client.deliveringEventAdmissionID, "Only while the event is delivered")

        let count = socket.sentTexts.count
        let open = Task<SessionResumeResult, Error> { try await client.openSession("sess-q") }
        try await answerRequest(on: socket, after: count, method: "session.resume", result: [
            "session_id": "sess-q", "running": false, "execution_generation": 2, "revision": 1, "messages": [],
            "pending": [
                ["admission_id": "adm-3", "input_id": "sub-3", "text": "later", "status": "queued", "sequence": 3,
                 "execution_generation": NSNull(), "controls": ["steer", "replace"], "steering": false],
                ["admission_id": "adm-1", "input_id": "sub-1", "text": "cut off", "status": "unknown", "sequence": 1,
                 "execution_generation": 1, "controls": [], "steering": false]
            ]
        ])
        let resumed = try await awaitResult(of: open, "the resume")
        let queue = try XCTUnwrap(resumed.snapshot.queuedPrompts)
        XCTAssertEqual(queue.map(\.admissionID), ["adm-1", "adm-3"], "Oldest first")
        XCTAssertEqual(queue.first?.status, .unknown)
        XCTAssertEqual(queue.first?.executionGeneration, 1)
        XCTAssertEqual(queue.last?.inputID, "sub-3")
        XCTAssertTrue(queue.last?.canSendNow == true && queue.last?.canEdit == true)
        XCTAssertTrue(client.chatIsHeldByLostTurn("sess-q"), "A cut-off turn with nothing started holds the chat")
        // Discarded elsewhere: the next session.info lists no cut-off turn.
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "session.info", "session_id": "sess-q",
                       "payload": ["running": false, "pending": [
                           ["admission_id": "adm-3", "input_id": "sub-3", "text": "later", "status": "queued", "sequence": 3,
                            "execution_generation": NSNull(), "controls": ["steer", "replace"], "steering": false]
                       ]]]
        ], to: socket)
        XCTAssertFalse(client.chatIsHeldByLostTurn("sess-q"))
        client.disconnect()
    }

    func testTheDockShowsWaitingAndCutOffMessagesOnly() {
        let store = AuthorityQueueStore()
        store.apply([
            QueuedPrompt(admissionID: "a", text: "cut off", status: .unknown, executionGeneration: 1, sequence: 1),
            QueuedPrompt(admissionID: "b", text: "running", status: .started, sequence: 2),
            QueuedPrompt(admissionID: "c", text: "steering", status: .queued, sequence: 3, steering: true),
            QueuedPrompt(admissionID: "d", text: "waiting", status: .queued, sequence: 4)
        ], for: "sess-q")
        XCTAssertEqual(store.lost.map(\.admissionID), ["a"])
        XCTAssertEqual(store.queued.map(\.admissionID), ["d"], "A message on its way into the turn isn't waiting")
        store.setWorking("d", true)
        store.notice = "refused"
        store.apply(store.rows.filter { $0.admissionID != "d" }, for: "sess-q")
        XCTAssertTrue(store.working.isEmpty, "A row Hermes no longer lists has nothing to wait for")
        XCTAssertEqual(store.notice, "refused")
        store.apply([], for: "sess-other")
        XCTAssertNil(store.notice, "Another chat's queue starts clean")
        XCTAssertTrue(store.isEmpty)
        XCTAssertNil(QueuedPrompt.list(from: nil), "No list says nothing about the queue")
    }

    func testARefusedQueueActionSaysWhatHappenedToTheMessage() {
        func words(_ reason: String) -> String {
            AppState.queueActionRefusal(RpcError(code: 4001, message: reason, reason: reason))
        }
        XCTAssertEqual(words("steer_unavailable"), "Hermes can't take it into this reply yet. It stays queued.")
        XCTAssertEqual(words("session_idle"), "No reply is running to send it into. It runs next.")
        XCTAssertEqual(words("admission_terminal"), "That message isn't waiting any more.")
        XCTAssertEqual(AppState.queueActionRefusal(URLError(.timedOut)),
                       "Hermes couldn't be reached. Check the queue before you try again.")
        // Only a refusal saying the row is gone lets its words go back to the draft.
        for reason in ["not_found", "stale_generation", "admission_terminal"] {
            XCTAssertTrue(AppState.refusalMeansSettled(RpcError(code: 4001, message: reason, reason: reason)), reason)
        }
        XCTAssertFalse(AppState.refusalMeansSettled(RpcError(code: 4001, message: "steer_unavailable", reason: "steer_unavailable")))
        XCTAssertFalse(AppState.refusalMeansSettled(URLError(.timedOut)), "No answer is handled as unreachable")
    }

    func testAuthorityResumeTakenBeforeASeenTurnStartedLeavesItRunning() async throws {
        let (client, socket) = try await authorityClient()
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "message.start", "session_id": "sess-1", "execution_generation": 2]
        ], to: socket)
        // An unseen card's answer reads the chat; Hermes took that snapshot
        // before turn 2 started and answers after its start arrived.
        var count = socket.sentTexts.count
        let answer = Task<HermesClient.ClarifyResponseOutcome, Error> {
            try await client.respondToClarification(requestId: "c-old", answer: "a", sessionId: "sess-1")
        }
        try await answerRequest(on: socket, after: count, method: "session.resume", result: [
            "session_id": "sess-1", "messages": [Any](), "running": false, "revision": 1, "execution_generation": 1,
            "prompts": [Any]()
        ])
        _ = try await awaitResult(of: answer, "the unseen card's answer")

        count = socket.sentTexts.count
        let send = Task<PromptSubmissionOutcome, Error> { try await client.sendPrompt("sess-1", text: "next") }
        try await answerRequest(on: socket, after: count, method: "prompt.submit", result: ["status": "queued", "sequence": 1])
        let outcome = try await awaitResult(of: send, "the send during turn 2")
        XCTAssertEqual(outcome, .queued, "A snapshot older than turn 2 doesn't say turn 2 ended")
        client.disconnect()
    }

    func testAuthorityUnseenCardWhoseChatCouldNotBeReadSendsNothingAndSaysSo() async throws {
        let (client, socket) = try await authorityClient()
        var count = socket.sentTexts.count
        let answer = Task<HermesClient.ClarifyResponseOutcome, Error> {
            try await client.respondToClarification(requestId: "c-unseen", answer: "a", sessionId: "sess-1")
        }
        try await answerRequest(on: socket, after: count, method: "session.resume", error: [
            "code": 5000, "message": "internal error"
        ])
        do {
            _ = try await answer.value
            XCTFail("A chat that couldn't be read doesn't settle the card")
        } catch {
            XCTAssertTrue(error is HermesClient.AnswerNotSent, "Never sent, not refused: \(error)")
        }
        XCTAssertFalse(socket.sentTexts.dropFirst(count).contains { $0.contains("clarify.respond") })

        count = socket.sentTexts.count
        let approval = Task<HermesClient.ApprovalResponseOutcome, Error> {
            try await client.respondToApprovalOutcome(sessionId: "sess-1", requestId: "a-unseen", choice: "once")
        }
        try await answerRequest(on: socket, after: count, method: "session.resume", error: [
            "code": 5000, "message": "internal error"
        ])
        do {
            _ = try await approval.value
            XCTFail("A chat that couldn't be read doesn't settle the approval")
        } catch {
            XCTAssertTrue(error is HermesClient.AnswerNotSent, "Never sent, not refused: \(error)")
        }
        XCTAssertFalse(socket.sentTexts.dropFirst(count).contains { $0.contains("approval.respond") })
        client.disconnect()
    }

    func testAuthorityStaleTurnAndUnseenQuestionReadTheBotChatUnderItsProfile() async throws {
        let (client, socket) = try await authorityClient()
        var count = socket.sentTexts.count
        let steer = Task<Void, Error> { try await client.steer("bot-sess", text: "go left", profile: "furina") }
        try await answerRequest(on: socket, after: count, method: "session.steer", error: [
            "code": 4001, "message": "stale_generation", "data": ["reason": "stale_generation"]
        ])
        let resume = try await answerRequest(on: socket, after: count + 1, method: "session.resume", result: [
            "session_id": "bot-sess", "messages": [Any](), "running": true, "revision": 1, "execution_generation": 7
        ])
        XCTAssertEqual(resume["profile"] as? String, "furina", "A bot chat is only found under its own profile")
        let again = try await answerRequest(on: socket, after: count + 2, method: "session.steer", result: ["status": "queued"])
        XCTAssertEqual(again["execution_generation"] as? Int, 7)
        try await awaitResult(of: steer, "the steer")

        count = socket.sentTexts.count
        let answer = Task<HermesClient.ClarifyResponseOutcome, Error> {
            try await client.respondToClarification(requestId: "c-bot", answer: "a", sessionId: "bot-sess", profile: "furina")
        }
        let clarifyResume = try await answerRequest(on: socket, after: count, method: "session.resume", result: [
            "session_id": "bot-sess", "messages": [Any](), "running": true, "revision": 1, "execution_generation": 7,
            "prompts": [["kind": "clarify", "prompt_id": "c-bot", "execution_generation": 7, "question": "Which?"]]
        ])
        XCTAssertEqual(clarifyResume["profile"] as? String, "furina")
        let clarifyAnswer = try await answerRequest(on: socket, after: count + 1, method: "clarify.respond",
                                                    result: ["status": "resolved", "prompt_id": "c-bot"])
        XCTAssertEqual(clarifyAnswer["profile"] as? String, "furina", "Named as the approval answer names it")
        let outcome = try await awaitResult(of: answer, "the bot chat's answer")
        XCTAssertEqual(outcome, .accepted(remaining: []))
        client.disconnect()
    }

    func testAuthorityResumeKeepsAPromptTheRunningTurnAskedAfterItsSnapshot() async throws {
        let (client, socket) = try await authorityClient()
        // The approval's event lands after Hermes took the resume's snapshot,
        // so the reply doesn't list it, though its turn still runs.
        var count = socket.sentTexts.count
        let steerless = Task<Void, Error> { try await client.cancel("sess-1") }
        try await answerRequest(on: socket, after: count, method: "session.interrupt", error: [
            "code": 4001, "message": "stale_generation", "data": ["reason": "stale_generation"]
        ])
        await waitForSends(count + 2, on: socket)
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": [
                "type": "approval.request", "session_id": "sess-1", "execution_generation": 3,
                "payload": ["prompt_id": "p-new", "execution_generation": 3, "command": "ls"]
            ]
        ], to: socket)
        try await answerRequest(on: socket, after: count + 1, method: "session.resume", result: [
            "session_id": "sess-1", "messages": [Any](), "running": true, "revision": 1,
            "execution_generation": 3, "prompts": [Any]()
        ])
        // A turn still runs, so the interrupt goes once more with its generation.
        let retried = try await answerRequest(on: socket, after: count + 2, method: "session.interrupt", result: [:])
        XCTAssertEqual(retried["execution_generation"] as? Int, 3)
        try await awaitResult(of: steerless, "the interrupt")

        count = socket.sentTexts.count
        let answer = Task<HermesClient.ApprovalResponseOutcome, Error> {
            try await client.respondToApprovalOutcome(sessionId: "sess-1", requestId: "p-new", choice: "once")
        }
        let params = try await answerRequest(on: socket, after: count, method: "approval.respond",
                                             result: ["status": "resolved", "prompt_id": "p-new"])
        XCTAssertEqual(params["prompt_id"] as? String, "p-new")
        let outcome = try await awaitResult(of: answer, "the answer to the running turn's prompt")
        XCTAssertEqual(outcome, .accepted)
        client.disconnect()
    }

    func testAuthorityResumeDropsPromptsItNoLongerListsAndRequestlessApprovalsAskNothing() async throws {
        let (client, socket) = try await authorityClient()
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": [
                "type": "approval.request", "session_id": "sess-1", "execution_generation": 2,
                "payload": ["prompt_id": "p-old", "execution_generation": 2, "command": "rm x"]
            ]
        ], to: socket)
        // Answered on another device: the next resume no longer lists it.
        var count = socket.sentTexts.count
        let steerless = Task<Void, Error> { try await client.cancel("sess-1") }
        try await answerRequest(on: socket, after: count, method: "session.interrupt", error: [
            "code": 4001, "message": "stale_generation", "data": ["reason": "stale_generation"]
        ])
        try await answerRequest(on: socket, after: count + 1, method: "session.resume", result: [
            "session_id": "sess-1", "messages": [Any](), "running": false, "revision": 1,
            "execution_generation": 2, "prompts": [Any]()
        ])
        try await awaitResult(of: steerless, "the idle interrupt")

        count = socket.sentTexts.count
        let late = Task<HermesClient.ApprovalResponseOutcome, Error> {
            try await client.respondToApprovalOutcome(sessionId: "sess-1", requestId: "p-old", choice: "once")
        }
        try await answerRequest(on: socket, after: count, method: "session.resume", result: [
            "session_id": "sess-1", "messages": [Any](), "running": false, "revision": 1,
            "execution_generation": 2, "prompts": [Any]()
        ])
        let lateOutcome = try await awaitResult(of: late, "the answer to a prompt the chat no longer lists")
        XCTAssertEqual(lateOutcome, .ended)
        XCTAssertEqual(socket.sentTexts.count, count + 1, "Nothing is answered for a prompt Hermes no longer waits on")

        count = socket.sentTexts.count
        let requestless = try await client.respondToApprovalOutcome(sessionId: "sess-1", choice: "once")
        XCTAssertEqual(requestless, .ended, "The authority names every approval it asks")
        XCTAssertEqual(socket.sentTexts.count, count, "The dashboard's requestless shape never goes to the authority")
        client.disconnect()
    }

    func testAuthorityStaleControlTakesTheSessionsGenerationEvenWhenLower() async throws {
        let (client, socket) = try await authorityClient()
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "message.start", "session_id": "sess-1", "execution_generation": 9]
        ], to: socket)
        let count = socket.sentTexts.count
        let steer = Task<Void, Error> { try await client.steer("sess-1", text: "left") }
        let first = try await answerRequest(on: socket, after: count, method: "session.steer", error: [
            "code": 4001, "message": "stale_generation", "data": ["reason": "stale_generation"]
        ])
        XCTAssertEqual(first["execution_generation"] as? Int, 9)
        try await answerRequest(on: socket, after: count + 1, method: "session.resume", result: [
            "session_id": "sess-1", "messages": [Any](), "running": true, "revision": 1, "execution_generation": 3
        ])
        let again = try await answerRequest(on: socket, after: count + 2, method: "session.steer", result: ["status": "queued"])
        XCTAssertEqual(again["execution_generation"] as? Int, 3, "Hermes' word on the running turn")
        try await awaitResult(of: steer, "the steer")
        XCTAssertEqual(client.runningTurnGeneration(for: "sess-1"), 9, "the turn whose start came after the read keeps its number")
        client.disconnect()
    }

    func testAModelConfirmTokenSurvivesASocketHandOff() async throws {
        let (outgoing, socket) = try await authorityClient()
        var count = socket.sentTexts.count
        let ask = Task<ModelSwitchOutcome, Error> {
            try await outgoing.setModel("sess-1", model: "big", provider: "custom")
        }
        try await answerRequest(on: socket, after: count, method: "session.mutate", result: [
            "session_id": "sess-1", "operation": "model", "status": "confirmation_required",
            "confirm_required": true, "confirm": "tok-1", "target_model": "big", "confirm_message": "Sure?"
        ])
        _ = try await awaitResult(of: ask, "the guarded pick")

        let incoming = HermesClient(
            connection: HermesConnection(baseUrl: "https://test.example", ticket: "ticket"),
            profile: nil,
            transportFactory: { FakeTransport() }
        )
        outgoing.sendsChangeEvents = true
        XCTAssertTrue(outgoing.handOffSocket(to: incoming))
        XCTAssertTrue(incoming.speaksSessionAuthority)
        XCTAssertTrue(incoming.sendsChangeEvents, "The same socket's gateway still pushes sessions.changed")
        count = socket.sentTexts.count
        let confirm = Task<ModelSwitchOutcome, Error> {
            try await incoming.setModel("sess-1", model: "big", provider: "custom", confirmed: true)
        }
        let second = try await answerRequest(on: socket, after: count, method: "session.mutate", result: [
            "session_id": "sess-1", "revision": 3, "execution_generation": 2, "operation": "model", "model": "big"
        ])
        XCTAssertEqual((second["payload"] as? [String: Any])?["confirm"] as? String, "tok-1",
                       "The same socket, so the same token")
        _ = try await awaitResult(of: confirm, "the confirmed pick")
        outgoing.disconnect()
        incoming.disconnect()
    }

    func testRefusalNamesTheVerbAndTheFieldsHermesRefused() throws {
        let data = Data(#"{"code":4001,"message":"invalid_params","data":{"reason":"invalid_params","fields":["submission_id","cols"],"revision":3,"execution_generation":2}}"#.utf8)
        var error = try JSONDecoder().decode(RpcError.self, from: data)
        XCTAssertEqual(error.fields, ["submission_id", "cols"])
        XCTAssertEqual(error.revision, 3)
        XCTAssertEqual(error.executionGeneration, 2)
        XCTAssertEqual(error.errorDescription, "invalid_params", "Without its verb a refusal reads as Hermes sent it")
        error.method = "prompt.submit"
        XCTAssertEqual(error.errorDescription, "Hermes refused prompt.submit (invalid_params, submission_id, cols)")
        XCTAssertEqual(
            RpcError(code: 4009, message: "session busy", method: "prompt.submit").errorDescription,
            "session busy",
            "A sentence from Hermes is shown as it is"
        )
    }

    /// Issue 5233: a gateway per profile answered every other profile with a
    /// bare "profile_mismatch"; the text says what to do instead.
    func testAProfileTheGatewayDoesNotServeSaysWhatToDo() throws {
        let error = RpcError(code: 4001, message: "profile_mismatch", reason: "profile_mismatch", method: "session.resume")
        let text = try XCTUnwrap(error.errorDescription)
        XCTAssertTrue(text.contains("hermes gateway migrate --multiplex"), text)
        XCTAssertEqual(error.reason, "profile_mismatch")
    }

    // MARK: - Roster adoption after opening a parent with no replayed start

    func testDelegateRosterAdoptionRetriesAHandlerError() async throws {
        for code in [-32000, -32603] {
            let (state, client, socket) = try await delegateRosterHarness()
            defer { client.disconnect() }
            let sent = Gate()
            socket.onSend = { sent.signal() }
            let adopt = Task { try Task.checkCancellation(); return await state.adoptDelegateRoster(for: "parent") }
            defer { adopt.cancel() }
            try await sent.wait("initial subagent.list")
            let firstID = try assertRosterRequest(on: socket)
            let retried = Gate()
            socket.onSend = { retried.signal() }
            try await deliverRosterError(code, id: firstID, to: socket)
            try await retried.wait("automatic subagent.list retry after \(code)", timeout: 6)
            let secondID = try assertRosterRequest(on: socket)
            XCTAssertNotEqual(firstID, secondID)
            try await deliverFrame(["jsonrpc": "2.0", "id": secondID, "result": [
                "subagents": [["subagent_id": "child", "status": "running", "goal": "Synthetic child"]]
            ]], to: socket)
            let roster = try await awaitResult(of: adopt, "adopt the successful retry")
            XCTAssertEqual(roster?.map(\.id), ["child"])
            XCTAssertEqual(state.delegateAgents.map(\.id), ["child"])
            XCTAssertEqual(socket.sentTexts.count, 2)
        }
    }

    func testDelegateRosterAdoptionDoesNotRetryRefusals() async throws {
        let refusals: [(Int, String?)] = [(-32601, nil), (-32602, nil), (4001, nil), (403, nil), (4090, nil), (-32000, "permission_denied")]
        for (code, reason) in refusals {
            let (state, client, socket) = try await delegateRosterHarness()
            defer { client.disconnect() }
            let sent = Gate()
            socket.onSend = { sent.signal() }
            let adopt = Task { try Task.checkCancellation(); return await state.adoptDelegateRoster(for: "parent") }
            defer { adopt.cancel() }
            try await sent.wait("initial subagent.list")
            try await deliverRosterError(code, id: assertRosterRequest(on: socket), to: socket, reason: reason)
            let roster = try await awaitResult(of: adopt, "finish without retrying refusal \(code)", timeout: 5)
            XCTAssertNil(roster)
            XCTAssertTrue(state.delegateAgents.isEmpty)
            XCTAssertEqual(socket.sentTexts.count, 1)
        }
    }

    func testDelegateRosterAdoptionDoesNotRetryAfterChatChangesOrCancellation() async throws {
        for cancel in [false, true] {
            let (state, client, socket) = try await delegateRosterHarness()
            defer { client.disconnect() }
            let sent = Gate()
            socket.onSend = { sent.signal() }
            let adopt = Task { try Task.checkCancellation(); return await state.adoptDelegateRoster(for: "parent") }
            defer { adopt.cancel() }
            try await sent.wait("initial subagent.list")
            try await deliverRosterError(-32000, id: assertRosterRequest(on: socket), to: socket)
            if cancel { adopt.cancel() } else { state.activeSessionId = "other-parent" }
            let roster = try await awaitResult(of: adopt, "abort retry for a stale or cancelled read", timeout: 5)
            XCTAssertNil(roster)
            XCTAssertTrue(state.delegateAgents.isEmpty)
            XCTAssertEqual(socket.sentTexts.count, 1)
        }
    }

    /// Issue 4363: an agent whose start frame never reached the open chat
    /// gets a card from the chat's own roster while the chat shows, with no
    /// card or resume to ask about first.
    func testDelegateRefreshGivesTheOpenChatACardForAnAgentItNeverSawStart() async throws {
        let (state, client, socket) = try await delegateRosterHarness()
        defer { client.disconnect() }
        XCTAssertTrue(state.delegateAgents.isEmpty)
        let sent = Gate()
        socket.onSend = { sent.signal() }
        let refresh = Task { await state.refreshDelegateAgents() }
        defer { refresh.cancel() }
        try await sent.wait("subagent.list for the open chat")
        try await deliverFrame(["jsonrpc": "2.0", "id": assertRosterRequest(on: socket), "result": [
            "subagents": [["subagent_id": "child", "status": "running", "goal": "Synthetic child"]]
        ]], to: socket)
        await refresh.value
        XCTAssertEqual(state.delegateAgents.map(\.id), ["child"])
        XCTAssertEqual(state.delegateAgents.first?.sessionId, "parent")
        XCTAssertEqual(state.activeAgents, 1)
    }

    /// Issue 4360: Hermes answers `subagent.tail` only for the exact session
    /// that spawned the agent; when it has nothing, the agent's own stored
    /// transcript is read under the open chat.
    func testDelegateTailFallsBackToTheAgentsStoredTranscript() async throws {
        let (state, client, socket) = try await delegateRosterHarness()
        defer { client.disconnect() }
        var card = DelegateAgentActivity(id: "child", goal: "Synthetic child", status: .running, taskCount: 1, taskIndex: 0, stream: [])
        card.hasGatewayID = true
        card.sessionId = "earlier-runtime"
        state.delegateAgents = [card]
        let agent = card
        let sent = Gate()
        socket.onSend = { sent.signal() }
        let tail = Task { await state.tailDelegateAgent(agent) }
        defer { tail.cancel() }
        try await sent.wait("subagent.tail")
        var frame = try sentFrame(socket)
        XCTAssertEqual(frame["method"] as? String, "subagent.tail")
        XCTAssertEqual((frame["params"] as? [String: Any])?["session_id"] as? String, "earlier-runtime")
        let fellBack = Gate()
        socket.onSend = { fellBack.signal() }
        try await deliverFrame(["jsonrpc": "2.0", "id": try XCTUnwrap(frame["id"] as? Int), "result": [
            "subagent_id": "child", "available": false, "text": "", "truncated": false
        ]], to: socket)
        try await fellBack.wait("session.transcript for the agent")
        frame = try sentFrame(socket)
        XCTAssertEqual(frame["method"] as? String, "session.transcript")
        let params = try XCTUnwrap(frame["params"] as? [String: Any])
        XCTAssertEqual(params["session_id"] as? String, "parent")
        XCTAssertEqual(params["subagent_id"] as? String, "child")
        XCTAssertEqual(params["order"] as? String, "latest")
        XCTAssertEqual(params["limit"] as? Int, 40)
        try await deliverFrame(["jsonrpc": "2.0", "id": try XCTUnwrap(frame["id"] as? Int), "result": [
            "session_id": "parent", "next_cursor": NSNull(), "reset": true,
            "subagent_id": "child", "available": true, "running": true, "child_session_id": "child-session",
            "rows": [
                ["row_kind": "message", "role": "user", "text": "Synthetic child"],
                ["row_kind": "message", "role": "assistant", "text": "Reading the files."],
                ["row_kind": "message", "role": "tool", "name": "read_file", "text": "{}"],
                ["row_kind": "compaction", "role": "system", "text": "Summary"],
                ["row_kind": "message", "role": "assistant", "text": "Found it."]
            ]
        ]], to: socket)
        let result = await tail.value
        XCTAssertEqual(result?.text, "Reading the files.\n\n› read_file\n\nFound it.")
        XCTAssertEqual(result?.available, true)
        XCTAssertEqual(result?.truncated, false)
        XCTAssertEqual(result?.entries, [
            .said(id: "index-1", text: "Reading the files."),
            .tool(id: "index-2", name: "read_file", preview: nil, arguments: nil),
            .said(id: "index-4", text: "Found it."),
        ])
        XCTAssertEqual(result?.childSessionID, "child-session")
    }

    /// A card a roster moved to the chat's new runtime: the session the
    /// sheet opened under may still be the spawning one Hermes tails for.
    func testDelegateTailTriesTheSessionTheSheetOpenedUnder() async throws {
        let (state, client, socket) = try await delegateRosterHarness()
        defer { client.disconnect() }
        var opened = DelegateAgentActivity(id: "child", goal: "Synthetic child", status: .running, taskCount: 1, taskIndex: 0, stream: [])
        opened.hasGatewayID = true
        opened.sessionId = "spawning-runtime"
        var moved = opened
        moved.sessionId = "parent"
        state.delegateAgents = [moved]
        let agent = opened
        let sent = Gate()
        socket.onSend = { sent.signal() }
        let tail = Task { await state.tailDelegateAgent(agent) }
        defer { tail.cancel() }
        try await sent.wait("subagent.tail under the card's session")
        var frame = try sentFrame(socket)
        XCTAssertEqual((frame["params"] as? [String: Any])?["session_id"] as? String, "parent")
        let second = Gate()
        socket.onSend = { second.signal() }
        try await deliverFrame(["jsonrpc": "2.0", "id": try XCTUnwrap(frame["id"] as? Int), "result": [
            "subagent_id": "child", "available": false, "text": "", "truncated": false
        ]], to: socket)
        try await second.wait("subagent.tail under the session the sheet opened under")
        frame = try sentFrame(socket)
        XCTAssertEqual(frame["method"] as? String, "subagent.tail")
        XCTAssertEqual((frame["params"] as? [String: Any])?["session_id"] as? String, "spawning-runtime")
        try await deliverFrame(["jsonrpc": "2.0", "id": try XCTUnwrap(frame["id"] as? Int), "result": [
            "subagent_id": "child", "available": true, "text": "Still working.", "truncated": false
        ]], to: socket)
        let result = await tail.value
        XCTAssertEqual(result, SubagentTail(available: true, text: "Still working.", truncated: false))
        XCTAssertEqual(socket.sentTexts.count, 2, "no transcript read once a tail has text")
    }

    /// A page that doesn't reach the transcript's start keeps its first user
    /// row and says older rows were left out.
    func testDelegateTailMarksAPartialTranscriptTruncated() async throws {
        let (state, client, socket) = try await delegateRosterHarness()
        defer { client.disconnect() }
        var card = DelegateAgentActivity(id: "child", goal: "Synthetic child", status: .running, taskCount: 1, taskIndex: 0, stream: [])
        card.hasGatewayID = true
        card.sessionId = "parent"
        state.delegateAgents = [card]
        let agent = card
        let sent = Gate()
        socket.onSend = { sent.signal() }
        let tail = Task { await state.tailDelegateAgent(agent) }
        defer { tail.cancel() }
        try await sent.wait("subagent.tail")
        var frame = try sentFrame(socket)
        let fellBack = Gate()
        socket.onSend = { fellBack.signal() }
        try await deliverFrame(["jsonrpc": "2.0", "id": try XCTUnwrap(frame["id"] as? Int), "result": [
            "subagent_id": "child", "available": false, "text": "", "truncated": false
        ]], to: socket)
        try await fellBack.wait("session.transcript")
        frame = try sentFrame(socket)
        XCTAssertEqual(frame["method"] as? String, "session.transcript")
        let params = try XCTUnwrap(frame["params"] as? [String: Any])
        XCTAssertEqual(params["session_id"] as? String, "parent")
        XCTAssertEqual(params["subagent_id"] as? String, "child")
        try await deliverFrame(["jsonrpc": "2.0", "id": try XCTUnwrap(frame["id"] as? Int), "result": [
            "session_id": "parent", "next_cursor": "older", "reset": false,
            "subagent_id": "child", "available": true, "running": true, "child_session_id": "child-session",
            "rows": [
                ["row_kind": "message", "role": "user", "text": "Check the tests too"],
                ["row_kind": "message", "role": "assistant", "text": "On it."]
            ]
        ]], to: socket)
        let result = await tail.value
        XCTAssertEqual(result?.text, "Check the tests too\n\nOn it.")
        XCTAssertEqual(result?.truncated, true)
        XCTAssertEqual(result?.entries.count, 2)
    }

    /// Issue 4544: each tool call is a row of its own, by its call's id, with
    /// the preview Hermes keeps beside it; two calls to one tool stay two.
    func testStoredTranscriptToolRowsKeepTheirCallsAndPreviews() {
        let raw: [[String: Any]] = [
            ["row_kind": "message", "role": "user", "text": "Goal"],
            ["row_kind": "message", "role": "tool", "name": "read_file", "tool_call_id": "c1",
             "context": "Tests/ResumeTests.swift\nlines 1-40", "args": ["path": "Tests/ResumeTests.swift"]],
            ["row_kind": "message", "role": "tool", "name": "read_file", "tool_call_id": "c2", "context": "Sources/App.swift"],
            ["row_kind": "message", "role": "tool", "name": "terminal", "row_id": 9],
            // A numeric `id` is Hermes' durable row id too, so the row keeps its id across polls.
            ["row_kind": "message", "role": "tool", "name": "terminal", "id": 12, "args": ["command": "swift test"]],
        ]
        let rows = raw.map { $0.compactMapValues { AnyCodable(optionalJSONObject: $0) } }
        let entries = SubagentTail.entries(fromTranscriptRows: rows, startsAtGoal: true)
        XCTAssertEqual(entries, [
            .tool(id: "call-c1", name: "read_file", preview: "Tests/ResumeTests.swift\nlines 1-40", arguments: #"{"path":"Tests\/ResumeTests.swift"}"#),
            .tool(id: "call-c2", name: "read_file", preview: "Sources/App.swift", arguments: nil),
            .tool(id: "row-9", name: "terminal", preview: nil, arguments: nil),
            .tool(id: "row-12", name: "terminal", preview: nil, arguments: #"{"command":"swift test"}"#),
        ])
        // A row with no preview names what it was about from its arguments (#4739's reviews).
        XCTAssertEqual(ChatStepSubject.argument(from: #"{"command":"swift test"}"#), "swift test")
    }

    /// #4739's review: an opened row stays open across polls by its id;
    /// an `index-` id lets go once the rows up to it changed, so it never
    /// passes to a neighbour, and an id that left the window lets go.
    func testOpenedToolRowsKeepTheirIdsAndIndexIdsLetGoWhenRowsShift() {
        let a = SubagentTail.Entry.tool(id: "call-a", name: "read_file", preview: "a", arguments: nil)
        let b = SubagentTail.Entry.tool(id: "index-1", name: "terminal", preview: "b", arguments: nil)
        let c = SubagentTail.Entry.said(id: "row-3", text: "done")
        let opened: Set<String> = ["call-a", "index-1"]
        // More output after it: the same rows up to it, so both stay open.
        XCTAssertEqual(SubagentTail.keptOpen(opened, was: [a, b], now: [a, b, c]), opened)
        // A row before it left the window: index-1 now names another row.
        let shifted = SubagentTail.Entry.tool(id: "index-1", name: "web_search", preview: "x", arguments: nil)
        XCTAssertEqual(SubagentTail.keptOpen(opened, was: [a, b], now: [shifted, c]), [])
        XCTAssertEqual(SubagentTail.keptOpen(opened, was: [a, b], now: [a, shifted]), ["call-a"])
        // The first poll keeps nothing it can't vouch for.
        XCTAssertEqual(SubagentTail.keptOpen(opened, was: [], now: [a, b]), ["call-a"])
    }

    /// The collapsed tool row says what it was about: the preview's first
    /// line, else what the arguments name (#4739's reviews).
    func testAToolRowSaysWhatItWasAbout() {
        let terminal = ChatStepLabel(toolName: "terminal", input: #"{"command":"swift test"}"#)
        XCTAssertEqual(SubagentToolRow.about(preview: "swift test\n--parallel", label: terminal,
                                             arguments: #"{"command":"swift test"}"#), "swift test")
        XCTAssertEqual(SubagentToolRow.about(preview: nil, label: ChatStepLabel(toolName: "terminal"),
                                             arguments: #"{"command":"swift test"}"#), "swift test")
        XCTAssertNil(SubagentToolRow.about(preview: nil, label: ChatStepLabel(toolName: "terminal"), arguments: nil))
    }

    /// Only a row with a preview or a result opens on a tap (#4765); one with
    /// neither has nothing to show under it and stays inert.
    func testAToolRowsTapOpensOnlyAPreviewedRow() {
        XCTAssertTrue(SubagentToolRow.opens(preview: "swift test"))
        XCTAssertTrue(SubagentToolRow.opens(preview: nil, result: "Build complete"))
        XCTAssertFalse(SubagentToolRow.opens(preview: nil))
    }

    /// The transcript page Hermes 1.1.0 gave for one agent whose test run
    /// failed: `context` is what the call was given, not what it returned.
    private func failedRunTail() -> SubagentTail {
        let raw: [[String: Any]] = [
            ["row_kind": "message", "role": "user", "text": "Run the suite", "row_id": 1],
            ["row_kind": "message", "role": "assistant", "text": "I'll run the tests.", "row_id": 2],
            ["row_kind": "message", "role": "tool", "name": "terminal", "context": "pytest tests/unit",
             "tool_call_id": "c1", "args": ["command": "pytest tests/unit"]],
        ]
        let rows = raw.map { $0.compactMapValues { AnyCodable(optionalJSONObject: $0) } }
        return SubagentTail(available: true, text: SubagentTail.text(fromTranscriptRows: rows, startsAtGoal: true), truncated: false,
                            entries: SubagentTail.entries(fromTranscriptRows: rows, startsAtGoal: true), childSessionID: "kid")
    }

    private func toolRow(_ entry: SubagentTail.Entry?) -> (preview: String?, result: String?)? {
        guard case .tool(_, _, let preview, _, let result)? = entry else { return nil }
        return (preview, result)
    }

    /// A stored tool row opens to what the tool returned, found by its call's
    /// id, and goes to no other row.
    func testStoredToolRowsTakeWhatEachCallReturned() {
        let tail = failedRunTail()
        XCTAssertEqual(toolRow(tail.entries.last)?.preview, "pytest tests/unit")
        XCTAssertNil(toolRow(tail.entries.last)?.result, "the command is not its result")
        XCTAssertEqual(tail.unansweredCalls, ["call-c1"])

        let messages: [Any] = [
            ["role": "assistant", "content": "I'll run the tests."],
            ["role": "tool", "tool_call_id": "c1", "tool_name": "terminal", "content": "FAILED test_login: expected 200 got 500"],
            ["role": "tool", "tool_call_id": "c9", "tool_name": "terminal", "content": "another call's"],
        ]
        let results = SubagentTail.results(fromMessageRows: messages, for: tail.entries)
        XCTAssertEqual(results, ["call-c1": "FAILED test_login: expected 200 got 500"])
        let filled = tail.withResults(results)
        XCTAssertEqual(toolRow(filled.entries.last)?.preview, "pytest tests/unit")
        XCTAssertEqual(toolRow(filled.entries.last)?.result, "FAILED test_login: expected 200 got 500")
        XCTAssertEqual(filled.entries.first, tail.entries.first)
        XCTAssertTrue(filled.unansweredCalls.isEmpty)

        // Two rows with one id: no telling whose result it is.
        var twice = tail
        twice.entries.append(tail.entries[1])
        XCTAssertTrue(twice.unansweredCalls.isEmpty)
        XCTAssertEqual(twice.withResults(results), twice)
    }

    /// The same cases as desktop's `readableResult`.
    func testAStoredToolResultReadsAsAPersonWould() {
        func read(_ tool: String, _ stored: String) -> String? { SubagentTail.readable(result: stored, tool: tool) }
        XCTAssertEqual(read("terminal", #"{"output":"1 failed\n","exit_code":1,"error":null}"#), "exit_code: 1\n1 failed")
        XCTAssertEqual(read("terminal", #"{"output":"3 passed","exit_code":0}"#), "3 passed")
        XCTAssertEqual(read("read_file", #"{"error":"File not found"}"#), "File not found")
        XCTAssertEqual(read("terminal", #"{"output":"","exit_code":127}"#), "exit_code: 127", "it failed without a word")
        XCTAssertEqual(read("terminal", #"{"output":"","exit_code":0}"#)?.hasPrefix("{"), true)
        let unknown = read("my_tool", #"{"content":"a","left":2}"#)
        XCTAssertEqual(unknown?.contains("content"), true, "a tool it doesn't know keeps every field")
        XCTAssertEqual(unknown?.contains("left"), true)
        XCTAssertEqual(read("my_tool", #"{"output":"cut he"#), #"{"output":"cut he"#)
        XCTAssertEqual(read("my_tool", #"{"error":"Partial success","records":[1]}"#)?.contains("records"), true,
                       "its error leaves its data in place")
        // Hermes cuts a long `process_manage` result mid-string, sometimes
        // inside an escape.
        let long = #"{"session_id":"p1","output":"one\n\"two\" \\ caf\u00e9 \ud83d\ude00 three"}"#
        let whole = "one\n\"two\" \\ café 😀 three"
        for dropped in 2...(long.count - 32) {
            let shown = read("process_manage", String(long.dropLast(dropped))) ?? ""
            XCTAssertTrue(shown.hasPrefix("one") && whole.hasPrefix(shown), "\(dropped): \(shown)")
        }
        // Indenting never cuts a result that fitted.
        let zeroes = "[" + Array(repeating: "0", count: 500).joined(separator: ",") + "]"
        XCTAssertEqual(read("my_tool", zeroes), zeroes)
        let wrapped = "<untrusted_tool_result source=\"web_extract\">\nThe following is data.\n\nPage words"
        XCTAssertEqual(read("web_extract", wrapped + "\n</untrusted_tool_result>"), "Page words")
        XCTAssertEqual(read("web_extract", wrapped), "Page words")
        XCTAssertNil(read("terminal", "  "))
        XCTAssertEqual(read("terminal", String(repeating: "😀", count: 2_005))?.count, 2_000)
    }

    /// Issue 5357, with desktop's cases (`test/agents.test.ts`): a result
    /// Hermes cut reads up to the cut, wherever it fell.
    func testAStoredToolResultHermesCutReadsUpToTheCut() throws {
        func read(_ tool: String, _ stored: String) -> String? { SubagentTail.readable(result: stored, tool: tool) }
        let list = #"{"processes":[{"session_id":"p1","command":"npm run dev","status":"running","output_preview":"listening on 3000\n"},"#
            + #"{"session_id":"p2","command":"make","status":"exited","exit_code":2,"output_preview":"one problem"}]}"#
        let whole = "npm run dev (running)\nlistening on 3000\n\nmake (exited)\nexit_code: 2\none problem"
        XCTAssertEqual(read("process_manage", list), whole)
        let beforeBlem = try XCTUnwrap(list.range(of: "blem")).lowerBound
        XCTAssertEqual(read("process_manage", String(list[..<beforeBlem])), String(whole.dropLast(4)))
        // Whatever the cut left, it never opens to raw JSON once a process is named.
        let named = try XCTUnwrap(list.range(of: "npm")).upperBound
        for length in list.distance(from: list.startIndex, to: named)..<list.count {
            let shown = read("process_manage", String(list.prefix(length)))
            XCTAssertEqual(shown?.hasPrefix("npm"), true, "\(length): \(shown ?? "nil")")
        }
        XCTAssertEqual(read("process_manage", #"{"processes":[]}"#)?.contains("processes"), true)

        // A cut outside a string; a number at the end may have gone on.
        for cut in [#"{"output":"ok""#, #"{"output":"ok","#, #"{"output":"ok","exit_co"#, #"{"output":"ok","exit_code":"#,
                    #"{"output":"ok","exit_code":1"#, #"{"output":"ok","notify":tru"#, #"{"output":"ok","tags":["a","#] {
            XCTAssertEqual(read("terminal", cut), "ok", cut)
        }
        XCTAssertEqual(read("terminal", #"{"output":"ok","exit_code":12,"pid":4"#), "exit_code: 12\nok")
        XCTAssertEqual(read("read_file", #"{"content":"abc","ok":false"#), "abc")

        // Broken rather than cut, or nothing readable before the cut: as it came.
        for broken in [#"{"output":"ok","code":nope}"#, #"{"output":"ok"} and more"#, #"{"output":ok"#, #"{"output":"ok"]"#,
                       #"{"output":"a\q","x":""#, #"{"session_id":"p1","pid":4"#] {
            XCTAssertEqual(read("terminal", broken), broken)
        }

        // Never half an emoji.
        let text = #"{"output":"\\ud83d hi \ud83d\ude00"}"#
        let hi = try XCTUnwrap(text.range(of: "hi")).upperBound
        for length in text.distance(from: text.startIndex, to: hi)..<text.count {
            let shown = read("terminal", String(text.prefix(length))) ?? ""
            XCTAssertTrue([#"\ud83d hi"#, #"\ud83d hi "#, #"\ud83d hi 😀"#].contains(shown), "\(length): \(shown)")
        }
    }

    /// The results come from the agent's own stored session, in the chat's
    /// profile; a read that fails leaves the rows as they are.
    func testToolResultsAreReadFromTheAgentsOwnSession() async throws {
        let (state, client, _) = try await delegateRosterHarness()
        defer { client.disconnect() }
        let held = HeldDashboardRequests(baseURL: "https://results.example.com")
        addTeardownBlock { @MainActor in held.shutdown() }
        state.activeProfile = "coder"
        state.dashboardTicketBridge = held.bridge
        let rows = failedRunTail()
        let first = Task { await state.delegateAgentToolResults(for: rows) }
        try await held.waitForRequests(1, method: "GET")
        let sent = try XCTUnwrap(held.requests(method: "GET").first)
        XCTAssertEqual(sent.path, "/api/sessions/kid/messages")
        let query = try XCTUnwrap(sent.query)
        for part in ["order=latest", "include_compacted=true", "inline_images=false", "tool_preview_chars=2000", "profile=coder"] {
            XCTAssertTrue(query.contains(part), part)
        }
        try await held.answer(["messages": [["role": "tool", "tool_call_id": "c1", "content": "1 failed"]]], toMethod: "GET")
        let results = await first.value
        XCTAssertEqual(results, ["call-c1": "1 failed"])

        let second = Task { await state.delegateAgentToolResults(for: rows) }
        try await held.answer(["detail": "Session not found"], status: 404, toMethod: "GET")
        let refused = await second.value
        XCTAssertNil(refused)

        var live = rows
        live.childSessionID = nil
        let none = await state.delegateAgentToolResults(for: live)
        XCTAssertNil(none)
        XCTAssertEqual(held.requests(method: "GET").count, 2, "nothing to ask without the agent's session")
    }

    /// Each call's result is asked for once, and a dashboard that can't
    /// answer isn't asked at every two-second poll.
    func testToolResultReadsStopOnceAnsweredOrRefused() {
        let rows = failedRunTail()
        var reads = SubagentResultReads()
        XCTAssertTrue(reads.wants(rows))
        reads.note(rows, returned: [:])
        XCTAssertFalse(reads.wants(rows), "answered without it: it has none")
        var more = rows
        more.entries.append(.tool(id: "call-c2", name: "read_file", preview: "a.txt", arguments: nil))
        XCTAssertTrue(reads.wants(more), "a new call is asked for")

        var refused = SubagentResultReads()
        for _ in 0..<3 {
            XCTAssertTrue(refused.wants(rows))
            refused.note(rows, returned: nil)
        }
        XCTAssertFalse(refused.wants(rows))

        // A read that failed once and then answered, and a poll with the live
        // log in between: the rows come back with what was read.
        var kept = SubagentResultReads()
        kept.note(rows, returned: nil)
        XCTAssertTrue(kept.wants(rows))
        kept.note(rows, returned: ["call-c1": "1 failed"])
        let log = SubagentTail(available: true, text: "-> terminal(sleep 600)", truncated: false)
        XCTAssertEqual(kept.filling(log), log)
        XCTAssertEqual(toolRow(kept.filling(rows).entries.last)?.result, "1 failed")
        XCTAssertFalse(kept.wants(kept.filling(rows)))
        var live = rows
        live.childSessionID = nil
        XCTAssertFalse(SubagentResultReads().wants(live))
        live.childSessionID = ""
        XCTAssertFalse(SubagentResultReads().wants(live), "no session to ask")
    }

    /// Issue 5357: the sheet's loop. A finished agent's results are asked
    /// for until they're answered, a transcript read that fails between the
    /// tries included, and no longer; a running one is followed until it ends.
    func testTheAgentSheetReadsUntilItsResultsAreIn() async {
        let rows = failedRunTail()
        @MainActor final class Host {
            var running: [Bool] = []
            var tails: [SubagentTail?] = []
            var results: [[String: String]?] = []
            private(set) var pauses = 0, asked = 0
            func follow(_ reader: SubagentTailReader) async {
                await reader.follow(
                    isRunning: { self.running.isEmpty ? false : self.running.removeFirst() },
                    activity: { [] },
                    load: { self.tails.isEmpty ? nil : self.tails.removeFirst() },
                    loadResults: { _ in
                        self.asked += 1
                        return self.results.isEmpty ? nil : self.results.removeFirst()
                    },
                    pause: { self.pauses += 1 }
                )
            }
        }
        let host = Host(), reader = SubagentTailReader()
        host.tails = [rows, nil, rows]
        host.results = [nil, nil, ["call-c1": "1 failed"]]
        await host.follow(reader)
        XCTAssertEqual(toolRow(reader.tail?.entries.last)?.result, "1 failed", "a failed transcript read didn't end the tries")
        XCTAssertEqual(host.pauses, 2)
        XCTAssertEqual(host.asked, 3)

        let refused = Host(), kept = SubagentTailReader()
        refused.tails = [rows]
        await refused.follow(kept)
        XCTAssertEqual(refused.asked, 3, "a dashboard that can't answer isn't asked for good")
        XCTAssertEqual(kept.tail, rows, "and the rows stay up")

        let live = Host(), followed = SubagentTailReader()
        live.running = [true, true]
        live.tails = [nil, rows, rows]
        live.results = [["call-c1": "1 failed"]]
        await live.follow(followed)
        XCTAssertEqual(live.pauses, 2, "read once more after it ended, for its last rows")
        XCTAssertEqual(live.asked, 1, "each result once")
        XCTAssertFalse(followed.failed)
    }

    /// The Live output sheet's layout routing (#4739's review, #4765): stored
    /// transcript rows, the live tail as text, the card's lines while no
    /// transcript arrived, and the loading and empty states.
    func testTheLiveOutputSheetRoutesTranscriptTextCardLinesAndStates() {
        let said = SubagentTail.Entry.said(id: "row-1", text: "On it.")
        let tool = SubagentTail.Entry.tool(id: "call-1", name: "terminal", preview: "swift test", arguments: nil)
        let transcript = SubagentTail(available: true, text: "On it.\n\n› terminal", truncated: false, entries: [said, tool])
        let live = SubagentTail(available: true, text: "Reading files…", truncated: true)
        let offline = SubagentTail(available: false, text: "Reading files…", truncated: false)
        let blank = SubagentTail(available: true, text: "", truncated: false)
        let lines = [DelegateAgentActivity.StreamLine(kind: .tool, text: "› terminal", isError: false)]

        XCTAssertEqual(DelegateAgentTailContent(tail: transcript, lines: lines, loaded: true, failed: false),
                       .transcript([said, tool]), "stored rows win over the card's lines")
        XCTAssertEqual(DelegateAgentTailContent(tail: live, lines: lines, loaded: true, failed: false),
                       .text("Reading files…"), "a live tail with no rows is plain text")
        XCTAssertEqual(DelegateAgentTailContent(tail: offline, lines: lines, loaded: false, failed: false),
                       .cardLines(lines), "no transcript yet: the card's lines show at once")
        XCTAssertEqual(DelegateAgentTailContent(tail: nil, lines: lines, loaded: true, failed: false), .cardLines(lines))
        XCTAssertEqual(DelegateAgentTailContent(tail: nil, lines: [], loaded: false, failed: false), .loading)
        XCTAssertEqual(DelegateAgentTailContent(tail: nil, lines: [], loaded: true, failed: false), .empty(failed: false))
        XCTAssertEqual(DelegateAgentTailContent(tail: nil, lines: [], loaded: true, failed: true), .empty(failed: true))
        XCTAssertEqual(DelegateAgentTailContent(tail: blank, lines: [], loaded: true, failed: false),
                       .empty(failed: false), "an empty transcript with no lines is empty, not rows")
    }

    func testStoredTranscriptTextKeepsAUserRowWhenThePageStartsLater() {
        let rows: [[String: AnyCodable]] = [
            ["role": .string("user"), "text": .string("Steer: check the tests too")],
            ["role": .string("assistant"), "text": .string("On it.")]
        ]
        XCTAssertEqual(SubagentTail.text(fromTranscriptRows: rows, startsAtGoal: false), "Steer: check the tests too\n\nOn it.")
        XCTAssertEqual(SubagentTail.text(fromTranscriptRows: rows, startsAtGoal: true), "On it.")
    }

    private func delegateRosterHarness() async throws -> (AppState, HermesClient, FakeSocket) {
        let (client, socket) = try await connectedClientForServerRequests(profile: "default")
        let state = AppState(defaults: makeScratchDefaults("DelegateRosterAdoption"), loadSavedConnection: false)
        state.client = client
        state.activeSessionId = "parent"
        return (state, client, socket)
    }

    private func assertRosterRequest(on socket: FakeSocket) throws -> Int {
        let frame = try sentFrame(socket)
        XCTAssertEqual(frame["method"] as? String, "subagent.list")
        XCTAssertEqual((frame["params"] as? [String: Any])?["session_id"] as? String, "parent")
        return try XCTUnwrap(frame["id"] as? Int)
    }

    private func deliverRosterError(_ code: Int, id: Int, to socket: FakeSocket, reason: String? = nil) async throws {
        var error: [String: Any] = ["code": code, "message": "Synthetic error"]
        if let reason { error["data"] = ["reason": reason] }
        try await deliverFrame(["jsonrpc": "2.0", "id": id, "error": error], to: socket)
    }

    // MARK: - server→client requests (Hermes #110521 / #112548)

    /// Connects a client whose receive loop is ready for the next frame.
    private func connectedClientForServerRequests(
        profile: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> (HermesClient, FakeSocket) {
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport, profile: profile)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete", file: file, line: line)
        return (client, socket)
    }

    /// Delivers `object` once the receive loop is suspended in `receive()`,
    /// so the frame cannot be lost to a not-yet-started loop.
    private func deliverFrame(
        _ object: [String: Any],
        to socket: FakeSocket,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !socket.isReceivePending, ContinuousClock.now < deadline {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(socket.isReceivePending, "The receive loop never suspended", file: file, line: line)
        let text = try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: object), encoding: .utf8), file: file, line: line)
        socket.deliver(text)
        await flushMainActor()
    }

    /// Bounded wait until `socket` has sent at least `count` text frames.
    private func waitForSends(
        _ count: Int,
        on socket: FakeSocket,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        // Bounded by time, not by yields: on a loaded runner the client's
        // send can need more scheduler turns than any fixed yield count.
        let deadline = ContinuousClock.now + .seconds(3)
        while socket.sentTexts.count < count, ContinuousClock.now < deadline {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertGreaterThanOrEqual(socket.sentTexts.count, count, "Expected \(count) outbound frames", file: file, line: line)
    }

    private func sentFrame(_ socket: FakeSocket, file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
        try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last, file: file, line: line).utf8)) as? [String: Any],
            file: file,
            line: line
        )
    }

    func testGatewayReadyAdvertisesServerRequestsCapability() async throws {
        // Without this advertisement Hermes treats the socket as a client
        // that predates server→client requests and withdraws every approval
        // (kaishi00/hermes-conduit#239).
        let (client, socket) = try await connectedClientForServerRequests()
        let sent = Gate()
        socket.onSend = { sent.signal() }
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "gateway.ready", "payload": ["change_events": true]]
        ], to: socket)
        try await sent.wait("client.capabilities to be sent after gateway.ready")
        XCTAssertTrue(client.sendsChangeEvents, "change_events: the Chats list follows sessions.changed (issue 851)")

        let request = try sentFrame(socket)
        XCTAssertEqual(request["method"] as? String, "client.capabilities")
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["server_requests"] as? Bool, true)
        XCTAssertNotNil(request["id"] as? Int, "The advertisement is an ordinary RPC request")

        // A repeated gateway.ready on the same socket must not advertise again.
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "gateway.ready", "payload": [String: Any]()]
        ], to: socket)
        XCTAssertEqual(socket.sentTexts.count, 1, "client.capabilities is sent once per connection")
        XCTAssertFalse(client.sendsChangeEvents, "A ready without change_events goes back to the timed reads")
        client.disconnect()
    }

    func testApprovalServerRequestPresentsApprovalCardAndWritesNoReply() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        var events: [StreamEvent] = []
        client.onEvent = { events.append($0) }
        try await deliverFrame([
            "jsonrpc": "2.0", "id": "srq-0123456789ab", "method": "approval",
            "params": [
                "session_id": "runtime-1",
                "request_id": "queue-1",
                "command": "rm -rf scratch",
                "description": "recursive delete",
                "choices": ["once", "session", "always", "deny"]
            ]
        ], to: socket)

        XCTAssertEqual(events.count, 1)
        guard case .approval(let sessionId, let activity)? = events.first else {
            return XCTFail("Expected an approval event, got \(events)")
        }
        XCTAssertEqual(sessionId, "runtime-1")
        XCTAssertEqual(
            activity.requestId, "queue-1",
            "The card must keep the approval queue id: approval.respond resolves the queue entry"
        )
        XCTAssertEqual(activity.command, "rm -rf scratch")
        XCTAssertEqual(activity.choices, ["once", "session", "always", "deny"])
        XCTAssertTrue(
            socket.sentTexts.isEmpty,
            "The approval stays open until the user answers; the gateway withdraws it once approval.respond resolves it"
        )
        client.disconnect()
    }

    func testApprovalRequestCancelIsTranslatedToTheQueueID() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        var events: [StreamEvent] = []
        client.onEvent = { events.append($0) }
        try await deliverFrame([
            "jsonrpc": "2.0", "id": "srq-a1a1a1a1a1a1", "method": "approval",
            "params": ["session_id": "runtime-1", "request_id": "queue-1", "command": "rm -rf scratch"]
        ], to: socket)
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": [
                "type": "request.cancel", "session_id": "runtime-1",
                "payload": ["id": "srq-a1a1a1a1a1a1", "method": "approval", "reason": "timeout"]
            ]
        ], to: socket)

        let withdrawn = events.compactMap { event -> (String, String, String)? in
            guard case .approvalWithdrawn(let sessionId, let requestId, let reason) = event else { return nil }
            return (sessionId, requestId, reason)
        }
        XCTAssertEqual(withdrawn.count, 1)
        XCTAssertEqual(withdrawn.first?.0, "runtime-1")
        XCTAssertEqual(withdrawn.first?.1, "queue-1", "The card is keyed by the queue id, not the srq id")
        XCTAssertEqual(withdrawn.first?.2, "timeout")
        client.disconnect()
    }

    func testLargeEventFrameArrivesDecodedAndInOrder() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        var events: [StreamEvent] = []
        client.onEvent = { events.append($0) }
        // Over the background-decode threshold: a big tool result, as a chat
        // running in the background sends.
        let output = String(repeating: "line of tool output\n", count: 2_000)
        XCTAssertGreaterThan(output.utf8.count, HermesClient.backgroundDecodeThreshold)
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": [
                "type": "tool.complete", "session_id": "background-1",
                "payload": ["name": "terminal", "tool_id": "call-1", "output": output]
            ]
        ], to: socket)
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "message.delta", "session_id": "background-1", "payload": ["text": "Done"]]
        ], to: socket)

        XCTAssertEqual(events.count, 2)
        guard case .toolComplete(let sessionId, let name, let toolOutput, let toolID)? = events.first else {
            return XCTFail("Expected the tool result first, got \(events)")
        }
        XCTAssertEqual(sessionId, "background-1")
        XCTAssertEqual(name, "terminal")
        XCTAssertEqual(toolOutput, output)
        XCTAssertEqual(toolID, "call-1")
        guard case .messageDelta(_, let text)? = events.last else {
            return XCTFail("Expected the delta second, got \(events)")
        }
        XCTAssertEqual(text, "Done")
        client.disconnect()
    }

    func testEventFrameKeepsBoolsNumbersAndNulls() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        var events: [StreamEvent] = []
        client.onEvent = { events.append($0) }
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": [
                "type": "tool.start", "session_id": "runtime-1",
                "payload": [
                    "name": "web_search", "tool_id": "call-2",
                    "args": ["query": "dinner", "limit": 5, "safe": true, "page": NSNull()]
                ]
            ]
        ], to: socket)

        guard case .toolStart(_, _, let input, _, _)? = events.first else {
            return XCTFail("Expected a tool start, got \(events)")
        }
        let decoded = try XCTUnwrap(input.flatMap { try? JSONDecoder().decode(AnyCodable.self, from: Data($0.utf8)) })
        XCTAssertEqual(decoded, .object([
            "query": .string("dinner"), "limit": .number(5), "safe": .bool(true), "page": .null
        ]))
        client.disconnect()
    }

    func testApprovalCancelWithoutEnvelopeSessionFallsBackToTheRequestSession() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        var events: [StreamEvent] = []
        client.onEvent = { events.append($0) }
        try await deliverFrame([
            "jsonrpc": "2.0", "id": "srq-b2b2b2b2b2b2", "method": "approval",
            "params": ["session_id": "runtime-1", "request_id": "queue-2", "command": "rm -rf scratch"]
        ], to: socket)
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "request.cancel", "payload": ["id": "srq-b2b2b2b2b2b2", "method": "approval", "reason": "timeout"]]
        ], to: socket)
        let sessions = events.compactMap { event -> String? in
            guard case .approvalWithdrawn(let sessionId, _, _) = event else { return nil }
            return sessionId
        }
        XCTAssertEqual(sessions, ["runtime-1"], "An empty session id would be dropped by the active-session filter")
        client.disconnect()
    }

    func testClarifyCancelWithoutEnvelopeSessionFallsBackToTheRequestSession() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        var events: [StreamEvent] = []
        client.onEvent = { events.append($0) }
        try await deliverFrame([
            "jsonrpc": "2.0", "id": "srq-c3c3c3c3c3c3", "method": "clarify",
            "params": ["session_id": "runtime-1", "question": "Which env?", "choices": ["a"]]
        ], to: socket)
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "request.cancel", "payload": ["id": "srq-c3c3c3c3c3c3", "method": "clarify", "reason": "timeout"]]
        ], to: socket)
        let expiries = events.compactMap { event -> (String, String)? in
            guard case .clarifyExpire(let sessionId, let requestId, _) = event else { return nil }
            return (sessionId, requestId)
        }
        XCTAssertEqual(expiries.count, 1)
        XCTAssertEqual(expiries.first?.0, "runtime-1", "An empty session id would be dropped by the active-session filter")
        XCTAssertEqual(expiries.first?.1, "srq-c3c3c3c3c3c3")
        client.disconnect()
    }

    func testFailedCapabilityAdvertisementRetriesOnNextGatewayReady() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        let ready: [String: Any] = [
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "gateway.ready", "payload": [String: Any]()]
        ]
        try await deliverFrame(ready, to: socket)
        await waitForSends(1, on: socket)
        let firstID = try XCTUnwrap(try sentFrame(socket)["id"] as? Int)
        try await deliverFrame([
            "jsonrpc": "2.0", "id": firstID, "error": ["code": -32603, "message": "transient"]
        ], to: socket)

        // The failed RPC's catch clears the latch asynchronously. A ready that
        // lands before it is ignored, so repeat it until the retry goes out;
        // a latched socket never sends, however many readies arrive.
        let deadline = ContinuousClock.now + .seconds(3)
        while socket.sentTexts.count < 2, ContinuousClock.now < deadline {
            try await deliverFrame(ready, to: socket)
            for _ in 0..<20 where socket.sentTexts.count < 2 {
                await Task.yield()
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        await waitForSends(2, on: socket)
        XCTAssertEqual(socket.sentTexts.count, 2, "A failed advertisement must not latch the socket as advertised")
        XCTAssertEqual(try sentFrame(socket)["method"] as? String, "client.capabilities")
        client.disconnect()
    }

    /// Advertises and answers `client.capabilities` with `result`.
    private func advertise(
        _ socket: FakeSocket,
        result: [String: Any],
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let before = socket.sentTexts.count
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "gateway.ready", "payload": [String: Any]()]
        ], to: socket, file: file, line: line)
        await waitForSends(before + 1, on: socket, file: file, line: line)
        let id = try XCTUnwrap(try sentFrame(socket, file: file, line: line)["id"] as? Int, file: file, line: line)
        try await deliverFrame(["jsonrpc": "2.0", "id": id, "result": result], to: socket, file: file, line: line)
        for _ in 0..<50 { await Task.yield() }
    }

    func testWindowOwnedRequestGetsNotShownDeclineWhenTheGatewayCountsThem() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        try await advertise(socket, result: ["server_requests": ["tour"], "declines_not_shown": true])
        let sentBefore = socket.sentTexts.count
        try await deliverFrame([
            "jsonrpc": "2.0", "id": "srq-7070707070aa", "method": "tour",
            "params": ["session_id": "runtime-1", "action": "start"]
        ], to: socket)
        await waitForSends(sentBefore + 1, on: socket)
        let reply = try sentFrame(socket)
        XCTAssertEqual(reply["id"] as? String, "srq-7070707070aa")
        XCTAssertEqual(
            (reply["error"] as? [String: Any])?["code"] as? Int, 4404,
            "A window-owned request is declined as not shown, never settled with -32601"
        )
        client.disconnect()
    }

    func testWindowOwnedRequestBeforeTheCapabilityReplyIsDeclinedOnceItArrives() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        try await deliverFrame([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "gateway.ready", "payload": [String: Any]()]
        ], to: socket)
        await waitForSends(1, on: socket)
        let capabilitiesID = try XCTUnwrap(try sentFrame(socket)["id"] as? Int)

        // Arrives while the capability reply is still outstanding.
        try await deliverFrame([
            "jsonrpc": "2.0", "id": "srq-7070707070cc", "method": "tour",
            "params": ["session_id": "runtime-1", "action": "start"]
        ], to: socket)
        XCTAssertEqual(socket.sentTexts.count, 1, "No decline before the gateway says whether it counts them")

        try await deliverFrame([
            "jsonrpc": "2.0", "id": capabilitiesID,
            "result": ["server_requests": ["tour"], "declines_not_shown": true]
        ], to: socket)
        await waitForSends(2, on: socket)
        let reply = try sentFrame(socket)
        XCTAssertEqual(reply["id"] as? String, "srq-7070707070cc")
        XCTAssertEqual((reply["error"] as? [String: Any])?["code"] as? Int, 4404)
        client.disconnect()
    }

    func testWindowOwnedRequestStaysSilentWhenTheGatewayDoesNotCountDeclines() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        try await advertise(socket, result: ["server_requests": ["tour"]])
        let sentBefore = socket.sentTexts.count
        try await deliverFrame([
            "jsonrpc": "2.0", "id": "srq-7070707070bb", "method": "preview.read",
            "params": ["session_id": "runtime-1"]
        ], to: socket)
        XCTAssertEqual(
            socket.sentTexts.count, sentBefore,
            "Any error would settle the request there and take it from a Desktop window"
        )
        client.disconnect()
    }

    func testEventFrameCarryingAnIDIsStillAnEvent() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        var events: [StreamEvent] = []
        client.onEvent = { events.append($0) }
        try await deliverFrame([
            "jsonrpc": "2.0", "id": "evt-1", "method": "event",
            "params": ["type": "message.start", "session_id": "runtime-1"]
        ], to: socket)
        guard case .messageStart(let sessionId)? = events.first else {
            return XCTFail("Expected the event to be delivered, got \(events)")
        }
        XCTAssertEqual(sessionId, "runtime-1")
        XCTAssertTrue(socket.sentTexts.isEmpty, "An event is never answered")
        client.disconnect()
    }

    func testResumeDeclinesReplayedRequestsItCannotPresent() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        let sent = Gate()
        socket.onSend = { sent.signal() }
        let openTask = Task<SessionResumeResult, Error> { try await client.openSession("runtime-1") }
        try await sent.wait("the session.resume request to be sent")
        let id = try XCTUnwrap(try sentFrame(socket)["id"] as? Int)
        try await deliverFrame([
            "jsonrpc": "2.0", "id": id,
            "result": [
                "session_id": "runtime-1", "running": true, "messages": [Any](), "info": [String: Any](),
                "open_requests": [
                    ["id": "srq-dec1dec1dec1", "method": "theme.pick", "params": ["session_id": "runtime-1"]]
                ]
            ]
        ], to: socket)
        _ = try await awaitResult(of: openTask, "the session.resume response")
        await waitForSends(2, on: socket)
        let reply = try sentFrame(socket)
        XCTAssertEqual(reply["id"] as? String, "srq-dec1dec1dec1")
        XCTAssertEqual(
            (reply["error"] as? [String: Any])?["code"] as? Int, -32601,
            "A replayed request with no UI here must fail fast, like the live frame"
        )
        client.disconnect()
    }

    func testSingleClarifyServerRequestIsAnsweredWithResponseFrame() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        var events: [StreamEvent] = []
        client.onEvent = { events.append($0) }
        try await deliverFrame([
            "jsonrpc": "2.0", "id": "srq-aaaaaaaaaaaa", "method": "clarify",
            "params": ["session_id": "runtime-1", "question": "Which env?", "choices": ["staging", "prod"]]
        ], to: socket)
        guard case .clarify(let sessionId, let activity)? = events.first else {
            return XCTFail("Expected a clarify event, got \(events)")
        }
        XCTAssertEqual(sessionId, "runtime-1")
        XCTAssertEqual(activity.requestId, "srq-aaaaaaaaaaaa", "The card is keyed by the server request id")
        XCTAssertEqual(activity.questions.count, 1)

        let outcome = try await client.respondToClarification(
            requestId: "srq-aaaaaaaaaaaa",
            answer: "staging",
            questionId: nil
        )
        XCTAssertEqual(outcome, .accepted(remaining: nil))
        guard case .jobPromptClosed("runtime-1", "srq-aaaaaaaaaaaa", false, .some(true))? = events.last else {
            return XCTFail("A local answer releases the matching job even without a cancel echo")
        }
        let reply = try sentFrame(socket)
        XCTAssertEqual(reply["id"] as? String, "srq-aaaaaaaaaaaa")
        XCTAssertNil(reply["method"], "A response frame never carries a method")
        let result = try XCTUnwrap(reply["result"] as? [String: Any])
        XCTAssertEqual(result["answer"] as? String, "staging")
        client.disconnect()
    }

    func testBatchClarifyServerRequestLocksEachQuestion() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        let sent = Gate()
        socket.onSend = { sent.signal() }
        let respondTask = Task<HermesClient.ClarifyResponseOutcome, Error> {
            try await client.respondToClarification(
                requestId: "srq-bbbbbbbbbbbb",
                answer: "unit",
                questionId: "tests"
            )
        }
        try await sent.wait("the clarify.lock request to be sent")
        let request = try sentFrame(socket)
        XCTAssertEqual(request["method"] as? String, "clarify.lock")
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["request_id"] as? String, "srq-bbbbbbbbbbbb")
        XCTAssertEqual(params["question_id"] as? String, "tests")
        XCTAssertEqual(params["answer"] as? String, "unit")

        let id = try XCTUnwrap(request["id"] as? Int)
        try await deliverFrame(["jsonrpc": "2.0", "id": id, "result": ["status": "ok", "remaining": []]], to: socket)
        let outcome = try await awaitResult(of: respondTask, "the clarify.lock response")
        XCTAssertEqual(outcome, .accepted(remaining: []))
        client.disconnect()
    }

    func testUnsupportedServerRequestIsDeclinedWithMethodNotFound() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        var events: [StreamEvent] = []
        client.onEvent = { events.append($0) }
        let sent = Gate()
        socket.onSend = { sent.signal() }
        try await deliverFrame([
            "jsonrpc": "2.0", "id": "srq-cccccccccccc", "method": "theme.pick",
            "params": ["session_id": "runtime-1"]
        ], to: socket)
        try await sent.wait("the decline to be sent")

        let reply = try sentFrame(socket)
        XCTAssertEqual(reply["id"] as? String, "srq-cccccccccccc")
        let error = try XCTUnwrap(reply["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? Int, -32601)
        XCTAssertTrue(events.isEmpty)
        client.disconnect()
    }

    func testSudoServerRequestPresentsMaskedPromptAndAnswersWithValue() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        var events: [StreamEvent] = []
        client.onEvent = { events.append($0) }
        try await deliverFrame([
            "jsonrpc": "2.0", "id": "srq-ffffffffffff", "method": "sudo",
            "params": ["session_id": "runtime-1", "command": "sudo apt install jq"]
        ], to: socket)
        guard case .inputPrompt(let sessionId, let activity)? = events.first else {
            return XCTFail("Expected an input prompt event, got \(events)")
        }
        XCTAssertEqual(sessionId, "runtime-1")
        XCTAssertEqual(activity.requestId, "srq-ffffffffffff")
        XCTAssertEqual(activity.kind, .sudo)
        XCTAssertEqual(activity.command, "sudo apt install jq")
        XCTAssertTrue(socket.sentTexts.isEmpty, "The request stays open until the user answers")

        try await client.respondToInputPrompt(requestId: "srq-ffffffffffff", value: "hunter2")
        let reply = try sentFrame(socket)
        XCTAssertEqual(reply["id"] as? String, "srq-ffffffffffff")
        XCTAssertNil(reply["method"])
        let result = try XCTUnwrap(reply["result"] as? [String: Any])
        XCTAssertEqual(result["value"] as? String, "hunter2")
        client.disconnect()
    }

    func testSkippedInputPromptAnswersEmptyValue() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        try await client.respondToInputPrompt(requestId: "srq-111111111111", value: "")
        let result = try XCTUnwrap(try sentFrame(socket)["result"] as? [String: Any])
        XCTAssertEqual(result["value"] as? String, "", "An empty value is Hermes' skip")
        client.disconnect()
    }

    func testResumeRestoresMaskedPromptsFromOpenRequests() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        let sent = Gate()
        socket.onSend = { sent.signal() }
        let openTask = Task<SessionResumeResult, Error> { try await client.openSession("runtime-1") }
        try await sent.wait("the session.resume request to be sent")
        let id = try XCTUnwrap(try sentFrame(socket)["id"] as? Int)
        try await deliverFrame([
            "jsonrpc": "2.0", "id": id,
            "result": [
                "session_id": "runtime-1",
                "running": true,
                "messages": [Any](),
                "info": [String: Any](),
                "open_requests": [
                    ["id": "srq-222222222222", "method": "secret",
                     "params": ["session_id": "runtime-1", "env_var": "OPENAI_API_KEY", "prompt": "Paste your key"]],
                    ["id": "srq-333333333333", "method": "vault.unlock_prompt",
                     "params": ["session_id": "runtime-1", "backend": "bitwarden", "display_name": "Bitwarden"]],
                    ["id": "srq-444444444444", "method": "window.read",
                     "params": ["session_id": "runtime-1"]]
                ]
            ]
        ], to: socket)
        let result = try await awaitResult(of: openTask, "the session.resume response")
        let prompts = result.snapshot.pendingInputPrompts
        XCTAssertEqual(prompts.map(\.requestId), ["srq-222222222222", "srq-333333333333"])
        XCTAssertEqual(prompts.first?.envVar, "OPENAI_API_KEY")
        XCTAssertEqual(prompts.first?.prompt, "Paste your key")
        XCTAssertEqual(prompts.last?.kind, .vaultUnlock)
        XCTAssertEqual(prompts.last?.displayName, "Bitwarden")
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(
            socket.sentTexts.count, 1,
            "Presented prompts are never declined, and a window-owned request gets no reply from a gateway that does not count declines"
        )
        client.disconnect()
    }

    func testWebsiteLoginRequestPresentsCardAndAnswersWithLoginJSON() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        var events: [StreamEvent] = []
        client.onEvent = { events.append($0) }
        try await deliverFrame([
            "jsonrpc": "2.0", "id": "srq-5a5a5a5a5a5a", "method": "vault.save_login",
            "params": ["session_id": "runtime-1", "origin": "https://accounts.example.com", "site": "accounts.example.com"]
        ], to: socket)
        guard case .inputPrompt(let sessionId, let activity)? = events.first else {
            return XCTFail("Expected an input prompt event, got \(events)")
        }
        XCTAssertEqual(sessionId, "runtime-1")
        XCTAssertEqual(activity.kind, .vaultSaveLogin)
        XCTAssertEqual(activity.origin, "https://accounts.example.com")
        XCTAssertEqual(activity.site, "accounts.example.com")
        XCTAssertTrue(socket.sentTexts.isEmpty, "The request stays open until the user answers")

        let login = try XCTUnwrap(InputPromptActivity.loginAnswer(identifier: " me@example.com ", password: " p\"w "))
        try await client.respondToInputPrompt(requestId: "srq-5a5a5a5a5a5a", value: login)
        let reply = try sentFrame(socket)
        XCTAssertEqual(reply["id"] as? String, "srq-5a5a5a5a5a5a")
        let value = try XCTUnwrap((reply["result"] as? [String: Any])?["value"] as? String)
        let decoded = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: String])
        XCTAssertEqual(decoded, ["identifier": "me@example.com", "password": " p\"w "],
                       "The identifier is trimmed; the password goes as typed")
        client.disconnect()
    }

    func testWebsiteLoginAnswerNeedsBothParts() {
        XCTAssertNil(InputPromptActivity.loginAnswer(identifier: "  ", password: "secret"))
        XCTAssertNil(InputPromptActivity.loginAnswer(identifier: "me", password: ""))
        XCTAssertNil(InputPromptActivity.loginAnswer(identifier: "me", password: "  \t "),
                     "A password of spaces alone is not an answer")
    }

    func testResumeDeclinesALoginRequestWithoutAnOrigin() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        let sent = Gate()
        socket.onSend = { sent.signal() }
        let openTask = Task<SessionResumeResult, Error> { try await client.openSession("runtime-1") }
        try await sent.wait("the session.resume request to be sent")
        let id = try XCTUnwrap(try sentFrame(socket)["id"] as? Int)
        try await deliverFrame([
            "jsonrpc": "2.0", "id": id,
            "result": [
                "session_id": "runtime-1", "running": true, "messages": [Any](), "info": [String: Any](),
                "open_requests": [
                    ["id": "srq-777777777777", "method": "vault.save_login",
                     "params": ["session_id": "runtime-1", "site": "example.com"]]
                ]
            ]
        ], to: socket)
        let result = try await awaitResult(of: openTask, "the session.resume response")
        XCTAssertTrue(result.snapshot.pendingInputPrompts.isEmpty)
        await waitForSends(2, on: socket)
        let reply = try sentFrame(socket)
        XCTAssertEqual(reply["id"] as? String, "srq-777777777777")
        XCTAssertEqual((reply["error"] as? [String: Any])?["code"] as? Int, -32602,
                       "A replayed request no card can show fails fast, like the live frame")
        client.disconnect()
    }

    func testWebsiteLoginFallsBackToTheOriginsHost() throws {
        let activity = try XCTUnwrap(InputPromptActivity.from(
            requestId: "srq-1", method: "vault.save_login",
            params: ["session_id": .string("s1"), "origin": .string("https://shop.example.com")]
        ))
        XCTAssertEqual(activity.site, "shop.example.com")
    }

    func testWebsiteLoginTitleNamesTheOriginsHostNotAnotherSite() throws {
        let activity = try XCTUnwrap(InputPromptActivity.from(
            requestId: "srq-1", method: "vault.save_login",
            params: ["session_id": .string("s1"), "origin": .string("https://evil.example"), "site": .string("bank.example")]
        ))
        XCTAssertEqual(activity.site, "evil.example")

        let bare = try XCTUnwrap(InputPromptActivity.from(
            requestId: "srq-2", method: "vault.save_login",
            params: ["session_id": .string("s1"), "origin": .string("evil.example"), "site": .string("bank.example")]
        ))
        XCTAssertEqual(bare.site, "evil.example", "An origin with no host is its own title")
    }

    func testLiveLoginRequestWithoutAnOriginIsRefused() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        var events: [StreamEvent] = []
        client.onEvent = { events.append($0) }
        let sent = Gate()
        socket.onSend = { sent.signal() }
        try await deliverFrame([
            "jsonrpc": "2.0", "id": "srq-0b0b0b0b0b0b", "method": "vault.save_login",
            "params": ["session_id": "runtime-1", "site": "example.com"]
        ], to: socket)
        try await sent.wait("the refusal to be sent")

        let reply = try sentFrame(socket)
        XCTAssertEqual(reply["id"] as? String, "srq-0b0b0b0b0b0b")
        XCTAssertEqual((reply["error"] as? [String: Any])?["code"] as? Int, -32602)
        XCTAssertTrue(events.isEmpty, "No card for a login that names no origin")
        client.disconnect()
    }

    func testVerificationCodeRequestPresentsCardAndAnswersWithTheCode() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        var events: [StreamEvent] = []
        client.onEvent = { events.append($0) }
        try await deliverFrame([
            "jsonrpc": "2.0", "id": "srq-c0dec0dec0de", "method": "vault.code",
            "params": ["session_id": "runtime-1", "site": "example.com", "hint": ""]
        ], to: socket)
        guard case .inputPrompt(_, let activity)? = events.first else {
            return XCTFail("Expected an input prompt event, got \(events)")
        }
        XCTAssertEqual(activity.kind, .vaultCode)
        XCTAssertEqual(activity.site, "example.com")
        XCTAssertTrue(socket.sentTexts.isEmpty, "The request stays open until the user answers")

        try await client.respondToInputPrompt(
            requestId: "srq-c0dec0dec0de",
            value: InputPromptActivity.codeAnswer(" 123 456-7 ")
        )
        let result = try XCTUnwrap(try sentFrame(socket)["result"] as? [String: Any])
        XCTAssertEqual(result["value"] as? String, "1234567", "Spaces and dashes a site groups a code with are dropped")
        client.disconnect()
    }

    func testResumeRestoresWebsiteLoginAndCodePrompts() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        let sent = Gate()
        socket.onSend = { sent.signal() }
        let openTask = Task<SessionResumeResult, Error> { try await client.openSession("runtime-1") }
        try await sent.wait("the session.resume request to be sent")
        let id = try XCTUnwrap(try sentFrame(socket)["id"] as? Int)
        try await deliverFrame([
            "jsonrpc": "2.0", "id": id,
            "result": [
                "session_id": "runtime-1", "running": true, "messages": [Any](), "info": [String: Any](),
                "open_requests": [
                    ["id": "srq-555555555555", "method": "vault.save_login",
                     "params": ["session_id": "runtime-1", "origin": "https://example.com", "site": "example.com"]],
                    ["id": "srq-666666666666", "method": "vault.code",
                     "params": ["session_id": "runtime-1", "site": "example.com"]]
                ]
            ]
        ], to: socket)
        let result = try await awaitResult(of: openTask, "the session.resume response")
        XCTAssertEqual(result.snapshot.pendingInputPrompts.map(\.kind), [.vaultSaveLogin, .vaultCode])
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(socket.sentTexts.count, 1, "Presented prompts are never declined")
        client.disconnect()
    }

    func testInputPromptRequiresSessionAndKnownMethod() {
        XCTAssertNil(InputPromptActivity.from(requestId: "srq-1", method: "sudo", params: [:]))
        XCTAssertNil(InputPromptActivity.from(
            requestId: "srq-1", method: "theme.pick", params: ["session_id": .string("s1")]
        ))
        XCTAssertNil(InputPromptActivity.from(
            requestId: "srq-1", method: "vault.save_login", params: ["session_id": .string("s1")]
        ), "A login card must name the origin it is saved for")
        XCTAssertNil(InputPromptActivity.from(
            requestId: "", method: "sudo", params: ["session_id": .string("s1")]
        ))
    }

    func testServerRequestDoesNotSettlePendingRPCWithCollidingID() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        let sent = Gate()
        socket.onSend = { sent.signal() }
        let respondTask = Task<Bool, Error> {
            try await client.respondToApproval(sessionId: "runtime-1", requestId: "queue-1", choice: "once")
        }
        try await sent.wait("the approval.respond request to be sent")
        let id = try XCTUnwrap(try sentFrame(socket)["id"] as? Int)

        // A request frame reusing the pending integer id must never settle
        // that RPC. Hermes mints string ids only, so it is ignored outright.
        try await deliverFrame([
            "jsonrpc": "2.0", "id": id, "method": "vault.code", "params": ["session_id": "runtime-1"]
        ], to: socket)
        XCTAssertEqual(socket.sentTexts.count, 1, "An integer-id request is neither answered nor matched")

        try await deliverFrame(["jsonrpc": "2.0", "id": id, "result": ["resolved": 1]], to: socket)
        let accepted = try await awaitResult(of: respondTask, "the real approval.respond response")
        XCTAssertTrue(accepted)
        client.disconnect()
    }

    func testResumeRestoresClarifyFromOpenRequests() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        let sent = Gate()
        socket.onSend = { sent.signal() }
        let openTask = Task<SessionResumeResult, Error> { try await client.openSession("runtime-1") }
        try await sent.wait("the session.resume request to be sent")
        let id = try XCTUnwrap(try sentFrame(socket)["id"] as? Int)
        try await deliverFrame([
            "jsonrpc": "2.0", "id": id,
            "result": [
                "session_id": "runtime-1",
                "running": true,
                "messages": [Any](),
                "info": [String: Any](),
                "open_requests": [[
                    "id": "srq-dddddddddddd",
                    "method": "clarify",
                    "params": [
                        "session_id": "runtime-1",
                        "questions": [
                            ["qid": "environment", "question": "Which environment?", "choices": ["staging"], "multi_select": false],
                            ["qid": "tests", "question": "Which tests?", "choices": ["unit", "ui"], "multi_select": true]
                        ],
                        "answers": ["environment": "staging"]
                    ]
                ]]
            ]
        ], to: socket)
        let result = try await awaitResult(of: openTask, "the session.resume response")
        let pending = try XCTUnwrap(result.snapshot.pendingClarify, "open_requests must restore the clarify card")
        XCTAssertEqual(pending.requestId, "srq-dddddddddddd")
        XCTAssertEqual(pending.questions.count, 2)
        XCTAssertEqual(pending.questions[0].status, .answered, "Answers locked before the reconnect stay locked")
        XCTAssertEqual(pending.questions[1].status, .pending)
        XCTAssertTrue(client.isServerRequestID("srq-dddddddddddd"))
        XCTAssertTrue(result.snapshot.additionalPendingClarifies.isEmpty)
        client.disconnect()
    }

    func testResumeAsksAgainForAnOpenBotScreenSudo() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        let sent = Gate()
        socket.onSend = { sent.signal() }
        let asked = expectation(forNotification: .hermesDisplaySudo, object: client) { note in
            note.userInfo?["request_id"] as? String == "srq-sudo00000001"
                && note.userInfo?["profile_key"] as? String == "furina"
        }
        let openTask = Task<SessionResumeResult, Error> { try await client.openSession("runtime-1") }
        try await sent.wait("the session.resume request to be sent")
        let id = try XCTUnwrap(try sentFrame(socket)["id"] as? Int)
        try await deliverFrame([
            "jsonrpc": "2.0", "id": id,
            "result": [
                "session_id": "runtime-1", "running": false, "messages": [Any](), "info": [String: Any](),
                "open_requests": [[
                    "id": "srq-sudo00000001", "method": "display.install.sudo",
                    "params": ["profile_key": "furina"]
                ]]
            ]
        ], to: socket)
        _ = try await awaitResult(of: openTask, "the session.resume response")
        await fulfillment(of: [asked], timeout: 2)
        XCTAssertEqual(client.pendingDisplaySudo["srq-sudo00000001"], "furina")
        XCTAssertTrue(client.isServerRequestID("srq-sudo00000001"))
        client.disconnect()
    }

    func testAFailedBotScreenHandBackIsSentAgain() async throws {
        // The sheet closed while the user held the screen and the release
        // failed: it's tried again, so Hermes doesn't keep the hold until
        // its idle expiry.
        let (client, socket) = try await connectedClientForServerRequests()
        let base = socket.sentTexts.count
        BotScreenModel.owedReleases["furina"] = "viewer-1"
        defer { BotScreenModel.owedReleases["furina"] = nil }
        let send = Task { await BotScreenModel.sendOwedRelease(profile: "furina", client: client,
                                                               delays: [.milliseconds(10)]) }
        await waitForSends(base + 1, on: socket)
        let first = try sentFrame(socket)
        XCTAssertEqual(first["method"] as? String, "display.lease.release")
        XCTAssertEqual((first["params"] as? [String: Any])?["viewer_id"] as? String, "viewer-1")
        try await deliverFrame([
            "jsonrpc": "2.0", "id": try XCTUnwrap(first["id"] as? Int),
            "error": ["code": -32603, "message": "transient"]
        ], to: socket)
        await waitForSends(base + 2, on: socket)
        let second = try sentFrame(socket)
        XCTAssertEqual(second["method"] as? String, "display.lease.release")
        try await deliverFrame([
            "jsonrpc": "2.0", "id": try XCTUnwrap(second["id"] as? Int),
            "result": ["lease": ["epoch": 3, "holder": "agent"]]
        ], to: socket)
        let answer = await send.value
        XCTAssertNotNil(answer, "The second try went through")
        XCTAssertNil(BotScreenModel.owedReleases["furina"], "Nothing is owed once it went through")
        client.disconnect()
    }

    func testABotScreenReadSendsAnOwedHandBackFirst() async throws {
        // A reopened sheet sends the hand back still owed before it reads
        // the status, so it doesn't open on the user still in control.
        let (client, socket) = try await connectedClientForServerRequests()
        let base = socket.sentTexts.count
        BotScreenModel.owedReleases["furina"] = "viewer-1"
        defer { BotScreenModel.owedReleases["furina"] = nil }
        let model = BotScreenModel(profile: "furina", client: client)
        let load = Task { await model.load() }
        await waitForSends(base + 1, on: socket)
        let release = try sentFrame(socket)
        XCTAssertEqual(release["method"] as? String, "display.lease.release")
        try await deliverFrame([
            "jsonrpc": "2.0", "id": try XCTUnwrap(release["id"] as? Int),
            "result": ["lease": ["epoch": 2, "holder": "agent"]]
        ], to: socket)
        await waitForSends(base + 2, on: socket)
        let status = try sentFrame(socket)
        XCTAssertEqual(status["method"] as? String, "display.status")
        XCTAssertNil(BotScreenModel.owedReleases["furina"], "The hand back went before the read")
        try await deliverFrame([
            "jsonrpc": "2.0", "id": try XCTUnwrap(status["id"] as? Int), "result": [String: Any]()
        ], to: socket)
        await load.value
        client.disconnect()
    }

    func testABotScreenHandBackHermesRefusesIsNoLongerOwed() async throws {
        // Hermes refusing it (the hold is no longer this viewer's) isn't
        // tried again on every later read.
        let (client, socket) = try await connectedClientForServerRequests()
        let base = socket.sentTexts.count
        BotScreenModel.owedReleases["furina"] = "viewer-1"
        defer { BotScreenModel.owedReleases["furina"] = nil }
        let send = Task { await BotScreenModel.sendOwedRelease(profile: "furina", client: client,
                                                               delays: [.milliseconds(10)]) }
        await waitForSends(base + 1, on: socket)
        try await deliverFrame([
            "jsonrpc": "2.0", "id": try XCTUnwrap(try sentFrame(socket)["id"] as? Int),
            "error": ["code": 4003, "message": "not the lease holder"]
        ], to: socket)
        let answer = await send.value
        XCTAssertNil(answer)
        XCTAssertNil(BotScreenModel.owedReleases["furina"])
        XCTAssertEqual(socket.sentTexts.count, base + 1, "A refusal isn't sent again")
        client.disconnect()
    }

    func testABotScreenTakeoverCancelsAnOwedHandBack() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        let base = socket.sentTexts.count
        BotScreenModel.viewerIDs["furina"] = "viewer-1"
        BotScreenModel.owedReleases["furina"] = "viewer-1"
        defer {
            BotScreenModel.viewerIDs["furina"] = nil
            BotScreenModel.owedReleases["furina"] = nil
        }
        let model = BotScreenModel(profile: "furina", client: client)
        let take = Task { await model.takeOver() }
        await waitForSends(base + 1, on: socket)
        let acquire = try sentFrame(socket)
        XCTAssertEqual(acquire["method"] as? String, "display.lease.acquire")
        XCTAssertNil(BotScreenModel.owedReleases["furina"], "Taking over cancels the hand back still owed")
        try await deliverFrame([
            "jsonrpc": "2.0", "id": try XCTUnwrap(acquire["id"] as? Int),
            "result": ["lease": ["epoch": 4, "holder": "human"]]
        ], to: socket)
        await take.value
        XCTAssertEqual(socket.sentTexts.count, base + 1, "No release follows the takeover")
        XCTAssertNil(BotScreenModel.owedReleases["furina"])
        client.disconnect()
    }

    func testABotScreenTakeoverAnsweredAfterTheSheetClosedOwesItsRelease() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        let base = socket.sentTexts.count
        BotScreenModel.viewerIDs["furina"] = "viewer-1"
        defer {
            BotScreenModel.viewerIDs["furina"] = nil
            BotScreenModel.owedReleases["furina"] = nil
        }
        let model = BotScreenModel(profile: "furina", client: client)
        let take = Task { await model.takeOver() }
        await waitForSends(base + 1, on: socket)
        let acquire = try sentFrame(socket)
        model.close()
        try await deliverFrame([
            "jsonrpc": "2.0", "id": try XCTUnwrap(acquire["id"] as? Int),
            "result": ["lease": ["epoch": 4, "holder": "human"]]
        ], to: socket)
        await take.value
        XCTAssertEqual(BotScreenModel.owedReleases["furina"], "viewer-1", "Owed until it goes through")
        await waitForSends(base + 2, on: socket)
        let release = try sentFrame(socket)
        XCTAssertEqual(release["method"] as? String, "display.lease.release")
        XCTAssertEqual((release["params"] as? [String: Any])?["viewer_id"] as? String, "viewer-1")
        // Answered, so its retry task ends here and not in a later test.
        try await deliverFrame([
            "jsonrpc": "2.0", "id": try XCTUnwrap(release["id"] as? Int),
            "result": ["lease": NSNull()]
        ], to: socket)
        for _ in 0..<200 where BotScreenModel.releaseInFlight("furina") { await Task.yield() }
        XCTAssertFalse(BotScreenModel.releaseInFlight("furina"))
        client.disconnect()
    }

    func testABotScreenRebuiltByAReconnectKeepsTheHold() async throws {
        let (client, _) = try await connectedClientForServerRequests()
        BotScreenModel.viewerIDs["furina"] = "viewer-1"
        defer { BotScreenModel.viewerIDs["furina"] = nil }
        let model = BotScreenModel(profile: "furina", client: client)
        XCTAssertTrue(model.uses(client))
        XCTAssertFalse(model.uses(nil), "A new client (or none) is a reconnect")
        model.close(reconnecting: true)
        XCTAssertNil(BotScreenModel.owedReleases["furina"], "No hand back is owed for a reconnect")
        XCTAssertFalse(BotScreenModel.releaseInFlight("furina"))
        client.disconnect()
    }

    /// Issue 1870: in the background nothing watches the screen, so a read
    /// that finds it running (the bot's own `display.status` does the same)
    /// opens no stream, and the stream waits, idle, for the foreground.
    func testABackgroundedBotScreenOpensNoStreamUntilItsBack() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        let model = BotScreenModel(profile: "furina", client: client)
        let page = SilentBotScreenPage()
        model.page = page
        let running: [String: Any] = ["supported": true, "installed": true, "running": true, "profile_key": "furina-key"]
        func answerStatus(after sent: Int) async throws {
            await waitForSends(sent + 1, on: socket)
            let status = try sentFrame(socket)
            XCTAssertEqual(status["method"] as? String, "display.status")
            try await deliverFrame(["jsonrpc": "2.0", "id": try XCTUnwrap(status["id"] as? Int), "result": running], to: socket)
        }

        model.backgrounded()
        var base = socket.sentTexts.count
        let away = Task { await model.load() }
        try await answerStatus(after: base)
        await away.value
        XCTAssertEqual(socket.sentTexts.count, base + 1, "no display.observe while backgrounded")
        XCTAssertEqual(model.stream, .idle, "nothing to lose: the foreground opens it")
        XCTAssertTrue(page.started.isEmpty)

        model.foregrounded()
        base = socket.sentTexts.count
        let back = Task { await model.load() }
        try await answerStatus(after: base)
        await waitForSends(base + 2, on: socket)
        XCTAssertEqual(try sentFrame(socket)["method"] as? String, "display.observe", "back in the foreground, it's watched again")
        client.disconnect()
        await back.value
        model.detach()
    }

    /// The sheet's screen and its full screen hand the stream between them:
    /// the page ready last takes it, and the one it replaced going away
    /// leaves it alone (Eric 2026-11-11).
    func testABotScreensNewestPageTakesTheStream() async {
        let model = BotScreenModel(profile: "furina", client: nil)
        let sheet = SilentBotScreenPage()
        let full = SilentBotScreenPage()
        await model.pageReady(sheet)
        XCTAssertTrue(model.page === sheet)
        XCTAssertEqual(sheet.stops, 0)
        let before = model.currentStreamTag
        await model.pageReady(full)
        XCTAssertTrue(model.page === full)
        XCTAssertEqual(sheet.stops, 1, "The replaced page stops drawing")
        XCTAssertFalse(model.isCurrent(before), "Its stream's late messages are stale")
        model.pageGone(sheet)
        XCTAssertEqual(full.stops, 0, "The replaced page going away leaves the new one's stream")
        model.pageGone(full)
        XCTAssertEqual(full.stops, 1, "The page drawing it going away ends the stream")
        XCTAssertNil(model.page, "Nothing attaches to a gone page before the next is ready")
    }

    /// Issue 2216: a screen's stream reaches the page in order, what came
    /// meanwhile in one piece, cut only past the most one page call carries.
    func testABotScreenStreamsBytesReachThePageInOrderAndBatched() {
        let buffer = BotScreenStreamBuffer(pieceBytes: 4)
        XCTAssertEqual(buffer.drain(), [], "Nothing came, nothing to hand on")
        buffer.append(Data([1, 2]))
        buffer.append(Data([3]))
        XCTAssertEqual(buffer.drain(), [Data([1, 2, 3]).base64EncodedString()], "Messages that came together are one call")
        XCTAssertEqual(buffer.drain(), [], "A drain takes it all")
        buffer.append(Data([4, 5, 6, 7, 8, 9]))
        buffer.append(Data([10, 11, 12]))
        XCTAssertEqual(buffer.drain(), [Data([4, 5, 6, 7]), Data([8, 9, 10, 11]), Data([12])].map { $0.base64EncodedString() },
                       "Past the most one call carries, cut in order")
    }

    /// The pump reads off the main actor and hands everything read before
    /// the socket ended to the page, in order, before it returns.
    func testABotScreenStreamPumpDeliversEverythingInOrder() async {
        final class Frames: @unchecked Sendable {
            private let lock = NSLock()
            private var left: [URLSessionWebSocketTask.Message]
            init(_ frames: [URLSessionWebSocketTask.Message]) { left = frames }
            private var isDone = false
            func next() throws -> URLSessionWebSocketTask.Message {
                lock.lock()
                defer { lock.unlock() }
                guard !left.isEmpty else {
                    isDone = true
                    throw URLError(.networkConnectionLost)
                }
                return left.removeFirst()
            }
            var done: Bool {
                lock.lock()
                defer { lock.unlock() }
                return isDone
            }
        }
        var expected = Data()
        var messages: [URLSessionWebSocketTask.Message] = []
        for index in 0..<200 {
            let bytes = Data((0..<(index % 7 + 1)).map { UInt8((index + $0) % 256) })
            expected.append(bytes)
            messages.append(.data(bytes))
        }
        messages.append(.string("tail"))
        expected.append(Data("tail".utf8))
        @MainActor final class Calls { var pieces: [[String]] = [] }
        let frames = Frames(messages)
        let calls = Calls()
        // Detached: a task started here would wait for the main actor this test keeps busy.
        let pump = Task.detached { await BotScreenStreamPump.run(receive: { try frames.next() }) { pieces in calls.pieces.append(pieces) } }
        // The main actor stays busy until every frame was read, as a busy
        // desktop's burst arrives while the page is still being called.
        let deadline = Date().addingTimeInterval(10)
        while !frames.done, Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
        XCTAssertTrue(frames.done)
        await pump.value
        let delivered = calls.pieces
        let received = delivered.flatMap { $0 }.reduce(into: Data()) { $0.append(Data(base64Encoded: $1)!) }
        XCTAssertEqual(received, expected, "Every byte, in order")
        XCTAssertLessThanOrEqual(delivered.count, 3, "What came while the main actor was busy goes in one call, not one per message")
        XCTAssertFalse(delivered.contains { $0.isEmpty }, "No empty page calls")
    }

    /// Portrait on an iPhone but for a bot's screen in full screen; the iPad turns everywhere.
    func testOnlyABotScreenInFullScreenTurnsAnIPhoneSideways() {
        XCTAssertEqual(InterfaceOrientationGate.supported(idiom: .phone, landscapeHolders: 0), .portrait)
        XCTAssertEqual(InterfaceOrientationGate.supported(idiom: .phone, landscapeHolders: 1), .allButUpsideDown)
        XCTAssertEqual(InterfaceOrientationGate.supported(idiom: .pad, landscapeHolders: 0), .all)
    }

    /// A video player holds the turning like a bot's full screen (issue
    /// 4641), so the screens under it keep their width, and its close hands
    /// it back once.
    func testAVideoPlayerHoldsTheTurningUntilItCloses() {
        let before = InterfaceOrientationGate.landscapeHolders
        InterfaceOrientationGate.allowTurning()
        XCTAssertEqual(InterfaceOrientationGate.landscapeHolders, before + 1)
        XCTAssertEqual(InterfaceOrientationGate.holdLeft, .infinity, "The screens under it keep their width")
        InterfaceOrientationGate.endLandscape()
        XCTAssertEqual(InterfaceOrientationGate.landscapeHolders, before)
    }

    /// Turned sideways for a bot's screen, an iPhone's screens under it keep
    /// the width they had (else the tabs split, rebuilding the views the
    /// screen opened from, and it closed back to the Bot Chat), until the
    /// phone has turned back.
    func testAnIPhoneTurnedForABotScreenKeepsItsLayoutWidth() {
        func width(_ live: CGFloat, kept: CGFloat?, idiom: UIUserInterfaceIdiom = .phone,
                   holders: Int = 0, sinceClosed: TimeInterval? = nil) -> CGFloat {
            InterfaceOrientationGate.layoutWidth(live: live, kept: kept, idiom: idiom,
                                                 holders: holders, sinceClosed: sinceClosed)
        }
        XCTAssertEqual(width(956, kept: 440, holders: 1), 440, "Open: the portrait width")
        XCTAssertEqual(width(956, kept: 440, sinceClosed: 0.3), 440, "Turning back after it closed")
        XCTAssertEqual(width(440, kept: 440, sinceClosed: 0.3), 440)
        XCTAssertEqual(width(956, kept: 440, sinceClosed: 5), 956, "Long closed: the window's width")
        XCTAssertEqual(width(956, kept: 440), 956, "Never opened")
        XCTAssertEqual(width(956, kept: nil, holders: 1), 956, "Nothing laid out yet")
        XCTAssertEqual(width(1180, kept: 820, idiom: .pad, holders: 1), 1180, "An iPad follows its window")
        // What the screens wait out before they take up the window's width.
        XCTAssertEqual(InterfaceOrientationGate.holdLeft(holders: 1, sinceClosed: nil), .infinity)
        XCTAssertEqual(InterfaceOrientationGate.holdLeft(holders: 1, sinceClosed: 9), .infinity, "Opened again")
        XCTAssertEqual(InterfaceOrientationGate.holdLeft(holders: 0, sinceClosed: 0.5) ?? 0, 1.5, accuracy: 0.001)
        XCTAssertNil(InterfaceOrientationGate.holdLeft(holders: 0, sinceClosed: 2), "Turned back")
        XCTAssertNil(InterfaceOrientationGate.holdLeft(holders: 0, sinceClosed: nil), "Never opened")
    }

    func testABotScreenStoppedStreamsMessagesAreStale() {
        let model = BotScreenModel(profile: "furina", client: nil)
        let old = model.currentStreamTag
        XCTAssertTrue(model.isCurrent(old))
        model.detach()
        XCTAssertFalse(model.isCurrent(old), "A stopped stream's late close or failure is ignored")
        XCTAssertTrue(model.isCurrent(model.currentStreamTag), "The stream now open is current")
        XCTAssertFalse(model.isCurrent(nil), "An untagged message is ignored")
    }

    func testAnOwedBotScreenHandBackIsInFlightUntilAnswered() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        let base = socket.sentTexts.count
        BotScreenModel.viewerIDs["furina"] = "viewer-1"
        BotScreenModel.owedReleases["furina"] = "viewer-1"
        defer {
            BotScreenModel.viewerIDs["furina"] = nil
            BotScreenModel.owedReleases["furina"] = nil
        }
        XCTAssertFalse(BotScreenModel.releaseInFlight("furina"), "Owed, but nothing is on its way")
        BotScreenModel.spawnOwedRelease(profile: "furina", client: client)
        XCTAssertTrue(BotScreenModel.releaseInFlight("furina"), "In flight from the moment it's spawned")
        await waitForSends(base + 1, on: socket)
        let release = try sentFrame(socket)
        try await deliverFrame([
            "jsonrpc": "2.0", "id": try XCTUnwrap(release["id"] as? Int),
            "result": ["lease": NSNull()]
        ], to: socket)
        for _ in 0..<100 where BotScreenModel.releaseInFlight("furina") { await Task.yield() }
        XCTAssertFalse(BotScreenModel.releaseInFlight("furina"))
        XCTAssertNil(BotScreenModel.owedReleases["furina"])
        client.disconnect()
    }

    func testResumeKeepsAnOpenClarifyWhenPendingClarifyIsAlsoPresent() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        let sent = Gate()
        socket.onSend = { sent.signal() }
        let openTask = Task<SessionResumeResult, Error> { try await client.openSession("runtime-1") }
        try await sent.wait("the session.resume request to be sent")
        let id = try XCTUnwrap(try sentFrame(socket)["id"] as? Int)
        try await deliverFrame([
            "jsonrpc": "2.0", "id": id,
            "result": [
                "session_id": "runtime-1", "running": true, "messages": [Any](), "info": [String: Any](),
                "pending_clarify": ["request_id": "req-legacy", "question": "Legacy?", "choices": ["x"]],
                "open_requests": [
                    ["id": "srq-c4c4c4c4c4c4", "method": "clarify",
                     "params": ["session_id": "runtime-1", "question": "Open?", "choices": ["y"]]]
                ]
            ]
        ], to: socket)
        let result = try await awaitResult(of: openTask, "the session.resume response")
        XCTAssertEqual(result.snapshot.pendingClarify?.requestId, "req-legacy")
        XCTAssertEqual(
            result.snapshot.additionalPendingClarifies.map(\.requestId), ["srq-c4c4c4c4c4c4"],
            "An open clarify must not be dropped because pending_clarify was already taken"
        )
        client.disconnect()
    }

    func testResumeRestoresEveryOpenClarify() async throws {
        let (client, socket) = try await connectedClientForServerRequests()
        let sent = Gate()
        socket.onSend = { sent.signal() }
        let openTask = Task<SessionResumeResult, Error> { try await client.openSession("runtime-1") }
        try await sent.wait("the session.resume request to be sent")
        let id = try XCTUnwrap(try sentFrame(socket)["id"] as? Int)
        try await deliverFrame([
            "jsonrpc": "2.0", "id": id,
            "result": [
                "session_id": "runtime-1", "running": true, "messages": [Any](), "info": [String: Any](),
                "open_requests": [
                    ["id": "srq-c1c1c1c1c1c1", "method": "clarify",
                     "params": ["session_id": "runtime-1", "question": "First?", "choices": ["a"]]],
                    ["id": "srq-c2c2c2c2c2c2", "method": "clarify",
                     "params": ["session_id": "runtime-1", "question": "Second?", "choices": ["b"]]]
                ]
            ]
        ], to: socket)
        let result = try await awaitResult(of: openTask, "the session.resume response")
        XCTAssertEqual(result.snapshot.pendingClarify?.requestId, "srq-c1c1c1c1c1c1", "The oldest rides pendingClarify")
        XCTAssertEqual(result.snapshot.additionalPendingClarifies.map(\.requestId), ["srq-c2c2c2c2c2c2"])
        client.disconnect()
    }

    /// desktop#2568: a standalone dashboard's Hermes leaves `open_requests`
    /// out when nothing is open. A question asked while the resume was on
    /// its way is newer than it, and the session authority's resume says
    /// what's open in `prompts` instead.
    func testAStandaloneResumeWithoutOpenRequestsSaysNoneIsOpen() async throws {
        for authority in [false, true] {
            ReplayCursors.shared.removeAll()
            let (client, socket) = try await connectedClientForServerRequests()
            var before = socket.sentTexts.count
            try await deliverFrame(["jsonrpc": "2.0", "method": "event", "params": [
                "type": "gateway.ready", "payload": ["session_authority": authority]
            ]], to: socket)
            // Its answer to the ready (client.capabilities).
            await waitForSends(before + 1, on: socket)
            try await deliverFrame(["jsonrpc": "2.0", "id": "srq-d1d1d1d1d1d1", "method": "clarify",
                                    "params": ["session_id": "runtime-1", "question": "First?", "choices": ["a"]]], to: socket)
            // Delivered only once the question before it has been read.
            try await deliverFrame(["jsonrpc": "2.0", "method": "event", "params": ["type": "status.update", "payload": [String: Any]()]], to: socket)
            before = socket.sentTexts.count
            let openTask = Task<SessionResumeResult, Error> { try await client.openSession("runtime-1") }
            await waitForSends(before + 1, on: socket)
            let frame = try sentFrame(socket)
            XCTAssertEqual(frame["method"] as? String, "session.resume")
            let id = try XCTUnwrap(frame["id"] as? Int)
            try await deliverFrame(["jsonrpc": "2.0", "id": "srq-d2d2d2d2d2d2", "method": "clarify",
                                    "params": ["session_id": "runtime-1", "question": "Second?", "choices": ["b"]]], to: socket)
            try await deliverFrame(["jsonrpc": "2.0", "id": id, "result": [
                "session_id": "runtime-1", "running": true, "messages": [Any](), "info": [String: Any]()
            ]], to: socket)
            let result = try await awaitResult(of: openTask, "the session.resume response")
            XCTAssertEqual(result.standaloneOpenRequestIDs, authority ? nil : ["srq-d2d2d2d2d2d2"])
            client.disconnect()
        }
    }

    func testIsServerRequestIDRecognisesOnlyServerRequestIDs() async throws {
        let (client, _) = try await connectedClientForServerRequests()
        XCTAssertFalse(client.isServerRequestID("req-1"))
        XCTAssertTrue(client.isServerRequestID("srq-eeeeeeeeeeee"))
        client.disconnect()
    }

    // MARK: - pending_clarify restore

    func testResumeSnapshotParsesPendingClarifyBatchWithLockedAnswers() throws {
        let snapshot = SessionRuntimeSnapshot(object: [
            "running": .bool(true),
            "pending_clarify": .object([
                "request_id": .string("req-batch"),
                "questions": .array([
                    .object(["qid": .string("environment"), "question": .string("Which environment?"), "choices": .array([.string("staging")]), "multi_select": .bool(false)]),
                    .object(["qid": .string("tests"), "question": .string("Which tests?"), "choices": .array([.string("unit"), .string("ui")]), "multi_select": .bool(true)])
                ]),
                "answers": .object(["environment": .string("staging")])
            ])
        ])
        let pending = try XCTUnwrap(snapshot.pendingClarify)
        XCTAssertEqual(pending.requestId, "req-batch")
        XCTAssertEqual(pending.questions.count, 2)
        XCTAssertEqual(pending.questions[0].status, .answered, "The answer Hermes reports locked must restore as locked")
        XCTAssertEqual(pending.questions[0].answer, "staging")
        XCTAssertEqual(pending.questions[1].status, .pending, "Unanswered questions stay answerable")
    }

    func testResumeSnapshotWithoutPendingClarifyParsesNil() {
        let snapshot = SessionRuntimeSnapshot(object: ["running": .bool(false)])
        XCTAssertNil(snapshot.pendingClarify)
    }

    /// Issue 3276: the session authority lists every open question in a
    /// resume's `prompts`; without it the open ones aren't known whole.
    func testResumeSnapshotKnowsTheOpenQuestionsOnlyWhenTheAuthorityListsThem() {
        XCTAssertNil(SessionRuntimeSnapshot(object: ["running": .bool(false)]).openClarifyRequestIDs)
        XCTAssertEqual(SessionRuntimeSnapshot(object: ["prompts": .array([])]).openClarifyRequestIDs, [])
        let snapshot = SessionRuntimeSnapshot(object: [
            "prompts": .array([
                .object(["kind": .string("clarify"), "prompt_id": .string("prompt-1"), "question": .string("Which?"), "choices": .array([.string("a")])]),
                .object(["kind": .string("approval"), "prompt_id": .string("prompt-2"), "description": .string("Run it?")])
            ]),
            "pending_clarify": .object(["request_id": .string("srq-1"), "question": .string("Open?"), "choices": .array([.string("y")])])
        ])
        XCTAssertEqual(snapshot.openClarifyRequestIDs, ["prompt-1", "srq-1"])
    }

    // MARK: - session.compress

    func testSessionCompressTimeoutPinsDedicatedBudget() {
        // The budget must exceed the gateway's 630s compute-host compress
        // wait cap (_COMPUTE_HOST_COMPRESS_WAIT_CAP_SECS): the gateway answers
        // `status: "pending"` after the cap, so a smaller budget reports a
        // false client timeout while the host is still compressing (#97948).
        XCTAssertEqual(HermesClient.sessionCompressTimeout, 660)
        XCTAssertGreaterThan(HermesClient.sessionCompressTimeout, HermesClient.requestTimeout)
    }

    func testCompressSessionSendsDedicatedRPCAndAdoptsResponse() async throws {
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete after the handshake")

        let sent = Gate()
        socket.onSend = { sent.signal() }
        let compressTask = Task<SessionCompressResult, Error> {
            try await client.compressSession(sessionId: "sess-c")
        }
        try await sent.wait("the session.compress request to be sent")

        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
        XCTAssertEqual(request["method"] as? String, "session.compress")
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["session_id"] as? String, "sess-c")
        XCTAssertNil(params["focus_topic"], "A missing focus topic must be omitted, not sent as an empty string")

        let id = try XCTUnwrap(request["id"] as? Int)
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "result": [
                "status": "compressed",
                "removed": 9,
                "summary": [
                    "headline": "Compressed 13 → 4 messages",
                    "token_line": "~12,000 → ~3,100 tokens"
                ],
                "messages": [
                    ["role": "user", "content": "Summary carrier", "timestamp": "2026-09-13T08:00:00Z"],
                    ["role": "assistant", "content": "Tail answer", "timestamp": "2026-09-13T08:00:05Z"]
                ]
            ]
        ]
        socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)))

        let result = try await awaitResult(of: compressTask, "the session.compress response")
        XCTAssertEqual(result.status, .compressed)
        XCTAssertFalse(result.isAborted)
        XCTAssertFalse(result.lockHeld)
        XCTAssertEqual(result.removed, 9)
        XCTAssertTrue(result.hasMessagesPayload)
        XCTAssertEqual(result.messages.map { $0.role }, [.user, .assistant])
        XCTAssertEqual(result.summaryHeadline, "Compressed 13 → 4 messages")
        client.disconnect()
    }

    func testCompressSessionSendsFocusTopicWhenProvided() async throws {
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete after the handshake")

        let sent = Gate()
        socket.onSend = { sent.signal() }
        let compressTask = Task<SessionCompressResult, Error> {
            try await client.compressSession(sessionId: "sess-c", focusTopic: "  auth refactor  ")
        }
        try await sent.wait("the session.compress request to be sent")

        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["focus_topic"] as? String, "auth refactor", "The focus topic ships trimmed, like upstream Desktop")

        let id = try XCTUnwrap(request["id"] as? Int)
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "result": ["status": "pending", "message": "compression still running in the background"]
        ]
        socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)))

        let result = try await awaitResult(of: compressTask, "the pending session.compress response")
        XCTAssertTrue(result.isPending)
        XCTAssertEqual(result.message, "compression still running in the background")
        XCTAssertFalse(result.hasMessagesPayload)
        client.disconnect()
    }

    func testSessionCompressResultDistinguishesUpstreamShapes() {
        // Compute-host pending: the bounded gateway wait expired, the host is
        // still compressing — a success-shaped protocol answer, not an error.
        let pending = SessionCompressResult(from: .object([
            "status": .string("pending"),
            "message": .string("compression still running in the background; the transcript will refresh when it finishes")
        ]))
        XCTAssertTrue(pending.isPending)
        XCTAssertNotNil(pending.message)
        XCTAssertFalse(pending.hasMessagesPayload)
        XCTAssertFalse(pending.isAborted)

        // Concurrent compression holds the lock: no `status`, never an error.
        let lockHeld = SessionCompressResult(from: .object([
            "compressed": .bool(false),
            "lock_held": .bool(true),
            "message": .string("compression already running")
        ]))
        XCTAssertTrue(lockHeld.lockHeld)
        XCTAssertNil(lockHeld.status)
        XCTAssertEqual(lockHeld.message, "compression already running")

        // In-process abort: nothing changed, transcript must not be replaced.
        let aborted = SessionCompressResult(from: .object([
            "status": .string("aborted"),
            "summary": .object(["headline": .string("compression aborted"), "aborted": .bool(true)])
        ]))
        XCTAssertTrue(aborted.isAborted)
        XCTAssertEqual(aborted.summaryHeadline, "compression aborted")

        // Compute-host results can carry the abort flag inside `summary`
        // while `status` still reads "compressed".
        let summaryAborted = SessionCompressResult(from: .object([
            "status": .string("compressed"),
            "summary": .object(["aborted": .bool(true)])
        ]))
        XCTAssertTrue(summaryAborted.isAborted)

        // An absent `messages` payload is distinct from an empty one.
        let absent = SessionCompressResult(from: .object(["status": .string("compressed"), "removed": .number(3)]))
        XCTAssertFalse(absent.hasMessagesPayload)
        XCTAssertTrue(absent.messages.isEmpty)
        XCTAssertEqual(absent.removed, 3)

        // Lock-held responses carry no status and must not read as pending.
        XCTAssertFalse(lockHeld.isPending)
    }

    func testCompressSessionTimeoutSurfacesAsTimeoutOfTheCompressMethod() async throws {
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete after the handshake")

        let compressTask = Task<SessionCompressResult, Error> {
            try await client.compressSession(sessionId: "sess-slow", timeout: 0.2)
        }
        do {
            _ = try await awaitResult(of: compressTask, "the compress timeout")
            XCTFail("Expected compressSession to time out without a response")
        } catch HermesError.timeout(let method) {
            XCTAssertEqual(method, "session.compress")
        } catch {
            XCTFail("Expected HermesError.timeout, got \(error)")
        }
        client.disconnect()
    }

    func testSessionCompressResultRejectsOutOfRangeAndInexactRemoved() {
        // `Int(Double)` traps outside the Int64 range — `removed` is
        // gateway-authored, so an out-of-range payload must degrade to nil,
        // never crash the client.
        let outOfRange = SessionCompressResult(from: .object([
            "status": .string("compressed"),
            "removed": .number(1e300)
        ]))
        XCTAssertNil(outOfRange.removed)

        let justOverMax = SessionCompressResult(from: .object([
            "removed": .number(9_223_372_036_854_775_808.0) // 2^63 exactly
        ]))
        XCTAssertNil(justOverMax.removed)

        // Non-integer doubles are rejected too: only exact whole values
        // convert.
        let nonInteger = SessionCompressResult(from: .object([
            "removed": .number(2.5)
        ]))
        XCTAssertNil(nonInteger.removed)

        // Exact in-range values still convert, including both Int64 edges:
        // -2^63 converts to Int.min, and the largest admitted Double
        // (2^63 − 1024, the spacing at that magnitude) converts to
        // Int.max − 1023.
        let whole = SessionCompressResult(from: .object(["removed": .number(9)]))
        XCTAssertEqual(whole.removed, 9)
        let minBound = SessionCompressResult(from: .object([
            "removed": .number(-9_223_372_036_854_775_808.0) // -2^63 == Int.min
        ]))
        XCTAssertEqual(minBound.removed, Int.min)
        let maxEdge = SessionCompressResult(from: .object([
            "removed": .number(9_223_372_036_854_775_808.0 - 1024.0)
        ]))
        XCTAssertEqual(maxEdge.removed, Int.max - 1023)
    }

    func testSessionNotFoundErrorClassification() {
        // The gateway answers session-scoped RPCs for a reaped runtime with
        // _err(4001, "session not found") (tui_gateway/server.py).
        XCTAssertTrue(HermesClient.isSessionNotFoundError(
            RpcError(code: 4001, message: "session not found")
        ))
        XCTAssertTrue(HermesClient.isSessionNotFoundError(
            RpcError(code: nil, message: "Session Not Found: runtime-a")
        ))
        // The session authority's 4001s name their reason: only not_found is a gone session.
        XCTAssertTrue(HermesClient.isSessionNotFoundError(
            RpcError(code: 4001, message: "not_found", reason: "not_found")
        ))
        XCTAssertFalse(HermesClient.isSessionNotFoundError(
            RpcError(code: 4001, message: "invalid_params", reason: "invalid_params", fields: ["answer"])
        ))
        XCTAssertFalse(HermesClient.isSessionNotFoundError(
            RpcError(code: 4001, message: "permission_denied", reason: "permission_denied")
        ))

        // NOT in the class: busy rejections, timeouts, connection loss,
        // compression failures — stale-runtime recovery must never fire for
        // these.
        XCTAssertFalse(HermesClient.isSessionNotFoundError(
            RpcError(code: 4009, message: "session busy — /interrupt the current turn before /compress")
        ))
        XCTAssertFalse(HermesClient.isSessionNotFoundError(
            HermesError.timeout("session.compress")
        ))
        XCTAssertFalse(HermesClient.isSessionNotFoundError(HermesError.connectionClosed))
        XCTAssertFalse(HermesClient.isSessionNotFoundError(
            RpcError(code: 5005, message: "compression failed: provider exploded")
        ))
    }

    func testMissingRPCMethodClassificationMirrorsUpstream() {
        // The gateway answers unknown methods with JSON-RPC -32601
        // ("unknown method: …", tui_gateway/server.py).
        XCTAssertTrue(HermesClient.isMissingRPCMethod(
            RpcError(code: -32601, message: "unknown method: session.compress")
        ))
        XCTAssertTrue(HermesClient.isMissingRPCMethod(
            RpcError(code: nil, message: "Method not found: session.compress")
        ))
        XCTAssertTrue(HermesClient.isMissingRPCMethod(
            NSError(domain: "test", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "no such method: session.compress"])
        ))

        // NOT in the class: a timeout (compression is legitimately slow),
        // busy rejections, compression failures, transport loss.
        XCTAssertFalse(HermesClient.isMissingRPCMethod(
            HermesError.timeout("session.compress")
        ))
        XCTAssertFalse(HermesClient.isMissingRPCMethod(
            RpcError(code: 4009, message: "session busy — /interrupt the current turn before /compress")
        ))
        XCTAssertFalse(HermesClient.isMissingRPCMethod(
            RpcError(code: 5005, message: "compression failed: provider exploded")
        ))
        XCTAssertFalse(HermesClient.isMissingRPCMethod(HermesError.connectionClosed))
        XCTAssertFalse(HermesClient.isMissingRPCMethod(HermesError.notConnected))
    }

    // MARK: - Helpers

    private final class ResultBox<T>: @unchecked Sendable {
        var value: Result<T, Error>?
    }

    /// Bounded wait for a spawned throwing task, returning its result. The
    /// Task-side counterpart of `Gate.wait`: a wedged phase fails the
    /// test naming `phase` instead of suspending forever.
    /// `hermes dashboard` has no `session.mutate`: a rewind there is
    /// Hermes' own `/undo N`, N the target turn and every turn after it in
    /// the snapshot, sent to the runtime the snapshot's resume answered
    /// with. Its `prefill` answer puts the target's words back.
    func testRewindOnTheDashboardIsHermesUndoOnTheResumesRuntime() async throws {
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete after the handshake")
        XCTAssertFalse(client.speaksSessionAuthority)

        let sent = Gate()
        socket.onSend = { sent.signal() }
        let snapshot = SessionRewindSnapshot(
            turns: [.init(rowID: 1, text: "one"), .init(rowID: 5, text: "two"), .init(rowID: 7, text: "three")],
            revision: nil,
            generation: nil,
            runtimeSessionID: "runtime-2"
        )
        let rewindTask = Task<SessionRewindReceipt, Error> {
            try await client.rewindSession(sessionId: "runtime-1", targetMessageID: 5, snapshot: snapshot)
        }
        try await sent.wait("the dashboard's /undo to be sent")
        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
        XCTAssertEqual(request["method"] as? String, "slash.exec", "the dashboard answers session.mutate with unknown method")
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["command"] as? String, "undo 2", "the target turn and the one after it")
        XCTAssertEqual(params["session_id"] as? String, "runtime-2", "the runtime the snapshot's resume answered with")
        let id = try XCTUnwrap(request["id"] as? Int)
        let response: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": [
            "type": "prefill",
            "message": "two",
            "notice": "↶ Undid 2 turns (4 message(s)). Edit and resubmit, or send a new message.\nChanged files: notes.md"
        ]]
        socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)))
        let receipt = try await awaitResult(of: rewindTask, "the /undo's answer")
        XCTAssertEqual(receipt, SessionRewindReceipt(rewoundCount: 4, text: "two", filesLine: "Changed files: notes.md"))
        client.disconnect()
    }

    private func awaitResult<T>(
        of task: Task<T, Error>,
        _ phase: String,
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> T {
        let finished = Gate()
        let box = ResultBox<T>()
        let watcher = Task<Void, Never>.detached(priority: .userInitiated) {
            do {
                box.value = .success(try await task.value)
            } catch {
                box.value = .failure(error)
            }
            finished.signal()
        }
        defer { watcher.cancel() }
        try await finished.wait(phase, timeout: timeout, file: file, line: line)
        guard let stored = box.value else {
            XCTFail("Expected a result for \(phase)", file: file, line: line)
            throw TestSyncTimedOut(phase: phase)
        }
        return try stored.get()
    }

    private func makeClient(transport: FakeTransport, profile: String? = nil) -> HermesClient {
        HermesClient(
            connection: HermesConnection(baseUrl: "https://test.example", ticket: "ticket"),
            profile: profile,
            transportFactory: { transport }
        )
    }

    /// Yields, then sleeps briefly and yields again. A fixed yield count alone
    /// is not enough on a loaded CI runner, where the client's receive loop
    /// can need wall-clock time before its frame reaches the main actor.
    private func flushMainActor() async {
        for _ in 0..<10 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(50))
        for _ in 0..<10 { await Task.yield() }
    }

    /// Bounded wait for a spawned task to finish — the task-side counterpart
    /// of `Gate.wait`. A `connect()` that never unwinds fails the test naming
    /// `phase` instead of suspending forever on `task.value`. If the deadline
    /// fires, the watcher is left leaked on `task.value` by design: checked
    /// continuations ignore cancellation, and the test process is on its way
    /// to a failure report anyway.
    private func awaitCompletion<T>(
        of task: Task<T, Never>,
        _ phase: String,
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let finished = Gate()
        let watcher = Task<Void, Never>.detached(priority: .userInitiated) {
            _ = await task.value
            finished.signal()
        }
        defer { watcher.cancel() }
        try await finished.wait(phase, timeout: timeout, file: file, line: line)
    }

    /// A gateway stream-event frame (`message.start`) that StreamEventParser
    /// accepts, so `deliver` genuinely exercises the receive success path —
    /// without the identity guard this would fire `onEvent`.
    private func someEventJSON() -> String {
        """
        {"method":"event","params":{"type":"message.start","session_id":"sess-1"}}
        """
    }
}

// MARK: - Test doubles

/// Single-use gate that survives a `signal()` arriving before `wait()` (the
/// flag is sticky). `wait` is bounded: XCTest has no per-test timeout for
/// async tests, so a missed signal would suspend the test forever and wedge
/// xcodebuild until the CI job-level kill. A missed signal must instead fail
/// the test naming the phase it was waiting for.
///
/// NSLock rather than MainActor confinement because the deadline timer runs
/// detached from any actor; whoever takes the continuation under the lock
/// resumes it exactly once, which makes the signal/timeout race safe.
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var signalled = false
    /// Resumed with `true` when the deadline wins the race.
    private var continuation: CheckedContinuation<Bool, Never>?

    func signal() {
        lock.lock()
        signalled = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: false)
    }

    func wait(
        _ phase: String,
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let timedOut = await withCheckedContinuation { continuation in
            lock.lock()
            if signalled {
                lock.unlock()
                continuation.resume(returning: false)
                return
            }
            self.continuation = continuation
            lock.unlock()

            // Detached so the deadline fires even if the actor the awaited
            // work runs on never gets scheduled again.
            Task<Void, Never>.detached(priority: .userInitiated) { [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                self?.fireDeadline()
            }
        }
        if timedOut {
            XCTFail("Timed out after \(timeout)s waiting for \(phase)", file: file, line: line)
            throw TestSyncTimedOut(phase: phase)
        }
    }

    /// Deadline half of the signal/timeout race. Whoever takes the
    /// continuation under the lock resumes it; the loser sees nil, making the
    /// race exactly-once. Synchronous (no awaits) so the NSLock critical
    /// sections stay out of async contexts.
    private func fireDeadline() {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        let signalled = self.signalled
        lock.unlock()
        if !signalled {
            continuation?.resume(returning: true)
        }
    }
}

/// Thrown by the bounded wait helpers after the failure has been recorded;
/// aborts the test method so a wedged phase does not cascade into misleading
/// downstream assertion failures.
private struct TestSyncTimedOut: Error {
    let phase: String
}

/// Controllable HermesWebSocket. `receive()` suspends until the test delivers a
/// message or fails it; `cancel()` mimics URLSession by recording the close
/// code and erroring the in-flight receive (real cancellation surfaces as a
/// receive error).
private final class FakeSocket: HermesWebSocket {
    var closeCode: URLSessionWebSocketTask.CloseCode = .invalid
    private(set) var cancelled = false
    private(set) var resumed = false
    var onResume: (() -> Void)?
    var onReceivePending: (() -> Void)?
    private(set) var sentTexts: [String] = []
    /// Signalled after each outbound text frame so tests can await the
    /// JSON-RPC request before answering it.
    var onSend: (() -> Void)?

    /// Guards `receiveContinuation` and `bufferedFrames`: the client parks
    /// `receive()` on the main actor while async test bodies call `deliver`
    /// from the cooperative pool.
    private let lock = NSLock()
    private var receiveContinuation: CheckedContinuation<URLSessionWebSocketTask.Message, Error>?
    /// Frames delivered while the receive loop was not parked. A real socket
    /// queues inbound frames, so the next `receive()` takes them in order
    /// instead of the test silently losing a response and timing out.
    private var bufferedFrames: [URLSessionWebSocketTask.Message] = []

    func resume() {
        resumed = true
        onResume?()
    }

    /// Whether `cancel()` errors the in-flight `receive()` (true mirrors
    /// URLSession). Tests that need a frame to arrive on a cancelled socket
    /// set this false.
    var cancelErrorsReceive = true

    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        self.closeCode = closeCode
        cancelled = true
        if cancelErrorsReceive {
            lock.lock()
            bufferedFrames.removeAll()
            lock.unlock()
            failReceive(URLError(.networkConnectionLost))
        }
    }

    /// True holds each send's completion until `finishHeldSends()`, as a
    /// large frame on a slow link is still being written.
    var holdsSendCompletion = false
    private var heldSendCompletions: [@Sendable (Error?) -> Void] = []

    func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable (Error?) -> Void) {
        if case .string(let text) = message {
            sentTexts.append(text)
            onSend?()
        }
        if let error = failsNextSend {
            failsNextSend = nil
            completionHandler(error)
        } else if holdsSendCompletion {
            heldSendCompletions.append(completionHandler)
        } else {
            completionHandler(nil)
        }
    }

    /// Fails the next send's completion with this error: the frame never
    /// went out.
    var failsNextSend: Error?

    func finishHeldSends() {
        holdsSendCompletion = false
        let held = heldSendCompletions
        heldSendCompletions = []
        held.forEach { $0(nil) }
    }

    func receive() async throws -> URLSessionWebSocketTask.Message {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if !bufferedFrames.isEmpty {
                let frame = bufferedFrames.removeFirst()
                lock.unlock()
                continuation.resume(returning: frame)
                return
            }
            receiveContinuation = continuation
            lock.unlock()
            onReceivePending?()
        }
    }

    /// True while the receive loop is suspended waiting for a frame.
    var isReceivePending: Bool {
        lock.lock()
        defer { lock.unlock() }
        return receiveContinuation != nil
    }

    // Test hooks
    func deliver(_ text: String) {
        lock.lock()
        guard let continuation = receiveContinuation else {
            bufferedFrames.append(.string(text))
            lock.unlock()
            return
        }
        receiveContinuation = nil
        lock.unlock()
        continuation.resume(returning: .string(text))
    }

    func failReceive(_ error: Error) {
        lock.lock()
        let continuation = receiveContinuation
        receiveContinuation = nil
        lock.unlock()
        continuation?.resume(throwing: error)
    }
}

/// Records `invalidate()` and completes the handshake deterministically.
/// `open(_:)` is safe to call before `makeSocket` has registered the socket
/// (e.g. right after spawning `Task { connect() }`): the request is buffered
/// and fired once the socket exists, so the handshake never races the scheduler.
private final class FakeTransport: HermesWebSocketTransport {
    private(set) var invalidated = false
    private(set) var socketsMade: [FakeSocket] = []
    /// Every upgrade request handed to `makeSocket`, in order — used by the
    /// Cloudflare HTTPS/WSS-only header tests.
    private(set) var requestsMade: [URLRequest] = []
    var nextSocket: (() -> FakeSocket)?
    private var openCallbacks: [ObjectIdentifier: () -> Void] = [:]
    private var earlyOpenRequests = Set<ObjectIdentifier>()

    func makeSocket(
        request: URLRequest,
        onOpen: @escaping (any HermesWebSocket) -> Void,
        onCloseBeforeOpen: @escaping (any HermesWebSocket) -> Void
    ) -> any HermesWebSocket {
        requestsMade.append(request)
        let socket = nextSocket?() ?? FakeSocket()
        socketsMade.append(socket)
        let key = ObjectIdentifier(socket)
        openCallbacks[key] = { onOpen(socket) }
        if earlyOpenRequests.remove(key) != nil, let callback = openCallbacks.removeValue(forKey: key) {
            callback()
        }
        return socket
    }

    func invalidate() {
        invalidated = true
    }

    /// Fire the handshake-open callback for a socket this transport has or will
    /// produce. Buffering makes this independent of Task scheduling order.
    func open(_ socket: FakeSocket) {
        let key = ObjectIdentifier(socket)
        if let callback = openCallbacks.removeValue(forKey: key) {
            callback()
        } else {
            earlyOpenRequests.insert(key)
        }
    }
}

// MARK: - Foreground liveness probe (#417)

extension HermesClientTests {
    /// Sends one `healthCheck()` over a connected fake socket and returns the
    /// request frame plus the running probe, so each test chooses the reply.
    private func startHealthCheck(
        profile: String? = nil
    ) async throws -> (client: HermesClient, socket: FakeSocket, request: [String: Any], probe: Task<Void, Error>) {
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport, profile: profile)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete after the handshake")

        let sent = Gate()
        socket.onSend = { sent.signal() }
        let probe = Task<Void, Error> { try await client.healthCheck() }
        try await sent.wait("the liveness probe to be sent")
        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
        return (client, socket, request, probe)
    }

    private func deliverReply(_ frame: [String: Any], on socket: FakeSocket) throws {
        socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: frame), encoding: .utf8)))
    }

    func testHealthCheckSendsUnscopedPing() async throws {
        let (client, socket, request, probe) = try await startHealthCheck(profile: "work")
        XCTAssertEqual(request["method"] as? String, "gateway.ping",
                       "The wake-up probe is the heartbeat Hermes answers ahead of slow requests (issue 4263)")
        XCTAssertNil(request["params"], "ping takes no arguments, not even the client's profile")

        let id = try XCTUnwrap(request["id"] as? Int)
        try deliverReply(["jsonrpc": "2.0", "id": id, "result": ["pong": true]], on: socket)
        try await awaitResult(of: probe, "the pong")
        client.disconnect()
    }

    func testHealthCheckTreatsMissingPingAsAlive() async throws {
        let (client, socket, request, probe) = try await startHealthCheck()
        let id = try XCTUnwrap(request["id"] as? Int)
        try deliverReply([
            "jsonrpc": "2.0", "id": id,
            "error": ["code": -32601, "message": "unknown method: gateway.ping"]
        ], on: socket)
        // A gateway older than `gateway.ping` still answered over this socket.
        try await awaitResult(of: probe, "the method-not-found reply")
        client.disconnect()
    }

    func testHealthCheckTreatsAnyRefusalAsAlive() async throws {
        let (client, socket, request, probe) = try await startHealthCheck()
        let id = try XCTUnwrap(request["id"] as? Int)
        try deliverReply([
            "jsonrpc": "2.0", "id": id,
            "error": ["code": -32603, "message": "internal error"]
        ], on: socket)
        // Refused, but the refusal came over this socket: it's alive.
        try await awaitResult(of: probe, "the error reply")
        XCTAssertFalse(socket.cancelled)
        client.disconnect()
    }

    /// `onSend` is installed before the handshake so a keepalive ping sent
    /// right after it is never missed.
    private func connectKeepaliveClient(
        onSend: (() -> Void)? = nil,
        interval: TimeInterval = 0.3,
        backgroundInterval: TimeInterval? = nil,
        monitorsPath: Bool = false
    ) async throws -> (client: HermesClient, socket: FakeSocket) {
        let transport = FakeTransport()
        let socket = FakeSocket()
        socket.onSend = onSend
        transport.nextSocket = { socket }
        let client = HermesClient(
            connection: HermesConnection(baseUrl: "https://test.example", ticket: "ticket"),
            transportFactory: { transport },
            keepaliveInterval: interval,
            backgroundKeepaliveInterval: backgroundInterval,
            keepalivePingTimeout: 0.3,
            monitorsPath: monitorsPath
        )
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete after the handshake")
        return (client, socket)
    }

    func testQuietSocketGetsAKeepalivePingAndStaysOpenWhenAnswered() async throws {
        let sent = Gate()
        let (client, socket) = try await connectKeepaliveClient(onSend: { sent.signal() })
        try await sent.wait("a keepalive ping on a quiet socket")
        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
        XCTAssertEqual(request["method"] as? String, "gateway.ping")
        let id = try XCTUnwrap(request["id"] as? Int)
        try deliverReply(["jsonrpc": "2.0", "id": id, "result": ["ok": true]], on: socket)
        await flushMainActor()
        XCTAssertFalse(socket.cancelled, "An answered keepalive leaves the socket alone")
        XCTAssertTrue(client.isConnected)
        client.disconnect()
    }

    func testUnansweredKeepalivePingsCloseTheSocketAndReportTheDrop() async throws {
        let (client, socket) = try await connectKeepaliveClient()
        let dropped = Gate()
        client.onDisconnected = { dropped.signal() }
        // Two pings go unanswered: the socket is dead, so the client closes
        // it and AppState hears about the drop as for any other.
        try await dropped.wait("the keepalive to give up on a silent socket")
        XCTAssertTrue(socket.cancelled)
        XCTAssertFalse(client.isConnected)
        XCTAssertEqual(
            socket.sentTexts.filter { $0.contains("\"gateway.ping\"") }.count, 2,
            "One retry before giving up"
        )
        XCTAssertEqual(
            client.lastDropDescription?.hasPrefix("keepalive pings unanswered; nothing heard for "), true,
            "The keepalive's own close is reported as the keepalive's, not as its cancel's code"
        )
        client.disconnect()
    }

    /// The gateway closing the socket (its own ping unanswered is 1011)
    /// is reported with its code, for Last connection.
    func testAGatewayCloseIsReportedWithItsCode() async throws {
        let (client, socket) = try await connectKeepaliveClient(interval: 60)
        let dropped = Gate()
        client.onDisconnected = { dropped.signal() }
        for _ in 0..<1_000 where !socket.isReceivePending { await Task.yield() }
        XCTAssertTrue(socket.isReceivePending, "the receive loop waits on the socket")
        socket.closeCode = .internalServerError
        socket.failReceive(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTCONN)))
        try await dropped.wait("the gateway's close to reach the client")
        XCTAssertEqual(client.lastDropDescription?.hasPrefix("closed by the gateway, code 1011; nothing heard for "), true)
        client.disconnect()
    }

    /// A request off screen checks a socket that may have died while iOS
    /// held Conduit suspended (#1362): unanswered, it's closed so the
    /// ordinary reconnect takes over.
    func testAnUnansweredLivenessCheckClosesTheSocket() async throws {
        // A long interval, so only the check pings.
        let (client, socket) = try await connectKeepaliveClient(interval: 60)
        let alive = await client.checkLiveness()
        XCTAssertFalse(alive)
        XCTAssertTrue(socket.cancelled)
        XCTAssertEqual(socket.sentTexts.filter { $0.contains("\"gateway.ping\"") }.count, 1)
        client.disconnect()
    }

    func testAnAnsweredLivenessCheckLeavesTheSocketOpen() async throws {
        let sent = Gate()
        let (client, socket) = try await connectKeepaliveClient(interval: 60)
        socket.onSend = { sent.signal() }
        let check = Task { @MainActor in await client.checkLiveness() }
        try await sent.wait("the liveness ping")
        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
        let id = try XCTUnwrap(request["id"] as? Int)
        try deliverReply(["jsonrpc": "2.0", "id": id, "result": ["pong": true]], on: socket)
        let alive = await check.value
        XCTAssertTrue(alive)
        XCTAssertFalse(socket.cancelled)
        XCTAssertTrue(client.isConnected)
        client.disconnect()
    }

    func testOffScreenTheKeepalivePingsLessOften() async throws {
        let (client, socket) = try await connectKeepaliveClient(backgroundInterval: 1.5)
        client.setKeepaliveBackgrounded(true)
        func pings() -> Int { socket.sentTexts.filter { $0.contains("\"gateway.ping\"") }.count }
        try await Task.sleep(for: .seconds(0.8))
        XCTAssertEqual(pings(), 0, "Off screen the 0.3 s interval gives way to the longer one")
        let deadline = Date().addingTimeInterval(5)
        while pings() == 0, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertGreaterThanOrEqual(pings(), 1, "The quiet socket is still pinged off screen (its retry may follow)")
        client.disconnect()
    }

    /// A picture still being written to a slow link (#1265): a ping queued
    /// behind it can't be answered, so the keepalive waits instead of
    /// closing the socket under the upload.
    func testKeepaliveWaitsWhileAFrameIsStillBeingWritten() async throws {
        // A longer interval, so no ping goes out before the upload does.
        let (client, socket) = try await connectKeepaliveClient(interval: 1)
        socket.holdsSendCompletion = true
        let sent = Gate()
        socket.onSend = { sent.signal() }
        let picture = String(repeating: "A", count: HermesClient.largeFrameBytes)
        let upload = Task { try await client.attachImage("s1", base64: picture, filename: "photo.jpg") }
        try await sent.wait("the image upload to go out")
        socket.onSend = nil
        // Past the quiet interval and two ping budgets.
        try await Task.sleep(for: .seconds(2.5))
        XCTAssertFalse(socket.sentTexts.contains { $0.contains("\"gateway.ping\"") }, "No ping behind a frame still being written")
        XCTAssertFalse(socket.cancelled, "The upload's socket stays open")

        socket.finishHeldSends()
        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.first { $0.contains("image.attach_bytes") }).utf8)) as? [String: Any]
        )
        let id = try XCTUnwrap(request["id"] as? Int)
        try deliverReply(["jsonrpc": "2.0", "id": id, "result": ["path": "/tmp/photo.jpg"]], on: socket)
        let path = try await awaitResult(of: upload, "the upload's reply")
        XCTAssertEqual(path, "/tmp/photo.jpg")
        client.disconnect()
    }

    /// A network path change during the upload doesn't probe behind it
    /// either: two lost pings would close the working socket (#1265).
    func testPathChangeDoesNotProbeBehindAFrameStillBeingWritten() async throws {
        let (client, socket) = try await connectKeepaliveClient(interval: 30, monitorsPath: true)
        socket.holdsSendCompletion = true
        let sent = Gate()
        socket.onSend = { sent.signal() }
        let picture = String(repeating: "A", count: HermesClient.largeFrameBytes)
        let upload = Task { try await client.attachImage("s1", base64: picture, filename: "photo.jpg") }
        try await sent.wait("the image upload to go out")
        socket.onSend = nil

        client.networkPathChanged()
        // Past two 0.3 s ping budgets.
        try await Task.sleep(for: .seconds(1))
        XCTAssertFalse(socket.sentTexts.contains { $0.contains("\"gateway.ping\"") }, "No probe behind the upload")
        XCTAssertFalse(socket.cancelled, "The upload's socket stays open")
        upload.cancel()
        socket.finishHeldSends()
        client.disconnect()
    }

    /// The foreground check doesn't ping behind a picture still going up:
    /// its 5 s budget would run out and drop a working socket (#1265).
    func testHealthCheckDoesNotPingBehindAFrameStillBeingWritten() async throws {
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport)
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete after the handshake")
        socket.holdsSendCompletion = true
        let sent = Gate()
        socket.onSend = { sent.signal() }
        let picture = String(repeating: "A", count: HermesClient.largeFrameBytes)
        let upload = Task { try await client.attachImage("s1", base64: picture, filename: "photo.jpg") }
        try await sent.wait("the image upload to go out")
        socket.onSend = nil

        try await client.healthCheck()
        XCTAssertFalse(socket.sentTexts.contains { $0.contains("\"gateway.ping\"") }, "No ping behind the upload")
        upload.cancel()
        socket.finishHeldSends()
        client.disconnect()
    }

    /// An upload's budget grows with its size: a 4 MB photo (about 5.3 MB
    /// as base64) on a 0.5 Mbit/s link needs more than the usual 30 s
    /// (#1265).
    func testUploadTimeoutGrowsWithThePayload() {
        XCTAssertEqual(HermesClient.uploadTimeout(forPayloadCharacters: 1_000), HermesClient.minimumUploadTimeout)
        XCTAssertGreaterThan(HermesClient.minimumUploadTimeout, HermesClient.requestTimeout)
        XCTAssertEqual(HermesClient.uploadTimeout(forPayloadCharacters: 64_000_000), 1_000)
        XCTAssertEqual(
            HermesClient.uploadTimeout(forPayloadCharacters: 64_000_000),
            TimeInterval(GroupRoomFilesClient.timeoutMilliseconds(forBodyBytes: 64_000_000)) / 1_000,
            "The same rate a group room's upload allows (base64 is one byte a character)"
        )
    }

    func testPingBudgetIsShorterThanTheOldProbe() {
        XCTAssertEqual(HermesClient.pingTimeout, 5)
        XCTAssertLessThan(HermesClient.pingTimeout, HermesClient.livenessProbeTimeout)
    }
}

// MARK: - A socket kept across a profile switch (#1442)

extension HermesClientTests {
    private func connectedForHandOff(
        profile: String? = nil
    ) async throws -> (client: HermesClient, socket: FakeSocket, transport: FakeTransport) {
        let transport = FakeTransport()
        let socket = FakeSocket()
        transport.nextSocket = { socket }
        let client = makeClient(transport: transport, profile: profile)
        let receivePending = Gate()
        socket.onReceivePending = { receivePending.signal() }
        let connectTask = Task { try? await client.connect() }
        transport.open(socket)
        try await awaitCompletion(of: connectTask, "connect() to complete after the handshake")
        try await receivePending.wait("the receive loop to wait on the socket")
        socket.onReceivePending = nil
        return (client, socket, transport)
    }

    private func lastRequest(on socket: FakeSocket) throws -> [String: Any] {
        try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
    }

    /// A socket handed on at a profile switch keeps its own open time, so a
    /// later drop says how long the socket lived, not how long since the
    /// switch (#3634's reviews); the next client starts with no drop cause.
    func testAHandedOnSocketKeepsItsOpenTime() async throws {
        let (outgoing, socket, transport) = try await connectedForHandOff()
        let openedAt = try XCTUnwrap(outgoing.socketOpenedAt)
        // Quiet longer than the tolerance below, so a quiet time reset at
        // the hand-off can't pass for one carried over.
        try await Task.sleep(for: .seconds(0.8))
        let incoming = makeClient(transport: transport, profile: "work")
        XCTAssertTrue(outgoing.handOffSocket(to: incoming))
        XCTAssertEqual(incoming.socketOpenedAt, openedAt)
        XCTAssertGreaterThanOrEqual(incoming.quietInterval, 0.75, "Quiet since the gateway's last frame, not the switch")
        XCTAssertNil(incoming.lastDropDescription)

        let dropped = Gate()
        incoming.onDisconnected = { dropped.signal() }
        socket.closeCode = .goingAway
        socket.failReceive(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTCONN)))
        try await dropped.wait("the gateway's close to reach the client holding the socket")
        XCTAssertEqual(incoming.lastDropDescription?.hasPrefix("closed by the gateway, code 1001"), true)
        XCTAssertEqual(incoming.socketOpenedAt, openedAt, "The open time outlives the drop, for the drop's report")
        outgoing.disconnect()
        incoming.disconnect()
    }

    func testAHeldSilenceMarkerStaysHeldAcrossASocketHandOff() async throws {
        // Issue 2700: a reply held while it could still be [SILENT] goes on
        // being held on the client the socket goes to.
        let (outgoing, socket, transport) = try await connectedForHandOff()
        var outgoingTexts: [String] = []
        outgoing.onEvent = { event in
            if case .messageDelta(_, let text) = event { outgoingTexts.append(text) }
        }
        try deliverReply(["jsonrpc": "2.0", "method": "event",
                          "params": ["type": "message.delta", "session_id": "s1", "payload": ["text": "[SIL"]]], on: socket)
        await flushMainActor()
        XCTAssertEqual(outgoingTexts, [], "Held: it could still be a marker")

        let incoming = makeClient(transport: transport, profile: "work")
        var incomingTexts: [String] = []
        var completed: [String?] = []
        incoming.onEvent = { event in
            switch event {
            case .messageDelta(_, let text): incomingTexts.append(text)
            case .messageComplete(_, _, let content, _, _): completed.append(content)
            default: break
            }
        }
        XCTAssertTrue(outgoing.handOffSocket(to: incoming))
        try deliverReply(["jsonrpc": "2.0", "method": "event",
                          "params": ["type": "message.delta", "session_id": "s1", "payload": ["text": "ENT]"]]], on: socket)
        await flushMainActor()
        try deliverReply(["jsonrpc": "2.0", "method": "event",
                          "params": ["type": "message.complete", "session_id": "s1", "payload": ["text": ""]]], on: socket)
        await flushMainActor()
        XCTAssertEqual(incomingTexts, [], "No fragment of the marker reaches the next client")
        XCTAssertEqual(completed, [""])
        XCTAssertEqual(outgoingTexts, [])
        outgoing.disconnect()
        incoming.disconnect()
    }

    /// Issue 3538: what the gateway refused on this socket, the next profile's
    /// client knows too, so its first send doesn't pay the refused round trip.
    func testAHandedOnSocketCarriesTheGatewaysRefusals() async throws {
        let (outgoing, _, transport) = try await connectedForHandOff()
        outgoing.gatewayRefusesQueued = true
        outgoing.gatewayRefusesHiddenPrompts = true
        let incoming = makeClient(transport: transport, profile: "work")
        XCTAssertFalse(incoming.refusesQueuedPrompts)

        XCTAssertTrue(outgoing.handOffSocket(to: incoming))
        XCTAssertTrue(incoming.refusesQueuedPrompts)
        XCTAssertTrue(incoming.gatewayRefusesHiddenPrompts)
        XCTAssertTrue(outgoing.socketHolder === incoming)
        outgoing.disconnect()
        incoming.disconnect()
    }

    /// Issue 3613 (#3611's rule): a queue verb's `profile` refusal that
    /// answers after the socket went to another profile's client is recorded
    /// there, and the resend goes out through it.
    func testAQueueVerbsProfileRefusalAnsweringAfterAHandOffLandsOnTheNewHolder() async throws {
        let (outgoing, socket, transport) = try await connectedForHandOff(profile: "work")
        outgoing.setSessionAuthorityForTesting(true)
        let count = socket.sentTexts.count
        let cancel = Task<QueuedPromptReceipt, Error> { try await outgoing.cancelQueuedPrompt("sess-q", admissionID: "adm-2") }
        await waitForSends(count + 1, on: socket)
        guard socket.sentTexts.count > count else { return XCTFail("the verb was never sent") }
        let first = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(socket.sentTexts[count].utf8)) as? [String: Any])
        XCTAssertEqual(first["method"] as? String, "prompt.cancel")
        XCTAssertEqual((first["params"] as? [String: Any])?["profile"] as? String, "work")

        // The socket goes to the next profile's client while the verb waits.
        let incoming = makeClient(transport: transport, profile: "home")
        XCTAssertTrue(outgoing.handOffSocket(to: incoming, carryingSessions: ["sess-q"]))

        try deliverReply([
            "jsonrpc": "2.0", "id": try XCTUnwrap(first["id"] as? Int),
            "error": ["code": 4001, "message": "invalid_params", "data": ["reason": "invalid_params"]],
        ], on: socket)
        await waitForSends(count + 2, on: socket)
        guard socket.sentTexts.count > count + 1 else { return XCTFail("the verb wasn't resent") }
        let again = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(socket.sentTexts[count + 1].utf8)) as? [String: Any])
        XCTAssertEqual(again["method"] as? String, "prompt.cancel")
        XCTAssertNil((again["params"] as? [String: Any])?["profile"], "resent without the profile")
        try deliverReply([
            "jsonrpc": "2.0", "id": try XCTUnwrap(again["id"] as? Int),
            "result": ["admission_id": "adm-2", "status": "terminal", "outcome": "cancelled", "sequence": 2],
        ], on: socket)
        let receipt = try await awaitResult(of: cancel, "the cancel")
        XCTAssertEqual(receipt.status, .terminal)

        // Recorded on the client holding the socket: its next verb goes
        // without the profile at once.
        let next = socket.sentTexts.count
        let cancelAgain = Task<QueuedPromptReceipt, Error> { try await incoming.cancelQueuedPrompt("sess-h", admissionID: "adm-4") }
        await waitForSends(next + 1, on: socket)
        guard socket.sentTexts.count > next else { return XCTFail("the next verb wasn't sent") }
        let straight = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(socket.sentTexts[next].utf8)) as? [String: Any])
        XCTAssertNil((straight["params"] as? [String: Any])?["profile"], "no refused round trip on the new holder")
        try deliverReply([
            "jsonrpc": "2.0", "id": try XCTUnwrap(straight["id"] as? Int),
            "result": ["admission_id": "adm-4", "status": "terminal", "outcome": "cancelled", "sequence": 3],
        ], on: socket)
        _ = try await awaitResult(of: cancelAgain, "the second cancel")
        XCTAssertEqual(socket.sentTexts.count, next + 1)
        outgoing.disconnect()
        incoming.disconnect()
    }

    /// A chat's names the outgoing client learned go with the socket, with
    /// its running turn: an event under the runtime id on the new holder
    /// moves the stored id's fences.
    func testAHandedOnSocketKeepsAChatsNamesOneGroup() async throws {
        ReplayCursors.shared.removeAll()
        defer { ReplayCursors.shared.removeAll() }
        let (outgoing, socket, transport) = try await connectedForHandOff()
        outgoing.setSessionAuthorityForTesting(true)
        let count = socket.sentTexts.count
        let open = Task<SessionResumeResult, Error> { try await outgoing.openSession("chat-stored") }
        await waitForSends(count + 1, on: socket)
        guard socket.sentTexts.count > count else { return XCTFail("the resume was never sent") }
        let resume = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(socket.sentTexts[count].utf8)) as? [String: Any])
        try deliverReply([
            "jsonrpc": "2.0", "id": try XCTUnwrap(resume["id"] as? Int),
            "result": ["session_id": "run-1", "stored_session_id": "chat-stored", "running": true,
                       "execution_generation": 4, "revision": 1, "messages": [Any]()],
        ], on: socket)
        _ = try await awaitResult(of: open, "the resume")

        let incoming = makeClient(transport: transport)
        XCTAssertTrue(outgoing.handOffSocket(to: incoming))
        XCTAssertEqual(incoming.runningTurnGeneration(for: "chat-stored"), 4, "the running turn came with the socket")
        try deliverReply([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "message.complete", "session_id": "run-1", "execution_generation": 4,
                       "payload": ["text": "done"]],
        ], on: socket)
        await flushMainActor()
        XCTAssertNil(incoming.runningTurnGeneration(for: "chat-stored"), "the end under the runtime id reaches the stored id")
        try deliverReply([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "message.start", "session_id": "run-1", "execution_generation": 5],
        ], on: socket)
        await flushMainActor()
        XCTAssertEqual(incoming.runningTurnGeneration(for: "chat-stored"), 5, "the next start too")
        outgoing.disconnect()
        incoming.disconnect()
    }

    /// A resume carried over a hand-off, answered after the socket went
    /// on: the client holding the socket notes the chat's names, so an
    /// event under the runtime id moves the stored id's fences there.
    func testACarriedResumeNotesTheChatsNamesOnTheClientHoldingTheSocket() async throws {
        ReplayCursors.shared.removeAll()
        defer { ReplayCursors.shared.removeAll() }
        let (outgoing, socket, transport) = try await connectedForHandOff()
        outgoing.setSessionAuthorityForTesting(true)
        let count = socket.sentTexts.count
        let open = Task<SessionResumeResult, Error> { try await outgoing.openSession("chat-stored") }
        await waitForSends(count + 1, on: socket)
        guard socket.sentTexts.count > count else { return XCTFail("the resume was never sent") }
        let resume = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(socket.sentTexts[count].utf8)) as? [String: Any])
        XCTAssertEqual(resume["method"] as? String, "session.resume")

        let incoming = makeClient(transport: transport)
        XCTAssertTrue(outgoing.handOffSocket(to: incoming, carryingSessions: ["chat-stored"]))
        try deliverReply([
            "jsonrpc": "2.0", "id": try XCTUnwrap(resume["id"] as? Int),
            "result": ["session_id": "run-1", "stored_session_id": "chat-stored", "running": true,
                       "execution_generation": 4, "revision": 1, "messages": [Any]()],
        ], on: socket)
        _ = try await awaitResult(of: open, "the carried resume")
        XCTAssertEqual(incoming.runningTurnGeneration(for: "chat-stored"), 4)

        try deliverReply([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "message.complete", "session_id": "run-1", "execution_generation": 4,
                       "payload": ["text": "done"]],
        ], on: socket)
        await flushMainActor()
        XCTAssertNil(incoming.runningTurnGeneration(for: "chat-stored"), "the turn's end under the runtime id reaches the stored id on the new holder")
        outgoing.disconnect()
        incoming.disconnect()
    }

    func testAHandedOnSocketCarriesTheNextProfilesRequestsAndEvents() async throws {
        let (outgoing, socket, transport) = try await connectedForHandOff()
        var outgoingEvents = 0
        outgoing.onEvent = { _ in outgoingEvents += 1 }
        let incoming = makeClient(transport: transport, profile: "work")
        var incomingEvents: [StreamEvent] = []
        incoming.onEvent = { incomingEvents.append($0) }

        XCTAssertTrue(outgoing.handOffSocket(to: incoming))
        XCTAssertFalse(outgoing.isConnected)
        XCTAssertTrue(incoming.isConnected)
        XCTAssertFalse(socket.cancelled, "The socket stays open for the next profile")
        XCTAssertFalse(transport.invalidated)
        XCTAssertEqual(transport.socketsMade.count, 1, "No second socket is opened")
        // The outgoing client lets go without closing what it handed on.
        outgoing.disconnect()
        XCTAssertFalse(socket.cancelled)

        // The receive the outgoing loop still had waiting brings its frame
        // to the client holding the socket.
        try deliverReply(["jsonrpc": "2.0", "method": "event", "params": ["type": "sessions.changed"]], on: socket)
        await flushMainActor()
        XCTAssertEqual(incomingEvents.count, 1)
        XCTAssertEqual(outgoingEvents, 0)

        // Its requests go out under its own profile, and their answers come back to it.
        let sent = Gate()
        socket.onSend = { sent.signal() }
        let list = Task { try await incoming.sessions() }
        try await sent.wait("the new profile's session list to be sent")
        let request = try lastRequest(on: socket)
        XCTAssertEqual((request["params"] as? [String: Any])?["profile"] as? String, "work")
        try deliverReply(["jsonrpc": "2.0", "id": try XCTUnwrap(request["id"] as? Int), "result": ["sessions": []]], on: socket)
        let sessions = try await awaitResult(of: list, "the new profile's session list")
        XCTAssertEqual(sessions.count, 0)

        // Frames after the first are read by its own loop.
        try deliverReply(["jsonrpc": "2.0", "method": "event", "params": ["type": "sessions.changed"]], on: socket)
        await flushMainActor()
        XCTAssertEqual(incomingEvents.count, 2)
        incoming.disconnect()
        XCTAssertTrue(socket.cancelled)
    }

    /// A live call on the phone goes on across a switch to another profile
    /// (all-live stage 2, issue 2390) only through a socket the switch can
    /// keep, and the next client names the call's profile for its chat, so
    /// the call's next turn still reaches it.
    func testALiveCallGoesOnAcrossAProfileSwitchThroughTheKeptSocket() async throws {
        let (outgoing, socket, transport) = try await connectedForHandOff()
        let appState = AppState(defaults: makeScratchDefaults("LiveCallAcrossSwitch"), loadSavedConnection: false)
        appState.connection = HermesConnection(baseUrl: "https://test.example", ticket: "ticket")
        appState.client = outgoing
        appState.isConnected = true
        // A GPT-Live call on "default", minimised, attached to a chat.
        appState.liveCallProfile = "default"
        appState.minimisedLiveVoice = .gptLive
        appState.voiceBackgroundJobSupervisor.attachLiveThread(
            VoiceThreadTarget(runtimeSessionID: "chat-1", storedSessionID: "stored-1", title: "Trip")
        )
        XCTAssertTrue(appState.isVoiceCallInProgress)
        XCTAssertTrue(appState.callSurvivesProfileSwitch, "The socket can be kept, so the call goes on")
        XCTAssertFalse(appState.isCallEndingProfileSwitch, "A profile pick doesn't ask")
        // A call from Hermes answered in a live mode goes on too; one whose
        // voice is still opening ends with the switch.
        appState.isNativeHermesCallActive = true
        appState.liveHermesCall = HermesCallOpening(kind: .done, title: "Build", result: "Green")
        XCTAssertTrue(appState.callSurvivesProfileSwitch)
        appState.pendingHermesCall = appState.liveHermesCall
        XCTAssertFalse(appState.callSurvivesProfileSwitch)
        XCTAssertTrue(appState.isCallEndingProfileSwitch)
        appState.pendingHermesCall = nil
        // Its voice still opening after the call took its opening.
        let opening = Task<Void, Never> {}
        appState.hermesCallOpenTask = opening
        XCTAssertFalse(appState.callSurvivesProfileSwitch)
        appState.hermesCallOpenTask = nil
        XCTAssertTrue(appState.callSurvivesProfileSwitch)
        appState.liveHermesCall = nil
        appState.isNativeHermesCallActive = false
        var asked: CallEndingSwitch?
        var switched = false
        appState.switchEndingCall(to: "Work", profileOnly: true, pending: &asked) { switched = true }
        XCTAssertTrue(switched)
        XCTAssertNil(asked)
        appState.switchEndingCall(to: "Other dashboard", pending: &asked) { XCTFail("A dashboard switch still ends the call") }
        XCTAssertNotNil(asked, "A dashboard pick still asks first")

        // A client made by a reconnect (a failed switch dropped the one
        // that knew) names the call's profile for its chat again.
        let reconnected = makeClient(transport: transport, profile: "work")
        appState.keepCallSessionsOnTheirProfile(afterReconnect: reconnected)
        XCTAssertEqual(reconnected.sessionProfile(for: "chat-1"), "default")
        XCTAssertEqual(reconnected.sessionProfile(for: "stored-1"), "default")
        // A live start for the call's own profile keeps the call.
        appState.endLiveCallOnAnotherProfile(than: "Default")
        XCTAssertTrue(appState.isLiveCallUp)

        // Classic voice can't go on: the pick asks first, as before.
        appState.showVoiceSheet = true
        XCTAssertFalse(appState.callSurvivesProfileSwitch)
        XCTAssertTrue(appState.isCallEndingProfileSwitch)
        appState.showVoiceSheet = false

        // The switch hands the socket on; the next client names the call's
        // profile for the call's chat.
        let incoming = makeClient(transport: transport, profile: "work")
        appState.keepCallSessionsOnTheirProfile(appState.voiceCallProfile, for: incoming)
        // A Bot Chat thread naming its bot's profile keeps that profile on
        // the next client too, not only on a reconnect's.
        let botThreadSupervisor = appState.voiceBackgroundJobSupervisor
        botThreadSupervisor.attachLiveThread(
            VoiceThreadTarget(runtimeSessionID: "bot-1", storedSessionID: "bot-stored-1", title: "Furina", profile: "furina")
        )
        let afterSwitch = makeClient(transport: transport, profile: "work")
        appState.keepCallSessionsOnTheirProfile(appState.voiceCallProfile, for: afterSwitch)
        XCTAssertEqual(afterSwitch.sessionProfile(for: "bot-1"), "furina")
        XCTAssertEqual(afterSwitch.sessionProfile(for: "bot-stored-1"), "furina")
        // A reconnect's client, with no predecessor to inherit from, names
        // it too, and Local Live's own chat on a bot's profile (issue 2551).
        appState.localLiveOwnChat = VoiceThreadTarget(
            runtimeSessionID: "own-1", storedSessionID: "own-stored-1", title: "Own", profile: "atlas"
        )
        let reconnectedAgain = makeClient(transport: transport, profile: "work")
        appState.keepCallSessionsOnTheirProfile(afterReconnect: reconnectedAgain)
        XCTAssertEqual(reconnectedAgain.sessionProfile(for: "bot-1"), "furina")
        XCTAssertEqual(reconnectedAgain.sessionProfile(for: "bot-stored-1"), "furina")
        XCTAssertEqual(reconnectedAgain.sessionProfile(for: "own-1"), "atlas")
        XCTAssertEqual(reconnectedAgain.sessionProfile(for: "own-stored-1"), "atlas")
        appState.localLiveOwnChat = nil
        botThreadSupervisor.attachLiveThread(
            VoiceThreadTarget(runtimeSessionID: "chat-1", storedSessionID: "stored-1", title: "Trip")
        )
        XCTAssertTrue(outgoing.handOffSocket(to: incoming))
        outgoing.disconnect()
        appState.client = incoming
        appState.setActiveProfileForTesting("work")
        XCTAssertEqual(incoming.sessionProfile(for: "chat-1"), "default")
        XCTAssertEqual(incoming.sessionProfile(for: "stored-1"), "default")
        XCTAssertEqual(appState.voiceCallProfile, "default", "The call keeps its profile")
        XCTAssertEqual(appState.callProfileOffScreen, "default")

        let sent = Gate()
        socket.onSend = { sent.signal() }
        let turn = Task { try await incoming.sendPrompt("chat-1", text: "And the hotel?") }
        try await sent.wait("the call's turn to be sent")
        let request = try lastRequest(on: socket)
        XCTAssertEqual((request["params"] as? [String: Any])?["profile"] as? String, "default",
                       "The call's turn goes to its own profile, not the one on screen")
        incoming.disconnect()
        _ = try? await turn.value

        // Switching back to the call's profile makes them the client's own again.
        let back = makeClient(transport: transport, profile: "default")
        back.inheritSessionProfiles(from: incoming)
        appState.keepCallSessionsOnTheirProfile(appState.voiceCallProfile, for: back)
        XCTAssertNil(back.sessionProfile(for: "chat-1"))

        // A live call asked for on the profile on screen (Siri, a Shortcut)
        // isn't the one running on "default": that one ends and hands its
        // jobs back, so the new call starts as its own.
        appState.endLiveCallOnAnotherProfile(than: "work")
        XCTAssertFalse(appState.isLiveCallUp)
        XCTAssertNil(appState.liveCallProfile)
        XCTAssertEqual(appState.voiceCallProfile, "work")
    }

    func testASwitchTheCallGoesOnAcrossKeepsTheCallsRequestsInFlight() async throws {
        let (outgoing, socket, transport) = try await connectedForHandOff()
        let sent = Gate()
        socket.onSend = { sent.signal() }
        // A spoken job's submit in flight, and the screen's list read.
        let submit = Task { try await outgoing.sendPrompt("job-1", text: "Book it") }
        try await sent.wait("the job's submit to be sent")
        let submitID = try XCTUnwrap(try lastRequest(on: socket)["id"] as? Int)
        let sentList = Gate()
        socket.onSend = { sentList.signal() }
        let list = Task { try await outgoing.sessions() }
        try await sentList.wait("the screen's list read to be sent")

        // Another job's chat still being made: it names no session yet.
        let sentCreate = Gate()
        socket.onSend = { sentCreate.signal() }
        let create = Task {
            try await CallRequestScope.$isCallRequest.withValue(true) { try await outgoing.createSession() }
        }
        try await sentCreate.wait("the job's chat create to be sent")
        let createID = try XCTUnwrap(try lastRequest(on: socket)["id"] as? Int)

        // Two switches: the requests follow the socket to whoever holds it.
        let between = makeClient(transport: transport, profile: "work")
        XCTAssertTrue(outgoing.handOffSocket(to: between, carryingSessions: ["job-1"], carryingCallRequests: true))
        outgoing.disconnect()
        do {
            _ = try await awaitResult(of: list, "the screen's request to fail")
            XCTFail("The outgoing profile's own request still fails at the hand-off")
        } catch HermesError.connectionClosed {}
        let incoming = makeClient(transport: transport, profile: "home")
        XCTAssertTrue(between.handOffSocket(to: incoming, carryingSessions: ["job-1"], carryingCallRequests: true))
        between.disconnect()

        try deliverReply([
            "jsonrpc": "2.0", "id": createID,
            "result": ["session_id": "job-2", "stored_session_id": "stored-2"]
        ], on: socket)
        let created = try await awaitResult(of: create, "the carried create to be answered")
        XCTAssertEqual(created.sessionId, "job-2")

        // The submit's answer comes on the same socket: the job learns it started.
        try deliverReply(["jsonrpc": "2.0", "id": submitID, "result": ["status": "streaming"]], on: socket)
        let outcome = try await awaitResult(of: submit, "the carried submit to be answered")
        XCTAssertEqual(outcome, .accepted)
        incoming.disconnect()
    }

    /// A carried spoken submit that an older Hermes refuses for its
    /// `voice_turn` key is resent where the socket is now, not on the
    /// client that handed it on.
    func testACarriedSubmitsResendGoesToTheClientHoldingTheSocket() async throws {
        let (outgoing, socket, transport) = try await connectedForHandOff()
        let sent = Gate()
        socket.onSend = { sent.signal() }
        let submit = Task { try await outgoing.sendPrompt("job-1", text: "Book it", surface: "voice-live", voiceTurn: true) }
        try await sent.wait("the job's submit to be sent")
        let first = try lastRequest(on: socket)
        let firstID = try XCTUnwrap(first["id"] as? Int)
        XCTAssertEqual((first["params"] as? [String: Any])?["voice_turn"] as? Bool, true)

        let incoming = makeClient(transport: transport, profile: "work")
        XCTAssertTrue(outgoing.handOffSocket(to: incoming, carryingSessions: ["job-1"], carryingCallRequests: true))
        outgoing.disconnect()
        XCTAssertTrue(outgoing.socketHolder === incoming)

        let resent = Gate()
        socket.onSend = { resent.signal() }
        try deliverReply([
            "jsonrpc": "2.0", "id": firstID,
            "error": ["code": 4000, "message": "invalid params for prompt.submit: voice_turn: Extra inputs are not permitted"]
        ], on: socket)
        try await resent.wait("the resend without voice_turn")
        let retry = try lastRequest(on: socket)
        XCTAssertNil((retry["params"] as? [String: Any])?["voice_turn"])
        try deliverReply(["jsonrpc": "2.0", "id": try XCTUnwrap(retry["id"] as? Int), "result": ["status": "streaming"]], on: socket)
        let outcome = try await awaitResult(of: submit, "the resent submit to be answered")
        XCTAssertEqual(outcome, .accepted)
        incoming.disconnect()
    }

    func testALateAnswerToTheOutgoingProfilesRequestNeverSettlesTheNextOnes() async throws {
        let (outgoing, socket, transport) = try await connectedForHandOff()
        let sent = Gate()
        socket.onSend = { sent.signal() }
        let outgoingList = Task { try await outgoing.sessions() }
        try await sent.wait("the outgoing profile's session list to be sent")
        let outgoingID = try XCTUnwrap(try lastRequest(on: socket)["id"] as? Int)

        let incoming = makeClient(transport: transport, profile: "work")
        XCTAssertTrue(outgoing.handOffSocket(to: incoming))
        do {
            _ = try await awaitResult(of: outgoingList, "the outgoing request to fail")
            XCTFail("A request of the outgoing profile fails when its client hands the socket on")
        } catch HermesError.connectionClosed {}

        let sentAgain = Gate()
        socket.onSend = { sentAgain.signal() }
        let incomingList = Task { try await incoming.sessions() }
        try await sentAgain.wait("the new profile's session list to be sent")
        let incomingID = try XCTUnwrap(try lastRequest(on: socket)["id"] as? Int)
        XCTAssertGreaterThan(incomingID, outgoingID, "Request ids carry on, so the two never share one")

        // The outgoing profile's answer arrives late: nothing takes it.
        try deliverReply([
            "jsonrpc": "2.0", "id": outgoingID,
            "result": ["sessions": [["id": "old", "title": "Outgoing chat"]]]
        ], on: socket)
        await flushMainActor()
        try deliverReply(["jsonrpc": "2.0", "id": incomingID, "result": ["sessions": []]], on: socket)
        let sessions = try await awaitResult(of: incomingList, "the new profile's own answer")
        XCTAssertTrue(sessions.isEmpty, "The new profile's list is its own answer, not the outgoing one")
        incoming.disconnect()
    }

    func testASocketHandedOnTwiceStillReachesTheLatestClient() async throws {
        let (first, socket, transport) = try await connectedForHandOff()
        let second = makeClient(transport: transport, profile: "work")
        let third = makeClient(transport: transport, profile: "home")
        var thirdEvents = 0
        third.onEvent = { _ in thirdEvents += 1 }
        XCTAssertTrue(first.handOffSocket(to: second))
        XCTAssertTrue(second.handOffSocket(to: third))
        first.disconnect()
        second.disconnect()
        XCTAssertFalse(socket.cancelled)

        try deliverReply(["jsonrpc": "2.0", "method": "event", "params": ["type": "sessions.changed"]], on: socket)
        await flushMainActor()
        XCTAssertEqual(thirdEvents, 1)
        third.disconnect()
    }

    func testAHandedOnSocketThatDropsReportsTheDropToTheClientHoldingIt() async throws {
        let (outgoing, socket, transport) = try await connectedForHandOff()
        var outgoingDropped = false
        outgoing.onDisconnected = { outgoingDropped = true }
        let incoming = makeClient(transport: transport, profile: "work")
        let dropped = Gate()
        incoming.onDisconnected = { dropped.signal() }
        XCTAssertTrue(outgoing.handOffSocket(to: incoming))

        socket.failReceive(URLError(.networkConnectionLost))
        try await dropped.wait("the drop to reach the new profile's client")
        XCTAssertFalse(incoming.isConnected)
        XCTAssertFalse(outgoingDropped)
    }

    /// The successor's pings would wait behind a large frame still being
    /// written and close a working socket (#1265): the switch opens its own.
    func testASocketStillWritingALargeFrameIsNotHandedOn() async throws {
        let (outgoing, socket, transport) = try await connectedForHandOff()
        socket.holdsSendCompletion = true
        let sent = Gate()
        socket.onSend = { sent.signal() }
        let picture = String(repeating: "A", count: HermesClient.largeFrameBytes)
        let upload = Task { try await outgoing.attachImage("s1", base64: picture, filename: "photo.jpg") }
        try await sent.wait("the image upload to go out")
        socket.onSend = nil

        XCTAssertFalse(outgoing.canHandOffSocket)
        let incoming = makeClient(transport: transport, profile: "work")
        XCTAssertFalse(outgoing.handOffSocket(to: incoming))
        XCTAssertTrue(outgoing.isConnected)
        XCTAssertFalse(incoming.isConnected)

        socket.finishHeldSends()
        await flushMainActor()
        XCTAssertTrue(outgoing.canHandOffSocket, "Once the frame is written the socket can be handed on")
        upload.cancel()
        outgoing.disconnect()
    }

    func testAnApprovalOpenedBeforeTheHandOffIsStillWithdrawnAfterIt() async throws {
        let (outgoing, socket, transport) = try await connectedForHandOff()
        try deliverReply([
            "jsonrpc": "2.0", "id": "srq-a1a1a1a1a1a1", "method": "approval",
            "params": ["session_id": "runtime-1", "request_id": "queue-1", "command": "rm -rf scratch"]
        ], on: socket)
        await flushMainActor()

        let incoming = makeClient(transport: transport, profile: "work")
        var events: [StreamEvent] = []
        incoming.onEvent = { events.append($0) }
        XCTAssertTrue(outgoing.handOffSocket(to: incoming))
        outgoing.disconnect()
        try deliverReply([
            "jsonrpc": "2.0", "method": "event",
            "params": [
                "type": "request.cancel", "session_id": "runtime-1",
                "payload": ["id": "srq-a1a1a1a1a1a1", "method": "approval", "reason": "timeout"]
            ]
        ], on: socket)
        await flushMainActor()

        let withdrawn = events.compactMap { event -> String? in
            guard case .approvalWithdrawn(_, let requestId, _) = event else { return nil }
            return requestId
        }
        XCTAssertEqual(withdrawn, ["queue-1"])
        XCTAssertTrue(incoming.isConnected)
        incoming.disconnect()
    }

    func testASocketWaitingOnItsCapabilitiesReplyIsNotHandedOn() async throws {
        // The reply settles the advertisement on the client that asked; a
        // successor would never hear it and never advertise again.
        let (outgoing, socket, transport) = try await connectedForHandOff()
        let sent = Gate()
        socket.onSend = { sent.signal() }
        try deliverReply([
            "jsonrpc": "2.0", "method": "event",
            "params": ["type": "gateway.ready", "payload": [String: Any]()]
        ], on: socket)
        try await sent.wait("client.capabilities to be sent after gateway.ready")
        socket.onSend = nil
        let request = try lastRequest(on: socket)
        XCTAssertEqual(request["method"] as? String, "client.capabilities")

        XCTAssertFalse(outgoing.canHandOffSocket)
        let incoming = makeClient(transport: transport, profile: "work")
        XCTAssertFalse(outgoing.handOffSocket(to: incoming))
        XCTAssertTrue(outgoing.isConnected)
        XCTAssertFalse(incoming.isConnected)

        try deliverReply([
            "jsonrpc": "2.0", "id": try XCTUnwrap(request["id"] as? Int), "result": ["server_requests": true]
        ], on: socket)
        await flushMainActor()
        XCTAssertTrue(outgoing.canHandOffSocket, "Once the reply lands the socket can be handed on")
        outgoing.disconnect()
    }

    func testASocketTheServerHasClosedIsNotHandedOn() async throws {
        let (outgoing, socket, transport) = try await connectedForHandOff()
        socket.closeCode = .goingAway
        let incoming = makeClient(transport: transport, profile: "work")
        XCTAssertFalse(outgoing.canHandOffSocket)
        XCTAssertFalse(outgoing.handOffSocket(to: incoming))
        XCTAssertFalse(incoming.isConnected)
        outgoing.disconnect()
    }

    func testAClientWithNoOpenSocketHandsNothingOn() async throws {
        let transport = FakeTransport()
        let outgoing = makeClient(transport: transport)
        let incoming = makeClient(transport: transport, profile: "work")
        XCTAssertFalse(outgoing.canHandOffSocket)
        XCTAssertFalse(outgoing.handOffSocket(to: incoming))
        XCTAssertFalse(incoming.isConnected)
        XCTAssertTrue(transport.socketsMade.isEmpty)
    }

    func testASocketIsNotHandedOnToAClientThatHasOne() async throws {
        let (outgoing, socket, _) = try await connectedForHandOff()
        let (incoming, incomingSocket, _) = try await connectedForHandOff(profile: "work")
        XCTAssertFalse(outgoing.handOffSocket(to: incoming))
        XCTAssertTrue(outgoing.isConnected)
        outgoing.disconnect()
        incoming.disconnect()
        XCTAssertTrue(socket.cancelled)
        XCTAssertTrue(incomingSocket.cancelled)
    }

    func testASocketIsNotHandedOnToAnotherDashboard() async throws {
        let (outgoing, socket, transport) = try await connectedForHandOff()
        let elsewhere = HermesClient(
            connection: HermesConnection(baseUrl: "https://other.example", ticket: "ticket"),
            profile: "work",
            transportFactory: { transport }
        )
        XCTAssertFalse(outgoing.handOffSocket(to: elsewhere))
        XCTAssertTrue(outgoing.isConnected)
        XCTAssertFalse(elsewhere.isConnected)
        outgoing.disconnect()
        XCTAssertTrue(socket.cancelled)
    }
}

/// A page that draws nothing, for the model's stream tests.
@MainActor
private final class SilentBotScreenPage: BotScreenPage {
    var started: [Int] = []
    var stops = 0
    func startStream(viewOnly: Bool, tag: Int) { started.append(tag) }
    func streamOpened() {}
    func streamData(base64: String) {}
    func streamClosed(code: Int) {}
    func stopStream() { stops += 1 }
    func setViewOnly(_ viewOnly: Bool) {}
    func sendKeysyms(_ keysyms: [Int]) {}
}
