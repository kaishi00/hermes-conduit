import XCTest

@testable import Conduit

private struct OwnPeersLostAnswer: Error {}

private func ownPeersAnswer(_ peers: [RoomOwnPeer]) -> [String: Any] {
    ["ok": true, "peers": peers.map { peer in
        [
            "peer_id": peer.id,
            "handles": peer.handles,
            "rooms": peer.rooms.map { ["room_id": "room-\($0)", "name": $0] },
            "own": peer.own,
        ] as [String: Any]
    }]
}

private func ownPeerMarkedAnswer(_ id: String, own: Bool) -> [String: Any] {
    ["ok": true, "peer": ["peer_id": id, "own": own]]
}

private func ownPeerRow(_ id: String, own: Bool = false) -> RoomOwnPeer {
    RoomOwnPeer(id: id, handles: [id], rooms: [], own: own)
}

/// Settings > Multiplayer's Your other Hermes on the phone (issues 4790 and
/// 4806): the marks' save and read ordering in `OwnPeersModel`, and the open
/// room's people read again after a mark lands.
final class OwnPeersModelTests: XCTestCase {
    /// A Hermes' own-peers route that tests control request by request.
    @MainActor
    private final class Server {
        struct Asked {
            let method: String
            let path: String
            let body: [String: Any]?
        }

        private(set) var asked: [Asked] = []
        var answer: @MainActor (Asked) async throws -> [String: Any] = { _ in ["ok": true] }

        var client: RoomLinksClient {
            RoomLinksClient { [weak self] path, method, body, _ in
                guard let self else { throw HermesError.invalidResponse }
                let asked = Asked(method: method, path: path, body: body)
                self.asked.append(asked)
                return try await self.answer(asked)
            }
        }
    }

    // MARK: - Save and read ordering (issue 4790)

    @MainActor
    func testAReadOlderThanASavedMarkDoesNotPutTheOldMarkBack() async throws {
        let mona = ownPeerRow("install:mona")
        let server = Server()
        var reads = 0
        var heldRead: CheckedContinuation<[String: Any], Error>?
        let readStarted = expectation(description: "the older read asked")
        server.answer = { asked in
            if asked.method == "GET" {
                reads += 1
                if reads == 1 { return ownPeersAnswer([mona]) }
                return try await withCheckedThrowingContinuation {
                    (continuation: CheckedContinuation<[String: Any], Error>) in
                    heldRead = continuation
                    readStarted.fulfill()
                }
            }
            return ownPeerMarkedAnswer(mona.id, own: true)
        }
        let model = OwnPeersModel(key: { "a" }, client: { server.client })
        await model.load("a")
        XCTAssertEqual(model.loaded?.peers.map(\.own), [false])

        // A read starts; while it is out, the mark is saved.
        let olderRead = Task { await model.load("a") }
        await fulfillment(of: [readStarted], timeout: 2)
        let save = try XCTUnwrap(model.change(mona, to: true))
        await save.value
        XCTAssertEqual(model.loaded?.peers.map(\.own), [true])

        // The older read answers with the old mark: it must not put it back.
        heldRead?.resume(returning: ownPeersAnswer([mona]))
        await olderRead.value
        XCTAssertEqual(model.loaded?.peers.map(\.own), [true])
        XCTAssertNil(model.loadError)
    }

    @MainActor
    func testAFailedSaveWhoseRereadShowsTheMarkSavedClearsItsError() async throws {
        let mona = ownPeerRow("install:mona")
        let server = Server()
        var reads = 0
        var heldReread: CheckedContinuation<[String: Any], Error>?
        let rereadStarted = expectation(description: "the failed save re-read the marks")
        server.answer = { asked in
            if asked.method == "GET" {
                reads += 1
                if reads == 1 { return ownPeersAnswer([mona]) }
                return try await withCheckedThrowingContinuation {
                    (continuation: CheckedContinuation<[String: Any], Error>) in
                    heldReread = continuation
                    rereadStarted.fulfill()
                }
            }
            throw OwnPeersLostAnswer()
        }
        let model = OwnPeersModel(key: { "a" }, client: { server.client })
        await model.load("a")
        let save = try XCTUnwrap(model.change(mona, to: true))
        await fulfillment(of: [rereadStarted], timeout: 2)
        XCTAssertEqual(model.changingID, mona.id, "the switches stay held until the re-read lands")
        XCTAssertNotNil(model.actionError)

        heldReread?.resume(returning: ownPeersAnswer([RoomOwnPeer(id: mona.id, handles: mona.handles, rooms: mona.rooms, own: true)]))
        await save.value
        XCTAssertNil(model.actionError, "the re-read shows the mark saved after all")
        XCTAssertEqual(model.loaded?.peers.map(\.own), [true])
        XCTAssertNil(model.changingID)
    }

