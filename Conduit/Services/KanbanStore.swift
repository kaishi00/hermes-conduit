import AVFoundation
import Foundation
import Observation
import SwiftUI

/// Immutable capture of everything a mutation needs. Captured BEFORE the first
/// suspension point so a concurrent board/server switch can never splice a
/// new board slug (or a different backend) into an in-flight write.
struct KanbanOperationContext {
    let service: KanbanService
    let boardSlug: String?
    let configurationGeneration: Int
}

/// Immutable board/server ownership of the currently loaded snapshot: the
/// loaded board slug plus the configuration generation that produced it.
/// Destructive confirmations staged on one context (e.g. a pending card
/// delete) must match this stamp EXACTLY before executing — a task id alone
/// is never an ownership token, because ids can collide across independent
/// boards/servers.
struct KanbanBoardContextStamp: Equatable {
    let boardSlug: String
    let configurationGeneration: Int
}

@MainActor
@Observable
final class KanbanStore {
    static let selectedBoardKey = "conduit.kanbanBoardSlug"

    private(set) var boards: [KanbanBoardMetadata] = []
    private(set) var currentServerBoardSlug = "default"
    private(set) var board: KanbanBoard?
    private(set) var profiles: [KanbanProfile] = []
    private(set) var projects: [KanbanProject] = []
    private(set) var orchestration: KanbanOrchestrationSettings?
    private(set) var selectedBoardSlug = ""
    /// Board identity of the snapshot currently on screen. Set ONLY when a
    /// load completes for the generation that is still current; mutations
    /// always target this value so a displayed card can never be written to a
    /// different board than the one it was read from.
    private(set) var loadedBoardSlug: String?
    /// Hermes listed the boards since the store was pointed at this
    /// dashboard: its answers, not the kept ones, are on screen.
    private var boardsAnswered = false
    /// Told each time Hermes lists the boards, never for the kept ones.
    @ObservationIgnored var onBoardsRead: (([KanbanBoardMetadata]) -> Void)?
    private(set) var isLoading = false
    private(set) var isMutating = false
    private(set) var errorMessage: String?
    private(set) var mutationErrorMessage: String?
    /// V3D: latest coalesced live-event invalidation (published only after a
    /// REFRESHED board reload so detail surfaces act on fresh REST state).
    private(set) var liveInvalidation: KanbanEventInvalidation?
    /// The board's live event stream is connected: polls are a backstop.
    private(set) var liveStreamConnected = false

    private let defaults: UserDefaults
    private let makeService: @MainActor (any DashboardJSONRequester) -> KanbanService
    @ObservationIgnored private var service: KanbanService?
    @ObservationIgnored private var requesterID: ObjectIdentifier?
    @ObservationIgnored private var serverIdentity = ""
    @ObservationIgnored private var persistenceKey: String?
    /// Where the board's answers are kept on this dashboard (#1533).
    @ObservationIgnored private var answers: KeptAnswers?
    @ObservationIgnored private var loadGeneration = 0
    /// Bumped on every configure(); captured by mutations so post-mutation
    /// refreshes and UI-state writes from an old server/board context are
    /// discarded.
    private var configurationGeneration = 0
    /// Generation of the mutation that currently owns isMutating/
    /// mutationErrorMessage. Nil when no live operation owns the UI; configure()
    /// clears it immediately so a stale server's completion becomes inert.
    @ObservationIgnored private var activeMutationGeneration: Int?

    /// The current configuration generation, captured BEFORE a suspension so a
    /// completion can prove it still belongs to the current server/board
    /// context (store-level UI-inertness for view-local state writing).
    var currentConfigurationGeneration: Int { configurationGeneration }

    /// True while a captured generation is still the store's current
    /// configuration generation - the ownership check for view-local
    /// completions (sheets/editors) that must stay UI-inert after configure().
    func isCurrentConfiguration(_ generation: Int) -> Bool {
        configurationGeneration == generation
    }

    /// False for a store that opens one task over another screen (a chat's
    /// Kanban task, a far Pulse card's): the board it loads for that task
    /// is never kept as the Tasks page's pick.
    @ObservationIgnored private let keepsBoardPick: Bool

    init(
        defaults: UserDefaults = .standard,
        serviceFactory: ((any DashboardJSONRequester) -> KanbanService)? = nil,
        keepsBoardPick: Bool = true
    ) {
        self.defaults = defaults
        self.makeService = serviceFactory ?? { KanbanService(requester: $0) }
        self.keepsBoardPick = keepsBoardPick
    }

    var effectiveBoardSlug: String? {
        selectedBoardSlug.isEmpty ? nil : selectedBoardSlug
    }

    /// The board identity the selection currently resolves to ("Server
    /// current" collapses onto the server-reported current board).
    var resolvedSelectedBoardSlug: String {
        selectedBoardSlug.isEmpty ? currentServerBoardSlug : selectedBoardSlug
    }

    /// True when the on-screen snapshot belongs to the currently selected
    /// board. During navigation the stale snapshot stays visible but must be
    /// non-actionable: mutations are rejected in the store and the view
    /// disables creation/moves/deletes until the new board finishes loading.
    var isSelectedSnapshotLoaded: Bool {
        loadedBoardSlug == resolvedSelectedBoardSlug
    }

    /// The board an open task belongs to: the loaded one, or the one picked
    /// while no snapshot is loaded (a kept board showing as a switch loads,
    /// or a configure reset). The sheet and its reads compare it.
    var openTaskBoardSlug: String {
        loadedBoardSlug ?? resolvedSelectedBoardSlug
    }

    /// The task sheet on screen now (its own presentation id, so a reopened
    /// task or another task's sheet differs), or nil once it closed (a board
    /// change, or the person swiped it away). The sheet keeps it; a two-step
    /// action that outlives its sheet reads it to report on the board.
    private(set) var presentedTaskSheet: UUID?

    /// The task sheet `presentation` is on screen.
    func taskSheetAppeared(_ presentation: UUID) {
        presentedTaskSheet = presentation
    }

    /// The task sheet `presentation` went: forgotten only if no other
    /// sheet took its place meanwhile.
    func taskSheetDisappeared(_ presentation: UUID) {
        if presentedTaskSheet == presentation { presentedTaskSheet = nil }
    }

    /// Stamp of the board/server context that currently owns mutations, or
    /// nil while no snapshot is loaded. Staged destructive confirmations
    /// capture this at STAGE time and must match it again at CONFIRM time;
    /// any board or server switch (different slug, or a configure() that
    /// bumps the generation) invalidates the staged request fail-closed.
    /// Note the generation deliberately does NOT change on reloads, polls,
    /// or board selections — only configure() moves it (and configure()
    /// early-returns for an identical requester+URL, matching the mutation
    /// ownership model; do not "fix" the counter into every reload).
    var loadedContextStamp: KanbanBoardContextStamp? {
        guard let loadedBoardSlug else { return nil }
        return KanbanBoardContextStamp(boardSlug: loadedBoardSlug, configurationGeneration: configurationGeneration)
    }

    var selectedBoardMetadata: KanbanBoardMetadata? {
        let slug = selectedBoardSlug.isEmpty ? currentServerBoardSlug : selectedBoardSlug
        return boards.first(where: { $0.slug == slug })
    }

