import Foundation
import XCTest
@testable import Conduit

/// A completed reply that this turn already shows as a row, above the tool
/// steps that ran after it, settles onto that row: never a second copy below
/// the steps (issue 4430). The same answer on another turn stays its own row.
final class SameTurnReplyTwinTests: XCTestCase {

    @MainActor
    private func makeAppState() -> AppState {
        let suite = "SameTurnReplyTwinTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let dashboard = SavedDashboard(id: UUID(), label: "Test", normalizedURL: "https://test.example")
        let registry = SavedDashboardRegistry(activeDashboardID: dashboard.id, dashboards: [dashboard])
        let state = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: registry)
        state.setActiveSessionState(id: "s1")
        return state
    }

    private let answer = "The build passed on both runners."

    @MainActor
    private func complete(_ state: AppState, id: String?, content: String) {
        state.handleStreamEvent(.messageComplete(sessionId: "s1", messageId: id, content: content, reasoning: nil))
        state.finalizePendingStreamingCompletion()
    }

    @MainActor
    func testIDLessCompletionAboveToolStepsSettlesOntoTheShownReply() {
        let state = makeAppState()
        state.messages = [
            ChatMessage(id: "u1", role: .user, content: "Did it pass?", timestamp: "1"),
            ChatMessage(id: "42", role: .assistant, content: answer, timestamp: "2"),
            ChatMessage(id: "t1", role: .tool, content: "run_tests", timestamp: "3"),
            ChatMessage(id: "t2", role: .tool, content: "read_log", timestamp: "4"),
        ]

        complete(state, id: nil, content: answer)

        XCTAssertEqual(state.messages.filter { $0.role == .assistant }.map(\.id), ["42"])
        XCTAssertEqual(state.streamingText, "")
    }

    @MainActor
    func testCompletionWithAnotherIDStillSettlesOntoTheSameTurnsCopy() {
        let state = makeAppState()
        state.messages = [
            ChatMessage(id: "u1", role: .user, content: "Did it pass?", timestamp: "1"),
            ChatMessage(id: "42", role: .assistant, content: answer + "\n", timestamp: "2"),
            ChatMessage(id: "t1", role: .tool, content: "run_tests", timestamp: "3"),
        ]

        complete(state, id: "msg_live", content: answer)

        XCTAssertEqual(state.messages.filter { $0.role == .assistant }.count, 1)
    }

    @MainActor
    func testASteerInsideTheTurnDoesntStartANewOne() {
        let state = makeAppState()
        var steer = ChatMessage(id: "s1", role: .user, content: "check the logs too", timestamp: "3")
        steer.displayKind = ChatMessage.steerDisplayKind
        XCTAssertFalse(steer.startsATurn)
        state.messages = [
            ChatMessage(id: "u1", role: .user, content: "Did it pass?", timestamp: "1"),
            ChatMessage(id: "42", role: .assistant, content: answer, timestamp: "2"),
            steer,
            ChatMessage(id: "t1", role: .tool, content: "read_log", timestamp: "4"),
        ]

        complete(state, id: nil, content: answer)

        XCTAssertEqual(state.messages.filter { $0.role == .assistant }.count, 1)
    }

    @MainActor
    func testTheSameAnswerOnAnotherTurnIsItsOwnRow() {
        let state = makeAppState()
        state.messages = [
            ChatMessage(id: "u1", role: .user, content: "Did it pass?", timestamp: "1"),
            ChatMessage(id: "42", role: .assistant, content: answer, timestamp: "2"),
            ChatMessage(id: "u2", role: .user, content: "And now?", timestamp: "3"),
            ChatMessage(id: "t1", role: .tool, content: "run_tests", timestamp: "4"),
        ]

        complete(state, id: nil, content: answer)

        XCTAssertEqual(state.messages.filter { $0.role == .assistant }.count, 2)
        XCTAssertEqual(state.messages.last?.content, answer)
    }

    @MainActor
    func testARepeatedReportInAChatWithNoUserMessageIsNew() {
        let state = makeAppState()
        state.messages = [
            ChatMessage(id: "42", role: .assistant, content: answer, timestamp: "1"),
            ChatMessage(id: "t1", role: .tool, content: "run_tests", timestamp: "2"),
        ]

        complete(state, id: nil, content: answer)

        XCTAssertEqual(state.messages.filter { $0.role == .assistant }.count, 2)
    }

    @MainActor
    func testATurnElsewhereWhoseMessageNeverCameInMatchesNothing() {
        let state = makeAppState()
        state.messages = [
            ChatMessage(id: "u1", role: .user, content: "Did it pass?", timestamp: "1"),
            ChatMessage(id: "42", role: .assistant, content: answer, timestamp: "2"),
            ChatMessage(id: "t1", role: .tool, content: "run_tests", timestamp: "3"),
        ]
        // Another device began a turn; the read gave up (no bounded tail).
        state.turnElsewhereMessageMissingIn = "s1"
        state.turnElsewhereMessageReadID = nil

        complete(state, id: nil, content: answer)

        XCTAssertEqual(state.messages.filter { $0.role == .assistant }.count, 2)
    }

    @MainActor
    func testAKeptChatMatchesOnlyOnceAnotherDevicesTurnMessageIsIn() throws {
        let state = makeAppState()
        let chat = BackgroundChat(sessionIDs: ["beside"], durableSessionID: "beside", title: "Beside",
                                  dashboardID: try XCTUnwrap(state.activeDashboardID), profile: state.activeProfile,
                                  isBotChat: false, rows: [
                                      ChatMessage(id: "u1", role: .user, content: "Did it pass?", timestamp: "1"),
                                      ChatMessage(id: "42", role: .assistant, content: answer, timestamp: "2"),
                                  ], streamingText: "")
        var index: Int?
        chat.state.keptTurnElsewhereMessageMissing = true
        state.act(on: chat) { index = state.sameTurnReplyIndex(role: .assistant, content: answer) }
        XCTAssertNil(index, "the last user row is the turn before's")

        chat.state.keptTurnElsewhereMessageMissing = false
        state.act(on: chat) { index = state.sameTurnReplyIndex(role: .assistant, content: answer) }
        XCTAssertEqual(index, 1)
    }

    /// An announcement of a row already shown proves nothing new arrived:
    /// the guard stays; a newly announced message lifts it.
    @MainActor
    func testOnlyANewlyAnnouncedMessageLiftsAKeptChatsGuard() throws {
        let state = makeAppState()
        var shown = ChatMessage(id: "user-row-7", role: .user, content: "Mine, sent mid-turn", timestamp: "1")
        shown.rowId = 7
        let chat = BackgroundChat(sessionIDs: ["beside"], durableSessionID: "beside", title: "Beside",
                                  dashboardID: try XCTUnwrap(state.activeDashboardID), profile: state.activeProfile,
                                  isBotChat: false, rows: [shown], streamingText: "")
        state.backgroundChats = [chat]
        state.besideChatIDs = ["beside"]
        addTeardownBlock { @MainActor in
            state.besideChatIDs = nil
            state.backgroundChats = []
        }
        chat.state.keptTurnElsewhereMessageMissing = true

        XCTAssertTrue(state.noteUserMessageInBesideChat(sessionId: "beside", rowId: 7, text: "Mine, sent mid-turn"))
        XCTAssertTrue(chat.state.keptTurnElsewhereMessageMissing, "a replay of a shown row changes nothing")

        XCTAssertTrue(state.noteUserMessageInBesideChat(sessionId: "beside", rowId: 9, text: "From my laptop"))
        XCTAssertFalse(chat.state.keptTurnElsewhereMessageMissing)
    }

    @MainActor
    func testADifferentReplyAfterTheStepsIsAppended() {
        let state = makeAppState()
        state.messages = [
            ChatMessage(id: "u1", role: .user, content: "Did it pass?", timestamp: "1"),
            ChatMessage(id: "42", role: .assistant, content: "Let me check.", timestamp: "2"),
            ChatMessage(id: "t1", role: .tool, content: "run_tests", timestamp: "3"),
        ]

        complete(state, id: "r2", content: answer)

        XCTAssertEqual(state.messages.last?.id, "r2")
        XCTAssertEqual(state.messages.filter { $0.role == .assistant }.count, 2)
    }
}
