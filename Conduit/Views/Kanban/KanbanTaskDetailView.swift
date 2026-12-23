import SwiftUI

/// Task operator detail (Kanban V2).
///
/// Desktop drawer parity adapted to iPhone navigation:
/// - Assignment/reassignment through the DEDICATED `/reassign` endpoint
///   (reclaim-first, upstream default), never a generic assignee PATCH.
/// - Model/provider/reasoning override visible and editable where the backend
///   permits (PATCH with explicit clear flags), showing inheritance clearly.
/// - Diagnostics with the backend's structured recovery actions (reclaim,
///   copy CLI hint). No recovery mutation is ever invented from text.
/// - Dependencies (Blocked by / Blocks) with replace-current-detail tap
///   navigation — no recursive sheet stacks.
/// - Activity timeline mapping known event kinds to prose; unknown kinds get
///   a graceful fallback.
/// - Richer runs and a dedicated worker-log screen.
///
/// The V1 draft-safety core is PRESERVED: a 4-second poll refreshes comments,
/// runs, events, and metadata but never overwrites unsaved user edits; diffs
/// run against the last-synced server baseline.
struct KanbanTaskDetailView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var appLanguage = AppLanguageStore.shared
    /// Editable fields as last synced from the server. The draft fields below
    /// are compared against this so a poll can refresh collections WITHOUT
    /// ever overwriting unsaved user edits.
    private struct ServerBaseline: Equatable {
        var title: String
        var bodyText: String
        var status: String
    }

    @Environment(KanbanStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    /// On Tasks' Board: the board Tasks shows may be another dashboard's.
    @Environment(\.readsFarTasks) private var readsFarTasks
    /// Rows estimate how many columns a line holds at this text size.
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private let initialTask: KanbanTask
    /// This sheet's own presentation: a reopened task, or another task's
    /// sheet, is a different one (KanbanStore.presentedTaskSheet).
    @State private var sheetPresentation = UUID()
    /// Replace-current-detail navigation target for dependency taps. The
    /// sheet never stacks another sheet; it swaps the displayed identity.
    @State private var displayedTaskID: String
    @State private var detail: KanbanTaskDetail?
    // Draft (editable) state — owned by the user until saved.
    @State private var title: String
    @State private var taskBody: String
    @State private var status: String
    @State private var baseline: ServerBaseline
    @State private var remoteChangeNotice: String?
    @State private var comment = ""
    @State private var isSaving = false
    @State private var isAddingComment = false
    @State private var isRequeuing = false
    @State private var isUnblocking = false
    @State private var isLoadingDetail = false
    @State private var showDeleteConfirmation = false
    /// Triage actions (V3A): Specify / Decompose are offered ONLY for
    /// eligible (triage) tasks, and Decompose always requires confirmation.
    /// Both actions freeze the task identity + board/server stamp AT THE TAP
    /// (PendingTriageAction) and the store revalidates the stamp at its
    /// mutation boundary; Decompose additionally stages its PendingTriageAction
    /// BY VALUE through the confirmation dialog, so confirming an action
    /// staged for task A can never act on task B after navigation.
    @State private var isSpecifying = false
    @State private var isDecomposing = false
    @State private var pendingDecompose: PendingTriageAction?
    /// V3A merge pass: task/context marker of the LAST successful
    /// Specify/Decompose. While the displayed identity matches it, the Triage
    /// Actions stay suppressed even if a failed authoritative refresh leaves
    /// the cached detail reporting triage - a committed task is never offered
    /// a second triage mutation. Cleared by authoritative reconciliation or
    /// identity/context replacement.
    @State private var completedTriageMutation: CompletedTriageMutation?
    @State private var actionNotice: String?
    @State private var showReassignSheet = false
    @State private var showModelSheet = false
    @State private var modelOverrideDraft = TaskModelOverride()
    /// The CURRENT model-editor sheet session: the task identity the sheet
    /// was opened for plus the SERVER override frozen at open time. "Did the
    /// user edit anything?" is always draft vs THIS baseline — never vs a
    /// later poll — so a no-edit dismissal can never overwrite a concurrent
    /// server change, and a session for task A can never commit against B.
    @State private var modelOverrideSession: KanbanModelOverrideSession?
    @State private var errorMessage: String?
    @State private var refreshErrorMessage: String?
    /// A row's whole text (run summary, event payload, comment), opened by
    /// tapping the row.
    @State private var fullText: KanbanFullText?
    /// Activity lists its newest events until the operator asks for the rest.
    @State private var showsAllEvents = false
    @State private var openingAttachmentID: String?
    @State private var attachmentError: String?
    /// The attachment download in flight, cancelled when the screen moves
    /// to another task or goes away, so its file never opens over them.
    @State private var attachmentDownload: Task<Void, Never>?
    /// Which download owns the spinner and the handle above: going to
    /// another task and back starts a new one, and the old one's late
    /// cleanup must leave the new one alone.
    @State private var attachmentDownloadToken: UUID?

    /// Opened over a chat (one of its Kanban tasks, desktop issue 593): the
    /// toolbar's way to the full board in Tasks, for the task shown (a
    /// dependency opened from it included), by its id. Nil on Tasks itself,
    /// and for a far chat's task, whose board Tasks doesn't show.
    private let openInTasks: ((String) -> Void)?

    init(task: KanbanTask, openInTasks: ((String) -> Void)? = nil) {
        initialTask = task
        self.openInTasks = openInTasks
        _displayedTaskID = State(initialValue: task.id)
        _title = State(initialValue: task.title)
        _taskBody = State(initialValue: task.body ?? "")
        _status = State(initialValue: task.status)
        _baseline = State(initialValue: ServerBaseline(title: task.title, bodyText: task.body ?? "", status: task.status))
    }

    /// The actionable task for the CURRENT displayed identity — the only
    /// object any task-specific render or mutation may go through — or nil
    /// while that identity's detail is loading / failed to load.
    ///
    /// INVARIANT: whenever non-nil, displayedTask.id == displayedTaskID.
    /// The opening task is a legal actionable task ONLY while the screen
    /// still displays the identity it opened with: after a dependency tap
    /// swaps the identity, a slow or failed replacement load must NEVER fall
    /// back to the previous task's data.
    private var displayedTask: KanbanTask? {
        KanbanDetailIdentityPolicy.actionableTask(
            displayedID: displayedTaskID,
            detailTask: detail?.task,
            initialTask: initialTask
        )
    }

    /// True once the displayed identity has an actionable task (loaded
    /// detail, or the still-current opening task).
    private var isDisplayedTaskLoaded: Bool {
        displayedTask != nil
    }

    private var isRunning: Bool {
        displayedTask?.status == "running"
    }

    private var isBlocked: Bool {
        displayedTask?.status == "blocked"
    }

    /// What a blocked task waits on: the worker's question, a task created
    /// Blocked, or a block with no reason. Nil for a dependency block, which
    /// otherwise gets no callout (Dependencies shows what it waits for); when
    /// every blocker has finished, the callout shows for the nil wait alone.
    private var blockedWait: KanbanBlockedQuestion.Wait? {
        guard isBlocked, let detail else { return nil }
        return KanbanBlockedQuestion.wait(in: detail)
    }

    /// The worker's question on a blocked task. Only a question gets Reply &
    /// unblock; any other block is moved on with Status.
    private var blockedQuestion: String? {
        if case .question(let question)? = blockedWait { return question }
        return nil
    }

    /// A blocked task whose blockers have all finished: Hermes keeps a
    /// block an agent or a person set, so the callout says it won't lift
    /// by itself.
    private var blockersFinished: Bool {
        guard isBlocked, let detail else { return false }
        return KanbanBlockedQuestion.blockersFinished(in: detail)
    }

    private var hasUnsavedChanges: Bool {
        KanbanDetailDraftPolicy.isDirty(
            draftTitle: title,
            draftBody: taskBody,
            draftStatus: status,
            baselineTitle: baseline.title,
            baselineBodyText: baseline.bodyText,
            baselineStatus: baseline.status
        )
    }

    private var statusOptions: [KanbanStatusPresentation] {
        var values = KanbanStatusPresentation.manuallySelectableStatuses
        if !values.contains(where: { $0.rawValue == status }) {
            values.insert(KanbanStatusPresentation.forStatus(status), at: 0)
        }
        return values
    }

    private var hasDispatcherFallback: Bool {
        !(store.orchestration?.resolvedDefaultAssignee ?? "").isEmpty
    }

    /// True while the displayed identity still matches a completed triage
    /// mutation for its board/server context (cached triage status must not
    /// re-expose Specify/Decompose for a task whose server-side action
    /// already committed).
    private var triageActionsSuppressed: Bool {
        KanbanTriageCompletionPolicy.isSuppressed(
            completed: completedTriageMutation,
            displayedTaskID: displayedTaskID,
            context: store.loadedContextStamp
        )
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    // Identity gate: while the displayed identity has no
                    // actionable task (a replacement detail is loading or
                    // failed), NO task-specific content renders or acts — the
                    // task this screen opened with must not leak through as
                    // the displayed task's data.
                    if let currentTask = displayedTask {
                        editorSection
                        assignmentExecutionSection
                        triageActionsSection
                        if currentTask.status == "ready", (currentTask.assignee ?? "").isEmpty, !hasDispatcherFallback {
                            readyUnassignedCallout
                        }
                        // A blocked task is waiting on the operator: the
                        // worker's question (when it asked one) and the reply
                        // box sit together up top.
                        if isBlocked {
                            if blockedWait != nil || blockersFinished {
                                blockedCallout(blockedWait, blockersFinished: blockersFinished)
                            }
                            commentsSection
                        }
                        diagnosticsSection
                        resultSection(currentTask)
                        dependenciesSection
                        if !isBlocked {
                            commentsSection
                        }
                        attachmentsSection
                        activitySection
                        runsSection
                        workerLogLink
                        // V3A success feedback lives OUTSIDE the eligibility-
                        // gated Triage Actions section: after a successful
                        // Specify/Decompose the task leaves triage and the
                        // section disappears - the notice must survive.
                        if let actionNotice {
                            Label(actionNotice, systemImage: "checkmark.circle")
                                .scaledFont(.footnote)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if let remoteChangeNotice {
                            Text(remoteChangeNotice)
                                .scaledFont(.footnote)
                                .foregroundStyle(.orange)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if hasUnsavedChanges {
                            Text("Unsaved edits")
                                .scaledFont(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                        if let refreshErrorMessage {
                            Text("Refresh failed: \(refreshErrorMessage)")
                                .scaledFont(.footnote)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if let errorMessage {
                            Text(errorMessage)
                                .scaledFont(.footnote)
                                .foregroundStyle(.red)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else if let errorMessage {
                        // The displayed identity's detail failed to load. The
                        // screen stays on THIS identity (the poll loop keeps
                        // retrying it); the task that opened the screen is
                        // never resurrected as actionable content.
                        loadFailureView(errorMessage)
                    } else {
                        replacementLoadingView
                    }
                }
                .padding(16)
            }
            .background(ConduitBackdrop())
            .navigationTitle("Task")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                if let openInTasks {
                    ToolbarItem(placement: .primaryAction) {
                        Button(AppLocalization.string("Open in Tasks", table: .tasks)) { openInTasks(displayedTaskID) }
                            .accessibilityIdentifier("chatKanbanTask.openInTasks")
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    actionsMenu
                }
            }
            // Replace-current-detail: dependency taps swap the polled identity;
            // drafts re-seed because the user navigated away from them.
            .task(id: displayedTaskID) {
                await loadDetail(force: true)
            }
            // The poll stops in the background, and slows to a backstop
            // while the board's live stream is connected. Without the
            // stream, reads that find nothing new space themselves out.
            .task(id: "\(displayedTaskID)|\(scenePhase == .background)|\(store.liveStreamConnected)") {
                guard scenePhase != .background else { return }
                var unchangedReads = 0
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(nanoseconds: KanbanPollingPolicy.detailInterval(
                            streaming: store.liveStreamConnected,
                            unchangedReads: unchangedReads,
                            conditions: DeviceConditionsMonitor.shared.current
                        ))
                    } catch {
                        break
                    }
                    guard !Task.isCancelled else { break }
                    // loadDetail skips a read under a write or another load:
                    // that tick isn't a read, so it doesn't count.
                    guard !isSaving, !isAddingComment, !isRequeuing, !isUnblocking, !isLoadingDetail else { continue }
                    let before = detail
                    await loadDetail()
                    // Only a read that landed and found nothing new counts:
                    // a failed one keeps the base pace, so a recovery shows soon.
                    let landed = detail != nil && refreshErrorMessage == nil
                    unchangedReads = landed && detail == before ? unchangedReads + 1 : 0
                }
            }
            // V3D: a coalesced live-event batch that TOUCHES the displayed
            // task wakes the same loadDetail path as ordinary polling - it
            // already refuses to overwrite active saves/comments/requeues,
            // in-flight loads, and unsaved local drafts. Unrelated task IDs
            // never wake this surface.
            .onChange(of: store.liveInvalidation) { _, invalidation in
                guard KanbanLiveUpdateSupport.shouldRefreshDetail(
                    invalidation: invalidation,
                    currentStamp: store.loadedContextStamp,
                    isSnapshotActionable: store.isSelectedSnapshotLoaded,
                    displayedTaskID: displayedTaskID
                ) else { return }
                Task { await loadDetail() }
            }
            .onChange(of: displayedTaskID) { _, newValue in
                guard newValue != detail?.task.id else { return }
                // Identity switch (dependency tap): drop everything the old
                // identity owned BEFORE the replacement load starts, so the
                // old poll's completion can neither repopulate collections nor
                // flash its errors onto the new screen.
                detail = nil
                isLoadingDetail = false
                isSaving = false
                // Comment-flow spinners are released ONLY through
                // identity-guarded defers, and a stale completion must skip
                // that release — so the swap itself clears the flags (and
                // the unsent draft) the departing identity owned. Otherwise
                // the new identity's Add-comment button and its poll guard
                // stay frozen forever, and A's unsent text could post to B.
                isAddingComment = false
                isRequeuing = false
                isUnblocking = false
                comment = ""
                // No sheet/alert may stay armed over the replacement
                // identity: a presented editor or confirmation belongs to
                // the departed task and must never act on the new one.
                showReassignSheet = false
                showModelSheet = false
                showDeleteConfirmation = false
                isSpecifying = false
                isDecomposing = false
                pendingDecompose = nil
                completedTriageMutation = nil
                actionNotice = nil
                title = ""
                taskBody = ""
                status = "todo"
                baseline = ServerBaseline(title: "", bodyText: "", status: "todo")
                remoteChangeNotice = nil
                errorMessage = nil
                refreshErrorMessage = nil
                attachmentDownload?.cancel()
                attachmentDownload = nil
                attachmentDownloadToken = nil
                openingAttachmentID = nil
                attachmentError = nil
                fullText = nil
                showsAllEvents = false
                modelOverrideDraft = TaskModelOverride()
                // The open editor session belonged to the departed identity;
                // its dismissal must never commit against the new one.
                modelOverrideSession = nil
            }
            .sheet(item: $fullText) { content in
                KanbanFullTextSheet(content: content)
            }
            .sheet(isPresented: $showReassignSheet) {
                KanbanReassignSheet(taskID: displayedTaskID, currentAssignee: displayedTask?.assignee) {
                    // Show the new assignee now rather than at the next poll.
                    Task { await loadDetail(force: true) }
                }
                    .environment(store)
                    .foldAwareDetents([.medium])
            }
            .sheet(isPresented: $showModelSheet) {
                KanbanModelOverrideSheet(value: $modelOverrideDraft)
                    .environment(store)
                    .environment(\.readsFarTasks, readsFarTasks)
                    .environmentObject(appState)
                    .foldAwareDetents([.medium, .large])
            }
            .onChange(of: showModelSheet) { wasOpen, nowOpen in
                guard !nowOpen, wasOpen else { return }
                defer { modelOverrideSession = nil }
                // THREE conceptually separate concerns (V2 correctness):
                //   1. draft vs sheet-open baseline -> did the user edit anything?
                //   2. displayed server task NOW     -> authorizes the write and
                //      defines the network target (frozen BELOW, before the
                //      async Task is spawned);
                //   3. post-await identity guard     -> may the completion touch
                //      the CURRENT UI (stale completions stay UI-inert).
                // A no-edit dismissal can NEVER overwrite a server value that
                // changed while the sheet was open; an actual edit is diffed
                // against the captured server snapshot for correct clear/set
                // flags. Freezing the target here closes the dismiss-to-Task
                // scheduling gap: a navigation A -> B between dismissal and
                // execution can never retarget the PATCH to B.
                guard let target = KanbanModelOverrideSessionPolicy.commitTarget(
                    session: modelOverrideSession,
                    draft: modelOverrideDraft,
                    displayedTask: displayedTask,
                    displayedTaskID: displayedTaskID
                ) else { return }
                Task {
                    await commitModelOverride(
                        target.value,
                        startedTask: target.startedTask,
                        expectedID: target.expectedID
                    )
                }
            }
            .alert("Delete this task?", isPresented: $showDeleteConfirmation) {
                Button("Delete", role: .destructive) { Task { await deleteTask() } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This permanently removes the task from the selected Hermes board.")
            }
            .confirmationDialog(
                KanbanTriageActionsPolicy.decomposeConfirmationTitle,
                isPresented: Binding(
                    get: { pendingDecompose != nil },
                    set: { if !$0 { pendingDecompose = nil } }
                ),
                titleVisibility: .visible,
                presenting: pendingDecompose
            ) { staged in
                Button("Decompose") { confirmDecompose(staged) }
                Button("Cancel", role: .cancel) { pendingDecompose = nil }
            } message: { _ in
                Text(KanbanTriageActionsPolicy.decomposeConfirmationMessage)
            }
            .onChange(of: appState.activeDashboardID) { _, _ in
                fullText = nil
                showReassignSheet = false
                modelOverrideSession = nil
                showModelSheet = false
                showDeleteConfirmation = false
                pendingDecompose = nil
            }
            // Proactive disarm: when the loaded board identity changes, any
            // staged triage action AND any completion marker are now foreign.
            // The confirm-time store stamp revalidation remains the hard
            // boundary.
            .onChange(of: store.loadedBoardSlug) { _, _ in
                pendingDecompose = nil
                completedTriageMutation = nil
            }
            // This sheet is the one on screen until it goes; a two-step action
            // that outlives it reports on the board instead (see reportsOnBoard).
            .onAppear { store.taskSheetAppeared(sheetPresentation) }
            .onDisappear {
                attachmentDownload?.cancel()
                store.taskSheetDisappeared(sheetPresentation)
            }
        }
    }

    private var hasAnyServerOverride: Bool {
        guard let task = displayedTask else { return false }
        return !(task.modelOverride ?? "").isEmpty
            || !(task.providerOverride ?? "").isEmpty
            || !(task.reasoningEffort ?? "").isEmpty
    }

    // MARK: - Actions menu

    private var actionsMenu: some View {
        Menu {
            Button {
                if let task = displayedTask {
                    KanbanClipboard.copy(task.id, announcement: AppLocalization.string("Task ID copied", table: .tasks))
                }
            } label: {
                Label("Copy Task ID", systemImage: "doc.on.doc")
            }
            .disabled(!isDisplayedTaskLoaded)
            Button {
                if let task = displayedTask {
                    KanbanClipboard.copy(task.title.isEmpty ? task.id : task.title, announcement: AppLocalization.string("Title copied", table: .tasks))
                }
            } label: {
                Label("Copy Task Title", systemImage: "doc.on.doc.fill")
            }
            .disabled(!isDisplayedTaskLoaded)
            Button {
                showReassignSheet = true
            } label: {
                Label("Reassign…", systemImage: "person.2")
            }
            .disabled(!isDisplayedTaskLoaded)
            Divider()
            // Archive is first-class but NOT destructive upstream (plain
            // archived-status PATCH), so it carries no destructive styling.
            Button {
                Task { await archiveTask() }
            } label: {
                Label("Archive", systemImage: "archivebox")
            }
            .disabled(!isDisplayedTaskLoaded || displayedTask?.status == "archived")
            Button(role: .destructive) {
                showDeleteConfirmation = true
            } label: {
                Label("Delete…", systemImage: "trash")
            }
            .disabled(!isDisplayedTaskLoaded)
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("Task actions")
    }

    // MARK: - Editor

    private var editorSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Title", text: $title)
                .scaledFont(.headline)
                .textFieldStyle(.roundedBorder)
            TextEditor(text: $taskBody)
                .frame(minHeight: 120)
                .padding(4)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))
            // Settings' dropdown field. A status Hermes sets itself (Running,
            // Review) is listed while the task is in it, but can't be picked.
            ConduitMenuPicker(
                value: status,
                choices: statusOptions.map { (id: $0.rawValue, title: $0.displayName) },
                onSelect: { picked in
                    guard KanbanStatusPresentation.forStatus(picked).isManuallySelectable else { return }
                    status = picked
                }
            ) {
                Text("Status").foregroundStyle(.secondary)
            }
            Button {
                Task { await saveChanges() }
            } label: {
                HStack {
                    Spacer()
                    if isSaving { ProgressView() } else { Text("Save changes") }
                    Spacer()
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.conduitAccent)
            .disabled(isSaving || isAddingComment || isRequeuing || isUnblocking || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    // MARK: - Assignment & execution

    private var assignmentExecutionSection: some View {
        ConduitSettingsSection(title: AppLocalization.string("Assignment & Execution", table: .tasks), symbol: "person.crop.rectangle.stack", tint: .conduitAura) {
            HStack(spacing: 8) {
                // Label and value as SettingsMetricRow draws them, so the
                // card's rows read alike.
                Text("Assignee")
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                if let assignee = displayedTask?.assignee, !assignee.isEmpty {
                    Text(assignee)
                        .scaledFont(.subheadline.weight(.medium))
                        .lineLimit(1)
                } else {
                    Text(AppLocalization.string("Unassigned", table: .tasks) + (displayedTask?.status == "ready" && hasDispatcherFallback ? " " + AppLocalization.string("→ default", table: .tasks) : ""))
                        .foregroundStyle(.secondary)
                }
                Button {
                    showReassignSheet = true
                } label: {
                    Image(systemName: "person.2")
                        .foregroundStyle(.conduitAccent)
                        .frame(minWidth: 32, minHeight: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Reassign task")
            }
            if let priority = displayedTask?.priority {
                SettingsMetricRow(label: AppLocalization.string("Priority"), value: String(priority))
            }
            if let workspaceKind = displayedTask?.workspaceKind, !workspaceKind.isEmpty,
               let path = displayedTask?.workspacePath, !path.isEmpty {
                SettingsMetricRow(label: AppLocalization.string("Workspace"), value: workspaceKind + ": " + path, lineLimit: 2)
            } else if let path = displayedTask?.workspacePath, !path.isEmpty {
                SettingsMetricRow(label: AppLocalization.string("Workspace"), value: path, lineLimit: 2)
            }
            Button {
                // Begin a NEW sheet session: freeze the server value AT OPEN
                // TIME as both the editor draft and the session baseline.
                // While the sheet is closed the row below renders the server
                // value directly; while it is open, polling may move the
                // server underneath, but "did the user edit?" stays draft vs
                // baseline — the server change is never mistaken for an edit.
                let serverOverride = KanbanModelOverrideDisplayPolicy.override(for: displayedTask)
                modelOverrideSession = KanbanModelOverrideSession(
                    taskID: displayedTaskID,
                    baseline: serverOverride
                )
                modelOverrideDraft = serverOverride
                showModelSheet = true
            } label: {
                HStack(spacing: 8) {
                    Text("Model")
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    // Display-only: derived from the loaded server task,
                    // never from the editor draft.
                    Text(KanbanModelOverrideDisplayPolicy.label(for: displayedTask, inheritCopy: AppLocalization.string("Inherit from profile", table: .tasks)))
                        .scaledFont(.subheadline.weight(.medium))
                        .foregroundStyle(hasAnyServerOverride ? Color.primary : Color.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.trailing)
                    SettingsChevron()
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Edits the per-task model, provider, and reasoning override")
            if isRunning, let pid = displayedTask?.workerPid {
                SettingsMetricRow(label: AppLocalization.string("Worker PID", table: .tasks), value: String(pid))
            }
            if let createdBy = displayedTask?.createdBy, !createdBy.isEmpty {
                SettingsMetricRow(label: AppLocalization.string("Created by", table: .tasks), value: createdBy, lineLimit: 1)
            }
            if let failures = displayedTask?.consecutiveFailures, failures > 0 {
                SettingsMetricRow(label: AppLocalization.string("Consecutive failures", table: .tasks), value: String(failures))
            }
            if let failure = displayedTask?.lastFailureError, !failure.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Last failure")
                        .scaledFont(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(failure)
                        .scaledFont(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
    }

    // MARK: - Triage actions (V3A)

    /// Dedicated Triage Actions section: shown ONLY for eligible (triage)
    /// tasks — the backend refusal contract is `task is not in triage`,
    /// so no other status may ever expose these actions (and never on
    /// generic cards). Decompose surfaces a confirmation; Specify is a
    /// direct action; both report the backend's semantic refusal verbatim.
    @ViewBuilder
    private var triageActionsSection: some View {
        // Suppression outranks the cached status: a task whose Specify/
        // Decompose already committed must not be offered the actions again
        // merely because the authoritative refresh failed (merge pass).
        if KanbanTriagePolicy.isEligible(task: displayedTask), !triageActionsSuppressed {
            ConduitSettingsSection(title: AppLocalization.string("Triage Actions", table: .tasks), symbol: "tray.and.arrow.down", tint: .conduitAccent) {
                Button {
                    // V3A final pass: capture the task identity + board/server
                    // stamp SYNCHRONOUSLY at the tap, then schedule. The store
                    // revalidates the stamp at its mutation boundary; a task
                    // shown as A at tap time can never be specified as B.
                    guard let pending = PendingTriageAction.capture(
                        task: displayedTask,
                        isSnapshotActionable: store.isSelectedSnapshotLoaded,
                        stamp: store.loadedContextStamp
                    ) else { return }
                    isSpecifying = true
                    errorMessage = nil
                    Task { await specifyTask(pending: pending) }
                } label: {
                    HStack {
                        Spacer()
                        if isSpecifying { ProgressView() } else { Label("Specify Task", systemImage: "sparkles") }
                        Spacer()
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.conduitAccent)
                .disabled(isSpecifying || isDecomposing)

                Button {
                    // Decompose may create and assign multiple dependent
                    // tasks: it is ALWAYS confirmation-gated, and the
                    // confirmation is bound BY VALUE to the task/context
                    // staged at this tap (the action policy answers, never
                    // the view directly).
                    guard KanbanTriageActionsPolicy.decomposeTap() == .confirm,
                          let pending = PendingTriageAction.capture(
                              task: displayedTask,
                              isSnapshotActionable: store.isSelectedSnapshotLoaded,
                              stamp: store.loadedContextStamp
                          ) else { return }
                    pendingDecompose = pending
                } label: {
                    HStack {
                        Spacer()
                        if isDecomposing { ProgressView() } else { Label("Decompose Into Tasks", systemImage: "flask") }
                        Spacer()
                    }
                }
                .buttonStyle(.bordered)
                .disabled(isSpecifying || isDecomposing)
            }
        }
    }

    /// Confirmation of a STAGED action only: the staged task identity and
    /// stamp are passed BY VALUE to the store, which revalidates the stamp
    /// back-to-back with its operation-context capture. After task
    /// navigation, board switching, or server reconfiguration the stale
    /// confirmation is discarded without any request.
    private func confirmDecompose(_ staged: PendingTriageAction) {
        pendingDecompose = nil
        isDecomposing = true
        errorMessage = nil
        Task { await decomposeTask(pending: staged) }
    }

    private var readyUnassignedCallout: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Ready but unassigned", systemImage: "bolt.slash")
                .scaledFont(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
            Text("No profile is attached and Hermes has no default assignee configured, so this task will not run until someone assigns it.")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            Button {
                showReassignSheet = true
            } label: {
                Text("Reassign now")
            }
            .buttonStyle(.bordered)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
        }
    }

    /// Says in plain words what the task waits on and how to move it on;
    /// never a code Hermes wrote, such as `initial_status` (issue #1601).
    private func blockedCallout(_ wait: KanbanBlockedQuestion.Wait?, blockersFinished: Bool) -> some View {
        let tint = KanbanStatusPresentation.forStatus("blocked").tint
        let finishedNote = AppLocalization.string("Everything it was blocked by is done, but Hermes doesn't lift a block an agent or a person set: it stays Blocked until someone moves it on.", table: .tasks)
        return VStack(alignment: .leading, spacing: 6) {
            switch wait {
            case nil:
                Label("Waiting on you", systemImage: "hand.raised")
                    .scaledFont(.subheadline.weight(.semibold))
                    .foregroundStyle(tint)
                Text(finishedNote)
                    .scaledFont(.footnote)
                Text("When it can go ahead, set its status to Ready and save. Add a comment first if the worker needs to know something.")
                    .scaledFont(.caption2)
                    .foregroundStyle(.secondary)
            case .question(let question)?:
                Label("The agent needs you", systemImage: "questionmark.bubble")
                    .scaledFont(.subheadline.weight(.semibold))
                    .foregroundStyle(tint)
                Text(question)
                    .scaledFont(.footnote)
                    .textSelection(.enabled)
                if blockersFinished {
                    Text(finishedNote)
                        .scaledFont(.caption2)
                        .foregroundStyle(.secondary)
                }
                Text("Reply & unblock posts your answer and moves the task back to Ready, so the next run sees it. Add comment only posts it, and the task stays Blocked.")
                    .scaledFont(.caption2)
                    .foregroundStyle(.secondary)
            case .createdBlocked?, .noReason?:
                Label("Waiting on you", systemImage: "hand.raised")
                    .scaledFont(.subheadline.weight(.semibold))
                    .foregroundStyle(tint)
                Text(wait == .createdBlocked
                     ? AppLocalization.string("This task was created as Blocked, so no worker starts it until you move it on. The agent didn't ask a question: the description says what the task is for.", table: .tasks)
                     : AppLocalization.string("No reason was given for this block, and the agent didn't ask a question.", table: .tasks))
                    .scaledFont(.footnote)
                if blockersFinished {
                    Text(finishedNote)
                        .scaledFont(.footnote)
                }
                Text("When it can go ahead, set its status to Ready and save. Add a comment first if the worker needs to know something.")
                    .scaledFont(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(tint.opacity(0.35), lineWidth: 1)
        }
    }

    // MARK: - Diagnostics

    @ViewBuilder
    private var diagnosticsSection: some View {
        if let diagnostics = displayedTask?.diagnostics, !diagnostics.isEmpty {
            ConduitSettingsSection(title: AppLocalization.string("Diagnostics (\(diagnostics.count))", table: .tasks), symbol: "stethoscope", tint: .red) {
                ForEach(Array(diagnostics.enumerated()), id: \.offset) { _, diagnostic in
                    diagnosticCard(diagnostic)
                }
            }
        }
    }

    private func diagnosticCard(_ diagnostic: KanbanDiagnostic) -> some View {
        let severityColor = severityTint(diagnostic.severity)
        return VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: severityIcon(diagnostic.severity))
                    .foregroundStyle(severityColor)
                Text(diagnostic.title.isEmpty ? diagnostic.kind : diagnostic.title)
                    .scaledFont(.subheadline.weight(.semibold))
                if diagnostic.count > 1 {
                    Text("×\(diagnostic.count)")
                        .scaledFont(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            if !diagnostic.detail.isEmpty {
                Text(diagnostic.detail)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(diagnostic.actions.filter { action in
                action.kind == "reclaim" || action.kind == "cli_hint"
            }.enumerated()), id: \.offset) { _, action in
                diagnosticActionButton(action)
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(severityColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(severityColor.opacity(0.3), lineWidth: 1)
        }
    }

    /// Only the backend's OWN structured actions are executable: `reclaim`
    /// maps to the dedicated reclaim endpoint, `cli_hint` copies its command.
    /// Anything else renders as inert text; no recovery mutation is ever
    /// invented from returned strings.
    @ViewBuilder
    private func diagnosticActionButton(_ action: KanbanDiagnosticAction) -> some View {
        switch action.kind {
        case "reclaim":
            Button {
                Task { await reclaimTask(reason: nil) }
            } label: {
                Label(action.label.isEmpty ? AppLocalization.string("Reclaim", table: .tasks) : action.label, systemImage: "arrow.clockwise.circle")
            }
            .buttonStyle(.bordered)
            .tint(action.suggested == true ? .conduitAccent : .secondary)
        case "cli_hint":
            Button {
                let command = action.payload?["command"]?.stringValue ?? action.label
                KanbanClipboard.copy(command, announcement: AppLocalization.string("Recovery command copied", table: .tasks))
            } label: {
                Label(action.label.isEmpty ? AppLocalization.string("Copy command", table: .tasks) : action.label, systemImage: "doc.on.doc")
            }
            .buttonStyle(.bordered)
        default:
            EmptyView()
        }
    }

    private func severityTint(_ severity: String) -> Color {
        switch severity.lowercased() {
        case "critical", "error": return .red
        case "warning": return .orange
        default: return .secondary
        }
    }

    private func severityIcon(_ severity: String) -> String {
        switch severity.lowercased() {
        case "critical": return "exclamationmark.octagon.fill"
        case "error": return "exclamationmark.triangle.fill"
        case "warning": return "exclamationmark.triangle"
        default: return "info.circle"
        }
    }

    // MARK: - Dependencies

    @ViewBuilder
    private var dependenciesSection: some View {
        if let links = detail?.links, !links.parents.isEmpty || !links.children.isEmpty {
            ConduitSettingsSection(title: AppLocalization.string("Dependencies", table: .tasks), symbol: "arrow.triangle.branch", tint: .conduitAura) {
                if !links.parents.isEmpty {
                    dependencyGroup(title: AppLocalization.string("Blocked by", table: .tasks), ids: links.parents)
                }
                if !links.children.isEmpty {
                    dependencyGroup(title: AppLocalization.string("Blocks", table: .tasks), ids: links.children)
                }
            }
        }
    }

    /// A child's result as its parent received it (`child_results`): its
    /// task result, else its latest run summary. The child's own screen,
    /// one tap away, has it whole.
    private func childResultPreview(for id: String) -> String? {
        guard let child = detail?.childResults.first(where: { $0.id == id }) else { return nil }
        return KanbanFullTextFormatter.childResultPreview(child)
    }

    private func dependencyGroup(title: String, ids: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .scaledFont(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(ids, id: \.self) { linkedID in
                let preview = childResultPreview(for: linkedID)
                Button {
                    // Replace-current-detail navigation: safe on iPhone, no
                    // recursive sheet stacks.
                    displayedTaskID = linkedID
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "link")
                            .foregroundStyle(.conduitTertiary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(linkedTaskTitle(for: linkedID))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            HStack(spacing: 5) {
                                Text(KanbanShortID.of(linkedID))
                                    .scaledFont(.caption2.monospaced())
                                    .foregroundStyle(.conduitTertiary)
                                if let linkedStatus = linkedTaskStatus(for: linkedID) {
                                    Text(KanbanStatusPresentation.forStatus(linkedStatus).displayName)
                                        .scaledFont(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if let preview, !preview.isEmpty {
                                Text(preview)
                                    .scaledFont(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                            }
                        }
                        Spacer()
                        SettingsChevron()
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open linked task \(linkedTaskTitle(for: linkedID))")
                // The child's result reads with the row, not only after opening it.
                .accessibilityValue(preview ?? "")
            }
        }
    }

    private func linkedTaskTitle(for id: String) -> String {
        let title = linkedTask(id)?.title
        return title?.isEmpty == false ? title! : KanbanShortID.of(id)
    }

    private func linkedTaskStatus(for id: String) -> String? {
        linkedTask(id)?.status
    }

    /// The board's task, found column by column without copying every
    /// column's tasks into one array on each pass (issue 3283).
    private func linkedTask(_ id: String) -> KanbanTask? {
        for column in store.board?.columns ?? [] {
            if let task = column.tasks.first(where: { $0.id == id }) { return task }
        }
        return nil
    }

    // MARK: - Comments

    private var commentsSection: some View {
        ConduitSettingsSection(title: AppLocalization.string("Comments", table: .tasks), symbol: "bubble.left.and.bubble.right", tint: .conduitAccent) {
            if let comments = detail?.comments, !comments.isEmpty {
                let lineWidth = KanbanFullTextFormatter.lineWidth(for: .footnote, at: dynamicTypeSize)
                ForEach(comments) { value in
                    if KanbanFullTextFormatter.textHasMoreToRead(KanbanFullTextFormatter.plainPreview(value.body), lineWidth: lineWidth) {
                        Button {
                            fullText = KanbanFullText(
                                title: AppLocalization.string("Comment from \(value.author)", table: .tasks),
                                subtitle: relativeDate(value.createdAt),
                                body: value.body
                            )
                        } label: {
                            commentRow(value, opensFullText: true)
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Shows the full text")
                        .padding(.vertical, 3)
                    } else {
                        commentRow(value, opensFullText: false)
                            .padding(.vertical, 3)
                    }
                }
            } else {
                Text("No comments yet.")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
            }
            TextEditor(text: $comment)
                .frame(minHeight: 70)
                .padding(4)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))
                .accessibilityLabel("New comment")
            if isRunning {
                Text("Comments reach the live worker between turns as an out-of-band note.")
                    .scaledFont(.caption2)
                    .foregroundStyle(.secondary)
            }
            // Side by side when every label fits on one line; stacked full
            // width when one doesn't (a long translation on an iPhone),
            // instead of pills whose labels wrap word by word (issue #1601).
            // Stacked, a label may still wrap at the largest text sizes
            // rather than be cut off.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { commentButtons(oneLine: true) }
                VStack(spacing: 8) { commentButtons(oneLine: false) }
            }
        }
    }

    private func commentRow(_ value: KanbanComment, opensFullText: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(value.author).scaledFont(.caption.weight(.semibold))
                Spacer()
                Text(relativeDate(value.createdAt))
                    .scaledFont(.caption2)
                    .foregroundStyle(.conduitTertiary)
                if opensFullText { fullTextChevron }
            }
            Text(KanbanFullTextFormatter.plainPreview(value.body))
                .scaledFont(.footnote)
                .lineLimit(Self.previewLineLimit)
                .multilineTextAlignment(.leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func commentButtons(oneLine: Bool) -> some View {
        Button {
            Task { await addComment() }
        } label: {
            HStack {
                Spacer(minLength: 0)
                if isAddingComment { ProgressView() } else { Label(isRunning ? AppLocalization.string("Send") : AppLocalization.string("Add comment", table: .tasks), systemImage: "paperplane").lineLimit(oneLine ? 1 : nil) }
                Spacer(minLength: 0)
            }
        }
        .buttonStyle(.bordered)
        .disabled(comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isAddingComment || isUnblocking || isRequeuing)
        .accessibilityLabel(isRunning ? AppLocalization.string("Send") : AppLocalization.string("Add comment", table: .tasks))
        if isRunning {
            // Upstream "Note & requeue": post the note, then reclaim so
            // the dispatcher re-runs the task with the note in context.
            Button {
                // The board is taken at the tap, before the task can start.
                let board = store.loadedContextStamp
                Task { await noteAndRequeue(startedBoard: board) }
            } label: {
                HStack {
                    Spacer(minLength: 0)
                    if isRequeuing { ProgressView() } else { Label("Note & requeue", systemImage: "arrow.uturn.backward.circle").lineLimit(oneLine ? 1 : nil) }
                    Spacer(minLength: 0)
                }
            }
            .buttonStyle(.bordered)
            .tint(.orange)
            .disabled(comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isRequeuing || isAddingComment || isUnblocking)
            .accessibilityLabel("Note & requeue")
        }
        if blockedQuestion != nil {
            // A comment alone leaves the task parked in Blocked; the
            // worker only reads the answer once the task runs again.
            Button {
                let board = store.loadedContextStamp
                Task { await replyAndUnblock(startedBoard: board) }
            } label: {
                HStack {
                    Spacer(minLength: 0)
                    if isUnblocking { ProgressView() } else { Label("Reply & unblock", systemImage: "arrowshape.turn.up.left").lineLimit(oneLine ? 1 : nil) }
                    Spacer(minLength: 0)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.conduitAccent)
            .disabled(comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isUnblocking || isAddingComment || isRequeuing)
            .accessibilityLabel("Reply & unblock")
        }
    }

    // MARK: - Activity

    @ViewBuilder
    private var activitySection: some View {
        if let events = detail?.events, !events.isEmpty {
            ConduitSettingsSection(title: AppLocalization.string("Activity (\(events.count))", table: .tasks), symbol: "clock.arrow.circlepath", tint: .conduitAccent) {
                let window = KanbanFullTextFormatter.activityShown(total: events.count, newest: Self.newestEventCount, showsAll: showsAllEvents)
                ForEach(events.prefix(window.shownCount)) { event in
                    activityRow(event)
                }
                if window.hiddenCount > 0 {
                    Button {
                        showsAllEvents = true
                    } label: {
                        Text(AppLocalization.string("Show \(window.hiddenCount) earlier events", table: .tasks))
                            .scaledFont(.caption.weight(.medium))
                            .foregroundStyle(.conduitAccent)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    /// An activity row; one whose event carries a payload opens it whole,
    /// since the row's detail line stops at two lines.
    @ViewBuilder
    private func activityRow(_ event: KanbanEvent) -> some View {
        let row = KanbanActivityFormatter.row(for: event)
        if KanbanFullTextFormatter.eventHasMoreToRead(event, detail: row.detail) {
            Button {
                // Built on tap, not with the row: nested payloads mean a
                // JSON encode nobody needs until the sheet opens.
                guard let payloadText = KanbanFullTextFormatter.eventText(event) else { return }
                fullText = KanbanFullText(
                    title: row.label,
                    subtitle: relativeDate(event.createdAt),
                    body: payloadText,
                    rendersMarkdown: false
                )
            } label: {
                activityRowContent(event, row: row, opensFullText: true)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows the full text")
        } else {
            activityRowContent(event, row: row, opensFullText: false)
        }
    }

    private func activityRowContent(_ event: KanbanEvent, row: KanbanActivityFormatter.Row, opensFullText: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle()
                .fill(Color.conduitAccent.opacity(0.55))
                .frame(width: 6, height: 6)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.label)
                    .scaledFont(.caption.weight(.medium))
                if let extra = row.detail, !extra.isEmpty {
                    Text(extra)
                        .scaledFont(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            Text(relativeDate(event.createdAt))
                .scaledFont(.caption2)
                .foregroundStyle(.conduitTertiary)
            if opensFullText { fullTextChevron }
        }
        .multilineTextAlignment(.leading)
    }

    /// Says a row opens its whole text when tapped.
    private var fullTextChevron: some View {
        Image(systemName: "chevron.right")
            .scaledFont(.caption2.weight(.semibold))
            .foregroundStyle(.conduitTertiary)
            .accessibilityHidden(true)
    }

    /// How many lines of a run summary, comment or the result a row shows;
    /// the rest is a tap away.
    private static let previewLineLimit = 4

    /// Activity events listed before "Show earlier events".
    private static let newestEventCount = 60

    // MARK: - Result

    /// The task's result, what its worker handed back when it completed:
    /// four lines as plain words, whole from the chevron.
    @ViewBuilder
    private func resultSection(_ task: KanbanTask) -> some View {
        if let result = task.result?.trimmingCharacters(in: .whitespacesAndNewlines), !result.isEmpty {
            let preview = KanbanFullTextFormatter.plainPreview(result)
            let opens = KanbanFullTextFormatter.resultOpensFullText(
                result,
                preview: preview,
                lineWidth: KanbanFullTextFormatter.lineWidth(for: .footnote, at: dynamicTypeSize)
            )
            ConduitSettingsSection(title: AppLocalization.string("Result", table: .tasks), symbol: "flag.checkered", tint: .green) {
                if opens {
                    Button {
                        fullText = KanbanFullText(
                            title: AppLocalization.string("Result", table: .tasks),
                            subtitle: task.completedAt.map { relativeDate($0) },
                            body: result
                        )
                    } label: {
                        resultRow(preview, opensFullText: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Shows the full text")
                } else {
                    resultRow(preview, opensFullText: false)
                }
            }
        }
    }

    private func resultRow(_ preview: String, opensFullText: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(preview)
                .scaledFont(.footnote)
                .lineLimit(Self.previewLineLimit)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            if opensFullText { fullTextChevron }
        }
        .contentShape(Rectangle())
    }

    // MARK: - Attachments

    @ViewBuilder
    private var attachmentsSection: some View {
        if let attachments = detail?.attachments, !attachments.isEmpty {
            ConduitSettingsSection(title: AppLocalization.string("Attachments (\(attachments.count))", table: .tasks), symbol: "paperclip", tint: .conduitAccent) {
                ForEach(attachments) { attachment in
                    Button {
                        guard attachmentDownload == nil else { return }
                        let token = UUID()
                        attachmentDownloadToken = token
                        attachmentDownload = Task { await openAttachment(attachment, token: token) }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "doc.text")
                                .foregroundStyle(.conduitAccent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(attachment.filename)
                                    .scaledFont(.footnote.weight(.medium))
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                Text(attachmentCaption(attachment))
                                    .scaledFont(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            if openingAttachmentID == attachment.id {
                                ProgressView()
                            } else {
                                fullTextChevron
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(openingAttachmentID != nil)
                    .accessibilityHint("Opens full screen with save and share")
                }
                if let attachmentError {
                    Text(attachmentError)
                        .scaledFont(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
    }

    private func attachmentCaption(_ attachment: KanbanAttachment) -> String {
        var parts: [String] = []
        if let size = attachment.size {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
        }
        if let by = attachment.uploadedBy, !by.isEmpty { parts.append(by) }
        if attachment.createdAt != nil { parts.append(relativeDate(attachment.createdAt)) }
        return parts.joined(separator: " · ")
    }

    /// Downloads the attachment and opens it in Quick Look (Markdown and
    /// text read there whole, selectable, with Save and Share); a type Quick
    /// Look must not render goes to the share sheet. A download the screen
    /// moved on from (another task, or closed) is dropped with its file,
    /// never shown over what's there now.
    private func openAttachment(_ attachment: KanbanAttachment, token: UUID) async {
        // Cancelled before it began (the screen moved on): touch nothing,
        // or the spinner would come back and hold every row disabled.
        guard !Task.isCancelled, attachmentDownloadToken == token else { return }
        openingAttachmentID = attachment.id
        attachmentError = nil
        let stillCurrent = { !Task.isCancelled && attachmentDownloadToken == token }
        defer {
            if attachmentDownloadToken == token {
                openingAttachmentID = nil
                attachmentDownload = nil
                attachmentDownloadToken = nil
            }
        }
        // A video or a sound plays as it arrives, never downloaded whole first; Share downloads it then.
        if let asset = await store.streamAttachment(attachment) {
            guard stillCurrent() else { return }
            let shown = MediaPreviewPresenter.shared.presentStream(asset, title: attachment.filename) { [store] in
                try await store.downloadAttachment(attachment)
            }
            if shown { return }
        }
        guard stillCurrent() else { return }
        do {
            let file = try await store.downloadAttachment(attachment)
            guard stillCurrent() else {
                MediaPreviewPresenter.removeDirectory(file.directory)
                return
            }
            if !MediaPreviewPresenter.shared.present(downloaded: file) {
                attachmentError = AppLocalization.string("Couldn't open this attachment.", table: .tasks)
            }
        } catch is CancellationError {
            return
        } catch {
            guard stillCurrent() else { return }
            attachmentError = UserFacingError.message(for: error)
        }
    }

    // MARK: - Runs

    @ViewBuilder
    private var runsSection: some View {
        if let runs = detail?.runs, !runs.isEmpty {
            let lineWidth = KanbanFullTextFormatter.lineWidth(for: .caption1, at: dynamicTypeSize)
            ConduitSettingsSection(title: AppLocalization.string("Runs (\(runs.count))", table: .tasks), symbol: "terminal", tint: .orange) {
                ForEach(runs) { run in
                    if KanbanFullTextFormatter.runHasMoreToRead(run, lineWidth: lineWidth) {
                        Button {
                            guard let text = KanbanFullTextFormatter.runText(run) else { return }
                            fullText = KanbanFullText(
                                title: KanbanRunPresentation.outcomeLabel(run),
                                subtitle: runSubtitle(run),
                                body: text,
                                rendersMarkdown: KanbanFullTextFormatter.runTextIsMarkdown(run)
                            )
                        } label: {
                            runRow(run, opensFullText: true)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Shows the full text")
                    } else {
                        runRow(run, opensFullText: false)
                    }
                }
            }
        }
    }

    private func runSubtitle(_ run: KanbanRun) -> String {
        var parts: [String] = []
        if let profile = run.profile, !profile.isEmpty { parts.append(profile) }
        if let stepKey = run.stepKey, !stepKey.isEmpty { parts.append(stepKey) }
        if let duration = KanbanRunPresentation.durationText(start: run.startedAt, end: run.endedAt) { parts.append(duration) }
        if let at = run.endedAt ?? run.startedAt { parts.append(relativeDate(at)) }
        return parts.joined(separator: " · ")
    }

    private func runRow(_ run: KanbanRun, opensFullText: Bool) -> some View {
        let failed = KanbanRunPresentation.isFailed(run)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: failed ? "xmark.octagon.fill" : (run.outcome == "completed" || run.status == "completed" ? "checkmark.circle.fill" : "circle.dotted"))
                    .foregroundStyle(failed ? Color.red : (run.outcome == "completed" || run.status == "completed" ? Color.green : Color.secondary))
                Text(KanbanRunPresentation.outcomeLabel(run))
                    .scaledFont(.caption.weight(.semibold))
                    .foregroundStyle(failed ? Color.red : Color.primary)
                if let stepKey = run.stepKey, !stepKey.isEmpty {
                    Text(stepKey)
                        .scaledFont(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if let duration = KanbanRunPresentation.durationText(start: run.startedAt, end: run.endedAt) {
                    Text(duration)
                        .scaledFont(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if opensFullText { fullTextChevron }
            }
            HStack(spacing: 8) {
                if let profile = run.profile, !profile.isEmpty {
                    Label(profile, systemImage: "person")
                        .lineLimit(1)
                }
                if let pid = run.workerPID {
                    Text("pid \(String(pid))")
                        .monospacedDigit()
                }
                Spacer(minLength: 0)
                Text(relativeDate(run.endedAt ?? run.startedAt))
                    .foregroundStyle(.conduitTertiary)
            }
            .scaledFont(.caption2)
            .foregroundStyle(.secondary)
            if let error = run.error, !error.isEmpty {
                Text(error)
                    .scaledFont(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(Self.previewLineLimit)
                    .multilineTextAlignment(.leading)
            } else if let summary = run.summary, !summary.isEmpty {
                Text(KanbanFullTextFormatter.plainPreview(summary))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(Self.previewLineLimit)
                    .multilineTextAlignment(.leading)
            }
        }
        .padding(.vertical, 3)
    }

    // MARK: - Worker log

    private var workerLogLink: some View {
        NavigationLink {
            KanbanWorkerLogScreen(taskID: displayedTaskID)
                .environment(store)
        } label: {
            HStack {
                Label("Worker Log", systemImage: "doc.text.magnifyingglass")
                Spacer()
                Image(systemName: "chevron.right")
                    .scaledFont(.caption.weight(.semibold))
                    .foregroundStyle(.conduitTertiary)
            }
        }
        .buttonStyle(.plain)
        .padding(16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    // MARK: - Data

    private func loadDetail(force: Bool = false) async {
        // A poll never runs underneath an active save/comment write.
        guard force || (!isSaving && !isAddingComment && !isRequeuing && !isUnblocking), !isLoadingDetail else { return }
        // Freeze THIS fetch's identity up front. If the operator taps a
        // dependency mid-flight, every completion below is discarded: no
        // data, no error text, no baseline churn may cross identities.
        let expectedID = displayedTaskID
        // The board it's read from too: a task id can name another task on
        // another board, so an answer from a board no longer loaded is
        // dropped like a stale identity's.
        let expectedBoard = store.openTaskBoardSlug
        let isCurrent = {
            KanbanDetailLoadPolicy.answerApplies(
                startedTaskID: expectedID,
                startedBoard: expectedBoard,
                displayedTaskID: displayedTaskID,
                loadedBoard: store.openTaskBoardSlug
            )
        }
        isLoadingDetail = true
        // A STALE completion must not clear the replacement load's spinner:
        // only the current identity may release the flag.
        defer {
            if displayedTaskID == expectedID { isLoadingDetail = false }
        }
        do {
            let loaded: KanbanTaskDetail
            do {
                loaded = try await store.fetchTaskDetail(id: expectedID)
            } catch let error where KanbanDetailLoadPolicy.retriesFirstRead(after: error, hasDetail: detail != nil) {
                // Not read yet: a read lost in transit asks once more before
                // it fails, as the board's first load does (issue 2719).
                try await Task.sleep(for: KanbanStore.firstLoadRetryDelay)
                guard isCurrent() else { return }
                loaded = try await store.fetchTaskDetail(id: expectedID)
            }
            guard isCurrent() else { return }
            guard loaded.task.id == expectedID else {
                // Defensive double-check against a server-side id mismatch.
                // An EMPTY-id payload under a NON-empty displayed identity is
                // a server contract violation: the identity policy correctly
                // refuses to make it actionable, so surface it as THIS
                // identity's load failure (failure view + poll retry) rather
                // than letting the screen spin forever. The empty/empty
                // same-identity case flows through the equality branch above.
                if loaded.task.id.isEmpty, !expectedID.isEmpty {
                    errorMessage = KanbanServiceError.invalidResponse(AppLocalization.string("Task detail returned an invalid id.", table: .tasks)).localizedDescription
                }
                return
            }
            let server = loaded.task
            if hasUnsavedChanges {
                // Preserve the user's draft. Flag external edits to the same
                // fields so the conflict is visible without destroying input.
                let serverMoved = KanbanDetailDraftPolicy.serverMovedIndependently(
                    serverTitle: server.title,
                    serverBodyText: server.body ?? "",
                    serverStatus: server.status,
                    baselineTitle: baseline.title,
                    baselineBodyText: baseline.bodyText,
                    baselineStatus: baseline.status
                )
                if serverMoved && remoteChangeNotice == nil {
                    remoteChangeNotice = AppLocalization.string("This task changed on the server. Your unsaved edits are preserved.", table: .tasks)
                }
            } else {
                title = server.title
                taskBody = server.body ?? ""
                status = server.status
                baseline = ServerBaseline(title: server.title, bodyText: server.body ?? "", status: server.status)
                remoteChangeNotice = nil
            }
            // Recovery from a load-failure state: a successful load for the
            // displayed identity clears the load-failure error so content
            // renders clean. Conditioned on the identity having NO
            // actionable task: on the opening identity (actionable through
            // initialTask while detail is nil) a mutation error raised in
            // that window keeps its existing persistence semantics instead
            // of being wiped by this poll.
            if displayedTask == nil { errorMessage = nil }
            detail = loaded
            // Authoritative reconciliation: once the detail confirms the task
            // left triage, the completion marker clears and the normal status
            // gate owns the visibility. If it still reports triage, the
            // marker KEEPS the actions suppressed.
            if KanbanTriageCompletionPolicy.shouldClearAfterReconciliation(reconciledStatus: loaded.task.status) {
                completedTriageMutation = nil
            }
            refreshErrorMessage = nil
        } catch is CancellationError {
            // The poll loop was replaced (identity switch or dismissal); its
            // cancellation must never render as a user-facing failure.
            return
        } catch {
            guard isCurrent() else { return }
            if detail == nil {
                errorMessage = UserFacingError.message(for: error)
            } else {
                refreshErrorMessage = UserFacingError.message(for: error)
            }
        }
    }

    // MARK: - Mutations

    private func saveChanges() async {
        // Freeze the actionable task AND its identity before the first
        // suspension point: this save may only ever touch this task's UI.
        guard let startedTask = displayedTask else { return }
        let expectedID = displayedTaskID
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var patch = KanbanTaskPatch()
        // Diffs run against the last-synced baseline, not the live server
        // snapshot, so an external edit cannot silently drop a user field.
        if trimmedTitle != baseline.title { patch.title = trimmedTitle }
        if taskBody != baseline.bodyText { patch.body = taskBody }
        if status != baseline.status {
            guard KanbanStatusPresentation.canSelectManually(status) else {
                errorMessage = KanbanServiceError.invalidManualStatus(status).localizedDescription
                return
            }
            patch.status = status
        }
        guard !patch.isEmpty else {
            // Only whitespace around the title changed: nothing to send, so
            // drop the no-op draft instead of leaving the editor dirty (which
            // would keep every poll from adopting server changes).
            title = baseline.title
            return
        }
        isSaving = true
        errorMessage = nil
        // A stale completion must not clear a saving spinner that now belongs
        // to the displayed task's own operations.
        defer {
            if KanbanDetailMutationPolicy.completionIsActive(startedTaskID: expectedID, displayedTaskID: displayedTaskID) {
                isSaving = false
            }
        }
        do {
            let saved = try await store.updateTask(id: startedTask.id, patch: patch)
            let completion = KanbanDetailMutationPolicy.saveCompletion(
                startedTask: startedTask,
                response: saved,
                displayedTaskID: displayedTaskID
            )
            // After a dependency tap the completion is UI-inert: no draft,
            // baseline, error, or refresh for the task now displayed.
            guard completion.isActive, let savedServer = completion.serverTask else { return }
            title = savedServer.title
            taskBody = savedServer.body ?? taskBody
            status = savedServer.status
            baseline = ServerBaseline(title: savedServer.title, bodyText: savedServer.body ?? taskBody, status: savedServer.status)
            remoteChangeNotice = nil
            await loadDetail(force: true)
        } catch {
            guard KanbanDetailMutationPolicy.completionIsActive(startedTaskID: expectedID, displayedTaskID: displayedTaskID) else { return }
            errorMessage = UserFacingError.message(for: error)
        }
    }

    /// Committed immediately on change (desktop parity): PATCH with explicit
    /// clear flags computed against the CAPTURED server snapshot. The
    /// mutation identity (startedTask + expectedID) is frozen by the caller
    /// BEFORE the async Task is spawned; this method deliberately never
    /// re-reads displayedTask/displayedTaskID to choose its network target,
    /// so navigation between dismissal and execution cannot retarget the
    /// PATCH. Post-await identity guards keep the completion UI-inert on any
    /// other displayed identity.
    private func commitModelOverride(_ next: TaskModelOverride, startedTask: KanbanTask, expectedID: String) async {
        let patch = TaskModelOverride.patch(from: startedTask, to: next)
        guard !patch.isEmpty else { return }
        isSaving = true
        defer {
            if KanbanDetailMutationPolicy.completionIsActive(startedTaskID: expectedID, displayedTaskID: displayedTaskID) {
                isSaving = false
            }
        }
        do {
            _ = try await store.updateTask(id: startedTask.id, patch: patch)
            guard KanbanDetailMutationPolicy.completionIsActive(startedTaskID: expectedID, displayedTaskID: displayedTaskID) else { return }
            await loadDetail(force: true)
        } catch {
            guard KanbanDetailMutationPolicy.completionIsActive(startedTaskID: expectedID, displayedTaskID: displayedTaskID) else { return }
            errorMessage = UserFacingError.message(for: error)
        }
    }

    private func archiveTask() async {
        guard let startedTask = displayedTask, startedTask.status != "archived" else { return }
        let expectedID = displayedTaskID
        do {
            _ = try await store.updateTask(id: startedTask.id, patch: KanbanTaskPatch(status: "archived"))
            guard KanbanDetailMutationPolicy.completionIsActive(startedTaskID: expectedID, displayedTaskID: displayedTaskID) else { return }
            await loadDetail(force: true)
        } catch {
            guard KanbanDetailMutationPolicy.completionIsActive(startedTaskID: expectedID, displayedTaskID: displayedTaskID) else { return }
            errorMessage = UserFacingError.message(for: error)
        }
    }

    private func addComment() async {
        let text = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isAddingComment, !isRequeuing, !isUnblocking else { return }
        let expectedID = displayedTaskID
        isAddingComment = true
        errorMessage = nil
        defer {
            if KanbanDetailMutationPolicy.completionIsActive(startedTaskID: expectedID, displayedTaskID: displayedTaskID) {
                isAddingComment = false
            }
        }
        do {
            try await store.addComment(taskID: expectedID, body: text)
            guard KanbanDetailMutationPolicy.completionIsActive(startedTaskID: expectedID, displayedTaskID: displayedTaskID) else { return }
            comment = ""
            await loadDetail(force: true)
        } catch {
            guard KanbanDetailMutationPolicy.completionIsActive(startedTaskID: expectedID, displayedTaskID: displayedTaskID) else { return }
            errorMessage = UserFacingError.message(for: error)
        }
    }

    /// Refuses a step whose board is no longer the one loaded, saying
    /// whether the board changed or is still loading.
    private func requireBoard(_ startedBoard: KanbanBoardContextStamp?) throws {
        if let refusal = KanbanDetailMutationPolicy.stepRefusal(started: startedBoard, current: store.loadedContextStamp) {
            throw refusal
        }
    }

    /// A note posted whose second step was refused: the partial success shows
    /// on the board too when the sheet may no longer say it.
    private func reportPartialSuccessOnBoardIfNeeded(_ outcome: KanbanNoteAndRequeueFlow.Outcome, _ message: String?, startedBoard: KanbanBoardContextStamp?, startedTaskID: String) {
        guard let message,
              KanbanDetailMutationPolicy.reportsOnBoard(
                outcome: outcome,
                started: startedBoard,
                current: store.loadedContextStamp,
                sheetShowsStartedTask: store.presentedTaskSheet == sheetPresentation
                    && KanbanDetailMutationPolicy.completionIsActive(startedTaskID: startedTaskID, displayedTaskID: displayedTaskID)
              ) else { return }
        store.showMutationError(KanbanServiceError.invalidResponse(message))
    }

    /// Note & requeue: two supported mutations composed exactly like the
    /// desktop drawer (comment first, then reclaim) — but with OBSERVABLE
    /// partial success: the draft is consumed the moment the note reaches the
    /// server, and a reclaim failure afterwards is reported as partial
    /// success without ever reposting the note.
    private func noteAndRequeue(startedBoard: KanbanBoardContextStamp?) async {
        let text = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isRequeuing, !isAddingComment, !isUnblocking else { return }
        let expectedID = displayedTaskID
        // Both steps land only on `startedBoard`, the board shown at the
        // tap: a change before the note posts nothing, and one between the
        // steps leaves the note posted and the step undone (partial success).
        isRequeuing = true
        errorMessage = nil
        defer {
            if KanbanDetailMutationPolicy.completionIsActive(startedTaskID: expectedID, displayedTaskID: displayedTaskID) {
                isRequeuing = false
            }
        }
        let outcome = await KanbanNoteAndRequeueFlow.perform(
            text: text,
            postComment: { body in
                try requireBoard(startedBoard)
                try await store.addComment(taskID: expectedID, body: body)
            },
            reclaim: {
                try requireBoard(startedBoard)
                try await store.reclaimTask(taskID: expectedID)
            },
            onCommentPosted: {
                // Consume the draft immediately: the note already exists on
                // the server, so a retry after a reclaim failure must never
                // post it a second time.
                if KanbanDetailMutationPolicy.completionIsActive(startedTaskID: expectedID, displayedTaskID: displayedTaskID) {
                    comment = ""
                }
            }
        )
        let message = KanbanNoteAndRequeueFlow.message(for: outcome)
        reportPartialSuccessOnBoardIfNeeded(outcome, message, startedBoard: startedBoard, startedTaskID: expectedID)
        guard KanbanDetailMutationPolicy.completionIsActive(startedTaskID: expectedID, displayedTaskID: displayedTaskID) else { return }
        if let message {
            errorMessage = message
            return
        }
        await loadDetail(force: true)
    }

    /// Reply & unblock: the same comment-then-transition composition as Note
    /// & requeue, with the transition being a PATCH to Ready (upstream
    /// `unblock_task`). The draft is consumed once the reply posts, so a
    /// failed unblock never reposts it.
    private func replyAndUnblock(startedBoard: KanbanBoardContextStamp?) async {
        let text = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isUnblocking, !isAddingComment, !isRequeuing else { return }
        let expectedID = displayedTaskID
        // Both steps land only on `startedBoard`, the board shown at the
        // tap: a change before the note posts nothing, and one between the
        // steps leaves the note posted and the step undone (partial success).
        isUnblocking = true
        errorMessage = nil
        defer {
            if KanbanDetailMutationPolicy.completionIsActive(startedTaskID: expectedID, displayedTaskID: displayedTaskID) {
                isUnblocking = false
            }
        }
        let outcome = await KanbanNoteAndRequeueFlow.perform(
            text: text,
            postComment: { body in
                try requireBoard(startedBoard)
                try await store.addComment(taskID: expectedID, body: body)
            },
            reclaim: {
                try requireBoard(startedBoard)
                _ = try await store.updateTask(id: expectedID, patch: KanbanTaskPatch(status: "ready"))
            },
            onCommentPosted: {
                if KanbanDetailMutationPolicy.completionIsActive(startedTaskID: expectedID, displayedTaskID: displayedTaskID) {
                    comment = ""
                }
            }
        )
        let message = KanbanNoteAndRequeueFlow.message(for: outcome, transition: .unblock)
        reportPartialSuccessOnBoardIfNeeded(outcome, message, startedBoard: startedBoard, startedTaskID: expectedID)
        guard KanbanDetailMutationPolicy.completionIsActive(startedTaskID: expectedID, displayedTaskID: displayedTaskID) else { return }
        errorMessage = message
        // Refresh even on partial success so the posted reply shows up.
        await loadDetail(force: true)
    }

    private func reclaimTask(reason: String?) async {
        let expectedID = displayedTaskID
        do {
            try await store.reclaimTask(taskID: expectedID, reason: reason)
            guard KanbanDetailMutationPolicy.completionIsActive(startedTaskID: expectedID, displayedTaskID: displayedTaskID) else { return }
            await loadDetail(force: true)
        } catch {
            guard KanbanDetailMutationPolicy.completionIsActive(startedTaskID: expectedID, displayedTaskID: displayedTaskID) else { return }
            errorMessage = UserFacingError.message(for: error)
        }
    }

    /// Specify (V3A): POST /tasks/{id}/specify for an eligible triage task.
    /// On success the store supersedes stale board polling with an
    /// authoritative reload and this screen re-syncs the detail from the
    /// server. A semantic {ok:false} refusal surfaces the backend reason
    /// and leaves the task entirely intact.
    private func specifyTask(pending: PendingTriageAction) async {
        // The mutation identity is the STAGED value, never a re-read of the
        // mutable display state: an action started for A must finish as A
        // (or fail closed), even after the user navigates to B.
        let expectedID = pending.taskID
        let expectedContext = pending.context
        defer {
            if KanbanDetailMutationPolicy.completionIsActive(startedTaskID: expectedID, displayedTaskID: displayedTaskID) {
                isSpecifying = false
            }
        }
        do {
            _ = try await store.specifyTask(id: expectedID, expectedContext: expectedContext)
            guard KanbanDetailMutationPolicy.completionIsActive(startedTaskID: expectedID, displayedTaskID: displayedTaskID) else { return }
            // Record the committed mutation BEFORE the refresh attempt: even
            // if the detail fetch fails and the cached task still says
            // triage, the actions must stay suppressed (merge pass).
            completedTriageMutation = CompletedTriageMutation(taskID: expectedID, context: expectedContext)
            actionNotice = KanbanTriageActionsPolicy.successNoticeWithRefreshFailure(
                base: AppLocalization.string("Task specified", table: .tasks),
                storeRefreshError: store.errorMessage
            )
            await loadDetail(force: true)
        } catch {
            guard KanbanDetailMutationPolicy.completionIsActive(startedTaskID: expectedID, displayedTaskID: displayedTaskID) else { return }
            errorMessage = UserFacingError.message(for: error)
        }
    }

    /// Decompose (V3A): confirmation-gated fan-out. Success reconciles from
    /// authoritative REST state (the store's superseding board reload plus
    /// this detail reload); the child-ids response is never synthesized
    /// into cards. A refresh failure AFTER a successful mutation is
    /// reported as partial success — the action succeeded, only the
    /// refresh failed (the passive poll recovers it).
    private func decomposeTask(pending: PendingTriageAction) async {
        // The staged confirmation value is the only valid identity: the
        // store revalidates its stamp before issuing anything, and this
        // completion stays UI-inert unless the displayed task is still the
        // staged one.
        let expectedID = pending.taskID
        let expectedContext = pending.context
        defer {
            if KanbanDetailMutationPolicy.completionIsActive(startedTaskID: expectedID, displayedTaskID: displayedTaskID) {
                isDecomposing = false
            }
        }
        do {
            let response = try await store.decomposeTask(id: expectedID, expectedContext: expectedContext)
            guard KanbanDetailMutationPolicy.completionIsActive(startedTaskID: expectedID, displayedTaskID: displayedTaskID) else { return }
            // Record the committed mutation BEFORE the refresh attempt (see
            // specifyTask - suppression must survive a failed refresh).
            completedTriageMutation = CompletedTriageMutation(taskID: expectedID, context: expectedContext)
            let base = KanbanTriageActionsPolicy.successNotice(fanout: response.fanout, childCount: response.childIDs.count) ?? AppLocalization.string("Decompose succeeded", table: .tasks)
            // PARTIAL SUCCESS distinction: the mutation landed, so any
            // failure the store recorded now is a REFRESH failure. Never
            // blame the decompose itself.
            actionNotice = KanbanTriageActionsPolicy.successNoticeWithRefreshFailure(
                base: base,
                storeRefreshError: store.errorMessage
            )
            await loadDetail(force: true)
        } catch {
            guard KanbanDetailMutationPolicy.completionIsActive(startedTaskID: expectedID, displayedTaskID: displayedTaskID) else { return }
            errorMessage = UserFacingError.message(for: error)
        }
    }

    private func deleteTask() async {
        guard let startedTask = displayedTask else { return }
        let expectedID = displayedTaskID
        do {
            try await store.deleteTask(id: startedTask.id)
            // A delete started for another identity must NEVER dismiss the
            // screen while it displays this task.
            guard KanbanDetailMutationPolicy.completionIsActive(startedTaskID: expectedID, displayedTaskID: displayedTaskID) else { return }
            dismiss()
        } catch {
            guard KanbanDetailMutationPolicy.completionIsActive(startedTaskID: expectedID, displayedTaskID: displayedTaskID) else { return }
            errorMessage = UserFacingError.message(for: error)
        }
    }

    // MARK: - Replacement identity states

    /// The displayed identity's detail is loading: nothing task-specific may
    /// render or act — in particular, the task the screen opened with must
    /// not leak through as this screen's content.
    private var replacementLoadingView: some View {
        VStack(spacing: 10) {
            ProgressView()
            Text("Loading task…")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }

    /// The displayed identity's detail failed to load: the failure belongs to
    /// THIS identity and the screen stays on it (the poll loop keeps
    /// retrying); the previous task is never resurrected as content.
    private func loadFailureView(_ message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .scaledFont(.title2)
                .foregroundStyle(.orange)
            Text("Couldn't load this task")
                .scaledFont(.subheadline.weight(.semibold))
            Text(message)
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            // The poll reads again on its own; this doesn't wait for it
            // (issue 2719).
            Button("Try Again") {
                Task { await loadDetail(force: true) }
            }
            .buttonStyle(.bordered)
            .disabled(isLoadingDetail)
            .accessibilityIdentifier("kanban.detail.retry")
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }

    private func relativeDate(_ epoch: Int?) -> String {
        guard let epoch else { return "" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: Date(timeIntervalSince1970: Double(epoch)), relativeTo: Date())
    }
}

// MARK: - Detail identity & mutation ownership policies

/// Identity resolution for the task detail screen (Kanban V2 correctness).
///
/// A task detail screen may only display or mutate data belonging to its
/// current displayed identity. The opening task is a legal actionable task
/// ONLY while the displayed identity is still that task: once a dependency
/// tap swaps the identity, a loading or failed replacement load must NEVER
/// fall back to the previous task's data.
enum KanbanDetailIdentityPolicy {
    /// The actionable task for `displayedID`, or nil while that identity is
    /// not loaded. STRICT invariant: result.id == displayedID whenever
    /// non-nil. A detail task whose id does not equal the displayed id —
    /// including a server task with an EMPTY id under a non-empty displayed
    /// id — is never actionable: the mutation policies gate on
    /// startedTask.id == displayedTaskID, so honoring such a task would aim
    /// PATCH/DELETE at an empty task id and make its own saves silently
    /// inert. The mismatched case renders the loading/failed state and the
    /// poll keeps retrying the displayed identity.
    static func actionableTask(displayedID: String, detailTask: KanbanTask?, initialTask: KanbanTask) -> KanbanTask? {
        if let detailTask, detailTask.id == displayedID {
            return detailTask
        }
        // The opening task may act ONLY for its own identity: after a
        // dependency tap to another id there is deliberately NO fallback.
        return displayedID == initialTask.id ? initialTask : nil
    }
}

/// What the detail's reads do with an answer or a failure (issue 2719).
enum KanbanDetailLoadPolicy {
    /// A first read lost in transit asks once more before the failure
    /// shows; a task already shown rides the poll's own pace, and Hermes'
    /// own refusals aren't asked again.
    static func retriesFirstRead(after error: Error, hasDetail: Bool) -> Bool {
        !hasDetail && DashboardTicketBridgeError.isTransient(error)
    }

    /// An answer applies only to the task and the board it was read for: a
    /// task id can name another task on another board.
    static func answerApplies(startedTaskID: String, startedBoard: String?, displayedTaskID: String, loadedBoard: String?) -> Bool {
        startedTaskID == displayedTaskID && startedBoard == loadedBoard
    }

    /// An open task's sheet stays only while its board is the one loaded
    /// (`KanbanStore.openTaskBoardSlug`): its edits carry no board.
    static func sheetStaysOpen(openedOnBoard: String?, nowOnBoard: String) -> Bool {
        openedOnBoard == nowOnBoard
    }
}

/// Async-ownership rules for task-detail mutations (Kanban V2 correctness).
///
/// Every task-specific async operation captures its identity before its
/// first suspension point. After every await, the completion may touch
/// detail UI state ONLY while the identity it started for is still the
/// displayed one — otherwise it is UI-inert: the server write may still
/// finish, but it must not overwrite the displayed task's draft/baseline,
/// surface the old task's error, dismiss the screen, or trigger a refresh
/// for the displayed task.
enum KanbanDetailMutationPolicy {
    /// A step of a two-step action (Note & requeue, Reply & unblock) runs
    /// only on the board and server it started on; with none loaded when it
    /// started, it never runs.
    static func stepTargetsStartedBoard(started: KanbanBoardContextStamp?, current: KanbanBoardContextStamp?) -> Bool {
        started != nil && started == current
    }

    /// Why a step of a two-step action may not run, or nil when it may: the
    /// board it started on was replaced or reloaded (`boardChanged`), or
    /// no board was loaded at the tap or is loaded now
    /// (`boardNavigationInProgress`).
    static func stepRefusal(started: KanbanBoardContextStamp?, current: KanbanBoardContextStamp?) -> KanbanServiceError? {
        if stepTargetsStartedBoard(started: started, current: current) { return nil }
        return started != nil && current != nil ? .boardChanged : .boardNavigationInProgress
    }

    /// A two-step action's partial success (the note posted, the second
    /// step undone) shows on the board once the sheet no longer shows the
    /// task (it closed, or moved on to another task), or the board or server
    /// changed since the tap. A board change may not have closed the sheet
    /// yet, so a sheet still open says it as well; a rare duplicate beats a
    /// lost notice. Otherwise the sheet alone says it. A sheet mid-swipe
    /// still counts as on screen until it's gone, so a step failing in that
    /// moment is said only on the leaving sheet (issue 2746, left as is: a
    /// fraction of a second, on an unchanged board).
    static func reportsOnBoard(outcome: KanbanNoteAndRequeueFlow.Outcome, started: KanbanBoardContextStamp?, current: KanbanBoardContextStamp?, sheetShowsStartedTask: Bool) -> Bool {
        guard outcome.commentPosted, !outcome.requeued else { return false }
        return !sheetShowsStartedTask || !stepTargetsStartedBoard(started: started, current: current)
    }

    static func completionIsActive(startedTaskID: String, displayedTaskID: String) -> Bool {
        startedTaskID == displayedTaskID
    }

    struct SaveCompletion: Equatable {
        /// False → the whole completion is inert: no draft, baseline, error,
        /// or refresh changes are permitted.
        let isActive: Bool
        /// The task whose values seed the draft/baseline when active — ALWAYS
        /// the task that started the save (or its server response), never
        /// whatever task is displayed when the response lands.
        let serverTask: KanbanTask?
    }

    static func saveCompletion(startedTask: KanbanTask, response: KanbanTask?, displayedTaskID: String) -> SaveCompletion {
        guard completionIsActive(startedTaskID: startedTask.id, displayedTaskID: displayedTaskID) else {
            return SaveCompletion(isActive: false, serverTask: nil)
        }
        // A response that does not echo the STARTED task's id is a server
        // contract violation: never let it seed the started task's baseline.
        // An empty-id response is honored only for the empty/empty identity
        // case, mirroring the load path's acceptance rule; the forced reload
        // afterwards re-syncs from the authoritative task.
        let trusted = response.flatMap { $0.id == startedTask.id || ($0.id.isEmpty && startedTask.id.isEmpty) ? $0 : nil } ?? startedTask
        return SaveCompletion(isActive: true, serverTask: trusted)
    }
}

/// Model-row display rules (Kanban V2 correctness).
///
/// The NON-EDITING row derives from the current loaded SERVER task, so an
/// existing override is visible immediately (without opening the editor) and
/// a poll that changes the override updates the row. `modelOverrideDraft` is
/// the ACTIVE EDITOR draft only: it exists solely while the sheet is open
/// and is never a display source (polling can never clobber it).
enum KanbanModelOverrideDisplayPolicy {
    /// The server override to show (and to seed the editor with) for the
    /// displayed task; inherit/empty while none or not yet loaded.
    static func override(for displayedTask: KanbanTask?) -> TaskModelOverride {
        displayedTask.map { TaskModelOverride(task: $0) } ?? TaskModelOverride()
    }

    /// The visible Model-row label.
    static func label(for displayedTask: KanbanTask?, inheritCopy: String) -> String {
        override(for: displayedTask).label(inheritCopy: inheritCopy)
    }
}

/// One model-override editor sheet session: the task identity the sheet was
/// opened for, and the SERVER override value frozen at open time.
struct KanbanModelOverrideSession: Equatable {
    let taskID: String
    let baseline: TaskModelOverride
}

/// Dismissal rules for the model override editor (Kanban V2 correctness).
///
/// Keeps two comparisons conceptually separate:
/// - draft vs sheet-open baseline  -> did the user edit anything?
/// - draft vs current server value -> what wire mutation is required?
///
/// A no-edit dismissal can never overwrite a server value that changed while
/// the sheet was open (the draft matches the baseline, whatever the server
/// now holds), and a session belonging to one task identity never commits
/// against another.
enum KanbanModelOverrideSessionPolicy {
    enum DismissalOutcome: Equatable {
        /// Nothing may be written: no user edit, no session, a foreign
        /// identity, or a session already invalidated by navigation.
        case noWrite
        /// The user edited after opening; commit this value. The wire
        /// mutation is computed against the CURRENT server snapshot at
        /// commit time (correct clear/set semantics).
        case commit(TaskModelOverride)
    }

    static func dismissalOutcome(
        session: KanbanModelOverrideSession?,
        draft: TaskModelOverride,
        displayedTaskID: String
    ) -> DismissalOutcome {
        guard let session else { return .noWrite }
        // A sheet session belongs to exactly one task identity: a session
        // opened for A must never commit against B.
        guard session.taskID == displayedTaskID else { return .noWrite }
        // USER-EDIT test: against the sheet-open baseline, NOT the live
        // server value (which polling may have moved under the sheet).
        guard draft != session.baseline else { return .noWrite }
        return .commit(draft)
    }

    /// The frozen mutation identity for a committed model edit: the edited
    /// value, the DISPLAYED SERVER TASK captured at dismissal (which both
    /// authorizes the write and defines the network target), and its
    /// identity. Computed synchronously at dismissal — BEFORE the async
    /// commit Task is spawned — so the commit can never re-read a different
    /// displayed task to choose what it PATCHes.
    struct CommitTarget: Equatable {
        let value: TaskModelOverride
        let startedTask: KanbanTask
        let expectedID: String
    }

    /// Resolves the commit target at dismissal time. Requires: a session for
    /// the current identity, a REAL user edit (vs the sheet-open baseline),
    /// an actionable displayed task whose id matches the displayed identity,
    /// and an edited value that still differs from the current server
    /// override (no duplicate write). Anything else — including a nil
    /// session (never opened, or reset by navigation), which yields nil
    /// through dismissalOutcome's .noWrite — writes nothing.
    static func commitTarget(
        session: KanbanModelOverrideSession?,
        draft: TaskModelOverride,
        displayedTask: KanbanTask?,
        displayedTaskID: String
    ) -> CommitTarget? {
        guard case .commit(let next) = dismissalOutcome(
            session: session,
            draft: draft,
            displayedTaskID: displayedTaskID
        ) else { return nil }
        guard let serverTask = displayedTask,
              serverTask.id == displayedTaskID,
              next != TaskModelOverride(task: serverTask) else { return nil }
        return CommitTarget(value: next, startedTask: serverTask, expectedID: displayedTaskID)
    }
}

/// Note & requeue as an explicit two-step operation with OBSERVABLE partial
/// success (Kanban V2 correctness): the comment draft is consumed the moment
/// the note reaches the server, and a later reclaim failure is reported as
/// partial success — a retry can never repost the note.
enum KanbanNoteAndRequeueFlow {
    struct Outcome: Equatable {
        /// The note reached the server — the input MUST be consumed now,
        /// whatever happens to the reclaim step.
        let commentPosted: Bool
        /// Full success: note posted AND task requeued.
        let requeued: Bool
        /// Underlying failure detail when the flow did not fully succeed.
        let failureDetail: String?
    }

    static func perform(
        text: String,
        postComment: @MainActor (String) async throws -> Void,
        reclaim: @MainActor () async throws -> Void,
        onCommentPosted: @MainActor () -> Void
    ) async -> Outcome {
        do {
            try await postComment(text)
        } catch {
            return Outcome(commentPosted: false, requeued: false, failureDetail: UserFacingError.message(for: error))
        }
        // The note now exists on the server: consume the draft BEFORE the
        // reclaim attempt so a reclaim failure can never double-post it.
        await onCommentPosted()
        do {
            try await reclaim()
        } catch {
            return Outcome(commentPosted: true, requeued: false, failureDetail: UserFacingError.message(for: error))
        }
        return Outcome(commentPosted: true, requeued: true, failureDetail: nil)
    }

    /// The step that follows the note: a reclaim of a running task, or the
    /// unblock of a blocked one (Reply & unblock).
    enum Transition {
        case requeue
        case unblock
    }

    /// User-facing wording. A posted note + failed transition is PARTIAL
    /// success and must be described as such — the note is already on the
    /// server.
    static func message(for outcome: Outcome, transition: Transition = .requeue) -> String? {
        switch (outcome.commentPosted, outcome.requeued, outcome.failureDetail) {
        case (false, _, let detail?):
            return detail
        case (true, false, let detail?):
            switch transition {
            case .requeue:
                return AppLocalization.string("The note was posted, but the task could not be requeued. (\(detail))", table: .tasks)
            case .unblock:
                return AppLocalization.string("The reply was posted, but the task could not be unblocked. (\(detail))", table: .tasks)
            }
        default:
            return nil
        }
    }
}

// MARK: - Reassign sheet

/// Dedicated reassignment surface backed by POST /tasks/{id}/reassign with
/// reclaim_first=true (upstream drawer behavior): switching profiles releases
/// a running worker claim first and resets the failure streak.
struct KanbanReassignSheet: View {
    @Environment(KanbanStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let taskID: String
    let currentAssignee: String?
    var onReassigned: () -> Void = {}

    @State private var pendingProfile: String?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            SettingsDetailContainer {
                ConduitSettingsSection(title: AppLocalization.string("Profiles"), symbol: "person.2", tint: .conduitAccent) {
                    ForEach(store.profiles) { profile in
                        Button {
                            Task { await reassign(to: profile.name) }
                        } label: {
                            HStack {
                                Text(profile.name)
                                    .foregroundStyle(.primary)
                                Spacer()
                                if profile.name == currentAssignee {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(.conduitAccent)
                                }
                                if pendingProfile == profile.name {
                                    ProgressView()
                                }
                            }
                            .frame(minHeight: 36)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(pendingProfile != nil)
                    }
                }
                if (currentAssignee ?? "").isEmpty == false {
                    SettingsCard {
                        Button {
                            Task { await reassign(to: nil) }
                        } label: {
                            HStack {
                                Text("Unassign (parked — won't run)")
                                    .foregroundStyle(.red)
                                Spacer()
                                if pendingProfile == "__unassign__" { ProgressView() }
                            }
                            .frame(minHeight: 36)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(pendingProfile != nil)
                    }
                }
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(.red).scaledFont(.footnote)
                }
            }
            .navigationTitle("Reassign")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .interactiveDismissDisabled(pendingProfile != nil)
    }

    private func reassign(to profile: String?) async {
        pendingProfile = profile ?? "__unassign__"
        errorMessage = nil
        defer { pendingProfile = nil }
        do {
            // The dedicated reassignment endpoint (reclaim-first, upstream).
            try await store.reassignTask(taskID: taskID, profile: profile, reclaimFirst: true)
            onReassigned()
            dismiss()
        } catch {
            errorMessage = UserFacingError.message(for: error)
        }
    }
}
