import Foundation

// MARK: - Defensive JSON helpers

private extension KeyedDecodingContainer {
    /// Preserve valid siblings while consuming each malformed JSON element.
    func decodeLossyArray<T: Decodable>(_ type: T.Type, forKey key: Key) -> [T] {
        guard var walker = try? nestedUnkeyedContainer(forKey: key) else { return [] }
        var values: [T] = []
        while !walker.isAtEnd {
            let index = walker.currentIndex
            if let value = try? walker.decode(type) {
                values.append(value)
            } else if walker.currentIndex == index {
                // JSONDecoder leaves the cursor on a failed element; consume
                // it here, and never a valid sibling if a decoder did move.
                _ = try? walker.decode(AnyCodable.self)
            }
            guard walker.currentIndex > index else { break }
        }
        return values
    }

    func decodeLossyString(forKey key: Key) -> String? {
        if let value = try? decode(String.self, forKey: key) { return value }
        if let value = try? decode(Int.self, forKey: key) { return String(value) }
        if let value = try? decode(Double.self, forKey: key) { return String(value) }
        return nil
    }

    func decodeLossyInt(forKey key: Key) -> Int? {
        if let value = try? decode(Int.self, forKey: key) { return value }
        // Doubles must be finite and exactly representable; a fractional or
        // huge value decodes as nil instead of silently truncating (or
        // crashing on architectures where the cast traps).
        if let value = try? decode(Double.self, forKey: key) {
            // Exact integers only: finite AND integral. Fractional values
            // (2.5), NaN, and overflow decode as nil instead of truncating.
            guard value.isFinite, let exact = Int(exactly: value) else { return nil }
            return exact
        }
        if let value = try? decode(String.self, forKey: key) { return Int(value) }
        return nil
    }
}

// MARK: - Board and task models

struct KanbanTaskWarnings: Codable, Equatable {
    var count: Int = 0
    var highestSeverity: String?

    enum CodingKeys: String, CodingKey {
        case count
        case highestSeverity = "highest_severity"
    }
}

struct KanbanLinkCounts: Codable, Equatable {
    var parents: Int = 0
    var children: Int = 0
}

struct KanbanProgress: Codable, Equatable {
    var done: Int = 0
    var total: Int = 0
}

struct KanbanDiagnosticAction: Codable, Equatable {
    var kind: String
    var label: String
    var payload: [String: AnyCodable]?
    var suggested: Bool?

    enum CodingKeys: String, CodingKey {
        case kind, label, payload, suggested
    }

    init(kind: String, label: String, payload: [String: AnyCodable]? = nil, suggested: Bool? = nil) {
        self.kind = kind
        self.label = label
        self.payload = payload
        self.suggested = suggested
    }

    /// Tolerant decode: recovery actions are operator-critical, so degrade
    /// individual field types instead of dropping the action.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = container.decodeLossyString(forKey: .kind) ?? ""
        label = container.decodeLossyString(forKey: .label) ?? ""
        payload = try? container.decodeIfPresent([String: AnyCodable].self, forKey: .payload)
        suggested = try? container.decodeIfPresent(Bool.self, forKey: .suggested)
    }
}

struct KanbanDiagnostic: Codable, Equatable {
    var kind: String
    var severity: String
    var title: String
    var detail: String
    var actions: [KanbanDiagnosticAction]
    var count: Int
    var lastSeenAt: Int?
    var data: [String: AnyCodable]?

    enum CodingKeys: String, CodingKey {
        case kind, severity, title, detail, actions, count, data
        case lastSeenAt = "last_seen_at"
    }

    init(
        kind: String,
        severity: String,
        title: String,
        detail: String,
        actions: [KanbanDiagnosticAction],
        count: Int,
        lastSeenAt: Int? = nil,
        data: [String: AnyCodable]? = nil
    ) {
        self.kind = kind
        self.severity = severity
        self.title = title
        self.detail = detail
        self.actions = actions
        self.count = count
        self.lastSeenAt = lastSeenAt
        self.data = data
    }

    /// Tolerant decode (V2 §14): a partially-hostile diagnostic row still
    /// renders — identity text degrades to "", numeric fields fail safely to
    /// zero/nil, and a non-array actions payload becomes an empty list.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = container.decodeLossyString(forKey: .kind) ?? ""
        severity = container.decodeLossyString(forKey: .severity) ?? ""
        title = container.decodeLossyString(forKey: .title) ?? ""
        detail = container.decodeLossyString(forKey: .detail) ?? ""
        let typedActions = try? container.decodeIfPresent([KanbanDiagnosticAction].self, forKey: .actions)
        if let typedActions {
            // Whole-array typed decode succeeded.
            actions = typedActions
        } else if var walker = try? container.nestedUnkeyedContainer(forKey: .actions) {
            // Some element was hostile: walk manually, keeping every row we
            // can normalize and consuming the rest so iteration continues.
            // The counter guarantees termination even against payloads where
            // both decode attempts fail without advancing the cursor.
            var decoded: [KanbanDiagnosticAction] = []
            var safetyCounter = 0
            while !walker.isAtEnd && safetyCounter < 10_000 {
                safetyCounter += 1
                if let action = try? walker.decode(KanbanDiagnosticAction.self) {
                    decoded.append(action)
                } else {
                    _ = try? walker.decode(AnyCodable.self)
                }
            }
            actions = decoded
        } else {
            actions = []
        }
        // Absent/lost count renders as 1 (never "×N"), matching how the
        // drawer treats single occurrences; 0 would hide real repeats.
        count = container.decodeLossyInt(forKey: .count) ?? 1
        lastSeenAt = container.decodeLossyInt(forKey: .lastSeenAt)
        data = try? container.decodeIfPresent([String: AnyCodable].self, forKey: .data)
    }
}

/// The small, UI-facing slice of a Kanban task returned by the backend.
/// Unknown backend fields are intentionally ignored so schema additions remain safe.
struct KanbanTask: Codable, Identifiable, Equatable {
    let id: String
    var title: String
    var body: String?
    var status: String
    var assignee: String?
    var priority: Int?
    var tenant: String?
    var createdAt: Int?
    var latestSummary: String?
    var commentCount: Int?
    var linkCounts: KanbanLinkCounts?
    var progress: KanbanProgress?
    var warnings: KanbanTaskWarnings?
    var startedAt: Int?
    var workerPid: Int?
    var lastHeartbeatAt: Int?
    /// Why a Blocked task waits (Hermes' `block_kind`): `needs_input`,
    /// `dependency`, `capability` or `transient`; nil on an older Hermes or
    /// for a block by hand. The board groups Blocked by it.
    var blockKind: String?

