import SwiftUI
import UIKit

// MARK: - Short task ID

/// Upstream `shortId` (apps/desktop/src/plugins/kanban/ui.tsx): strips the `t_`
/// prefix and keeps six characters so cards/chips stay compact.
enum KanbanShortID {
    static func of(_ id: String?) -> String {
        let value = id ?? ""
        let stripped = value.hasPrefix("t_") ? String(value.dropFirst(2)) : value
        return String(stripped.prefix(6))
    }
}

// MARK: - Clipboard

/// Single seam for Kanban copy actions so every use gets the same pasteboard
/// handling plus a VoiceOver announcement, instead of scattering raw
/// `UIPasteboard.general` calls through views.
@MainActor
enum KanbanClipboard {
    static func copy(_ text: String, announcement: String) {
        guard !text.isEmpty else { return }
        UIPasteboard.general.string = text
        UIAccessibility.post(notification: .announcement, argument: announcement)
    }
}

// MARK: - Lane resolution policy

/// One canonical answer to "which lane does the UI consider active?".
///
/// The iPhone board shows a chip selector over a vertical card list; before the
/// user taps a chip nothing is stored in `selectedLane`, yet a lane IS visibly
/// resolved for display. Every consumer (visible column, New Task initial
/// status, lane-level UI state) must ask THIS policy instead of reading the
/// raw selection, or the global + button would silently fall back to Todo
/// while Triage is on screen.
enum KanbanLanePolicy {
    /// The lane the board actually presents: an explicit selection that still
    /// exists on the snapshot, else the first unlocked lane, else the first
    /// lane at all (a fully locked snapshot still deserves a visible lane).
    static func effectiveSelectedLane(selected: String?, columns: [KanbanColumn]) -> String? {
        guard !columns.isEmpty else { return nil }
        if let selected, !selected.isEmpty, columns.contains(where: { $0.name == selected }) {
            return selected
        }
        return columns.first(where: { !KanbanStatusPresentation.isLockedDestination($0.name) })?.name
            ?? columns.first?.name
    }

    /// The lane a new task starts from. The V2 sideways board shows the
    /// column it is scrolled to (or its leading one), and never sets the chip
    /// selection, so it asks the scroll position; the chip board asks the
    /// effective selection. No columns: the chip answer, which is nil.
    static func newTaskLane(columnsLayout: Bool, scrolledColumn: String?, selected: String?, columns: [KanbanColumn]) -> String? {
        if columnsLayout, let visible = KanbanColumnBoardPolicy.currentColumn(scrolledTo: scrolledColumn, in: columns) {
            return visible
        }
        return effectiveSelectedLane(selected: selected, columns: columns)
    }

    /// Creation target derived from the effective visible lane. Locked lanes
    /// are never valid creation targets (upstream gives them no add button);
    /// they collapse to the backend's default unlocked landing lane.
    static func newTaskInitialStatus(effectiveLane: String?) -> String {
        guard let effectiveLane, KanbanStatusPresentation.canCreateTask(in: effectiveLane) else {
            return "todo"
        }
        return effectiveLane
    }
}

// MARK: - Model / provider / reasoning override

/// A detached per-task worker override. `nil` means "inherit the assigned
/// profile's own setting" — exactly upstream's empty-string sentinel in
/// apps/desktop/src/plugins/kanban/model-override.tsx, without mutating any
/// live chat/session model state.
struct TaskModelOverride: Equatable {
    var provider: String?
    var model: String?
    var reasoningEffort: String?

    /// Backend-valid effort values (`hermes_constants.VALID_REASONING_EFFORTS`
    /// plus "none", which is a real VALUE meaning thinking off — not a clear).
    static let validReasoningEfforts: [String] = [
        "none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"
    ]

    var isInherited: Bool {
        (model ?? "").trimmingCharacters(in: .whitespaces).isEmpty
            && (provider ?? "").trimmingCharacters(in: .whitespaces).isEmpty
            && (reasoningEffort ?? "").trimmingCharacters(in: .whitespaces).isEmpty
    }

    init(provider: String? = nil, model: String? = nil, reasoningEffort: String? = nil) {
        self.provider = provider
        self.model = model
        self.reasoningEffort = reasoningEffort
    }

    /// Reads the server's per-task fields back into an override value.
    init(task: KanbanTask) {
        self.init(
            provider: task.providerOverride,
            model: task.modelOverride,
            reasoningEffort: task.reasoningEffort
        )
    }

    /// `provider: model · Effort`, or the inherit copy when unset (mirrors
    /// upstream `overrideLabel`).
    func label(inheritCopy: String) -> String {
        if isInherited { return inheritCopy }
        let modelName = model?.trimmingCharacters(in: .whitespaces) ?? ""
        let providerName = provider?.trimmingCharacters(in: .whitespaces) ?? ""
        let base = modelName.isEmpty
            ? inheritCopy
            : (providerName.isEmpty ? modelName : "\(providerName): \(modelName)")
        if let effort = reasoningEffort?.trimmingCharacters(in: .whitespaces), !effort.isEmpty {
            return base + " · " + effortCapitalized(effort)
        }
        return base
    }

