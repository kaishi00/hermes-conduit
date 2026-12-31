import XCTest
@testable import Conduit

/// The V2 thinking and tool rows: what a step is called, what it was about,
/// and which tool the working line names.
extension ChatTypographyTests {
    func testStepStylesUseTheLiveActivityCategories() {
        XCTAssertEqual(ChatStepStyle(toolName: "web_search").category, .web)
        XCTAssertEqual(ChatStepStyle(toolName: "terminal").category, .terminal)
        XCTAssertEqual(ChatStepStyle(toolName: "browser_navigate").category, .browser)
        XCTAssertEqual(ChatStepStyle(toolName: "something_new").category, .tool)
    }

    func testPhoneToolsKeepOneCategoryButTheirOwnIcons() {
        let calendar = ChatStepStyle(toolName: "conduit_calendar")
        let health = ChatStepStyle(toolName: "conduit_health")
        XCTAssertEqual(calendar.category, .phone)
        XCTAssertEqual(health.category, .phone)
        XCTAssertEqual(calendar.symbol, "calendar")
        XCTAssertEqual(health.symbol, "heart")
        XCTAssertEqual(ChatStepStyle(toolName: "conduit_notify").symbol, "bell")
        XCTAssertEqual(ChatStepStyle(toolName: "conduit_unknown").symbol, "iphone")
    }

    func testEveryCategoryHasRunningAndDoneWords() {
        for category in HermesToolCategory.allCases {
            XCTAssertFalse(HermesTurnCopy.toolKey(category).isEmpty)
            XCTAssertFalse(AppLocalization.string(ChatStepStyle.doneKey(category), language: .source).isEmpty)
        }
    }

