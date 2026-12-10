import XCTest
@testable import Conduit

/// The rows the reader opens and closes (ChatRowDisclosure), Show thinking
/// and Settings > Chat's Thinking: per conversation, apart from the
/// scroller they tell first.
extension ChatScrollStateTests {
    private func conversation(_ sessionID: String) -> ChatScrollSessionIdentity {
        ChatScrollSessionIdentity(
            profile: "p",
            canonicalSessionID: sessionID,
            equivalentSessionIDs: [sessionID],
            isReconciling: false,
            settledRevision: 0
        )
    }

    /// Rows resumed without an id are numbered from 0 in every
    /// conversation, so an opened "0-reasoning" must not open another
    /// conversation's; another spelling of the same one keeps it.
    @MainActor
    func testOpenedRowsBelongToTheirConversation() {
        let disclosure = ChatRowDisclosure()
        var current = conversation("a")
        disclosure.currentConversation = { current }
        disclosure.willToggle("0-reasoning", to: true)
        XCTAssertTrue(disclosure.isExpanded("0-reasoning", default: false))

        current = ChatScrollSessionIdentity(
            profile: "p",
            canonicalSessionID: "a-server",
            equivalentSessionIDs: ["a", "a-server"],
            isReconciling: false,
            settledRevision: 1
        )
        XCTAssertTrue(disclosure.isExpanded("0-reasoning", default: false), "same conversation, new spelling")

        current = conversation("b")
        XCTAssertFalse(disclosure.isExpanded("0-reasoning", default: false), "another conversation")
        XCTAssertTrue(disclosure.isExpanded("0-tool-0", default: true), "defaults apply there")
    }

    /// Show thinking (a run's menu or its reply's ⋯) draws that run's
    /// hidden thoughts, open, for this conversation only; Hide folds them
    /// away again.
    @MainActor
    func testShowThinkingRevealsOneRunWhileSettingsHideIt() {
        let disclosure = ChatRowDisclosure()
        var current = conversation("a")
        disclosure.currentConversation = { current }
        var preferences = ProfileDisplayPreferences()
        preferences.showReasoning = false
        let thinking = ChatMessage(id: "r", role: .reasoning, content: "Look it up", timestamp: "now")
        let search = ChatMessage(
            id: "t", role: .tool, content: "", timestamp: "now",
            tool: ToolActivity(id: "t", name: "web_search", input: nil, output: nil, status: .complete)
        )
        let group = ChatStepGroup(members: [ChatStepGroupMember(thinking), ChatStepGroupMember(search)], isTrailing: false)
        let thought = ChatStepPlacement(group: group, index: 0)
        let tool = ChatStepPlacement(group: group, index: 1)
        func draws(_ placement: ChatStepPlacement, _ id: String) -> Bool {
            placement.drawsRow(messageID: id, preferences: preferences, isBusy: false, disclosure: disclosure)
        }
        XCTAssertFalse(draws(thought, "r"), "Settings hides the thought")
        XCTAssertTrue(draws(tool, "t"))

        disclosure.willShowThinking(in: group, true)
        XCTAssertTrue(disclosure.showsThinking(in: "r"))
        XCTAssertTrue(draws(thought, "r"))
        XCTAssertTrue(draws(tool, "t"), "the run opens, so its other rows draw too")
        XCTAssertTrue(disclosure.isExpanded("r", default: false), "the thought opens on its text")

        disclosure.willShowThinking(in: group, false)
        XCTAssertFalse(draws(thought, "r"))
        XCTAssertFalse(disclosure.isGroupExpanded("r", default: false), "the run folds back as it was")
        XCTAssertFalse(disclosure.isExpanded("r", default: false), "and so does the thought")

        // A run the reader had open stays open after Hide thinking.
        disclosure.willToggleGroup("r", to: true)
        disclosure.willShowThinking(in: group, true)
        disclosure.willShowThinking(in: group, false)
        XCTAssertTrue(disclosure.isGroupExpanded("r", default: false))
        XCTAssertFalse(disclosure.isExpanded("r", default: false))

        // Thinking set to Off: no run shows its thinking, asked for or not.
        disclosure.willShowThinking(in: group, true)
        preferences.thinkingOnRequest = false
        XCTAssertFalse(preferences.offersShowThinking)
        XCTAssertFalse(draws(thought, "r"))
        preferences.thinkingOnRequest = true

        current = conversation("b")
        XCTAssertFalse(disclosure.showsThinking(in: "r"), "another conversation starts hidden")
    }