    private func effortCapitalized(_ value: String) -> String {
        value == "xhigh" ? AppLocalization.string("Extra High") : value.capitalized
    }

    /// Create-time serialization (upstream `overrideCreateFields`): omit
    /// untouched fields entirely so backend defaults apply; a provider is only
    /// meaningful alongside a model.
    func applyToCreateRequest(_ request: inout KanbanCreateTaskRequest) {
        let modelName = model?.trimmingCharacters(in: .whitespaces)
        let providerName = provider?.trimmingCharacters(in: .whitespaces)
        let effort = reasoningEffort?.trimmingCharacters(in: .whitespaces)
        if let modelName, !modelName.isEmpty {
            request.modelOverride = modelName
            if let providerName, !providerName.isEmpty {
                request.providerOverride = providerName
            }
        }
        if let effort, !effort.isEmpty {
            request.reasoningEffort = effort
        }
    }

    /// Edit-time serialization against the task's CURRENT server values
    /// (upstream `overridePatch`): explicit clear flags exist because a missing
    /// PATCH field means "not sent", not "set to NULL".
    static func patch(from current: KanbanTask, to next: TaskModelOverride) -> KanbanTaskPatch {
        var patch = KanbanTaskPatch()
        let nextModel = next.model?.trimmingCharacters(in: .whitespaces)
        let nextProvider = next.provider?.trimmingCharacters(in: .whitespaces)
        let nextEffort = next.reasoningEffort?.trimmingCharacters(in: .whitespaces)

        let currentHasModelOverride = (current.modelOverride ?? "").trimmingCharacters(in: .whitespaces).isEmpty == false
            || (current.providerOverride ?? "").trimmingCharacters(in: .whitespaces).isEmpty == false

        if let nextModel, !nextModel.isEmpty {
            patch.modelOverride = nextModel
            // Desktop parity: provider_override is sent ONLY when explicitly
            // chosen (blank is omitted, never sent as ""), because the
            // explicit clear flag is what resets both fields upstream.
            if let nextProvider, !nextProvider.isEmpty {
                patch.providerOverride = nextProvider
            }
        } else if currentHasModelOverride {
            patch.clearModelOverride = true
        }

        if let nextEffort, !nextEffort.isEmpty {
            patch.reasoningEffort = nextEffort
        } else if !(current.reasoningEffort ?? "").isEmpty {
            patch.clearReasoningEffort = true
        }
        return patch
    }
}

// MARK: - Workspace kinds

/// Upstream `WORKSPACE_KINDS` / backend `VALID_WORKSPACE_KINDS`:
/// scratch | worktree | dir.
enum KanbanWorkspaceKind: String, CaseIterable, Identifiable {
    case scratch
    case worktree
    case dir

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .scratch: return AppLocalization.string("Scratch", table: .tasks)
        case .worktree: return AppLocalization.string("Worktree", table: .tasks)
        case .dir: return AppLocalization.string("Directory", table: .tasks)
        }
    }

    /// A user path override is only meaningful for worktree/dir tasks
    /// (desktop hides the field for scratch and never sends it).
    var allowsPathOverride: Bool { self != .scratch }

    /// Board metadata → initial editor value. The backend's own fallback when
    /// no board default exists is scratch (`_default_workspace_kind`).
    static func initialKind(boardDefault: String?) -> KanbanWorkspaceKind {
        guard let raw = boardDefault?.trimmingCharacters(in: .whitespaces).lowercased(),
              let kind = KanbanWorkspaceKind(rawValue: raw) else {
            return .scratch
        }
        return kind
    }
}

// MARK: - Assignee selection

/// Assignment semantics mirrored from Desktop's New Task dialog:
/// - `.inheritDefault` sends the orchestration-resolved default assignee
///   (never a silent nil) — title-only creates must RUN.
/// - `.profile(name)` pins one roster profile.
/// - `.parked` OMITS the assignee field entirely (backend nil = unassigned;
///   desktop labels this "unassigned (parked — won't run)"). There is no
///   separate Conduit meaning for these values.
enum KanbanAssigneeSelection: Equatable, Hashable {
    case inheritDefault
    case profile(String)
    case parked

    /// The wire value for POST /tasks.
    func requestValue(resolvedDefaultAssignee: String) -> String? {
        switch self {
        case .inheritDefault:
            let resolved = resolvedDefaultAssignee.trimmingCharacters(in: .whitespaces)
            return resolved.isEmpty ? "default" : resolved
        case .profile(let name):
            return name
        case .parked:
            return nil
        }
    }

    // NOTE: there is deliberately no "reassign value" accessor here. The
    // reassign ENDPOINT treats nil/"" as UNASSIGN (upstream ReassignBody),
    // which is NOT interchangeable with the create-time Default resolution.
    // Mixing those semantics could silently park a task; reassignment takes
    // an explicit profile name or an explicit unassign, nothing else.
}

// MARK: - Composer draft

