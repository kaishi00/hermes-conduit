//
//  ChatAnnouncementsTests.swift
//  Conduit
//
//  What VoiceOver is told of the open chat: each wait once, each finished
//  reply once, and nothing of a stream, a left chat or a card's secrets.
//

import Combine
import SwiftUI
import XCTest
@testable import Conduit

@MainActor
final class ChatAnnouncementsTests: XCTestCase {
    private var said: [String] = []
    private var replies: [FinishedReply] = []
    /// VoiceOver is on.
    private var hears = true
    private var watch: AnyCancellable?

    private func makeAppState() -> AppState {
        let defaults = makeScratchDefaults("ChatAnnouncementsTests")
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        appState.activeSessionId = "s1"
        said = []
        replies = []
        hears = true
        appState.sayInChat = { [weak self] words in
            guard let self, self.hears else { return false }
            self.said.append(words)
            return true
        }
        watch = appState.finishedReplies.sink { [weak self] in self?.replies.append($0) }
        return appState
    }

    private func approval(_ requestId: String, status: ApprovalActivity.Status = .pending) -> ApprovalActivity {
        ApprovalActivity(
            sessionId: "s1", requestId: requestId, command: "rm -r logs", description: "Delete the old logs",
            choices: nil, allowPermanent: false, smartDenied: false, status: status, choice: nil, error: nil
        )
    }

    private func question(_ requestId: String) -> ClarifyActivity {
        ClarifyActivity(requestId: requestId, questions: [
            ClarifyQuestion(id: "day", question: "Which day?", choices: [ClarifyChoice(label: "Saturday", value: "Saturday")])
        ])
    }

    // MARK: - Waits

    func testAnApprovalInTheOpenChatIsSaidOnceWithoutItsCommand() throws {
        let appState = makeAppState()
        appState.applyApprovalActivity(approval("a1"), authoritative: false, commitsStreamedText: true)
        appState.announceWaits()
        appState.announceWaits()
        // A resume draws it anew.
        appState.messages = []
        appState.announceWaits()
        appState.applyApprovalActivity(approval("a1"), authoritative: true)
        appState.announceWaits()
        XCTAssertEqual(said.count, 1)
        let words = try XCTUnwrap(said.first)
        XCTAssertTrue(words.contains("Delete the old logs"), words)
        XCTAssertFalse(words.contains("rm -r logs"), words)

        appState.applyApprovalActivity(approval("a2"), authoritative: false, commitsStreamedText: true)
        appState.announceWaits()
        XCTAssertEqual(said.count, 2, "The next approval is another wait")
    }

    /// Hermes asked while Conduit was away: the rows read in hold the card
    /// already, and the resume's own list only updates it.
    func testAQuestionThatCameBackWithTheChatIsSaidOnce() {
        let appState = makeAppState()
        appState.messages = [ChatMessage(id: "clarify-q1", role: .clarify, content: "Which day?", timestamp: "1", clarify: question("q1"))]
        appState.applyClarifyActivity(question("q1"), source: .authoritativeSnapshot)
        // The turn goes on below it.
        appState.messages += (0..<30).map { ChatMessage(id: "s\($0)", role: .system, content: "Step", timestamp: "2") }
        appState.announceWaits()
        appState.announceWaits()
        XCTAssertEqual(said.count, 1)
        XCTAssertTrue(said.first?.contains("Which day?") == true)
    }

    func testACardWithNothingLeftToPressIsNotSaid() {
        let appState = makeAppState()
        appState.applyApprovalActivity(approval("a3", status: .approved), authoritative: true)
        var sending = question("q2")
        sending.questions[0].status = .submitting
        appState.messages.append(ChatMessage(id: "clarify-q2", role: .clarify, content: "Which day?", timestamp: "1", clarify: sending))
        appState.announceWaits()
        XCTAssertEqual(said, [])
    }

    func testAWaitNobodyHeardIsSaidLater() {
        let appState = makeAppState()
        hears = false
        appState.applyApprovalActivity(approval("a4"), authoritative: false, commitsStreamedText: true)
        appState.announceWaits()
        XCTAssertEqual(said, [])
        hears = true
        appState.announceWaits()
        appState.announceWaits()
        XCTAssertEqual(said.count, 1)
    }

    func testAnApprovalWithoutAnIdGoesByWhatItAsks() {
        let appState = makeAppState()
        var first = approval("unused")
        first.requestId = nil
        var second = first
        second.command = "git push"
        second.description = "Push the branch"
        appState.applyApprovalActivity(first, authoritative: false, commitsStreamedText: true)
        appState.announceWaits()
        // The next command takes its card.
        appState.applyApprovalActivity(second, authoritative: false, commitsStreamedText: true)
        appState.announceWaits()
        XCTAssertEqual(appState.messages.count, 1, "Both commands use one card")
        // A resume gives it another row.
        appState.messages = []
        appState.applyApprovalActivity(second, authoritative: true)
        appState.announceWaits()
        XCTAssertEqual(said.count, 2)
        XCTAssertTrue(said.last?.contains("Push the branch") == true)
        // Answered, and asked again.
        appState.messages[0].approval?.status = .approved
        appState.announceWaits()
        appState.applyApprovalActivity(second, authoritative: false, commitsStreamedText: true)
        appState.announceWaits()
        XCTAssertEqual(said.count, 3)
        // The turn goes on, with the settled card still above it.
        appState.announceWaits()
        XCTAssertEqual(said.count, 3)
        // Answered and asked again before the chat is looked at.
        appState.messages[appState.messages.count - 1].approval?.status = .approved
        appState.applyApprovalActivity(second, authoritative: false, commitsStreamedText: true)
        appState.announceWaits()
        appState.announceWaits()
        XCTAssertEqual(said.count, 4)
    }

