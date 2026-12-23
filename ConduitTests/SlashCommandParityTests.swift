import XCTest
@testable import Conduit

/// Slash-command parity with Hermes (#1078 follow-up): the live
/// `commands.catalog` list without the commands Hermes refuses for Conduit,
/// the subcommand words that complete an argument, and the refusal note.
/// An extension so the smoke run picks it up with its class.
extension ComposerDraftStoreTests {
    private static let catalog: AnyCodable = .object([
        "categories": .array([
            .object([
                "name": .string("Session"),
                "pairs": .array([
                    .array([.string("/steer"), .string("Inject a message after the next tool call")]),
                    .array([.string("/undo"), .string("Back up N user turns")]),
                    .array([.string("/save"), .string("Export the current conversation")]),
                    .array([.string("/goal"), .string("Set a standing goal")]),
                    .array([.string("/pause"), .string("Pause new work globally")]),
                    .array([.string("/backup"), .string("State snapshots and profile archives")]),
                    .array([.string("/mcp"), .string("Manage MCP servers and tools interactively")]),
                    .array([.string("/mute"), .string("Silence this chat")])
                ])
            ]),
            .object([
                "name": .string("Configuration"),
                "pairs": .array([
                    .array([.string("/fast"), .string("Fast mode")]),
                    .array([.string("/skin"), .string("Show or change the display skin")])
                ])
            ])
        ]),
        "canon": .object(["/s": .string("/steer"), "/steer": .string("/steer")]),
        "sub": .object([
            "/fast": .array([.string("normal"), .string("fast"), .string("ultrafast")]),
            "/skills": .array([.string("search"), .string("install"), .string("pending")]),
            "/queue": .array([.string("list"), .string("add")]),
            "/skin": .array([.string("dark")])
        ]),
        "commands": .object([
            "/skills": .object(["desktop_subcommands": .array([.string("pending")])])
        ])
    ])

    func testCatalogLeavesOutCommandsHermesRefusesForConduit() {
        let names = Set(AppState.normalizedSlashCatalog(Self.catalog).map(\.name))
        XCTAssertTrue(names.isSuperset(of: ["steer", "goal", "fast", "stop", "queue", "undo", "agents", "pause"]))
        XCTAssertTrue(names.isDisjoint(with: ["save", "skin", "tools", "backup", "mcp", "mute"]))
        XCTAssertEqual(
            AppState.normalizedSlashCatalog(Self.catalog).first { $0.name == "steer" }?.aliases,
            ["s"]
        )
    }

    /// The user's own quick commands come in the catalog's "User commands"
    /// category. One named like a command Hermes refuses for Conduit
    /// (`/update`, `/save`) is still the user's command and stays listed;
    /// the same name outside that category stays hidden (issue 4142).
    func testQuickCommandsNamedLikeAHiddenCommandStayListed() {
        let catalog: AnyCodable = .object([
            "categories": .array([
                .object([
                    "name": .string("Session"),
                    "pairs": .array([
                        .array([.string("/update"), .string("Update Hermes")]),
                        .array([.string("/steer"), .string("Inject a message after the next tool call")])
                    ])
                ]),
                .object([
                    "name": .string("User commands"),
                    "pairs": .array([
                        .array([.string("/deploy-check"), .string("Run the deploy check")]),
                        .array([.string("/update"), .string("alias → /deploy-check")]),
                        .array([.string("/save"), .string("exec: ./save.sh")])
                    ])
                ])
            ]),
            "pairs": .array([
                .array([.string("/update"), .string("Update Hermes")]),
                .array([.string("/deploy-check"), .string("Run the deploy check")]),
                .array([.string("/save"), .string("exec: ./save.sh")]),
                .array([.string("/backup"), .string("State snapshots")])
            ])
        ])
        let commands = AppState.normalizedSlashCatalog(catalog)
        let names = Set(commands.map(\.name))
        XCTAssertTrue(names.isSuperset(of: ["deploy-check", "update", "save", "steer"]))
        XCTAssertFalse(names.contains("backup"), "A hidden name outside User commands stays hidden")
        XCTAssertEqual(commands.first { $0.name == "update" }?.description, "alias → /deploy-check")
        XCTAssertEqual(commands.first { $0.name == "update" }?.category, "User commands")
        XCTAssertEqual(commands.first { $0.name == "deploy-check" }?.category, "User commands")
    }

