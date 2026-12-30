import Foundation
import XCTest
@testable import Conduit

/// Tests that StreamEventParser correctly translates raw gateway JSON-RPC
/// stream events into typed StreamEvent values. This is the gateway-to-app
/// boundary — every chat message, tool call, and reasoning delta flows
/// through this parser.
final class StreamEventParserTests: XCTestCase {

    // MARK: - Helpers

    /// Build an AnyCodable from a JSON string, simulating what
    /// HermesClient.handleMessage feeds into the parser.
    private func parse(_ json: String) -> StreamEvent? {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            XCTFail("Invalid JSON: \(json)")
            return nil
        }
        return StreamEventParser.parse(params: AnyCodable.from(obj))
    }

    // MARK: - A queued message that won't run

    /// As the session authority sends it (`_settle_cancelled`), while the
    /// chat's own turn may be running: a background update a newer one
    /// replaced, a queued message taken back. It ended the reply on screen.
    func testAMessageWithdrawnFromTheQueueEndsNoTurn() {
        guard case .queuedMessageWithdrawn("s1", "adm-2") = parse(#"{"type":"message.complete","session_id":"s1","payload":{"text":"","content":"","admission_id":"adm-2","outcome":"cancelled"}}"#) else {
            return XCTFail("expected a withdrawn message")
        }
        // One put into the running reply is answered there.
        XCTAssertNil(parse(#"{"type":"message.complete","session_id":"s1","payload":{"text":"","content":"","admission_id":"adm-2","outcome":"steered"}}"#))
        // Every turn's own end still ends it: finished, silent, stopped (which
        // says `cancelled` too) and failed; and the dashboard's, with no outcome.
        for payload in [
            #"{"text":"Done.","admission_id":"adm-1","outcome":"completed","status":"complete"}"#,
            #"{"text":"","admission_id":"adm-1","outcome":"completed","status":"complete"}"#,
            #"{"text":"","admission_id":"adm-1","outcome":"cancelled","status":"interrupted"}"#,
            #"{"text":"Out of credit.","admission_id":"adm-1","outcome":"failed","status":"error"}"#,
            #"{"text":""}"#
        ] {
            guard case .messageComplete(let id, _, _, _, _) = parse(#"{"type":"message.complete","session_id":"s1","payload":\#(payload)}"#) else {
                XCTFail("expected a turn's end: \(payload)")
                continue
            }
            XCTAssertEqual(id, "s1")
        }
    }

    // MARK: - Hermes notices (issue 4222)

    func testNotificationShowAndClearParseIntoNotices() {
        let event = parse(#"{"type":"notification.show","session_id":"s1","payload":{"text":"⚠ Low disk (3.2 GB free) · /autoprune on|off|later","level":"warn","kind":"sticky","key":"sessions.auto_prune","detail":"Sessions: 2.1 GB"}}"#)
        guard case .notice(let sessionId, let notice) = event else { return XCTFail("expected a notice, got \(String(describing: event))") }
        XCTAssertEqual(sessionId, "s1")
        XCTAssertEqual(notice.key, "sessions.auto_prune")
        XCTAssertEqual(notice.level, .warn)
        XCTAssertEqual(notice.detail, "Sessions: 2.1 GB")
        XCTAssertEqual(HermesNotice.shownText(notice.text), "Low disk (3.2 GB free) · /autoprune on|off|later")
        XCTAssertEqual(HermesNotice.shownText("⚠️ Large model"), "Large model")
        XCTAssertEqual(HermesNotice.shownText("Still starting the agent"), "Still starting the agent")

        // An unknown level reads as info; no text is no notice.
        guard case .notice(_, let plain) = parse(#"{"type":"notification.show","payload":{"text":"Hi","level":"loud"}}"#) else {
            return XCTFail("expected a notice")
        }
        XCTAssertEqual(plain.level, .info)
        XCTAssertNil(plain.key)
        XCTAssertNil(parse(#"{"type":"notification.show","payload":{"text":"  "}}"#))

        guard case .noticeClear(let clearedSession, let key, let everyChat) = parse(#"{"type":"notification.clear","session_id":"s1","payload":{"key":"agent_build.slow"}}"#) else {
            return XCTFail("expected a clear")
        }
        XCTAssertEqual(clearedSession, "s1")
        XCTAssertEqual(key, "agent_build.slow")
        XCTAssertFalse(everyChat)
        guard case .noticeClear(_, _, true) = parse(#"{"type":"notification.clear","payload":{"key":"credits.depleted","scope":"account"}}"#) else {
            return XCTFail("an account's recovery clears every chat's")
        }
        XCTAssertNil(parse(#"{"type":"notification.clear","payload":{}}"#))
    }

    // MARK: - Silence markers (issue 2700)

    /// What the filter passes on, flattened to text: deltas joined, then
    /// "|interim:<text>" and "|complete:<text>" as they come.
    private func shown(_ events: [StreamEvent]) -> String {
        var filter = SilenceMarkerStreamFilter()
        return events.flatMap { filter.filter($0) }.map { event -> String in
            switch event {
            case .messageDelta(_, let text): return text
            case .messageInterim(_, let text, _): return "|interim:\(text)"
            case .messageComplete(_, _, let content, _, _): return "|complete:\(content ?? "nil")"
            case .toolStart(_, let name, _, _, _): return "|tool:\(name)"
            default: return "|other"
            }
        }.joined()
    }

    private func deltas(_ pieces: String...) -> [StreamEvent] {
        pieces.map { .messageDelta(sessionId: "s", text: $0) }
    }

    func testAStreamedSilenceMarkerNeverReachesTheChat() {
        // The session authority streams the marker and ends the turn with "":
        // the chat kept the streamed "[SILENT]" as the reply.
        XCTAssertEqual(shown(deltas("[SIL", "ENT]") + [.messageComplete(sessionId: "s", messageId: nil, content: "", reasoning: nil)]),
                       "|complete:")
        XCTAssertEqual(shown(deltas("NO_", "REPLY") + [.messageComplete(sessionId: "s", messageId: nil, content: nil, reasoning: nil)]),
                       "|complete:nil")
        // A final text that is a marker, however written, shows nothing.
        XCTAssertEqual(shown([.messageComplete(sessionId: "s", messageId: nil, content: "*[silent]*", reasoning: nil)]),
                       "|complete:")
        // A closing marker on its own line is held, then dropped.
        XCTAssertEqual(shown(deltas("Done.\n\n[SIL", "ENT]") + [.messageComplete(sessionId: "s", messageId: nil, content: "Done.\n\n[SILENT]", reasoning: nil)]),
                       "Done.|complete:Done.")
    }

    func testTextThatOnlyStartsLikeAMarkerArrivesInFull() {
        XCTAssertEqual(shown(deltas("S", "ure, done.")), "Sure, done.")
        // Held to the end of the turn, then released before it ends.
        XCTAssertEqual(shown(deltas("NO") + [.messageComplete(sessionId: "s", messageId: nil, content: "", reasoning: nil)]),
                       "NO|complete:")
        XCTAssertEqual(shown(deltas("[SILENT] is what I answer when nothing changed.")),
                       "[SILENT] is what I answer when nothing changed.")
        // A tool call ends the segment: held text that isn't a marker goes first.
        XCTAssertEqual(shown(deltas("Let me check.\nNO") + [.toolStart(sessionId: "s", toolName: "web", toolInput: nil)]),
                       "Let me check.\nNO|tool:web")
    }

    func testAMarkerAReplyOpensWithIsLeftOffAndItsWordsKept() {
        for (text, kept) in [
            ("[SILENT] — waiting for the tests.", "waiting for the tests."),
            ("[SILENT] The build is running.", "The build is running."),
            ("[silent]\n\nNo change", "No change"),
            ("[SILENT] - 5 left", "5 left"),
            ("[SILENT]\n- Run tests\n- Deploy", "- Run tests\n- Deploy"),
            ("[静默]：构建正在运行。", "构建正在运行。"),
            ("[SILENT] [SILENT] The build is running.", "The build is running."),
            ("[SILENT]\n[SILENT] The build is running.", "The build is running."),
            ("[SILENT] [Build log](https://a.example) is up", "[Build log](https://a.example) is up")
        ] {
            XCTAssertEqual(SilenceMarkers.shown(text), kept)
            // Letter by letter, as a model may stream it, and all at once.
            let letters = text.map { StreamEvent.messageDelta(sessionId: "s", text: String($0)) }
            XCTAssertEqual(shown(letters + [.messageComplete(sessionId: "s", messageId: nil, content: text, reasoning: nil)]),
                           "\(kept)|complete:\(kept)")
            XCTAssertEqual(shown(deltas(text)), kept)
        }
        for prose in ["[SILENT](https://a.example) Read it", "It said [SILENT] Then more.", "[SILENT], not [NO_REPLY], is the token.",
                      "[静默] 表示没有更新。", "[SILENT]: https://a.example\n\nSee [SILENT].",
                      "[SILENT] [System: this is an example]"] {
            XCTAssertEqual(SilenceMarkers.shown(prose), prose)
            // Whole once the reply ends: one that ends in a bracket waits for what could follow it.
            let letters = prose.map { StreamEvent.messageDelta(sessionId: "s", text: String($0)) }
            for streamed in [deltas(prose), letters] {
                XCTAssertEqual(shown(streamed + [.messageComplete(sessionId: "s", messageId: nil, content: prose, reasoning: nil)]),
                               "\(prose)|complete:\(prose)")
            }
        }
        // Cut where what follows the marker isn't known yet, however long that is.
        let label = String(repeating: "a", count: 80)
        for (parts, streamed) in [
            (["[SILENT] [", label, "](/log)"], "[\(label)](/log)"),
            (["[SILENT] [SILENT] [B", "uild](/log)"], "[Build](/log)"),
            (["[SILENT]: h", "ttps://a.example is up"], "[SILENT]: https://a.example is up"),
            (["[SILENT]: h", "ere it is"], "here it is"),
            (Array(repeating: "[SILENT] ", count: 9), "")
        ] as [([String], String)] {
            let text = parts.joined()
            XCTAssertEqual(SilenceMarkers.shown(text), streamed)
            XCTAssertEqual(shown(parts.flatMap { deltas($0) } + [.messageComplete(sessionId: "s", messageId: nil, content: text, reasoning: nil)]),
                           "\(streamed)|complete:\(streamed)")
        }
        // Blank space first, and two markers.
        XCTAssertEqual(shown(deltas("", "\n", "[SILENT] The build is running.")), "The build is running.")
        XCTAssertEqual(shown(deltas("\n", "Hello")), "\nHello")
        XCTAssertEqual(SilenceMarkers.shown("[SILENT] NO_REPLY"), "")
        XCTAssertEqual(shown(deltas("[SILENT] NO", "_REPLY") + [.messageComplete(sessionId: "s", messageId: nil, content: "", reasoning: nil)]),
                       "|complete:")
    }

    func testCommentaryThatIsAMarkerLeavesNoRow() {
        XCTAssertEqual(shown(deltas("[SILENT]") + [
            .messageInterim(sessionId: "s", text: "[SILENT]", alreadyStreamed: true),
            .toolStart(sessionId: "s", toolName: "work_status", toolInput: nil)
        ]), "|tool:work_status")
        XCTAssertEqual(shown([.messageInterim(sessionId: "s", text: "Checking W2.\n[SILENT]", alreadyStreamed: false)]),
                       "|interim:Checking W2.")
    }

    func testStrayPunctuationAheadOfAMarkerIsHeldToo() {
        XCTAssertEqual(shown(deltas("*", "[SILENT]*") + [.messageComplete(sessionId: "s", messageId: nil, content: "", reasoning: nil)]),
                       "|complete:")
        XCTAssertEqual(shown(deltas("Done.\n\n*", "[SILENT]*") + [.messageComplete(sessionId: "s", messageId: nil, content: "", reasoning: nil)]),
                       "Done.|complete:")
        XCTAssertEqual(shown(deltas("**", "Note**: done.")), "**Note**: done.")
    }

    func testAHeldTailStreamsBeforeItsInterim() {
        // Voice speaks an already streamed interim from its deltas.
        XCTAssertEqual(shown(deltas("Checking W2.\nNO") + [
            .messageInterim(sessionId: "s", text: "Checking W2.\nNO", alreadyStreamed: true)
        ]), "Checking W2.\nNO|interim:Checking W2.\nNO")
    }

    func testALongReplyStillHoldsItsClosingMarker() {
        let long = String(repeating: "A long line of a long reply. ", count: 40)
        XCTAssertEqual(shown(deltas(long, "\n", "Second line, also long enough to pass a marker's length.", "\n[SIL", "ENT]")
                             + [.messageComplete(sessionId: "s", messageId: nil, content: "", reasoning: nil)]),
                       long + "\nSecond line, also long enough to pass a marker's length.|complete:")
    }

    func testEachChatHoldsItsOwnStream() {
        let events: [StreamEvent] = [
            .messageDelta(sessionId: "a", text: "[SILENT"),
            .messageDelta(sessionId: "b", text: "Hello"),
            .messageDelta(sessionId: "a", text: "]"),
            .messageComplete(sessionId: "a", messageId: nil, content: "", reasoning: nil)
        ]
        XCTAssertEqual(shown(events), "Hello|complete:")
    }

    // MARK: - message.start

    func testMessageStart() {
        let event = parse(#"""
        {"type": "message.start", "session_id": "sess-123"}
        """#)
        guard case .messageStart(let sessionId) = event else {
            return XCTFail("Expected messageStart, got \(String(describing: event))")
        }
        XCTAssertEqual(sessionId, "sess-123")
    }

    // MARK: - message.delta

    func testMessageDeltaWithPayloadText() {
        let event = parse(#"""
        {"type": "message.delta", "session_id": "s1", "payload": {"text": "Hello"}}
        """#)
        guard case .messageDelta(let sessionId, let text) = event else {
            return XCTFail("Expected messageDelta")
        }
        XCTAssertEqual(sessionId, "s1")
        XCTAssertEqual(text, "Hello")
    }

    func testMessageDeltaWithTopLevelText() {
        let event = parse(#"""
        {"type": "message.delta", "session_id": "s1", "text": "World"}
        """#)
        guard case .messageDelta(_, let text) = event else {
            return XCTFail("Expected messageDelta")
        }
        XCTAssertEqual(text, "World")
    }

    func testMessageDeltaWithEmptyTextReturnsNil() {
        let event = parse(#"""
        {"type": "message.delta", "session_id": "s1", "payload": {"text": ""}}
        """#)
        XCTAssertNil(event, "Empty delta should not produce an event")
    }

    // MARK: - reasoning.delta

    func testReasoningDeltaPrefersReasoningField() {
        let event = parse(#"""
        {"type": "reasoning.delta", "session_id": "s1", "payload": {"reasoning": "thinking..."}}
        """#)
        guard case .reasoningDelta(_, let text) = event else {
            return XCTFail("Expected reasoningDelta")
        }
        XCTAssertEqual(text, "thinking...")
    }

    func testReasoningDeltaFallsBackToReasoningContent() {
        let event = parse(#"""
        {"type": "reasoning.delta", "session_id": "s1", "payload": {"reasoning_content": "deep thoughts"}}
        """#)
        guard case .reasoningDelta(_, let text) = event else {
            return XCTFail("Expected reasoningDelta")
        }
        XCTAssertEqual(text, "deep thoughts")
    }

    func testReasoningDeltaFallsBackToTopLevelText() {
        let event = parse(#"""
        {"type": "message.reasoning", "session_id": "s1", "text": "top-level thought"}
        """#)
        guard case .reasoningDelta(_, let text) = event else {
            return XCTFail("Expected reasoningDelta")
        }
        XCTAssertEqual(text, "top-level thought")
    }

    func testReasoningDeltaEmptyReturnsNil() {
        let event = parse(#"""
        {"type": "reasoning.delta", "session_id": "s1", "payload": {}}
        """#)
        XCTAssertNil(event)
    }

    // MARK: - message.complete

    func testMessageCompleteWithAllFields() {
        let event = parse(#"""
        {"type": "message.complete", "session_id": "s1", "payload": {"message_id": "msg-42", "content": "Final answer", "reasoning": "because"}}
        """#)
        guard case .messageComplete(let sessionId, let messageId, let content, let reasoning, _) = event else {
            return XCTFail("Expected messageComplete")
        }
        XCTAssertEqual(sessionId, "s1")
        XCTAssertEqual(messageId, "msg-42")
        XCTAssertEqual(content, "Final answer")
        XCTAssertEqual(reasoning, "because")
    }

    /// `response_previewed` / `response_reused` say the final text is one an
    /// interim already delivered.
    func testMessageCompleteReadsAlreadyShownFlags() {
        for (flags, expected) in [
            ("", false),
            (#", "response_previewed": true"#, true),
            (#", "response_reused": true"#, true),
            (#", "response_previewed": false, "response_reused": false"#, false),
        ] {
            let event = parse(#"""
            {"type": "message.complete", "session_id": "s1", "payload": {"text": "Done"\#(flags)}}
            """#)
            guard case .messageComplete(_, _, let content, _, let alreadyShown) = event else {
                return XCTFail("Expected messageComplete for \(flags)")
            }
            XCTAssertEqual(content, "Done")
            XCTAssertEqual(alreadyShown, expected, flags)
        }
    }

    // MARK: - message.interim

    func testMessageInterimCarriesAlreadyStreamed() {
        guard case .messageInterim(let sessionId, let text, let streamed) = parse(#"""
        {"type": "message.interim", "session_id": "s1", "payload": {"text": "Checking the logs.", "already_streamed": true}}
        """#) else { return XCTFail("Expected messageInterim") }
        XCTAssertEqual(sessionId, "s1")
        XCTAssertEqual(text, "Checking the logs.")
        XCTAssertTrue(streamed)

        guard case .messageInterim(_, _, let unstreamed) = parse(#"""
        {"type": "message.interim", "session_id": "s1", "payload": {"text": "Commentary", "already_streamed": false}}
        """#) else { return XCTFail("Expected messageInterim") }
        XCTAssertFalse(unstreamed)
    }

    func testEmptyMessageInterimIsIgnored() {
        XCTAssertNil(parse(#"""
        {"type": "message.interim", "session_id": "s1", "payload": {"text": "  ", "already_streamed": false}}
        """#))
    }

    func testMessageCompleteFallsBackToIdField() {
        let event = parse(#"""
        {"type": "message.complete", "session_id": "s1", "payload": {"id": "alt-id"}}
        """#)
        guard case .messageComplete(_, let messageId, _, _, _) = event else {
            return XCTFail("Expected messageComplete")
        }
        XCTAssertEqual(messageId, "alt-id")
    }

    func testMessageCompleteFallsBackToRenderedField() {
        let event = parse(#"""
        {"type": "message.complete", "session_id": "s1", "payload": {"rendered": "<p>html</p>"}}
        """#)
        guard case .messageComplete(_, _, let content, _, _) = event else {
            return XCTFail("Expected messageComplete")
        }
        XCTAssertEqual(content, "<p>html</p>")
    }

    // MARK: - error

    func testErrorWithMessage() {
        let event = parse(#"""
        {"type": "error", "session_id": "s1", "payload": {"message": "Rate limited"}}
        """#)
        guard case .messageError(_, let message) = event else {
            return XCTFail("Expected messageError")
        }
        XCTAssertEqual(message, "Rate limited")
    }

    func testErrorWithoutMessageUsesDefault() {
        let event = parse(#"""
        {"type": "error", "session_id": "s1", "payload": {}}
        """#)
        guard case .messageError(_, let message) = event else {
            return XCTFail("Expected messageError")
        }
        XCTAssertEqual(message, "Hermes reported an error.")
    }

    // MARK: - session.busy

    func testSessionBusyTrue() {
        let event = parse(#"""
        {"type": "session.busy", "session_id": "s1", "payload": {"busy": true}}
        """#)
        guard case .sessionBusy(_, let busy) = event else {
            return XCTFail("Expected sessionBusy")
        }
        XCTAssertTrue(busy)
    }

    func testSessionBusyDefaultsFalse() {
        let event = parse(#"""
        {"type": "session.busy", "session_id": "s1", "payload": {}}
        """#)
        guard case .sessionBusy(_, let busy) = event else {
            return XCTFail("Expected sessionBusy")
        }
        XCTAssertFalse(busy)
    }

    // MARK: - session.title

    func testSessionTitleValid() {
        let event = parse(#"""
        {"type": "session.title", "session_id": "runtime-1", "payload": {"session_id": "stored-1", "title": "My Chat"}}
        """#)
        guard case .sessionTitle(let runtimeId, let storedId, let title) = event else {
            return XCTFail("Expected sessionTitle")
        }
        XCTAssertEqual(runtimeId, "runtime-1")
        XCTAssertEqual(storedId, "stored-1")
        XCTAssertEqual(title, "My Chat")
    }

    func testSessionTitleEmptySessionIdReturnsNil() {
        let event = parse(#"""
        {"type": "session.title", "session_id": "s1", "payload": {"session_id": "", "title": "X"}}
        """#)
        XCTAssertNil(event)
    }

    func testSessionTitleWhitespaceTrimmed() {
        let event = parse(#"""
        {"type": "session.title", "session_id": "s1", "payload": {"session_id": "s2", "title": "  Spaced  "}}
        """#)
        guard case .sessionTitle(_, _, let title) = event else {
            return XCTFail("Expected sessionTitle")
        }
        XCTAssertEqual(title, "Spaced")
    }

    // MARK: - tool.start

    func testToolStartWithArgsText() {
        let event = parse(#"""
        {"type": "tool.start", "session_id": "s1", "payload": {"name": "web_search", "args_text": "query=test"}}
        """#)
        guard case .toolStart(_, let toolName, let toolInput, _, _) = event else {
            return XCTFail("Expected toolStart")
        }
        XCTAssertEqual(toolName, "web_search")
        XCTAssertEqual(toolInput, "query=test")
    }

    /// A wait's length and a command's time limit come from the call's own
    /// arguments; nothing is guessed (desktop#2691).
    func testToolStartSaysHowLongTheCallCanLast() {
        func limit(_ payload: String) -> ToolStepLimit? {
            let event = parse(#"{"type": "tool.start", "session_id": "s1", "payload": "# + payload + "}")
            guard case .toolStart(_, _, _, _, let limit) = event else {
                XCTFail("Expected toolStart")
                return nil
            }
            return limit
        }
        let wait = ToolStepLimit(seconds: 20, isWait: true)
        XCTAssertEqual(limit(#"{"name": "process_manage", "context": "wait p1", "args": {"action": "wait", "timeout": 20}}"#), wait)
        XCTAssertEqual(limit(#"{"name": "process", "args": "{\"action\": \"wait\", \"timeout\": 20}"}"#), wait)
        XCTAssertEqual(limit(#"{"name": "wait", "args": {"seconds": 20}}"#), wait)
        XCTAssertEqual(limit(#"{"name": "process_manage", "args": null, "input": {"action": "wait", "timeout": 20}}"#), wait)
        XCTAssertNil(limit(#"{"name": "wait", "args": {"seconds": 1e30}}"#), "no time to write")
        XCTAssertNil(limit(#"{"name": "terminal", "args": {"command": "make"}, "deadline_s": 1e30}"#))
        XCTAssertEqual(limit(#"{"name": "terminal", "args": {"command": "make", "timeout": 300}}"#), ToolStepLimit(seconds: 300))
        XCTAssertEqual(limit(#"{"name": "terminal", "args": {"command": "make"}, "deadline_s": 180}"#), ToolStepLimit(seconds: 180))
        XCTAssertEqual(
            limit(#"{"name": "tool_call", "args": {"name": "process_manage", "arguments": {"action": "wait", "timeout": 20}}}"#),
            wait, "a call Tool Search made is read as the tool it ran"
        )
        XCTAssertNil(limit(#"{"name": "process_manage", "args": {"action": "list", "timeout": 20}}"#))
        XCTAssertNil(limit(#"{"name": "terminal", "args": {"command": "make"}}"#))
        XCTAssertNil(limit(#"{"name": "terminal", "args": {"command": "make", "timeout": 900}}"#), "Hermes moves it to the background")
        XCTAssertNil(limit(#"{"name": "terminal", "args": {"command": "make", "timeout": 60, "background": true}}"#))
    }

    func testACommandsLimitShowsOnlyOnceItHasRunAWhile() throws {
        let start = "2026-12-30T09:00:00Z"
        let began = try XCTUnwrap(MessageTimestampFormatter.date(from: start))
        func bar(_ limit: ToolStepLimit?, status: ToolActivity.Status = .running) -> ToolStepBar? {
            ToolStepBar(ToolActivity(id: "t", name: "terminal", input: nil, output: nil, status: status, limit: limit), timestamp: start)
        }
        let command = try XCTUnwrap(bar(ToolStepLimit(seconds: 20)))
        XCTAssertNil(command.share(at: began.addingTimeInterval(4)))
        XCTAssertEqual(command.share(at: began.addingTimeInterval(10)), 0.5)
        XCTAssertEqual(command.share(at: began.addingTimeInterval(60)), 1, "full past its limit")
        XCTAssertEqual(bar(ToolStepLimit(seconds: 20, isWait: true))?.share(at: began), 0, "a wait shows from its start")
        XCTAssertNil(bar(nil))
        XCTAssertNil(bar(ToolStepLimit(seconds: 20), status: .complete))
    }

    func testACommandThatMovedToTheBackgroundIsTold() {
        func moved(_ output: String?, tool: String = "terminal") -> Bool {
            ToolStepLimit.movedToBackground(toolName: tool, output: output)
        }
        XCTAssertTrue(moved(#"{"status": "yielded_to_background", "session_id": "p1", "exit_code": null}"#))
        XCTAssertTrue(moved(#"{"session_id": "p1", "promoted_from_foreground": true}"#))
        XCTAssertTrue(moved(#"{"session_id": "p1", "background_reason": "long command"}"#))
        XCTAssertFalse(moved(#"{"session_id": "p1", "output": "started"}"#), "started there on purpose")
        XCTAssertFalse(moved(#"{"session_id": "p1", "promoted_from_foreground": "false"}"#))
        XCTAssertFalse(moved(#"{"status": "yielded_to_background"}"#))
        XCTAssertFalse(moved(#"{"status": "yielded_to_background", "session_id": "p1"}"#, tool: "process_manage"))
        XCTAssertFalse(moved("session_id"))
        XCTAssertFalse(moved(nil))
    }

    func testToolProgressIsReadAsAShareAndWords() {
        func progress(_ payload: String) -> ToolStepProgress? {
            guard case .toolProgress(_, "t1", let progress)? = parse(
                #"{"type": "tool.progress", "session_id": "s1", "payload": "# + payload + "}"
            ) else { return nil }
            return progress
        }
        XCTAssertEqual(progress(#"{"tool_id": "t1", "progress": 3, "total": 4, "message": " Picture 3\n of 4 "}"#)?.fraction, 0.75)
        XCTAssertEqual(progress(#"{"tool_id": "t1", "progress": 3, "total": 4, "message": " Picture 3\n of 4 "}"#)?.message, "Picture 3 of 4")
        XCTAssertEqual(progress(#"{"tool_id": "t1", "percent": 140}"#)?.fraction, 1)
        XCTAssertNil(progress(#"{"tool_id": "t1", "progress": 3}"#), "no total and no words: nothing to draw")
        XCTAssertNil(progress(#"{"percent": 40}"#), "names no call")
    }

    func testToolStartWithInputField() {
        let event = parse(#"""
        {"type": "tool.start", "session_id": "s1", "payload": {"name": "terminal", "input": "ls -la"}}
        """#)
        guard case .toolStart(_, _, let toolInput, _, _) = event else {
            return XCTFail("Expected toolStart")
        }
        XCTAssertEqual(toolInput, "ls -la")
    }

    func testToolStartWithObjectArgs() {
        let event = parse(#"""
        {"type": "tool_call", "session_id": "s1", "payload": {"name": "terminal", "arguments": {"command": "pwd"}}}
        """#)
        guard case .toolStart(_, _, let toolInput, _, _) = event else {
            return XCTFail("Expected toolStart")
        }
        XCTAssertNotNil(toolInput)
        XCTAssertTrue(toolInput!.contains("command"))
    }

    func testToolLifecycleParsesTrimmedStableToolID() {
        let start = parse(#"""
        {"type": "tool.start", "session_id": "s1", "payload": {"tool_id": " tool-1 ", "name": "terminal"}}
        """#)
        guard case .toolStart(_, _, _, let startID, _) = start else {
            return XCTFail("Expected toolStart")
        }
        XCTAssertEqual(startID, "tool-1")

        let completion = parse(#"""
        {"type": "tool.complete", "session_id": "s1", "payload": {"tool_id": "tool-1", "name": "terminal", "result": "done"}}
        """#)
        guard case .toolComplete(_, _, _, let completionID) = completion else {
            return XCTFail("Expected toolComplete")
        }
        XCTAssertEqual(completionID, "tool-1")
    }

    func testToolLifecycleMissingOrBlankToolIDRemainsNil() {
        let event = parse(#"""
        {"type": "tool.start", "session_id": "s1", "payload": {"tool_id": "  ", "name": "terminal"}}
        """#)
        guard case .toolStart(_, _, _, let toolID, _) = event else {
            return XCTFail("Expected toolStart")
        }
        XCTAssertNil(toolID)
    }

    // MARK: - tool.complete

    func testToolCompleteWithOutput() {
        let event = parse(#"""
        {"type": "tool.complete", "session_id": "s1", "payload": {"name": "terminal", "output": "done"}}
        """#)
        guard case .toolComplete(_, let toolName, let toolOutput, _) = event else {
            return XCTFail("Expected toolComplete")
        }
        XCTAssertEqual(toolName, "terminal")
        XCTAssertEqual(toolOutput, "done")
    }

    func testToolCompleteFallsBackToResult() {
        let event = parse(#"""
        {"type": "tool_result", "session_id": "s1", "payload": {"name": "search", "result": "found"}}
        """#)
        guard case .toolComplete(_, _, let toolOutput, _) = event else {
            return XCTFail("Expected toolComplete")
        }
        XCTAssertEqual(toolOutput, "found")
    }

    // MARK: - context.update

    func testContextUpdate() {
        let event = parse(#"""
        {"type": "context.update", "session_id": "s1", "payload": {"context_percent": 45.5, "context_used": 1000, "context_max": 2000}}
        """#)
        guard case .contextUpdate(_, let percent, let used, let max) = event else {
            return XCTFail("Expected contextUpdate")
        }
        XCTAssertEqual(percent, 45.5)
        XCTAssertEqual(used, 1000)
        XCTAssertEqual(max, 2000)
    }

    func testContextUpdateDefaultsToZero() {
        let event = parse(#"""
        {"type": "context.update", "session_id": "s1", "payload": {}}
        """#)
        guard case .contextUpdate(_, let percent, let used, let max) = event else {
            return XCTFail("Expected contextUpdate")
        }
        XCTAssertEqual(percent, 0.0)
        XCTAssertEqual(used, 0)
        XCTAssertEqual(max, 0)
    }

    // MARK: - background.complete / btw.complete

    func testSideAgentCompletions() {
        guard case .sideAgentComplete(let sessionId, let kind, let taskId, let text, let question) = parse(#"""
        {"type": "btw.complete", "session_id": "s1", "payload": {"task_id": "btw_1a2b3c", "question": "what did we decide?", "text": "Ship on Friday."}}
        """#) else { return XCTFail("Expected sideAgentComplete") }
        XCTAssertEqual(sessionId, "s1")
        XCTAssertEqual(kind, .btw)
        XCTAssertEqual(taskId, "btw_1a2b3c")
        XCTAssertEqual(text, "Ship on Friday.")
        XCTAssertEqual(question, "what did we decide?")

        guard case .sideAgentComplete(_, let bgKind, let bgTask, let bgText, let bgQuestion) = parse(#"""
        {"type": "background.complete", "session_id": "s1", "payload": {"task_id": "bg_4d5e6f", "text": "error: boom"}}
        """#) else { return XCTFail("Expected sideAgentComplete") }
        XCTAssertEqual(bgKind, .background)
        XCTAssertEqual(bgTask, "bg_4d5e6f")
        XCTAssertEqual(bgText, "error: boom")
        XCTAssertNil(bgQuestion)

        XCTAssertNil(parse(#"""
        {"type": "btw.complete", "session_id": "s1", "payload": {"task_id": "btw_1", "text": "  "}}
        """#))
    }

    // MARK: - session.usage

    /// Hermes pushes live usage as `session.usage` once a second during a
    /// turn, with the context fields nested under `payload.usage`.
    func testSessionUsageMapsNestedContextFields() {
        let event = parse(#"""
        {"type": "session.usage", "session_id": "s1", "payload": {"usage": {"model": "m", "input": 900, "output": 40, "context_used": 45000, "context_max": 100000, "context_percent": 45, "context_source": "provider_usage"}}}
        """#)
        guard case .usageTick(let sessionId, let context?, let promptCache) = event else {
            return XCTFail("Expected usageTick, got \(String(describing: event))")
        }
        XCTAssertEqual(sessionId, "s1")
        XCTAssertEqual(context, ContextReading(percent: 45, used: 45000, max: 100000))
        // A partial view (no `calls`) says nothing about the prompt cache.
        XCTAssertEqual(promptCache, .unchanged)
    }

    /// Hermes omits the context fields while the window is unknown (no
    /// compressor yet, or nothing sent): that must not zero the meter.
    func testSessionUsageWithoutContextFieldsIsIgnored() {
        // A complete view (with `calls`) still says the prompt cache's
        // window is unknown, but leaves the meter alone.
        guard case .usageTick(_, nil, .unknown) = parse(#"""
        {"type": "session.usage", "session_id": "s1", "payload": {"usage": {"model": "m", "input": 0, "output": 0, "calls": 0}}}
        """#) else { return XCTFail("Expected a usage tick with no context") }
        XCTAssertNil(parse(#"""
        {"type": "session.usage", "session_id": "s1", "payload": {"usage": {"context_used": 10, "context_max": 0, "context_percent": 0}}}
        """#))
    }

    /// hermes-agent#161103: each tick, and each idle keep-alive's, carries
    /// the prompt cache's deadline, top level and in the usage view.
    func testSessionUsageCarriesThePromptCacheDeadline() {
        guard case .usageTick(_, let context?, .until(let at)) = parse(#"""
        {"type": "session.usage", "session_id": "s1", "payload": {"prompt_cache_warm_until": 1700000300.5, "usage": {"calls": 2, "context_used": 10, "context_max": 100, "cache_warm_until": 1700000300.5}}}
        """#) else { return XCTFail("Expected a usage tick with a deadline") }
        XCTAssertEqual(at, 1_700_000_300.5)
        XCTAssertEqual(context.max, 100)
        guard case .usageTick(_, nil, .until(1_700_000_400)) = parse(#"""
        {"type": "session.usage", "session_id": "s1", "payload": {"usage": {"calls": 2, "cache_warm_until": 1700000400}}}
        """#) else { return XCTFail("Expected the usage view's deadline") }
    }

    /// A model switch, compaction or /new: Hermes sends the deadline alone, as
    /// 0, and the cache reads cold at once.
    func testABareColdFrameTurnsThePromptCacheCold() {
        guard case .usageTick(let sessionId, nil, .until(0)) = parse(#"""
        {"type": "session.usage", "session_id": "s1", "payload": {"prompt_cache_warm_until": 0.0}}
        """#) else { return XCTFail("Expected a cold usage tick") }
        XCTAssertEqual(sessionId, "s1")
    }

    @MainActor
    func testTheOpenChatKeepsItsPromptCacheDeadlineAndAnotherChatDropsIt() throws {
        let defaults = makeScratchDefaults("StreamEventParserTests")
        let state = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        state.activeSessionId = "s1"
        state.handleStreamEvent(try XCTUnwrap(parse(#"""
        {"type": "session.usage", "session_id": "s1", "payload": {"prompt_cache_warm_until": 1700000300, "usage": {"calls": 1, "context_used": 10, "context_max": 100, "cache_warm_until": 1700000300}}}
        """#)))
        XCTAssertEqual(state.runtime.promptCacheWarmUntil, 1_700_000_300)
        XCTAssertEqual(state.runtime.contextMax, 100)

        // A partial tick changes nothing; another chat's tick isn't this one's.
        state.handleStreamEvent(try XCTUnwrap(parse(#"""
        {"type": "session.usage", "session_id": "s1", "payload": {"usage": {"context_used": 20, "context_max": 100}}}
        """#)))
        state.handleStreamEvent(try XCTUnwrap(parse(#"""
        {"type": "session.usage", "session_id": "s2", "payload": {"prompt_cache_warm_until": 0}}
        """#)))
        XCTAssertEqual(state.runtime.promptCacheWarmUntil, 1_700_000_300)

        // A complete view without the deadline: the window is unknown now.
        state.handleStreamEvent(try XCTUnwrap(parse(#"""
        {"type": "session.usage", "session_id": "s1", "payload": {"usage": {"calls": 2}}}
        """#)))
        XCTAssertNil(state.runtime.promptCacheWarmUntil)

        state.handleStreamEvent(try XCTUnwrap(parse(#"""
        {"type": "session.usage", "session_id": "s1", "payload": {"prompt_cache_warm_until": 0}}
        """#)))
        XCTAssertEqual(state.runtime.promptCacheWarmUntil, 0)
        XCTAssertEqual(PromptCacheState.isLive(state.runtime.promptCacheWarmUntil), false)

        state.activeSessionId = "s2"
        XCTAssertNil(state.runtime.promptCacheWarmUntil)
    }

    func testAPromptCacheDeadlineIsLiveUntilItPasses() {
        let now = Date(timeIntervalSince1970: 1000)
        XCTAssertEqual(PromptCacheState.isLive(1001, now: now), true)
        XCTAssertEqual(PromptCacheState.isLive(1000, now: now), false)
        XCTAssertEqual(PromptCacheState.isLive(0, now: now), false)
        XCTAssertNil(PromptCacheState.isLive(nil, now: now))
        XCTAssertTrue(PromptCacheState.timeLeft(1030, now: now).hasPrefix("<"))
        XCTAssertNotEqual(PromptCacheState.timeLeft(1000 + 4 * 60 + 59, now: now), PromptCacheState.timeLeft(1000 + 5 * 60, now: now))
        // An absurd deadline reads, rather than trapping.
        XCTAssertFalse(PromptCacheState.timeLeft(1e19, now: now).isEmpty)
    }

    func testAResumeSnapshotReadsThePromptCacheFromItsUsage() {
        XCTAssertEqual(SessionRuntimeSnapshot(object: ["usage": .object(["calls": .number(3), "cache_warm_until": .number(1_700_000_300)])]).promptCache, .until(1_700_000_300))
        XCTAssertEqual(SessionRuntimeSnapshot(object: ["usage": .object(["calls": .number(3)])]).promptCache, .unknown)
        XCTAssertEqual(SessionRuntimeSnapshot(object: [:]).promptCache, .unchanged)
    }

    /// Hermes' `context_percent` is 0-100, so a session at 1% of a large
    /// window must read 1%, not a full meter.
    @MainActor
    func testSessionUsageAtOnePercentDoesNotFillTheMeter() throws {
        let defaults = makeScratchDefaults("StreamEventParserTests")
        let state = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        state.activeSessionId = "s1"
        let event = try XCTUnwrap(parse(#"""
        {"type": "session.usage", "session_id": "s1", "payload": {"usage": {"context_used": 10000, "context_max": 1000000, "context_percent": 1}}}
        """#))

        state.handleStreamEvent(event)

        XCTAssertEqual(state.runtime.contextUsed, 10000)
        XCTAssertEqual(state.runtime.contextMax, 1_000_000)
        XCTAssertEqual(state.runtime.contextPercent, 1, accuracy: 0.001)
    }

    // MARK: - cwd.update

    func testCwdUpdate() {
        let event = parse(#"""
        {"type": "cwd.update", "session_id": "s1", "payload": {"cwd": "/home/user/project"}}
        """#)
        guard case .cwdUpdate(_, let cwd) = event else {
            return XCTFail("Expected cwdUpdate")
        }
        XCTAssertEqual(cwd, "/home/user/project")
    }

    // MARK: - model.update

    func testModelUpdate() {
        let event = parse(#"""
        {"type": "model.update", "session_id": "s1", "payload": {"model": "gpt-4", "provider": "openai"}}
        """#)
        guard case .modelUpdate(_, let model, let provider) = event else {
            return XCTFail("Expected modelUpdate")
        }
        XCTAssertEqual(model, "gpt-4")
        XCTAssertEqual(provider, "openai")
    }

    // MARK: - interrupted

    func testMessageInterrupted() {
        let event = parse(#"""
        {"type": "message.interrupted", "session_id": "s1"}
        """#)
        if case .messageInterrupted(let sessionId) = event {
            XCTAssertEqual(sessionId, "s1")
        } else {
            XCTFail("Expected messageInterrupted")
        }
    }

    func testSessionInterrupted() {
        let event = parse(#"""
        {"type": "session.interrupted", "session_id": "s1"}
        """#)
        if case .messageInterrupted = event {} else {
            XCTFail("Expected messageInterrupted for session.interrupted")
        }
    }

    // MARK: - session.info

    func testSessionInfoWithRunningSnapshot() {
        let event = parse(#"""
        {"type": "session.info", "session_id": "s1", "payload": {"running": true, "model": "test-model"}}
        """#)
        guard case .sessionInfo(let sessionId, let snapshot) = event else {
            return XCTFail("Expected sessionInfo")
        }
        XCTAssertEqual(sessionId, "s1")
        XCTAssertEqual(snapshot.running, true)
        XCTAssertEqual(snapshot.model, "test-model")
    }

    func testSessionInfoWithEmptyPayload() {
        let event = parse(#"""
        {"type": "session.info", "session_id": "s1", "payload": {}}
        """#)
        guard case .sessionInfo(_, let snapshot) = event else {
            return XCTFail("Expected sessionInfo")
        }
        XCTAssertNil(snapshot.running)
    }

    // MARK: - subagent events

    func testSubagentSpawn() {
        let event = parse(#"""
        {"type": "subagent.spawn", "session_id": "s1", "payload": {"id": "agent-1", "goal": "Fix the bug", "task_count": 3}}
        """#)
        guard case .delegateAgent(_, let activity) = event else {
            return XCTFail("Expected delegateAgent")
        }
        XCTAssertEqual(activity.id, "agent-1")
        XCTAssertEqual(activity.goal, "Fix the bug")
        XCTAssertEqual(activity.status, .queued)
        XCTAssertEqual(activity.taskCount, 3)
    }

    func testSubagentComplete() {
        let event = parse(#"""
        {"type": "subagent.complete", "session_id": "s1", "payload": {"id": "agent-1", "summary": "Done"}}
        """#)
        guard case .delegateAgent(_, let activity) = event else {
            return XCTFail("Expected delegateAgent")
        }
        XCTAssertEqual(activity.status, .completed)
        XCTAssertEqual(activity.summary, "Done")
    }

    func testSubagentFail() {
        let event = parse(#"""
        {"type": "subagent.fail", "session_id": "s1", "payload": {"id": "agent-1"}}
        """#)
        guard case .delegateAgent(_, let activity) = event else {
            return XCTFail("Expected delegateAgent")
        }
        XCTAssertEqual(activity.status, .failed)
    }

    /// #492: Hermes names the agent `subagent_id` on every event, so its
    /// start, tool and complete events land on one card that ends Completed.
    func testSubagentEventsShareHermesSubagentID() {
        let frames = [
            #"{"type": "subagent.start", "session_id": "s1", "payload": {"goal": "Check requests", "task_count": 1, "task_index": 0, "subagent_id": "sa-0-abc", "model": "m1", "text": "Check requests"}}"#,
            #"{"type": "subagent.tool", "session_id": "s1", "payload": {"goal": "Check requests", "task_count": 1, "task_index": 0, "subagent_id": "sa-0-abc", "tool_name": "skill_view", "text": "SKILL.md"}}"#,
            #"{"type": "subagent.complete", "session_id": "s1", "payload": {"goal": "Check requests", "task_count": 1, "task_index": 0, "subagent_id": "sa-0-abc", "status": "completed", "summary": "Both approved"}}"#,
        ]
        let activities: [DelegateAgentActivity] = frames.compactMap {
            guard case .delegateAgent(_, let activity) = parse($0) else { return nil }
            return activity
        }
        XCTAssertEqual(activities.count, 3)
        XCTAssertEqual(Set(activities.map(\.id)), ["sa-0-abc"])
        XCTAssertTrue(activities.allSatisfy(\.hasGatewayID))
        XCTAssertEqual(activities[1].currentTool, "skill_view")

        let card = activities.dropFirst().reduce(activities[0]) { $0.merged(with: $1) }
        XCTAssertEqual(card.status, .completed)
        XCTAssertNil(card.currentTool)
        XCTAssertEqual(card.model, "m1")
        XCTAssertEqual(card.summary, "Both approved")
        XCTAssertEqual(card.stream.map(\.text), ["Check requests", "SKILL.md", "Both approved"])
    }

    /// Issue 1553: a card knows how long its agent has run. The first
    /// running event starts the clock, Hermes' end figure is the time it
    /// ran, and an end without one counts from the start to that end.
    func testADelegateCardKnowsHowLongItsAgentRan() throws {
        func activity(_ json: String) throws -> DelegateAgentActivity {
            struct NotADelegateEvent: Error {}
            guard case .delegateAgent(_, let activity) = parse(json) else { throw NotADelegateEvent() }
            return activity
        }
        var start = try activity(#"{"type": "subagent.start", "session_id": "s1", "payload": {"goal": "g", "task_count": 1, "task_index": 0, "subagent_id": "sa-1"}}"#)
        start.startedAt = Date(timeIntervalSince1970: 1_000)
        XCTAssertEqual(start.elapsed(at: Date(timeIntervalSince1970: 1_042)), 42)
        XCTAssertEqual(start.elapsed(at: Date(timeIntervalSince1970: 900)), 0, "Hermes' clock ahead of the phone's never reads negative")

        var tool = try activity(#"{"type": "subagent.tool", "session_id": "s1", "payload": {"goal": "g", "task_index": 0, "subagent_id": "sa-1", "tool_name": "web_search"}}"#)
        tool.startedAt = Date(timeIntervalSince1970: 1_030)
        XCTAssertEqual(start.merged(with: tool).startedAt, Date(timeIntervalSince1970: 1_000), "the first start is the start")

        let complete = try activity(#"{"type": "subagent.complete", "session_id": "s1", "payload": {"goal": "g", "task_index": 0, "subagent_id": "sa-1", "status": "completed", "duration_seconds": 63.5}}"#)
        XCTAssertNil(complete.startedAt, "an end doesn't start a clock")
        let ended = start.merged(with: complete)
        XCTAssertEqual(ended.duration, 63.5)
        XCTAssertEqual(ended.elapsed(at: Date(timeIntervalSince1970: 99_999)), 63.5, "a finished agent's time stops")

        var silentEnd = try activity(#"{"type": "subagent.complete", "session_id": "s1", "payload": {"subagent_id": "sa-1", "status": "completed"}}"#)
        silentEnd.updatedAt = Date(timeIntervalSince1970: 1_010)
        XCTAssertEqual(start.merged(with: silentEnd).duration, 10)
        XCTAssertEqual(start.ended(as: .interrupted, at: Date(timeIntervalSince1970: 1_005)).duration, 5)

        // An end only the roster found shows no time; a later end event's
        // own figure still fills it in.
        var running = start
        running.hasGatewayID = true
        running.sessionId = "s1"
        running.updatedAt = Date(timeIntervalSince1970: 1_001)
        let found = try XCTUnwrap(DelegateAgentActivity.reconciled(
            [running], sessionId: "s1", liveIDs: [], changedBefore: Date(timeIntervalSince1970: 2_000)
        ).first)
        XCTAssertEqual(found.status, .completed)
        XCTAssertNil(found.duration)
        XCTAssertNil(found.elapsed(at: Date(timeIntervalSince1970: 3_000)))
        XCTAssertEqual(found.merged(with: complete).duration, 63.5)

        let queued = try activity(#"{"type": "subagent.spawn_requested", "session_id": "s1", "payload": {"goal": "g", "task_count": 1, "task_index": 0, "subagent_id": "sa-2"}}"#)
        XCTAssertNil(queued.startedAt)
        XCTAssertNil(queued.elapsed(at: Date()), "a queued agent has no time yet")
    }

    /// Issue 1553: Hermes' own `started_at` dates a card from the roster, and
    /// outranks a later first event the chat happened to see.
    func testTheRosterDatesItsAgentsCards() throws {
        let row = try JSONDecoder().decode(AnyCodable.self, from: Data(#"{"subagent_id": "a", "status": "running", "started_at": 1000.5}"#.utf8)).objectValue
        let listed = try XCTUnwrap(DelegateAgentActivity(rosterRow: row, sessionId: "s1"))
        XCTAssertEqual(listed.startedAt, Date(timeIntervalSince1970: 1000.5))

        var seenLate = DelegateAgentActivity(id: "a", goal: "g", model: nil, status: .running, taskCount: 1, taskIndex: 0,
                                             currentTool: nil, summary: nil, stream: [], hasGatewayID: true, sessionId: "s1")
        seenLate.startedAt = Date(timeIntervalSince1970: 2_000)
        XCTAssertEqual(DelegateAgentActivity.adopting([seenLate], roster: [listed]).first?.startedAt, Date(timeIntervalSince1970: 1000.5))
        var seenFirst = seenLate
        seenFirst.startedAt = Date(timeIntervalSince1970: 900)
        XCTAssertEqual(DelegateAgentActivity.adopting([seenFirst], roster: [listed]).first?.startedAt, Date(timeIntervalSince1970: 900))
    }

    func testSubagentWithoutIDKeysOnGoalAndSlot() {
        let first = parse(#"{"type": "subagent.tool", "session_id": "s1", "payload": {"goal": "Research", "task_index": 1, "text": "web_search"}}"#)
        let second = parse(#"{"type": "subagent.progress", "session_id": "s1", "payload": {"goal": "Research", "task_index": 1, "text": "2 tools"}}"#)
        guard case .delegateAgent(_, let a) = first, case .delegateAgent(_, let b) = second else {
            return XCTFail("Expected delegateAgent")
        }
        XCTAssertEqual(a.id, b.id)
        XCTAssertFalse(a.hasGatewayID)

        let otherChat = parse(#"{"type": "subagent.tool", "session_id": "s2", "payload": {"goal": "Research", "task_index": 1, "text": "web_search"}}"#)
        guard case .delegateAgent(_, let c) = otherChat else { return XCTFail("Expected delegateAgent") }
        XCTAssertNotEqual(a.id, c.id)
    }

    func testSubagentWithDelegationIDKeysWithoutGoal() {
        let first = parse(#"{"type": "subagent.start", "session_id": "s1", "payload": {"delegation_id": "d1", "task_index": 2, "goal": "Research"}}"#)
        let second = parse(#"{"type": "subagent.tool", "session_id": "s1", "payload": {"delegation_id": "d1", "task_index": 2, "goal": ""}}"#)
        guard case .delegateAgent(_, let a) = first, case .delegateAgent(_, let b) = second else {
            return XCTFail("Expected delegateAgent")
        }
        XCTAssertEqual(a.id, b.id)
    }

    func testEmptySubagentIDIsNotAGatewayID() {
        let event = parse(#"{"type": "subagent.tool", "session_id": "s1", "payload": {"subagent_id": "", "goal": "Research", "task_index": 0}}"#)
        guard case .delegateAgent(_, let activity) = event else { return XCTFail("Expected delegateAgent") }
        XCTAssertFalse(activity.hasGatewayID)
        XCTAssertFalse(activity.id.isEmpty)
    }

    func testSubagentErrorAndTimeoutAreFailures() {
        for status in ["error", "timeout"] {
            let event = parse(#"{"type": "subagent.complete", "session_id": "s1", "payload": {"subagent_id": "a", "goal": "g", "status": "\#(status)"}}"#)
            guard case .delegateAgent(_, let activity) = event else {
                return XCTFail("Expected delegateAgent")
            }
            XCTAssertEqual(activity.status, .failed, status)
        }
    }

    func testSubagentCompleteWithUnknownStatusEnds() {
        let event = parse(#"{"type": "subagent.complete", "session_id": "s1", "payload": {"subagent_id": "a", "goal": "g", "status": "cancelled"}}"#)
        guard case .delegateAgent(_, let activity) = event else { return XCTFail("Expected delegateAgent") }
        XCTAssertEqual(activity.status, .completed)

        let failed = parse(#"{"type": "subagent.fail", "session_id": "s1", "payload": {"subagent_id": "a", "goal": "g", "status": "cancelled"}}"#)
        guard case .delegateAgent(_, let failedActivity) = failed else { return XCTFail("Expected delegateAgent") }
        XCTAssertEqual(failedActivity.status, .failed)
    }

    func testSubagentWithoutAnyKeyStillSharesACard() {
        let first = parse(#"{"type": "subagent.tool", "session_id": "s1", "payload": {"text": "a"}}"#)
        let second = parse(#"{"type": "subagent.tool", "session_id": "s1", "payload": {"text": "b", "model": ""}}"#)
        guard case .delegateAgent(_, let a) = first, case .delegateAgent(_, let b) = second else {
            return XCTFail("Expected delegateAgent")
        }
        XCTAssertEqual(a.id, b.id)
        XCTAssertNil(b.model)
    }

    /// Issue 2142: a chat opened while its delegate agents run never saw
    /// them start, so Hermes' roster (`subagent.list`) gives it their cards.
    func testARosterRowIsTheCardItsEventsWouldHaveMade() throws {
        func row(_ json: String) throws -> [String: AnyCodable]? {
            try JSONDecoder().decode(AnyCodable.self, from: Data(json.utf8)).objectValue
        }
        let running = try XCTUnwrap(DelegateAgentActivity(
            rosterRow: row(#"{"subagent_id": "a", "goal": "Research", "model": "glm", "status": "running", "last_tool": "web_search", "depth": 0}"#),
            sessionId: "s1"
        ))
        XCTAssertEqual(running.id, "a")
        XCTAssertEqual(running.goal, "Research")
        XCTAssertEqual(running.model, "glm")
        XCTAssertEqual(running.status, .running)
        XCTAssertEqual(running.currentTool, "web_search")
        XCTAssertEqual(running.sessionId, "s1")
        XCTAssertTrue(running.hasGatewayID, "the roster can end it later")

        let queued = try XCTUnwrap(DelegateAgentActivity(rosterRow: row(#"{"subagent_id": "b", "status": "queued", "model": ""}"#), sessionId: "s1"))
        XCTAssertEqual(queued.status, .queued)
        XCTAssertNil(queued.model)
        let unnamed = try XCTUnwrap(DelegateAgentActivity(rosterRow: row(#"{"subagent_id": "c", "status": "thinking"}"#), sessionId: "s1"))
        XCTAssertEqual(unnamed.status, .running, "the roster lists the agents Hermes still has")
        let timedOut = try XCTUnwrap(DelegateAgentActivity(rosterRow: row(#"{"subagent_id": "d", "status": "timeout"}"#), sessionId: "s1"))
        XCTAssertEqual(timedOut.status, .failed)
        let cancelled = try XCTUnwrap(DelegateAgentActivity(rosterRow: row(#"{"subagent_id": "e", "status": "cancelled"}"#), sessionId: "s1"))
        XCTAssertEqual(cancelled.status, .interrupted, "an ended agent the roster still lists doesn't keep the chat waiting")
        XCTAssertNil(DelegateAgentActivity(rosterRow: try row(#"{"subagent_id": "", "goal": "g"}"#), sessionId: "s1"))
        XCTAssertNil(DelegateAgentActivity(rosterRow: nil, sessionId: "s1"))
    }

    func testARosterAddsOnlyTheAgentsTheChatHasNoCardFor() {
        func agent(_ id: String, _ status: DelegateAgentActivity.Status, goal: String = "g") -> DelegateAgentActivity {
            DelegateAgentActivity(id: id, goal: goal, status: status, taskCount: 1, taskIndex: 0, stream: [], hasGatewayID: true, sessionId: "s1")
        }
        let cards = [agent("a", .completed, goal: "as its events left it")]
        let adopted = DelegateAgentActivity.adopting(cards, roster: [agent("a", .running), agent("b", .running), agent("c", .queued)])
        XCTAssertEqual(adopted.map(\.id), ["a", "b", "c"])
        XCTAssertEqual(adopted[0], cards[0], "an end the chat heard stands over a roster read before it")
        XCTAssertEqual(DelegateAgentActivity.activeCount(adopted), 2, "queued and running both keep the chat waiting")
        XCTAssertEqual(DelegateAgentActivity.adopting(cards, roster: []), cards)
        XCTAssertEqual(DelegateAgentActivity.activeCount(cards), 0)

        // Issue 2206: a card kept from before a resume moves to the runtime
        // the roster was read for, keeping what its events said.
        var resumed = agent("b", .running)
        resumed.sessionId = "s2"
        let moved = DelegateAgentActivity.adopting([agent("b", .running, goal: "kept")], roster: [resumed])
        XCTAssertEqual(moved.map(\.sessionId), ["s2"])
        XCTAssertEqual(moved.first?.goal, "kept")
        let notMoved = DelegateAgentActivity.adopting([agent("b", .running)], roster: [resumed], moving: false)
        XCTAssertEqual(notMoved.map(\.sessionId), ["s1"], "an earlier runtime's roster moves no card")
    }

    func testFirstReportedEndWins() {
        let done = DelegateAgentActivity(id: "a", goal: "g", status: .completed, taskCount: 1, taskIndex: 0, stream: [])
        let lateFail = DelegateAgentActivity(id: "a", goal: "g", status: .failed, taskCount: 1, taskIndex: 0, stream: [])
        XCTAssertEqual(done.merged(with: lateFail).status, .completed)
        XCTAssertEqual(lateFail.merged(with: done).status, .failed)

        let running = DelegateAgentActivity(id: "a", goal: "g", status: .running, taskCount: 1, taskIndex: 0, stream: [])
        let lateSpawn = DelegateAgentActivity(id: "a", goal: "g", status: .queued, taskCount: 1, taskIndex: 0, stream: [])
        XCTAssertEqual(running.merged(with: lateSpawn).status, .running)
    }

    func testFinishedSubagentStaysFinishedOnLateProgress() {
        let done = DelegateAgentActivity(id: "a", goal: "g", status: .completed, taskCount: 1, taskIndex: 0, stream: [])
        let late = DelegateAgentActivity(id: "a", goal: "", status: .running, taskCount: 1, taskIndex: 0, currentTool: "terminal", stream: [])
        let merged = done.merged(with: late)
        XCTAssertEqual(merged.status, .completed)
        XCTAssertNil(merged.currentTool)
        XCTAssertEqual(merged.goal, "g")
    }

    func testRosterFinishesAgentsHermesNoLongerRuns() {
        let old = Date(timeIntervalSince1970: 100)
        let cutoff = Date(timeIntervalSince1970: 200)
        func agent(_ id: String, session: String = "s1", gatewayID: Bool = true, at date: Date = old) -> DelegateAgentActivity {
            DelegateAgentActivity(id: id, goal: id, status: .running, taskCount: 1, taskIndex: 0, stream: [],
                                  hasGatewayID: gatewayID, sessionId: session, updatedAt: date)
        }
        let agents = [
            agent("ended"),
            agent("live"),
            agent("other-session", session: "s2"),
            agent("legacy", gatewayID: false),
            agent("fresh", at: Date(timeIntervalSince1970: 300)),
        ]
        var queued = agent("queued")
        queued.status = .queued
        let result = DelegateAgentActivity.reconciled(agents + [queued], sessionId: "s1", liveIDs: ["live"], changedBefore: cutoff)
        XCTAssertEqual(result.map(\.status), [.completed, .running, .running, .running, .running, .queued])
    }

    // MARK: - clarify.request

    func testClarifyWithStringChoices() {
        let event = parse(#"""
        {"type": "clarify.request", "session_id": "s1", "payload": {"request_id": "req-1", "question": "Which env?", "choices": ["staging", "prod"]}}
        """#)
        guard case .clarify(let sessionId, let activity) = event else {
            return XCTFail("Expected clarify")
        }
        XCTAssertEqual(sessionId, "s1")
        XCTAssertEqual(activity.requestId, "req-1")
        XCTAssertEqual(activity.questions.count, 1)
        XCTAssertEqual(activity.questions[0].id, "q0")
        XCTAssertEqual(activity.questions[0].question, "Which env?")
        XCTAssertEqual(activity.questions[0].choices.map(\.value), ["staging", "prod"])
        XCTAssertFalse(activity.questions[0].multiSelect)
        XCTAssertEqual(activity.status, .pending)
    }

    func testClarifyWithObjectChoices() {
        let event = parse(#"""
        {"type": "clarify", "session_id": "s1", "payload": {"requestId": "req-2", "prompt": "Pick one", "options": [{"label": "Current", "value": "current"}]}}
        """#)
        guard case .clarify(_, let activity) = event else {
            return XCTFail("Expected clarify")
        }
        XCTAssertEqual(activity.questions[0].choices, [ClarifyChoice(label: "Current", value: "current")])
    }

    func testClarifyBatchQuestionsParseInGatewayOrder() {
        let event = parse(#"""
        {"type": "clarify.request", "session_id": "s1", "payload": {"request_id": "req-1", "questions": [
            {"qid": "environment", "question": "Which environment?", "choices": ["staging", "prod"], "multi_select": false},
            {"qid": "tests", "question": "Which tests should run?", "choices": ["unit", "integration", "ui"], "multi_select": true},
            {"qid": "notes", "question": "Any additional notes?", "choices": []}
        ]}}
        """#)
        guard case .clarify(_, let activity) = event else {
            return XCTFail("Expected clarify")
        }
        XCTAssertEqual(activity.requestId, "req-1")
        XCTAssertEqual(activity.questions.map(\.id), ["environment", "tests", "notes"], "The gateway qid is the question identity")
        XCTAssertEqual(activity.questions.map(\.question), [
            "Which environment?",
            "Which tests should run?",
            "Any additional notes?"
        ])
        XCTAssertEqual(activity.questions[0].choices.map(\.value), ["staging", "prod"])
        XCTAssertFalse(activity.questions[0].multiSelect)
        XCTAssertTrue(activity.questions[1].multiSelect, "multi_select must survive normalization")
        XCTAssertTrue(activity.questions[2].choices.isEmpty, "A choice-less question is a free-text question")
        XCTAssertFalse(activity.questions[2].multiSelect, "multi_select without choices degrades like the gateway does")
    }

    func testClarifyBatchWithSingleQuestionPreservesQID() {
        let event = parse(#"""
        {"type": "clarify.request", "session_id": "s1", "payload": {"request_id": "req-1", "questions": [{"qid": "only", "question": "One?", "choices": ["a"]}]}}
        """#)
        guard case .clarify(_, let activity) = event else {
            return XCTFail("Expected clarify")
        }
        XCTAssertEqual(activity.questions.map(\.id), ["only"], "A real batch qid is never replaced by a synthetic id")
    }

    func testClarifyBatchObjectChoicesRemainCompatible() {
        let event = parse(#"""
        {"type": "clarify.request", "session_id": "s1", "payload": {"request_id": "req-1", "questions": [{"qid": "q", "question": "Pick", "choices": [{"label": "Current", "value": "current"}]}]}}
        """#)
        guard case .clarify(_, let activity) = event else {
            return XCTFail("Expected clarify")
        }
        XCTAssertEqual(activity.questions[0].choices, [ClarifyChoice(label: "Current", value: "current")])
    }

    func testClarifyBatchDropsMalformedQuestionsButKeepsAnswerableOnes() {
        let event = parse(#"""
        {"type": "clarify.request", "session_id": "s1", "payload": {"request_id": "req-1", "questions": [
            {"question": "No qid, unanswerable per question", "choices": ["a"]},
            {"qid": "ok", "question": "Valid", "choices": ["a", "b"]},
            {"qid": "empty", "question": "   ", "choices": ["a"]}
        ]}}
        """#)
        guard case .clarify(_, let activity) = event else {
            return XCTFail("Expected clarify")
        }
        XCTAssertEqual(activity.questions.map(\.id), ["ok"], "Malformed siblings are dropped deliberately; answerable ones survive")
    }

    func testClarifyBatchFailsWithoutAnyAnswerableQuestion() {
        let event = parse(#"""
        {"type": "clarify.request", "session_id": "s1", "payload": {"request_id": "req-1", "questions": [{"qid": "empty", "question": "", "choices": []}]}}
        """#)
        XCTAssertNil(event)
    }

    func testClarifyBatchDeduplicatesRepeatedQIDs() {
        // Repeated qids would violate Identifiable in the card's ForEach and
        // make per-question answers ambiguous; keep the first occurrence.
        let event = parse(#"""
        {"type": "clarify.request", "session_id": "s1", "payload": {"request_id": "req-1", "questions": [
            {"qid": "dup", "question": "First", "choices": ["a"]},
            {"qid": "dup", "question": "Second", "choices": ["b"]},
            {"qid": "ok", "question": "Valid", "choices": ["c"]}
        ]}}
        """#)
        guard case .clarify(_, let activity) = event else {
            return XCTFail("Expected clarify")
        }
        XCTAssertEqual(activity.questions.map(\.id), ["dup", "ok"])
        XCTAssertEqual(activity.questions[0].question, "First")
    }

    func testClarifyBatchWithMissingRequestIDReturnsNil() {
        let event = parse(#"""
        {"type": "clarify.request", "session_id": "s1", "payload": {"questions": [{"qid": "a", "question": "Q?", "choices": ["x"]}]}}
        """#)
        XCTAssertNil(event)
    }

    func testClarifyLegacyScalarQuestionStillParsesWithoutTopLevelQuestions() {
        // A batch payload shape must not depend on a legacy top-level
        // question being present.
        let event = parse(#"""
        {"type": "clarify", "session_id": "s1", "payload": {"request_id": "req-1", "question": "Which env?", "choices": ["staging"]}}
        """#)
        guard case .clarify(_, let activity) = event else {
            return XCTFail("Expected clarify")
        }
        XCTAssertEqual(activity.questions.count, 1)
        XCTAssertEqual(activity.questions[0].question, "Which env?")
    }

    func testClarifyLegacyScalarMultiSelectParses() {
        let event = parse(#"""
        {"type": "clarify.request", "session_id": "s1", "payload": {"request_id": "req-1", "question": "Which tests?", "choices": ["unit", "ui"], "multi_select": true}}
        """#)
        guard case .clarify(_, let activity) = event else {
            return XCTFail("Expected clarify")
        }
        XCTAssertTrue(activity.questions[0].multiSelect)
    }

    // MARK: - clarify.expire

    func testClarifyExpireParsesRequestID() {
        let event = parse(#"""
        {"type": "clarify.expire", "session_id": "s1", "payload": {"request_id": "req-7"}}
        """#)
        guard case .clarifyExpire(let sessionId, let requestId, let reason) = event else {
            return XCTFail("Expected clarifyExpire")
        }
        XCTAssertEqual(sessionId, "s1")
        XCTAssertEqual(requestId, "req-7")
        XCTAssertNil(reason, "The legacy event carries no reason (it is always a timeout)")
    }

    func testRequestCancelForClarifyExpiresTheServerRequestCard() {
        let event = parse(#"""
        {"type": "request.cancel", "session_id": "s1", "payload": {"id": "srq-0123456789ab", "method": "clarify", "reason": "timeout"}}
        """#)
        guard case .clarifyExpire(let sessionId, let requestId, let reason) = event else {
            return XCTFail("Expected clarifyExpire")
        }
        XCTAssertEqual(sessionId, "s1")
        XCTAssertEqual(requestId, "srq-0123456789ab")
        XCTAssertEqual(reason, "timeout")
    }

    func testRequestCancelWithoutReasonIsNotATimeout() {
        let event = parse(#"""
        {"type": "request.cancel", "session_id": "s1", "payload": {"id": "srq-0123456789ab", "method": "clarify"}}
        """#)
        guard case .clarifyExpire(_, _, let reason) = event else {
            return XCTFail("Expected clarifyExpire")
        }
        XCTAssertEqual(reason, "", "Only the legacy clarify.expire (nil) or an explicit timeout reads as timed out")
    }

    func testRequestCancelResolvedDoesNotExpireClarify() {
        let event = parse(#"""
        {"type": "request.cancel", "session_id": "s1", "payload": {"id": "srq-0123456789ab", "method": "clarify", "reason": "resolved"}}
        """#)
        // Passed on as an answer, which the card reads as answered here or elsewhere, never timed out (issue 3105).
        guard case .clarifyExpire(_, _, let reason) = event else { return XCTFail("Expected clarifyExpire") }
        XCTAssertEqual(reason, "resolved")
    }

    func testRequestCancelForMaskedPromptExpiresIt() {
        let event = parse(#"""
        {"type": "request.cancel", "session_id": "s1", "payload": {"id": "srq-0123456789ab", "method": "sudo", "reason": "timeout"}}
        """#)
        guard case .inputPromptExpire(let sessionId, let requestId, let reason) = event else {
            return XCTFail("Expected inputPromptExpire")
        }
        XCTAssertEqual(reason, "timeout")
        XCTAssertEqual(sessionId, "s1")
        XCTAssertEqual(requestId, "srq-0123456789ab")
    }

    func testRequestCancelResolvedStillReachesAMaskedPrompt() {
        let event = parse(#"""
        {"type": "request.cancel", "session_id": "s1", "payload": {"id": "srq-0123456789ab", "method": "secret", "reason": "resolved"}}
        """#)
        guard case .inputPromptExpire(_, _, let reason) = event else {
            return XCTFail("Another surface answering a prompt must still reach its card")
        }
        XCTAssertEqual(reason, "resolved")
    }

    func testRequestCancelForApprovalIsIgnored() {
        // Approval cards are keyed by the queue id, not the server request id.
        let event = parse(#"""
        {"type": "request.cancel", "session_id": "s1", "payload": {"id": "srq-0123456789ab", "method": "approval", "reason": "resolved"}}
        """#)
        XCTAssertNil(event)
    }

    func testClarifyExpireWithoutRequestIDReturnsNil() {
        let event = parse(#"""
        {"type": "clarify.expire", "session_id": "s1", "payload": {}}
        """#)
        XCTAssertNil(event)
    }

    func testClarifyMissingRequestIdReturnsNil() {
        let event = parse(#"""
        {"type": "clarify", "session_id": "s1", "payload": {"question": "No ID"}}
        """#)
        XCTAssertNil(event)
    }

    func testClarifyMissingQuestionReturnsNil() {
        let event = parse(#"""
        {"type": "clarify", "session_id": "s1", "payload": {"request_id": "req-1"}}
        """#)
        XCTAssertNil(event)
    }

    // MARK: - approval.request

    func testApprovalRequestWithCommand() {
        let event = parse(#"""
        {"type": "approval.request", "session_id": "s1", "payload": {"command": "rm -rf /tmp", "description": "Clean up", "choices": ["once", "deny"]}}
        """#)
        guard case .approval(let sessionId, let activity) = event else {
            return XCTFail("Expected approval")
        }
        XCTAssertEqual(sessionId, "s1")
        XCTAssertEqual(activity.command, "rm -rf /tmp")
        XCTAssertEqual(activity.description, "Clean up")
        XCTAssertEqual(activity.choices, ["once", "deny"])
    }

    func testApprovalRequestWithFallbackDescription() {
        let event = parse(#"""
        {"type": "approval.request", "session_id": "s1", "payload": {}}
        """#)
        guard case .approval(_, let activity) = event else {
            return XCTFail("Expected approval")
        }
        XCTAssertEqual(activity.description, "Approval required")
        XCTAssertNil(activity.choices)
    }

    // MARK: - review.summary

    func testReviewSummaryWithSelfImprovementText() {
        let event = parse(#"""
        {"type": "review.summary", "session_id": "s1", "payload": {"text": "💾 Self-improvement review: ➕ Memory: added preference"}}
        """#)
        guard case .reviewSummary(_, let activity) = event else {
            return XCTFail("Expected reviewSummary")
        }
        XCTAssertNotNil(activity.summary)
        XCTAssertNotNil(activity.details)
    }

    /// Hermes Desktop renders every `review.summary` as a memory-write row,
    /// whatever its prose; Conduit mirrors it, dropping the leading glyph.
    func testReviewSummaryWithoutReviewPrefixStillSurfaces() {
        let event = parse(#"""
        {"type": "review.summary", "session_id": "s1", "payload": {"text": "💾 Memory updated"}}
        """#)
        guard case .reviewSummary(_, let activity) = event else {
            return XCTFail("Expected reviewSummary")
        }
        XCTAssertEqual(activity.summary, "Memory updated")
        XCTAssertNil(activity.details)
    }

    /// Hermes' fixed English summaries read in the app's language; a
    /// summary naming something (a skill) stays as Hermes wrote it.
    func testFixedReviewSummariesGoThroughTheAppLanguage() {
        let memory = AppLocalization.string("\(AppLocalization.string("Memory")) updated", table: .connection)
        // The parsed review keeps Hermes' words; the card localizes them.
        XCTAssertEqual(MessageNormalizer.reviewActivity(fromText: "💾 Self-improvement review: Memory updated")?.summary, "Memory updated")
        XCTAssertEqual(MessageNormalizer.localizedReviewSummary("Memory updated"), memory)
        XCTAssertEqual(MessageNormalizer.localizedReviewSummary("User profile updated"),
                       AppLocalization.string("\(AppLocalization.string("User profile", table: .connection)) updated", table: .connection))
        XCTAssertEqual(MessageNormalizer.localizedReviewSummary("Memory updated · User profile updated"),
                       "\(memory) · \(AppLocalization.string("\(AppLocalization.string("User profile", table: .connection)) updated", table: .connection))")
        XCTAssertEqual(MessageNormalizer.localizedReviewSummary("Memory updated · Memory updated"), memory)
        XCTAssertEqual(MessageNormalizer.localizedReviewSummary("📝 Skill 'hermes-release' patched"), "📝 Skill 'hermes-release' patched")
        XCTAssertEqual(MessageNormalizer.localizedReviewSummary("Memory updated · 📝 Skill 'x' created: y"), "Memory updated · 📝 Skill 'x' created: y")
    }

    /// The same summaries with French selected, so a summary left in
    /// English fails here.
    func testFixedReviewSummariesReadInFrench() {
        let standard = UserDefaults.standard
        let saved = standard.object(forKey: AppLanguageStore.defaultsKey)
        standard.set("fr", forKey: AppLanguageStore.defaultsKey)
        defer {
            if let saved {
                standard.set(saved, forKey: AppLanguageStore.defaultsKey)
            } else {
                standard.removeObject(forKey: AppLanguageStore.defaultsKey)
            }
        }
        // Parsed in French, the review still keeps Hermes' words, so a
        // saved one matches its transcript row and follows a later change.
        XCTAssertEqual(MessageNormalizer.reviewActivity(fromText: "💾 Self-improvement review: Memory updated")?.summary,
                       "Memory updated")
        XCTAssertEqual(MessageNormalizer.localizedReviewSummary("Memory updated"), "Mémoire : mise à jour")
        XCTAssertEqual(MessageNormalizer.localizedReviewSummary("Memory updated · "), "Mémoire : mise à jour")
        XCTAssertEqual(MessageNormalizer.localizedReviewSummary("Memory updated · · Skill updated."),
                       "Mémoire : mise à jour · Compétence : mise à jour")
        XCTAssertEqual(MessageNormalizer.localizedReviewSummary("User profile updated · Skill updated"),
                       "Profil utilisateur : mise à jour · Compétence : mise à jour")
        XCTAssertEqual(MessageNormalizer.localizedReviewSummary("Memory updated · Memory updated"), "Mémoire : mise à jour")
        XCTAssertEqual(MessageNormalizer.localizedReviewSummary("📝 Skill 'hermes-release' patched"), "📝 Skill 'hermes-release' patched")
    }

    func testReviewSummaryWithEmptyTextReturnsNil() {
        let event = parse(#"""
        {"type": "review.summary", "session_id": "s1", "payload": {"text": "  💾  "}}
        """#)
        XCTAssertNil(event)
    }

    // MARK: - another client's changes (#1026)

    func testUserMessageFromAnotherClient() {
        guard case .userMessage(let sessionId, let rowId, let text, let origin) = parse(#"""
        {"type": "user.message", "session_id": "s1", "payload": {"text": "Sent from the TUI", "row_id": 9010, "origin": "Windows", "busy": false}}
        """#) else {
            return XCTFail("Expected userMessage")
        }
        XCTAssertEqual(sessionId, "s1")
        XCTAssertEqual(rowId, 9010)
        XCTAssertEqual(text, "Sent from the TUI")
        XCTAssertEqual(origin, "Windows")

        guard case .userMessage(_, let noRow, _, let noOrigin) = parse(#"""
        {"type": "user.message", "session_id": "s1", "payload": {"text": "Hi", "row_id": null}}
        """#) else {
            return XCTFail("A row id isn't required")
        }
        XCTAssertNil(noRow)
        XCTAssertNil(noOrigin)
    }

    func testUserMessageWithoutTextOrSessionIsDropped() {
        XCTAssertNil(parse(#"{"type": "user.message", "session_id": "s1", "payload": {"text": "  "}}"#))
        XCTAssertNil(parse(#"{"type": "user.message", "payload": {"text": "Hi"}}"#))
    }

    func testSessionsChanged() {
        guard case .sessionsChanged = parse(#"{"type": "sessions.changed", "session_id": "", "payload": {}}"#) else {
            return XCTFail("Expected sessionsChanged")
        }
        guard case .sessionsChanged = parse(#"{"type": "sessions.changed"}"#) else {
            return XCTFail("Session-less and payload-less")
        }
    }

    // MARK: - unknown events

    func testUnknownEventBecomesUnparsed() {
        let event = parse(#"""
        {"type": "some.future.event", "session_id": "s1", "payload": {"custom": "data"}}
        """#)
        guard case .unparsed(let payload) = event else {
            return XCTFail("Expected unparsed")
        }
        XCTAssertNotNil(payload["type"])
    }

    // MARK: - edge cases

    func testNonObjectParamsReturnsNil() {
        let event = StreamEventParser.parse(params: .string("not an object"))
        XCTAssertNil(event)
    }

    func testMissingTypeDefaultsToUnparsed() {
        let event = parse(#"""
        {"session_id": "s1", "payload": {}}
        """#)
        if case .unparsed = event {} else {
            XCTFail("Missing type should produce unparsed")
        }
    }

    // MARK: - status.update

    func testStatusUpdateCompactingParses() {
        let event = parse(#"""
        {"type": "status.update", "session_id": "s1", "payload": {"kind": "compacting", "text": "Summarizing…"}}
        """#)
        guard case .statusUpdate(let sessionId, let kind, let text) = event else {
            return XCTFail("Expected statusUpdate, got \(String(describing: event))")
        }
        XCTAssertEqual(sessionId, "s1")
        XCTAssertEqual(kind, .compacting)
        XCTAssertEqual(text, "Summarizing…")
    }

    func testStatusUpdateCompactedParses() {
        let event = parse(#"""
        {"type": "status.update", "session_id": "s1", "payload": {"kind": "compacted", "text": "✓ Context compression complete"}}
        """#)
        guard case .statusUpdate(let sessionId, let kind, let text) = event else {
            return XCTFail("Expected statusUpdate, got \(String(describing: event))")
        }
        XCTAssertEqual(sessionId, "s1")
        XCTAssertEqual(kind, .compacted)
        XCTAssertEqual(text, "✓ Context compression complete")
    }

    func testStatusUpdateWithoutSessionIDIsRejected() {
        let event = parse(#"""
        {"type": "status.update", "session_id": "", "payload": {"kind": "compacted"}}
        """#)
        XCTAssertNil(event, "A session-less status edge must not drive conversation-scoped state")
    }

    func testStatusUpdateUnrelatedKindsNeverMasqueradeAsCompaction() {
        // The in-process manual compression path emits `compressing` and bare
        // `status` kinds; drivers use arbitrary strings. None of them may
        // parse as a compaction edge — they stay typed as `.other`.
        for rawKind in ["compressing", "status", "ready", "lifecycle"] {
            let event = parse(#"""
            {"type": "status.update", "session_id": "s1", "payload": {"kind": "\#(rawKind)"}}
            """#)
            guard case .statusUpdate(_, let kind, let text) = event else {
                return XCTFail("Expected statusUpdate for kind \(rawKind)")
            }
            XCTAssertNotEqual(kind, .compacting, rawKind)
            XCTAssertNotEqual(kind, .compacted, rawKind)
            XCTAssertEqual(kind, .other(rawKind), rawKind)
            XCTAssertNil(text, rawKind)
        }
    }
}
