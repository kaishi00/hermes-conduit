import XCTest
@testable import Conduit

/// A gateway DM's inbound rows take their writer's name; everything the
/// evidence doesn't cover — the operator's own rows, groups, sessions from
/// before Hermes kept an origin — stays unlabelled rather than guessed
/// (InboundDMAuthor).
@MainActor
final class InboundDMAuthorTests: XCTestCase {
    /// A session row as the dashboard listing sends one: `origin_json` is
    /// the column's unparsed text, and the row repeats `chat_type`.
    private func session(
        origin: AnyCodable? = .string(
            #"{"platform": "mattermost", "user_name": "cora", "chat_type": "dm", "user_id": "u1", "chat_id": "c1"}"#
        ),
        chatType: String? = "dm",
        source: String = "mattermost"
    ) -> SessionSummary? {
        var row: [String: AnyCodable] = [
            "id": .string("s1"), "title": .string("cora"), "source": .string(source),
            "user_id": .string("u1"), "display_name": .string("cora")
        ]
        if let origin { row["origin_json"] = origin }
        if let chatType { row["chat_type"] = .string(chatType) }
        return MessageNormalizer.normalizeSessions(.array([.object(row)]), profile: "morgan").first
    }

    private func messages(_ rows: [[String: AnyCodable]]) -> [ChatMessage] {
        MessageNormalizer.normalizeMessages(rows.map { .object($0) })
    }

    private func userRow(metadata: AnyCodable?, content: String = "the board is green") -> [String: AnyCodable] {
        var row: [String: AnyCodable] = [
            "id": .number(7), "role": .string("user"), "content": .string(content)
        ]
        if let metadata { row["display_metadata"] = metadata }
        return row
    }

    func testADMsInboundRowIsLabelledWithItsWriter() throws {
        let chat = try XCTUnwrap(session())
        XCTAssertEqual(chat.inboundDMAuthor, "cora")
        let rows = messages([
            userRow(metadata: .null),
            userRow(metadata: .object([:]), content: "and the tests pass"),
            ["id": .number(9), "role": .string("assistant"), "content": .string("Good."),
             "display_metadata": .null]
        ])
        XCTAssertEqual(rows.map { InboundDMAuthor.label(for: $0, dmAuthor: chat.inboundDMAuthor) },
                       ["cora", "cora", nil], "inbound rows only; the reply is the profile's own")
    }

    func testAnOriginSentParsedReadsTheSame() {
        let chat = session(origin: .object([
            "platform": .string("telegram"), "user_name": .string("  Atlas "),
            "chat_type": .string("DM")
        ]), chatType: "dm", source: "telegram")
        XCTAssertEqual(chat?.inboundDMAuthor, "Atlas")
    }

    func testSessionChatTypeCannotSupplyMissingOriginChatType() {
        let chat = session(origin: .object([
            "platform": .string("mattermost"), "user_name": .string("cora")
        ]), chatType: "dm")
        XCTAssertNil(chat?.inboundDMAuthor)
    }

