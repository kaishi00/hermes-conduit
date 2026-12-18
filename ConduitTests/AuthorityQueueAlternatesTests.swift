//
//  AuthorityQueueAlternatesTests.swift
//  ConduitTests
//
//  With During a response set to Queue, a queued message's menu offers the
//  setting's alternates for that one message, Steer and Interrupt, as the
//  desktop's dock does (desktop#2025, RyanC92).
//

import XCTest
@testable import Conduit

final class AuthorityQueueAlternatesTests: XCTestCase {
    func testQueueOffersSteerAndInterruptOnTheUsersOwnMessage() {
        let row = QueuedPrompt(admissionID: "a", text: "keep it short", status: .queued, sequence: 1)
        let offered = AuthorityQueueAlternates.offers(row, busyMode: .queue, replyRunning: true)
        XCTAssertTrue(offered.steer)
        XCTAssertTrue(offered.interrupt)
    }

    func testOtherBusyModesKeepSendNowAlone() {
        let row = QueuedPrompt(admissionID: "a", text: "keep it short", status: .queued, sequence: 1, canSendNow: true)
        for mode in [BusyInputMode.steer, .interrupt] {
            let offered = AuthorityQueueAlternates.offers(row, busyMode: mode, replyRunning: true)
            XCTAssertFalse(offered.steer)
            XCTAssertFalse(offered.interrupt)
        }
    }

    func testNoReplyRunningOffersNeither() {
        // A row held behind a cut-off turn, with no reply running, would only go to the back of the queue.
        let row = QueuedPrompt(admissionID: "a", text: "keep it short", status: .queued, sequence: 1, canSendNow: true)
        let offered = AuthorityQueueAlternates.offers(row, busyMode: .queue, replyRunning: false)
        XCTAssertFalse(offered.steer)
        XCTAssertFalse(offered.interrupt)
    }

    func testAnAutomatedRowOffersNeither() {
        let row = QueuedPrompt(admissionID: "a", text: "[IMPORTANT: results]", status: .queued, sequence: 1, automated: true)
        let offered = AuthorityQueueAlternates.offers(row, busyMode: .queue, replyRunning: true)
        XCTAssertFalse(offered.steer)
        XCTAssertFalse(offered.interrupt)
    }

    func testARowWithNoWordsOffersSteerOnlyWhereHermesSteersIt() {
        let files = QueuedPrompt(admissionID: "a", text: "@file:/tmp/a.png", status: .queued, sequence: 1)
        XCTAssertFalse(AuthorityQueueAlternates.offers(files, busyMode: .queue, replyRunning: true).steer)
        XCTAssertFalse(AuthorityQueueAlternates.offers(files, busyMode: .queue, replyRunning: true).interrupt)
        let steerable = QueuedPrompt(admissionID: "a", text: "@file:/tmp/a.png", status: .queued, sequence: 1, canSendNow: true)
        XCTAssertTrue(AuthorityQueueAlternates.offers(steerable, busyMode: .queue, replyRunning: true).steer)
        XCTAssertFalse(AuthorityQueueAlternates.offers(steerable, busyMode: .queue, replyRunning: true).interrupt)
    }

    func testTheWordsSentLeaveTheFilesBehindAsResendDoes() {
        let row = QueuedPrompt(admissionID: "a", text: "@file:/tmp/a.png\n\nLook at this", status: .queued, sequence: 1)
        XCTAssertEqual(AuthorityQueueAlternates.words(row), "Look at this")
    }
}
