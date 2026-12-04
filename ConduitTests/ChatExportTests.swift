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

    /// Copy Session Reference (desktop#1195): Hermes Desktop's
    /// `@session:<profile>/<id>`, with `default` for a row with no profile.
    func testTheSessionReferenceIsHermesFormatInTheChatsProfile() {
        XCTAssertEqual(SessionReference.string(sessionID: "20261204_abc", profile: "writer"), "@session:writer/20261204_abc")
        XCTAssertEqual(SessionReference.string(sessionID: "20261204_abc", profile: nil), "@session:default/20261204_abc")
        XCTAssertEqual(SessionReference.string(sessionID: "20261204_abc", profile: " "), "@session:default/20261204_abc")
    }

    /// One change or export at a time: while another chat's change runs, an
    /// export is refused with the same notice as Rename's, leaves that
    /// change's hold alone, and every chat's actions show as unavailable.
    @MainActor
    func testExportWaitsForAnotherChatsChange() async {
        let appState = AppState(loadSavedConnection: false)
        let session = SessionSummary(
            id: "export-me",
            alternateIds: [],
            title: "Export me",
            model: "test-model",
            updatedLabel: "now",
            profile: appState.activeProfile,
            source: .chat,
            isActive: false,
            isArchived: false
        )
        appState.sessionMutationID = "another-chat"
        XCTAssertTrue(appState.isSessionMutationInFlight)

        let exported = await appState.exportSession(session)

        XCTAssertFalse(exported)
        XCTAssertEqual(
            appState.pinSyncNotice?.message,
            "Wait for the current conversation change to finish, then try again."
        )
        XCTAssertEqual(appState.sessionMutationID, "another-chat")
    }
}
