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
        _ = await client.change(.remove, items, profiles: ["default", "atlas", "default"])
        XCTAssertEqual(asked.map(\.path), ["\(ArtifactsClient.path)/removed?profile=default",
                                           "\(ArtifactsClient.path)/removed?profile=atlas"])
        XCTAssertEqual(asked[0].body["remove"] as? [String], ["/w/a b.pdf", "https://example.com"])
        XCTAssertEqual(asked[0].body.count, 1)
        let change = await client.change(.restore, [items[0]], profiles: ["default"])
        XCTAssertNil(change.failure)
        XCTAssertEqual(asked[2].body["restore"] as? [String], ["/w/a b.pdf"])
    }

    func testAProfileThatRefusesARemovalDoesntStopTheRest() async throws {
        var asked: [String] = []
        let client = ArtifactRemovalClient { path, _, _ in
            asked.append(path)
            if path.hasSuffix("=default") { throw DashboardTicketBridgeError.http(status: 503, detail: "busy") }
            return ["ok": true]
        }
        let change = await client.change(.remove, [try removalItem("/w/a")], profiles: ["default", "atlas"])
        XCTAssertNotNil(change.failure, "the failure is told")
        XCTAssertEqual(change.taken, [.init(profile: "atlas", ids: ["/w/a"])], "with who took it, which is what Undo puts back")
        XCTAssertEqual(change.rest, [.init(profile: "default", ids: ["/w/a"])])
        XCTAssertEqual(asked.count, 2)
    }

    /// An Undo goes to the profiles that took the removal, each with what an
    /// earlier removal had taken out there, so that stays out.
    func testAnUndoPutsBackOnlyWhatItsRemovalTookOut() async throws {
        var asked: [(path: String, body: [String: Any])] = []
        let client = ArtifactRemovalClient { path, body, _ in
            asked.append((path, body))
            return path.hasSuffix("=atlas") ? ["ok": true, "changed": 0, "was": ["/w/a": 100.5]] : ["ok": true, "changed": 1]
        }
        let taken = await client.change(.remove, [try removalItem("/w/a")], profiles: ["default", "atlas"]).taken
        XCTAssertTrue(asked.allSatisfy { $0.body.count == 1 })
        asked = []
        let undone = await client.undo(taken)
        XCTAssertNil(undone.failure)
        XCTAssertEqual(asked.map(\.body.count), [1, 2])
        XCTAssertEqual(asked.map { $0.body["restore"] as? [String] }, [["/w/a"], ["/w/a"]])
        XCTAssertEqual(asked[1].body["was"] as? [String: Double], ["/w/a": 100.5])
        XCTAssertEqual(undone.taken, taken, "what the kept lists follow")
    }

    /// An Undo that failed can be asked again, for what failed alone, and
    /// still as its removal found it.
    func testAnUndoThatFailedAsksAgainForTheRest() async throws {
        var asked: [String: [String: Any]] = [:]
        var busy = true
        let client = ArtifactRemovalClient { path, body, _ in
            asked[path] = body
            if busy, path.hasSuffix("=atlas") { throw URLError(.timedOut) }
            return ["ok": true, "changed": 1]
        }
        let taken: [ArtifactRemovalClient.Taken] = [.init(profile: "default", ids: ["/w/a"]),
                                                    .init(profile: "atlas", ids: ["/w/a"], was: ["/w/a": 100])]
        let first = await client.undo(taken)
        XCTAssertEqual(first.taken, [taken[0]])
        XCTAssertEqual(first.rest, [taken[1]])
        asked = [:]
        busy = false
        let second = await client.undo(first.rest)
        XCTAssertTrue(second.rest.isEmpty)
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(asked.first?.value["was"] as? [String: Double], ["/w/a": 100])
    }

    /// A dashboard that took a removal as another opened counts as having
    /// taken it, and the rest isn't sent to the one on screen.
    func testARemovalAnsweredAfterASwitchCountsForItsDashboard() async throws {
        var switched = false
        let client = ArtifactRemovalClient { _, _, _ in
            if switched { throw ArtifactRemovalClient.Failure.movedOn }
            switched = true
            throw DashboardTicketBridgeError.answeredAfterSwitch
        }
        let change = await client.change(.remove, [try removalItem("/w/a")], profiles: ["default", "atlas"])
        XCTAssertEqual(change.taken.map(\.profile), ["default"])
        XCTAssertEqual(change.rest.map(\.profile), ["atlas"])
    }

    /// Each profile's kept lists are changed once, for all its batches.
    func testAProfilesBatchesChangeItsListsTogether() {
        let taken: [ArtifactRemovalClient.Taken] = [.init(profile: "default", ids: ["/a"], was: ["/a": 1]), .init(profile: "atlas", ids: ["/a"]),
                                                    .init(profile: "default", ids: ["/b"], was: ["/b": 2])]
        XCTAssertEqual(ArtifactRemovalClient.byProfile(taken), [.init(profile: "default", ids: ["/a", "/b"], was: ["/a": 1, "/b": 2]),
                                                                .init(profile: "atlas", ids: ["/a"])])
    }

    /// Only what the host says is gone counts, in the profile it's asked in.
    func testAPathIsGoneElsewhereOnlyWhenItsHostSaysSo() async throws {
        var asked: [(path: String, body: [String: Any], readsOnly: Bool)] = []
        let client = ArtifactRemovalClient { path, body, readsOnly in
            asked.append((path, body, readsOnly))
            return ["ok": true, "files": [["id": "/w/a", "refused": "gone"], ["id": "/w/b", "path": "/w/b", "version": "1"],
                                          ["id": "/w/c", "refused": "no_access"]]]
        }
        let gone = await client.gone(["/w/a", "/w/b", "/w/c", "/w/d"], profile: "atlas")
        XCTAssertEqual(gone, ["/w/a"])
        XCTAssertEqual(asked.map(\.readsOnly), [true])
        XCTAssertTrue(asked[0].path.contains("/files/check?profile=atlas"))
        // A page of paths that isn't answered leaves what the others said.
        var pages = 0
        let failing = ArtifactRemovalClient { _, body, _ in
            pages += 1
            if pages == 2 { throw URLError(.timedOut) }
            if pages == 3 { return ["files": [["id": "/w/200", "refused": "gone"]]] }
            return ["ok": true, "files": (body["ids"] as? [String] ?? []).map { ["id": $0, "refused": "gone"] }]
        }
        let paths = (0...200).map { "/w/\($0)" }
        let some = await failing.gone(paths, profile: "atlas")
        XCTAssertEqual(some, Set(paths.prefix(ArtifactRemovalClient.filesAtOnce)))
        XCTAssertEqual(pages, 3)
    }

    /// Another profile's host is asked only about paths its own lists have.
    func testAnotherProfilesListsSayWhichPathsToAskAbout() {
        let answer: [String: Any] = ["items": [["path": "/w/a"], ["url": "https://e.com"]], "pins": [["path": "/w/b"]]]
        let ids: Set<String> = ["/w/a", "/w/b", "/w/c"]
        XCTAssertEqual(ArtifactsClient.kept(ids, in: answer, for: "\(ArtifactsClient.path)?limit=60"), ["/w/a"])
        XCTAssertEqual(ArtifactsClient.kept(ids, in: answer, for: ArtifactPinsClient.listPath(profile: "atlas")), ["/w/b"])
        XCTAssertEqual(ArtifactsClient.kept(ids, in: answer, for: "/api/else"), [])
    }

    /// After a delete the sheet names all that stayed: what didn't go, and
    /// what the check had kept back, also when everything sent went.
    func testWhatTheCheckKeptBackIsNamedAfterADelete() throws {
        let sent = ArtifactRemovalClient.CheckedFile(item: try removalItem("/w/a"), profile: "default", path: "/w/a", version: "1")
        let kept = ArtifactRemovalClient.CheckedFile(item: try removalItem("/w/.env"), profile: "default", stays: .protected)
        func left(_ status: ArtifactRemovalClient.FileStatus) -> [ArtifactRemovalClient.Outcome] {
            ArtifactRemovalClient.left([.init(file: sent, status: status)], of: [sent, kept])
        }
        XCTAssertEqual(left(.deleted).map(\.status), [.protected])
        XCTAssertFalse(ArtifactRemovalClient.isUnconfirmed(left(.deleted)), "the host said it went")
        XCTAssertEqual(left(.unknown).map(\.status), [.unknown, .protected])
        XCTAssertTrue(ArtifactRemovalClient.isUnconfirmed(left(.unknown)))
        XCTAssertFalse(ArtifactRemovalClient.isUnconfirmed(left(.changed)))
        XCTAssertTrue(ArtifactRemovalClient.left([.init(file: sent, status: .gone)], of: [sent]).isEmpty)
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
            (ArtifactRemovalClient.Failure.unanswered, .unknown),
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

        _ = try await client.page(source, showMissing: true, keptIn: answers)
        func change(_ change: ArtifactsClient.KeptChange) {
            for (route, answer) in saved {
                saved[route] = ArtifactsClient.answer(answer, keptFor: route, after: change) ?? answer
            }
        }
        func kept() -> [String?]? {
            ArtifactsClient.keptPage(source, filter: .all, query: "", showMissing: false, in: answers)?.items.map(\.path)
        }
        change(.removed(["/w/a", "/w/b"]))
        XCTAssertEqual(kept(), [])
        // Put back where it was, but for one that was out before and hasn't
        // come up since.
        change(.restored(["/w/a", "/w/b"], was: ["/w/a": 1_760_000_000, "/w/b": 1_759_999_999]))
        XCTAssertEqual(kept(), ["/w/b"])
        change(.restored(["/w/a"], was: [:]))
        XCTAssertEqual(kept(), ["/w/a", "/w/b"])
        change(.removed(["/w/a"]))
        XCTAssertEqual(kept(), ["/w/b"])
        // A deleted file stays in the list that shows missing ones, as one.
        change(.deleted(["/w/b"]))
        let missing = ArtifactsClient.keptPage(source, filter: .all, query: "", showMissing: true, in: answers)
        XCTAssertEqual(missing?.items.map(\.path), ["/w/b"])
        XCTAssertEqual(missing?.items.map(\.exists), [false])
        XCTAssertEqual(ArtifactsClient.keptPage(source, filter: .all, query: "", showMissing: false, in: answers)?.items, [])
        let key = ArtifactsListKey(dashboard: nil, profile: "default", filter: .all, query: "")
        var showing = key
        showing.showRemoved = true
        XCTAssertNotEqual(key, showing, "the toggle reads the list again")
    }

    /// Every list of the profile's kept answers changes, a chat's own too,
    /// and no other answer: another profile's, another dashboard's, or one
    /// that isn't a list of artifacts.
    func testARemovalLeavesEveryListItsProfileKeeps() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let mac = UUID(), other = UUID()
        let rows: [String: Any] = ["ok": true, "items": [["path": "/w/a", "session_id": "s1"], ["path": "/w/b", "session_id": "s1"]]]
        func route(_ profile: String, _ sessionIDs: [String], showMissing: Bool) throws -> String {
            try XCTUnwrap(ArtifactsClient.keptRoute(ArtifactSource(profile: profile, sessionIDs: sessionIDs),
                                                    filter: .all, query: "", showMissing: showMissing))
        }
        let chat = try route("default", ["s1"], showMissing: false), whole = try route("default", [], showMissing: true)
        for restarted in [false, true] {
            var store = OfflineChatCacheStore(directory: directory)
            for route in [chat, whole, "/api/else"] {
                store.recordAnswer(rows, route: route, dashboardID: mac, profile: "default")
            }
            store.recordAnswer(rows, route: chat, dashboardID: mac, profile: "atlas")
            store.recordAnswer(rows, route: chat, dashboardID: other, profile: "default")
            // From memory, and from the files alone after a relaunch.
            if restarted { store = OfflineChatCacheStore(directory: directory) }
            await store.changeAnswers(dashboardID: mac, profile: "default") { route, answer in
                ArtifactsClient.answer(answer, keptFor: route, after: .deleted(["/w/a"]))
            }
            for reader in [store, OfflineChatCacheStore(directory: directory)] {
                func kept(_ route: String, _ dashboard: UUID, _ profile: String) -> [[String: Any]] {
                    reader.keptAnswer(route, dashboardID: dashboard, profile: profile)?["items"] as? [[String: Any]] ?? []
                }
                XCTAssertEqual(kept(chat, mac, "default").map { $0["exists"] as? Bool }, [false, nil])
                XCTAssertEqual(kept(whole, mac, "default").map { $0["exists"] as? Bool }, [false, nil])
                XCTAssertEqual(kept("/api/else", mac, "default").count, 2)
                XCTAssertEqual(kept(chat, mac, "atlas").count, 2)
                XCTAssertEqual(kept(chat, other, "default").count, 2)
            }
        }
    }

    /// Saved opens its copy once the original is deleted, from its kept
    /// answer too; a removal leaves it alone.
    func testSavedsKeptAnswerFollowsADeleteOnly() throws {
        let route = ArtifactPinsClient.listPath(profile: "default")
        let pins: [String: Any] = ["ok": true, "pins": [[
            "kind": "file", "source": "written", "path": "/w/a", "kept_path": "/kept/a", "session_id": "s1", "message_id": 1,
            "timestamp": 1_760_000_000.0,
        ]]]
        XCTAssertNil(ArtifactsClient.answer(pins, keptFor: route, after: .removed(["/w/a"])))
        XCTAssertNil(ArtifactsClient.answer(pins, keptFor: route, after: .deleted(["/w/b"])))
        let changed = try XCTUnwrap(ArtifactsClient.answer(pins, keptFor: route, after: .deleted(["/w/a"])))
        XCTAssertEqual(try ArtifactPinsClient.parse(pins).map(\.openPath), ["/w/a"])
        XCTAssertEqual(try ArtifactPinsClient.parse(changed).map(\.openPath), ["/kept/a"])
    }

    /// An answer asked before a change says what it changed: it's changed
    /// too, for that dashboard and profile alone.
    func testAnAnswerAskedBeforeAChangeIsKeptWithIt() {
        let mac = UUID(), other = UUID()
        var changes = KeptAnswerChanges()
        func add(_ turn: Int, _ dashboard: UUID, _ profile: String, _ step: Int) {
            changes.add(turn: turn, dashboardID: dashboard, profile: profile) { route, answer in
                route == "/a" ? ["n": (answer["n"] as? Int ?? 0) * 10 + step] : nil
            }
        }
        add(2, mac, "default", 1)
        add(4, other, "default", 2)
        add(5, mac, "atlas", 3)
        add(6, mac, "default", 4)
        func answer(_ route: String, asked: Int) -> Int? {
            changes.answer(["n": 7], for: route, dashboardID: mac, profile: "default", asked: asked)?["n"] as? Int
        }
        XCTAssertEqual(answer("/a", asked: 1), 714, "in the order they were made")
        XCTAssertEqual(answer("/a", asked: 3), 74)
        XCTAssertEqual(answer("/a", asked: 7), 7)
        XCTAssertEqual(answer("/b", asked: 1), 7)
        for turn in 10..<(10 + KeptAnswerChanges.remembered) { add(turn, other, "default", 0) }
        XCTAssertNil(answer("/a", asked: 3), "what changed since isn't known any more")
        XCTAssertEqual(answer("/a", asked: 7), 7)
    }

    /// A changed answer stays as old as it was, and pushes no newer chat's
    /// out of a full space.
    func testChangingAnOldKeptListKeepsTheNewerOnes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let mac = UUID(), store = OfflineChatCacheStore(directory: directory)
        func route(_ index: Int) throws -> String {
            try XCTUnwrap(ArtifactsClient.keptRoute(ArtifactSource(profile: "default", sessionIDs: ["s\(index)"]),
                                                    filter: .all, query: "", showMissing: true))
        }
        // Nine answers that just fit, none near its own limit; the mark on
        // the first goes over what they may take together.
        let count = 9
        for index in 0..<count {
            func answer(_ padding: Int) -> [String: Any] {
                ["ok": true, "items": [["path": "/w/a", "note": String(repeating: "x", count: padding)]]]
            }
            let whole = try JSONSerialization.data(withJSONObject: ["route": try route(index), "answer": answer(0)]).count
            store.recordAnswer(answer(OfflineChatCacheStore.maxLastOpenedAnswerBytes / count - whole), route: try route(index),
                               dashboardID: mac, profile: "default")
            let url = store.keptAnswerFileURL(try route(index), dashboardID: mac, profile: "default")
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: Double(index - 100))],
                                                  ofItemAtPath: url.path)
        }
        await store.changeAnswers(dashboardID: mac, profile: "default") { asked, answer in
            asked.contains("s0") ? ArtifactsClient.answer(answer, keptFor: asked, after: .removed(["/w/a"])) : nil
        }
        let reader = OfflineChatCacheStore(directory: directory)
        for index in 0..<count {
            XCTAssertNotNil(reader.keptAnswer(try route(index), dashboardID: mac, profile: "default"), "chat \(index)")
        }
    }

    /// Deleting a file asks Hermes again when another of this dashboard's
    /// profiles lists the same path, since it may be another machine's.
    func testAPathAnotherProfileListsIsAskedAgain() throws {
        let shared = try removalItem("/w/a"), own = try removalItem("/w/b")
        let far = UUID()
        let feed = ArtifactFeed(
            sources: [ArtifactSource(profile: "default", sessionIDs: []), ArtifactSource(profile: "atlas", sessionIDs: []),
                      ArtifactSource(profile: "ganyu", sessionIDs: [], dashboardID: far)],
            pages: [ArtifactPage(items: [shared, own], nextBefore: nil), ArtifactPage(items: [shared], nextBefore: nil),
                    ArtifactPage(items: [own], nextBefore: nil)]
        )
        XCTAssertTrue(feed.lists(shared.id, outside: "default"))
        XCTAssertTrue(feed.lists(shared.id, outside: "atlas"))
        XCTAssertFalse(feed.lists(own.id, outside: "default"), "another dashboard's own file")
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