    /// Open tool cards opens a run as drawsRow keeps its rows, live and
    /// settled, in each mode: the row body reads the same runIsOpen.
    @MainActor
    func testARunsBodyAndItsRowsAgreeOnOpenToolCards() {
        let disclosure = ChatRowDisclosure()
        let current = conversation("a")
        disclosure.currentConversation = { current }
        func step(_ id: String) -> ChatMessage {
            ChatMessage(id: id, role: .tool, content: "", timestamp: "now",
                        tool: ToolActivity(id: id, name: "web_search", input: nil, output: nil, status: .complete))
        }
        let group = ChatStepGroup(members: [ChatStepGroupMember(step("t1")), ChatStepGroupMember(step("t2"))], isTrailing: true)
        let second = ChatStepPlacement(group: group, index: 1)
        let modes: [(ToolCardsOpenMode, live: Bool, settled: Bool)] = [(.never, false, false), (.running, true, false), (.always, true, true)]
        for (mode, live, settled) in modes {
            var display: [String: Any] = [:]
            mode.write(into: &display)
            let preferences = ProfileDisplayPreferences(display: display)
            for (isBusy, open) in [(true, live), (false, settled)] {
                XCTAssertEqual(second.runIsOpen(preferences: preferences, isBusy: isBusy, disclosure: disclosure), open, "\(mode) busy \(isBusy)")
                XCTAssertEqual(second.drawsRow(messageID: "t2", preferences: preferences, isBusy: isBusy, disclosure: disclosure), open, "\(mode) busy \(isBusy)")
            }
        }
    }

    /// A running run the reader folded stays folded after they leave the
    /// chat and open it again (a new chat view), though history draws it
    /// under other row ids than the stream did: it is found by its first
    /// tool call's id. Another conversation keeps its own defaults.
    @MainActor
    func testAFoldedRunningRunStaysFoldedWhenTheChatOpensAgain() {
        let memory = ChatRowDisclosureMemory()
        func step(_ id: String, call: String) -> ChatMessage {
            ChatMessage(id: id, role: .tool, content: "", timestamp: "now",
                        tool: ToolActivity(id: call, name: "web_search", input: nil, output: nil, status: .running))
        }
        func run(_ first: ChatMessage, _ second: ChatMessage) -> ChatStepPlacement {
            let group = ChatStepGroup(members: [ChatStepGroupMember(first), ChatStepGroupMember(second)], isTrailing: true)
            return ChatStepPlacement(group: group, index: 1)
        }
        let liveFirst = step("tool-start-1765325000.1", call: "call_abcdef123456")
        let live = run(liveFirst, step("tool-start-1765325004.2", call: "call_zyxwvu654321"))
        let historyFirst = step("msg-41-tool-0", call: "call_abcdef123456")
        let restored = run(historyFirst, step("msg-41-tool-1", call: "call_zyxwvu654321"))
        let preferences = ProfileDisplayPreferences()
        XCTAssertEqual(preferences.toolCardsOpenMode, .running)

        let first = ChatRowDisclosure(memory: memory)
        first.currentConversation = { self.conversation("a") }
        XCTAssertTrue(live.runIsOpen(preferences: preferences, isBusy: true, disclosure: first), "While running opens it")
        first.willToggleGroup(live.group, to: false)
        first.willToggle(toolCard: liveFirst, to: true)

        let again = ChatRowDisclosure(memory: memory)
        again.currentConversation = {
            ChatScrollSessionIdentity(profile: "p", canonicalSessionID: "a-server", equivalentSessionIDs: ["a", "a-server"], isReconciling: false, settledRevision: 1)
        }
        XCTAssertFalse(restored.runIsOpen(preferences: preferences, isBusy: true, disclosure: again), "the reader's fold is kept")
        XCTAssertFalse(restored.drawsRow(messageID: "msg-41-tool-1", preferences: preferences, isBusy: true, disclosure: again))
        XCTAssertTrue(again.isExpanded(toolCard: historyFirst, default: false), "an opened card is kept too")

        let other = ChatRowDisclosure(memory: memory)
        other.currentConversation = { self.conversation("b") }
        XCTAssertTrue(restored.runIsOpen(preferences: preferences, isBusy: true, disclosure: other), "another chat starts from Settings")

        let unkept = ChatRowDisclosure()
        unkept.currentConversation = { self.conversation("a") }
        XCTAssertTrue(restored.runIsOpen(preferences: preferences, isBusy: true, disclosure: unkept), "without the memory, choices last for the view")
    }