    func testBuiltInsOfferOnlyCommandsConduitCanRun() {
        for command in AppState.builtInSlashCommands {
            XCTAssertFalse(
                AppState.slashCommandsWithoutConduitRoute.contains(command.name),
                "/\(command.name) is listed but Hermes refuses it for Conduit"
            )
        }
    }

    func testSubcommandsComeFromTheCatalogNarrowedForClients() {
        let map = AppState.slashSubcommandMap(Self.catalog)
        XCTAssertEqual(map["fast"], ["normal", "fast", "ultrafast"])
        XCTAssertEqual(map["skills"], ["pending"], "desktop_subcommands narrows the words a client may send")
        XCTAssertEqual(map["queue"], ["list", "add"], "Conduit runs Hermes' /queue words itself")
        XCTAssertNil(map["skin"], "A command Conduit can't run offers no words")
    }

    /// `/queue` reads its words as Hermes' own clients do (ui-tui
    /// queueSlash.ts): a bare `/queue` lists, the management verbs take a
    /// number, and anything else is a message to queue.
    func testQueueWordsReadAsHermesReadsThem() {
        typealias Plan = AppState.QueueSlashPlan
        let read = { AppState.steerOrQueueMessage(name: "queue", argument: $0) }
        XCTAssertEqual(read(""), .queue(.list))
        XCTAssertEqual(read("list"), .queue(.list))
        XCTAssertEqual(AppState.steerOrQueueMessage(name: "q", argument: "ls"), .queue(.list))
        XCTAssertEqual(read("clear"), .queue(.clear))
        XCTAssertEqual(read("rm 2"), .queue(.remove(2)))
        XCTAssertEqual(read("pop 1"), .queue(.remove(1)))
        XCTAssertEqual(read("edit 1 the new words"), .queue(.edit(1, "the new words")))
        XCTAssertEqual(read("move 1 3"), .queue(.move(1, 3)))
        if case .queue(.usage(let usage)) = read("rm") { XCTAssertTrue(usage.hasPrefix("Usage: /queue rm")) } else { XCTFail("rm alone is its usage") }
        if case .queue(.usage(let usage)) = read("edit 2") { XCTAssertTrue(usage.hasPrefix("Usage: /queue edit")) } else { XCTFail("edit without words is its usage") }
        if case .queue(.usage(let usage)) = read("add") { XCTAssertTrue(usage.hasPrefix("Usage: /queue [add] <message>.")) } else { XCTFail("add alone is its usage") }
        // A verb whose argument isn't a number, or any other word, is a message.
        XCTAssertEqual(read("add Next thing"), .message("Next thing"))
        XCTAssertEqual(read("list the files"), .message("list the files"))
        XCTAssertEqual(read("rm the old logs"), .message("rm the old logs"))
        XCTAssertEqual(read("Clear the backlog"), .message("Clear the backlog"))
        XCTAssertEqual(read("/compact"), .message("/compact"))
        XCTAssertEqual(AppState.steerOrQueueMessage(name: "s", argument: "keep it short"), .message("keep it short"))
    }

