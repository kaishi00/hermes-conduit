//
//  ChatBackgroundWorkDock.swift
//  Conduit
//
//  What the open chat still has running in the background, on one line
//  above the composer (desktop issue 779, Eric 2026-11-29): "Working in the
//  background" with "Kanban · 2 of 10 running" and "1 background process",
//  spinning while any of it runs, so a chat whose turn has ended never looks
//  idle. It opens a sheet with the commands Hermes left running for the chat
//  (each with Stop) and the cards it put on the Kanban board (desktop issue
//  553), a row opening its task over the chat with Open in Tasks for the
//  full board (desktop issue 593). Red while a task is blocked; "Background
//  work finished" once nothing is open, until the chat changes or × hides
//  it. Its delegate agents keep their own waiting line in the transcript.
//

import SwiftUI

struct ChatBackgroundWorkDock: View {
    let appState: AppState
    /// The open chat, with its dashboard (one id can name chats on two
    /// combined dashboards, a far chat opened in place included): another
    /// starts with none.
    let chatKey: String?
    /// The chat's turn is running: its end is read again, since that turn
    /// may have put cards on the board or left a command running.
    let isBusy: Bool
    /// The chat shows (the app is active, the tab and the chat on screen).
    let isShowing: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var tasks: [ChatKanbanTask] = []
    @State private var seenOpen: Set<String> = []
    /// The chat's background processes Hermes lists, exited ones included;
    /// empty when Hermes can't say.
    @State private var listedProcesses: [BackgroundProcess] = []
    /// The processes the chat saw running while it showed.
    @State private var seenRunning: Set<String> = []
    @State private var hidden = false
    @State private var showsSheet = false

    /// An exited process shows only once the chat saw it running, as a
    /// finished task does: a chat reopened long after its last command
    /// ended shows nothing.
    private var processes: [BackgroundProcess] {
        listedProcesses.filter { seenRunning.contains($0.id) }
    }

    private var line: ChatBackgroundWorkLine {
        ChatBackgroundWorkLine(tasks: tasks, runningProcessCount: processes.filter(\.isRunning).count)
    }
    /// Only over the chat it belongs to: not over a saved copy of another.
    private var shows: Bool { (!tasks.isEmpty || !processes.isEmpty) && !hidden && isShowing }

