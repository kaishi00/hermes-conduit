import XCTest
@testable import Conduit

/// Remove from Artifacts and Delete from Host (ArtifactRemoval.swift). An
/// extension, so no new class to plan.
@MainActor
extension GatewayRestartTests {
    private func removalItem(_ path: String, _ fields: [String: Any] = [:]) throws -> ArtifactItem {
        var row: [String: Any] = [
            "kind": "document", "source": "written", "path": path, "exists": true, "size": 10,
            "session_id": "s1", "session_title": "Trip", "message_id": 1, "timestamp": 1_760_000_000.0,
        ]
        row.merge(fields) { _, new in new }
        return try XCTUnwrap(ArtifactItem(row))
    }

    private func removalLink(_ url: String) throws -> ArtifactItem {
        try removalItem("", ["kind": "link", "source": "link", "path": NSNull(), "url": url])
    }

    /// Removing names each artifact as the host does, in every profile the
    /// list reads, and asks for nothing else: no file is named to a delete.
    func testRemovingFromArtifactsOnlyChangesTheLists() async throws {
        var asked: [(path: String, body: [String: Any])] = []
        let client = ArtifactRemovalClient { path, body, _ in
            asked.append((path, body))
            return ["ok": true, "changed": 1]
        }
        let items = [try removalItem("/w/a b.pdf"), try removalLink("https://example.com"), try removalItem("/w/a b.pdf")]
        try await client.change(.remove, items, profiles: ["default", "atlas", "default"])
        XCTAssertEqual(asked.map(\.path), ["\(ArtifactsClient.path)/removed?profile=default",
                                           "\(ArtifactsClient.path)/removed?profile=atlas"])
        XCTAssertEqual(asked[0].body["remove"] as? [String], ["/w/a b.pdf", "https://example.com"])
        XCTAssertEqual(asked[0].body.count, 1)
        try await client.change(.restore, [items[0]], profiles: ["default"])
        XCTAssertEqual(asked[2].body["restore"] as? [String], ["/w/a b.pdf"])
    }

    func testAProfileThatRefusesARemovalDoesntStopTheRest() async throws {
        var asked: [String] = []
        let client = ArtifactRemovalClient { path, _, _ in
            asked.append(path)
            if path.hasSuffix("=default") { throw DashboardTicketBridgeError.http(status: 503, detail: "busy") }
            return ["ok": true]
        }
        do {
            try await client.change(.remove, [try removalItem("/w/a")], profiles: ["default", "atlas"])
            XCTFail("the failure is told")
        } catch {}
        XCTAssertEqual(asked.count, 2)
    }

    /// The check says which files would go, in each one's own profile, and
    /// only those are deleted, by the version it gave.
    func testDeletingFromTheHostSendsOnlyWhatTheCheckAllowed() async throws {
        var asked: [(path: String, body: [String: Any], readsOnly: Bool)] = []
        let client = ArtifactRemovalClient { path, body, readsOnly in
            asked.append((path, body, readsOnly))
            if path.contains("/files/check") {
                return ["ok": true, "files": (body["ids"] as? [String] ?? []).map { id -> [String: Any] in
                    if id.hasSuffix(".env") { return ["id": id, "refused": "protected"] }
                    return id.contains("link") ? ["id": id, "path": id, "link": true, "version": "v:l"]
                        : ["id": id, "path": "/real\(id)", "size": 7, "link": false, "version": "v:\(id)"]
                }]
            }
            return ["ok": true, "results": (body["files"] as? [[String: Any]] ?? []).map {
                ["id": $0["id"] ?? "", "status": $0["id"] as? String == "/w/b" ? "changed" : "deleted"]
            }]
        }
        var other = try removalItem("/w/b")
        other.otherProfile = "atlas"
        let items = [try removalItem("/w/a"), try removalItem("/w/.env"), try removalLink("https://example.com/x"),
                     try removalItem("/w/link"), other]
        let files = try await client.check(items) { $0.otherProfile ?? "default" }
        XCTAssertEqual(files.map(\.stays), [nil, .protected, .link, nil, nil])
        XCTAssertEqual(files[0].path, "/real/w/a")
        XCTAssertEqual(files[0].size, 7)
        XCTAssertTrue(files[3].isLink)
        XCTAssertEqual(asked.map(\.readsOnly), [true, true])

        let done = await client.delete(files)
        XCTAssertEqual(done.map(\.status), [.deleted, .deleted, .changed])
        XCTAssertEqual(asked[2].path, "\(ArtifactsClient.path)/files/delete?profile=default")
        XCTAssertEqual(asked[2].body["files"] as? [[String: String]],
                       [["id": "/w/a", "version": "v:/w/a"], ["id": "/w/link", "version": "v:l"]])
        XCTAssertEqual(asked[3].path, "\(ArtifactsClient.path)/files/delete?profile=atlas")
        XCTAssertFalse(asked[3].readsOnly)
    }