    // Detail-only fields. Keeping them on the same value type lets the board
    // and drawer share one decoder while preserving the backend's flat shape.
    var result: String?
    var createdBy: String?
    var modelOverride: String?
    var providerOverride: String?
    var reasoningEffort: String?
    var completedAt: Int?
    var lastFailureError: String?
    var workspaceKind: String?
    var workspacePath: String?
    var branchName: String?
    var consecutiveFailures: Int?
    var diagnostics: [KanbanDiagnostic]?

    enum CodingKeys: String, CodingKey {
        case id, title, body, status, assignee, priority, tenant
        case createdAt = "created_at"
        case latestSummary = "latest_summary"
        case commentCount = "comment_count"
        case linkCounts = "link_counts"
        case progress, warnings
        case startedAt = "started_at"
        case workerPid = "worker_pid"
        case lastHeartbeatAt = "last_heartbeat_at"
        case blockKind = "block_kind"
        case result
        case createdBy = "created_by"
        case modelOverride = "model_override"
        case providerOverride = "provider_override"
        case reasoningEffort = "reasoning_effort"
        case completedAt = "completed_at"
        case lastFailureError = "last_failure_error"
        case workspaceKind = "workspace_kind"
        case workspacePath = "workspace_path"
        case branchName = "branch_name"
        case consecutiveFailures = "consecutive_failures"
        case diagnostics
    }

    init(
        id: String,
        title: String,
        body: String? = nil,
        status: String,
        assignee: String? = nil,
        priority: Int? = nil,
        tenant: String? = nil,
        createdAt: Int? = nil,
        latestSummary: String? = nil,
        commentCount: Int? = nil,
        linkCounts: KanbanLinkCounts? = nil,
        progress: KanbanProgress? = nil,
        warnings: KanbanTaskWarnings? = nil,
        startedAt: Int? = nil,
        workerPid: Int? = nil,
        lastHeartbeatAt: Int? = nil,
        blockKind: String? = nil,
        result: String? = nil,
        createdBy: String? = nil,
        modelOverride: String? = nil,
        providerOverride: String? = nil,
        reasoningEffort: String? = nil,
        completedAt: Int? = nil,
        lastFailureError: String? = nil,
        workspaceKind: String? = nil,
        workspacePath: String? = nil,
        branchName: String? = nil,
        consecutiveFailures: Int? = nil,
        diagnostics: [KanbanDiagnostic]? = nil
    ) {
        self.id = id
        self.title = title
        self.body = body
        self.status = status
        self.assignee = assignee
        self.priority = priority
        self.tenant = tenant
        self.createdAt = createdAt
        self.latestSummary = latestSummary
        self.commentCount = commentCount
        self.linkCounts = linkCounts
        self.progress = progress
        self.warnings = warnings
        self.startedAt = startedAt
        self.workerPid = workerPid
        self.lastHeartbeatAt = lastHeartbeatAt
        self.blockKind = blockKind
        self.result = result
        self.createdBy = createdBy
        self.modelOverride = modelOverride
        self.providerOverride = providerOverride
        self.reasoningEffort = reasoningEffort
        self.completedAt = completedAt
        self.lastFailureError = lastFailureError
        self.workspaceKind = workspaceKind
        self.workspacePath = workspacePath
        self.branchName = branchName
        self.consecutiveFailures = consecutiveFailures
        self.diagnostics = diagnostics
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = container.decodeLossyString(forKey: .id) ?? ""
        title = (try? container.decode(String.self, forKey: .title)) ?? "Untitled task"
        body = try? container.decodeIfPresent(String.self, forKey: .body)
        status = (try? container.decode(String.self, forKey: .status)) ?? "todo"
        assignee = try? container.decodeIfPresent(String.self, forKey: .assignee)
        priority = container.decodeLossyInt(forKey: .priority)
        tenant = try? container.decodeIfPresent(String.self, forKey: .tenant)
        createdAt = container.decodeLossyInt(forKey: .createdAt)
        latestSummary = try? container.decodeIfPresent(String.self, forKey: .latestSummary)
        commentCount = container.decodeLossyInt(forKey: .commentCount)
        linkCounts = try? container.decodeIfPresent(KanbanLinkCounts.self, forKey: .linkCounts)
        progress = try? container.decodeIfPresent(KanbanProgress.self, forKey: .progress)
        warnings = try? container.decodeIfPresent(KanbanTaskWarnings.self, forKey: .warnings)
        startedAt = container.decodeLossyInt(forKey: .startedAt)
        workerPid = container.decodeLossyInt(forKey: .workerPid)
        lastHeartbeatAt = container.decodeLossyInt(forKey: .lastHeartbeatAt)
        blockKind = (try? container.decodeIfPresent(String.self, forKey: .blockKind)).flatMap { $0.isEmpty ? nil : $0 }
        result = try? container.decodeIfPresent(String.self, forKey: .result)
        createdBy = try? container.decodeIfPresent(String.self, forKey: .createdBy)
        modelOverride = try? container.decodeIfPresent(String.self, forKey: .modelOverride)
        providerOverride = try? container.decodeIfPresent(String.self, forKey: .providerOverride)
        reasoningEffort = try? container.decodeIfPresent(String.self, forKey: .reasoningEffort)
        completedAt = container.decodeLossyInt(forKey: .completedAt)
        lastFailureError = try? container.decodeIfPresent(String.self, forKey: .lastFailureError)
        workspaceKind = try? container.decodeIfPresent(String.self, forKey: .workspaceKind)
        workspacePath = try? container.decodeIfPresent(String.self, forKey: .workspacePath)
        branchName = try? container.decodeIfPresent(String.self, forKey: .branchName)
        consecutiveFailures = container.decodeLossyInt(forKey: .consecutiveFailures)
        // Element-wise like the other collections: one non-object entry
        // must not drop every diagnostic. Absent stays nil.
        diagnostics = container.contains(.diagnostics)
            ? container.decodeLossyArray(KanbanDiagnostic.self, forKey: .diagnostics)
            : nil
    }
}