    func testArgumentSuggestionsCompleteTheFirstWord() {
        let commands = AppState.normalizedSlashCatalog(Self.catalog)
        let subs = AppState.slashSubcommandMap(Self.catalog)

        XCTAssertEqual(
            ComposerBar.slashArgumentSuggestions(for: "/fast ul", commands: commands, subcommands: subs).map(\.name),
            ["fast ultrafast"]
        )
        XCTAssertEqual(
            ComposerBar.slashArgumentSuggestions(for: "/fast ", commands: commands, subcommands: subs).map(\.name),
            ["fast normal", "fast fast", "fast ultrafast"]
        )
        XCTAssertTrue(
            ComposerBar.slashArgumentSuggestions(for: "/fast ultrafast", commands: commands, subcommands: subs).isEmpty,
            "A finished word needs no suggestion"
        )
        XCTAssertTrue(
            ComposerBar.slashArgumentSuggestions(for: "/fast fast now", commands: commands, subcommands: subs).isEmpty,
            "Only the first argument word completes"
        )
        XCTAssertEqual(
            ComposerBar.slashArgumentSuggestions(for: "/fast  ul", commands: commands, subcommands: subs).map(\.name),
            ["fast ultrafast"],
            "Extra spaces before the word still complete it"
        )
        XCTAssertTrue(ComposerBar.shouldShowSlashSuggestions(for: "/fast u", isProgrammaticDraftRestore: false))
        XCTAssertNil(ComposerBar.slashArgumentQuery(in: "/fast\nu"))
    }

    func testReloadCommandsAreOfferedSinceConduitRunsThem() {
        let catalog: AnyCodable = .object([
            "categories": .array([
                .object([
                    "name": .string("Tools & Skills"),
                    "pairs": .array([
                        .array([.string("/reload"), .string("Reload .env variables")]),
                        .array([.string("/reload-mcp"), .string("Reload MCP servers from config")]),
                        .array([.string("/reload-skills"), .string("Re-scan skills")])
                    ])
                ])
            ]),
            "canon": .object(["/reload_mcp": .string("/reload-mcp"), "/reload_skills": .string("/reload-skills")])
        ])
        let commands = AppState.normalizedSlashCatalog(catalog)
        XCTAssertEqual(Set(commands.map(\.name)).intersection(["reload", "reload-mcp", "reload-skills"]), ["reload-mcp", "reload-skills"])
        XCTAssertEqual(commands.first { $0.name == "reload-mcp" }?.aliases, ["reload_mcp"])
        XCTAssertTrue(AppState.builtInSlashCommands.contains { $0.name == "reload-skills" })

        let subs = AppState.slashSubcommandMap(catalog)
        XCTAssertEqual(subs["reload-mcp"], ["now", "always"])
        XCTAssertEqual(
            ComposerBar.slashArgumentSuggestions(for: "/reload-mcp n", commands: commands, subcommands: subs).map(\.name),
            ["reload-mcp now"]
        )
        XCTAssertEqual(AppState.slashSubcommandMap(Self.catalog)["fast"], ["normal", "fast", "ultrafast"], "Hermes' words stand")
    }

    func testMCPReloadNoteSaysHowToGoAhead() {
        XCTAssertEqual(
            AppState.mcpReloadNote(MCPReloadOutcome(needsConfirmation: true, message: "Reloading MCP refreshes every chat of this profile.")),
            "Reloading MCP refreshes every chat of this profile.\nSend /reload-mcp now to reload."
        )
        let dashboard = "⚠️  /reload-mcp invalidates the prompt cache. Reply `/reload-mcp now` to proceed."
        XCTAssertEqual(AppState.mcpReloadNote(MCPReloadOutcome(needsConfirmation: true, message: dashboard)), dashboard)
        // Hermes 0.23.6's dashboard says `/reload mcp now`, which Conduit runs too.
        let renamed = "⚠️  /reload mcp invalidates the prompt cache. Reply `/reload mcp now` to proceed."
        XCTAssertEqual(AppState.mcpReloadNote(MCPReloadOutcome(needsConfirmation: true, message: renamed)), renamed)
        XCTAssertEqual(AppState.mcpReloadNote(MCPReloadOutcome(needsConfirmation: true, message: nil)), "Send /reload-mcp now to reload.")
        XCTAssertEqual(AppState.mcpReloadNote(MCPReloadOutcome(needsConfirmation: false, message: nil)), "MCP servers reloaded.")
        // The listener holds back a chat's change while its reply runs (desktop issue 987).
        XCTAssertEqual(
            AppState.mcpReloadNote(MCPReloadOutcome(from: .object(["status": .string("reloaded"), "session": .string("busy")]))),
            "MCP servers reloaded. This chat takes the change once its reply finishes."
        )
        XCTAssertEqual(
            AppState.mcpReloadNote(MCPReloadOutcome(from: .object([
                "status": .string("reloaded"),
                "message": .string("MCP servers reconciled (no server changes)")
            ]))),
            "MCP servers reconciled (no server changes)"
        )
    }

