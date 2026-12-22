import XCTest
@testable import Conduit

/// The project pinboard's client (FEATURE_MAP "Project pinboard").
final class ProjectPinsTests: XCTestCase {
    @MainActor
    func testNewestReadOwnsRowsAndErrorsWithoutStoppingUploads() async {
        let activity = ProjectPinActivity()
        let batch = activity.lifetime
        let poll = activity.beginRead()
        let afterWrite = activity.beginRead()
        XCTAssertTrue(activity.accepts(afterWrite))
        XCTAssertFalse(activity.accepts(poll))
        XCTAssertEqual(batch, activity.lifetime)
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return activity.accepts(afterWrite)
        }
        let accepted = await cancelled.value
        XCTAssertFalse(accepted)
    }

    /// The page keeps a file's message, so a List rebuild doesn't lose it, and
    /// a slow pick that fails late says nothing over a newer one.
    @MainActor
    func testAFileMessageBelongsToTheNewestPick() {
        let activity = ProjectPinActivity()
        let first = activity.beginFile()
        activity.fileFailed("Too large", attempt: first)
        XCTAssertEqual(activity.fileFailure, "Too large")
        let second = activity.beginFile()
        XCTAssertNil(activity.fileFailure)
        activity.fileFailed("Too large", attempt: first)
        XCTAssertNil(activity.fileFailure)
        activity.fileFailed("Couldn't open", attempt: second)
        XCTAssertEqual(activity.fileFailure, "Couldn't open")
    }

    @MainActor
    func testLeavingOrReconnectingStopsQueuedPinsButAllowsFreshRead() async {
        let activity = ProjectPinActivity()
        let board = ProjectPinActivity.Board(dashboard: UUID(), folder: "/game", profile: "work")
        let batch = activity.lifetime
        let pending = activity.beginRead()
        XCTAssertTrue(activity.canContinue(batch, board: board, dashboard: board.dashboard, connected: true))
        XCTAssertFalse(activity.canContinue(batch, board: board, dashboard: UUID(), connected: true))
        XCTAssertFalse(activity.canContinue(batch, board: board, dashboard: board.dashboard, connected: false))
        activity.invalidate()
        XCTAssertFalse(activity.accepts(pending))
        let reconnected = activity.beginRead()
        XCTAssertFalse(activity.canContinue(batch, board: board, dashboard: board.dashboard, connected: true))
        XCTAssertTrue(activity.canContinue(activity.lifetime, board: board, dashboard: board.dashboard, connected: true))
        let afterLateWrite = activity.beginRead()
        XCTAssertFalse(activity.accepts(reconnected))
        XCTAssertTrue(activity.accepts(afterLateWrite))
    }

    @MainActor
    func testLateWriteRetiresQueueRefreshesReplacementAndKeepsErrorThroughOverlappingReads() async {
        let activity = ProjectPinActivity()
        let board = ProjectPinActivity.Board(dashboard: UUID(), folder: "/game", profile: "work")
        let lifetime = activity.lifetime
        var writes = 0
        var refreshes = 0
        var results: [String] = []
        let client = ProjectPinsClient { _, _, _ in
            ["ok": true, "items": [["id": "new", "title": "Current", "kind": "note"]]]
        }
        let slow = ProjectPinsClient { _, _, _ in
            // Hold this response until the post-write read has published.
            for _ in 0..<2 {
                guard activity.canContinue(lifetime, board: board, dashboard: board.dashboard, connected: true) else { break }
                _ = await activity.write(board, step: {
                    writes += 1
                    activity.invalidate()
                    throw ProjectPinsClient.Failure.malformed
                }, refresh: { refreshes += 1 })
            }
            await activity.read(board, client: client) { rows, error in
                results.append(rows?.first?.title ?? "missing")
                XCTAssertNotNil(error)
            }
            return ["ok": true, "items": []]
        }
        await activity.read(board, client: slow) { _, _ in results.append("stale") }
        XCTAssertEqual(results, ["Current"])
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(refreshes, 1)
        await activity.read(board, client: client) { _, error in XCTAssertNil(error) }
    }

    @MainActor
    func testUploadQueueSurvivesRereadsButNotReconnectDuringSuccessfulFirstWrite() async {
        let activity = ProjectPinActivity()
        let files = [URL(fileURLWithPath: "/one"), URL(fileURLWithPath: "/two")]
        let board = ProjectPinActivity.Board(dashboard: UUID(), folder: "/game", profile: "work")
        var sent: [URL] = []
        var refreshes = 0
        await activity.upload(files, lifetime: activity.lifetime) { file in
            sent.append(file)
            _ = activity.beginRead() // A newly mounted List asks for the same board.
            return true
        }
        XCTAssertEqual(sent, files)
        sent.removeAll()
        await activity.upload(files, lifetime: activity.lifetime) { file in
            let error = await activity.write(board, step: {
                sent.append(file)
                activity.invalidate()
                _ = activity.beginRead() // Reconnect reads before the HTTP success.
            }, refresh: { refreshes += 1 })
            return error == nil
        }
        XCTAssertEqual(sent, [files[0]])
        XCTAssertEqual(refreshes, 1)

        let cancelled = await activity.write(board, step: { throw CancellationError() }, refresh: { refreshes += 1 })
        XCTAssertNotNil(cancelled) // Do not treat a vetoed upload as success.
        XCTAssertEqual(refreshes, 1)
        let client = ProjectPinsClient { _, _, _ in ["ok": true, "items": []] }
        await activity.read(board, client: client) { _, error in XCTAssertNil(error) }
    }

    func testTheBoardIsReadDroppingRowsItCannotUse() throws {
        let pins = try ProjectPinsClient.parse([
            "ok": true,
            "items": [
                ["id": "a1b2c3", "kind": "note", "title": "This week", "text": "Shadows\nonly",
                 "path": "/src/game/.conduit/pinned/notes/a1b2c3.md", "updated_at": 3.5],
                ["id": "d4e5f6", "kind": "link", "title": "Spec", "url": "https://example.com/spec", "line": "the spec"],
                ["id": "zz", "kind": "nope"],
            ],
        ])
        XCTAssertEqual(pins.map(\.kind), [.note, .link])
        XCTAssertEqual(pins[0].updatedAt, 3.5)
        XCTAssertEqual(pins[0].subtitle, "Shadows only")
        XCTAssertEqual(pins[1].subtitle, "the spec")
        XCTAssertThrowsError(try ProjectPinsClient.parse(["ok": false]))
    }

    func testTheBoardIsAskedForByFolderAndProfile() {
        XCTAssertEqual(ProjectPinsClient.listPath(folder: "/src/my game", profile: "work"),
                       "/api/plugins/conduit_push/project-pins?folder=%2Fsrc%2Fmy%20game&profile=work")
        XCTAssertEqual(ProjectPinsClient.actionPath("add", profile: "work"),
                       "/api/plugins/conduit_push/project-pins/add?profile=work")
    }

    func testANoteNeedsTextAndALinkAWebAddress() {
        let note = ProjectPinsClient.fields(kind: .note, title: " Rules ", text: " keep it ", line: "")
        XCTAssertEqual(note?["title"] as? String, "Rules")
        XCTAssertEqual(note?["text"] as? String, "keep it")
        XCTAssertNil(ProjectPinsClient.fields(kind: .note, title: "x", text: "  ", line: ""))
        XCTAssertEqual(ProjectPinsClient.fields(kind: .link, title: "", text: "https://example.com/a", line: " why ")?["line"] as? String, "why")
        XCTAssertNil(ProjectPinsClient.fields(kind: .link, title: "", text: "javascript:alert(1)", line: ""))
        // Issue 4970: an address at the 2,048-character cap is taken; one past it isn't.
        let base = "https://example.com/"
        XCTAssertEqual(ProjectPinsClient.maxURL, 2048, "the editor says up to 2,048 characters")
        let atCap = base + String(repeating: "a", count: ProjectPinsClient.maxURL - base.count)
        XCTAssertEqual(ProjectPinsClient.fields(kind: .link, title: "", text: atCap, line: "")?["url"] as? String, atCap)
        XCTAssertNil(ProjectPinsClient.fields(kind: .link, title: "", text: atCap + "a", line: ""))
    }

    func testOnlyAProjectWithAFolderOfItsOwnHasABoard() {
        var project = ProjectSummary(id: "p_1", title: "Game", primaryPath: "/src/game", icon: nil, colorHex: nil,
                                     isHome: false, sessionCount: 0, previewSessions: [])
        XCTAssertEqual(ProjectPinsClient.folder(of: project), "/src/game")
        project.primaryPath = "  "
        XCTAssertNil(ProjectPinsClient.folder(of: project))
        project.primaryPath = "/Users/me"
        project.isHome = true
        XCTAssertNil(ProjectPinsClient.folder(of: project))
    }

    func testAPhotoIsNamedForWhenItWasTaken() {
        let date = Date(timeIntervalSince1970: 0)
        XCTAssertTrue(V2ProjectPins.photoName("jpg", now: date).hasPrefix("Photo "))
        XCTAssertTrue(V2ProjectPins.photoName("heic", now: date).hasSuffix(".heic"))
    }
}
