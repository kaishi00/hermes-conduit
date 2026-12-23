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
        XCTAssertTrue(disclosure.showsThinking(in: group))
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
        XCTAssertFalse(disclosure.showsThinking(in: group), "another conversation starts hidden")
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

    /// Open thinking opens a run with a thought Settings shows, as drawsRow
    /// keeps its rows; a run of tool calls alone keeps Open tool cards, and
    /// with Thinking hidden the choice opens nothing (issue 4257).
    @MainActor
    func testOpenThinkingOpensARunWithAThoughtItShows() {
        let disclosure = ChatRowDisclosure()
        let current = conversation("a")
        disclosure.currentConversation = { current }
        let thought = ChatMessage(id: "r1", role: .reasoning, content: "Look it up", timestamp: "now")
        let search = ChatMessage(id: "t1", role: .tool, content: "", timestamp: "now",
                                 tool: ToolActivity(id: "t1", name: "web_search", input: nil, output: nil, status: .complete))
        let fetch = ChatMessage(id: "t2", role: .tool, content: "", timestamp: "now",
                                tool: ToolActivity(id: "t2", name: "web_extract", input: nil, output: nil, status: .complete))
        let withThought = ChatStepPlacement(group: ChatStepGroup(members: [ChatStepGroupMember(thought), ChatStepGroupMember(search)], isTrailing: true), index: 1)
        let toolsOnly = ChatStepPlacement(group: ChatStepGroup(members: [ChatStepGroupMember(search), ChatStepGroupMember(fetch)], isTrailing: true), index: 1)
        let running = ProfileDisplayPreferences(display: ["conduit_open_running_steps": false, "conduit_open_thinking": "running"])
        XCTAssertTrue(withThought.runIsOpen(preferences: running, isBusy: true, disclosure: disclosure))
        XCTAssertTrue(withThought.drawsRow(messageID: "t1", preferences: running, isBusy: true, disclosure: disclosure))
        XCTAssertFalse(withThought.runIsOpen(preferences: running, isBusy: false, disclosure: disclosure), "folds once the turn is done")
        XCTAssertFalse(toolsOnly.runIsOpen(preferences: running, isBusy: true, disclosure: disclosure))
        let hidden = ProfileDisplayPreferences(display: ["show_reasoning": false, "conduit_open_running_steps": false, "conduit_open_thinking": "always"])
        XCTAssertFalse(withThought.runIsOpen(preferences: hidden, isBusy: true, disclosure: disclosure))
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

    /// A thought opened by hand, and thinking shown on request, stay so when
    /// the chat opens again, though history draws the thought under another
    /// row id than the stream did (`…-reasoning` for `reasoning-…`).
    @MainActor
    func testAThoughtAndShownThinkingStayWhenTheChatOpensAgain() {
        let memory = ChatRowDisclosureMemory()
        func run(thought: String, tool: String) -> (ChatStepGroup, ChatMessage) {
            let thinking = ChatMessage(id: thought, role: .reasoning, content: "Check the config first.\n", timestamp: "now")
            let call = ChatMessage(id: tool, role: .tool, content: "", timestamp: "now",
                                   tool: ToolActivity(id: "call_abcdef123456", name: "terminal", input: nil, output: nil, status: .complete))
            return (ChatStepGroup(members: [ChatStepGroupMember(thinking), ChatStepGroupMember(call)], isTrailing: false), thinking)
        }
        let (liveGroup, liveThought) = run(thought: "reasoning-1765325000.1", tool: "tool-start-1765325001.0")
        let (historyGroup, historyThought) = run(thought: "msg-41-reasoning", tool: "msg-41-tool-0")

        let first = ChatRowDisclosure(memory: memory)
        first.currentConversation = { self.conversation("a") }
        first.willToggle(thought: liveThought, to: true)
        first.willShowThinking(in: liveGroup, true)

        let again = ChatRowDisclosure(memory: memory)
        again.currentConversation = { self.conversation("a") }
        let restoredThought = ChatMessage(id: historyThought.id, role: .reasoning, content: "Check the config first.", timestamp: "now")
        XCTAssertTrue(again.isExpanded(thought: restoredThought, default: false), "found by its words")
        XCTAssertTrue(again.showsThinking(in: historyGroup), "found by the run's call id")
        XCTAssertTrue(again.isGroupExpanded(historyGroup, default: false), "the run shown open")
        again.willShowThinking(in: historyGroup, false)
        XCTAssertFalse(again.showsThinking(in: historyGroup))
        XCTAssertFalse(again.isGroupExpanded(historyGroup, default: false), "Hide thinking puts the run back")
        XCTAssertTrue(again.isExpanded(thought: restoredThought, default: false), "and the thought the reader had opened stays open")
    }

    /// Show thinking on a run whose hidden thought was opened before the
    /// chat opened again (found only by its words): Hide puts it back open.
    @MainActor
    func testHideThinkingKeepsAThoughtOpenedBeforeTheChatOpenedAgain() {
        let memory = ChatRowDisclosureMemory()
        let live = ChatMessage(id: "reasoning-1", role: .reasoning, content: "Look first.", timestamp: "now")
        let first = ChatRowDisclosure(memory: memory)
        first.currentConversation = { self.conversation("a") }
        first.willToggle(thought: live, to: true)

        let history = ChatMessage(id: "msg-9-reasoning", role: .reasoning, content: "Look first.", timestamp: "now")
        let call = ChatMessage(id: "msg-9-tool-0", role: .tool, content: "", timestamp: "now",
                               tool: ToolActivity(id: "call_abcdef123456", name: "terminal", input: nil, output: nil, status: .complete))
        let group = ChatStepGroup(members: [ChatStepGroupMember(history), ChatStepGroupMember(call)], isTrailing: false)
        let again = ChatRowDisclosure(memory: memory)
        again.currentConversation = { self.conversation("a") }
        again.willShowThinking(in: group, true)
        again.willShowThinking(in: group, false)
        XCTAssertTrue(again.isExpanded(thought: history, default: false))
    }

    /// A thought opened while its words stream is kept by its row id alone,
    /// so no passing frame of words becomes a key another thought could
    /// match; settled, it is found by its finished words.
    @MainActor
    func testAThoughtOpenedAsItStreamsIsKeptByItsFinishedWords() {
        let memory = ChatRowDisclosureMemory()
        let disclosure = ChatRowDisclosure(memory: memory)
        disclosure.currentConversation = { self.conversation("a") }
        let partial = ChatMessage(id: "reasoning-7", role: .reasoning, content: "I'll check the", timestamp: "now")
        disclosure.willToggle(thought: partial, streaming: true, to: true)
        XCTAssertTrue(disclosure.isExpanded(thought: partial, streaming: true, default: false))
        let other = ChatMessage(id: "reasoning-8", role: .reasoning, content: "I'll check the", timestamp: "now")
        XCTAssertFalse(disclosure.isExpanded(thought: other, default: false), "another thought with the same words so far stays as Settings says")

        // Settled into a run that folds: only the run is drawn, and it moves
        // the pick to the thought's words.
        let settled = ChatMessage(id: "reasoning-7", role: .reasoning, content: "I'll check the config.", timestamp: "now")
        let call = ChatMessage(id: "tool-start-9", role: .tool, content: "", timestamp: "now",
                               tool: ToolActivity(id: "call_abcdef123456", name: "terminal", input: nil, output: nil, status: .complete))
        let run = ChatStepGroup(members: [ChatStepGroupMember(settled), ChatStepGroupMember(call)], isTrailing: false)
        XCTAssertFalse(disclosure.isGroupExpanded(run, default: false))
        let again = ChatRowDisclosure(memory: memory)
        again.currentConversation = { self.conversation("a") }
        let history = ChatMessage(id: "msg-3-reasoning", role: .reasoning, content: "I'll check the config.", timestamp: "now")
        XCTAssertTrue(again.isExpanded(thought: history, default: false))
    }

    /// A chat left before Hermes named it, then another chat opened: the
    /// left one's picks don't land in the other chat's kept choices.
    @MainActor
    func testAnUnnamedChatsPicksStayOutOfTheNextChatOpened() {
        let memory = ChatRowDisclosureMemory()
        memory.keep(states: ["steps:b1": true], beforeThinking: [:], for: conversation("b"))
        var current = ChatScrollSessionIdentity(profile: "p", canonicalSessionID: nil, equivalentSessionIDs: [], isReconciling: false, settledRevision: 0)
        let disclosure = ChatRowDisclosure(memory: memory)
        disclosure.currentConversation = { current }
        disclosure.willToggleGroup("n1", to: false)
        current = conversation("b")
        XCTAssertTrue(disclosure.isGroupExpanded("b1", default: false), "b's own choices")
        XCTAssertTrue(disclosure.isGroupExpanded("n1", default: true), "the unnamed chat's pick isn't b's")
        XCTAssertNil(memory.recall(conversation("b"))?.states["steps:n1"])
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

    /// A saved copy picked in the saved list keeps its own picks apart from
    /// the live chat's, each found again on the way back (issue 4290).
    @MainActor
    func testASavedCopysPicksStayApartFromTheLiveChatsAndComeBack() {
        let memory = ChatRowDisclosureMemory()
        var current = conversation("live")
        var copy = false
        let disclosure = ChatRowDisclosure(memory: memory)
        disclosure.currentConversation = { current }
        disclosure.showsSavedCopy = { copy }
        disclosure.willToggleGroup("t1", to: true)

        current = conversation("saved")
        copy = true
        XCTAssertFalse(disclosure.isGroupExpanded("t1", default: false), "the copy starts from its own")
        disclosure.willToggleGroup("t2", to: true)

        current = conversation("live")
        copy = false
        XCTAssertTrue(disclosure.isGroupExpanded("t1", default: false), "the live chat's pick is back")
        XCTAssertFalse(disclosure.isGroupExpanded("t2", default: false))

        current = conversation("saved")
        copy = true
        XCTAssertTrue(disclosure.isGroupExpanded("t2", default: false), "and the copy's")
    }

    /// A brand-new chat (no id yet) giving way to a saved copy is a switch:
    /// its picks never land in the copy's entry (issue 4290).
    @MainActor
    func testAnUnnamedChatToASavedCopyIsASwitch() {
        let memory = ChatRowDisclosureMemory()
        var current = ChatScrollSessionIdentity(profile: "p", canonicalSessionID: nil, equivalentSessionIDs: [], isReconciling: false, settledRevision: 0)
        var copy = false
        let disclosure = ChatRowDisclosure(memory: memory)
        disclosure.currentConversation = { current }
        disclosure.showsSavedCopy = { copy }
        disclosure.willToggleGroup("t1", to: true)

        current = conversation("saved")
        copy = true
        XCTAssertFalse(disclosure.isGroupExpanded("t1", default: false))
        XCTAssertNil(memory.recall(conversation("saved"))?.states["steps:t1"], "kept out of the copy's entry")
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

    /// A turn as its worked section knows it (Fold progress notes).
    private func worked(_ prompt: String, _ promptOrdinal: Int, _ section: Int) -> ChatStepGroup.Worked {
        var worked = ChatStepGroup.Worked()
        worked.prompt = prompt
        worked.promptOrdinal = promptOrdinal
        worked.section = section
        return worked
    }

    @MainActor
    func testProgressNoteOnlyRunKeepsItsFoldChoiceAcrossLiveAndHistoryIDs() {
        let memory = ChatRowDisclosureMemory()
        func liveNote(_ id: String, _ text: String) -> ChatMessage {
            var message = ChatMessage(id: id, role: .assistant, content: text, timestamp: "now")
            message.aside = .live
            return message
        }
        func historyNote(_ id: String, _ text: String) -> ChatMessage {
            var message = ChatMessage(id: id, role: .assistant, content: text, timestamp: "now")
            message.historyCommentary = .init(sourceRowId: 3)
            return message
        }
        let live = ChatStepGroup(
            members: [ChatStepGroupMember(liveNote("interim-1", "Checking")),
                      ChatStepGroupMember(liveNote("interim-2", "Still checking"))],
            isTrailing: false, worked: worked("Check the build", 1, 0)
        )
        let history = ChatStepGroup(
            members: [ChatStepGroupMember(historyNote("msg-1-commentary-0", "Checking")),
                      ChatStepGroupMember(historyNote("msg-1-commentary-1", "Still checking"))],
            isTrailing: false, worked: worked("Check the build", 1, 0)
        )
        let first = ChatRowDisclosure(memory: memory)
        first.currentConversation = { self.conversation("a") }
        XCTAssertTrue(first.isGroupExpanded(live, default: true))
        first.willToggleGroup(live, to: false)
        let again = ChatRowDisclosure(memory: memory)
        again.currentConversation = { self.conversation("a") }
        XCTAssertFalse(again.isGroupExpanded(history, default: true), "the section key keeps the pick after live ids give way to history")
    }

    /// Show thinking on a worked section with no tool call yet is found by
    /// its section once history draws it under other ids.
    @MainActor
    func testShowThinkingOnASectionWithoutACallSurvivesHistoryIDs() {
        let memory = ChatRowDisclosureMemory()
        func section(note noteID: String, thought thoughtID: String) -> ChatStepGroup {
            var note = ChatMessage(id: noteID, role: .assistant, content: "Checking", timestamp: "now")
            note.aside = .live
            let thought = ChatMessage(id: thoughtID, role: .reasoning, content: "Look first.", timestamp: "now")
            return ChatStepGroup(members: [ChatStepGroupMember(note), ChatStepGroupMember(thought)],
                                 isTrailing: false, worked: worked("Check the build", 1, 0))
        }
        let first = ChatRowDisclosure(memory: memory)
        first.currentConversation = { self.conversation("a") }
        first.willShowThinking(in: section(note: "interim-1", thought: "reasoning-1"), true)
        let again = ChatRowDisclosure(memory: memory)
        again.currentConversation = { self.conversation("a") }
        XCTAssertTrue(again.showsThinking(in: section(note: "msg-1-commentary-0", thought: "msg-1-reasoning")))
    }

    @MainActor
    func testTwoProgressNoteSectionsInOneTurnKeepIndependentChoices() {
        let memory = ChatRowDisclosureMemory()
        func note(_ id: String, _ text: String) -> ChatMessage {
            var message = ChatMessage(id: id, role: .assistant, content: text, timestamp: "now")
            message.aside = .live
            return message
        }
        let first = ChatStepGroup(
            members: [ChatStepGroupMember(note("interim-1", "Checking"))],
            isTrailing: false, worked: worked("Check the build", 1, 0)
        )
        let second = ChatStepGroup(
            members: [ChatStepGroupMember(note("interim-2", "Checking"))],
            isTrailing: false, worked: worked("Check the build", 1, 1)
        )
        XCTAssertNotEqual(first.sectionKey, second.sectionKey, "the section ordinal separates identical words in one turn")
        let disclosure = ChatRowDisclosure(memory: memory)
        disclosure.currentConversation = { self.conversation("a") }
        disclosure.willToggleGroup(first, to: false)
        let again = ChatRowDisclosure(memory: memory)
        again.currentConversation = { self.conversation("a") }
        XCTAssertFalse(again.isGroupExpanded(first, default: true))
        XCTAssertTrue(again.isGroupExpanded(second, default: true), "another section in the turn keeps its own choice")
    }

    @MainActor
    func testTwoTurnsWithTheSamePromptAndWordsKeepIndependentChoices() {
        let memory = ChatRowDisclosureMemory()
        func note(_ id: String) -> ChatMessage {
            var message = ChatMessage(id: id, role: .assistant, content: "Checking", timestamp: "now")
            message.aside = .live
            return message
        }
        let first = ChatStepGroup(
            members: [ChatStepGroupMember(note("interim-1"))],
            isTrailing: false, worked: worked("Continue", 1, 0)
        )
        let second = ChatStepGroup(
            members: [ChatStepGroupMember(note("interim-2"))],
            isTrailing: false, worked: worked("Continue", 2, 0)
        )
        XCTAssertNotEqual(first.sectionKey, second.sectionKey, "the turn occurrence separates repeated prompts")
        let disclosure = ChatRowDisclosure(memory: memory)
        disclosure.currentConversation = { self.conversation("a") }
        disclosure.willToggleGroup(first, to: false)
        let again = ChatRowDisclosure(memory: memory)
        again.currentConversation = { self.conversation("a") }
        XCTAssertFalse(again.isGroupExpanded(first, default: true))
        XCTAssertTrue(again.isGroupExpanded(second, default: true), "another turn with the same prompt keeps its own choice")
    }

    @MainActor
    func testSectionKeepsItsLatestChoiceAcrossGrowthToolJoinAndShrink() {
        let memory = ChatRowDisclosureMemory()
        func note(_ id: String) -> ChatMessage {
            var message = ChatMessage(id: id, role: .assistant, content: "Checking", timestamp: "now")
            message.aside = .live
            return message
        }
        func call(_ id: String) -> ChatMessage {
            ChatMessage(id: "tool-\(id)", role: .tool, content: "", timestamp: "now",
                        tool: ToolActivity(id: id, name: "web_search", input: nil, output: nil, status: .complete))
        }
        let initial = ChatStepGroup(
            members: [ChatStepGroupMember(note("interim-a"))],
            isTrailing: false, worked: worked("Check", 1, 0)
        )
        let grown = ChatStepGroup(
            members: [ChatStepGroupMember(note("interim-a")), ChatStepGroupMember(note("interim-b"))],
            isTrailing: false, worked: worked("Check", 1, 0)
        )
        let withTool = ChatStepGroup(
            members: [ChatStepGroupMember(note("history-a")), ChatStepGroupMember(call("call_abcdef123456"))],
            isTrailing: false, worked: worked("Check", 1, 0)
        )
        let shrunk = ChatStepGroup(
            members: [ChatStepGroupMember(note("history-b"))],
            isTrailing: false, worked: worked("Check", 1, 0)
        )
        XCTAssertEqual(initial.sectionKey, grown.sectionKey, "growing keeps the section identity")
        XCTAssertEqual(initial.sectionKey, withTool.sectionKey, "a joined tool keeps the section alias")
        XCTAssertEqual(initial.sectionKey, shrunk.sectionKey, "the first settled words stay when the tail shrinks")
        let disclosure = ChatRowDisclosure(memory: memory)
        disclosure.currentConversation = { self.conversation("a") }
        disclosure.willToggleGroup(initial, to: false)
        let again = ChatRowDisclosure(memory: memory)
        again.currentConversation = { self.conversation("a") }
        XCTAssertFalse(again.isGroupExpanded(withTool, default: true), "a tool joining after live ids give way finds the old choice")
        again.willToggleGroup(withTool, to: true)
        let later = ChatRowDisclosure(memory: memory)
        later.currentConversation = { self.conversation("a") }
        XCTAssertTrue(later.isGroupExpanded(shrunk, default: false), "the latest explicit choice survives the preview leaving")
    }
}
