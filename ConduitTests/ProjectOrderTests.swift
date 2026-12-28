//
//  ProjectOrderTests.swift
//  ConduitTests
//
//  The Projects list's order (ProjectOrder): Recent by each project's
//  latest chat, Name, or Custom, Home first in each, kept and synced as
//  `projects.order`.
//

import XCTest
@testable import Conduit

final class ProjectOrderTests: XCTestCase {
    private func project(_ id: String, _ title: String, path: String? = nil, active: TimeInterval? = nil, home: Bool = false) -> ProjectSummary {
        ProjectSummary(id: id, title: title, primaryPath: path, isHome: home, sessionCount: 0, previewSessions: [], lastActive: active)
    }

    private lazy var home = project("__no_project__", "Home", home: true)
    private lazy var alpha = project("p_a", "alpha", path: "/srv/alpha", active: 100)
    private lazy var beta = project("p_b", "Beta", path: "/srv/beta/", active: 300)
    private lazy var gamma = project("p_c", "gamma", active: 200)
    private lazy var idle = project("p_d", "Delta")

    private func ids(_ projects: [ProjectSummary]) -> [String] { projects.map(\.id) }

    /// Recent is the default: Home, then the newest activity, then the ones with none by name.
    func testRecentPutsHomeThenNewestActivity() {
        let shown = ProjectOrder().arranged([alpha, idle, gamma, home, beta])
        XCTAssertEqual(ids(shown), ["__no_project__", "p_b", "p_c", "p_a", "p_d"])
    }

    /// Name sorts by title in any case, Home still first.
    func testNameSortsByTitleInAnyCase() {
        let shown = ProjectOrder(sort: .name).arranged([gamma, beta, home, idle, alpha])
        XCTAssertEqual(ids(shown), ["__no_project__", "p_a", "p_b", "p_d", "p_c"])
    }

    /// A first move picks Custom from the order on screen, so nothing else moves.
    func testAFirstMovePicksCustomFromTheShownOrder() {
        let order = ProjectOrder(sort: .name)
        let shown = order.arranged([home, alpha, beta, gamma, idle])
        let moved = order.moving(gamma, by: -1, shown: shown)
        XCTAssertEqual(moved.sort, .custom)
        XCTAssertEqual(ids(moved.arranged(shown)), ["__no_project__", "p_a", "p_b", "p_c", "p_d"])
        // Folders are keys without their trailing slash; a folderless project is its id.
        XCTAssertEqual(moved.keys, ["/srv/alpha", "/srv/beta", "p_c", "p_d"])
    }

    /// Home never moves, and a project at either end stays.
    func testHomeLeadsAndEndsDoNotMove() {
        let order = ProjectOrder(sort: .custom, keys: ["/srv/alpha", "/srv/beta"])
        let shown = order.arranged([home, alpha, beta])
        XCTAssertFalse(ProjectOrder.canMove(home, by: 1, shown: shown))
        XCTAssertFalse(ProjectOrder.canMove(alpha, by: -1, shown: shown))
        XCTAssertTrue(ProjectOrder.canMove(alpha, by: 1, shown: shown))
        XCTAssertEqual(order.moving(beta, by: 1, shown: shown), order)
    }

    /// A drag's offsets count the projects without Home.
    func testADragMovesAmongTheProjects() {
        let order = ProjectOrder(sort: .custom, keys: ["/srv/alpha", "/srv/beta", "p_c"])
        let shown = order.arranged([home, alpha, beta, gamma])
        let moved = order.moving(fromOffsets: IndexSet(integer: 2), toOffset: 0, shown: shown)
        XCTAssertEqual(ids(moved.arranged(shown)), ["__no_project__", "p_c", "p_a", "p_b"])
    }

    /// A project Custom doesn't name yet goes first, newest first.
    func testANewProjectGoesFirstInCustom() {
        let order = ProjectOrder(sort: .custom, keys: ["/srv/alpha", "/srv/beta"])
        XCTAssertEqual(ids(order.arranged([alpha, beta, idle, gamma, home])), ["__no_project__", "p_c", "p_d", "p_a", "p_b"])
    }

    /// The synced value round-trips, Recent with no order is none, and an unknown sort reads as Recent.
    func testTheSyncedValue() {
        XCTAssertNil(ProjectOrder().value)
        let order = ProjectOrder(sort: .custom, keys: ["/srv/alpha", "p_c"])
        XCTAssertEqual(ProjectOrder(value: order.value), order)
        XCTAssertEqual(ProjectOrder(value: ["sort": "newest", "order": ["p_c", 3, ""]]), ProjectOrder(keys: ["p_c"]))
    }

    /// Without Hermes' time, a project's newest preview stands in.
    func testPreviewsStandInForActivity() {
        var withPreview = project("p_e", "Echo")
        withPreview.previewSessions = [SessionSummary(
            id: "s1", alternateIds: [], title: "Chat", model: "Hermes", updatedLabel: "now", lastActivityAt: 50,
            profile: "default", source: .chat, isActive: false, isArchived: false, lineageRootId: nil
        )]
        XCTAssertEqual(ProjectOrder.lastActivity(of: withPreview), 50)
        XCTAssertEqual(ProjectOrder.lastActivity(of: alpha), 100)
    }

    /// A Private guest's newer chat doesn't move the owner's project up.
    func testAPrivateGuestsChatLeavesRecentAlone() {
        func chat(_ id: String, _ at: TimeInterval) -> SessionSummary {
            SessionSummary(id: id, alternateIds: [], title: "Chat", model: "Hermes", updatedLabel: "now", lastActivityAt: at,
                           profile: "default", source: .chat, isActive: false, isArchived: false, lineageRootId: nil)
        }
        var theirs = project("p_e", "Echo", active: 900)
        theirs.previewSessions = [chat("mei", 900), chat("own", 150)]
        var only = project("p_f", "Foxtrot", active: 800)
        only.previewSessions = [chat("mei-2", 800)]
        XCTAssertEqual(ids(ProjectOrder().arranged([alpha, beta, theirs, only])), ["p_e", "p_f", "p_b", "p_a"])
        XCTAssertEqual(ids(ProjectOrder().arranged([alpha, beta, theirs, only], hiding: ["mei", "mei-2"])), ["p_b", "p_e", "p_a", "p_f"])
        XCTAssertEqual(ProjectOrder.lastActivity(of: alpha, hiding: ["mei"]), 100)
    }
}
