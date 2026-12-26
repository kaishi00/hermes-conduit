import XCTest
@testable import Conduit

/// The plan card reads Hermes' todo tool under both its names (issue 5312):
/// `todo_list` in newer Hermes' live rows, `todo` in older Hermes and older
/// rows. An extension, so no new class to plan.
@MainActor
extension GatewayRestartTests {
    private func planToolRow(_ id: String, name: String, input: String? = nil, output: String? = nil) -> ChatMessage {
        ChatMessage(
            id: id, role: .tool, content: "", timestamp: "2020-01-01T10:00:00Z",
            tool: ToolActivity(id: "call-\(id)", name: name, input: input, output: output,
                               status: output == nil ? .running : .complete)
        )
    }

    func testTranscriptReadsTheTodoToolUnderItsNewerNameTodoList() {
        let messages = [
            planToolRow("t1", name: "todo",
                        output: #"{"todos":[{"id":"1","content":"Plan","status":"in_progress"},{"id":"2","content":"Build","status":"pending"}],"revision":1}"#),
            planToolRow("t2", name: "todo_list",
                        output: #"{"todos":[{"id":"1","content":"Plan","status":"completed"},{"id":"2","content":"Build","status":"in_progress"}],"revision":2}"#),
            // A live call still without its result: its arguments.
            planToolRow("t3", name: " Todo_List ",
                        input: #"{"todos":[{"id":"3","content":"Test","status":"pending"}],"merge":true}"#),
        ]
        let latest = AgentPlanTranscript.latest(in: messages)
        XCTAssertEqual(latest?.messageID, "t3")
        XCTAssertEqual(latest?.plan.items.map(\.id), ["1", "2", "3"])
        XCTAssertEqual(latest?.plan.items.map(\.status), [.completed, .inProgress, .pending])

        XCTAssertTrue(AgentPlanTranscript.isPlanTool("todo"))
        XCTAssertTrue(AgentPlanTranscript.isPlanTool("todo_list"))
        XCTAssertFalse(AgentPlanTranscript.isPlanTool("todo_lists"))
        XCTAssertNil(AgentPlanTranscript.latest(in: [planToolRow("x", name: "terminal", output: #"{"todos":[]}"#)]))
    }

    private func planToolState() -> AppState {
        let defaults = makeScratchDefaults("PlanToolNames")
        let state = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        state.sessions = [SessionSummary(
            id: "stored-a", alternateIds: [], title: "stored-a", model: "Hermes", updatedLabel: "now",
            profile: "default", source: .chat, isActive: false, isArchived: false, lineageRootId: nil
        )]
        state.activeSessionId = "stored-a"
        return state
    }

    private func planToolFrame(_ json: String) throws -> StreamEvent {
        let data = try XCTUnwrap(json.data(using: .utf8))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(StreamEventParser.parse(params: AnyCodable.from(object)))
    }

    private func planToolStart(_ tool: String, _ call: Int, context: String) -> String {
        #"{"type":"tool.start","session_id":"stored-a","payload":{"tool_id":"call-\#(call)","name":"\#(tool)","context":"\#(context)","args":{"todos":[{"id":"1","content":"Plan","status":"in_progress"},{"id":"2","content":"Build","status":"pending"}]}}}"#
    }

    private func planToolResult(_ first: String, _ second: String, revision: Int) -> String {
        #"{"todos":[{"id":"1","content":"Plan","status":"\#(first)"},{"id":"2","content":"Build","status":"\#(second)"}],"revision":\#(revision),"summary":{"total":2}}"#
    }

    private func planToolComplete(_ tool: String, _ call: Int, result: String) -> String {
        #"{"type":"tool.complete","session_id":"stored-a","payload":{"tool_id":"call-\#(call)","name":"\#(tool)","duration_s":0.03,"result":\#(result)}}"#
    }

    // MARK: - Live events and saved rows

    /// The Tasks bar's statuses in a chat opened on an older `todo_state`,
    /// then after each of two live updates, in the events Hermes sends
    /// (tui_gateway/tool_progress.py).
    private func livePlanStatuses(tool: String) throws -> [[AgentPlanItem.Status]] {
        let state = planToolState()
        state.chatCards.applyServerPlan(
            AgentPlan(snapshotJSON: planToolResult("pending", "pending", revision: 0)), for: state.chatCardsChat()
        )
        var seen = [(state.chatCards.plan?.items ?? []).map(\.status)]
        state.handleStreamEvent(.messageStart(sessionId: "stored-a"))
        let updates = [planToolResult("in_progress", "pending", revision: 1), planToolResult("completed", "in_progress", revision: 2)]
        for (offset, result) in updates.enumerated() {
            let call = offset + 1
            state.handleStreamEvent(try planToolFrame(planToolStart(tool, call, context: "planning 2 task(s)")))
            state.refreshChatCards()
            let before = state.chatTranscriptRevision
            state.handleStreamEvent(try planToolFrame(planToolComplete(tool, call, result: result)))
            // The row arrived whole, and the change ChatView refreshes the
            // cards on was published.
            let row = try XCTUnwrap(state.messages.last { $0.role == .tool }?.tool)
            XCTAssertEqual(row.name, tool)
            XCTAssertNotNil(AgentPlan(snapshotJSON: row.output), "setup: the row carries the whole list")
            XCTAssertNotEqual(state.chatTranscriptRevision, before, "setup: ChatView's refresh trigger moved")
            state.refreshChatCards()
            seen.append((state.chatCards.plan?.items ?? []).map(\.status))
        }
        return seen
    }

    func testLiveTodoListEventsMoveTheTasksBar() throws {
        XCTAssertEqual(try livePlanStatuses(tool: "todo_list"),
                       [[.pending, .pending], [.inProgress, .pending], [.completed, .inProgress]])
    }

    func testSavedTodoListRowsBehindToolSearchShowThePlan() throws {
        let envelope = #"{"calls":[{"name":"todo_list","arguments":{"todos":[{"id":"1","content":"Plan","status":"completed"}]}}]}"#
        let messages = MessageNormalizer.normalizeMessages([
            .object([
                "id": .number(1), "role": .string("assistant"), "content": .string(""),
                "tool_calls": .array([.object([
                    "id": .string("call-1"),
                    "function": .object(["name": .string("tool_call"), "arguments": .string(envelope)])
                ])])
            ]),
            .object([
                "id": .number(2), "role": .string("tool"), "tool_call_id": .string("call-1"),
                "tool_name": .string("todo_list"), "content": .string(planToolResult("completed", "in_progress", revision: 2))
            ]),
        ])
        XCTAssertEqual(messages.compactMap(\.tool).map(\.name), ["todo_list"], "setup: the bridge is unwrapped")
        XCTAssertEqual(AgentPlanTranscript.latest(in: messages)?.plan.items.map(\.status), [.completed, .inProgress])
    }

    func testLiveTodoEventsStillMoveTheTasksBar() throws {
        XCTAssertEqual(try livePlanStatuses(tool: "todo"),
                       [[.pending, .pending], [.inProgress, .pending], [.completed, .inProgress]])
    }

    func testOtherToolsWithATodosResultLeaveThePlanAlone() throws {
        for tool in ["terminal", "todo_lists", "my_todo_list"] {
            XCTAssertEqual(try livePlanStatuses(tool: tool),
                           [[.pending, .pending], [.pending, .pending], [.pending, .pending]], tool)
        }
    }
}
