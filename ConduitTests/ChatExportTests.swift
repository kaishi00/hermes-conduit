import XCTest
@testable import Conduit

/// Export Chat… (desktop issue 1069): Hermes' own export route, in the
/// chat's profile, saved under the chat's title as Conduit for desktop names it.
final class ChatExportTests: XCTestCase {
    func testTheExportIsHermesOwnRouteInTheChatsProfile() {
        XCTAssertEqual(ChatExport.path(sessionID: "20261202_abc", profile: "default"), "/api/sessions/20261202_abc/export")
        XCTAssertEqual(ChatExport.path(sessionID: "a/b", profile: "default"), "/api/sessions/a%2Fb/export")
        XCTAssertEqual(ChatExport.path(sessionID: "x", profile: "nahida"), "/api/sessions/x/export?profile=nahida")
    }

    func testTheFileIsNamedAfterTheChatsTitleSafely() {
        XCTAssertEqual(ChatExport.filename(title: "Fix the login bug", sessionID: "abc"), "Fix the login bug.json")
        XCTAssertEqual(ChatExport.filename(title: "a/b: \"c\"?", sessionID: "abc"), "a b c.json")
        XCTAssertEqual(ChatExport.filename(title: "  ...  ", sessionID: "20261202_abcdef12"), "Chat 20261202.json")
        XCTAssertEqual(ChatExport.filename(title: nil, sessionID: ""), "Chat export.json")
    }
}