    func testStepSubjectPrefersTheSearchCommandOrPage() {
        XCTAssertEqual(ChatStepSubject.line(from: #"{"max_results": "5", "query": "dinner downtown"}"#), "dinner downtown")
        XCTAssertEqual(ChatStepSubject.line(from: #"{"command": "git status\nls"}"#), "git status ls")
        XCTAssertEqual(ChatStepSubject.line(from: #"{"zeta": "last", "alpha": "first"}"#), "first")
        XCTAssertEqual(ChatStepSubject.line(from: #"{"agent": "atlas", "message": "the brief is in"}"#), "the brief is in")
        XCTAssertEqual(ChatStepSubject.line(from: "plain text\nsecond line"), "plain text second line")
        XCTAssertNil(ChatStepSubject.line(from: "   "))
        XCTAssertNil(ChatStepSubject.line(from: #"{"count": 3}"#))
        XCTAssertNil(ChatStepSubject.line(from: nil))
        // A huge input isn't parsed: its start is shown as one line.
        let huge = #"{"query": "x", "blob": ""# + String(repeating: "a", count: ChatStepSubject.parseLimit) + #""}"#
        XCTAssertEqual(ChatStepSubject.line(from: huge)?.hasPrefix(#"{"query""#), true)
        XCTAssertLessThanOrEqual(ChatStepSubject.line(from: huge)?.count ?? 0, 200)
    }

    @MainActor
    func testWorkingLineNamesOnlyTheTurnsRunningTool() {
        func tool(_ id: String, _ name: String, _ status: ToolActivity.Status) -> ChatMessage {
            ChatMessage(
                id: id, role: .tool, content: "", timestamp: "now",
                tool: ToolActivity(id: id, name: name, input: nil, output: nil, status: status)
            )
        }
        let user = ChatMessage(id: "u", role: .user, content: "Hi", timestamp: "now")
        let earlier = tool("t0", "terminal", .running)

        XCTAssertEqual(
            ChatView.runningToolName(in: [user, tool("t1", "web_search", .complete), tool("t2", "conduit_calendar", .running)]),
            "conduit_calendar"
        )
        XCTAssertNil(ChatView.runningToolName(in: [user, tool("t1", "web_search", .complete)]))
        // A stuck row from an earlier turn isn't this turn's step.
        XCTAssertNil(ChatView.runningToolName(in: [earlier, user]))
    }

    /// The working line's lookup is kept until the transcript changes or
    /// the turn starts or ends (audit 1722).
    @MainActor
    func testWorkingLineLookupFollowsTheTranscriptAndTheTurn() {
        let defaults = makeScratchDefaults("ChatTurnScanCacheTests")
        let state = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        func tool(_ id: String, _ status: ToolActivity.Status) -> ChatMessage {
            ChatMessage(id: id, role: .tool, content: "", timestamp: "2026-11-23T03:00:00Z",
                        tool: ToolActivity(id: id, name: "terminal", input: nil, output: nil, status: status))
        }
        let user = ChatMessage(id: "u", role: .user, content: "Hi", timestamp: "2026-11-23T03:00:00Z")
        let cache = ChatTurnScanCache()
        state.messages = [user, tool("t1", .running)]
        XCTAssertNil(cache.scan(state).tool, "no turn running: nothing looked up")
        XCTAssertNil(cache.scan(state).startedAt)
        state.setRunning(true)
        XCTAssertEqual(cache.scan(state).tool?.id, "t1", "the turn started: looked up")
        XCTAssertEqual(cache.scan(state).startedAt, MessageTimestampFormatter.date(from: "2026-11-23T03:00:00Z"))
        XCTAssertEqual(cache.lookups, 1, "the second read took what the first found")
        // AppState publishing something else looks nothing up again.
        state.objectWillChange.send()
        _ = cache.scan(state)
        XCTAssertEqual(cache.lookups, 1)
        state.messages = [user, tool("t1", .complete)]
        XCTAssertNil(cache.scan(state).tool, "the transcript changed: looked up again")
        state.messages.append(tool("t2", .running))
        XCTAssertEqual(cache.scan(state).tool?.id, "t2")
        let next = ChatMessage(id: "u2", role: .user, content: "Again", timestamp: "2026-11-23T03:05:00Z")
        state.messages.append(next)
        XCTAssertEqual(cache.scan(state).startedAt, MessageTimestampFormatter.date(from: "2026-11-23T03:05:00Z"),
                       "the start follows the turn's own message")
        let lookedUp = cache.lookups
        state.setRunning(false)
        XCTAssertNil(cache.scan(state).tool, "the turn ended")
        XCTAssertNil(cache.scan(state).startedAt)
        XCTAssertEqual(cache.lookups, lookedUp, "with no turn running the transcript isn't looked through")
    }

    func testStepSubjectFallsBackToOutputWhenInputIsEmpty() {
        let tool = ToolActivity(id: "t", name: "terminal", input: "", output: "done\nmore", status: .complete)
        XCTAssertEqual(
            ChatStepSubject.line(from: tool.input) ?? ChatStepSubject.line(from: tool.output),
            "done more"
        )
    }

    @MainActor
    func testSteerDoesNotStartANewTurn() {
        let user = ChatMessage(id: "u", role: .user, content: "Hi", timestamp: "2026-10-16T09:00:00Z")
        let running = ChatMessage(
            id: "t1", role: .tool, content: "", timestamp: "now",
            tool: ToolActivity(id: "t1", name: "web_search", input: nil, output: nil, status: .running)
        )
        let steer = ChatMessage(
            id: "s", role: .user, content: "Also lunch", timestamp: "2026-10-16T09:00:30Z",
            displayKind: ChatMessage.steerDisplayKind
        )
        XCTAssertEqual(ChatView.runningToolName(in: [user, running, steer]), "web_search")
        XCTAssertEqual(
            ChatView.turnStart(in: [user, running, steer]),
            MessageTimestampFormatter.date(from: "2026-10-16T09:00:00Z")
        )
    }

    func testRunsOfStepsArePlacedTogether() {
        func step(_ id: String, _ status: ToolActivity.Status = .complete) -> ChatMessage {
            ChatMessage(
                id: id, role: .tool, content: "", timestamp: "now",
                tool: ToolActivity(id: id, name: "web_search", input: nil, output: nil, status: status)
            )
        }
        let user = ChatMessage(id: "u", role: .user, content: "Hi", timestamp: "now")
        let thinking = ChatMessage(id: "r", role: .reasoning, content: "Look it up", timestamp: "now")
        let answer = ChatMessage(id: "a", role: .assistant, content: "Done", timestamp: "now")
        let clarify = ChatMessage(
            id: "c", role: .tool, content: "", timestamp: "now",
            tool: ToolActivity(id: "c", name: "clarify", input: nil, output: nil, status: .complete)
        )

        var cache = ChatMessageScrollTargetCache()
        cache.update(for: [user, thinking, step("t1"), clarify, step("t2"), answer])
        let placed = cache.targets.map { $0.step?.index }
        XCTAssertEqual(placed, [nil, 0, 1, nil, 0, nil])
        XCTAssertEqual(cache.targets[1].step?.group.members.map(\.messageID), ["r", "t1"])
        XCTAssertEqual(cache.targets[1].step?.group.isTrailing, false)

        // A live turn: the run is at the end and grows as steps arrive.
        cache.update(for: [user, thinking, step("t1", .running)])
        XCTAssertEqual(cache.targets[1].step?.group.isTrailing, true)
        XCTAssertEqual(cache.targets[2].step?.group.members.last?.running, true)
        cache.update(for: [user, thinking, step("t1"), step("t2", .running)])
        XCTAssertEqual(cache.targets[1].step?.group.members.count, 3)
        XCTAssertEqual(cache.targets[1].step?.group.members[1].running, false)
        cache.update(for: [user, thinking, step("t1"), step("t2"), answer])
        XCTAssertEqual(cache.targets[1].step?.group.isTrailing, false)
        XCTAssertNil(cache.targets[4].step)
    }

    /// A reply knows the run right above it when that run has thinking,
    /// so its ⋯ can offer Show thinking while Settings hides it.
    func testAReplyKnowsTheThinkingAboveIt() {
        let user = ChatMessage(id: "u", role: .user, content: "Hi", timestamp: "now")
        let thinking = ChatMessage(id: "r", role: .reasoning, content: "Look it up", timestamp: "now")
        let search = ChatMessage(
            id: "t", role: .tool, content: "", timestamp: "now",
            tool: ToolActivity(id: "t", name: "web_search", input: nil, output: nil, status: .complete)
        )
        let answer = ChatMessage(id: "a", role: .assistant, content: "Done", timestamp: "now")
        let later = ChatMessage(id: "u2", role: .user, content: "Thanks", timestamp: "now")

        var cache = ChatMessageScrollTargetCache()
        cache.update(for: [user, thinking, search, answer, later])
        XCTAssertEqual(cache.targets[3].stepsAbove?.members.map(\.messageID), ["r", "t"])
        XCTAssertEqual(cache.targets.map { $0.stepsAbove != nil }, [false, false, false, true, false])

        // Tools alone: nothing to show.
        cache.update(for: [user, search, answer])
        XCTAssertNil(cache.targets[2].stepsAbove)

        // A live turn's reply landing after its run picks the run up.
        cache.update(for: [user, thinking])
        cache.update(for: [user, thinking, answer])
        XCTAssertEqual(cache.targets[2].stepsAbove?.id, "r")
    }

    func testStepTimesReadAsShortDurations() {
        XCTAssertNil(ChatStepTiming.text(nil))
        XCTAssertNil(ChatStepTiming.text(0.4))
        XCTAssertEqual(ChatStepTiming.text(12.2)?.contains("12"), true)
        XCTAssertNil(ChatStepTiming.spokenText(0.4))
        XCTAssertNotEqual(ChatStepTiming.spokenText(12), ChatStepTiming.text(12))
        XCTAssertEqual(
            ChatStepTiming.elapsed(from: "2026-10-16T09:00:00Z", to: "2026-10-16T09:00:05Z"),
            5
        )
        XCTAssertNil(ChatStepTiming.elapsed(from: "2026-10-16T09:00:05Z", to: "2026-10-16T09:00:00Z"))
        XCTAssertNil(ChatStepTiming.elapsed(from: "now", to: Date()))

        func member(_ id: String, _ timestamp: String, _ duration: TimeInterval?) -> ChatStepGroupMember {
            var message = ChatMessage(
                id: id, role: .tool, content: "", timestamp: timestamp,
                tool: ToolActivity(id: id, name: "terminal", input: nil, output: nil, status: .complete)
            )
            message.tool?.duration = duration
            return ChatStepGroupMember(message)
        }
        // From the first start to the last end.
        XCTAssertEqual(
            ChatStepTiming.span(of: [
                member("a", "2026-10-16T09:00:00Z", 2),
                member("b", "2026-10-16T09:00:03Z", 9),
            ]),
            12
        )
        XCTAssertNil(ChatStepTiming.span(of: [member("a", "now", 2)]))
    }

    func testHistoryTimesAToolCallFromItsRows() {
        func call(_ id: Double, _ callID: String, at timestamp: Double) -> AnyCodable {
            .object([
                "id": .number(id),
                "role": .string("assistant"),
                "content": .string(""),
                "timestamp": .number(timestamp),
                "tool_calls": .array([
                    .object([
                        "id": .string(callID),
                        "function": .object([
                            "name": .string("terminal"),
                            "arguments": .string("{\"command\":\"ls\"}"),
                        ]),
                    ]),
                ]),
            ])
        }
        func result(_ id: Double, _ callID: String, at timestamp: Double, extra: [String: AnyCodable] = [:]) -> AnyCodable {
            var row: [String: AnyCodable] = [
                "id": .number(id),
                "role": .string("tool"),
                "tool_call_id": .string(callID),
                "tool_name": .string("terminal"),
                "content": .string("ok"),
                "timestamp": .number(timestamp),
            ]
            row.merge(extra) { _, new in new }
            return .object(row)
        }
        let messages = MessageNormalizer.normalizeMessages([
            call(1, "call-1", at: 1_760_000_000),
            result(2, "call-1", at: 1_760_000_007),
            call(3, "call-2", at: 1_760_000_010),
            // Hermes' own timing wins over the row times.
            result(4, "call-2", at: 1_760_000_010, extra: ["duration_ms": .number(2_500)]),
        ])
        let tools = messages.compactMap(\.tool)
        XCTAssertEqual(tools.map(\.duration), [7, 2.5])
    }

    // MARK: - Names from Hermes' tools catalog

    private var stepCatalog: ToolCatalog {
        ToolCatalog(toolsets: [
            CapabilityToolset(name: "web", description: "web_search, web_extract", enabled: true, label: "Web Search & Scraping", tools: ["web_search", "web_extract"]),
            CapabilityToolset(name: "spotify", description: "playback, search", enabled: true, label: "Spotify", tools: ["spotify_play", "spotify_search"]),
            CapabilityToolset(name: "searxng", description: "SearXNG metasearch", enabled: true, label: "🔌 Searxng", tools: ["searxng_search"]),
            // A composite that also lists it: the smaller toolset names it.
            CapabilityToolset(name: "everything", description: nil, enabled: true, label: "Everything", tools: ["searxng_search", "spotify_play", "terminal"]),
        ])
    }

    /// Newer Hermes renamed three tools: their rows keep Conduit's words and
    /// icons, not the tool's own name.
    func testARenamedToolKeepsConduitsOwnWords() {
        for (new, old, category) in [("todo_list", "todo", HermesToolCategory.planning),
                                     ("cronjob_manage", "cronjob", .schedule), ("process_manage", "process", .terminal)] {
            XCTAssertEqual(ChatStepLabel(toolName: new, catalog: stepCatalog).kind, .category(category), new)
            XCTAssertEqual(ChatStepLabel(toolName: new).doneTitle, ChatStepLabel(toolName: old).doneTitle)
            XCTAssertEqual(ChatStepStyle(toolName: new).symbol, ChatStepStyle(toolName: old).symbol)
        }
    }

    func testKnownKindsKeepConduitsOwnWords() {
        XCTAssertEqual(ChatStepLabel(toolName: "web_search", catalog: stepCatalog).kind, .category(.web))
        XCTAssertEqual(ChatStepLabel(toolName: "conduit_calendar", catalog: stepCatalog).kind, .category(.phone))
        // Control from Hermes drives the user's computer, never "Using your iPhone".
        XCTAssertEqual(ChatStepLabel(toolName: "conduit_user_computer", catalog: stepCatalog).kind,
                       .named(AppLocalization.string("your computer", table: .chat)))
        XCTAssertEqual(HermesToolCategory(toolName: "conduit_user_computer"), .tool)
        XCTAssertEqual(ChatStepStyle(toolName: "conduit_user_computer").symbol, "desktopcomputer")
    }

    /// Run on this computer: a step Hermes ran with `device: "user"` says
    /// it ran on the user's computer, and one Hermes' bridge refused says it
    /// didn't run there (desktop's mark reads the same words).
    func testStepsOnTheUsersComputerSayWhereTheyRan() {
        let onUser = #"{"command": "ls ~/Downloads", "device": "user"}"#
        XCTAssertNil(ChatStepPlace(input: #"{"command": "ls"}"#, output: nil))
        XCTAssertNil(ChatStepPlace(input: #"{"command": "ls", "device": "agent"}"#, output: nil))
        XCTAssertNil(ChatStepPlace(input: "ls ~/Downloads", output: nil))
        XCTAssertEqual(ChatStepPlace(input: onUser, output: nil), .userComputer)
        XCTAssertEqual(ChatStepPlace(input: onUser, output: #"{"output": "a.txt", "exit_code": 0}"#), .userComputer)
        // Ran and failed on the computer: still ran there.
        XCTAssertEqual(ChatStepPlace(input: onUser, output: #"{"success": false, "error": "No such file"}"#), .userComputer)
        for refusal in [
            #"{"success": false, "error": "The user declined to let you run commands on their computer."}"#,
            #"{"success": false, "error": "The user's computer did not allow this action (off)."}"#,
            #"{"success": false, "error": "The user's computer is not connected right now. Ask them to open the app."}"#,
            #"{"success": false, "error": "The user turned off \"Execution on this computer\" for you in the Hermes Desktop app."}"#,
            // computer_use's shape: the words inside its own error.
            #"{"error": "screenshot failed: The user's computer is not connected right now."}"#,
        ] {
            XCTAssertEqual(ChatStepPlace(input: onUser, output: refusal), .notRunOnUserComputer, refusal)
        }
        // A write too large to parse still says where it ran; the same
        // words inside the file's text don't.
        let big = String(repeating: "x", count: ChatStepSubject.parseLimit * 5)
        XCTAssertEqual(ChatStepPlace(input: #"{"path": "a.txt", "content": "\#(big)", "device": "user"}"#, output: nil), .userComputer)
        XCTAssertNil(ChatStepPlace(input: #"{"path": "a.json", "content": "{\"device\": \"user\"} \#(big)"}"#, output: nil))
        // A large batch with one call on the computer isn't marked whole,
        // as a small one isn't.
        XCTAssertNil(ChatStepPlace(input: #"{"calls": [{"name": "write_file", "arguments": {"content": "\#(big)", "device": "user"}}, {"name": "terminal", "arguments": {"command": "ls"}}]}"#, output: nil))
        // Small input that isn't valid JSON isn't read by its text.
        XCTAssertNil(ChatStepPlace(input: #"{"content": "say "hi"", "device": "user""#, output: nil))
        // A success that quotes the words isn't a refusal.
        XCTAssertEqual(ChatStepPlace(input: onUser, output: #"{"success": true, "error": "The user declined to let you "}"#), .userComputer)
        XCTAssertEqual(ChatStepPlace.userComputer.title, AppLocalization.string("On your computer", table: .chat))
        XCTAssertEqual(ChatStepPlace.notRunOnUserComputer.title, AppLocalization.string("Not run on your computer", table: .chat))
    }

    func testOtherToolsAreNamedByTheirToolset() {
        let spotify = ChatStepLabel(toolName: "spotify_play", catalog: stepCatalog)
        XCTAssertEqual(spotify.kind, .named("Spotify"))
        XCTAssertEqual(spotify.detail, "playback, search")
        let searxng = ChatStepLabel(toolName: "searxng_search", catalog: stepCatalog)
        XCTAssertEqual(searxng.kind, .named("Searxng"))
        XCTAssertEqual(searxng.detail, "SearXNG metasearch")
    }

    func testToolsMissingFromTheCatalogShowTheirOwnNameReadably() {
        XCTAssertEqual(ChatStepLabel(toolName: "crawl4ai_md").kind, .named("Crawl4ai md"))
        XCTAssertEqual(ChatStepLabel(toolName: "  ").kind, .category(.tool))
        XCTAssertEqual(ChatStepLabel(toolName: "").kind, .category(.tool))
    }

    func testMcpAndConnectorToolsNameTheirAppAndAction() {
        let notion = ChatStepLabel(toolName: "mcp__notion__create_page")
        XCTAssertEqual(notion.kind, .named("Notion"))
        XCTAssertEqual(notion.action, "create page")
        let github = ChatStepLabel(toolName: "connectors__github__GITHUB_LIST_ISSUES")
        XCTAssertEqual(github.kind, .named("GitHub"))
        XCTAssertEqual(github.action, "list issues")
        XCTAssertEqual(ChatStepStyle(toolName: "connectors__github__list_issues").symbol, "puzzlepiece.extension")
        XCTAssertEqual(notion.subjectLine, "create page")
        // What the call was about follows its action.
        let image = ChatStepLabel(
            toolName: "mcp__image__generate_image",
            input: #"{"preset": "generate-balanced", "prompt": "A red fox in the snow"}"#
        )
        XCTAssertEqual(image.kind, .named("Image"))
        XCTAssertEqual(image.subjectLine, "generate image · A red fox in the snow")
        XCTAssertEqual(ChatStepLabel(toolName: "mcp__notion__search", input: #"{"query": "search"}"#).subjectLine, "search")
        // An input too large to parse keeps the bare action, never a raw fragment.
        let edit = ChatStepLabel(
            toolName: "mcp__image__generate_image",
            input: #"{"prompt": "make it red", "image": ""# + String(repeating: "A", count: 5000) + #""}"#
        )
        XCTAssertEqual(edit.subjectLine, "generate image")
        // An older single-underscore MCP name keeps the connector words.
        XCTAssertEqual(ChatStepLabel(toolName: "mcp_notion_create_page").kind, .category(.connector))
    }

    func testToolSearchStepsHaveTheirOwnWords() {
        XCTAssertEqual(ChatStepLabel(toolName: "tool_search").kind, .toolSearch)
        XCTAssertEqual(ChatStepLabel(toolName: "tool_describe").kind, .toolDescribe)
        XCTAssertEqual(ChatStepStyle(toolName: "tool_search").symbol, "magnifyingglass")
    }

    func testAWrapperNamesWhatItRan() {
        let one = ChatStepLabel(
            toolName: "tool_call",
            input: #"{"calls": [{"name": "connectors__github__list_issues", "arguments": {}}, {"name": "connectors__github__get_issue"}]}"#
        )
        XCTAssertEqual(one.kind, .named("GitHub"))
        XCTAssertEqual(one.action, "list issues, get issue")
        XCTAssertEqual(ChatStepStyle(toolName: "tool_call").symbol, ChatStepStyle(toolName: "connectors__github__get_issue").symbol)
        let two = ChatStepLabel(
            toolName: "tool_call",
            input: #"{"calls": [{"name": "connectors__github__list_issues"}, {"name": "spotify_play"}]}"#,
            catalog: stepCatalog
        )
        guard case .named(let names) = two.kind else { return XCTFail("\(two.kind)") }
        XCTAssertTrue(names.contains("GitHub") && names.contains("Spotify"), names)
        XCTAssertEqual(two.action, "list issues")
        XCTAssertEqual(ChatStepLabel(toolName: "tool_call", input: "not json").kind, .category(.tool))
    }

    func testTheCatalogDropsAnOlderHermesEmojiAndRoundTrips() throws {
        XCTAssertEqual(CapabilityToolsetOrdering.strippedLabel("🔍 Web Search & Scraping"), "Web Search & Scraping")
        XCTAssertEqual(CapabilityToolsetOrdering.strippedLabel("X (Twitter) Search"), "X (Twitter) Search")
        XCTAssertEqual(CapabilityToolsetOrdering.strippedLabel("元宝 群聊"), "元宝 群聊")
        XCTAssertNil(CapabilityToolsetOrdering.strippedLabel("🔌"))
        XCTAssertNil(CapabilityToolsetOrdering.strippedLabel("  "))

        let defaults = try XCTUnwrap(UserDefaults(suiteName: "ToolCatalogTests-\(UUID().uuidString)"))
        stepCatalog.save(key: "d.default", defaults: defaults)
        XCTAssertEqual(ToolCatalog.saved(key: "d.default", defaults: defaults), stepCatalog)
        XCTAssertTrue(ToolCatalog.saved(key: "d.other", defaults: defaults).isEmpty)
    }
}

extension ChatTypographyTests {
    /// Offline from launch the saved chats draw as Settings last said, not
    /// as Hermes' defaults: thinking set to Off stays off.
    @MainActor
    func testTheLastDisplayPreferencesHoldBeforeTheConfigIsRead() throws {
        let defaults = makeScratchDefaults("DisplayPreferencesCacheTests")
        var off = ProfileDisplayPreferences()
        off.showReasoning = false
        off.thinkingOnRequest = false
        off.showToolProgress = false
        defaults.set(["unscoped.default": try JSONEncoder().encode(off)], forKey: "profileDisplayPreferencesByDashboard")
        let state = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        XCTAssertEqual(state.displayPreferences.reasoningMode, .off)
        XCTAssertFalse(state.displayPreferences.showToolProgress)
    }

    /// Unread, Settings > Chat's display rows show the kept settings the
    /// chats follow, not Hermes' defaults.
    @MainActor
    func testChatSettingsShowTheKeptDisplaySettingsUnread() async throws {
        let defaults = makeScratchDefaults("DisplayPreferencesSettingsTests")
        let kept = ProfileDisplayPreferences(
            showReasoning: false, thinkingOnRequest: false, showToolProgress: false,
            expandToolsByDefault: true, showReviews: false
        )
        defaults.set(["unscoped.default": try JSONEncoder().encode(kept)], forKey: "profileDisplayPreferencesByDashboard")
        let state = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        XCTAssertEqual(state.displayPreferences, kept)
        let settings = await state.loadProfileSettings(keys: [
            ReasoningDisplayMode.settingKey, "display.tool_progress", ToolCardsOpenMode.settingKey,
            "display.memory_notifications", "display.skin",
        ])
        XCTAssertEqual(settings[ReasoningDisplayMode.settingKey], .text("off"))
        XCTAssertEqual(settings["display.tool_progress"], .text("off"))
        XCTAssertEqual(settings[ToolCardsOpenMode.settingKey], .text("always"))
        XCTAssertEqual(settings["display.memory_notifications"], .text("off"))
        XCTAssertNil(settings["display.skin"])
    }

    /// Unread, Open tool cards shows the kept When I open them and While
    /// running, not Always or Hermes' default.
    @MainActor
    func testChatSettingsShowTheKeptOpenToolCardsChoiceUnread() async throws {
        for (openRunning, shown) in [(false, "never"), (true, "running")] {
            let defaults = makeScratchDefaults("OpenToolCardsKeptTests-\(shown)")
            let kept = ProfileDisplayPreferences(expandToolsByDefault: false, openRunningSteps: openRunning)
            defaults.set(["unscoped.default": try JSONEncoder().encode(kept)], forKey: "profileDisplayPreferencesByDashboard")
            let state = AppState(
                defaults: defaults,
                loadSavedConnection: false,
                sessionPresentationCache: SessionPresentationCache(defaults: defaults)
            )
            let settings = await state.loadProfileSettings(keys: [ToolCardsOpenMode.settingKey])
            XCTAssertEqual(settings[ToolCardsOpenMode.settingKey], .text(shown))
        }
    }

    /// Open tool cards (desktop#1114): Always is Hermes' expand_tools,
    /// Conduit's key tells While running from When I open them, and unset
    /// reads as While running, as before the choice.
    func testOpenToolCardsReadsAndWritesItsTwoKeys() {
        XCTAssertEqual(ToolCardsOpenMode(display: [:]), .running)
        XCTAssertEqual(ToolCardsOpenMode(display: ["expand_tools": true, "conduit_open_running_steps": false]), .always)
        XCTAssertEqual(ToolCardsOpenMode(display: ["expand_tools": false, "conduit_open_running_steps": false]), .never)

        for mode in ToolCardsOpenMode.allCases {
            var written: [String: Any] = [:]
            mode.write(into: &written)
            XCTAssertEqual(ToolCardsOpenMode(display: written), mode)
        }

        var display: [String: Any] = ["conduit_open_running_steps": false]
        ToolCardsOpenMode.always.write(into: &display)
        XCTAssertEqual(display["expand_tools"] as? Bool, true)
        XCTAssertEqual(display["conduit_open_running_steps"] as? Bool, false)
        var fromRunning: [String: Any] = ["conduit_open_running_steps": true]
        ToolCardsOpenMode.always.write(into: &fromRunning)
        XCTAssertEqual(fromRunning["conduit_open_running_steps"] as? Bool, true, "Always keeps a true key too")
        ToolCardsOpenMode.running.write(into: &display)
        XCTAssertEqual(display["expand_tools"] as? Bool, false)
        XCTAssertEqual(display["conduit_open_running_steps"] as? Bool, true)

        let never = ProfileDisplayPreferences(display: ["conduit_open_running_steps": false])
        XCTAssertFalse(never.opensStepRun(live: true))
        XCTAssertFalse(never.opensStepRun(live: false))
        let running = ProfileDisplayPreferences(display: [:])
        XCTAssertTrue(running.opensStepRun(live: true))
        XCTAssertFalse(running.opensStepRun(live: false))
        XCTAssertTrue(ProfileDisplayPreferences(display: ["expand_tools": true]).opensStepRun(live: false))
    }

    /// Preferences an older Conduit kept, without the new field, still read.
    func testKeptDisplayPreferencesWithoutOpenRunningStepsStillDecode() throws {
        let older = #"{"showReasoning":false,"thinkingOnRequest":false,"showToolProgress":true,"expandToolsByDefault":false,"showReviews":true}"#
        let kept = try JSONDecoder().decode(ProfileDisplayPreferences.self, from: Data(older.utf8))
        XCTAssertEqual(kept.reasoningMode, .off)
        XCTAssertTrue(kept.openRunningSteps)
        let round = try JSONDecoder().decode(ProfileDisplayPreferences.self, from: JSONEncoder().encode(ProfileDisplayPreferences(display: ["conduit_open_running_steps": false])))
        XCTAssertFalse(round.openRunningSteps)
    }

    /// Open thinking (issue 4257): Conduit's own key, unset or unknown read
    /// as When I open them; While running opens a thought while its turn
    /// goes on, and a run with a thought Settings shows opens with it while
    /// its tool cards keep Open tool cards.
    func testOpenThinkingReadsItsKeyAndOpensThoughtsApartFromToolCards() throws {
        XCTAssertEqual(ThinkingOpenMode.configKey, "display.conduit_open_thinking")
        XCTAssertEqual(ProfileDisplayPreferences(display: [:]).openThinking, .never)
        XCTAssertEqual(ProfileDisplayPreferences(display: ["conduit_open_thinking": "sometimes"]).openThinking, .never)
        XCTAssertEqual(ProfileDisplayPreferences(display: ["conduit_open_thinking": " Running "]).openThinking, .running)

        let never = ProfileDisplayPreferences(display: ["conduit_open_running_steps": false])
        XCTAssertFalse(never.opensThought(live: true))
        XCTAssertFalse(never.opensStepRun(live: true, showsThoughts: true))

        let running = ProfileDisplayPreferences(display: ["conduit_open_running_steps": false, "conduit_open_thinking": "running"])
        XCTAssertTrue(running.opensThought(live: true))
        XCTAssertFalse(running.opensThought(live: false))
        XCTAssertTrue(running.opensStepRun(live: true, showsThoughts: true), "the live run opens for its thought")
        XCTAssertFalse(running.opensStepRun(live: true, showsThoughts: false), "a run of tool calls alone stays folded")
        XCTAssertFalse(running.opensStepRun(live: false, showsThoughts: true))
        XCTAssertFalse(running.expandToolsByDefault, "its tool cards stay folded")

        let always = ProfileDisplayPreferences(display: ["conduit_open_thinking": "always"])
        XCTAssertTrue(always.opensThought(live: false))
        XCTAssertTrue(always.opensStepRun(live: false, showsThoughts: true))
        XCTAssertFalse(always.opensStepRun(live: false, showsThoughts: false))

        let round = try JSONDecoder().decode(ProfileDisplayPreferences.self, from: JSONEncoder().encode(running))
        XCTAssertEqual(round.openThinking, .running)
        let older = #"{"showReasoning":true,"thinkingOnRequest":true,"showToolProgress":true,"expandToolsByDefault":false,"showReviews":true,"openRunningSteps":true}"#
        XCTAssertEqual(try JSONDecoder().decode(ProfileDisplayPreferences.self, from: Data(older.utf8)).openThinking, .never)
    }

    /// Unread, Open thinking shows the kept choice.
    @MainActor
    func testChatSettingsShowTheKeptOpenThinkingChoiceUnread() async throws {
        let defaults = makeScratchDefaults("OpenThinkingKeptTests")
        let kept = ProfileDisplayPreferences(openThinking: .always)
        defaults.set(["unscoped.default": try JSONEncoder().encode(kept)], forKey: "profileDisplayPreferencesByDashboard")
        let state = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        let settings = await state.loadProfileSettings(keys: [ThinkingOpenMode.configKey])
        XCTAssertEqual(settings[ThinkingOpenMode.configKey], .text("always"))
    }

    func testKeptPaneKeepsTheRunningTurnsSettledThoughtsLive() {
        let rows = [
            ChatMessage(id: "u1", role: .user, content: "First", timestamp: "t"),
            ChatMessage(id: "r1", role: .reasoning, content: "Old thought", timestamp: "t"),
            ChatMessage(id: "u2", role: .user, content: "Second", timestamp: "t"),
            ChatMessage(id: "r2", role: .reasoning, content: "Look it up", timestamp: "t"),
            ChatMessage(id: "s", role: .user, content: "Skip the config.", timestamp: "t", displayKind: ChatMessage.steerDisplayKind),
            ChatMessage(id: "r3", role: .reasoning, content: "Skipping it", timestamp: "t"),
        ]
        // A steer doesn't start a turn: both of the running turn's thoughts stay live.
        XCTAssertEqual(BesideChatTurn.runningThoughts(in: rows, isRunning: true), ["r2", "r3"])
        // Once the turn is done, none is.
        XCTAssertEqual(BesideChatTurn.runningThoughts(in: rows, isRunning: false), [])
        // Its prompt past the rows drawn: every thought shown is the turn's.
        XCTAssertEqual(BesideChatTurn.runningThoughts(in: Array(rows.suffix(3)), isRunning: true), ["r2", "r3"])
    }

    @MainActor
    func testProgressNotesJoinTheirTurnsWorkedRun() throws {
        let user = ChatMessage(id: "u", role: .user, content: "Check", timestamp: "2026-10-16T09:00:00Z")
        var note = ChatMessage(id: "n1", role: .assistant, content: "Checking", timestamp: "2026-10-16T09:00:02Z")
        note.historyCommentary = .init(sourceRowId: 5)
        let call = ChatMessage(
            id: "t1", role: .tool, content: "", timestamp: "2026-10-16T09:00:03Z",
            tool: ToolActivity(id: "call_abcdef123456", name: "terminal", input: nil, output: nil, status: .complete)
        )
        var liveNote = ChatMessage(id: "n2", role: .assistant, content: "Still checking", timestamp: "2026-10-16T09:00:04Z")
        liveNote.aside = .live
        var answer = ChatMessage(id: "a", role: .assistant, content: "Done.", timestamp: "2026-10-16T09:01:12Z")
        answer.turnDuration = 72

        var cache = ChatMessageScrollTargetCache()
        cache.update(for: [user, note, call, liveNote, answer], foldsNotes: true)
        XCTAssertEqual(cache.targets.map { $0.step?.index }, [nil, 0, 1, 2, nil])
        let group = try XCTUnwrap(cache.targets[1].step?.group)
        XCTAssertEqual(group.members.map(\.messageID), ["n1", "t1", "n2"])
        XCTAssertEqual(group.members.map(\.kind), [.note, .tool, .note])
        XCTAssertEqual(group.visibleMembers(showReasoning: false, showTools: false).map(\.messageID), ["n1", "n2"])
        XCTAssertEqual(group.worked?.startAt, "2026-10-16T09:00:00Z")
        XCTAssertEqual(group.worked?.endAt, "2026-10-16T09:01:12Z")
        XCTAssertEqual(group.worked?.duration, 72)
        XCTAssertEqual(ChatStepTiming.workedSpan(of: group, isLive: false), 72)
        XCTAssertFalse(cache.targets[1].step!.drawsRow(
            messageID: "n2", preferences: ProfileDisplayPreferences(), isBusy: false, disclosure: ChatRowDisclosure()
        ))
    }

    @MainActor
    func testLiveWorkedTimeCountsFromTheTurnsStart() throws {
        var note = ChatMessage(id: "n", role: .assistant, content: "Checking", timestamp: "2026-10-16T09:00:02Z")
        note.aside = .live
        var turn = ChatStepGroup.Worked()
        turn.startAt = "2026-10-16T09:00:00Z"
        let now = try XCTUnwrap(MessageTimestampFormatter.date(from: "2026-10-16T09:00:10Z"))
        let live = ChatStepGroup(members: [ChatStepGroupMember(note)], isTrailing: true, worked: turn)
        XCTAssertEqual(ChatStepTiming.workedSpan(of: live, isLive: true, now: now), 10)
        turn.endAt = "2026-10-16T09:00:12Z"
        let settled = ChatStepGroup(members: [ChatStepGroupMember(note)], isTrailing: false, worked: turn)
        XCTAssertEqual(ChatStepTiming.workedSpan(of: settled, isLive: false, now: now), 12)
    }

    /// Fold progress notes is Conduit's own key, off until switched on, and
    /// kept on the phone; what an older Conduit kept reads as off.
    func testFoldProgressNotesReadsItsKeyAndIsOffByDefault() throws {
        XCTAssertEqual(ProfileDisplayPreferences.foldNotesConfigKey, "display.conduit_fold_progress_notes")
        XCTAssertFalse(ProfileDisplayPreferences(display: [:]).foldsProgressNotes)
        var preferences = ProfileDisplayPreferences(display: ["conduit_fold_progress_notes": true])
        XCTAssertTrue(preferences.foldsProgressNotes)
        let round = try JSONDecoder().decode(ProfileDisplayPreferences.self, from: JSONEncoder().encode(preferences))
        XCTAssertTrue(round.foldsProgressNotes)
        let older = #"{"showReasoning":true}"#
        XCTAssertFalse(try JSONDecoder().decode(ProfileDisplayPreferences.self, from: Data(older.utf8)).foldsProgressNotes)
        preferences.applySaved(ProfileDisplayPreferences.foldNotesConfigKey, value: .bool(false))
        XCTAssertFalse(preferences.foldsProgressNotes)
        let row = try XCTUnwrap(ChatSettingsDetail.fields.first { $0.key == ProfileDisplayPreferences.foldNotesConfigKey })
        guard case .toggle(let defaultValue) = row.control else { return XCTFail("Fold progress notes is a toggle") }
        XCTAssertFalse(defaultValue)
    }

    /// Proactive boards is Conduit's own key, off until switched on,
    /// and kept on the phone; what an older Conduit kept reads as off.
    func testProactiveBoardsReadsItsKeyAndIsOffByDefault() throws {
        XCTAssertEqual(ProfileDisplayPreferences.proactiveBoardsConfigKey, "display.conduit_proactive_boards")
        XCTAssertFalse(ProfileDisplayPreferences(display: [:]).proactiveBoards)
        var preferences = ProfileDisplayPreferences(display: ["conduit_proactive_boards": true])
        XCTAssertTrue(preferences.proactiveBoards)
        let round = try JSONDecoder().decode(ProfileDisplayPreferences.self, from: JSONEncoder().encode(preferences))
        XCTAssertTrue(round.proactiveBoards)
        let older = #"{"showReasoning":true}"#
        XCTAssertFalse(try JSONDecoder().decode(ProfileDisplayPreferences.self, from: Data(older.utf8)).proactiveBoards)
        preferences.applySaved(ProfileDisplayPreferences.proactiveBoardsConfigKey, value: .bool(false))
        XCTAssertFalse(preferences.proactiveBoards)
        let row = try XCTUnwrap(ChatSettingsDetail.fields.first { $0.key == ProfileDisplayPreferences.proactiveBoardsConfigKey })
        guard case .toggle(let defaultValue) = row.control else { return XCTFail("Proactive boards is a toggle") }
        XCTAssertFalse(defaultValue)
    }

    /// While running's scope is Conduit's own key: unset or unknown is Whole
    /// turn (as before), and step is One step at a time.
    func testRunningScopeReadsItsKeyAndIsWholeTurnByDefault() throws {
        XCTAssertEqual(RunningScope.configKey, "display.conduit_running_scope")
        XCTAssertEqual(ProfileDisplayPreferences(display: [:]).runningScope, .turn)
        XCTAssertEqual(ProfileDisplayPreferences(display: ["conduit_running_scope": "step"]).runningScope, .step)
        XCTAssertEqual(ProfileDisplayPreferences(display: ["conduit_running_scope": " Step "]).runningScope, .step)
        XCTAssertEqual(ProfileDisplayPreferences(display: ["conduit_running_scope": "phase"]).runningScope, .turn)
        var preferences = ProfileDisplayPreferences(display: ["conduit_running_scope": "step"])
        let round = try JSONDecoder().decode(ProfileDisplayPreferences.self, from: JSONEncoder().encode(preferences))
        XCTAssertEqual(round.runningScope, .step)
        let older = #"{"showReasoning":true}"#
        XCTAssertEqual(try JSONDecoder().decode(ProfileDisplayPreferences.self, from: Data(older.utf8)).runningScope, .turn)
        preferences.applySaved(RunningScope.configKey, value: .text("turn"))
        XCTAssertEqual(preferences.runningScope, .turn)
        preferences.applySaved(RunningScope.configKey, value: .text("step"))
        XCTAssertEqual(preferences.runningScope, .step)
        let row = try XCTUnwrap(ChatSettingsDetail.fields.first { $0.key == RunningScope.configKey })
        guard case .labeledOptions(let options, let defaultValue) = row.control else { return XCTFail("While running is a choice") }
        XCTAssertEqual(options.map(\.value), ["step", "turn"])
        XCTAssertEqual(defaultValue, "turn")
    }

    /// While running's One step at a time opens only the step Hermes is on;
    /// Whole turn is as before, and the run itself stays open for the turn.
    func testOpenCardsFollowWhileRunningAndItsScope() {
        let whole = ProfileDisplayPreferences(openRunningSteps: true, openThinking: .running, runningScope: .turn)
        XCTAssertTrue(whole.opensThoughtCard(live: true, active: false))
        XCTAssertFalse(whole.opensToolCard(live: true, active: true), "Whole turn keeps tool details folded")
        XCTAssertTrue(whole.opensStepRun(live: true, showsThoughts: true))

        let step = ProfileDisplayPreferences(openRunningSteps: true, openThinking: .running, runningScope: .step)
        XCTAssertTrue(step.opensThoughtCard(live: true, active: true))
        XCTAssertFalse(step.opensThoughtCard(live: true, active: false))
        XCTAssertTrue(step.opensToolCard(live: true, active: true))
        XCTAssertFalse(step.opensToolCard(live: true, active: false))
        XCTAssertFalse(step.opensToolCard(live: false, active: true), "once the turn is done nothing opens")
        XCTAssertFalse(step.opensThoughtCard(live: false, active: true))
        XCTAssertTrue(step.opensStepRun(live: true), "the run itself still opens while it runs")

        XCTAssertTrue(ProfileDisplayPreferences(expandToolsByDefault: true, runningScope: .step).opensToolCard(live: false, active: false))
        XCTAssertFalse(ProfileDisplayPreferences(openRunningSteps: false, runningScope: .step).opensToolCard(live: true, active: true))
        XCTAssertFalse(ProfileDisplayPreferences(openThinking: .never, runningScope: .step).opensThoughtCard(live: true, active: true))
        XCTAssertTrue(ProfileDisplayPreferences(openThinking: .always, runningScope: .step).opensThoughtCard(live: false, active: false))
    }

    /// One step at a time: the active step is the newest visible step of a
    /// kind While running opens in the live run.
    @MainActor
    func testOneStepAtATimeKeepsOnlyTheNewestVisibleStepActive() {
        let user = ChatMessage(id: "u", role: .user, content: "Look it up", timestamp: "now")
        let r1 = ChatMessage(id: "r1", role: .reasoning, content: "Think one", timestamp: "now")
        let t1 = ChatMessage(id: "t1", role: .tool, content: "", timestamp: "now",
                             tool: ToolActivity(id: "t1", name: "read_file", input: "{}", output: "", status: .complete))
        let r2 = ChatMessage(id: "r2", role: .reasoning, content: "Think two", timestamp: "now")
        let t2 = ChatMessage(id: "t2", role: .tool, content: "", timestamp: "now",
                             tool: ToolActivity(id: "t2", name: "run", input: "{}", output: "", status: .running))
        func active(_ members: [ChatMessage], _ prefs: ProfileDisplayPreferences, trailing: Bool = true, busy: Bool = true, liveThinking: Bool = false) -> String? {
            let group = ChatStepGroup(members: members.map { ChatStepGroupMember($0) }, isTrailing: trailing)
            return ChatStepPlacement(group: group, index: 0).activeStepID(preferences: prefs, isBusy: busy, disclosure: ChatRowDisclosure(), liveThinking: liveThinking)
        }
        let both = ProfileDisplayPreferences(openRunningSteps: true, openThinking: .running, runningScope: .step)
        XCTAssertEqual(active([user, r1, t1, r2], both), "r2")
        XCTAssertEqual(active([user, r1, t1, r2, t2], both), "t2")
        XCTAssertEqual(active([user, r1, t1], both), "t1")
        let whole = ProfileDisplayPreferences(openRunningSteps: true, openThinking: .running, runningScope: .turn)
        XCTAssertNil(active([user, r1, t1, r2], whole), "Whole turn has no single active step")
        XCTAssertNil(active([user, r1, t1, r2], both, busy: false))
        XCTAssertNil(active([user, r1, t1, r2], both, trailing: false))
        // Only tools While running: the newest tool stays active through a thought after it.
        let toolsOnly = ProfileDisplayPreferences(openRunningSteps: true, openThinking: .never, runningScope: .step)
        XCTAssertEqual(active([user, r1, t1, r2], toolsOnly), "t1")
        // Hidden thinking doesn't move the active card.
        var hidden = both
        hidden.showReasoning = false
        XCTAssertEqual(active([user, t1, r2], hidden), "t1")
        // Always tool cards stay open everywhere: the thought is the active While running step.
        let alwaysTools = ProfileDisplayPreferences(expandToolsByDefault: true, openThinking: .running, runningScope: .step)
        XCTAssertEqual(active([user, r1, t1, r2], alwaysTools), "r2")
        // The live thought streaming at the end, when Open thinking is While running and Thinking shows it, is
        // the newest step: no settled card stays open beside it.
        XCTAssertNil(active([user, r1, t1], both, liveThinking: true))
        XCTAssertEqual(active([user, r1, t1], toolsOnly, liveThinking: true), "t1", "a streaming thought isn't a While-running kind")
        var hiddenLive = both
        hiddenLive.showReasoning = false
        XCTAssertEqual(active([user, t1], hiddenLive, liveThinking: true), "t1", "hidden thinking doesn't fold the card")
        // A queued prompt still waiting for its turn after the run doesn't end the live tail.
        let tail = ChatStepGroup(members: [ChatStepGroupMember(r2), ChatStepGroupMember(t1)], isTrailing: false, onlyQueuedPromptsFollow: true)
        XCTAssertEqual(ChatStepPlacement(group: tail, index: 1).activeStepID(preferences: both, isBusy: true, disclosure: ChatRowDisclosure()), "t1")
        let ended = ChatStepGroup(members: [ChatStepGroupMember(r2), ChatStepGroupMember(t1)], isTrailing: false)
        XCTAssertNil(ChatStepPlacement(group: ended, index: 1).activeStepID(preferences: both, isBusy: true, disclosure: ChatRowDisclosure()), "a reply or question after it ends the run")
    }

    /// A queued prompt waiting for a later turn after a run leaves the run the live tail, for the
    /// placer, without making the run the trailing group of the transcript.
    @MainActor
    func testAWaitingQueuedPromptAfterARunLeavesItTheLiveTail() throws {
        let user = ChatMessage(id: "u", role: .user, content: "Work", timestamp: "t")
        let thought = ChatMessage(id: "r", role: .reasoning, content: "Think", timestamp: "t")
        let call = ChatMessage(id: "t", role: .tool, content: "", timestamp: "t",
                               tool: ToolActivity(id: "t", name: "terminal", input: "{}", output: "", status: .complete))
        var queued = ChatMessage(id: "q", role: .user, content: "Then this", timestamp: "t")
        queued.isQueuedPrompt = true
        var cache = ChatMessageScrollTargetCache()
        cache.update(for: [user, thought, call, queued], foldsNotes: false)
        let group = try XCTUnwrap(cache.targets[1].step?.group)
        XCTAssertFalse(group.isTrailing)
        XCTAssertTrue(group.onlyQueuedPromptsFollow)
        var answered = ChatMessageScrollTargetCache()
        answered.update(for: [user, thought, call, ChatMessage(id: "a", role: .assistant, content: "Done.", timestamp: "t")], foldsNotes: false)
        let ended = try XCTUnwrap(answered.targets[1].step?.group)
        XCTAssertFalse(ended.isTrailing)
        XCTAssertFalse(ended.onlyQueuedPromptsFollow)
    }

    /// The kept chat pane follows the same scope: only the newest thought of
    /// the live run stays open, or the tool card that is its active step.
    func testKeptPaneFollowsWhileRunningScope() {
        let rows = [
            ChatMessage(id: "u1", role: .user, content: "First", timestamp: "t"),
            ChatMessage(id: "r1", role: .reasoning, content: "Old thought", timestamp: "t"),
            ChatMessage(id: "u2", role: .user, content: "Second", timestamp: "t"),
            ChatMessage(id: "r2", role: .reasoning, content: "Look it up", timestamp: "t"),
            ChatMessage(id: "t1", role: .tool, content: "", timestamp: "t",
                        tool: ToolActivity(id: "t1", name: "read_file", input: "{}", output: "", status: .running)),
            ChatMessage(id: "r3", role: .reasoning, content: "Skipping it", timestamp: "t"),
        ]
        let whole = ProfileDisplayPreferences(openRunningSteps: true, openThinking: .running, runningScope: .turn)
        XCTAssertEqual(BesideChatTurn.activeSteps(in: rows, isRunning: true, preferences: whole, liveThinking: false),
                       .init(thoughts: ["r2", "r3"], toolID: nil))
        let step = ProfileDisplayPreferences(openRunningSteps: true, openThinking: .running, runningScope: .step)
        XCTAssertEqual(BesideChatTurn.activeSteps(in: rows, isRunning: true, preferences: step, liveThinking: false),
                       .init(thoughts: ["r3"], toolID: nil))
        let upToTool = Array(rows.dropLast())
        XCTAssertEqual(BesideChatTurn.activeSteps(in: upToTool, isRunning: true, preferences: step, liveThinking: false),
                       .init(thoughts: [], toolID: "t1"), "the newest tool is the active step")
        // A streaming thought is the newest step: no settled card stays open beside it.
        XCTAssertEqual(BesideChatTurn.activeSteps(in: rows, isRunning: true, preferences: step, liveThinking: true),
                       .init(thoughts: [], toolID: nil))
        // Hidden thinking isn't a step: the newest visible tool stays active.
        var hidden = step
        hidden.showReasoning = false
        XCTAssertEqual(BesideChatTurn.activeSteps(in: upToTool, isRunning: true, preferences: hidden, liveThinking: false),
                       .init(thoughts: [], toolID: "t1"))
        // Whole turn: tools never open here.
        XCTAssertEqual(BesideChatTurn.activeSteps(in: upToTool, isRunning: true, preferences: whole, liveThinking: false),
                       .init(thoughts: ["r2"], toolID: nil))
        XCTAssertEqual(BesideChatTurn.activeSteps(in: rows, isRunning: false, preferences: step, liveThinking: false),
                       .init(thoughts: [], toolID: nil))
        // An interim note after the run ends it: nothing older stays open.
        let noted = upToTool + [ChatMessage(id: "n1", role: .assistant, content: "Checking…", timestamp: "t")]
        XCTAssertEqual(BesideChatTurn.activeSteps(in: noted, isRunning: true, preferences: step, liveThinking: false),
                       .init(thoughts: [], toolID: nil))
        // A queued prompt still waiting for its turn after the run doesn't end it.
        var queued = ChatMessage(id: "q1", role: .user, content: "Next", timestamp: "t")
        queued.isQueuedPrompt = true
        XCTAssertEqual(BesideChatTurn.activeSteps(in: upToTool + [queued], isRunning: true, preferences: step, liveThinking: false),
                       .init(thoughts: [], toolID: "t1"))
        // One kind While running: its newest step stays active through the other kind's phases.
        let thoughtsOnly = ProfileDisplayPreferences(openRunningSteps: false, openThinking: .running, runningScope: .step)
        XCTAssertEqual(BesideChatTurn.activeSteps(in: upToTool, isRunning: true, preferences: thoughtsOnly, liveThinking: false),
                       .init(thoughts: ["r2"], toolID: nil))
        let toolsOnly = ProfileDisplayPreferences(openRunningSteps: true, openThinking: .never, runningScope: .step)
        XCTAssertEqual(BesideChatTurn.activeSteps(in: rows, isRunning: true, preferences: toolsOnly, liveThinking: false),
                       .init(thoughts: [], toolID: "t1"))
        // A streaming thought that isn't a While-running kind doesn't fold the active tool card.
        XCTAssertEqual(BesideChatTurn.activeSteps(in: upToTool, isRunning: true, preferences: toolsOnly, liveThinking: true),
                       .init(thoughts: [], toolID: "t1"))
    }
}
