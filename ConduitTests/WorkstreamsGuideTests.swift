import SwiftUI
import UIKit
import XCTest
@testable import Conduit

/// The Workstreams guide in the chat (WorkstreamsGuide, DiscoveryGuide):
/// when it comes up, how a first try goes on, and what it leaves alone.
@MainActor
final class WorkstreamsGuideTests: XCTestCase {
    private typealias Rules = WorkstreamsGuideRules
    private var defaults: UserDefaults!
    private let suite = "workstreams-guide"

    override func setUp() async throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    private func row(_ ref: String, _ more: [String: Any] = [:]) -> [String: Any] {
        ["ref": ref, "kind": "workstream", "status": "running", "title": ref, "session_id": "s-\(ref)"].merging(more) { $1 }
    }

    private func snapshot(_ rows: [[String: Any]] = [], _ more: [String: Any] = [:]) throws -> BotWorkSnapshot {
        let answer: [String: Any] = ["ok": true, "policy": "lookups", "bot": "Herta", "work": rows].merging(more) { $1 }
        return try XCTUnwrap(BotWorkSnapshot(response: answer, profile: "herta"))
    }

    private func progress(_ step: WorkstreamsGuideProgress.Step, known: [String] = ["W1"]) -> WorkstreamsGuideProgress {
        WorkstreamsGuideProgress(step: step, dashboardID: nil, profile: "herta", known: known)
    }

    func testItOffersItselfOnlyWhereHermesSaysTheBotNeverRanOne() throws {
        XCTAssertFalse(Rules.neverUsed(nil), "nothing is known yet")
        XCTAssertTrue(Rules.neverUsed(try snapshot()))
        XCTAssertFalse(Rules.neverUsed(try snapshot([row("W1")])))
        XCTAssertFalse(Rules.neverUsed(try snapshot([], ["resolved_count": 2])))
        XCTAssertFalse(Rules.neverUsed(try snapshot([], ["workstream_sessions": ["s-W1"]])))
        XCTAssertFalse(Rules.neverUsed(try snapshot([], ["policy": "off"])))
        var kept = try snapshot()
        kept.isKept = true
        XCTAssertFalse(Rules.neverUsed(kept), "the phone's copy says nothing yet")
    }

    func testATryCountsOnlyWhatItStarted() throws {
        let items = try snapshot([row("W10"), row("W2"), row("W1"), row("W3", ["from_call": "phone"]), row("A4", ["kind": "ask_out"])]).items
        XCTAssertEqual(Rules.started(items, since: ["W1"]).map(\.ref), ["W2", "W10"])
    }

    func testATryGoesOnByThatWorkAndNeverBack() throws {
        let one = try snapshot([row("W1")]).items
        let two = try snapshot([row("W1"), row("W2")]).items
        let three = try snapshot([row("W1"), row("W2"), row("W3")]).items
        XCTAssertEqual(Rules.step(after: progress(.ask), items: one), .ask)
        XCTAssertEqual(Rules.step(after: progress(.ask), items: two), .askAgain)
        XCTAssertEqual(Rules.step(after: progress(.ask), items: three), .open)
        XCTAssertEqual(Rules.step(after: progress(.askAgain), items: one), .askAgain)
        XCTAssertEqual(Rules.step(after: progress(.open), items: one), .open)
        // Asked for again, it's at the step the work it has now is at.
        XCTAssertEqual(Rules.resumed(progress(.open), items: three), .open)
        XCTAssertEqual(Rules.resumed(progress(.open), items: two), .askAgain)
        XCTAssertEqual(Rules.resumed(progress(.open), items: one), .ask)
        XCTAssertEqual(Rules.resumed(progress(.setup), items: []), .setup)
        XCTAssertEqual(Rules.resumed(progress(.done), items: []), .teaser)
    }

    func testGoingBackIntoOneOfItsOwnEndsTheTry() {
        let guides = DiscoveryGuides(defaults: defaults)
        guides.keep(progress(.open))
        guides.noteOpened("W1", of: "herta", on: nil)
        guides.noteOpened("W2", of: "furina", on: nil)
        guides.noteOpened("W2", of: "herta", on: UUID())
        XCTAssertEqual(guides.progress?.step, .open, "older work, another bot's and another dashboard's don't count")
        guides.noteOpened("W2", of: "herta", on: nil)
        XCTAssertEqual(guides.progress?.step, .done)
        XCTAssertEqual(DiscoveryGuides(defaults: defaults).progress?.step, .done, "kept between runs")

        var away = progress(.open)
        away.isActive = false
        guides.keep(away)
        guides.noteOpened("W2", of: "herta", on: nil)
        XCTAssertEqual(guides.progress?.step, .open, "one put away is left alone")
    }

    func testAnOldTryAndAnotherBotsDontComeUp() {
        let guides = DiscoveryGuides(defaults: defaults)
        guides.keep(progress(.setup))
        XCTAssertNotNil(guides.progress(with: "Herta", on: nil))
        XCTAssertNil(guides.progress(with: "furina", on: nil))
        XCTAssertNil(guides.progress(with: "herta", on: UUID()))
        XCTAssertNil(guides.progress(with: "herta", on: nil, now: Date().addingTimeInterval(WorkstreamsGuideProgress.lasts + 60)))
        XCTAssertFalse(guides.isDone)
        guides.finish()
        XCTAssertTrue(DiscoveryGuides(defaults: defaults).isDone, "it offers itself once")
    }

    /// The keyboard has the guide's room on a phone; where the field keeps
    /// focus nothing takes it, so it stays and the messages hold still.
    func testWhatTypingDoesToItsRoom() {
        XCTAssertEqual(Rules.room(typing: false, holdsDraft: false, keepsFocusAfterSend: false), .shown)
        XCTAssertEqual(Rules.room(typing: true, holdsDraft: false, keepsFocusAfterSend: false), .given)
        XCTAssertEqual(Rules.room(typing: true, holdsDraft: false, keepsFocusAfterSend: true), .held)
        XCTAssertEqual(Rules.room(typing: false, holdsDraft: true, keepsFocusAfterSend: false), .draft)
    }

    func testTheTipsWaitWhileAGuideIsOpen() {
        let queue = TipQueue()
        queue.setReady(HelperModelTip.id, true)
        XCTAssertTrue(queue.shows(HelperModelTip.id))
        queue.setGuideOpen(true)
        XCTAssertFalse(queue.shows(HelperModelTip.id))
        queue.setGuideOpen(false)
        XCTAssertTrue(queue.shows(HelperModelTip.id))
    }

    /// Two messages at two times: the second is sent while the first runs,
    /// and the first is back before the second.
    func testTheStoryKeepsItsTwoMessagesApart() {
        typealias Story = WorkstreamsStoryTime
        let first = Story.jobs[0], second = Story.jobs[1]
        XCTAssertGreaterThan(second.on, first.go)
        XCTAssertLessThan(second.on, first.back)
        XCTAssertLessThan(first.back, second.back)
        XCTAssertLessThan(Story.word.0, first.back, "the toast is changed while the plans go on")
        XCTAssertEqual(Story.stills.last, Story.end)
        let clock = WorkstreamsStoryClock()
        let start = Date()
        XCTAssertEqual(clock.time(at: start), 0)
        XCTAssertEqual(clock.time(at: start.addingTimeInterval(4)), 0.05, accuracy: 0.0001, "a late frame skips nothing")
    }
}
