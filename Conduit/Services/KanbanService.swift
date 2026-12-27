import AVFoundation
import Foundation

@MainActor
protocol DashboardJSONRequester: AnyObject {
    func requestJSON(
        path: String,
        method: String,
        body: [String: Any]?,
        timeoutMilliseconds: Int,
        maxResponseBytes: Int
    ) async throws -> [String: Any]

    /// The same, asking `beforeSend` right before it goes out: a request can
    /// wait for the dashboard's page to load first.
    func requestJSON(
        path: String,
        method: String,
        body: [String: Any]?,
        timeoutMilliseconds: Int,
        maxResponseBytes: Int,
        beforeSend: @escaping @MainActor @Sendable () throws -> Void
    ) async throws -> [String: Any]
}

extension DashboardJSONRequester {
    /// For a requester that sends at once. One that waits first (a page still
    /// loading) must bring its own and ask after the wait.
    func requestJSON(
        path: String,
        method: String,
        body: [String: Any]?,
        timeoutMilliseconds: Int,
        maxResponseBytes: Int,
        beforeSend: @escaping @MainActor @Sendable () throws -> Void
    ) async throws -> [String: Any] {
        try beforeSend()
        return try await requestJSON(
            path: path, method: method, body: body, timeoutMilliseconds: timeoutMilliseconds, maxResponseBytes: maxResponseBytes
        )
    }
}

extension DashboardTicketBridge: DashboardJSONRequester {
    func requestJSON(
        path: String,
        method: String,
        body: [String: Any]?,
        timeoutMilliseconds: Int,
        maxResponseBytes: Int,
        beforeSend: @escaping @MainActor @Sendable () throws -> Void
    ) async throws -> [String: Any] {
        try await requestJSON(
            path: path, method: method, body: body, timeoutMilliseconds: timeoutMilliseconds, maxResponseBytes: maxResponseBytes,
            readsOnly: false, beforeSend: beforeSend
        )
    }
}

/// A requester that can also stream a dashboard file to disk (a task's
/// attachment), signed the way its JSON requests are.
@MainActor
protocol DashboardFileDownloading: AnyObject {
    func downloadFile(
        path: String,
        filename: String,
        into root: URL,
        maxBytes: Int,
        session: URLSession
    ) async throws -> DashboardDownloadedFile

    /// The file as an asset that plays while it arrives (range requests);
    /// nil when the route sends it only whole.
    func streamedAsset(path: String, filename: String, session: URLSession) async throws -> AVURLAsset?
}

extension DashboardTicketBridge: DashboardFileDownloading {}

enum KanbanServiceError: LocalizedError, Equatable {
    case invalidResponse(String)
    case emptyTaskID
    case invalidManualStatus(String)
    case taskCreatedButMoveFailed(taskID: String?, targetStatus: String, reason: String)
    case mutationInProgress
    case boardNavigationInProgress
    /// A two-step action's board was replaced by another before its step ran.
    case boardChanged
    case invalidQueryParameter(String)
    /// The backend answered HTTP 200 with {ok: false, reason: ...}. The server
    /// write did NOT happen (or was refused); the reason is stable product
    /// semantics and must be shown verbatim, never replaced by a made-up
    /// message.
    case actionDeclined(reason: String)

    var errorDescription: String? {
        switch self {
        case .invalidResponse(let message): return message
        case .emptyTaskID: return AppLocalization.string("Hermes returned a Kanban task without an ID.", table: .tasks)
        case .invalidManualStatus(let status):
            if status == "running" {
                return AppLocalization.string("Hermes controls Running; use the dispatcher/claim path instead of setting it manually.", table: .tasks)
            }
            return AppLocalization.string("Hermes does not allow \(status) as a manual Kanban destination.", table: .tasks)
        case .taskCreatedButMoveFailed(let taskID, let targetStatus, let reason):
            let identifier = taskID.map { AppLocalization.string(" (task \($0))", table: .tasks) } ?? ""
            return AppLocalization.string("The task was created\(identifier), but Hermes could not move it to \(targetStatus). It was not duplicated; close this form and refresh the board. \(reason)", table: .tasks)
        case .mutationInProgress:
            return AppLocalization.string("Another Kanban change is still being saved.", table: .tasks)
        case .boardNavigationInProgress:
            return AppLocalization.string("Still switching boards. Try again once the new board finishes loading.", table: .tasks)
        case .boardChanged:
            return AppLocalization.string("The board changed or reloaded before this step ran. Open the task on its board and try again.", table: .tasks)
        case .invalidQueryParameter(let name):
            // Fail closed: a dropped board/id parameter would silently
            // retarget the request at the backend's current board.
            return AppLocalization.string("Could not build a safe Hermes Kanban request (invalid \(name)). The operation was cancelled before any data changed.", table: .tasks)
        case .actionDeclined(let reason):
            // The backend's own reason (e.g. "task is not in triage") is the
            // product semantics; never translate it into a generic failure.
            return reason.isEmpty ? AppLocalization.string("Hermes declined the action.", table: .tasks) : reason
        }
    }
}

