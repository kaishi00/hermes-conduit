//
//  TurnElsewhereStandDownTests.swift
//  Conduit
//
//  Issues 4014 and 4011: what a send this device made does to the read
//  waiting for the message of a turn another device began, in the open
//  chat and in a kept chat alike (AppState.turnElsewhereStandDown).
//

import XCTest
@testable import Conduit

final class TurnElsewhereStandDownTests: XCTestCase {
    private let atSend = UUID()
    private let since = UUID()

    func testNoReadWaitingLeavesNothingToStop() {
        XCTAssertEqual(AppState.turnElsewhereStandDown(current: nil, pendingAtSend: atSend, newTurnAccepted: true, turnEnded: true), .keep)
    }

    func testANewTurnAcceptedStopsTheReadWaitingAtSend() {
        // Issue 4005: left to wake, it read the chat again mid-turn.
        XCTAssertEqual(AppState.turnElsewhereStandDown(current: atSend, pendingAtSend: atSend, newTurnAccepted: true, turnEnded: false), .cancel)
    }

    func testANewTurnAcceptedStopsAReadBegunWhileTheSendWasOnItsWay() {
        // Kept chat, queue mode: the turn before ended during the send and
        // the send's own turn start scheduled a read, which could draw the
        // send's message twice.
        XCTAssertEqual(AppState.turnElsewhereStandDown(current: since, pendingAtSend: atSend, newTurnAccepted: true, turnEnded: false), .cancel)
        XCTAssertEqual(AppState.turnElsewhereStandDown(current: since, pendingAtSend: nil, newTurnAccepted: true, turnEnded: false), .cancel)
    }

    func testARecoveryStopsTheReadWaitingAtSend() {
        XCTAssertEqual(AppState.turnElsewhereStandDown(current: atSend, pendingAtSend: atSend, newTurnAccepted: false, turnEnded: false), .cancel)
    }

    func testARecoveryLeavesAReadBegunSinceForAnotherDevicesTurn() {
        // Open chat, .acceptedRunning: this device's turn settled while the
        // probe waited, then another device began one.
        XCTAssertEqual(AppState.turnElsewhereStandDown(current: since, pendingAtSend: atSend, newTurnAccepted: false, turnEnded: false), .keep)
        XCTAssertEqual(AppState.turnElsewhereStandDown(current: since, pendingAtSend: nil, newTurnAccepted: false, turnEnded: true), .keep)
    }

    func testAReadWhoseTurnEndedIsReadAtTheNextIdleMomentInstead() {
        // Issue 4011: the other device's turn ended before this send was
        // accepted; its message comes in rather than waiting for a later read.
        XCTAssertEqual(AppState.turnElsewhereStandDown(current: atSend, pendingAtSend: atSend, newTurnAccepted: true, turnEnded: true), .cancelAndReadAtEnd)
        XCTAssertEqual(AppState.turnElsewhereStandDown(current: atSend, pendingAtSend: atSend, newTurnAccepted: false, turnEnded: true), .cancelAndReadAtEnd)
    }

    func testOnlyTheReadWaitingAtSendIsHandedOver() {
        // A read begun during the send is the send's own turn's: nothing of
        // another device's waits on it.
        XCTAssertEqual(AppState.turnElsewhereStandDown(current: since, pendingAtSend: atSend, newTurnAccepted: true, turnEnded: true), .cancel)
    }
}