    /// Ids a provider numbers per turn (`functions.web_search:0`) repeat
    /// across turns, so a run keyed by one would fold the next turn's run:
    /// such a run keeps its pick by its row only.
    @MainActor
    func testARunWithNumberedCallIDsKeepsItsPickByRowOnly() {
        func step(_ id: String, call: String) -> ChatMessage {
            ChatMessage(id: id, role: .tool, content: "", timestamp: "now",
                        tool: ToolActivity(id: call, name: "web_search", input: nil, output: nil, status: .complete))
        }
        func group(_ prefix: String) -> ChatStepGroup {
            ChatStepGroup(members: [ChatStepGroupMember(step(prefix + "-0", call: "functions.web_search:0")),
                                    ChatStepGroupMember(step(prefix + "-1", call: "functions.web_search:1"))], isTrailing: false)
        }
        let disclosure = ChatRowDisclosure(memory: ChatRowDisclosureMemory())
        disclosure.currentConversation = { self.conversation("a") }
        disclosure.willToggleGroup(group("turn1"), to: true)
        XCTAssertTrue(disclosure.isGroupExpanded(group("turn1"), default: false))
        XCTAssertFalse(disclosure.isGroupExpanded(group("turn2"), default: false))
    }

    /// A new chat's choices made before Hermes named it are kept once it has
    /// its id; the memory keeps only the most recent conversations.
    @MainActor
    func testANewChatsChoicesAreKeptOnceItIsNamedAndOldOnesGo() {
        let memory = ChatRowDisclosureMemory()
        var current = ChatScrollSessionIdentity(profile: "p", canonicalSessionID: nil, equivalentSessionIDs: [], isReconciling: false, settledRevision: 0)
        let disclosure = ChatRowDisclosure(memory: memory)
        disclosure.currentConversation = { current }
        disclosure.willToggleGroup("t1", to: false)
        XCTAssertNil(memory.recall(current))
        current = conversation("new")
        XCTAssertFalse(disclosure.isGroupExpanded("t1", default: true))
        XCTAssertEqual(memory.recall(conversation("new"))?.states["steps:t1"], false)

        for index in 0..<ChatRowDisclosureMemory.conversationLimit {
            memory.keep(states: ["x": true], beforeThinking: [:], for: conversation("c\(index)"))
        }
        XCTAssertNil(memory.recall(conversation("new")), "the oldest goes")
        XCTAssertEqual(memory.kept.count, ChatRowDisclosureMemory.conversationLimit)

        // A conversation recalled is recent again.
        XCTAssertNotNil(memory.recall(conversation("c0")))
        memory.keep(states: ["x": true], beforeThinking: [:], for: conversation("newest"))
        XCTAssertNotNil(memory.recall(conversation("c0")), "recalled, so it stayed")
        XCTAssertNil(memory.recall(conversation("c1")), "the oldest unread one went")
    }

    /// A revealed run counts the steps Settings shows, or its thoughts when
    /// Settings shows none of them, never "0 steps".
    @MainActor
    func testARevealedRunCountsTheStepsItShows() {
        let thinking = ChatMessage(id: "r", role: .reasoning, content: "Look it up", timestamp: "now")
        let search = ChatMessage(
            id: "t", role: .tool, content: "", timestamp: "now",
            tool: ToolActivity(id: "t", name: "web_search", input: nil, output: nil, status: .complete)
        )
        let group = ChatStepGroup(members: [ChatStepGroupMember(thinking), ChatStepGroupMember(search)], isTrailing: false)
        func counted(showTools: Bool) -> [String] {
            group.countedMembers(showReasoning: false, thinkingShown: true, showTools: showTools).map(\.messageID)
        }
        XCTAssertEqual(counted(showTools: true), ["t"], "the tools Settings shows, the revealed thought aside")
        XCTAssertEqual(counted(showTools: false), ["r"], "with no tools shown, the revealed thought")
        XCTAssertEqual(group.countedMembers(showReasoning: false, thinkingShown: false, showTools: true).map(\.messageID), ["t"])
    }

    /// Settings > Chat's Thinking: Show is Hermes' own switch, Conduit's key
    /// tells On request from Off, and an install with the switch off keeps
    /// its Show thinking menus.
    @MainActor
    func testThinkingChoiceReadsAndWritesTwoConfigValues() {
        XCTAssertEqual(ReasoningDisplayMode(display: [:]), .show)
        XCTAssertEqual(ReasoningDisplayMode(display: ["show_reasoning": true, "conduit_thinking_on_request": false]), .show)
        XCTAssertEqual(ReasoningDisplayMode(display: ["show_reasoning": false]), .onRequest, "off before the choice maps to On request")
        XCTAssertEqual(ReasoningDisplayMode(display: ["show_reasoning": false, "conduit_thinking_on_request": false]), .off)

        for mode in ReasoningDisplayMode.allCases {
            var display: [String: Any] = ["show_reasoning": true, "conduit_thinking_on_request": false]
            mode.write(into: &display)
            XCTAssertEqual(ReasoningDisplayMode(display: display), mode)
        }
        var display: [String: Any] = ["conduit_thinking_on_request": false]
        ReasoningDisplayMode.show.write(into: &display)
        XCTAssertEqual(display["conduit_thinking_on_request"] as? Bool, false, "Show leaves Conduit's key alone")
    }
}