/// Typed client for the authenticated Hermes dashboard Kanban plugin.
///
/// This depends on the existing dashboard request bridge rather than
/// HermesClient. Board selection is always sent as a local board query and
/// never changes the server-wide current-board pointer.
///
/// Profiles: Hermes Kanban is intentionally a SHARED, cross-profile board.
/// hermes_cli/kanban_db.py anchors boards at the shared Hermes root - when
/// HERMES_HOME is <root>/profiles/<name>, paths resolve back through
/// get_default_hermes_root() so every profile joins the same dispatch bus by
/// design. There is therefore nothing profile-scoped to request: this service
/// deliberately sends no profile query parameter, and switching Conduit's UI
/// profile must not reload or re-scope Kanban.
@MainActor
final class KanbanService {
    private let requester: any DashboardJSONRequester
    private let decoder: JSONDecoder
    private let encoder: JSONEncoder
    private static let namespace = "/api/plugins/kanban"

    /// Where the reads the board opens on keep their answers, once per
    /// dashboard, so the Tasks tab opens on them next time (#1533). Nil:
    /// they're only read.
    var answers: KeptAnswers?

    /// The answers kept: the boards, each board as it shows without
    /// archived tasks (by its slug: a read that names none isn't kept),
    /// the profiles, the projects, the orchestration settings and the model
    /// override's catalog, as Hermes gave them, when Conduit can read them.
    enum KeptRoute {
        static let boards = "/api/plugins/kanban/boards"
        static let profiles = "/api/plugins/kanban/profiles"
        static let projects = "/api/plugins/kanban/projects"
        static let orchestration = "/api/plugins/kanban/orchestration"
        static let modelOptions = "/api/plugins/kanban/model-options"

        static func board(_ slug: String) -> String {
            "/api/plugins/kanban/board?board=" + slug
        }
    }
    /// Mirrors upstream's 400 ms dispatcher-nudge debounce (api.ts autoNudge).
    static let dispatcherNudgeDebounceNanoseconds: UInt64 = 400_000_000
    private let nudgeDebounceIntervalNanoseconds: UInt64
    private var pendingDispatcherNudge: Task<Void, Never>?

    init(
        requester: any DashboardJSONRequester,
        nudgeDebounceNanoseconds: UInt64 = KanbanService.dispatcherNudgeDebounceNanoseconds
    ) {
        self.requester = requester
        self.nudgeDebounceIntervalNanoseconds = max(1, nudgeDebounceNanoseconds)
        decoder = JSONDecoder()
        encoder = JSONEncoder()
    }

    func fetchBoards() async throws -> KanbanBoardsResponse {
        try await decode(KanbanBoardsResponse.self, path: scoped(Self.namespace + "/boards"), keptAs: KeptRoute.boards)
    }

    func fetchBoard(slug: String?, includeArchived: Bool) async throws -> KanbanBoard {
        var params: [String: String] = [:]
        if includeArchived { params["include_archived"] = "true" }
        // Kept as the tab opens, without archived tasks.
        let kept = includeArchived ? nil : slug.map(KeptRoute.board)
        return try await decode(
            KanbanBoard.self,
            path: try withBoard(Self.namespace + "/board", slug: slug, params: params),
            keptAs: kept
        )
    }

    func fetchTask(id: String, board: String?) async throws -> KanbanTaskDetail {
        guard !id.isEmpty else { throw KanbanServiceError.emptyTaskID }
        return try await decode(
            KanbanTaskDetail.self,
            path: try withBoard(Self.namespace + "/tasks/" + (try pathComponent(id)), slug: board)
        )
    }

