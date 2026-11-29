//
//  ChatBackgroundWork.swift
//  Conduit
//
//  The one line above the composer that says the open chat is still working
//  in the background (desktop issue 779, Eric 2026-11-29): the commands
//  Hermes left running for it and the cards it put on the Kanban board, each
//  counted, so a chat whose turn has ended never looks idle while either
//  runs. Its delegate agents keep their own waiting line in the transcript.
//

import Foundation

struct ChatBackgroundWorkLine: Equatable {
    /// The bold words: what the chat is doing, or that its work finished.
    let headline: String
    /// Each kind still going, counted: "5 Kanban tasks in progress",
    /// "1 background process".
    let details: [String]
    /// Something still runs: the line spins and can't be dismissed.
    let working: Bool
    /// A Kanban task is blocked: the line is red.
    let blocked: Bool
    /// Nothing is open any more: × dismisses the line.
    let settled: Bool

    init(tasks: [ChatKanbanTask], runningProcessCount: Int) {
        let openCount = tasks.filter(\.isOpen).count
        let blockedCount = tasks.filter(\.isBlocked).count
        let working = runningProcessCount > 0 || openCount > blockedCount
        var details: [String] = []
        if working {
            headline = AppLocalization.string("Working in the background", table: .chat)
            if openCount > 0 { details.append(ChatKanbanTasks.label(tasks)) }
            if runningProcessCount > 0 {
                details.append(AppLocalization.string("\(runningProcessCount) background processes", table: .chat))
            }
        } else if blockedCount > 0 {
            headline = ChatKanbanTasks.label(tasks)
        } else {
            headline = AppLocalization.string("Background work finished", table: .chat)
        }
        self.details = details
        self.working = working
        blocked = blockedCount > 0
        settled = openCount == 0 && !working
    }
}
