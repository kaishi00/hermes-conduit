import SwiftUI
import UIKit
import XCTest
@testable import Conduit

/// Tasks › Board (V2): every lane the dashboard reports is a reachable
/// column, Blocked and Done included. The dashboard's GET /board always
/// answers its full lane list (triage, todo, scheduled, ready, running,
/// blocked, review, done, plus archived when asked for); the board keeps
/// all of them, in workflow order, each with its own name and count.
@MainActor
final class KanbanColumnBoardTests: XCTestCase {
    static let serverLanes = ["triage", "todo", "scheduled", "ready", "running", "blocked", "review", "done"]

    /// A task row shaped like the dashboard's `_task_dict` (asdict of the
    /// task plus the board's derived fields).
    static func serverTask(_ id: String, status: String) -> [String: Any] {
        [
            "id": id, "title": "Task \(id)", "body": "Body", "assignee": "default", "status": status,
            "priority": 0, "created_by": "user", "created_at": 1_792_000_000, "started_at": NSNull(),
            "completed_at": status == "done" ? Int(Date().timeIntervalSince1970) - 100 : NSNull(), "workspace_kind": "scratch",
            "workspace_path": NSNull(), "tenant": NSNull(), "result": NSNull(), "skills": [String](),
            "age": ["created_age_seconds": 100, "started_age_seconds": NSNull(), "time_to_complete_seconds": NSNull()],
            "latest_summary": NSNull(), "link_counts": ["parents": 0, "children": 0],
            "comment_count": 0, "progress": NSNull()
        ]
    }

    /// The board this bug was found on: 3 Blocked, 13 Done, every other
    /// lane empty.
    static func serverBoard(includeArchived: Bool = false, extraLanes: [String] = []) -> [String: Any] {
        var lanes = serverLanes + extraLanes
        if includeArchived { lanes.append("archived") }
        let columns: [[String: Any]] = lanes.map { lane in
            let count = lane == "blocked" ? 3 : (lane == "done" ? 13 : (lane == "archived" ? 27 : 0))
            return ["name": lane, "tasks": (0..<count).map { serverTask("t_\(lane)_\($0)", status: lane) }]
        }
        return ["columns": columns, "tenants": [String](), "assignees": ["default"], "latest_event_id": 42, "now": 1_792_000_200]
    }

    static func decodedBoard(_ json: [String: Any]) throws -> KanbanBoard {
        try JSONDecoder().decode(KanbanBoard.self, from: JSONSerialization.data(withJSONObject: json))
    }

    // MARK: - A calmer board (desktop issue 1055)

    func testBlockedTasksReadWhyTheyWaitAndGroupWhatWaitsOnYouFirst() throws {
        var rows = (0..<6).map { Self.serverTask("b\($0)", status: "blocked") }
        let kinds: [Any] = [NSNull(), "capability", "needs_input", "transient", "needs_input", "something_new"]
        for index in rows.indices { rows[index]["block_kind"] = kinds[index] }
        let board = try Self.decodedBoard(["columns": [["name": "blocked", "tasks": rows]]])
        let tasks = try XCTUnwrap(board.columns.first).tasks
        XCTAssertEqual(tasks.map(\.blockKind), [nil, "capability", "needs_input", "transient", "needs_input", "something_new"])
        let groups = try XCTUnwrap(KanbanCalmBoardPolicy.blockedGroups(tasks))
        XCTAssertEqual(groups.map(\.group), [.needsInput, .capability, .transient, .other])
        XCTAssertEqual(groups.map { $0.tasks.map(\.id) }, [["b2", "b4"], ["b1"], ["b3"], ["b0", "b5"]])
        // An older Hermes sends no kinds: one plain list, no lone Other heading.
        XCTAssertNil(KanbanCalmBoardPolicy.blockedGroups([KanbanTask(id: "a", title: "A", status: "blocked")]))
    }

