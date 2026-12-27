//
//  GuestAccessTests+Files.swift
//  ConduitTests
//
//  Guest access stage 3 (docs/superpowers/plans/2026-12-19-guest-access-stage-3-app.md):
//  protocol v3 bodies against the plugin's vectors (every vector also seals
//  byte for byte in testSealMatchesEveryVector), uploads, downloads, page and
//  done files and cards, and sends with files and a voice message.
//

import CryptoKit
import XCTest
@testable import Conduit

extension GuestAccessTests {
    static func vectorBody(_ kind: String, where match: (GuestJSON) -> Bool = { _ in true }) throws -> GuestJSON {
        let cases = try XCTUnwrap(try vectors()["envelopes"]?.array)
        return try XCTUnwrap(cases.first { $0["kind"]?.string == kind && match($0["body"] ?? .null) }?["body"])
    }

    /// The members of `ours` and `theirs`, req left out (each request makes its own).
    func assertSameBody(_ ours: GuestJSON?, _ theirs: GuestJSON, file: StaticString = #filePath, line: UInt = #line) {
        let strip = { (json: GuestJSON?) in json?.setting("req", .null) ?? .null }
        XCTAssertTrue(strip(ours).sameValue(as: strip(theirs)), "\(strip(ours).text()) vs \(strip(theirs).text())", file: file, line: line)
    }

    // MARK: - Protocol

    func testUploadIDShape() {
        let id = GuestFilesProtocol.newUploadID(now: Date(timeIntervalSince1970: 1_797_600_000))
        XCTAssertTrue(RoomEnvelope.matches(id, "^[0-9]{8}-[0-9a-f]{32}$"), id)
        XCTAssertTrue(id.hasPrefix("20261218-") || id.hasPrefix("20261219-"), id)
        XCTAssertTrue(GuestFilesProtocol.isUploadID(id))
    }

    func testChunkCount() {
        XCTAssertEqual(GuestFilesProtocol.chunkCount(size: 0), 1)
        XCTAssertEqual(GuestFilesProtocol.chunkCount(size: 98_304), 1)
        XCTAssertEqual(GuestFilesProtocol.chunkCount(size: 98_305), 2)
    }

    func testFileNamesAreMadeSafe() {
        XCTAssertFalse(GuestFilesProtocol.isFileName("a/b.png"))
        XCTAssertFalse(GuestFilesProtocol.isFileName("x\u{202E}gnp.exe"))
        XCTAssertEqual(GuestFilesProtocol.safeName("../menu.jpg"), ".._menu.jpg")
        XCTAssertEqual(GuestFilesProtocol.safeName(""), "file")
    }

    /// The owner refuses what the plugin's `_name_ok` refuses, so the app sends none of it.
    func testNamesTheOwnerWouldRefuseAreCleaned() {
        let name = GuestFilesProtocol.safeName("Eric's: plan?.pdf")
        XCTAssertEqual(name, "Eric_s_ plan_.pdf")
        XCTAssertTrue(GuestFilesProtocol.isFileName(name))
        for bad in ["a*b", "a\"b", "a`b", "a<b>", "a|b", "a\u{200B}b", "a\u{2028}b", "C:x"] {
            XCTAssertFalse(GuestFilesProtocol.isFileName(bad), bad)
            XCTAssertTrue(GuestFilesProtocol.isFileName(GuestFilesProtocol.safeName(bad)), bad)
        }
        // 100 CJK characters are 300 UTF-8 bytes: cut to 255, keeping the extension.
        let long = GuestFilesProtocol.safeName(String(repeating: "\u{6587}", count: 100) + ".pdf")
        XCTAssertLessThanOrEqual(long.utf8.count, 255)
        XCTAssertTrue(long.hasSuffix(".pdf"))
        XCTAssertTrue(GuestFilesProtocol.isFileName(long))
        XCTAssertFalse(GuestFilesProtocol.isFileName(String(repeating: "\u{6587}", count: 100)))
    }

    func testStageTwoRecordsStillDecode() throws {
        let json = """
        [{"ownerInbox":"\(try Self.keys("owner").inbox)","ownerName":"Eric","mailbox":"https://rooms.milim.dev",
          "ownerSign":"\(try Self.keys("owner").signPublic.base64EncodedString())",
          "ownerSeal":"\(try Self.keys("owner").sealPublic.base64EncodedString())",
          "keys":\(String(data: try JSONEncoder().encode(try Self.keys("guest")), encoding: .utf8)!),
          "deviceID":"dev_owner","laneToken":"lane-token-0123456789","bots":[{"id":"furina","name":"Furina"}],
          "cursor":0,"openTurns":[{"turn":"t1","chat":"c1","bot":"furina","text":"Hi","lastContiguous":-1,"sentAt":0}]}]
        """
        let decoded = try JSONDecoder().decode([GuestAccess].self, from: Data(json.utf8))
        XCTAssertEqual(decoded.first?.features, [])
        XCTAssertNil(decoded.first?.pushKid)
        XCTAssertNil(decoded.first?.bots.first?.avatar)
        XCTAssertNil(decoded.first?.openTurns.first?.files)
    }

