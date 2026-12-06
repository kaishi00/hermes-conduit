import XCTest
@testable import Conduit

/// The Kanban tasks a chat handed to the board (desktop issue 553).
final class ChatKanbanTasksTests: XCTestCase {
    func testTheAnswerKeepsRowsWithAnIdAndABoard() {
        let answer = ChatKanbanTasks(response: [
            "supported": true,
            "tasks": [
                ["id": "t1", "title": "Build it", "status": "Running", "assignee": "coder", "board": "research", "board_name": "Research"],
                ["id": "t2", "status": "blocked", "board": "default", "error": "worker crashed"],
                ["title": "no id", "board": "default"],
                ["id": "t3", "title": "no board"],
            ],
        ])
        XCTAssertTrue(answer.supported)
        XCTAssertEqual(answer.tasks, [
            ChatKanbanTask(taskID: "t1", title: "Build it", status: "running", assignee: "coder", board: "research", boardName: "Research"),
            ChatKanbanTask(taskID: "t2", title: "t2", status: "blocked", board: "default", boardName: "default", error: "worker crashed"),
        ])
        XCTAssertFalse(ChatKanbanTasks(response: ["tasks": []]).supported)
    }

    /// Open in Tasks looks on the chat's task's own board first: one task
    /// id can be on two boards (#3380).
    func testOpenInTasksLooksOnTheTasksOwnBoardFirst() {
        XCTAssertEqual(KanbanStore.findOrder(named: "ops", loaded: "default", boards: ["default", "ops", "home"]),
                       ["ops", "default", "home"])
        XCTAssertEqual(KanbanStore.findOrder(named: nil, loaded: "home", boards: ["default", "ops", "home"]),
                       ["home", "default", "ops"])
        XCTAssertEqual(KanbanStore.findOrder(named: "default", loaded: "default", boards: ["default", "ops"]),
                       ["default", "ops"])
        XCTAssertEqual(KanbanTaskOpenRequest(taskID: "t1", dashboardID: nil, board: "ops").board, "ops")
    }

    func testTheRouteNamesTheChat() {
        XCTAssertEqual(ChatKanbanTasks.route(sessionID: "s 1"), "/api/plugins/conduit_push/sessions/kanban-tasks?session_id=s%201")
    }

    func testFinishedTasksShowOnlyOnceTheChatSawItsTasksOpen() {
        let done = ChatKanbanTask(taskID: "a", title: "a", status: "done")
        let running = ChatKanbanTask(taskID: "b", title: "b", status: "running")
        // Reopened after everything finished: nothing.
        XCTAssertEqual(ChatKanbanTasks.shown([done], seenOpen: []), [])
        // An open one shows; a finished one never seen open stays on the board.
        XCTAssertEqual(ChatKanbanTasks.shown([done, running], seenOpen: [running.id]), [running])
        // Seen open, now finished: the line stays to say so.
        let finished = ChatKanbanTask(taskID: "b", title: "b", status: "done")
        XCTAssertEqual(ChatKanbanTasks.shown([done, finished], seenOpen: [running.id]), [finished])
    }

    func testTheLineCountsWhatsRunningAndWhatsBlocked() {
        let running = ChatKanbanTask(taskID: "a", title: "a", status: "running")
        let queued = ChatKanbanTask(taskID: "b", title: "b", status: "todo")
        let blocked = ChatKanbanTask(taskID: "c", title: "c", status: "blocked")
        let done = ChatKanbanTask(taskID: "d", title: "d", status: "done")
        XCTAssertEqual(ChatKanbanTasks.label([running, queued]), "Kanban · 1 of 2 running")
        XCTAssertEqual(ChatKanbanTasks.label([running, blocked]), "Kanban · 1 of 2 running · 1 blocked")
        XCTAssertEqual(ChatKanbanTasks.label([blocked, done]), "1 Kanban task blocked")
        XCTAssertEqual(ChatKanbanTasks.label([done]), "Kanban tasks finished")
    }

