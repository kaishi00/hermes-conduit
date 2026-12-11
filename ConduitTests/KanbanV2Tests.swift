import XCTest
@testable import Conduit

/// Kanban V2 semantics: composer serialization, assignment/workspace/model
/// inheritance rules, lane policy, actions, diagnostics/dependencies decoding,
/// and worker-log context. V1's KanbanTests.swift remains untouched.
@MainActor
final class KanbanV2Tests: XCTestCase {

    // MARK: - Effective visible lane (V2 §9 regression)

    private func columns(_ names: [String]) -> [KanbanColumn] {
        names.map { KanbanColumn(name: $0) }
    }

    func testGlobalPlusUsesEffectiveVisibleLaneNotRawSelection() {
        // The user never tapped a chip (selected == nil), yet the UI resolved
        // Triage as the visible lane. The New Task initial status MUST follow
        // the effective lane, not fall back to Todo.
        let board = columns(["triage", "todo", "ready"])
        let lane = KanbanLanePolicy.effectiveSelectedLane(selected: nil, columns: board)
        XCTAssertEqual(lane, "triage")
        XCTAssertEqual(KanbanLanePolicy.newTaskInitialStatus(effectiveLane: lane), "triage")
    }

    func testColumnsBoardCreatesInTheScrolledColumn() {
        // The V2 sideways board never sets the chip selection: New task
        // follows the column it is scrolled to, else its leading column.
        let board = columns(["triage", "todo", "ready", "running"])
        XCTAssertEqual(
            KanbanLanePolicy.newTaskLane(columnsLayout: true, scrolledColumn: "ready", selected: nil, columns: board),
            "ready"
        )
        XCTAssertEqual(
            KanbanLanePolicy.newTaskLane(columnsLayout: true, scrolledColumn: nil, selected: nil, columns: board),
            "triage"
        )
        // A scrolled lane that left the snapshot falls back to the leading one.
        XCTAssertEqual(
            KanbanLanePolicy.newTaskLane(columnsLayout: true, scrolledColumn: "gone", selected: nil, columns: board),
            "triage"
        )
        // Scrolled to a locked lane: creation still collapses to Todo.
        let locked = KanbanLanePolicy.newTaskLane(columnsLayout: true, scrolledColumn: "running", selected: nil, columns: board)
        XCTAssertEqual(KanbanLanePolicy.newTaskInitialStatus(effectiveLane: locked), "todo")
        // The chip board ignores the scroll position.
        XCTAssertEqual(
            KanbanLanePolicy.newTaskLane(columnsLayout: false, scrolledColumn: "ready", selected: "todo", columns: board),
            "todo"
        )
        XCTAssertNil(KanbanLanePolicy.newTaskLane(columnsLayout: true, scrolledColumn: "ready", selected: nil, columns: []))
    }

    func testExplicitSelectionWinsAndLockedSelectionCollapsesToTodo() {
        let board = columns(["triage", "todo", "running"])
        XCTAssertEqual(
            KanbanLanePolicy.effectiveSelectedLane(selected: "todo", columns: board),
            "todo"
        )
        // A locked lane is never a valid creation target.
        let locked = KanbanLanePolicy.effectiveSelectedLane(selected: "running", columns: board)
        XCTAssertEqual(locked, "running", "locked lanes stay VIEWABLE")
        XCTAssertEqual(
            KanbanLanePolicy.newTaskInitialStatus(effectiveLane: locked),
            "todo",
            "creation on a locked lane collapses to the default unlocked status"
        )
    }

    func testAllLockedBoardStillResolvesFirstLane() {
        let board = columns(["review", "scheduled"])
        XCTAssertEqual(KanbanLanePolicy.effectiveSelectedLane(selected: nil, columns: board), "review")
        XCTAssertNil(KanbanLanePolicy.effectiveSelectedLane(selected: nil, columns: []))
        XCTAssertEqual(KanbanLanePolicy.newTaskInitialStatus(effectiveLane: nil), "todo")
    }

    func testMissingSelectedLaneFallsBackToUnlockedDefault() {
        // selected references a column that left the snapshot (e.g. archived).
        let board = columns(["ready", "done"])
        XCTAssertEqual(
            KanbanLanePolicy.effectiveSelectedLane(selected: "vanished", columns: board),
            "ready"
        )
    }

    // MARK: - Assignment Default / Profile / Parked (V2 §2)

    func testAssigneeSelectionMatchesUpstreamWireSemantics() {
        // Default sends the RESOLVED orchestration default — never silently nil.
        XCTAssertEqual(
            KanbanAssigneeSelection.inheritDefault.requestValue(resolvedDefaultAssignee: "archimedes"),
            "archimedes"
        )
        XCTAssertEqual(
            KanbanAssigneeSelection.inheritDefault.requestValue(resolvedDefaultAssignee: "   "),
            "default",
            "empty resolution falls back to 'default' like the desktop dialog"
        )
        // Parked OMITS assignee entirely (backend nil = unassigned).
        XCTAssertNil(KanbanAssigneeSelection.parked.requestValue(resolvedDefaultAssignee: "archimedes"))
        // Explicit profile pins that profile.
        XCTAssertEqual(
            KanbanAssigneeSelection.profile("lancelot").requestValue(resolvedDefaultAssignee: "archimedes"),
            "lancelot"
        )
    }

    // MARK: - Workspace default + override serialization (V2 §3)

    func testBoardDefaultWorkspaceKindInitializesComposer() {
        XCTAssertEqual(KanbanWorkspaceKind.initialKind(boardDefault: nil), .scratch)
        XCTAssertEqual(KanbanWorkspaceKind.initialKind(boardDefault: ""), .scratch)
        XCTAssertEqual(KanbanWorkspaceKind.initialKind(boardDefault: "worktree"), .worktree)
        XCTAssertEqual(KanbanWorkspaceKind.initialKind(boardDefault: "dir"), .dir)
        XCTAssertEqual(KanbanWorkspaceKind.initialKind(boardDefault: "scratch"), .scratch)
        XCTAssertEqual(KanbanWorkspaceKind.initialKind(boardDefault: "  Worktree "), .worktree, "case/space tolerant")
        XCTAssertEqual(KanbanWorkspaceKind.initialKind(boardDefault: "banana"), .scratch, "unknown falls back to backend scratch default")
    }

    func testExplicitWorkspaceOverrideSerializesCorrectly() throws {
        var draft = KanbanComposerDraft()
        draft.title = "Worktree task"
        draft.workspaceKind = .worktree
        draft.workspacePath = " /repos/hermes-agent "
        let request = try KanbanComposerValidator.makeRequest(from: draft, resolvedDefaultAssignee: "default")
        XCTAssertEqual(request.workspaceKind, "worktree")
        XCTAssertEqual(request.workspacePath, "/repos/hermes-agent", "path trimmed and sent for worktree")

        draft.workspaceKind = .scratch
        draft.workspacePath = ""
        let scratchRequest = try KanbanComposerValidator.makeRequest(from: draft, resolvedDefaultAssignee: "default")
        XCTAssertEqual(scratchRequest.workspaceKind, "scratch")
        XCTAssertNil(scratchRequest.workspacePath, "scratch never carries a path")
    }

    func testScratchWithPathIsAnInvalidCombination() {
        var draft = KanbanComposerDraft()
        draft.title = "Bad combo"
        draft.workspaceKind = .scratch
        draft.workspacePath = "/somewhere"
        XCTAssertThrowsError(try KanbanComposerValidator.makeRequest(from: draft, resolvedDefaultAssignee: "default")) { error in
            XCTAssertEqual(error as? KanbanDraftValidationError, .invalidWorkspacePath(.scratch))
        }
    }

    // MARK: - Model / provider / reasoning (V2 §4)

    func testModelOverrideInheritsByOmittingCreateFields() throws {
        var draft = KanbanComposerDraft()
        draft.title = "Inherit"
        let request = try KanbanComposerValidator.makeRequest(from: draft, resolvedDefaultAssignee: "default")
        XCTAssertNil(request.modelOverride)
        XCTAssertNil(request.providerOverride)
        XCTAssertNil(request.reasoningEffort)
    }

