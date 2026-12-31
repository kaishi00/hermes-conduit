//
//  ReplySpeedsTests.swift
//  ConduitTests
//
//  Show reply speed: the plugin's `GET /sessions/reply-speeds` answer, and
//  which reply's row shows which speed.
//

import SwiftUI
import UIKit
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

    /// Show provider: who an aggregator such as OpenRouter sent each turn to,
    /// beside or without its speed.
    func testProvidersGoByRowAndATurnWithoutASpeedStillNamesItsOwn() {
        let speeds = ReplySpeeds(chatID: "chat", response: ["replies": [
            ["row_id": 12, "tokens_per_s": 48.6, "providers": ["DeepInfra"]] as [String: Any],
            ["row_id": 13, "tokens_per_s": NSNull(), "providers": [" Together ", "", "Together", 4]] as [String: Any],
            ["row_id": 14, "tokens_per_s": NSNull(), "providers": [] as [Any]] as [String: Any],  // neither: nothing
            ["row_id": NSNull(), "tokens_per_s": NSNull(), "providers": ["Groq"]] as [String: Any],
        ]])
        XCTAssertEqual(speeds.byRow, [12: 48.6])
        XCTAssertEqual(speeds.providersByRow, [12: ["DeepInfra"], 13: ["Together"]])
        XCTAssertNil(speeds.unsaved)
        XCTAssertEqual(speeds.unsavedProviders, ["Groq"])
        XCTAssertTrue(speeds.hasUnsaved)

        var dropped = speeds
        dropped.dropUnsaved()
        XCTAssertFalse(dropped.hasUnsaved)
    }

    func testOnlyWhatASwitchShowsIsKept() {
        let answer = ReplySpeeds(chatID: "chat", response: ["replies": [
            ["row_id": 12, "tokens_per_s": 48.6, "providers": ["DeepInfra"]] as [String: Any],
        ]])
        var speedOnly = answer
        speedOnly.keepOnly(speeds: true, providers: false)
        XCTAssertEqual(speedOnly.byRow, [12: 48.6])
        XCTAssertTrue(speedOnly.providersByRow.isEmpty)
        var providerOnly = answer
        providerOnly.keepOnly(speeds: false, providers: true)
        XCTAssertTrue(providerOnly.byRow.isEmpty)
        XCTAssertEqual(providerOnly.providersByRow, [12: ["DeepInfra"]])
    }

    func testTheNewestStreamedReplyTakesItsTurnsProviders() {
        var speeds = ReplySpeeds(chatID: "chat", response: ["replies": [
            ["row_id": 15, "tokens_per_s": NSNull(), "providers": ["DeepInfra"]] as [String: Any],
        ]])
        speeds.lendNewestToStreamedReply(rowsOnScreen: [
            ChatMessage(id: "live", role: .assistant, content: "Streamed", timestamp: "t2"),
        ])
        XCTAssertEqual(speeds.unsavedProviders, ["DeepInfra"])
        XCTAssertNil(speeds.unsaved)

        var state = ChatRowState()
        state.replyProviders = [7: ["Fireworks"]]
        state.unsavedReplyProviders = ["DeepInfra"]
        state.latestAssistantMessageID = "live"
        XCTAssertEqual(state.replyProviders(for: ChatMessage(id: "7", role: .assistant, content: "Saved", timestamp: "t1", rowId: 7)), ["Fireworks"])
        XCTAssertEqual(state.replyProviders(for: ChatMessage(id: "live", role: .assistant, content: "Streamed", timestamp: "t2")), ["DeepInfra"])
        state.isBusy = true
        XCTAssertNil(state.replyProviders(for: ChatMessage(id: "live", role: .assistant, content: "Streamed", timestamp: "t2")))
    }

    /// The next turn's streamed reply never borrows the last read's newest
    /// row: its speed or provider belongs to the turn before.
    func testANewTurnDropsTheNewestRowSoTheNextReplyBorrowsNothing() {
        var speeds = ReplySpeeds(chatID: "chat", response: ["replies": [
            ["row_id": 15, "tokens_per_s": 61.2, "providers": ["DeepInfra"]] as [String: Any],
        ]])
        speeds.dropUnsaved()
        XCTAssertNil(speeds.newestRow)
        speeds.lendNewestToStreamedReply(rowsOnScreen: [
            ChatMessage(id: "next", role: .assistant, content: "Next turn", timestamp: "t3"),
        ])
        XCTAssertNil(speeds.unsaved)
        XCTAssertNil(speeds.unsavedProviders)
        XCTAssertEqual(speeds.byRow, [15: 61.2], "the saved row keeps its own")
    }

    func testTheProviderLabelNamesEach() {
        XCTAssertTrue(ReplySpeeds.providerLabel(["DeepInfra"]).contains("DeepInfra"))
        let both = ReplySpeeds.providerLabel(["DeepInfra", "Together"])
        XCTAssertTrue(both.contains("DeepInfra") && both.contains("Together"))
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

    /// Issue 5634. A chat with no Kanban cards or processes has no background
    /// strip to draw. The reader still has to run when this chat opens.
    @MainActor
    func testAnIdleChatWithoutBackgroundWorkLoadsItsReplyDetails() throws {
        let defaults = makeScratchDefaults("ReplySpeedsTests")
        defaults.set(true, forKey: ReplySpeeds.preferenceKey)
        defaults.set(true, forKey: ReplySpeeds.providerPreferenceKey)
        let dashboard = SavedDashboard(id: UUID(), label: "One", normalizedURL: "https://one.example")
        let app = AppState(
            defaults: defaults, loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: dashboard.id, dashboards: [dashboard]),
            clearSessionPresentationCache: {}
        )
        app.notifierPlugin.state = .reported(version: nil, capabilities: [ReplySpeeds.capability])
        let bridge = DashboardTicketBridge(baseURL: "https://one.example", dashboardID: dashboard.id)
        bridge.webViewCanRun = { false }
        bridge.backgroundIssuedCookies = [try XCTUnwrap(HTTPCookie(properties: [
            .name: "session", .value: "test", .domain: "one.example", .path: "/"
        ]))]
        bridge.loadWithoutPageForTesting = { request in
            let url = try XCTUnwrap(request.url)
            var body: [String: Any] = [:]
            if url.path == ReplySpeeds.path {
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(url.query, "session_id=chat")
                body = ["replies": [["row_id": 12, "tokens_per_s": 48.6, "providers": ["Example"]] as [String: Any]]]
            }
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (try JSONSerialization.data(withJSONObject: body), response)
        }
        app.dashboardTicketBridge = bridge
        app.activeSessionId = "chat"
        app.isConnected = true
        let reply = ChatMessage(id: "12", role: .assistant, content: "Saved", timestamp: "2", rowId: 12)
        app.messages = [ChatMessage(id: "1", role: .user, content: "One", timestamp: "1"), reply]

        let view = DormancyHarnessEnvironment.applying(ChatView().environmentObject(app)).defaultAppStorage(defaults)
        let host = UIHostingController(rootView: view)
        let window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            app.isConnected = false
            app.dashboardTicketBridge = nil
        }
        XCTAssertTrue(PerformanceFixtureWait.eventually(pumpingLayoutOf: host.view, cap: 10) {
            app.replySpeedsOnScreen != nil
        }, "The chat must read reply details even with no work strip")
        let row = ChatRowState(app)
        XCTAssertEqual(row.replySpeed(for: reply), 48.6)
        XCTAssertEqual(row.replyProviders(for: reply), ["Example"])
    }
}