    /// One read of "this draft is a slash command" for the chat and the
    /// room (issue 3669): leading spaces and newlines aside, a `/` first.
    /// The chat's command read stays stricter: `/fast arg` suggests by its
    /// argument, not as a command name.
    func testSlashCommandReadIsSharedByTheChatAndTheRoom() {
        XCTAssertTrue(ComposerBar.readsAsSlashCommand("/fast"))
        XCTAssertTrue(ComposerBar.readsAsSlashCommand("  /fast"))
        XCTAssertTrue(ComposerBar.readsAsSlashCommand("\n\t/fast arg"))
        XCTAssertTrue(ComposerBar.readsAsSlashCommand("/"))
        XCTAssertFalse(ComposerBar.readsAsSlashCommand("fast /now"))
        XCTAssertFalse(ComposerBar.readsAsSlashCommand(""))
        XCTAssertFalse(ComposerBar.readsAsSlashCommand("   "))
        XCTAssertTrue(ComposerBar.shouldShowSlashSuggestions(for: "  /fa", isProgrammaticDraftRestore: false))
        XCTAssertFalse(ComposerBar.shouldShowSlashSuggestions(for: "/fast arg more", isProgrammaticDraftRestore: false))
        XCTAssertFalse(ComposerBar.shouldShowSlashSuggestions(for: "/fa", isProgrammaticDraftRestore: true))
    }

    /// The room's slash note shows only while the room would take the
    /// draft, and reads leading spaces the chat's way (issues 3657, 3669).
    func testRoomSlashNoteFollowsTheRoomGateAndLeadingSpaces() {
        XCTAssertTrue(GroupRoomComposer.showsSlashNote(draft: "/help", roomAccepts: true))
        XCTAssertTrue(GroupRoomComposer.showsSlashNote(draft: "  \n/help me", roomAccepts: true))
        XCTAssertFalse(GroupRoomComposer.showsSlashNote(draft: "help /me", roomAccepts: true))
        XCTAssertFalse(GroupRoomComposer.showsSlashNote(draft: "/help", roomAccepts: false))

        func accepts(
            sendInFlight: Bool = false, pending: Bool = false, isCopy: Bool = false,
            copyTakesPosts: Bool = false, hostSends: Bool = true, isDisbanded: Bool? = false,
            showsSavedCopy: Bool = false
        ) -> Bool {
            GroupRoomComposer.roomAccepts(
                sendInFlight: sendInFlight, hasPendingMessage: pending, isCopy: isCopy,
                copyTakesPosts: copyTakesPosts, hostSends: hostSends, isDisbanded: isDisbanded,
                showsSavedCopy: showsSavedCopy
            )
        }
        XCTAssertTrue(accepts())
        XCTAssertFalse(accepts(sendInFlight: true), "a send in flight holds the composer")
        XCTAssertFalse(accepts(pending: true), "a pending message owns the composer")
        XCTAssertFalse(accepts(hostSends: false), "no groups.send on this plugin")
        XCTAssertFalse(accepts(isDisbanded: true))
        XCTAssertFalse(accepts(isDisbanded: nil), "no room showing")
        XCTAssertTrue(accepts(isCopy: true, copyTakesPosts: true, hostSends: false, isDisbanded: nil), "a copy follows its host")
        XCTAssertFalse(accepts(isCopy: true, copyTakesPosts: false))
        XCTAssertFalse(accepts(showsSavedCopy: true), "nothing goes from the phone's saved copy")
        XCTAssertFalse(accepts(isCopy: true, copyTakesPosts: true, showsSavedCopy: true))
    }