    func testDoneShowsItsLastWeek() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let day = 86_400
        let done = [
            KanbanTask(id: "new", title: "New", status: "done", completedAt: 1_800_000_000 - day),
            KanbanTask(id: "edge", title: "Edge", status: "done", completedAt: 1_800_000_000 - 7 * day),
            KanbanTask(id: "old", title: "Old", status: "done", completedAt: 1_800_000_000 - 8 * day),
            KanbanTask(id: "when", title: "When", status: "done")
        ]
        XCTAssertEqual(KanbanCalmBoardPolicy.recentDone(done, now: now).map(\.id), ["new", "edge"])
        let column = KanbanColumn(name: "done", tasks: done)
        XCTAssertEqual(KanbanCalmBoardPolicy.drawnTasks(column, showAllDone: false, searching: false, now: now).count, 2)
        XCTAssertEqual(KanbanCalmBoardPolicy.drawnTasks(column, showAllDone: true, searching: false, now: now).count, 4)
        // A search looks through all of Done.
        XCTAssertEqual(KanbanCalmBoardPolicy.drawnTasks(column, showAllDone: false, searching: true, now: now).count, 4)
    }

    func testEmptyLanesFoldUntilOpened() throws {
        let board = try Self.decodedBoard(Self.serverBoard())
        let columns = KanbanBoardFilterPolicy.visibleColumns(board: board, search: "", assignee: nil, tenant: nil)
        let folded = KanbanCalmBoardPolicy.fold(columns, opened: [])
        XCTAssertEqual(folded.shown.map(\.name), ["blocked", "done"])
        XCTAssertEqual(folded.folded.map(\.name), ["triage", "todo", "scheduled", "ready", "running", "review"])
        XCTAssertEqual(KanbanCalmBoardPolicy.fold(columns, opened: ["ready"]).shown.map(\.name), ["ready", "blocked", "done"])
        // An opened empty lane has a fold button that puts it back under
        // Empty; a lane with cards has none.
        let opened = KanbanCalmBoardPolicy.fold(columns, opened: ["ready", "triage"]).shown
        XCTAssertEqual(opened.filter(KanbanCalmBoardPolicy.canFold).map(\.name), ["triage", "ready"])
        let refolded = KanbanCalmBoardPolicy.folding("ready", opened: ["ready", "triage"])
        XCTAssertEqual(refolded, ["triage"])
        XCTAssertEqual(KanbanCalmBoardPolicy.fold(columns, opened: refolded).shown.map(\.name), ["triage", "blocked", "done"])
        // New Task on the column board picks from the lanes it draws, so a
        // task never lands in a folded lane; the chip board offers them all.
        let drawn = KanbanCalmBoardPolicy.newTaskLanes(columns, columnsLayout: true, opened: [])
        XCTAssertEqual(drawn.map(\.name), ["blocked", "done"])
        XCTAssertEqual(KanbanCalmBoardPolicy.newTaskLanes(columns, columnsLayout: false, opened: []).map(\.name), Self.serverLanes)
        // Before any scroll, the board's leading drawn lane, not folded Triage.
        XCTAssertEqual(
            KanbanLanePolicy.newTaskLane(columnsLayout: true, scrolledColumn: nil, selected: nil, columns: drawn),
            "blocked"
        )
    }

    // MARK: - Column set and status mapping

    func testEveryServerLaneIsAColumnInWorkflowOrder() throws {
        let board = try Self.decodedBoard(Self.serverBoard())
        let columns = KanbanBoardFilterPolicy.visibleColumns(board: board, search: "", assignee: nil, tenant: nil)
        XCTAssertEqual(columns.map(\.name), Self.serverLanes)
        let summaries = KanbanColumnBoardPolicy.summaries(for: columns)
        XCTAssertEqual(summaries.map(\.status), Self.serverLanes)
        XCTAssertEqual(summaries.map(\.count), [0, 0, 0, 0, 0, 3, 0, 13])
    }

    func testBlockedAndDoneMapToTheirOwnColumns() throws {
        let board = try Self.decodedBoard(Self.serverBoard())
        let summaries = KanbanColumnBoardPolicy.summaries(
            for: KanbanBoardFilterPolicy.visibleColumns(board: board, search: "", assignee: nil, tenant: nil)
        )
        let blocked = try XCTUnwrap(summaries.first { $0.status == "blocked" })
        XCTAssertEqual(blocked.title, AppLocalization.string("Blocked", table: .tasks))
        XCTAssertEqual(blocked.count, 3)
        XCTAssertFalse(blocked.isLocked)
        let done = try XCTUnwrap(summaries.first { $0.status == "done" })
        XCTAssertEqual(done.title, AppLocalization.string("Done"))
        XCTAssertEqual(done.count, 13)
        XCTAssertFalse(done.isLocked)
        // Every card sits in the column of its own status.
        for column in board.columns {
            XCTAssertTrue(column.tasks.allSatisfy { $0.status == column.name }, column.name)
        }
        // The system lanes keep their lock.
        XCTAssertEqual(summaries.filter(\.isLocked).map(\.status), ["scheduled", "running", "review"])
    }

    func testArchivedAndUnknownLanesStayOnTheBoard() throws {
        let board = try Self.decodedBoard(Self.serverBoard(includeArchived: true, extraLanes: ["qa_hold"]))
        let columns = KanbanBoardFilterPolicy.visibleColumns(board: board, search: "", assignee: nil, tenant: nil)
        XCTAssertEqual(columns.map(\.name), Self.serverLanes + ["archived", "qa_hold"])
        let summaries = KanbanColumnBoardPolicy.summaries(for: columns)
        XCTAssertEqual(summaries.first { $0.status == "archived" }?.count, 27)
        XCTAssertEqual(summaries.last?.title, "Qa Hold")
        XCTAssertEqual(summaries.last?.isLocked, true)
    }

    /// A search narrows the cards, never the lanes: Blocked and Done stay
    /// reachable with their filtered counts.
    func testFiltersKeepEveryColumn() throws {
        let board = try Self.decodedBoard(Self.serverBoard())
        let columns = KanbanBoardFilterPolicy.visibleColumns(board: board, search: "t_done_1", assignee: nil, tenant: nil)
        XCTAssertEqual(columns.map(\.name), Self.serverLanes)
        // t_done_1 and t_done_10…12.
        XCTAssertEqual(KanbanColumnBoardPolicy.summaries(for: columns).map(\.count), [0, 0, 0, 0, 0, 0, 0, 4])
    }

    func testJumpBarMarksTheScrolledColumnOrTheFirst() throws {
        let board = try Self.decodedBoard(Self.serverBoard())
        XCTAssertEqual(KanbanColumnBoardPolicy.currentColumn(scrolledTo: nil, in: board.columns), "triage")
        XCTAssertEqual(KanbanColumnBoardPolicy.currentColumn(scrolledTo: "done", in: board.columns), "done")
        // A lane the new snapshot no longer has falls back to the first.
        XCTAssertEqual(KanbanColumnBoardPolicy.currentColumn(scrolledTo: "gone", in: board.columns), "triage")
        XCTAssertNil(KanbanColumnBoardPolicy.currentColumn(scrolledTo: "done", in: []))
    }

    // MARK: - The real board, hosted

    private var window: UIWindow?

    override func tearDown() {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        super.tearDown()
    }

    private func scrollViews(in view: UIView) -> [UIScrollView] {
        var found: [UIScrollView] = []
        if let scrollView = view as? UIScrollView { found.append(scrollView) }
        for subview in view.subviews { found += scrollViews(in: subview) }
        return found
    }

    private func pump(_ host: UIView, until condition: () -> Bool = { false }, iterations: Int = 100) {
        for _ in 0..<iterations {
            RunLoop.current.run(until: Date().addingTimeInterval(0.03))
            host.setNeedsLayout()
            host.layoutIfNeeded()
            if condition() { return }
        }
    }

    /// KanbanView(columnsLayout:) over a store answering the board above,
    /// at an iPhone 17 Pro's width with V2's side gutters.
    func testHostedBoardDrawsItsShownLanesAndScrollsOnlySideways() throws {
        let suiteName = "KanbanColumnBoardTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let bridge = DashboardTicketBridge(baseURL: "https://kanban.example.test")
        bridge.webViewCanRun = { false }
        appState.installDashboardTicketBridgeForTesting(bridge)
        let requester = ColumnBoardRequester(board: Self.serverBoard())
        let store = KanbanStore(defaults: defaults, serviceFactory: { _ in KanbanService(requester: requester) })

        let host = UIHostingController(
            rootView: KanbanView(columnsLayout: true, store: store)
                .padding(.horizontal, 14)
                .environmentObject(V2ShownUpdates(appState))
                .environmentObject(appState)
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = host
        window.makeKeyAndVisible()
        self.window = window

        // The board: the sideways scroll view taller than the jump bar.
        func board() -> UIScrollView? {
            scrollViews(in: host.view).first { $0.bounds.height > 200 && $0.contentSize.width > $0.bounds.width + 1 }
        }
        // One vertical card list per column.
        func columnLists() -> [UIScrollView] {
            scrollViews(in: host.view).filter { abs($0.bounds.width - 250) < 0.5 }
        }
        // The lanes with cards are columns (Blocked and Done); the six empty
        // ones fold into the jump bar (desktop issue 1055).
        pump(host.view, until: { board() != nil && columnLists().count == 2 })
        XCTAssertEqual(store.board?.columns.map(\.name), Self.serverLanes)

        let boardScroll = try XCTUnwrap(board(), "the column board did not appear")
        // Both lanes with cards are laid out, not only the one on screen.
        XCTAssertEqual(columnLists().count, 2)
        // Two 250 pt columns, their padding and spacing fit in the content.
        XCTAssertGreaterThanOrEqual(boardScroll.contentSize.width, 2 * 270)
        // Sideways only: no refresh control of its own and no vertical
        // bounce, so a swipe that isn't level still moves along the lanes.
        XCTAssertNil(boardScroll.refreshControl)
        XCTAssertFalse(boardScroll.alwaysBounceVertical)
        XCTAssertLessThanOrEqual(boardScroll.contentSize.height, boardScroll.bounds.height + 0.5)
        // Each column's list refreshes instead.
        XCTAssertTrue(columnLists().allSatisfy { $0.refreshControl != nil })

        // The far end shows Done, with its 13 cards (all from the last week) laid out.
        boardScroll.setContentOffset(
            CGPoint(x: boardScroll.contentSize.width - boardScroll.bounds.width, y: 0),
            animated: false
        )
        pump(host.view, iterations: 10)
        let visible = boardScroll.convert(boardScroll.bounds, to: nil)
        let doneList = try XCTUnwrap(columnLists().max { lhs, rhs in
            lhs.convert(lhs.bounds, to: nil).minX < rhs.convert(rhs.bounds, to: nil).minX
        })
        XCTAssertTrue(visible.intersects(doneList.convert(doneList.bounds, to: nil)), "Done is out of reach")
        XCTAssertGreaterThan(doneList.contentSize.height, 13 * 40)

        // The jump bar above lists every lane, the empty ones under Empty.
        let jumpBar = try XCTUnwrap(scrollViews(in: host.view).first { $0 !== boardScroll && $0.bounds.height < 60 })
        XCTAssertGreaterThan(jumpBar.contentSize.width, jumpBar.bounds.width)
    }
}