    func fetchTaskLog(id: String, board: String?, tailBytes: Int = 16_384) async throws -> KanbanWorkerLog {
        guard !id.isEmpty else { throw KanbanServiceError.emptyTaskID }
        return try await decode(
            KanbanWorkerLog.self,
            path: try withBoard(Self.namespace + "/tasks/" + (try pathComponent(id)) + "/log", slug: board, params: ["tail": String(max(1, tailBytes))])
        )
    }

    /// Streams attachment `attachment` of a task to a new directory under
    /// `root` (`GET /attachments/{id}`, the board drawer's download link).
    func downloadAttachment(_ attachment: KanbanAttachment, board: String?, into root: URL) async throws -> DashboardDownloadedFile {
        guard let downloader = requester as? any DashboardFileDownloading else {
            throw KanbanServiceError.invalidResponse(AppLocalization.string("Couldn't open this attachment.", table: .tasks))
        }
        let path = try withBoard(Self.namespace + "/attachments/" + (try pathComponent(attachment.id)), slug: board)
        return try await downloader.downloadFile(
            path: path,
            filename: attachment.filename,
            into: root,
            maxBytes: DashboardFileDownloadLimits.maxBytes,
            session: DashboardBackgroundSession.shared
        )
    }

    /// A video or sound attachment playing as it arrives; nil for any
    /// other file, or a Hermes that sends attachments only whole.
    func streamAttachment(_ attachment: KanbanAttachment, board: String?) async throws -> AVURLAsset? {
        let kind = GatewayMediaKind(path: attachment.filename)
        guard kind == .video || kind == .audio, DashboardStreamLoader.playsOnPhone(attachment.filename),
              let downloader = requester as? any DashboardFileDownloading else { return nil }
        let path = try withBoard(Self.namespace + "/attachments/" + (try pathComponent(attachment.id)), slug: board)
        return try await downloader.streamedAsset(path: path, filename: attachment.filename,
                                                  session: DashboardBackgroundSession.shared)
    }

    func fetchProfiles() async throws -> [KanbanProfile] {
        let response = try await decode(KanbanProfilesResponse.self, path: scoped(Self.namespace + "/profiles"), keptAs: KeptRoute.profiles)
        return response.profiles
    }

    func fetchProjects() async throws -> [KanbanProject] {
        let response = try await decode(KanbanProjectsResponse.self, path: scoped(Self.namespace + "/projects"), keptAs: KeptRoute.projects)
        return response.projects
    }

    func fetchOrchestration() async throws -> KanbanOrchestrationSettings {
        try await decode(KanbanOrchestrationSettings.self, path: scoped(Self.namespace + "/orchestration"), keptAs: KeptRoute.orchestration)
    }

    /// Backend-curated provider/model roster for per-task overrides
    /// (`GET /model-options`). Board-independent, so no board query is sent.
    /// Unusable rows (empty slug or no models — e.g. a degraded inventory
    /// payload) are dropped here so every caller sees an offerable catalog,
    /// and a roster with none isn't kept over the last one that had some.
    func fetchModelOptions() async throws -> [KanbanModelProviderOption] {
        Self.offerable(try await decode(
            KanbanModelOptionsResponse.self,
            path: scoped(Self.namespace + "/model-options"),
            keptAs: KeptRoute.modelOptions,
            keepsIf: { !Self.offerable($0).isEmpty }
        ))
    }

    /// The models `profile` offers on the board's dashboard, with what
    /// Hermes says of each: the roster above names them alone. `default` is
    /// named too, as a dashboard can be started in another profile.
    func fetchModelProviders(profile: String) async throws -> [ProviderInfo] {
        AppState.modelProviders(in: try await request(
            path: DashboardPath.withExplicitProfile(AppState.KeptRoute.modelOptions, profile: profile),
            method: "GET",
            body: nil
        ))
    }

    static func offerable(_ response: KanbanModelOptionsResponse) -> [KanbanModelProviderOption] {
        response.providers.filter { !$0.slug.isEmpty && !$0.models.isEmpty }
    }

    func createTask(_ requestBody: KanbanCreateTaskRequest, board: String?) async throws -> KanbanCreateTaskResponse {
        let response = try await request(
            path: try withBoard(Self.namespace + "/tasks", slug: board),
            method: "POST",
            body: try encodedDictionary(requestBody)
        )
        return try decodeResponse(KanbanCreateTaskResponse.self, from: response)
    }

