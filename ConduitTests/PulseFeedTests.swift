//
//  PulseFeedTests.swift
//  Conduit
//
//  The Pulse screen reads the notifier plugin's /pulse/feed and
//  /pulse/learned as pulse_learning.py writes them: cards, the unseen
//  count, each kind's loudness and the lessons ratings made, what
//  learning holds, and what the reports left out (/pulse/left_out).
//

import XCTest
@testable import Conduit

@MainActor
final class PulseFeedTests: XCTestCase {
    func testBackgroundPulseRequiresTheReviewedCardAndProfile() async throws {
        let revision = String(repeating: "a", count: 64)
        let token = String(repeating: "b", count: 64)
        XCTAssertNil(PulseBackground(json: nil))
        XCTAssertNil(PulseBackground(json: ["profile": "x", "revision": ""]))
        let offer = try XCTUnwrap(PulseBackground(json: ["profile": "lab&test", "revision": revision]))
        var calls = 0
        let client = PulseClient { path, method, body in
            calls += 1
            XCTAssertEqual(path, PulseClient.path + "/background?conduit_profile=lab%26test")
            XCTAssertEqual(method, "POST")
            XCTAssertEqual(body?["card"] as? Int, 19)
            XCTAssertEqual(body?["revision"] as? String, revision)
            XCTAssertNil(body?["text"])
            if calls == 1 {
                XCTAssertNil(body?["confirm"])
                return ["ok": true, "profile": "lab&test", "confirm": token, "text": "Draft only"]
            }
            XCTAssertEqual(body?["confirm"] as? String, token)
            return ["ok": true, "ref": "W7"]
        }
        let preview = try await offer.read(client, card: 19)
        XCTAssertEqual(preview, .review("Draft only", token))
        XCTAssertEqual(calls, 1)
        let started = try await offer.read(client, card: 19, confirm: token)
        XCTAssertEqual(started, .task("W7"))
        XCTAssertEqual(calls, 2)
        var failures = 0
        let other = PulseClient { _, _, _ in
            failures += 1
            return ["ok": true, "profile": "other", "confirm": token, "text": "Wrong"]
        }
        do { _ = try await offer.read(other, card: 19); XCTFail() } catch {}
        let uncertain = PulseClient { _, _, _ in
            failures += 1
            throw URLError(.timedOut)
        }
        do { _ = try await offer.read(uncertain, card: 19, confirm: token); XCTFail() } catch {}
        XCTAssertEqual(failures, 2)
    }

    /// A visited Pulse tab kept mounted behind another tab isn't on screen
    /// (issue 2515). The polling and card marking that key on this aren't
    /// tested at the view level; the visit rule they share is, below.
    func testAPulsePageInAHiddenTabIsNotVisible() {
        var shell = V2ShellContext()
        XCTAssertTrue(V2PulsePage.isVisible(shown: true, in: shell))
        XCTAssertFalse(V2PulsePage.isVisible(shown: false, in: shell), "a chat pushed over it")
        shell.isTabActive = false
        XCTAssertFalse(V2PulsePage.isVisible(shown: true, in: shell), "another tab selected over it")
    }

    /// A refusal or a suggestion's outcome is read aloud only while the page
    /// is shown: not under a pushed chat, another tab kept mounted over it,
    /// or the app in the background (#4626).
    func testAnAnnouncementWaitsForThePageToBeShown() {
        XCTAssertTrue(V2PulsePage.announces(shown: true, tabShown: true, sceneActive: true))
        XCTAssertFalse(V2PulsePage.announces(shown: false, tabShown: true, sceneActive: true), "a chat pushed over it")
        XCTAssertFalse(V2PulsePage.announces(shown: true, tabShown: false, sceneActive: true), "another tab selected over it")
        XCTAssertFalse(V2PulsePage.announces(shown: true, tabShown: true, sceneActive: false), "the app in the background")
    }

    /// Issue 4631: a refusal shown while the page was hidden stays through
    /// reads until the first one the person is on screen for; another error
    /// line, or one a newer refusal replaced, clears.
    func testARefusalNotSeenYetStaysUntilAReadThePersonIsOnScreenFor() {
        let hidden = V2PulsePage.afterRead(error: "Couldn't snooze.", unseen: "Couldn't snooze.", onScreen: false)
        XCTAssertEqual(hidden.error, "Couldn't snooze.")
        XCTAssertEqual(hidden.unseen, "Couldn't snooze.", "still not seen")
        let seen = V2PulsePage.afterRead(error: hidden.error, unseen: hidden.unseen, onScreen: true)
        XCTAssertEqual(seen.error, "Couldn't snooze.", "shown on the read they're on screen for")
        XCTAssertNil(seen.unseen)
        let next = V2PulsePage.afterRead(error: seen.error, unseen: seen.unseen, onScreen: true)
        XCTAssertNil(next.error, "seen once, the next read clears it")
        let replaced = V2PulsePage.afterRead(error: "Couldn't dismiss.", unseen: "Couldn't snooze.", onScreen: false)
        XCTAssertNil(replaced.error)
        XCTAssertNil(replaced.unseen)
    }

    /// A card action's reload that starts after the page hid belongs to the
    /// visit of the tap, so it marks nothing seen (issue 2686). The reloads
    /// and Undo that key on this aren't tested at the view level; the visit
    /// rule they share is, here.
    func testAReadMarksSeenOnlyInTheVisitItBelongsTo() {
        let tapped = UUID()
        XCTAssertTrue(V2PulsePage.isOnScreen(shown: true, sceneActive: true, visit: tapped, current: tapped))
        XCTAssertFalse(V2PulsePage.isOnScreen(shown: true, sceneActive: true, visit: tapped, current: UUID()),
                       "another tab selected, or the app backgrounded, before the reload began")
        XCTAssertFalse(V2PulsePage.isOnScreen(shown: true, sceneActive: false, visit: tapped, current: tapped), "off screen")
        XCTAssertFalse(V2PulsePage.isOnScreen(shown: false, sceneActive: true, visit: tapped, current: tapped), "a chat pushed over it")
    }

    /// Issue 4566: New keeps the cards unseen at the visit's first read and
    /// takes any unseen card a later read brings (one back from a rest), but
    /// not a seen or cleared one.
    func testACardBackFromARestDuringTheVisitListsUnderNew() throws {
        let first = try XCTUnwrap(PulseFeedPage(json: json("""
        {"cards": [
          {"id": 1, "kind": "followup", "level": "push", "news": "New at the start", "why": ""},
          {"id": 2, "kind": "followup", "level": "push", "news": "Seen before", "why": "", "seen_at": 1000},
          {"id": 3, "kind": "followup", "level": "push", "news": "Done", "why": "", "done_at": 1000}
        ]}
        """)))
        let atStart = V2PulsePage.newCards(nil, after: first.cards)
        XCTAssertEqual(atStart, [1])
        let later = try XCTUnwrap(PulseFeedPage(json: json("""
        {"cards": [
          {"id": 1, "kind": "followup", "level": "push", "news": "New at the start", "why": "", "seen_at": 2000},
          {"id": 2, "kind": "followup", "level": "push", "news": "Seen before", "why": "", "seen_at": 1000},
          {"id": 4, "kind": "followup", "level": "push", "news": "Back from +30 minutes", "why": ""}
        ]}
        """)))
        XCTAssertEqual(V2PulsePage.newCards(atStart, after: later.cards), [1, 4])
    }

    /// A brief line's Done stays drawn until a read that started after the
    /// plugin confirmed it lands, and an older read landing late isn't shown.
    func testABriefLineMarkOutlivesOlderReads() {
        let poll = Date(timeIntervalSince1970: 1000)
        let confirmed = poll.addingTimeInterval(1)
        let reload = confirmed.addingTimeInterval(1)
        XCTAssertTrue(V2PulsePage.keepsLineMark(confirmedAt: confirmed, readStarted: poll), "a poll from before the Done")
        XCTAssertFalse(V2PulsePage.keepsLineMark(confirmedAt: confirmed, readStarted: reload), "the Done's own reload has it")
        XCTAssertTrue(V2PulsePage.showsRead(started: reload, shownStarted: poll))
        XCTAssertFalse(V2PulsePage.showsRead(started: poll, shownStarted: reload), "the older poll landing after the reload")
        // Equal instants: the mark stays over a read that started as the Done was confirmed (it may
        // not have it yet), and a read started with the one shown is as new as it.
        XCTAssertTrue(V2PulsePage.keepsLineMark(confirmedAt: confirmed, readStarted: confirmed), "a read started at the confirmation")
        XCTAssertTrue(V2PulsePage.showsRead(started: reload, shownStarted: reload), "a read started with the one shown")
    }

    private func appState() throws -> AppState {
        let suite = "PulseFeedTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return AppState(defaults: defaults, loadSavedConnection: false, clearSessionPresentationCache: {})
    }

