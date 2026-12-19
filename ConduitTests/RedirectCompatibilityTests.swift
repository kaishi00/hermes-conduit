import XCTest
@testable import Conduit

/// Interrupt sends `session.redirect`; a Hermes without it must fall back to
/// `session.interrupt` + `prompt.submit` instead of showing an error.
final class RedirectCompatibilityTests: XCTestCase {
    func testTuiGatewayUnknownMethodFallsBack() {
        // tui_gateway/server.py: _err(rid, -32601, f"unknown method: {method}")
        XCTAssertTrue(AppState.isUnsupportedRedirect(code: -32601, message: "unknown method: session.redirect"))
        XCTAssertTrue(AppState.isUnsupportedRedirect(code: nil, message: "unknown method: session.redirect"))
    }

    func testKnownUnsupportedShapesStillFallBack() {
        XCTAssertTrue(AppState.isUnsupportedRedirect(code: 4010, message: "anything"))
        XCTAssertTrue(AppState.isUnsupportedRedirect(code: nil, message: "Method not found"))
        XCTAssertTrue(AppState.isUnsupportedRedirect(code: nil, message: "this gateway does not support active-turn redirect"))
    }

    func testOtherFailuresAreNotTreatedAsUnsupported() {
        XCTAssertFalse(AppState.isUnsupportedRedirect(code: 4040, message: "session not found"))
        XCTAssertFalse(AppState.isUnsupportedRedirect(code: -32603, message: "internal error"))
        // "Unknown method" counts only when it names session.redirect.
        XCTAssertFalse(AppState.isUnsupportedRedirect(code: nil, message: "unknown method: prompt.submit"))
        XCTAssertFalse(AppState.isUnsupportedRedirect(code: 4001, message: "permission_denied", reason: "permission_denied"))
        XCTAssertFalse(AppState.isUnsupportedRedirect(code: 4001, message: "not_found", reason: "not_found"))
        XCTAssertFalse(AppState.isUnsupportedRedirect(code: 4001, message: "stale_generation", reason: "stale_generation"))
    }

    /// Session authority refusals where `session.redirect` cannot take the
    /// message in place (`execution_not_ready` in the build/startup window,
    /// `unsupported_control` on managed workers) fall back to interrupt + send.
    func testSessionAuthorityRedirectRefusalsFallBack() {
        XCTAssertTrue(AppState.isUnsupportedRedirect(code: 4001, message: "execution_not_ready", reason: "execution_not_ready"))
        XCTAssertTrue(AppState.isUnsupportedRedirect(code: 4001, message: "unsupported_control", reason: "unsupported_control"))
        XCTAssertTrue(AppState.isUnsupportedRedirect(code: 4001, message: "Agent is starting", reason: "execution_not_ready"))
        XCTAssertTrue(AppState.isUnsupportedRedirect(code: nil, message: "unsupported_control"))
        XCTAssertTrue(AppState.isUnsupportedRedirect(code: nil, message: "execution_not_ready"))
    }

    func testUnsupportedInterruptClassification() {
        XCTAssertTrue(AppState.isUnsupportedInterrupt(code: -32601, message: "unknown method: session.interrupt"))
        XCTAssertTrue(AppState.isUnsupportedInterrupt(code: 4010, message: "interrupt unsupported"))
        XCTAssertTrue(AppState.isUnsupportedInterrupt(code: 4001, message: "unsupported_control", reason: "unsupported_control"))
        XCTAssertTrue(AppState.isUnsupportedInterrupt(code: 4001, message: "execution_not_ready", reason: "execution_not_ready"))
        XCTAssertTrue(AppState.isUnsupportedInterrupt(code: nil, message: "Method not found"))
        XCTAssertTrue(AppState.isUnsupportedInterrupt(code: nil, message: "unknown method: session.interrupt"))
        XCTAssertFalse(AppState.isUnsupportedInterrupt(code: 4040, message: "session not found"))
        XCTAssertFalse(AppState.isUnsupportedInterrupt(code: -32603, message: "internal error"))
        XCTAssertFalse(AppState.isUnsupportedInterrupt(code: 4001, message: "permission_denied", reason: "permission_denied"))
        XCTAssertFalse(AppState.isUnsupportedInterrupt(code: nil, message: "unknown method: prompt.submit"))
    }

    /// #1076: a gateway without session.steer lets an addition redirect.
    func testGatewayWithoutSteerFallsBack() {
        XCTAssertTrue(AppState.isUnsupportedSteer(code: -32601, message: "unknown method: session.steer"))
        XCTAssertTrue(AppState.isUnsupportedSteer(code: nil, message: "unknown method: session.steer"))
        XCTAssertTrue(AppState.isUnsupportedSteer(code: nil, message: "Method not found"))
        XCTAssertFalse(AppState.isUnsupportedSteer(code: 4040, message: "session not found"))
        XCTAssertFalse(AppState.isUnsupportedSteer(code: nil, message: "unknown method: session.redirect"))
    }
}