    /// Board selection is scoped to the dashboard SERVER identity only.
    /// Hermes Kanban is a shared, cross-profile coordination primitive anchored
    /// at the shared Hermes root (kanban_db.py resolves profiles back through
    /// get_default_hermes_root()), so profiles on one dashboard intentionally
    /// see the same boards - there is nothing profile-scoped to persist. Two
    /// different dashboards (roots) never share a selection.
    static func scopedBoardKey(serverIdentity: String) -> String {
        // Normalize exactly like configure() so equivalent URLs share a key.
        let normalized = serverIdentity.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return selectedBoardKey + "." + scopeToken(normalized)
    }

    /// Points the store at a dashboard's board, and shows what it showed
    /// last time there, kept in `answers` (#1533): offline too, with no
    /// requester, for the dashboard `serverIdentity` names.
    func configure(requester: (any DashboardJSONRequester)?, serverIdentity: String = "", answers: KeptAnswers? = nil) {
        let normalizedServer = serverIdentity.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let identity = requester.map { ObjectIdentifier($0) }
        if requesterID == identity && self.serverIdentity == normalizedServer {
            // The same board, whose answers may name its dashboard only now
            // (one just registered): what they kept shows until Hermes
            // answers.
            service?.answers = answers
            self.answers = answers
            if !boardsAnswered { showKept() }
            return
        }

        // Invalidate any cancelled load or in-flight mutation from the
        // previous bridge/server. Their completions must not repopulate this
        // store, touch its UI mutation state, or trigger refreshes after the
        // data source changes.
        configurationGeneration += 1
        loadGeneration += 1
        isLoading = false
        endActiveMutationOwnership()
        loadedBoardSlug = nil
        boardsAnswered = false

        service = requester.map { makeService($0) }
        service?.answers = answers
        self.answers = answers
        requesterID = identity
        self.serverIdentity = normalizedServer
        let scopedKey = Self.scopedBoardKey(serverIdentity: normalizedServer)
        persistenceKey = keepsBoardPick ? scopedKey : nil
        selectedBoardSlug = defaults.string(forKey: scopedKey) ?? ""

        // One-time migration for the pre-scoped key.
        if keepsBoardPick, requester != nil, selectedBoardSlug.isEmpty, let legacy = defaults.string(forKey: Self.selectedBoardKey) {
            selectedBoardSlug = legacy
            defaults.set(legacy, forKey: scopedKey)
            defaults.removeObject(forKey: Self.selectedBoardKey)
        }

        board = nil
        boards = []
        profiles = []
        projects = []
        orchestration = nil
        currentServerBoardSlug = "default"
        errorMessage = nil
        mutationErrorMessage = nil
        showKept()
    }

    /// The board's kept answers, shown until Hermes answers. No load set
    /// `loadedBoardSlug` for them, so nothing on them is actionable. Shown
    /// again, they redraw nothing.
    private func showKept() {
        guard let answers else { return }
        if let kept = KanbanService.kept(KanbanBoardsResponse.self, from: answers.kept(KanbanService.KeptRoute.boards)) {
            setIfChanged(\.boards, kept.boards)
            setIfChanged(\.currentServerBoardSlug, kept.current)
        }
        setIfChanged(\.board, keptBoard(resolvedSelectedBoardSlug))
        setIfChanged(\.profiles, KanbanService.kept(KanbanProfilesResponse.self, from: answers.kept(KanbanService.KeptRoute.profiles))?.profiles ?? [])
        setIfChanged(\.projects, KanbanService.kept(KanbanProjectsResponse.self, from: answers.kept(KanbanService.KeptRoute.projects))?.projects ?? [])
        setIfChanged(\.orchestration, KanbanService.kept(KanbanOrchestrationSettings.self, from: answers.kept(KanbanService.KeptRoute.orchestration)))
    }

    private func keptBoard(_ slug: String) -> KanbanBoard? {
        answers.flatMap { KanbanService.kept(KanbanBoard.self, from: $0.kept(KanbanService.KeptRoute.board(slug))) }
    }

    /// `superseding: true` lets an explicit user navigation (board selection)
    /// invalidate and outrun an in-flight background poll. The stale load's
    /// completion is discarded by the generation checks below.
    func reload(includeArchived: Bool = false, superseding: Bool = false) async {
        if !superseding && isLoading { return }
        loadGeneration += 1
        let generation = loadGeneration
        guard let service else {
            // Said over a kept board too, which can't be changed offline.
            setIfChanged(\.errorMessage, AppLocalization.string("Connect to a Hermes dashboard to use Kanban.", table: .tasks))
            return
        }

        // Freeze nothing yet: the concrete slug can only be known after
        // /boards returns and invalid-selection validation runs, so the fetch
        // below always carries an explicit ?board= that matches what we record.
        isLoading = true
        // An explicit switch starts a new context, so the last one's error
        // goes now. A background poll keeps it until a load succeeds.
        if superseding { setIfChanged(\.errorMessage, nil) }
        defer {
            if generation == loadGeneration { isLoading = false }
        }

        do {
            do {
                try await loadOnce(service: service, generation: generation, includeArchived: includeArchived)
            } catch let error where board == nil && generation == loadGeneration && DashboardTicketBridgeError.isTransient(error) {
                // Nothing to show yet: one read Hermes dropped or answered
                // late asks once more before the board says it failed, as
                // Voice settings' config read does (issue 2719). Loading
                // stays on meanwhile, so the poll doesn't read too.
                try await Task.sleep(for: Self.firstLoadRetryDelay)
                guard generation == loadGeneration else { return }
                try await loadOnce(service: service, generation: generation, includeArchived: includeArchived)
            }
        } catch is CancellationError {
            return
        } catch {
            guard generation == loadGeneration else { return }
            // Keep the last successful board visible during refresh failures.
            // A failure that persists reads the same each poll.
            setIfChanged(\.errorMessage, UserFacingError.message(for: error))
        }
    }

    /// How long a first load that failed in transit waits before asking
    /// again (issue 2719); the open task's first read waits as long. Only
    /// tests change it.
    static var firstLoadRetryDelay: Duration = .seconds(1)