struct KanbanColumn: Codable, Equatable, Identifiable {
    var name: String
    var tasks: [KanbanTask]
    var id: String { name }

    init(name: String, tasks: [KanbanTask] = []) {
        self.name = name
        self.tasks = tasks
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = (try? container.decode(String.self, forKey: .name)) ?? "unknown"
        // Lossily decode every row, but DROP rows without an identity: two
        // id-less tasks would collide on "" inside SwiftUI ForEach and the
        // service rejects empty IDs anyway, so they can never be actionable.
        let rawTasks = container.decodeLossyArray(KanbanTask.self, forKey: .tasks)
        tasks = rawTasks.filter { !$0.id.isEmpty }
    }
}

/// Hermes' board answer also carries its clock (`now`), new on every read
/// and shown nowhere: it's left out, so a poll that brings back the same
/// board doesn't redraw it.
struct KanbanBoard: Codable, Equatable {
    var columns: [KanbanColumn]
    var tenants: [String]
    var assignees: [String]
    var latestEventID: Int?

    enum CodingKeys: String, CodingKey {
        case columns, tenants, assignees
        case latestEventID = "latest_event_id"
    }

    init(columns: [KanbanColumn], tenants: [String] = [], assignees: [String] = [], latestEventID: Int? = nil) {
        self.columns = columns
        self.tenants = tenants
        self.assignees = assignees
        self.latestEventID = latestEventID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        columns = container.decodeLossyArray(KanbanColumn.self, forKey: .columns)
        tenants = container.decodeLossyArray(String.self, forKey: .tenants)
        assignees = container.decodeLossyArray(String.self, forKey: .assignees)
        latestEventID = container.decodeLossyInt(forKey: .latestEventID)
    }
}

struct KanbanBoardMetadata: Codable, Identifiable, Equatable {
    let slug: String
    var name: String?
    var description: String?
    var isCurrent: Bool?
    var total: Int?
    var defaultWorkdir: String?
    var defaultWorkspaceKind: String?
    var projectID: String?
    var projectName: String?
    /// V3B: added from the audited GET /boards contract. Optional metadata is
    /// decoded tolerantly — a missing/odd icon/color/archived field must
    /// never make an otherwise usable board disappear.
    var icon: String?
    var color: String?
    var archived: Bool?
    /// Tasks in each lane, by status.
    var counts: [String: Int]?

    var id: String { slug }

    /// Tasks in Blocked, which waits on the user.
    var blockedCount: Int { counts?["blocked"] ?? 0 }

    enum CodingKeys: String, CodingKey {
        case slug, name, description, icon, color, archived, counts
        case isCurrent = "is_current"
        case total
        case defaultWorkdir = "default_workdir"
        case defaultWorkspaceKind = "default_workspace_kind"
        case projectID = "project_id"
        case projectName = "project_name"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let slug = container.decodeLossyString(forKey: .slug),
              !slug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            // A missing/blank slug must not be manufactured into the real
            // default board's identity: the lossy collection walkers skip
            // the element instead.
            throw DecodingError.dataCorrupted(DecodingError.Context(
                codingPath: decoder.codingPath, debugDescription: "board slug missing or blank"))
        }
        self.slug = slug
        name = try? container.decodeIfPresent(String.self, forKey: .name)
        description = try? container.decodeIfPresent(String.self, forKey: .description)
        isCurrent = try? container.decodeIfPresent(Bool.self, forKey: .isCurrent)
        total = container.decodeLossyInt(forKey: .total)
        defaultWorkdir = try? container.decodeIfPresent(String.self, forKey: .defaultWorkdir)
        defaultWorkspaceKind = try? container.decodeIfPresent(String.self, forKey: .defaultWorkspaceKind)
        projectID = try? container.decodeIfPresent(String.self, forKey: .projectID)
        projectName = try? container.decodeIfPresent(String.self, forKey: .projectName)
        icon = try? container.decodeIfPresent(String.self, forKey: .icon)
        color = try? container.decodeIfPresent(String.self, forKey: .color)
        archived = try? container.decodeIfPresent(Bool.self, forKey: .archived)
        counts = try? container.decodeIfPresent([String: Int].self, forKey: .counts)
    }

    init(slug: String, name: String? = nil, description: String? = nil, isCurrent: Bool? = nil, total: Int? = nil, defaultWorkdir: String? = nil, defaultWorkspaceKind: String? = nil, projectID: String? = nil, projectName: String? = nil, icon: String? = nil, color: String? = nil, archived: Bool? = nil, counts: [String: Int]? = nil) {
        self.slug = slug
        self.name = name
        self.description = description
        self.isCurrent = isCurrent
        self.total = total
        self.defaultWorkdir = defaultWorkdir
        self.defaultWorkspaceKind = defaultWorkspaceKind
        self.projectID = projectID
        self.projectName = projectName
        self.icon = icon
        self.color = color
        self.archived = archived
        self.counts = counts
    }
}

struct KanbanBoardsResponse: Codable, Equatable {
    var boards: [KanbanBoardMetadata]
    var current: String

    init(boards: [KanbanBoardMetadata] = [], current: String = "default") {
        self.boards = boards
        self.current = current
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        boards = container.decodeLossyArray(KanbanBoardMetadata.self, forKey: .boards)
        // A missing or blank current pointer doesn't cost the boards list.
        // It falls back to the board the server marks current, then to ""
        // (no board= on the request, so the server resolves its own), never
        // to a made-up "default" identity.
        let sent = container.decodeLossyString(forKey: .current)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        current = sent.flatMap { $0.isEmpty ? nil : $0 }
            ?? boards.first(where: { $0.isCurrent == true })?.slug
            ?? ""
    }
}

// MARK: - Detail collections

struct KanbanComment: Codable, Identifiable, Equatable {
    let id: String
    var taskID: String?
    var author: String
    var body: String
    var createdAt: Int?

