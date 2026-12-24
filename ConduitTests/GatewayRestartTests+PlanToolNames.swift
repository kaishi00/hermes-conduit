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
}