    func testModelOverrideSerializesModelProviderEffortOnCreate() throws {
        var draft = KanbanComposerDraft()
        draft.title = "Pinned"
        draft.modelOverride = TaskModelOverride(provider: "openai", model: "gpt-test", reasoningEffort: "high")
        let request = try KanbanComposerValidator.makeRequest(from: draft, resolvedDefaultAssignee: "default")
        XCTAssertEqual(request.modelOverride, "gpt-test")
        XCTAssertEqual(request.providerOverride, "openai")
        XCTAssertEqual(request.reasoningEffort, "high")

        // Provider without a model is meaningless upstream and must be omitted.
        draft.modelOverride = TaskModelOverride(provider: "openai", model: nil, reasoningEffort: nil)
        let providerOnly = try KanbanComposerValidator.makeRequest(from: draft, resolvedDefaultAssignee: "default")
        XCTAssertNil(providerOnly.modelOverride)
        XCTAssertNil(providerOnly.providerOverride)
    }

    func testReasoningEffortNoneIsARealValueAndUnknownIsRejected() throws {
        var draft = KanbanComposerDraft()
        draft.title = "Thinking off"
        draft.modelOverride = TaskModelOverride(reasoningEffort: "none")
        let request = try KanbanComposerValidator.makeRequest(from: draft, resolvedDefaultAssignee: "default")
        XCTAssertEqual(request.reasoningEffort, "none", "none = thinking OFF, not a clear")

        draft.modelOverride = TaskModelOverride(reasoningEffort: "maximum")
        XCTAssertThrowsError(try KanbanComposerValidator.validate(draft)) { error in
            XCTAssertEqual(error as? KanbanDraftValidationError, .invalidReasoningEffort("maximum"))
        }
    }

    func testModelOverridePatchCarriesValuesAndClearFlags() {
        let serverTask = makeTask(
            id: "t1",
            extra: [
                "model_override": "old-model",
                "provider_override": "old-provider",
                "reasoning_effort": "low"
            ]
        )

        // Back to inherit => explicit clear flags.
        let cleared = TaskModelOverride.patch(from: serverTask, to: TaskModelOverride())
        XCTAssertTrue(cleared.clearModelOverride)
        XCTAssertTrue(cleared.clearReasoningEffort)
        XCTAssertNil(cleared.modelOverride)

        // New model replaces; effort kept separate.
        let switched = TaskModelOverride.patch(
            from: serverTask,
            to: TaskModelOverride(provider: "anthropic", model: "claude-test", reasoningEffort: "high")
        )
        XCTAssertFalse(switched.clearModelOverride)
        XCTAssertEqual(switched.modelOverride, "claude-test")
        XCTAssertEqual(switched.providerOverride, "anthropic")
        XCTAssertEqual(switched.reasoningEffort, "high")

        // Dropping ONLY the model does not silently reset an explicit effort.
        let modelDropped = TaskModelOverride.patch(
            from: serverTask,
            to: TaskModelOverride(reasoningEffort: "ultra")
        )
        XCTAssertTrue(modelDropped.clearModelOverride)
        XCTAssertFalse(modelDropped.clearReasoningEffort)
        XCTAssertEqual(modelDropped.reasoningEffort, "ultra")
    }

    // MARK: - Skills (V2 §5)

    func testSelectedSkillsSerializeTrimmedAndDeduplicated() throws {
        var draft = KanbanComposerDraft()
        draft.title = "Skilled"
        draft.skills = [" github ", "translation", "github", "", "   ", "code-review"]
        let request = try KanbanComposerValidator.makeRequest(from: draft, resolvedDefaultAssignee: "default")
        XCTAssertEqual(request.skills, ["github", "translation", "code-review"])

        draft.skills = ["   "]
        let empty = try KanbanComposerValidator.makeRequest(from: draft, resolvedDefaultAssignee: "default")
        XCTAssertNil(empty.skills, "an all-blank selection serializes as absent")
    }

    // MARK: - Goal Mode (V2 §6)

    func testGoalModeSerializesWithOptionalMaxTurns() throws {
        var draft = KanbanComposerDraft()
        draft.title = "Goal"
        draft.goalMode = true
        draft.goalMaxTurns = 25
        let request = try KanbanComposerValidator.makeRequest(from: draft, resolvedDefaultAssignee: "default")
        XCTAssertTrue(request.goalMode)
        XCTAssertEqual(request.goalMaxTurns, 25)

        draft.goalMode = false
        let off = try KanbanComposerValidator.makeRequest(from: draft, resolvedDefaultAssignee: "default")
        XCTAssertFalse(off.goalMode)
        XCTAssertNil(off.goalMaxTurns, "turns only travel when Goal Mode is enabled")
    }

    func testGoalModeZeroTurnsRejectedWhenEnabled() {
        var draft = KanbanComposerDraft()
        draft.title = "Goal"
        draft.goalMode = true
        draft.goalMaxTurns = 0
        XCTAssertThrowsError(try KanbanComposerValidator.validate(draft)) { error in
            XCTAssertEqual(error as? KanbanDraftValidationError, .invalidGoalMaxTurns(0))
        }
        // Disabled Goal Mode with a stale turn value is fine.
        draft.goalMode = false
        XCTAssertNoThrow(try KanbanComposerValidator.validate(draft))
    }

    // MARK: - Parents (V2 §7)

    func testParentDependenciesSerializeAsList() throws {
        var draft = KanbanComposerDraft()
        draft.title = "Child"
        draft.parents = [" t_parent_1 "]
        let request = try KanbanComposerValidator.makeRequest(from: draft, resolvedDefaultAssignee: "default")
        XCTAssertEqual(request.parents, ["t_parent_1"])
    }

    func testDuplicateParentsAreSanitized() {
        let sanitized = KanbanComposerValidator.sanitizedParents(["a", "a", " b ", ""])
        XCTAssertEqual(sanitized, ["a", "b"])
    }

    // MARK: - Creation validation (V2 §8)

    func testEmptyTitleIsRejectedByTheValidationLayer() {
        let draft = KanbanComposerDraft()
        XCTAssertThrowsError(try KanbanComposerValidator.makeRequest(from: draft, resolvedDefaultAssignee: "x")) { error in
            XCTAssertEqual(error as? KanbanDraftValidationError, .emptyTitle)
        }
    }

    func testPriorityIsClampedNonNegative() throws {
        var draft = KanbanComposerDraft()
        draft.title = "P"
        draft.priority = -5
        let request = try KanbanComposerValidator.makeRequest(from: draft, resolvedDefaultAssignee: "d")
        XCTAssertEqual(request.priority, 0)
    }

    // MARK: - Actions (V2 §10)

    func testArchiveSendsArchivedStatusPatch() async throws {
        let requester = V2MockKanbanRequester()
        requester.responsesByPath["/api/plugins/kanban/tasks/t9"] = ["task": ["id": "t9", "title": "x", "status": "archived"]]
        let service = KanbanService(requester: requester)
        _ = try await service.updateTask(id: "t9", board: "alpha", patch: KanbanTaskPatch(status: "archived"))
        let call = try XCTUnwrap(requester.calls.last)
        XCTAssertEqual(call.method, "PATCH")
        XCTAssertTrue(call.path.hasPrefix("/api/plugins/kanban/tasks/t9?board=alpha"), call.path)
        XCTAssertEqual(call.body?["status"] as? String, "archived")
    }

    func testArchivePassesTheManualCapabilityGate() {
        // Upstream archive_task is reached via PATCH status='archived'; the
        // client capability matrix must not block it.
        XCTAssertTrue(KanbanStatusPresentation.canSelectManually("archived"))
    }

    func testDeleteRemainsDeleteMethod() async throws {
        let requester = V2MockKanbanRequester()
        let service = KanbanService(requester: requester)
        try await service.deleteTask(id: "t1", board: "beta")
        let call = try XCTUnwrap(requester.calls.last)
        XCTAssertEqual(call.method, "DELETE")
        XCTAssertTrue(call.path.contains("/tasks/t1"))
        XCTAssertTrue(call.path.contains("board=beta"))
    }

