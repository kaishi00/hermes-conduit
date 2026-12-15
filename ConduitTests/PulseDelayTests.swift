//
//  PulseDelayTests.swift
//  Conduit
//
//  Not now's +30 minutes: offered only by a plugin that reports
//  `pulse_half_hour` (with `pulse_rest`), every other choice as before,
//  and an Undo bar that says what was chosen, not the day the time lands on.
//

import XCTest
@testable import Conduit

@MainActor
final class PulseDelayTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        return calendar
    }

    /// 2027-01-15 00:00 UTC.
    private let midnight = Date(timeIntervalSince1970: 1_799_971_200)

    private func appState() throws -> AppState {
        let suite = "PulseDelayTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return AppState(defaults: defaults, loadSavedConnection: false, clearSessionPresentationCache: {})
    }

    private func json(_ text: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    func testTheCapabilityNameIsThePlugins() {
        XCTAssertEqual(PulseClient.halfHourCapability, "pulse_half_hour")
        XCTAssertEqual(PulseRest.halfHour.rawValue, "half_hour")
        XCTAssertNotEqual(PulseClient.halfHourCapability, PulseClient.restCapability)
    }

    func testTheDefaultChoicesAreTheOnesFromBefore() throws {
        // timedRests and a call that doesn't ask for it never carry +30 minutes.
        XCTAssertEqual(PulseRest.timedRests.map(\.rawValue), ["later_today", "tomorrow", "next_week"])
        XCTAssertEqual(PulseRest.allCases.count, 4, "every rest, the half hour included")
        XCTAssertTrue(PulseRest.allCases.contains(.halfHour))
        let night = PulseNight(start: 22 * 60, end: 7 * 60)
        for (hour, minute) in [(0, 0), (2, 0), (10, 0), (21, 29), (21, 30), (23, 0)] {
            let now = midnight.addingTimeInterval(Double(hour * 3600 + minute * 60))
            let before = PulseRest.choices(now: now, night: night, calendar: calendar)
            XCTAssertFalse(before.contains(.halfHour), "\(hour):\(minute)")
            XCTAssertEqual(PulseRest.choices(now: now, night: night, halfHour: false, calendar: calendar), before)
        }
    }

    func testHalfHourComesFirstAtAnyHourAndLeavesTheOtherTimesAsTheyWere() throws {
        let night = PulseNight(start: 22 * 60, end: 7 * 60)
        for (hour, minute) in [(0, 0), (2, 0), (10, 0), (21, 29), (21, 30), (22, 0), (23, 0), (23, 50)] {
            let now = midnight.addingTimeInterval(Double(hour * 3600 + minute * 60))
            let without = PulseRest.choices(now: now, night: night, calendar: calendar)
            let with = PulseRest.choices(now: now, night: night, halfHour: true, calendar: calendar)
            XCTAssertEqual(with.first, .halfHour, "\(hour):\(minute)")
            XCTAssertEqual(Array(with.dropFirst()), without, "\(hour):\(minute)")
        }
        // Where later today isn't offered any more, +30 minutes still is: it isn't bound by 23:00 or the night.
        let late = midnight.addingTimeInterval(23 * 3600 + 20 * 60)
        XCTAssertEqual(PulseRest.choices(now: late, halfHour: true, calendar: calendar),
                       [.halfHour, .tomorrow, .nextWeek])
    }

    func testOnlyAPluginThatReportsItIsOfferedHalfAnHour() throws {
        let state = try appState()
        let now = midnight.addingTimeInterval(10 * 3600)
        let choices = { state.pulseRestChoices(now: now, calendar: self.calendar) }
        // A plugin from before the capability, one that predates capabilities, and one that reports none.
        state.setNotifierPluginStateForTesting(.reported(version: "0.78.3", capabilities: [
            PulseClient.feedCapability, PulseClient.dismissCapability, PulseClient.restCapability
        ]))
        XCTAssertEqual(choices(), PulseRest.timedRests)
        state.setNotifierPluginStateForTesting(.predatesCapabilities)
        XCTAssertFalse(choices().contains(.halfHour))
        state.setNotifierPluginStateForTesting(.reported(version: "0.40.0", capabilities: []))
        XCTAssertFalse(choices().contains(.halfHour))
        // The half hour rides on the plugin's times: reported alone it offers nothing.
        state.setNotifierPluginStateForTesting(.reported(version: "0.253.0", capabilities: [
            PulseClient.feedCapability, PulseClient.halfHourCapability
        ]))
        XCTAssertFalse(choices().contains(.halfHour))
        // Both: +30 minutes, then the rest.
        state.setNotifierPluginStateForTesting(.reported(version: "0.253.0", capabilities: [
            PulseClient.feedCapability, PulseClient.dismissCapability, PulseClient.restCapability,
            PulseClient.halfHourCapability
        ]))
        XCTAssertEqual(choices(), [.halfHour] + PulseRest.timedRests)
    }

    func testDontBringItBackStaysForCardsWithoutDoneWhateverTheDialogOffers() throws {
        let state = try appState()
        let page = try XCTUnwrap(PulseFeedPage(json: json("""
        {"home_chat_id": "pulse_chat", "cards": [
          {"id": 3, "kind": "noticed", "topic": "promise", "item_id": 4, "level": "screen", "news": "Send the deck",
           "chat_id": "work"},
          {"id": 4, "kind": "report", "level": "screen", "news": "Here's your report.", "chat_id": "pulse_chat"}
        ]}
        """)))
        let owed = page.cards[0], report = page.cards[1]
        for capabilities in [
            [PulseClient.feedCapability, PulseClient.doneCapability, PulseClient.dismissCapability,
             PulseClient.restCapability],
            [PulseClient.feedCapability, PulseClient.doneCapability, PulseClient.dismissCapability,
             PulseClient.restCapability, PulseClient.halfHourCapability],
        ] {
            state.setNotifierPluginStateForTesting(.reported(version: "0.253.0", capabilities: Set(capabilities)))
            state.applyPulseFeed(page)
            // Done's card (a remembered thing) keeps no "Don't bring it back"; a whole report keeps it.
            XCTAssertTrue(state.canMarkPulseCardDone(owed))
            XCTAssertFalse(state.canPutPulseCardAwayForGood(owed), "\(capabilities)")
            XCTAssertFalse(state.canMarkPulseCardDone(report))
            XCTAssertTrue(state.canPutPulseCardAwayForGood(report), "\(capabilities)")
        }
    }

    func testTheRequestNamesHalfHourAndTheAnswerCarriesItsTime() async throws {
        var calls: [(path: String, body: [String: Any]?)] = []
        let client = PulseClient { path, _, body in
            calls.append((path, body))
            return ["ok": true, "changed": true, "rest_until": 1_799_973_000]
        }
        let answer = try await client.dismiss(card: 4, dismissed: true, until: .halfHour)
        XCTAssertEqual(calls.first?.body?["until"] as? String, "half_hour")
        XCTAssertEqual(answer, PulseDismissal(changed: true, restUntil: Date(timeIntervalSince1970: 1_799_973_000)))
        // A plain Not now, and Undo, send no time.
        _ = try await client.dismiss(card: 4, dismissed: true)
        _ = try await client.dismiss(card: 4, dismissed: false)
        XCTAssertNil(calls[1].body?["until"])
        XCTAssertNil(calls[2].body?["until"])
    }

    func testTheUndoBarSaysWhatWasChosenNotTheDayItLandsOn() throws {
        let late = midnight.addingTimeInterval(23 * 3600 + 50 * 60)  // 23:50: +30 minutes is 00:20 tomorrow
        let back = late.addingTimeInterval(30 * 60)
        // The day-based reading would call it tomorrow's: wrong for what the user chose.
        XCTAssertEqual(PulseRest.returning(back, now: late, calendar: calendar), .tomorrow)
        let message = PulseRest.undoMessage(chosen: .halfHour, back: back, now: late, calendar: calendar)
        XCTAssertEqual(message, PulseRest.halfHour.undoMessage)
        XCTAssertNotEqual(message, PulseRest.tomorrow.undoMessage)
        // The same in the day: it never says later today either.
        let noon = midnight.addingTimeInterval(12 * 3600)
        XCTAssertEqual(PulseRest.undoMessage(chosen: .halfHour, back: noon.addingTimeInterval(1800), now: noon,
                                             calendar: calendar), PulseRest.halfHour.undoMessage)
        // Every other time, and Wrong time's (nothing chosen), says the time the plugin set, as before.
        XCTAssertEqual(PulseRest.undoMessage(chosen: nil, back: back, now: late, calendar: calendar),
                       PulseRest.tomorrow.undoMessage)
        XCTAssertEqual(PulseRest.undoMessage(chosen: .laterToday, back: back, now: late, calendar: calendar),
                       PulseRest.tomorrow.undoMessage)  // later today asked for at 23:50 comes back tomorrow
        XCTAssertEqual(PulseRest.undoMessage(chosen: .nextWeek, back: noon.addingTimeInterval(7 * 86_400), now: noon,
                                             calendar: calendar), PulseRest.nextWeek.undoMessage)
    }

    func testTheClearedRowStaysTrueAcrossMidnight() throws {
        let late = midnight.addingTimeInterval(23 * 3600 + 50 * 60)
        let back = late.addingTimeInterval(30 * 60)
        // The row names the day it falls on: after midnight that is tomorrow, in the language of the host.
        XCTAssertEqual(PulseRest.backText(back, now: late, calendar: calendar),
                       AppLocalization.string("Back tomorrow", table: .pulse))
        let early = midnight.addingTimeInterval(10 * 3600)
        XCTAssertEqual(PulseRest.backText(early.addingTimeInterval(1800), now: early, calendar: calendar),
                       AppLocalization.string("Back later today", table: .pulse))
    }

    // Issue 4566: read the strings file itself, so a missing key fails
    // (the lookup alone hands the key back when it's missing).
    func testTheNewWordsAreInThePulseTable() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Conduit/Strings/Pulse.xcstrings")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let strings = try XCTUnwrap(json["strings"] as? [String: Any])
        for key in ["+30 minutes", "Put off for 30 minutes. It comes back as new then."] {
            XCTAssertNotNil(strings[key], key)
        }
        XCTAssertFalse(PulseRest.halfHour.title.contains("%@"))
    }
}