    func testBotsReplyCarriesAvatarsAndFeatures() throws {
        let reply = try Self.vectorBody("guest.reply") { $0["data"]?["bots"]?.array?.first?["avatar"] != nil }
        let bots = try XCTUnwrap(reply["data"]?["bots"]?.array).compactMap(GuestBot.init(json:))
        XCTAssertEqual(bots.first?.avatar?.file, "f.1b2c3d4e5f6071821b2c3d4e5f607182")
        XCTAssertEqual(bots.first?.avatar?.revision, "png:1766145600000000000:2048")
        let welcome = try Self.vectorBody("guest.welcome")
        XCTAssertEqual(welcome["features"]?.array?.compactMap(\.string), ["files", "push"])
    }

    @MainActor
    func testUploadChunkMatchesTheVector() async throws {
        let (session, mailbox, _, _) = try sessionFixture()
        let vector = try Self.vectorBody("guest.upload")
        try await session.uploadChunk(upload: XCTUnwrap(vector["upload"]?.string), name: XCTUnwrap(vector["name"]?.string),
                                      size: XCTUnwrap(vector["size"]?.int), sha256: XCTUnwrap(vector["sha256"]?.string),
                                      i: 0, of: 1, data: Data("menu".utf8))
        XCTAssertEqual(mailbox.kinds, ["guest.upload"])
        assertSameBody(mailbox.sent.first?.opened.body, vector)
    }

    @MainActor
    func testAttachMatchesTheVector() async throws {
        let (session, mailbox, _, _) = try sessionFixture(respond: { opened in
            opened.kind == "guest.attach" ? Self.ok(opened, .obj(["missing": .array([.int(1), .int(2)])])) : []
        })
        session.start()
        defer { session.stop() }
        let vector = try Self.vectorBody("guest.attach")
        let state = try await session.attach(upload: XCTUnwrap(vector["upload"]?.string))
        XCTAssertEqual(state, .missing([1, 2]))
        assertSameBody(mailbox.sent.first?.opened.body, vector)
    }

    /// A malformed attach reply with no `missing` array isn't taken as fully stored.
    @MainActor
    func testAMalformedAttachReplyWithoutMissingIsRefused() async throws {
        let (session, _, _, _) = try sessionFixture(respond: { opened in
            opened.kind == "guest.attach" ? Self.ok(opened, .obj(["stored": .bool(false)])) : []
        })
        session.start()
        defer { session.stop() }
        do {
            _ = try await session.attach(upload: "u_malformed")
            XCTFail("attached")
        } catch let error as GuestRequestError {
            XCTAssertEqual(error.code, "unavailable")
        }
    }

