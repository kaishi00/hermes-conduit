import XCTest
@testable import Conduit

/// The Chats list's preview line: each chat's newest message from the
/// notifier plugin's `/sessions/latest-preview` (issue 3717).
@MainActor
final class ChatLatestPreviewsTests: XCTestCase {
    private func row(_ id: String, stored: String? = nil, count: Int? = 4, activity: TimeInterval? = 100) -> SessionSummary {
        SessionSummary(id: id, storedSessionId: stored, alternateIds: [], title: "Title", model: "Hermes",
                       updatedLabel: "now", lastActivityAt: activity, profile: "default", source: .chat,
                       isActive: false, isArchived: false, messageCount: count)
    }

    func testAnswersParseByTheIdAskedWith() throws {
        let asked: [String: ChatLatestPreviews.Ask] = [
            "a": .init(count: 4, activity: 100), "b": .init(count: 2, activity: 50), "c": .init(count: 1, activity: 10)]
        let response: [String: Any] = ["ok": true, "sessions": [
            "a": ["role": "assistant", "text": " Here's the plan. ", "at": 99.0],
            "b": ["role": "user", "text": "what about Friday?", "at": 49.0],
            "c": NSNull(),
            "stray": ["role": "assistant", "text": "not asked"],
        ]]
        let values = try XCTUnwrap(ChatLatestPreviews.values(from: response, asked: asked))
        XCTAssertEqual(values["a"], ChatLatestPreviews.Entry(count: 4, activity: 100, fromUser: false, text: "Here's the plan."))
        XCTAssertEqual(values["b"]?.fromUser, true)
        XCTAssertEqual(values["c"]?.text, "")
        XCTAssertNil(values["stray"])
        XCTAssertNil(ChatLatestPreviews.values(from: ["ok": false], asked: asked))
    }

    func testAChatIsAskedAboutAgainOnlyOnceItMoves() {
        var previews = ChatLatestPreviews()
        let chat = row("runtime", stored: "stored")
        XCTAssertEqual(previews.needing([chat], profile: "default").map(\.id), ["runtime"])
        let asked = ["stored": ChatLatestPreviews.Ask(count: 4, activity: 100)]
        previews.record(["stored": ChatLatestPreviews.Entry(count: 4, activity: 100, fromUser: false, text: "Done.")], asked: asked, profile: "default")
        XCTAssertTrue(previews.needing([chat], profile: "default").isEmpty)
        XCTAssertEqual(previews.shown(for: chat, profile: "default")?.text, "Done.")
        // A new message: asked again, and the last answer shows until the next lands.
        let moved = row("runtime", stored: "stored", count: 6, activity: 120)
        XCTAssertEqual(previews.needing([moved], profile: "default").map(\.id), ["runtime"])
        XCTAssertEqual(previews.shown(for: moved, profile: "default")?.text, "Done.")
        // Another profile's answers are its own.
        XCTAssertNil(previews.shown(for: chat, profile: "work"))
    }

    func testAChatTheHostLeftOutKeepsItsTextAndIsNotAskedUntilItMoves() {
        var previews = ChatLatestPreviews()
        previews.record(["a": ChatLatestPreviews.Entry(count: 4, activity: 100, fromUser: true, text: "hi")],
                        asked: ["a": .init(count: 4, activity: 100)], profile: "default")
        previews.record([:], asked: ["a": .init(count: 5, activity: 110)], profile: "default")
        let moved = row("a", count: 5, activity: 110)
        XCTAssertTrue(previews.needing([moved], profile: "default").isEmpty)
        XCTAssertEqual(previews.shown(for: moved, profile: "default")?.text, "hi")
        // None to give: the row keeps Hermes' preview.
        previews.record([:], asked: ["b": .init(count: 1, activity: 1)], profile: "default")
        XCTAssertNil(previews.shown(for: row("b", count: 1, activity: 1), profile: "default"))
    }

    func testTheUsersOwnMessageReadsAsTheirs() {
        let mine = ChatLatestPreviews.Entry(count: 1, activity: 1, fromUser: true, text: "**ship** it")
        XCTAssertEqual(AppState.latestPreviewLine(mine), "You: ship it")
        let reply = ChatLatestPreviews.Entry(count: 1, activity: 1, fromUser: false, text: "Shipped.")
        XCTAssertEqual(AppState.latestPreviewLine(reply), "Shipped.")
        let marked = ChatLatestPreviews.Entry(count: 1, activity: 1, fromUser: false, text: "[SILENT] The build is running.")
        XCTAssertEqual(AppState.latestPreviewLine(marked), "The build is running.")
        let quoted = ChatLatestPreviews.Entry(count: 1, activity: 1, fromUser: true, text: "[SILENT] The build is running.")
        XCTAssertEqual(AppState.latestPreviewLine(quoted), "You: [SILENT] The build is running.")
        XCTAssertNil(AppState.latestPreviewLine(ChatLatestPreviews.Entry(count: 1, activity: 1, fromUser: false, text: "  ")))
    }

    func testOnlyTheDashboardOnScreensRowsTakeAnAnswer() {
        let suite = "ChatLatestPreviewsTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set("default", forKey: "conduit.activeProfile")
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        var previews = ChatLatestPreviews()
        previews.record(["a": ChatLatestPreviews.Entry(count: 4, activity: 100, fromUser: false, text: "Done.")],
                        asked: ["a": .init(count: 4, activity: 100)], profile: appState.activeProfile)
        appState.chatLatestPreviews = previews
        XCTAssertEqual(appState.latestPreviewLine(for: row("a")), "Done.")
        // Another combined dashboard's row with the same id keeps its own first prompt.
        var far = row("a")
        far.combinedDashboardID = UUID()
        XCTAssertNil(appState.latestPreviewLine(for: far))
        XCTAssertNil(appState.latestPreviewLine(for: row("unasked")))
        // Another profile's row in All with the same id: the answer is the
        // active profile's chat, so that row keeps its own first prompt.
        appState.profiles = ["default", "work"]
        var other = row("a")
        other.profile = "work"
        XCTAssertTrue(appState.isOtherProfileRow(other))
        XCTAssertNil(appState.latestPreviewLine(for: other))
    }
}
