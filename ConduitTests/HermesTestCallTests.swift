//
//  HermesTestCallTests.swift
//  Conduit
//
//  Settings' Try a test call (plugin 0.239+): what the host's answer says,
//  how Settings words where it went or stopped, and a development build
//  told apart from a TestFlight one.
//

import XCTest
@testable import Conduit

final class HermesTestCallTests: XCTestCase {
    private func parse(_ test: [String: Any]) -> HermesTestCallResult? {
        HermesTestCallResult.parse(["ok": true, "test": test])
    }

    func testTheHostsAnswerIsRead() throws {
        let result = try XCTUnwrap(parse(["outcome": "rang", "device": ["installation": "2c98a778", "name": "Ul'dah"], "watch": false]))
        XCTAssertEqual(result.outcome, .rang)
        XCTAssertEqual(result.deviceName, "Ul'dah")
        XCTAssertEqual(result.deviceInstallation, "2c98a778")
        XCTAssertTrue(result.rang)

        let refused = try XCTUnwrap(parse(["outcome": "not_rung", "ring_refused": "BadDeviceToken"]))
        XCTAssertEqual(refused.ringRefused, "BadDeviceToken")
        XCTAssertFalse(refused.rang)
        XCTAssertNil(parse(["outcome": "something new"]), "an outcome this build doesn't know isn't guessed at")
        XCTAssertNil(HermesTestCallResult.parse(["ok": false]))
        XCTAssertNil(parse(["outcome": "not_rung", "ring_refused": "two\nlines"])?.ringRefused, "only a word the relay sent is shown")
    }

    func testARingHereAndARingElsewhereReadDifferently() throws {
        let result = try XCTUnwrap(parse(["outcome": "rang", "device": ["installation": "2c98a778", "name": "Ul'dah"]]))
        XCTAssertTrue(result.wentHere(thisInstallationID: "2C98A778-1111-2222-3333-444455556666"))
        XCTAssertFalse(result.wentHere(thisInstallationID: "b56ce5ec-1111-2222-3333-444455556666"))
        XCTAssertFalse(result.wentHere(thisInstallationID: nil))
        let here = result.message(thisInstallationID: "2c98a778-1111", developmentBuild: false)
        let elsewhere = result.message(thisInstallationID: "b56ce5ec-1111", developmentBuild: false)
        XCTAssertNotEqual(here, elsewhere)
        XCTAssertTrue(elsewhere.contains("Ul'dah"), "a ring elsewhere names the device")
    }

    func testEachStopSaysWhy() {
        let answers: [[String: Any]] = [
            ["outcome": "not_rung", "ring_refused": "BadDeviceToken", "device": ["name": "Gridania"]],
            ["outcome": "not_rung", "ring_refused": "no_ring_token"],
            ["outcome": "not_rung", "ring_refused": "Unregistered"],
            ["outcome": "muted"],
            ["outcome": "apple_refused", "reason": "BadDeviceToken"],
            ["outcome": "refused"],
            ["outcome": "blocked"],
            ["outcome": "relay_failed"],
            ["outcome": "computer"],
            ["outcome": "nowhere"],
        ]
        let messages = answers.map { parse($0)?.message(thisInstallationID: nil, developmentBuild: false) }
        XCTAssertEqual(Set(messages.compactMap { $0 }).count, messages.count, "every stop reads differently")
        XCTAssertTrue(messages[0]?.contains("Gridania") == true)
        XCTAssertTrue(messages[0]?.contains("TestFlight") == true, "a development build's token says to install TestFlight")
        XCTAssertTrue(messages[2]?.contains("Unregistered") == true, "Apple's other reasons are named")
    }

    func testAnOlderRelaysSilenceOnThisDevelopmentBuildBlamesTheBuild() throws {
        let result = try XCTUnwrap(parse(["outcome": "not_rung", "device": ["installation": "b56ce5ec", "name": "Gridania"]]))
        XCTAssertTrue(result.message(thisInstallationID: "b56ce5ec-1", developmentBuild: true).contains("TestFlight"))
        XCTAssertFalse(result.message(thisInstallationID: "b56ce5ec-1", developmentBuild: false).contains("TestFlight"))
    }

    func testADevelopmentProfileIsToldFromADistributionOne() {
        XCTAssertTrue(HermesTestCall.developmentProfile("<dict><key>aps-environment</key>\n\t<string>development</string></dict>"))
        XCTAssertFalse(HermesTestCall.developmentProfile("<dict><key>aps-environment</key><string>production</string></dict>"))
        XCTAssertFalse(HermesTestCall.developmentProfile(""))
    }

    func testTheSpokenLineNamesTheCaller() {
        XCTAssertTrue(HermesTestCall.spokenLine(callerName: "Furina").contains("Furina"))
    }

    func testTheTestCallsChatIsThePluginsReservedKey() {
        XCTAssertEqual(HermesTestCall.sessionID, "conduit-test-call")
    }

    func testATestCallIsToldFromAnOrdinaryOne() {
        let byCall = ConduitNotificationTarget(profile: nil, sessionId: "rt-1", type: HermesCallRequest.type,
                                               call: HermesCallRequest(id: "", kind: .done, title: nil, sessionIDs: ["conduit-test-call"]))
        let bySession = ConduitNotificationTarget(profile: nil, sessionId: "conduit-test-call", type: HermesCallRequest.type)
        let ordinary = ConduitNotificationTarget(profile: nil, sessionId: "st-1", type: HermesCallRequest.type,
                                                 call: HermesCallRequest(id: "", kind: .done, title: nil, sessionIDs: ["st-1"]))
        XCTAssertTrue(HermesTestCall.isTest(byCall))
        XCTAssertTrue(HermesTestCall.isTest(bySession))
        XCTAssertFalse(HermesTestCall.isTest(ordinary))
        XCTAssertFalse(HermesTestCall.isTest(nil))
    }

    func testAFailedRingIsToldFromAnUnreadableAnswer() {
        XCTAssertEqual(HermesTestCallFailure(HermesCallsError.malformed), .notUnderstood)
        XCTAssertEqual(HermesTestCallFailure(NSError(domain: NSCocoaErrorDomain, code: 3840)), .notUnderstood, "a body that isn't JSON")
        XCTAssertEqual(HermesTestCallFailure(URLError(.notConnectedToInternet)), .unreachable)
        XCTAssertEqual(HermesTestCallFailure(NSError(domain: NSCocoaErrorDomain, code: 4)), .unreachable)
        XCTAssertEqual(HermesTestCallFailure(DashboardTicketBridgeError.signInRequired), .signInNeeded, "an expired sign-in isn't the connection")
        XCTAssertEqual(HermesTestCallFailure(DashboardTicketBridgeError.notReady), .unreachable)
    }

    func testAnAnswerThisBuildCantReadIsNotBlamedOnTheConnection() {
        XCTAssertNotEqual(HermesTestCallFailure.notUnderstood.message, HermesTestCallFailure.unreachable.message)
        XCTAssertEqual(HermesTestCallFailure.notUnderstood.message,
                       AppLocalization.string("Hermes answered in a way this version of Conduit doesn't understand. Update Conduit and try again.", table: .voice))
    }

    func testAnExpiredSignInIsNotBlamedOnTheConnection() {
        XCTAssertNotEqual(HermesTestCallFailure.signInNeeded.message, HermesTestCallFailure.unreachable.message)
        XCTAssertEqual(HermesTestCallFailure.signInNeeded.message,
                       AppLocalization.string("Your sign-in to this dashboard ran out, so nothing rang. Sign in again and try once more.", table: .voice))
    }
}