    @discardableResult
    func updateTask(id: String, board: String?, patch: KanbanTaskPatch) async throws -> KanbanTask? {
        guard !id.isEmpty else { throw KanbanServiceError.emptyTaskID }
        let response = try await request(
            path: try withBoard(Self.namespace + "/tasks/" + (try pathComponent(id)), slug: board),
            method: "PATCH",
            body: try encodedDictionary(patch)
        )
        return try decodeResponse(TaskEnvelope.self, from: response).task
    }

    func deleteTask(id: String, board: String?) async throws {
        guard !id.isEmpty else { throw KanbanServiceError.emptyTaskID }
        _ = try await request(
            path: try withBoard(Self.namespace + "/tasks/" + (try pathComponent(id)), slug: board),
            method: "DELETE",
            body: nil
        )
    }

    func addComment(taskID: String, board: String?, body: String, author: String = "conduit") async throws {
        guard !taskID.isEmpty else { throw KanbanServiceError.emptyTaskID }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        _ = try await request(
            path: try withBoard(Self.namespace + "/tasks/" + (try pathComponent(taskID)) + "/comments", slug: board),
            method: "POST",
            body: try encodedDictionary(KanbanCommentRequest(author: author, body: trimmed))
        )
    }

    func reassignTask(taskID: String, board: String?, profile: String?, reclaimFirst: Bool = true, reason: String? = nil) async throws {
        guard !taskID.isEmpty else { throw KanbanServiceError.emptyTaskID }
        _ = try await request(
            path: try withBoard(Self.namespace + "/tasks/" + (try pathComponent(taskID)) + "/reassign", slug: board),
            method: "POST",
            body: try encodedDictionary(KanbanReassignRequest(profile: profile, reclaimFirst: reclaimFirst, reason: reason))
        )
    }

    func reclaimTask(taskID: String, board: String?, reason: String? = nil) async throws {
        guard !taskID.isEmpty else { throw KanbanServiceError.emptyTaskID }
        _ = try await request(
            path: try withBoard(Self.namespace + "/tasks/" + (try pathComponent(taskID)) + "/reclaim", slug: board),
            method: "POST",
            body: try encodedDictionary(KanbanReclaimRequest(reason: reason))
        )
    }

    // MARK: - V3A: Orchestration settings (server-global; no board query)

    /// PUT /orchestration — only present patch fields are written; ""
    /// clears an override (server falls back to the active default profile).
    /// Returns the resolved echo the backend always answers with.
    func updateOrchestration(_ patch: KanbanOrchestrationPatch) async throws -> KanbanOrchestrationSettings {
        let response = try await request(
            path: scoped(Self.namespace + "/orchestration"),
            method: "PUT",
            body: try encodedDictionary(patch)
        )
        return try decodeResponse(KanbanOrchestrationSettings.self, from: response)
    }

    // MARK: - V3A: Profile routing descriptions (server-global; no board query)

    /// PATCH /profiles/{name} {description}. Empty text CLEARS the
    /// description; the backend stores user-authored text with
    /// description_auto=false so auto-generation never silently replaces it.
    func updateProfileDescription(profile: String, description: String) async throws {
        _ = try await request(
            path: scoped(Self.namespace + "/profiles/" + (try pathComponent(profile))),
            method: "PATCH",
            body: try encodedDictionary(ProfileDescriptionBody(description: description))
        )
    }

    /// POST /profiles/{name}/describe-auto {overwrite}. The generated text is
    /// PERSISTED immediately (description_auto=true). A non-ok outcome is NOT
    /// an HTTP error — the caller renders the backend reason inline.
    func autoDescribeProfile(profile: String, overwrite: Bool = true) async throws -> KanbanAutoDescribeResponse {
        let response = try await request(
            path: scoped(Self.namespace + "/profiles/" + (try pathComponent(profile)) + "/describe-auto"),
            method: "POST",
            body: ["overwrite": overwrite]
        )
        return try decodeResponse(KanbanAutoDescribeResponse.self, from: response)
    }

    // MARK: - V3A: Triage actions (Specify / Decompose)