/// Detached form state for the mobile task composer. Nothing here touches the
/// live session model or store until Create is tapped.
struct KanbanComposerDraft: Equatable {
    var title = ""
    var body = ""
    var priority = 0
    var assignee: KanbanAssigneeSelection = .inheritDefault
    var workspaceKind: KanbanWorkspaceKind = .scratch
    var workspacePath = ""
    var skills: [String] = []
    var parents: [String] = []
    var goalMode = false
    var goalMaxTurns: Int?
    var modelOverride = TaskModelOverride()

    var trimmedTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum KanbanDraftValidationError: LocalizedError, Equatable {
    case emptyTitle
    case invalidWorkspacePath(KanbanWorkspaceKind)
    case invalidReasoningEffort(String)
    case invalidSkill(String)
    case duplicateParent(String)
    case invalidGoalMaxTurns(Int)

    var errorDescription: String? {
        switch self {
        case .emptyTitle:
            return AppLocalization.string("A title is required.", table: .tasks)
        case .invalidWorkspacePath:
            // Only scratch tasks refuse a path (allowsPathOverride), so the
            // sentence names the kinds that take one instead of inserting a
            // translated kind name. The payload stays for Equatable.
            return AppLocalization.string("A workspace path can only be set for Worktree and Directory tasks. Hermes scratch tasks resolve their own directory.", table: .tasks)
        case .invalidReasoningEffort(let value):
            return AppLocalization.string("\"\(value)\" is not a valid reasoning effort for a Hermes worker.", table: .tasks)
        case .invalidSkill(let skill):
            return AppLocalization.string("\"\(skill)\" is not a usable skill name.", table: .tasks)
        case .duplicateParent(let id):
            return AppLocalization.string("Task \(id) is already listed as a parent.", table: .tasks)
        case .invalidGoalMaxTurns(let turns):
            return AppLocalization.string("Goal Mode max turns must be at least 1 (got \(String(turns))).", table: .tasks)
        }
    }
}

/// The single validation layer for task creation. Views render state; this
/// type decides whether a draft may become a request.
enum KanbanComposerValidator {
    /// Trims/dedupes skills while preserving order. Skill names must survive
    /// verbatim (they are matched against Hermes' installed skills), so only
    /// surrounding whitespace is removed and exact duplicates collapse.
    static func sanitizedSkills(_ skills: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in skills {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !seen.contains(trimmed) else { continue }
            seen.insert(trimmed)
            result.append(trimmed)
        }
        return result
    }

    static func sanitizedParents(_ parents: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in parents {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !seen.contains(trimmed) else { continue }
            seen.insert(trimmed)
            result.append(trimmed)
        }
        return result
    }

    static func validate(_ draft: KanbanComposerDraft) throws {
        guard !draft.trimmedTitle.isEmpty else { throw KanbanDraftValidationError.emptyTitle }

        // Scratch resolves its own directory upstream; a path there is an
        // invalid combination the backend would ignore or misread.
        let path = draft.workspacePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !draft.workspaceKind.allowsPathOverride && !path.isEmpty {
            throw KanbanDraftValidationError.invalidWorkspacePath(draft.workspaceKind)
        }

        if let effort = draft.modelOverride.reasoningEffort?.trimmingCharacters(in: .whitespaces),
           !effort.isEmpty,
           !TaskModelOverride.validReasoningEfforts.contains(effort) {
            throw KanbanDraftValidationError.invalidReasoningEffort(effort)
        }

        // Blank/duplicate skill entries are dropped by sanitization (upstream
        // splits a comma list and filters empties), so there is nothing to
        // reject per-skill here; makeRequest serializes exactly what this
        // validation accepts via the same sanitizer.

        // Duplicate parent check runs against the RAW draft values so a view
        // bug cannot silently collapse two intended dependencies into one.
        let rawParents = draft.parents
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if rawParents.count != Set(rawParents).count {
            let duplicated = rawParents.first(where: { candidate in
                rawParents.filter { $0 == candidate }.count > 1
            })
            if let duplicated {
                throw KanbanDraftValidationError.duplicateParent(duplicated)
            }
        }

        if draft.goalMode, let turns = draft.goalMaxTurns, turns < 1 {
            throw KanbanDraftValidationError.invalidGoalMaxTurns(turns)
        }
    }

    /// Builds the POST /tasks body from a validated draft. `triage` is left
    /// false here: the store owns the guarded create+move transaction keyed on
    /// the requested lane.
    static func makeRequest(
        from draft: KanbanComposerDraft,
        resolvedDefaultAssignee: String
    ) throws -> KanbanCreateTaskRequest {
        try validate(draft)

        // Sanitize exactly once and reuse the results so validation and wire
        // serialization can never disagree about what was accepted.
        let skills = sanitizedSkills(draft.skills)
        let parents = sanitizedParents(draft.parents)

        let bodyText = draft.body.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = draft.workspacePath.trimmingCharacters(in: .whitespacesAndNewlines)
        var request = KanbanCreateTaskRequest(
            title: draft.trimmedTitle,
            // Trimmed for the wire (upstream sends body.trim() || undefined).
            body: bodyText.isEmpty ? nil : bodyText,
            assignee: draft.assignee.requestValue(resolvedDefaultAssignee: resolvedDefaultAssignee),
            priority: max(0, draft.priority),
            workspaceKind: draft.workspaceKind.rawValue,
            workspacePath: draft.workspaceKind.allowsPathOverride && !path.isEmpty ? path : nil,
            parents: parents,
            triage: false,
            skills: skills.isEmpty ? nil : skills,
            goalMode: draft.goalMode,
            // Goal turns only travel when Goal Mode is on (upstream leaves the
            // field nil otherwise).
            goalMaxTurns: draft.goalMode ? draft.goalMaxTurns : nil
        )
        draft.modelOverride.applyToCreateRequest(&request)
        return request
    }
}

// MARK: - Activity event presentation

/// Ports upstream `eventText` (drawer.tsx): known backend event kinds become
/// operator-readable rows with the payload folded into a detail line; unknown
/// kinds degrade to `kind words` plus compact key=value detail so future
/// backend events still say something instead of rendering opaque JSON.
enum KanbanActivityFormatter {
    struct Row: Equatable {
        let label: String
        let detail: String?
    }

