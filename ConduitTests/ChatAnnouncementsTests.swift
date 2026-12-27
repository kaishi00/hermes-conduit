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
        // Another command takes the card, then the first is asked in it again.
        appState.applyApprovalActivity(first, authoritative: false, commitsStreamedText: true)
        appState.announceWaits()
        XCTAssertEqual(said.count, 5)
        appState.applyApprovalActivity(second, authoritative: false, commitsStreamedText: true)
        appState.announceWaits()
        XCTAssertEqual(said.count, 6)
    }

    // MARK: - Errors

    func testAnErrorDrawnInTwoPlacesIsSaidOnceAndAgainOnceItComesBack() {
        let appState = makeAppState()
        appState.sayError("It wasn't sent.", key: "card")
        appState.sayError("It wasn't sent.", key: "card")
        XCTAssertEqual(said, ["It wasn't sent."])
        appState.sayError("Hermes is offline.", key: "card")
        XCTAssertEqual(said.count, 2, "Another error of the same card is news")
        appState.forgetSaidError("card")
        appState.sayError("Hermes is offline.", key: "card")
        XCTAssertEqual(said.count, 3)
    }

    func testAnErrorNobodyHeardIsStillNews() {
        let appState = makeAppState()
        hears = false
        appState.sayError("It wasn't sent.", key: "card")
        hears = true
        appState.sayError("It wasn't sent.", key: "card")
        XCTAssertEqual(said.count, 1)
    }

    /// What watches a card answered in a Duo's deck knows its errors by the
    /// keys the card has, and before there are any.
    func testACardsErrorsHaveTheKeysItSaysThemBy() {
        var failed = approval("a5", status: .expired)
        failed.error = "This approval is no longer active."
        let card = ChatMessage(id: "card", role: .approval, content: "", timestamp: "1", approval: failed)
        XCTAssertEqual(card.cardErrors, [.init(id: "card", words: "This approval is no longer active.")])

        var asked = question("q5")
        let before = ChatMessage(id: "ask", role: .clarify, content: "", timestamp: "1", clarify: asked)
        asked.questions[0].error = "It wasn't sent."
        let after = ChatMessage(id: "ask", role: .clarify, content: "", timestamp: "1", clarify: asked)
        let key = ChatMessage.questionErrorKey(card: "ask", question: "day")
        XCTAssertEqual(before.cardErrors, [.init(id: "ask", words: nil), .init(id: key, words: nil)])
        XCTAssertEqual(after.cardErrors, [.init(id: "ask", words: nil), .init(id: key, words: "It wasn't sent.")])
        XCTAssertEqual(ChatMessage(id: "r", role: .assistant, content: "Hi", timestamp: "1").cardErrors, [])
    }

    func testAWorkstreamsRefusalIsOneErrorForThePanelAndItsBarAndTheNextIsAnother() {
        let appState = makeAppState()
        let work = appState.botWork
        work.setRefusal("W1 is still running.", profile: "furina", ref: "W1")
        let first = work.refusalKey("furina")
        // Drawn again, it stays the one it was.
        work.setRefusal("W1 is still running.", profile: "furina", ref: "W1")
        XCTAssertEqual(work.refusalKey("furina"), first)
        XCTAssertEqual(work.refusalKey("furina", ref: "W1"), first)
        XCTAssertNotEqual(work.refusalKey("furina", ref: "W2"), first, "Another workstream's bar shows none")
        appState.sayError("W1 is still running.", key: first)
        appState.sayError("W1 is still running.", key: work.refusalKey("furina", ref: "W1"))
        XCTAssertEqual(said, ["W1 is still running."])
        // The next press clears it, and is refused the same way.
        work.setRefusal(nil, profile: "furina")
        work.setRefusal("W1 is still running.", profile: "furina", ref: "W1")
        XCTAssertNotEqual(work.refusalKey("furina"), first)
        appState.sayError("W1 is still running.", key: work.refusalKey("furina"))
        XCTAssertEqual(said.count, 2)
    }

    /// A server switch, a call and Needs you clear a refusal with neither
    /// the panel nor the bar drawn: its words don't stay in memory.
    func testARefusalsWordsGoWithItWhoeverClearsIt() {
        let appState = makeAppState()
        let work = appState.botWork
        func refuse(_ text: String, _ profile: String) {
            work.setRefusal(text, profile: profile, ref: "W1")
            appState.sayError(text, key: work.refusalKey(profile))
        }
        refuse("W1 is still running.", "furina")
        refuse("W1 is closed.", "yelan")
        appState.sayError("It wasn't sent.", key: "card")
        XCTAssertEqual(appState.saidErrors.count, 3)

        work.setRefusal(nil, profile: "furina")
        XCTAssertEqual(Set(appState.saidErrors.values), ["W1 is closed.", "It wasn't sent."], "Another bot's refusal stays said")
        // Refused for something else: only the new words are kept.
        refuse("W1 can't be resumed.", "yelan")
        XCTAssertEqual(Set(appState.saidErrors.values), ["W1 can't be resumed.", "It wasn't sent."])
        work.clear()
        XCTAssertEqual(Array(appState.saidErrors.values), ["It wasn't sent."])
        XCTAssertEqual(said.count, 4)
    }

    /// A combined dashboard whose connection drops takes its refusals along:
    /// the views then draw another store, which knows nothing of them.
    func testADroppedDashboardsRefusalIsForgotten() {
        let appState = makeAppState()
        let far = UUID()
        let connection = HermesConnection(baseUrl: "https://127.0.0.9:1", ticket: "far")
        let kept = KeptDashboardRuntime(
            client: HermesClient(connection: connection, profile: "default"),
            bridge: DashboardTicketBridge(baseURL: connection.baseUrl, dashboardID: far),
            connection: connection, keptAt: Date())
        appState.keptDashboardRuntimes[far] = kept
        let work = kept.runtime.botWork
        // As `keep` wires it, which needs an open connection.
        work.onRefusalGone = { appState.forgetSaidError($0) }
        work.setRefusal("W1 is still running.", profile: "furina", ref: "W1")
        appState.sayError("W1 is still running.", key: work.refusalKey("furina"))
        XCTAssertEqual(appState.saidErrors.count, 1)
        appState.dropKeptDashboardRuntime(far, keepingLists: true)
        XCTAssertNil(work.refusal("furina"))
        XCTAssertEqual(appState.saidErrors, [:])
    }

    // MARK: - A Duo's deck

    @Observable
    final class Deck {
        var card: String?
    }

    private struct DeckHost: View {
        let deck: Deck
        var body: some View { DeckCardErrors(cardInDeck: deck.card) }
    }

    private func pump(until done: () -> Bool = { false }, for seconds: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func show(_ deck: Deck, _ appState: AppState) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UIHostingController(rootView: DeckHost(deck: deck).environmentObject(appState))
        window.isHidden = false
        return window
    }

    /// The deck's own watcher, drawn as the chat draws it: a card that is
    /// answered leaves the deck while it's sent, and how that ended is said
    /// whether the card comes back or not.
    func testACardAnsweredInTheDeckSaysHowItsSendingEnded() throws {
        let appState = makeAppState()
        let deck = Deck()
        appState.applyApprovalActivity(approval("a6"), authoritative: false, commitsStreamedText: true)
        let row = try XCTUnwrap(appState.messages.last?.id)
        // What the chat gives the deck on a laptop's fold.
        let sync = { deck.card = appState.pendingClarifyMessageID }
        sync()
        XCTAssertEqual(deck.card, row)

        let window = try show(deck, appState)
        defer { window.isHidden = true }
        pump(for: 0.3)
        XCTAssertEqual(said, [], "A card that only waits has no error")

        func send() {
            appState.messages[appState.messages.count - 1].approval?.status = .submitting
            appState.messages[appState.messages.count - 1].approval?.error = nil
            sync()
            XCTAssertNil(deck.card, "A card being sent isn't in the deck")
            pump(for: 0.3)
        }
        func end(_ status: ApprovalActivity.Status, _ words: String) {
            appState.messages[appState.messages.count - 1].approval?.status = status
            appState.messages[appState.messages.count - 1].approval?.error = words
            sync()
        }

        send()
        end(.error, "It wasn't sent.")
        XCTAssertEqual(deck.card, row, "It comes back, with its error under the buttons")
        pump(until: { !said.isEmpty })
        pump(for: 0.3)
        XCTAssertEqual(said, ["It wasn't sent."])

        // Sent again, and it fails the same way.
        send()
        end(.error, "It wasn't sent.")
        pump(until: { said.count > 1 })
        XCTAssertEqual(said, ["It wasn't sent.", "It wasn't sent."])

        // Expired meanwhile: it stays out of the deck, and is said all the same.
        send()
        end(.expired, "This approval is no longer active.")
        XCTAssertNil(deck.card)
        pump(until: { said.count > 2 })
        XCTAssertEqual(said.last, "This approval is no longer active.")
        XCTAssertEqual(said.count, 3)
    }

    /// The next card comes while an answer is being sent, and the deck shows
    /// that one: how the first one's sending ended is said all the same.
    func testACardThatFailsOnceAnotherTookTheDeckIsSaid() throws {
        let appState = makeAppState()
        let deck = Deck()
        appState.applyApprovalActivity(approval("a7"), authoritative: false, commitsStreamedText: true)
        let first = try XCTUnwrap(appState.messages.last?.id)
        let sync = { deck.card = appState.pendingClarifyMessageID }
        sync()
        let window = try show(deck, appState)
        defer { window.isHidden = true }
        pump(for: 0.3)
        func end(_ status: ApprovalActivity.Status, _ words: String?) throws {
            let index = try XCTUnwrap(appState.messages.firstIndex { $0.id == first })
            appState.messages[index].approval?.status = status
            appState.messages[index].approval?.error = words
            sync()
        }

        try end(.submitting, nil)
        appState.applyApprovalActivity(approval("a8"), authoritative: false, commitsStreamedText: true)
        sync()
        XCTAssertNotEqual(deck.card, first)
        XCTAssertNotNil(deck.card, "The next card has the deck")
        pump(for: 0.3)
        try end(.error, "It wasn't sent.")
        XCTAssertNotEqual(deck.card, first)
        pump(until: { !said.isEmpty })
        XCTAssertEqual(said, ["It wasn't sent."])

        // Sent again from the transcript, and refused in the same words.
        try end(.submitting, nil)
        pump(for: 0.3)
        XCTAssertEqual(appState.saidErrors, [:], "Its words went with it")
        try end(.error, "It wasn't sent.")
        pump(until: { said.count > 1 })
        XCTAssertEqual(said.count, 2)
    }

    /// Four newer cards come while the first one's answer is still being
    /// sent: that one is said too when it then fails (#5520).
    func testACardWhoseAnswerFailsAfterFourNewerOnesIsSaid() throws {
        let appState = makeAppState()
        let deck = Deck()
        appState.applyApprovalActivity(approval("b1"), authoritative: false, commitsStreamedText: true)
        let first = try XCTUnwrap(appState.messages.last?.id)
        deck.card = first
        let window = try show(deck, appState)
        defer { window.isHidden = true }
        pump(for: 0.3)
        func end(_ status: ApprovalActivity.Status, _ words: String?) throws {
            let index = try XCTUnwrap(appState.messages.firstIndex { $0.id == first })
            appState.messages[index].approval?.status = status
            appState.messages[index].approval?.error = words
        }

        try end(.submitting, nil)
        for number in 2...5 {
            appState.applyApprovalActivity(approval("b\(number)"), authoritative: false, commitsStreamedText: true)
            deck.card = try XCTUnwrap(appState.messages.last?.id)
            pump(for: 0.2)
        }
        XCTAssertNotEqual(deck.card, first)
        XCTAssertTrue(appState.messages.contains { $0.id == first })
        try end(.error, "It wasn't sent.")
        pump(until: { !said.isEmpty })
        XCTAssertEqual(said, ["It wasn't sent."])
    }

    /// A question and a password that fail come back to the deck too.
    func testAFailedQuestionAndPasswordComeBackToTheDeck() {
        let appState = makeAppState()
        var asked = question("q6")
        asked.questions[0].status = .submitting
        appState.messages = [ChatMessage(id: "ask", role: .clarify, content: "", timestamp: "1", clarify: asked)]
        XCTAssertNil(appState.pendingClarifyMessageID)
        appState.messages[0].clarify?.questions[0].status = .error
        appState.messages[0].clarify?.questions[0].error = "It wasn't sent."
        XCTAssertEqual(appState.pendingClarifyMessageID, "ask")

        var secret = InputPromptActivity(requestId: "srq-6", sessionId: "s1", kind: .secret)
        secret.status = .submitting
        appState.messages = [ChatMessage(id: "key", role: .inputPrompt, content: "", timestamp: "1", inputPrompt: secret)]
        XCTAssertNil(appState.pendingClarifyMessageID)
        appState.messages[0].inputPrompt?.status = .error
        XCTAssertEqual(appState.pendingClarifyMessageID, "key")
    }

    // MARK: - A guest's pictures

    func testAGuestsPictureIsAButtonOnlyWhileAPressDoesSomething() {
        let url = URL(fileURLWithPath: "/tmp/picture.jpg")
        XCTAssertEqual(GuestPictureTile.press(.ready(url)), .open(url))
        XCTAssertEqual(GuestPictureTile.press(.failed), .retry)
        for outcome in [GuestDownloads.Outcome.none, .fetching(0.5), .unavailable] {
            XCTAssertNil(GuestPictureTile.press(outcome), "\(outcome)")
        }
    }

    func testAGuestsPictureSaysWhyItIsNotThere() {
        let url = URL(fileURLWithPath: "/tmp/picture.jpg")
        func state(_ outcome: GuestDownloads.Outcome, isDrawn: Bool = false, undecodable: Bool = false) -> String {
            GuestPictureTile.spokenState(outcome, isDrawn: isDrawn, undecodable: undecodable)
        }
        XCTAssertEqual(state(.failed), GuestFileWords.failed)
        XCTAssertEqual(state(.unavailable), GuestFileWords.unavailable)
        XCTAssertEqual(state(.ready(url), undecodable: true), GuestFileWords.failed)
        XCTAssertEqual(state(.ready(url), isDrawn: true), "")
        XCTAssertEqual(state(.fetching(0)), state(.ready(url)), "Still loading until it's drawn")
        XCTAssertFalse(state(.fetching(0)).isEmpty)
        // After a press, only an outcome with no file is said.
        XCTAssertEqual(GuestFileWords.spokenTrouble(.failed, name: "lake.png"), GuestFileWords.failed + " lake.png")
        XCTAssertNil(GuestFileWords.spokenTrouble(.ready(url), name: "lake.png"))
        XCTAssertNil(GuestFileWords.spokenTrouble(.fetching(0), name: "lake.png"))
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
    func testAReplyToATeammateIsNotToldAndAReportToTheUserIs() {
        let appState = makeAppState()
        let delivery = "Message from \u{1F916} Atlas (@atlas): Which shop?"
        XCTAssertNotNil(BotTeammateMessages.inbound(delivery), "This isn't a teammate's delivery any more: give it the new form")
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