    /// POST /tasks/{id}/specify — LLM-fleshes a TRIAGE task and promotes it
    /// to todo (recompute_ready may then promote it to ready). HTTP 200 does
    /// not imply success: {ok:false, reason} is a semantic refusal and throws
    /// actionDeclined(reason) so callers display the backend reason verbatim.
    func specifyTask(id: String, board: String?, author: String = "conduit") async throws -> KanbanSpecifyResponse {
        guard !id.isEmpty else { throw KanbanServiceError.emptyTaskID }
        let response = try await request(
            path: try withBoard(Self.namespace + "/tasks/" + (try pathComponent(id)) + "/specify", slug: board),
            method: "POST",
            body: try encodedDictionary(TriageActionAuthorBody(author: author))
        )
        let outcome = try decodeResponse(KanbanSpecifyResponse.self, from: response)
        guard outcome.ok else {
            throw KanbanServiceError.actionDeclined(reason: outcome.reason ?? AppLocalization.string("Hermes declined to specify this task.", table: .tasks))
        }
        return outcome
    }

    /// POST /tasks/{id}/decompose — LLM-fans a TRIAGE task into a child graph
    /// (children created, sibling dependency edges, root kept as parent of the
    /// graph and promoted to todo). Same semantic-failure contract as
    /// specify. The response is NOT authoritative board state: callers reload
    /// the board and the root task afterwards.
    func decomposeTask(id: String, board: String?, author: String = "conduit") async throws -> KanbanDecomposeResponse {
        guard !id.isEmpty else { throw KanbanServiceError.emptyTaskID }
        let response = try await request(
            path: try withBoard(Self.namespace + "/tasks/" + (try pathComponent(id)) + "/decompose", slug: board),
            method: "POST",
            body: try encodedDictionary(TriageActionAuthorBody(author: author))
        )
        let outcome = try decodeResponse(KanbanDecomposeResponse.self, from: response)
        guard outcome.ok else {
            throw KanbanServiceError.actionDeclined(reason: outcome.reason ?? AppLocalization.string("Hermes declined to decompose this task.", table: .tasks))
        }
        return outcome
    }

    // MARK: - V3A: Manual dispatcher nudge

    /// Immediate POST /dispatch for the captured board (board menu action).
    /// Unlike the debounced auto-nudge this posts right away so the operator
    /// gets direct feedback. Response counters are intentionally ignored: the
    /// desktop renders nothing from them and Conduit must not fabricate
    /// diagnostics.
    func nudgeDispatcher(board: String?) async throws {
        _ = try await request(
            path: try withBoard(Self.namespace + "/dispatch", slug: board),
            method: "POST",
            body: [:]
        )
    }

    // MARK: - Dispatcher nudge

    /// Schedule the upstream-equivalent acceleration hint for the backend
    /// dispatcher. True fire-and-forget: returns immediately (it never blocks
    /// or outlives a mutation's success), coalesces rapid writes onto one
    /// debounced timer, and swallows its own failures - the periodic backend
    /// tick remains the fallback. The board scope is captured now so a later
    /// board switch cannot retarget an already-scheduled nudge.
    func scheduleDispatcherNudge(board: String?) {
        pendingDispatcherNudge?.cancel()
        let capturedBoard = board
        let debounce = nudgeDebounceIntervalNanoseconds
        pendingDispatcherNudge = Task { [weak self] in
            try? await Task.sleep(nanoseconds: debounce)
            if Task.isCancelled { return }
            guard let self else { return }
            // Dispatch is an acceleration hint, never a mutation dependency:
            // `try?` swallows a bad board slug and a failed request alike.
            _ = try? await self.request(
                path: try self.withBoard(Self.namespace + "/dispatch", slug: capturedBoard),
                method: "POST",
                body: [:]
            )
        }
    }

    /// Test seam: awaits (without cancelling) any in-flight debounced nudge.
    func awaitPendingDispatcherNudgeForTesting() async {
        await pendingDispatcherNudge?.value
        pendingDispatcherNudge = nil
    }

    /// POST /boards (V3B). The upstream contract is idempotent on slug
    /// collision (create_board returns existing metadata) and validates the
    /// slug (lowercase alnum, 1-64 chars, \-_ allowed after the first char).
    /// switch is sent EXPLICITLY false: Conduit never mutates the server-wide
    /// current-board pointer; selection after create is Conduit-local.
    func createBoard(_ payload: KanbanCreateBoardRequest) async throws -> KanbanBoardMetadata {
        let response = try await request(
            path: scoped(Self.namespace + "/boards"),
            method: "POST",
            body: try encodedDictionary(payload)
        )
        return try decodeResponse(BoardEnvelope.self, from: response).board
    }

