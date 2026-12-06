//
//  ChatKanbanTasks.swift
//  Conduit
//
//  The Kanban tasks a chat handed to the board (desktop issue 553), for the
//  line above its composer. Hermes stamps each card `kanban_create` makes
//  with the chat's session, and a worker's own cards inherit it, so a
//  squad's fan-out counts too. The notifier plugin finds them on every board,
//  through the chat's compressions (`GET /sessions/kanban-tasks`, plugin
//  0.197.0+). Hermes keeps the tasks; Conduit only reads them.
//

import Foundation

struct ChatKanbanTask: Equatable, Identifiable {
    let taskID: String
    let title: String
    /// Hermes' lane: triage, todo, scheduled, ready, running, blocked, review, done.
    let status: String
    let assignee: String?
    let board: String
    let boardName: String
    /// Why it's blocked, only while it is.
    let error: String?

    /// One task id can be on two boards.
    var id: String { "\(board)\n\(taskID)" }
    var isOpen: Bool { status != "done" && status != "archived" }
    var isBlocked: Bool { status == "blocked" }

    init(taskID: String, title: String, status: String, assignee: String? = nil,
         board: String = "default", boardName: String = "default", error: String? = nil) {
        self.taskID = taskID
        self.title = title
        self.status = status
        self.assignee = assignee
        self.board = board
        self.boardName = boardName
        self.error = error
    }
}

struct ChatKanbanTasks: Equatable {
    static let capability = "chat-kanban-tasks"
    static let path = "/api/plugins/conduit_push/sessions/kanban-tasks"
    /// Between two reads while a task is still open.
    static let refreshInterval: Duration = .seconds(15)
    /// Rounds a side that hasn't answered yet keeps the line reading after
    /// it settles: five reads, 15 s apart, cover a minute.
    static let unansweredRounds = 5

    /// Whether the background-work line reads again: while something still
    /// runs, or, once it settles, while a side that never answered is still
    /// inside its minute (`failedRounds` counts that round already).
    static func shouldKeepReading(settled: Bool, unanswered: Bool, failedRounds: Int) -> Bool {
        !settled || (unanswered && failedRounds < unansweredRounds)
    }

    /// The unanswered rounds counted after this read: none while work runs,
    /// so the minute starts again each time the line settles.
    static func failedRounds(after previous: Int, settled: Bool, unanswered: Bool) -> Int {
        guard settled else { return 0 }
        return unanswered ? previous + 1 : previous
    }

    /// False when this Hermes doesn't stamp cards with their chat: nothing to show.
    var supported = false
    var tasks: [ChatKanbanTask] = []

    /// The route for one chat, without its profile, which the request adds
    /// (`DashboardPath.withProfile`).
    static func route(sessionID: String) -> String? {
        guard let id = DashboardPath.encodedQueryComponent(sessionID) else { return nil }
        return "\(path)?session_id=\(id)"
    }

    init(response: [String: Any]) {
        supported = (response["supported"] as? Bool) == true
        let rows = response["tasks"] as? [[String: Any]] ?? []
        tasks = rows.compactMap { row in
            let text = { (key: String) -> String? in
                let value = (row[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                return value?.isEmpty == false ? value : nil
            }
            guard let id = text("id"), let board = text("board") else { return nil }
            return ChatKanbanTask(
                taskID: id,
                title: text("title") ?? id,
                status: text("status")?.lowercased() ?? "",
                assignee: text("assignee"),
                board: board,
                boardName: text("board_name") ?? board,
                error: text("error")
            )
        }
    }

    init(supported: Bool = false, tasks: [ChatKanbanTask] = []) {
        self.supported = supported
        self.tasks = tasks
    }

    /// The tasks the line shows: every open one, and the finished ones once
    /// the chat has seen any of its tasks open while it showed. A chat
    /// reopened after all its tasks finished shows nothing; its finished
    /// cards live on the board.
    static func shown(_ tasks: [ChatKanbanTask], seenOpen: Set<String>) -> [ChatKanbanTask] {
        guard tasks.contains(where: \.isOpen) || tasks.contains(where: { seenOpen.contains($0.id) }) else { return [] }
        return tasks.filter { $0.isOpen || seenOpen.contains($0.id) }
    }

    /// Running workers out of the cards shown in this chat, including cards
    /// that are waiting or finished. Blocked cards are called out separately.
    static func label(_ tasks: [ChatKanbanTask]) -> String {
        let blockedCount = tasks.filter(\.isBlocked).count
        if tasks.contains(where: { $0.isOpen && !$0.isBlocked }) {
            let format = IntegerFormatStyle<Int>.number.locale(AppLocalization.formattingLocale)
            let running = tasks.filter { $0.status == "running" }.count.formatted(format)
            let totalText = tasks.count.formatted(format)
            let progress = AppLocalization.string("Kanban · \(running) of \(totalText) running", table: .chat)
            guard blockedCount > 0 else { return progress }
            return progress + " · " + AppLocalization.string("\(blockedCount) blocked", table: .chat)
        }
        if blockedCount > 0 { return AppLocalization.string("\(blockedCount) Kanban tasks blocked", table: .chat) }
        return AppLocalization.string("Kanban tasks finished", table: .chat)
    }
}