    func testBackgroundWorkShowsRunningOutOfVisibleKanbanCardsUntilTheyFinish() {
        let tasks = ["running", "running", "ready", "todo", "scheduled",
                     "triage", "review", "done", "done", "done"].enumerated().map { index, status in
            ChatKanbanTask(taskID: "\(index)", title: "Card \(index)", status: status)
        }
        let running = ChatBackgroundWorkLine(tasks: tasks, runningProcessCount: 0)
        XCTAssertEqual(running.details, ["Kanban · 2 of 10 running"])
        XCTAssertTrue(running.working)

        let waiting = ChatBackgroundWorkLine(tasks: [tasks[2]], runningProcessCount: 0)
        XCTAssertEqual(waiting.details, ["Kanban · 0 of 1 running"])
        XCTAssertFalse(waiting.settled)

        let done = tasks.map { ChatKanbanTask(taskID: $0.taskID, title: $0.title, status: "done") }
        let finished = ChatBackgroundWorkLine(tasks: done, runningProcessCount: 0)
        XCTAssertTrue(finished.settled)
        XCTAssertFalse(finished.working)
        XCTAssertEqual(finished.headline, "Background work finished")
    }

    /// One line says the chat still works in the background, counting each
    /// kind: its Kanban tasks and its background processes (desktop issue
    /// 779, Eric 2026-11-29).
    func testTheBackgroundWorkLineCountsTasksAndProcesses() {
        let running = ChatKanbanTask(taskID: "a", title: "a", status: "running")
        let blocked = ChatKanbanTask(taskID: "c", title: "c", status: "blocked")
        let done = ChatKanbanTask(taskID: "d", title: "d", status: "done")

        let both = ChatBackgroundWorkLine(tasks: [running, done], runningProcessCount: 1)
        XCTAssertEqual(both.headline, "Working in the background")
        XCTAssertEqual(both.details, ["Kanban · 1 of 2 running", "1 background process"])
        XCTAssertTrue(both.working)
        XCTAssertFalse(both.settled)

        let processesOnly = ChatBackgroundWorkLine(tasks: [], runningProcessCount: 2)
        XCTAssertEqual(processesOnly.headline, "Working in the background")
        XCTAssertEqual(processesOnly.details, ["2 background processes"])

        // A blocked task alone is named and red, and can't be dismissed.
        let stuck = ChatBackgroundWorkLine(tasks: [blocked], runningProcessCount: 0)
        XCTAssertEqual(stuck.headline, "1 Kanban task blocked")
        XCTAssertEqual(stuck.details, [])
        XCTAssertFalse(stuck.working)
        XCTAssertTrue(stuck.blocked)
        XCTAssertFalse(stuck.settled)

        let finished = ChatBackgroundWorkLine(tasks: [done], runningProcessCount: 0)
        XCTAssertEqual(finished.headline, "Background work finished")
        XCTAssertTrue(finished.settled)
        XCTAssertFalse(finished.working)
    }

    /// #3509: the background-work line keeps reading while something runs,
    /// and a side that never answered gets a minute (reads at 0, 15, 30, 45
    /// and 60 s) after the line settles, not 45 s.
    func testTheLineReadsForAMinuteWhileASideHasntAnswered() {
        XCTAssertTrue(ChatKanbanTasks.shouldKeepReading(settled: false, unanswered: false, failedRounds: 0))
        XCTAssertTrue(ChatKanbanTasks.shouldKeepReading(settled: false, unanswered: true, failedRounds: 9))
        XCTAssertFalse(ChatKanbanTasks.shouldKeepReading(settled: true, unanswered: false, failedRounds: 1))
        let rounds = (1...10).filter { ChatKanbanTasks.shouldKeepReading(settled: true, unanswered: true, failedRounds: $0) }
        XCTAssertEqual(rounds, [1, 2, 3, 4])
        XCTAssertEqual(Double(rounds.count) * 15, 60, "four waits of 15 s after the first read reach the read at 60 s")
    }

    func testFailedRoundsStartAgainWhenTheLineReopens() {
        var failed = 0
        // Settled and unanswered four times: one round from the end.
        for _ in 0..<4 { failed = ChatKanbanTasks.failedRounds(after: failed, settled: true, unanswered: true) }
        XCTAssertEqual(failed, 4)
        // Work opens: unanswered reads while it runs count nothing and reset the minute.
        failed = ChatKanbanTasks.failedRounds(after: failed, settled: false, unanswered: true)
        XCTAssertEqual(failed, 0)
        XCTAssertTrue(ChatKanbanTasks.shouldKeepReading(settled: false, unanswered: true, failedRounds: failed))
        // It settles again: a whole minute of reads follows.
        failed = ChatKanbanTasks.failedRounds(after: failed, settled: true, unanswered: true)
        XCTAssertEqual(failed, 1)
        XCTAssertTrue(ChatKanbanTasks.shouldKeepReading(settled: true, unanswered: true, failedRounds: failed))
        // An answered round keeps the count.
        XCTAssertEqual(ChatKanbanTasks.failedRounds(after: 3, settled: true, unanswered: false), 3)
    }
}
