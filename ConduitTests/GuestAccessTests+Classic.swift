import XCTest
@testable import Conduit

extension GuestAccessTests {
    @MainActor
    func testClassicUsesCurrentGrantAndOnlyFinalReply() async throws {
        let marker = String(repeating: "a", count: 64)
        let (session, mailbox, _, _) = try sessionFixture(respond: { opened in
            if opened.kind == "guest.bots" {
                return Self.ok(opened, .obj(["bots": .array([.obj(["id": .string("furina"), "name": .string("Furina")])]),
                                             "classic": .string(marker)]))
            }
            guard opened.kind == "guest.classic", let turn = opened.body["turn"] else { return [] }
            return Self.ok(opened, .obj(["turn": turn, "chat": .string("c_new_1")]))
                + [("guest.stream", .obj(["turn": turn, "n": .int(0), "items": .array([.obj(["t": .string("delta"), "text": .string("partial")])])])),
                   ("guest.done", .obj(["turn": turn, "n": .int(1), "part": .int(0), "parts": .int(1), "text": .string("Hello"), "usage": .obj([:])]))]
        })
        session.start()
        defer { session.stop() }
        let bot = GuestBot(id: "furina", name: "Furina")
        let model = GuestChatModel(session: session, bot: bot, chat: nil)
        let binding = try await session.classicGrant(bot: bot.id)
        let reply = try await model.classicReply("Dinner?", marker: binding)
        XCTAssertEqual(reply, "Hello")
        XCTAssertEqual(model.chat, "c_new_1")
        XCTAssertEqual(mailbox.sent.first?.opened.body["classic_bot"]?.string, bot.id)
        let body = try XCTUnwrap(mailbox.sent.last?.opened.body)
        XCTAssertEqual(body["classic"]?.string, marker)
        XCTAssertEqual(body["text"]?.string, "Dinner?")
        XCTAssertNil(body["voice"])
        XCTAssertNil(body["files"])
    }

    @MainActor
    func testClassicStoppedTurnSkipsReadbackAndKeepsTheChat() async throws {
        let (session, _, _, _) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.classic", let turn = opened.body["turn"] else { return [] }
            return Self.ok(opened, .obj(["turn": turn, "chat": .string("c_stopped")]))
                + [("guest.failed", .obj(["turn": turn, "n": .int(0), "code": .string("stopped")]))]
        })
        session.start()
        defer { session.stop() }
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: nil)
        let reply = try await model.classicReply("Dinner?", marker: String(repeating: "a", count: 64))
        XCTAssertTrue(reply.isEmpty)
        XCTAssertEqual(model.chat, "c_stopped")
        XCTAssertNil(model.runningTurn)
    }

    @MainActor
    func testClassicNeedsGuestCredentialsBeforePosting() async throws {
        var access = try Self.access()
        access.sendToken = nil
        let (session, mailbox, _, _) = try sessionFixture(access: access)
        session.start()
        defer { session.stop() }
        do {
            _ = try await session.classicGrant(bot: "furina")
            XCTFail("A dashboard must not substitute for a missing guest token")
        } catch let error as GuestRequestError { XCTAssertEqual(error.code, "revoked") }
        XCTAssertTrue(mailbox.sent.isEmpty)
    }

    @MainActor
    func testClassicCannotUseCachedBotOnOldOrRemovedGrant() async throws {
        for present in [true, false] {
            let (session, mailbox, _, _) = try sessionFixture(respond: { opened in
                let bot = GuestJSON.obj(["id": .string("furina"), "name": .string("Furina")])
                return Self.ok(opened, present ? .obj(["bots": .array([bot])]) :
                    .obj(["bots": .array([]), "classic": .string(String(repeating: "b", count: 64))]))
            })
            session.start()
            defer { session.stop() }
            do {
                _ = try await session.classicGrant(bot: "furina")
                XCTFail("A missing grant or unsupported host must not admit a call")
            } catch let error as GuestRequestError { XCTAssertEqual(error.code, "unavailable") }
            XCTAssertEqual(mailbox.sent.map { $0.opened.kind }, ["guest.bots"])
        }
    }
}