    enum CodingKeys: String, CodingKey {
        case id
        case taskID = "task_id"
        case author, body
        case createdAt = "created_at"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = container.decodeLossyString(forKey: .id) ?? UUID().uuidString
        taskID = try? container.decodeIfPresent(String.self, forKey: .taskID)
        author = (try? container.decode(String.self, forKey: .author)) ?? "Hermes"
        body = (try? container.decode(String.self, forKey: .body)) ?? ""
        createdAt = container.decodeLossyInt(forKey: .createdAt)
    }
}

struct KanbanEvent: Codable, Identifiable, Equatable {
    let id: String
    var taskID: String?
    var kind: String
    var payload: AnyCodable?
    var createdAt: Int?
    var runID: String?

    init(id: String, taskID: String? = nil, kind: String, payload: AnyCodable? = nil, createdAt: Int? = nil, runID: String? = nil) {
        self.id = id
        self.taskID = taskID
        self.kind = kind
        self.payload = payload
        self.createdAt = createdAt
        self.runID = runID
    }

    enum CodingKeys: String, CodingKey {
        case id
        case taskID = "task_id"
        case kind, payload
        case createdAt = "created_at"
        case runID = "run_id"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = container.decodeLossyString(forKey: .id) ?? UUID().uuidString
        taskID = try? container.decodeIfPresent(String.self, forKey: .taskID)
        kind = (try? container.decode(String.self, forKey: .kind)) ?? "event"
        payload = try? container.decodeIfPresent(AnyCodable.self, forKey: .payload)
        createdAt = container.decodeLossyInt(forKey: .createdAt)
        runID = container.decodeLossyString(forKey: .runID)
    }
}

struct KanbanAttachment: Codable, Identifiable, Equatable {
    let id: String
    var taskID: String?
    var filename: String
    var contentType: String?
    var size: Int?
    var uploadedBy: String?
    var createdAt: Int?

    enum CodingKeys: String, CodingKey {
        case id
        case taskID = "task_id"
        case filename
        case contentType = "content_type"
        case size
        case uploadedBy = "uploaded_by"
        case createdAt = "created_at"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = container.decodeLossyString(forKey: .id) ?? UUID().uuidString
        taskID = try? container.decodeIfPresent(String.self, forKey: .taskID)
        filename = (try? container.decode(String.self, forKey: .filename)) ?? AppLocalization.string("Attachment", table: .tasks)
        contentType = try? container.decodeIfPresent(String.self, forKey: .contentType)
        size = container.decodeLossyInt(forKey: .size)
        uploadedBy = try? container.decodeIfPresent(String.self, forKey: .uploadedBy)
        createdAt = container.decodeLossyInt(forKey: .createdAt)
    }
}

struct KanbanRun: Codable, Identifiable, Equatable {
    let id: String
    var taskID: String?
    var profile: String?
    var stepKey: String?
    var status: String
    var outcome: String?
    var summary: String?
    var error: String?
    var metadata: AnyCodable?
    var workerPID: Int?
    var startedAt: Int?
    var endedAt: Int?

    enum CodingKeys: String, CodingKey {
        case id
        case taskID = "task_id"
        case profile
        case stepKey = "step_key"
        case status, outcome, summary, error, metadata
        case workerPID = "worker_pid"
        case startedAt = "started_at"
        case endedAt = "ended_at"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = container.decodeLossyString(forKey: .id) ?? UUID().uuidString
        taskID = container.decodeLossyString(forKey: .taskID)
        profile = try? container.decodeIfPresent(String.self, forKey: .profile)
        stepKey = try? container.decodeIfPresent(String.self, forKey: .stepKey)
        status = (try? container.decode(String.self, forKey: .status)) ?? "unknown"
        outcome = try? container.decodeIfPresent(String.self, forKey: .outcome)
        summary = try? container.decodeIfPresent(String.self, forKey: .summary)
        error = try? container.decodeIfPresent(String.self, forKey: .error)
        metadata = try? container.decodeIfPresent(AnyCodable.self, forKey: .metadata)
        workerPID = container.decodeLossyInt(forKey: .workerPID)
        startedAt = container.decodeLossyInt(forKey: .startedAt)
        endedAt = container.decodeLossyInt(forKey: .endedAt)
    }
}

struct KanbanTaskDetail: Codable, Equatable {
    var task: KanbanTask
    var comments: [KanbanComment]
    var events: [KanbanEvent]
    var attachments: [KanbanAttachment]
    var links: KanbanTaskLinks
    var childResults: [KanbanChildResult]
    var runs: [KanbanRun]
    /// The linked tasks as this same read saw them (Hermes' `link_tasks`:
    /// id, title, status), so a blocker's status matches the task's own.
    var linkTasks: [KanbanChildResult]

    init(task: KanbanTask, comments: [KanbanComment] = [], events: [KanbanEvent] = [], attachments: [KanbanAttachment] = [], links: KanbanTaskLinks = KanbanTaskLinks(), childResults: [KanbanChildResult] = [], runs: [KanbanRun] = [], linkTasks: [KanbanChildResult] = []) {
        self.task = task
        self.comments = comments
        self.events = events
        self.attachments = attachments
        self.links = links
        self.childResults = childResults
        self.runs = runs
        self.linkTasks = linkTasks
    }

    enum CodingKeys: String, CodingKey {
        case task, comments, events, attachments, links
        case childResults = "child_results"
        case runs
        case linkTasks = "link_tasks"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        task = (try? container.decode(KanbanTask.self, forKey: .task)) ?? KanbanTask(id: "", title: "Untitled task", status: "todo")
        comments = container.decodeLossyArray(KanbanComment.self, forKey: .comments)
        events = container.decodeLossyArray(KanbanEvent.self, forKey: .events)
        attachments = container.decodeLossyArray(KanbanAttachment.self, forKey: .attachments)
        links = (try? container.decode(KanbanTaskLinks.self, forKey: .links)) ?? KanbanTaskLinks()
        childResults = container.decodeLossyArray(KanbanChildResult.self, forKey: .childResults)
        runs = container.decodeLossyArray(KanbanRun.self, forKey: .runs)
        linkTasks = container.decodeLossyArray(KanbanChildResult.self, forKey: .linkTasks)
    }
}