    func testMCPReloadThatLeftServersOutNamesThem() {
        // A reload that applied can still leave servers out (issue 3695).
        XCTAssertEqual(
            AppState.mcpReloadNote(MCPReloadOutcome(from: .object([
                "status": .string("reloaded"),
                "unavailable": .array([.string("airtable"), .string(" notion "), .string("")])
            ]))),
            "MCP servers reloaded.\nThese MCP servers didn't connect: airtable, notion"
        )
        XCTAssertEqual(
            AppState.mcpReloadNote(MCPReloadOutcome(from: .object([
                "status": .string("reloaded"),
                "session": .string("busy"),
                "unavailable": .array([.string("airtable")])
            ]))),
            "MCP servers reloaded. This chat takes the change once its reply finishes.\nThese MCP servers didn't connect: airtable"
        )
        XCTAssertEqual(
            AppState.mcpReloadNote(MCPReloadOutcome(from: .object([
                "status": .string("reloaded"),
                "message": .string("MCP servers reloaded (1 changed)"),
                "unavailable": .array([.string("airtable")])
            ]))),
            "MCP servers reloaded (1 changed)\nThese MCP servers didn't connect: airtable"
        )
        XCTAssertEqual(
            AppState.mcpReloadNote(MCPReloadOutcome(from: .object([
                "status": .string("reloaded"),
                "unavailable": .array([])
            ]))),
            "MCP servers reloaded."
        )
    }

    func testMCPReloadThatConnectedNothingNamesTheServers() {
        let refusal = RpcError(
            code: 4001,
            message: "mcp_servers_unavailable",
            reason: "mcp_servers_unavailable",
            detail: "did not connect: airtable, notion"
        )
        XCTAssertEqual(
            AppState.mcpReloadFailureNote(refusal),
            "Nothing reloaded: these MCP servers didn't connect: airtable, notion"
        )
        XCTAssertEqual(
            AppState.mcpReloadFailureNote(RpcError(code: 4009, message: "session busy")),
            "⚠️ Command failed: session busy"
        )
    }

    func testRefusedCommandSaysSoWithHermesHint() {
        let refusal = RpcError(
            code: 4001,
            message: "unsupported_command",
            reason: "unsupported_command",
            detail: "Run `hermes profile export [name] -o <file>` in a terminal."
        )
        XCTAssertEqual(
            AppState.slashFailureNote(command: "export", error: refusal),
            "Hermes doesn't run /export for Conduit chats.\nRun `hermes profile export [name] -o <file>` in a terminal."
        )
        XCTAssertEqual(
            AppState.slashFailureNote(command: "save", error: RpcError(code: 4001, message: "unsupported_command", reason: "unsupported_command")),
            "Hermes doesn't run /save for Conduit chats."
        )
        XCTAssertEqual(
            AppState.slashFailureNote(command: "status", error: RpcError(code: 4009, message: "session busy")),
            "⚠️ Command failed: session busy"
        )
    }