    /// PATCH /boards/{slug} (V3B). Tri-state field semantics match upstream
    /// RenameBoardBody: omitted = leave unchanged, "" = clear (workdir /
    /// project), value = set (workdir validated server-side). Slug immutable.
    func updateBoard(slug: String, patch: KanbanUpdateBoardPatch) async throws -> KanbanBoardMetadata {
        let response = try await request(
            path: scoped(Self.namespace + "/boards/" + (try pathComponent(slug))),
            method: "PATCH",
            body: try encodedDictionary(patch)
        )
        return try decodeResponse(BoardEnvelope.self, from: response).board
    }

    /// DELETE /boards/{slug} WITHOUT the delete query → upstream archives the
    /// board (moves its directory under _archived/; recoverable). The
    /// hard-delete query option is intentionally never sent by Conduit. The
    /// result envelope is decoded so the caller can verify the action really
    /// was an archive.
    func archiveBoard(slug: String) async throws -> KanbanDeleteBoardResult {
        let response = try await request(
            path: scoped(Self.namespace + "/boards/" + (try pathComponent(slug))),
            method: "DELETE",
            body: nil
        )
        return try decodeResponse(DeleteBoardEnvelope.self, from: response).result
    }

    // MARK: - V3C: Bulk operations

    /// POST /tasks/bulk (board-scoped). The backend iterates IDs INDEPENDENTLY
    /// (no rollback, no transaction) and returns per-ID outcomes; HTTP 200
    /// does not imply per-task success - the caller reconciles by ID.
    func bulkUpdateTasks(payload: KanbanBulkTaskRequest, board: String?) async throws -> KanbanBulkTaskResponse {
        let response = try await request(
            path: try withBoard(Self.namespace + "/tasks/bulk", slug: board),
            method: "POST",
            body: try encodedDictionary(payload)
        )
        return try decodeResponse(KanbanBulkTaskResponse.self, from: response)
    }

    /// Bulk-delete fan-out (Desktop parity; NO /tasks/bulk/delete route
    /// exists upstream). Issues ONE DELETE /tasks/{id} per ID under the
    /// caller-owned board context, collects every outcome, and ALWAYS
    /// settles every task - a per-task failure becomes {ok:false, error},
    /// never a thrown error that could cancel siblings. The caller performs
    /// ONE authoritative reconciliation afterwards.
    func deleteTasksFanout(ids: [String], board: String?) async -> [KanbanBulkTaskResult] {
        // Bounded fan-out (review F3): at most 8 concurrent DELETEs; every
        // child settles (a per-ID failure is captured, never thrown out of
        // the group - one task failure cannot cancel siblings).
        let chunkSize = 8
        var collected: [KanbanBulkTaskResult] = []
        for chunk in ids.chunked(into: chunkSize) {
            let results = await withTaskGroup(of: KanbanBulkTaskResult.self) { group in
                for id in chunk {
                    group.addTask {
                        do {
                            _ = try await self.request(
                                path: try self.withBoard(Self.namespace + "/tasks/" + (try self.pathComponent(id)), slug: board),
                                method: "DELETE",
                                body: nil
                            )
                            return KanbanBulkTaskResult(id: id, ok: true)
                        } catch {
                            return KanbanBulkTaskResult(id: id, ok: false, error: UserFacingError.message(for: error))
                        }
                    }
                }
                var results: [String: KanbanBulkTaskResult] = [:]
                for await result in group {
                    results[result.id] = result
                }
                return chunk.compactMap { results[$0] }
            }
            collected.append(contentsOf: results)
        }
        return collected
    }

    // MARK: - Transport helpers