    /// A delete the host refused did nothing; one with no answer may have
    /// worked, and neither is sent again.
    func testADeleteWithNoAnswerIsUnknownAndNeverSentTwice() async throws {
        let file = ArtifactRemovalClient.CheckedFile(item: try removalItem("/w/a"), profile: "default", path: "/w/a", version: "1")
        let cases: [(Error, ArtifactRemovalClient.FileStatus)] = [
            (DashboardTicketBridgeError.http(status: 403, detail: ""), .failed),
            (ArtifactRemovalClient.Failure.movedOn, .failed),
            (DashboardTicketBridgeError.signInRequired, .failed),
            (DashboardTicketBridgeError.requestFailed("not encoded"), .failed),
            (DashboardTicketBridgeError.http(status: 408, detail: ""), .unknown),
            (DashboardTicketBridgeError.http(status: 504, detail: ""), .unknown),
            (DashboardTicketBridgeError.answeredAfterSwitch, .unknown),
        ]
        for (error, status) in cases {
            var sent = 0
            let client = ArtifactRemovalClient { _, _, _ in
                sent += 1
                throw error
            }
            let done = await client.delete([file])
            XCTAssertEqual(done.map(\.status), [status], "\(error)")
            XCTAssertEqual(sent, 1)
        }
    }

    func testDeletesAreSentAPageAtATime() async throws {
        var counts: [Int] = []
        let client = ArtifactRemovalClient { _, body, _ in
            let ids = body["ids"] as? [String] ?? []
            counts.append(ids.count)
            return ["ok": true, "files": ids.map { ["id": $0, "path": $0, "version": "1"] }]
        }
        let items = try (0..<101).map { try removalItem("/w/\($0)") }
        let files = try await client.check(items) { _ in "default" }
        XCTAssertEqual(counts, [100, 1])
        XCTAssertTrue(files.allSatisfy { $0.version == "1" })
    }

    /// A removal or a delete shows at once in every store's rows, marked in
    /// a list that shows what was removed or is missing.
    func testTheListShowsARemovalBeforeItsReadAgain() throws {
        let gone = try removalItem("/w/a"), stays = try removalItem("/w/b", ["timestamp": 1_750_000_000.0])
        let page = ArtifactPage(items: [gone, stays], nextBefore: nil)
        let sources = [ArtifactSource(profile: "default", sessionIDs: []), ArtifactSource(profile: "atlas", sessionIDs: [])]
        let feed = ArtifactFeed(sources: sources, pages: [page, page])

        var now = feed
        now.noteRemoved([gone.id], showRemoved: false)
        XCTAssertEqual(now.items.map(\.path), ["/w/b"])
        now = feed
        now.noteRemoved([gone.id], showRemoved: true)
        XCTAssertEqual(now.items.map(\.isRemoved), [true, false])
        now = feed
        now.noteDeleted([gone.id], showMissing: true)
        XCTAssertEqual(now.items.map(\.exists), [false, true])
        now = feed
        now.noteDeleted([gone.id], showMissing: false)
        XCTAssertEqual(now.items.map(\.path), ["/w/b"])
    }