struct KanbanTaskLinks: Codable, Equatable {
    var parents: [String]
    var children: [String]
    init(parents: [String] = [], children: [String] = []) {
        self.parents = parents
        self.children = children
    }
}

struct KanbanChildResult: Codable, Equatable, Identifiable {
    let id: String
    var title: String?
    var status: String?
    var latestSummary: String?
    var result: String?

    enum CodingKeys: String, CodingKey {
        case id, title, status
        case latestSummary = "latest_summary"
        case result
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = container.decodeLossyString(forKey: .id) ?? UUID().uuidString
        title = try? container.decodeIfPresent(String.self, forKey: .title)
        status = try? container.decodeIfPresent(String.self, forKey: .status)
        latestSummary = try? container.decodeIfPresent(String.self, forKey: .latestSummary)
        result = try? container.decodeIfPresent(String.self, forKey: .result)
    }
}

// MARK: - Auxiliary board data

struct KanbanProfile: Codable, Identifiable, Equatable {
    var name: String
    var isDefault: Bool
    var description: String
    var descriptionAuto: Bool
    var model: String?
    var provider: String?
    var skillCount: Int?
    var id: String { name }

    enum CodingKeys: String, CodingKey {
        case name
        case isDefault = "is_default"
        case description
        case descriptionAuto = "description_auto"
        case model, provider
        case skillCount = "skill_count"
    }
}

struct KanbanProject: Codable, Identifiable, Equatable {
    var id: String
    var slug: String
    var name: String
    var primaryPath: String?
    var icon: String?
    var color: String?

    enum CodingKeys: String, CodingKey {
        case id, slug, name, icon, color
        case primaryPath = "primary_path"
    }
}

struct KanbanOrchestrationSettings: Codable, Equatable {
    /// Backend default for auto_promote_children when config omits it
    /// (plugin_api.py GET /orchestration: bool(cfg.get("auto_promote_children", True))).
    static let defaultAutoPromoteChildren = true

    var orchestratorProfile: String
    var defaultAssignee: String
    var autoDecompose: Bool
    var autoPromoteChildren: Bool?
    var resolvedOrchestratorProfile: String
    var resolvedDefaultAssignee: String

    enum CodingKeys: String, CodingKey {
        case orchestratorProfile = "orchestrator_profile"
        case defaultAssignee = "default_assignee"
        case autoDecompose = "auto_decompose"
        case autoPromoteChildren = "auto_promote_children"
        case resolvedOrchestratorProfile = "resolved_orchestrator_profile"
        case resolvedDefaultAssignee = "resolved_default_assignee"
    }
}

struct KanbanTaskEstimate: Codable, Equatable {
    var ok: Bool
    var reason: String?
    var estimatedTokens: Int?
    var complexity: String?
    var rationale: String?
    var model: String?

    enum CodingKeys: String, CodingKey {
        case ok, reason
        case estimatedTokens = "est_tokens"
        case complexity, rationale, model
    }
}

struct KanbanWorkerLog: Codable, Equatable {
    var exists: Bool
    var sizeBytes: Int
    var content: String
    var truncated: Bool

    enum CodingKeys: String, CodingKey {
        case exists
        case sizeBytes = "size_bytes"
        case content, truncated
    }
}

// MARK: - Request bodies

struct KanbanCreateTaskRequest: Encodable, Equatable {
    var title: String
    var body: String?
    var assignee: String?
    var tenant: String?
    var priority: Int
    var workspaceKind: String
    var workspacePath: String?
    var parents: [String]
    var triage: Bool
    var idempotencyKey: String?
    var maxRuntimeSeconds: Int?
    var skills: [String]?
    var goalMode: Bool
    var goalMaxTurns: Int?
    var modelOverride: String?
    var providerOverride: String?
    var reasoningEffort: String?
    var projectID: String?

    enum CodingKeys: String, CodingKey {
        case title, body, assignee, tenant, priority
        case workspaceKind = "workspace_kind"
        case workspacePath = "workspace_path"
        case parents, triage
        case idempotencyKey = "idempotency_key"
        case maxRuntimeSeconds = "max_runtime_seconds"
        case skills
        case goalMode = "goal_mode"
        case goalMaxTurns = "goal_max_turns"
        case modelOverride = "model_override"
        case providerOverride = "provider_override"
        case reasoningEffort = "reasoning_effort"
        case projectID = "project_id"
    }

    init(title: String, body: String? = nil, assignee: String? = nil, tenant: String? = nil, priority: Int = 0, workspaceKind: String = "scratch", workspacePath: String? = nil, parents: [String] = [], triage: Bool = false, idempotencyKey: String? = nil, maxRuntimeSeconds: Int? = nil, skills: [String]? = nil, goalMode: Bool = false, goalMaxTurns: Int? = nil, modelOverride: String? = nil, providerOverride: String? = nil, reasoningEffort: String? = nil, projectID: String? = nil) {
        self.title = title
        self.body = body
        self.assignee = assignee
        self.tenant = tenant
        self.priority = priority
        self.workspaceKind = workspaceKind
        self.workspacePath = workspacePath
        self.parents = parents
        self.triage = triage
        self.idempotencyKey = idempotencyKey
        self.maxRuntimeSeconds = maxRuntimeSeconds
        self.skills = skills
        self.goalMode = goalMode
        self.goalMaxTurns = goalMaxTurns
        self.modelOverride = modelOverride
        self.providerOverride = providerOverride
        self.reasoningEffort = reasoningEffort
        self.projectID = projectID
    }
}

struct KanbanTaskPatch: Encodable, Equatable {
    var status: String?
    var assignee: String?
    var priority: Int?
    var title: String?
    var body: String?
    var result: String?
    var blockReason: String?
    var summary: String?
    var metadata: [String: AnyCodable]?
    var modelOverride: String?
    var providerOverride: String?
    var clearModelOverride: Bool
    var reasoningEffort: String?
    var clearReasoningEffort: Bool

    enum CodingKeys: String, CodingKey {
        case status, assignee, priority, title, body, result
        case blockReason = "block_reason"
        case summary, metadata
        case modelOverride = "model_override"
        case providerOverride = "provider_override"
        case clearModelOverride = "clear_model_override"
        case reasoningEffort = "reasoning_effort"
        case clearReasoningEffort = "clear_reasoning_effort"
    }

