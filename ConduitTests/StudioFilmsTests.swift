//
//  StudioFilmsTests.swift
//  Conduit
//
//  Conduit Studio on the phone (StudioFilmsClient): the film routes, the
//  film's copy as the host answers it, and what the phone sends into the
//  film's inbox, over a request stub that records what it was asked.
//

import AVFoundation
import Combine
import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import Conduit

@MainActor
private final class StudioStub {
    var answers: [String: Result<[String: Any], Error>] = [:]
    private(set) var requests: [(path: String, method: String, body: [String: Any]?)] = []
    private(set) var downloads: [(path: String, filename: String, maxBytes: Int)] = []

    func client() -> StudioFilmsClient {
        StudioFilmsClient(
            request: { [unowned self] path, method, body in
                self.requests.append((path, method, body))
                guard let answer = self.answers["\(method) \(path)"] else {
                    throw DashboardTicketBridgeError.http(status: 404, detail: "Not found")
                }
                return try answer.get()
            },
            download: { [unowned self] path, filename, maxBytes in
                self.downloads.append((path, filename, maxBytes))
                return URL(fileURLWithPath: "/tmp/\(filename)")
            }
        )
    }
}

@MainActor
private final class SlowDownload {
    var started = 0
    var stopped = false

    func client() -> StudioFilmsClient {
        StudioFilmsClient(
            request: { _, _, _ in [:] },
            download: { [unowned self] _, _, _ in
                self.started += 1
                do {
                    try await Task.sleep(nanoseconds: 60_000_000_000)
                } catch {
                    self.stopped = true
                    throw error
                }
                return URL(fileURLWithPath: "/tmp/never")
            }
        )
    }
}

/// A download that finishes when told to, whether or not anyone still waits.
@MainActor
private final class LateDownload {
    var started = false
    var finish = false
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("late-\(UUID().uuidString).mp4")

    func client() -> StudioFilmsClient {
        StudioFilmsClient(
            request: { _, _, _ in [:] },
            download: { [unowned self] _, _, _ in
                self.started = true
                while !self.finish { await Task.yield() }
                try Data("x".utf8).write(to: self.file)
                return self.file
            }
        )
    }
}

/// What the last upload sent.
@MainActor
private final class SentUpload {
    var path: String?
    var file: URL?
}

/// An upload held until the test lets it go.
@MainActor
private final class HeldUpload {
    var started = false
    var release = false
    var sent: [URL] = []

    func client() -> StudioFilmsClient {
        StudioFilmsClient(
            request: { _, _, _ in ["ok": true, "film": filmRecord()] },
            download: { _, filename, _ in URL(fileURLWithPath: "/tmp/\(filename)") },
            upload: { [self] _, file in
                started = true
                sent.append(file)
                while !release { await Task.yield() }
                return ["ok": true]
            }
        )
    }
}

/// A host whose first film read answers only when told to, after any later one.
@MainActor
private final class HeldFilmRead {
    var calls = 0
    var release = false

    func client() -> StudioFilmsClient {
        StudioFilmsClient(
            request: { [unowned self] _, _, _ in
                self.calls += 1
                if self.calls == 1 {
                    while !self.release { await Task.yield() }
                    return ["ok": true, "film": filmRecord(online: false)]
                }
                return ["ok": true, "film": filmRecord(online: true)]
            },
            download: { _, filename, _ in URL(fileURLWithPath: "/tmp/\(filename)") }
        )
    }
}

/// A host whose first list read answers only when the test lets it, with the list as it was before a film came.
@MainActor
private final class HeldListRead {
    var calls = 0
    var release = false

    func client() -> StudioFilmsClient {
        StudioFilmsClient(
            request: { [unowned self] _, _, _ in
                self.calls += 1
                if self.calls == 1 {
                    while !self.release { await Task.yield() }
                    return ["ok": true, "films": [["id": "a1b2c3d4e5", "title": "Duel"]]]
                }
                return ["ok": true, "films": [["id": "a1b2c3d4e5", "title": "Duel"], ["id": "f6e5d4c3b2", "title": "Made here"]]]
            },
            download: { _, filename, _ in URL(fileURLWithPath: "/tmp/\(filename)") }
        )
    }
}

/// A host that answers a withdraw only when the test lets it.
@MainActor
private final class SlowWithdraw {
    var deletes = 0
    var release = false

    func client() -> StudioFilmsClient {
        StudioFilmsClient(
            request: { [unowned self] _, method, _ in
                guard method == "DELETE" else { return ["ok": true, "film": filmRecord()] }
                self.deletes += 1
                while !self.release { await Task.yield() }
                return ["ok": true, "withdrawn": true]
            },
            download: { _, filename, _ in URL(fileURLWithPath: "/tmp/\(filename)") }
        )
    }
}

private let base = "/api/plugins/conduit_push/studio/films"

private func filmRecord(online: Bool = false) -> [String: Any] {
    let working: [String: Any] = ["key": "w3f", "file": "cuts/working-3f.mp4", "frames": 240, "fps": 24]
    let approved: [String: Any] = ["key": "w2a", "file": "cuts/approved-2a.mp4", "frames": 200, "fps": 24]
    let changes: [[String: Any]] = [
        ["id": "c2", "kind": "change", "text": "Hold longer", "status": "draft", "created": 20,
         "seenIn": "Working Cut", "cutFrames": [48, 48], "fps": 24],
        ["id": "c1", "kind": "change", "text": "Warmer light", "status": "draft", "created": 10],
        ["id": "c0", "kind": "change", "text": "Sent already", "status": "sent", "created": 5],
    ]
    let shelf: [[String: Any]] = [
        ["id": "s1", "title": "Poster", "kind": "png", "file": "shelf/poster.png", "by": "Nahida",
         "version": 2, "approved": false, "created": 30, "note": "Dusk"],
        ["id": "s2", "title": "Old take", "kind": "mp4", "file": "shelf/old.mp4", "by": "Nahida",
         "version": 1, "approved": false, "declined": true, "created": 40],
    ]
    let cuts: [String: Any] = ["working": working, "approved": approved]
    let needs: [[String: Any]] = [
        ["id": "n2", "slot": "poster", "prompt": "A neon vending machine at dusk", "kind": "image", "shape": "16:9",
         "by": "nahida", "tool": "Midjourney", "created": 20],
        ["id": "n1", "slot": "hum", "prompt": "Low fridge hum", "kind": "audio", "seconds": 4, "by": "ghost", "created": 10],
        ["id": "n0", "slot": "done", "prompt": "Given already", "kind": "image", "by": "nahida", "created": 5, "filled": "s1"],
        ["id": "n3", "slot": "skip", "prompt": "Not needed", "kind": "video", "by": "nahida", "created": 6, "dropped": true],
    ]
    let agents: [[String: Any]] = [
        ["id": "nahida", "name": "Nahida", "kind": "hermes", "chat": "s1", "chatName": "Duel · Studio", "profile": "nahida", "state": "working",
         "status": "Cutting the chase"],
        ["id": "cx", "name": "Codex", "kind": "codex", "state": "idle"],
        ["id": "cc", "name": "Claude Code", "kind": "claude-code", "sessionId": "studio-claude-1"],
        ["id": "mcp", "name": "Elsewhere", "kind": "claude-code", "sessionId": "abc"],
        ["id": "bot", "name": "Raiden", "kind": "hermes"],
    ]
    let chats: [String: Any] = ["cx": [["by": "you", "text": "Warmer", "t": 1], ["by": "agent", "text": "On it", "t": 2],
                                       ["by": "studio", "text": "", "t": 3]]]
    let pages: [[String: Any]] = [["name": "Start here", "text": "The duel at dusk.", "edited": 5, "by": "Nahida",
                                   "versions": []]]
    let view: [String: Any] = ["title": "Vending machine duel", "cuts": cuts, "changes": changes, "shelf": shelf,
                               "needs": needs, "agents": agents, "chats": chats, "pages": pages]
    let preview: [String: Any] = ["name": "x.mp4", "bytes": 10, "mime": "video/mp4", "at": 1]
    let waiting: [String: Any] = ["op": "change", "text": "Too dark"]
    let refused: [String: Any] = ["op": "approve-cut"]
    let inbox: [[String: Any]] = [
        ["id": "e1", "at": 1_765_000_001, "act": waiting, "state": "waiting"],
        ["id": "e2", "at": 1_765_000_002, "act": refused, "state": "refused", "why": "The Cut changed"],
    ]
    return [
        "id": "a1b2c3d4e5", "title": "Vending machine duel", "computer": "pc-1", "computer_name": "Asuka",
        "online": online, "updated": 1_765_000_000.5, "view": view,
        "previews": ["cuts/working-3f.mp4": preview], "inbox": inbox,
    ]
}