    /// Taking out the rows of a store that still pages leaves the other
    /// stores' rows listed, and paging goes on from where it was.
    func testARemovalFromAStoreStillPagingHidesNoOtherRows() throws {
        func row(_ path: String, _ second: Double) throws -> ArtifactItem {
            try removalItem(path, ["timestamp": 1_760_000_000.0 + second])
        }
        let sources = [ArtifactSource(profile: "default", sessionIDs: []), ArtifactSource(profile: "atlas", sessionIDs: [])]
        let paging = [try row("/w/new", 9), try row("/w/old", 5)]
        let whole = [try row("/x/a", 8), try row("/x/b", 6), try row("/x/c", 1)]
        let feed = ArtifactFeed(sources: sources, pages: [ArtifactPage(items: paging, nextBefore: 40),
                                                         ArtifactPage(items: whole, nextBefore: nil)])
        XCTAssertEqual(feed.items.map(\.path), ["/w/new", "/x/a", "/x/b", "/w/old"])
        for gone in [["/w/old"], ["/w/new", "/w/old"]] {
            var now = feed
            now.noteRemoved(Set(gone), showRemoved: false)
            XCTAssertEqual(now.items.map(\.path), feed.items.map(\.path).filter { !gone.contains($0 ?? "") })
            var deleted = feed
            deleted.noteDeleted(Set(gone), showMissing: false)
            XCTAssertEqual(deleted.items, now.items)
            let cursor = try XCTUnwrap(now.nextCursor)
            XCTAssertEqual(cursor, feed.nextCursor)
            now.append(ArtifactPage(items: [try row("/w/older", 0)], nextBefore: nil), at: cursor)
            XCTAssertEqual(now.items.suffix(2).map(\.path), ["/x/c", "/w/older"])
        }
    }

    /// What the list opens on next time loses a removed row too, and a list
    /// showing what was removed is never what it opens on.
    func testARemovedArtifactLeavesTheKeptList() async throws {
        var saved: [String: [String: Any]] = [:]
        let answers = KeptAnswers(kept: { saved[$0] }, keep: { route, _, read in
            let answer = try await read()
            saved[route] = answer
            return answer
        })
        let rows: [[String: Any]] = ["/w/a", "/w/b"].map {
            ["kind": "file", "source": "written", "path": $0, "session_id": "s1", "message_id": 1, "timestamp": 1_760_000_000.0]
        }
        var asked: [String] = []
        let client = ArtifactsClient { path in
            asked.append(path)
            return ["ok": true, "items": rows, "next_before": NSNull()]
        }
        let source = ArtifactSource(profile: "default", sessionIDs: [])
        _ = try await client.page(source, showMissing: false, showRemoved: true, keptIn: answers)
        XCTAssertTrue(asked[0].contains("&removed=show"))
        XCTAssertTrue(saved.isEmpty)
        _ = try await client.page(source, showMissing: false, keptIn: answers)
        XCTAssertFalse(asked[1].contains("removed"))

        await ArtifactsClient.dropKept(["/w/a"], from: source, in: answers)
        let kept = ArtifactsClient.keptPage(source, filter: .all, query: "", showMissing: false, in: answers)
        XCTAssertEqual(kept?.items.map(\.path), ["/w/b"])
        let key = ArtifactsListKey(dashboard: nil, profile: "default", filter: .all, query: "")
        var showing = key
        showing.showRemoved = true
        XCTAssertNotEqual(key, showing, "the toggle reads the list again")
    }

    /// The warning before a delete finds a pin whichever chat it was saved
    /// from, in any profile read, and stays quiet for one with a copy.
    func testTheDeleteWarnsOfASavedFileWithoutACopyFromAnotherChat() throws {
        let here = try removalItem("/w/a", ["session_id": "s2"])
        let pin = try removalItem("/w/a", ["session_id": "s1"])
        var kept = pin
        kept.keptPath = "/kept/a"
        XCTAssertTrue(ArtifactPinsClient.savedWithoutCopy(here, in: [kept, pin]))
        XCTAssertFalse(ArtifactPinsClient.savedWithoutCopy(here, in: [kept]))
        XCTAssertFalse(ArtifactPinsClient.savedWithoutCopy(try removalItem("/w/b"), in: [pin]))
        XCTAssertEqual(kept.openPath, "/w/a")
        XCTAssertEqual(kept.goneFromHost.openPath, "/kept/a", "the copy opens once the original is gone")
    }

    func testARowSaysWhetherItWasRemovedAndKeepsTheHostsAddress() throws {
        XCTAssertTrue(try removalItem("/w/a", ["removed": true]).isRemoved)
        XCTAssertFalse(try removalItem("/w/a").isRemoved)
        XCTAssertEqual(try removalLink("https://example.com").hostID, "https://example.com")
        XCTAssertEqual(try removalItem("/w/a").hostID, "/w/a")
    }
}