    func testRewindSnapshotKeepsOnlyTurnsAPersonTyped() {
        let resume: [String: AnyCodable] = [
            "revision": .number(9),
            "execution_generation": .number(3),
            "messages": .array([
                .object(["role": .string("user"), "row_id": .number(1), "content": .string("hello")]),
                .object(["role": .string("assistant"), "row_id": .number(2), "content": .string("hi")]),
                .object(["role": .string("user"), "row_id": .number(3), "content": .string("old"), "archived": .bool(true)]),
                .object(["role": .string("user"), "row_id": .number(4), "content": .string("ping"), "display_kind": .string("process_complete")]),
                .object(["role": .string("user"), "row_id": .number(5), "content": .string("go left"), "display_kind": .string("steer")]),
                .object(["role": .string("user"), "content": .string("not saved yet")]),
                .object(["role": .string("user"), "row_id": .number(6), "content": .array([
                    .object(["type": .string("text"), "text": .string("look")]),
                    .object(["type": .string("image_url"), "image_url": .object([:])])
                ])]),
                .object(["role": .string("user"), "row_id": .number(7), "content": .string("summary"), "_compressed_summary": .bool(true)]),
                // Notes a compaction's projection handed back untyped
                // (their row carried the summary): nobody typed them.
                .object(["role": .string("user"), "row_id": .number(8),
                         "content": .string("[Cron job \"Backups\" report: shown in the chat, no reply asked for]\n\nAll green"),
                         "display_metadata": .object(["completion_note": .array([.string("cron:1")])])]),
                .object(["role": .string("user"), "row_id": .number(9), "content": .string("Agent finished"),
                         "display_metadata": .object(["completion_admission": .string("a1")])]),
                // A null admission is no stamp, and a report the user
                // pasted as their own message is their turn.
                .object(["role": .string("user"), "row_id": .number(10), "content": .string("mine"),
                         "display_metadata": .object(["completion_admission": .null])]),
                .object(["role": .string("user"), "row_id": .number(11),
                         "content": .string("[Cron job \"Backups\" report: shown in the chat, no reply asked for]\n\nlook at this")])
            ])
        ]
        let snapshot = SessionRewindSnapshot(resume: resume)
        XCTAssertEqual(snapshot.turns.map(\.rowID), [1, 5, 6, 10, 11])
        XCTAssertEqual(snapshot.turns.map(\.text), [
            "hello", "go left", nil, "mine",
            "[Cron job \"Backups\" report: shown in the chat, no reply asked for]\n\nlook at this"
        ])
        XCTAssertEqual(snapshot.revision, 9)
        XCTAssertEqual(snapshot.generation, 3)
    }

    func testRewindReceiptReadsTheRewoundTurn() {
        let receipt = SessionRewindReceipt(result: .object([
            "status": .string("applied"),
            "rewound_count": .number(4),
            "target_message": .object(["content": .array([.object(["type": .string("text"), "text": .string("redo this")])])])
        ]))
        XCTAssertEqual(receipt, SessionRewindReceipt(rewoundCount: 4, text: "redo this"))
        XCTAssertEqual(
            SessionRewindReceipt(result: .object(["status": .string("nothing"), "rewound_count": .number(0)])).rewoundCount,
            0
        )
        XCTAssertEqual(
            SessionRewindReceipt(result: .object(["status": .string("applied")])).rewoundCount,
            1,
            "An applied rewind without its count still took the target back"
        )
        XCTAssertNil(SessionRewindSnapshot.text(of: .array([])), "No parts is not a text turn")
        // A stored picture turn held more than text; a text turn's words
        // come back without any recalled memory left in them.
        XCTAssertNil(SessionRewindSnapshot.text(of: .string(
            "look\n[screenshot]\n<memory-context>\n[System note: recalled]\n</memory-context>\n\nA plugin note."
        )))
        // So did a clip turn: /retry and /undo never take Hermes' hint
        // lines for the person's words.
        XCTAssertNil(SessionRewindSnapshot.text(of: .string(
            "[Audio attached at: /root/.hermes/media/song.mp3 | 0:42]\nWhat is this song?"
        )))
        XCTAssertNil(SessionRewindSnapshot.text(of: .string(
            "[The user attached an audio file at: /root/.hermes/media/song.mp3]\nWhat is this song?"
        )))
        XCTAssertNil(SessionRewindSnapshot.text(of: .string(
            "Look\n[Video frames from /root/.hermes/media/clip_walk.mov | 32 frames]"
        )), "a frame group alone is Hermes' too")
        XCTAssertNil(SessionRewindSnapshot.text(of: .string(
            "Listen\n[audio omitted: not kept in saved history]"
        )), "so is the soundtrack's marker alone")
        // A parts row's text parts get the same check (#4698's review).
        XCTAssertNil(SessionRewindSnapshot.text(of: .array([
            .object(["type": .string("text"), "text": .string("Listen")]),
            .object(["type": .string("text"), "text": .string("[audio omitted: not kept in saved history]")]),
        ])))
        XCTAssertTrue(MessageNormalizer.holdsClipLines("Look\n[Video frames from /root/.hermes/media/clip.mov | 32 frames]"),
                      "a row like this one offers no Edit and resend")
        XCTAssertFalse(MessageNormalizer.holdsClipLines("Look at this"))
        XCTAssertEqual(
            SessionRewindSnapshot.text(of: .string("redo this\n\n<memory-context>\nrecalled\n</memory-context>")),
            "redo this"
        )
    }