    init(status: String? = nil, assignee: String? = nil, priority: Int? = nil, title: String? = nil, body: String? = nil, result: String? = nil, blockReason: String? = nil, summary: String? = nil, metadata: [String: AnyCodable]? = nil, modelOverride: String? = nil, providerOverride: String? = nil, clearModelOverride: Bool = false, reasoningEffort: String? = nil, clearReasoningEffort: Bool = false) {
        self.status = status
        self.assignee = assignee
        self.priority = priority
        self.title = title
        self.body = body
        self.result = result
        self.blockReason = blockReason
        self.summary = summary
        self.metadata = metadata
        self.modelOverride = modelOverride
        self.providerOverride = providerOverride
        self.clearModelOverride = clearModelOverride
        self.reasoningEffort = reasoningEffort
        self.clearReasoningEffort = clearReasoningEffort
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(status, forKey: .status)
        try container.encodeIfPresent(assignee, forKey: .assignee)
        try container.encodeIfPresent(priority, forKey: .priority)
        try container.encodeIfPresent(title, forKey: .title)
        try container.encodeIfPresent(body, forKey: .body)
        try container.encodeIfPresent(result, forKey: .result)
        try container.encodeIfPresent(blockReason, forKey: .blockReason)
        try container.encodeIfPresent(summary, forKey: .summary)
        try container.encodeIfPresent(metadata, forKey: .metadata)
        try container.encodeIfPresent(modelOverride, forKey: .modelOverride)
        try container.encodeIfPresent(providerOverride, forKey: .providerOverride)
        if clearModelOverride { try container.encode(true, forKey: .clearModelOverride) }
        try container.encodeIfPresent(reasoningEffort, forKey: .reasoningEffort)
        if clearReasoningEffort { try container.encode(true, forKey: .clearReasoningEffort) }
    }

    var isEmpty: Bool {
        status == nil && assignee == nil && priority == nil && title == nil && body == nil && result == nil && blockReason == nil && summary == nil && metadata == nil && modelOverride == nil && providerOverride == nil && !clearModelOverride && reasoningEffort == nil && !clearReasoningEffort
    }
}

struct KanbanCommentRequest: Encodable {
    var author: String
    var body: String
}

struct KanbanReassignRequest: Encodable {
    var profile: String?
    var reclaimFirst: Bool
    var reason: String?
    enum CodingKeys: String, CodingKey {
        case profile
        case reclaimFirst = "reclaim_first"
        case reason
    }
}

struct KanbanReclaimRequest: Encodable {
    var reason: String?
}

struct KanbanCreateTaskResponse: Codable, Equatable {
    var task: KanbanTask?
    var warning: String?
}

struct KanbanMutationResponse: Codable, Equatable {
    var ok: Bool?
    var deleted: Bool?
    var taskID: String?
    enum CodingKeys: String, CodingKey {
        case ok, deleted
        case taskID = "task_id"
    }
}

struct KanbanProfilesResponse: Codable, Equatable { var profiles: [KanbanProfile] }
struct KanbanProjectsResponse: Codable, Equatable { var projects: [KanbanProject] }

// MARK: - Model options (per-task worker override catalog)

/// GET /api/plugins/kanban/model-options — the backend-curated provider/model
/// roster for per-task overrides (plugins/kanban/dashboard/plugin_api.py
/// `model_options`). Curated server-side so the picker can never offer a
/// provider:model pair a Hermes worker would refuse. Decoded tolerantly:
/// an unavailable inventory degrades to an empty list and the UI falls back
/// to free-text entry, and a provider row that isn't one drops alone.
struct KanbanModelOptionsResponse: Codable, Equatable {
    var providers: [KanbanModelProviderOption]

    init(providers: [KanbanModelProviderOption] = []) { self.providers = providers }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        providers = container.decodeLossyArray(KanbanModelProviderOption.self, forKey: .providers)
    }

    enum CodingKeys: String, CodingKey { case providers }
}

struct KanbanModelProviderOption: Codable, Equatable, Identifiable {
    var slug: String
    var label: String?
    var models: [String]

    var id: String { slug }
    var displayName: String {
        let resolved = label ?? slug
        return resolved.isEmpty ? slug : resolved
    }

    init(slug: String, label: String? = nil, models: [String] = []) {
        self.slug = slug
        self.label = label
        self.models = models
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        slug = container.decodeLossyString(forKey: .slug) ?? ""
        label = try? container.decodeIfPresent(String.self, forKey: .label)
        let rawModels = (try? container.decodeIfPresent([String].self, forKey: .models)) ?? []
        models = rawModels.filter { !$0.isEmpty }
    }

    enum CodingKeys: String, CodingKey { case slug, label, models }
}

// MARK: - V3A: Orchestration mutation + triage action contracts
//
// Wire fidelity audited against NousResearch/hermes-agent @ fd760435c
// (see docs/KANBAN_V3A_AUDIT.md):
// - "" is the wire encoding of "Default"/inherit for the orchestration
//   profile pickers — never a Conduit-specific sentinel.
// - Specify/Decompose return HTTP 200 even on semantic failure; the client
//   must inspect ok / reason (plugin_api.py specify/decompose docs).

/// Partial body for PUT /orchestration. Only present fields are written;
/// "" clears an override so the server falls back to the active default
/// profile. Every field is optional BY DESIGN (nil = not sent).
struct KanbanOrchestrationPatch: Encodable, Equatable {
    var orchestratorProfile: String?
    var defaultAssignee: String?
    var autoDecompose: Bool?
    var autoPromoteChildren: Bool?

    enum CodingKeys: String, CodingKey {
        case orchestratorProfile = "orchestrator_profile"
        case defaultAssignee = "default_assignee"
        case autoDecompose = "auto_decompose"
        case autoPromoteChildren = "auto_promote_children"
    }

    init(
        orchestratorProfile: String? = nil,
        defaultAssignee: String? = nil,
        autoDecompose: Bool? = nil,
        autoPromoteChildren: Bool? = nil
    ) {
        self.orchestratorProfile = orchestratorProfile
        self.defaultAssignee = defaultAssignee
        self.autoDecompose = autoDecompose
        self.autoPromoteChildren = autoPromoteChildren
    }