    @MainActor
    func testASupersededSaveKeepsANewerHoldAndRereadsInsteadOfWritingItsMark() async throws {
        try await checkSupersededSave(fails: false)
    }

    @MainActor
    func testASupersededFailedSaveKeepsANewerHoldAndRereadsWithoutWritingItsError() async throws {
        try await checkSupersededSave(fails: true)
    }

    @MainActor
    private func checkSupersededSave(fails: Bool) async throws {
        let mona = ownPeerRow("install:mona")
        let kazuha = ownPeerRow("install:kazuha")
        let a = Server()
        let b = Server()
        var currentKey = "a"
        var readsA = 0
        var heldOldPut: CheckedContinuation<[String: Any], Error>?
        var heldNewPut: CheckedContinuation<[String: Any], Error>?
        var heldReread: CheckedContinuation<[String: Any], Error>?
        let oldPutAsked = expectation(description: "the first dashboard's save asked")
        let newPutAsked = expectation(description: "the newer save asked")
        let rereadStarted = expectation(description: "the superseded save re-read the marks")
        a.answer = { asked in
            if asked.method == "GET" {
                readsA += 1
                if readsA <= 2 { return ownPeersAnswer([mona, kazuha]) }
                return try await withCheckedThrowingContinuation {
                    (continuation: CheckedContinuation<[String: Any], Error>) in
                    heldReread = continuation
                    rereadStarted.fulfill()
                }
            }
            if asked.body?["peer_id"] as? String == mona.id {
                return try await withCheckedThrowingContinuation {
                    (continuation: CheckedContinuation<[String: Any], Error>) in
                    heldOldPut = continuation
                    oldPutAsked.fulfill()
                }
            }
            return try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<[String: Any], Error>) in
                heldNewPut = continuation
                newPutAsked.fulfill()
            }
        }
        b.answer = { _ in ownPeersAnswer([mona]) }
        let model = OwnPeersModel(key: { currentKey }, client: { currentKey == "a" ? a.client : b.client })
        await model.load("a")
        XCTAssertEqual(model.loaded?.peers.map(\.id), [mona.id, kazuha.id])

        // A save from A is out; the dashboard switches to B and back to A.
        let oldSave = try XCTUnwrap(model.change(mona, to: true))
        await fulfillment(of: [oldPutAsked], timeout: 2)
        currentKey = "b"
        await model.load("b")
        currentKey = "a"
        await model.load("a")

        // A newer save now holds A's switches.
        let newSave = try XCTUnwrap(model.change(kazuha, to: true))
        await fulfillment(of: [newPutAsked], timeout: 2)
        XCTAssertEqual(model.changingID, kazuha.id)

        // The old save lands: it re-reads instead of writing its mark or freeing the new hold.
        if fails { heldOldPut?.resume(throwing: OwnPeersLostAnswer()) }
        else { heldOldPut?.resume(returning: ownPeerMarkedAnswer(mona.id, own: true)) }
        await fulfillment(of: [rereadStarted], timeout: 2)
        XCTAssertEqual(model.changingID, kazuha.id, "the old save doesn't free the newer hold")
        XCTAssertNil(model.actionError)
        heldReread?.resume(returning: ownPeersAnswer([mona, kazuha]))
        await oldSave.value
        XCTAssertEqual(model.changingID, kazuha.id)
        XCTAssertNil(model.actionError)
        XCTAssertEqual(model.loaded?.key, "a")
        XCTAssertEqual(model.loaded?.peers.map(\.own), [false, false], "the re-read's marks, not the old save's")
        XCTAssertEqual(readsA, 3, "the superseded save re-read the marks")

        // The newer save still finishes as its own.
        heldNewPut?.resume(returning: ownPeerMarkedAnswer(kazuha.id, own: true))
        await newSave.value
        XCTAssertEqual(model.loaded?.peers.map(\.own), [false, true])
        XCTAssertNil(model.changingID)
    }

    @MainActor
    func testAMarkGoesToTheHermesItsRowCameFrom() async throws {
        let mona = ownPeerRow("install:mona")
        let a = Server()
        let b = Server()
        var currentKey = "a"
        var heldPut: CheckedContinuation<[String: Any], Error>?
        let putAsked = expectation(description: "the first dashboard's client got the mark")
        a.answer = { asked in
            if asked.method == "GET" { return ownPeersAnswer([mona]) }
            return try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<[String: Any], Error>) in
                heldPut = continuation
                putAsked.fulfill()
            }
        }
        b.answer = { _ in
            XCTFail("the mark went to another dashboard's Hermes")
            return ["ok": true]
        }
        var refreshed: [String] = []
        let read = expectation(description: "the marked dashboard's room read again")
        let model = OwnPeersModel(key: { currentKey }, client: { currentKey == "a" ? a.client : b.client }, refreshPeople: {
            refreshed.append($0)
            read.fulfill()
        })
        await model.load("a")

        // Tap Save, then the dashboard switches before the save's task runs.
        let save = try XCTUnwrap(model.change(mona, to: true))
        currentKey = "b"
        await fulfillment(of: [putAsked], timeout: 2)
        heldPut?.resume(returning: ownPeerMarkedAnswer(mona.id, own: true))
        await save.value
        XCTAssertEqual(b.asked.count, 0, "the mark stayed with the Hermes its row came from")
        XCTAssertEqual(a.asked.map(\.method), ["GET", "PUT"])
        await fulfillment(of: [read], timeout: 2)
        XCTAssertEqual(refreshed, ["a"], "only a room of the dashboard whose mark changed (issue 5139)")
    }

    // MARK: - Own mark refresh (issue 4806)

    @MainActor
    func testAnOwnPeerMarkSaveRefreshesTheOpenRoomsPeople() async throws {
        let mona = ownPeerRow("install:mona")
        let server = Server()
        server.answer = { asked in
            asked.method == "GET" ? ownPeersAnswer([mona]) : ownPeerMarkedAnswer(mona.id, own: true)
        }
        var refreshes = 0
        let refreshed = expectation(description: "the open room's people read again")
        let model = OwnPeersModel(key: { "a" }, client: { server.client }, refreshPeople: { _ in
            refreshes += 1
            if refreshes == 1 { refreshed.fulfill() }
        })
        await model.load("a")
        let save = try XCTUnwrap(model.change(mona, to: true))
        await save.value
        XCTAssertEqual(model.loaded?.peers.map(\.own), [true])
        await fulfillment(of: [refreshed], timeout: 2)
        XCTAssertEqual(refreshes, 1)
    }

    @MainActor
    func testARecoveryThatFindsTheMarkSavedRefreshesTheOpenRoomsPeople() async throws {
        let mona = ownPeerRow("install:mona")
        let server = Server()
        var reads = 0
        server.answer = { asked in
            if asked.method == "GET" {
                reads += 1
                return ownPeersAnswer([RoomOwnPeer(id: mona.id, handles: mona.handles, rooms: mona.rooms, own: reads > 1)])
            }
            throw OwnPeersLostAnswer()
        }
        var refreshes = 0
        let refreshed = expectation(description: "the open room's people read again after recovery")
        let model = OwnPeersModel(key: { "a" }, client: { server.client }, refreshPeople: { _ in
            refreshes += 1
            if refreshes == 1 { refreshed.fulfill() }
        })
        await model.load("a")
        XCTAssertEqual(model.loaded?.peers.map(\.own), [false])
        let save = try XCTUnwrap(model.change(mona, to: true))
        await save.value
        XCTAssertNil(model.actionError, "the re-read shows the mark saved after all")
        XCTAssertEqual(model.loaded?.peers.map(\.own), [true])
        await fulfillment(of: [refreshed], timeout: 2)
        XCTAssertEqual(refreshes, 1)
    }
}
