import XCTest
import SwiftUI
@testable import Conduit

/// Settings > Chat > Predictive (Predictive.swift): what Conduit asks the
/// plugin, how its answers are read, and what the suggestion row offers.
extension ChatTypographyTests {
    func testPredictiveSwitchesAreOffUntilTurnedOn() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "PredictiveTests-\(UUID().uuidString)"))
        XCTAssertFalse(Predictive.repliesEnabled(defaults))
        XCTAssertFalse(Predictive.pauseEnabled(defaults))
        XCTAssertFalse(Predictive.followUpEnabled(defaults))
        XCTAssertEqual(Predictive.replyCount(defaults), 3)
        XCTAssertEqual(Predictive.pauseDelay(defaults), 1.2)
        XCTAssertEqual(Predictive.followUpDelay(defaults), 60)
        XCTAssertEqual(Predictive.model(defaults), .fast)
        // A stored value off the menu reads as the default.
        defaults.set(4, forKey: Predictive.replyCountKey)
        XCTAssertEqual(Predictive.replyCount(defaults), 3)
    }

    func testAFollowUpCheckSendsWhatConduitMeasured() throws {
        let facts = Predictive.TurnFacts(lastReplySeconds: 192, onScreenSeconds: 160, check: 2, localTime: "Sunday 09:14")
        let body = Predictive.body(
            kind: .turn, sessionID: "s1", count: 1, facts: facts,
            language: "French", model: .chat, wait: Predictive.turnWait
        )
        XCTAssertEqual(body["kind"] as? String, "turn")
        XCTAssertEqual(body["session_id"] as? String, "s1")
        XCTAssertEqual(body["model"] as? String, "chat")
        let measured = try XCTUnwrap(body["facts"] as? [String: Any])
        XCTAssertEqual(measured["last_reply_s"] as? Int, 192)
        XCTAssertEqual(measured["on_screen_s"] as? Int, 160)
        XCTAssertEqual(measured["check"] as? Int, 2)
        XCTAssertEqual(measured["max_checks"] as? Int, Predictive.maximumChecks)
        XCTAssertEqual(measured["local_time"] as? String, "Sunday 09:14")
        XCTAssertNil(body["draft"])
    }

    /// The user's instructions (issue 2970): each kind sends only its own,
    /// blank sends nothing, and the limit is the plugin's, in scalars.
    func testEachKindSendsOnlyItsOwnInstructions() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "PredictiveInstructionsTests-\(UUID().uuidString)"))
        XCTAssertNil(Predictive.instructions(.replies, defaults))
        defaults.set("  Favor next steps.\n", forKey: Predictive.repliesInstructionsKey)
        defaults.set(" \n ", forKey: Predictive.pauseInstructionsKey)
        defaults.set("Only for results.", forKey: Predictive.followUpInstructionsKey)
        XCTAssertEqual(Predictive.instructions(.replies, defaults), "Favor next steps.")
        XCTAssertNil(Predictive.instructions(.draft, defaults), "blank is none")
        XCTAssertEqual(Predictive.instructions(.turn, defaults), "Only for results.")

        let replies = Predictive.body(kind: .replies, sessionID: "s1", count: 3, language: "English", model: .fast,
                                      wait: Predictive.repliesWait, instructions: Predictive.instructions(.replies, defaults))
        XCTAssertEqual(replies["custom_instructions"] as? String, "Favor next steps.")
        let draft = Predictive.body(kind: .draft, sessionID: "s1", count: 3, draft: "Can you", language: "English",
                                    model: .fast, wait: Predictive.draftWait, instructions: Predictive.instructions(.draft, defaults))
        XCTAssertNil(draft["custom_instructions"], "no field without instructions, as before")
        XCTAssertNil(Predictive.body(kind: .replies, sessionID: "s1", count: 3, language: "English", model: .fast,
                                     wait: 1, instructions: "")["custom_instructions"])
    }

    func testInstructionsAreCutAtThePluginsLimitAtAWholeCharacter() {
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}" // 1 Character, 5 scalars
        let fits = String(repeating: "a", count: Predictive.maximumInstructionsScalars)
        XCTAssertEqual(Predictive.clippedInstructions(fits), fits)
        let over = String(repeating: "a", count: Predictive.maximumInstructionsScalars - 2) + family
        let clipped = Predictive.clippedInstructions(over)
        XCTAssertEqual(clipped, String(repeating: "a", count: Predictive.maximumInstructionsScalars - 2),
                       "the emoji that would cross the limit goes whole")
        XCTAssertLessThanOrEqual(clipped.unicodeScalars.count, Predictive.maximumInstructionsScalars)
    }

    /// Editing one kind's instructions drops the guesses made under the old
    /// ones for that kind only, and the next question asks afresh.
    @MainActor
    func testEditedInstructionsDropOnlyThatKindsGuesses() {
        let defaults = makeScratchDefaults("PredictiveInstructionsEditTests")
        let state = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        state.predictiveSender = { _ in [:] }
        XCTAssertTrue(state.predictiveInstructionsAreServed)
        let anchor = PredictiveStore.Anchor(sessionID: "s1", messageID: "a1")
        state.predictive.showReplies([Predictive.Guess(text: "Thanks", p: 0.8)], for: anchor)
        state.shownChat.predictiveRepliesAsked = anchor
        state.predictive.draftChanged("Can you")
        state.predictive.showDraftGuesses(next: [Predictive.Guess(text: " check", p: 0.7)], replies: [], for: "Can you")
        state.shownChat.predictiveDraftAsked = ("s1", "Can you")

        state.predictiveInstructionsChanged(.turn)
        XCTAssertEqual(state.predictive.replies.count, 1, "follow-up instructions leave replies alone")
        XCTAssertEqual(state.predictive.answeredDraft, "Can you")

        state.predictiveInstructionsChanged(.replies)
        XCTAssertTrue(state.predictive.replies.isEmpty)
        XCTAssertNil(state.shownChat.predictiveRepliesAsked, "asked afresh")
        XCTAssertEqual(state.predictive.answeredDraft, "Can you", "a draft's guesses stay")

        state.predictiveInstructionsChanged(.draft)
        XCTAssertNil(state.predictive.answeredDraft)
        XCTAssertNil(state.shownChat.predictiveDraftAsked)
    }

    func testGuessesComeBestFirst() {
        let guesses = Predictive.guesses([
            ["text": "Remind me tonight", "p": 0.2],
            ["text": "Raise the quota", "p": 0.7],
            ["text": "   ", "p": 0.9],
            ["p": 0.5],
            // Too long for a chip: dropped, never cut short.
            ["text": String(repeating: "a", count: Predictive.maxGuessLength + 1), "p": 0.95],
        ])
        XCTAssertEqual(guesses.map(\.text), ["Raise the quota", "Remind me tonight"])
        XCTAssertEqual(Predictive.guesses(nil), [])
        XCTAssertEqual(Predictive.guesses("not a list"), [])
    }

    func testADraftIsMeasuredAsThePluginMeasuresIt() {
        // One family emoji: 1 Character, 7 Unicode scalars (Python's len).
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}"
        XCTAssertEqual(family.count, 1)
        XCTAssertEqual(family.unicodeScalars.count, 7)
        // 300 of them is 300 Characters but 2,100 scalars: over the plugin's
        // limit, so it isn't asked about (it would get a 400).
        XCTAssertFalse(Predictive.fitsQuestion(String(repeating: family, count: 300)))
        XCTAssertTrue(Predictive.fitsQuestion(String(repeating: family, count: 285)))
        XCTAssertTrue(Predictive.fitsQuestion(String(repeating: "a", count: Predictive.maximumDraftScalars)))
        XCTAssertFalse(Predictive.fitsQuestion(String(repeating: "a", count: Predictive.maximumDraftScalars + 1)))
        // A draft that fits is sent whole, never cut.
        let draft = String(repeating: family, count: 285)
        let body = Predictive.body(
            kind: .draft, sessionID: "s1", count: 3, draft: draft,
            language: "English", model: .fast, wait: Predictive.draftWait
        )
        XCTAssertEqual(body["draft"] as? String, draft)
    }

    func testAGuessUpToTheLimitIsKept() {
        // The plugin keeps replies up to 200 code points (issue 1670); one of
        // 200 ASCII characters is a chip.
        let longest = String(repeating: "a", count: Predictive.maxGuessLength)
        XCTAssertEqual(Predictive.guesses([["text": longest, "p": 0.5]]).map(\.text), [longest])
    }

    func testAFollowUpIsOnlyTakenWithItsHiddenTurn() {
        let yes = Predictive.turnAnswer(["take_turn": true, "why": "Worth a check.", "nudge": "[Conduit] …", "ask_again_in_seconds": NSNull()])
        XCTAssertTrue(yes.takeTurn)
        XCTAssertEqual(yes.why, "Worth a check.")
        XCTAssertEqual(yes.nudge, "[Conduit] …")
        XCTAssertFalse(Predictive.turnAnswer(["take_turn": true]).takeTurn)
        let later = Predictive.turnAnswer(["take_turn": false, "ask_again_in_seconds": 5])
        XCTAssertFalse(later.takeTurn)
        XCTAssertEqual(later.askAgain, 30)
        XCTAssertEqual(Predictive.turnAnswer(["take_turn": false, "ask_again_in_seconds": 99_999]).askAgain, 900)
        XCTAssertNil(Predictive.turnAnswer(["take_turn": false]).askAgain)
    }

    func testAContinuationFollowsTheDraftAsItIsTyped() {
        // As asked.
        XCTAssertEqual(Predictive.remainder(of: " the share", askedFor: "Can you delete", draft: "Can you delete"), " the share")
        // The user typed its start meanwhile: the rest is offered.
        XCTAssertEqual(Predictive.remainder(of: " the share", askedFor: "Can you delete", draft: "Can you delete th"), "e share")
        // Typed all of it, or went elsewhere: nothing.
        XCTAssertNil(Predictive.remainder(of: " the share", askedFor: "Can you delete", draft: "Can you delete the share"))
        XCTAssertNil(Predictive.remainder(of: " the share", askedFor: "Can you delete", draft: "Can you delete my"))
        XCTAssertNil(Predictive.remainder(of: " the share", askedFor: "Can you delete", draft: "Could you"))
        XCTAssertEqual(Predictive.inserting(" the share", into: "Can you delete"), "Can you delete the share")
    }

    func testTheLocalTimeNamesTheDayInEnglish() throws {
        let date = try XCTUnwrap(Predictive.date(fromTimestamp: "2026-10-25T13:14:00Z"))
        let toronto = try XCTUnwrap(TimeZone(identifier: "America/Toronto"))
        XCTAssertEqual(Predictive.localTime(date, timeZone: toronto), "Sunday 09:14")
        XCTAssertNotNil(Predictive.date(fromTimestamp: "2026-10-25T13:14:00.250Z"))
        XCTAssertNil(Predictive.date(fromTimestamp: "yesterday"))
    }

    @MainActor
    func testTheRowShowsRepliesUntilTypingAndTheDraftsGuessesWhileItFits() {
        let store = PredictiveStore()
        let anchor = PredictiveStore.Anchor(sessionID: "s1", messageID: "a1")
        store.setScreen(anchor)
        XCTAssertFalse(store.isShowing)
        store.showReplies([.init(text: "Thanks!", p: 0.8)], for: anchor)
        XCTAssertTrue(store.isShowing)
        XCTAssertEqual(store.currentReplies.map(\.text), ["Thanks!"])

        // Typing folds the row; the replies wait behind its button.
        store.draftChanged("Can you delete")
        XCTAssertTrue(store.isFolded)
        XCTAssertEqual(store.currentReplies, [])
        store.showDraftGuesses(next: [.init(text: " the share", p: 0.6)],
                               replies: [.init(text: "Can you delete old snapshots?", p: 0.5)],
                               for: "Can you delete")
        XCTAssertFalse(store.isFolded)
        XCTAssertEqual(store.currentNext.map(\.text), [" the share"])
        XCTAssertEqual(store.currentReplies.map(\.text), ["Can you delete old snapshots?"])
        store.draftChanged("Can you delete th")
        XCTAssertEqual(store.currentNext.map(\.text), ["e share"])

        // An emptied composer brings the replies back.
        store.draftChanged("")
        XCTAssertFalse(store.isFolded)
        XCTAssertEqual(store.currentReplies.map(\.text), ["Thanks!"])

        // Another reply on screen: the old guesses go.
        store.setScreen(.init(sessionID: "s1", messageID: "a2"))
        XCTAssertFalse(store.isShowing)
        // Hidden in a chat: nothing shows there.
        store.showReplies([.init(text: "Okay", p: 0.5)], for: .init(sessionID: "s1", messageID: "a2"))
        store.hide(sessionID: "s1")
        XCTAssertFalse(store.isShowing)
    }

    @MainActor
    func testGuessesForADraftTypedOnMeanwhileWaitBehindTheButton() {
        let store = PredictiveStore()
        let anchor = PredictiveStore.Anchor(sessionID: "s1", messageID: "a1")
        store.setScreen(anchor)
        store.draftChanged("Can you delete")
        store.draftChanged("Can you delete th")
        store.showDraftGuesses(next: [.init(text: " the share", p: 0.6)], replies: [], for: "Can you delete")
        XCTAssertTrue(store.isFolded)
        XCTAssertEqual(store.currentNext.map(\.text), ["e share"])
    }

    @MainActor
    func testAFollowUpThatFailedOrWasInterruptedEnds() {
        let events: [StreamEvent] = [
            .messageError(sessionId: "s1", message: "gateway exploded"),
            .messageInterrupted(sessionId: "s1"),
        ]
        for event in events {
            let defaults = makeScratchDefaults("PredictiveFollowUpTests")
            let state = AppState(
                defaults: defaults,
                loadSavedConnection: false,
                sessionPresentationCache: SessionPresentationCache(defaults: defaults)
            )
            state.sessions = [SessionSummary(
                id: "s1", alternateIds: [], title: "s1", model: "Hermes", updatedLabel: "now",
                profile: "default", source: .chat, isActive: false, isArchived: false, lineageRootId: nil
            )]
            state.activeSessionId = "s1"
            state.shownChat.predictiveFollowUpTurn = ("s1", "Worth a check.", nil)
            state.handleStreamEvent(event)
            XCTAssertNil(state.shownChat.predictiveFollowUpTurn, "\(event)")
            XCTAssertTrue(state.predictive.followUpReasons.isEmpty)
        }
    }

    @MainActor
    func testAQueuedFollowUpTagsItsOwnReplyNotTheTurnAhead() {
        let defaults = makeScratchDefaults("PredictiveQueuedTests")
        let state = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        state.activeSessionId = "s1"
        state.messages = [ChatMessage(id: "a1", role: .assistant, content: "Done.", timestamp: "now")]
        state.shownChat.predictiveFollowUpTurn = ("s1", "Worth a check.", "a1")
        state.shownChat.predictiveFollowUpQueued = true

        state.messages.append(ChatMessage(id: "a2", role: .assistant, content: "Another client's reply.", timestamp: "now"))
        state.predictiveTurnSettled(sessionId: "s1")
        XCTAssertTrue(state.predictive.followUpReasons.isEmpty, "the turn ahead isn't Hermes following up")
        XCTAssertEqual(state.shownChat.predictiveFollowUpTurn?.after, "a2")
        XCTAssertFalse(state.shownChat.predictiveFollowUpQueued)

        state.messages.append(ChatMessage(id: "a3", role: .assistant, content: "One more thing.", timestamp: "now"))
        state.predictiveTurnSettled(sessionId: "s1")
        XCTAssertEqual(state.predictive.followUpReasons["a3"], "Worth a check.")
        XCTAssertNil(state.shownChat.predictiveFollowUpTurn)
    }

    /// A draft over the plugin's limit is never asked about, by ⋯ > Refresh
    /// either; one at the limit is (issue 1670).
    @MainActor
    func testADraftOverThePluginsLimitIsNeverAskedAbout() {
        let defaults = makeScratchDefaults("PredictiveDraftLimitTests")
        let state = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        state.predictiveSender = { _ in [:] }
        state.activeSessionId = "s1"
        state.messages = [ChatMessage(id: "a1", role: .assistant, content: "Done.", timestamp: "now")]
        XCTAssertNotNil(state.predictiveAnchor)

        let over = String(repeating: "a", count: Predictive.maximumDraftScalars + 1)
        state.predictive.draftChanged(over)
        state.refreshPredictions()
        XCTAssertNil(state.shownChat.predictiveDraftAsked, "a draft over the limit isn't asked about")

        let atLimit = String(repeating: "a", count: Predictive.maximumDraftScalars)
        state.predictive.draftChanged(atLimit)
        state.refreshPredictions()
        XCTAssertEqual(state.shownChat.predictiveDraftAsked?.draft, atLimit, "one at the limit is")
    }

    @MainActor
    func testReviewsKeepPredictionsAndFollowUpOnTheAnswer() throws {
        let defaults = makeScratchDefaults("PredictiveReviewTests")
        let state = AppState(defaults: defaults, loadSavedConnection: false,
                             sessionPresentationCache: SessionPresentationCache(defaults: defaults))
        state.predictiveSender = { _ in [:] }
        state.activeSessionId = "s1"
        let review = ReviewActivity(summary: "Memory updated", details: nil, fullSessionId: nil)
        state.messages = [ChatMessage(id: "a1", role: .assistant, content: "Done.", timestamp: "1")]
        state.updatePredictiveScreen()
        let anchor = try XCTUnwrap(state.predictive.screen)
        let idle = state.shownChat.predictiveFollowUp.idleSince
        for id in ["r1", "r2"] {
            state.messages.append(ChatMessage(id: id, role: .system, content: review.summary, timestamp: "2", review: review))
            state.updatePredictiveScreen()
            XCTAssertEqual(state.predictiveAnchor, anchor)
            XCTAssertEqual(state.predictive.screen, anchor)
            XCTAssertEqual(state.shownChat.predictiveFollowUp.idleSince, idle)
        }
        state.shownChat.predictiveFollowUpTurn = ("s1", "Worth a check.", "a1")
        state.shownChat.predictiveFollowUpQueued = true
        state.predictiveTurnSettled(sessionId: "s1")
        XCTAssertEqual(state.shownChat.predictiveFollowUpTurn?.after, "a1")
        state.messages.append(ChatMessage(id: "a2", role: .assistant, content: "Done.", timestamp: "3"))
        state.messages.append(ChatMessage(id: "r3", role: .system, content: review.summary, timestamp: "4", review: review))
        state.predictiveTurnSettled(sessionId: "s1")
        XCTAssertEqual(state.predictive.followUpReasons["a2"], "Worth a check.")
        XCTAssertNil(state.predictive.followUpReasons["a1"])
        XCTAssertEqual(state.shownChat.predictiveReplyEnded?.anchor.messageID, "a2")
        for role in [MessageRole.user, .system] {
            state.messages.append(ChatMessage(id: "boundary", role: role, content: "Stop", timestamp: "5"))
            state.messages.append(ChatMessage(id: "r4", role: .system, content: review.summary, timestamp: "6", review: review))
            XCTAssertNil(state.predictiveAnchor)
            state.messages.removeLast(2)
        }
    }

    /// A system notice merged into the last row anchors no guesses and no
    /// follow-up clock.
    @MainActor
    func testASystemNoticeInTheLastRowIsNotAnAnchor() {
        let defaults = makeScratchDefaults("PredictiveNoticeTests")
        let state = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        state.predictiveSender = { _ in [:] }
        state.activeSessionId = "s1"
        state.messages = [ChatMessage(id: "a1", role: .assistant, content: "Done.", timestamp: "now")]
        XCTAssertEqual(state.predictiveAnchor?.messageID, "a1", "a reply anchors")
        state.messages[0].content = "Context compacted."
        state.messages[0].rawContent = "[System: Context compacted.]"
        XCTAssertNil(state.predictiveAnchor)
    }

    /// While a follow-up waits its turn in a chat, no second one is
    /// checked for there: it would restart the count of messages ahead.
    @MainActor
    func testNoSecondFollowUpIsCheckedWhileOneWaits() throws {
        UserDefaults.standard.set(true, forKey: Predictive.followUpKey)
        defer { UserDefaults.standard.removeObject(forKey: Predictive.followUpKey) }
        let defaults = makeScratchDefaults("PredictiveSecondFollowUpTests")
        let state = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        state.predictiveSender = { _ in [:] }
        state.activeSessionId = "s1"
        state.messages = [ChatMessage(id: "a1", role: .assistant, content: "Done.", timestamp: "now")]
        let anchor = try XCTUnwrap(state.predictiveAnchor)
        state.shownChat.predictiveFollowUpTurn = ("s1", "Worth a check.", "a0")
        state.startPredictiveFollowUpClock(for: anchor)
        XCTAssertNil(state.shownChat.predictiveFollowUpTask)
        state.shownChat.predictiveFollowUpTurn = nil
        state.startPredictiveFollowUpClock(for: anchor)
        XCTAssertNotNil(state.shownChat.predictiveFollowUpTask, "the clock runs once nothing waits")
        state.stopPredictiveFollowUpClock()
    }

    /// A follow-up check the host couldn't answer for a while (a guess for
    /// the chat still running, too many at once, a timeout, the connection
    /// dropping) is asked again after the shortest wait Hermes may ask for,
    /// within the reply's checks. One that won't change (the chat closed on
    /// the host, a bad request) ends the checks for the reply (#1669).
    @MainActor
    func testAFollowUpCheckTheHostWasTooBusyForIsAskedAgain() async throws {
        UserDefaults.standard.set(true, forKey: Predictive.followUpKey)
        defer { UserDefaults.standard.removeObject(forKey: Predictive.followUpKey) }
        let defaults = makeScratchDefaults("PredictiveCheckRetryTests")
        let state = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        defer { state.stopPredictiveFollowUpClock() }
        state.predictiveSender = { _ in [:] }
        state.activeSessionId = "s1"
        state.messages = [ChatMessage(id: "a1", role: .assistant, content: "Done.", timestamp: "now")]
        let anchor = try XCTUnwrap(state.predictiveAnchor)
        let busy: [Error] = [
            DashboardTicketBridgeError.http(status: 429, detail: "A prediction for this chat is still running"),
            DashboardTicketBridgeError.http(status: 503, detail: "The host is busy with other predictions; try again shortly"),
            DashboardTicketBridgeError.http(status: 504, detail: "The prediction took too long"),
            DashboardTicketBridgeError.http(status: 0, detail: ""),
            DashboardTicketBridgeError.notReady,
            URLError(.networkConnectionLost),
        ]
        for error in busy {
            state.predictiveSender = { _ in throw error }
            state.shownChat.predictiveFollowUp = PredictiveFollowUpState(anchor: anchor)
            let asked = Date()
            await state.checkPredictiveFollowUp(for: anchor)
            XCTAssertFalse(state.shownChat.predictiveFollowUp.stopped, "\(error)")
            let next = try XCTUnwrap(state.shownChat.predictiveFollowUp.nextCheck, "\(error)")
            XCTAssertEqual(next.timeIntervalSince(asked), TimeInterval(Predictive.askAgainRange.lowerBound), accuracy: 5)
            XCTAssertNotNil(state.shownChat.predictiveFollowUpTask, "the next check is on the clock: \(error)")
            state.stopPredictiveFollowUpClock()
        }
        // Writing meanwhile starts the idle time over: the retry waits the
        // chosen time from when the composer is empty again.
        state.predictiveSender = { _ in throw DashboardTicketBridgeError.http(status: 429, detail: "") }
        state.shownChat.predictiveFollowUp = PredictiveFollowUpState(anchor: anchor)
        await state.checkPredictiveFollowUp(for: anchor)
        XCTAssertNotNil(state.shownChat.predictiveFollowUp.nextCheck)
        state.predictiveDraftChanged("Actually")
        state.predictiveDraftChanged("")
        XCTAssertFalse(state.shownChat.predictiveFollowUp.stopped)
        XCTAssertGreaterThan(TimeInterval(Predictive.followUpDelay()), TimeInterval(Predictive.askAgainRange.lowerBound))
        XCTAssertEqual(state.predictiveFollowUpDue.timeIntervalSinceNow, TimeInterval(Predictive.followUpDelay()),
                       accuracy: 5, "the chosen wait applies again, not the sooner retry")
        state.stopPredictiveFollowUpClock()
        // The reply's last check isn't followed by another.
        state.predictiveSender = { _ in throw DashboardTicketBridgeError.http(status: 429, detail: "") }
        state.shownChat.predictiveFollowUp = PredictiveFollowUpState(anchor: anchor, checks: Predictive.maximumChecks - 1)
        await state.checkPredictiveFollowUp(for: anchor)
        XCTAssertTrue(state.shownChat.predictiveFollowUp.stopped, "the checks ran out")
        let final: [Error] = [
            DashboardTicketBridgeError.http(status: 404, detail: "That chat isn't open on the host"),
            DashboardTicketBridgeError.http(status: 400, detail: "bad request"),
            DashboardTicketBridgeError.signInRequired,
        ]
        for error in final {
            state.predictiveSender = { _ in throw error }
            state.shownChat.predictiveFollowUp = PredictiveFollowUpState(anchor: anchor)
            await state.checkPredictiveFollowUp(for: anchor)
            XCTAssertTrue(state.shownChat.predictiveFollowUp.stopped, "\(error)")
        }
    }

    /// A turn ending while the hidden prompt is still on its way is the one
    /// ahead: it isn't tagged, and the follow-up isn't counted as queued
    /// behind another.
    @MainActor
    func testATurnEndingWhileTheFollowUpIsSentIsTheTurnAhead() {
        let defaults = makeScratchDefaults("PredictiveSendingTests")
        let state = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        state.activeSessionId = "s1"
        state.messages = [ChatMessage(id: "a1", role: .assistant, content: "Done.", timestamp: "now")]
        state.shownChat.predictiveFollowUpTurn = ("s1", "Worth a check.", "a1")
        state.shownChat.predictiveFollowUpSending = true

        state.messages.append(ChatMessage(id: "a2", role: .assistant, content: "Another client's reply.", timestamp: "now"))
        state.predictiveTurnSettled(sessionId: "s1")
        XCTAssertTrue(state.predictive.followUpReasons.isEmpty, "the turn ahead isn't Hermes following up")
        XCTAssertEqual(state.shownChat.predictiveFollowUpTurn?.after, "a2")
        XCTAssertTrue(state.shownChat.predictiveFollowUpAheadEnded)
    }

    /// A reply to a message someone sent, queued ahead of the hidden
    /// prompt, isn't Hermes following up: the tag waits for the reply after.
    @MainActor
    func testAQueuedFollowUpTwoTurnsBehindTagsItsOwnReply() {
        let defaults = makeScratchDefaults("PredictiveTwoAheadTests")
        let state = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        state.activeSessionId = "s1"
        let queuedAt = Date()
        state.messages = [ChatMessage(id: "a1", role: .assistant, content: "Working on it.", timestamp: "now")]
        state.shownChat.predictiveFollowUpTurn = ("s1", "Worth a check.", "a1")
        state.shownChat.predictiveFollowUpQueued = true
        state.shownChat.predictiveFollowUpQueuedAt = queuedAt

        state.messages.append(ChatMessage(id: "a2", role: .assistant, content: "Done.", timestamp: "now"))
        state.predictiveTurnSettled(sessionId: "s1")
        state.messages.append(ChatMessage(id: "u1", role: .user, content: "And the other one?",
                                          timestamp: Self.isoTimestamp(queuedAt.addingTimeInterval(-5))))
        state.messages.append(ChatMessage(id: "a3", role: .assistant, content: "That too.", timestamp: "now"))
        state.predictiveTurnSettled(sessionId: "s1")
        XCTAssertTrue(state.predictive.followUpReasons.isEmpty, "a reply to someone's message isn't a follow-up")
        XCTAssertEqual(state.shownChat.predictiveFollowUpTurn?.after, "a2")
        XCTAssertEqual(state.shownChat.predictiveFollowUpTurnsAhead, 1)

        state.messages.append(ChatMessage(id: "a4", role: .assistant, content: "One more thing.", timestamp: "now"))
        state.predictiveTurnSettled(sessionId: "s1")
        XCTAssertEqual(state.predictive.followUpReasons["a4"], "Worth a check.")
        XCTAssertNil(state.shownChat.predictiveFollowUpTurn)
    }

    /// A follow-up whose reply was never seen to end stops waiting after a
    /// few turns of other messages.
    @MainActor
    func testAFollowUpStopsWaitingAfterAFewTurnsOfOtherMessages() {
        let defaults = makeScratchDefaults("PredictiveTurnsAheadTests")
        let state = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        state.activeSessionId = "s1"
        let queuedAt = Date()
        state.messages = [ChatMessage(id: "a0", role: .assistant, content: "Done.", timestamp: "now")]
        state.shownChat.predictiveFollowUpTurn = ("s1", "Worth a check.", "a0")
        state.shownChat.predictiveFollowUpQueuedAt = queuedAt
        for turn in 1...(AppState.predictiveFollowUpMaximumTurnsAhead + 1) {
            state.messages.append(ChatMessage(id: "u\(turn)", role: .user, content: "Next?",
                                              timestamp: Self.isoTimestamp(queuedAt.addingTimeInterval(-10))))
            state.messages.append(ChatMessage(id: "a\(turn)", role: .assistant, content: "Sure.", timestamp: "now"))
            state.predictiveTurnSettled(sessionId: "s1")
        }
        XCTAssertNil(state.shownChat.predictiveFollowUpTurn)
        XCTAssertTrue(state.predictive.followUpReasons.isEmpty)
    }

    /// A message sent after the hidden prompt runs after it: the reply
    /// that ends first is still Hermes following up.
    @MainActor
    func testAMessageSentAfterTheFollowUpDoesNotMoveItsTag() {
        for queued in [false, true] {
            let defaults = makeScratchDefaults("PredictiveSentAfterTests\(queued)")
            let state = AppState(
                defaults: defaults,
                loadSavedConnection: false,
                sessionPresentationCache: SessionPresentationCache(defaults: defaults)
            )
            let sentAt = Date()
            state.activeSessionId = "s1"
            state.messages = [ChatMessage(id: "a1", role: .assistant, content: "Done.", timestamp: "now")]
            state.shownChat.predictiveFollowUpTurn = ("s1", "Worth a check.", "a1")
            // Queued behind a turn that has since ended, or run at once.
            state.shownChat.predictiveFollowUpQueuedAt = queued ? sentAt : nil
            state.messages.append(ChatMessage(id: "u1", role: .user, content: "Also, the list?",
                                              timestamp: Self.isoTimestamp(sentAt.addingTimeInterval(2))))
            state.messages.append(ChatMessage(id: "a2", role: .assistant, content: "One more thing.", timestamp: "now"))
            state.predictiveTurnSettled(sessionId: "s1")
            XCTAssertEqual(state.predictive.followUpReasons["a2"], "Worth a check.", "queued: \(queued)")
            XCTAssertNil(state.shownChat.predictiveFollowUpTurn)
        }
    }

    /// A row the follow-up was sent after that's gone from the chat (a
    /// reload) proves nothing about who wrote the reply, so it's not tagged.
    @MainActor
    func testAMissingStartingRowFindsNoMessageAhead() {
        let queuedAt = Date()
        let messages = [
            ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: Self.isoTimestamp(queuedAt.addingTimeInterval(-60))),
            ChatMessage(id: "a1", role: .assistant, content: "Hello.", timestamp: "now"),
        ]
        XCTAssertEqual(AppState.messagesSentAhead(after: "gone", before: queuedAt, in: messages), 0)
        XCTAssertEqual(AppState.messagesSentAhead(after: nil, before: queuedAt, in: messages), 1)
        XCTAssertEqual(AppState.messagesSentAhead(after: "u1", before: queuedAt, in: messages), 0)

        // Nor does the reply after it get the tag.
        let defaults = makeScratchDefaults("PredictiveMissingRowTests")
        let state = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        state.activeSessionId = "s1"
        state.messages = messages
        state.shownChat.predictiveFollowUpTurn = ("s1", "Worth a check.", "gone")
        state.shownChat.predictiveFollowUpQueuedAt = queuedAt
        state.messages.append(ChatMessage(id: "a2", role: .assistant, content: "One more thing.", timestamp: "now"))
        state.predictiveTurnSettled(sessionId: "s1")
        XCTAssertTrue(state.predictive.followUpReasons.isEmpty)
        XCTAssertNil(state.shownChat.predictiveFollowUpTurn)
    }

    /// Two messages queued ahead whose rows land together, before either
    /// reply: both replies are theirs, and the one after is Hermes'.
    @MainActor
    func testTwoMessagesQueuedAheadAreBothCountedOff() {
        let defaults = makeScratchDefaults("PredictiveTwoRowsAheadTests")
        let state = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        let queuedAt = Date()
        let before = Self.isoTimestamp(queuedAt.addingTimeInterval(-5))
        state.activeSessionId = "s1"
        state.messages = [ChatMessage(id: "a1", role: .assistant, content: "Done.", timestamp: "now")]
        state.shownChat.predictiveFollowUpTurn = ("s1", "Worth a check.", "a1")
        state.shownChat.predictiveFollowUpQueuedAt = queuedAt
        state.messages.append(ChatMessage(id: "u1", role: .user, content: "First?", timestamp: before))
        state.messages.append(ChatMessage(id: "u2", role: .user, content: "Second?", timestamp: before))
        for reply in ["a2", "a3"] {
            state.messages.append(ChatMessage(id: reply, role: .assistant, content: "Sure.", timestamp: "now"))
            state.predictiveTurnSettled(sessionId: "s1")
        }
        XCTAssertTrue(state.predictive.followUpReasons.isEmpty)
        state.messages.append(ChatMessage(id: "a4", role: .assistant, content: "One more thing.", timestamp: "now"))
        state.predictiveTurnSettled(sessionId: "s1")
        XCTAssertEqual(state.predictive.followUpReasons["a4"], "Worth a check.")
    }

    /// A message another client sent that the chat hasn't read yet: the
    /// reply ending next may be its, so nothing is tagged. Once its row is
    /// read and runs after the follow-up, the follow-up's reply is tagged.
    @MainActor
    func testAMessageSentElsewhereAndNotYetReadStopsTheTag() {
        for read in [false, true] {
            let defaults = makeScratchDefaults("PredictiveElsewhereTests\(read)")
            let state = AppState(
                defaults: defaults,
                loadSavedConnection: false,
                sessionPresentationCache: SessionPresentationCache(defaults: defaults)
            )
            let sentAt = Date()
            state.activeSessionId = "s1"
            state.messages = [ChatMessage(id: "a1", role: .assistant, content: "Done.", timestamp: "now")]
            state.shownChat.predictiveFollowUpTurn = ("s1", "Worth a check.", "a1")
            state.shownChat.predictiveFollowUpQueuedAt = sentAt
            state.handleStreamEvent(.userMessage(sessionId: "s1", rowId: 42, text: "From the desktop", origin: nil))
            if read {
                state.messages.append(ChatMessage(id: "u1", role: .user, content: "From the desktop",
                                                  timestamp: Self.isoTimestamp(sentAt.addingTimeInterval(2)), rowId: 42))
            }
            state.messages.append(ChatMessage(id: "a2", role: .assistant, content: "One more thing.", timestamp: "now"))
            state.predictiveTurnSettled(sessionId: "s1")
            XCTAssertEqual(state.predictive.followUpReasons["a2"], read ? "Worth a check." : nil, "read: \(read)")
            XCTAssertNil(state.shownChat.predictiveFollowUpTurn)
        }
    }

    /// A message another client queued ahead of the follow-up, read in
    /// before the turn the follow-up waited behind ended: its reply still
    /// isn't tagged, and the one after is.
    @MainActor
    func testAMessageReadInBeforeTheTurnAheadEndsIsStillCountedOff() {
        let defaults = makeScratchDefaults("PredictiveReadEarlyTests")
        let state = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        let queuedAt = Date()
        state.activeSessionId = "s1"
        state.messages = [ChatMessage(id: "a1", role: .assistant, content: "Working on it.", timestamp: "now")]
        state.shownChat.predictiveFollowUpTurn = ("s1", "Worth a check.", "a1")
        state.shownChat.predictiveFollowUpQueued = true
        state.shownChat.predictiveFollowUpQueuedAt = queuedAt
        state.handleStreamEvent(.userMessage(sessionId: "s1", rowId: 7, text: "And the other one?", origin: nil))
        state.messages.append(ChatMessage(id: "u1", role: .user, content: "And the other one?",
                                          timestamp: Self.isoTimestamp(queuedAt.addingTimeInterval(-5)), rowId: 7))
        state.messages.append(ChatMessage(id: "a2", role: .assistant, content: "Done.", timestamp: "now"))
        state.predictiveTurnSettled(sessionId: "s1")
        state.messages.append(ChatMessage(id: "a3", role: .assistant, content: "That too.", timestamp: "now"))
        state.predictiveTurnSettled(sessionId: "s1")
        XCTAssertTrue(state.predictive.followUpReasons.isEmpty)
        state.messages.append(ChatMessage(id: "a4", role: .assistant, content: "One more thing.", timestamp: "now"))
        state.predictiveTurnSettled(sessionId: "s1")
        XCTAssertEqual(state.predictive.followUpReasons["a4"], "Worth a check.")
    }

    /// This device's own message, announced back to it, isn't someone
    /// else's: the follow-up's reply is still tagged.
    @MainActor
    func testThisDevicesOwnMessageAnnouncedBackKeepsTheTag() {
        let defaults = makeScratchDefaults("PredictiveOwnEchoTests")
        let state = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        let sentAt = Date()
        state.activeSessionId = "s1"
        state.messages = [ChatMessage(id: "a1", role: .assistant, content: "Done.", timestamp: "now")]
        state.shownChat.predictiveFollowUpTurn = ("s1", "Worth a check.", "a1")
        state.shownChat.predictiveFollowUpQueuedAt = sentAt
        state.messages.append(ChatMessage(id: "u1", role: .user, content: "Also, the list?",
                                          timestamp: Self.isoTimestamp(sentAt.addingTimeInterval(2))))
        state.handleStreamEvent(.userMessage(sessionId: "s1", rowId: 42, text: "Also, the list?", origin: nil))
        XCTAssertTrue(state.shownChat.predictiveFollowUpUnreadMessages.isEmpty)
        state.messages.append(ChatMessage(id: "a2", role: .assistant, content: "One more thing.", timestamp: "now"))
        state.predictiveTurnSettled(sessionId: "s1")
        XCTAssertEqual(state.predictive.followUpReasons["a2"], "Worth a check.")
    }

    /// Someone else sending the same words as this device's last message,
    /// already stored under its own row: still someone else's.
    @MainActor
    func testTheSameWordsSentElsewhereAreStillSomeoneElses() {
        let defaults = makeScratchDefaults("PredictiveSameWordsTests")
        let state = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        state.activeSessionId = "s1"
        state.messages = [
            ChatMessage(id: "u1", role: .user, content: "Thanks!", timestamp: "now", rowId: 41),
            ChatMessage(id: "a1", role: .assistant, content: "Done.", timestamp: "now"),
        ]
        state.shownChat.predictiveFollowUpTurn = ("s1", "Worth a check.", "a1")
        state.shownChat.predictiveFollowUpQueuedAt = Date()
        state.handleStreamEvent(.userMessage(sessionId: "s1", rowId: 42, text: "Thanks!", origin: nil))
        XCTAssertEqual(state.shownChat.predictiveFollowUpUnreadMessages, [42])
    }

    /// A message queued ahead of the follow-up whose turn fails: the
    /// follow-up still runs, and its reply is tagged.
    @MainActor
    func testAFailedTurnQueuedAheadKeepsTheFollowUp() {
        let defaults = makeScratchDefaults("PredictiveAheadFailedTests")
        let state = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        let queuedAt = Date()
        state.activeSessionId = "s1"
        state.messages = [ChatMessage(id: "a1", role: .assistant, content: "Done.", timestamp: "now")]
        state.shownChat.predictiveFollowUpTurn = ("s1", "Worth a check.", "a1")
        state.shownChat.predictiveFollowUpQueuedAt = queuedAt
        state.messages.append(ChatMessage(id: "u1", role: .user, content: "First?",
                                          timestamp: Self.isoTimestamp(queuedAt.addingTimeInterval(-5))))
        state.predictiveTurnEnded(sessionId: "s1")
        XCTAssertNotNil(state.shownChat.predictiveFollowUpTurn)
        state.messages.append(ChatMessage(id: "a2", role: .assistant, content: "One more thing.", timestamp: "now"))
        state.predictiveTurnSettled(sessionId: "s1")
        XCTAssertEqual(state.predictive.followUpReasons["a2"], "Worth a check.")
    }

    private static func isoTimestamp(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    @MainActor
    func testLeavingTheChatForTheSidebarDropsAFollowUpsTag() {
        let defaults = makeScratchDefaults("PredictiveSidebarTests")
        let state = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        state.activeSessionId = "s1"
        state.shownChat.predictiveFollowUpTurn = ("s1", "Worth a check.", nil)
        state.updatePredictiveScreen()
        XCTAssertNotNil(state.shownChat.predictiveFollowUpTurn, "still on screen")
        state.showSidebar = true
        XCTAssertNil(state.shownChat.predictiveFollowUpTurn)
    }

    @MainActor
    func testSigningOutForgetsWhatPredictiveKnewOfTheChats() {
        let defaults = makeScratchDefaults("PredictiveSignOutTests")
        let state = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        let anchor = PredictiveStore.Anchor(sessionID: "s1", messageID: "a1")
        state.predictive.setScreen(anchor)
        state.predictive.showReplies([.init(text: "Thanks!", p: 0.8)], for: anchor)
        state.predictive.draftChanged("Can you delete")
        state.predictive.noteFollowUp(messageID: "a1", why: "Worth a check.")
        state.predictive.hide(sessionID: "s2")
        state.shownChat.predictiveRepliesAsked = anchor
        state.shownChat.predictiveDraftAsked = ("s1", "Can you delete")
        state.shownChat.predictiveFollowUp.anchor = anchor
        state.shownChat.predictiveFollowUpTurn = ("s1", "Worth a check.", nil)
        state.shownChat.predictiveReplyEnded = (anchor, Date())
        let pause = Task<Void, Never> { try? await Task.sleep(nanoseconds: 60_000_000_000) }
        state.shownChat.predictivePauseTask = pause
        let generation = state.shownChat.predictiveGeneration

        state.forgetPredictiveState()

        XCTAssertNotEqual(state.shownChat.predictiveGeneration, generation, "answers asked before are dropped")

        XCTAssertFalse(state.predictive.isShowing)
        XCTAssertEqual(state.predictive.draft, "")
        XCTAssertTrue(state.predictive.followUpReasons.isEmpty)
        XCTAssertTrue(state.predictive.hiddenSessions.isEmpty)
        XCTAssertNil(state.shownChat.predictiveRepliesAsked)
        XCTAssertNil(state.shownChat.predictiveDraftAsked)
        XCTAssertNil(state.shownChat.predictiveFollowUp.anchor)
        XCTAssertNil(state.shownChat.predictiveFollowUpTurn)
        XCTAssertNil(state.shownChat.predictiveReplyEnded)
        XCTAssertNil(state.shownChat.predictivePauseTask)
        XCTAssertTrue(pause.isCancelled)
    }

    @MainActor
    func testRefreshedChipsAreGuardedAgain() {
        let store = PredictiveStore()
        let anchor = PredictiveStore.Anchor(sessionID: "s1", messageID: "a1")
        store.setScreen(anchor)
        store.showReplies([.init(text: "Thanks!", p: 0.8)], for: anchor)
        let later = Date().addingTimeInterval(Predictive.tapGuard + 0.1)
        XCTAssertFalse(store.tapIsGuarded(now: later))
        store.showReplies([.init(text: "Do it", p: 0.7)], for: anchor)
        XCTAssertTrue(store.tapIsGuarded())
    }

    @MainActor
    func testATapOnARowThatJustAppearedIsIgnored() {
        let store = PredictiveStore()
        let anchor = PredictiveStore.Anchor(sessionID: "s1", messageID: "a1")
        store.setScreen(anchor)
        store.showReplies([.init(text: "Thanks!", p: 0.8)], for: anchor)
        XCTAssertTrue(store.tapIsGuarded())
        XCTAssertFalse(store.tapIsGuarded(now: Date().addingTimeInterval(Predictive.tapGuard + 0.1)))
    }

    /// A reply chip sends its whole text, so in the row's horizontal scroll
    /// view (no width offered) a long guess wraps at 250 pt instead of being
    /// cut to one line, and a short one keeps its own width.
    @MainActor
    func testAReplyChipWrapsItsWholeTextPastItsWidth() {
        func size(_ text: String) -> CGSize {
            let host = UIHostingController(rootView: WrapsPastWidth(maxWidth: 250) { Text(text) }.fixedSize())
            return host.sizeThatFits(in: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
        }
        let short = size("Oui")
        let long = size("Vérifie s'il reste des billets pour le Can Can de 6 PM samedi soir")
        XCTAssertLessThan(short.width, 100)
        XCTAssertLessThanOrEqual(long.width, 250)
        XCTAssertGreaterThan(long.height, short.height * 1.5, "the long guess takes a second line")

        // The real chip, in the row's scroll view (no width offered): its
        // text wraps at 250 pt inside the chip's padding and arrow.
        func chip(_ text: String) -> CGSize {
            let host = UIHostingController(rootView: PredictiveReplyChip(text: text, isFirst: true, send: { _ in }, edit: { _ in }).fixedSize())
            return host.sizeThatFits(in: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
        }
        // On one line this guess runs past 400 pt; with no line limit and its
        // ideal height, a chip this narrow holds it on more lines.
        let longChip = chip("Vérifie s'il reste des billets pour le Can Can de 6 PM samedi soir")
        XCTAssertLessThan(longChip.width, 320, "250 pt of text plus padding and the arrow")
        XCTAssertGreaterThan(longChip.height, 44, "taller than the one-line chip's 44 pt target")

        // Offered less than 250 pt, it wraps at what it's offered.
        let narrowHost = UIHostingController(rootView: WrapsPastWidth(maxWidth: 250) {
            Text("Vérifie s'il reste des billets pour le Can Can de 6 PM samedi soir")
        })
        let narrow = narrowHost.sizeThatFits(in: CGSize(width: 120, height: CGFloat.greatestFiniteMagnitude))
        XCTAssertLessThanOrEqual(narrow.width, 120)
        XCTAssertGreaterThan(narrow.height, long.height, "narrower takes more lines")
    }

    /// Instructions reach a request only when the plugin uses them (issue
    /// 2970): one reporting `predict` without `predict-custom-instructions`
    /// gets none, and the draft and follow-up questions carry their own kind.
    @MainActor
    func testInstructionsGoOnlyToAPluginThatUsesThemAndOnlyWithTheirKind() throws {
        let keys = [Predictive.Kind.replies, .draft, .turn].map(Predictive.instructionsKey)
        defer { keys.forEach { UserDefaults.standard.removeObject(forKey: $0) } }
        UserDefaults.standard.set("Replies way.", forKey: Predictive.instructionsKey(.replies))
        UserDefaults.standard.set("Draft way.", forKey: Predictive.instructionsKey(.draft))
        UserDefaults.standard.set("Follow-up way.", forKey: Predictive.instructionsKey(.turn))
        let defaults = makeScratchDefaults("PredictiveInstructionsServedTests")
        let state = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        state.setNotifierPluginStateForTesting(.reported(version: "0.189.0", capabilities: [Predictive.capability]))
        XCTAssertTrue(state.predictiveIsServed)
        XCTAssertFalse(state.predictiveInstructionsAreServed)
        XCTAssertNil(state.predictiveInstructions(.replies), "an older plugin would ignore them")
        XCTAssertNil(state.predictiveInstructions(.turn))

        state.setNotifierPluginStateForTesting(.reported(
            version: "0.190.0", capabilities: [Predictive.capability, Predictive.instructionsCapability]
        ))
        XCTAssertTrue(state.predictiveInstructionsAreServed)
        XCTAssertEqual(state.predictiveInstructions(.draft), "Draft way.")

        state.predictiveSender = { _ in [:] }
        state.activeSessionId = "s1"
        state.messages = [ChatMessage(id: "a1", role: .assistant, content: "Done.", timestamp: "now")]
        state.predictive.draftChanged("Can you check")
        state.refreshPredictions()
        let draft = try XCTUnwrap(state.shownChat.predictiveDraftAsked)
        XCTAssertEqual(draft.draft, "Can you check")
        let body = Predictive.body(
            kind: .turn, sessionID: "s1", count: 1,
            facts: Predictive.TurnFacts(lastReplySeconds: 1, onScreenSeconds: 1, check: 1, localTime: "Sunday 09:14"),
            language: "English", model: .fast, wait: Predictive.turnWait,
            instructions: state.predictiveInstructions(.turn)
        )
        XCTAssertEqual(body["custom_instructions"] as? String, "Follow-up way.")
    }

    /// Guesses asked under instructions the user edited before the answer
    /// came are dropped: suggested replies and a draft's guesses aren't
    /// shown, and a follow-up check is asked again with the new ones after
    /// the shortest wait, within the reply's checks (issue 2970).
    @MainActor
    func testAnAnswerToEditedInstructionsIsNotUsed() async throws {
        let keys = [Predictive.Kind.replies, .draft, .turn].map(Predictive.instructionsKey)
            + [Predictive.repliesKey, Predictive.followUpKey]
        defer { keys.forEach { UserDefaults.standard.removeObject(forKey: $0) } }
        UserDefaults.standard.set(true, forKey: Predictive.repliesKey)
        UserDefaults.standard.set(true, forKey: Predictive.followUpKey)
        let defaults = makeScratchDefaults("PredictiveStaleInstructionsTests")
        let state = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        defer { state.stopPredictiveFollowUpClock() }
        state.predictiveSender = { _ in [:] }
        state.activeSessionId = "s1"
        state.messages = [ChatMessage(id: "a1", role: .assistant, content: "Done.", timestamp: "now")]
        let anchor = try XCTUnwrap(state.predictiveAnchor)
        let guesses: [String: Any] = [
            "replies": [["text": "Thanks", "p": 0.8]],
            "next": [["text": " it", "p": 0.7]],
        ]

        // Suggested replies: the answer lands after the edit.
        UserDefaults.standard.set("Old.", forKey: Predictive.instructionsKey(.replies))
        var asked = 0
        state.predictiveSender = { body in
            asked += 1
            XCTAssertEqual(body["custom_instructions"] as? String, "Old.")
            UserDefaults.standard.set("New.", forKey: Predictive.instructionsKey(.replies))
            return guesses
        }
        // The ask has run to its end (past the instructions check) before the assert.
        await state.requestPredictedReplies(for: anchor)?.value
        XCTAssertEqual(asked, 1)
        XCTAssertTrue(state.predictive.replies.isEmpty, "made under the old instructions")
        // Unchanged meanwhile, the same answer shows.
        state.predictiveSender = { _ in guesses }
        state.requestPredictedReplies(for: anchor, again: true)
        try await waitUntil { !state.predictive.replies.isEmpty }

        // A draft's guesses: the same.
        UserDefaults.standard.set("Old.", forKey: Predictive.instructionsKey(.draft))
        asked = 0
        state.predictiveSender = { body in
            asked += 1
            XCTAssertEqual(body["custom_instructions"] as? String, "Old.")
            UserDefaults.standard.set("New.", forKey: Predictive.instructionsKey(.draft))
            return guesses
        }
        state.predictive.draftChanged("Can you check")
        await state.refreshPredictions()?.value
        XCTAssertEqual(asked, 1)
        XCTAssertNil(state.predictive.answeredDraft, "made under the old instructions")

        // A follow-up check: asked again with the new ones, not acted on.
        state.predictive.draftChanged("")
        UserDefaults.standard.set("Old.", forKey: Predictive.instructionsKey(.turn))
        state.predictiveSender = { body in
            XCTAssertEqual(body["custom_instructions"] as? String, "Old.")
            UserDefaults.standard.set("New.", forKey: Predictive.instructionsKey(.turn))
            return ["take_turn": true, "nudge": "Worth a check.", "why": "A result landed."]
        }
        state.shownChat.predictiveFollowUp = PredictiveFollowUpState(anchor: anchor)
        let checked = Date()
        await state.checkPredictiveFollowUp(for: anchor)
        XCTAssertFalse(state.shownChat.predictiveFollowUp.stopped)
        XCTAssertNil(state.shownChat.predictiveFollowUpTurn, "no hidden turn on the old decision")
        let next = try XCTUnwrap(state.shownChat.predictiveFollowUp.nextCheck)
        XCTAssertEqual(next.timeIntervalSince(checked), TimeInterval(Predictive.askAgainRange.lowerBound), accuracy: 5)
        state.stopPredictiveFollowUpClock()
        // On the reply's last check, the checks end instead.
        UserDefaults.standard.set("Old.", forKey: Predictive.instructionsKey(.turn))
        state.shownChat.predictiveFollowUp = PredictiveFollowUpState(anchor: anchor, checks: Predictive.maximumChecks - 1)
        await state.checkPredictiveFollowUp(for: anchor)
        XCTAssertTrue(state.shownChat.predictiveFollowUp.stopped)
        XCTAssertNil(state.shownChat.predictiveFollowUp.spentOn, "the old decision spent no follow-up")
        XCTAssertNil(state.shownChat.predictiveFollowUpTurn)
    }

    /// Polls `condition` on the main actor for up to two seconds.
    @MainActor
    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<200 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), "timed out", file: file, line: line)
    }

    /// The strip inside the composer grows and folds on a short ease, so the
    /// composer doesn't jump, and just changes under Reduce Motion (mockup F).
    func testPredictiveStripEasesShortAndNotUnderReduceMotion() {
        XCTAssertNotNil(PredictiveRow.motion(reduceMotion: false))
        XCTAssertNil(PredictiveRow.motion(reduceMotion: true))
    }

    /// The strip's whole message wraps at 250 pt too, never cut short.
    func testPredictiveStripReplyWrapsPast250() {
        let host = UIHostingController(rootView: PredictiveStripReply(text: "Vérifie s'il reste des billets pour le Can Can de 6 PM samedi soir", send: { _ in }, edit: { _ in }).fixedSize())
        let size = host.sizeThatFits(in: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
        XCTAssertLessThan(size.width, 280, "250 pt of text plus padding")
        XCTAssertGreaterThan(size.height, 44, "taller than the one-line 44 pt target")
    }

    /// Where the strip shows less than 250 pt (a phone's composer beside the
    /// call button), a whole message wraps to what shows, so no line of it
    /// runs under the ⋯ menu.
    @MainActor
    func testAWholeMessageWrapsToTheWidthTheStripShows() async throws {
        XCTAssertEqual(PredictiveRow.replyWidth(visibleWidth: nil), 250)
        XCTAssertEqual(PredictiveRow.replyWidth(visibleWidth: 600), 250)
        XCTAssertEqual(PredictiveRow.replyWidth(visibleWidth: 247), 215)

        let repliesWere = UserDefaults.standard.object(forKey: Predictive.repliesKey)
        defer { UserDefaults.standard.set(repliesWere, forKey: Predictive.repliesKey) }
        UserDefaults.standard.set(true, forKey: Predictive.repliesKey)
        let defaults = makeScratchDefaults("PredictiveStripWidthTests")
        let state = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        let store = PredictiveStore()
        let anchor = PredictiveStore.Anchor(sessionID: "s1", messageID: "a1")
        store.setScreen(anchor)
        store.showReplies([.init(text: "Update the kitchen shopping list to include coffee, then check the calendar for Saturday morning — can you do it?", p: 0.8)], for: anchor)

        // The real strip, as wide as an iPhone's composer beside the call button.
        let host = UIHostingController(rootView: PredictiveRow(store: store, appState: state).frame(width: 291))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        func scrollView(in view: UIView) -> UIScrollView? {
            (view as? UIScrollView) ?? view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }
        try await waitUntil {
            host.view.layoutIfNeeded()
            guard let strip = scrollView(in: host.view), strip.contentSize.width > 0 else { return false }
            return strip.contentSize.width <= strip.bounds.width + 0.5
        }
        let strip = try XCTUnwrap(scrollView(in: host.view))
        XCTAssertLessThan(strip.bounds.width, 282, "narrower than 250 pt of words and their padding")
    }

    /// The strip follows the two switches and steps aside for a staged
    /// attachment with no draft (#1990), as the row did.
    @MainActor
    func testTheStripFollowsItsSwitchesAndStepsAsideForAStagedAttachment() {
        let store = PredictiveStore()
        let anchor = PredictiveStore.Anchor(sessionID: "s1", messageID: "a1")
        store.setScreen(anchor)
        store.showReplies([.init(text: "Thanks!", p: 0.8)], for: anchor)

        // An empty composer's replies: Suggested replies only.
        XCTAssertEqual(PredictiveRow.shown(store, repliesOn: true, pauseOn: false)?.replies.map(\.text), ["Thanks!"])
        XCTAssertNil(PredictiveRow.shown(store, repliesOn: false, pauseOn: true))

        // Something staged and no draft: a tap would send it along.
        store.stagedAttachmentsChanged(true)
        XCTAssertNil(PredictiveRow.shown(store, repliesOn: true, pauseOn: true))
        store.stagedAttachmentsChanged(false)

        // A paused draft's guesses: While I pause only.
        store.draftChanged("Can you delete")
        XCTAssertNil(PredictiveRow.shown(store, repliesOn: true, pauseOn: true), "typing folds it away")
        store.showDraftGuesses(next: [.init(text: " the share", p: 0.6)],
                               replies: [.init(text: "Can you delete old snapshots?", p: 0.5)],
                               for: "Can you delete")
        let shown = PredictiveRow.shown(store, repliesOn: false, pauseOn: true)
        XCTAssertEqual(shown?.next.map(\.text), [" the share"])
        XCTAssertEqual(shown?.replies.map(\.text), ["Can you delete old snapshots?"])
        XCTAssertNil(PredictiveRow.shown(store, repliesOn: true, pauseOn: false))

        // A repeated guess shows once: the strip keys its chips by their words.
        store.draftChanged("")
        store.setScreen(.init(sessionID: "s1", messageID: "a2"))
        store.showReplies([.init(text: "Okay", p: 0.6), .init(text: "Okay", p: 0.4)], for: .init(sessionID: "s1", messageID: "a2"))
        XCTAssertEqual(PredictiveRow.shown(store, repliesOn: true, pauseOn: false)?.replies.map(\.text), ["Okay"])
    }
}
