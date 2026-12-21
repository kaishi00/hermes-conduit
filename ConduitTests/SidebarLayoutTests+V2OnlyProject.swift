//
//  SidebarLayoutTests+V2OnlyProject.swift
//  Conduit
//
//  Chats › Projects opening its only project by itself
//  (V2OnlyProjectOpening): which project may open, and the latch that
//  opens it once for each time Projects shows a dashboard's and profile's
//  list. In an extension of SidebarLayoutTests, so the test planner sees
//  no new class.
//

import XCTest
@testable import Conduit

extension SidebarLayoutTests {
    private func onlyProjectRow(_ id: String) -> ProjectSummary {
        ProjectSummary(id: id, title: id, isHome: id == "home", sessionCount: 0, previewSessions: [])
    }

    func testOnlyProjectNeedsExactlyOneProjectReadFromHermes() {
        let home = onlyProjectRow("home")
        XCTAssertEqual(V2OnlyProjectOpening.project(in: [home], loading: false, readFromHermes: true), home)
        XCTAssertNil(V2OnlyProjectOpening.project(in: [home, onlyProjectRow("work")], loading: false, readFromHermes: true))
        XCTAssertNil(V2OnlyProjectOpening.project(in: [], loading: false, readFromHermes: true))
        // Still loading, or the saved list's seed / a failed refresh's kept rows.
        XCTAssertNil(V2OnlyProjectOpening.project(in: [home], loading: true, readFromHermes: true))
        XCTAssertNil(V2OnlyProjectOpening.project(in: [home], loading: false, readFromHermes: false))
    }

    func testOnlyProjectOpensOnceUntilProjectsShowsAgain() {
        var latch = V2OnlyProjectOpening()
        XCTAssertTrue(latch.opens(scope: "a", isShown: true, onPhoneUnsplit: true, switching: false))
        // Back to the list: it stays.
        XCTAssertFalse(latch.opens(scope: "a", isShown: true, onPhoneUnsplit: true, switching: false))
        latch.scopeChanged(to: "a")
        XCTAssertFalse(latch.opens(scope: "a", isShown: true, onPhoneUnsplit: true, switching: false))
        // Projects hidden and shown again.
        latch.projectsHidden()
        XCTAssertTrue(latch.opens(scope: "a", isShown: true, onPhoneUnsplit: true, switching: false))
    }

    /// A → B (several projects, nothing opens) → A opens A's again.
    func testOnlyProjectOpensAgainAfterAnotherScopeListed() {
        var latch = V2OnlyProjectOpening()
        XCTAssertTrue(latch.opens(scope: "a", isShown: true, onPhoneUnsplit: true, switching: false))
        latch.scopeChanged(to: "b")
        latch.scopeChanged(to: "a")
        XCTAssertTrue(latch.opens(scope: "a", isShown: true, onPhoneUnsplit: true, switching: false))
    }

    func testOnlyProjectNeverOpensSplitCoveredOrMidSwitch() {
        var latch = V2OnlyProjectOpening()
        XCTAssertFalse(latch.opens(scope: "a", isShown: false, onPhoneUnsplit: true, switching: false))
        XCTAssertFalse(latch.opens(scope: "a", isShown: true, onPhoneUnsplit: false, switching: false))
        XCTAssertFalse(latch.opens(scope: "a", isShown: true, onPhoneUnsplit: true, switching: true))
        // None of those used the visit up.
        XCTAssertNil(latch.openedFor)
        XCTAssertTrue(latch.opens(scope: "a", isShown: true, onPhoneUnsplit: true, switching: false))
    }
}