@MainActor
private final class ColumnBoardRequester: DashboardJSONRequester {
    let board: [String: Any]

    init(board: [String: Any]) { self.board = board }

    func requestJSON(path: String, method: String, body: [String: Any]?, timeoutMilliseconds: Int, maxResponseBytes: Int) async throws -> [String: Any] {
        switch path.components(separatedBy: "?").first ?? path {
        case "/api/plugins/kanban/boards":
            return ["boards": [["slug": "default", "name": "Default", "is_current": true, "total": 43]], "current": "default"]
        case "/api/plugins/kanban/board":
            return board
        default:
            return [:]
        }
    }
}

/// The board on an iPhone Duo's inner screen (issue 3593, mockup F1): the
/// columns fill it fully open, and half open as a book page either side of
/// the crease. Sizes from a Duo: the board 834 wide beside the status strip,
/// the crease 41 wide from x 438.
@MainActor
final class KanbanFoldBoardLayoutTests: XCTestCase {
    let lanes = KanbanColumnBoardTests.serverLanes
    let crease = CGRect(x: 438, y: 0, width: 41, height: 600)

    func testWithoutAFoldTheBoardKeepsItsFixedColumns() {
        XCTAssertNil(KanbanFoldBoardLayout.make(boardWidth: 834, fold: nil, columnCount: 8))
    }

