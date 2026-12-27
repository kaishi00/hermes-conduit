//
//  HermesTestCallEndsTests.swift
//  Conduit
//
//  Issue 4051: a test call (Settings' Try a test call), missed or
//  declined, leaves no missed call and tells Hermes nothing, on every way
//  it can end. An ordinary call on the same paths does both, so each check
//  reaches the gate it means to.
//

import CallKit
import XCTest
@testable import Conduit

@MainActor
final class HermesTestCallEndsTests: XCTestCase {
    private let testCall = ConduitNotificationTarget(
        profile: nil, sessionId: "rt-1", type: HermesCallRequest.type,
        call: HermesCallRequest(id: "test-call-1", kind: .done, title: nil, sessionIDs: [HermesTestCall.sessionID])
    )
    private let ordinaryCall = ConduitNotificationTarget(
        profile: nil, sessionId: "st-1", type: HermesCallRequest.type,
        call: HermesCallRequest(id: "call-1", kind: .done, title: nil, sessionIDs: ["st-1"])
    )

    private func calls() -> HermesNativeCalls {
        let calls = HermesNativeCalls()
        calls.endsForTesting = .init()
        return calls
    }

    /// Runs one way of ending for a test call and an ordinary one, and
    /// returns what each left: (notices, outcomes).
    private func ends(
        _ end: (HermesNativeCalls, ConduitNotificationTarget) -> Void
    ) -> (test: (Int, Int), ordinary: (Int, Int)) {
        let test = calls()
        end(test, testCall)
        let ordinary = calls()
        end(ordinary, ordinaryCall)
        return ((test.endsForTesting?.notices.count ?? -1, test.endsForTesting?.outcomes.count ?? -1),
                (ordinary.endsForTesting?.notices.count ?? -1, ordinary.endsForTesting?.outcomes.count ?? -1))
    }

    func testTheTargetsAreToldApart() {
        XCTAssertTrue(HermesTestCall.isTest(testCall))
        XCTAssertFalse(HermesTestCall.isTest(ordinaryCall))
    }

    func testADeclinedTestCallLeavesNothing() {
        let result = ends { calls, target in calls.declineForTesting(calls.ringForTesting(target)) }
        XCTAssertTrue(result.test == (0, 0), "test call left \(result.test)")
        XCTAssertTrue(result.ordinary == (1, 1), "ordinary call left \(result.ordinary)")
    }

    func testATestCallEndedByACallKitResetLeavesNothing() {
        let result = ends { calls, target in
            _ = calls.ringForTesting(target)
            calls.resetForTesting()
        }
        XCTAssertTrue(result.test == (0, 0), "test call left \(result.test)")
        XCTAssertTrue(result.ordinary == (1, 1), "ordinary call left \(result.ordinary)")
    }

    func testATestCallThatRangOutLeavesNothing() {
        let result = ends { calls, target in
            calls.finishForTesting(calls.ringForTesting(target), reason: .unanswered, notice: .missed)
        }
        XCTAssertTrue(result.test == (0, 0), "test call left \(result.test)")
        XCTAssertTrue(result.ordinary == (1, 1), "ordinary call left \(result.ordinary)")
    }

    func testATestCallThatCameWhileBusyLeavesNothing() {
        let result = ends { calls, target in calls.endedAtOnceForTesting(.endAtOnce(.busy), target: target) }
        XCTAssertTrue(result.test == (0, 0), "test call left \(result.test)")
        XCTAssertTrue(result.ordinary.0 == 1, "ordinary call left \(result.ordinary)")
    }

    func testATestCallThatCameLateLeavesNothing() {
        let result = ends { calls, target in calls.endedAtOnceForTesting(.endAtOnce(.missed), target: target) }
        XCTAssertTrue(result.test == (0, 0), "test call left \(result.test)")
        XCTAssertTrue(result.ordinary == (1, 1), "ordinary call left \(result.ordinary)")
    }

    func testATestCallCallKitRefusedLeavesNothing() {
        let refusal = CXErrorCodeIncomingCallError(.unknown)
        let result = ends { calls, target in calls.refusedForTesting(.ring, target: target, error: refusal) }
        XCTAssertTrue(result.test == (0, 0), "test call left \(result.test)")
        XCTAssertTrue(result.ordinary == (1, 1), "ordinary call left \(result.ordinary)")
    }

    /// Issue 5499: a push that wasn't going to ring is reported in the
    /// background too, so a Focus can filter it: its notice stays.
    func testAFocusSilencesARingButKeepsTheNoticeOfOneThatWasNeverToRing() {
        let silenced = CXErrorCodeIncomingCallError(.filteredByDoNotDisturb)
        let ring = ends { calls, target in calls.refusedForTesting(.ring, target: target, error: silenced) }
        XCTAssertTrue(ring.ordinary == (0, 1), "ring left \(ring.ordinary)")
        let late = ends { calls, target in calls.refusedForTesting(.endAtOnce(.missed), target: target, error: silenced) }
        XCTAssertTrue(late.ordinary == (1, 1), "late call left \(late.ordinary)")
        XCTAssertTrue(late.test == (0, 0), "test call left \(late.test)")
    }
}