    func testDashboardUndoAnswerReadsAsARewindOnlyWhenItIsAPrefill() {
        XCTAssertEqual(
            SessionRewindReceipt(undoPrefill: .object([
                "type": .string("prefill"),
                "message": .string("two"),
                "notice": .string("↶ Undid 2 turns (4 message(s)). Edit and resubmit, or send a new message.")
            ])),
            SessionRewindReceipt(rewoundCount: 4, text: "two")
        )
        XCTAssertEqual(
            SessionRewindReceipt(undoPrefill: .object([
                "type": .string("prefill"),
                "message": .string("[Audio attached at: /root/.hermes/media/song.mp3 | 0:42]\nWhat is this song?"),
                "notice": .string("↶ Undid 1 turn (2 message(s)).")
            ])),
            SessionRewindReceipt(rewoundCount: 2, text: nil),
            "a clip turn's prefill is Hermes' lines, never put back as the person's words"
        )
        XCTAssertEqual(
            SessionRewindReceipt(undoPrefill: .object(["type": .string("exec"), "output": .string("done")])),
            SessionRewindReceipt(rewoundCount: 0, text: nil),
            "an answer that isn't /undo's prefill took nothing back Conduit can tell"
        )
        XCTAssertEqual(
            SessionRewindSnapshot(resume: ["session_id": .string("4c124a08"), "messages": .array([])]).runtimeSessionID,
            "4c124a08"
        )
    }

    func testRewindRefusalsReadAsWords() {
        XCTAssertEqual(
            AppState.rewindFailureNote(command: "undo", error: RpcError(code: 4009, message: "session_busy", reason: "session_busy")),
            "Wait for the reply to finish, or /stop it, then try again."
        )
        XCTAssertEqual(
            AppState.rewindFailureNote(command: "undo", error: RpcError(
                code: 4002,
                message: "invalid_params",
                reason: "invalid_params",
                detail: "compacted: target user message was summarized when the session was compressed"
            )),
            "That message was summarized when the chat was compressed, so it can't be taken back."
        )
        XCTAssertEqual(
            AppState.rewindFailureNote(command: "retry", error: RpcError(code: 4009, message: "session busy")),
            "⚠️ Command failed: session busy"
        )
    }

    func testRpcErrorReadsDetail() throws {
        let data = Data(#"{"code":4001,"message":"unsupported_command","data":{"reason":"unsupported_command","detail":"Use the app."}}"#.utf8)
        let error = try JSONDecoder().decode(RpcError.self, from: data)
        XCTAssertEqual(error.reason, "unsupported_command")
        XCTAssertEqual(error.detail, "Use the app.")
    }
}