    func testFullyOpenFourColumnsShareTheBoard() throws {
        let flat = WindowFold(frame: crease, isActive: false)
        let layout = try XCTUnwrap(KanbanFoldBoardLayout.make(boardWidth: 834, fold: flat, columnCount: 8))
        XCTAssertNil(layout.book)
        XCTAssertEqual(layout.columnWidth, 199)
        XCTAssertLessThanOrEqual(layout.columnWidth * 4 + KanbanFoldBoardLayout.spacing * 3, 834)
        XCTAssertEqual(layout.pages(lanes).count, 1)
        XCTAssertEqual(layout.anchor(for: "blocked", in: lanes), "blocked")
    }

    func testAFewLanesStretchButNotWithoutLimit() throws {
        let flat = WindowFold(frame: crease, isActive: false)
        XCTAssertEqual(try XCTUnwrap(KanbanFoldBoardLayout.make(boardWidth: 834, fold: flat, columnCount: 3)).columnWidth, 270)
        XCTAssertEqual(try XCTUnwrap(KanbanFoldBoardLayout.make(boardWidth: 834, fold: flat, columnCount: 2)).columnWidth, 320)
    }

    func testHalfOpenAsABookNoColumnSpansTheCrease() throws {
        let book = WindowFold(frame: crease, isActive: true)
        let layout = try XCTUnwrap(KanbanFoldBoardLayout.make(boardWidth: 834, fold: book, columnCount: 8))
        let halves = try XCTUnwrap(layout.book)
        XCTAssertEqual(halves.leadingCount, 2)
        XCTAssertEqual(halves.trailingCount, 2)
        XCTAssertEqual(halves.leadingWidth, 438)
        XCTAssertEqual(halves.crease, 41)
        XCTAssertEqual(halves.trailingWidth, 355)
        // Each group fits its half.
        XCTAssertLessThanOrEqual(halves.leadingColumnWidth * 2 + KanbanFoldBoardLayout.spacing, halves.leadingWidth)
        XCTAssertLessThanOrEqual(halves.trailingColumnWidth * 2 + KanbanFoldBoardLayout.spacing, halves.trailingWidth)
        XCTAssertGreaterThanOrEqual(halves.trailingColumnWidth, KanbanFoldBoardLayout.minimumColumn)

        let pages = layout.pages(lanes)
        XCTAssertEqual(pages.map { Array($0.leading) }, [["triage", "todo"], ["running", "blocked"]])
        XCTAssertEqual(pages.map { Array($0.trailing) }, [["scheduled", "ready"], ["review", "done"]])
        // A lane's chip turns to the page that holds it.
        XCTAssertEqual(layout.anchor(for: "ready", in: lanes), "triage")
        XCTAssertEqual(layout.anchor(for: "done", in: lanes), "running")
        XCTAssertEqual(layout.anchor(for: "running", in: lanes), "running")
    }

