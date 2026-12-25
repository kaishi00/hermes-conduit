//
//  RichCardTests+Boards.swift
//  ConduitTests
//
//  Boards (Cards Hermes shows in docs/FEATURE_MAP.md): the board kinds as
//  the views read them, a board's tabs, follow-ups and Markdown, how cards
//  lay out, and checklist ticks. An extension of an existing class, so the
//  test planner needs no new entry.
//

import Combine
import XCTest
@testable import Conduit

extension AppStateVoiceCapabilityTests {
    private func boardTool(_ answer: [String: Any], id: String = "t1") throws -> ToolActivity {
        let output = try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: answer), encoding: .utf8))
        return ToolActivity(id: id, name: "conduit_show", input: #"{"title": "Trip"}"#, output: output, status: .complete)
    }

    private func card(_ json: [String: Any], id: Int = 0) throws -> RichCard {
        try XCTUnwrap(RichCard(normalized: json, id: id))
    }

    func testABoardKeepsItsTabsAndOnlyPlainFollowUps() throws {
        let answer: [String: Any] = [
            "ok": true, "layout": "tabs", "markdown": "## Trip",
            "cards": [
                ["type": "table", "title": "Hotels", "table": ["columns": ["Name", "Price"], "rows": [["Ahwahnee", "$600"]]]],
                ["type": "callout", "callout": ["text": "Book permits early.", "tone": "warning"]],
            ],
            "next": ["Make it cheaper", "make it cheaper", "/reset", "Ask @furina", "Use `ls`", "Add a rest day",
                     "Swap day 2 and 3", "Over a week", "One too many"],
        ]
        let board = try XCTUnwrap(RichBoard.board(for: boardTool(answer)))
        XCTAssertEqual(board.cards.map(\.kind), [.table, .callout])
        XCTAssertTrue(board.tabs)
        XCTAssertEqual(board.followUps, ["Make it cheaper", "Add a rest day", "Swap day 2 and 3", "Over a week"],
                       "commands, mentions, code and repeats are left out, then the first four")
        XCTAssertEqual(board.cards.first?.table?.rows, [["Ahwahnee", "$600"]])
        XCTAssertEqual(board.cards.last?.callout?.tone, .warning)

        var single = answer
        single["cards"] = [["type": "callout", "callout": ["text": "Book permits early."]]]
        XCTAssertFalse(try XCTUnwrap(RichBoard.board(for: boardTool(single))).tabs, "one card needs no tabs")
    }

    /// Issue 1867: the Markdown a board falls back to is card text too, so
    /// what it draws and what its copy controls paste is cleaned.
    func testABoardsMarkdownFallbackMarksHiddenCharactersAndKeepsItsLines() throws {
        let answer: [String: Any] = [
            "ok": true, "markdown": "## Fix the \u{202E}admin\u{202C} check\u{200B}\u{2060}\u{FEFF}\n\n\tok = role != 'user\u{2066}'\u{7}\n👨\u{200D}👩\u{200D}👧",
            "cards": [["type": "hologram", "hologram": ["x": 1]]],
        ]
        let board = try XCTUnwrap(RichBoard.board(for: boardTool(answer, id: "t1867")))
        XCTAssertTrue(board.cards.isEmpty)
        let markdown = try XCTUnwrap(board.markdown)
        XCTAssertEqual(markdown, "## Fix the \u{FFFD}admin\u{FFFD} check\u{FFFD}\u{FFFD}\u{FFFD}\n\n\tok = role != 'user\u{FFFD}' \n👨\u{200D}👩\u{200D}👧",
                       "a hidden one shows as a mark, a bell is a space; lines, tabs and an emoji's joiners stay")
        XCTAssertTrue(markdown.unicodeScalars.filter(RichCardSchema.isHidden).isEmpty, "copying pastes none of them")
    }

    func testABoardConduitCantFullyDrawShowsItsMarkdownInstead() throws {
        let answer: [String: Any] = [
            "ok": true, "markdown": "## Trip\n\n- Day 1: Valley",
            "cards": [
                ["type": "callout", "callout": ["text": "Bring layers."]],
                ["type": "hologram", "hologram": ["x": 1]],
            ],
        ]
        let board = try XCTUnwrap(RichBoard.board(for: boardTool(answer)))
        XCTAssertTrue(board.cards.isEmpty, "never part of a board")
        XCTAssertEqual(board.markdown, "## Trip\n\n- Day 1: Valley")
        var withNext = answer
        withNext["next"] = ["Add a day"]
        XCTAssertEqual(RichBoard.board(for: try boardTool(withNext))?.followUps, ["Add a day"], "the text keeps its follow-ups")

        let message = ChatMessage(id: "m1", role: .tool, content: "", timestamp: "2026-11-03T22:00:00Z",
                                  tool: try boardTool(answer))
        XCTAssertTrue(RichCard.hasCards(message), "the Markdown stands in the cards' place")

        var older = answer
        older["markdown"] = nil
        XCTAssertNotNil(RichBoard.board(for: try boardTool(older)), "an older plugin's answer draws what it can")
        older["cards"] = [["type": "hologram"]]
        XCTAssertNil(RichBoard.board(for: try boardTool(older)))

        // No cards given is a Markdown-only show, or Markdown Hermes puts in
        // its reply (a room, Desktop): drawing it would show it twice.
        let textOnly: [String: Any] = ["ok": false, "error": "group_room", "markdown": "**Kin Khao**", "cards": []]
        XCTAssertNil(RichBoard.board(for: try boardTool(textOnly)))
    }

    func testAFinishedRowIsReadOnceUntilItsAnswerChanges() throws {
        // Issue 1851: a row's body asks for its board on every publish.
        let memo = FinishedToolMemo<Int>(limit: 2)
        var reads = 0
        let read = { () -> Int in reads += 1; return reads }
        let tool = try boardTool(["ok": true, "cards": [["type": "callout", "callout": ["text": "Done."]]]])
        XCTAssertEqual(memo.value(for: tool, make: read), 1)
        XCTAssertEqual(memo.value(for: tool, make: read), 1, "drawn again, not read again")
        var copy = tool
        copy.output = String(decoding: Array(tool.output!.utf8), as: UTF8.self)
        XCTAssertEqual(memo.value(for: copy, make: read), 1, "the same answer read again from history")
        var changed = tool
        changed.output = tool.output!.replacingOccurrences(of: "Done.", with: "Gone.")
        XCTAssertEqual(changed.output?.utf8.count, tool.output?.utf8.count)
        XCTAssertEqual(memo.value(for: changed, make: read), 2, "same id and size, another answer")
        XCTAssertEqual(memo.value(for: tool, id: "row", make: read), 3, "kept by the row's id when given")
        XCTAssertEqual(memo.value(for: tool, make: read), 4, "its slot held the other answer")
        XCTAssertEqual(memo.value(for: tool, id: "row", make: read), 5, "past the limit the memo starts over")

        let bytes = (tool.input?.utf8.count ?? 0) + (tool.output?.utf8.count ?? 0)
        let small = FinishedToolMemo<Int>(limit: 10, byteBudget: bytes * 2)
        XCTAssertEqual(small.value(for: tool, id: "a") { 1 }, 1)
        XCTAssertEqual(small.value(for: tool, id: "b") { 2 }, 2)
        XCTAssertEqual(small.value(for: tool, id: "a") { 3 }, 1, "within its budget")
        XCTAssertEqual(small.value(for: tool, id: "c") { 4 }, 4)
        XCTAssertEqual(small.value(for: tool, id: "a") { 5 }, 5, "past its budget the memo starts over")

        let first = try XCTUnwrap(RichBoard.board(for: tool))
        let second = try XCTUnwrap(RichBoard.board(for: changed))
        XCTAssertEqual(first.cards.first?.callout?.text, "Done.")
        XCTAssertEqual(second.cards.first?.callout?.text, "Gone.", "a reused id never draws the old board")
    }

    func testFollowUpsAreOfferedOnlyUnderTheLastTurnsBoard() throws {
        let answer: [String: Any] = ["ok": true, "next": ["Add Google"],
                                     "cards": [["type": "callout", "callout": ["text": "Prices from Yahoo Finance."]]]]
        let board = ChatMessage(id: "b1", role: .tool, content: "", timestamp: "2026-11-03T22:00:00Z", tool: try boardTool(answer))
        let reply = ChatMessage(id: "a1", role: .assistant, content: "Here they are.", timestamp: "2026-11-03T22:00:01Z")
        let asked = ChatMessage(id: "u1", role: .user, content: "Compare them", timestamp: "2026-11-03T21:59:00Z")
        XCTAssertEqual(RichBoard.followUpRow(in: [asked, board, reply]), "b1")
        let next = ChatMessage(id: "u2", role: .user, content: "Add Google", timestamp: "2026-11-03T22:01:00Z")
        XCTAssertNil(RichBoard.followUpRow(in: [asked, board, reply, next]), "something was sent since")
        let plain: [String: Any] = ["ok": true, "cards": [["type": "callout", "callout": ["text": "Done."]]]]
        let later = ChatMessage(id: "b2", role: .tool, content: "", timestamp: "2026-11-03T22:00:02Z", tool: try boardTool(plain, id: "t2"))
        XCTAssertNil(RichBoard.followUpRow(in: [asked, board, later]), "only the turn's last board offers them")
    }

    func testOnlyRowsWithCardsTakeTapsInAChatKeptBeside() throws {
        let answer: [String: Any] = ["ok": true, "cards": [["type": "callout", "callout": ["text": "Done."]]]]
        let board = ChatMessage(id: "b1", role: .tool, content: "", timestamp: "2026-11-03T22:00:00Z", tool: try boardTool(answer))
        let other = ChatMessage(id: "t2", role: .tool, content: "", timestamp: "2026-11-03T22:00:00Z",
                                tool: ToolActivity(id: "t2", name: "terminal", input: "{}", output: "ok", status: .complete))
        let reply = ChatMessage(id: "a1", role: .assistant, content: "Here.", timestamp: "2026-11-03T22:00:01Z")
        let placing = ChatMessage(id: "a2", role: .assistant, content: "Look:", timestamp: "2026-11-03T22:00:02Z")
        var boards = LineBoards.Placement()
        XCTAssertTrue(BesideChatCards.holdsCards(board, boards: boards), "Hermes' conduit_show with its board")
        XCTAssertFalse(BesideChatCards.holdsCards(other, boards: boards), "another tool's row")
        XCTAssertFalse(BesideChatCards.holdsCards(reply, boards: boards), "a reply placing no board")
        let writing = ChatMessage(id: "a3", role: .assistant, content: "```ui\n<Card>\n</Card>\n```", timestamp: "2026-11-03T22:00:03Z")
        XCTAssertTrue(BesideChatCards.holdsCards(writing, boards: boards), "a reply that writes a card")
        boards.placed = ["a2": ["k1"]]
        XCTAssertFalse(BesideChatCards.holdsCards(placing, boards: boards), "a board the pane doesn't hold")
        boards.shown = ["k1": try XCTUnwrap(RichBoard.board(for: try boardTool(answer)))]
        XCTAssertTrue(BesideChatCards.holdsCards(placing, boards: boards), "a reply placing a board the pane holds")
        let passed = "Herta, who coordinates this work, passes on:\nKeep the tests."
        let note = ChatMessage(id: "u1", role: .user, content: passed, timestamp: "", rowId: 7)
        XCTAssertTrue(BesideChatCards.holdsCards(note, boards: boards, workRows: [7: .init(kind: "send", bytes: passed.utf8.count)]), "what a workstream's bot told it")
        let typed = ChatMessage(id: "u2", role: .user, content: "Keep the tests.", timestamp: "", rowId: 8)
        XCTAssertFalse(BesideChatCards.holdsCards(typed, boards: boards, workRows: [7: .init(kind: "send", bytes: passed.utf8.count)]), "the user's own words")
        let mine = "Keep the tests."
        let joined = ChatMessage(id: "u3", role: .user, content: "\(passed)\n\(mine)", timestamp: "", rowId: 9)
        let size = joined.content.utf8.count
        let parts = [WorkstreamBrief.Receipt.Part(kind: "send", bytes: passed.utf8.count), .init(kind: "user", bytes: mine.utf8.count)]
        XCTAssertTrue(BesideChatCards.holdsCards(joined, boards: boards, workRows: [9: .init(kind: "joined", bytes: size, parts: parts)]), "a note in a row Hermes joined")
        XCTAssertFalse(BesideChatCards.holdsCards(joined, boards: boards, workRows: [9: .init(kind: "joined", bytes: size - 1, parts: parts)]), "a proof that doesn't fit the row")
    }

    /// A picture or a file in a kept chat (Studio's Room draws a film's chat
    /// so) opens on a tap; words, a steer and a failed turn's card take none
    /// (Eric, 2026-12-24).
    func testRowsWithFilesTakeTapsInAChatKeptBeside() {
        func reply(_ text: String) -> ChatMessage {
            ChatMessage(id: "a", role: .assistant, content: text, timestamp: "2026-12-24T09:00:00Z")
        }
        let none = LineBoards.Placement()
        XCTAssertTrue(BesideChatCards.takesTaps(reply("The take:\n\nMEDIA:/work/take.mp4"), boards: none))
        XCTAssertTrue(BesideChatCards.takesTaps(reply("![still](https://example.com/still.png)"), boards: none))
        XCTAssertFalse(BesideChatCards.takesTaps(reply("Only words, and https://example.com/docs."), boards: none))

        XCTAssertFalse(BesideChatCards.takesTaps(
            reply("Asked the chat: Look at https://example.com/still.png. [Open chat](conduit://session/s)"), boards: none),
            "a call's note opens a chat, not a file")

        let file = Attachment(id: "f", name: "brief.pdf", uri: "/work/brief.pdf", mimeType: nil, kind: .document)
        var sent = ChatMessage(id: "u", role: .user, content: "Use this.", timestamp: "2026-12-24T09:00:00Z")
        XCTAssertFalse(BesideChatCards.takesTaps(sent, boards: none), "the user's words")
        sent.attachments = [file]
        XCTAssertTrue(BesideChatCards.takesTaps(sent, boards: none), "a file they sent")

        // In the row, only the block a tap opens takes one.
        XCTAssertTrue(MarkdownBlock.image(url: "MEDIA: /work/take.mp4", alt: "take.mp4").opensFile)
        XCTAssertTrue(MarkdownBlock.htmlPreview(path: "/work/page.html").opensFile)
        XCTAssertFalse(MarkdownBlock.paragraph("Only words.").opensFile)
        XCTAssertFalse(MarkdownBlock.code(language: "swift", source: "let a = 1").opensFile)
    }

    @MainActor
    func testAWorkstreamKeptBesideKnowsWhichRowsItsBotWrote() throws {
        let app = AppState(loadSavedConnection: false)
        let row: [String: Any] = ["ref": "W1", "kind": "workstream", "status": "running", "title": "Lab", "session_id": "stored-1",
                                  "coordinator_rows": [["row_id": 7, "kind": "send", "bytes": 5]]]
        app.botWork.set(try XCTUnwrap(BotWorkSnapshot(response: ["ok": true, "work": [row]], profile: "default")))
        let dashboard = app.dashboardIDOnScreen ?? UUID()
        func kept(_ ids: Set<String>, _ stored: String?, _ profile: String) -> BackgroundChat {
            BackgroundChat(sessionIDs: ids, durableSessionID: stored, title: "Lab", dashboardID: dashboard, profile: profile, isBotChat: false, state: ChatState())
        }
        // Open under a newer id, it's still found by the one it's stored as.
        let chat = kept(["runtime-9"], "stored-1", "default")
        XCTAssertEqual(app.keptChatCoordinatorRows(chat), [7: .init(kind: "send", bytes: 5)])
        XCTAssertEqual(ChatRowState.beside(app, profile: "default", isBusy: false, chat: chat).coordinatorRows.count, 1)
        XCTAssertEqual(app.keptChatCoordinatorRows(kept(["other"], nil, "default")), [:])
        XCTAssertEqual(app.keptChatCoordinatorRows(kept(["stored-1"], nil, "raiden")), [:], "another bot's chat")
    }

    @MainActor
    func testAWorkstreamsWindowIsRedrawnWhenItsRowsAreProved() throws {
        let app = AppState(loadSavedConnection: false)
        let dashboard = app.dashboardIDOnScreen ?? UUID()
        func snapshot(_ rows: [[String: Any]]) throws -> BotWorkSnapshot {
            let row: [String: Any] = ["ref": "W1", "kind": "workstream", "status": "running", "title": "Lab", "session_id": "stored-1",
                                      "coordinator_rows": rows]
            return try XCTUnwrap(BotWorkSnapshot(response: ["ok": true, "work": [row]], profile: "default"))
        }
        app.botWork.set(try snapshot([]))
        app.backgroundChats = [BackgroundChat(sessionIDs: ["stored-1"], durableSessionID: "stored-1", title: "Lab", dashboardID: dashboard,
                                              profile: "default", isBotChat: false, state: ChatState())]
        app.windowChatIDs = [["stored-1"]]
        app.windowChatOwners = ["stored-1": FarChatOwner(dashboardID: dashboard, profile: "default")]
        XCTAssertTrue(app.isKeptChat(app.backgroundChats[0]))
        var redrawn = 0
        let watching = app.objectWillChange.sink { redrawn += 1 }
        defer { watching.cancel() }
        let proved = try snapshot([["row_id": 7, "kind": "send", "bytes": 5]])
        app.whileKeepingTitle { app.botWork.set(proved) }
        let once = redrawn
        XCTAssertGreaterThan(once, 0)
        app.whileKeepingTitle { app.botWork.set(proved) }
        XCTAssertEqual(redrawn, once, "nothing changed")
    }

    @MainActor
    func testFollowUpsShowOnlyWhileASendCanGo() throws {
        let suite = "RichBoardFollowUpTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        var facts = ChatRowFacts()
        facts.followUpBoardRowID = "b1"
        appState.isConnected = false
        XCTAssertNil(ChatRowState(appState, facts: facts).followUpBoardRowID, "a tap couldn't send")
        appState.isConnected = true
        XCTAssertTrue(appState.composerIsEnabled)
        XCTAssertEqual(ChatRowState(appState, facts: facts).followUpBoardRowID, "b1")
    }

    @MainActor
    func testALineBoardIsReadOnceAndAFailedReadIsAskedAgain() async throws {
        let suite = "LineBoardReadTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        var reads: [String] = []
        var hostDown = true
        appState.lineBoardsReadOverride = { path in
            reads.append(path)
            if hostDown, path.contains("cb-00000000bad0") { throw URLError(.timedOut) }
            return ["board": ["cards": [["type": "callout", "callout": ["text": "Book early", "tone": "tip"]]]]]
        }
        appState.loadLineBoards(["cb-0000000000a1", "cb-00000000bad0", "cb-0000000000a1"])
        for _ in 0..<100 where appState.lineBoards["cb-0000000000a1"] == nil || appState.lineBoardsAsked.contains("cb-00000000bad0") {
            await Task.yield()
        }
        XCTAssertEqual(appState.lineBoards["cb-0000000000a1"]?.cards.count, 1)
        XCTAssertEqual(reads.count, 2, "a board two replies name is read once")
        XCTAssertFalse(appState.lineBoardsAsked.contains("cb-00000000bad0"), "a failed read is asked again")
        appState.loadLineBoards(["cb-0000000000a1"])
        XCTAssertEqual(reads.count, 2, "a read board isn't read again")

        // The retry, once the host answers, stores the board.
        hostDown = false
        appState.loadLineBoards(["cb-00000000bad0"])
        for _ in 0..<100 where appState.lineBoards["cb-00000000bad0"] == nil { await Task.yield() }
        XCTAssertEqual(reads.count, 3)
        XCTAssertEqual(appState.lineBoards["cb-00000000bad0"]?.cards.count, 1, "the retried board is stored")
    }

    /// Issue 2083: a read still out when the boards are forgotten (a
    /// sign-out, or another dashboard or profile and back) stores nothing.
    @MainActor
    func testALineBoardReadFromBeforeASignOutStoresNothing() async throws {
        let suite = "line-boards-reset-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        var held: [CheckedContinuation<Void, Never>] = []
        appState.lineBoardsReadOverride = { _ in
            await withCheckedContinuation { held.append($0) }
            return ["board": ["cards": [["type": "callout", "callout": ["text": "Old", "tone": "tip"]]]]]
        }
        appState.loadLineBoards(["cb-0000000000a1"])
        for _ in 0..<100 where held.isEmpty { await Task.yield() }
        XCTAssertEqual(held.count, 1)

        appState.resetLineBoards()
        held.removeFirst().resume()
        for _ in 0..<50 { await Task.yield() }
        XCTAssertNil(appState.lineBoards["cb-0000000000a1"], "the earlier read stores nothing")
        XCTAssertTrue(appState.lineBoardsAsked.isEmpty, "and holds nothing back")
    }

    /// Issue 2093: a board the plugin pruned (404 "That board is gone"), or
    /// answered in a shape Conduit can't draw, is gone: not read again on
    /// every open, and its reply says a board was there.
    @MainActor
    func testALineBoardThePluginNoLongerHasIsGoneAndNotReadAgain() async throws {
        let suite = "line-boards-gone-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        var reads: [String] = []
        appState.lineBoardsReadOverride = { path in
            reads.append(path)
            if path.contains("cb-00000000901e") {
                throw DashboardTicketBridgeError.http(status: 404, detail: "That board is gone")
            }
            if path.contains("cb-000000005e0a") { throw DashboardTicketBridgeError.http(status: 503, detail: "busy") }
            return ["board": ["nothing": true]]
        }
        let ids = ["cb-00000000901e", "cb-000000005e0a", "cb-0000000000dd"]
        appState.loadLineBoards(ids)
        for _ in 0..<100 where appState.lineBoardsGone.count < 2 || appState.lineBoardsAsked.contains("cb-000000005e0a") {
            await Task.yield()
        }
        XCTAssertEqual(appState.lineBoardsGone, ["cb-00000000901e", "cb-0000000000dd"])
        XCTAssertFalse(appState.lineBoardsAsked.contains("cb-000000005e0a"), "a host in trouble is asked again")
        appState.loadLineBoards(ids)
        for _ in 0..<100 where reads.count < 4 { await Task.yield() }
        XCTAssertEqual(reads.count, 4, "only the board the host couldn't answer for is read again")
        XCTAssertFalse(AppState.lineBoardIsGone(URLError(.timedOut)))
        XCTAssertFalse(AppState.lineBoardIsGone(DashboardTicketBridgeError.http(
            status: 404, detail: DashboardTicketBridgeError.pluginRefusedDetail)),
                       "a profile that turned the plugin off reads again once it's back")
    }

    /// A table wider than its card fades the edge with columns past it, so
    /// it reads as one to scroll rather than one cut off (issue 4315).
    func testAWideTableFadesTheEdgeWithColumnsPastIt() {
        typealias Edges = RichTableCard.HiddenEdges
        XCTAssertEqual(Edges(offset: 0, visibleWidth: 320, contentWidth: 300), Edges(), "a table that fits fades nothing")
        let start = Edges(offset: 0, visibleWidth: 320, contentWidth: 900)
        XCTAssertFalse(start.leading)
        XCTAssertTrue(start.trailing, "more columns to the right")
        let middle = Edges(offset: 200, visibleWidth: 320, contentWidth: 900)
        XCTAssertTrue(middle.leading)
        XCTAssertTrue(middle.trailing)
        let end = Edges(offset: 580, visibleWidth: 320, contentWidth: 900)
        XCTAssertTrue(end.leading)
        XCTAssertFalse(end.trailing, "scrolled to the last column")
        XCTAssertFalse(Edges(offset: 579.5, visibleWidth: 320, contentWidth: 900).trailing, "within a point of the end")
    }

    func testATableSortsNumbersByValueWithBlanksLast() throws {
        let table = RichTable(columns: ["Company", "Revenue"], rows: [
            ["Acme", "$1.2M"], ["Globex", RichCardSchema.blankCell], ["Initech", "$950K"], ["Umbrella", "$3B"],
        ])
        XCTAssertTrue(table.isNumeric(1))
        XCTAssertFalse(table.isNumeric(0))
        XCTAssertEqual(table.sorted(by: 1, ascending: false).map { $0[0] }, ["Umbrella", "Acme", "Initech", "Globex"])
        XCTAssertEqual(table.sorted(by: 1, ascending: true).map { $0[0] }, ["Initech", "Acme", "Umbrella", "Globex"])
        XCTAssertEqual(table.sorted(by: 0, ascending: false).map { $0[0] }, ["Umbrella", "Initech", "Globex", "Acme"])
        XCTAssertEqual(RichTable.sortNumber("-4.5%"), -4.5)
        XCTAssertEqual(RichTable.sortNumber("1,250 kg"), 1250)
        XCTAssertNil(RichTable.sortNumber("n/a"))
        XCTAssertNil(RichTable.sortNumber("Nov 3, 2026"), "a date reads as text")
        XCTAssertNil(RichTable.sortNumber("2026-11-03"))
        XCTAssertEqual(RichTable.sortNumber("5 m"), 5)
        XCTAssertEqual(RichTable.sortNumber("€950K"), 950_000)
        XCTAssertEqual(RichTable.sortNumber("900KB"), 900_000)
        XCTAssertEqual(RichTable.sortNumber("512GB"), 512e9)
        XCTAssertEqual(RichTable.sortNumber("3TB"), 3e12)
        XCTAssertEqual(RichTable.sortNumber("$950m"), 950e6)
        XCTAssertEqual(RichTable.sortNumber("1.250,50 €"), 1250.5, "a decimal comma")
        XCTAssertEqual(RichTable.sortNumber("980,00 €"), 980)
        XCTAssertEqual(RichTable.sortNumber("1.250.000"), 1_250_000)
        XCTAssertEqual(RichTable.sortNumber("1,250,000.5"), 1_250_000.5)
        XCTAssertEqual(RichTable.sortNumber("4,5 %"), 4.5)
        XCTAssertEqual(RichTable.sortNumber("$2b"), 2e9)
        XCTAssertEqual(RichTable.sortNumber("512gb"), 512e9)
        XCTAssertEqual(RichTable.sortNumber("3tb"), 3e12)
        XCTAssertEqual(RichTable.sortNumber("3 kg"), 3)
        XCTAssertEqual(RichTable.sortNumber("-$4.5M"), -4.5e6)
        XCTAssertEqual(RichTable.sortNumber("($4.5M)"), -4.5e6)
        XCTAssertEqual(table.sorted(by: 5, ascending: true), table.rows, "a sort kept from a wider table changes nothing")
        XCTAssertFalse(table.isNumeric(5))
    }

    func testSmallCardsPairUpOnlyOnAWideWindow() throws {
        let callout = try card(["type": "callout", "callout": ["text": "Tip."]], id: 0)
        let progress = try card(["type": "progress", "progress": [["label": "Saved", "value": 1250, "goal": 5000]]], id: 1)
        let table = try card(["type": "table", "table": ["columns": ["A"], "rows": [["1"]]]], id: 2)
        let warning = try card(["type": "callout", "callout": ["text": "Closed Mondays.", "tone": "warning"]], id: 3)
        let wide = RichBoardLayout.rows([callout, progress, table, warning], wide: true)
        XCTAssertEqual(wide.map { $0.map(\.id) }, [[0, 1], [2], [3]])
        XCTAssertEqual(RichBoardLayout.rows([callout, progress], wide: false).map(\.count), [1, 1])
        XCTAssertEqual(progress.progress.first?.fraction, 0.25)
    }

    func testChecklistItemsKeepTheirGroupsInHermesOrder() throws {
        let list = try card(["type": "checklist", "checklist": [
            ["text": "Passport", "group": "Documents"], ["text": "Rain jacket", "group": "Clothes"],
            ["text": "Visa", "group": "Documents"], ["text": "Charger"],
        ]])
        let groups = RichChecklistCard.groups(list.checklist)
        XCTAssertEqual(groups.map(\.name), ["Documents", "Clothes", nil])
        XCTAssertEqual(groups.first?.items.map(\.text), ["Passport", "Visa"])
    }

    @MainActor
    func testChecklistTicksAreKeptByTheListsNameAndSurviveARelaunch() throws {
        let suite = "RichChecklistMemoryTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let list = try card(["type": "checklist", "title": "Iceland in June", "live": "Packing",
                             "checklist": [["text": "Rain jacket"], ["text": "Swimsuit"]]])
        let key = RichChecklistMemory.listKey(for: list)
        XCTAssertEqual(key, "packing", "the live name, as the plugin's list_key")
        XCTAssertEqual(RichChecklistMemory.listKey(for: try card(["type": "checklist", "title": "Moving House",
                                                                  "checklist": [["text": "Boxes"]]])), "moving house")

        let memory = RichChecklistMemory(defaults: defaults)
        memory.toggle("Swimsuit", card: list, key: key, context: nil)
        XCTAssertEqual(memory.ticked(scope: RichChecklistMemory.localScope, key: key), ["swimsuit"])
        XCTAssertEqual(RichChecklistMemory(defaults: defaults).ticked(scope: RichChecklistMemory.localScope, key: key),
                       ["swimsuit"], "kept on the phone")
        memory.toggle("swimsuit", card: list, key: key, context: nil)
        XCTAssertTrue(memory.ticked(scope: RichChecklistMemory.localScope, key: key).isEmpty, "ticks compare without case")
    }

    @MainActor
    func testAChatsChecklistTickIsSavedOnTheHostAndTheHostsTicksWin() async throws {
        let suite = "RichChecklistMemoryTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let list = try card(["type": "checklist", "title": "Packing",
                             "checklist": [["text": "Rain jacket"], ["text": "Swimsuit"]]])
        var saved: [[String: Any]] = []
        var host: [String: [String]] = ["packing": ["Rain jacket"]]
        let context = RichChecklistContext(
            scope: "work/s1", sessionIDs: ["s1", "r1"],
            read: { host },
            save: { body in
                saved.append(body)
                // The plugin applies one tick to its newest ticks.
                let change = body["change"] as? [String: Any]
                var done = Set((host["packing"] ?? []).map { $0.lowercased() })
                if let item = (change?["item"] as? String)?.lowercased() {
                    if change?["ticked"] as? Bool == true { done.insert(item) } else { done.remove(item) }
                }
                host["packing"] = (body["items"] as? [String] ?? []).filter { done.contains($0.lowercased()) }
                return host
            })
        let memory = RichChecklistMemory(defaults: defaults)
        await memory.refresh(context: context, key: "packing")
        XCTAssertEqual(memory.ticked(scope: "work/s1", key: "packing"), ["rain jacket"])

        memory.toggle("Swimsuit", card: list, key: "packing", context: context)
        for _ in 0..<50 where saved.isEmpty { await Task.yield() }
        XCTAssertEqual(saved.first?["change"] as? [String: AnyHashable], ["item": "Swimsuit", "ticked": true], "one tick at a time")
        XCTAssertEqual(saved.first?["sessions"] as? [String], ["s1", "r1"])
        XCTAssertEqual(memory.ticked(scope: "work/s1", key: "packing"), ["rain jacket", "swimsuit"])
        for _ in 0..<50 where memory.entries.values.contains(where: \.unsent) { await Task.yield() }
        XCTAssertFalse(memory.entries.values.contains(where: \.unsent), "saved on the host")

        // Two quick taps reach the host in order, the second after the first.
        memory.toggle("Swimsuit", card: list, key: "packing", context: context)
        memory.toggle("Swimsuit", card: list, key: "packing", context: context)
        for _ in 0..<100 where memory.entries.values.contains(where: \.unsent) { await Task.yield() }
        XCTAssertEqual(saved.suffix(2).map { $0["change"] as? [String: AnyHashable] },
                       [["item": "Swimsuit", "ticked": false], ["item": "Swimsuit", "ticked": true]])
        XCTAssertEqual(host["packing"], ["Rain jacket", "Swimsuit"])

        host["packing"] = []
        await memory.refresh(context: context, key: "packing")
        XCTAssertTrue(memory.ticked(scope: "work/s1", key: "packing").isEmpty, "another device unticked them")
        XCTAssertTrue(memory.ticked(scope: RichChecklistMemory.localScope, key: "packing").isEmpty, "a chat's ticks aren't the call screen's")
    }

    @MainActor
    func testARefusedChecklistSaveKeepsTheTickToSendLater() async throws {
        // #1745: after a dashboard switch the chat's saves are refused; the
        // tick stays unsent, in order, and goes when the chat is drawn on
        // its own dashboard again.
        let suite = "RichChecklistMemoryTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let list = try card(["type": "checklist", "title": "Packing",
                             "checklist": [["text": "Rain jacket"], ["text": "Swimsuit"]]])
        var refused = 0
        let elsewhere = RichChecklistContext(
            scope: "work/s1", sessionIDs: ["s1"],
            read: { refused += 1; throw DashboardTicketBridgeError.notReady },
            save: { _ in refused += 1; throw DashboardTicketBridgeError.notReady })
        let memory = RichChecklistMemory(defaults: defaults)
        memory.toggle("Swimsuit", card: list, key: "packing", context: elsewhere)
        memory.toggle("Rain jacket", card: list, key: "packing", context: elsewhere)
        for _ in 0..<50 where refused < 1 { await Task.yield() }
        for _ in 0..<20 { await Task.yield() }
        let entry = try XCTUnwrap(memory.entries.values.first)
        XCTAssertTrue(entry.unsent, "not saved anywhere")
        XCTAssertEqual(entry.changes, [RichChecklistMemory.Change(item: "Swimsuit", ticked: true),
                                       RichChecklistMemory.Change(item: "Rain jacket", ticked: true)])

        var saved: [[String: AnyHashable]] = []
        let home = RichChecklistContext(
            scope: "work/s1", sessionIDs: ["s1"],
            read: { [:] },
            save: { body in
                saved.append(body["change"] as? [String: AnyHashable] ?? [:])
                return ["packing": ["Rain jacket", "Swimsuit"]]
            })
        await memory.refresh(context: home, key: "packing")
        XCTAssertEqual(saved, [["item": "Swimsuit", "ticked": true], ["item": "Rain jacket", "ticked": true]])
        XCTAssertFalse(memory.entries.values.contains(where: \.unsent))
        XCTAssertEqual(memory.ticked(scope: "work/s1", key: "packing"), ["rain jacket", "swimsuit"])
    }

    @MainActor
    func testAnUnsentTickFollowsTheChatWhenItsIdsGrow() async throws {
        let suite = "RichChecklistMemoryTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let list = try card(["type": "checklist", "title": "Packing",
                             "checklist": [["text": "Rain jacket"], ["text": "Swimsuit"]]])
        var online = false
        var saved: [[String: Any]] = []
        var host: [String: [String]] = ["packing": ["Rain jacket"]]
        func context(_ profile: String, _ ids: [String]) -> RichChecklistContext {
            RichChecklistContext(
                scope: RichChecklistContext.scope(profile: profile, sessionIDs: ids), sessionIDs: ids,
                read: { host },
                save: { body in
                    guard online else { throw URLError(.notConnectedToInternet) }
                    saved.append(body)
                    let change = body["change"] as? [String: Any]
                    var done = Set((host["packing"] ?? []).map { $0.lowercased() })
                    if let item = (change?["item"] as? String)?.lowercased() {
                        if change?["ticked"] as? Bool == true { done.insert(item) } else { done.remove(item) }
                    }
                    host["packing"] = (body["items"] as? [String] ?? []).filter { done.contains($0.lowercased()) }
                    return host
                })
        }
        let before = context("work", ["r1"])
        let memory = RichChecklistMemory(defaults: defaults)
        await memory.refresh(context: before, key: "packing")
        memory.toggle("Swimsuit", card: list, key: "packing", context: before)
        for _ in 0..<50 { await Task.yield() }
        XCTAssertTrue(saved.isEmpty, "offline: the tick waits on the phone")
        // Another chat, and the same ids in another profile, keep their own.
        memory.toggle("Rain jacket", card: list, key: "packing", context: context("work", ["other"]))
        memory.toggle("Rain jacket", card: list, key: "packing", context: context("home", ["r1"]))
        for _ in 0..<50 { await Task.yield() }

        // The chat's durable id is confirmed: its scope grows.
        online = true
        let after = context("work", ["r1", "s1"])
        XCTAssertEqual(memory.ticked(scope: after.scope, key: "packing"), [], "not read yet")
        await memory.refresh(context: after, key: "packing")
        for _ in 0..<100 where memory.ticked(scope: after.scope, key: "packing").isEmpty
            || memory.entries.contains(where: { $0.key.hasPrefix(after.scope) && $0.value.unsent }) { await Task.yield() }
        XCTAssertEqual(saved.first?["change"] as? [String: AnyHashable], ["item": "Swimsuit", "ticked": true])
        XCTAssertEqual(saved.first?["sessions"] as? [String], ["r1", "s1"])
        XCTAssertEqual(host["packing"], ["Rain jacket", "Swimsuit"], "the tick reached the host")
        XCTAssertEqual(memory.ticked(scope: after.scope, key: "packing"), ["rain jacket", "swimsuit"], "and still shows")
        XCTAssertEqual(memory.ticked(scope: before.scope, key: "packing"), [], "nothing left under the old ids")
        XCTAssertEqual(memory.ticked(scope: context("work", ["other"]).scope, key: "packing"), ["rain jacket"])
        XCTAssertEqual(memory.ticked(scope: context("home", ["r1"]).scope, key: "packing"), ["rain jacket"])
    }

    @MainActor
    func testUnsentTicksFromTwoEarlierScopesGoInTheOrderMade() async throws {
        let suite = "RichChecklistMemoryTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let list = try card(["type": "checklist", "title": "Packing",
                             "checklist": [["text": "Rain jacket"], ["text": "Swimsuit"]]])
        var online = false
        var saved: [[String: AnyHashable]] = []
        func context(_ ids: [String]) -> RichChecklistContext {
            RichChecklistContext(
                scope: RichChecklistContext.scope(profile: "work", sessionIDs: ids), sessionIDs: ids,
                read: { [:] },
                save: { body in
                    guard online else { throw URLError(.notConnectedToInternet) }
                    saved.append(body["change"] as? [String: AnyHashable] ?? [:])
                    return [:]
                })
        }
        let memory = RichChecklistMemory(defaults: defaults)
        // The chat known by two ids not yet tied together, offline: a tick
        // under one, then the untick under the other.
        memory.toggle("Swimsuit", card: list, key: "packing", context: context(["r1"]))
        for _ in 0..<20 { await Task.yield() }
        memory.toggle("Swimsuit", card: list, key: "packing", context: context(["s1"]))
        memory.toggle("Swimsuit", card: list, key: "packing", context: context(["s1"]))
        for _ in 0..<20 { await Task.yield() }

        online = true
        let both = context(["r1", "s1"])
        await memory.refresh(context: both, key: "packing")
        XCTAssertEqual(saved, [["item": "Swimsuit", "ticked": true], ["item": "Swimsuit", "ticked": true],
                               ["item": "Swimsuit", "ticked": false]], "older ticks first, the last one made last")
        XCTAssertTrue(memory.ticked(scope: both.scope, key: "packing").isEmpty, "the last tick made shows")
        XCTAssertEqual(memory.entries.count, 1)
    }

    func testProgressNeedsAGoalAndAStopOpensInMaps() throws {
        XCTAssertNil(RichCard(normalized: ["type": "progress", "progress": [["label": "Saved", "value": 10, "goal": 0]]], id: 0))
        let saved = try XCTUnwrap(try card(["type": "progress", "progress": [
            ["label": "Saved", "value": 1250, "goal": 5000, "unit": "USD"]]]).progress.first)
        XCTAssertTrue(RichProgressCard.amount(saved).hasSuffix(" USD"))
        XCTAssertEqual(RichTimelineCard.mapsURL("Glacier Point, Yosemite")?.absoluteString,
                       "https://maps.apple.com/?q=Glacier%20Point,%20Yosemite")
    }

    func testARoomsBoardsGoUnderTheNextMessageTheirAgentPosts() throws {
        let callout: [String: Any] = ["cards": [["type": "callout", "callout": ["text": "Book early", "tone": "tip"]]],
                                      "markdown": "Book early"]
        let boards = RoomBoard.boards(["boards": [
            ["profile": "researcher", "at": 1_000, "board": callout],
            ["profile": "researcher", "at": 1_010, "board": callout],
            ["profile": "writer", "at": 1_020, "board": callout],
            ["profile": "researcher", "at": 5_000, "board": callout],
            ["profile": "nobody", "at": 1_000, "board": ["cards": [["type": "hologram"]]]],
        ]])
        XCTAssertEqual(boards.count, 4, "a board Conduit can't draw at all is left out")
        func message(_ seq: Int, _ profile: String, at: Double) -> GroupEvent {
            GroupEvent(roomID: "r", seq: seq, eventID: "e\(seq)", kind: "message.member",
                       actor: GroupActor(kind: "member", id: profile, profile: profile, displayName: nil, connectionID: nil),
                       authorityEpoch: nil, payload: ["text": .string("Here"), "thread_id": .string("main")], createdAt: at)
        }
        let events = [message(1, "researcher", at: 990), message(2, "researcher", at: 1_030), message(3, "writer", at: 1_040)]
        let placed = RoomBoard.placed(boards, in: events)
        XCTAssertNil(placed["e1"], "a message from before the board")
        XCTAssertEqual(placed["e2"]?.count, 2, "both of the turn's boards under its message")
        XCTAssertEqual(placed["e3"]?.count, 1)
        XCTAssertEqual(placed.values.map(\.count).reduce(0, +), 3, "a board whose message never came lands on none")
        XCTAssertTrue(RoomBoard.readPath(profile: "work", roomID: "room 1").hasSuffix("?profile=work&room_id=room%201"))
    }

    @MainActor
    func testAReplysBoardLineIsReadUnlessAConduitShowRowDrewIt() throws {
        // A conduit_show the model wrote out as text: the plugin showed it and
        // the reply holds the board's line (notifier leaked_calls.py).
        let written = ChatMessage(id: "a1", role: .assistant,
                                  content: "Here are the concepts.\n\n::conduit-board{id=\"cb-0000000000a1\"}",
                                  timestamp: "2026-11-09T16:00:00Z")
        XCTAssertEqual(LineBoards.ids(in: written.content), ["cb-0000000000a1"])
        XCTAssertEqual(LineBoards.ids(in: "::conduit-board{id=\"nope\"} and plain text"), [])
        // One in code, a quote or a table is an example, shown as written.
        let examples = "Like this:\n```\n::conduit-board{id=\"cb-0000000000c1\"}\n```\n"
            + "`::conduit-board{id=\"cb-0000000000c2\"}`\n> ::conduit-board{id=\"cb-0000000000c3\"}\n"
            + "| a | b |\n| --- | --- |\n| ::conduit-board{id=\"cb-0000000000c4\"} | x |"
        XCTAssertEqual(LineBoards.ids(in: examples), [])
        // Hermes Desktop's turn: its conduit_show row drew the board the line names.
        let desktopRow = ChatMessage(id: "t2", role: .tool, content: "", timestamp: "2026-11-09T16:01:00Z", tool: try boardTool(
            ["ok": true, "directive": "::conduit-board{id=\"cb-0000000000b2\"}", "cards": [["type": "callout",
             "callout": ["text": "Book early", "tone": "tip"]]], "markdown": "Book early"], id: "t2"))
        let desktopReply = ChatMessage(id: "a2", role: .assistant, content: "Done. ::conduit-board{id=\"cb-0000000000b2\"}",
                                       timestamp: "2026-11-09T16:01:01Z")
        XCTAssertEqual(LineBoards.waiting(in: [written, desktopRow, desktopReply]), ["a1": ["cb-0000000000a1"]])
        let board = try XCTUnwrap(LineBoards.board(["board": ["cards": [["type": "callout",
            "callout": ["text": "Book early", "tone": "tip"]]], "markdown": "Book early"]], id: "cb-0000000000a1"))
        XCTAssertEqual(board.cards.count, 1)
        XCTAssertNil(LineBoards.board(["board": ["cards": [["type": "hologram"]]]], id: "cb-0000000000a1"))
        XCTAssertTrue(LineBoards.readPath(profile: "work", id: "cb-0000000000a1")
            .hasSuffix("/boards/desktop?profile=work&id=cb-0000000000a1"))
        // A live card a later reply's board brought up to date shows there,
        // not on the row that drew it first.
        let liveRow = ChatMessage(id: "t0", role: .tool, content: "", timestamp: "2026-11-09T15:59:00Z", tool: try boardTool(
            ["ok": true, "cards": [["type": "callout", "live": "plan", "callout": ["text": "Draft", "tone": "tip"]]]], id: "t0"))
        let facts = ChatRowFacts(rows: [liveRow, written], isBusy: false)
        XCTAssertEqual(facts.latestLiveRows, ["plan": "t0"])
        let liveBoard = try XCTUnwrap(LineBoards.board(["board": ["cards": [["type": "callout", "live": "plan",
            "callout": ["text": "Final", "tone": "tip"]]]]], id: "cb-0000000000a1"))
        XCTAssertEqual(LineBoards.latestLiveRows(facts.latestLiveRows, order: facts.rowOrder, waiting: facts.lineBoardIDs,
                                                 boards: ["cb-0000000000a1": liveBoard]), ["plan": "a1"])
        // An earlier reply's board doesn't take it from a later row.
        let early = ChatRowFacts(rows: [written, liveRow], isBusy: false)
        XCTAssertEqual(LineBoards.latestLiveRows(early.latestLiveRows, order: early.rowOrder, waiting: early.lineBoardIDs,
                                                 boards: ["cb-0000000000a1": liveBoard]), ["plan": "t0"])
    }

    @MainActor
    func testAReplysLineTakesItsTurnsBoardFromTheConduitShowRow() throws {
        // Issue 3215: conduit_show's answer names its board's line, and a
        // reply that writes it draws the board there; the row draws nothing.
        let id = "cb-0000000000d1"
        let line = "::conduit-board{id=\"\(id)\"}"
        let ask = ChatMessage(id: "u1", role: .user, content: "Compare them", timestamp: "2026-11-25T09:00:00Z")
        let row = ChatMessage(id: "t1", role: .tool, content: "", timestamp: "2026-11-25T09:00:01Z", tool: try boardTool(
            ["ok": true, "directive": line, "next": ["More"], "markdown": "Book early",
             "cards": [["type": "callout", "callout": ["text": "Book early", "tone": "tip"]]]], id: "t1"))
        let reply = ChatMessage(id: "a1", role: .assistant, content: "First the plan.\n\n\(line)\n\nThen the rest.",
                                timestamp: "2026-11-25T09:00:02Z")
        let placement = LineBoards.placement(in: [ask, row, reply])
        XCTAssertEqual(placement.placed, ["a1": [id]])
        XCTAssertEqual(placement.rows, [id: "t1"])
        XCTAssertEqual(placement.hiddenRows, ["t1"])
        XCTAssertEqual(placement.shown[id]?.cards.count, 1)
        XCTAssertEqual(placement.waiting, [:], "the row holds the board: nothing to read from the host")

        // A reply without the line leaves the board at its row.
        let plain = ChatMessage(id: "a1", role: .assistant, content: "Here it is.", timestamp: "2026-11-25T09:00:02Z")
        XCTAssertEqual(LineBoards.placement(in: [ask, row, plain]), LineBoards.Placement())
        // So does a later turn's reply that names it again: the line shows
        // nothing, and the board isn't read from the host to be drawn twice.
        let later = LineBoards.placement(in: [
            ask, row, plain,
            ChatMessage(id: "u2", role: .user, content: "And?", timestamp: "2026-11-25T09:01:00Z"),
            ChatMessage(id: "a2", role: .assistant, content: "As before: \(line)", timestamp: "2026-11-25T09:01:01Z"),
        ])
        XCTAssertEqual(later, LineBoards.Placement())
        // The first reply of the turn to name it takes it.
        let twice = LineBoards.placement(in: [
            ask, row, reply,
            ChatMessage(id: "a3", role: .assistant, content: "Again \(line)", timestamp: "2026-11-25T09:00:03Z"),
        ])
        XCTAssertEqual(twice.placed, ["a1": [id]])
        XCTAssertEqual(twice.waiting, [:])
        // A steer between the board and the reply is part of the same turn.
        let steer = ChatMessage(id: "u3", role: .user, content: "Shorter", timestamp: "2026-11-25T09:00:01Z",
                                displayKind: ChatMessage.steerDisplayKind)
        XCTAssertEqual(LineBoards.placement(in: [ask, row, steer, reply]).placed, ["a1": [id]])
        XCTAssertEqual(RichBoard.followUpRow(in: [ask, row, steer, reply]), "t1", "its follow-ups still show")
        // So is a prompt queued while the turn ran, which Hermes stores
        // between the turn's prompt and its reply (issue 3266).
        var queued = ChatMessage(id: "u4", role: .user, content: "Then book it", timestamp: "2026-11-25T09:00:01Z")
        queued.isQueuedPrompt = true
        XCTAssertEqual(LineBoards.placement(in: [ask, row, queued, reply]).placed, ["a1": [id]])
        // Even if a progress note quotes the directive, only the answer can take it.
        var note = reply.withID("progress")
        note.historyCommentary = .init(sourceRowId: 42)
        XCTAssertEqual(LineBoards.placement(in: [ask, row, note, queued, reply]), placement)
        XCTAssertEqual(LineBoards.placement(in: [ask, row, queued, note, reply]), placement)
        // The turn still ends with its reply: the queued prompt's own turn,
        // which follows with no user row, can't take the earlier board.
        XCTAssertEqual(LineBoards.placement(in: [
            ask, row, queued, plain,
            ChatMessage(id: "a5", role: .assistant, content: "Booked. \(line)", timestamp: "2026-11-25T09:00:05Z"),
        ]), LineBoards.Placement())
        // A conduit_show row whose board can't be drawn drew none: the
        // reply's line is read from the host.
        let bare = ChatMessage(id: "t5", role: .tool, content: "", timestamp: "2026-11-25T09:00:01Z", tool: try boardTool(
            ["ok": true, "directive": line], id: "t5"))
        let undrawn = LineBoards.placement(in: [ask, bare, reply])
        XCTAssertEqual(undrawn.waiting, ["a1": [id]])
        XCTAssertEqual(undrawn.placed, ["a1": [id]])
        XCTAssertEqual(undrawn.shown, [:])
        // Worked out again only for other rows.
        let memo = LineBoards.PlacementMemo()
        XCTAssertEqual(memo.placement(in: [ask, row, reply]), placement)
        XCTAssertEqual(memo.placement(in: [ask, row, reply]), placement)
        XCTAssertEqual(memo.placement(in: [ask, row, plain]), LineBoards.Placement())

        // The rows: the reply draws the board and its follow-ups, by the row
        // it came from (a live card's place and the follow-ups go by it).
        var state = ChatRowState()
        state.placedBoardIDs = placement.placed
        state.shownBoards = placement.shown
        state.shownBoardRows = placement.rows
        XCTAssertEqual(state.placedBoards(in: "a1"), [id])
        XCTAssertEqual(state.placedBoard(id, reply: "a1")?.rowID, "t1")
        XCTAssertEqual(state.placedFollowUps(in: "a1"), [], "no follow-ups while a send can't go")
        state.followUpBoardRowID = "t1"
        XCTAssertEqual(state.placedFollowUps(in: "a1"), ["More"])
        // One read from the host draws as the reply's own row; one not read yet draws nothing.
        var waiting = ChatRowState()
        waiting.placedBoardIDs = ["a1": [id]]
        XCTAssertEqual(waiting.placedBoards(in: "a1"), [])
        waiting.lineBoards = [id: try XCTUnwrap(placement.shown[id])]
        XCTAssertEqual(waiting.placedBoard(id, reply: "a1")?.rowID, "a1")

        // The reply is cut where the line was.
        XCTAssertEqual(TranscriptDirectives.pieces(in: reply.content, placing: [id]),
                       [.text("First the plan."), .board(id), .text("Then the rest.")])
        XCTAssertEqual(TranscriptDirectives.pieces(in: reply.content, placing: []), [.text(reply.content)])
        XCTAssertEqual(TranscriptDirectives.pieces(in: line, placing: [id]), [.board(id)])
        // Words on the line stay before the board; a second line naming it,
        // and one naming a board that isn't placed, show nothing.
        let other = "::conduit-board{id=\"cb-0000000000d2\"}"
        XCTAssertEqual(TranscriptDirectives.pieces(in: "See \(line)\n\(other)\nmore\n\(line)", placing: [id]),
                       [.text("See"), .board(id), .text("\(other)\nmore\n\(line)")])
        XCTAssertEqual(TranscriptDirectives.pieces(in: "\(line)\n\(other)", placing: [id]), [.board(id)])
        // One in code, a quote or a table is an example: no cut.
        let examples = "```\n\(line)\n```\n> \(line)\n\n| a | b |\n| --- | --- |\n| \(line) | x |"
        XCTAssertEqual(TranscriptDirectives.pieces(in: examples, placing: [id]), [.text(examples)])
    }

    /// The chat kept beside the one on screen reads nothing from the host
    /// (issue 3266): a reply's line whose board a row of its own turn drew
    /// takes it, and one whose board only the host keeps places nothing, so
    /// the line shows no empty space.
    @MainActor
    func testTheChatBesideDrawsOnlyTheBoardsItsOwnRowsHold() throws {
        let suite = "BesideBoardsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let shownID = "cb-0000000000e1"
        let hostID = "cb-0000000000e2"
        let ask = ChatMessage(id: "u1", role: .user, content: "Compare them", timestamp: "2026-11-26T09:00:00Z")
        let row = ChatMessage(id: "t1", role: .tool, content: "", timestamp: "2026-11-26T09:00:01Z", tool: try boardTool(
            ["ok": true, "directive": "::conduit-board{id=\"\(shownID)\"}",
             "cards": [["type": "callout", "callout": ["text": "Book early", "tone": "tip"]]]], id: "t1"))
        let reply = ChatMessage(id: "a1", role: .assistant,
                                content: "::conduit-board{id=\"\(shownID)\"}\n\nAnd:\n\n::conduit-board{id=\"\(hostID)\"}",
                                timestamp: "2026-11-26T09:00:02Z")
        let placement = LineBoards.placement(in: [ask, row, reply])
        XCTAssertEqual(placement.placed, ["a1": [shownID, hostID]])
        XCTAssertEqual(placement.waiting, ["a1": [hostID]])

        let beside = ChatRowState.beside(appState, profile: "default", isBusy: false, boards: placement)
        XCTAssertEqual(beside.placedBoardIDs, ["a1": [shownID]], "only the board its own row holds")
        XCTAssertEqual(beside.shownBoardRows, [shownID: "t1"])
        XCTAssertEqual(beside.placedBoards(in: "a1"), [shownID])
        XCTAssertEqual(beside.placedBoard(shownID, reply: "a1")?.rowID, "t1")
        XCTAssertNil(beside.placedBoard(hostID, reply: "a1"))
        XCTAssertTrue(beside.lineBoards.isEmpty, "nothing read from the host beside")

        // A reply whose lines name only host boards places nothing at all.
        let hostOnly = LineBoards.Placement(placed: ["a1": [hostID]], waiting: ["a1": [hostID]])
        XCTAssertEqual(ChatRowState.beside(appState, profile: "default", isBusy: false, boards: hostOnly).placedBoardIDs, [:])
    }
}