    static func row(for event: KanbanEvent) -> Row {
        let payload = event.payload?.objectValue ?? [:]
        let string = { (key: String) -> String? in
            guard let value = payload[key]?.stringValue, !value.isEmpty else { return nil }
            return value
        }
        let status = { (key: String) -> String? in
            guard let raw = string(key) else { return nil }
            return KanbanStatusPresentation.forStatus(raw).displayName
        }

        switch event.kind {
        case "created":
            let detail: String?
            switch (status("status"), string("assignee")) {
            case let (s?, a?): detail = AppLocalization.string("as \(s) for \(a)", table: .tasks)
            case let (s?, nil): detail = AppLocalization.string("as \(s)", table: .tasks)
            case let (nil, a?): detail = AppLocalization.string("for \(a)", table: .tasks)
            case (nil, nil): detail = nil
            }
            return Row(label: AppLocalization.string("Task created", table: .tasks), detail: detail)
        case "status":
            let reason = string("reason")
            let detail: String?
            if reason == "parent_reopened" {
                detail = AppLocalization.string("parent \(string("parent") ?? "") reopened", table: .tasks)
            } else {
                detail = reason
            }
            return Row(label: AppLocalization.string("Moved to \(status("status") ?? "?")", table: .tasks), detail: detail)
        case "assigned":
            if let assignee = string("assignee") {
                return Row(label: AppLocalization.string("Assigned to \(assignee)", table: .tasks), detail: nil)
            }
            return Row(label: AppLocalization.string("Unassigned", table: .tasks), detail: nil)
        case "commented":
            return Row(label: AppLocalization.string("Comment from \(string("author") ?? AppLocalization.string("someone", table: .tasks))", table: .tasks), detail: nil)
        case "claimed":
            return Row(
                label: string("source_status") == "review" ? AppLocalization.string("Claimed from review", table: .tasks) : AppLocalization.string("Claimed by worker", table: .tasks),
                detail: nil
            )
        case "spawned":
            let pid = payload["pid"]?.intValue
            return Row(label: AppLocalization.string("Worker started", table: .tasks), detail: pid.map { AppLocalization.string("pid \(String($0))") })
        case "completed":
            return Row(label: AppLocalization.string("Completed"), detail: nil)
        case "blocked":
            // Hermes' own `initial_status` code reads as what it means.
            let reason = string("reason")
            return Row(
                label: AppLocalization.string("Blocked", table: .tasks),
                detail: reason == KanbanBlockedQuestion.createdBlockedReason ? AppLocalization.string("Created as Blocked", table: .tasks) : reason
            )
        case "unblocked":
            return Row(label: AppLocalization.string("Unblocked → \(status("status") ?? "")", table: .tasks), detail: nil)
        case "reclaimed":
            return Row(label: AppLocalization.string("Reclaimed", table: .tasks), detail: string("reason"))
        case "specified":
            return Row(label: AppLocalization.string("Fleshed out by triage specifier", table: .tasks), detail: nil)
        case "promoted":
            return Row(label: AppLocalization.string("Promoted", table: .tasks), detail: nil)
        case "scheduled":
            return Row(label: AppLocalization.string("Scheduled"), detail: string("reason"))
        case "archived":
            return Row(label: AppLocalization.string("Archived"), detail: nil)
        case "reprioritized":
            let priority = payload["priority"]?.intValue
            return Row(label: AppLocalization.string("Priority set to \(priority.map(String.init) ?? "?")", table: .tasks), detail: nil)
        case "edited":
            return Row(label: AppLocalization.string("Details edited", table: .tasks), detail: nil)
        default:
            // Compact key=value detail over SCALAR payload entries only;
            // nested objects/arrays stay out of the row.
            let scalars = payload.compactMap { key, value -> String? in
                switch value {
                case .string(let s): return "\(key)=\(s)"
                case .number(let n):
                    if let exact = Int(exactly: n) { return "\(key)=\(exact)" }
                    return "\(key)=\(n)"
                case .bool(let b): return "\(key)=\(b)"
                case .null, .array, .object: return nil
                }
            }
            .sorted()
            .joined(separator: " ")
            let label = event.kind.replacingOccurrences(of: "_", with: " ").capitalized
            return Row(label: label, detail: scalars.isEmpty ? nil : scalars)
        }
    }
}

// MARK: - Blocked question

/// What a blocked task is waiting on: the reason the worker gave when it
/// blocked (upstream `kanban_block(reason)`), so the operator can answer it
/// from the detail screen.
///
/// The newest `blocked` event carries the question; a backend that records
/// the block only on the run falls back to the newest run that ended
/// `blocked` (its summary only, never its error). Only the CURRENT block
/// counts: a strictly newer transition - a `status` move (a dependency block
/// such as parent_reopened), `unblocked`, claim or completion - makes the
/// question stale and yields nil. A manual or dependency block yields nil.
///
/// `initial_status` is the one reason Hermes writes on a `blocked` event
/// itself: it marks a task created already Blocked (`initial_status="blocked"`),
/// so `wait(in:)` says that in plain words instead of showing the code (issue
/// #1601). Hermes logs its dependency codes (`parent_not_done`) on
/// `dependency_wait` and `status` rows, never as a block reason.
///
/// Events arrive newest-first, so array order breaks ties between blocked
/// events, and an event without a timestamp is taken as the newest.
enum KanbanBlockedQuestion {
    /// What the current block waits on, for the task screen's callout.
    enum Wait: Equatable {
        /// The worker asked something (upstream `kanban_block(reason)`).
        case question(String)
        /// The task was created already Blocked; nobody asked anything.
        case createdBlocked
        /// Blocked with no reason: by hand, or a blocked run with no summary.
        case noReason
    }