    func testTheTappedLaneStaysMarkedWhileItsPageShows() {
        // A book's page from Running holds Running, Blocked, Review and Done.
        XCTAssertEqual(KanbanFoldBoardLayout.markedLane(tapped: "done", scrolled: "running", perPage: 4, in: lanes), "done")
        // Swiped back a page: the scrolled lane again.
        XCTAssertEqual(KanbanFoldBoardLayout.markedLane(tapped: "done", scrolled: "triage", perPage: 4, in: lanes), "triage")
        // Fully open the board scrolls to the tapped lane itself.
        XCTAssertEqual(KanbanFoldBoardLayout.markedLane(tapped: "done", scrolled: "done", perPage: nil, in: lanes), "done")
        XCTAssertEqual(KanbanFoldBoardLayout.markedLane(tapped: "done", scrolled: "ready", perPage: nil, in: lanes), "ready")
        XCTAssertEqual(KanbanFoldBoardLayout.markedLane(tapped: nil, scrolled: "ready", perPage: 4, in: lanes), "ready")
    }

    func testFoldingKeepsTheMarkedLaneInView() throws {
        let book = try XCTUnwrap(KanbanFoldBoardLayout.make(boardWidth: 834, fold: WindowFold(frame: crease, isActive: true), columnCount: 8))
        let flat = try XCTUnwrap(KanbanFoldBoardLayout.make(boardWidth: 834, fold: WindowFold(frame: crease, isActive: false), columnCount: 8))
        // Book to flat: page 2 with Done tapped scrolls to Done itself.
        XCTAssertEqual(KanbanFoldBoardLayout.laneAfterFold(tapped: "done", scrolled: "running", oldPerPage: 4, new: flat, in: lanes), "done")
        // Book to flat, nothing tapped on the page: the page's first lane.
        XCTAssertEqual(KanbanFoldBoardLayout.laneAfterFold(tapped: "todo", scrolled: "running", oldPerPage: 4, new: flat, in: lanes), "running")
        // Flat to book: the lane scrolled to turns to the page that holds it.
        XCTAssertEqual(KanbanFoldBoardLayout.laneAfterFold(tapped: nil, scrolled: "blocked", oldPerPage: nil, new: book, in: lanes), "running")
        XCTAssertEqual(KanbanFoldBoardLayout.laneAfterFold(tapped: "ready", scrolled: "ready", oldPerPage: nil, new: book, in: lanes), "triage")
        // Never scrolled: nothing to keep.
        XCTAssertNil(KanbanFoldBoardLayout.laneAfterFold(tapped: nil, scrolled: nil, oldPerPage: 4, new: flat, in: lanes))
    }

