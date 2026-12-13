//
//  ReplySpeedsTests.swift
//  ConduitTests
//
//  Show reply speed: the plugin's `GET /sessions/reply-speeds` answer, and
//  which reply's row shows which speed.
//

import XCTest
@testable import Conduit

final class ReplySpeedsTests: XCTestCase {
    func testSavedRepliesGoByRowAndTheNewestUnsavedTurnStandsApart() {
        let speeds = ReplySpeeds(chatID: "chat", response: ["replies": [
            ["row_id": 12, "tokens_per_s": 48.6] as [String: Any],
            ["row_id": NSNull(), "tokens_per_s": 9.0] as [String: Any],  // an older turn whose reply never saved
            ["row_id": true, "tokens_per_s": 30.0] as [String: Any],     // a Bool is no row id
            ["row_id": 20, "tokens_per_s": -1] as [String: Any],         // nor a speed below zero
            ["row_id": 21, "tokens_per_s": true] as [String: Any],       // nor a Bool a speed
            ["row_id": NSNull(), "tokens_per_s": 61.2] as [String: Any],
        ]])
        XCTAssertEqual(speeds.byRow, [12: 48.6])
        XCTAssertEqual(speeds.unsaved, 61.2)
    }

    func testTheRowShowsItsOwnSpeedAndOnlyTheNewestStreamedReplyTakesTheUnsavedOne() {
        var state = ChatRowState()
        state.replySpeeds = [7: 42]
        state.unsavedReplySpeed = 55
        state.latestAssistantMessageID = "live"
        let saved = ChatMessage(id: "7", role: .assistant, content: "Saved", timestamp: "t1", rowId: 7)
        let live = ChatMessage(id: "live", role: .assistant, content: "Streamed", timestamp: "t2")
        let older = ChatMessage(id: "old", role: .assistant, content: "Older", timestamp: "t0")
        let unmeasured = ChatMessage(id: "9", role: .assistant, content: "Before the plugin", timestamp: "t3", rowId: 9)
        XCTAssertEqual(state.replySpeed(for: saved), 42)
        XCTAssertEqual(state.replySpeed(for: live), 55)
        XCTAssertNil(state.replySpeed(for: older))
        XCTAssertNil(state.replySpeed(for: unmeasured))
        // Its row id arrived after the turn-end read: it keeps the newest turn's speed.
        let landed = ChatMessage(id: "live", role: .assistant, content: "Streamed", timestamp: "t2", rowId: 11)
        XCTAssertEqual(state.replySpeed(for: landed), 55)
        state.isBusy = true
        XCTAssertNil(state.replySpeed(for: live), "a turn still running hasn't been measured")
    }

    /// Issue 4401: the reply just streamed has no row id until the chat
    /// reads its rows again, while the plugin already found it saved.
    func testASavedNewestReplyDrawnFromTheStreamShowsTheNewestTurnsSpeed() {
        var speeds = ReplySpeeds(chatID: "chat", response: ["replies": [
            ["row_id": 12, "tokens_per_s": 48.6] as [String: Any],
            ["row_id": 15, "tokens_per_s": 61.2] as [String: Any],
        ]])
        XCTAssertEqual(speeds.newestRow, 15)
        let saved = ChatMessage(id: "12", role: .assistant, content: "Saved", timestamp: "t1", rowId: 12)
        let streamed = ChatMessage(id: "live", role: .assistant, content: "Streamed", timestamp: "t2")
        speeds.lendNewestToStreamedReply(rowsOnScreen: [saved, streamed])
        XCTAssertEqual(speeds.unsaved, 61.2)

        var reloaded = ReplySpeeds(chatID: "chat", response: ["replies": [
            ["row_id": 15, "tokens_per_s": 61.2] as [String: Any],
        ]])
        let shown = ChatMessage(id: "15", role: .assistant, content: "Streamed", timestamp: "t2", rowId: 15)
        reloaded.lendNewestToStreamedReply(rowsOnScreen: [shown])
        XCTAssertNil(reloaded.unsaved, "a row that has the id shows its own speed")

        var catchingUp = ReplySpeeds(chatID: "chat", response: ["replies": [
            ["row_id": 15, "tokens_per_s": 61.2] as [String: Any],
        ]])
        catchingUp.lendNewestToStreamedReply(rowsOnScreen: [saved])
        XCTAssertNil(catchingUp.unsaved, "an older saved reply never takes the newest turn's speed")
    }

    func testTheLabelKeepsADecimalOnlyUnderTen() {
        let locale = AppLocalization.formattingLocale
        XCTAssertEqual(ReplySpeeds.number(41.6), 42.0.formatted(.number.precision(.fractionLength(0)).locale(locale)))
        XCTAssertEqual(ReplySpeeds.number(4.46), 4.5.formatted(.number.precision(.fractionLength(1)).locale(locale)))
        XCTAssertEqual(ReplySpeeds.number(9.97), 10.0.formatted(.number.precision(.fractionLength(0)).locale(locale)))
    }

    func testTheRouteNamesTheChat() {
        XCTAssertEqual(ReplySpeeds.route(sessionID: "20261127_abc"), "/api/plugins/conduit_push/sessions/reply-speeds?session_id=20261127_abc")
    }
}