    var isEmpty: Bool {
        orchestratorProfile == nil && defaultAssignee == nil
            && autoDecompose == nil && autoPromoteChildren == nil
    }
}

/// POST /tasks/{id}/specify response. ok:false is a SEMANTIC failure that
/// still rides an HTTP 200 — the backend deliberately reports it as a normal
/// body so the UI can render reason inline and retry without reloading.
struct KanbanSpecifyResponse: Codable, Equatable {
    var ok: Bool
    var taskID: String
    var reason: String?
    var newTitle: String?

    enum CodingKeys: String, CodingKey {
        case ok, reason
        case taskID = "task_id"
        case newTitle = "new_title"
    }

    init(ok: Bool, taskID: String, reason: String? = nil, newTitle: String? = nil) {
        self.ok = ok
        self.taskID = taskID
        self.reason = reason
        self.newTitle = newTitle
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ok = (try? container.decode(Bool.self, forKey: .ok)) ?? false
        taskID = container.decodeLossyString(forKey: .taskID) ?? ""
        reason = try? container.decodeIfPresent(String.self, forKey: .reason)
        newTitle = try? container.decodeIfPresent(String.self, forKey: .newTitle)
    }
}

/// POST /tasks/{id}/decompose response. Same HTTP-200-bears-semantic-failure
/// contract as Specify. child_ids is NOT authoritative board state — it is
/// the list of created children (in creation order); Conduit reconciles by
/// reloading the board and the current/root task.
struct KanbanDecomposeResponse: Codable, Equatable {
    var ok: Bool
    var taskID: String
    var reason: String?
    var fanout: Bool
    var childIDs: [String]
    var newTitle: String?

    enum CodingKeys: String, CodingKey {
        case ok, reason, fanout
        case taskID = "task_id"
        case childIDs = "child_ids"
        case newTitle = "new_title"
    }

    init(ok: Bool, taskID: String, reason: String? = nil, fanout: Bool = false, childIDs: [String] = [], newTitle: String? = nil) {
        self.ok = ok
        self.taskID = taskID
        self.reason = reason
        self.fanout = fanout
        self.childIDs = childIDs
        self.newTitle = newTitle
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ok = (try? container.decode(Bool.self, forKey: .ok)) ?? false
        taskID = container.decodeLossyString(forKey: .taskID) ?? ""
        reason = try? container.decodeIfPresent(String.self, forKey: .reason)
        fanout = (try? container.decode(Bool.self, forKey: .fanout)) ?? false
        childIDs = (try? container.decodeIfPresent([String].self, forKey: .childIDs)) ?? []
        newTitle = try? container.decodeIfPresent(String.self, forKey: .newTitle)
    }
}

/// POST /profiles/{name}/describe-auto response. A non-ok outcome is NOT an
/// HTTP error either (e.g. "no auxiliary client configured") — the editor
/// renders reason inline.
struct KanbanAutoDescribeResponse: Codable, Equatable {
    var ok: Bool
    var profile: String
    var reason: String?
    var description: String?

    enum CodingKeys: String, CodingKey {
        case ok, reason, profile, description
    }

    init(ok: Bool, profile: String, reason: String? = nil, description: String? = nil) {
        self.ok = ok
        self.profile = profile
        self.reason = reason
        self.description = description
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ok = (try? container.decode(Bool.self, forKey: .ok)) ?? false
        profile = container.decodeLossyString(forKey: .profile) ?? ""
        reason = try? container.decodeIfPresent(String.self, forKey: .reason)
        description = try? container.decodeIfPresent(String.self, forKey: .description)
    }
}

// MARK: - V3B: Board administration wire contracts
//
// Audited at NousResearch/hermes-agent f293e7206 (docs/KANBAN_V3B_AUDIT.md):
// - POST /boards is IDEMPOTENT on slug collision (returns existing metadata;
//   the response carries no created flag - Conduit never fabricates one).
// - Tri-state PATCH: omitted = leave unchanged, "" = clear, value = set.
// - switch is sent explicitly false; Conduit never mutates the server-wide
//   current-board pointer (POST /boards/{slug}/switch is never called).

/// POST /boards body. slug is validated upstream (lowercase alphanumeric,
/// 1-64 chars, hyphens/underscores allowed after the first char). project_id
/// accepts an id or slug and mirrors the project's primary repo into
/// default_workdir unless default_workdir is passed explicitly. switch is
/// ALWAYS false from Conduit.
struct KanbanCreateBoardRequest: Encodable, Equatable {
    var slug: String
    var name: String?
    var description: String?
    var icon: String?
    var color: String?
    var defaultWorkdir: String?
    var projectID: String?
    /// Compile-time-enforced: Conduit NEVER asks the server to switch its
    /// current-board pointer; selection after create is Conduit-local.
    let switchRequested: Bool

    enum CodingKeys: String, CodingKey {
        case slug, name, description, icon, color
        case defaultWorkdir = "default_workdir"
        case projectID = "project_id"
        case switchRequested = "switch"
    }

    init(
        slug: String,
        name: String? = nil,
        description: String? = nil,
        icon: String? = nil,
        color: String? = nil,
        defaultWorkdir: String? = nil,
        projectID: String? = nil,
        switchRequested: Bool = false
    ) {
        self.slug = slug
        self.name = name
        self.description = description
        self.icon = icon
        self.color = color
        self.defaultWorkdir = defaultWorkdir
        self.projectID = projectID
        self.switchRequested = switchRequested
    }
}

/// PATCH /boards/{slug} body. nil = field omitted (leave unchanged);
/// "" = clear the field (default_workdir / project_id); value = set
/// (empty strings NEVER leak from Swift optionals as clears).
struct KanbanUpdateBoardPatch: Encodable, Equatable {
    var name: String?
    var description: String?
    var icon: String?
    var color: String?
    var defaultWorkdir: String?
    var projectID: String?

    enum CodingKeys: String, CodingKey {
        case name, description, icon, color
        case defaultWorkdir = "default_workdir"
        case projectID = "project_id"
    }