    func testMoveToRunningIsRefusedBeforeAnyTransport() async throws {
        var responses = standardKanbanResponses(boardSlug: "alpha")
        responses["/api/plugins/kanban/tasks/t1"] = ["task": ["id": "t1", "title": "x", "status": "todo"]]
        let requester = V2MockKanbanRequester(responsesByPath: responses)
        let store = makeStore(requester: requester)
        await store.refresh()

        do {
            _ = try await store.updateTask(id: "t1", patch: KanbanTaskPatch(status: "running"))
            XCTFail("manual move into Running must be refused")
        } catch {}
        XCTAssertFalse(requester.calls.contains { $0.method == "PATCH" })
    }

    func testShortIDHelperMatchesUpstreamSemantics() {
        XCTAssertEqual(KanbanShortID.of("t_abcdef123456"), "abcdef")
        XCTAssertEqual(KanbanShortID.of("abcdef123456"), "abcdef", "ids without prefix still shorten")
        XCTAssertEqual(KanbanShortID.of("t_ab"), "ab")
        XCTAssertEqual(KanbanShortID.of(nil), "")
    }

    // MARK: - Reassignment / reclaim (V2 §12, §19)

    func testReassignUsesDedicatedEndpointWithReclaimFirstBody() async throws {
        let requester = V2MockKanbanRequester()
        let service = KanbanService(requester: requester)
        try await service.reassignTask(taskID: "t7", board: "alpha", profile: "archimedes", reclaimFirst: true)
        let call = try XCTUnwrap(requester.calls.last)
        XCTAssertEqual(call.method, "POST")
        XCTAssertTrue(call.path.contains("/tasks/t7/reassign"))
        XCTAssertTrue(call.path.contains("board=alpha"))
        XCTAssertEqual(call.body?["profile"] as? String, "archimedes")
        XCTAssertEqual(call.body?["reclaim_first"] as? Bool, true)
    }

    func testReclaimUsesDedicatedEndpoint() async throws {
        let requester = V2MockKanbanRequester()
        let service = KanbanService(requester: requester)
        try await service.reclaimTask(taskID: "t7", board: "alpha", reason: "stuck")
        let call = try XCTUnwrap(requester.calls.last)
        XCTAssertTrue(call.path.contains("/tasks/t7/reclaim"))
        XCTAssertEqual(call.body?["reason"] as? String, "stuck")
    }

    func testStaleReassignCompletionCannotTouchNewServer() async throws {
        var responsesA = standardKanbanResponses(boardSlug: "a-board")
        responsesA["/api/plugins/kanban/profiles"] = ["profiles": [["name": "alpha-profile", "is_default": true, "description": "", "description_auto": false]]]
        let requesterA = V2MockKanbanRequester(responsesByPath: responsesA)
        let store = makeStore(requester: requesterA)
        await store.refresh()

        requesterA.hold(pathPrefix: "/api/plugins/kanban/tasks/t1/reassign")
        let mutation = Task { try? await store.reassignTask(taskID: "t1", profile: "beta-profile", reclaimFirst: true) }
        await Task.yield(); await Task.yield(); await Task.yield()

        let requesterB = V2MockKanbanRequester(responsesByPath: standardKanbanResponses(boardSlug: "b-board"))
        store.configure(requester: requesterB, serverIdentity: "https://b.test")
        await store.reload()
        let bCallsBeforeRelease = requesterB.calls.count

        requesterA.errorsByPath["/api/plugins/kanban/tasks/t1/reassign"] = MockRequestError.failed("A reassign exploded")
        requesterA.releaseAll()
        _ = await mutation.value

        XCTAssertNil(store.mutationErrorMessage, "stale completion must be inert on server B")
        XCTAssertFalse(store.isMutating)
        XCTAssertEqual(requesterB.calls.count, bCallsBeforeRelease)
    }

    // MARK: - Diagnostics & dependencies decoding (V2 §14, §15)

    func testMalformedDiagnosticsDoNotCrashDecoding() throws {
        let json = "{" +
            "\"id\":\"t1\",\"title\":\"x\",\"status\":\"blocked\"," +
            "\"diagnostics\":[" +
            "{\"kind\":\"stale_claim\",\"severity\":\"warning\",\"title\":\"Stale claim\",\"detail\":\"no heartbeat\",\"count\":\"3\",\"last_seen_at\":\"1700\",\"actions\":[{\"kind\":\"reclaim\",\"label\":\"Reclaim\"}]}," +
            "{\"severity\":123,\"actions\":\"not-an-array\",\"data\":{\"weird\":[1,2]}}" +
            "]}"
        let task = try JSONDecoder().decode(KanbanTask.self, from: Data(json.utf8))
        let diagnostics = try XCTUnwrap(task.diagnostics)
        XCTAssertEqual(diagnostics.count, 2, "hostile rows normalize instead of crashing or vanishing wholesale")
        XCTAssertEqual(diagnostics[0].count, 3, "stringly count decodes lossily")
        XCTAssertEqual(diagnostics[0].lastSeenAt, 1700)
        XCTAssertEqual(diagnostics[0].actions.first?.kind, "reclaim")
        XCTAssertEqual(diagnostics[1].kind, "", "missing identity text degrades to empty")
        XCTAssertEqual(diagnostics[1].severity, "123", "wrong-typed scalars degrade through the lossy string path")
        XCTAssertTrue(diagnostics[1].actions.isEmpty, "a non-array actions payload becomes an empty list")
    }

    func testDiagnosticCLIHintActionCarriesCommandPayload() throws {
        let json = "{" +
            "\"id\":\"t1\",\"title\":\"x\",\"status\":\"blocked\"," +
            "\"diagnostics\":[{\"kind\":\"k\",\"severity\":\"error\",\"title\":\"T\",\"detail\":\"D\",\"count\":1," +
            "\"actions\":[{\"kind\":\"cli_hint\",\"label\":\"Copy fix\",\"payload\":{\"command\":\"hermes kanban reclaim t1\"}}]}]}"
        let task = try JSONDecoder().decode(KanbanTask.self, from: Data(json.utf8))
        let action = try XCTUnwrap(task.diagnostics?.first?.actions.first)
        XCTAssertEqual(action.payload?["command"]?.stringValue, "hermes kanban reclaim t1")
    }

    func testDependencyLinksDecodeIntoParentsAndChildren() throws {
        let json = "{" +
            "\"task\":{\"id\":\"kid\",\"title\":\"child\",\"status\":\"blocked\"}," +
            "\"comments\":[],\"events\":[],\"attachments\":[]," +
            "\"links\":{\"parents\":[\"t_parent\"],\"children\":[\"t_grand\"]}," +
            "\"child_results\":[],\"runs\":[]}"
        let detail = try JSONDecoder().decode(KanbanTaskDetail.self, from: Data(json.utf8))
        XCTAssertEqual(detail.links.parents, ["t_parent"])
        XCTAssertEqual(detail.links.children, ["t_grand"])
    }

    // MARK: - Activity presentation (V2 §16)

    private func makeEvent(kind: String, payload: [String: AnyCodable] = [:]) -> KanbanEvent {
        KanbanEvent(id: "1", taskID: "t", kind: kind, payload: payload.isEmpty ? nil : .object(payload), createdAt: 100)
    }

    func testKnownActivityEventsMapToHumanRows() {
        let moved = KanbanActivityFormatter.row(for: makeEvent(kind: "status", payload: ["status": .string("ready")]))
        XCTAssertEqual(moved.label, "Moved to Ready")

        let assigned = KanbanActivityFormatter.row(for: makeEvent(kind: "assigned", payload: ["assignee": .string("arch")]))
        XCTAssertEqual(assigned.label, "Assigned to arch")

        let unassigned = KanbanActivityFormatter.row(for: makeEvent(kind: "assigned", payload: [:]))
        XCTAssertEqual(unassigned.label, "Unassigned")

        let spawned = KanbanActivityFormatter.row(for: makeEvent(kind: "spawned", payload: ["pid": .number(4242)]))
        XCTAssertEqual(spawned.label, "Worker started")
        XCTAssertEqual(spawned.detail, "pid 4242")

        let claimedFromReview = KanbanActivityFormatter.row(for: makeEvent(kind: "claimed", payload: ["source_status": .string("review")]))
        XCTAssertEqual(claimedFromReview.label, "Claimed from review")
    }