    /// One read of the boards, then the board picked with its profiles,
    /// projects and orchestration. A stale generation commits nothing.
    private func loadOnce(service: KanbanService, generation: Int, includeArchived: Bool) async throws {
        let boardResponse = try await service.fetchBoards()
        guard generation == loadGeneration else { return }

        setIfChanged(\.boards, boardResponse.boards)
        setIfChanged(\.currentServerBoardSlug, boardResponse.current)
        boardsAnswered = true
        onBoardsRead?(boardResponse.boards)

        if !selectedBoardSlug.isEmpty && !boards.contains(where: { $0.slug == selectedBoardSlug }) {
            selectedBoardSlug = ""
            if let persistenceKey { defaults.removeObject(forKey: persistenceKey) }
        }

        // Pin ONE concrete identity for this load. An omitted board=
        // would let the backend resolve "current" independently at GET
        // /board time, so loadedBoardSlug could drift from what was truly
        // fetched if another client moved the pointer in between.
        let resolvedSlug = selectedBoardSlug.isEmpty ? boardResponse.current : selectedBoardSlug

        async let loadedBoard = service.fetchBoard(slug: resolvedSlug, includeArchived: includeArchived)
        async let loadedProfiles = try? service.fetchProfiles()
        async let loadedProjects = try? service.fetchProjects()
        async let loadedOrchestration = try? service.fetchOrchestration()

        let resolvedBoard = try await loadedBoard
        let resolvedProfiles = await loadedProfiles
        let resolvedProjects = await loadedProjects
        let resolvedOrchestration = await loadedOrchestration
        guard generation == loadGeneration else { return }

        // A poll usually brings back the same snapshot; only what changed
        // is written, since every write redraws the board.
        setIfChanged(\.board, resolvedBoard)
        // Exactly the slug used in GET /board?board=... above.
        setIfChanged(\.loadedBoardSlug, resolvedSlug)
        if let resolvedProfiles { setIfChanged(\.profiles, resolvedProfiles) }
        if let resolvedProjects { setIfChanged(\.projects, resolvedProjects) }
        if let resolvedOrchestration { setIfChanged(\.orchestration, resolvedOrchestration) }
        // Cleared on success rather than as the load starts: a failure
        // that persists keeps its banner steady between polls instead of
        // blinking off and on.
        setIfChanged(\.errorMessage, nil)
    }