@MainActor
final class StudioFilmsTests: XCTestCase {
    func testTheListReadsEachFilmAndSkipsBadIDs() async throws {
        let stub = StudioStub()
        let rows: [[String: Any]] = [
            ["id": "a1b2c3d4e5", "title": "Duel", "computer_name": "Asuka", "online": true, "updated": 10, "waiting": 2],
            ["id": "../x", "title": "Bad"],
        ]
        stub.answers["GET \(base)"] = .success(["ok": true, "films": rows])
        let films = try await stub.client().list()
        XCTAssertEqual(films.map(\.id), ["a1b2c3d4e5"])
        XCTAssertEqual(films.first?.computerName, "Asuka")
        XCTAssertEqual(films.first?.online, true)
        XCTAssertEqual(films.first?.waiting, 2)
    }

    func testOpeningStudioClearsOldPreviewsButNeverOnesDownloadedAfter() async throws {
        let fm = FileManager.default
        let root = AppState.studioPreviewsDirectory
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: root.appendingPathComponent("old.jpg"))
        await AppState.clearStudioPreviews()
        // a download after the folder was moved aside lands in a fresh one, out of that clearing's reach
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let fresh = root.appendingPathComponent("fresh.jpg")
        try Data("new".utf8).write(to: fresh)
        let leftovers = try fm.contentsOfDirectory(at: fm.temporaryDirectory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(AppState.studioPreviewsGonePrefix) }
        XCTAssertEqual(leftovers, [])
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("old.jpg").path))
        XCTAssertTrue(fm.fileExists(atPath: fresh.path))
        await AppState.clearStudioPreviews()
        XCTAssertFalse(fm.fileExists(atPath: root.path))
    }

    func testAFilmMadeOnTheHermesHostSaysItLivesThere() async throws {
        let stub = StudioStub()
        let rows: [[String: Any]] = [
            ["id": "a1b2c3d4e5", "title": "Duel", "computer": "pc-1", "computer_name": "Asuka"],
            ["id": "f6e5d4c3b2", "title": "Opening", "computer": "hermes-host", "computer_name": "Hermes host", "online": true],
        ]
        stub.answers["GET \(base)"] = .success(["ok": true, "films": rows])
        let films = try await stub.client().list()
        XCTAssertEqual(films.map(\.onHost), [false, true])
        var record = filmRecord()
        record["computer"] = "hermes-host"
        stub.answers["GET \(base)/a1b2c3d4e5"] = .success(["ok": true, "film": record])
        let film = try await stub.client().film("a1b2c3d4e5")
        XCTAssertTrue(film.onHost)
        // its words name the host, running or not, never a computer
        XCTAssertEqual(StudioWords.place(onHost: true, computerName: "Hermes host"), AppLocalization.string("Your Hermes host"))
        XCTAssertEqual(StudioWords.place(onHost: false, computerName: "Asuka"), "Asuka")
        XCTAssertEqual(StudioWords.place(onHost: false, computerName: ""), AppLocalization.string("Your computer"))
        XCTAssertEqual(StudioWords.waiting(onHost: true), AppLocalization.string("Waiting for Studio on your Hermes host"))
        XCTAssertEqual(StudioWords.waiting(onHost: false), AppLocalization.string("Waiting for Studio on your computer"))
        XCTAssertEqual(StudioWords.home(film), AppLocalization.string("Studio’s engine on your Hermes host isn’t running right now. What you send waits until it starts."))
        var running = filmRecord(online: true)
        running["computer"] = "hermes-host"
        stub.answers["GET \(base)/a1b2c3d4e5"] = .success(["ok": true, "film": running])
        let runningFilm = try await stub.client().film("a1b2c3d4e5")
        XCTAssertEqual(StudioWords.home(runningFilm), AppLocalization.string("This film lives on your Hermes host, where its cuts are made, so what you send is done right away."))
        stub.answers["GET \(base)/a1b2c3d4e5"] = .success(["ok": true, "film": filmRecord(online: true)])
        let pcFilm = try await stub.client().film("a1b2c3d4e5")
        XCTAssertFalse(StudioWords.home(pcFilm).contains("Hermes host"))
    }

    func testAFilmReadsItsCutsChangesShelfAndInbox() async throws {
        let stub = StudioStub()
        stub.answers["GET \(base)/a1b2c3d4e5"] = .success(["ok": true, "film": filmRecord()])
        let film = try await stub.client().film("a1b2c3d4e5")
        XCTAssertEqual(film.title, "Vending machine duel")
        XCTAssertEqual(film.working?.key, "w3f")
        XCTAssertEqual(film.working?.seconds, 10)
        XCTAssertEqual(film.approved?.file, "cuts/approved-2a.mp4")
        // Drafts only, oldest first, as Studio lists Your changes.
        XCTAssertEqual(film.drafts.map(\.id), ["c1", "c2"])
        XCTAssertEqual(film.drafts.last?.at, 2)
        XCTAssertEqual(film.drafts.last?.seenIn, "Working Cut")
        // Newest first; a turned-down file stays in the record for the view to leave out.
        XCTAssertEqual(film.shelf.map(\.id), ["s2", "s1"])
        XCTAssertEqual(film.shelf.last?.isOpen, true)
        XCTAssertEqual(film.inbox.map(\.state), [.waiting, .refused])
        XCTAssertEqual(film.inbox.last?.why, "The Cut changed")
        XCTAssertEqual(film.previews, ["cuts/working-3f.mp4"])
        XCTAssertEqual(film.updatedStamp, 1_765_000_000.5)
    }

    /// Studio names a Shelf file's kind by its format (production.ts's
    /// publish), never as image, video or audio: the phone reads what it is,
    /// so its thumbnail, picture or player shows (Eric, 2026-12-24).
    func testAShelfFilesKindIsReadFromItsFormat() throws {
        let formats = ["video": ["mp4", "mov", "webm", "m4v", "mkv", "avi", "MP4"],
                       "image": ["png", "jpg", "jpeg", "webp", "gif", "heic", "avif"],
                       "audio": ["mp3", "wav", "m4a", "aac", "ogg", "flac"]]
        for (media, kinds) in formats {
            for kind in kinds {
                let item = try XCTUnwrap(StudioShelfItem(["id": "a", "kind": kind, "file": "shelf/83db.\(kind)"]))
                XCTAssertEqual(item.kind, media, kind)
            }
            // one already named as media stays, whatever its file is called
            let named = try XCTUnwrap(StudioShelfItem(["id": "a", "kind": media, "file": "shelf/83db"]))
            XCTAssertEqual(named.kind, media)
        }
        let other = try XCTUnwrap(StudioShelfItem(["id": "a", "kind": "zip", "file": "shelf/83db.zip"]))
        XCTAssertEqual(other.kind, "zip")
        let film = try XCTUnwrap(StudioFilm(filmRecord()))
        XCTAssertEqual(film.shelf.map(\.kind), ["video", "image"])
    }

    /// A downloaded preview is named for what the host sends (an MP4, an
    /// M4A), not for the film's own file, since the player goes by its name.
    func testADownloadedPreviewIsNamedForWhatItIs() {
        XCTAssertEqual(StudioFilmsClient.previewName("shelf/83db.mov"), "83db.mp4")
        XCTAssertEqual(StudioFilmsClient.previewName("shelf/83db.webm"), "83db.mp4")
        XCTAssertEqual(StudioFilmsClient.previewName("shelf/83db.wav"), "83db.m4a")
        XCTAssertEqual(StudioFilmsClient.previewName("cuts/working-3f.mp4"), "working-3f.mp4")
        XCTAssertEqual(StudioFilmsClient.previewName("shelf/still.png"), "still.png")
        XCTAssertEqual(StudioFilmsClient.previewName(""), "preview")
    }

    /// So is one that plays as it arrives; the film's own file from Studio's
    /// engine keeps its name.
    func testAStreamedPreviewIsNamedForWhatItIs() async throws {
        var names: [String] = []
        var client = StudioFilmsClient(request: { _, _, _ in [:] },
                                       download: { _, filename, _ in URL(fileURLWithPath: "/tmp/\(filename)") })
        client.stream = { _, filename in
            names.append(filename)
            return nil
        }
        _ = try await client.stream("a1b2c3d4e5", file: "shelf/83db.wav", preview: true)
        _ = try await client.stream("a1b2c3d4e5", file: "shelf/83db.webm", preview: true)
        _ = try await client.stream("a1b2c3d4e5", file: "shelf/83db.wav", preview: false)
        XCTAssertEqual(names, ["83db.m4a", "83db.mp4", "83db.wav"])
    }

    func testAnActGoesToTheFilmsInboxWithTheRecordItWasMadeOn() async throws {
        let stub = StudioStub()
        let sent: [String: Any] = ["id": "e3", "at": 1, "act": ["op": "submit"], "state": "waiting"]
        stub.answers["POST \(base)/a1b2c3d4e5/act"] = .success(["ok": true, "entry": sent])
        let entry = try await stub.client().act("a1b2c3d4e5", StudioFilmsClient.submitAll(to: nil), seen: 12.5)
        XCTAssertEqual(entry?.id, "e3")
        let body = try XCTUnwrap(stub.requests.last?.body)
        XCTAssertEqual(body["seen"] as? Double, 12.5)
        let act = try XCTUnwrap(body["act"] as? [String: Any])
        XCTAssertEqual(act["op"] as? String, "submit")
        XCTAssertTrue(act["ids"] is NSNull)
        XCTAssertTrue(act["to"] is NSNull)
    }

    func testANoteOnTheCutNamesTheVersionAndTheFrame() throws {
        let cut = try XCTUnwrap(StudioCut(["key": "w3f", "file": "cuts/working-3f.mp4", "frames": 240, "fps": 24]))
        XCTAssertEqual(cut.frame(at: 2.5), 60)
        XCTAssertEqual(cut.frame(at: 99), 239)
        XCTAssertEqual(cut.frame(at: .nan), 0)
        let act = StudioFilmsClient.noteOnCut(cut, frame: 60, text: "Hold longer")
        XCTAssertEqual(act["op"] as? String, "change")
        XCTAssertEqual(act["where"] as? String, "cut")
        XCTAssertEqual(act["cut"] as? String, "working")
        XCTAssertEqual(act["cutKey"] as? String, "w3f")
        XCTAssertEqual(act["frame"] as? Int, 60)
        XCTAssertEqual(act["now"] as? Bool, false)
    }

    func testARecordsOutlandishRatesAndTimesNeverCrash() throws {
        // a rate no film has falls back to 30 a second, and huge times stay in range
        let fast = try XCTUnwrap(StudioCut(["file": "cuts/a.mp4", "frames": 240, "fps": 1e20]))
        XCTAssertEqual(fast.fps, 30)
        XCTAssertEqual(fast.frame(at: 1), 30)
        let open = try XCTUnwrap(StudioCut(["file": "cuts/a.mp4", "fps": 24]))
        XCTAssertEqual(open.frame(at: 1), 24)
        XCTAssertEqual(open.frame(at: 1e300), Int(Int32.max))
        // a huge known length still clamps to its own last frame
        let long = try XCTUnwrap(StudioCut(["file": "cuts/a.mp4", "frames": Int.max, "fps": 24]))
        XCTAssertEqual(long.frame(at: 1), 24)
        XCTAssertEqual(long.frame(at: 1e18), Int.max - 1)
        // past 2^53 a Double can't hold every whole number: the frame asked for still comes back
        let precise = try XCTUnwrap(StudioCut(["file": "cuts/a.mp4", "frames": 9_007_199_254_740_994, "fps": 1]))
        XCTAssertEqual(precise.frame(at: 9_007_199_254_740_992), 9_007_199_254_740_992)
        let slow: [String: Any] = ["id": "c1", "kind": "change", "text": "x", "status": "draft", "cutFrames": [1], "fps": 1e-20]
        XCTAssertNil(try XCTUnwrap(StudioChange(slow)).at)
        XCTAssertEqual(StudioWords.clock(1e20), "0:00")
        XCTAssertEqual(StudioWords.clock(-1e20), "0:00")
        XCTAssertEqual(StudioWords.clock(-5), "0:00")
        XCTAssertEqual(StudioWords.clock(65), "1:05")
    }

    func testTurningDownTrimsTheReasonAndLeavesAnEmptyOneOut() {
        XCTAssertNil(StudioFilmsClient.declineAsset("s1", why: "  ")["why"])
        XCTAssertEqual(StudioFilmsClient.declineAsset("s1", why: " Too bright ")["why"] as? String, "Too bright")
        XCTAssertEqual(StudioFilmsClient.approveAsset("s1")["op"] as? String, "approve-asset")
    }

    func testAHostThatKeepsNoFilmsIsRefusedNotBroken() async {
        let stub = StudioStub()
        stub.answers["GET \(base)"] = .failure(DashboardTicketBridgeError.http(status: 403, detail: "hosted"))
        do {
            _ = try await stub.client().list()
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual(error as? StudioFilmsClient.Failure, .refused("hosted"))
        }
    }

    func testWithdrawAndPreviewUseTheFilmsRoutes() async throws {
        let stub = StudioStub()
        stub.answers["DELETE \(base)/a1b2c3d4e5/inbox/e1"] = .success(["ok": true, "withdrawn": true])
        let withdrawn = try await stub.client().withdraw("a1b2c3d4e5", entry: "e1")
        XCTAssertTrue(withdrawn)
        _ = try await stub.client().preview("a1b2c3d4e5", file: "posters/scenes/a b.mp4.jpg")
        XCTAssertEqual(stub.downloads.last?.path, "\(base)/a1b2c3d4e5/preview?f=posters%2Fscenes%2Fa%20b.mp4.jpg")
        XCTAssertEqual(stub.downloads.last?.filename, "a b.mp4.jpg")
        XCTAssertEqual(stub.downloads.last?.maxBytes, StudioFilmsClient.maxPreviewBytes)
    }

    func testThePagesPollChangesNothingOnScreenWhenTheFilmIsTheSame() async throws {
        let stub = StudioStub()
        stub.answers["GET \(base)/a1b2c3d4e5"] = .success(["ok": true, "film": filmRecord()])
        let model = StudioFilmModel(id: "a1b2c3d4e5")
        await model.reload(stub.client())
        var changes = 0
        let watching = model.objectWillChange.sink { changes += 1 }
        await model.reload(stub.client())
        XCTAssertEqual(changes, 0)
        // a film that did change is shown
        var record = filmRecord()
        record["title"] = "Duel, again"
        stub.answers["GET \(base)/a1b2c3d4e5"] = .success(["ok": true, "film": record])
        await model.reload(stub.client())
        XCTAssertGreaterThan(changes, 0)
        XCTAssertEqual(model.film?.title, "Duel, again")
        watching.cancel()
    }

    func testAPreviewDownloadStopsOnceNobodyWaitsForIt() async throws {
        let stub = StudioStub()
        stub.answers["GET \(base)/a1b2c3d4e5"] = .success(["ok": true, "film": filmRecord()])
        let model = StudioFilmModel(id: "a1b2c3d4e5")
        await model.reload(stub.client())
        let slow = SlowDownload()
        let client = slow.client()
        let first = Task { await model.preview("cuts/working-3f.mp4", client) }
        let second = Task { await model.preview("cuts/working-3f.mp4", client) }
        while slow.started == 0 { await Task.yield() }
        for _ in 0..<20 { await Task.yield() }
        // One of two callers going leaves the download running for the other.
        first.cancel()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(slow.stopped)
        second.cancel()
        let firstURL = await first.value
        let secondURL = await second.value
        XCTAssertNil(firstURL)
        XCTAssertNil(secondURL)
        XCTAssertTrue(slow.stopped)
        XCTAssertEqual(slow.started, 1)
        // Stopped because nobody watched it, which isn't a failed preview.
        XCTAssertTrue(model.failedPreviews.isEmpty)
    }

    func testOnlyOpenAsksShowOldestFirstWithTheAgentsName() throws {
        let film = try XCTUnwrap(StudioFilm(filmRecord()))
        XCTAssertEqual(film.needs.map(\.id), ["n1", "n2"])
        XCTAssertEqual(film.agentName("nahida"), "Nahida")
        // an agent the film no longer lists still says who asked
        XCTAssertEqual(film.agentName("ghost"), "ghost")
        let still = try XCTUnwrap(film.needs.last)
        XCTAssertTrue(still.pickable)
        XCTAssertEqual(StudioWords.needByline(still, by: "Nahida"),
                       String(format: AppLocalization.string("Asked by %@"), "Nahida") + " · "
                       + String(format: AppLocalization.string("Written for %@"), "Midjourney"))
        let sound = try XCTUnwrap(film.needs.first)
        XCTAssertFalse(sound.pickable)
        XCTAssertNil(StudioWords.needShape(StudioNeed(["id": "x", "prompt": "p"])!))
        XCTAssertNil(StudioNeed(["id": "x", "prompt": "p", "seconds": 1e300])?.seconds)
    }

    func testTheRoomTalksWithEachAgentTheWayStudioDoes() throws {
        let film = try XCTUnwrap(StudioFilm(filmRecord()))
        let talk = Dictionary(uniqueKeysWithValues: film.agents.map { ($0.id, $0.talk) })
        // the Room opens a bot's film chat on the bot's own profile
        XCTAssertEqual(talk["nahida"], .docked(chatName: "Duel · Studio", session: "s1", profile: "nahida"))
        XCTAssertEqual(talk["cx"], .stream)
        XCTAssertEqual(talk["cc"], .stream)
        XCTAssertEqual(talk["mcp"], StudioAgent.Talk.toolsOnly)
        XCTAssertEqual(talk["bot"], StudioAgent.Talk.toolsOnly)
        // a bot's chat Studio named without a title is the film's
        XCTAssertEqual(StudioAgent.talk(["kind": "hermes", "chat": "s2"], film: "Duel"), .docked(chatName: "Duel · Studio", session: "s2", profile: nil))
        XCTAssertEqual(film.agents.first?.status, "Cutting the chase")
        // an empty line is dropped
        XCTAssertEqual(film.chats["cx"]?.map(\.text), ["Warmer", "On it"])
        let codex = try XCTUnwrap(film.agents.first { $0.id == "cx" })
        let said = StudioFilmsClient.say(codex, text: "  Hold the shot  ")
        XCTAssertEqual(said["op"] as? String, "chat-say")
        XCTAssertEqual(said["agent"] as? String, "cx")
        XCTAssertEqual(said["text"] as? String, "Hold the shot")
    }

    /// The Room shows one agent's conversation in place (Eric 2026-12-19):
    /// the one picked, else the first with one to show, else the first.
    func testTheRoomShowsTheFirstAgentWithAConversationUntilOneIsPicked() throws {
        let film = try XCTUnwrap(StudioFilm(filmRecord()))
        XCTAssertEqual(StudioRoomPick.shown(film.agents, picked: nil)?.id, "nahida")
        XCTAssertEqual(StudioRoomPick.shown(film.agents, picked: "cx")?.id, "cx")
        XCTAssertEqual(StudioRoomPick.shown(film.agents, picked: "mcp")?.id, "mcp", "a pick with nothing to show still shows its state")
        XCTAssertEqual(StudioRoomPick.shown(film.agents, picked: "left")?.id, "nahida", "an agent gone since falls back")
        let toolsOnly = film.agents.filter { $0.talk == .toolsOnly }
        XCTAssertEqual(StudioRoomPick.shown(toolsOnly, picked: nil)?.id, "mcp")
        XCTAssertNil(StudioRoomPick.shown([], picked: nil))
    }

    // MARK: Which Cut is on screen

    func testWatchNamesTheVersionOfTheCutInThePlayerOnly() throws {
        let cut = try XCTUnwrap(StudioCut(["key": "w8", "file": "cuts/working-8.mp4", "frames": 240, "fps": 24,
                                           "version": 8, "at": 1_765_000_000_000]))
        let version = StudioWords.version(8)
        XCTAssertTrue(version.contains("8"))
        XCTAssertEqual(StudioWords.cut(cut, approved: false, loaded: true),
                       "\(AppLocalization.string("Working Cut")) · \(version)")
        XCTAssertEqual(StudioWords.cut(cut, approved: true, loaded: true),
                       "\(AppLocalization.string("Approved Cut")) · \(version)")
        // still loading: the new number never stands over the picture from before
        XCTAssertEqual(StudioWords.cut(cut, approved: false, loaded: false), AppLocalization.string("Working Cut"))
        // a note says the version it was begun on
        XCTAssertTrue(StudioWords.note(at: 80, on: cut).hasSuffix(" · \(version)"))
    }

    func testACutFromAStudioThatDoesntNumberThemSaysWhenItWasMade() throws {
        let millis = try XCTUnwrap(StudioCut(["file": "a.mp4", "at": 1_765_000_000_000]))
        let seconds = try XCTUnwrap(StudioCut(["file": "a.mp4", "at": 1_765_000_000]))
        XCTAssertNil(millis.version)
        XCTAssertEqual(millis.made, Date(timeIntervalSince1970: 1_765_000_000))
        XCTAssertEqual(seconds.made, millis.made)
        XCTAssertNotNil(StudioWords.version(millis))
        let neither = try XCTUnwrap(StudioCut(["file": "a.mp4", "version": 0]))
        XCTAssertNil(StudioWords.version(neither))
        XCTAssertEqual(StudioWords.cut(neither, approved: false, loaded: true), AppLocalization.string("Working Cut"))
    }

    func testAChangeSaysTheVersionItWasWrittenOn() throws {
        let change = try XCTUnwrap(StudioChange(["id": "c", "text": "Hold", "seenIn": "Working Cut", "cutVersion": 7,
                                                 "cutFrames": [48, 48], "fps": 24]))
        XCTAssertEqual(StudioWords.place(change), "Working Cut · \(StudioWords.version(7)) · \(StudioWords.clock(2))")
        XCTAssertNil(StudioWords.place(try XCTUnwrap(StudioChange(["id": "c", "text": "Warmer"]))))
    }

    // MARK: How the person keeps a film's Room

    private func agent(_ id: String, _ name: String? = nil, state: String = "idle", live: Bool = true) throws -> StudioAgent {
        try XCTUnwrap(StudioAgent(["id": id, "name": name ?? id, "kind": "codex", "state": state, "live": live], film: "Duel"))
    }

    private func roomStore(_ now: @escaping () -> Date = { Date(timeIntervalSince1970: 1000) }) throws -> (StudioRoomChoicesStore, UserDefaults) {
        let name = "StudioRoomChoices.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return (StudioRoomChoicesStore(defaults: defaults, now: now), defaults)
    }

    func testTheRoomOpensOnTheAgentChosenWhicheverWasViewedLast() throws {
        let agents = [try agent("trial"), try agent("coordinator"), try agent("editor")]
        var choices = StudioRoomChoices()
        choices.open(on: agents[1])
        XCTAssertEqual(StudioRoomPick.shown(agents, picked: "editor", choices)?.id, "editor", "a tap still shows another")
        XCTAssertEqual(StudioRoomPick.shown(agents, picked: nil, choices)?.id, "coordinator", "the Room opened again")
        choices.open(on: nil)
        XCTAssertEqual(StudioRoomPick.shown(agents, picked: nil, choices)?.id, "trial")
    }

    func testTheChosenAgentIsKeptWhenItJoinsAgainUnderAnotherID() throws {
        var choices = StudioRoomChoices()
        choices.open(on: try agent("old", "Claude Code"))
        let back = try agent("new", "Claude Code")
        XCTAssertEqual(choices.opener([try agent("x"), back])?.id, "new")
        XCTAssertNil(choices.opener([back, try agent("other", "Claude Code")]), "two of the name are never guessed between")
        XCTAssertEqual(choices.opener([back, try agent("old", "Claude Code")])?.id, "old")
    }

    func testAHiddenAgentLeavesTheListAndComesBackWhereItWas() throws {
        let agents = [try agent("a"), try agent("b"), try agent("c")]
        var choices = StudioRoomChoices()
        choices.open(on: agents[1])
        choices.hide(agents[1], among: agents)
        XCTAssertEqual(choices.shown(agents).map(\.id), ["a", "c"])
        XCTAssertNil(choices.first, "the Room no longer opens on it")
        XCTAssertEqual(StudioRoomPick.shown(agents, picked: "b", choices)?.id, "a", "its conversation goes from view too")
        choices.unhide(agents[1])
        XCTAssertEqual(choices.shown(agents).map(\.id), ["a", "b", "c"])
        for agent in agents { choices.hide(agent, among: agents) }
        XCTAssertNil(StudioRoomPick.shown(agents, picked: nil, choices))
        XCTAssertNil(StudioRoomPick.sendsTo(agents, choices))
    }

    func testTheAgentsKeepThePersonsOrderAndANewOneComesLast() throws {
        let agents = [try agent("a"), try agent("b"), try agent("c")]
        var choices = StudioRoomChoices()
        choices.hide(agents[0], among: agents)
        choices.move(fromOffsets: IndexSet(integer: 1), toOffset: 0, among: agents)
        XCTAssertEqual(choices.shown(agents).map(\.id), ["c", "b"])
        choices.unhide(agents[0])
        XCTAssertEqual(choices.shown([try agent("new")] + agents).map(\.id), ["c", "b", "a", "new"])
    }

    func testSendAllGoesToTheAgentTheRoomOpensOnElseOneThatCanTakeIt() throws {
        let agents = [try agent("left", state: "gone", live: false), try agent("tools", live: false), try agent("live")]
        var choices = StudioRoomChoices()
        XCTAssertEqual(StudioRoomPick.sendsTo(agents, choices)?.id, "live")
        XCTAssertEqual(StudioRoomPick.sendsTo(Array(agents.prefix(2)), choices)?.id, "tools")
        XCTAssertNil(StudioRoomPick.sendsTo(Array(agents.prefix(1)), choices))
        choices.open(on: agents[1])
        XCTAssertEqual(StudioRoomPick.sendsTo(agents, choices)?.id, "tools")
        XCTAssertEqual(StudioFilmsClient.submitAll(to: agents[1])["to"] as? String, "tools")
    }

    func testARoomsChoicesAreKeptByFilmAndDashboardAcrossLaunches() throws {
        let (store, defaults) = try roomStore()
        let coordinator = try agent("coordinator")
        store.change(dashboard: "home", film: "a1b2c3d4e5") { $0.open(on: coordinator) }
        let again = StudioRoomChoicesStore(defaults: defaults)
        XCTAssertEqual(again.choices(dashboard: "home", film: "a1b2c3d4e5").first?.id, "coordinator")
        XCTAssertEqual(again.choices(dashboard: "home", film: "f6e5d4c3b2"), StudioRoomChoices())
        XCTAssertEqual(again.choices(dashboard: "work", film: "a1b2c3d4e5"), StudioRoomChoices())
    }

    func testTheNewerOfTwoDevicesChoicesWinsFilmByFilm() throws {
        let (phone, _) = try roomStore { Date(timeIntervalSince1970: 1000) }
        let (pad, _) = try roomStore { Date(timeIntervalSince1970: 2000) }
        let one = try agent("one"), two = try agent("two")
        phone.change(dashboard: "home", film: "a1b2c3d4e5") { $0.open(on: one) }
        phone.change(dashboard: "home", film: "f6e5d4c3b2") { $0.open(on: one) }
        pad.change(dashboard: "home", film: "a1b2c3d4e5") { $0.open(on: two) }
        let fromPhone = phone.synced(dashboard: "home"), fromPad = pad.synced(dashboard: "home")
        phone.takeSynced(fromPad, dashboard: "home")
        pad.takeSynced(fromPhone, dashboard: "home")
        XCTAssertEqual(phone.rooms, pad.rooms)
        XCTAssertEqual(phone.choices(dashboard: "home", film: "a1b2c3d4e5").first?.id, "two")
        // a host that has none, or one with a value that isn't ours, changes nothing here
        phone.takeSynced(nil, dashboard: "home")
        phone.takeSynced(["a1b2c3d4e5": "x", "../x": ["at": 9000]], dashboard: "home")
        XCTAssertEqual(phone.rooms, pad.rooms)
        // undone on one device, it's undone on the other
        pad.change(dashboard: "home", film: "a1b2c3d4e5") { $0.open(on: nil) }
        phone.takeSynced(pad.synced(dashboard: "home"), dashboard: "home")
        XCTAssertNil(phone.choices(dashboard: "home", film: "a1b2c3d4e5").first)
    }

    /// Two devices changed different films before either synced: the second
    /// upload replaced the first's map, and the first one's next sync puts
    /// its film back on the host.
    func testAFilmAnotherDevicesUploadDroppedIsOwedToTheHost() throws {
        let (phone, _) = try roomStore { Date(timeIntervalSince1970: 1000) }
        let (pad, _) = try roomStore { Date(timeIntervalSince1970: 2000) }
        let one = try agent("one")
        phone.change(dashboard: "home", film: "a1b2c3d4e5") { $0.open(on: one) }
        let slot = SyncedPreferenceSlot(
            key: StudioRoomChoicesStore.syncKey,
            read: { phone.synced(dashboard: "home") },
            write: { phone.takeSynced($0, dashboard: "home") },
            merge: .newestPerItem
        )
        let sent = [slot.key: try XCTUnwrap(slot.read())]
        var ledger = SyncedPreferencesEngine.apply(host: sent, slots: [slot], uploaded: [slot.key], ledger: nil)
        XCTAssertTrue(SyncedPreferencesEngine.changes(slots: [slot], ledger: ledger, host: nil, start: .useHost).isEmpty)

        pad.change(dashboard: "home", film: "f6e5d4c3b2") { $0.open(on: one) }
        let padsOnly = [slot.key: try XCTUnwrap(pad.synced(dashboard: "home")) as Any]
        ledger = SyncedPreferencesEngine.apply(host: padsOnly, slots: [slot], uploaded: [], ledger: ledger)
        let owed = SyncedPreferencesEngine.changes(slots: [slot], ledger: ledger, host: nil, start: .useHost)
        XCTAssertEqual((owed[slot.key] as? [String: Any]).map { Set($0.keys) }, ["a1b2c3d4e5", "f6e5d4c3b2"])
        // the host has both: nothing more to send
        ledger = SyncedPreferencesEngine.apply(host: owed, slots: [slot], uploaded: Set(owed.keys), ledger: ledger)
        XCTAssertTrue(SyncedPreferencesEngine.changes(slots: [slot], ledger: ledger, host: nil, start: .useHost).isEmpty)
    }

    func testAnAgentAwayWhileTheOrderChangesKeepsAPlaceInIt() throws {
        let one = try agent("one"), two = try agent("two"), new = try agent("new")
        let long = String(repeating: "n", count: 70)
        let away = try agent("away", long), back = try agent("back", long)
        var choices = StudioRoomChoices(order: [one, away, two].map(StudioRoomChoices.Agent.init))
        choices.move(fromOffsets: [1], toOffset: 0, among: [one, two])
        XCTAssertEqual(choices.arranged([new, one, two, away]).map(\.id), ["two", "one", "away", "new"])
        // a long name is still its own when it joins under another id
        XCTAssertEqual(choices.arranged([new, one, two, back]).map(\.id), ["two", "one", "back", "new"])
        choices.open(on: away)
        XCTAssertEqual(choices.opener([one, back])?.id, "back")
        // two of its name are never guessed between, nor once one is hidden
        let twin = try agent("twin", long)
        XCTAssertNil(choices.opener([one, back, twin]))
        choices.hide(twin, among: [one, back, twin])
        XCTAssertNil(choices.opener([one, back, twin]))
    }

    func testAnAgentAwayKeepsItsPlaceBesideAnotherOfItsName() throws {
        let one = try agent("one", "Claude Code"), away = try agent("away", "Claude Code")
        let two = try agent("two"), new = try agent("new")
        var choices = StudioRoomChoices(order: [one, away, two].map(StudioRoomChoices.Agent.init))
        choices.move(fromOffsets: [1], toOffset: 0, among: [one, two])
        XCTAssertEqual(choices.arranged([new, one, two, away]).map(\.id), ["two", "one", "away", "new"])
    }

    func testAFilmTooBigToShareDoesntHoldBackTheRest() throws {
        var clock = 0.0
        let (store, _) = try roomStore { clock += 1; return Date(timeIntervalSince1970: clock) }
        let one = try agent("one")
        store.change(dashboard: "home", film: "a1b2c3d4e5") { $0.open(on: one) }
        let many = try (0..<300).map { try agent("agent-\($0)", "エージェント\($0)") }
        store.change(dashboard: "home", film: "f6e5d4c3b2") { for agent in many { $0.hide(agent, among: many) } }
        XCTAssertEqual(store.synced(dashboard: "home").map { Array($0.keys) }, ["a1b2c3d4e5"])
    }

    func testSigningOutForgetsADashboardsRooms() throws {
        let (store, defaults) = try roomStore()
        let one = try agent("one")
        store.change(dashboard: "home", film: "a1b2c3d4e5") { $0.open(on: one) }
        store.change(dashboard: "work", film: "a1b2c3d4e5") { $0.open(on: one) }
        store.forget(dashboard: "home")
        XCTAssertEqual(Array(StudioRoomChoicesStore(defaults: defaults).rooms.keys), ["work"])
        // so the next sign-in takes the host's copy
        XCTAssertTrue(AppState.dashboardScopedSyncKeys.contains("studio.rooms"))
    }

    func testWhatsSyncedStaysUnderTheHostsLimit() throws {
        var clock = 0.0
        let (store, _) = try roomStore { clock += 1; return Date(timeIntervalSince1970: clock) }
        let agents = try (0..<20).map { try agent("agent-\($0)", "エージェント\($0)") }
        for film in 0..<60 {
            store.change(dashboard: "home", film: "film-\(1000 + film)") {
                for agent in agents { $0.hide(agent, among: agents) }
            }
        }
        let synced = try XCTUnwrap(store.synced(dashboard: "home"))
        XCTAssertLessThanOrEqual(try JSONSerialization.data(withJSONObject: synced).count, StudioRoomChoicesStore.maxSyncedBytes)
        XCTAssertNotNil(synced["film-1059"], "the film changed last goes first")
        XCTAssertNil(synced["film-1000"])
        XCTAssertEqual(store.rooms["home"]?.count, 60, "the rest stay on this device")
    }

    func testAnActTooLongForTheFilmIsRefusedBeforeItGoesNotCut() async throws {
        let codex = try XCTUnwrap(StudioAgent(["id": "cx", "kind": "codex", "name": "Codex"], film: "Duel"))
        let long = String(repeating: "x", count: StudioFilmsClient.maxActBytes)
        // a message goes whole, never cut short
        XCTAssertEqual((StudioFilmsClient.say(codex, text: long)["text"] as? String)?.count, long.count)
        XCTAssertFalse(StudioFilmsClient.fits(StudioFilmsClient.say(codex, text: long)))
        XCTAssertTrue(StudioFilmsClient.fits(StudioFilmsClient.say(codex, text: "Hold the shot")))
        let stub = StudioStub()
        stub.answers["GET \(base)/a1b2c3d4e5"] = .success(["ok": true, "film": filmRecord()])
        let model = StudioFilmModel(id: "a1b2c3d4e5")
        let sent = await model.send(StudioFilmsClient.say(codex, text: long), stub.client())
        XCTAssertFalse(sent)
        XCTAssertEqual(model.actionFailure, AppLocalization.string("That’s too long to send to the film."))
        XCTAssertTrue(stub.requests.isEmpty)
    }

    func testAPageThatNamesTheComputersFoldersIsOnlyReadHere() throws {
        let local = try XCTUnwrap(StudioPage(["name": "Look", "text": "Grade like …/refs", "local": true]))
        XCTAssertFalse(StudioWords.editable(local))
        XCTAssertEqual(StudioWords.readOnlyReason(local),
                       AppLocalization.string("This page names folders on the computer, so it’s changed in Studio there."))
        let plain = try XCTUnwrap(StudioPage(["name": "Cast", "text": "Two"]))
        XCTAssertTrue(StudioWords.editable(plain))
        XCTAssertNil(StudioWords.readOnlyReason(plain))
        XCTAssertNil(StudioChatLine(["text": "  \n "]))
    }

    func testAPageEditCarriesTheTextItWasOpenedAs() throws {
        let film = try XCTUnwrap(StudioFilm(filmRecord()))
        let page = try XCTUnwrap(film.pages.first)
        XCTAssertEqual(page.name, "Start here")
        XCTAssertEqual(StudioWords.pageBy(page.by), String(format: AppLocalization.string("Newest version by %@"), "Nahida"))
        let save = StudioFilmsClient.savePage(page, text: "The duel at dawn.")
        XCTAssertEqual(save["op"] as? String, "page-save")
        XCTAssertEqual(save["name"] as? String, "Start here")
        XCTAssertEqual(save["text"] as? String, "The duel at dawn.")
        XCTAssertEqual(save["base"] as? String, "The duel at dusk.")
        XCTAssertTrue(StudioWords.editable(page))
        let long = try XCTUnwrap(StudioPage(["name": "Notes", "text": String(repeating: "x", count: 29 * 1024)]))
        XCTAssertFalse(StudioWords.editable(long))
        XCTAssertNil(StudioPage(["name": "  ", "text": "x"]))
    }

    func testAPageOfferedForEditingCanBeSavedWithAnOrdinaryAddition() throws {
        // under the size an edit takes as opened, with room for a paragraph: offered, and saved with one
        let plain = try XCTUnwrap(StudioPage(["name": "Notes", "text": String(repeating: "x", count: 26 * 1024)]))
        XCTAssertTrue(StudioWords.editable(plain))
        XCTAssertTrue(StudioWords.savable(plain, draft: plain.text + String(repeating: "y", count: 3 * 1024)))
        // a page of lines is measured as it goes, escapes and all: not offered, rather than refused after Save
        let lines = try XCTUnwrap(StudioPage(["name": "Shots", "text": String(repeating: "a\n", count: 11 * 1024)]))
        XCTAssertLessThan(lines.text.utf8.count, 28 * 1024)
        XCTAssertFalse(StudioWords.editable(lines))
        XCTAssertEqual(StudioWords.readOnlyReason(lines), AppLocalization.string("This page is too long to change on the phone."))
        // an edit grown past one act is held before Save
        XCTAssertFalse(StudioWords.savable(plain, draft: plain.text + String(repeating: "y", count: 10 * 1024)))
    }

    func testAnOlderListReadAnsweringLastNeverPutsTheOlderListBack() async {
        let held = HeldListRead()
        let client = held.client()
        let model = StudioFilmsModel()
        let older = Task { await model.reload(client) }
        while held.calls == 0 { await Task.yield() }
        await model.reload(client)
        XCTAssertEqual(model.films.map(\.id), ["a1b2c3d4e5", "f6e5d4c3b2"])
        held.release = true
        await older.value
        XCTAssertEqual(model.films.map(\.id), ["a1b2c3d4e5", "f6e5d4c3b2"])
    }

    func testAnActThatWentInIsSaidAsSentWhenTheReadAfterItFails() async throws {
        let stub = StudioStub()
        stub.answers["GET \(base)/a1b2c3d4e5"] = .success(["ok": true, "film": filmRecord()])
        let model = StudioFilmModel(id: "a1b2c3d4e5")
        await model.reload(stub.client())
        stub.answers["POST \(base)/a1b2c3d4e5/act"] = .success(["ok": true])
        stub.answers["GET \(base)/a1b2c3d4e5"] = .failure(DashboardTicketBridgeError.notReady)
        let sent = await model.send(["op": "submit"], stub.client())
        XCTAssertTrue(sent)
        XCTAssertNil(model.actionFailure)
        XCTAssertTrue(model.sentUnread)
        XCTAssertFalse(model.sentUnreadWasWithdraw)
        // a read that works says no more of it
        stub.answers["GET \(base)/a1b2c3d4e5"] = .success(["ok": true, "film": filmRecord()])
        await model.reload(stub.client())
        XCTAssertFalse(model.sentUnread)
        XCTAssertNil(model.failure)
        // a withdraw the host took is said the same way when the read after it fails
        let entry = try XCTUnwrap(model.film?.inbox.first { $0.id == "e1" })
        stub.answers["DELETE \(base)/a1b2c3d4e5/inbox/e1"] = .success(["ok": true, "withdrawn": true])
        stub.answers["GET \(base)/a1b2c3d4e5"] = .failure(DashboardTicketBridgeError.notReady)
        await model.withdraw(entry, stub.client())
        XCTAssertNil(model.actionFailure)
        XCTAssertTrue(model.sentUnread)
        XCTAssertTrue(model.sentUnreadWasWithdraw, "a withdraw is said as taken back, not as sent")
        XCTAssertEqual(model.sentUnreadNote, AppLocalization.string("Taken back. It leaves here once your Hermes answers again."))
        // a read that works clears the withdraw with the note
        stub.answers["GET \(base)/a1b2c3d4e5"] = .success(["ok": true, "film": filmRecord()])
        await model.reload(stub.client())
        XCTAssertFalse(model.sentUnread)
        XCTAssertFalse(model.sentUnreadWasWithdraw)
        stub.answers["GET \(base)/a1b2c3d4e5"] = .failure(DashboardTicketBridgeError.notReady)
        // the next act that goes in is said as sent again
        _ = await model.send(["op": "submit"], stub.client())
        XCTAssertTrue(model.sentUnread)
        XCTAssertFalse(model.sentUnreadWasWithdraw)
        XCTAssertEqual(model.sentUnreadNote, AppLocalization.string("Sent to the film. It shows here once your Hermes answers again."))
    }

    func testAFileGoesUpUnderItsNameForTheAskItFills() async throws {
        let sent = SentUpload()
        let client = StudioFilmsClient(
            request: { _, _, _ in [:] },
            download: { _, filename, _ in URL(fileURLWithPath: "/tmp/\(filename)") },
            upload: { path, file in
                sent.path = path
                sent.file = file
                return ["ok": true, "entry": ["id": "e9", "at": 1_765_000_009, "act": ["op": "add-own"], "state": "waiting"]]
            }
        )
        let file = URL(fileURLWithPath: "/tmp/poster.jpg")
        let entry = try await client.add("a1b2c3d4e5", file: file, name: "Neon poster & co.jpg", need: "n2")
        XCTAssertEqual(entry?.id, "e9")
        XCTAssertEqual(sent.file, file)
        XCTAssertEqual(sent.path, "\(base)/a1b2c3d4e5/upload?name=Neon%20poster%20%26%20co.jpg&need=n2")
        _ = try await client.add("a1b2c3d4e5", file: file, name: "own.mov", need: nil)
        XCTAssertEqual(sent.path, "\(base)/a1b2c3d4e5/upload?name=own.mov")
    }

    func testAPickMadeWhileAFileGoesIsNeverReadAndTheSentCopyIsRemoved() async throws {
        let held = HeldUpload()
        let client = held.client()
        let model = StudioFilmModel(id: "a1b2c3d4e5")
        let first = FileManager.default.temporaryDirectory.appendingPathComponent("studio-\(UUID().uuidString).jpg")
        try Data("still".utf8).write(to: first)
        // The first pick is still being read (a large file coming out of Photos).
        var picking = false
        var picked = false
        let going = Task {
            await model.add(need: "n2", client) {
                picking = true
                while !picked { await Task.yield() }
                return (first, "poster.jpg")
            }
        }
        while !picking { await Task.yield() }
        XCTAssertTrue(model.sending)
        XCTAssertTrue(model.uploading)
        // The film is busy from before the file is read, so a second pick isn't read at all.
        var read = false
        let second = await model.add(need: nil, client) {
            read = true
            return nil
        }
        XCTAssertFalse(second)
        XCTAssertFalse(read)
        picked = true
        while !held.started { await Task.yield() }
        held.release = true
        let sent = await going.value
        XCTAssertTrue(sent)
        XCTAssertEqual(held.sent, [first])
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertFalse(model.sending)
        XCTAssertFalse(model.uploading)
        XCTAssertNil(model.actionFailure)
    }

    func testAPickThatCantBeReadOrIsTooLargeSaysSo() async {
        let model = StudioFilmModel(id: "a1b2c3d4e5")
        let client = HeldUpload().client()
        let unread = await model.add(need: nil, client) { nil }
        XCTAssertFalse(unread)
        XCTAssertEqual(model.actionFailure, AppLocalization.string("That file couldn’t be read."))
        let large = await model.add(need: nil, client) { throw StudioPick.Refusal.tooLarge }
        XCTAssertFalse(large)
        XCTAssertEqual(model.actionFailure,
                       AppLocalization.string("That file is too large to send to the film (1 GB at most)."))
        XCTAssertFalse(model.sending)
    }

    func testAPhotoInAFormatTheFilmDoesntTakeGoesAsAJPEG() {
        XCTAssertEqual(StudioPick.jpegName("IMG_0001.HEIC"), "IMG_0001.jpg")
        XCTAssertEqual(StudioPick.jpegName(".heic"), "Photo.jpg")
        XCTAssertEqual(StudioPick.jpegName(""), "Photo.jpg")
    }

    func testAStillsBytesDecideHowItGoesNotItsName() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("studio-pick-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let png = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
            UIColor.orange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }.pngData())
        // a PNG under a HEIC's name goes as it is, named for what it holds
        let misnamed = folder.appendingPathComponent("IMG_0002.HEIC")
        try png.write(to: misnamed)
        let still = try XCTUnwrap(StudioPick.still(misnamed, name: "IMG_0002.HEIC"))
        XCTAssertEqual(still.url, misnamed)
        XCTAssertEqual(still.name, "IMG_0002.png")
        // a TIFF named .png is a format the film doesn't take: it's made a JPEG
        let tiff = folder.appendingPathComponent("scan.png")
        let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        let target = try XCTUnwrap(CGImageDestinationCreateWithURL(tiff as CFURL, UTType.tiff.identifier as CFString, 1, nil))
        CGImageDestinationAddImageFromSource(target, source, 0, nil)
        XCTAssertTrue(CGImageDestinationFinalize(target))
        let made = try XCTUnwrap(StudioPick.still(tiff, name: "scan.png"))
        XCTAssertEqual(made.name, "scan.jpg")
        XCTAssertEqual(AttachmentStaging.imageType(at: made.url), .jpeg)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tiff.path))
        try? FileManager.default.removeItem(at: made.url)
        // a clip goes as it is, never opened as a picture
        let clip = folder.appendingPathComponent("take.mov")
        try Data("clip".utf8).write(to: clip)
        let kept = try XCTUnwrap(StudioPick.still(clip, name: "take.mov"))
        XCTAssertEqual(kept.url, clip)
        XCTAssertEqual(kept.name, "take.mov")
    }

    func testANeedOfAKindThePhoneDoesntKnowIsGivenOnTheComputer() throws {
        let newer = try XCTUnwrap(StudioNeed(["id": "n9", "prompt": "A 3D turntable", "kind": "model"]))
        XCTAssertFalse(newer.pickable)
        XCTAssertFalse(newer.fillable)
        XCTAssertEqual(StudioWords.needKind(newer.kind), AppLocalization.string("A file"))
        XCTAssertEqual(StudioWords.needSymbol(newer.kind), "doc")
        let sound = try XCTUnwrap(StudioNeed(["id": "n1", "prompt": "Hum", "kind": "audio"]))
        XCTAssertTrue(sound.fillable)
        // a need that names no kind is a still, as Studio reads it
        let plain = try XCTUnwrap(StudioNeed(["id": "n2", "prompt": "Poster"]))
        XCTAssertTrue(plain.pickable)
        XCTAssertEqual(StudioWords.needKind(plain.kind), AppLocalization.string("A still"))
    }

    /// A host film's file with no preview listed streams from the engine;
    /// how that fails decides what Watch and the Shelf show: gone reads as
    /// missing, anything else as failed (Try again), and each try starts clean.
    func testAHostFilesStreamMarksItMissingOrFailedAndATryStartsClean() async throws {
        let stub = StudioStub()
        var record = filmRecord()
        record["computer"] = "hermes-host"
        stub.answers["GET \(base)/a1b2c3d4e5"] = .success(["ok": true, "film": record])
        let model = StudioFilmModel(id: "a1b2c3d4e5")
        await model.reload(stub.client())
        let file = "shelf/old.mp4"
        XCTAssertTrue(model.playable(file))
        XCTAssertFalse(model.hasPreview(file))
        var client = stub.client()
        var answer: Error? = DashboardTicketBridgeError.http(status: 404, detail: "gone")
        var asked: [String] = []
        client.stream = { path, _ in
            asked.append(path)
            if let answer { throw answer }
            return AVURLAsset(url: URL(fileURLWithPath: "/dev/null"))
        }
        let gone = await model.stream(file, client)
        XCTAssertNil(gone)
        XCTAssertEqual(model.missingPreviews, [file])
        XCTAssertTrue(model.failedPreviews.isEmpty)
        XCTAssertEqual(asked, ["\(base)/a1b2c3d4e5/file?f=shelf%2Fold.mp4"])
        answer = DashboardTicketBridgeError.http(status: 0, detail: "offline")
        let offline = await model.stream(file, client)
        XCTAssertNil(offline)
        XCTAssertEqual(model.failedPreviews, [file], "a transport error offers Try again")
        XCTAssertTrue(model.missingPreviews.isEmpty)
        // the preview's download path keeps a host file's marks: they are its stream's
        let preview = await model.preview(file, client)
        XCTAssertNil(preview)
        XCTAssertEqual(model.failedPreviews, [file])
        answer = nil
        let played = await model.stream(file, client)
        XCTAssertNotNil(played)
        XCTAssertTrue(model.failedPreviews.isEmpty && model.missingPreviews.isEmpty)
        // it broke while playing: with no preview, Try again shows and streams it afresh
        model.streamBroke(file)
        XCTAssertEqual(model.failedPreviews, [file])
        let again = await model.stream(file, client)
        XCTAssertNotNil(again)
        XCTAssertTrue(model.failedPreviews.isEmpty)
    }

    /// A listed preview whose stream broke while playing downloads instead.
    func testAPreviewWhoseStreamBrokeDownloadsInstead() async throws {
        let stub = StudioStub()
        stub.answers["GET \(base)/a1b2c3d4e5"] = .success(["ok": true, "film": filmRecord()])
        let model = StudioFilmModel(id: "a1b2c3d4e5")
        await model.reload(stub.client())
        let file = "cuts/working-3f.mp4"
        var client = stub.client()
        var asked = 0
        client.stream = { _, _ in
            asked += 1
            return AVURLAsset(url: URL(fileURLWithPath: "/dev/null"))
        }
        let first = await model.stream(file, client)
        XCTAssertNotNil(first)
        model.streamBroke(file)
        XCTAssertTrue(model.failedPreviews.isEmpty, "the preview is still there to download")
        let next = await model.stream(file, client)
        XCTAssertNil(next)
        XCTAssertEqual(asked, 1)
    }

    func testAPreviewTheFilmStopsListingLosesItsMarkAndIsNotFetched() async throws {
        let stub = StudioStub()
        stub.answers["GET \(base)/a1b2c3d4e5"] = .success(["ok": true, "film": filmRecord()])
        let model = StudioFilmModel(id: "a1b2c3d4e5")
        await model.reload(stub.client())
        var fetched = 0
        let gone = StudioFilmsClient(
            request: { _, _, _ in [:] },
            download: { _, _, _ in
                fetched += 1
                throw DashboardTicketBridgeError.http(status: 404, detail: "gone")
            }
        )
        let missing = await model.preview("cuts/working-3f.mp4", gone)
        XCTAssertNil(missing)
        XCTAssertEqual(model.missingPreviews, ["cuts/working-3f.mp4"])
        XCTAssertEqual(fetched, 1)
        // the film's next record no longer lists that preview
        var unlisted = filmRecord()
        unlisted["previews"] = [String: Any]()
        stub.answers["GET \(base)/a1b2c3d4e5"] = .success(["ok": true, "film": unlisted])
        await model.reload(stub.client())
        let again = await model.preview("cuts/working-3f.mp4", gone)
        XCTAssertNil(again)
        XCTAssertTrue(model.missingPreviews.isEmpty)
        XCTAssertTrue(model.failedPreviews.isEmpty)
        XCTAssertEqual(fetched, 1)
    }

    func testAPreviewThatArrivesAfterTheFilmDroppedItIsNotKept() async throws {
        let stub = StudioStub()
        stub.answers["GET \(base)/a1b2c3d4e5"] = .success(["ok": true, "film": filmRecord()])
        let model = StudioFilmModel(id: "a1b2c3d4e5")
        await model.reload(stub.client())
        let late = LateDownload()
        let shown = Task { await model.preview("cuts/working-3f.mp4", late.client()) }
        while !late.started { await Task.yield() }
        // the film stops listing it, then the download finishes anyway
        var unlisted = filmRecord()
        unlisted["previews"] = [String: Any]()
        stub.answers["GET \(base)/a1b2c3d4e5"] = .success(["ok": true, "film": unlisted])
        await model.reload(stub.client())
        late.finish = true
        let url = await shown.value
        XCTAssertNil(url)
        XCTAssertTrue(model.previews.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: late.file.path))
    }

    func testADownloadStillGoingForAPreviewTheFilmDroppedIsStoppedNotJoined() async throws {
        let stub = StudioStub()
        stub.answers["GET \(base)/a1b2c3d4e5"] = .success(["ok": true, "film": filmRecord()])
        let model = StudioFilmModel(id: "a1b2c3d4e5")
        await model.reload(stub.client())
        let slow = SlowDownload()
        let client = slow.client()
        let watching = Task { await model.preview("cuts/working-3f.mp4", client) }
        while slow.started == 0 { await Task.yield() }
        var unlisted = filmRecord()
        unlisted["previews"] = [String: Any]()
        stub.answers["GET \(base)/a1b2c3d4e5"] = .success(["ok": true, "film": unlisted])
        await model.reload(stub.client())
        // the page asks again for the Cut it shows: nothing to wait for
        let joined = await model.preview("cuts/working-3f.mp4", client)
        XCTAssertNil(joined)
        let first = await watching.value
        XCTAssertNil(first)
        XCTAssertTrue(slow.stopped)
        XCTAssertEqual(slow.started, 1)
        XCTAssertTrue(model.missingPreviews.isEmpty)
        XCTAssertTrue(model.failedPreviews.isEmpty)
    }

    func testAFailedActionStaysSaidThroughALaterRead() async throws {
        let stub = StudioStub()
        stub.answers["GET \(base)/a1b2c3d4e5"] = .success(["ok": true, "film": filmRecord()])
        stub.answers["POST \(base)/a1b2c3d4e5/act"] = .failure(DashboardTicketBridgeError.http(status: 409, detail: "busy"))
        let model = StudioFilmModel(id: "a1b2c3d4e5")
        let client = stub.client()
        await model.reload(client)
        let sent = await model.send(["op": "change", "text": "Warmer"], client)
        XCTAssertFalse(sent)
        let said = try XCTUnwrap(model.actionFailure)
        // the page's poll reads the film fine: the action's failure is still shown
        await model.reload(client)
        XCTAssertNil(model.failure)
        XCTAssertEqual(model.actionFailure, said)
    }

    func testAWithdrawTheComputerBeatSaysSo() async throws {
        let stub = StudioStub()
        stub.answers["GET \(base)/a1b2c3d4e5"] = .success(["ok": true, "film": filmRecord()])
        stub.answers["DELETE \(base)/a1b2c3d4e5/inbox/e1"] = .success(["ok": true, "withdrawn": false])
        let model = StudioFilmModel(id: "a1b2c3d4e5")
        let client = stub.client()
        await model.reload(client)
        let entry = try XCTUnwrap(model.film?.inbox.first { $0.id == "e1" })
        await model.withdraw(entry, client)
        XCTAssertEqual(model.actionFailure, AppLocalization.string("That had already gone to Studio, so it couldn’t be taken back."))
    }

    func testASecondWithdrawWhileTheFirstGoesIsIgnored() async throws {
        let slow = SlowWithdraw()
        let model = StudioFilmModel(id: "a1b2c3d4e5")
        let client = slow.client()
        await model.reload(client)
        let entry = try XCTUnwrap(model.film?.inbox.first { $0.id == "e1" })
        let first = Task { await model.withdraw(entry, client) }
        while slow.deletes == 0 { await Task.yield() }
        // the second tap lands while the first is still on its way
        await model.withdraw(entry, client)
        slow.release = true
        await first.value
        XCTAssertEqual(slow.deletes, 1)
        XCTAssertNil(model.actionFailure)
    }

    func testAnOlderReadAnsweringLastNeverPutsTheOlderFilmBack() async {
        let held = HeldFilmRead()
        let client = held.client()
        let model = StudioFilmModel(id: "a1b2c3d4e5")
        let older = Task { await model.reload(client) }
        while held.calls == 0 { await Task.yield() }
        await model.reload(client)
        XCTAssertEqual(model.film?.online, true)
        held.release = true
        await older.value
        XCTAssertEqual(model.film?.online, true)
    }

    func testAPreviewThatArrivesAfterThePageClosedIsNotKept() async throws {
        let stub = StudioStub()
        stub.answers["GET \(base)/a1b2c3d4e5"] = .success(["ok": true, "film": filmRecord()])
        let model = StudioFilmModel(id: "a1b2c3d4e5")
        await model.reload(stub.client())
        let late = LateDownload()
        let client = late.client()
        let shown = Task { await model.preview("cuts/working-3f.mp4", client) }
        while !late.started { await Task.yield() }
        // The page closes, then the download finishes anyway.
        model.forgetPreviews()
        late.finish = true
        let url = await shown.value
        XCTAssertNil(url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: late.file.path))
        // Opening it again downloads afresh rather than handing back a removed file.
        late.finish = false
        late.started = false
        let again = Task { await model.preview("cuts/working-3f.mp4", client) }
        while !late.started { await Task.yield() }
        late.finish = true
        let fresh = await again.value
        XCTAssertEqual(fresh, late.file)
        try? FileManager.default.removeItem(at: late.file)
    }

    // MARK: - Streaming (Eric 2026-12-16: videos stream everywhere)

    func testAVideoStreamsFromThePreviewOrForAHostFilmFromTheFileItself() async throws {
        let stub = StudioStub()
        var host = filmRecord()
        host["computer"] = StudioFilmsClient.hostComputer
        stub.answers["GET \(base)/a1b2c3d4e5"] = .success(["ok": true, "film": host])
        let model = StudioFilmModel(id: "a1b2c3d4e5")
        await model.reload(stub.client())
        var asked: [String] = []
        var client = stub.client()
        client.stream = { path, filename in
            asked.append("\(path) \(filename)")
            return AVURLAsset(url: URL(fileURLWithPath: "/tmp/\(filename)"))
        }
        // listed: the host's preview, played as it arrives
        let cut = await model.stream("cuts/working-3f.mp4", client)
        XCTAssertNotNil(cut)
        // a clip with no preview yet on a film on the host: the file itself, from Studio's engine
        let clip = await model.stream("shelf/old.mp4", client)
        XCTAssertNotNil(clip)
        XCTAssertTrue(model.playable("shelf/old.mp4"))
        XCTAssertEqual(asked, ["\(base)/a1b2c3d4e5/preview?f=cuts%2Fworking-3f.mp4 working-3f.mp4",
                               "\(base)/a1b2c3d4e5/file?f=shelf%2Fold.mp4 old.mp4"])
        // a master the phone can't open, or a path outside the engine's folders, isn't asked for
        let webm = await model.stream("shelf/take.webm", client)
        XCTAssertNil(webm)
        XCTAssertFalse(model.playable("shelf/take.webm"))
        let outside = await model.stream("film.json", client)
        XCTAssertNil(outside)
        XCTAssertEqual(asked.count, 2)
        // nothing was downloaded whole
        XCTAssertTrue(stub.downloads.isEmpty)
    }

    func testAComputersFilmStreamsOnlyWhatTheHostKeepsAPreviewOf() async throws {
        let stub = StudioStub()
        stub.answers["GET \(base)/a1b2c3d4e5"] = .success(["ok": true, "film": filmRecord()])
        let model = StudioFilmModel(id: "a1b2c3d4e5")
        await model.reload(stub.client())
        var asked = 0
        var client = stub.client()
        client.stream = { _, _ in
            asked += 1
            return nil
        }
        // the host sends files only whole: nil, so the caller downloads it as before
        let whole = await model.stream("cuts/working-3f.mp4", client)
        XCTAssertNil(whole)
        XCTAssertEqual(asked, 1)
        // no preview of the clip, and the film lives on a computer: nothing to stream
        let clip = await model.stream("shelf/old.mp4", client)
        XCTAssertNil(clip)
        XCTAssertFalse(model.playable("shelf/old.mp4"))
        XCTAssertEqual(asked, 1)
    }

    func testAStreamTheHostNoLongerHasIsGone() async throws {
        var client = StudioStub().client()
        client.stream = { _, _ in throw DashboardTicketBridgeError.http(status: 404, detail: "No such preview") }
        do {
            _ = try await client.stream("a1b2c3d4e5", file: "cuts/working-3f.mp4", preview: true)
            XCTFail("expected gone")
        } catch StudioFilmsClient.Failure.gone {
            // expected
        }
    }

    /// Studio over the app closes when another dashboard, or a sign-out behind
    /// it, takes over; a tab of its own stays and reads the new dashboard's
    /// films instead (#4646, #4765).
    @MainActor
    func testStudioOverTheAppClosesWhenTheDashboardBehindItMovesOn() {
        XCTAssertTrue(V2StudioScreen.closesWhenBehindChanges(inTab: false))
        XCTAssertFalse(V2StudioScreen.closesWhenBehindChanges(inTab: true))
    }

    func testTheEngineServesOnlyItsOwnFolders() {
        XCTAssertTrue(StudioFilmsClient.isHostFile("shelf/a.mp4"))
        XCTAssertTrue(StudioFilmsClient.isHostFile("cuts/working-3f.mp4"))
        XCTAssertTrue(StudioFilmsClient.isHostFile("renders/s1/v2.mov"))
        XCTAssertFalse(StudioFilmsClient.isHostFile("film.json"))
        XCTAssertFalse(StudioFilmsClient.isHostFile("shelf/../film.json"))
        XCTAssertFalse(StudioFilmsClient.isHostFile("shelf//a.mp4"))
        XCTAssertFalse(StudioFilmsClient.isHostFile("inbox/a.mp4"))
    }
}