    static let createdBlockedReason = "initial_status"

    static let transitionKinds: Set<String> = [
        "blocked", "unblocked", "status", "claimed", "completed", "reclaimed", "scheduled", "promoted", "archived",
    ]

    static func reason(in detail: KanbanTaskDetail) -> String? {
        if case .question(let question)? = wait(in: detail) { return question }
        return nil
    }

    /// Nil when the current block isn't waiting on the operator: a
    /// dependency block (a `status` row), a block a newer transition made
    /// stale, or no block recorded at all.
    static func wait(in detail: KanbanTaskDetail) -> Wait? {
        let transitions = detail.events.enumerated().filter { transitionKinds.contains($0.element.kind) }
        let wait: Wait?
        let blockTime: Int
        if let block = transitions.filter({ $0.element.kind == "blocked" }).max(by: { lhs, rhs in
            let left = lhs.element.createdAt ?? Int.max
            let right = rhs.element.createdAt ?? Int.max
            return left == right ? lhs.offset > rhs.offset : left < right
        }) {
            let reason = nonEmpty(block.element.payload?.objectValue?["reason"]?.stringValue)
            if reason == createdBlockedReason {
                wait = .createdBlocked
            } else if let reason {
                wait = .question(reason)
            } else {
                wait = .noReason
            }
            blockTime = block.element.createdAt ?? Int.max
        } else {
            let blockedRuns = detail.runs.filter { ($0.outcome ?? $0.status) == "blocked" }
            guard let run = blockedRuns.max(by: { ($0.endedAt ?? $0.startedAt ?? 0) < ($1.endedAt ?? $1.startedAt ?? 0) }) else {
                return nil
            }
            wait = nonEmpty(run.summary).map(Wait.question) ?? .noReason
            blockTime = run.endedAt ?? run.startedAt ?? Int.max
        }
        // A transition strictly newer than the block supersedes it. One
        // logged in the same second (a `status` row written alongside the
        // block) does not.
        let superseded = transitions.contains { other in
            other.element.kind != "blocked" && (other.element.createdAt ?? Int.max) > blockTime
        }
        return superseded ? nil : wait
    }

    /// True when a blocked task lists blockers and every one is finished
    /// (done or archived). Hermes promotes a dependency wait by itself, but
    /// keeps a block a worker (`kanban_block`) or a person set, or a task
    /// created Blocked, until someone unblocks it (`recompute_ready`'s sticky
    /// rule), so the screen says why it still waits. A blocker whose status
    /// isn't known (nil) isn't counted as finished.
    static func blockersFinished(_ parentStatuses: [String?]) -> Bool {
        !parentStatuses.isEmpty && parentStatuses.allSatisfy { $0 == "done" || $0 == "archived" }
    }