    init(
        name: String? = nil,
        description: String? = nil,
        icon: String? = nil,
        color: String? = nil,
        defaultWorkdir: String? = nil,
        projectID: String? = nil
    ) {
        self.name = name
        self.description = description
        self.icon = icon
        self.color = color
        self.defaultWorkdir = defaultWorkdir
        self.projectID = projectID
    }

    var isEmpty: Bool {
        name == nil && description == nil && icon == nil && color == nil
            && defaultWorkdir == nil && projectID == nil
    }
}

/// DELETE /boards/{slug} result (archive default; hard-delete never sent).
struct KanbanDeleteBoardResult: Codable, Equatable {
    var action: String?
    var slug: String?
    var newPath: String?

    enum CodingKeys: String, CodingKey {
        case action, slug
        case newPath = "new_path"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        action = try? container.decodeIfPresent(String.self, forKey: .action)
        slug = try? container.decodeIfPresent(String.self, forKey: .slug)
        newPath = try? container.decodeIfPresent(String.self, forKey: .newPath)
    }
}

// MARK: - V3C: Bulk operations wire contracts
//
// Audited at NousResearch/hermes-agent 2eaa86311 (docs/KANBAN_V3C_AUDIT.md):
// POST /tasks/bulk iterates IDs independently (one task failing never aborts
// siblings) and returns {results: [{id, ok, error?}]} - reconcile strictly by
// ID. Bulk priority is a plain unbound integer upstream (same semantics as
// single-task priority). Bulk Delete has NO backend route: Conduit fans out
// one DELETE /tasks/{id} per selected ID (Desktop parity).

/// Conduit's narrow V3C request: ONLY the fields V3C exposes. Backend fields
/// like model/provider/reasoning/result/summary/metadata overrides are
/// intentionally not modeled.
struct KanbanBulkTaskRequest: Encodable, Equatable {
    var ids: [String]
    var status: String?
    var assignee: String?
    var priority: Int?
    var archive: Bool?
    var reclaimFirst: Bool?

    enum CodingKeys: String, CodingKey {
        case ids, status, assignee, priority, archive
        case reclaimFirst = "reclaim_first"
    }

    init(
        ids: [String],
        status: String? = nil,
        assignee: String? = nil,
        priority: Int? = nil,
        archive: Bool? = nil,
        reclaimFirst: Bool? = nil
    ) {
        self.ids = ids
        self.status = status
        self.assignee = assignee
        self.priority = priority
        self.archive = archive
        self.reclaimFirst = reclaimFirst
    }
}

/// One per-ID outcome from /tasks/bulk (or a fan-out delete). Required fields:
/// id + ok. Tolerant decode: unknown fields ignored; hostile values fail safe.
struct KanbanBulkTaskResult: Decodable, Equatable {
    var id: String
    var ok: Bool
    var error: String?

    enum CodingKeys: String, CodingKey { case id, ok, error }

    init(id: String, ok: Bool, error: String? = nil) {
        self.id = id
        self.ok = ok
        self.error = error
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = container.decodeLossyString(forKey: .id) ?? ""
        ok = (try? container.decode(Bool.self, forKey: .ok)) ?? false
        error = try? container.decodeIfPresent(String.self, forKey: .error)
    }
}

struct KanbanBulkTaskResponse: Decodable, Equatable {
    var results: [KanbanBulkTaskResult]

    init(results: [KanbanBulkTaskResult] = []) {
        self.results = results
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        results = (try? container.decodeIfPresent([KanbanBulkTaskResult].self, forKey: .results)) ?? []
    }

    enum CodingKeys: String, CodingKey { case results }
}

/// Reconciliation outcome surfaced to the UI: succeeded IDs vs per-ID
/// failures. Never derived from a global "request failed" flag.
struct KanbanBulkOperationOutcome: Equatable {
    let succeededIDs: [String]
    let failures: [KanbanBulkFailure]
}

struct KanbanBulkFailure: Equatable {
    let id: String
    let reason: String
}

// MARK: - V3D: Live event wire contracts (invalidation only)
//
// Audited at NousResearch/hermes-agent 4a3e5c409 (docs/KANBAN_V3D_AUDIT.md):
// frames are {"events":[{id, task_id, run_id, kind, payload, created_at}],
// "cursor":N}. Conduit decodes ONLY what invalidation needs (id + task_id);
// kind/payload/run_id/created_at are deliberately NOT modeled - REST is the
// sole authority and unknown future event kinds must invalidate without a
// Conduit update.

struct KanbanLiveEvent: Decodable, Equatable {
    /// Malformed/missing ids decode to nil and never crash the stream loop.
    var id: Int?
    /// Blank/missing task IDs still count for board invalidation but never
    /// touch a detail surface.
    var taskID: String?

    enum CodingKeys: String, CodingKey {
        case id
        case taskID = "task_id"
    }

    init(id: Int? = nil, taskID: String? = nil) {
        self.id = id
        self.taskID = taskID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? container.decodeIfPresent(Int.self, forKey: .id)) ?? nil
        taskID = (try? container.decodeIfPresent(String.self, forKey: .taskID)) ?? nil
    }
}

struct KanbanEventFrame: Decodable, Equatable {
    var events: [KanbanLiveEvent]
    var cursor: Int?

    init(events: [KanbanLiveEvent] = [], cursor: Int? = nil) {
        self.events = events
        self.cursor = cursor
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Per-element tolerance with GUARANTEED ADVANCEMENT (V3D correction
        // pass): a failed element decode must CONSUME that slot - otherwise
        // the walk re-reads the same malformed element forever, silently
        // skipping every later valid event while the cursor still advances
        // past them. AnyCodable accepts any JSON value, so it always
        // consumes; KanbanLiveEvent's own decoder never throws for object
        // elements.
        var decoded: [KanbanLiveEvent] = []
        if var nested = try? container.nestedUnkeyedContainer(forKey: .events) {
            let total = nested.count ?? 0
            for _ in 0..<total {
                if let event = try? nested.decode(KanbanLiveEvent.self) {
                    decoded.append(event)
                } else {
                    _ = try? nested.decode(AnyCodable.self)
                }
            }
        }
        events = decoded
        cursor = (try? container.decodeIfPresent(Int.self, forKey: .cursor)) ?? nil
    }

    enum CodingKeys: String, CodingKey { case events, cursor }
}