    func testABooksNewTaskLandsOnThePageInView() throws {
        let book = WindowFold(frame: crease, isActive: true)
        let layout = try XCTUnwrap(KanbanFoldBoardLayout.make(boardWidth: 834, fold: book, columnCount: 8))
        // Page 2 starts with Running, which only Hermes moves tasks into.
        let lane = layout.newTaskLane(tapped: nil, scrolled: "running", in: lanes)
        XCTAssertEqual(lane, "blocked")
        XCTAssertEqual(KanbanLanePolicy.newTaskInitialStatus(effectiveLane: lane), "blocked")
        // The tapped lane, while its page shows and it takes new tasks.
        XCTAssertEqual(layout.newTaskLane(tapped: "done", scrolled: "running", in: lanes), "done")
        XCTAssertEqual(layout.newTaskLane(tapped: "review", scrolled: "running", in: lanes), "blocked")
        XCTAssertEqual(layout.newTaskLane(tapped: "done", scrolled: "triage", in: lanes), "triage")
        // Fully open the scrolled lane is the target, as before.
        let flat = try XCTUnwrap(KanbanFoldBoardLayout.make(boardWidth: 834, fold: WindowFold(frame: crease, isActive: false), columnCount: 8))
        XCTAssertNil(flat.newTaskLane(tapped: nil, scrolled: "running", in: lanes))
    }

    func testABooksLastPageMayBeShort() throws {
        let book = WindowFold(frame: crease, isActive: true)
        let layout = try XCTUnwrap(KanbanFoldBoardLayout.make(boardWidth: 834, fold: book, columnCount: 5))
        let pages = layout.pages(Array(lanes.prefix(5)))
        XCTAssertEqual(pages.count, 2)
        XCTAssertEqual(Array(pages[1].leading), ["running"])
        XCTAssertTrue(pages[1].trailing.isEmpty)
    }

    func testHalfOpenAsALaptopTheColumnsFitTheWidth() throws {
        let laptop = WindowFold(frame: CGRect(x: 0, y: 380, width: 641, height: 41), isActive: true)
        let layout = try XCTUnwrap(KanbanFoldBoardLayout.make(boardWidth: 641, fold: laptop, columnCount: 8))
        XCTAssertNil(layout.book)
        XCTAssertEqual(layout.columnWidth, 205)
    }
}