    /// The same, read from the detail itself (Hermes' `link_tasks`), so the
    /// blockers' statuses come from the read that says the task is Blocked
    /// and refresh with every detail poll, the task opened over a chat
    /// included. A Hermes that sends no `link_tasks` shows no note.
    static func blockersFinished(in detail: KanbanTaskDetail) -> Bool {
        let statuses = Dictionary(detail.linkTasks.map { ($0.id, $0.status) }, uniquingKeysWith: { first, _ in first })
        return blockersFinished(detail.links.parents.map { statuses[$0] ?? nil })
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

// MARK: - Run presentation

/// Shared run-row classification (upstream drawer runs list).
enum KanbanRunPresentation {
    static let failedOutcomes: [String] = ["crashed", "failed", "timed_out", "gave_up"]

    static func isFailed(_ run: KanbanRun) -> Bool {
        failedOutcomes.contains(run.outcome ?? run.status)
    }

    static func durationText(start: Int?, end: Int?, locale: Locale = AppLocalization.formattingLocale) -> String? {
        guard let start, let end, end >= start, start > 0 else { return nil }
        return KanbanCompactDuration.text(seconds: end - start, locale: locale)
    }

    static func outcomeLabel(_ run: KanbanRun) -> String {
        (run.outcome ?? run.status).replacingOccurrences(of: "_", with: " ")
    }
}

// MARK: - Card liveness

/// Card machine-activity state (upstream `arcState`): running workers tick,
/// running workers whose heartbeat died go stale (>120s), queued states show
/// who is attached.
enum KanbanCardLiveness {
    enum State: Equatable {
        case running
        case stale
        case queued
    }

    /// Seconds without a heartbeat before a running worker reads as stale
    /// (upstream ui.tsx uses 120s).
    static let staleHeartbeatSeconds = 120

    static func state(for task: KanbanTask, now: Date = Date()) -> State? {
        if task.status == "running" {
            if let heartbeat = task.lastHeartbeatAt,
               now.timeIntervalSince1970 - Double(heartbeat) > Double(staleHeartbeatSeconds) {
                return .stale
            }
            return .running
        }
        let queued = task.status == "triage"
            || task.status == "review"
            || (task.status == "ready" && task.assignee != nil && !task.assignee!.isEmpty)
        return queued ? .queued : nil
    }

    static func elapsedText(startedAt: Int?, now: Date = Date()) -> String? {
        guard let startedAt, startedAt > 0 else { return nil }
        return KanbanCompactDuration.text(seconds: max(0, Int(now.timeIntervalSince1970) - startedAt))
    }
}

/// A run or worker age in its largest whole unit ("30s", "2m", "1h", "3d"
/// in English), abbreviated the way the UI's language writes units.
enum KanbanCompactDuration {
    static func text(seconds: Int, locale: Locale = AppLocalization.formattingLocale) -> String {
        let steps: [(size: Int, unit: NSCalendar.Unit)] = [
            (86_400, .day), (3_600, .hour), (60, .minute), (1, .second),
        ]
        let step = steps.first { seconds >= $0.size } ?? steps[steps.count - 1]
        // Whole units only: the formatter would round 1h 59m up to "2h".
        let whole = seconds / step.size * step.size
        return formatter(locale: locale, unit: step.unit).string(from: TimeInterval(whole)) ?? "\(whole / step.size)"
    }

    /// Card and run rows ask on every render, so each locale and unit
    /// keeps its formatter. NSCache is safe from any thread.
    private static let formatters = NSCache<NSString, DateComponentsFormatter>()

    private static func formatter(locale: Locale, unit: NSCalendar.Unit) -> DateComponentsFormatter {
        let key = "\(locale.identifier)|\(unit.rawValue)" as NSString
        if let cached = formatters.object(forKey: key) { return cached }
        let formatter = DateComponentsFormatter()
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        formatter.calendar = calendar
        formatter.unitsStyle = .abbreviated
        formatter.allowedUnits = unit
        formatters.setObject(formatter, forKey: key)
        return formatter
    }
}

// MARK: - V2 column board

/// One lane of the V2 board as its column header and jump bar show it.
struct KanbanBoardColumnSummary: Identifiable, Equatable {
    let status: String
    let title: String
    let systemImage: String
    let count: Int
    /// A system-owned lane (Scheduled, Running, Review, or one Conduit
    /// doesn't know): shown with a lock, never a manual destination.
    let isLocked: Bool

    var id: String { status }
}

/// The V2 board's columns: every lane the server reported, in workflow
/// order, Blocked and Done included. The board shows them side by side and
/// lists them all in the jump bar above, so a lane past the screen's edge is
/// one tap away and never hidden behind a swipe.
enum KanbanColumnBoardPolicy {
    static func summaries(for columns: [KanbanColumn]) -> [KanbanBoardColumnSummary] {
        columns.map { column in
            let presentation = KanbanStatusPresentation.forStatus(column.name)
            return KanbanBoardColumnSummary(
                status: column.name,
                title: presentation.displayName,
                systemImage: presentation.systemImage,
                count: column.tasks.count,
                isLocked: presentation.isBackendControlled
            )
        }
    }

    /// The lane the jump bar marks: the one the board is scrolled to, else
    /// the first.
    static func currentColumn(scrolledTo status: String?, in columns: [KanbanColumn]) -> String? {
        if let status, columns.contains(where: { $0.name == status }) { return status }
        return columns.first?.name
    }
}

// MARK: - A calmer board

/// Tasks › Board made calmer (desktop issue 1055): empty lanes fold out of
/// the board and wait in the jump bar, Blocked is grouped by why it waits,
/// and Done shows its last week. The desktop's board does the same
/// (desktop/src/renderer/src/state/kanban.ts: blockGroups, recentDone,
/// foldLanes).
enum KanbanCalmBoardPolicy {
    /// How far back Done shows by itself; the rest is behind Show all.
    static let doneWindowDays = 7

    /// Blocked's groups by Hermes' block kind, in the order the lane shows
    /// them: what waits on you first, a block with no kind (by hand, or an
    /// older Hermes) last as Other.
    enum BlockGroup: String, CaseIterable, Equatable {
        case needsInput = "needs_input"
        case dependency
        case capability
        case transient
        case other

        var title: String {
            switch self {
            case .needsInput: return AppLocalization.string("Needs your answer", table: .tasks)
            case .dependency: return AppLocalization.string("Waiting on another task", table: .tasks)
            case .capability: return AppLocalization.string("No access", table: .tasks)
            case .transient: return AppLocalization.string("Flaky failure", table: .tasks)
            case .other: return AppLocalization.string("Other")
            }
        }
    }

    struct BlockedGroup: Identifiable, Equatable {
        let group: BlockGroup
        let tasks: [KanbanTask]
        var id: String { group.rawValue }
    }

    static func group(of task: KanbanTask) -> BlockGroup {
        guard let kind = task.blockKind, let group = BlockGroup(rawValue: kind), group != .other else { return .other }
        return group
    }

    /// Blocked's cards in their groups, each in the board's order, empty
    /// groups left out. Nil when no card has a kind this build knows (an
    /// older Hermes sends none; a newer one may send only kinds added since):
    /// one Other heading over the whole lane would say nothing.
    static func blockedGroups(_ tasks: [KanbanTask]) -> [BlockedGroup]? {
        guard tasks.contains(where: { group(of: $0) != .other }) else { return nil }
        return BlockGroup.allCases.compactMap { kind in
            let members = tasks.filter { group(of: $0) == kind }
            return members.isEmpty ? nil : BlockedGroup(group: kind, tasks: members)
        }
    }

    /// Done's cards finished in the last week (epoch seconds), newest first
    /// as Hermes sends them. A card with no finish time waits for Show all.
    static func recentDone(_ tasks: [KanbanTask], now: Date = Date()) -> [KanbanTask] {
        let since = Int(now.timeIntervalSince1970) - doneWindowDays * 86_400
        return tasks.filter { ($0.completedAt ?? Int.min) >= since }
    }

    /// The lanes drawn as columns, and the empty ones folded into the jump
    /// bar. A lane comes back by itself when a card lands in it, or when
    /// its chip is tapped (`opened`).
    static func fold(_ columns: [KanbanColumn], opened: Set<String>) -> (shown: [KanbanColumn], folded: [KanbanColumn]) {
        let shown = columns.filter { !$0.tasks.isEmpty || opened.contains($0.name) }
        let folded = columns.filter { $0.tasks.isEmpty && !opened.contains($0.name) }
        return (shown, folded)
    }

    /// Whether a drawn lane offers its fold button: an empty one, however it
    /// came to be drawn (its chip opened it, or a filter emptied a lane that
    /// was open), since a lane with cards can't fold.
    static func canFold(_ column: KanbanColumn) -> Bool {
        column.tasks.isEmpty
    }

    /// The opened lanes once `lane`'s fold button is pressed: it goes back
    /// under Empty, the others stay open.
    static func folding(_ lane: String, opened: Set<String>) -> Set<String> {
        opened.subtracting([lane])
    }

    /// The lanes New Task picks its lane from: on the column board only the
    /// lanes it draws (a folded lane takes no column or book page, so a task
    /// started there would land out of sight); the chip board offers every lane.
    static func newTaskLanes(_ columns: [KanbanColumn], columnsLayout: Bool, opened: Set<String>) -> [KanbanColumn] {
        columnsLayout ? fold(columns, opened: opened).shown : columns
    }

    /// A lane's cards as it draws them: Blocked by group, Done its last week
    /// unless `showAllDone` or a search is on.
    static func drawnTasks(_ column: KanbanColumn, showAllDone: Bool, searching: Bool, now: Date = Date()) -> [KanbanTask] {
        switch column.name {
        case "blocked":
            return blockedGroups(column.tasks)?.flatMap(\.tasks) ?? column.tasks
        case "done" where !showAllDone && !searching:
            return recentDone(column.tasks, now: now)
        default:
            return column.tasks
        }
    }
}

// MARK: - Columns around a Duo's fold

/// How the Tasks board's columns fill an iPhone Duo's inner screen (issue
/// 3593, mockup F1). Fully open, as many whole columns as fit share the
/// board's width, four on a Duo, where the fixed width showed three and part
/// of a fourth. Half open as a book, the board turns a page at a time, each
/// page a group of columns either side of the crease, so at rest no column
/// spans it. Anywhere without a fold (any other device, or before iOS 27.1)
/// there is no layout and the board keeps its fixed width.
struct KanbanFoldBoardLayout: Equatable {
    /// The columns either side of a book's crease, or nil fully open.
    struct Book: Equatable {
        let leadingCount: Int
        let leadingColumnWidth: CGFloat
        let leadingWidth: CGFloat
        /// The crease and its margins, between the two groups.
        let crease: CGFloat
        let trailingCount: Int
        let trailingColumnWidth: CGFloat
        let trailingWidth: CGFloat

        var perPage: Int { leadingCount + trailingCount }
    }

    /// A column's width with its padding, fully open (and half open as a
    /// laptop, where the crease runs across the columns: stage 4). As a
    /// book each half has its own (Book's leading and trailing widths).
    let columnWidth: CGFloat
    let book: Book?

    /// The space between two columns, as the board has always drawn it.
    static let spacing: CGFloat = 12
    /// A column's padding either side of its cards.
    static let columnPadding: CGFloat = 10
    /// The narrowest column, with its padding: two fit in the narrower half
    /// of a Duo held like a book, beside its status strip.
    static let minimumColumn: CGFloat = 170
    /// The widest column a few lanes stretch to, with its padding.
    static let maximumColumn: CGFloat = 320

    static func make(boardWidth: CGFloat, fold: WindowFold?, columnCount: Int) -> KanbanFoldBoardLayout? {
        guard let fold, columnCount > 0, boardWidth >= minimumColumn * 2 + spacing else { return nil }
        if let halves = fold.sideBySideHalves(width: boardWidth, minimum: minimumColumn) {
            let leading = fitting(in: halves.leading, upTo: columnCount)
            let trailing = fitting(in: halves.trailing, upTo: max(1, columnCount - leading.count))
            return KanbanFoldBoardLayout(
                columnWidth: leading.width,
                book: Book(
                    leadingCount: leading.count,
                    leadingColumnWidth: leading.width,
                    leadingWidth: halves.leading,
                    crease: halves.crease,
                    trailingCount: trailing.count,
                    trailingColumnWidth: trailing.width,
                    trailingWidth: halves.trailing
                )
            )
        }
        return KanbanFoldBoardLayout(columnWidth: fitting(in: boardWidth, upTo: columnCount).width, book: nil)
    }

    /// As many whole columns as fit `width`, at most `limit`, and their
    /// width with padding.
    static func fitting(in width: CGFloat, upTo limit: Int) -> (count: Int, width: CGFloat) {
        let fit = Int(((width + spacing) / (minimumColumn + spacing)).rounded(.down))
        let count = max(1, min(fit, limit))
        let each = (width - spacing * CGFloat(count - 1)) / CGFloat(count)
        return (count, min(maximumColumn, each.rounded(.down)))
    }

    /// The board's columns a page at a time, half open as a book: the
    /// leading group's, then the trailing group's. One page fully open.
    func pages<Column>(_ columns: [Column]) -> [(leading: ArraySlice<Column>, trailing: ArraySlice<Column>)] {
        guard let book else { return [(columns[...], [])] }
        return stride(from: 0, to: columns.count, by: book.perPage).map { start in
            let middle = min(columns.count, start + book.leadingCount)
            let end = min(columns.count, start + book.perPage)
            return (columns[start..<middle], columns[middle..<end])
        }
    }

    /// The lane the jump bar marks: the lane whose chip was tapped while
    /// the board still shows it (on a book's page, `perPage` columns from
    /// the page's first), else the lane the board is scrolled to.
    static func markedLane(tapped: String?, scrolled: String?, perPage: Int?, in names: [String]) -> String? {
        guard let tapped, let scrolled,
              let tappedIndex = names.firstIndex(of: tapped),
              let scrolledIndex = names.firstIndex(of: scrolled) else { return scrolled }
        let shown = scrolledIndex..<(scrolledIndex + max(1, perPage ?? 1))
        return shown.contains(tappedIndex) ? tapped : scrolled
    }

    /// Where the board scrolls after folding or opening flat: the lane the
    /// jump bar marked before (on the old layout's page, `oldPerPage`),
    /// on the new layout's page as a book or itself flat. Nil before any
    /// scroll.
    static func laneAfterFold(tapped: String?, scrolled: String?, oldPerPage: Int?,
                              new layout: KanbanFoldBoardLayout?, in names: [String]) -> String? {
        guard let lane = markedLane(tapped: tapped, scrolled: scrolled, perPage: oldPerPage, in: names) else { return nil }
        return layout?.anchor(for: lane, in: names) ?? lane
    }

    /// Half open as a book, the lane a new task goes in: the tapped lane
    /// if it shows and takes new tasks, else the first on the page in view
    /// that does, else the page's first (which falls back to To Do). Nil
    /// fully open, where the scrolled lane itself is the target.
    func newTaskLane(tapped: String?, scrolled: String?, in names: [String]) -> String? {
        guard let book, let scrolled, let start = names.firstIndex(of: scrolled) else { return nil }
        let page = names[start..<min(names.count, start + book.perPage)]
        if let tapped, page.contains(tapped), KanbanStatusPresentation.canCreateTask(in: tapped) { return tapped }
        return page.first(where: KanbanStatusPresentation.canCreateTask(in:)) ?? scrolled
    }

    /// The lane a page is known by, half open as a book (its first), so the
    /// board scrolls to the page that holds `status`; fully open, `status`.
    func anchor(for status: String, in names: [String]) -> String {
        guard let book, let index = names.firstIndex(of: status) else { return status }
        return names[index - index % book.perPage]
    }
}
