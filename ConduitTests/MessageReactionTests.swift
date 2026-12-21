import Foundation
import XCTest
@testable import Conduit

/// Tapback reactions: history parsing, the agent's live `message.reaction`
/// event, and the optimistic `message.react` flow. An extension of an
/// existing class so CI's shard timings need no new entry.
extension MessageNormalizerTests {

    private func rows(_ json: String) -> [AnyCodable] {
        guard let data = json.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            XCTFail("Invalid JSON: \(json)")
            return []
        }
        return array.map { AnyCodable.from($0) }
    }

    private func makeReactionAppState() -> AppState {
        let defaults = makeScratchDefaults("MessageReactionTests")
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        appState.activeSessionId = "sess-react"
        return appState
    }

    // MARK: - History

    func testReactionHistoryResumeRowCarriesRowIdAndReactions() {
        let messages = MessageNormalizer.normalizeMessages(rows(#"""
        [
          {"role": "user", "text": "Ship it?", "row_id": 41,
           "display_metadata": {"reactions": [{"emoji": "👍", "author": "agent", "at": 1700000000.5}]}},
          {"role": "assistant", "text": "Shipped.", "row_id": 42,
           "display_metadata": {"reactions": [{"emoji": "❤️", "author": "user"}]}}
        ]
        """#))

        XCTAssertEqual(messages.map(\.rowId), [41, 42])
        // Spelled as the stored row's `id` is, so a refresh switching between
        // the two sources keeps the transcript's rows (#1648).
        let stored = MessageNormalizer.normalizeMessages(rows(#"""
        [{"id": 41, "role": "user", "content": "Ship it?"}, {"id": 42, "role": "assistant", "content": "Shipped."}]
        """#))
        XCTAssertEqual(messages.map(\.id), stored.map(\.id))
        // `row_id` names the stored row even beside another id.
        let both = MessageNormalizer.normalizeMessages(rows(#"""
        [{"id": "msg-a", "message_id": "m-1", "role": "user", "text": "Ship it?", "row_id": 41}]
        """#))
        XCTAssertEqual(both.map(\.id), [stored[0].id])
        XCTAssertEqual(AppState.durablePersistedRowID(from: ["id": "msg-a", "row_id": 41]), stored[0].id)
        XCTAssertEqual(AppState.durablePersistedRowID(from: ["id": 41, "row_id": true]), stored[0].id)
        XCTAssertEqual(messages[0].reactions, [MessageReaction(emoji: "👍", author: "agent", at: 1700000000.5)])
        XCTAssertEqual(messages[1].reactions, [MessageReaction(emoji: "❤️", author: "user", at: nil)])
    }

    func testReactionHistoryRestRowUsesNumericIdAndStringMetadata() {
        let messages = MessageNormalizer.normalizeMessages(rows(#"""
        [
          {"id": 7, "role": "assistant", "content": "Hi",
           "display_metadata": "{\"reactions\": [{\"emoji\": \"😂\", \"author\": \"user\"}, {\"author\": \"agent\"}]}"}
        ]
        """#))

        XCTAssertEqual(messages.first?.rowId, 7)
        XCTAssertEqual(messages.first?.reactions.map(\.emoji), ["😂"], "An entry without an emoji is skipped")
    }

    func testReactionHistoryRowWithoutDurableIdHasNone() {
        let messages = MessageNormalizer.normalizeMessages(rows(#"""
        [
          {"id": "msg-abc", "role": "assistant", "content": "Hi"},
          {"role": "assistant", "content": "Again", "display_metadata": {"reactions": "nope"}}
        ]
        """#))

        XCTAssertEqual(messages.map(\.rowId), [nil, nil])
        XCTAssertEqual(messages.map(\.reactions), [[], []])
    }

    // MARK: - Tapback rules

    func testReactionTapbackRulesMatchHermes() {
        let agent = MessageReaction(emoji: "👍", author: "agent", at: 1)
        let picked = MessageReaction.applying("❤️", author: "user", to: [agent], at: 2)
        XCTAssertEqual(picked, [agent, MessageReaction(emoji: "❤️", author: "user", at: 2)])

        let replaced = MessageReaction.applying("😂", author: "user", to: picked, at: 3)
        XCTAssertEqual(replaced, [agent, MessageReaction(emoji: "😂", author: "user", at: 3)])

        XCTAssertEqual(MessageReaction.applying("😂", author: "user", to: replaced), [agent], "Same emoji retracts")
        XCTAssertEqual(MessageReaction.applying(nil, author: "user", to: replaced), [agent], "Nil clears")
    }

    func testReactionChipsGroupSharedEmoji() {
        let groups = MessageReactionChips.groups(for: [
            MessageReaction(emoji: "👍", author: "agent", at: nil),
            MessageReaction(emoji: "❤️", author: "user", at: nil),
            MessageReaction(emoji: "👍", author: "user", at: nil)
        ])
        XCTAssertEqual(groups, [
            .init(emoji: "👍", count: 2, includesUser: true, includesOthers: true),
            .init(emoji: "❤️", count: 1, includesUser: true, includesOthers: false)
        ])
    }

    // MARK: - Live event

    func testReactionEventParses() {
        let event = StreamEventParser.parse(params: AnyCodable.from([
            "type": "message.reaction",
            "session_id": "sess-react",
            "payload": [
                "row_id": 12,
                "role": "user",
                "reactions": [["emoji": "👍", "author": "agent"]]
            ] as [String: Any]
        ] as [String: Any]))
        guard case .messageReaction(let sessionId, let rowId, let reactions, let role) = event else {
            return XCTFail("Expected messageReaction, got \(String(describing: event))")
        }
        XCTAssertEqual(sessionId, "sess-react")
        XCTAssertEqual(rowId, 12)
        XCTAssertEqual(role, "user")
        XCTAssertEqual(reactions.map(\.emoji), ["👍"])

        let missingRow = StreamEventParser.parse(params: AnyCodable.from([
            "type": "message.reaction",
            "session_id": "sess-react",
            "payload": ["reactions": []] as [String: Any]
        ] as [String: Any]))
        XCTAssertNil(missingRow, "A reaction with no row can't be placed")
    }

    func testReactionEventPaintsByRowIdThenNewestLiveRow() {
        let appState = makeReactionAppState()
        appState.messages = [
            ChatMessage(id: "u1", role: .user, content: "First", timestamp: "1", rowId: 5),
            ChatMessage(id: "a1", role: .assistant, content: "Reply", timestamp: "2", rowId: 6),
            ChatMessage(id: "local-u2", role: .user, content: "Second", timestamp: "3")
        ]
        let thumbs = [MessageReaction(emoji: "👍", author: "agent", at: nil)]

        appState.handleStreamEvent(.messageReaction(sessionId: "sess-react", rowId: 5, reactions: thumbs, role: "user"))
        XCTAssertEqual(appState.messages[0].reactions, thumbs)
        XCTAssertEqual(appState.messages[2].reactions, [])

        appState.handleStreamEvent(.messageReaction(sessionId: "sess-react", rowId: 9, reactions: thumbs, role: "user"))
        XCTAssertEqual(appState.messages[2].rowId, 9, "The live row learns its durable id")
        XCTAssertEqual(appState.messages[2].reactions, thumbs)

        appState.handleStreamEvent(.messageReaction(sessionId: "other-session", rowId: 6, reactions: thumbs, role: "assistant"))
        XCTAssertEqual(appState.messages[1].reactions, [], "Another conversation's event is ignored")

        appState.messages.append(ChatMessage(id: "local-u3", role: .user, content: "Third", timestamp: "4"))
        appState.handleStreamEvent(.messageReaction(sessionId: "sess-react", rowId: 11, reactions: thumbs, role: ""))
        XCTAssertNil(appState.messages[3].rowId, "An unknown role never guesses a live row")
        XCTAssertEqual(appState.messages[3].reactions, [])
    }

    func testFailedReactionKeepsAnAgentReactionThatArrivedMeanwhile() async {
        let appState = makeReactionAppState()
        appState.messages = [
            ChatMessage(id: "a1", role: .assistant, content: "Hello", timestamp: "2", rowId: 2)
        ]
        let agent = MessageReaction(emoji: "👍", author: "agent", at: 1)
        appState.messageReactionSender = { _, _, _ in
            appState.handleStreamEvent(.messageReaction(
                sessionId: "sess-react",
                rowId: 2,
                reactions: [agent, MessageReaction(emoji: "❤️", author: "user", at: 2)],
                role: "assistant"
            ))
            throw HermesError.notConnected
        }

        await appState.react(to: "a1", with: "❤️")

        XCTAssertEqual(appState.messages[0].reactions, [agent])
    }

    func testHistoryCommentaryIsVisibleButCannotBeReactedToOrStealALiveReaction() async throws {
        let app = makeReactionAppState()
        let note = try XCTUnwrap(MessageNormalizer.normalizeMessages(rows(#"""
        [{"row_id": 42, "role": "assistant", "text": "[SILENT]", "display_commentary": ["Checking"]}]
        """#)).first)
        XCTAssertEqual(note.role, .assistant)
        XCTAssertEqual(note.content, "Checking")
        let live = ChatMessage(id: "local-a", role: .assistant, content: "Earlier", timestamp: "1")
        app.messages = [live, note]
        app.messageReactionSender = { _, _, _ in
            XCTFail("The note has no address")
            return MessageReactionResult(rowId: 42, reactions: [])
        }
        var state = ChatRowState()
        state.latestAssistantMessageID = note.id
        state.reactionsAvailable = true
        XCTAssertFalse(state.canReact(to: note))
        XCTAssertNil(app.reactionTarget(for: live), "Don't redirect newest to an older answer")
        await app.react(to: note.id, with: "👍")
        let thumbs = [MessageReaction(emoji: "👍", author: "agent", at: nil)]
        app.applyAgentReaction(rowId: 42, reactions: thumbs, role: "assistant")
        XCTAssertEqual(app.messages, [live, note], "The source has no visible answer")
        app.applyAgentReaction(rowId: 43, reactions: thumbs, role: "assistant")
        XCTAssertEqual(app.messages.first?.rowId, 43)
        XCTAssertEqual(app.messages.first?.reactions, thumbs)
        XCTAssertEqual(app.messages.last, note)

        app.messages = [note, live]
        app.messageReactionSender = { _, _, _ in MessageReactionResult(rowId: 42, reactions: thumbs) }
        await app.react(to: live.id, with: "👍")
        XCTAssertEqual(app.messages, [note, live], "A newest save resolved to the hidden source, not the live row")
    }

    func testAnAgentReactionDoesNotBorrowAnOlderReplyIDThroughALiveProgressNote() {
        let app = makeReactionAppState()
        let older = ChatMessage(id: "older", role: .assistant, content: "Earlier reply", timestamp: "1")
        var note = ChatMessage(id: "live-note", role: .assistant, content: "Checking", timestamp: "2")
        note.isLiveCommentary = true
        app.messages = [older, note]
        let thumbs = [MessageReaction(emoji: "👍", author: "agent", at: nil)]

        app.applyAgentReaction(rowId: 44, reactions: thumbs, role: "assistant")

        XCTAssertEqual(app.messages.map(\.rowId), [nil, nil], "the live note's reaction cannot be assigned to the older reply")
        XCTAssertEqual(app.messages.map(\.reactions), [[], []])
    }

    func testHistoryCommentaryLeavesReactionsOnTheAnswerAndPreservesLegacyFallback() throws {
        let app = makeReactionAppState()
        app.messages = MessageNormalizer.normalizeMessages(rows(#"""
        [{"id": 41, "role": "assistant", "content": "Done", "display_commentary": ["Checking"]},
         {"id": "opaque-commentary-0", "role": "assistant", "content": "More", "display_commentary": ["Looking"]}]
        """#))
        XCTAssertEqual(app.messages.map(\.content), ["Checking", "Done", "Looking", "More"])
        let thumbs = [MessageReaction(emoji: "👍", author: "agent", at: nil)]
        app.applyAgentReaction(rowId: 41, reactions: thumbs, role: "assistant")
        let answer = try XCTUnwrap(app.messages.first { $0.content == "Done" })
        XCTAssertEqual(app.reactionTarget(for: answer), .row(41))
        let latest = try XCTUnwrap(app.messages.last)
        XCTAssertEqual(app.reactionTarget(for: latest), .newest(role: "assistant"))
        app.applyAgentReaction(rowId: 44, reactions: thumbs, role: "assistant")
        XCTAssertEqual(app.messages.map(\.rowId), [nil, 41, nil, 44])
        XCTAssertEqual(app.messages.map(\.reactions), [[], thumbs, [], thumbs])
    }

    func testHistoryCommentaryKeepsSourceAcrossCacheAndResumeWithoutBorrowingAnswerID() throws {
        let stored = MessageNormalizer.normalizeMessages(rows(#"""
        [{"id": 42, "role": "assistant", "content": "", "display_commentary": ["Checking"]}]
        """#))
        let resumed = MessageNormalizer.normalizeMessages(rows(#"""
        [{"id": "opaque", "role": "assistant", "content": "", "display_commentary": ["Checking"]}]
        """#))
        let app = makeReactionAppState()
        app.messages = resumed
        let note = try XCTUnwrap(resumed.first)
        XCTAssertNil(app.reactionTarget(for: note))
        let answer = ChatMessage(id: "answer", role: .assistant, content: note.content, timestamp: note.timestamp, rowId: 77)
        XCTAssertEqual(AppState.keepingRowIDs(from: [answer], in: resumed, durableIDs: []), resumed)
        var other = note
        other.historyCommentary = .init(sourceRowId: 43)
        XCTAssertEqual(AppState.keepingRowIDs(from: stored, in: [other], durableIDs: []), [other])
        let kept = AppState.keepingRowIDs(from: stored, in: resumed, durableIDs: [])
        let first = try XCTUnwrap(kept.first)
        let cached = try XCTUnwrap(OfflineCachedMessage(first))
        let restored = try JSONDecoder().decode(OfflineCachedMessage.self, from: JSONEncoder().encode(cached)).chatMessage
        XCTAssertEqual(restored.historyCommentary?.sourceRowId, 42)
        let source = try XCTUnwrap(MessageNormalizer.normalizeMessages(rows(#"""
        [{"id": 42, "role": "assistant", "content": "Finished"}]
        """#)).first)
        XCTAssertEqual(restored.historyCommentary?.sourceTranscriptID, source.id)
        let old = try JSONDecoder().decode(ChatMessage.HistoryCommentary.self, from: Data(#"{"sourceRowId":42}"#.utf8))
        XCTAssertNil(old.sourceTranscriptID)
        XCTAssertNil(restored.rowId)

        // A later legacy resume can retain the same display ID while the
        // accompanying stored read is unavailable. The source still matters.
        let shown = restored.withID(note.id)
        let again = AppState.keepingRowIDs(from: [shown], in: resumed, durableIDs: [])
        let live = ChatMessage(id: "local-a", role: .assistant, content: "Later", timestamp: "1")
        app.messages = again + [live]
        app.applyAgentReaction(rowId: 42, reactions: [], role: "assistant")
        XCTAssertEqual(app.messages, [shown, live])
        let knownAnswer = ChatMessage(id: "opaque", role: .assistant, content: "Done", timestamp: "2", rowId: 42)
        var legacyAnswer = knownAnswer
        legacyAnswer.rowId = nil
        app.messages = AppState.keepingRowIDs(from: [shown, knownAnswer], in: [note, legacyAnswer], durableIDs: [])
        XCTAssertEqual(app.messages, [shown, knownAnswer])
        var different = note
        different.content = "Different step"
        XCTAssertEqual(AppState.keepingRowIDs(from: [shown], in: [different], durableIDs: []), [different])
    }

    // MARK: - Reacting

    func testReactingPaintsThenAdoptsTheServerList() async {
        let appState = makeReactionAppState()
        appState.messages = [
            ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1", rowId: 1),
            ChatMessage(id: "a1", role: .assistant, content: "Hello", timestamp: "2", rowId: 2)
        ]
        var calls: [(String, MessageReactionTarget, String?)] = []
        appState.messageReactionSender = { sessionId, target, emoji in
            calls.append((sessionId, target, emoji))
            XCTAssertEqual(appState.messages[1].reactions.map(\.emoji), ["❤️"], "Painted before the reply")
            return MessageReactionResult(rowId: 2, reactions: [MessageReaction(emoji: "❤️", author: "user", at: 10)])
        }

        await appState.react(to: "a1", with: "❤️")

        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.0, "sess-react")
        XCTAssertEqual(calls.first?.1, .row(2))
        XCTAssertEqual(calls.first?.2, "❤️")
        XCTAssertEqual(appState.messages[1].reactions, [MessageReaction(emoji: "❤️", author: "user", at: 10)])
    }

    func testReactingToTheLatestLiveReplyNamesTheNewestAssistantRow() async {
        let appState = makeReactionAppState()
        appState.messages = [
            ChatMessage(id: "a0", role: .assistant, content: "Earlier", timestamp: "1"),
            ChatMessage(id: "local-a1", role: .assistant, content: "Just now", timestamp: "2")
        ]
        XCTAssertNil(appState.reactionTarget(for: appState.messages[0]), "An older live reply can't be addressed")
        XCTAssertEqual(appState.reactionTarget(for: appState.messages[1]), .newest(role: "assistant"))
        appState.messageReactionSender = { _, _, _ in
            MessageReactionResult(rowId: 88, reactions: [MessageReaction(emoji: "👍", author: "user", at: nil)])
        }

        await appState.react(to: "local-a1", with: "👍")

        XCTAssertEqual(appState.messages[1].rowId, 88, "Later tapbacks address the row directly")
        XCTAssertEqual(appState.reactionTarget(for: appState.messages[1]), .row(88))
    }

    func testFailedReactionRollsBackAndSaysSo() async {
        let appState = makeReactionAppState()
        let agent = MessageReaction(emoji: "👍", author: "agent", at: 1)
        appState.messages = [
            ChatMessage(id: "a1", role: .assistant, content: "Hello", timestamp: "2", rowId: 2, reactions: [agent])
        ]
        appState.messageReactionSender = { _, _, _ in throw HermesError.notConnected }

        await appState.react(to: "a1", with: "😂")

        XCTAssertEqual(appState.messages[0].reactions, [agent])
        XCTAssertNotNil(appState.errorMessage)
    }

    func testAgentReactionDuringASaveKeepsTheUsersPick() async {
        let appState = makeReactionAppState()
        appState.messages = [
            ChatMessage(id: "a1", role: .assistant, content: "Hello", timestamp: "2", rowId: 2)
        ]
        let agent = MessageReaction(emoji: "👍", author: "agent", at: 1)
        let mine = MessageReaction(emoji: "❤️", author: "user", at: 3)
        appState.messageReactionSender = { [weak appState] _, _, _ in
            appState?.handleStreamEvent(.messageReaction(
                sessionId: "sess-react", rowId: 2, reactions: [agent], role: "assistant"
            ))
            XCTAssertEqual(appState?.messages[0].reactions.map(\.emoji), ["👍", "❤️"], "The pick survives a stale event")
            return MessageReactionResult(rowId: 2, reactions: [agent, mine])
        }

        await appState.react(to: "a1", with: "❤️")

        XCTAssertEqual(appState.messages[0].reactions, [agent, mine])
    }

    func testAgentReactionOnTheLiveReplyDuringASaveKeepsTheUsersPick() async {
        let appState = makeReactionAppState()
        appState.messages = [
            ChatMessage(id: "local-a1", role: .assistant, content: "Just now", timestamp: "2")
        ]
        let agent = MessageReaction(emoji: "👍", author: "agent", at: 1)
        let mine = MessageReaction(emoji: "❤️", author: "user", at: 3)
        appState.messageReactionSender = { [weak appState] _, target, _ in
            XCTAssertEqual(target, .newest(role: "assistant"))
            appState?.handleStreamEvent(.messageReaction(
                sessionId: "sess-react", rowId: 9, reactions: [agent], role: "assistant"
            ))
            XCTAssertEqual(appState?.messages[0].reactions.map(\.emoji), ["👍", "❤️"], "The pick survives the event")
            return MessageReactionResult(rowId: 9, reactions: [agent, mine])
        }

        await appState.react(to: "local-a1", with: "❤️")

        XCTAssertEqual(appState.messages[0].rowId, 9)
        XCTAssertEqual(appState.messages[0].reactions, [agent, mine], "The row id learned mid-save confirms the result")
    }

    func testUserReactionReplacementKeepsItsPlace() {
        let agent = MessageReaction(emoji: "👍", author: "agent", at: 1)
        let old = MessageReaction(emoji: "😂", author: "user", at: 0)
        let new = MessageReaction(emoji: "❤️", author: "user", at: 2)
        XCTAssertEqual(AppState.reactions([old, agent], withUserReaction: new), [new, agent])
        XCTAssertEqual(AppState.reactions([old, agent], withUserReaction: nil), [agent])
        XCTAssertEqual(AppState.reactions([agent], withUserReaction: new), [agent, new])
    }
}