    var body: some View {
        Group {
            if shows {
                strip.transition(reduceMotion ? .opacity : .scale(scale: 0.85, anchor: .bottom).combined(with: .opacity))
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .padding(.horizontal, 12)
        .padding(.bottom, shows ? 6 : 0)
        .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: line)
        .onChange(of: chatKey) {
            tasks = []
            seenOpen = []
            listedProcesses = []
            seenRunning = []
            hidden = false
            showsSheet = false
        }
        // New work (a task that opens again, a new command) shows the line again.
        .onChange(of: line.settled) { _, settled in if !settled { hidden = false } }
        // Read as the chat opens (mid-turn too) and as each turn ends, then
        // every 15 s while something still runs and the chat shows. A side
        // whose first read failed (the socket not back yet) tries again for a
        // minute, even while the other side answered with nothing.
        .task(id: "\(chatKey ?? "")|\(isBusy)|\(isShowing)") {
            guard chatKey != nil, isShowing else { return }
            var failedFirst = 0
            var tasksAnswered = false
            var processesAnswered = false
            repeat {
                if await readTasks() { tasksAnswered = true }
                if await readProcesses() { processesAnswered = true }
                let unanswered = !tasksAnswered || !processesAnswered
                // Counted only once the line settles, and from zero each time it
                // does, so failures while work still runs, or before it reopened,
                // don't use up the minute after it (issue 3509).
                failedFirst = ChatKanbanTasks.failedRounds(after: failedFirst, settled: line.settled, unanswered: unanswered)
                guard ChatKanbanTasks.shouldKeepReading(settled: line.settled, unanswered: unanswered, failedRounds: failedFirst) else { return }
                try? await Task.sleep(for: ChatKanbanTasks.refreshInterval)
            } while !Task.isCancelled
        }
        .sheet(isPresented: $showsSheet) {
            ChatBackgroundWorkSheet(
                appState: appState,
                tasks: tasks,
                processes: processes,
                canOpenInTasks: appState.canOpenChatKanbanTask,
                reloadProcesses: { _ = await readProcesses() }
            ) { taskID, board in
                showsSheet = false
                appState.openChatKanbanTask(taskID: taskID, board: board)
            }
            .environmentObject(appState)
        }
    }

    @discardableResult
    private func readTasks() async -> Bool {
        let asked = chatKey
        guard let answer = await appState.loadOpenChatKanbanTasks(), !Task.isCancelled, chatKey == asked else { return false }
        seenOpen.formUnion(answer.tasks.filter(\.isOpen).map(\.id))
        tasks = ChatKanbanTasks.shown(answer.tasks, seenOpen: seenOpen)
        return true
    }

    /// A read that fails (nil: an older Hermes, or a dropped connection)
    /// keeps what the chat last saw, so a running command neither vanishes
    /// nor stops the line's reads; a chat change already emptied it.
    @discardableResult
    private func readProcesses() async -> Bool {
        let asked = chatKey
        guard let listed = await appState.loadBackgroundProcesses(), !Task.isCancelled, chatKey == asked else { return false }
        seenRunning.formUnion(listed.filter(\.isRunning).map(\.id))
        listedProcesses = listed
        return true
    }

    private var strip: some View {
        let line = line
        return HStack(spacing: 4) {
            Button {
                Haptics.selection()
                showsSheet = true
            } label: {
                HStack(spacing: 8) {
                    if line.working {
                        ProgressView().controlSize(.small).accessibilityHidden(true)
                    } else {
                        Image(systemName: line.blocked ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .foregroundStyle(line.blocked ? Color.red : Color.green)
                            .accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: line.headline)
                            .scaledFont(.subheadline.weight(.semibold))
                            .foregroundStyle(line.blocked && !line.working ? Color.red : Color.primary)
                            .lineLimit(1)
                        ForEach(line.details, id: \.self) { detail in
                            Text(verbatim: detail)
                                .scaledFont(.caption)
                                .foregroundStyle(line.blocked ? Color.red : Color.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.up")
                        .scaledFont(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityHint(Text(AppLocalization.string("Shows the chat’s background work", table: .chat)))
            if line.settled {
                Button {
                    hidden = true
                } label: {
                    Image(systemName: "xmark")
                        .scaledFont(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(AppLocalization.string("Dismiss")))
            }
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
        .conduitGlassControl(cornerRadius: 20, tint: .clear)
    }
}

/// The chat's background work, from its line: the commands Hermes left
/// running for it, each with Stop, and its Kanban tasks. A task's row opens
/// it over the chat, on its own board, so reading it never leaves the
/// conversation; the task's Open in Tasks goes on to the full board
/// (desktop issue 593).
private struct ChatBackgroundWorkSheet: View {
    let appState: AppState
    let tasks: [ChatKanbanTask]
    let processes: [BackgroundProcess]
    /// Tasks shows this dashboard's boards: a far chat's tasks open here,
    /// on their own dashboard, but not there.
    let canOpenInTasks: Bool
    /// Reads the processes again once one stopped.
    let reloadProcesses: () async -> Void
    /// The task shown, by its id: a dependency opened from the chat's task
    /// too, with the board it is on.
    let openInTasks: (String, String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var opened: ChatKanbanTaskSheet?
    @State private var loadingID: String?
    @State private var failure: String?
    /// Only the last tap's task opens: an earlier, slower read drops.
    @State private var request = 0

    var body: some View {
        NavigationStack {
            List {
                if !processes.isEmpty {
                    Section {
                        ForEach(processes) { process in
                            BackgroundProcessCard(process: process, reload: reloadProcesses)
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                        }
                    } header: {
                        Text(AppLocalization.string("Background processes", table: .chat))
                    } footer: {
                        Text(AppLocalization.string("Started by Hermes for this chat. They keep running until they finish or you stop them.", table: .chat))
                    }
                }
                if !tasks.isEmpty {
                    Section {
                        ForEach(tasks) { task in
                            Button { open(task) } label: { row(task) }
                                .buttonStyle(.plain)
                                .accessibilityHint(Text(AppLocalization.string("Opens the task here, over the chat", table: .chat)))
                        }
                    } header: {
                        Text(verbatim: ChatKanbanTasks.label(tasks))
                    } footer: {
                        VStack(alignment: .leading, spacing: 6) {
                            if let failure {
                                Text(verbatim: failure).foregroundStyle(.red)
                            }
                            Text(AppLocalization.string("Cards this chat put on the Kanban board. Hermes’ workers run them in the background.", table: .chat))
                        }
                    }
                }
            }
            .navigationTitle(Text(AppLocalization.string("Background work", table: .chat)))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .foldAwareDetents([.medium, .large])
        .sheet(item: $opened) { sheet in
            KanbanTaskDetailView(task: sheet.task, openInTasks: canOpenInTasks ? { openInTasks($0, sheet.board) } : nil)
                .environment(sheet.store)
                .environmentObject(appState)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
    }

    /// The task, read on its own board, then opened over the chat.
    private func open(_ task: ChatKanbanTask) {
        request += 1
        let asked = request
        failure = nil
        loadingID = task.id
        Task {
            defer { if request == asked { loadingID = nil } }
            do {
                let found = try await appState.loadChatKanbanTask(task)
                guard request == asked else { return }
                opened = ChatKanbanTaskSheet(store: found.store, task: found.task, board: task.board)
            } catch is CancellationError {
                return
            } catch {
                guard request == asked else { return }
                failure = UserFacingError.message(for: error)
            }
        }
    }

    private func row(_ task: ChatKanbanTask) -> some View {
        let status = KanbanStatusPresentation.forStatus(task.status)
        let boards = Set(tasks.map(\.board))
        let detail = [task.assignee, boards.count > 1 || task.board != "default" ? task.boardName : nil]
            .compactMap { $0 }
            .joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: status.systemImage)
                    .foregroundStyle(status.tint)
                    .accessibilityHidden(true)
                Text(verbatim: task.title)
                    .scaledFont(.body.weight(.medium))
                    .lineLimit(2)
                Spacer(minLength: 6)
                if loadingID == task.id {
                    ProgressView().controlSize(.small)
                } else {
                    Text(verbatim: status.displayName)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
                Image(systemName: "chevron.right")
                    .scaledFont(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            if !detail.isEmpty {
                Text(verbatim: detail)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
            if let error = task.error {
                Text(verbatim: error)
                    .scaledFont(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(3)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}

/// One of the chat's Kanban tasks, open over the chat on its own board.
private struct ChatKanbanTaskSheet: Identifiable {
    let id = UUID()
    let store: KanbanStore
    let task: KanbanTask
    /// The board it was read on: Open in Tasks looks there first (#3380).
    let board: String
}