    func testUnknownActivityEventGetsGracefulFallback() {
        let row = KanbanActivityFormatter.row(
            for: makeEvent(kind: "quantum_sync", payload: ["shard": .string("a"), "level": .number(2)])
        )
        XCTAssertEqual(row.label, "Quantum Sync", "unknown kinds become readable words")
        XCTAssertEqual(row.detail, "level=2 shard=a", "scalar payload folds into detail; no raw JSON dump, no crash")

        let emptyRow = KanbanActivityFormatter.row(for: makeEvent(kind: "mystery"))
        XCTAssertEqual(emptyRow.label, "Mystery")
        XCTAssertNil(emptyRow.detail)
    }

    func testParentReopenedReasonIsExplained() {
        let row = KanbanActivityFormatter.row(
            for: makeEvent(kind: "status", payload: ["status": .string("blocked"), "reason": .string("parent_reopened"), "parent": .string("t_p")])
        )
        XCTAssertEqual(row.detail, "parent t_p reopened")
    }

    // MARK: Blocked question

    private func blockedDetail(events: [KanbanEvent] = [], runsJSON: String = "[]") throws -> KanbanTaskDetail {
        let runs = try JSONDecoder().decode([KanbanRun].self, from: Data(runsJSON.utf8))
        return KanbanTaskDetail(task: KanbanTask(id: "t", title: "T", status: "blocked"), events: events, runs: runs)
    }

    func testBlockedQuestionIsNewestBlockedEventReason() throws {
        let detail = try blockedDetail(events: [
            KanbanEvent(id: "2", taskID: "t", kind: "blocked", payload: .object(["reason": .string("Which API key?")]), createdAt: 200),
            KanbanEvent(id: "1", taskID: "t", kind: "blocked", payload: .object(["reason": .string("old question")]), createdAt: 100),
            KanbanEvent(id: "3", taskID: "t", kind: "commented", payload: .object(["author": .string("me")]), createdAt: 300),
        ])
        XCTAssertEqual(KanbanBlockedQuestion.reason(in: detail), "Which API key?")
    }

    func testBlockedQuestionTieGoesToTheFirstEventBecauseEventsAreNewestFirst() throws {
        let detail = try blockedDetail(events: [
            KanbanEvent(id: "2", taskID: "t", kind: "blocked", payload: .object(["reason": .string("new question")]), createdAt: 100),
            KanbanEvent(id: "1", taskID: "t", kind: "blocked", payload: .object(["reason": .string("old question")]), createdAt: 100),
        ])
        XCTAssertEqual(KanbanBlockedQuestion.reason(in: detail), "new question")
    }

    func testBlockedEventWithoutTimestampCountsAsNewest() throws {
        let detail = try blockedDetail(events: [
            KanbanEvent(id: "2", taskID: "t", kind: "blocked", payload: .object(["reason": .string("untimed question")])),
            KanbanEvent(id: "1", taskID: "t", kind: "blocked", payload: .object(["reason": .string("old question")]), createdAt: 100),
        ])
        XCTAssertEqual(KanbanBlockedQuestion.reason(in: detail), "untimed question")
    }

    func testOldQuestionIsStaleOnceANewerDependencyBlockFollows() throws {
        let detail = try blockedDetail(events: [
            KanbanEvent(id: "3", taskID: "t", kind: "status", payload: .object(["status": .string("blocked"), "reason": .string("parent_reopened")]), createdAt: 300),
            KanbanEvent(id: "2", taskID: "t", kind: "unblocked", payload: .object(["status": .string("ready")]), createdAt: 200),
            KanbanEvent(id: "1", taskID: "t", kind: "blocked", payload: .object(["reason": .string("old question")]), createdAt: 100),
        ])
        XCTAssertNil(KanbanBlockedQuestion.reason(in: detail), "the current block is a dependency block, not the old question")
    }

    func testStatusRowLoggedWithTheBlockDoesNotHideTheQuestion() throws {
        let detail = try blockedDetail(events: [
            KanbanEvent(id: "2", taskID: "t", kind: "status", payload: .object(["status": .string("blocked")]), createdAt: 100),
            KanbanEvent(id: "1", taskID: "t", kind: "blocked", payload: .object(["reason": .string("Which branch?")]), createdAt: 100),
        ])
        XCTAssertEqual(KanbanBlockedQuestion.reason(in: detail), "Which branch?", "a same-second status row is the block itself, not a newer block")
    }

    func testCommentsAfterTheBlockDoNotHideTheQuestion() throws {
        let detail = try blockedDetail(events: [
            KanbanEvent(id: "2", taskID: "t", kind: "commented", payload: .object(["author": .string("me")]), createdAt: 200),
            KanbanEvent(id: "1", taskID: "t", kind: "blocked", payload: .object(["reason": .string("Which branch?")]), createdAt: 100),
        ])
        XCTAssertEqual(KanbanBlockedQuestion.reason(in: detail), "Which branch?")
    }

    func testManualBlockWithoutReasonHasNoQuestion() throws {
        let detail = try blockedDetail(
            events: [KanbanEvent(id: "1", taskID: "t", kind: "blocked", createdAt: 100)],
            runsJSON: #"[{"id": "r1", "status": "done", "outcome": "blocked", "summary": "stale run question", "ended_at": 50}]"#
        )
        XCTAssertNil(KanbanBlockedQuestion.reason(in: detail), "the newest block is manual; an older run's question must not resurface")
    }