    /// Read and decoded, the answer kept under `route` when it's named and
    /// there are answers to keep it in: only one that decodes and that
    /// `keeps`, so an answer Conduit can't read, or one with nothing to
    /// offer, never takes the last one's place.
    private func decode<T: Decodable>(
        _ type: T.Type,
        path: String,
        keptAs route: String? = nil,
        keepsIf keeps: (T) -> Bool = { _ in true }
    ) async throws -> T {
        guard let route, let answers else {
            return try decodeResponse(type, from: try await request(path: path, method: "GET", body: nil))
        }
        var decoded: T?
        do {
            let response = try await answers.keep(route, false, {
                let response = try await self.request(path: path, method: "GET", body: nil)
                let value = try self.decodeResponse(type, from: response)
                decoded = value
                guard keeps(value) else { throw NotKept() }
                return response
            })
            return try decoded ?? decodeResponse(type, from: response)
        } catch is NotKept {
            // Answered all the same.
            guard let decoded else { throw HermesError.invalidResponse }
            return decoded
        }
    }

    /// Ends a read whose answer isn't kept (`decode`'s `keeps`).
    private struct NotKept: Error {}

    /// An answer kept under one of `KeptRoute`'s routes, decoded as Hermes'
    /// would be, or nil.
    static func kept<T: Decodable>(_ type: T.Type, from answer: [String: Any]?) -> T? {
        guard let answer, let data = try? JSONSerialization.data(withJSONObject: answer) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private func request(path: String, method: String, body: [String: Any]?) async throws -> [String: Any] {
        try await requester.requestJSON(
            path: path,
            method: method,
            body: body,
            timeoutMilliseconds: 20_000,
            maxResponseBytes: DataURLLimits.maxJSONResponseBytes
        )
    }

    private func decodeResponse<T: Decodable>(_ type: T.Type, from response: [String: Any]) throws -> T {
        guard JSONSerialization.isValidJSONObject(response), let data = try? JSONSerialization.data(withJSONObject: response) else {
            throw KanbanServiceError.invalidResponse(AppLocalization.string("Hermes returned an unreadable Kanban response.", table: .tasks))
        }
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw KanbanServiceError.invalidResponse(AppLocalization.string("Hermes sent a Kanban reply Conduit didn't understand. Updating Hermes and Conduit usually fixes this.", table: .tasks))
        }
    }

    private func encodedDictionary<T: Encodable>(_ value: T) throws -> [String: Any] {
        let data = try encoder.encode(value)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw KanbanServiceError.invalidResponse(AppLocalization.string("Could not encode the Kanban request.", table: .tasks))
        }
        return object
    }

    private func scoped(_ path: String) -> String {
        // Reserved seam for future request-scoped parameters. Today the plugin
        // API takes no profile/scope query and must stay that way.
        path
    }

    /// Throwing query builder: board scope is data-integrity critical, so an
    /// unencodable parameter fails the request instead of silently vanishing
    /// (which would retarget the call at the backend's current board).
    private func withBoard(_ path: String, slug: String?, params: [String: String] = [:]) throws -> String {
        var values = params
        if let slug, !slug.isEmpty { values["board"] = slug }
        guard !values.isEmpty else { return path }
        let query = try values.keys.sorted().map { key -> String in
            guard let encodedKey = DashboardPath.encodedQueryComponent(key),
                  let encodedValue = DashboardPath.encodedQueryComponent(values[key] ?? "") else {
                throw KanbanServiceError.invalidQueryParameter(key)
            }
            return encodedKey + "=" + encodedValue
        }.joined(separator: "&")
        return query.isEmpty ? path : path + "?" + query
    }

    private func pathComponent(_ value: String) throws -> String {
        // Exact dot segments navigate URL directories: "tasks/.." would
        // normalize onto a parent route while keeping the PATCH/DELETE method.
        guard value != ".", value != ".." else {
            throw KanbanServiceError.invalidQueryParameter(value)
        }
        guard let encoded = DashboardPath.encodedQueryComponent(value), !encoded.isEmpty else {
            throw KanbanServiceError.invalidQueryParameter("id")
        }
        return encoded
    }

    private struct TaskEnvelope: Decodable { let task: KanbanTask? }
    private struct BoardEnvelope: Decodable { let board: KanbanBoardMetadata }
    private struct DeleteBoardEnvelope: Decodable { let result: KanbanDeleteBoardResult }
    private struct ProfileDescriptionBody: Encodable { let description: String }
    private struct TriageActionAuthorBody: Encodable { let author: String }

}

/// Bounded fan-out helper for bulk delete (V3C): stable ordering, no
/// dependency on the stdlib.
private extension Array {
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0, !isEmpty else { return [] }
        return stride(from: 0, to: count, by: size).map {
            Array(self[$0 ..< Swift.min($0 + size, count)])
        }
    }
}