    func testTheOperatorsOwnRowsStayUnlabelled() throws {
        let chat = try XCTUnwrap(session())
        let rows = messages([
            userRow(metadata: .object(["submission_id": .string("sub-1")])),
            // An older backend's unparsed metadata marks its own the same way.
            userRow(metadata: .string(#"{"submission_id": "sub-2"}"#), content: "ship it"),
            userRow(metadata: .object(["_queued_prompt": .bool(true)]), content: "then tag it"),
            // Several of the operator's messages run as one turn.
            userRow(metadata: .object(["submission_ids": .array([.string("sub-3"), .string("sub-4")])]), content: "both")
        ])
        XCTAssertEqual(rows.map(\.operatorSubmitted), [true, true, true, true])
        XCTAssertEqual(rows.map { InboundDMAuthor.label(for: $0, dmAuthor: chat.inboundDMAuthor) },
                       [nil, nil, nil, nil], "a queued prompt was a client's too, however it was kept")
        // The offline copy keeps no queued mark, so the evidence says it.
        let queued = try XCTUnwrap(OfflineCachedMessage(rows[2])).chatMessage
        XCTAssertNil(InboundDMAuthor.label(for: queued, dmAuthor: chat.inboundDMAuthor))
        // A typed row is a client's own writing even with no submission kept.
        var steer = ChatMessage(id: "s", role: .user, content: "stop", timestamp: "",
                                displayKind: ChatMessage.steerDisplayKind)
        steer.operatorSubmitted = false
        XCTAssertNil(InboundDMAuthor.label(for: steer, dmAuthor: chat.inboundDMAuthor))
    }

    func testAGroupOrChannelIsNeverGivenOneName() throws {
        for shape in ["group", "channel", "thread", "private"] {
            let chat = try XCTUnwrap(session(
                origin: .string(
                    #"{"platform": "mattermost", "user_name": "cora", "chat_type": "\#(shape)"}"#
                ),
                chatType: shape
            ))
            XCTAssertNil(chat.inboundDMAuthor, shape)
            let row = try XCTUnwrap(messages([userRow(metadata: .null)]).first)
            XCTAssertNil(InboundDMAuthor.label(for: row, dmAuthor: chat.inboundDMAuthor), shape)
        }
        // A DM that became a group: the origin and the row disagree, so
        // neither is trusted with a name.
        XCTAssertNil(session(chatType: "group")?.inboundDMAuthor)
    }

    func testLegacyAndAmbiguousSessionsStayUnlabelled() throws {
        // No origin at all: a session from before Hermes kept one, or a
        // listing that doesn't carry it. `display_name` and `user_id` on
        // the row are not a writer.
        XCTAssertNil(session(origin: nil)?.inboundDMAuthor)
        XCTAssertNil(session(origin: .null)?.inboundDMAuthor)
        XCTAssertNil(session(origin: .string("not json"))?.inboundDMAuthor)
        XCTAssertNil(session(origin: .string(
            #"{"platform": "mattermost", "chat_type": "dm", "user_id": "u1"}"#
        ))?.inboundDMAuthor, "a bare user id is not a name")
        XCTAssertNil(session(origin: .string(
            #"{"platform": "cli", "user_name": "cora", "chat_type": "dm"}"#
        ), source: "cli")?.inboundDMAuthor, "a local origin is the operator")
        XCTAssertNil(session(origin: .string(
            #"{"user_name": "cora", "chat_type": "dm"}"#
        ))?.inboundDMAuthor, "no platform named, no gateway proven")

        // And in a proven DM, a row whose payload carried no
        // `display_metadata` to check (a resume row, an older gateway) is
        // not labelled on missing evidence.
        let chat = try XCTUnwrap(session())
        let row = try XCTUnwrap(messages([userRow(metadata: nil)]).first)
        XCTAssertNil(row.operatorSubmitted)
        XCTAssertNil(InboundDMAuthor.label(for: row, dmAuthor: chat.inboundDMAuthor))
        let unreadable = try XCTUnwrap(messages([userRow(metadata: .string("{broken"))]).first)
        XCTAssertNil(InboundDMAuthor.label(for: unreadable, dmAuthor: chat.inboundDMAuthor))
        // Nor is a row of a kind Conduit doesn't know, which still shows.
        var future = userRow(metadata: .null)
        future["display_kind"] = .string("future_kind")
        let unknown = try XCTUnwrap(messages([future]).first)
        XCTAssertNil(unknown.operatorSubmitted)
        XCTAssertNil(InboundDMAuthor.label(for: unknown, dmAuthor: chat.inboundDMAuthor))
    }

    func testTheEvidenceSurvivesTheOfflineCopy() throws {
        let row = try XCTUnwrap(messages([userRow(metadata: .null)]).first)
        let kept = try XCTUnwrap(OfflineCachedMessage(row))
        XCTAssertEqual(kept.chatMessage.operatorSubmitted, false)
        XCTAssertEqual(kept.chatMessage, row, "a row Hermes sends again equals the copy's")
    }
}