    // MARK: - Replies

    func testAFinishedReplyIsToldOnceAndItsStreamNever() {
        let appState = makeAppState()
        appState.messages = [ChatMessage(id: "u1", role: .user, content: "Plan Saturday", timestamp: "1")]
        appState.handleStreamEvent(.messageStart(sessionId: "s1"))
        appState.handleStreamEvent(.messageDelta(sessionId: "s1", text: "Take the "))
        appState.handleStreamEvent(.messageDelta(sessionId: "s1", text: "train."))
        XCTAssertEqual(replies, [])
        appState.handleStreamEvent(.messageComplete(sessionId: "s1", messageId: "r1", content: "Take the train.", reasoning: nil))
        appState.finalizePendingStreamingCompletion()
        // Hermes repeats the completion.
        appState.handleStreamEvent(.messageComplete(sessionId: "s1", messageId: "r1", content: "Take the train.", reasoning: nil))
        appState.finalizePendingStreamingCompletion()
        XCTAssertEqual(replies, [FinishedReply(sessionID: "s1", messageID: "r1", text: "Take the train.", failed: false)])
        XCTAssertEqual(said, [])
    }

    func testATurnThatDrewNoReplyRepeatsNoEarlierOne() {
        let appState = makeAppState()
        appState.messages = [
            ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1"),
            ChatMessage(id: "r1", role: .assistant, content: "An earlier reply.", timestamp: "2")
        ]
        appState.handleStreamEvent(.messageStart(sessionId: "s1"))
        appState.handleStreamEvent(.messageComplete(sessionId: "s1", messageId: nil, content: "", reasoning: nil))
        appState.finalizePendingStreamingCompletion()
        XCTAssertEqual(replies, [])
    }

    /// The chat folds a reply to a teammate bot; a report after a teammate
    /// answered this bot is the user's.
    func testAReplyToATeammateIsNotToldAndAReportToTheUserIs() throws {
        let appState = makeAppState()
        let delivery = "Message from \u{1F916} Atlas (@atlas): Which shop?"
        try XCTSkipIf(BotTeammateMessages.inbound(delivery) == nil, "The delivery's form changed")
        appState.messages = [
            ChatMessage(id: "u1", role: .user, content: delivery, timestamp: "1"),
            ChatMessage(id: "r1", role: .assistant, content: "The one on Main Street.", timestamp: "2")
        ]
        appState.noteFinishedReply(sessionID: "s1", messageID: "r1")
        XCTAssertEqual(replies, [])
        appState.messages += [
            ChatMessage(id: "u2", role: .user, content: "Thanks", timestamp: "3"),
            ChatMessage(id: "r2", role: .assistant, content: "Atlas has it.", timestamp: "4")
        ]
        appState.noteFinishedReply(sessionID: "s1", messageID: "r2")
        XCTAssertEqual(replies.map(\.messageID), ["r2"])
    }

    func testTheWordsOfAReply() {
        XCTAssertEqual(ChatAnnouncement.reply("**Take** the [train](https://example.com/x).", from: "Hermes", whole: true),
                       "Hermes: Take the train.")
        let short = ChatAnnouncement.reply("Take the train.", from: "Hermes", whole: false)
        XCTAssertTrue(short.contains("Hermes"), short)
        XCTAssertFalse(short.contains("train"), short)
    }

    func testReadWholeRepliesReadsItsKeyAndIsOnByDefault() throws {
        XCTAssertEqual(ProfileDisplayPreferences.wholeRepliesConfigKey, "display.conduit_read_whole_replies")
        XCTAssertTrue(ProfileDisplayPreferences(display: [:]).readsWholeReplies)
        var preferences = ProfileDisplayPreferences(display: ["conduit_read_whole_replies": false])
        XCTAssertFalse(preferences.readsWholeReplies)
        let round = try JSONDecoder().decode(ProfileDisplayPreferences.self, from: JSONEncoder().encode(preferences))
        XCTAssertFalse(round.readsWholeReplies)
        XCTAssertTrue(try JSONDecoder().decode(ProfileDisplayPreferences.self, from: Data(#"{"showReasoning":true}"#.utf8)).readsWholeReplies)
        preferences.applySaved(ProfileDisplayPreferences.wholeRepliesConfigKey, value: .bool(true))
        XCTAssertTrue(preferences.readsWholeReplies)
    }

    // MARK: - Headings

    func testAReplysHeadingIsOneForVoiceOverAndARecycledTextViewIsNot() {
        let view = SelectableTextView(text: "Getting there")
        let coordinator = view.makeCoordinator()
        let host = view.heading(true).makeUIViewForTests(coordinator: coordinator)
        XCTAssertTrue(host.mountedTextView.accessibilityTraits.contains(.header))
        view.updateUIViewForTests(host, coordinator: coordinator)
        XCTAssertFalse(host.mountedTextView.accessibilityTraits.contains(.header))
    }
}