    func testBlockedQuestionFallsBackToNewestBlockedRun() throws {
        let detail = try blockedDetail(runsJSON: #"""
        [
          {"id": "r1", "status": "done", "outcome": "blocked", "summary": "first", "ended_at": 100},
          {"id": "r2", "status": "blocked", "summary": "Need the repo URL", "error": "traceback", "ended_at": 200},
          {"id": "r3", "status": "done", "outcome": "completed", "summary": "done", "ended_at": 300}
        ]
        """#)
        XCTAssertEqual(KanbanBlockedQuestion.reason(in: detail), "Need the repo URL", "a run marked blocked only by status still counts")
    }

    func testRunFallbackSurvivesOlderTransitionsButNotNewerOnes() throws {
        let runs = #"[{"id": "r1", "status": "done", "outcome": "blocked", "summary": "Which region?", "ended_at": 200}]"#
        let claimedBefore = try blockedDetail(
            events: [KanbanEvent(id: "1", taskID: "t", kind: "claimed", createdAt: 100)],
            runsJSON: runs
        )
        XCTAssertEqual(KanbanBlockedQuestion.reason(in: claimedBefore), "Which region?")
        let unblockedAfter = try blockedDetail(
            events: [KanbanEvent(id: "1", taskID: "t", kind: "unblocked", createdAt: 300)],
            runsJSON: runs
        )
        XCTAssertNil(KanbanBlockedQuestion.reason(in: unblockedAfter))
    }

    // Issue #1601: Hermes logs a task created already Blocked as a `blocked`
    // event whose reason is the code `initial_status`, not a question.
    func testTaskCreatedBlockedWaitsOnYouWithoutAQuestion() throws {
        let detail = try blockedDetail(events: [
            KanbanEvent(id: "2", taskID: "t", kind: "blocked", payload: .object(["reason": .string("initial_status"), "status": .string("blocked"), "actor": .string("user")]), createdAt: 100),
            KanbanEvent(id: "1", taskID: "t", kind: "created", payload: .object(["status": .string("blocked")]), createdAt: 100),
        ])
        XCTAssertEqual(KanbanBlockedQuestion.wait(in: detail), .createdBlocked)
        XCTAssertNil(KanbanBlockedQuestion.reason(in: detail), "initial_status is not a question, so no Reply & unblock")
    }

    // A tester's build 296 screenshots: Hermes keeps a block an agent or a
    // person set after its blockers finish, so the screen says so, but only
    // once every blocker is known to be done or archived.
    func testBlockersFinishedOnlyWhenEveryBlockerIsKnownDone() {
        XCTAssertTrue(KanbanBlockedQuestion.blockersFinished(["done"]))
        XCTAssertTrue(KanbanBlockedQuestion.blockersFinished(["done", "archived"]))
        XCTAssertFalse(KanbanBlockedQuestion.blockersFinished([]), "no blockers at all")
        XCTAssertFalse(KanbanBlockedQuestion.blockersFinished(["done", "running"]))
        XCTAssertFalse(KanbanBlockedQuestion.blockersFinished(["done", nil]), "a blocker the board doesn't show isn't known to be done")
    }

    func testBlockersFinishedReadsTheDetailsOwnLinkTasks() throws {
        let json = #"""
        {"task": {"id": "t", "title": "T", "status": "blocked"},
         "links": {"parents": ["p1", "p2"], "children": ["c"]},
         "link_tasks": [{"id": "p1", "title": "P1", "status": "done"}, {"id": "p2", "title": "P2", "status": "archived"}, {"id": "c", "title": "C", "status": "todo"}]}
        """#
        let detail = try JSONDecoder().decode(KanbanTaskDetail.self, from: Data(json.utf8))
        XCTAssertTrue(KanbanBlockedQuestion.blockersFinished(in: detail))
        var reopened = detail
        reopened.linkTasks[1].status = "ready"
        XCTAssertFalse(KanbanBlockedQuestion.blockersFinished(in: reopened))
        reopened.linkTasks = []
        XCTAssertFalse(KanbanBlockedQuestion.blockersFinished(in: reopened), "a Hermes that sends no link_tasks shows no note")
    }

    func testCreatedBlockedTaskMovedOnNoLongerWaits() throws {
        let detail = try blockedDetail(events: [
            KanbanEvent(id: "2", taskID: "t", kind: "unblocked", createdAt: 200),
            KanbanEvent(id: "1", taskID: "t", kind: "blocked", payload: .object(["reason": .string("initial_status")]), createdAt: 100),
        ])
        XCTAssertNil(KanbanBlockedQuestion.wait(in: detail))
    }

    func testBlockedRunWithoutSummaryWaitsOnYouWithoutAQuestion() throws {
        let detail = try blockedDetail(runsJSON: #"[{"id": "r1", "status": "done", "outcome": "blocked", "ended_at": 100}]"#)
        XCTAssertEqual(KanbanBlockedQuestion.wait(in: detail), .noReason)
        XCTAssertNil(KanbanBlockedQuestion.reason(in: detail))
        XCTAssertNil(KanbanBlockedQuestion.wait(in: try blockedDetail()), "no block recorded at all")
    }

    func testManualBlockWaitsOnYouAndADependencyBlockDoesNot() throws {
        let manual = try blockedDetail(events: [KanbanEvent(id: "1", taskID: "t", kind: "blocked", createdAt: 100)])
        XCTAssertEqual(KanbanBlockedQuestion.wait(in: manual), .noReason)
        let dependency = try blockedDetail(events: [
            KanbanEvent(id: "2", taskID: "t", kind: "status", payload: .object(["status": .string("blocked"), "reason": .string("parent_reopened")]), createdAt: 200),
            KanbanEvent(id: "1", taskID: "t", kind: "blocked", payload: .object(["reason": .string("initial_status")]), createdAt: 100),
        ])
        XCTAssertNil(KanbanBlockedQuestion.wait(in: dependency), "Dependencies says what a dependency block waits for")
    }

    func testCreatedBlockedActivityRowsReadInWords() {
        let blocked = KanbanActivityFormatter.row(for: makeEvent(kind: "blocked", payload: ["reason": .string("initial_status")]))
        XCTAssertEqual(blocked.label, "Blocked")
        XCTAssertEqual(blocked.detail, "Created as Blocked")
        let asked = KanbanActivityFormatter.row(for: makeEvent(kind: "blocked", payload: ["reason": .string("Which branch?")]))
        XCTAssertEqual(asked.detail, "Which branch?")
        let created = KanbanActivityFormatter.row(for: makeEvent(kind: "created", payload: ["status": .string("blocked"), "assignee": .string("atlas")]))
        XCTAssertEqual(created.detail, "as Blocked for atlas")
        let unassigned = KanbanActivityFormatter.row(for: makeEvent(kind: "created", payload: ["status": .string("ready")]))
        XCTAssertEqual(unassigned.detail, "as Ready")
    }

    func testBlockedRunErrorIsNeverShownAsTheQuestion() throws {
        let detail = try blockedDetail(runsJSON: #"[{"id": "r1", "status": "done", "outcome": "blocked", "error": "Traceback: boom", "ended_at": 100}]"#)
        XCTAssertNil(KanbanBlockedQuestion.reason(in: detail))
        XCTAssertEqual(KanbanBlockedQuestion.wait(in: detail), .noReason, "the error stays hidden; the task still waits on you")
    }

    // MARK: - Runs presentation (V2 §17)

    func testRunFailureClassificationMatchesUpstreamSet() {
        for outcome in ["crashed", "failed", "timed_out", "gave_up"] {
            let run = makeRun(outcome: outcome)
            XCTAssertTrue(KanbanRunPresentation.isFailed(run), outcome)
        }
        XCTAssertFalse(KanbanRunPresentation.isFailed(makeRun(outcome: "completed")))
        XCTAssertFalse(KanbanRunPresentation.isFailed(makeRun(outcome: nil, status: "completed")))
        XCTAssertTrue(KanbanRunPresentation.isFailed(makeRun(outcome: nil, status: "failed")), "falls back through status")
    }

    func testRunDurationFormatting() {
        let english = Locale(identifier: "en_US")
        XCTAssertEqual(KanbanRunPresentation.durationText(start: 100, end: 130, locale: english), "30s")
        XCTAssertEqual(KanbanRunPresentation.durationText(start: 100, end: 220, locale: english), "2m")
        XCTAssertEqual(KanbanRunPresentation.durationText(start: 100, end: 5000, locale: english), "1h")
        XCTAssertEqual(KanbanCompactDuration.text(seconds: 7_199, locale: english), "1h", "whole units: 1h 59m reads 1h")
        XCTAssertEqual(KanbanCompactDuration.text(seconds: 90_000, locale: english), "1d")
        XCTAssertEqual(KanbanCompactDuration.text(seconds: 0, locale: english), "0s")
        XCTAssertNil(KanbanRunPresentation.durationText(start: nil, end: 200))
        XCTAssertNil(KanbanRunPresentation.durationText(start: 300, end: 100), "end before start is not a duration")
    }

    // MARK: - Worker log context (V2 §18)

    func testWorkerLogFetchPinsBoardAndTail() async throws {
        let requester = V2MockKanbanRequester()
        requester.responsesByPath["/api/plugins/kanban/tasks/t1/log"] = [
            "exists": true, "size_bytes": 12, "content": "hello\nworld", "truncated": false
        ]
        let service = KanbanService(requester: requester)
        let log = try await service.fetchTaskLog(id: "t1", board: "alpha", tailBytes: 65_536)
        XCTAssertTrue(log.exists)
        XCTAssertEqual(log.content, "hello\nworld")
        let call = try XCTUnwrap(requester.calls.last)
        XCTAssertTrue(call.path.contains("/tasks/t1/log?"), call.path)
        XCTAssertTrue(call.path.contains("tail=65536"), call.path)
        XCTAssertTrue(call.path.contains("board=alpha"), call.path)
    }

    func testStoreWorkerLogUsesLoadedSnapshotBoard() async throws {
        var responses = standardKanbanResponses(boardSlug: "alpha")
        responses["/api/plugins/kanban/tasks/t-log/log?board=alpha&tail=1024"] = [
            "exists": true, "size_bytes": 1, "content": "x", "truncated": false
        ]
        let requester = V2MockKanbanRequester(responsesByPath: responses)
        let store = makeStore(requester: requester)
        await store.selectBoard(slug: "alpha")
        let log = try await store.fetchTaskLog(id: "t-log", tailBytes: 1024)
        XCTAssertTrue(log.exists)
        XCTAssertTrue(
            requester.calls.contains { $0.path.contains("/tasks/t-log/log?board=alpha&tail=1024") },
            requester.calls.map(\.path).joined(separator: " | ")
        )
    }

    func testWorkerLogRenderTailCapsAndKeepsNewest() {
        let huge = String(repeating: "x", count: 70_000)
        let rendered = KanbanWorkerLogScreen.renderTail(huge)
        XCTAssertLessThanOrEqual(rendered.count, KanbanWorkerLogScreen.maxRenderedCharacters + 40)
        XCTAssertTrue(rendered.hasPrefix("[older output omitted]"))
        XCTAssertEqual(KanbanWorkerLogScreen.renderTail("small"), "small")
    }

    // MARK: - Model options decoding (V2 §4)

    func testModelOptionsDecodeTolerantly() async throws {
        let empty = try JSONDecoder().decode(KanbanModelOptionsResponse.self, from: Data("{}".utf8))
        XCTAssertTrue(empty.providers.isEmpty)

        let json = "{" +
            "\"providers\":[" +
            "{\"slug\":\"openai\",\"label\":\"OpenAI\",\"models\":[\"gpt-a\",\"\",\"gpt-b\"]}," +
            "{\"models\":\"junk\"}" +
            "]}"
        let decoded = try JSONDecoder().decode(KanbanModelOptionsResponse.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.providers.count, 2, "hostile rows normalize instead of crashing")
        XCTAssertEqual(decoded.providers[0].models, ["gpt-a", "gpt-b"])
        // A row that isn't a provider drops alone, not the whole roster.
        let mixed = try JSONDecoder().decode(
            KanbanModelOptionsResponse.self,
            from: Data(#"{"providers":[{"slug":"openai","models":["gpt-a"]},"junk",null]}"#.utf8)
        )
        XCTAssertEqual(mixed.providers.map(\.slug), ["openai"])

        // The service boundary drops unusable rows so the picker only ever
        // sees an offerable catalog.
        let mock = V2MockKanbanRequester()
        mock.responsesByPath["/api/plugins/kanban/model-options"] =
            try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] ?? [:]
        let service = KanbanService(requester: mock)
        let options = try await service.fetchModelOptions()
        XCTAssertEqual(options.count, 1)
        XCTAssertEqual(options[0].slug, "openai")
        XCTAssertEqual(options[0].models, ["gpt-a", "gpt-b"])
    }


    // MARK: - Review-pass hardening (render cap, walker termination, wire contracts)

    func testRenderTailStaysWithinBudgetEvenWithoutNewlines() {
        let budget = KanbanWorkerLogScreen.maxRenderedCharacters
        // Exactly at budget: returned verbatim, no marker.
        XCTAssertEqual(KanbanWorkerLogScreen.renderTail(String(repeating: "a", count: budget)).count, budget)
        // One over budget with NO newline anywhere: must still be capped.
        let rendered = KanbanWorkerLogScreen.renderTail(String(repeating: "x", count: budget + 1))
        XCTAssertLessThanOrEqual(rendered.count, budget)
        XCTAssertTrue(rendered.hasPrefix("[older output omitted]"))
    }

    func testRenderTailResumesAtLineBoundaryWhenAvailable() {
        let budget = KanbanWorkerLogScreen.maxRenderedCharacters
        var content = String(repeating: "=", count: budget - 10)
        content += "\nNEWEST LINE"
        let rendered = KanbanWorkerLogScreen.renderTail(content)
        XCTAssertTrue(rendered.hasSuffix("NEWEST LINE"))
        XCTAssertFalse(rendered.contains("======="), "mid-line prefix is trimmed to the line boundary")
    }

    func testHostileActionsArrayTerminatesDecoding() throws {
        // Every element is scalar junk: neither typed decode nor the AnyCodable
        // consumer has an easy row; the bounded walker must still terminate.
        let json = "{" +
            "\"id\":\"t1\",\"title\":\"x\",\"status\":\"blocked\"," +
            "\"diagnostics\":[{\"kind\":\"k\",\"severity\":\"error\",\"title\":\"T\",\"detail\":\"D\",\"count\":1," +
            "\"actions\":[1, true, \"text\", null]}]}"
        let task = try JSONDecoder().decode(KanbanTask.self, from: Data(json.utf8))
        XCTAssertEqual(task.diagnostics?.first?.actions.count, 0, "scalar junk normalizes to no actions")
    }

    func testModelOnlyPatchOmitsProviderSoBackendNullsIt() {
        // Backend contract (kanban_db.set_model_override): a PATCH carrying
        // model_override without provider_override writes provider=NULL — the
        // stale provider cannot survive a model-only edit. Conduit matches by
        // OMITTING the field (never sending "").
        let serverTask = makeTask(id: "t1", extra: [
            "model_override": "old-model",
            "provider_override": "old-provider"
        ])
        let patch = TaskModelOverride.patch(
            from: serverTask,
            to: TaskModelOverride(model: "new-model")
        )
        XCTAssertEqual(patch.modelOverride, "new-model")
        XCTAssertNil(patch.providerOverride, "omitted on the wire so the backend nulls the stored provider")
        XCTAssertFalse(patch.clearModelOverride)
    }

    // MARK: - Helpers

    private func makeTask(id: String, extra: [String: Any]) -> KanbanTask {
        var object: [String: Any] = ["id": id, "title": "T", "status": "todo"]
        for (key, value) in extra { object[key] = value }
        let data = try! JSONSerialization.data(withJSONObject: object)
        return try! JSONDecoder().decode(KanbanTask.self, from: data)
    }

    // MARK: - Full text behind a row

    func testRunFullTextKeepsTheWholeSummary() throws {
        let long = String(repeating: "All five children complete and live-verified. ", count: 40)
        let run = try makeRun(fields: ["summary": long])
        XCTAssertEqual(KanbanFullTextFormatter.runText(run), long)
    }

    func testRunFullTextShowsErrorAndSummaryUnderHeadingsThenMetadata() throws {
        let run = try makeRun(fields: ["error": "boom", "summary": "partial", "metadata": ["pr": 3100]])
        let text = KanbanFullTextFormatter.runText(run) ?? ""
        XCTAssertTrue(text.contains("### Error\n\n```\nboom\n```"), text)
        XCTAssertTrue(text.contains("### Summary\n\npartial"), text)
        XCTAssertTrue(text.contains("\"pr\" : 3100"), text)
    }

    func testOnlyRunsWithMoreToReadOpen() throws {
        XCTAssertFalse(KanbanFullTextFormatter.runHasMoreToRead(try makeRun(fields: ["error": "worker crashed: exit 137"])))
        XCTAssertTrue(KanbanFullTextFormatter.runHasMoreToRead(try makeRun(fields: ["summary": String(repeating: "verified ", count: 30)])))
        XCTAssertTrue(KanbanFullTextFormatter.runHasMoreToRead(try makeRun(fields: ["error": "boom", "summary": "partial"])))
        XCTAssertTrue(KanbanFullTextFormatter.runHasMoreToRead(try makeRun(fields: ["summary": "ok", "metadata": ["pr": 1]])))
        XCTAssertFalse(KanbanFullTextFormatter.runHasMoreToRead(try makeRun(fields: [:])))
    }

    func testRunWithNothingToReadHasNoFullText() throws {
        XCTAssertNil(KanbanFullTextFormatter.runText(try makeRun(fields: ["metadata": ["a": 1]])))
    }

    func testEventFullTextListsEveryPayloadEntryWhole() {
        let summary = String(repeating: "six signed PRs open with branch shas equal to PR heads; ", count: 20)
        let event = KanbanEvent(
            id: "1", taskID: "t", kind: "review_requested",
            payload: .object([
                "summary": .string(summary),
                "implementer": .string("default"),
                "checks": .array([.string("ci"), .string("review")]),
                "size": .number(2294)
            ]),
            createdAt: 100
        )
        XCTAssertEqual(
            KanbanFullTextFormatter.eventText(event),
            "implementer: default\n\nsize: 2294\n\nsummary: " + summary + "\n\nchecks:\n[\n  \"ci\",\n  \"review\"\n]"
        )
    }

    func testOnlyEventsWithMoreToReadOpen() {
        let claimed = KanbanEvent(id: "1", kind: "claimed", payload: .object(["source_status": .string("todo")]))
        XCTAssertFalse(KanbanFullTextFormatter.eventHasMoreToRead(claimed, detail: nil))
        let review = KanbanEvent(id: "2", kind: "review_requested", payload: .object([
            "summary": .string(String(repeating: "verified ", count: 20))
        ]))
        XCTAssertTrue(KanbanFullTextFormatter.eventHasMoreToRead(review, detail: nil))
        let nested = KanbanEvent(id: "3", kind: "x", payload: .object(["checks": .array([.string("ci")])]))
        XCTAssertTrue(KanbanFullTextFormatter.eventHasMoreToRead(nested, detail: nil))
        XCTAssertFalse(KanbanFullTextFormatter.eventHasMoreToRead(KanbanEvent(id: "4", kind: "heartbeat"), detail: nil))
    }

    func testWrappedWideTextStillOpens() throws {
        // Four logical lines, but sixty CJK characters wrap the first one.
        let error = String(repeating: "错", count: 60) + "\nx\nx\nx"
        XCTAssertTrue(KanbanFullTextFormatter.runHasMoreToRead(try makeRun(fields: ["error": error])))
        XCTAssertFalse(KanbanFullTextFormatter.textHasMoreToRead("short\nlines\nonly"))
    }

    func testShortCommentsDoNotOpen() {
        XCTAssertFalse(KanbanFullTextFormatter.textHasMoreToRead("LGTM"))
        XCTAssertTrue(KanbanFullTextFormatter.textHasMoreToRead(String(repeating: "Looks good overall. ", count: 12)))
    }

    func testErrorOnlyRunSheetIsPlainText() throws {
        XCTAssertFalse(KanbanFullTextFormatter.runTextIsMarkdown(try makeRun(fields: ["error": "bad *glob* <tag>"])))
        XCTAssertTrue(KanbanFullTextFormatter.runTextIsMarkdown(try makeRun(fields: ["error": "e", "summary": "s"])))
    }

    func testErrorWithMetadataRendersMarkdownWithTheErrorInACodeBlock() throws {
        let run = try makeRun(fields: ["error": "bad *glob*", "metadata": ["exit": 137]])
        XCTAssertTrue(KanbanFullTextFormatter.runTextIsMarkdown(run))
        let text = KanbanFullTextFormatter.runText(run) ?? ""
        XCTAssertTrue(text.hasPrefix("### Error\n\n```\nbad *glob*\n```\n\n### Details\n\n```json\n"), text)
        // An error alone stays as written, for the plain sheet.
        XCTAssertEqual(KanbanFullTextFormatter.runText(try makeRun(fields: ["error": "bad *glob*"])), "bad *glob*")
    }

    func testFenceOutrunsBackticksInside() {
        XCTAssertEqual(KanbanFullTextFormatter.fenced("a ``` b", language: "json"), "````json\na ``` b\n````")
    }

    func testRowLineWidthShrinksWithLargerText() {
        XCTAssertEqual(KanbanFullTextFormatter.lineWidth(points: 12), 40)
        XCTAssertEqual(KanbanFullTextFormatter.lineWidth(points: 13), 36)
        XCTAssertEqual(KanbanFullTextFormatter.lineWidth(points: 24), 20)
        // A comment that fits four lines at the default size doesn't at an
        // accessibility size.
        let comment = String(repeating: "word ", count: 30)
        XCTAssertFalse(KanbanFullTextFormatter.textHasMoreToRead(comment, lineWidth: 40))
        XCTAssertTrue(KanbanFullTextFormatter.textHasMoreToRead(comment, lineWidth: KanbanFullTextFormatter.lineWidth(points: 31)))
    }

    func testSymbolEmojiCountWide() {
        // 25 check marks fill 50 columns: two lines each, eight in all.
        for symbol in ["✅", "⭐"] {
            let line = String(repeating: symbol, count: 25)
            XCTAssertTrue(KanbanFullTextFormatter.textHasMoreToRead([line, line, line, line].joined(separator: "\n")), symbol)
        }
    }

    func testChildResultPreviewTakesResultThenSummary() throws {
        func child(_ fields: [String: Any]) throws -> KanbanChildResult {
            var object: [String: Any] = ["id": "c1"]
            for (key, value) in fields { object[key] = value }
            return try JSONDecoder().decode(KanbanChildResult.self, from: JSONSerialization.data(withJSONObject: object))
        }
        XCTAssertEqual(KanbanFullTextFormatter.childResultPreview(try child(["result": "## Done\n\nShipped", "latest_summary": "run"])), "Done\nShipped")
        XCTAssertEqual(KanbanFullTextFormatter.childResultPreview(try child(["result": "  ", "latest_summary": "Half done"])), "Half done")
        XCTAssertNil(KanbanFullTextFormatter.childResultPreview(try child([:])))
    }

    func testRowPreviewLeavesUnpairedEmphasisMarkers() {
        XCTAssertEqual(KanbanFullTextFormatter.plainPreview("use my__var **here**"), "use my__var here")
    }

    func testRowPreviewPairsEmphasisAcrossCodeSpansAndLines() {
        XCTAssertEqual(KanbanFullTextFormatter.plainPreview("**Run `make` first**"), "Run make first")
        XCTAssertEqual(KanbanFullTextFormatter.plainPreview("**Started here\nended here**"), "Started here\nended here")
        XCTAssertEqual(KanbanFullTextFormatter.plainPreview("my__var\n\n**bold**"), "my__var\nbold")
        // A fenced block's markers neither count nor go; a blank line ends the pairing.
        XCTAssertEqual(KanbanFullTextFormatter.plainPreview("```python\nx = a**b\n```\n**Done**"), "x = a**b\nDone")
        XCTAssertEqual(KanbanFullTextFormatter.plainPreview("**A\n\nB**"), "**A\nB**")
        // A fence closes only on its own character, at least as long; its lines keep their indentation.
        XCTAssertEqual(KanbanFullTextFormatter.plainPreview("````md\n```\n**literal**\n````\n**Done**"), "```\n**literal**\nDone")
        XCTAssertEqual(KanbanFullTextFormatter.plainPreview("~~~\nif ready:\n    run()\n~~~"), "if ready:\n    run()")
        // CRLF is one line break, not a paragraph break.
        XCTAssertEqual(KanbanFullTextFormatter.plainPreview("**Started\r\nended**"), "Started\nended")
        // `__` between letters is never emphasis, however many there are.
        XCTAssertEqual(KanbanFullTextFormatter.plainPreview("my__var\nother__name"), "my__var\nother__name")
        XCTAssertEqual(KanbanFullTextFormatter.plainPreview("snake__case__var and __bold__"), "snake__case__var and bold")
        XCTAssertEqual(KanbanFullTextFormatter.plainPreview("__init__"), "init")
        XCTAssertEqual(KanbanFullTextFormatter.plainPreview("**`code`**"), "code")
    }

    /// Issue 3092: the rare Markdown where the preview and the sheet differed.
    func testRowPreviewFollowsTheSheetOnRareMarkdown() {
        // Markers whitespace keeps from opening or closing stay, even in pairs,
        // and a closer before any opener pairs with nothing.
        XCTAssertEqual(KanbanFullTextFormatter.plainPreview("a ** b ** c"), "a ** b ** c")
        XCTAssertEqual(KanbanFullTextFormatter.plainPreview("foo__ bar __baz"), "foo__ bar __baz")
        XCTAssertEqual(KanbanFullTextFormatter.plainPreview("**bold** and ** loose **"), "bold and ** loose **")
        // A fence in a list item or a quote is a fence.
        XCTAssertEqual(KanbanFullTextFormatter.plainPreview("- ```\n  a**b\n  ```\n**Done**"), "a**b\nDone")
        XCTAssertEqual(KanbanFullTextFormatter.plainPreview("> ```\n> a**b\n> ```\n**Done**"), "a**b\nDone")
        // Only the quote it opened in comes off its lines, and leaving the
        // quote ends it (#3143).
        XCTAssertEqual(KanbanFullTextFormatter.plainPreview("> ```\n> > a\n> ```"), "> a")
        XCTAssertEqual(KanbanFullTextFormatter.plainPreview("> ```\n> a**b\n**Done**"), "a**b\nDone")
        // A run of markers is one delimiter, read at its edges (#3143).
        XCTAssertEqual(KanbanFullTextFormatter.plainPreview("***both***"), "*both*")
        XCTAssertEqual(KanbanFullTextFormatter.plainPreview("a **** b"), "a **** b")
        // Indented 4 or more, a fence marker neither opens nor closes a block.
        XCTAssertEqual(KanbanFullTextFormatter.plainPreview("    ```\n**bold**"), "bold")
        XCTAssertEqual(KanbanFullTextFormatter.plainPreview("```\na\n    ```\nb\n```"), "a\n    ```\nb")
        // A fenced block's blank lines are kept, as its other lines are.
        XCTAssertEqual(KanbanFullTextFormatter.plainPreview("```\na\n\nb\n```\n**Done**"), "a\n\nb\nDone")
    }

    func testResultOpensWhenLongOrWhenMarkdownWasTakenOut() {
        let width = KanbanFullTextFormatter.lineWidth(points: 13)
        XCTAssertFalse(KanbanFullTextFormatter.resultOpensFullText("Done.", preview: "Done.", lineWidth: width))
        let bold = "**Done.**"
        XCTAssertTrue(KanbanFullTextFormatter.resultOpensFullText(bold, preview: KanbanFullTextFormatter.plainPreview(bold), lineWidth: width))
        let long = String(repeating: "word ", count: 200)
        XCTAssertTrue(KanbanFullTextFormatter.resultOpensFullText(long, preview: long, lineWidth: width))
    }

    func testActivityShowsNewestSixtyThenTheRest() {
        XCTAssertTrue(KanbanFullTextFormatter.activityShown(total: 59, newest: 60, showsAll: false) == (59, 0))
        XCTAssertTrue(KanbanFullTextFormatter.activityShown(total: 60, newest: 60, showsAll: false) == (60, 0))
        XCTAssertTrue(KanbanFullTextFormatter.activityShown(total: 61, newest: 60, showsAll: false) == (60, 1))
        XCTAssertTrue(KanbanFullTextFormatter.activityShown(total: 61, newest: 60, showsAll: true) == (61, 0))
    }

    func testRowPreviewKeepsCodeSpansWhole() {
        XCTAssertEqual(KanbanFullTextFormatter.plainPreview("Call `__init__` **first**."), "Call __init__ first.")
    }

    func testRowPreviewKeepsHashtags() {
        XCTAssertEqual(KanbanFullTextFormatter.plainPreview("#hashtag pending\n## Heading"), "#hashtag pending\nHeading")
    }

    func testRowPreviewDropsMarkdownMarkersAndBlankLines() {
        let source = "## Passation\n\nSix **signed** PRs on `malaiwah/farm-infra`:\n\n> all green\n```\ncode\n```"
        XCTAssertEqual(
            KanbanFullTextFormatter.plainPreview(source),
            "Passation\nSix signed PRs on malaiwah/farm-infra:\nall green\ncode"
        )
    }

    func testEventWithoutPayloadHasNoFullText() {
        XCTAssertNil(KanbanFullTextFormatter.eventText(KanbanEvent(id: "1", kind: "heartbeat")))
        XCTAssertNil(KanbanFullTextFormatter.eventText(KanbanEvent(id: "1", kind: "heartbeat", payload: .object([:]))))
    }

    private func makeRun(fields: [String: Any]) throws -> KanbanRun {
        var object: [String: Any] = ["id": "r1", "status": "completed"]
        for (key, value) in fields { object[key] = value }
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(KanbanRun.self, from: data)
    }

    private func makeRun(outcome: String?, status: String = "completed") -> KanbanRun {
        var object: [String: Any] = ["id": "r1", "status": status]
        if let outcome { object["outcome"] = outcome }
        let data = try! JSONSerialization.data(withJSONObject: object)
        return try! JSONDecoder().decode(KanbanRun.self, from: data)
    }

    private func makeStore(
        requester: V2MockKanbanRequester,
        nudgeDebounceNanoseconds: UInt64? = nil
    ) -> KanbanStore {
        let store = KanbanStore(
            defaults: UserDefaults(suiteName: UUID().uuidString)!,
            serviceFactory: nudgeDebounceNanoseconds.map { ns in
                { request in KanbanService(requester: request, nudgeDebounceNanoseconds: ns) }
            }
        )
        store.configure(requester: requester, serverIdentity: "https://example.test")
        return store
    }

    /// Issue 3283: a task's previews and line widths are kept, and a kept
    /// answer is the one worked out fresh.
    func testKeptPreviewsAndLineWidthsMatchFreshOnes() {
        let markdown = "## Handoff\n\n> **done** with `__init__`\n\n```\nraw\n```"
        let first = KanbanFullTextFormatter.plainPreview(markdown)
        XCTAssertEqual(KanbanFullTextFormatter.plainPreview(markdown), first)
        XCTAssertFalse(first.contains("##"))
        XCTAssertNotEqual(KanbanFullTextFormatter.plainPreview(markdown + " more"), first, "other text, its own preview")
        let small = KanbanFullTextFormatter.lineWidth(for: .footnote, at: .medium)
        XCTAssertEqual(KanbanFullTextFormatter.lineWidth(for: .footnote, at: .medium), small)
        XCTAssertLessThan(KanbanFullTextFormatter.lineWidth(for: .footnote, at: .accessibility3), small,
                          "a larger size is its own key")
    }
}

// MARK: - Test doubles

private enum MockRequestError: LocalizedError {
    case failed(String)
    var errorDescription: String? { switch self { case .failed(let m): return m } }
}

@MainActor
private final class V2MockKanbanRequester: DashboardJSONRequester {
    struct Call {
        let path: String
        let method: String
        let body: [String: Any]?
    }

    var responsesByPath: [String: [String: Any]]
    var errorsByPath: [String: Error] = [:]
    private var holdsActive: Set<String> = []
    private struct HeldRequest {
        let continuation: CheckedContinuation<Void, Never>
    }
    private var heldRequests: [HeldRequest] = []
    var calls: [Call] = []

    init(responsesByPath: [String: [String: Any]] = [:]) {
        self.responsesByPath = responsesByPath
    }

    func hold(pathPrefix: String) { holdsActive.insert(pathPrefix) }

    func releaseAll() {
        holdsActive.removeAll()
        for held in heldRequests { held.continuation.resume() }
        heldRequests.removeAll()
    }

    func requestJSON(path: String, method: String, body: [String: Any]?, timeoutMilliseconds: Int, maxResponseBytes: Int) async throws -> [String: Any] {
        calls.append(Call(path: path, method: method, body: body))
        let basePath = path.components(separatedBy: "?").first ?? path
        if !holdsActive.isEmpty, holdsActive.contains(where: { path.hasPrefix($0) || basePath.hasPrefix($0) }) {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                heldRequests.append(HeldRequest(continuation: continuation))
            }
        }
        if let error = errorsByPath[path] ?? errorsByPath[basePath] { throw error }
        if let response = responsesByPath[path] ?? responsesByPath[basePath] { return response }
        return [:]
    }
}

private func standardKanbanResponses(boardSlug: String = "default") -> [String: [String: Any]] {
    [
        "/api/plugins/kanban/boards": [
            "boards": [["slug": boardSlug, "name": boardSlug, "is_current": true]],
            "current": boardSlug
        ],
        "/api/plugins/kanban/board": ["columns": [], "tenants": [], "assignees": [], "latest_event_id": 1, "now": 2],
        "/api/plugins/kanban/profiles": ["profiles": []],
        "/api/plugins/kanban/projects": ["projects": []],
        "/api/plugins/kanban/orchestration": [
            "orchestrator_profile": "",
            "default_assignee": "",
            "auto_decompose": true,
            "resolved_orchestrator_profile": "default",
            "resolved_default_assignee": "default"
        ],
        "/api/plugins/kanban/dispatch": [:],
        "/api/plugins/kanban/model-options": ["providers": []]
    ]
}