    @MainActor
    func testARefusedChunkIsSaidByItsAttach() async throws {
        let (session, _, _, _) = try sessionFixture(respond: { opened in
            if opened.kind == "guest.upload" {
                return [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false), "code": .string("upload_budget")]))]
            }
            return opened.kind == "guest.attach" ? Self.ok(opened, .obj(["missing": .array([.int(0)])])) : []
        })
        session.start()
        defer { session.stop() }
        let upload = GuestFilesProtocol.newUploadID()
        try await session.uploadChunk(upload: upload, name: "a.png", size: 1, sha256: "00", i: 0, of: 1, data: Data([1]))
        try await Task.sleep(nanoseconds: 100_000_000)
        do {
            _ = try await session.attach(upload: upload)
            XCTFail("attached")
        } catch let error as GuestRequestError {
            XCTAssertEqual(error.code, "upload_budget")
        }
    }

    @MainActor
    func testFileRequestMatchesTheVectorAndItsChunksOpen() async throws {
        let head = try Self.vectorBody("guest.reply") { $0["data"]?["sha256"] != nil }
        let chunks = try XCTUnwrap(try Self.vectors()["envelopes"]?.array).filter { $0["kind"]?.string == "guest.chunk" }.compactMap { $0["body"] }
        let (session, mailbox, _, _) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.file", let req = opened.body["req"] else { return [] }
            return Self.ok(opened, head["data"] ?? .null) + chunks.map { ("guest.chunk", $0.setting("req", req)) }
        })
        session.start()
        defer { session.stop() }
        let vector = try Self.vectorBody("guest.file")
        let (answer, window) = try await session.fileWindow(offer: XCTUnwrap(vector["file"]?.string), from: 0)
        assertSameBody(mailbox.sent.first?.opened.body, vector)
        XCTAssertEqual(answer.of, 2)
        XCTAssertEqual(window.keys.sorted(), [0, 1])
        let whole = (window[0] ?? Data()) + (window[1] ?? Data())
        XCTAssertEqual(whole.count, answer.size)
        XCTAssertEqual(SHA256.hash(data: whole).map { String(format: "%02x", $0) }.joined(), answer.sha256)
    }

    /// An owner's reply whose window can't be (from past of, of that doesn't fit size) is refused, never a crash.
    @MainActor
    func testAFileReplyOutOfRangeIsUnavailable() async throws {
        let head = try Self.vectorBody("guest.reply") { $0["data"]?["sha256"] != nil }
        for (key, value) in [("from", GuestJSON.int(2)), ("from", .int(Int.max)), ("from", .int(-1)), ("of", .int(1)), ("of", .int(Int.max))] {
            let data = try XCTUnwrap(head["data"]).setting(key, value)
            let (session, _, _, _) = try sessionFixture(respond: { opened in opened.kind == "guest.file" ? Self.ok(opened, data) : [] })
            session.start()
            defer { session.stop() }
            do {
                _ = try await session.fileWindow(offer: "f." + String(repeating: "a", count: 32), from: 0)
                XCTFail("\(key) \(value) read")
            } catch let error as GuestRequestError {
                XCTAssertEqual(error.code, "unavailable")
            }
        }
    }

    @MainActor
    func testSendWithAFileAndAVoiceMessageMatchesTheVector() async throws {
        let (session, mailbox, _, _) = try sessionFixture(respond: { opened in
            opened.kind == "guest.send" ? Self.ok(opened, .obj(["turn": opened.body["turn"] ?? .null, "chat": .string("20261219_120000_abcd")])) : []
        })
        session.start()
        defer { session.stop() }
        let vector = try Self.vectorBody("guest.send") { $0["files"] != nil }
        let files = [GuestUploadRef(upload: "20261219-0123456789abcdef0123456789abcdef", name: "Luca’s menu.jpg")]
        let voice = GuestVoiceRef(upload: "20261219-fedcba9876543210fedcba9876543210", name: "voice.m4a", words: "Is this one good?")
        let sent = try await session.send(chat: "20261219_120000_abcd", bot: nil, text: "", files: files, voice: voice)
        let body = try XCTUnwrap(mailbox.sent.first?.opened.body)
        XCTAssertEqual(body["zone"]?.string, TimeZone.current.identifier)
        assertSameBody(body.setting("turn", .string("turn_0000000c")).setting("zone", .null).setting("rings", .null), vector.setting("zone", .null).setting("rings", .null))
        XCTAssertEqual(session.sentTurns[sent.turn]?.files, files)
        XCTAssertEqual(session.sentTurns[sent.turn]?.voice, voice)
    }

    @MainActor
    func testARetryNamesTheSameUploads() async throws {
        let (session, mailbox, _, _) = try sessionFixture(respond: { opened in
            opened.kind == "guest.send" ? Self.ok(opened, .obj(["turn": opened.body["turn"] ?? .null, "chat": .string("c_1")])) : []
        })
        session.start()
        defer { session.stop() }
        let files = [GuestUploadRef(upload: GuestFilesProtocol.newUploadID(), name: "menu.png")]
        let first = try await session.send(chat: "c_1", bot: "furina", text: "", files: files)
        _ = try await session.send(chat: "c_1", bot: "furina", text: "", retryOf: first.turn)
        let retried = try XCTUnwrap(mailbox.sent.last?.opened.body)
        XCTAssertEqual(retried["retry_of"]?.string, first.turn)
        XCTAssertEqual(retried["files"]?.array?.first?["upload"]?.string, files[0].upload)
    }

    @MainActor
    func testPushRequestMatchesTheVector() async throws {
        let (session, mailbox, _, _) = try sessionFixture(respond: { opened in
            opened.kind == "guest.push" ? Self.ok(opened, .obj(["push": .bool(true), "gateway_id": .string("gw-1")])) : []
        })
        session.start()
        defer { session.stop() }
        let vector = try Self.vectorBody("guest.push")
        let gateway = try await session.registerPush(relayURL: URL(string: "https://push.milim.dev")!, code: "ABCDE-FGHIJ",
                                                     installationID: "inst_0123456789", kid: "0123456789abcdef0123456789abcdef",
                                                     secret: XCTUnwrap(Data(base64URL: "a2tra2tra2tra2tra2tra2tra2tra2tra2tra2tra2s")))
        XCTAssertEqual(gateway, "gw-1")
        assertSameBody(mailbox.sent.first?.opened.body, vector)
    }

    // MARK: - Pages and replies

    @MainActor
    func testPageMessageWithFilesCardsAndMissingPictures() async throws {
        let (session, _, _, _) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.page" else { return [] }
            return Self.ok(opened, .obj(["messages": .array([.obj([
                "id": .int(1), "role": .string("assistant"), "text": .string("Here"), "at": .int(1_797_600_000),
                "files": .array([.obj(["file": .string("f." + String(repeating: "a", count: 32)), "name": .string("chart.png"),
                                       "size": .int(10), "mime": .string("image/png"), "kind": .string("image")])]),
                "cards": .obj(["markdown": .string("**Steps:** 9,000"), "next": .array([.string("Show me more")])]),
                "missing_pictures": .int(2),
            ])]), "more": .bool(false)]))
        })
        session.start()
        defer { session.stop() }
        let page = try await session.page(chat: "c_1")
        let message = try XCTUnwrap(page.messages.first)
        XCTAssertEqual(message.files.map(\.name), ["chart.png"])
        XCTAssertEqual(message.files.first?.kind, .image)
        XCTAssertEqual(message.cards?.next, ["Show me more"])
        XCTAssertEqual(message.cards?.markdown, "**Steps:** 9,000")
        XCTAssertEqual(message.missingPictures, 2)
    }

    func testDoneLastPartCarriesFilesAndCards() throws {
        let body = try Self.vectorBody("guest.done") { $0["files"] != nil }
        var transcript = GuestTranscript(turn: try XCTUnwrap(body["turn"]?.string))
        transcript.place(kind: "guest.done", body: body)
        XCTAssertEqual(transcript.files.count, 1)
        XCTAssertEqual(transcript.files.first?.kind, .image)
        XCTAssertNotNil(transcript.cards)
    }

    /// A bot's file named as the owner's folder names it still reads, though a guest couldn't send that name.
    func testABotsFileKeepsANameGuestsCantSend() throws {
        let file = try XCTUnwrap(GuestFile(json: .obj(["file": .string("f." + String(repeating: "c", count: 32)),
                                                       "name": .string("Eric's chart?.png"), "size": .int(3), "mime": .string("image/png")])))
        XCTAssertEqual(file.name, "Eric's chart?.png")
        XCTAssertEqual(file.kind, .image)
    }

    /// Five pictures and two the owner couldn't offer: every tile shows, four to a grid.
    @MainActor
    func testEveryPictureShowsPastTheFourth() throws {
        let pictures = try (0..<5).map { i in
            try XCTUnwrap(GuestFile(json: .obj(["file": .string("f." + String(repeating: String(i), count: 32)),
                                                "name": .string("p\(i).png"), "size": .int(3), "mime": .string("image/png")])))
        }
        let groups = GuestFilesView.pictureGroups(pictures, missing: 2)
        XCTAssertEqual(groups.map(\.count), [4, 3])
        XCTAssertEqual(groups.flatMap { $0 }.count, 7)
        XCTAssertEqual(groups[1].last, "missing:1")
        // Placeholders stop at the 64 a page reads.
        XCTAssertEqual(GuestFilesView.pictureGroups([], missing: 65).flatMap { $0 }.count, 64)
    }

    /// A card the plugin's schema keeps draws as Conduit's own card.
    func testGuestCardsDrawSchemaCards() throws {
        let stat = GuestJSON.obj(["label": .string("Steps"), "value": .string("9,000")])
        let cards = try XCTUnwrap(GuestCards(.obj(["cards": .array([.obj(["type": .string("stats"), "title": .string("Today"),
                                                                           "stats": .array([stat])])])])))
        XCTAssertEqual(cards.richCards.count, 1)
    }

    func testDoneFilesComeFromTheLastPartOnly() {
        var transcript = GuestTranscript(turn: Self.turn)
        let file = GuestJSON.array([.obj(["file": .string("f." + String(repeating: "b", count: 32)), "name": .string("a.pdf"),
                                          "size": .int(3), "mime": .string("application/pdf"), "kind": .string("file")])])
        transcript.place(kind: "guest.done", body: Self.done(2, "c", part: 2, parts: 3).setting("files", file))
        transcript.place(kind: "guest.done", body: Self.done(0, "a", part: 0, parts: 3).setting("files", .array([])))
        transcript.place(kind: "guest.done", body: Self.done(1, "b", part: 1, parts: 3))
        XCTAssertEqual(transcript.text, "abc")
        XCTAssertEqual(transcript.files.map(\.name), ["a.pdf"])
    }
}
