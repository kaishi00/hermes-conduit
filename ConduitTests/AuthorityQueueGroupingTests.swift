//
//  AuthorityQueueGroupingTests.swift
//  ConduitTests
//
//  The queue dock tells the user's own waiting messages from the ones the
//  gateway queued, and folds a run of automated rows with the same words
//  into one entry with its count, every row kept and in line order
//  (Abdullah's report, 2026-12-10).
//

import XCTest
@testable import Conduit

final class AuthorityQueueGroupingTests: XCTestCase {
    private let goal = "[Continuing toward your standing goal]\nGoal: ship it"

    func testHermesSaysWhichRowsTheGatewayQueued() {
        let rows = QueuedPrompt.list(from: .array([
            .object(["admission_id": .string("a1"), "status": .string("queued"), "text": .string("mine"), "sequence": .number(1)]),
            .object(["admission_id": .string("a2"), "status": .string("queued"), "text": .string("[IMPORTANT: 3 background process results]"),
                     "automation": .bool(true), "sequence": .number(2)]),
            .object(["admission_id": .string("a3"), "status": .string("queued"), "text": .string("pulse"),
                     "display_kind": .string("hidden"), "sequence": .number(3)]),
            // A Hermes before `automation`: a goal's continuation is told by its words.
            .object(["admission_id": .string("a4"), "status": .string("queued"), "text": .string(goal), "sequence": .number(4)]),
            // Hermes says it's the user's: pasted goal words stay theirs.
            .object(["admission_id": .string("a5"), "status": .string("queued"), "text": .string(goal),
                     "automation": .bool(false), "sequence": .number(5)])
        ]))
        XCTAssertEqual(rows?.map(\.automated), [false, true, true, true, false])
    }

    func testARunOfTheSameAutomatedWordsFoldsAndKeepsEveryRowInOrder() {
        let rows = [
            QueuedPrompt(admissionID: "b", text: "[IMPORTANT: results]", status: .queued, sequence: 1, automated: true),
            QueuedPrompt(admissionID: "c1", text: goal, status: .queued, sequence: 2),
            QueuedPrompt(admissionID: "c2", text: goal, status: .queued, sequence: 3),
            QueuedPrompt(admissionID: "c3", text: goal, status: .queued, sequence: 4),
            QueuedPrompt(admissionID: "u", text: "mine", status: .queued, sequence: 5),
            QueuedPrompt(admissionID: "c4", text: goal, status: .queued, sequence: 6)
        ]
        let groups = QueuedPromptGroup.grouped(rows)
        XCTAssertEqual(groups.map(\.count), [1, 3, 1, 1])
        XCTAssertEqual(groups.flatMap { $0.rows.map(\.admissionID) }, ["b", "c1", "c2", "c3", "u", "c4"])
        XCTAssertEqual(groups[1].id, "c1")
    }

    func testTheUsersOwnRepeatsNeverFold() {
        let rows = [
            QueuedPrompt(admissionID: "u1", text: "again", status: .queued, sequence: 1),
            QueuedPrompt(admissionID: "u2", text: "again", status: .queued, sequence: 2)
        ]
        XCTAssertEqual(QueuedPromptGroup.grouped(rows).map(\.count), [1, 1])
    }

    /// Read in the source language, whatever the simulator's.
    func testTheSummaryCountsYoursAndAutomated() {
        let defaults = UserDefaults.standard
        let previous = defaults.string(forKey: AppLanguageStore.defaultsKey)
        defaults.set(AppLanguage.source.rawValue, forKey: AppLanguageStore.defaultsKey)
        defer {
            if let previous {
                defaults.set(previous, forKey: AppLanguageStore.defaultsKey)
            } else {
                defaults.removeObject(forKey: AppLanguageStore.defaultsKey)
            }
        }
        let mine = QueuedPrompt(admissionID: "u", text: "mine", status: .queued)
        let auto = QueuedPrompt(admissionID: "g", text: goal, status: .queued)
        XCTAssertEqual(AuthorityQueueText.counts([mine, mine]), "2")
        XCTAssertEqual(AuthorityQueueText.counts([mine, auto, auto]), "Yours: 1 · Automated: 2")
        XCTAssertEqual(AuthorityQueueText.counts([auto]), "Automated: 1")
    }
}