    /// A write notifies observers even when the value is equal, so a
    /// background reload writes only the values that changed.
    private func setIfChanged<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<KanbanStore, Value>, _ value: Value) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }

    func poll(includeArchived: Bool = false) async {
        guard !isMutating, !isLoading else { return }
        await reload(includeArchived: includeArchived)
    }

    func selectBoard(slug: String, includeArchived: Bool = false) async {
        selectedBoardSlug = slug
        if slug.isEmpty {
            if let persistenceKey { defaults.removeObject(forKey: persistenceKey) }
        } else if let persistenceKey {
            defaults.set(slug, forKey: persistenceKey)
        }
        // The board picked shows what it showed last time while it loads,
        // rather than the last board's cards (archived tasks aren't kept).
        if !includeArchived, resolvedSelectedBoardSlug != loadedBoardSlug, let kept = keptBoard(resolvedSelectedBoardSlug) {
            loadedBoardSlug = nil
            setIfChanged(\.board, kept)
        }
        // Explicit navigation supersedes any in-flight poll so the displayed
        // snapshot converges on the selection instead of racing it.
        await reload(includeArchived: includeArchived, superseding: true)
    }

    func refresh(includeArchived: Bool = false) async {
        guard !isMutating else { return }
        await reload(includeArchived: includeArchived)
    }

    func fetchTaskDetail(id: String) async throws -> KanbanTaskDetail {
        guard let service else { throw KanbanServiceError.invalidResponse(AppLocalization.string("Kanban is not connected.", table: .tasks)) }
        return try await service.fetchTask(id: id, board: loadedBoardSlug ?? effectiveBoardSlug)
    }

    /// The board holding task `id`, and the task: the loaded board first,
    /// then the others, since a Pulse card names a task, not its board.
    /// Nil when no board has it. One board's failure (anything but its
    /// 404) doesn't stop the search, but when no board has the task the
    /// first failure is thrown, so a lost connection doesn't read as a
    /// missing task. A board the caller named that fails (anything but its
    /// 404) throws at once: another board's task with the same id isn't it.
    func findTask(id: String, onBoard named: String? = nil) async throws -> (board: String, task: KanbanTask)? {
        guard let service else { throw KanbanServiceError.invalidResponse(AppLocalization.string("Kanban is not connected.", table: .tasks)) }
        var order = KanbanStore.findOrder(named: named, loaded: loadedBoardSlug ?? resolvedSelectedBoardSlug, boards: boards.map(\.slug))
        var failure: Error?
        while !order.isEmpty {
            let slug = order.removeFirst()
            do {
                return (slug, try await service.fetchTask(id: id, board: slug).task)
            } catch DashboardTicketBridgeError.http(let status, let detail)
                        where status == 404 && !DashboardTicketBridgeError.isPluginOffDetail(detail) {
                continue  // not on this board (a profile that turned Kanban off says so below)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if let named, slug == named { throw error }
                if failure == nil { failure = error }
            }
        }
        if let failure { throw failure }
        return nil
    }

    /// The boards a task id is looked for on: the one the caller named,
    /// then the loaded one, then the rest (#3380).
    nonisolated static func findOrder(named: String?, loaded: String, boards: [String]) -> [String] {
        var order: [String] = []
        if let named, !named.isEmpty { order.append(named) }
        for slug in [loaded] + boards where !order.contains(slug) { order.append(slug) }
        return order
    }

    func fetchTaskLog(id: String, tailBytes: Int = 16_384) async throws -> KanbanWorkerLog {
        guard let service else { throw KanbanServiceError.invalidResponse(AppLocalization.string("Kanban is not connected.", table: .tasks)) }
        return try await service.fetchTaskLog(id: id, board: loadedBoardSlug ?? effectiveBoardSlug, tailBytes: tailBytes)
    }

    /// Downloads a task attachment into the preview staging folder; the
    /// caller hands it to `MediaPreviewPresenter`, which removes it.
    func downloadAttachment(_ attachment: KanbanAttachment) async throws -> DashboardDownloadedFile {
        guard let service else { throw KanbanServiceError.invalidResponse(AppLocalization.string("Kanban is not connected.", table: .tasks)) }
        return try await service.downloadAttachment(
            attachment,
            board: loadedBoardSlug ?? effectiveBoardSlug,
            into: MediaPreviewPresenter.shared.stagingDirectory
        )
    }

    /// A video or sound attachment playing as it arrives; nil when it
    /// doesn't stream (the caller downloads it).
    func streamAttachment(_ attachment: KanbanAttachment) async -> AVURLAsset? {
        guard let service else { return nil }
        return try? await service.streamAttachment(attachment, board: loadedBoardSlug ?? effectiveBoardSlug)
    }

    /// Provider/model roster for the per-task override picker. Read-only
    /// auxiliary data: failures are surfaced to the caller (the picker falls
    /// back to free-text entry) but never touch board state.
    func fetchModelOptions() async throws -> [KanbanModelProviderOption] {
        guard let service else { throw KanbanServiceError.invalidResponse(AppLocalization.string("Kanban is not connected.", table: .tasks)) }
        return try await service.fetchModelOptions()
    }

    /// The models of the profile that runs a task, for the reasoning levels
    /// each takes; none when they can't be read, and the picker then offers
    /// every level.
    func modelProviders(of profile: String) async -> [ProviderInfo] {
        (try? await service?.fetchModelProviders(profile: profile)) ?? []
    }

    /// The roster the override picker listed last time on this dashboard,
    /// or nil (#1533).
    func keptModelOptions() -> [KanbanModelProviderOption]? {
        answers.flatMap { KanbanService.kept(KanbanModelOptionsResponse.self, from: $0.kept(KanbanService.KeptRoute.modelOptions)) }
            .map(KanbanService.offerable)
    }

    @discardableResult
    func createTask(
        _ request: KanbanCreateTaskRequest,
        initialStatus: String? = nil,
        expectedContext: KanbanBoardContextStamp? = nil,
        includeArchived: Bool = false
    ) async throws -> KanbanTask? {
        guard !isMutating else {
            throw recordMutationError(KanbanServiceError.mutationInProgress)
        }
        // A draft composed for one board is never created on another.
        try validateExpectedContext(expectedContext)
        // Context is frozen before the first suspension point.
        guard let context = makeOperationContext() else {
            throw recordMutationError(KanbanServiceError.invalidResponse(AppLocalization.string("Kanban is not connected.", table: .tasks)))
        }
        let targetStatus = initialStatus ?? (request.triage ? "triage" : "todo")

        return try await performMutation(context: context, includeArchived: includeArchived) {
            // Upstream only exposes creation targets on unlocked lanes; locked
            // lanes are rejected before any POST so no partial task can exist.
            guard KanbanStatusPresentation.canCreateTask(in: targetStatus) else {
                throw KanbanServiceError.invalidManualStatus(targetStatus)
            }

            var body = request
            if targetStatus == "triage" { body.triage = true }
            let response = try await context.service.createTask(body, board: context.boardSlug)
            var task = response.task

            // Upstream parity: native triage landing, otherwise a guarded
            // follow-up transition when the created status differs from the
            // requested lane (board.tsx submit()).
            let needsMove = targetStatus != "todo" && targetStatus != "triage" && task?.status != targetStatus
            if needsMove {
                guard let taskID = task?.id, !taskID.isEmpty else {
                    context.service.scheduleDispatcherNudge(board: context.boardSlug)
                    throw KanbanServiceError.taskCreatedButMoveFailed(
                        taskID: nil,
                        targetStatus: targetStatus,
                        reason: AppLocalization.string("Hermes did not return the created task ID.", table: .tasks)
                    )
                }
                do {
                    task = try await context.service.updateTask(
                        id: taskID,
                        board: context.boardSlug,
                        patch: KanbanTaskPatch(status: targetStatus)
                    ) ?? task
                } catch {
                    context.service.scheduleDispatcherNudge(board: context.boardSlug)
                    throw KanbanServiceError.taskCreatedButMoveFailed(
                        taskID: taskID,
                        targetStatus: targetStatus,
                        reason: UserFacingError.message(for: error)
                    )
                }
            }

            context.service.scheduleDispatcherNudge(board: context.boardSlug)
            return task
        }
    }

    @discardableResult
    func updateTask(id: String, patch: KanbanTaskPatch, includeArchived: Bool = false) async throws -> KanbanTask? {
        guard !isMutating else {
            throw recordMutationError(KanbanServiceError.mutationInProgress)
        }
        guard let context = makeOperationContext() else {
            throw recordMutationError(KanbanServiceError.invalidResponse(AppLocalization.string("Kanban is not connected.", table: .tasks)))
        }
        return try await performMutation(context: context, includeArchived: includeArchived) {
            if let status = patch.status, !KanbanStatusPresentation.canSelectManually(status) {
                throw KanbanServiceError.invalidManualStatus(status)
            }
            let task = try await context.service.updateTask(id: id, board: context.boardSlug, patch: patch)
            context.service.scheduleDispatcherNudge(board: context.boardSlug)
            return task
        }
    }

    func deleteTask(id: String, includeArchived: Bool = false) async throws {
        // !isMutating is the fast-path UX rejection only; performMutation
        // additionally enforces the structural activeMutationGeneration and
        // snapshot invariants inside the same actor turn.
        guard !isMutating else {
            throw recordMutationError(KanbanServiceError.mutationInProgress)
        }
        guard let context = makeOperationContext() else {
            throw recordMutationError(KanbanServiceError.invalidResponse(AppLocalization.string("Kanban is not connected.", table: .tasks)))
        }
        try await performMutation(context: context, includeArchived: includeArchived) {
            try await context.service.deleteTask(id: id, board: context.boardSlug)
            // Deleting can unblock dependants, so it nudges too (upstream).
            context.service.scheduleDispatcherNudge(board: context.boardSlug)
        }
    }

    /// Context-bound permanent deletion for STAGED destructive confirmations
    /// (card Delete…). TOCTOU-closed: the staged ownership stamp is validated
    /// against the currently loaded context AND the mutation operation
    /// context is captured back-to-back — both on the MainActor, before the
    /// first suspension point — so validation and capture are atomic. A
    /// confirmation staged for server/board A can therefore never execute a
    /// DELETE under context B, even when the store reconfigures or switches
    /// boards between the confirmation tap and the spawned Task's execution.
    /// The view-level KanbanCardDeletePolicy check remains only as early UX
    /// rejection; THIS is the hard safety boundary and fails closed.
    func deleteTask(id: String, expectedContext: KanbanBoardContextStamp, includeArchived: Bool = false) async throws {
        guard isSelectedSnapshotLoaded, loadedContextStamp == expectedContext else {
            // Fail closed: the staged confirmation no longer owns the loaded
            // board/server context. Discard it without any destructive
            // request — a colliding task id on the new board is never a match.
            throw recordMutationError(KanbanServiceError.boardNavigationInProgress)
        }
        // !isMutating is the fast-path UX rejection only; performMutation
        // additionally enforces the structural activeMutationGeneration and
        // snapshot invariants inside the same actor turn.
        guard !isMutating else {
            throw recordMutationError(KanbanServiceError.mutationInProgress)
        }
        guard let context = makeOperationContext() else {
            throw recordMutationError(KanbanServiceError.invalidResponse(AppLocalization.string("Kanban is not connected.", table: .tasks)))
        }
        try await performMutation(context: context, includeArchived: includeArchived) {
            try await context.service.deleteTask(id: id, board: context.boardSlug)
            // Deleting can unblock dependants, so it nudges too (upstream).
            context.service.scheduleDispatcherNudge(board: context.boardSlug)
        }
    }

    func addComment(taskID: String, body: String) async throws {
        guard !isMutating else {
            throw recordMutationError(KanbanServiceError.mutationInProgress)
        }
        guard let context = makeOperationContext() else {
            throw recordMutationError(KanbanServiceError.invalidResponse(AppLocalization.string("Kanban is not connected.", table: .tasks)))
        }
        try await performMutation(context: context, includeArchived: false) {
            // Comments are not dispatcher-relevant upstream: no nudge.
            try await context.service.addComment(taskID: taskID, board: context.boardSlug, body: body)
        }
    }

    func reassignTask(taskID: String, profile: String?, reclaimFirst: Bool = true) async throws {
        guard !isMutating else {
            throw recordMutationError(KanbanServiceError.mutationInProgress)
        }
        guard let context = makeOperationContext() else {
            throw recordMutationError(KanbanServiceError.invalidResponse(AppLocalization.string("Kanban is not connected.", table: .tasks)))
        }
        try await performMutation(context: context, includeArchived: false) {
            try await context.service.reassignTask(taskID: taskID, board: context.boardSlug, profile: profile, reclaimFirst: reclaimFirst)
            context.service.scheduleDispatcherNudge(board: context.boardSlug)
        }
    }

    func reclaimTask(taskID: String, reason: String? = nil) async throws {
        guard !isMutating else {
            throw recordMutationError(KanbanServiceError.mutationInProgress)
        }
        guard let context = makeOperationContext() else {
            throw recordMutationError(KanbanServiceError.invalidResponse(AppLocalization.string("Kanban is not connected.", table: .tasks)))
        }
        try await performMutation(context: context, includeArchived: false) {
            try await context.service.reclaimTask(taskID: taskID, board: context.boardSlug, reason: reason)
            context.service.scheduleDispatcherNudge(board: context.boardSlug)
        }
    }

    // MARK: - V3A: Orchestration settings

    /// PUT /orchestration (server-global, but still server-ownership-safe:
    /// the mutation context pins the loaded board/server generation and the
    /// post-mutation superseding reload refreshes GET /orchestration).
    /// Upstream does NOT nudge the dispatcher for settings saves.
    @discardableResult
    func updateOrchestration(
        _ patch: KanbanOrchestrationPatch,
        expectedContext: KanbanBoardContextStamp? = nil,
        includeArchived: Bool = false
    ) async throws -> KanbanOrchestrationSettings? {
        guard !isMutating else {
            throw recordMutationError(KanbanServiceError.mutationInProgress)
        }
        // Orchestration is SERVER-GLOBAL on the wire (no board query): the
        // captured stamp is validated on its configuration GENERATION only,
        // so a same-server board switch never aborts a valid settings save,
        // while a server reconfigure still fails closed (review F-2).
        try validateExpectedServerContext(expectedContext)
        guard let context = makeOperationContext() else {
            throw recordMutationError(KanbanServiceError.invalidResponse(AppLocalization.string("Kanban is not connected.", table: .tasks)))
        }
        return try await performMutation(context: context, includeArchived: includeArchived, scope: .server) {
            let settings = try await context.service.updateOrchestration(patch)
            // Adopt the backend's resolved echo ONLY while this mutation still
            // owns the current generation: after configure() the completion is
            // inert and must not repopulate the newly configured store.
            if configurationGeneration == context.configurationGeneration {
                orchestration = settings
            }
            return settings
        }
    }

    // MARK: - V3A: Profile routing descriptions

    /// PATCH /profiles/{name} {description}. Not dispatcher-relevant upstream
    /// (the desktop saves descriptions without a nudge).
    func updateProfileDescription(
        profile: String,
        description: String,
        expectedContext: KanbanBoardContextStamp? = nil,
        includeArchived: Bool = false
    ) async throws {
        guard !isMutating else {
            throw recordMutationError(KanbanServiceError.mutationInProgress)
        }
        // Server-global endpoint: generation-scoped validation (see
        // updateOrchestration for the F-2 rationale).
        try validateExpectedServerContext(expectedContext)
        guard let context = makeOperationContext() else {
            throw recordMutationError(KanbanServiceError.invalidResponse(AppLocalization.string("Kanban is not connected.", table: .tasks)))
        }
        try await performMutation(context: context, includeArchived: includeArchived, scope: .server) {
            try await context.service.updateProfileDescription(profile: profile, description: description)
        }
    }

    /// POST /profiles/{name}/describe-auto. The generated text is persisted
    /// immediately server-side; a non-ok outcome is a SEMANTIC refusal the
    /// caller renders inline (never an HTTP error, never a fabricated
    /// failure).
    @discardableResult
    func autoDescribeProfile(
        profile: String,
        overwrite: Bool = true,
        expectedContext: KanbanBoardContextStamp? = nil,
        includeArchived: Bool = false
    ) async throws -> KanbanAutoDescribeResponse {
        guard !isMutating else {
            throw recordMutationError(KanbanServiceError.mutationInProgress)
        }
        // Server-global endpoint: generation-scoped validation (see
        // updateOrchestration for the F-2 rationale).
        try validateExpectedServerContext(expectedContext)
        guard let context = makeOperationContext() else {
            throw recordMutationError(KanbanServiceError.invalidResponse(AppLocalization.string("Kanban is not connected.", table: .tasks)))
        }
        return try await performMutation(context: context, includeArchived: includeArchived, scope: .server) {
            let outcome = try await context.service.autoDescribeProfile(profile: profile, overwrite: overwrite)
            if outcome.ok, let generated = outcome.description,
               configurationGeneration == context.configurationGeneration {
                // Adopt the authoritative generated text locally (generation-
                // guarded: a stale completion never repopulates the store);
                // reload also refreshes profile descriptions.
                profiles = profiles.map {
                    $0.name == outcome.profile ? KanbanProfile(
                        name: $0.name,
                        isDefault: $0.isDefault,
                        description: generated,
                        descriptionAuto: true,
                        model: $0.model,
                        provider: $0.provider,
                        skillCount: $0.skillCount
                    ) : $0
                }
            }
            return outcome
        }
    }

    // MARK: - V3A: Triage actions

    /// Specify a TRIAGE task: POST /tasks/{id}/specify, then supersede stale
    /// board polling with an authoritative reload. The backend flips the task
    /// triage -> todo (and recompute_ready may promote it to ready). A
    /// semantic {ok:false} refusal throws the backend reason; the task is
    /// left intact and the failure is recorded as the current-generation
    /// mutation error.
    @discardableResult
    func specifyTask(
        id: String,
        expectedContext: KanbanBoardContextStamp,
        includeArchived: Bool = false
    ) async throws -> KanbanSpecifyResponse {
        guard !isMutating else {
            throw recordMutationError(KanbanServiceError.mutationInProgress)
        }
        try validateExpectedContext(expectedContext)
        guard let context = makeOperationContext() else {
            throw recordMutationError(KanbanServiceError.invalidResponse(AppLocalization.string("Kanban is not connected.", table: .tasks)))
        }
        return try await performMutation(context: context, includeArchived: includeArchived) {
            try await context.service.specifyTask(id: id, board: context.boardSlug)
        }
    }

    /// Decompose a TRIAGE task: POST /tasks/{id}/decompose, then reconcile
    /// from authoritative REST state (performMutation's superseding reload).
    /// The response is child ids only — Conduit NEVER synthesizes cards from
    /// it. Semantic refusal throws the backend reason.
    @discardableResult
    func decomposeTask(
        id: String,
        expectedContext: KanbanBoardContextStamp,
        includeArchived: Bool = false
    ) async throws -> KanbanDecomposeResponse {
        guard !isMutating else {
            throw recordMutationError(KanbanServiceError.mutationInProgress)
        }
        try validateExpectedContext(expectedContext)
        guard let context = makeOperationContext() else {
            throw recordMutationError(KanbanServiceError.invalidResponse(AppLocalization.string("Kanban is not connected.", table: .tasks)))
        }
        return try await performMutation(context: context, includeArchived: includeArchived) {
            try await context.service.decomposeTask(id: id, board: context.boardSlug)
        }
    }

    // MARK: - V3A: Manual dispatcher nudge

    /// Explicit board-menu nudge. Ownership-disciplined like every mutation:
    /// the request is issued only while the captured context still owns the
    /// UI, and a completion after configure() is inert. The board reload
    /// after success doubles as the authoritative post-nudge refresh.
    func nudgeDispatcher(
        expectedContext: KanbanBoardContextStamp,
        includeArchived: Bool = false
    ) async throws {
        guard !isMutating else {
            throw recordMutationError(KanbanServiceError.mutationInProgress)
        }
        try validateExpectedContext(expectedContext)
        guard let context = makeOperationContext() else {
            throw recordMutationError(KanbanServiceError.invalidResponse(AppLocalization.string("Kanban is not connected.", table: .tasks)))
        }
        try await performMutation(context: context, includeArchived: includeArchived) {
            try await context.service.nudgeDispatcher(board: context.boardSlug)
        }
    }

    // MARK: - V3B: Board administration

    /// POST /boards (server-scope: the write targets the server's board
    /// registry, validated by the configuration generation). switch is never
    /// requested, so the server-wide current-board pointer is untouched; on
    /// success Conduit selects the returned concrete slug LOCALLY (persisted
    /// per dashboard) and reconciles from authoritative state.
    @discardableResult
    func createBoard(
        _ request: KanbanCreateBoardRequest,
        expectedContext: KanbanBoardContextStamp? = nil,
        includeArchived: Bool = false
    ) async throws -> KanbanBoardMetadata {
        guard !isMutating else {
            throw recordMutationError(KanbanServiceError.mutationInProgress)
        }
        try validateExpectedServerContext(expectedContext)
        // Defense-in-depth: the UI gates on the derived slug, but the store
        // refuses a malformed slug before any request reaches the network.
        guard KanbanBoardSlugPolicy.isValid(request.slug) else {
            throw recordMutationError(KanbanServiceError.actionDeclined(
                reason: AppLocalization.string("Invalid board slug — use 1-64 lowercase letters or numbers with hyphens/underscores.", table: .tasks)
            ))
        }
        guard let context = makeOperationContext() else {
            throw recordMutationError(KanbanServiceError.invalidResponse(AppLocalization.string("Kanban is not connected.", table: .tasks)))
        }
        return try await performMutation(context: context, includeArchived: includeArchived, scope: .server) {
            let created = try await context.service.createBoard(request)
            // Local selection only: never switch the server pointer.
            if configurationGeneration == context.configurationGeneration,
               !created.slug.isEmpty {
                selectedBoardSlug = created.slug
                if let persistenceKey { defaults.set(created.slug, forKey: persistenceKey) }
            }
            return created
        }
    }

    /// PATCH /boards/{slug} tied to the CONCRETE board slug the settings
    /// sheet was opened for (board-scope full-stamp validation). The network
    /// target is the captured slug, never whatever board is selected later.
    @discardableResult
    func updateBoard(
        slug: String,
        patch: KanbanUpdateBoardPatch,
        expectedContext: KanbanBoardContextStamp,
        includeArchived: Bool = false
    ) async throws -> KanbanBoardMetadata {
        guard !isMutating else {
            throw recordMutationError(KanbanServiceError.mutationInProgress)
        }
        // The explicit target slug must equal the slug inside the shared
        // ownership stamp (a stale sheet can never PATCH a different board
        // during the dismissal window). An all-nil patch is a no-op.
        try validateExpectedBoardTarget(slug: slug, expectedContext: expectedContext)
        // An all-nil patch is a no-op: never waste a PATCH on it.
        guard !patch.isEmpty else {
            if let existing = boards.first(where: { $0.slug == slug }) {
                return existing
            }
            throw recordMutationError(KanbanServiceError.invalidResponse(AppLocalization.string("No board changes to save.", table: .tasks)))
        }
        guard let context = makeOperationContext() else {
            throw recordMutationError(KanbanServiceError.invalidResponse(AppLocalization.string("Kanban is not connected.", table: .tasks)))
        }
        return try await performMutation(context: context, includeArchived: includeArchived) {
            let updated = try await context.service.updateBoard(slug: slug, patch: patch)
            // Adopt the authoritative echo while this mutation still owns the
            // current generation; the superseding reload refreshes board
            // metadata + content afterwards.
            if configurationGeneration == context.configurationGeneration {
                boards = boards.map { $0.slug == updated.slug ? updated : $0 }
            }
            return updated
        }
    }

    /// DELETE /boards/{slug} (archive only - the hard-delete query is never
    /// sent). Staged via PendingBoardArchive and revalidated at this
    /// boundary. On success the board list is re-fetched authoritatively, the
    /// LOCAL selection is validated against it, a disappearing selected board
    /// falls back through the existing rules, and the board is reloaded. The
    /// server-wide current pointer is never touched by Conduit.
    /// Archiving the backend-immortal default board is refused up front
    /// (remove_board raises upstream; this is defense-in-depth so the bubble
    /// never reaches the network).
    private func refuseDefaultBoardArchive(_ slug: String) throws {
        guard slug != "default" else {
            throw recordMutationError(KanbanServiceError.actionDeclined(
                reason: AppLocalization.string("Hermes does not allow archiving the default board.", table: .tasks)
            ))
        }
    }

    @discardableResult
    func archiveBoard(
        slug: String,
        expectedContext: KanbanBoardContextStamp,
        includeArchived: Bool = false
    ) async throws -> Bool {
        guard !isMutating else {
            throw recordMutationError(KanbanServiceError.mutationInProgress)
        }
        try refuseDefaultBoardArchive(slug)
        // The staged target slug must equal the slug inside the stamp: a
        // confirmation staged for alpha can never archive beta (or vice
        // versa) after the context moved.
        try validateExpectedBoardTarget(slug: slug, expectedContext: expectedContext)
        guard let context = makeOperationContext() else {
            throw recordMutationError(KanbanServiceError.invalidResponse(AppLocalization.string("Kanban is not connected.", table: .tasks)))
        }
        let generation = context.configurationGeneration
        // Bespoke ownership flow (review W-1..W-4): ONE owned reconciliation
        // pass after the DELETE, so the partial-success wording survives and
        // no second superseding reload is issued.
        guard activeMutationGeneration == nil else {
            throw recordMutationError(KanbanServiceError.mutationInProgress)
        }
        activeMutationGeneration = generation
        isMutating = true
        mutationErrorMessage = nil
        do {
            let result = try await context.service.archiveBoard(slug: slug)
            if result.action != "archived" {
                if let action = result.action {
                    throw KanbanServiceError.invalidResponse(
                        AppLocalization.string("Hermes answered the board delete with an unexpected result: \(action)", table: .tasks)
                    )
                }
                throw KanbanServiceError.invalidResponse(
                    AppLocalization.string("Hermes answered the board delete without a result.", table: .tasks)
                )
            }
            if configurationGeneration == generation {
                let refreshFailure = await reconcileAfterBoardRemoval(generation: generation, includeArchived: includeArchived)
                if let refreshFailure {
                    // The archive itself succeeded - report the REFRESH
                    // failure as partial success, never as a failed archive.
                    errorMessage = KanbanBoardAdminMessage.archiveRefreshFailureMessage(refreshFailure)
                }
            }
            endMutationOwnership(generation: generation)
            return true
        } catch {
            let stillOwnsUI = configurationGeneration == generation && activeMutationGeneration == generation
            if stillOwnsUI {
                await reload(includeArchived: includeArchived, superseding: true)
                mutationErrorMessage = UserFacingError.message(for: error)
            }
            endMutationOwnership(generation: generation)
            throw error
        }
    }

    /// Post-archive reconciliation: refresh the authoritative board list,
    /// drop a local selection whose slug no longer exists (persisted
    /// per-dashboard key cleared), and converge the board onto the fallback
    /// with ONE superseding reload.
    ///
    /// Returns the refresh failure detail (from the boards fetch OR the
    /// convergence reload) while the generation is still current, so the
    /// CALLER owns the wording: the archive itself succeeded, so any failure
    /// here is the partial-success refresh channel.
    @discardableResult
    func reconcileAfterBoardRemoval(generation: Int, includeArchived: Bool) async -> String? {
        guard configurationGeneration == generation, let service else { return nil }
        do {
            let response = try await service.fetchBoards()
            guard configurationGeneration == generation else { return nil }
            boards = response.boards
            onBoardsRead?(response.boards)
            currentServerBoardSlug = response.current
            if !selectedBoardSlug.isEmpty,
               !boards.contains(where: { $0.slug == selectedBoardSlug }) {
                selectedBoardSlug = ""
                if let persistenceKey { defaults.removeObject(forKey: persistenceKey) }
            }
            errorMessage = nil
            // Converge on the validated selection (fallback = server current).
            await reload(includeArchived: includeArchived, superseding: true)
            if configurationGeneration == generation, let errorMessage {
                return errorMessage
            }
            return nil
        } catch {
            if configurationGeneration == generation {
                return UserFacingError.message(for: error)
            }
            return nil
        }
    }

    // MARK: - V3C: Bulk operations (all board-scoped)

    /// Normalize bulk IDs at the store boundary: trim whitespace, drop
    /// empties, and dedupe (first occurrence wins, order preserved) so the
    /// wire never carries redundant or blank task IDs.
    static func normalizedBulkIDs(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for id in ids {
            let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !seen.contains(trimmed) else { continue }
            seen.insert(trimmed)
            result.append(trimmed)
        }
        return result
    }

    /// POST /tasks/bulk under ONE mutation ownership with ONE post-operation
    /// superseding reconciliation. The route requires the exact actionable
    /// loaded context (non-optional stamp, board-scoped). A top-level
    /// transport failure throws (selection stays untouched); per-ID failures
    /// are returned as the outcome (failed IDs stay selected).
    func bulkUpdateTasks(
        ids: [String],
        patch: KanbanBulkTaskRequest,
        expectedContext: KanbanBoardContextStamp,
        includeArchived: Bool = false
    ) async throws -> KanbanBulkOperationOutcome {
        guard !isMutating else {
            throw recordMutationError(KanbanServiceError.mutationInProgress)
        }
        let requestedIDs = Self.normalizedBulkIDs(ids)
        guard !requestedIDs.isEmpty else {
            throw recordMutationError(KanbanServiceError.invalidResponse(AppLocalization.string("No tasks selected.", table: .tasks)))
        }
        try validateExpectedContext(expectedContext)
        // Defense-in-depth (single-task parity): a bulk Move cannot target a
        // locked/invalid status even if a future UI path bypasses the
        // destination policy. Rejected BEFORE any network traffic or
        // reconciliation (the mirror of the single-task move boundary).
        if let status = patch.status, !KanbanStatusPresentation.canSelectManually(status) {
            throw recordMutationError(KanbanServiceError.invalidManualStatus(status))
        }
        guard let context = makeOperationContext() else {
            throw recordMutationError(KanbanServiceError.invalidResponse(AppLocalization.string("Kanban is not connected.", table: .tasks)))
        }
        var mutationPatch = patch
        mutationPatch.ids = requestedIDs
        return try await performMutation(context: context, includeArchived: includeArchived) {
            let response = try await context.service.bulkUpdateTasks(payload: mutationPatch, board: context.boardSlug)
            return KanbanBulkResultPolicy.reconcile(requestedIDs: requestedIDs, results: response.results)
        }
    }

    /// Bulk delete: one DELETE /tasks/{id} per selected ID under ONE captured
    /// operation context, all settling, then ONE authoritative reconciliation
    /// (performMutation's superseding reload). No invented bulk-delete route.
    func bulkDeleteTasks(
        ids: [String],
        expectedContext: KanbanBoardContextStamp,
        includeArchived: Bool = false
    ) async throws -> KanbanBulkOperationOutcome {
        guard !isMutating else {
            throw recordMutationError(KanbanServiceError.mutationInProgress)
        }
        let requestedIDs = Self.normalizedBulkIDs(ids)
        guard !requestedIDs.isEmpty else {
            throw recordMutationError(KanbanServiceError.invalidResponse(AppLocalization.string("No tasks selected.", table: .tasks)))
        }
        try validateExpectedContext(expectedContext)
        guard let context = makeOperationContext() else {
            throw recordMutationError(KanbanServiceError.invalidResponse(AppLocalization.string("Kanban is not connected.", table: .tasks)))
        }
        return try await performMutation(context: context, includeArchived: includeArchived) {
            let results = await context.service.deleteTasksFanout(ids: requestedIDs, board: context.boardSlug)
            return KanbanBulkResultPolicy.reconcile(requestedIDs: requestedIDs, results: results)
        }
    }

    func clearMutationError() {
        mutationErrorMessage = nil
    }

    // MARK: - V3D: live-event refresh boundary

    enum KanbanEventRefreshDisposition: Equatable {
        /// The authoritative reload ran to completion.
        case refreshed
        /// Store was mutating/loading, or the reload failed - the caller
        /// should retry the SAME batch once; the ordinary poll converges
        /// regardless.
        case deferred
        /// Context no longer matches the actionable loaded snapshot - the
        /// batch is dropped permanently (zero requests).
        case stale
    }

    /// Socket-driven invalidation boundary. Deliberately NOT superseding:
    /// passive event refreshes never cancel an explicit user navigation.
    /// Order matters and is checked BEFORE any request:
    ///   stale context / non-actionable snapshot -> .stale (zero request)
    ///   mutating or loading                     -> .deferred
    ///   actionable + idle                       -> authoritative reload
    ///                                              (.deferred if it failed)
    @discardableResult
    func refreshFromEvent(
        expectedContext: KanbanBoardContextStamp,
        includeArchived: Bool
    ) async -> KanbanEventRefreshDisposition {
        guard isSelectedSnapshotLoaded, loadedContextStamp == expectedContext else {
            return .stale
        }
        guard !isMutating, !isLoading else {
            return .deferred
        }
        // If the OWNING stream task is cancelled while the refresh is in
        // flight (retired generation), the reload's outcome belongs to a dead
        // generation: restore BOTH pre-cancellation error surfaces so a
        // CancellationError can never surface as a user-facing Kanban error
        // and a passive refresh can never erase an unrelated pending
        // mutation error it did not create.
        let previousErrorMessage = errorMessage
        let previousMutationErrorMessage = mutationErrorMessage
        await refresh(includeArchived: includeArchived)
        if Task.isCancelled {
            errorMessage = previousErrorMessage
            mutationErrorMessage = previousMutationErrorMessage
            return .stale
        }
        // A reload that failed refreshed nothing: the batch is retried soon
        // instead of leaving the board stale until the slow poll.
        return errorMessage == nil ? .refreshed : .deferred
    }

    /// Publish a coalesced invalidation AFTER a refreshed reload so detail
    /// surfaces act on fresh REST state, never on raw socket payloads.
    func publishLiveInvalidation(_ invalidation: KanbanEventInvalidation) {
        liveInvalidation = invalidation
    }

    func setLiveStreamConnected(_ connected: Bool) {
        // Every publish redraws the board.
        if liveStreamConnected != connected { liveStreamConnected = connected }
    }

    /// Test seam: awaits any in-flight debounced dispatcher nudge owned by the
    /// active service, so tests need no wall-clock sleeps.
    func awaitPendingDispatcherNudgeForTesting() async {
        await service?.awaitPendingDispatcherNudgeForTesting()
    }

    func showMutationError(_ error: Error) {
        mutationErrorMessage = UserFacingError.message(for: error)
    }

    // MARK: - Mutation state

    /// Context-bound ownership validation (V3A final pass): a UI operation
    /// captured its board/server stamp synchronously at the tap; the store
    /// revalidates it HERE, back-to-back with makeOperationContext() on the
    /// MainActor before the first suspension point. A stale stamp (board
    /// switch, server reconfigure, or in-flight navigation) fails closed in
    /// the same actor turn as the capture — a mutation started for A can
    /// never silently retarget to B.
    private func validateExpectedContext(_ expectedContext: KanbanBoardContextStamp?) throws {
        guard let expectedContext else { return }
        guard isSelectedSnapshotLoaded, loadedContextStamp == expectedContext else {
            throw recordMutationError(KanbanServiceError.boardNavigationInProgress)
        }
    }

    /// Board-administration target binding (V3B final pass): the EXPLICIT
    /// target board slug must equal the board slug contained in the (REQUIRED)
    /// ownership stamp — and the stamp must still prove the currently
    /// actionable loaded context. A stale Board Settings sheet (target slug
    /// alpha) combined with a newly current context (stamp beta) can
    /// therefore never PATCH or DELETE alpha during the sheet-dismiss window.
    /// The stamp is non-optional BY TYPE: a board-targeted admin mutation can
    /// never run without ownership. Back-to-back with makeOperationContext()
    /// on the MainActor, before any suspension.
    private func validateExpectedBoardTarget(
        slug: String,
        expectedContext: KanbanBoardContextStamp
    ) throws {
        try validateExpectedContext(expectedContext)
        guard expectedContext.boardSlug == slug else {
            throw recordMutationError(KanbanServiceError.boardNavigationInProgress)
        }
    }

    /// Server-scoped variant for SERVER-GLOBAL writes (orchestration settings,
    /// profile descriptions): the wire request carries NO board query, so the
    /// UI ownership token is the server CONFIGURATION GENERATION (inside the
    /// captured stamp). A board switch on the SAME server keeps the generation
    /// and must not abort the valid write; a server reconfigure bumps the
    /// generation and fails closed exactly like the full-stamp check.
    private func validateExpectedServerContext(_ expectedContext: KanbanBoardContextStamp?) throws {
        guard let expectedContext else { return }
        guard configurationGeneration == expectedContext.configurationGeneration else {
            throw recordMutationError(KanbanServiceError.boardNavigationInProgress)
        }
    }

    private func makeOperationContext() -> KanbanOperationContext? {
        guard let service else { return nil }
        // Bind to the LOADED snapshot identity, never the mutable selection:
        // a card on screen must be written back to the board it was read from,
        // even if the user has already started navigating elsewhere.
        guard let loadedBoardSlug else { return nil }
        return KanbanOperationContext(
            service: service,
            boardSlug: loadedBoardSlug,
            configurationGeneration: configurationGeneration
        )
    }

    /// Whether a mutation requires the loaded snapshot to be the actionable
    /// (selected) board:
    /// - .board (default): board-scoped writes (create/update/delete task,
    ///   Specify, Decompose, Nudge, reassign/reclaim) must never act on a
    ///   stale snapshot - during a board transition they fail closed.
    /// - .server: SERVER-GLOBAL writes (orchestration settings, profile
    ///   descriptions) carry no board query upstream; their ownership is the
    ///   configuration generation (already validated by
    ///   validateExpectedServerContext), and a same-server board transition
    ///   must not reject them.
    enum MutationScope {
        case board
        case server
    }

    private func performMutation<T>(
        context: KanbanOperationContext,
        includeArchived: Bool,
        scope: MutationScope = .board,
        operation: () async throws -> T
    ) async throws -> T {
        let generation = context.configurationGeneration
        // Only one operation may own the UI mutation state at a time. The
        // owning generation is recorded so configure() can revoke ownership
        // instantly when the data source changes mid-flight.
        guard activeMutationGeneration == nil else {
            let error = KanbanServiceError.mutationInProgress
            mutationErrorMessage = UserFacingError.message(for: error)
            throw error
        }
        // Navigation invariant (board-scoped mutations only): while the
        // selected and loaded board identities differ, the visible snapshot
        // belongs to the OLD board - refuse to act on it rather than writing
        // old-board data under a new-board UI. Server-global mutations skip
        // this guard: their wire target is the server, which has not changed
        // during a same-server board transition. The superseding reload after
        // success converges onto the CURRENTLY selected board, so the old
        // board can never be restored by the reconciliation.
        guard scope == .server || isSelectedSnapshotLoaded else {
            let error = KanbanServiceError.boardNavigationInProgress
            mutationErrorMessage = UserFacingError.message(for: error)
            throw error
        }
        activeMutationGeneration = generation
        isMutating = true
        mutationErrorMessage = nil
        do {
            let result = try await operation()
            if configurationGeneration == generation {
                // A finished mutation is newer authoritative activity than any
                // passive poll that started before it: supersede so the
                // reconciliation cannot be dropped behind isLoading.
                await reload(includeArchived: includeArchived, superseding: true)
            }
            endMutationOwnership(generation: generation)
            return result
        } catch {
            // Ownership check FIRST: after a reconfigure, this completion must
            // be completely inert - no refresh, no UI error text, no flag flip.
            let stillOwnsUI = configurationGeneration == generation && activeMutationGeneration == generation
            if stillOwnsUI {
                // Refresh (superseding) so a partial success - e.g. a created
                // task whose follow-up move failed - becomes visible even when
                // a passive poll is already in flight.
                await reload(includeArchived: includeArchived, superseding: true)
                mutationErrorMessage = UserFacingError.message(for: error)
            }
            endMutationOwnership(generation: generation)
            throw error
        }
    }

    /// Revokes this operation's UI ownership if it still holds it.
    private func endMutationOwnership(generation: Int) {
        guard activeMutationGeneration == generation else { return }
        activeMutationGeneration = nil
        if configurationGeneration == generation {
            isMutating = false
        }
    }

    /// Immediately strips any in-flight operation of UI mutation ownership.
    private func endActiveMutationOwnership() {
        activeMutationGeneration = nil
        isMutating = false
    }

    private func recordMutationError(_ error: KanbanServiceError) -> KanbanServiceError {
        mutationErrorMessage = UserFacingError.message(for: error)
        return error
    }

    private static func scopeToken(_ value: String) -> String {
        Data(value.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// A request to show a Kanban task, on whichever board holds it, on the
/// dashboard it was made on.
struct KanbanTaskOpenRequest: Equatable {
    let id = UUID()
    let taskID: String
    let dashboardID: UUID?
    /// The board the task is on, when the caller knows it: looked at
    /// first, since one task id can be on two boards (#3380).
    var board: String? = nil
}