    private func json(_ text: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    func testFeedDecodesThePluginsPayload() throws {
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"ok": true, "unseen": 2, "levels": {"followup": "brief", "other": "loud", "bad": 3},
         "cards": [
          {"id": 7, "kind": "followup", "level": "brief", "title": "Check the flight", "quote": "I'll check back",
           "news": "Flight is on time", "why": "Hermes said it would check", "profile": "work",
           "chat_id": "20261021_080000_abc", "chat_title": "Trip", "message_id": 42, "item_id": 11, "done_at": 1761040000, "done_by": "pulse",
           "created_at": 1761033600.5, "seen_at": null, "briefed_at": null, "rating": "", "reason": ""},
          {"id": 3, "kind": "followup", "level": "push", "title": "", "quote": "", "news": "Done",
           "why": "", "profile": "", "chat_id": "", "chat_title": "", "message_id": null,
           "created_at": 1761030000, "seen_at": 1761031000, "briefed_at": null, "rating": "down",
           "reason": "too_late"},
          {"kind": "followup"}, "junk"]}
        """)))

        XCTAssertEqual(page.unseen, 2)
        XCTAssertEqual(page.levels, ["followup": .brief])
        XCTAssertEqual(page.cards.map(\.id), [7, 3])

        let held = page.cards[0]
        XCTAssertEqual(held.chatID, "20261021_080000_abc")
        XCTAssertEqual(held.chatTitle, "Trip")
        XCTAssertEqual(held.messageID, 42)
        XCTAssertEqual(held.createdAt, Date(timeIntervalSince1970: 1761033600.5))
        XCTAssertNil(held.seenAt)
        XCTAssertTrue(held.isHeld)

        // A follow-up from a chat can be acted on there, with its news.
        XCTAssertTrue(held.isActionable)
        XCTAssertTrue(held.actionMessage.contains("Flight is on time"))
        // A follow-up about a promise can be marked done; the feed says when.
        XCTAssertEqual(held.itemID, 11)
        XCTAssertTrue(held.canBeDone)
        XCTAssertEqual(held.doneAt, Date(timeIntervalSince1970: 1761040000))
        XCTAssertEqual(held.doneBy, "pulse")

        let rated = page.cards[1]
        XCTAssertFalse(rated.isActionable)  // no chat to act in
        XCTAssertFalse(rated.canBeDone)  // no promise to close
        XCTAssertNil(rated.doneAt)
        XCTAssertEqual(rated.doneBy, "")
        XCTAssertNil(rated.messageID)
        XCTAssertFalse(rated.isHeld)
        XCTAssertEqual(rated.rating, "down")
        XCTAssertEqual(PulseDownReason(rawValue: rated.reason), .tooLate)
    }

    func testFeedNamesPulsesChatAndItsTurnCards() throws {
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"home_chat_id": " pulse_chat ", "cards": [
          {"id": 2, "kind": "brief", "level": "push", "news": "**Morning.**\\n- Flight on time", "chat_id": "pulse_chat"},
          {"id": 1, "kind": "report", "level": "screen", "news": "Nothing new"}]}
        """)))

        XCTAssertEqual(page.homeChatID, "pulse_chat")
        XCTAssertFalse(page.cards[0].isRatable)
        XCTAssertFalse(page.cards[0].isHeld)
        XCTAssertEqual(String(page.cards[0].formattedNews.characters), "Morning.\n- Flight on time")
        XCTAssertEqual(PulseCardKind.title("report"), AppLocalization.string("Reports", table: .pulse))
        XCTAssertEqual(PulseCardKind.title("brief"), AppLocalization.string("Morning brief"))

        let older = try XCTUnwrap(PulseFeedPage(json: json(#"{"home_chat_id": "", "cards": []}"#)))
        XCTAssertNil(older.homeChatID)
    }

    func testFeedWithoutCardsIsInvalid() throws {
        XCTAssertNil(PulseFeedPage(json: try json(#"{"ok": true, "unseen": 1}"#)))
    }

    func testSourcesMapMessagesToTheirNewestCard() throws {
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"cards": [
          {"id": 9, "chat_id": "a", "message_id": 5},
          {"id": 8, "chat_id": "b", "message_id": 1},
          {"id": 4, "chat_id": "a", "message_id": 5},
          {"id": 2, "chat_id": "a", "message_id": 6},
          {"id": 1, "chat_id": "", "message_id": 7},
          {"id": 0, "chat_id": "c"}]}
        """)))

        XCTAssertEqual(page.sources, ["a": [5: 9, 6: 2], "b": [1: 8]])
    }

    func testLearnedDecodesLessonsAndTheirText() throws {
        let learned = try XCTUnwrap(PulseLearned(json: json("""
        {"ok": true, "levels": {"followup": "screen"},
         "lessons": [
          {"id": 1, "kind": "followup", "what": "level", "value": "screen", "cause": "2 thumbs down",
           "created_at": 1761033600},
          {"id": 2, "kind": "followup", "what": "rule", "value": "the weather", "cause": "not relevant"},
          {"id": 3, "kind": "followup", "what": "sooner", "value": "", "cause": "too late"},
          {"id": 4, "kind": "followup", "what": "seen", "value": "", "cause": "already knew"},
          {"id": 5, "kind": "followup", "what": "level", "value": "off", "cause": "set"},
          {"id": 6, "kind": "followup"},
          {"id": 7, "kind": "commitment", "what": "level", "value": "brief", "cause": "too often"},
          {"id": 8, "kind": "date", "what": "sooner", "value": "", "cause": "too late"},
          {"id": 9, "kind": "fact", "what": "seen", "value": "", "cause": "already knew"},
          {"id": 10, "kind": "noticed", "what": "rule", "value": "Send the deck", "cause": "not relevant"}]}
        """)))

        XCTAssertEqual(learned.levels, ["followup": .screen])
        XCTAssertEqual(learned.lessons.map(\.id), [1, 2, 3, 4, 5, 7, 8, 9, 10])
        let lessons = learned.lessons

        XCTAssertEqual(lessons[0].text, AppLocalization.string("\(PulseCardKind.title("followup")): \(PulseLevel.screen.title)"))
        XCTAssertEqual(lessons[0].causeText, AppLocalization.string("After thumbs down", table: .pulse))
        XCTAssertEqual(lessons[0].createdAt, Date(timeIntervalSince1970: 1761033600))

        XCTAssertEqual(lessons[1].text, AppLocalization.string("No updates about “\("the weather")”", table: .pulse))
        XCTAssertEqual(lessons[1].causeText, AppLocalization.string("You said not relevant", table: .pulse))
        XCTAssertEqual(lessons[2].text, AppLocalization.string("Check on promises sooner", table: .pulse))
        XCTAssertEqual(lessons[2].causeText, AppLocalization.string("You said too late", table: .pulse))
        XCTAssertEqual(lessons[3].text, AppLocalization.string("Skip news you already saw in the chat", table: .pulse))
        XCTAssertEqual(lessons[3].causeText, AppLocalization.string("You said you already knew", table: .pulse))
        XCTAssertEqual(lessons[4].text, AppLocalization.string("\(PulseCardKind.title("followup")): \(PulseLevel.off.title)"))
        XCTAssertNil(lessons[4].causeText)
        // A report card's reasons teach about its topic (0.81.1), and its lessons say which.
        XCTAssertEqual(lessons[5].text, AppLocalization.string("\(PulseCardKind.topic("commitment")): \(PulseLevel.brief.title)"))
        XCTAssertEqual(lessons[5].causeText, AppLocalization.string("You said too often", table: .pulse))
        XCTAssertEqual(lessons[6].text, AppLocalization.string("\(PulseCardKind.topic("date")): Bring up sooner", table: .pulse))
        XCTAssertEqual(lessons[7].text, AppLocalization.string("\(PulseCardKind.topic("fact")): Skip what you already know", table: .pulse))
        XCTAssertEqual(lessons[8].text, AppLocalization.string("No updates about “\("Send the deck")”", table: .pulse))
        XCTAssertEqual(PulseCardKind.name("followup"), PulseCardKind.title("followup"))
        XCTAssertEqual(PulseCardKind.name("noticed"), PulseCardKind.title("noticed"))
        XCTAssertEqual(PulseCardKind.name("other"), PulseCardKind.topic("other"))

        // Before 0.81.1 thumbs move the levels; a plugin that learns says the level is the loudest Pulse gets.
        XCTAssertEqual(PulseLearned.levelsFooter(learns: false),
                       AppLocalization.string("Thumbs move these too: two down make it quieter, two up louder.", table: .pulse))
        XCTAssertEqual(PulseLearned.levelsFooter(learns: true), AppLocalization.string(
            "The loudest Pulse gets for each. Within that, your thumbs, Do it and Done teach it what to bring up and how loudly.", table: .pulse))
        XCTAssertEqual(PulseLearned.noLessons(learns: false),
                       AppLocalization.string("Nothing yet. Rate Pulse's cards and what it learns shows up here.", table: .pulse))
        XCTAssertEqual(PulseLearned.noLessons(learns: true), AppLocalization.string(
            "Nothing yet. When you give a reason with a thumbs down, what it changes shows up here.", table: .pulse))
        XCTAssertEqual(PulseClient.learnsCapability, "pulse_learns")
    }

    func testAKindItsIgnoredPushesMadeQuieterListsAsQuieterAndResetsLikeLoudness() throws {
        let learned = try XCTUnwrap(PulseLearned(json: json("""
        {"ok": true, "levels": {}, "lessons": [],
         "preferences": [{"scope": "quiet", "value": "date", "effect": -0.8, "pushes": 6},
                         {"scope": "quiet", "value": "fact", "effect": -0.2, "pushes": 0}]}
        """)))
        let found = learned.preferences
        XCTAssertEqual(found.map(\.id), ["quiet|date", "quiet|fact"])
        XCTAssertEqual(found.map(\.canReset), [true, true])
        XCTAssertEqual(found[0].subject, AppLocalization.string(
            "How loudly “\(PulseCardKind.name("date"))” cards come up", table: .pulse))
        let pushCount = 6
        XCTAssertEqual(found[0].detail, AppLocalization.string("Quieter", table: .pulse) + " · "
            + AppLocalization.string("After \(pushCount) notifications you left alone", table: .pulse))
        XCTAssertEqual(found[1].detail, AppLocalization.string("Quieter", table: .pulse))
    }

    func testAKindsHabitsListWhenItsPushesWaitAndResetLikeTheRest() throws {
        // Stage 7 of the proactive-agents picks (plugin 0.237.0): habits time pushes, never cards.
        let learned = try XCTUnwrap(PulseLearned(json: json("""
        {"ok": true, "levels": {}, "lessons": [{"id": 4, "kind": "habit", "what": "reset", "value": "date", "cause": "reset"}],
         "preferences": [{"scope": "habit", "value": "followup", "quiet": ["morning", "night"], "acts_in": ["evening"],
                          "parts": {"morning": {"acted": 0, "pushes": 5}, "evening": {"acted": 5, "pushes": 5}}},
                         {"scope": "habit", "value": "date", "quiet": [], "acts_in": []}]}
        """)))
        let found = learned.preferences
        XCTAssertEqual(found.map(\.id), ["habit|followup"])  // nothing quiet: nothing to list
        XCTAssertTrue(found[0].canReset)
        XCTAssertEqual(found[0].quietParts, ["morning"])
        XCTAssertEqual(found[0].subject, AppLocalization.string(
            "When “\(PulseCardKind.name("followup"))” cards notify you", table: .pulse))
        XCTAssertEqual(found[0].detail, AppLocalization.string("No notifications in the morning", table: .pulse) + " · "
            + AppLocalization.string("You act on them in the evening", table: .pulse))
        XCTAssertEqual(learned.lessons.first?.text, AppLocalization.string(
            "Reset: \(PulsePreference.subject(scope: "habit", value: "date", chatTitle: ""))", table: .pulse))
    }

    func testAHabitActedOnAtNightSaysSoOnceTheNightIsOff() throws {
        // Notifier issue 1332 (plugin 0.237.2): with the night turned off its
        // pushes go out, so acting there is listed; the night is never quiet.
        let learned = try XCTUnwrap(PulseLearned(json: json("""
        {"ok": true, "levels": {}, "lessons": [],
         "preferences": [{"scope": "habit", "value": "followup", "quiet": ["morning"], "acts_in": ["night"],
                          "parts": {"morning": {"acted": 0, "pushes": 5}, "night": {"acted": 5, "pushes": 5}}}]}
        """)))
        let habit = try XCTUnwrap(learned.preferences.first)
        XCTAssertEqual(habit.actsIn, ["night"])
        XCTAssertEqual(habit.detail, AppLocalization.string("No notifications in the morning", table: .pulse) + " · "
            + AppLocalization.string("You act on them at night", table: .pulse))
    }

    func testLearnedListsWhatLearningHoldsAndResetsSayWhatTheyForgot() throws {
        let learned = try XCTUnwrap(PulseLearned(json: json("""
        {"ok": true, "levels": {},
         "lessons": [
          {"id": 11, "kind": "place", "what": "reset", "value": "chat::c1", "cause": "reset", "chat_title": "Deploy"},
          {"id": 12, "kind": "everything", "what": "reset", "value": "", "cause": "reset"},
          {"id": 13, "kind": "timely", "what": "reset", "value": "yes", "cause": "reset"}],
         "preferences": [
          {"scope": "place", "value": "chat::c1", "effect": -1.8, "useful": 0, "votes": 2,
           "profile": "", "chat_id": "c1", "chat_title": "Deploy"},
          {"scope": "loud", "value": "followup", "effect": 0.6, "pushes": 3},
          {"scope": "kind", "value": "promise", "effect": 0.7, "useful": 2.5, "votes": 3},
          {"scope": "place", "value": "area:health", "effect": -0.3, "useful": 1, "votes": 4},
          {"scope": "place", "value": "source:calendar", "effect": 0.2, "useful": 1, "votes": 1},
          {"scope": "timely", "value": "no", "effect": -0.2, "useful": 0, "votes": 0},
          {"scope": "all", "value": "", "effect": 0.4, "useful": 3, "votes": 5},
          {"scope": "place", "value": "chat::c2", "effect": 0.2, "useful": 1, "votes": 1},
          {"scope": "everything", "value": "", "effect": 1},
          {"scope": "kind", "value": "date"}]}
        """)))

        let found = learned.preferences
        XCTAssertEqual(found.map(\.id), [
            "place|chat::c1", "loud|followup", "kind|promise", "place|area:health", "place|source:calendar",
            "timely|no", "all|", "place|chat::c2"
        ])
        // Every vote leans over Pulse's cards in general: only Start over forgets that.
        XCTAssertEqual(found.map(\.canReset), [true, true, true, true, true, true, false, true])
        XCTAssertEqual(found.map(\.subject), [
            AppLocalization.string("Things from “\("Deploy")”", table: .pulse),
            AppLocalization.string("How loudly “\(PulseCardKind.title("followup"))” cards come up", table: .pulse),
            AppLocalization.string("“\(PulseCardKind.topic("promise"))” cards", table: .pulse),
            AppLocalization.string("Things about “\(AppLocalization.string("Health and wellbeing", table: .pulse))”", table: .pulse),
            AppLocalization.string("Things from “\(AppLocalization.string("Calendar"))”", table: .pulse),
            AppLocalization.string("What isn't due within a day", table: .pulse),
            AppLocalization.string("Pulse's cards in general", table: .pulse),
            AppLocalization.string("Things from a chat", table: .pulse)
        ])
        let dot = " · "
        XCTAssertEqual(found[0].detail, [
            AppLocalization.string("Brings up less", table: .pulse), AppLocalization.string("Strong effect", table: .pulse),
            AppLocalization.string("Useful \(PulsePreference.number(0)) out of \(PulsePreference.number(2)) lately", table: .pulse)
        ].joined(separator: dot))
        let pushCount = 3
        XCTAssertEqual(found[1].detail, AppLocalization.string("Louder", table: .pulse) + dot
            + AppLocalization.string("After \(pushCount) notifications you acted on within the hour", table: .pulse))
        XCTAssertEqual(found[2].detail, [
            AppLocalization.string("Brings up more", table: .pulse), AppLocalization.string("Moderate effect", table: .pulse),
            AppLocalization.string("Useful \(PulsePreference.number(2.5)) out of \(PulsePreference.number(3)) lately", table: .pulse)
        ].joined(separator: dot))
        XCTAssertEqual(found[3].strength, AppLocalization.string("Slight effect", table: .pulse))
        // No votes left in the window: which way, and how strongly.
        XCTAssertEqual(found[5].detail, AppLocalization.string("Brings up less", table: .pulse) + dot + AppLocalization.string("Slight effect", table: .pulse))
        XCTAssertEqual(PulsePlace.area("travel"), AppLocalization.string("Trips and travel", table: .pulse))
        XCTAssertEqual(PulsePlace.area("something new"), AppLocalization.string("Other matters", table: .pulse))
        XCTAssertEqual(PulsePlace.source("notes"), AppLocalization.string("Hermes' notes", table: .pulse))
        XCTAssertEqual(PulsePlace.source("chat"), AppLocalization.string("Chats"))

        // A reset says what it forgot; Undo takes it back like any lesson.
        let lessons = learned.lessons
        XCTAssertEqual(lessons.map(\.id), [11, 12, 13])
        XCTAssertEqual(lessons[0].text, AppLocalization.string("Reset: \(AppLocalization.string("Things from “\("Deploy")”", table: .pulse))", table: .pulse))
        XCTAssertNil(lessons[0].causeText)
        XCTAssertEqual(lessons[1].text, AppLocalization.string("Forgot everything learned before this", table: .pulse))
        XCTAssertEqual(lessons[2].text, AppLocalization.string("Reset: \(AppLocalization.string("What's overdue or due within a day", table: .pulse))", table: .pulse))
        XCTAssertEqual(PulseLearned.noPreferences, AppLocalization.string(
            "Nothing stands out yet. The more you use thumbs, Do it and Done, the more Pulse learns what to bring up.", table: .pulse))
        // A plugin from before lists none.
        let older = try XCTUnwrap(PulseLearned(json: json(#"{"lessons": []}"#)))
        XCTAssertEqual(older.preferences, [])
        XCTAssertEqual(PulseClient.explainsCapability, "pulse_explains")
    }

    func testPulseCardsForChatFindsTheOpenChat() throws {
        let state = try appState()
        state.pulseSources = ["a": [5: 9]]

        XCTAssertEqual(state.pulseCards(forChat: "a"), [5: 9])
        XCTAssertEqual(state.pulseCards(forChat: "b"), [:])
        XCTAssertEqual(state.pulseCards(forChat: nil), [:])
    }

    func testApplyingAFeedSetsTheBadgeAndMarks() throws {
        let state = try appState()
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"unseen": 3, "cards": [{"id": 9, "chat_id": "a", "message_id": 5}]}
        """)))

        state.applyPulseFeed(page)

        XCTAssertEqual(state.pulseUnseen, 3)
        XCTAssertEqual(state.pulseSources, ["a": [5: 9]])
        XCTAssertNil(state.pulseHomeChatID)

        state.applyPulseFeed(try XCTUnwrap(PulseFeedPage(json: json(#"{"home_chat_id": "p", "cards": []}"#))))
        XCTAssertEqual(state.pulseHomeChatID, "p")
    }

    func testPulseKeepsItsButtonAndHiddenChatUntilThePluginReportsAgain() throws {
        let suite = "PulseFeedTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let dashboard = SavedDashboard(id: UUID(), label: "Home", normalizedURL: "http://127.0.0.1:1")
        let registry = SavedDashboardRegistry(activeDashboardID: dashboard.id, dashboards: [dashboard])
        let first = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: registry,
                             clearSessionPresentationCache: {})
        first.applyPulseFeed(try XCTUnwrap(PulseFeedPage(json: json(#"{"home_chat_id": "p", "cards": []}"#))))

        // The next launch: the plugin hasn't answered yet.
        let next = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: registry,
                            clearSessionPresentationCache: {})
        XCTAssertNil(next.pulseHomeChatID)
        XCTAssertEqual(next.pulseHomeChat, "p")
        XCTAssertTrue(next.showsPulseScreen)

        // It answers with Pulse before the feed is read: still hidden.
        next.setNotifierPluginStateForTesting(.reported(version: "0.74.0",
                                                        capabilities: [PulseClient.capability, PulseClient.feedCapability]))
        XCTAssertEqual(next.pulseHomeChat, "p")
        XCTAssertTrue(next.showsPulseScreen)

        // It answers without Pulse, or predates reporting: gone, and forgotten.
        next.setNotifierPluginStateForTesting(.reported(version: "0.40.0", capabilities: []))
        XCTAssertNil(next.pulseHomeChat)
        XCTAssertFalse(next.showsPulseScreen)
        let later = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: registry,
                             clearSessionPresentationCache: {})
        XCTAssertNil(later.pulseHomeChat)

        later.applyPulseFeed(try XCTUnwrap(PulseFeedPage(json: json(#"{"home_chat_id": "p", "cards": []}"#))))
        let older = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: registry,
                             clearSessionPresentationCache: {})
        older.setNotifierPluginStateForTesting(.predatesCapabilities)
        XCTAssertNil(older.pulseHomeChat)
        XCTAssertFalse(older.showsPulseScreen)
    }

    func testARemovedDashboardTakesItsRememberedPulseChatWithIt() throws {
        // Removal saves the list first (issue 4710): the unsigned test host can't write the system Keychain.
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        addTeardownBlock { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }
        let suite = "PulseFeedTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let active = SavedDashboard(id: UUID(), label: "Home", normalizedURL: "http://127.0.0.1:1")
        let other = SavedDashboard(id: UUID(), label: "Office", normalizedURL: "http://127.0.0.1:2")
        defaults.set([active.id.uuidString: "p", other.id.uuidString: "q"], forKey: AppState.pulseHomesKey)
        defaults.set([active.id.uuidString: "rei-ii", other.id.uuidString: "work"], forKey: AppState.pulseProfilesKey)
        let appState = AppState(defaults: defaults, loadSavedConnection: false,
                                dashboardRegistry: SavedDashboardRegistry(activeDashboardID: active.id,
                                                                          dashboards: [active, other]),
                                clearSessionPresentationCache: {})

        appState.removeDashboard(other.id)

        XCTAssertEqual(defaults.dictionary(forKey: AppState.pulseHomesKey) as? [String: String],
                       [active.id.uuidString: "p"])
        XCTAssertEqual(defaults.dictionary(forKey: AppState.pulseProfilesKey) as? [String: String],
                       [active.id.uuidString: "rei-ii"])
        XCTAssertEqual(appState.pulseHomeChat, "p")
        XCTAssertEqual(appState.pulseHomeProfile, "rei-ii")
    }

    /// Pulse's chat, left out of Chats, is never the chat Conduit opens on
    /// by itself, though Pulse's turns make it the newest: Jump to latest
    /// activity, and Continue, pick the newest listed chat, even over a saved
    /// Pulse chat; the chat on screen stays. A call's chat search never finds
    /// it either.
    func testTheChatConduitResumesIsNeverPulsesHiddenChat() throws {
        let suite = "PulseFeedTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let store = ChatResumeStore(defaults: defaults)
        store.setBehavior(.latestActivity)
        let coordinator = ChatResumeCoordinator(store: store)
        let state = AppState(defaults: defaults, chatResumeCoordinator: coordinator, loadSavedConnection: false)
        let now = Date().timeIntervalSince1970
        func row(_ id: String, stored: String? = nil, at: TimeInterval) -> SessionSummary {
            SessionSummary(id: id, storedSessionId: stored, alternateIds: [], title: "Chat", model: "Hermes",
                           updatedLabel: "now", lastActivityAt: at, profile: nil, source: .chat,
                           isActive: false, isArchived: false)
        }
        let catalog = [row("runtime-p", stored: "20261105_pulse", at: now), row("plain", at: now - 600)]
        func pick() -> String? {
            state.selectChatResumeTarget(in: catalog, profile: "default", purpose: .automaticReturn,
                                         currentSessionID: nil)?.id
        }
        // Before the feed names Pulse's chat nothing hides it, so it can be
        // resumed and saved for the next launch.
        XCTAssertEqual(pick(), "runtime-p")
        coordinator.rememberSession(.dashboard(profile: "default", sessionID: "20261105_pulse"), for: "default")

        // Once the feed names it, the next pick drops that saved choice.
        state.applyPulseFeed(try XCTUnwrap(PulseFeedPage(json: json(
            #"{"home_chat_id": "20261105_pulse", "cards": []}"#))))
        XCTAssertTrue(state.showsPulseScreen)
        XCTAssertEqual(pick(), "plain")
        XCTAssertNil(coordinator.lastSessionID(for: "default"))
        XCTAssertEqual(
            state.selectChatResumeTarget(in: catalog, profile: "default", purpose: .preserveCurrent,
                                         currentSessionID: nil)?.id,
            "plain"
        )

        coordinator.setBehavior(.continueWhereLeftOff)
        XCTAssertEqual(pick(), "plain")
        // Saved by its runtime id (opened from a push, or by an older build):
        // still never resumed by itself, and the saved choice goes.
        coordinator.rememberSession(.dashboard(profile: "default", sessionID: "runtime-p"), for: "default")
        XCTAssertEqual(pick(), "plain")
        XCTAssertNil(coordinator.lastSessionID(for: "default"))
        // The chat on screen stays across a reconnect.
        XCTAssertEqual(
            state.selectChatResumeTarget(in: catalog, profile: "default", purpose: .preserveCurrent,
                                         currentSessionID: "runtime-p")?.id,
            "runtime-p"
        )

        // With only Pulse's chat listed there's no chat to pick: a new one starts.
        coordinator.setBehavior(.latestActivity)
        XCTAssertNil(state.selectChatResumeTarget(in: [catalog[0]], profile: "default",
                                                  purpose: .automaticReturn, currentSessionID: nil))

        // A call's chat search: by id, in Pulse's profile only.
        XCTAssertTrue(state.isUnlistedChat(id: "20261105_pulse", profile: "default"))
        XCTAssertFalse(state.isUnlistedChat(id: "20261105_pulse", profile: "work"))
        XCTAssertFalse(state.isUnlistedChat(id: "plain", profile: "default"))

        // A branch of Pulse's chat is a chat of its own: its saved choice stays.
        var branch = row("branch", at: now - 60)
        branch.lineageRootId = "20261105_pulse"
        coordinator.setBehavior(.continueWhereLeftOff)
        coordinator.rememberSession(.dashboard(profile: "default", sessionID: "branch"), for: "default")
        state.forgetResumedPulseChat("20261105_pulse", profile: "default", among: catalog + [branch])
        XCTAssertEqual(coordinator.lastSessionID(for: "default"), "branch")
        // Another profile's saved choice is never Pulse's chat.
        coordinator.rememberSession(.dashboard(profile: "work", sessionID: "runtime-p"), for: "work")
        state.forgetResumedPulseChat("20261105_pulse", profile: "work", among: catalog)
        XCTAssertEqual(coordinator.lastSessionID(for: "work"), "runtime-p")
        // Switching to Pulse's profile doesn't reopen its chat either.
        coordinator.rememberSession(.dashboard(profile: "default", sessionID: "20261105_pulse"), for: "default")
        state.restoreActiveSessionState(for: "default")
        XCTAssertNil(coordinator.lastSessionID(for: "default"))
    }

    func testPulsesChatIsInTheProfileTheFeedNames() throws {
        // Issue 1681: a plugin in a named profile runs Pulse there.
        let suite = "PulseFeedTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let dashboard = SavedDashboard(id: UUID(), label: "Home", normalizedURL: "http://127.0.0.1:1")
        let registry = SavedDashboardRegistry(activeDashboardID: dashboard.id, dashboards: [dashboard])
        let first = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: registry,
                             clearSessionPresentationCache: {})
        XCTAssertEqual(first.pulseHomeProfile, "default")
        first.applyPulseFeed(try XCTUnwrap(PulseFeedPage(json: json(
            #"{"home_chat_id": "p", "profile": "rei-ii", "cards": []}"#))))
        XCTAssertEqual(first.pulseHomeProfile, "rei-ii")

        // Kept across a launch, until the feed is read again.
        let next = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: registry,
                            clearSessionPresentationCache: {})
        XCTAssertEqual(next.pulseHomeProfile, "rei-ii")
        // An older plugin's feed names none: the default profile.
        next.applyPulseFeed(try XCTUnwrap(PulseFeedPage(json: json(#"{"home_chat_id": "p", "cards": []}"#))))
        XCTAssertEqual(next.pulseHomeProfile, "default")
    }

    func testDoneAndActedPostTheCardToThePlugin() async throws {
        var calls: [(path: String, method: String, body: [String: Any]?)] = []
        var answer: [String: Any] = ["ok": true, "changed": true]
        let client = PulseClient { path, method, body in
            calls.append((path, method, body))
            return answer
        }

        let changed = try await client.markDone(card: 7, done: true)
        XCTAssertTrue(changed)
        answer = ["ok": true, "changed": false]
        let unchanged = try await client.markDone(card: 7, done: false)
        XCTAssertFalse(unchanged)
        try await client.acted(card: 9)

        XCTAssertEqual(calls.map(\.path), [
            "\(PulseClient.path)/done", "\(PulseClient.path)/done", "\(PulseClient.path)/acted"
        ])
        XCTAssertEqual(calls.map(\.method), ["POST", "POST", "POST"])
        XCTAssertEqual(calls[0].body?["card"] as? Int, 7)
        XCTAssertEqual(calls[0].body?["done"] as? Bool, true)
        XCTAssertEqual(calls[1].body?["done"] as? Bool, false)
        XCTAssertEqual(calls[2].body?["card"] as? Int, 9)
    }

    /// The Pulse screen's + (0.227.0, notifier issue 1274): what and the
    /// moment go to /pulse/asks, and the item's id comes back for Undo.
    func testAddToPulsePostsWhatAndTheMoment() async throws {
        var calls: [(path: String, body: [String: Any]?)] = []
        let client = PulseClient { path, _, body in
            calls.append((path, body))
            return ["ok": true, "item": ["id": 12, "text": "Call Sam", "at": 1_800_000_000]]
        }
        let at = Date(timeIntervalSince1970: 1_800_000_000.4)
        let id = try await client.ask(what: "Call Sam", at: at)
        XCTAssertEqual(id, 12)
        XCTAssertEqual(calls.first?.path, "\(PulseClient.path)/asks")
        XCTAssertEqual(calls.first?.body?["what"] as? String, "Call Sam")
        XCTAssertEqual(calls.first?.body?["at"] as? Double, 1_800_000_000)
        XCTAssertEqual(PulseRefusal(code: "reminders_off").message,
                       AppLocalization.string("Turn on Pulse's memory and follow-ups first.", table: .pulse))
    }

    func testAddToPulseDefaultsToTomorrowMorning() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let now = Date(timeIntervalSince1970: 1_796_310_000)  // 2026-12-03 15:00 UTC
        let morning = PulseAskSheet.tomorrowMorning(now: now, calendar: calendar)
        XCTAssertEqual(morning, Date(timeIntervalSince1970: 1_796_374_800))  // 2026-12-04 09:00 UTC
    }

    func testActedNamesTheBotChatDoItUsed() async throws {
        var bodies: [[String: Any]] = []
        let client = PulseClient { _, _, body in
            bodies.append(body ?? [:])
            return ["ok": true, "booked": true]
        }
        try await client.acted(card: 3, chat: PulseActedChat(profile: "atlas", id: "atlas-tip"))
        try await client.acted(card: 4)
        XCTAssertEqual(bodies[0]["chat"] as? [String: String], ["profile": "atlas", "id": "atlas-tip"])
        XCTAssertNil(bodies[1]["chat"], "a new chat is found by its subject: none named")
    }

    /// A gateway that can't host bots has answered: a bot saved for Do it
    /// isn't there, so Do it starts a new chat rather than waiting on a list
    /// that never comes (#2211's review).
    func testDoItOnAGatewayWithoutBotsStartsANewChat() async throws {
        let suite = "PulseFeedTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let home = SavedDashboard(id: UUID(), label: "Home", normalizedURL: "https://one.example")
        var operations = ChatResumeLifecycleOperations()
        operations.botRoster = { _ in throw RpcError(code: -32601, message: "unknown method") }
        let state = AppState(defaults: defaults, loadSavedConnection: false,
                             dashboardRegistry: SavedDashboardRegistry(activeDashboardID: home.id, dashboards: [home]),
                             clearSessionPresentationCache: {}, chatResumeLifecycleOperations: operations)
        state.client = HermesClient(connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
                                    profile: "default")
        state.isConnected = true
        state.setNotifierPluginStateForTesting(.reported(version: "0.164.0", capabilities: [
            PulseClient.feedCapability, PulseClient.actedCapability, PulseClient.actedChatCapability
        ]))
        state.setPulseDoItBot("atlas")
        XCTAssertFalse(state.pulseDoItBotRosterRead)
        await state.refreshBotRoster()
        XCTAssertEqual(state.botModePhase, .gatewayUnsupported)
        XCTAssertNil(state.pulseDoItBot)
        XCTAssertNil(state.pulseDoItBotUnconfirmed, "the gateway's answer says the bot isn't there")
        XCTAssertTrue(state.pulseDoItBotRosterRead, "so the widget doesn't ask again")
        XCTAssertEqual(state.pulseDoItBotSavedName, "atlas", "Settings still shows it, to clear")
    }

    /// Settings > Pulse's bot for cards from no chat, per dashboard, offered
    /// only by a plugin that reads the chat Do it names, and a long press's
    /// pick for one card over it.
    func testDoItGoesToTheBotPickedForCardsFromNoChat() async throws {
        let suite = "PulseFeedTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let home = SavedDashboard(id: UUID(), label: "Home", normalizedURL: "https://one.example")
        let work = SavedDashboard(id: UUID(), label: "Work", normalizedURL: "https://two.example")
        func bot(_ name: String, hidden: Bool = false) -> BotProfile {
            BotProfile(name: name, botTitle: nil, displayName: name.capitalized, profileDescription: "", model: nil,
                       provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: hidden, appearanceColor: nil,
                       canonicalSession: nil, lastActive: nil)
        }
        let gate = PulseRosterGate()
        var operations = ChatResumeLifecycleOperations()
        operations.botRoster = { _ in
            await gate.pass()
            return BotRosterSnapshot(bots: [bot("atlas"), bot("kai", hidden: true)], supportsBotProtocol: true)
        }
        let state = AppState(defaults: defaults, loadSavedConnection: false,
                             dashboardRegistry: SavedDashboardRegistry(activeDashboardID: home.id, dashboards: [home, work]),
                             clearSessionPresentationCache: {}, chatResumeLifecycleOperations: operations)
        state.client = HermesClient(connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
                                    profile: "default")
        state.isConnected = true
        // Before the bot list is read, the bot picked can't be confirmed:
        // Do it waits for it rather than starting a new chat in its place.
        state.setNotifierPluginStateForTesting(.reported(version: "0.164.0", capabilities: [
            PulseClient.feedCapability, PulseClient.actedCapability, PulseClient.actedChatCapability
        ]))
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"home_chat_id": "pulse_chat", "cards": [
          {"id": 1, "kind": "noticed", "topic": "date", "level": "screen", "news": "Dentist Friday", "chat_id": "pulse_chat"},
          {"id": 2, "kind": "noticed", "topic": "fact", "level": "screen", "news": "Deploy is flaky", "chat_id": "work"}
        ]}
        """)))
        state.applyPulseFeed(page)
        let date = page.cards[0], fact = page.cards[1]
        state.setPulseDoItBot("atlas")
        XCTAssertEqual(state.pulseDoItBotUnconfirmed, "atlas")
        // While the first read is out, a tap is asked to try again in a
        // moment; a read that failed says it couldn't open (issue 2215).
        gate.holds = true
        let reading = Task { await state.refreshBotRoster() }
        for _ in 0..<200 where state.botModePhase != .loading { await Task.yield() }
        XCTAssertEqual(state.botModePhase, .loading)
        XCTAssertEqual(state.pulseNewChatRefusal(for: date),
                       AppLocalization.string("atlas's Bot Chat is still loading. Try again in a moment."))
        gate.release()
        await reading.value
        XCTAssertNil(state.pulseDoItBotUnconfirmed)
        state.setPulseDoItBot(nil)
        let older: Set<String> = [PulseClient.feedCapability, PulseClient.doneCapability, PulseClient.actedCapability,
                     PulseClient.foundActionsCapability]
        state.setNotifierPluginStateForTesting(.reported(version: "0.163.2", capabilities: older))
        // A plugin that doesn't read the chat Do it names: no bots offered, a new chat as before.
        state.setPulseDoItBot("atlas")
        XCTAssertTrue(state.pulseDoItBotChoices.isEmpty)
        XCTAssertNil(state.pulseDoItBot(for: date))
        state.setNotifierPluginStateForTesting(.reported(version: "0.164.0",
                                                         capabilities: older.union([PulseClient.actedChatCapability])))
        // Every bot the Bots list shows; a hidden one isn't a choice.
        XCTAssertEqual(state.pulseDoItBotChoices.map(\.name), ["atlas"])
        XCTAssertEqual(state.pulseDoItBot(for: date)?.name, "atlas")
        XCTAssertNil(state.pulseDoItBot(for: fact), "a card from a chat opens that chat")
        XCTAssertNil(state.pulseDoItBot(for: date, in: .newChat), "a long press's New chat, this once")
        XCTAssertNil(state.pulseDoItBot(for: date, in: .bot("kai")))
        // A long press's pick that's gone since says so, never a new chat.
        XCTAssertEqual(state.pulseNewChatRefusal(for: date, in: .bot("kai")),
                       AppLocalization.string("Could not open kai's Bot Chat."))
        // Offline, the Bot Chat's own words say so.
        state.isConnected = false
        XCTAssertEqual(state.pulseNewChatRefusal(for: date), AppLocalization.string("Connect to Hermes to chat with bots."))
        XCTAssertEqual(state.pulseNewChatRefusal(for: date, in: .newChat),
                       AppLocalization.string("Couldn't start a new chat. Check your connection and try again."))
        state.isConnected = true
        // Acted names the Bot Chat open, by its id; a new chat names none.
        state.activeSessionId = "atlas-tip"
        XCTAssertEqual(state.pulseActedChat(in: state.pulseDoItBot(for: date)), PulseActedChat(profile: "atlas", id: "atlas-tip"))
        XCTAssertNil(state.pulseActedChat(in: nil))
        // A bot the list read says is gone, or hidden, leaves Do it on a new chat.
        state.setPulseDoItBot("kai")
        XCTAssertNil(state.pulseDoItBot)
        XCTAssertNil(state.pulseDoItBotUnconfirmed)
        XCTAssertTrue(state.pulseDoItBotSaved, "Settings keeps its row, so New chat can clear it")
        XCTAssertEqual(state.pulseDoItBotSavedName, "kai", "and shows it there, not New chat, while it stays saved")
        XCTAssertNil(state.pulseNewChatRefusal(for: date))
        // Per dashboard, kept across a launch, and gone with its dashboard.
        state.setPulseDoItBot("atlas")
        XCTAssertEqual(defaults.dictionary(forKey: AppState.pulseDoItBotsKey) as? [String: String], [home.id.uuidString: "atlas"])
        state.forgetPulseHome(of: home.id)
        XCTAssertNil(state.pulseDoItBot)
        XCTAssertEqual(defaults.dictionary(forKey: AppState.pulseDoItBotsKey) as? [String: String], [:])
    }

    func testReportItemsAreTheirOwnRatableCards() throws {
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"cards": [
          {"id": 1, "kind": "noticed", "topic": "promise", "item_id": 4, "level": "screen", "news": "Send the deck",
           "chat_id": "work", "title": "Send the deck to Mara"},
          {"id": 2, "kind": "noticed", "topic": "date", "level": "screen", "news": "Dentist Friday", "chat_id": "pulse"},
          {"id": 3, "kind": "report", "level": "screen", "news": "Here's your report."}
        ]}
        """)))
        let owed = page.cards[0], date = page.cards[1], report = page.cards[2]
        XCTAssertTrue(owed.isNoticed && owed.isRatable && owed.canBeDone && owed.isActionable)
        XCTAssertEqual(owed.topic, "promise")
        XCTAssertEqual(owed.heading, PulseCardKind.topic("promise"))
        XCTAssertTrue(date.isRatable)
        XCTAssertFalse(date.canBeDone || date.isActionable)  // nothing remembered behind it
        XCTAssertTrue(date.isFound)
        XCTAssertFalse(owed.isFound || report.isFound)
        XCTAssertFalse(report.isRatable)
        XCTAssertEqual(report.heading, PulseCardKind.title("report"))
        XCTAssertEqual(PulseCardKind.topic("something new"), PulseCardKind.topic(""))  // unknown topics read "Noticed"
    }

    func testWhyShowsOnAReportCardOnceThePluginGivesItsReason() throws {
        let state = try appState()
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"cards": [
          {"id": 1, "kind": "followup", "level": "push", "news": "The deploy is still waiting.",
           "why": "You said you would check it."},
          {"id": 2, "kind": "noticed", "topic": "date", "level": "screen", "news": "Dentist Friday",
           "why": "Your calendar has it for Friday."},
          {"id": 3, "kind": "noticed", "topic": "fact", "level": "screen", "news": "Ana is in town", "why": ""},
          {"id": 4, "kind": "brief", "level": "screen", "news": "Your morning brief",
           "why": "Your morning brief: what's still outstanding."},
          {"id": 5, "kind": "report", "level": "push", "news": "Pulse noticed 2 things",
           "why": "Your Pulse report: what Hermes saw in your chats since the last one."},
          {"id": 6, "kind": "report", "level": "push", "news": "Pulse noticed 2 things", "why": ""}
        ]}
        """)))
        let followup = page.cards[0], dated = page.cards[1], plain = page.cards[2]
        let brief = page.cards[3], whole = page.cards[4], wholeNow = page.cards[5]
        // A plugin from before gave report and brief cards stock lines: only a follow-up's reason shows.
        state.setNotifierPluginStateForTesting(.reported(version: "0.80.0", capabilities: [PulseClient.feedCapability]))
        XCTAssertTrue(state.explainsPulseCard(followup))
        XCTAssertFalse(state.explainsPulseCard(dated))
        XCTAssertFalse(state.explainsPulseCard(plain))
        XCTAssertFalse(state.explainsPulseCard(brief))
        XCTAssertFalse(state.explainsPulseCard(whole))
        // One that gives each report item its candidate's reason (0.80.1): Why? where there is one.
        state.setNotifierPluginStateForTesting(.reported(version: "0.80.1", capabilities: [
            PulseClient.feedCapability, PulseClient.cardWhyCapability
        ]))
        XCTAssertTrue(state.explainsPulseCard(followup))
        XCTAssertTrue(state.explainsPulseCard(dated))
        XCTAssertTrue(state.explainsPulseCard(brief))
        // Such a plugin clears the old stock lines, so a whole report's card has no why;
        // one that had a why would show it.
        XCTAssertFalse(state.explainsPulseCard(wholeNow))
        XCTAssertTrue(state.explainsPulseCard(whole))
        XCTAssertFalse(state.explainsPulseCard(plain))
    }

    func testWhyNamesWhatLearningDidOnceThePluginSays() throws {
        let state = try appState()
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"cards": [
          {"id": 1, "kind": "followup", "level": "brief", "news": "The deploy is still waiting.", "why": "",
           "profile": "", "chat_id": "c1", "chat_title": "Deploy",
           "learned": {"scope": "place", "value": "chat::c1", "effect": -0.9, "useful": 0, "votes": 2}},
          {"id": 2, "kind": "noticed", "topic": "promise", "level": "screen", "news": "Send the deck",
           "why": "You said you'd send it.",
           "learned": {"scope": "kind", "value": "promise", "effect": 0.6, "useful": 2, "votes": 2}},
          {"id": 3, "kind": "noticed", "topic": "fact", "level": "screen", "news": "Ana is in town", "why": "",
           "learned": null},
          {"id": 4, "kind": "noticed", "topic": "date", "level": "screen", "news": "Dentist", "why": "",
           "chat_id": "c1", "chat_title": "Deploy",
           "learned": {"scope": "place", "value": "chat::c2", "effect": 0.5}},
          {"id": 5, "kind": "noticed", "topic": "date", "level": "screen", "news": "Flight", "why": "",
           "learned": {"scope": "bogus", "value": "x", "effect": 1}}
        ]}
        """)))
        let held = page.cards[0], promised = page.cards[1], plain = page.cards[2]
        let elsewhere = page.cards[3], odd = page.cards[4]
        state.setNotifierPluginStateForTesting(.reported(version: "0.84.0", capabilities: [
            PulseClient.feedCapability, PulseClient.cardWhyCapability, PulseClient.learnsCapability,
            PulseClient.explainsCapability
        ]))
        XCTAssertTrue(state.pulseExplainsLearning)
        // Held for the brief by what thumbs taught about its chat: Why? says so, by the card's chat title.
        XCTAssertEqual(held.learned?.subject, AppLocalization.string("Things from “\("Deploy")”", table: .pulse))
        XCTAssertTrue(state.explainsPulseCard(held))
        XCTAssertFalse(state.explainsPulseCardReason(held))
        XCTAssertEqual(promised.learned?.subject, AppLocalization.string("“\(PulseCardKind.topic("promise"))” cards", table: .pulse))
        XCTAssertTrue(state.explainsPulseCardReason(promised))
        XCTAssertNil(plain.learned)
        XCTAssertFalse(state.explainsPulseCard(plain))
        // Another chat's title isn't the card's to give.
        XCTAssertEqual(elsewhere.learned?.subject, AppLocalization.string("Things from a chat", table: .pulse))
        XCTAssertNil(odd.learned)
        // A plugin from before has no What Pulse left out and no Reset, and
        // its Why? says nothing about learning even if a card carries it.
        state.setNotifierPluginStateForTesting(.reported(version: "0.82.0", capabilities: [
            PulseClient.feedCapability, PulseClient.cardWhyCapability, PulseClient.learnsCapability
        ]))
        XCTAssertFalse(state.pulseExplainsLearning)
        XCTAssertFalse(state.explainsPulseCard(held))
        XCTAssertTrue(state.explainsPulseCard(promised))  // its own reason, which 0.80.1 on gives
    }

    func testAReportCardsThumbsDownAsksWhyOnceThePluginActsOnIt() throws {
        let state = try appState()
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"cards": [
          {"id": 1, "kind": "followup", "level": "push", "news": "The deploy is still waiting."},
          {"id": 2, "kind": "noticed", "topic": "date", "level": "screen", "news": "Dentist Friday"},
          {"id": 3, "kind": "report", "level": "push", "news": "Pulse noticed 2 things"}
        ]}
        """)))
        let followup = page.cards[0], dated = page.cards[1], whole = page.cards[2]
        // Before 0.81.1 a report card's reason changed nothing: its thumbs down is enough.
        state.setNotifierPluginStateForTesting(.reported(version: "0.81.0", capabilities: [PulseClient.feedCapability]))
        XCTAssertTrue(state.asksPulseDownReason(followup))
        XCTAssertFalse(state.asksPulseDownReason(dated) || state.asksPulseDownReason(whole))
        // A plugin that learns acts on a report card's reason too.
        state.setNotifierPluginStateForTesting(.reported(version: "0.81.1", capabilities: [
            PulseClient.feedCapability, PulseClient.learnsCapability
        ]))
        XCTAssertTrue(state.asksPulseDownReason(followup) && state.asksPulseDownReason(dated))
        XCTAssertFalse(state.asksPulseDownReason(whole))  // a whole report has no thumbs
    }

    func testDoItsMessageFitsWhatTheCardIsAbout() throws {
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"cards": [
          {"id": 1, "kind": "followup", "level": "push", "news": "The backup is still on the server", "chat_id": "work"},
          {"id": 2, "kind": "noticed", "topic": "promise", "item_id": 4, "level": "screen", "news": "I still owe you the build check", "chat_id": "work"},
          {"id": 3, "kind": "noticed", "topic": "commitment", "item_id": 5, "level": "screen", "news": "Renew your passport", "chat_id": "work"},
          {"id": 4, "kind": "noticed", "topic": "reminder", "level": "screen", "news": "Send the release notes", "chat_id": ""},
          {"id": 5, "kind": "noticed", "topic": "date", "level": "screen", "news": "Ana lands at 18:00", "chat_id": ""},
          {"id": 6, "kind": "noticed", "topic": "watch", "level": "screen", "news": "The deploy is still flaky", "chat_id": "work"},
          {"id": 7, "kind": "noticed", "topic": "interest", "level": "screen", "news": "A new Swift release is out", "chat_id": "work"},
          {"id": 8, "kind": "noticed", "topic": "fact", "level": "screen", "news": "", "title": "Your sister is Ana", "chat_id": "work"},
          {"id": 9, "kind": "noticed", "topic": "", "level": "screen", "news": "Something else", "chat_id": "work"},
          {"id": 10, "kind": "noticed", "topic": "watch", "level": "screen", "news": "The deploy keeps failing", "chat_id": "work",
           "look": {"shape": "status", "facts": {"label": "Deploy", "state": "fail"}, "line": "The deploy keeps failing", "detail": "", "actions": []}},
          {"id": 11, "kind": "noticed", "topic": "other", "level": "screen", "news": "The audit failed again", "chat_id": "work",
           "look": {"shape": "runs", "facts": {"job": "Audit", "results": ["ok", "fail"]}, "line": "The audit failed again", "detail": "", "actions": []}},
          {"id": 12, "kind": "noticed", "topic": "watch", "level": "screen", "news": "The audit is back to normal", "chat_id": "work",
           "look": {"shape": "runs", "facts": {"job": "Audit", "results": ["fail", "ok"]}, "line": "The audit is back to normal", "detail": "", "actions": []}},
          {"id": 13, "kind": "noticed", "topic": "watch", "level": "screen", "news": "The disk is nearly full", "chat_id": "work",
           "look": {"shape": "status", "facts": {"label": "Disk", "state": "warn"}, "line": "The disk is nearly full", "detail": "", "actions": []}},
          {"id": 14, "kind": "noticed", "topic": "watch", "level": "screen", "news": "The backup is fine", "chat_id": "work",
           "look": {"shape": "status", "facts": {"label": "Backup", "state": "ok"}, "line": "The backup is fine", "detail": "", "actions": []}}
        ]}
        """)))
        let message = Dictionary(uniqueKeysWithValues: page.cards.map { ($0.id, $0.actionMessage) })
        // Something that went wrong asks for a fix, whatever its topic (issue 2082);
        // a job back to normal is a watch like any other.
        XCTAssertEqual(message[10], "Pulse brought this up: The deploy keeps failing\n\nFind out what's wrong and fix it.")
        XCTAssertEqual(message[11], "Pulse brought this up: The audit failed again\n\nFind out what's wrong and fix it.")
        XCTAssertEqual(message[12], "Pulse brought this up: The audit is back to normal\n\nWhere does that stand now?")
        // A warning is a problem too; an OK status keeps the topic's ask.
        XCTAssertEqual(message[13], "Pulse brought this up: The disk is nearly full\n\nFind out what's wrong and fix it.")
        XCTAssertEqual(message[14], "Pulse brought this up: The backup is fine\n\nWhere does that stand now?")
        // What Hermes said it would do gets a go-ahead, whether the card is a
        // follow-up or a remembered promise.
        XCTAssertEqual(message[1], "Pulse reminded me: The backup is still on the server\n\nGo ahead with it now.")
        XCTAssertEqual(message[2], "Pulse reminded me: I still owe you the build check\n\nGo ahead with it now.")
        // What the user meant to do gets taken care of.
        XCTAssertEqual(message[3], "Pulse reminded me: Renew your passport\n\nLet's take care of it now.")
        XCTAssertEqual(message[4], "Pulse reminded me: Send the release notes\n\nLet's take care of it now.")
        XCTAssertEqual(message[5], "Pulse brought this up: Ana lands at 18:00\n\nHelp me get ready for it.")
        XCTAssertEqual(message[6], "Pulse brought this up: The deploy is still flaky\n\nWhere does that stand now?")
        XCTAssertEqual(message[7], "Pulse brought this up: A new Swift release is out\n\nTell me more.")
        // The title stands in for empty news; a fact or an unknown topic gets a look.
        XCTAssertEqual(message[8], "Pulse brought this up: Your sister is Ana\n\nLet's look into it.")
        XCTAssertEqual(message[9], "Pulse brought this up: Something else\n\nLet's look into it.")
    }

    func testACardPointingAtPulsesOwnChatOpensNoChat() throws {
        let state = try appState()
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"home_chat_id": "pulse_chat", "cards": [
          {"id": 1, "kind": "brief", "level": "push", "news": "Morning", "chat_id": "pulse_chat"},
          {"id": 2, "kind": "followup", "level": "push", "news": "Deck", "chat_id": "work"}
        ]}
        """)))
        state.applyPulseFeed(page)
        XCTAssertFalse(state.pulseCardHasChat(page.cards[0]))
        XCTAssertTrue(state.pulseCardHasChat(page.cards[1]))
    }

    func testDoneAndDoItReachReportItemsPulseFoundOnItsOwnWhereThePluginTakesThem() throws {
        let state = try appState()
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"home_chat_id": "pulse_chat", "cards": [
          {"id": 1, "kind": "noticed", "topic": "date", "level": "screen", "news": "Dentist Friday", "chat_id": "pulse_chat"},
          {"id": 2, "kind": "noticed", "topic": "fact", "level": "screen", "news": "The repo moved", "chat_id": "work"},
          {"id": 3, "kind": "noticed", "topic": "promise", "item_id": 4, "level": "screen", "news": "Send the deck",
           "chat_id": "work"},
          {"id": 4, "kind": "report", "level": "screen", "news": "Here's your report.", "chat_id": "pulse_chat"}
        ]}
        """)))
        let date = page.cards[0], fact = page.cards[1], owed = page.cards[2], report = page.cards[3]
        // A plugin that takes Done and Do it only on what Pulse remembers (0.64.0).
        state.setNotifierPluginStateForTesting(.reported(version: "0.76.0", capabilities: [
            PulseClient.feedCapability, PulseClient.doneCapability, PulseClient.actedCapability
        ]))
        state.applyPulseFeed(page)
        XCTAssertTrue(state.canMarkPulseCardDone(owed) && state.canActOnPulseCard(owed))
        XCTAssertFalse(state.canMarkPulseCardDone(date) || state.canActOnPulseCard(date))
        XCTAssertFalse(state.canMarkPulseCardDone(fact) || state.canActOnPulseCard(fact))
        // One that takes them on every report item (0.77.0).
        state.setNotifierPluginStateForTesting(.reported(version: "0.77.0", capabilities: [
            PulseClient.feedCapability, PulseClient.doneCapability, PulseClient.actedCapability,
            PulseClient.foundActionsCapability
        ]))
        XCTAssertTrue(state.canMarkPulseCardDone(date) && state.canActOnPulseCard(date))
        XCTAssertTrue(state.canMarkPulseCardDone(fact) && state.canActOnPulseCard(fact))
        XCTAssertFalse(state.canMarkPulseCardDone(report) || state.canActOnPulseCard(report))
        // Not now offers "Don't bring it back" where there's no Done: the whole report.
        XCTAssertTrue(state.canPutPulseCardAwayForGood(report))
        XCTAssertFalse(state.canPutPulseCardAwayForGood(date) || state.canPutPulseCardAwayForGood(owed))
        // Found in a chat, Do it opens that chat; from no chat, Pulse's own is
        // no chat to open, so it starts a new one.
        XCTAssertTrue(state.pulseCardHasChat(fact))
        XCTAssertFalse(state.pulseCardHasChat(date))
        XCTAssertNil(state.pulseNewChatRefusal(for: fact))  // its own chat opens, connected or not
        // A plugin without Done takes it on no card.
        state.setNotifierPluginStateForTesting(.reported(version: "0.77.0", capabilities: [
            PulseClient.feedCapability, PulseClient.foundActionsCapability
        ]))
        XCTAssertFalse(state.canMarkPulseCardDone(date) || state.canMarkPulseCardDone(owed))
    }

    func testDoItOnAReportItemFromNoChatFillsOnlyTheChatItsNewChatMade() async throws {
        let state = try appState()
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"home_chat_id": "pulse_chat", "cards": [
          {"id": 1, "kind": "noticed", "topic": "date", "level": "screen", "news": "Dentist Friday", "chat_id": "pulse_chat"}
        ]}
        """)))
        state.setNotifierPluginStateForTesting(.reported(version: "0.77.0", capabilities: [
            PulseClient.feedCapability, PulseClient.doneCapability, PulseClient.actedCapability,
            PulseClient.foundActionsCapability
        ]))
        state.applyPulseFeed(page)
        let date = try XCTUnwrap(page.cards.first)
        // Offline, Do it says so at once instead of waiting for a chat.
        XCTAssertEqual(state.pulseNewChatRefusal(for: date),
                       AppLocalization.string("Couldn't start a new chat. Check your connection and try again."))
        let refused = await state.actOnPulseCard(date)
        XCTAssertFalse(refused)
        // Connecting, it says so too: New Chat would make a chat that waits.
        state.isConnecting = true
        XCTAssertEqual(state.pulseNewChatRefusal(for: date),
                       AppLocalization.string("Conduit is still connecting to your dashboard. Try again in a moment."))
        state.isConnecting = false
        state.isConnected = true
        state.client = HermesClient(connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
                                    profile: "default")
        XCTAssertNil(state.pulseNewChatRefusal(for: date))
        // A chat an earlier New Chat made is still open, under the chat list.
        state.activeSessionId = "earlier"
        state.shownChat.newChatOpenedSessionID = "earlier"
        state.showSidebar = true
        // A new chat that doesn't start gets nothing, and the earlier one isn't taken for it.
        state.widgetSessionCreatorOverride = { _, _ in throw URLError(.timedOut) }
        let failed = await state.actOnPulseCard(date)
        XCTAssertFalse(failed)
        XCTAssertEqual(state.activeSessionId, "earlier")
        XCTAssertEqual(state.composerPrefillText, "")
        XCTAssertTrue(state.showSidebar, "the Pulse screen stays up to say why")
        // The chat its New Chat made gets the reminder, uncovered.
        state.showSidebar = true
        state.widgetSessionCreatorOverride = { _, _ in ("fresh", "fresh", "default") }
        let opened = await state.doPulseCard(date)
        XCTAssertNotNil(opened)
        XCTAssertNil(opened?.chat, "a new chat: acted names none, Pulse finds it by its subject")
        XCTAssertEqual(state.activeSessionId, "fresh")
        XCTAssertFalse(state.showSidebar)
        XCTAssertEqual(state.composerPrefillText, date.actionMessage)
        XCTAssertEqual(state.composerPrefillDraftKey, ComposerBar.composerDraftKey(for: "fresh", profile: "default", dashboard: state.activeDashboardID))
    }

    func testDoItsCallCheckGoesByTheProfilePulseRunsIn() throws {
        // Issue 1681: Pulse in a named profile; Do it's new chat is made there.
        let suite = "PulseFeedTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let dashboard = SavedDashboard(id: UUID(), label: "Home", normalizedURL: "http://127.0.0.1:1")
        let state = AppState(defaults: defaults, loadSavedConnection: false,
                             dashboardRegistry: SavedDashboardRegistry(activeDashboardID: dashboard.id,
                                                                       dashboards: [dashboard]),
                             clearSessionPresentationCache: {})
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"home_chat_id": "pulse_chat", "profile": "rei-ii", "cards": [
          {"id": 1, "kind": "noticed", "topic": "date", "level": "screen", "news": "Dentist Friday", "chat_id": "pulse_chat"}
        ]}
        """)))
        state.setNotifierPluginStateForTesting(.reported(version: "0.126.2", capabilities: [
            PulseClient.feedCapability, PulseClient.doneCapability, PulseClient.actedCapability,
            PulseClient.foundActionsCapability
        ]))
        state.applyPulseFeed(page)
        let date = try XCTUnwrap(page.cards.first)
        XCTAssertEqual(state.pulseHomeProfile, "rei-ii")
        state.isConnected = true
        state.client = HermesClient(connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
                                    profile: "rei-ii")
        state.isNativeHermesCallActive = true
        // From the default profile, Do it has to switch, which a call stops.
        XCTAssertEqual(state.pulseNewChatRefusal(for: date),
                       AppLocalization.string("End the call to open a chat in another profile."))
        // With Pulse's own profile open, it needs no switch.
        state.setActiveProfileForTesting("rei-ii")
        XCTAssertNotEqual(state.pulseNewChatRefusal(for: date),
                          AppLocalization.string("End the call to open a chat in another profile."))
    }

    func testACardFromAKanbanWorkerShowsItsTaskAndDoItStartsANewChatAboutIt() async throws {
        let state = try appState()
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"home_chat_id": "pulse_chat", "cards": [
          {"id": 1, "kind": "followup", "level": "screen", "news": "The task hasn't gone on since the reset",
           "chat_id": "worker", "kanban_task": "t_c64b17a2"},
          {"id": 2, "kind": "followup", "level": "screen", "news": "A worker stalled", "chat_id": "worker2",
           "kanban_task": ""},
          {"id": 3, "kind": "followup", "level": "screen", "news": "Deck", "chat_id": "work"}
        ]}
        """)))
        state.setNotifierPluginStateForTesting(.reported(version: "0.117.1", capabilities: [
            PulseClient.feedCapability, PulseClient.doneCapability, PulseClient.actedCapability,
            PulseClient.foundActionsCapability
        ]))
        state.applyPulseFeed(page)
        let named = page.cards[0], unnamed = page.cards[1], chat = page.cards[2]
        // Hermes won't reopen a worker as a chat: the card links its task instead.
        XCTAssertFalse(state.pulseCardHasChat(named) || state.pulseCardHasChat(unnamed))
        XCTAssertEqual(state.pulseCardTask(named), "t_c64b17a2")
        XCTAssertNil(state.pulseCardTask(unnamed))
        XCTAssertNil(state.pulseCardTask(chat))
        XCTAssertTrue(state.pulseCardHasChat(chat))
        state.openPulseCardTask(named)
        XCTAssertEqual(state.kanbanTaskOpenRequest?.taskID, "t_c64b17a2")
        // Do it asks Hermes to get the task going, in a new chat.
        XCTAssertEqual(named.actionMessage, "Pulse reminded me: The task hasn't gone on since the reset\n\n"
            + "It came up in the work on Kanban task t_c64b17a2. Check the task on the board, and if it's stuck, "
            + "get it going again.")
        XCTAssertEqual(unnamed.actionMessage, "Pulse reminded me: A worker stalled\n\n"
            + "It came up in the work on a Kanban task. Find the task on the board, and if it's stuck, get it going again.")
        state.isConnected = true
        state.client = HermesClient(connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
                                    profile: "default")
        state.activeSessionId = "elsewhere"
        state.widgetSessionCreatorOverride = { _, _ in ("fresh", "fresh", "default") }
        let opened = await state.actOnPulseCard(named)
        XCTAssertTrue(opened)
        XCTAssertEqual(state.activeSessionId, "fresh")
        XCTAssertEqual(state.composerPrefillText, named.actionMessage)
    }

    func testDoItNeverFillsAChatAnotherCreateOpenedWhileItsOwnWasStarting() async throws {
        let state = try appState()
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"home_chat_id": "pulse_chat", "cards": [
          {"id": 1, "kind": "noticed", "topic": "date", "level": "screen", "news": "Dentist Friday", "chat_id": "pulse_chat"}
        ]}
        """)))
        state.setNotifierPluginStateForTesting(.reported(version: "0.77.0", capabilities: [
            PulseClient.feedCapability, PulseClient.doneCapability, PulseClient.actedCapability,
            PulseClient.foundActionsCapability
        ]))
        state.applyPulseFeed(page)
        let date = try XCTUnwrap(page.cards.first)
        state.isConnected = true
        state.client = HermesClient(connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
                                    profile: "default")
        // Another create (a call's chat, Ask Hermes About) starts while Do
        // it's own is on its way, and opens its chat first.
        var creates = 0
        state.widgetSessionCreatorOverride = { [weak state] _, _ in
            creates += 1
            guard creates == 1 else { return ("other", "other", "default") }
            _ = await state?.createNewSession()
            return ("mine", "mine", "default")
        }
        let opened = await state.actOnPulseCard(date)
        XCTAssertEqual(creates, 2)
        XCTAssertFalse(opened)
        XCTAssertEqual(state.activeSessionId, "other")
        XCTAssertEqual(state.composerPrefillText, "", "the reminder never goes into a chat Do it didn't start")
        XCTAssertFalse(state.isStartingNewChat)
    }

    func testDoItOnAnItemFoundInAChatFillsThatChat() async throws {
        let state = try appState()
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"home_chat_id": "pulse_chat", "cards": [
          {"id": 2, "kind": "noticed", "topic": "fact", "level": "screen", "news": "The repo moved", "chat_id": "work",
           "message_id": 42}
        ]}
        """)))
        state.setNotifierPluginStateForTesting(.reported(version: "0.77.0", capabilities: [
            PulseClient.feedCapability, PulseClient.doneCapability, PulseClient.actedCapability,
            PulseClient.foundActionsCapability
        ]))
        state.applyPulseFeed(page)
        let fact = try XCTUnwrap(page.cards.first)
        var creates = 0
        state.widgetSessionCreatorOverride = { _, _ in
            creates += 1
            return ("fresh", "fresh", "default")
        }
        state.activeSessionId = "work"
        let opened = await state.actOnPulseCard(fact)
        XCTAssertTrue(opened)
        XCTAssertEqual(creates, 0, "an item found in a chat starts no new one")
        XCTAssertEqual(state.pendingArtifactReveal?.messageID, 42)
        XCTAssertEqual(state.composerPrefillText, fact.actionMessage)
        XCTAssertEqual(state.composerPrefillDraftKey, ComposerBar.composerDraftKey(for: "work", profile: "default", dashboard: state.activeDashboardID))
    }

    /// The lecture's "do it the user's way" (Eric, 2026-12-05): Do it goes
    /// where it last got a card of the kind done, ahead of Settings > Pulse,
    /// and the card says so when that isn't where it would go otherwise; a
    /// place that's gone (a bot no longer listed) falls back to Settings.
    func testDoItGoesWhereItLastGotTheKindDone() throws {
        let state = try appState()
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"home_chat_id": "pulse_chat", "cards": [
          {"id": 2, "kind": "noticed", "topic": "intention", "level": "screen", "news": "Renew the passport",
           "chat_id": "imsg", "chat_title": "iMessage with Sam", "do_it_elsewhere": "gateway",
           "do_it_like": {"route": "own", "profile": ""}},
          {"id": 3, "kind": "noticed", "topic": "fact", "level": "screen", "news": "The repo moved", "chat_id": "work",
           "do_it_like": {"route": "new"}},
          {"id": 4, "kind": "noticed", "topic": "date", "level": "screen", "news": "Dentist Friday",
           "do_it_like": {"route": "bot", "profile": "furina"}},
          {"id": 5, "kind": "noticed", "topic": "date", "level": "screen", "news": "Vet Monday", "chat_id": "work",
           "do_it_like": {"route": "sideways"}}
        ]}
        """)))
        state.setNotifierPluginStateForTesting(.reported(version: "0.235.0", capabilities: [
            PulseClient.feedCapability, PulseClient.doneCapability, PulseClient.actedCapability,
            PulseClient.foundActionsCapability, PulseClient.actedChatCapability, PulseClient.doItElsewhereCapability]))
        state.applyPulseFeed(page)
        let passport = page.cards[0], fact = page.cards[1], dentist = page.cards[2], vet = page.cards[3]
        XCTAssertEqual(passport.doItLike, PulseDoItLike(route: .ownChat))
        XCTAssertEqual(dentist.doItLike, PulseDoItLike(route: .bot, profile: "furina"))
        XCTAssertNil(vet.doItLike, "a route this app doesn't know is no route")
        XCTAssertTrue(state.pulseDoItOpensOwnChat(passport), "its own chat got the last one done")
        XCTAssertEqual(state.pulseDoItLikeLastTime(passport),
                       AppLocalization.string("Do it opens its chat, like last time", table: .pulse))
        XCTAssertFalse(state.pulseDoItOpensOwnChat(fact), "a new chat got the last one done")
        XCTAssertEqual(state.pulseDoItLikeLastTime(fact),
                       AppLocalization.string("Do it opens a new chat, like last time", table: .pulse))
        XCTAssertTrue(state.pulseDoItOpensOwnChat(fact, in: .ownChat), "a long press still picks")
        // A bot that isn't listed: Settings > Pulse's pick, a new chat here, and no line.
        XCTAssertNil(state.pulseDoItLearned(for: dentist))
        XCTAssertNil(state.pulseDoItBot(for: dentist))
        XCTAssertNil(state.pulseDoItLikeLastTime(dentist))
        XCTAssertTrue(state.pulseDoItOpensOwnChat(vet))
        XCTAssertNil(state.pulseDoItLikeLastTime(vet))
    }

    /// Do it goes to the bot whose Bot Chat last got a card of the kind
    /// done, saying so unless Settings > Pulse picked that bot already.
    func testDoItGoesToTheBotThatLastGotTheKindDone() async throws {
        let suite = "PulseFeedTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let home = SavedDashboard(id: UUID(), label: "Home", normalizedURL: "https://one.example")
        func bot(_ name: String) -> BotProfile {
            BotProfile(name: name, botTitle: nil, displayName: name.capitalized, profileDescription: "", model: nil,
                       provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false, appearanceColor: nil,
                       canonicalSession: nil, lastActive: nil)
        }
        var operations = ChatResumeLifecycleOperations()
        operations.botRoster = { _ in BotRosterSnapshot(bots: [bot("atlas"), bot("kai")], supportsBotProtocol: true) }
        let state = AppState(defaults: defaults, loadSavedConnection: false,
                             dashboardRegistry: SavedDashboardRegistry(activeDashboardID: home.id, dashboards: [home]),
                             clearSessionPresentationCache: {}, chatResumeLifecycleOperations: operations)
        state.client = HermesClient(connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
                                    profile: "default")
        state.isConnected = true
        state.setNotifierPluginStateForTesting(.reported(version: "0.235.0", capabilities: [
            PulseClient.feedCapability, PulseClient.doneCapability, PulseClient.actedCapability,
            PulseClient.foundActionsCapability, PulseClient.actedChatCapability, PulseClient.doItLikeCapability]))
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"home_chat_id": "pulse_chat", "cards": [
          {"id": 4, "kind": "noticed", "topic": "date", "level": "screen", "news": "Dentist Friday",
           "do_it_like": {"route": "bot", "profile": "atlas"}}
        ]}
        """)))
        state.applyPulseFeed(page)
        let dentist = page.cards[0]
        await state.refreshBotRoster()
        XCTAssertEqual(state.pulseDoItLearned(for: dentist), .bot("atlas"))
        XCTAssertEqual(state.pulseDoItBot(for: dentist)?.name, "atlas")
        let atlas = try XCTUnwrap(state.pulseDoItBot(for: dentist))
        XCTAssertEqual(state.pulseDoItLikeLastTime(dentist),
                       AppLocalization.string("Do it goes to \(atlas.displayLabel)'s Bot Chat, like last time", table: .pulse))
        // Settings > Pulse's bot is another: the learned one still comes first.
        state.setPulseDoItBot("kai")
        XCTAssertEqual(state.pulseDoItBot(for: dentist)?.name, "atlas")
        XCTAssertNotNil(state.pulseDoItLikeLastTime(dentist))
        // Settings > Pulse picked that bot already: no line.
        state.setPulseDoItBot("atlas")
        XCTAssertNil(state.pulseDoItLikeLastTime(dentist))
        XCTAssertNil(state.pulseDoItBot(for: dentist, in: .newChat), "a long press still picks")
    }

    /// Issue 3827: a card whose chat is a messaging platform's or has gone
    /// quiet gets a new chat, saying where it came from, and acted says so;
    /// a long press can still pick its own chat. An older plugin opens it.
    func testDoItGoesPastAMessagingOrQuietChatToANewOne() async throws {
        let state = try appState()
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"home_chat_id": "pulse_chat", "cards": [
          {"id": 2, "kind": "noticed", "topic": "intention", "level": "screen", "news": "Renew the passport",
           "chat_id": "imsg", "chat_title": "iMessage with Sam", "do_it_elsewhere": "gateway"},
          {"id": 3, "kind": "noticed", "topic": "fact", "level": "screen", "news": "The repo moved", "chat_id": "work"}
        ]}
        """)))
        let older: Set<String> = [PulseClient.feedCapability, PulseClient.doneCapability, PulseClient.actedCapability,
                                  PulseClient.foundActionsCapability, PulseClient.actedChatCapability]
        state.setNotifierPluginStateForTesting(.reported(version: "0.226.5", capabilities: older))
        state.applyPulseFeed(page)
        let passport = page.cards[0], fact = page.cards[1]
        XCTAssertEqual(passport.doItElsewhere, "gateway")
        XCTAssertNil(fact.doItElsewhere)
        XCTAssertTrue(state.pulseDoItOpensOwnChat(passport), "an older plugin wouldn't follow it elsewhere")
        XCTAssertEqual(state.pulseDoItMessage(passport), passport.actionMessage)
        state.setNotifierPluginStateForTesting(.reported(version: "0.228.0",
                                                         capabilities: older.union([PulseClient.doItElsewhereCapability])))
        XCTAssertFalse(state.pulseDoItOpensOwnChat(passport))
        XCTAssertTrue(state.pulseDoItOpensOwnChat(passport, in: .ownChat), "a long press picks its own chat")
        XCTAssertTrue(state.pulseDoItOpensOwnChat(fact))
        XCTAssertFalse(state.pulseDoItOpensOwnChat(fact, in: .newChat))
        XCTAssertEqual(state.pulseDoItMessage(passport), passport.actionMessage + "\n\n"
                       + AppLocalization.string("This came up in my chat “\(passport.chatTitle)” (session \(passport.chatID)). Look there if you need more of what was said.", table: .pulse))
        XCTAssertTrue(passport.cameFromLine.contains("imsg"), "the session id, for Hermes' session search")
        XCTAssertEqual(state.pulseDoItMessage(passport, in: .ownChat), passport.actionMessage)
        state.isConnected = true
        state.client = HermesClient(connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
                                    profile: "default")
        var creates = 0
        state.widgetSessionCreatorOverride = { _, _ in
            creates += 1
            return ("fresh", "fresh", "default")
        }
        let opened = await state.doPulseCard(passport)
        XCTAssertEqual(creates, 1)
        XCTAssertEqual(opened?.newChat, true, "acted says a new chat took the card's own chat's place")
        XCTAssertNil(opened?.chat)
        XCTAssertEqual(state.activeSessionId, "fresh")
        XCTAssertEqual(state.composerPrefillText, state.pulseDoItMessage(passport))
        var bodies: [[String: Any]] = []
        let client = PulseClient { _, _, body in
            bodies.append(body ?? [:])
            return ["ok": true, "booked": true]
        }
        try await client.acted(card: 2, newChat: true)
        try await client.acted(card: 3, chat: PulseActedChat(profile: "atlas", id: "tip"), newChat: true)
        XCTAssertEqual(bodies[0]["new_chat"] as? Bool, true)
        XCTAssertNil(bodies[1]["new_chat"], "a named chat says where it went")
    }

    /// Issue 5522: a card a scheduled job added comes from the job's run,
    /// where Hermes refuses messages. Do it starts a new chat, whatever a
    /// pick or the last Do it says, and names the run.
    func testDoItNeverOpensAScheduledJobsRun() async throws {
        let state = try appState()
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"home_chat_id": "pulse_chat", "cards": [
          {"id": 2, "kind": "noticed", "topic": "intention", "level": "screen", "news": "Renew the domain",
           "chat_id": "cron_job", "chat_title": "Morning check", "do_it_elsewhere": "cron",
           "do_it_like": {"route": "own", "profile": ""}},
          {"id": 3, "kind": "noticed", "topic": "date", "level": "screen", "news": "Renew the certificate",
           "chat_id": "cron_job", "do_it_elsewhere": "cron", "do_it_like": {"route": "new"}}
        ]}
        """)))
        let older: Set<String> = [PulseClient.feedCapability, PulseClient.doneCapability, PulseClient.actedCapability,
                                  PulseClient.foundActionsCapability, PulseClient.actedChatCapability]
        // The plugin's status was read before its update; the feed after it.
        state.setNotifierPluginStateForTesting(.reported(version: "0.226.5", capabilities: older))
        state.applyPulseFeed(page)
        let card = page.cards[0], learnedNew = page.cards[1]
        XCTAssertFalse(state.pulseDoItOpensOwnChat(card))
        XCTAssertTrue(state.pulseDoItGoesPast(chatOf: card), "the long press still offers a new chat")
        XCTAssertNil(state.pulseDoItLikeLastTime(learnedNew), "a new chat is where it goes anyway")
        state.setNotifierPluginStateForTesting(.reported(version: "0.351.0",
                                                         capabilities: older.union([PulseClient.doItElsewhereCapability])))
        XCTAssertTrue(state.pulseCardHasChat(card), "the card still links to the run")
        XCTAssertFalse(state.pulseDoItOpensOwnChat(card))
        XCTAssertFalse(state.pulseDoItOpensOwnChat(card, in: .ownChat))
        XCTAssertNil(state.pulseDoItLearned(for: card))
        XCTAssertNil(state.pulseDoItLikeLastTime(card))
        XCTAssertEqual(state.pulseDoItMessage(card), card.actionMessage + "\n\n" + card.cameFromLine)
        state.isConnected = true
        state.client = HermesClient(connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
                                    profile: "default")
        state.widgetSessionCreatorOverride = { _, _ in ("fresh", "fresh", "default") }
        let opened = await state.doPulseCard(card)
        XCTAssertEqual(opened?.newChat, true)
        XCTAssertEqual(state.activeSessionId, "fresh")
    }

    func testADueWithNoTimeIsDueByTheEndOfItsDay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/Paris"))
        let found = try XCTUnwrap(PulseLook.day("2026-11-20", calendar: calendar))
        XCTAssertFalse(found.hasTime)
        let end = PulseLook.endOfDay(found.date, calendar: calendar)
        XCTAssertEqual(calendar.startOfDay(for: end), found.date)
        XCTAssertEqual(end.timeIntervalSince(found.date), 86_399)
    }

    func testAskFillsTheChatWithItsWordsAndNeedsAnAsk() async throws {
        let state = try appState()
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"home_chat_id": "pulse_chat", "cards": [
          {"id": 2, "kind": "noticed", "topic": "other", "level": "screen", "news": "The audit failed", "chat_id": "work",
           "message_id": 42, "look": {"shape": "plain", "facts": {},
           "actions": [{"label": "Retry", "does": "ask", "say": "Run the audit again"}]}},
          {"id": 3, "kind": "noticed", "topic": "other", "level": "screen", "news": "No buttons", "chat_id": "work"}
        ]}
        """)))
        state.setNotifierPluginStateForTesting(.reported(version: "0.150.0", capabilities: [
            PulseClient.feedCapability, PulseClient.doneCapability, PulseClient.actedCapability,
            PulseClient.foundActionsCapability
        ]))
        state.applyPulseFeed(page)
        let asking = try XCTUnwrap(page.cards.first { $0.id == 2 })
        let plain = try XCTUnwrap(page.cards.first { $0.id == 3 })
        XCTAssertFalse(state.canAskFromPulseCard(plain))
        let refused = await state.actOnPulseCard(plain, words: "Something else")
        XCTAssertFalse(refused, "a card with no ask takes no words")
        XCTAssertTrue(state.canAskFromPulseCard(asking))
        state.activeSessionId = "work"
        let opened = await state.actOnPulseCard(asking, words: "Run the audit again")
        XCTAssertTrue(opened)
        XCTAssertEqual(state.composerPrefillText, "Run the audit again", "the ask's words, not the card's reminder")
        XCTAssertEqual(state.composerPrefillDraftKey, ComposerBar.composerDraftKey(for: "work", profile: "default", dashboard: state.activeDashboardID))
    }

    func testOpeningACardsChatShowsTheMessageItCameFrom() throws {
        let state = try appState()
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"home_chat_id": "pulse_chat", "cards": [
          {"id": 1, "kind": "followup", "level": "push", "news": "Deck", "chat_id": "work", "message_id": 42},
          {"id": 2, "kind": "followup", "level": "push", "news": "Call", "chat_id": "home"},
          {"id": 3, "kind": "brief", "level": "push", "news": "Morning", "chat_id": "pulse_chat", "message_id": 7}
        ]}
        """)))
        state.applyPulseFeed(page)
        state.openPulseCardChat(page.cards[0])
        XCTAssertEqual(state.pendingArtifactReveal?.messageID, 42)
        XCTAssertEqual(state.pendingArtifactReveal?.opening, "work")
        // No message: the chat lands where it would, not at an older card's.
        state.openPulseCardChat(page.cards[1])
        XCTAssertNil(state.pendingArtifactReveal)
        // Pulse's own chat opens nothing, so nothing waits to scroll.
        state.openPulseCardChat(page.cards[2])
        XCTAssertNil(state.pendingArtifactReveal)
    }

    func testABriefShowsWithTheCardsItBroughtAndFoldsOnceHandled() throws {
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"cards": [
          {"id": 9, "kind": "noticed", "topic": "date", "level": "screen", "news": "New", "created_at": 300},
          {"id": 8, "kind": "brief", "level": "push", "news": "Two things waited.", "brief": "b2", "created_at": 200},
          {"id": 7, "kind": "followup", "level": "brief", "news": "Deck", "brief": "b2", "created_at": 120, "item_id": 1},
          {"id": 6, "kind": "followup", "level": "brief", "news": "Gym", "brief": "b2", "created_at": 110,
           "dismissed_at": 250},
          {"id": 5, "kind": "brief", "level": "push", "news": "Old", "brief": "b1", "created_at": 100},
          {"id": 4, "kind": "followup", "level": "brief", "news": "Paid", "brief": "b1", "created_at": 50,
           "done_at": 90, "item_id": 2},
          {"id": 3, "kind": "brief", "level": "push", "news": "From an older plugin", "created_at": 40},
          {"id": 2, "kind": "noticed", "topic": "fact", "level": "screen", "news": "Gone", "dismissed_at": 60,
           "created_at": 30}
        ]}
        """)))
        let layout = PulseLayout(cards: page.cards)
        XCTAssertEqual(layout.briefs.map(\.id), [8])
        let brief = try XCTUnwrap(layout.briefs.first)
        XCTAssertEqual(brief.items.map(\.id), [6, 7], "oldest first")
        XCTAssertEqual(brief.left, 1)
        XCTAssertFalse(brief.isHandled)
        XCTAssertEqual(layout.open.map(\.id), [9, 3], "an untagged brief is a card of its own")
        XCTAssertEqual(layout.cleared.map(\.id), [2])
        XCTAssertEqual(layout.clearedBriefs.map(\.id), [5], "an older brief all handled folds into Done and cleared")
        XCTAssertEqual(layout.clearedCount, 2)
        XCTAssertEqual(page.cards.first { $0.id == 6 }?.dismissedAt, Date(timeIntervalSince1970: 250))

        // The newest brief stays at the top, folded, once everything in it is handled.
        var handled = page
        if let index = handled.cards.firstIndex(where: { $0.id == 7 }) { handled.cards[index].doneAt = Date() }
        XCTAssertEqual(PulseLayout(cards: handled.cards).briefs.map(\.isHandled), [true])
        XCTAssertFalse(layout.isCaughtUp)
        XCTAssertTrue(PulseLayout(cards: handled.cards.filter { [8, 7, 6].contains($0.id) }).isCaughtUp)
        // The card a Pulse mark opened stays where it is, though cleared.
        XCTAssertEqual(PulseLayout(cards: page.cards, keeping: [2]).open.map(\.id), [9, 3, 2])
    }

    func testFiltersNameEachHeadingWithWarningAndFailingApart() throws {
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"cards": [
          {"id": 9, "kind": "followup", "level": "screen", "news": "Record each decision", "created_at": 300, "item_id": 1},
          {"id": 8, "kind": "brief", "level": "push", "news": "Three decisions.", "brief": "b1", "created_at": 200},
          {"id": 7, "kind": "followup", "level": "brief", "news": "In the brief", "brief": "b1", "created_at": 120, "item_id": 2},
          {"id": 6, "kind": "noticed", "topic": "commitment", "level": "screen", "news": "Cache blocked", "created_at": 110,
           "look": {"shape": "status", "facts": {"label": "Cache", "state": "warn"}}},
          {"id": 5, "kind": "noticed", "topic": "fact", "level": "screen", "news": "Memory full", "created_at": 100,
           "look": {"shape": "status", "facts": {"label": "Memory", "state": "fail"}}},
          {"id": 4, "kind": "noticed", "topic": "commitment", "level": "screen", "news": "Backup fine", "created_at": 90,
           "look": {"shape": "status", "facts": {"label": "Backup", "state": "ok"}}},
          {"id": 3, "kind": "followup", "level": "screen", "news": "Renewal", "created_at": 80, "item_id": 3},
          {"id": 2, "kind": "followup", "level": "screen", "news": "Done", "created_at": 70, "item_id": 4, "done_at": 75}
        ]}
        """)))
        let filters = PulseFilter.filters(PulseLayout(cards: page.cards))
        // The brief first, as it shows; the card it brought is in its block, not counted again.
        XCTAssertEqual(filters.map(\.title), ["Morning brief", "Follow-ups", "Warning", "Failing", "Commitment"])
        XCTAssertEqual(filters.map(\.count), [1, 2, 1, 1, 1])
        XCTAssertEqual(filters.map(\.tone), [nil, nil, .warn, .fail, nil])
        XCTAssertEqual(filters.map(\.key), ["kind:brief", "kind:followup", "status:warn", "status:fail", "topic:commitment"])
        // One heading only: no filters.
        XCTAssertEqual(PulseFilter.filters(PulseLayout(cards: page.cards.filter { [9, 3].contains($0.id) })), [])
    }

    func testWideColumnsFileEachCardIntoTheShortestSoFar() {
        XCTAssertEqual(PulseColumns.pack([300, 100, 100, 100, 100], count: 2, spacing: 0), [0, 1, 1, 1, 0])
        // Alike heights alternate, the left one first on a tie.
        XCTAssertEqual(PulseColumns.pack([100, 100, 100, 100, 100], count: 3, spacing: 16), [0, 1, 2, 0, 1])
    }

    func testABriefThatBroughtNoCardsShowsAsItsSummary() throws {
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"cards": [
          {"id": 9, "kind": "brief", "level": "push", "news": "A calm day.", "brief": "b3", "created_at": 300},
          {"id": 8, "kind": "noticed", "topic": "date", "level": "screen", "news": "New", "created_at": 250},
          {"id": 5, "kind": "brief", "level": "push", "news": "Yesterday", "brief": "b2", "created_at": 200}
        ]}
        """)))
        let layout = PulseLayout(cards: page.cards)
        XCTAssertEqual(layout.briefs.map(\.id), [9], "the newest brief stays at the top")
        XCTAssertEqual(layout.briefs.first?.isSummary, true)
        XCTAssertEqual(layout.open.map(\.id), [8])
        XCTAssertEqual(layout.clearedBriefs.map(\.id), [5], "older ones fold into Done and cleared")
        XCTAssertEqual(layout.clearedCount, 1)
        // The one a Pulse mark opened stays where it is.
        XCTAssertEqual(PulseLayout(cards: page.cards, keeping: [5]).briefs.map(\.id), [9, 5])
        let alone = PulseLayout(cards: page.cards.filter { $0.kind == "brief" })
        XCTAssertTrue(alone.open.isEmpty)
        XCTAssertFalse(alone.isCaughtUp, "the summary lists what's still open")
    }

    /// Each morning's brief replaces the one before (Eric's report: new
    /// briefs stacked on the old ones). An older brief goes to Done with
    /// what it brought that's handled; its cards still open stay on the
    /// screen as cards of their own. One a Pulse mark opened, at it or at
    /// one of its cards, stays whole.
    func testANewBriefReplacesTheOneBefore() throws {
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"cards": [
          {"id": 9, "kind": "brief", "level": "push", "news": "Today.", "brief": "b3", "created_at": 300},
          {"id": 8, "kind": "brief", "level": "push", "news": "Yesterday.", "brief": "b2", "created_at": 200},
          {"id": 7, "kind": "followup", "level": "brief", "news": "Deck", "brief": "b2", "created_at": 120, "item_id": 1},
          {"id": 6, "kind": "followup", "level": "brief", "news": "Gym", "brief": "b2", "created_at": 110,
           "done_at": 250},
          {"id": 5, "kind": "brief", "level": "push", "news": "Two days ago.", "brief": "b1", "created_at": 100},
          {"id": 4, "kind": "deadline", "level": "brief", "news": "Trial ends", "brief": "b1", "created_at": 90}
        ]}
        """)))
        let layout = PulseLayout(cards: page.cards)
        XCTAssertEqual(layout.briefs.map(\.id), [9], "one brief at the top, the newest")
        XCTAssertEqual(layout.open.map(\.id), [7, 4], "what older briefs brought that's open stays")
        XCTAssertEqual(layout.clearedBriefs.map(\.id), [8, 5])
        XCTAssertEqual(layout.clearedBriefs.first?.items.map(\.id), [6], "with what it brought that's handled")
        XCTAssertEqual(layout.clearedBriefs.last?.isSummary, true)
        XCTAssertEqual(layout.clearedCount, 2)
        XCTAssertFalse(layout.isCaughtUp)
        XCTAssertNil(layout.brief(bringing: 7), "a card of its own now")
        XCTAssertEqual(layout.brief(bringing: 6)?.id, 8)

        // An older brief a Pulse mark opened shows whole, whether the mark points at the brief
        // or (as the screen keeps it) at one of its cards, open or done.
        for focused in [8, 7, 6] {
            let marked = PulseLayout(cards: page.cards, keeping: [focused])
            XCTAssertEqual(marked.briefs.map(\.id), [9, 8], "kept at \(focused)")
            XCTAssertEqual(marked.briefs.last?.items.map(\.id), [6, 7])
            XCTAssertEqual(marked.open.map(\.id), [4])
            XCTAssertEqual(marked.clearedBriefs.map(\.id), [5])
        }
    }

    /// A brief folds to one row once the user folds it, a summary alone and
    /// one with cards left too, and stays folded until it's opened again;
    /// one all handled folds by itself unless opened on this visit. A Pulse
    /// mark pointing into it opens it, and so does a card in it that comes
    /// back open after the fold, from Not now or with Undo, whether or not
    /// it was open at the fold.
    func testABriefFoldsOnceTheUserFoldsItOrOnceItIsAllHandled() throws {
        let calm = try XCTUnwrap(PulseFeedPage(json: json("""
        {"cards": [{"id": 9, "kind": "brief", "level": "push", "news": "A calm day.", "brief": "b3", "created_at": 300}]}
        """)))
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"cards": [
          {"id": 8, "kind": "brief", "level": "push", "news": "Two things waited.", "brief": "b2", "created_at": 200},
          {"id": 7, "kind": "followup", "level": "brief", "news": "Deck", "brief": "b2", "created_at": 120, "item_id": 1},
          {"id": 6, "kind": "followup", "level": "brief", "news": "Gym", "brief": "b2", "created_at": 110,
           "done_at": 250}
        ]}
        """)))
        let layout = PulseLayout(cards: page.cards)
        let summary = try XCTUnwrap(PulseLayout(cards: calm.cards).briefs.first { $0.id == 9 })
        let open = try XCTUnwrap(layout.briefs.first { $0.id == 8 })
        XCTAssertEqual(layout.brief(bringing: 7)?.id, 8)
        XCTAssertEqual(layout.brief(bringing: 6)?.id, 8, "done, still the brief's")
        XCTAssertNil(layout.brief(bringing: 8), "a brief brings its cards, not itself")
        XCTAssertEqual(open.openCards, [7: 120], "Gym is done")
        XCTAssertEqual(summary.openCards, [:])
        XCTAssertFalse(summary.isFolded(folded: nil, opened: false, focused: nil), "open until it's folded")
        XCTAssertTrue(summary.isFolded(folded: summary.openCards, opened: false, focused: nil))
        XCTAssertFalse(open.isFolded(folded: nil, opened: false, focused: nil), "a card in it is left")
        XCTAssertTrue(open.isFolded(folded: open.openCards, opened: false, focused: nil))
        XCTAssertFalse(open.isFolded(folded: open.openCards, opened: false, focused: 7),
                       "a Pulse mark pointed at one of its cards")
        XCTAssertFalse(summary.isFolded(folded: summary.openCards, opened: false, focused: 9),
                       "or at the brief itself")

        // Deck, open at the fold, put off with Not now from a Pulse mark: it comes back as new
        // (the host gives it a new created_at), so the brief opens to show it.
        let back = try XCTUnwrap(PulseFeedPage(json: json("""
        {"cards": [
          {"id": 8, "kind": "brief", "level": "push", "news": "Two things waited.", "brief": "b2", "created_at": 200},
          {"id": 7, "kind": "followup", "level": "brief", "news": "Deck", "brief": "b2", "created_at": 400, "item_id": 1},
          {"id": 6, "kind": "followup", "level": "brief", "news": "Gym", "brief": "b2", "created_at": 110,
           "done_at": 250}
        ]}
        """)))
        let returned = try XCTUnwrap(PulseLayout(cards: back.cards).briefs.first { $0.id == 8 })
        XCTAssertFalse(returned.isFolded(folded: open.openCards, opened: false, focused: nil))
        XCTAssertTrue(returned.isFolded(folded: returned.openCards, opened: false, focused: nil), "folded again")

        // Gym put back with Undo after the fold: as it came, but open again, so the brief opens too.
        var undone = page
        if let index = undone.cards.firstIndex(where: { $0.id == 6 }) { undone.cards[index].doneAt = nil }
        let putBack = try XCTUnwrap(PulseLayout(cards: undone.cards).briefs.first { $0.id == 8 })
        XCTAssertFalse(putBack.isFolded(folded: open.openCards, opened: false, focused: nil))

        var handled = page
        if let index = handled.cards.firstIndex(where: { $0.id == 7 }) { handled.cards[index].doneAt = Date() }
        let done = try XCTUnwrap(PulseLayout(cards: handled.cards).briefs.first { $0.id == 8 })
        XCTAssertTrue(done.isFolded(folded: open.openCards, opened: false, focused: nil), "Deck done after the fold")
        // Deck put back with Undo then drops out of the fold (AppState.unfoldPulseCard): open again, it opens the brief.
        XCTAssertFalse(open.isFolded(folded: [:], opened: false, focused: nil))
        XCTAssertEqual(PulseLayout(cards: handled.cards).brief(bringing: 7)?.id, 8, "all handled, still the brief's")
        XCTAssertTrue(done.isFolded(folded: nil, opened: false, focused: nil), "all handled")
        XCTAssertFalse(done.isFolded(folded: nil, opened: true, focused: nil), "opened again on this visit")
    }

    /// A folded brief stays folded across a relaunch, on its own dashboard
    /// only. Opening it forgets the fold, a card in it put back open drops
    /// out of it, only the newest folds are kept besides the one just made,
    /// and a removed dashboard's go with it.
    func testFoldedBriefsAreKeptPerDashboardAcrossLaunches() throws {
        // Removal saves the list first (issue 4710): the unsigned test host can't write the system Keychain.
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        addTeardownBlock { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }
        let suite = "PulseFeedTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let active = SavedDashboard(id: UUID(), label: "Home", normalizedURL: "http://127.0.0.1:1")
        let other = SavedDashboard(id: UUID(), label: "Office", normalizedURL: "http://127.0.0.1:2")
        func launch(_ dashboard: SavedDashboard) -> AppState {
            AppState(defaults: defaults, loadSavedConnection: false,
                     dashboardRegistry: SavedDashboardRegistry(activeDashboardID: dashboard.id,
                                                               dashboards: [active, other]),
                     clearSessionPresentationCache: {})
        }
        let morning: [Int: Double] = [5: 1_800_000_000]
        launch(other).foldPulseBrief(3, open: morning)
        let appState = launch(active)
        appState.foldPulseBrief(8, open: morning)
        XCTAssertEqual(launch(active).pulseBriefFold(8), morning, "kept across a relaunch")
        XCTAssertNil(launch(other).pulseBriefFold(8), "another dashboard's card 8 is another brief")
        appState.foldPulseBrief(9, open: [:])
        XCTAssertEqual(launch(active).pulseBriefFold(9), [:], "folded with nothing open")
        appState.foldPulseBrief(8, open: nil)
        XCTAssertNil(launch(active).pulseBriefFold(8), "opened again")

        // Deck, open when the brief was folded, done from a push and put back with Undo: the brief opens to show it.
        appState.foldPulseBrief(4, open: [5: 1_800_000_000, 6: 1_800_000_060])
        appState.unfoldPulseCard(5, in: 4)
        XCTAssertEqual(launch(active).pulseBriefFold(4), [6: 1_800_000_060])
        appState.unfoldPulseCard(5, in: 4)
        XCTAssertEqual(appState.pulseBriefFold(4), [6: 1_800_000_060], "already out of the fold")
        appState.unfoldPulseCard(5, in: 8)
        XCTAssertNil(appState.pulseBriefFold(8), "a brief not folded stays open")

        let kept = AppState.pulseFoldedBriefsKept
        for brief in 1...(kept + 5) { appState.foldPulseBrief(brief, open: morning) }
        XCTAssertNil(appState.pulseBriefFold(5), "only the newest are kept")
        XCTAssertEqual(appState.pulseBriefFold(kept + 5), morning)
        // An older brief folded now stays folded; the oldest other fold goes.
        appState.foldPulseBrief(2, open: morning)
        XCTAssertEqual(appState.pulseBriefFold(2), morning)
        XCTAssertNil(appState.pulseBriefFold(6))
        XCTAssertEqual(appState.pulseBriefFold(7), morning)
        XCTAssertEqual(launch(other).pulseBriefFold(3), morning)

        appState.removeDashboard(other.id)
        let stored = defaults.dictionary(forKey: AppState.pulseFoldedBriefsKey) as? [String: [String: [String: Double]]]
        XCTAssertEqual(stored?.keys.sorted(), [active.id.uuidString])
    }

    func testFeedSaysWhenPulseIsQuiet() throws {
        let quiet = try XCTUnwrap(PulseFeedPage(json: json("""
        {"cards": [], "quiet_now": "day", "quiet_ends_at": 1800000000}
        """)))
        XCTAssertEqual(quiet.quietNow, .day)
        XCTAssertEqual(quiet.quietEndsAt, Date(timeIntervalSince1970: 1_800_000_000))
        // Not quiet, a plugin from before quiet times, or a reason this build doesn't know.
        for body in [#"{"cards": [], "quiet_now": "", "quiet_ends_at": null}"#, #"{"cards": []}"#,
                     #"{"cards": [], "quiet_now": "later", "quiet_ends_at": 5}"#] {
            let page = try XCTUnwrap(PulseFeedPage(json: json(body)))
            XCTAssertNil(page.quietNow)
            XCTAssertNil(page.quietEndsAt)
        }
        XCTAssertEqual(PulseClient.quietCapability, "pulse_quiet")
    }

    /// Eric, 2026-12-17: a calendar entry's card says what to know before
    /// it, each line naming where it came from (plugin `pulse-prep`).
    func testAPrepDecodesItsSourcedLinesAndDrawsPlainWithoutThem() throws {
        func look(_ text: String) throws -> PulseLook {
            try XCTUnwrap(PulseLook(json: try JSONSerialization.jsonObject(with: Data(text.utf8))))
        }
        let prep = try look("""
        {"shape": "prep", "line": "Get ready for the lease renewal at 14:00", "facts": {"event": "Lease renewal", "at": "2026-10-14T14:00",
         "lines": [{"text": "Dana still owes you the quote.", "from": "memory", "item_id": 41, "title": "Dana owes a quote"},
                   {"text": "You want a two-year term.", "from": "chat", "chat_id": "s1", "title": "Lease"},
                   {"text": "", "from": "chat"}, {"text": "From nowhere.", "from": "web"}]},
         "actions": [{"label": "Get ready", "does": "ask", "say": "Help me get ready."}]}
        """)
        guard case let .prep(lines) = prep.body else { return XCTFail("not prep") }
        XCTAssertEqual(lines.map(\.text), ["Dana still owes you the quote.", "You want a two-year term."])
        XCTAssertEqual(lines.map(\.source), [.memory, .chat])
        XCTAssertEqual(lines.map(\.title), ["Dana owes a quote", "Lease"])
        XCTAssertEqual(prep.ask?.value, "Help me get ready.")
        XCTAssertEqual(PulseLookStyle(prep.body).place, .under)
        XCTAssertEqual(try look(#"{"shape": "prep", "facts": {"lines": []}}"#).body, .plain)
        XCTAssertEqual(PulseCardKind.topic("prep"), AppLocalization.string("Getting ready"))
        // The widget heads it the same way.
        XCTAssertEqual(PulseWidgetFeed.headingKey(kind: "noticed", topic: "prep"), "Getting ready")
    }

    func testFeedSaysWhatPulseLostSightOf() throws {
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"cards": [], "lost_access": [{"source": "phone", "device": "Ul'dah", "since": 1791954300, "what": ["calendar"]},
                                      {"source": "location", "device": "", "since": 1791954300},
                                      {"source": "inbox", "since": 1791954300}, {"source": "phone"}]}
        """)))
        XCTAssertEqual(page.lostAccess.map(\.source), [.phone, .location])
        XCTAssertEqual(page.lostAccess.map(\.device), ["Ul'dah", ""])
        XCTAssertEqual(page.lostAccess[0].since, Date(timeIntervalSince1970: 1791954300))
        XCTAssertTrue(page.lostAccess[0].line.contains("Ul'dah"))
        XCTAssertTrue(page.lostAccess[1].line.contains(AppLocalization.string("your phone", table: .pulse)))
        XCTAssertEqual(try XCTUnwrap(PulseFeedPage(json: json(#"{"cards": []}"#))).lostAccess, [])
    }

    func testFeedSaysWhenPulsesTurnsKeepFailing() throws {
        let failing = try XCTUnwrap(PulseFeedPage(json: json("""
        {"cards": [], "trouble": "Pulse's last 46 turns didn't get through, since Sun 29 Nov 20:23. "}
        """)))
        XCTAssertEqual(failing.trouble, "Pulse's last 46 turns didn't get through, since Sun 29 Nov 20:23.")
        // Getting through, or a plugin from before 0.225.0.
        for body in [#"{"cards": [], "trouble": ""}"#, #"{"cards": [], "trouble": "  "}"#, #"{"cards": []}"#] {
            XCTAssertNil(try XCTUnwrap(PulseFeedPage(json: json(body))).trouble)
        }
    }

    func testWrongTimeIsOfferedOnceThePluginPicksTheTimeAndPutsTheCardAway() async throws {
        let state = try appState()
        state.setNotifierPluginStateForTesting(.reported(version: "0.84.0", capabilities: [
            PulseClient.feedCapability, PulseClient.learnsCapability
        ]))
        XCTAssertEqual(state.pulseDownReasons, [.notRelevant, .alreadyKnew, .tooLate, .tooOften])
        state.setNotifierPluginStateForTesting(.reported(version: "0.86.0", capabilities: [
            PulseClient.feedCapability, PulseClient.learnsCapability, PulseClient.hoursCapability
        ]))
        XCTAssertEqual(state.pulseDownReasons, PulseDownReason.allCases)
        XCTAssertEqual(PulseDownReason.wrongTime.rawValue, "wrong_time")
        XCTAssertEqual(PulseDownReason.wrongTime.title, AppLocalization.string("Wrong time", table: .pulse))
        XCTAssertEqual(PulseClient.hoursCapability, "pulse_hours")

        // The plugin answers with when the card comes back, and what it learned.
        var calls: [(path: String, body: [String: Any]?)] = []
        let client = PulseClient { path, _, body in
            calls.append((path, body))
            return ["ok": true, "rest_until": 1_800_000_000, "learned": [
                ["id": 4, "kind": "followup", "what": "part", "value": "evening", "cause": "wrong time"] as [String: Any]
            ]]
        }
        let rated = try await client.rate(card: 9, up: false, reason: .wrongTime)
        XCTAssertEqual(calls.first?.path, "\(PulseClient.path)/rate")
        XCTAssertEqual(calls.first?.body?["reason"] as? String, "wrong_time")
        XCTAssertEqual(rated.restUntil, Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(rated.lessons.map(\.id), [4])
        // Any other rating, or a plugin from before, leaves the card where it is.
        let older = PulseClient { _, _, _ in ["ok": true, "learned": [Any]()] }
        let plain = try await older.rate(card: 9, up: false, reason: .tooOften)
        XCTAssertEqual(plain, PulseRated(lessons: [], restUntil: nil))
    }

    func testWrongTimeTeachesNoNotificationsInAPartOfTheDay() throws {
        let learned = try XCTUnwrap(PulseLearned(json: json("""
        {"levels": {}, "lessons": [
          {"id": 1, "kind": "followup", "what": "part", "value": "morning", "cause": "wrong time"},
          {"id": 2, "kind": "followup", "what": "part", "value": "midday", "cause": "wrong time"},
          {"id": 3, "kind": "date", "what": "part", "value": "evening", "cause": "wrong time"},
          {"id": 4, "kind": "followup", "what": "part", "value": "night", "cause": "wrong time"},
          {"id": 5, "kind": "followup", "what": "part", "value": "teatime", "cause": "wrong time"}]}
        """)))
        let followups = PulseCardKind.title("followup")
        XCTAssertEqual(learned.lessons.map(\.text), [
            AppLocalization.string("\(followups): No notifications in the morning", table: .pulse),
            AppLocalization.string("\(followups): No notifications in the middle of the day", table: .pulse),
            AppLocalization.string("\(PulseCardKind.topic("date")): No notifications in the evening", table: .pulse),
            AppLocalization.string("\(followups): No notifications at night", table: .pulse),
            AppLocalization.string("\(followups): No notifications at that time of day", table: .pulse)
        ])
        XCTAssertEqual(learned.lessons.first?.causeText, AppLocalization.string("You said wrong time", table: .pulse))
    }

    func testNotNowsLaterTodayEndsWhenTheNightStarts() throws {
        let page = try XCTUnwrap(PulseFeedPage(json: json(#"{"cards": [], "night": ["22:00", "07:00"]}"#)))
        XCTAssertEqual(page.night, PulseNight(start: 22 * 60, end: 7 * 60))
        for body in [#"{"cards": [], "night": []}"#, #"{"cards": []}"#] {
            XCTAssertNil(try XCTUnwrap(PulseFeedPage(json: json(body))).night)  // no night, or a plugin from before
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let midnight = Date(timeIntervalSince1970: 1_799_971_200)  // 2027-01-15 00:00 UTC
        let choices = { (hour: Int, minute: Int, night: PulseNight?) in
            PulseRest.choices(now: midnight.addingTimeInterval(Double(hour * 3600 + minute * 60)), night: night,
                              calendar: calendar)
        }
        let tomorrow: [PulseRest] = [.tomorrow, .nextWeek]
        let night = PulseNight(start: 22 * 60, end: 7 * 60)
        // The plugin gives three hours, by the night's start, and never under half an hour.
        XCTAssertEqual(choices(21, 29, night), PulseRest.timedRests)
        XCTAssertEqual(choices(21, 30, night), tomorrow)
        // At night it's the morning brief's time: tomorrow's before midnight, today's after.
        XCTAssertEqual(choices(23, 0, night), tomorrow)
        XCTAssertEqual(choices(2, 0, night), PulseRest.timedRests)
        // A night that starts after 23:00, or after midnight, leaves 23:00 the end of today.
        XCTAssertEqual(choices(22, 29, PulseNight(start: 23 * 60 + 30, end: 6 * 60)), PulseRest.timedRests)
        XCTAssertEqual(choices(22, 30, PulseNight(start: 23 * 60 + 30, end: 6 * 60)), tomorrow)
        let late = PulseNight(start: 60, end: 8 * 60)
        XCTAssertEqual(choices(22, 30, late), tomorrow)
        XCTAssertEqual(choices(0, 29, late), PulseRest.timedRests)
        XCTAssertEqual(choices(0, 30, late), tomorrow)
        XCTAssertEqual(choices(3, 0, late), PulseRest.timedRests)
        // No night: by 23:00, as before.
        XCTAssertEqual(choices(22, 29, nil), PulseRest.timedRests)
        XCTAssertEqual(choices(22, 30, nil), tomorrow)
        // With the brief's time, at night it's ten minutes before that brief, half an hour away or more:
        // a night past the 07:00 brief has no later today left after it.
        let page07 = try XCTUnwrap(PulseFeedPage(json: json(#"{"cards": [], "brief_time": "07:00"}"#)))
        XCTAssertEqual(page07.briefTime, 7 * 60)
        XCTAssertNil(try XCTUnwrap(PulseFeedPage(json: json(#"{"cards": []}"#))).briefTime)
        let briefed = { (hour: Int, minute: Int, night: PulseNight, brief: Int) in
            PulseRest.choices(now: midnight.addingTimeInterval(Double(hour * 3600 + minute * 60)), night: night,
                              brief: brief, calendar: calendar)
        }
        let longer = PulseNight(start: 23 * 60, end: 8 * 60)
        XCTAssertEqual(briefed(3, 0, longer, 7 * 60), PulseRest.timedRests)
        XCTAssertEqual(briefed(6, 20, longer, 7 * 60), PulseRest.timedRests)
        XCTAssertEqual(briefed(6, 21, longer, 7 * 60), tomorrow)
        XCTAssertEqual(briefed(7, 30, longer, 7 * 60), tomorrow)
        XCTAssertEqual(briefed(23, 30, longer, 7 * 60), tomorrow)
        // A night over noon, and a brief after it: today's brief is still to come.
        XCTAssertEqual(briefed(12, 30, PulseNight(start: 22 * 60, end: 13 * 60), 14 * 60), PulseRest.timedRests)
        // A brief just after midnight: before it, later today would be tomorrow's brief, as Tomorrow is.
        XCTAssertEqual(briefed(22, 30, night, 5), tomorrow)
        // Without the brief's time it's the brief's own 07:00, not the morning's end: a night in the
        // morning, or over noon, has no later today left once 07:00 has gone.
        XCTAssertEqual(choices(6, 20, night), PulseRest.timedRests)
        XCTAssertEqual(choices(6, 21, night), tomorrow)
        XCTAssertEqual(choices(10, 30, PulseNight(start: 10 * 60, end: 11 * 60)), tomorrow)
        XCTAssertEqual(choices(12, 30, PulseNight(start: 22 * 60, end: 13 * 60)), tomorrow)
    }

    func testACardIsAwayForWrongTimeOnlyWhileTheRatingPutItAway() throws {
        let card = { (dismissed: Int?, reason: String) throws -> PulseCard in
            let away = dismissed.map { String($0) } ?? "null"
            return try XCTUnwrap(PulseCard(json: self.json("""
            {"id": 3, "kind": "followup", "level": "push", "rating": "down", "reason": "\(reason)",
             "rated_at": 1800000000, "dismissed_at": \(away)}
            """)))
        }
        XCTAssertEqual(try card(1_800_000_000, "wrong_time").ratedAt, Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertTrue(try card(1_800_000_000, "wrong_time").isAwayForWrongTime)
        // Put back and swiped away later, it's Not now's; and a card back from its rest isn't away.
        XCTAssertFalse(try card(1_800_003_600, "wrong_time").isAwayForWrongTime)
        XCTAssertFalse(try card(nil, "wrong_time").isAwayForWrongTime)
        XCTAssertFalse(try card(1_800_000_000, "too_often").isAwayForWrongTime)
    }

    func testNotNowPostsTheCardToThePlugin() async throws {
        var calls: [(path: String, body: [String: Any]?)] = []
        let client = PulseClient { path, _, body in
            calls.append((path, body))
            return ["ok": true, "changed": true]
        }
        let answer = try await client.dismiss(card: 4, dismissed: true)
        XCTAssertTrue(answer.changed)
        XCTAssertNil(answer.restUntil)
        XCTAssertEqual(calls.first?.path, "\(PulseClient.path)/dismiss")
        XCTAssertEqual(calls.first?.body?["card"] as? Int, 4)
        XCTAssertEqual(calls.first?.body?["dismissed"] as? Bool, true)
        XCTAssertNil(calls.first?.body?["until"])
    }

    func testNotNowUntilATimeSendsTheChoiceAndReadsWhenItComesBack() async throws {
        var calls: [(path: String, body: [String: Any]?)] = []
        let client = PulseClient { path, _, body in
            calls.append((path, body))
            return ["ok": true, "changed": true, "rest_until": 1_800_000_000]
        }
        let answer = try await client.dismiss(card: 4, dismissed: true, until: .tomorrow)
        XCTAssertEqual(answer, PulseDismissal(changed: true, restUntil: Date(timeIntervalSince1970: 1_800_000_000)))
        XCTAssertEqual(calls.first?.body?["until"] as? String, "tomorrow")
        // A card put off carries when it comes back; one swiped away for good doesn't.
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"cards": [
          {"id": 1, "kind": "noticed", "topic": "date", "level": "screen", "news": "Dentist", "created_at": 30,
           "dismissed_at": 60, "rest_until": 90},
          {"id": 2, "kind": "noticed", "topic": "fact", "level": "screen", "news": "Gone", "dismissed_at": 60,
           "created_at": 30}
        ]}
        """)))
        XCTAssertEqual(page.cards.map(\.restUntil), [Date(timeIntervalSince1970: 90), nil])
        XCTAssertTrue(page.cards.allSatisfy(\.isCleared))
    }

    func testACardPulseMarksDoneWhileItRestsShowsAsDone() throws {
        // Marked done while it's put off, it won't come back at its time: its cleared row says
        // Done, not when it comes back, and Undo there leaves it put off.
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"cards": [
          {"id": 1, "kind": "followup", "level": "screen", "news": "Call the bank", "item_id": 7, "created_at": 30,
           "dismissed_at": 60, "rest_until": 90, "done_at": 70, "done_by": "pulse"},
          {"id": 2, "kind": "followup", "level": "screen", "news": "Book the car", "item_id": 8, "created_at": 30,
           "dismissed_at": 60, "rest_until": 90},
          {"id": 3, "kind": "followup", "level": "screen", "news": "Pay the rent", "item_id": 9, "created_at": 30,
           "done_at": 70, "done_by": "user"},
          {"id": 4, "kind": "noticed", "topic": "date", "level": "screen", "news": "Concert", "created_at": 30,
           "done_at": 70, "done_by": "pulse"}
        ]}
        """)))
        let cards = page.cards
        XCTAssertEqual(cards.map(\.isResting), [false, true, false, false])
        XCTAssertTrue(cards.allSatisfy(\.isCleared))
        // In whatever language the test host's app is in.
        XCTAssertEqual(cards.map(\.clearedTitle), [
            AppLocalization.string("Done, seen in the chat", table: .pulse),
            AppLocalization.string("Not now") + " · " + PulseRest.backText(Date(timeIntervalSince1970: 90)),
            AppLocalization.string("Done"),
            AppLocalization.string("Done, seen in the chat", table: .pulse),
        ])
        // Undo on the done ones (the one only put off has Put back): the one put off stays put
        // off, a remembered thing is checked on again, and a found item is back on the list.
        XCTAssertEqual(cards.filter { $0.doneAt != nil }.map(\.undoDoneHint), [
            AppLocalization.string("Keeps the card put away", table: .pulse),
            AppLocalization.string("Pulse checks on it again", table: .pulse),
            AppLocalization.string("Puts the card back on the list", table: .pulse),
        ])
    }

    func testACardPulsePutAwayFollowingTheCalendarSaysWhyNotDone() throws {
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"cards": [
          {"id": 1, "kind": "followup", "level": "push", "news": "Dermatologist", "done_at": 50, "done_by": "moved"},
          {"id": 2, "kind": "noticed", "level": "screen", "news": "Lunch", "done_at": 50, "done_by": "calendar"},
          {"id": 3, "kind": "followup", "level": "push", "news": "Deck", "done_at": 50, "done_by": "user"},
          {"id": 4, "kind": "followup", "level": "push", "news": "Gym", "dismissed_at": 40, "rest_until": 90,
           "done_by": "moved"}
        ]}
        """)))
        let cards = page.cards
        XCTAssertEqual(cards.map(\.isPutAwayByCalendar), [true, true, false, false], "a resting card rests, whatever its mark")
        XCTAssertEqual(Array(cards.map(\.clearedTitle).prefix(3)), [
            AppLocalization.string("The day changed", table: .pulse),
            AppLocalization.string("No longer on the calendar", table: .pulse),
            AppLocalization.string("Done"),
        ])
    }

    func testTheClearedRowSaysWhenAPutOffCardComesBack() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let noon = Date(timeIntervalSince1970: 1_800_014_400)  // 2027-01-15 12:00 UTC
        let back = { (hours: Double) in
            PulseRest.backText(noon.addingTimeInterval(hours * 3600), now: noon, calendar: calendar)
        }
        // In whatever language the test host's app is in.
        XCTAssertEqual(back(3), AppLocalization.string("Back later today", table: .pulse))
        XCTAssertEqual(back(-1), AppLocalization.string("Back later today", table: .pulse))  // its time came; the plugin brings it back on its next pass
        XCTAssertEqual(back(19), AppLocalization.string("Back tomorrow", table: .pulse))
        let weekday = back(3 * 24)
        XCTAssertFalse(weekday.contains("%@"))
        XCTAssertFalse([back(3), back(19), back(7 * 24)].contains(weekday))
        XCTAssertEqual(back(7 * 24), AppLocalization.string("Back next week", table: .pulse))
        // The Undo bar says the time the plugin set, not the one asked for:
        // later today asked for at 22:40 comes back tomorrow.
        let returning = { (hours: Double) in
            PulseRest.returning(noon.addingTimeInterval(hours * 3600), now: noon, calendar: calendar)
        }
        XCTAssertEqual([returning(3), returning(19), returning(7 * 24 - 1)], [.laterToday, .tomorrow, .nextWeek])
        // Later today isn't offered once the plugin would make it tomorrow.
        XCTAssertEqual(PulseRest.choices(now: noon, calendar: calendar), PulseRest.timedRests)
        XCTAssertEqual(PulseRest.choices(now: noon.addingTimeInterval(10.5 * 3600), calendar: calendar), [.tomorrow, .nextWeek])
        XCTAssertEqual(PulseRest.choices(now: noon.addingTimeInterval(10.4 * 3600), calendar: calendar), PulseRest.timedRests)
    }

    func testWhatPulseLeftOutSaysWhyEachStayedOut() throws {
        let entries = try XCTUnwrap(json("""
        {"left_out": [
          {"id": 1, "kind": "watch", "text": "The gym at 7", "decision": "quieted", "skip": "", "profile": "",
           "chat_id": "c1", "chat_title": "Deploy", "created_at": 1761033600, "card_id": null,
           "learned": {"scope": "place", "value": "chat::c1", "effect": -0.8, "useful": 0, "votes": 3}},
          {"id": 2, "kind": "date", "text": "Dinner", "decision": "muted"},
          {"id": 3, "kind": "date", "text": "Flight", "decision": "off"},
          {"id": 4, "kind": "fact", "text": "Ana's birthday", "decision": "over_limit", "card_id": 40},
          {"id": 5, "text": "Book the dentist", "decision": "not_picked"},
          {"id": 6, "text": "Water the plants", "decision": "unanswered"},
          {"id": 7, "text": "Call Sam", "decision": "resting", "skip": "rated"},
          {"id": 8, "text": "Pay the rent", "decision": "resting", "skip": "put away"},
          {"id": 9, "text": "Renew the passport", "decision": "skipped", "skip": "done"},
          {"id": 10, "text": "Standup at 9", "decision": "skipped", "skip": "covered"},
          {"id": 11, "text": "The release", "decision": "skipped", "skip": "raised"},
          {"id": 12, "text": "The weather", "decision": "skipped", "skip": "rated"},
          {"id": 13, "text": "A typo", "decision": "skipped", "skip": "minor"},
          {"id": 14, "text": "Something else", "decision": "skipped", "skip": "other"},
          {"id": 16, "text": "The deploy", "decision": "skipped", "skip": "underway"},
          {"id": 15, "text": "", "decision": "not_picked"},
          {"text": "No id", "decision": "not_picked"}]}
        """)["left_out"] as? [Any])

        let found = entries.compactMap(PulseLeftOut.init(json:))
        XCTAssertEqual(found.map(\.id), Array(1...14) + [16])
        // What the user taught or set kept these out, so they're listed first.
        XCTAssertEqual(found.filter(\.isKeptOut).map(\.id), [1, 2, 3])
        XCTAssertEqual(found.map(\.reason), [
            AppLocalization.string("What you did with cards like this kept it out", table: .pulse),
            AppLocalization.string("You said things from this chat aren't relevant", table: .pulse),
            AppLocalization.string("You turned this kind off", table: .pulse),
            AppLocalization.string("Picked, but the report was full", table: .pulse),
            AppLocalization.string("Not picked for the report", table: .pulse),
            AppLocalization.string("The report passed over it", table: .pulse),
            AppLocalization.string("Resting after your thumbs down", table: .pulse),
            AppLocalization.string("Resting after you said Not now", table: .pulse),
            AppLocalization.string("Already done", table: .pulse),
            AppLocalization.string("Your calendar, reminders or a scheduled job covers it", table: .pulse),
            AppLocalization.string("Brought up lately, and nothing changed since", table: .pulse),
            AppLocalization.string("You said before that it wasn't useful", table: .pulse),
            AppLocalization.string("Too minor to bring up", table: .pulse),
            AppLocalization.string("Pulse chose to leave it out", table: .pulse),
            AppLocalization.string("You or Hermes are already on it", table: .pulse)
        ])
        let gym = found[0]
        XCTAssertEqual(gym.kind, "watch")
        XCTAssertEqual(gym.chatTitle, "Deploy")
        XCTAssertEqual(gym.createdAt, Date(timeIntervalSince1970: 1761033600))
        XCTAssertEqual(gym.learned?.subject, AppLocalization.string("Things from “\("Deploy")”", table: .pulse))
        XCTAssertNil(gym.cardID)
        // One already brought up says which card it became.
        XCTAssertEqual(found[3].cardID, 40)
        XCTAssertNil(found[1].learned)
        // Before 0.88.0 only reports left things out.
        XCTAssertFalse(found.contains(where: \.isLookAhead))
    }

    func testWhatTheLookAheadLeftOutSaysSo() throws {
        let entries = try XCTUnwrap(json("""
        {"left_out": [
          {"id": 1, "kind": "date", "text": "Sam's birthday", "decision": "over_limit", "from": "look_ahead"},
          {"id": 2, "text": "Pack for Kyoto", "decision": "not_picked", "from": "look_ahead"},
          {"id": 3, "text": "The party", "decision": "unanswered", "from": "look_ahead"},
          {"id": 4, "text": "A gift for Sam", "decision": "skipped", "skip": "done", "from": "look_ahead"},
          {"id": 5, "text": "Book the dentist", "decision": "not_picked", "from": "report"},
          {"id": 6, "text": "Water the plants", "decision": "unanswered", "from": "report"}]}
        """)["left_out"] as? [Any])

        let found = entries.compactMap(PulseLeftOut.init(json:))
        XCTAssertEqual(found.filter(\.isLookAhead).map(\.id), [1, 2, 3, 4])
        XCTAssertEqual(found.map(\.from), ["look_ahead", "look_ahead", "look_ahead", "look_ahead", "report", "report"])
        XCTAssertEqual(found.map(\.reason), [
            AppLocalization.string("Picked, but the look ahead was full", table: .pulse),
            AppLocalization.string("Not picked in the look ahead", table: .pulse),
            AppLocalization.string("The look ahead passed over it", table: .pulse),
            AppLocalization.string("Already done", table: .pulse),
            AppLocalization.string("Not picked for the report", table: .pulse),
            AppLocalization.string("The report passed over it", table: .pulse)
        ])
        XCTAssertEqual(PulseClient.datesCapability, "pulse_dates")
    }

    func testPeopleSettingsSayPulseBringsUpBirthdaysWithAPluginThatDoes() throws {
        let state = try appState()
        state.setNotifierPluginStateForTesting(.reported(version: "0.87.1", capabilities: [
            PulseClient.capability, PulseClient.feedCapability
        ]))
        XCTAssertFalse(state.pulseBringsUpBirthdays)
        state.setNotifierPluginStateForTesting(.reported(version: "0.88.0", capabilities: [
            PulseClient.capability, PulseClient.feedCapability, PulseClient.datesCapability
        ]))
        XCTAssertTrue(state.pulseBringsUpBirthdays)
        // Without Pulse on the host, nothing to say.
        state.setNotifierPluginStateForTesting(.reported(version: "0.88.0", capabilities: [PulseClient.datesCapability]))
        XCTAssertFalse(state.pulseBringsUpBirthdays)
    }

    func testADeadlineFromTheShortcutsInboxIsItsOwnCardAndDoItStartsAChat() async throws {
        let state = try appState()
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"home_chat_id": "pulse_chat", "cards": [
          {"id": 3, "kind": "noticed", "topic": "deadline", "item_id": 12, "level": "brief",
           "news": "Netflix free trial ends tomorrow, Wednesday 21 October.", "title": "Netflix free trial ends",
           "quote": "Your free trial ends on 21 October", "chat_id": ""}
        ]}
        """)))
        state.setNotifierPluginStateForTesting(.reported(version: "0.90.0", capabilities: [
            PulseClient.capability, PulseClient.feedCapability, PulseClient.doneCapability,
            PulseClient.actedCapability, PulseClient.inboxCapability
        ]))
        state.applyPulseFeed(page)
        let deadline = try XCTUnwrap(page.cards.first)
        XCTAssertEqual(deadline.heading, AppLocalization.string("Deadline"))
        XCTAssertEqual(PulseCardKind.name("deadline"), AppLocalization.string("Deadlines", table: .pulse))
        // Done closes the deadline, and Do it works on it, though it came from no chat.
        XCTAssertTrue(deadline.canBeDone && deadline.isActionable)
        XCTAssertFalse(deadline.isFound)
        XCTAssertTrue(state.canMarkPulseCardDone(deadline) && state.canActOnPulseCard(deadline))
        XCTAssertFalse(state.pulseCardHasChat(deadline))
        XCTAssertEqual(deadline.actionMessage,
                       "Pulse brought this up: Netflix free trial ends tomorrow, Wednesday 21 October.\n\nHelp me take care of it before then.")
        // Another remembered item with no chat still has nowhere to act.
        let other = try XCTUnwrap(PulseFeedPage(json: json("""
        {"cards": [{"id": 4, "kind": "noticed", "topic": "promise", "item_id": 5, "level": "screen", "news": "x", "chat_id": ""}]}
        """))?.cards.first)
        XCTAssertFalse(other.isActionable)
        // What learning learns about deadlines is about the Shortcuts inbox.
        XCTAssertEqual(PulsePlace.source("inbox"), AppLocalization.string("Shortcuts inbox"))
        XCTAssertEqual(PulsePreference.subject(scope: "place", value: "source:inbox", chatTitle: ""),
                       AppLocalization.string("Things from “\(AppLocalization.string("Shortcuts inbox"))”", table: .pulse))
        // Do it starts a chat in Pulse's profile and fills it.
        state.isConnected = true
        state.client = HermesClient(connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
                                    profile: "default")
        state.widgetSessionCreatorOverride = { _, _ in ("fresh", "fresh", "default") }
        let opened = await state.actOnPulseCard(deadline)
        XCTAssertTrue(opened)
        XCTAssertEqual(state.activeSessionId, "fresh")
        XCTAssertEqual(state.composerPrefillText, deadline.actionMessage)
    }

    func testANextStepIsItsOwnCardWithALevelOfItsOwn() throws {
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"cards": [
          {"id": 5, "kind": "noticed", "topic": "next", "level": "brief", "item_id": null,
           "news": "Book the hotel for the 12th to the 15th.", "title": "Book the hotel", "chat_id": "trip",
           "why": "You booked the flights in Trip plan this morning; nothing shows a hotel."}
        ], "levels": {"followup": "push", "deadline": "brief", "next": "brief"}}
        """)))
        let next = try XCTUnwrap(page.cards.first)
        XCTAssertEqual(next.heading, AppLocalization.string("Next step"))
        XCTAssertEqual(PulseCardKind.name("next"), AppLocalization.string("Next steps", table: .pulse))
        // Pulse's own idea, held for the morning brief by default.
        XCTAssertTrue(next.isFound && next.isHeld)
        XCTAssertEqual(page.levels["next"], .brief)
        XCTAssertEqual(next.actionMessage,
                       "Pulse reminded me: Book the hotel for the 12th to the 15th.\n\nLet's take care of it now.")
        XCTAssertNil(next.backText())
    }

    func testACardBackAfterAStalledDoItSaysWhenDoItWasTapped() throws {
        let card = { (back: String) throws -> PulseCard in
            try XCTUnwrap(PulseCard(json: self.json("""
            {"id": 7, "kind": "followup", "level": "brief", "news": "x",
             "why": "You tapped Do it yesterday but didn't send it.", "back": "\(back)", "back_acted_at": 1800000000}
            """)))
        }
        // The copy is English here, whatever the test host's language.
        let previousLanguage = UserDefaults.standard.object(forKey: AppLanguageStore.defaultsKey)
        UserDefaults.standard.set("en", forKey: AppLanguageStore.defaultsKey)
        defer { UserDefaults.standard.set(previousLanguage, forKey: AppLanguageStore.defaultsKey) }
        // The next calendar day, whatever a clock change in between.
        let now = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: Date(timeIntervalSince1970: 1_800_000_000)))
        XCTAssertEqual(try card("unsent").backActedAt, Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(try card("unsent").backText(now: now), "You tapped Do it yesterday but didn't send it.")
        XCTAssertEqual(try card("not_done").backText(now: now), "You tapped Do it yesterday, and it isn't done yet.")
        // One that never came back, or from a plugin before 0.107.0, keeps the plugin's why.
        XCTAssertNil(try card("").backText(now: now))
        XCTAssertNil(try card("later").backText(now: now))
        XCTAssertNil(try XCTUnwrap(PulseCard(json: json(#"{"id": 8, "kind": "followup", "why": "x"}"#))).backText(now: now))
    }

    func testACardTappedDoItStaysUpInProgressUntilItsDoneOrBack() throws {
        // Notifier issue 1234: Do it left the card looking like Pulse dropped it.
        let card = { (extra: String) throws -> PulseCard in
            try XCTUnwrap(PulseCard(json: self.json("""
            {"id": 7, "kind": "followup", "level": "screen", "news": "x", "acted_at": 1800000000\(extra)}
            """)))
        }
        let previousLanguage = UserDefaults.standard.object(forKey: AppLanguageStore.defaultsKey)
        UserDefaults.standard.set("en", forKey: AppLanguageStore.defaultsKey)
        defer { UserDefaults.standard.set(previousLanguage, forKey: AppLanguageStore.defaultsKey) }
        let now = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: Date(timeIntervalSince1970: 1_800_000_000)))
        let acted = try card("")
        XCTAssertEqual(acted.actedAt, Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertTrue(acted.isInProgress)
        XCTAssertEqual(acted.inProgressText(now: now), "In progress · Do it yesterday")
        // Done or put away: no longer in progress.
        XCTAssertFalse(try card(#", "done_at": 1800000100"#).isInProgress)
        XCTAssertFalse(try card(#", "dismissed_at": 1800000100"#).isInProgress)
        // Back after a Do it that stalled is new from when it came back, and
        // Do it again starts over.
        XCTAssertFalse(try card(#", "back": "not_done", "created_at": 1800000100"#).isInProgress)
        XCTAssertTrue(try card(#", "back": "not_done", "created_at": 1799999900"#).isInProgress)
        // Never tapped, or a plugin before 0.222.6.
        let untapped = try XCTUnwrap(PulseCard(json: json(#"{"id": 8, "kind": "followup", "news": "x"}"#)))
        XCTAssertFalse(untapped.isInProgress)
        XCTAssertNil(untapped.inProgressText(now: now))
        // A tap here the feed doesn't have yet shows at once, and stays the later of the two.
        let later = Date(timeIntervalSince1970: 1_800_000_500)
        XCTAssertEqual(untapped.withTapHere(later).actedAt, later)
        XCTAssertEqual(acted.withTapHere(later).actedAt, later)
        XCTAssertEqual(acted.withTapHere(Date(timeIntervalSince1970: 1_799_999_000)).actedAt, acted.actedAt)
        XCTAssertNil(untapped.withTapHere(nil).actedAt)
        // Never a tap from before the card came back as new.
        let back = try card(#", "back": "not_done", "created_at": 1800000600"#)
        XCTAssertFalse(back.withTapHere(later).isInProgress)
    }

    func testTheShortcutsInboxSaysPulseKeepsDeadlinesWithAPluginThatDoes() throws {
        let state = try appState()
        state.setNotifierPluginStateForTesting(.reported(version: "0.88.0", capabilities: [
            PulseClient.capability, PulseClient.feedCapability
        ]))
        XCTAssertFalse(state.pulseKeepsInboxDeadlines)
        state.setNotifierPluginStateForTesting(.reported(version: "0.90.0", capabilities: [
            PulseClient.capability, PulseClient.feedCapability, PulseClient.inboxCapability
        ]))
        XCTAssertTrue(state.pulseKeepsInboxDeadlines)
        XCTAssertEqual(PulseClient.inboxCapability, "pulse_inbox")
        // Without Pulse on the host, nothing to say.
        state.setNotifierPluginStateForTesting(.reported(version: "0.90.0", capabilities: [PulseClient.inboxCapability]))
        XCTAssertFalse(state.pulseKeepsInboxDeadlines)
    }

    /// The page's caption speaks only for an inbox Pulse reads: the active
    /// dashboard's, in Pulse's own profile. A page still showing another
    /// dashboard's inbox, or another profile's, says nothing.
    func testTheShortcutsInboxCaptionIsOnlyForTheInboxPulseReads() throws {
        let suite = "PulseFeedTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let dashboard = SavedDashboard(id: UUID(), label: "Home", normalizedURL: "http://127.0.0.1:1")
        let state = AppState(defaults: defaults, loadSavedConnection: false,
                             dashboardRegistry: SavedDashboardRegistry(activeDashboardID: dashboard.id,
                                                                       dashboards: [dashboard]),
                             clearSessionPresentationCache: {})
        state.setNotifierPluginStateForTesting(.reported(version: "0.90.0", capabilities: [
            PulseClient.capability, PulseClient.feedCapability, PulseClient.inboxCapability
        ]))
        XCTAssertTrue(state.pulseKeepsDeadlines(from: ShortcutInboxScope(dashboardID: dashboard.id, profile: "Default")))
        XCTAssertFalse(state.pulseKeepsDeadlines(from: ShortcutInboxScope(dashboardID: dashboard.id, profile: "work")))
        XCTAssertFalse(state.pulseKeepsDeadlines(from: ShortcutInboxScope(dashboardID: UUID(), profile: "default")))
        XCTAssertFalse(state.pulseKeepsDeadlines(from: nil))
        state.setNotifierPluginStateForTesting(.reported(version: "0.88.0", capabilities: [
            PulseClient.capability, PulseClient.feedCapability
        ]))
        XCTAssertFalse(state.pulseKeepsDeadlines(from: ShortcutInboxScope(dashboardID: dashboard.id, profile: "default")))
    }

    func testResetLeftOutAndBringUpReachThePlugin() async throws {
        var calls: [(path: String, method: String, body: [String: Any]?)] = []
        var answer = try json(#"{"ok": true, "levels": {}, "lessons": [], "preferences": []}"#)
        let client = PulseClient { path, method, body in
            calls.append((path, method, body))
            return answer
        }
        let raw = try json(#"{"scope": "place", "value": "chat::c1", "effect": -1.0}"#)
        let chat = try XCTUnwrap(PulsePreference(json: raw))

        _ = try await client.reset(chat)
        _ = try await client.reset(nil)
        answer = try json(#"{"ok": true, "left_out": [{"id": 3, "text": "The gym at 7", "decision": "not_picked"}, {"id": 4}]}"#)
        let left = try await client.leftOut()
        XCTAssertEqual(left.map(\.id), [3])
        answer = try json(#"{"ok": true, "card": {"id": 21, "kind": "noticed", "topic": "watch", "level": "screen", "news": "The gym at 7"}}"#)
        let card = try await client.bringUp(3)
        XCTAssertEqual(card.id, 21)

        XCTAssertEqual(calls.map(\.path), [
            "\(PulseClient.path)/learned/reset", "\(PulseClient.path)/learned/reset",
            "\(PulseClient.path)/left_out", "\(PulseClient.path)/left_out/bring_up"
        ])
        XCTAssertEqual(calls.map(\.method), ["POST", "POST", "GET", "POST"])
        XCTAssertEqual(calls[0].body?["scope"] as? String, "place")
        XCTAssertEqual(calls[0].body?["value"] as? String, "chat::c1")
        // Start over forgets everything.
        XCTAssertEqual(calls[1].body?["scope"] as? String, "everything")
        XCTAssertEqual(calls[1].body?["value"] as? String, "")
        XCTAssertNil(calls[2].body)
        XCTAssertEqual(calls[3].body?["id"] as? Int, 3)

        // An answer without its list or card is no answer.
        answer = try json(#"{"ok": true}"#)
        do {
            _ = try await client.leftOut()
            XCTFail("an answer without left_out")
        } catch {}
        do {
            _ = try await client.bringUp(3)
            XCTFail("an answer without a card")
        } catch {}
    }

    // MARK: Look first, then ask (0.96.0, 0.98.0)

    func testASuggestionIsItsOwnCardAndSaysWhereItStands() throws {
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"cards": [
          {"id": 1, "kind": "proposal", "level": "screen", "title": "Add to Personal: Dinner at Nopa, Sat 25 Oct, 19:00 to 21:00",
           "why": "Pulse suggested this in its report.", "chat_id": "pulse",
           "proposal": {"id": 4, "kind": "add_event", "line": "Add to Personal: Dinner at Nopa, Sat 25 Oct, 19:00 to 21:00",
                        "state": "waiting", "expires_at": 1761400000}},
          {"id": 2, "kind": "proposal", "level": "screen", "title": "Add to Errands: Call the bank",
           "proposal": {"id": 5, "kind": "add_reminder", "line": "Add to Errands: Call the bank", "state": "adding",
                        "change_id": "ch_add"}},
          {"id": 3, "kind": "proposal", "level": "screen", "title": "x",
           "proposal": {"id": 6, "kind": "add_event", "line": "x", "state": "added", "change_id": "ch_a"}},
          {"id": 4, "kind": "proposal", "level": "screen", "title": "x",
           "proposal": {"id": 7, "kind": "add_event", "line": "x", "state": "failed", "note": "No access to Calendar",
                        "change_id": "ch_f"}},
          {"id": 5, "kind": "proposal", "level": "screen", "title": "x", "dismissed_at": 1761000000,
           "proposal": {"id": 8, "kind": "add_event", "line": "x", "state": "not_added"}},
          {"id": 6, "kind": "proposal", "level": "screen", "title": "x",
           "proposal": {"id": 9, "kind": "add_reminder", "line": "x", "state": "removing", "change_id": "ch_r",
                        "undo_id": "ch_u"}},
          {"id": 7, "kind": "proposal", "level": "screen", "title": "Add: Something",
           "proposal": {"id": 10, "kind": "add_event", "line": "x", "state": "something_new"}}
        ]}
        """)))
        let waiting = page.cards[0], adding = page.cards[1], added = page.cards[2], failed = page.cards[3]
        let notAdded = page.cards[4], removing = page.cards[5], unknown = page.cards[6]
        XCTAssertTrue(page.cards.allSatisfy(\.isProposal))
        XCTAssertEqual(waiting.heading, AppLocalization.string("Suggestion", table: .pulse))
        XCTAssertEqual(waiting.proposal?.id, 4)
        XCTAssertEqual(waiting.proposal?.line, "Add to Personal: Dinner at Nopa, Sat 25 Oct, 19:00 to 21:00")
        XCTAssertEqual(waiting.proposal?.expiresAt, Date(timeIntervalSince1970: 1_761_400_000))
        XCTAssertNil(waiting.proposal?.changeID)
        XCTAssertTrue(waiting.proposal?.isEvent == true)
        XCTAssertFalse(adding.proposal?.isEvent == true)
        // Nothing to rate, mark done or act on in a chat: Add and Not now are its buttons.
        XCTAssertFalse(waiting.isRatable || waiting.canBeDone || waiting.isActionable)
        // Waiting and on its way it's open; settled, added or not, it's cleared.
        XCTAssertFalse(waiting.isCleared)
        XCTAssertFalse(adding.isCleared)
        XCTAssertTrue(added.isCleared && failed.isCleared && notAdded.isCleared && removing.isCleared)
        XCTAssertEqual(adding.proposal?.changeID, "ch_add")
        XCTAssertEqual(removing.proposal?.undoID, "ch_u")
        XCTAssertTrue(adding.proposal?.isInFlight == true && removing.proposal?.isInFlight == true)
        // Undo once it's on the phone, not before or after.
        XCTAssertEqual(page.cards.compactMap(\.proposal).filter(\.canUndo).map(\.id), [6])
        XCTAssertEqual(added.proposal?.stateText, AppLocalization.string("Added to your calendar", table: .pulse))
        XCTAssertEqual(adding.proposal?.stateText, AppLocalization.string("Adding…", table: .pulse))
        XCTAssertEqual(failed.proposal?.stateText, AppLocalization.string("Couldn't add it", table: .pulse))
        XCTAssertEqual(failed.proposal?.note, "No access to Calendar")
        XCTAssertEqual(removing.proposal?.stateText, AppLocalization.string("Removing…"))
        XCTAssertEqual(PulseProposal(json: ["id": 1, "kind": "add_reminder", "state": "removed"])?.stateText,
                       AppLocalization.string("Removed from your reminders", table: .pulse))
        // A state this app doesn't know: no buttons, and out of the way.
        XCTAssertNil(unknown.proposal)
        XCTAssertTrue(unknown.isCleared)
        XCTAssertEqual(PulseProposal.kind, "proposal")

        // Never one of a brief's cards, even one naming a brief: Add and Undo are on its own card.
        let briefed = try XCTUnwrap(PulseFeedPage(json: json("""
        {"cards": [
          {"id": 9, "kind": "brief", "level": "push", "news": "Morning.", "brief": "b1", "created_at": 200},
          {"id": 8, "kind": "followup", "level": "brief", "news": "Deck", "brief": "b1", "created_at": 120},
          {"id": 1, "kind": "proposal", "level": "screen", "title": "Add: Dinner", "brief": "b1", "created_at": 210,
           "proposal": {"id": 4, "kind": "add_event", "line": "Add: Dinner", "state": "waiting"}}
        ]}
        """)))
        let layout = PulseLayout(cards: briefed.cards)
        XCTAssertEqual(layout.briefs.map(\.id), [9])
        XCTAssertEqual(layout.briefs.first?.items.map(\.id), [8])
        XCTAssertEqual(layout.open.map(\.id), [1])
    }

    func testSuggestionsReachThePluginAndTheFeedAsksForThem() async throws {
        var calls: [(path: String, method: String, body: [String: Any]?)] = []
        var answer = try json(#"{"ok": true, "cards": [], "unseen": 0}"#)
        let client = PulseClient { path, method, body in
            calls.append((path, method, body))
            return answer
        }
        _ = try await client.feed(proposals: true)
        _ = try await client.feed()
        answer = try json(#"{"ok": true, "proposal": {"id": 4, "kind": "add_event", "line": "Add: Dinner", "state": "adding", "change_id": "ch_1"}}"#)
        let adding = try await client.addProposal(4)
        XCTAssertEqual(adding.state, .adding)
        XCTAssertEqual(adding.changeID, "ch_1")
        answer = try json(#"{"ok": true, "proposal": {"id": 4, "kind": "add_event", "line": "Add: Dinner", "state": "removing", "change_id": "ch_1", "undo_id": "ch_2"}}"#)
        let removing = try await client.undoProposal(4)
        XCTAssertEqual(removing.undoID, "ch_2")
        answer = try json(#"{"ok": true, "proposal": {"id": 5, "kind": "add_reminder", "line": "Add: Milk", "state": "not_added"}}"#)
        let dismissed = try await client.dismissProposal(5)
        XCTAssertEqual(dismissed.state, .notAdded)

        XCTAssertEqual(calls.map(\.path), [
            "\(PulseClient.path)/feed?proposals=1", "\(PulseClient.path)/feed",
            "\(PulseClient.path)/proposals/4/add", "\(PulseClient.path)/proposals/4/undo",
            "\(PulseClient.path)/proposals/5/dismiss"
        ])
        XCTAssertEqual(calls.map(\.method), ["GET", "GET", "POST", "POST", "POST"])

        // Seen for every card takes the suggestion cards only when the screen shows them.
        calls = []
        answer = try json(#"{"ok": true, "seen": 2}"#)
        try await client.markSeen(nil, proposals: true)
        try await client.markSeen(nil)
        XCTAssertEqual(calls.map(\.path), ["\(PulseClient.path)/feed/seen", "\(PulseClient.path)/feed/seen"])
        XCTAssertNotNil(calls[0].body?["ids"] as? NSNull)
        XCTAssertEqual(calls[0].body?["proposals"] as? Bool, true)
        XCTAssertNil(calls[1].body?["proposals"])

        // An answer without the suggestion is no answer.
        answer = try json(#"{"ok": true}"#)
        do {
            _ = try await client.addProposal(4)
            XCTFail("an answer without a proposal")
        } catch {}
    }

    func testLookUpsAndSuggestionsGoWithAPluginThatHasThem() throws {
        let state = try appState()
        state.setNotifierPluginStateForTesting(.reported(version: "0.90.0", capabilities: [
            PulseClient.capability, PulseClient.feedCapability
        ]))
        XCTAssertFalse(state.pulseLooksFirst)
        XCTAssertFalse(state.pulseSuggests)
        // The look-ups came first (0.96.0); suggestions with them (0.98.0).
        state.setNotifierPluginStateForTesting(.reported(version: "0.96.0", capabilities: [
            PulseClient.capability, PulseClient.feedCapability, PulseClient.lookCapability
        ]))
        XCTAssertTrue(state.pulseLooksFirst)
        XCTAssertFalse(state.pulseSuggests)
        state.setNotifierPluginStateForTesting(.reported(version: "0.98.0", capabilities: [
            PulseClient.capability, PulseClient.feedCapability, PulseClient.lookCapability,
            PulseClient.proposalsCapability
        ]))
        XCTAssertTrue(state.pulseSuggests)
        XCTAssertEqual(PulseClient.lookCapability, "pulse_look")
        XCTAssertEqual(PulseClient.proposalsCapability, "pulse_proposals")
    }

    func testWhySaysWhatPulseLookedAtFirst() throws {
        let state = try appState()
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"cards": [
          {"id": 1, "kind": "noticed", "topic": "date", "level": "screen", "news": "Dinner at Nopa at 19:00",
           "why": "", "looked": ["calendar", "maps", "something_new"]},
          {"id": 2, "kind": "noticed", "topic": "date", "level": "screen", "news": "Dentist Friday", "why": ""},
          {"id": 3, "kind": "noticed", "topic": "date", "level": "screen", "news": "x", "looked": ["something_new"]}
        ]}
        """)))
        let looked = page.cards[0], plain = page.cards[1], unknown = page.cards[2]
        XCTAssertEqual(looked.looked, ["calendar", "maps", "something_new"])
        let names = [AppLocalization.string("your calendar", table: .pulse), AppLocalization.string("Maps")]
        let list = names.formatted(.list(type: .and).locale(AppLocalization.formattingLocale))
        XCTAssertEqual(looked.lookedText, AppLocalization.string("Before writing this, Pulse looked at \(list).", table: .pulse))
        XCTAssertNil(plain.lookedText)
        XCTAssertNil(unknown.lookedText)
        // Why? shows it once the plugin looks things up.
        state.setNotifierPluginStateForTesting(.reported(version: "0.90.0", capabilities: [
            PulseClient.feedCapability, PulseClient.cardWhyCapability
        ]))
        XCTAssertFalse(state.explainsPulseCard(looked))
        state.setNotifierPluginStateForTesting(.reported(version: "0.96.0", capabilities: [
            PulseClient.feedCapability, PulseClient.cardWhyCapability, PulseClient.lookCapability
        ]))
        XCTAssertTrue(state.explainsPulseCard(looked))
        XCTAssertFalse(state.explainsPulseCard(plain))
        XCTAssertFalse(state.explainsPulseCard(unknown))
        for label in ["calendar", "phone", "contacts", "maps", "web", "location"] {
            XCTAssertNotNil(PulseCardKind.lookedSource(label), label)
        }
        XCTAssertEqual(PulseCardKind.lookedSource("location"), AppLocalization.string("where you are", table: .pulse))
    }

    // MARK: Looks (0.150.0)

    func testACardBringsItsLookAndAnOlderOneHasNone() throws {
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"cards": [
          {"id": 7, "kind": "noticed", "level": "screen", "news": "Audit failed again", "created_at": 100,
           "updated_at": 400, "subject": "job:default:41", "card_ref": "pc_7",
           "look": {"shape": "runs", "line": "Audit failed again", "detail": "",
                    "facts": {"job": "audit", "results": ["ok", "fail", "fail"]},
                    "actions": [{"label": "Restart it", "does": "ask", "say": "Restart the audit job"},
                                {"label": "Logs", "does": "open", "url": "https://example.com/logs"},
                                {"label": "Again", "does": "ask", "say": "x"}]}},
          {"id": 6, "kind": "noticed", "level": "screen", "news": "Kwan's birthday", "created_at": 90,
           "look": {"shape": "date", "facts": {"day": "2026-11-13", "what": "birthday", "whose": "Kwan"},
                    "actions": [{"label": "Bad", "does": "open", "url": "http://example.com"}]}},
          {"id": 5, "kind": "followup", "level": "push", "news": "Old card", "created_at": 80}
        ]}
        """)))
        let runs = page.cards[0]
        XCTAssertEqual(runs.look?.body, .runs(job: "audit", results: [true, false, false]))
        XCTAssertEqual(runs.look?.actions.map(\.does), [.ask, .open])  // one each, at most two
        XCTAssertEqual(runs.look?.ask?.value, "Restart the audit job")
        XCTAssertEqual(runs.look?.extraActions.map(\.label), ["Logs"])
        XCTAssertEqual(runs.subject, "job:default:41")
        XCTAssertTrue(runs.wasUpdated)
        let date = try XCTUnwrap(page.cards[1].look)
        guard case let .date(day, what, whose) = date.body else { return XCTFail("not a date") }
        XCTAssertEqual(PulseLook.wireCalendar.dateComponents([.year, .month, .day], from: day),
                       DateComponents(year: 2026, month: 11, day: 13))
        XCTAssertEqual([what, whose], ["birthday", "Kwan"])
        XCTAssertTrue(date.actions.isEmpty)  // a plain http link never opens
        XCTAssertFalse(page.cards[1].wasUpdated)
        XCTAssertNil(page.cards[2].look)
        XCTAssertEqual(page.cards[2].subject, "")
    }

    func testAPromiseAndDraftLaterAndDoneActionsDecode() throws {
        let look = try XCTUnwrap(PulseLook(json: try JSONSerialization.jsonObject(with: Data("""
        {"shape": "promise", "facts": {"person": "Mara", "said": "I'll send the deck", "where": "Work", "when": "Fri"},
         "actions": [{"label": "Draft a note", "does": "draft", "text": "Here's the deck"}, {"does": "later"}]}
        """.utf8))))
        XCTAssertEqual(look.body, .promise(said: "I'll send the deck", person: "Mara", place: "Work", when: "Fri"))
        XCTAssertEqual(look.actions.map(\.does), [.draft, .later])
        XCTAssertEqual(look.actions.first?.value, "Here's the deck")
        XCTAssertTrue(look.offersLater)  // a Later with no label still offers Not now
        XCTAssertNotNil(PulseLook.Action(json: ["does": "done"]))
        XCTAssertNil(PulseLook.Action(json: ["does": "draft", "label": "Draft"]))  // a draft needs its words
        XCTAssertNil(PulseLook.Action(json: ["does": "ask", "say": "x"]))  // an ask needs its label
    }

    func testAnOpenActionTakesTheLinksAChatCardOpens() {
        // Issue 2125: the plugin's pick check allows the chat cards' open
        // schemes, so a Call or Maps button survives on the phone too.
        for url in ["tel:+15551234567", "maps:https://maps.apple.com/?q=coffee", "mailto:mara@example.com",
                    "sms:+15551234567", "calshow:800000000", "x-apple-reminderkit://REMCDReminder/1", "https://example.com"] {
            let action = PulseLook.Action(json: ["label": "Go", "does": "open", "url": url])
            XCTAssertNotNil(action?.url, url)
        }
        for url in ["http://example.com", "javascript:alert(1)", "file:///etc/hosts", "tel:+1 555"] {
            XCTAssertNil(PulseLook.Action(json: ["label": "Go", "does": "open", "url": url]), url)
        }
    }

    func testADrawnBodyDrawsItsCardAndOneThatDoesntHoldUpDrawsPlain() throws {
        func look(_ body: Any) -> PulseLook? {
            PulseLook(json: ["shape": "drawn", "facts": ["body": body]])
        }
        guard case .drawn = look(["type": "place", "places": [["name": "Gare du Nord"]]])?.body else {
            return XCTFail("a place card should draw")
        }
        XCTAssertEqual(look(["type": "weather", "places": [["name": "X"]]])?.body, .plain)
    }

    func testEachCardTypeHasItsOwnPlaceAndColour() throws {
        func style(_ text: String) throws -> PulseLookStyle {
            let look = try XCTUnwrap(PulseLook(json: try JSONSerialization.jsonObject(with: Data(text.utf8))))
            return PulseLookStyle(look.body)
        }
        XCTAssertEqual(try style(#"{"shape": "runs", "facts": {"job": "Backup", "results": ["ok", "ok"]}}"#).place, .band)
        XCTAssertEqual(try style(#"{"shape": "runs", "facts": {"job": "Backup", "results": ["ok", "ok"]}}"#).tint, .green)
        XCTAssertEqual(try style(#"{"shape": "runs", "facts": {"job": "Backup", "results": ["ok", "fail"]}}"#).tint, .red)
        XCTAssertEqual(try style(#"{"shape": "status", "facts": {"label": "Relay", "state": "warn"}}"#).place, .lead)
        XCTAssertEqual(try style(#"{"shape": "status", "facts": {"label": "Relay", "state": "warn"}}"#).tint, .orange)
        XCTAssertEqual(try style(#"{"shape": "steps", "facts": {"names": ["Ordered", "Shipped"], "at": 1}}"#).place, .under)
        XCTAssertEqual(try style(#"{"shape": "sparkle", "facts": {}}"#).place, PulseLookStyle.Place.none)
        // Only a status card is tinted whole.
        XCTAssertTrue(PulseLookStyle.washes(.status(label: "Relay", state: .fail)))
        XCTAssertFalse(PulseLookStyle.washes(.plain))
        // Something due by a day isn't late on that day, and is after it.
        let calendar = PulseLook.wireCalendar
        let noon = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 9, hour: 12)))
        let today = calendar.startOfDay(for: noon)
        XCTAssertEqual(PulseLookStyle(.due(due: today, hasTime: false, noticed: nil), now: noon).tint, .orange)
        XCTAssertEqual(PulseLookStyle(.due(due: today, hasTime: false, noticed: nil), now: noon.addingTimeInterval(86_400)).tint, .red)
        // What fits no card type says so in What Pulse left out (0.157.7).
        let left = try XCTUnwrap(PulseLeftOut(json: ["id": 1, "text": "Idle fact", "decision": "skipped", "skip": "shapeless"]))
        XCTAssertEqual(left.reason, AppLocalization.string("Didn't fit a card type", table: .pulse))
    }

    func testFactsThatDontHoldUpDrawPlain() throws {
        func look(_ text: String) throws -> PulseLook? {
            PulseLook(json: try JSONSerialization.jsonObject(with: Data(text.utf8)))
        }
        XCTAssertEqual(try look(#"{"shape": "due", "facts": {"due": "next week"}}"#)?.body, .plain)
        XCTAssertEqual(try look(#"{"shape": "steps", "facts": {"names": ["a", "b"], "at": 5}}"#)?.body, .plain)
        XCTAssertEqual(try look(#"{"shape": "sparkle", "facts": {}}"#)?.body, .plain)
        XCTAssertEqual(try look(#"{"shape": "runs", "facts": {"job": "a", "results": ["ok", null, "fail"]}}"#)?.body, .plain)
        // An empty name would shift "at" onto the wrong step.
        XCTAssertEqual(try look(#"{"shape": "steps", "facts": {"names": ["", "Shipped", "Delivered"], "at": 1}}"#)?.body, .plain)
        // A day with no time reads in whole days, never hours.
        let calendar = PulseLook.wireCalendar
        let noon = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 9, hour: 12)))
        let today = calendar.startOfDay(for: noon)
        XCTAssertEqual(PulseLook.relativeDay(today, now: noon), PulseLook.relativeDay(noon, now: noon))
        XCTAssertNotEqual(PulseLook.relativeDay(today, now: noon),
                          PulseLook.relativeDay(today.addingTimeInterval(86_400), now: noon))
        XCTAssertEqual(try look(#"{"shape": "status", "facts": {"label": "Relay", "state": "ok"}}"#)?.body,
                       .status(label: "Relay", state: .ok))
        XCTAssertEqual(try look(#"{"shape": "steps", "facts": {"names": ["Ordered", "Shipped", "Delivered"], "at": 1}}"#)?.body,
                       .steps(names: ["Ordered", "Shipped", "Delivered"], at: 1))
        let due = try XCTUnwrap(try look(#"{"shape": "due", "facts": {"due": "2026-11-20T15:30", "noticed": "2026-10-28"}}"#))
        guard case let .due(_, hasTime, noticed) = due.body else { return XCTFail("not due") }
        XCTAssertTrue(hasTime)
        XCTAssertNotNil(noticed)
        XCTAssertNil(PulseLook.day("2026-02-30"))
        XCTAssertNil(PulseLook.day("2026-11-20T25:00"))
        XCTAssertNil(PulseLook.day("2026-11-junk-20"))
        XCTAssertNil(PulseLook.day("2026-11-20T15:junk:30"))
        XCTAssertNil(PulseLook.day("2026-11-20T"))
        XCTAssertNil(try look(#"{"facts": {}}"#))
    }

    func testTheBriefComesInItsParts() throws {
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"cards": [{"id": 9, "kind": "brief", "level": "push", "news": "A light day.\\n- Dentist at 3", "created_at": 200,
          "look": {"shape": "brief", "line": "A light day.", "actions": [],
                   "facts": {"summary": "A light day.", "counts": {"today": 1, "open": 2, "held": 3},
                             "today": ["Dentist at 3"], "open": ["Send Mara the deck", "Renew the passport"]}}}]}
        """)))
        let parts = try XCTUnwrap(page.cards[0].look?.briefParts)
        XCTAssertEqual(parts.summary, "A light day.")
        XCTAssertEqual(parts.today.map(\.text), ["Dentist at 3"])
        XCTAssertEqual(parts.open.map(\.text), ["Send Mara the deck", "Renew the passport"])
        XCTAssertEqual(parts.open.map(\.item), [nil, nil])
        XCTAssertEqual(parts.held, 3)
    }

    /// Plugin 0.253.0: each line names the remembered item it's about, and
    /// the feed says which were marked, here or elsewhere.
    func testABriefLineCarriesItsItemAndMark() throws {
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"cards": [{"id": 9, "kind": "brief", "level": "push", "news": "A light day.", "created_at": 200,
          "look": {"shape": "brief", "line": "A light day.", "actions": [],
                   "facts": {"summary": "A light day.", "counts": {"today": 1, "open": 3, "held": 0},
                             "today": ["Dentist at 3"], "today_items": [12],
                             "open": ["Send Mara the deck", "Renew the passport", "Call the bank"],
                             "open_items": [31, null, 40],
                             "line_marks": {"12": {"what": "done", "at": 300, "by": "user"},
                                            "31": {"what": "rest", "at": 300, "by": "user"},
                                            "40": {"what": "done", "by": "pulse"}}}}}]}
        """)))
        let parts = try XCTUnwrap(page.cards[0].look?.briefParts)
        XCTAssertEqual(parts.today, [PulseBriefLine(text: "Dentist at 3", item: 12, mark: .done(byUser: true))])
        XCTAssertEqual(parts.open, [PulseBriefLine(text: "Send Mara the deck", item: 31, mark: .rest),
                                    PulseBriefLine(text: "Renew the passport", item: nil, mark: nil),
                                    PulseBriefLine(text: "Call the bank", item: 40, mark: .done(byUser: false))])
        // A line that isn't text is skipped without moving the others' items.
        XCTAssertEqual(PulseBriefLine.lines([NSNull(), "Call the bank"], items: [12, 40], marks: [:]),
                       [PulseBriefLine(text: "Call the bank", item: 40, mark: nil)])
    }

    func testABriefLineMarkPostsTheItem() async throws {
        var bodies: [[String: Any]] = []
        let client = PulseClient { path, _, body in
            XCTAssertEqual(path, "\(PulseClient.path)/brief_line")
            bodies.append(body ?? [:])
            return ["ok": true, "changed": true]
        }
        let changed = try await client.markBriefLine(card: 9, item: 31, mark: .rest)
        XCTAssertTrue(changed)
        try await client.markBriefLine(card: 9, item: 31, mark: nil)
        XCTAssertEqual(bodies.first?["mark"] as? String, "rest")
        XCTAssertEqual(bodies.first?["item"] as? Int, 31)
        XCTAssertTrue(bodies.last?["mark"] is NSNull)
    }

    func testTheFeedAsksForLooksOnlyWhenThePluginHasThem() async throws {
        var paths: [String] = []
        let client = PulseClient { path, _, _ in
            paths.append(path)
            return ["ok": true, "cards": [Any](), "unseen": 0]
        }
        _ = try await client.feed(proposals: true, looks: true)
        _ = try await client.feed(looks: true)
        _ = try await client.feed()
        XCTAssertEqual(paths, ["\(PulseClient.path)/feed?proposals=1&looks=1", "\(PulseClient.path)/feed?looks=1",
                               "\(PulseClient.path)/feed"])
        let state = try appState()
        state.setNotifierPluginStateForTesting(.reported(version: "0.148.0", capabilities: [PulseClient.feedCapability]))
        XCTAssertFalse(state.pulseLooks)
        state.setNotifierPluginStateForTesting(.reported(version: "0.150.0", capabilities: [
            PulseClient.feedCapability, PulseClient.looksCapability
        ]))
        XCTAssertTrue(state.pulseLooks)
        XCTAssertTrue(PresentedScreensSync.features.contains("pulse-looks"))
    }

    /// Eric, 2026-11-11: a value that moved, someone the user is waiting on
    /// and what a watch found get card types of their own; facts that don't
    /// hold up draw plain.
    func testANumberAWaitingOnAndAFoundDecodeAndDrawPlainWithoutTheirFacts() throws {
        func look(_ text: String) throws -> PulseLook {
            try XCTUnwrap(PulseLook(json: try JSONSerialization.jsonObject(with: Data(text.utf8))))
        }
        XCTAssertEqual(try look("""
        {"shape": "number", "facts": {"label": "Disk on nas-01", "value": 91, "unit": "%", "was": 78, "limit": 90, "better": "down"}}
        """).body, .number(label: "Disk on nas-01", value: 91, unit: "%", was: 78, limit: 90, better: .down))
        XCTAssertEqual(try look("""
        {"shape": "number", "facts": {"label": "Rent", "value": 1204.5, "better": "sideways", "was": true}}
        """).body, .number(label: "Rent", value: 1204.5, unit: "", was: nil, limit: nil, better: nil))
        XCTAssertEqual(try look(#"{"shape": "number", "facts": {"label": "Rent", "value": "a lot"}}"#).body, .plain)
        XCTAssertEqual(try look(#"{"shape": "number", "facts": {"label": "", "value": 3}}"#).body, .plain)
        let waiting = try look("""
        {"shape": "waiting", "facts": {"person": "Dana", "what": "the signed lease", "since": "2026-11-04"}}
        """)
        guard case let .waiting(person, what, since) = waiting.body else { return XCTFail("not waiting") }
        XCTAssertEqual([person, what], ["Dana", "the signed lease"])
        XCTAssertEqual(PulseLook.wireCalendar.dateComponents([.year, .month, .day], from: try XCTUnwrap(since)),
                       DateComponents(year: 2026, month: 11, day: 4))
        XCTAssertEqual(try look(#"{"shape": "waiting", "facts": {"person": "Dana", "what": "a reply", "since": "soon"}}"#).body,
                       .waiting(person: "Dana", what: "a reply", since: nil))
        XCTAssertEqual(try look(#"{"shape": "waiting", "facts": {"person": "Dana"}}"#).body, .plain)
        XCTAssertEqual(try look("""
        {"shape": "found", "facts": {"asked": "tickets for the show", "answer": "On sale Friday at 10am", "where": "Ticketmaster"}}
        """).body, .found(asked: "tickets for the show", answer: "On sale Friday at 10am", place: "Ticketmaster"))
        XCTAssertEqual(try look(#"{"shape": "found", "facts": {"asked": "tickets", "answer": "On sale Friday"}}"#).body, .plain)
        XCTAssertEqual(PulseLookStyle(.found(asked: "x", answer: "y", place: "z")).place, .lead)
        XCTAssertEqual(PulseLookBody.amount(91, "%"), 91.formatted(.number.locale(AppLocalization.formattingLocale)) + "%")
        XCTAssertTrue(PulseLookBody.amount(3, "GB").hasSuffix(" GB"))
        XCTAssertEqual(PulseLookStyle(.number(label: "x", value: 1, unit: "", was: nil, limit: nil, better: nil)).place, .lead)
        XCTAssertEqual(PulseLookStyle(.waiting(person: "x", what: "y", since: nil)).place, .lead)
        // Which way a number moved, and whether it's past its limit, is
        // judged in one place; VoiceOver hears what the arrow's colour shows.
        XCTAssertEqual(PulseLookStyle.move(value: 91, was: 78, better: .down), .bad)
        XCTAssertEqual(PulseLookStyle.move(value: 329.99, was: 399.99, better: .down), .good)
        XCTAssertEqual(PulseLookStyle.move(value: 5, was: 3, better: .up), .good)
        XCTAssertEqual(PulseLookStyle.move(value: 5, was: 3, better: nil), .unsaid)
        XCTAssertNil(PulseLookStyle.move(value: 5, was: 5, better: .up))
        XCTAssertNil(PulseLookStyle.move(value: 5, was: nil, better: .up))
        XCTAssertTrue(PulseLookStyle.pastLimit(value: 91, limit: 90, better: .down))
        XCTAssertFalse(PulseLookStyle.pastLimit(value: 89, limit: 90, better: .down))
        XCTAssertTrue(PulseLookStyle.pastLimit(value: 3, limit: 5, better: .up))
        XCTAssertFalse(PulseLookStyle.pastLimit(value: 91, limit: 90, better: nil))
        XCTAssertFalse(PulseLookStyle.pastLimit(value: 91, limit: nil, better: .down))
        let was = PulseLookBody.amount(78, "%")
        XCTAssertEqual(PulseLookBody.spokenChange(value: 91, was: 78, unit: "%", move: .bad),
                       AppLocalization.string("Up from \(was), worse", table: .pulse))
        XCTAssertEqual(PulseLookBody.spokenChange(value: 60, was: 78, unit: "%", move: .good),
                       AppLocalization.string("Down from \(was), better", table: .pulse))
        XCTAssertEqual(PulseLookBody.spokenChange(value: 60, was: 78, unit: "%", move: .unsaid),
                       AppLocalization.string("Down from \(was)", table: .pulse))
        XCTAssertEqual(PulseLookBody.spokenLimit(90, unit: "%", past: true),
                       AppLocalization.string("Past the limit of \(PulseLookBody.amount(90, "%"))", table: .pulse))
        // The plugin offers them only to a Conduit that says it draws them.
        XCTAssertTrue(PresentedScreensSync.features.contains("pulse-more-shapes"))
    }

    func testAskNeedsAnAskAndAnOpenCard() throws {
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"cards": [
          {"id": 3, "kind": "noticed", "level": "screen", "news": "Audit failed", "created_at": 100,
           "look": {"shape": "plain", "facts": {}, "actions": [{"label": "Restart it", "does": "ask", "say": "Restart it"}]}},
          {"id": 2, "kind": "noticed", "level": "screen", "news": "Audit failed", "created_at": 100, "done_at": 200,
           "look": {"shape": "plain", "facts": {}, "actions": [{"label": "Restart it", "does": "ask", "say": "Restart it"}]}},
          {"id": 1, "kind": "noticed", "level": "screen", "news": "Audit failed", "created_at": 100}
        ]}
        """)))
        let state = try appState()
        XCTAssertTrue(state.canAskFromPulseCard(page.cards[0]))
        XCTAssertFalse(state.canAskFromPulseCard(page.cards[1]))
        XCTAssertFalse(state.canAskFromPulseCard(page.cards[2]))
    }

    // MARK: The Pulse widget (issue 2190)

    /// The widget reads the feed itself (PulseWidgetFeed): it lists the cards
    /// the screen lists open, with the buttons the screen offers them.
    func testPulseWidgetListsAndOffersWhatTheScreenDoes() throws {
        let state = try appState()
        let text = """
        {"home_chat_id": "pulse_chat", "cards": [
          {"id": 1, "kind": "followup", "level": "push", "title": "Draft the email", "news": "", "chat_id": "work",
           "item_id": 9, "created_at": 100},
          {"id": 2, "kind": "noticed", "topic": "deadline", "level": "screen", "news": "Insurance due", "item_id": 3,
           "created_at": 300},
          {"id": 3, "kind": "noticed", "topic": "fact", "level": "screen", "news": "The repo moved", "chat_id": "work",
           "created_at": 200},
          {"id": 4, "kind": "noticed", "topic": "date", "level": "brief", "news": "Held", "created_at": 400},
          {"id": 5, "kind": "noticed", "topic": "promise", "level": "screen", "news": "Done one", "item_id": 1,
           "done_at": 500, "created_at": 50},
          {"id": 6, "kind": "noticed", "topic": "watch", "level": "screen", "news": "Put off", "item_id": 2,
           "dismissed_at": 500, "rest_until": 900, "created_at": 60},
          {"id": 7, "kind": "report", "level": "screen", "news": "Here's your report.", "created_at": 700},
          {"id": 8, "kind": "noticed", "topic": "promise", "level": "screen", "news": "Ask instead", "item_id": 5,
           "chat_id": "work", "created_at": 150,
           "look": {"shape": "plain", "line": "**Ask** about it", "detail": "One more line",
                    "actions": [{"does": "ask", "label": "Ask", "say": "How's it going?"}]}},
          {"id": 9, "kind": "followup", "level": "screen", "news": "In progress", "item_id": 4,
           "acted_at": 900, "created_at": 800},
          {"id": 10, "kind": "followup", "level": "screen", "news": "Back after a stall", "item_id": 6,
           "back": "unsent", "acted_at": 600, "created_at": 650},
          {"id": 11, "kind": "noticed", "topic": "date", "level": "screen", "news": "Meeting tomorrow", "chat_id": "work",
           "created_at": 95, "subject": "event:e1:2026-12-03",
           "look": {"shape": "plain", "line": "Meeting tomorrow", "reminder": true,
                    "actions": [{"does": "open", "label": "Join", "url": "https://zoom.us/j/1"}]}},
          {"id": 12, "kind": "noticed", "topic": "deadline", "level": "screen", "news": "Due today", "item_id": 7,
           "chat_id": "work", "created_at": 90, "look": {"shape": "plain", "line": "Due today", "reminder": true}}
        ]}
        """
        let feed = try json(text)
        let page = try XCTUnwrap(PulseFeedPage(json: feed))
        let dashboard = UUID()
        let pass = LocationHostPass(dashboardID: dashboard, baseURL: "https://host", headers: [:], expiresAt: nil, savedAt: Date())
        for capabilities in [
            [PulseClient.feedCapability, PulseClient.doneCapability, PulseClient.dismissCapability],
            [PulseClient.feedCapability, PulseClient.doneCapability, PulseClient.foundActionsCapability,
             PulseClient.dismissCapability, PulseClient.restCapability, PulseClient.looksCapability],
            [PulseClient.feedCapability],
        ] {
            state.setNotifierPluginStateForTesting(.reported(version: "0.162.0", capabilities: Set(capabilities)))
            state.applyPulseFeed(page)
            let access = PulseWidgetAccess(dashboardID: dashboard, pass: pass,
                                           capabilities: PulseWidgetAccess.widgetCapabilities.filter(capabilities.contains).sorted())
            let snapshot = try XCTUnwrap(PulseWidgetFeed.snapshot(from: feed, access: access, appLanguage: "en") { kind, topic in
                PulseWidgetFeed.headingKey(kind: kind, topic: topic)
            })
            // Newest first; not done, put off, held for the brief, in progress after Do it, or a whole report.
            // A card back after a stall (its Do it older than its return) is listed again.
            // The reminder card 11 is the sixth and last that fits; 12, older, doesn't.
            XCTAssertEqual(snapshot.cards.map(\.id), [10, 2, 3, 8, 1, 11])
            for row in snapshot.cards {
                let card = try XCTUnwrap(page.cards.first { $0.id == row.id })
                XCTAssertFalse(card.isCleared || card.isHeld || card.isProposal || card.isInProgress)
                XCTAssertEqual(row.heading, card.heading, "card \(row.id)")
                XCTAssertEqual(row.offersDone, state.canMarkPulseCardDone(card), "card \(row.id), \(capabilities)")
                XCTAssertEqual(row.offersDoIt, state.canActOnPulseCard(card) && !state.canAskFromPulseCard(card),
                               "card \(row.id), \(capabilities)")
                XCTAssertEqual(row.offersLater, capabilities.contains(PulseClient.dismissCapability))
            }
        }
        // A calendar entry's card with no named step is a reminder: no Do it, its Join kept.
        for id in [11, 12] {
            let card = try XCTUnwrap(page.cards.first { $0.id == id })
            XCTAssertTrue(card.look?.reminder == true)
            XCTAssertFalse(state.canActOnPulseCard(card), "card \(id)")
        }
        XCTAssertEqual(page.cards.first { $0.id == 11 }?.look?.extraActions.map(\.label), ["Join"])
        let deadline = try XCTUnwrap((feed["cards"] as? [[String: Any]])?.first { ($0["id"] as? Int) == 12 })
        XCTAssertFalse(PulseWidgetFeed.offersDoIt(deadline, access: PulseWidgetAccess(
            dashboardID: dashboard, pass: pass, capabilities: PulseWidgetAccess.widgetCapabilities.sorted())))
        // A look the app can't read (no shape) is no reminder to either: the screen and the widget agree.
        var shapeless = deadline
        shapeless["look"] = ["reminder": true, "line": "Meeting"]
        XCTAssertNil(PulseLook(json: shapeless["look"]))
        XCTAssertEqual(PulseWidgetFeed.offersDoIt(shapeless, access: PulseWidgetAccess(
            dashboardID: dashboard, pass: pass, capabilities: PulseWidgetAccess.widgetCapabilities.sorted())),
            PulseWidgetFeed.offersDoIt(shapeless.filter { $0.key != "look" }, access: PulseWidgetAccess(
            dashboardID: dashboard, pass: pass, capabilities: PulseWidgetAccess.widgetCapabilities.sorted())))
        // A pick's headline and sentence, as plain words; else the card's words.
        let rows = try XCTUnwrap(PulseWidgetFeed.snapshot(from: feed, access: PulseWidgetAccess(
            dashboardID: dashboard, pass: pass, capabilities: []), appLanguage: "en") { _, _ in "" }).cards
        XCTAssertEqual(rows.first { $0.id == 8 }?.headline, "Ask about it")
        XCTAssertEqual(rows.first { $0.id == 8 }?.sentence, "One more line")
        XCTAssertEqual(rows.first { $0.id == 1 }?.headline, "Draft the email")
        XCTAssertEqual(rows.first { $0.id == 1 }?.sentence, "")
    }

    /// The widget says what the Pulse screen says when Pulse's turns keep
    /// failing, in the plugin's words, and keeps it through its own changes.
    func testPulseWidgetSaysWhenPulsesTurnsKeepFailing() throws {
        let dashboard = UUID()
        let pass = LocationHostPass(dashboardID: dashboard, baseURL: "https://host", headers: [:], expiresAt: nil, savedAt: Date())
        let access = PulseWidgetAccess(dashboardID: dashboard, pass: pass, capabilities: [])
        let line = "Pulse's last 46 turns didn't get through, since Sun 29 Nov 20:23."
        let feed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data("""
        {"cards": [], "trouble": " \(line) "}
        """.utf8)) as? [String: Any])
        let snapshot = try XCTUnwrap(PulseWidgetFeed.snapshot(from: feed, access: access, appLanguage: "en") { _, _ in "" })
        XCTAssertEqual(snapshot.trouble, line)
        XCTAssertEqual(snapshot.with(note: .some("Couldn't reach Hermes")).trouble, line)
        let saved = try JSONDecoder().decode(PulseWidgetSnapshot.self, from: JSONEncoder().encode(snapshot))
        XCTAssertEqual(saved.trouble, line)
        // A fresh read that gets through takes it off; an older plugin never sends it.
        for body in [#"{"cards": [], "trouble": ""}"#, #"{"cards": []}"#] {
            let fresh = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
            let read = try XCTUnwrap(PulseWidgetFeed.snapshot(from: fresh, access: access, appLanguage: "en") { _, _ in "" })
            XCTAssertNil(read.merging(snapshot).trouble)
        }
        // A file saved before the widget carried it still reads.
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any])
        old["trouble"] = nil
        XCTAssertNil(try JSONDecoder().decode(PulseWidgetSnapshot.self,
                                              from: JSONSerialization.data(withJSONObject: old)).trouble)
    }

    /// The widget's capability names are the plugin's, as the app reads them.
    func testPulseWidgetCapabilitiesMatchTheApps() {
        XCTAssertEqual(PulseWidgetAccess.looksCapability, PulseClient.looksCapability)
        XCTAssertEqual(PulseWidgetAccess.doneCapability, PulseClient.doneCapability)
        XCTAssertEqual(PulseWidgetAccess.foundActionsCapability, PulseClient.foundActionsCapability)
        XCTAssertEqual(PulseWidgetAccess.dismissCapability, PulseClient.dismissCapability)
        XCTAssertEqual(PulseWidgetAccess.restCapability, PulseClient.restCapability)
        XCTAssertEqual(PulseWidgetFeed.base, PulseClient.path)
        XCTAssertEqual(PulseWidgetKeychain.accessGroup, NotificationE2E.appGroup)
        XCTAssertEqual(PulseNotifications.widgetKind, ConduitWidgetKind.pulse)
    }

    /// The widget's Do it sends once per card and dashboard at a time, and never on a row already sent.
    func testPulseWidgetDoItRunsOncePerCardAndDashboard() throws {
        let state = try appState()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PulseWidgetStore(directory: directory)
        state.pulseWidgetStoreOverride = store
        let dashboard = UUID(), other = UUID()
        let sent = PulseWidgetCard(id: 4, heading: "Promise", headline: "Sent", sentence: "", offersDone: true,
                                   offersDoIt: true, offersLater: true, sentAt: Date())
        try store.write(PulseWidgetSnapshot(dashboardID: dashboard, appLanguage: "en", cards: [sent], openCount: 1,
                                            nextLookAt: nil, quietUntil: nil))
        // A row the widget shows as sent sends nothing; on another dashboard that card id is another card.
        XCTAssertFalse(state.beginPulseWidgetDoIt(card: 4, dashboardID: dashboard))
        XCTAssertTrue(state.beginPulseWidgetDoIt(card: 4, dashboardID: other))
        // A second press while the first sends is refused, on that dashboard only.
        XCTAssertTrue(state.beginPulseWidgetDoIt(card: 5, dashboardID: dashboard))
        XCTAssertFalse(state.beginPulseWidgetDoIt(card: 5, dashboardID: dashboard))
        XCTAssertTrue(state.beginPulseWidgetDoIt(card: 5, dashboardID: other))
        state.pulseWidgetDoItsRunning.remove(PulseWidgetLink(dashboardID: dashboard, card: 5))
        XCTAssertTrue(state.beginPulseWidgetDoIt(card: 5, dashboardID: dashboard))
    }

    /// A Do it from no chat starts a chat named for the card, not "Shortcut: …".
    func testShortcutSendNamesANewChatAsAsked() async throws {
        var created: String?
        let backend = ShortcutSendBackend(
            connect: { _ in true },
            activeProfile: { "default" },
            createChat: { profile, title in
                created = title
                return VoiceThreadTarget(runtimeSessionID: "r1", storedSessionID: "s1", title: title, profile: profile)
            },
            resumeChat: { $0.runtimeSessionID },
            reopenChat: { $0.runtimeSessionID },
            submit: { _, _, _ in .accepted },
            liveSessions: { _ in [] },
            latestReply: { _ in nil }
        )
        var request = ShortcutSendRequest(text: "Pulse reminded me: renew it", chatName: nil, profile: "default",
                                          waitsForAnswer: false)
        request.newChatTitle = "Renew the insurance"
        let outcome = try await ShortcutSender(backend: backend).send(request, deadline: Date().addingTimeInterval(20))
        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(created, "Renew the insurance")
    }

    func testPulseLookRelativeStringFormatsSafelyUnderConcurrentAccess() async {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var expected: [Int: (String, String)] = [:]
        for offset in 0..<24 {
            let target = now.addingTimeInterval(Double(offset - 12) * 3600)
            let a = PulseLook.relativeString(for: target, relativeTo: now)
            let b = PulseLook.relativeString(from: DateComponents(day: offset - 12))
            XCTAssertFalse(a.isEmpty)
            XCTAssertFalse(b.isEmpty)
            expected[offset] = (a, b)
        }
        let results = await withTaskGroup(of: (Int, String, String).self) { group in
            for offset in 0..<24 {
                group.addTask {
                    let target = now.addingTimeInterval(Double(offset - 12) * 3600)
                    let a = PulseLook.relativeString(for: target, relativeTo: now)
                    let b = PulseLook.relativeString(from: DateComponents(day: offset - 12))
                    return (offset, a, b)
                }
            }
            var collected: [(Int, String, String)] = []
            for await item in group { collected.append(item) }
            return collected
        }
        XCTAssertEqual(results.count, 24)
        for (offset, a, b) in results {
            XCTAssertEqual(a, expected[offset]?.0, "concurrent relativeString(for:relativeTo:) mismatch for offset \(offset)")
            XCTAssertEqual(b, expected[offset]?.1, "concurrent relativeString(from:) mismatch for offset \(offset)")
        }
    }
}

/// Holds a bot list read until the test lets it go.
@MainActor
private final class PulseRosterGate {
    var holds = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func pass() async {
        guard holds else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func release() {
        holds = false
        let pending = waiting
        waiting.removeAll()
        pending.forEach { $0.resume() }
    }
}
