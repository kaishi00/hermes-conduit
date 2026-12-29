import XCTest
@testable import Conduit

/// Regression coverage for the dedicated `/compress` path: `session.compress`
/// with its LLM-scale timeout, upstream response semantics (pending /
/// lock-held / aborted / transcript adoption), the legacy `slash.exec`
/// fallback for gateways missing the method, and the stale-completion guards.
/// Also pins the generic `slash.exec` → `command.dispatch` fallback that the
/// legacy compression route shares with every other gateway command.
@MainActor
final class AppStateSessionCompressTests: XCTestCase {
    func testHermesRefusingASecondCompressionReadsAsAlreadyRunning() {
        XCTAssertTrue(AppState.isCompressionAlreadyRunning(
            RpcError(code: 4009, message: "session busy — a /compress is running; run /compress when it finishes.")
        ))
        XCTAssertFalse(AppState.isCompressionAlreadyRunning(
            RpcError(code: 4009, message: "session busy — /interrupt the current turn before /compress")
        ))
        XCTAssertFalse(AppState.isCompressionAlreadyRunning(RpcError(code: 4009, message: "session busy")))
    }


    // MARK: - Routing

    func testCompressRoutesToDedicatedRPCAndAdoptsTranscript() async throws {
        let recorder = SlashCallRecorder()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            executeSlash: { _, _, _ in
                recorder.recordSlashExec()
                return .object(["type": .string("exec"), "output": .string("should not run")])
            },
            compressSession: { _, sessionID, focusTopic in
                recorder.recordCompress(sessionID: sessionID, focusTopic: focusTopic)
                return Self.compressedResult()
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        let submitted = await harness.appState.submitComposer(text: "/compress")
        XCTAssertTrue(submitted)
        XCTAssertEqual(recorder.compressCalls.count, 1, "/compress must use the dedicated session.compress RPC")
        XCTAssertEqual(recorder.compressCalls.first?.sessionID, "composer-origin")
        XCTAssertNil(recorder.compressCalls.first?.focusTopic)
        XCTAssertEqual(recorder.slashExecCount, 0, "A supported compression must not ride slash.exec")
        XCTAssertEqual(recorder.dispatchCount, 0)

        // The post-compress transcript replaces the local rows immediately,
        // followed by the summary record.
        let roles = harness.appState.messages.map { $0.role }
        XCTAssertEqual(roles.first, .user)
        XCTAssertEqual(harness.appState.messages.first?.content, "Summary carrier")
        XCTAssertEqual(harness.appState.messages.dropFirst().first?.content, "Tail answer")
        XCTAssertEqual(roles.last, .system, "The compression summary lands as the slash-output record")
        XCTAssertEqual(harness.appState.messages.last?.content, "Compressed 13 → 4 messages")
        XCTAssertTrue(harness.appState.compressingSessionIDs.isEmpty)
    }

    /// The compressed transcript holds only Hermes' rows. The chat's own
    /// notes, which Hermes never stores, stay: here the row they followed
    /// was compressed away, so they go by its time, above the summary and
    /// the newer turns rather than after them (issue 4306).
    func testCompressionKeepsTheChatsLocalNotes() async throws {
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            compressSession: { _, _, _ in Self.compressedResult() }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id
        harness.appState.messages = [
            ChatMessage(id: "m1", role: .user, content: "Old question", timestamp: "2026-09-13T07:00:00Z")
        ]
        harness.appState.handleStreamEvent(.sideAgentComplete(
            sessionId: origin.id, kind: .btw, taskId: "btw_1", text: "Ship on Friday.", question: "what did we decide?"))

        _ = await harness.appState.submitComposer(text: "/compress")

        XCTAssertEqual(harness.appState.messages.map(\.content), [
            "[btw \"what did we decide?\"]\nShip on Friday.",
            "Summary carrier",
            "Tail answer",
            "Compressed 13 → 4 messages"
        ])
    }

    /// Issue 3262 (from #3259): the compressed transcript isn't the
    /// history the paging window described, so a call card from before its
    /// rows isn't held back for an older page: every card of the chat
    /// shows, a call before the rows at the top.
    func testCompressionKeepsEveryCallCardOfTheChat() async throws {
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            compressSession: { _, _, _ in Self.compressedResult() }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id
        func call(_ id: String, at time: String) throws -> VoiceCallChatLink {
            let start = try XCTUnwrap(ISO8601DateFormatter().date(from: time))
            return VoiceCallChatLink(
                callID: id, callSessionID: "", chatRuntimeSessionID: origin.id, chatStoredSessionID: nil,
                chatTitle: "Build", profile: harness.appState.activeProfile, startedAt: start,
                endedAt: start.addingTimeInterval(20), resumed: false
            )
        }
        // One call long before the compressed rows, one between them.
        harness.appState.voiceCallChatLinks.add(try call("early", at: "2026-09-13T07:00:00Z"))
        harness.appState.voiceCallChatLinks.add(try call("between", at: "2026-09-13T08:00:02Z"))
        // The window from before: older pages it says are left would hold
        // the early call back, were it passed.
        harness.appState.persistedTranscriptWindow = PersistedTranscriptWindowState(
            requestedSessionID: origin.id, profile: harness.appState.activeProfile, pageSize: 120,
            resolvedSessionID: origin.id, runtimeSessionID: origin.id, nextOffset: 120, canLoadEarlier: true
        )
        harness.appState.messages = [
            ChatMessage(id: "m1", role: .user, content: "Old question", timestamp: "2026-09-13T07:30:00Z")
        ]

        _ = await harness.appState.submitComposer(text: "/compress")

        XCTAssertEqual(harness.appState.messages.map(\.id).filter { $0.hasPrefix("voice-call-") },
                       ["voice-call-early", "voice-call-between"], "both calls show, the early one first")
        let contents = harness.appState.messages.map { $0.displayKind == VoiceCallChatLink.displayKind ? $0.id : $0.content }
        XCTAssertEqual(contents, [
            "voice-call-early",
            "Summary carrier",
            "voice-call-between",
            "Tail answer",
            "Compressed 13 → 4 messages"
        ])
    }

    func testCompactAliasRoutesIdentically() async throws {
        let recorder = SlashCallRecorder()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            executeSlash: { _, _, _ in
                recorder.recordSlashExec()
                return .object(["type": .string("exec"), "output": .string("should not run")])
            },
            compressSession: { _, sessionID, focusTopic in
                recorder.recordCompress(sessionID: sessionID, focusTopic: focusTopic)
                return SessionCompressResult(from: .object(["status": .string("compressed"), "removed": .number(2)]))
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        let submitted = await harness.appState.submitComposer(text: "/compact")
        XCTAssertTrue(submitted)
        XCTAssertEqual(recorder.compressCalls.count, 1)
        XCTAssertEqual(recorder.slashExecCount, 0)
        // No transcript payload: the count-based confirmation renders instead.
        XCTAssertEqual(harness.appState.messages.last?.content, "Compressed 2 messages.")
    }

    /// A reopened Bot Chat runs under the runtime id its resume minted,
    /// which the roster's canonical id never names. `/new` there (with or
    /// without a title) still compacts the bot's one chat instead of
    /// starting a workspace chat in Chats (#1307).
    func testNewInAReopenedBotChatCompactsInsteadOfStartingAChat() async throws {
        let recorder = SlashCallRecorder()
        var createdChats = 0
        var operations = ChatResumeLifecycleOperations(
            compressSession: { _, sessionID, focusTopic in
                recorder.recordCompress(sessionID: sessionID, focusTopic: focusTopic)
                return SessionCompressResult(from: .object(["status": .string("compressed"), "removed": .number(2)]))
            }
        )
        operations.createSession = { _, _ in
            createdChats += 1
            return (sessionId: "new-chat", storedSessionId: nil, profile: "default")
        }
        let harness = makeHarness(lifecycleOperations: operations)
        installComposerClient(in: harness)
        harness.appState.isConnected = true
        // Only the durable id is registered; the chat is open by the
        // runtime id its row pairs with it.
        harness.appState.noteBotChatSessionForTesting("bot-stored", profile: "default")
        harness.appState.sessions = [session("bot-runtime-2", storedID: "bot-stored")]
        harness.appState.activeSessionId = "bot-runtime-2"

        for command in ["/new", "/new Fresh start", "/reset", "/clear"] {
            let submitted = await harness.appState.submitComposer(text: command)
            XCTAssertTrue(submitted, command)
        }

        XCTAssertEqual(createdChats, 0, "a Bot Chat never forks into a new chat")
        XCTAssertEqual(recorder.compressCalls.map(\.sessionID), Array(repeating: "bot-runtime-2", count: 4))
        XCTAssertEqual(harness.appState.activeSessionId, "bot-runtime-2", "the user stays in the Bot Chat")
    }

    /// A compaction carries no attachments, so `/new` with one in a Bot
    /// Chat is refused and the draft kept, title or not; it is never sent
    /// to the bot as a message.
    func testNewWithAttachmentsInABotChatIsRefused() async throws {
        let recorder = SlashCallRecorder()
        var prompts: [String] = []
        var operations = ChatResumeLifecycleOperations(
            compressSession: { _, sessionID, focusTopic in
                recorder.recordCompress(sessionID: sessionID, focusTopic: focusTopic)
                return SessionCompressResult(from: .object(["status": .string("compressed")]))
            }
        )
        operations.sendPrompt = { _, _, text in
            prompts.append(text)
            return .accepted
        }
        operations.uploadAttachment = { _, _, _ in nil }
        let harness = makeHarness(lifecycleOperations: operations)
        installComposerClient(in: harness)
        harness.appState.isConnected = true
        harness.appState.noteBotChatSessionForTesting("bot-runtime-2", profile: "default")
        harness.appState.activeSessionId = "bot-runtime-2"
        let attachment = Attachment(
            id: "notes",
            name: "notes.txt",
            uri: "file:///tmp/notes.txt",
            mimeType: "text/plain",
            kind: .document
        )

        for command in ["/new", "/new Fresh start"] {
            harness.appState.errorMessage = nil
            let submitted = await harness.appState.submitComposer(text: command, attachments: [attachment])
            XCTAssertFalse(submitted, command)
            XCTAssertNotNil(harness.appState.errorMessage, command)
        }

        XCTAssertTrue(prompts.isEmpty, "nothing reaches the bot")
        XCTAssertTrue(recorder.compressCalls.isEmpty)
    }

    /// An ordinary chat keeps `/new`: it starts a new chat and compacts nothing.
    func testNewInAnOrdinaryChatStartsANewChat() async throws {
        let recorder = SlashCallRecorder()
        var createdChats = 0
        var operations = ChatResumeLifecycleOperations(
            compressSession: { _, sessionID, focusTopic in
                recorder.recordCompress(sessionID: sessionID, focusTopic: focusTopic)
                return SessionCompressResult(from: .object(["status": .string("compressed")]))
            }
        )
        operations.createSession = { _, _ in
            createdChats += 1
            return (sessionId: "new-chat", storedSessionId: nil, profile: "default")
        }
        // Hermes' plugins hear which chat was left for which (issue 5498).
        var replaced: [[String]] = []
        operations.sessionReplaced = { replaced.append([$0, $1]) }
        let harness = makeHarness(lifecycleOperations: operations)
        installComposerClient(in: harness)
        harness.appState.isConnected = true
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/new")

        XCTAssertEqual(createdChats, 1)
        XCTAssertTrue(recorder.compressCalls.isEmpty)
        XCTAssertEqual(replaced, [["composer-origin", "new-chat"]])
    }

    func testCompressPassesArgumentAsFocusTopic() async throws {
        let recorder = SlashCallRecorder()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            compressSession: { _, sessionID, focusTopic in
                recorder.recordCompress(sessionID: sessionID, focusTopic: focusTopic)
                return SessionCompressResult(from: .object(["status": .string("compressed")]))
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/compress auth refactor")
        XCTAssertEqual(recorder.compressCalls.first?.focusTopic, "auth refactor")
    }

    // MARK: - Older-gateway fallback

    func testMissingMethodFallsBackToLegacySlashPath() async throws {
        let recorder = SlashCallRecorder()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            executeSlash: { _, _, command in
                recorder.recordSlashExec(command: command)
                return .object(["type": .string("exec"), "output": .string("legacy output")])
            },
            compressSession: { _, _, _ in
                recorder.recordCompress(sessionID: "composer-origin", focusTopic: nil)
                throw RpcError(code: -32601, message: "unknown method: session.compress")
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        let submitted = await harness.appState.submitComposer(text: "/compress")
        XCTAssertTrue(submitted)
        XCTAssertEqual(recorder.compressCalls.count, 1, "The dedicated RPC is tried first")
        XCTAssertEqual(recorder.slashExecCount, 1, "A missing-method failure must fall back to the legacy slash path")
        XCTAssertEqual(recorder.slashExecCommands.first, "compress")
        XCTAssertEqual(harness.appState.messages.last?.content, "legacy output")
    }

    func testLegacyRoutesBusyRefusalIsSaidAsInProgress() async throws {
        let recorder = SlashCallRecorder()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            executeSlash: { _, _, command in
                recorder.recordSlashExec(command: command)
                throw RpcError(code: 4009, message: "session busy — a /compress is running; run /compress when it finishes.")
            },
            compressSession: { _, _, _ in
                recorder.recordCompress(sessionID: "composer-origin", focusTopic: nil)
                throw RpcError(code: -32601, message: "unknown method: session.compress")
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/compress")
        XCTAssertEqual(recorder.slashExecCount, 1, "The legacy route ran")
        XCTAssertEqual(
            harness.appState.messages.last?.content,
            "Compression is already in progress for this conversation."
        )
    }

    func testTimeoutDoesNotTriggerLegacyFallback() async throws {
        let recorder = SlashCallRecorder()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            executeSlash: { _, _, _ in
                recorder.recordSlashExec()
                return .object(["type": .string("exec"), "output": .string("must not run")])
            },
            dispatchCommand: { _, _, _, _ in
                recorder.recordDispatch()
                return .object(["type": .string("exec"), "output": .string("must not run")])
            },
            compressSession: { _, _, _ in
                recorder.recordCompress(sessionID: "composer-origin", focusTopic: nil)
                throw HermesError.timeout("session.compress")
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/compress")
        // A timeout means the gateway IS compressing; re-running /compress
        // through the legacy route would start a second server-side
        // compression.
        XCTAssertEqual(recorder.slashExecCount, 0)
        XCTAssertEqual(recorder.dispatchCount, 0)
        let lastRow = try XCTUnwrap(harness.appState.messages.last)
        XCTAssertEqual(lastRow.role, .system)
        XCTAssertTrue(
            lastRow.content.hasPrefix("⚠️ Compression failed:"),
            "Expected a visible compression failure row, got: \(lastRow.content)"
        )
    }

    func testSessionBusyRejectionIsNotTreatedAsMissingMethod() async throws {
        let recorder = SlashCallRecorder()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            executeSlash: { _, _, _ in
                recorder.recordSlashExec()
                return .object(["type": .string("exec"), "output": .string("must not run")])
            },
            compressSession: { _, _, _ in
                recorder.recordCompress(sessionID: "composer-origin", focusTopic: nil)
                throw RpcError(code: 4009, message: "session busy — /interrupt the current turn before /compress")
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/compress")
        XCTAssertEqual(recorder.slashExecCount, 0, "A busy rejection must not be retried through the legacy path")
        XCTAssertEqual(recorder.dispatchCount, 0)
        XCTAssertTrue(harness.appState.messages.last?.content.hasPrefix("⚠️ Compression failed:") == true)
    }

    func testACompressionRunningElsewhereIsSaidAsInProgressNotFailed() async throws {
        let recorder = SlashCallRecorder()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            executeSlash: { _, _, _ in
                recorder.recordSlashExec()
                return .object(["type": .string("exec"), "output": .string("must not run")])
            },
            compressSession: { _, _, _ in
                recorder.recordCompress(sessionID: "composer-origin", focusTopic: nil)
                throw RpcError(code: 4009, message: "session busy — a /compress is running; run /compress when it finishes.")
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/compress")
        XCTAssertEqual(recorder.slashExecCount, 0)
        XCTAssertEqual(
            harness.appState.messages.last?.content,
            "Compression is already in progress for this conversation."
        )
    }

    // MARK: - Response semantics

    func testPendingResultIsInformationalAndKeepsTranscript() async throws {
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            compressSession: { _, _, _ in
                SessionCompressResult(from: .object([
                    "status": .string("pending"),
                    "message": .string("compression still running in the background")
                ]))
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id
        harness.appState.messages = [ChatMessage(id: "m1", role: .assistant, content: "Existing", timestamp: "1")]

        let submitted = await harness.appState.submitComposer(text: "/compress")
        XCTAssertTrue(submitted)
        XCTAssertEqual(harness.appState.messages.first?.content, "Existing", "A pending response must not touch the transcript")
        XCTAssertEqual(harness.appState.messages.count, 2)
        XCTAssertEqual(harness.appState.messages.last?.content, "compression still running in the background")
        XCTAssertEqual(harness.appState.messages.last?.role, .system)
        XCTAssertTrue(harness.appState.compressingSessionIDs.isEmpty)
    }

    func testLockHeldResultIsInformational() async throws {
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            compressSession: { _, _, _ in
                SessionCompressResult(from: .object([
                    "compressed": .bool(false),
                    "lock_held": .bool(true),
                    "message": .string("compression already running")
                ]))
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        let submitted = await harness.appState.submitComposer(text: "/compress")
        XCTAssertTrue(submitted)
        XCTAssertEqual(harness.appState.messages.count, 1)
        XCTAssertEqual(harness.appState.messages.last?.content, "compression already running")
        XCTAssertNotEqual(
            harness.appState.messages.last?.content.hasPrefix("⚠️"),
            true,
            "A held compression lock is not an error"
        )
    }

    func testAbortedCompressionAdoptsAuthoritativeHistoryAndWarns() async throws {
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            compressSession: { _, _, _ in
                SessionCompressResult(from: .object([
                    "status": .string("aborted"),
                    "summary": .object(["headline": .string("compression aborted: provider error")]),
                    "messages": .array([
                        .object([
                            "role": .string("assistant"),
                            "content": .string("Gateway authoritative tail"),
                            "timestamp": .string("2026-09-13T08:00:00Z")
                        ])
                    ])
                ]))
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id
        harness.appState.messages = [
            ChatMessage(id: "m1", role: .user, content: "Stale local row", timestamp: "1")
        ]

        _ = await harness.appState.submitComposer(text: "/compress")
        // Upstream Desktop parity: the transcript adopts the gateway's
        // authoritative (unchanged) history whenever `messages` is present;
        // the abort only turns the chat record into a warning.
        XCTAssertEqual(harness.appState.messages.first?.content, "Gateway authoritative tail")
        let lastRow = try XCTUnwrap(harness.appState.messages.last)
        XCTAssertEqual(lastRow.role, .system)
        XCTAssertTrue(lastRow.content.hasPrefix("⚠️"), "Expected the abort to surface, got: \(lastRow.content)")
    }

    func testSummaryAbortedFlagWithMessagesAdoptsAndWarns() async throws {
        // Compute-host results can carry `summary.aborted` while `status`
        // still reads "compressed"; abort detection must catch it.
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            compressSession: { _, _, _ in
                SessionCompressResult(from: .object([
                    "status": .string("compressed"),
                    "summary": .object(["aborted": .bool(true), "note": .string("no usable summary")]),
                    "messages": .array([
                        .object([
                            "role": .string("user"),
                            "content": .string("Carrier"),
                            "timestamp": .string("2026-09-13T08:00:00Z")
                        ])
                    ])
                ]))
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/compress")
        XCTAssertEqual(harness.appState.messages.first?.content, "Carrier")
        XCTAssertTrue(harness.appState.messages.last?.content.hasPrefix("⚠️") == true)
    }

    func testEmptyMessagesPayloadAdoptsEmptyTranscript() async throws {
        // The gateway transcript is authoritative even when the compressed
        // history is empty; this pins the deliberate parity-with-Desktop
        // behavior for a present-but-empty `messages` payload.
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            compressSession: { _, _, _ in
                SessionCompressResult(from: .object([
                    "status": .string("compressed"),
                    "messages": .array([])
                ]))
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id
        harness.appState.messages = [ChatMessage(id: "m1", role: .user, content: "Old", timestamp: "1")]

        _ = await harness.appState.submitComposer(text: "/compress")
        XCTAssertEqual(harness.appState.messages.count, 1, "The empty transcript is adopted; only the record row remains")
        XCTAssertEqual(harness.appState.messages.last?.content, "Nothing to compress.")
    }

    func testHostAckOutputRendersWhenNoSummaryPresent() async throws {
        // Compute-host results without summary lines fall back to the host's
        // own feedback before the removed-count text (upstream Desktop order).
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            compressSession: { _, _, _ in
                SessionCompressResult(from: .object([
                    "status": .string("compressed"),
                    "removed": .number(4),
                    "host_ack": .object(["output": .string("  host feedback  ")]),
                    "messages": .array([
                        .object([
                            "role": .string("user"),
                            "content": .string("Carrier"),
                            "timestamp": .string("2026-09-13T08:00:00Z")
                        ])
                    ])
                ]))
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/compress")
        XCTAssertEqual(harness.appState.messages.first?.content, "Carrier", "The transcript still adopts")
        XCTAssertEqual(harness.appState.messages.last?.content, "host feedback", "Host output renders trimmed when no summary exists")
    }

    func testSummaryLinesTakePrecedenceOverHostAckOutput() async throws {
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            compressSession: { _, _, _ in
                SessionCompressResult(from: .object([
                    "status": .string("compressed"),
                    "summary": .object(["headline": .string("the summary")]),
                    "host_ack": .object(["output": .string("host feedback")]),
                    "messages": .array([])
                ]))
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/compress")
        XCTAssertEqual(harness.appState.messages.last?.content, "the summary")
    }

    func testRunningTurnDefersTranscriptAdoption() async throws {
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            compressSession: { _, _, _ in
                Self.compressedResult()
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id
        harness.appState.messages = [
            ChatMessage(id: "m1", role: .user, content: "Fresh local row", timestamp: "1")
        ]
        // A turn started while the compression RPC was in flight (the gateway
        // allows it on compute-host sessions): the live turn owns the
        // transcript now.
        harness.appState.handleStreamEvent(.sessionBusy(sessionId: origin.id, busy: true))
        XCTAssertEqual(harness.appState.turnState, .running)

        _ = await harness.appState.submitComposer(text: "/compress")
        // The in-flight turn's rows survive; the next authoritative sync
        // converges on the compressed history.
        XCTAssertEqual(harness.appState.messages.first?.content, "Fresh local row")
        XCTAssertEqual(harness.appState.messages.count, 2)
        XCTAssertTrue(harness.appState.transcriptFreshnessIsStale)
        XCTAssertEqual(harness.appState.messages.last?.content, "Compressed 13 → 4 messages")
    }

    // MARK: - Concurrency + staleness

    func testDuplicateCompressWhilePendingDoesNotLaunchSecondOperation() async throws {
        let recorder = SlashCallRecorder()
        let gate = ControlledSuspension()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            compressSession: { _, sessionID, focusTopic in
                recorder.recordCompress(sessionID: sessionID, focusTopic: focusTopic)
                await gate.suspend()
                return Self.compressedResult()
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        let first = Task { await harness.appState.submitComposer(text: "/compress") }
        await gate.waitUntilSuspended()
        XCTAssertEqual(harness.appState.compressingSessionIDs, ["composer-origin"])
        XCTAssertTrue(harness.appState.isCompressingActiveSession)

        let second = Task { await harness.appState.submitComposer(text: "/compress") }
        let secondSubmitted = await second.value
        XCTAssertTrue(secondSubmitted)
        gate.resume()
        _ = await first.value

        XCTAssertEqual(recorder.compressCalls.count, 1, "A second /compress while one is pending must not launch another compression")
        XCTAssertNotNil(harness.appState.errorMessage)
        XCTAssertTrue(harness.appState.compressingSessionIDs.isEmpty)
    }

    func testCompressingDifferentSessionRunsConcurrently() async throws {
        let recorder = SlashCallRecorder()
        let originGate = ControlledSuspension()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            compressSession: { _, sessionID, focusTopic in
                recorder.recordCompress(sessionID: sessionID, focusTopic: focusTopic)
                if sessionID == "composer-origin" {
                    await originGate.suspend()
                }
                return Self.compressedResult()
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        let destination = session("composer-destination")
        harness.appState.sessions = [origin, destination]
        harness.appState.activeSessionId = origin.id

        let first = Task { await harness.appState.submitComposer(text: "/compress") }
        await originGate.waitUntilSuspended()

        // The user moves to another conversation while origin compresses.
        harness.appState.activeSessionId = destination.id
        XCTAssertFalse(harness.appState.isCompressingActiveSession, "The in-flight notice must not show in another conversation")

        // Compressing the new conversation is allowed (per-session, like
        // upstream Desktop) and completes without touching origin's RPC.
        let second = Task { await harness.appState.submitComposer(text: "/compress") }
        let secondSubmitted = await second.value
        XCTAssertTrue(secondSubmitted)
        XCTAssertEqual(recorder.compressCalls.count, 2)
        XCTAssertEqual(recorder.compressCalls.last?.sessionID, "composer-destination")
        XCTAssertEqual(harness.appState.messages.first?.content, "Summary carrier")

        // Origin's late result must not leak into the destination transcript.
        originGate.resume()
        _ = await first.value
        XCTAssertEqual(recorder.compressCalls.count, 2)
        XCTAssertEqual(harness.appState.messages.compactMap { $0.role == .user ? $0.content : nil }, ["Summary carrier"])
    }

    func testStaleCompletionDoesNotMutateAfterSwitchingSessions() async throws {
        let gate = ControlledSuspension()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            compressSession: { _, _, _ in
                await gate.suspend()
                return Self.compressedResult()
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        let destination = session("composer-destination")
        harness.appState.sessions = [origin, destination]
        harness.appState.activeSessionId = origin.id
        harness.appState.messages = [
            ChatMessage(id: "m1", role: .user, content: "Origin question", timestamp: "1")
        ]
        let originContext = harness.appState.composerSubmissionContext()

        let submission = Task { await harness.appState.submitComposer(text: "/compress", context: originContext) }
        await gate.waitUntilSuspended()

        harness.appState.activeSessionId = destination.id
        gate.resume()
        let submitted = await submission.value
        XCTAssertTrue(submitted)

        XCTAssertEqual(harness.appState.messages.first?.content, "Origin question", "The destination transcript must stay untouched")
        XCTAssertFalse(
            harness.appState.messages.contains { $0.content == "Summary carrier" },
            "A late compression result must not adopt the compressed transcript into another conversation"
        )
        XCTAssertFalse(
            harness.appState.messages.contains { $0.content == "Compressed 13 → 4 messages" }
        )
    }

    // MARK: - Persisted-history rehydration

    func testCompressionRehydratesWindowFromFreshOffsetZeroResponse() async throws {
        // Compression rewrites the persisted history server-side: the
        // window's nextOffset describes offsets into the OLD row universe.
        // After each adoption the invariants must come from the FRESH
        // offset=0 hydration response — a pre-compression nextOffset must
        // never survive.
        var page = Self.persistedPagePayload(rowIDs: ["row-1", "row-2", "row-3"], limit: 3)
        var rehydrationQueries: [String] = []
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            persistedTranscript: { _, _, query in
                rehydrationQueries.append(query)
                return .payload(page)
            },
            compressSession: { _, _, _ in
                Self.compressedResult()
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        let firstSubmitted = await harness.appState.submitComposer(text: "/compress")
        XCTAssertTrue(firstSubmitted)
        var window = try XCTUnwrap(harness.appState.persistedTranscriptWindow)
        XCTAssertEqual(window.nextOffset, 3)
        XCTAssertEqual(window.canLoadEarlier, true)
        XCTAssertTrue(harness.appState.canLoadEarlierMessagesForActiveConversation)

        // Compress again: the gateway's persisted history changed, and the
        // hydration now answers with a different (shorter) page. The stale
        // nextOffset 3 must be gone.
        page = Self.persistedPagePayload(rowIDs: ["row-4"], limit: 3)
        let secondSubmitted = await harness.appState.submitComposer(text: "/compress")
        XCTAssertTrue(secondSubmitted)
        window = try XCTUnwrap(harness.appState.persistedTranscriptWindow)
        XCTAssertEqual(
            window.nextOffset, 1,
            "The pre-compression nextOffset (3) must not survive compression; coverage is rebuilt from the fresh hydration"
        )
        XCTAssertEqual(window.canLoadEarlier, false, "A short page retires the backfill affordance")
        XCTAssertFalse(harness.appState.canLoadEarlierMessagesForActiveConversation)
        // Both rehydrations must have requested the validated latest tail at
        // offset 0 — never any pre-compression offset. The first entry is
        // hardcoded so a regression in the query builder itself cannot pass
        // tautologically.
        XCTAssertEqual(
            rehydrationQueries,
            [
                "?limit=120&offset=0&order=latest&include_compacted=true&inline_images=false",
                PersistedTranscriptPagination.tailQuery(offset: 0)
            ],
            "Rehydration must request order=latest offset=0 after every adoption"
        )
    }

    func testDeferredCompressionInvalidatesBackfillWindow() async throws {
        // A deferred adoption (a live turn owns the transcript) still rewrites
        // persisted history server-side: the pre-compression Load Earlier
        // window must not remain usable, and no rehydration may run while the
        // turn owns the transcript — the authoritative reconciliation
        // re-establishes pagination and provenance later.
        var page = Self.persistedPagePayload(rowIDs: ["row-1", "row-2", "row-3"], limit: 3)
        var hydrationCalls = 0
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            persistedTranscript: { _, _, _ in
                hydrationCalls += 1
                return .payload(page)
            },
            compressSession: { _, _, _ in
                Self.compressedResult()
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        let firstSubmitted = await harness.appState.submitComposer(text: "/compress")
        XCTAssertTrue(firstSubmitted)
        XCTAssertNotNil(harness.appState.persistedTranscriptWindow)
        XCTAssertTrue(harness.appState.canLoadEarlierMessagesForActiveConversation)
        XCTAssertEqual(hydrationCalls, 1)

        // A turn starts; the next compression's adoption defers to it.
        harness.appState.handleStreamEvent(.sessionBusy(sessionId: origin.id, busy: true))
        XCTAssertEqual(harness.appState.turnState, .running)
        harness.appState.messages = [
            ChatMessage(id: "m1", role: .user, content: "Fresh local row", timestamp: "1")
        ]

        let secondSubmitted = await harness.appState.submitComposer(text: "/compress")
        XCTAssertTrue(secondSubmitted)
        // The pre-compression Load Earlier window cannot remain usable.
        XCTAssertNil(harness.appState.persistedTranscriptWindow)
        XCTAssertFalse(harness.appState.canLoadEarlierMessagesForActiveConversation)
        XCTAssertTrue(harness.appState.transcriptFreshnessIsStale)
        // The live turn's rows survive, and the deferred branch must NOT
        // rehydrate: the authoritative reconciliation does that later.
        XCTAssertEqual(harness.appState.messages.first?.content, "Fresh local row")
        XCTAssertEqual(hydrationCalls, 1)
    }

    func testFailedRehydrationLeavesBackfillDisabled() async throws {
        var hydrationCalls = 0
        let goodPage = Self.persistedPagePayload(rowIDs: ["row-1", "row-2", "row-3"], limit: 3)
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            persistedTranscript: { _, _, _ in
                hydrationCalls += 1
                if hydrationCalls == 1 {
                    return .payload(goodPage)
                }
                return .failed(URLError(.networkConnectionLost))
            },
            compressSession: { _, _, _ in
                Self.compressedResult()
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        let firstSubmitted = await harness.appState.submitComposer(text: "/compress")
        XCTAssertTrue(firstSubmitted)
        let window = try XCTUnwrap(harness.appState.persistedTranscriptWindow)
        XCTAssertEqual(window.nextOffset, 3)
        XCTAssertTrue(harness.appState.canLoadEarlierMessagesForActiveConversation)

        // The rehydration fails after this adoption: the invalidated window
        // must NOT be resurrected from the stale pre-compression state, and
        // backfill stays disabled until the next authoritative sync.
        let secondSubmitted = await harness.appState.submitComposer(text: "/compress")
        XCTAssertTrue(secondSubmitted)
        XCTAssertNil(
            harness.appState.persistedTranscriptWindow,
            "A failed rehydration must leave the window invalidated, not fall back to the stale one"
        )
        XCTAssertFalse(harness.appState.canLoadEarlierMessagesForActiveConversation)
    }

    // MARK: - Stale runtime recovery

    func testTapbackRecoversBotRuntimeOnceAndKeepsLaterRowsUsable() async {
        for excluded in [false, true] {
            var resumes = 0
            let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
                openSessionWithProfile: { _, stored, compact, profile in
                    resumes += 1
                    XCTAssertEqual(stored, "bot")
                    XCTAssertEqual(profile, "other")
                    XCTAssertTrue(compact)
                    return SessionResumeResult(
                        sessionId: "fresh", messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                }
            ))
            installComposerClient(in: harness)
            let app = harness.appState
            app.noteBotChatSessionForTesting("bot", profile: "other")
            app.activeSessionId = "bot"
            app.messages = [
                ChatMessage(id: "old", role: .assistant, content: "Same", timestamp: "1", rowId: 2),
                ChatMessage(id: "new", role: .assistant, content: "Same", timestamp: "2", rowId: 4)
            ]
            var writes: [String] = []
            app.messageReactionSender = { runtime, target, emoji in
                guard case .row(let id) = target else { throw HermesError.invalidResponse }
                writes.append("\(runtime):\(id)")
                XCTAssertEqual(emoji, "👍")
                if runtime == "bot" || (excluded && id == 2) {
                    throw RpcError(code: 4001, message: "not_found", reason: "not_found")
                }
                return MessageReactionResult(rowId: id, reactions: [])
            }
            await app.react(to: "old", with: "👍")
            XCTAssertEqual(app.activeSessionId, "fresh")
            XCTAssertEqual(app.botConversationProfileForTesting("fresh"), "other")
            XCTAssertEqual(app.errorMessage != nil, excluded)
            XCTAssertTrue(app.messages.first?.reactions.isEmpty == true)
            await app.react(to: "new", with: "👍")
            XCTAssertEqual(writes, ["bot:2", "fresh:2", "fresh:4"])
            XCTAssertEqual(resumes, 1)
        }
    }

    func testConcurrentTapbackRollsBackAcrossRebindAndCanRecoverAgain() async {
        var resumes = 0
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSession: { _, stored, _ in
                resumes += 1
                XCTAssertEqual(stored, "stored")
                return SessionResumeResult(
                    sessionId: "fresh-\(resumes)", storedSessionId: stored, messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            }
        ))
        installComposerClient(in: harness)
        let app = harness.appState
        app.sessions = [session("old", storedID: "stored")]
        app.activeSessionId = "old"
        app.messages = [
            ChatMessage(id: "a", role: .assistant, content: "A", timestamp: "1", rowId: 2),
            ChatMessage(id: "b", role: .assistant, content: "B", timestamp: "2", rowId: 4)
        ]
        var writes: [String] = []
        app.messageReactionSender = { [weak app] runtime, target, _ in
            guard case .row(let id) = target else { throw HermesError.invalidResponse }
            writes.append("\(runtime):\(id)")
            if runtime == "old" && id == 2 {
                await app?.react(to: "b", with: "👍")
                throw HermesError.notConnected
            }
            if runtime == "old" || (runtime == "fresh-1" && id == 2) {
                throw RpcError(code: 4001, message: "session not found")
            }
            return MessageReactionResult(rowId: id, reactions: [])
        }
        await app.react(to: "a", with: "👍")
        XCTAssertEqual(app.activeSessionId, "fresh-1")
        XCTAssertTrue(app.messages.first?.reactions.isEmpty == true)
        XCTAssertNotNil(app.errorMessage)
        await app.react(to: "a", with: "👍")
        XCTAssertEqual(writes, ["old:2", "old:4", "fresh-1:4", "fresh-1:2", "fresh-2:2"])
    }

    func testConcurrentTapbackOnSelfIDRollsBackOrRetriesOnlyADefiniteRefusal() async {
        for refused in [false, true] {
            var resumes = 0
            let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
                openSession: { _, stored, _ in
                    resumes += 1
                    XCTAssertEqual(stored, "old")
                    return SessionResumeResult(
                        sessionId: "fresh", storedSessionId: stored, messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                }
            ))
            installComposerClient(in: harness)
            let app = harness.appState
            app.sessions = [session("old")]
            app.activeSessionId = "old"
            app.messages = [
                ChatMessage(id: "a", role: .assistant, content: "A", timestamp: "1", rowId: 2),
                ChatMessage(id: "b", role: .assistant, content: "B", timestamp: "2", rowId: 4)
            ]
            var writes: [String] = []
            app.messageReactionSender = { [weak app] runtime, target, _ in
                guard case .row(let id) = target else { throw HermesError.invalidResponse }
                writes.append("\(runtime):\(id)")
                if runtime == "old" {
                    if id == 2 {
                        await app?.react(to: "b", with: "👍")
                        if !refused { throw HermesError.notConnected }
                    }
                    throw RpcError(code: 4001, message: "not_found")
                }
                return MessageReactionResult(rowId: id, reactions: [])
            }
            await app.react(to: "a", with: "👍")
            XCTAssertEqual(resumes, 1)
            XCTAssertEqual(app.errorMessage == nil, refused)
            XCTAssertTrue(app.messages.first?.reactions.isEmpty == true)
            XCTAssertEqual(writes, ["old:2", "old:4", "fresh:4"] + (refused ? ["fresh:2"] : []))
        }
    }

    func testTapbackCannotSilentlyAdoptAPendingDecisionOrRunningTurn() async {
        let snapshots: [[String: AnyCodable]] = [
            ["running": .bool(false), "pending_approval": .object(["id": .string("ask")])],
            ["running": .bool(true)]
        ]
        for snapshot in snapshots {
            let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
                openSession: { _, _, _ in
                    SessionResumeResult(sessionId: "fresh", messages: [], snapshot: SessionRuntimeSnapshot(object: snapshot))
                }
            ))
            installComposerClient(in: harness)
            let app = harness.appState
            app.sessions = [session("old")]
            app.activeSessionId = "old"
            app.messages = [ChatMessage(id: "a", role: .assistant, content: "Hi", timestamp: "1", rowId: 2)]
            var writes = 0
            app.messageReactionSender = { _, _, _ in
                writes += 1
                throw RpcError(code: 4001, message: "not_found")
            }
            await app.react(to: "a", with: "👍")
            XCTAssertEqual(writes, 1)
            XCTAssertEqual(app.activeSessionId, "old")
            XCTAssertTrue(app.messages.first?.reactions.isEmpty == true)
            XCTAssertNotNil(app.errorMessage)
        }
    }

    func testTapbackSettlesWhenCatalogFirstLearnsStoredID() async {
        for learned in [
            [session("old", storedID: "stored")],
            [session("stored", storedID: "stored", alternateIDs: ["old"])]
        ] {
            for outcome in ["uncertain", "refused", "saved"] {
                let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
                    openSession: { _, stored, _ in
                        XCTAssertEqual(stored, "stored")
                        return SessionResumeResult(
                            sessionId: "fresh", storedSessionId: stored, messages: [],
                            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                        )
                    }
                ))
                installComposerClient(in: harness)
                let app = harness.appState
                app.sessions = [session("old")]
                app.activeSessionId = "old"
                app.messages = [ChatMessage(id: "a", role: .assistant, content: "Hi", timestamp: "1", rowId: 2)]
                var writes: [String] = []
                app.messageReactionSender = { [weak app] runtime, _, _ in
                    guard let app else { throw HermesError.notConnected }
                    writes.append(runtime)
                    if runtime == "old" {
                        app.sessions = learned
                        app.conversationIdentityIndex.recordCatalogIdentity(learned, profile: app.activeProfile)
                        if outcome == "uncertain" { throw HermesError.notConnected }
                        if outcome == "refused" { throw RpcError(code: 4001, message: "not_found") }
                    }
                    return MessageReactionResult(rowId: 2, reactions: [])
                }
                await app.react(to: "a", with: "👍")
                XCTAssertTrue(app.messages.first?.reactions.isEmpty == true, outcome)
                XCTAssertEqual(app.errorMessage != nil, outcome == "uncertain", outcome)
                XCTAssertEqual(writes, outcome == "refused" ? ["old", "fresh"] : ["old"], outcome)
            }
        }
    }


    func testTapbackDoesNotReplayNewestOrUncertainWrites() async {
        var resumes = 0
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSession: { _, _, _ in
                resumes += 1
                return SessionResumeResult(
                    sessionId: "fresh", messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            }
        ))
        installComposerClient(in: harness)
        let app = harness.appState
        app.sessions = [session("old")]
        app.activeSessionId = "old"
        app.messages = [ChatMessage(id: "answer", role: .assistant, content: "Hi", timestamp: "1")]
        var writes = 0
        app.messageReactionSender = { _, target, _ in
            writes += 1
            XCTAssertEqual(target, .newest(role: "assistant"))
            if writes == 1 { throw HermesError.notConnected }
            throw RpcError(code: 4001, message: "not_found", reason: "not_found")
        }
        await app.react(to: "answer", with: "👍")
        XCTAssertEqual(resumes, 0)
        await app.react(to: "answer", with: "👍")
        XCTAssertEqual(resumes, 1)
        XCTAssertEqual(writes, 2)
        XCTAssertTrue(app.messages.first?.reactions.isEmpty == true)
    }

    func testSessionNotFoundRecoversStoredRuntimeAndRetriesOnce() async throws {
        let recorder = SlashCallRecorder()
        let page = Self.persistedPagePayload(
            rowIDs: ["row-1", "row-2", "row-3"],
            limit: 3,
            sessionEcho: "runtime-new"
        )
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSession: { _, sessionID, compact in
                recorder.recordResume(sessionID: sessionID, compact: compact)
                return SessionResumeResult(
                    sessionId: "runtime-new",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            persistedTranscript: { _, _, _ in
                recorder.recordHydration()
                return .payload(page)
            },
            compressSession: { _, sessionID, _ in
                recorder.recordCompress(sessionID: sessionID, focusTopic: nil)
                if recorder.compressCalls.count == 1 {
                    throw RpcError(code: 4001, message: "session not found")
                }
                return Self.compressedResult()
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        let submitted = await harness.appState.submitComposer(text: "/compress")
        XCTAssertTrue(submitted)
        // Exactly one bounded recovery: resume the stored session, then retry
        // once against the fresh runtime.
        XCTAssertEqual(recorder.compressCalls.map { $0.sessionID }, ["composer-origin", "runtime-new"])
        XCTAssertEqual(recorder.resumeCalls.count, 1)
        XCTAssertEqual(recorder.resumeCalls.first?.sessionID, "composer-origin")
        XCTAssertEqual(recorder.resumeCalls.first?.compact, true)
        // The recovered runtime is adopted as the active binding.
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-new")
        // The retry result applies, and the rehydration re-establishes the
        // persisted-history window for the recovered runtime.
        XCTAssertEqual(harness.appState.messages.first?.content, "Summary carrier")
        let window = try XCTUnwrap(harness.appState.persistedTranscriptWindow)
        XCTAssertEqual(window.nextOffset, 3)
        XCTAssertEqual(window.requestedSessionID, "runtime-new")
    }

    func testSessionNotFoundResumeDriftPreventsRetry() async throws {
        let recorder = SlashCallRecorder()
        let resumeGate = ControlledSuspension()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSession: { _, sessionID, _ in
                await resumeGate.suspend()
                recorder.recordResume(sessionID: sessionID, compact: true)
                return SessionResumeResult(
                    sessionId: "runtime-new",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            compressSession: { _, sessionID, _ in
                recorder.recordCompress(sessionID: sessionID, focusTopic: nil)
                throw RpcError(code: 4001, message: "session not found")
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        let destination = session("composer-destination")
        harness.appState.sessions = [origin, destination]
        harness.appState.activeSessionId = origin.id

        let submission = Task { await harness.appState.submitComposer(text: "/compress") }
        await resumeGate.waitUntilSuspended()
        // The user navigates away while the recovery resume is in flight.
        harness.appState.activeSessionId = destination.id
        resumeGate.resume()
        _ = await submission.value

        XCTAssertEqual(recorder.compressCalls.map { $0.sessionID }, ["composer-origin"], "Identity drift must prevent the recovery retry")
        XCTAssertEqual(recorder.resumeCalls.count, 1)
        XCTAssertEqual(harness.appState.activeSessionId, "composer-destination", "A drifted recovery must not rebind the active runtime")
        XCTAssertNil(harness.appState.persistedTranscriptWindow)
    }

    func testSessionNotFoundResumeFailureSurfacesOriginalError() async throws {
        let recorder = SlashCallRecorder()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSession: { _, sessionID, _ in
                recorder.recordResume(sessionID: sessionID, compact: true)
                throw URLError(.networkConnectionLost)
            },
            compressSession: { _, sessionID, _ in
                recorder.recordCompress(sessionID: sessionID, focusTopic: nil)
                throw RpcError(code: 4001, message: "session not found")
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/compress")
        XCTAssertEqual(recorder.compressCalls.count, 1, "No retry after a failed recovery resume")
        XCTAssertEqual(recorder.resumeCalls.count, 1)
        // The ORIGINAL compression error is the meaningful one to surface.
        let lastRow = try XCTUnwrap(harness.appState.messages.last)
        XCTAssertTrue(lastRow.content.contains("session not found"), "Expected the original error, got: \(lastRow.content)")
    }

    func testTimeoutNeverTriggersSessionRecovery() async throws {
        let recorder = SlashCallRecorder()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSession: { _, sessionID, _ in
                recorder.recordResume(sessionID: sessionID, compact: true)
                return SessionResumeResult(
                    sessionId: "runtime-recovered",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            compressSession: { _, sessionID, _ in
                recorder.recordCompress(sessionID: sessionID, focusTopic: nil)
                throw HermesError.timeout("session.compress")
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/compress")
        // A timeout means the gateway IS compressing — never a stale-runtime
        // signal, and never retried.
        XCTAssertTrue(recorder.resumeCalls.isEmpty)
        XCTAssertEqual(recorder.compressCalls.count, 1)
        XCTAssertTrue(harness.appState.messages.last?.content.contains("Hermes didn't answer in time") == true)
    }

    // MARK: - Compaction lifecycle (`status.update`)

    func testPendingCompressionStaysCompactingUntilCompactedEdge() async throws {
        let page = Self.persistedPagePayload(rowIDs: ["row-1", "row-2", "row-3"], limit: 3)
        var secondCompressionIsPending = false
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            persistedTranscript: { _, _, _ in
                .payload(page)
            },
            compressSession: { _, _, _ in
                if secondCompressionIsPending {
                    return SessionCompressResult(from: .object([
                        "status": .string("pending"),
                        "message": .string("compression still running in the background")
                    ]))
                }
                return Self.compressedResult()
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        // First compression adopts and re-establishes a backfill window.
        _ = await harness.appState.submitComposer(text: "/compress")
        XCTAssertNotNil(harness.appState.persistedTranscriptWindow)
        XCTAssertFalse(harness.appState.isCompressingActiveSession)

        // Second compression answers `pending`: the RPC ended but the host is
        // still compressing, so the server-side state keeps the spinner
        // truthful.
        secondCompressionIsPending = true
        _ = await harness.appState.submitComposer(text: "/compress")
        XCTAssertEqual(harness.appState.serverCompactingSessionIDs, ["composer-origin"])
        XCTAssertTrue(harness.appState.isCompressingActiveSession, "A pending result must keep the compression affordance visible")

        // The `compacted` edge is terminal: server state clears, and the
        // pre-compaction persisted-history provenance is invalidated.
        harness.appState.handleStreamEvent(.statusUpdate(sessionId: origin.id, kind: .compacted, text: nil))
        XCTAssertTrue(harness.appState.serverCompactingSessionIDs.isEmpty)
        XCTAssertNil(harness.appState.persistedTranscriptWindow)
        XCTAssertFalse(harness.appState.isCompressingActiveSession)
    }

    func testCompactedDuringLiveTurnDefersReplacementAndInvalidates() async throws {
        let page = Self.persistedPagePayload(rowIDs: ["row-1", "row-2", "row-3"], limit: 3)
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            persistedTranscript: { _, _, _ in
                .payload(page)
            },
            compressSession: { _, _, _ in
                Self.compressedResult()
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        // Compression #1 adopts and rebuilds the backfill window.
        _ = await harness.appState.submitComposer(text: "/compress")
        XCTAssertNotNil(harness.appState.persistedTranscriptWindow)

        // A live turn starts, then the gateway reports `compacted`.
        harness.appState.handleStreamEvent(.sessionBusy(sessionId: origin.id, busy: true))
        harness.appState.messages = [
            ChatMessage(id: "m1", role: .user, content: "Live turn row", timestamp: "1")
        ]
        harness.appState.handleStreamEvent(.statusUpdate(sessionId: origin.id, kind: .compacted, text: nil))

        // The live turn's transcript is never replaced underneath it; the
        // obsolete provenance dies and freshness defers to the post-turn
        // authoritative path.
        XCTAssertEqual(harness.appState.messages.first?.content, "Live turn row")
        XCTAssertNil(harness.appState.persistedTranscriptWindow)
        XCTAssertTrue(harness.appState.transcriptFreshnessIsStale)
        XCTAssertFalse(harness.appState.chatOnScreen.chatUpdateFailed, "No read was made, so none failed")
        XCTAssertTrue(harness.appState.serverCompactingSessionIDs.isEmpty)
    }

    func testInactiveSessionCompactedClearsOnlySessionState() async throws {
        let page = Self.persistedPagePayload(
            rowIDs: ["row-1", "row-2", "row-3"],
            limit: 3,
            sessionEcho: "composer-destination"
        )
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            persistedTranscript: { _, _, _ in
                .payload(page)
            },
            compressSession: { _, _, _ in
                Self.compressedResult()
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        let destination = session("composer-destination")
        harness.appState.sessions = [origin, destination]
        harness.appState.activeSessionId = destination.id

        // The active (destination) conversation compressed and has a window.
        _ = await harness.appState.submitComposer(text: "/compress")
        let windowBefore = harness.appState.persistedTranscriptWindow
        XCTAssertNotNil(windowBefore)
        let messagesBefore = harness.appState.messages

        // A BACKGROUND conversation (origin) reports compaction activity.
        harness.appState.handleStreamEvent(.statusUpdate(sessionId: origin.id, kind: .compacting, text: nil))
        XCTAssertEqual(harness.appState.serverCompactingSessionIDs, ["composer-origin"])
        harness.appState.handleStreamEvent(.statusUpdate(sessionId: origin.id, kind: .compacted, text: nil))

        // Only origin's session-scoped state clears; the ACTIVE
        // conversation's transcript and window are untouched.
        XCTAssertTrue(harness.appState.serverCompactingSessionIDs.isEmpty)
        XCTAssertEqual(harness.appState.persistedTranscriptWindow, windowBefore)
        XCTAssertEqual(harness.appState.messages, messagesBefore)
    }

    func testCompressionDiagnosticWarningDoesNotStartSpinner() async throws {
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations())
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        // Upstream re-tags a turn-start compression warning as `compacting`;
        // it is a diagnostic, not a running compaction.
        harness.appState.handleStreamEvent(.statusUpdate(
            sessionId: origin.id,
            kind: .compacting,
            text: "⚠ Configured auxiliary compression provider 'x' is unavailable"
        ))
        XCTAssertFalse(harness.appState.isCompressingActiveSession)

        for diagnostic in [
            "[subagent] ⚠️  Session compressed 3 times — accuracy may degrade. Consider /new to start fresh.",
            "⚠ Compression model aux (x) context is 32,000 tokens, but the main model main's compression threshold was 64,000 tokens.",
            "ℹ Codex gpt-5.5 caps context at 272K, so auto-compaction was raised to 90% (from 80%)."
        ] {
            harness.appState.handleStreamEvent(.statusUpdate(sessionId: origin.id, kind: .compacting, text: diagnostic))
            XCTAssertFalse(harness.appState.isCompressingActiveSession, diagnostic)
        }

        // Real progress still claims.
        harness.appState.handleStreamEvent(.statusUpdate(
            sessionId: origin.id,
            kind: .compacting,
            text: "🗜️ Compacting context — summarizing earlier conversation so I can continue..."
        ))
        XCTAssertTrue(harness.appState.isCompressingActiveSession)
    }

    func testAgentOutputReleasesUnterminatedCompactionClaim() async throws {
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations())
        let origin = session("composer-origin")
        let destination = session("composer-destination")
        harness.appState.sessions = [origin, destination]
        harness.appState.activeSessionId = origin.id

        harness.appState.handleStreamEvent(.statusUpdate(sessionId: origin.id, kind: .compacting, text: nil))
        harness.appState.handleStreamEvent(.statusUpdate(sessionId: destination.id, kind: .compacting, text: nil))
        XCTAssertTrue(harness.appState.isCompressingActiveSession)

        // No `compacted` edge arrives, but the agent is now responding:
        // compaction runs inside the agent loop, so it must be over.
        harness.appState.handleStreamEvent(.reasoningDelta(sessionId: origin.id, text: "Thinking"))
        XCTAssertFalse(harness.appState.isCompressingActiveSession)
        XCTAssertEqual(
            harness.appState.serverCompactingSessionIDs,
            ["composer-destination"],
            "Another conversation's claim is untouched"
        )
    }

    func testEveryAgentOutputEventReleasesCompactionClaim() async throws {
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations())
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        let events: [StreamEvent] = [
            .messageStart(sessionId: origin.id),
            .messageDelta(sessionId: origin.id, text: "Hi"),
            .messageInterim(sessionId: origin.id, text: "Looking", alreadyStreamed: false),
            .toolStart(sessionId: origin.id, toolName: "terminal", toolInput: nil),
            .messageComplete(sessionId: origin.id, messageId: nil, content: "Hi", reasoning: nil)
        ]
        for event in events {
            harness.appState.handleStreamEvent(.statusUpdate(sessionId: origin.id, kind: .compacting, text: nil))
            XCTAssertTrue(harness.appState.isCompressingActiveSession)
            harness.appState.handleStreamEvent(event)
            XCTAssertFalse(harness.appState.isCompressingActiveSession, "\(event)")
        }
    }

    // MARK: - Compression identity

    func testSpinnerSurvivesRuntimeAliasRebind() async throws {
        let gate = ControlledSuspension()
        let recorder = SlashCallRecorder()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            compressSession: { _, sessionID, _ in
                recorder.recordCompress(sessionID: sessionID, focusTopic: nil)
                await gate.suspend()
                return Self.compressedResult()
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        let first = Task { await harness.appState.submitComposer(text: "/compress") }
        await gate.waitUntilSuspended()

        // The gateway re-homes the runtime mid-compression: same durable
        // conversation, new runtime string.
        let rebound = SessionSummary(
            id: origin.id,
            storedSessionId: origin.storedSessionId,
            alternateIds: ["runtime-new"],
            title: origin.title,
            model: origin.model,
            updatedLabel: origin.updatedLabel,
            profile: origin.profile,
            source: origin.source,
            isActive: origin.isActive,
            isArchived: origin.isArchived,
            lineageRootId: origin.lineageRootId
        )
        harness.appState.sessions = [rebound]
        harness.appState.activeSessionId = "runtime-new"

        XCTAssertTrue(
            harness.appState.isCompressingActiveSession,
            "The Compressing affordance must survive a runtime alias rebind of the same conversation"
        )
        gate.resume()
        _ = await first.value
    }

    func testDuplicateCompressionCoalescedAcrossEquivalentRuntimeIDs() async throws {
        let recorder = SlashCallRecorder()
        let gate = ControlledSuspension()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            compressSession: { _, sessionID, _ in
                recorder.recordCompress(sessionID: sessionID, focusTopic: nil)
                await gate.suspend()
                return Self.compressedResult()
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        let first = Task { await harness.appState.submitComposer(text: "/compress") }
        await gate.waitUntilSuspended()

        // Re-home the runtime, then try again under the new runtime string:
        // duplicate detection is equivalence-based, so this must coalesce —
        // never launch a second server-side compression.
        let rebound = SessionSummary(
            id: origin.id,
            storedSessionId: origin.storedSessionId,
            alternateIds: ["runtime-new"],
            title: origin.title,
            model: origin.model,
            updatedLabel: origin.updatedLabel,
            profile: origin.profile,
            source: origin.source,
            isActive: origin.isActive,
            isArchived: origin.isArchived,
            lineageRootId: origin.lineageRootId
        )
        harness.appState.sessions = [rebound]
        harness.appState.activeSessionId = "runtime-new"

        let second = Task { await harness.appState.submitComposer(text: "/compress") }
        _ = await second.value
        gate.resume()
        _ = await first.value

        XCTAssertEqual(recorder.compressCalls.count, 1, "Equivalent runtime ids must coalesce into one compression")
        XCTAssertNotNil(harness.appState.errorMessage)
    }

    func testDoubleSessionNotFoundResumesOnlyOnce() async throws {
        let recorder = SlashCallRecorder()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSession: { _, sessionID, _ in
                recorder.recordResume(sessionID: sessionID, compact: true)
                return SessionResumeResult(
                    sessionId: "runtime-new",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            compressSession: { _, sessionID, _ in
                recorder.recordCompress(sessionID: sessionID, focusTopic: nil)
                // Even the recovered runtime answers session-not-found: the
                // recovery is bounded to ONE resume + ONE retry.
                throw RpcError(code: 4001, message: "session not found")
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/compress")
        XCTAssertEqual(recorder.compressCalls.count, 2, "Initial attempt plus exactly one recovered retry")
        XCTAssertEqual(recorder.resumeCalls.count, 1, "A second 4001 is a real error, never a second resume")
        XCTAssertTrue(harness.appState.messages.last?.content.hasPrefix("⚠️ Compression failed:") == true)
    }

    func testRetryFailureAfterRebindSurfacesAgainstRecoveredRuntime() async throws {
        let recorder = SlashCallRecorder()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSession: { _, _, _ in
                recorder.recordResume(sessionID: "composer-origin", compact: true)
                return SessionResumeResult(
                    sessionId: "runtime-new",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            compressSession: { _, sessionID, _ in
                recorder.recordCompress(sessionID: sessionID, focusTopic: nil)
                if recorder.compressCalls.count == 1 {
                    throw RpcError(code: 4001, message: "session not found")
                }
                // The retry lands on the recovered runtime but then times out:
                // a real failure against the RECOVERED identity.
                throw HermesError.timeout("session.compress")
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/compress")
        XCTAssertEqual(recorder.compressCalls.map { $0.sessionID }, ["composer-origin", "runtime-new"])
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-new", "The rebind survives a failed retry")
        let lastRow = try XCTUnwrap(harness.appState.messages.last)
        XCTAssertTrue(
            lastRow.content.contains("Hermes didn't answer in time"),
            "The retry's own failure is the meaningful one to surface, got: \(lastRow.content)"
        )
    }

    func testAliasedCompactedEdgeClearsPendingServerState() async throws {
        // `pending` inserted the claim under the origin runtime; the terminal
        // `compacted` edge arrives addressed to an equivalent ALIAS runtime.
        // Equivalence-aware removal must clear it anyway.
        let origin = session("composer-origin", alternateIDs: ["runtime-new"])
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            compressSession: { _, _, _ in
                SessionCompressResult(from: .object([
                    "status": .string("pending"),
                    "message": .string("compression still running in the background")
                ]))
            }
        ))
        installComposerClient(in: harness)
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/compress")
        XCTAssertEqual(harness.appState.serverCompactingSessionIDs, ["composer-origin"])

        harness.appState.handleStreamEvent(.statusUpdate(sessionId: "runtime-new", kind: .compacted, text: nil))
        XCTAssertTrue(
            harness.appState.serverCompactingSessionIDs.isEmpty,
            "A compacted edge addressed to an alias runtime must clear the claim"
        )
        XCTAssertFalse(harness.appState.isCompressingActiveSession)
    }

    // MARK: - Server-claim lifecycle (generation-fenced, bounded)

    func testTerminalCompressionResultClearsPendingServerClaim() async throws {
        var pending = true
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            compressSession: { _, _, _ in
                if pending {
                    return SessionCompressResult(from: .object([
                        "status": .string("pending"),
                        "message": .string("compression still running in the background")
                    ]))
                }
                return Self.compressedResult()
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/compress")
        XCTAssertEqual(harness.appState.serverCompactingSessionIDs, ["composer-origin"])
        XCTAssertTrue(harness.appState.isCompressingActiveSession)

        // An authoritative terminal result ends the server-side claim.
        pending = false
        _ = await harness.appState.submitComposer(text: "/compress")
        XCTAssertTrue(harness.appState.serverCompactingSessionIDs.isEmpty)
        XCTAssertFalse(harness.appState.isCompressingActiveSession)
    }

    func testCompactedEdgeBeforePendingContinuationPreventsResurrection() async throws {
        let gate = ControlledSuspension()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            compressSession: { _, _, _ in
                await gate.suspend()
                return SessionCompressResult(from: .object([
                    "status": .string("pending"),
                    "message": .string("compression still running in the background")
                ]))
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        let submission = Task { await harness.appState.submitComposer(text: "/compress") }
        await gate.waitUntilSuspended()

        // The gateway's terminal `compacted` edge lands while the RPC await
        // is still pending (the compute host finished ahead of the response).
        harness.appState.handleStreamEvent(.statusUpdate(sessionId: origin.id, kind: .compacted, text: nil))

        gate.resume()
        _ = await submission.value

        // The stale pending continuation must NOT resurrect the claim.
        XCTAssertTrue(
            harness.appState.serverCompactingSessionIDs.isEmpty,
            "A pending continuation that lost the race to a terminal edge must not establish server-side state"
        )
        XCTAssertFalse(harness.appState.isCompressingActiveSession)
    }

    func testLostCompactedEdgeExpiresClaimWithoutTouchingOtherConversations() async throws {
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            compressSession: { _, _, _ in
                SessionCompressResult(from: .object([
                    "status": .string("pending"),
                    "message": .string("compression still running in the background")
                ]))
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        let destination = session("composer-destination")
        harness.appState.sessions = [origin, destination]
        harness.appState.activeSessionId = origin.id

        // Both conversations carry a pending server-side claim; origin's uses
        // a short bounded lifetime, destination's the production budget.
        harness.appState.establishServerCompactionClaim(sessionId: origin.id, generation: 0, lifetime: 0.3)
        harness.appState.establishServerCompactionClaim(sessionId: destination.id, generation: 0)
        XCTAssertTrue(harness.appState.isCompressingActiveSession)

        // Past origin's bound: its lost-edge claim expires, destination's is
        // untouched.
        try await Task.sleep(for: .seconds(1))
        XCTAssertFalse(
            harness.appState.serverCompactingSessionIDs.contains(origin.id),
            "A claim whose bounded lifetime elapsed must expire"
        )
        XCTAssertTrue(
            harness.appState.serverCompactingSessionIDs.contains(destination.id),
            "An unrelated conversation's claim is never touched by origin's expiry"
        )
    }

    // MARK: - Identity admission for stale-runtime recovery

    func testSessionNotFoundResumeEmptyRuntimeIDPreventsRecovery() async throws {
        let recorder = SlashCallRecorder()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSession: { _, _, _ in
                recorder.recordResume(sessionID: "composer-origin", compact: true)
                return SessionResumeResult(
                    sessionId: "",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            compressSession: { _, sessionID, _ in
                recorder.recordCompress(sessionID: sessionID, focusTopic: nil)
                throw RpcError(code: 4001, message: "session not found")
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/compress")
        // A blank runtime id cannot be rebound or retried.
        XCTAssertEqual(recorder.compressCalls.count, 1)
        XCTAssertEqual(recorder.resumeCalls.count, 1)
        XCTAssertEqual(harness.appState.activeSessionId, "composer-origin", "No rebind from a blank runtime id")
        XCTAssertTrue(harness.appState.messages.last?.content.contains("session not found") == true)
    }

    func testSessionNotFoundForeignIdentityPreventsRecovery() async throws {
        let recorder = SlashCallRecorder()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSession: { _, _, _ in
                recorder.recordResume(sessionID: "composer-origin", compact: true)
                // The resume answered with a runtime of a DIFFERENT durable
                // conversation: contradictory identity, admission rejects.
                return SessionResumeResult(
                    sessionId: "runtime-foreign",
                    storedSessionId: "stored-foreign",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            compressSession: { _, sessionID, _ in
                recorder.recordCompress(sessionID: sessionID, focusTopic: nil)
                throw RpcError(code: 4001, message: "session not found")
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        let foreign = session("foreign-id", storedID: "stored-foreign")
        harness.appState.sessions = [origin, foreign]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/compress")
        // Admission rejected the contradictory claim: no rebind, no retry.
        XCTAssertEqual(recorder.compressCalls.count, 1)
        XCTAssertEqual(recorder.resumeCalls.count, 1)
        XCTAssertEqual(harness.appState.activeSessionId, "composer-origin", "A rejected admission must not rebind the active runtime")
        XCTAssertTrue(harness.appState.messages.last?.content.contains("session not found") == true)
    }

    func testValidRecoveryRecordsAuthoritativeRuntimeMapping() async throws {
        let identityIndex = ConversationIdentityIndex()
        let recorder = SlashCallRecorder()
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                openSession: { _, _, _ in
                    recorder.recordResume(sessionID: "stored-origin", compact: true)
                    return SessionResumeResult(
                        sessionId: "runtime-new",
                        storedSessionId: "stored-origin",
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                compressSession: { _, _, _ in
                    recorder.recordCompress(sessionID: "composer-origin", focusTopic: nil)
                    if recorder.compressCalls.count == 1 {
                        throw RpcError(code: 4001, message: "session not found")
                    }
                    return Self.compressedResult()
                }
            ),
            conversationIdentityIndex: identityIndex
        )
        installComposerClient(in: harness)
        let origin = session("composer-origin", storedID: "stored-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/compress")
        // The recovery resumed the STORED conversation and rebound to its
        // fresh runtime.
        XCTAssertEqual(recorder.resumeCalls.count, 1)
        XCTAssertEqual(recorder.resumeCalls.first?.sessionID, "stored-origin")
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-new")
        // The authoritative runtime → durable mapping was recorded from the
        // admitted recovery.
        XCTAssertEqual(
            identityIndex.durableID(forRuntime: "runtime-new", profile: "default"),
            "stored-origin"
        )
        // The retry applied the compressed transcript.
        XCTAssertEqual(harness.appState.messages.first?.content, "Summary carrier")
    }

    // MARK: - Fixtures

    /// A validated `order=latest` persisted-history page the `persistedTranscript`
    /// seam serves for the origin conversation: durable row ids, session echo,
    /// and a pagination echo honoring the tail contract.
    private static func persistedPagePayload(
        rowIDs: [String],
        limit: Int,
        sessionEcho: String = "composer-origin"
    ) -> [String: Any] {
        [
            "session_id": sessionEcho,
            "messages": rowIDs.map { id in
                [
                    "id": id,
                    "role": "user",
                    "content": "Persisted \(id)",
                    "timestamp": "2026-09-13T09:00:00Z"
                ] as [String: Any]
            },
            "pagination": [
                "order": "latest",
                "limit": limit,
                "offset": 0,
                "returned": rowIDs.count
            ] as [String: Any]
        ]
    }

    private static func compressedResult() -> SessionCompressResult {
        SessionCompressResult(from: .object([
            "status": .string("compressed"),
            "removed": .number(9),
            "summary": .object(["headline": .string("Compressed 13 → 4 messages")]),
            "messages": .array([
                .object([
                    "role": .string("user"),
                    "content": .string("Summary carrier"),
                    "timestamp": .string("2026-09-13T08:00:00Z")
                ]),
                .object([
                    "role": .string("assistant"),
                    "content": .string("Tail answer"),
                    "timestamp": .string("2026-09-13T08:00:05Z")
                ])
            ])
        ]))
    }

    // MARK: - Generic slash fallback

    func testSkillCommandFallsBackToCommandDispatch() async throws {
        let recorder = SlashCallRecorder()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            executeSlash: { _, _, command in
                recorder.recordSlashExec(command: command)
                throw RpcError(code: 4018, message: "skill command: use command.dispatch for /ghost-new")
            },
            dispatchCommand: { _, _, name, arg in
                recorder.recordDispatch(name: name, arg: arg)
                return .object(["type": .string("exec"), "output": .string("skill ran")])
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/ghost-new draft a post")
        XCTAssertEqual(recorder.slashExecCommands, ["ghost-new draft a post"])
        XCTAssertEqual(recorder.dispatchCount, 1, "A slash.exec rejection must fall back to command.dispatch (#244)")
        XCTAssertEqual(recorder.dispatchCalls.first?.name, "ghost-new")
        XCTAssertEqual(recorder.dispatchCalls.first?.arg, "draft a post")
        XCTAssertEqual(harness.appState.messages.last?.content, "skill ran")
    }

    /// A typed `/approvals <mode>` reads the profile's mode back so the
    /// chip and the Model sheet take it; a bare `/approvals` (it only shows
    /// the mode) and a failed `slash.exec` read nothing (issue 3850).
    func testApprovalsWithAModeReadsTheModeBackAndOnlyThen() async throws {
        final class Calls { var reads: [String] = []; var failsNext = false }
        let calls = Calls()
        var operations = ChatResumeLifecycleOperations(
            executeSlash: { _, _, command in
                if calls.failsNext { throw HermesError.timeout("slash.exec") }
                return .object(["type": .string("exec"), "output": .string("Approval mode: \(command)")])
            }
        )
        operations.readApprovalMode = { _, sessionID in
            calls.reads.append(sessionID)
            return "smart"
        }
        let harness = makeHarness(lifecycleOperations: operations)
        installComposerClient(in: harness)
        let origin = session("approvals-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/approvals")
        XCTAssertEqual(calls.reads, [], "a bare /approvals only shows the mode")

        _ = await harness.appState.submitComposer(text: "/approvals smart")
        XCTAssertEqual(calls.reads, [origin.id])
        XCTAssertEqual(harness.appState.runtime.approvalsMode, "smart")

        calls.failsNext = true
        _ = await harness.appState.submitComposer(text: "/approvals off")
        XCTAssertEqual(calls.reads, [origin.id], "a failed slash.exec reads nothing back")
    }

    func testBareSkillCommandDispatchesWithEmptyArgument() async throws {
        let recorder = SlashCallRecorder()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            executeSlash: { _, _, command in
                recorder.recordSlashExec(command: command)
                throw RpcError(code: 4018, message: "skill command: use command.dispatch for /ghost-new")
            },
            dispatchCommand: { _, _, name, arg in
                recorder.recordDispatch(name: name, arg: arg)
                return .object(["type": .string("exec"), "output": .string("skill ran")])
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/ghost-new")
        XCTAssertEqual(recorder.dispatchCount, 1)
        XCTAssertEqual(recorder.dispatchCalls.first?.name, "ghost-new")
        XCTAssertEqual(recorder.dispatchCalls.first?.arg, "")
    }

    func testNonSkillRejectionSurfacesSlashExecErrorWhenDispatchAlsoFails() async throws {
        let recorder = SlashCallRecorder()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            executeSlash: { _, _, command in
                recorder.recordSlashExec(command: command)
                throw RpcError(code: 4009, message: "session busy")
            },
            dispatchCommand: { _, _, name, arg in
                recorder.recordDispatch(name: name, arg: arg)
                throw RpcError(code: 4018, message: "not a quick/plugin/skill command: status")
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/status")
        XCTAssertEqual(recorder.dispatchCount, 1, "Any gateway rejection may still be a plugin or quick command")
        XCTAssertEqual(harness.appState.messages.last?.content, "⚠️ Command failed: session busy")
    }

    func testSkillRejectionSurfacesDispatchErrorWhenDispatchFails() async throws {
        let recorder = SlashCallRecorder()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            executeSlash: { _, _, command in
                recorder.recordSlashExec(command: command)
                throw RpcError(code: 4018, message: "skill command: use command.dispatch for /ghost-new")
            },
            dispatchCommand: { _, _, name, arg in
                recorder.recordDispatch(name: name, arg: arg)
                throw RpcError(code: 5000, message: "skill ghost-new failed to load")
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/ghost-new")
        XCTAssertEqual(harness.appState.messages.last?.content, "⚠️ Command failed: skill ghost-new failed to load")
    }

    func testSlashExecTimeoutDoesNotFallBackToCommandDispatch() async throws {
        let recorder = SlashCallRecorder()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            executeSlash: { _, _, command in
                recorder.recordSlashExec(command: command)
                throw HermesError.timeout("slash.exec")
            },
            dispatchCommand: { _, _, name, arg in
                recorder.recordDispatch(name: name, arg: arg)
                return .object(["type": .string("exec"), "output": .string("must not run")])
            }
        ))
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/ghost-new draft a post")
        // A timed-out slash.exec may still be running server-side; re-sending
        // it through command.dispatch could run the command twice.
        XCTAssertEqual(recorder.slashExecCount, 1)
        XCTAssertEqual(recorder.dispatchCount, 0)
        XCTAssertEqual(harness.appState.messages.last?.content, "⚠️ Command failed: Hermes didn't answer in time. Check that your Hermes server is running, then try again.")
    }

    // MARK: - Side agents (/background, /btw)

    /// A gateway frame as HermesClient hands it to AppState.
    private func frame(_ json: String) throws -> StreamEvent {
        let data = try XCTUnwrap(json.data(using: .utf8))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(StreamEventParser.parse(params: AnyCodable.from(object)))
    }

    /// `/btw` and `/background` start Hermes' side agents with their own
    /// RPCs: through `slash.exec` the slash worker prints the answer after
    /// the call has returned, so it never reached the chat.
    func testSideAgentCommandsUseTheirOwnRPCs() async throws {
        let recorder = SlashCallRecorder()
        let started = SideAgentRecorder()
        var operations = ChatResumeLifecycleOperations(
            executeSlash: { _, _, command in
                recorder.recordSlashExec(command: command)
                return .object(["type": .string("exec"), "output": .string("")])
            }
        )
        operations.startSideAgent = { _, kind, sessionID, text in
            started.calls.append((kind, sessionID, text))
            return kind == .btw ? "btw_1" : "bg_1"
        }
        let harness = makeHarness(lifecycleOperations: operations)
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/btw what did we decide?")
        _ = await harness.appState.submitComposer(text: "/bg summarize the logs")
        _ = await harness.appState.submitComposer(text: "/background check the build")

        XCTAssertEqual(recorder.slashExecCount, 0)
        XCTAssertEqual(started.calls.map(\.kind), [.btw, .background, .background])
        XCTAssertEqual(started.calls.map(\.text), ["what did we decide?", "summarize the logs", "check the build"])
        XCTAssertEqual(Set(started.calls.map(\.sessionID)), ["composer-origin"])
        XCTAssertEqual(harness.appState.messages.filter { $0.role == .system }.count, 3, "each start says where the answer will land")
    }

    /// The /btw start flow records its chat before the start returns, so an
    /// answer that comes first, after the chat left the screen, is saved for
    /// that chat rather than drawn in the one shown (#3405, #3444).
    func testASideAgentAnswerBeforeItsStartReturnsIsSavedForItsChat() async throws {
        final class AppBox { weak var app: AppState? }
        let box = AppBox()
        let started = SideAgentRecorder()
        var operations = ChatResumeLifecycleOperations()
        operations.startSideAgent = { _, kind, sessionID, text in
            started.calls.append((kind, sessionID, text))
            guard let app = box.app else { return nil }
            XCTAssertNotNil(app.sideAgentProfilesBySession[sessionID], "recorded before the start returns")
            // The user opened another chat, and the answer came before the start's reply.
            app.activeSessionId = "chat-b"
            app.messages = []
            app.handleStreamEvent(.sideAgentComplete(
                sessionId: sessionID, kind: .btw, taskId: "btw_1", text: "Ship on Friday.", question: text
            ))
            return "btw_1"
        }
        let harness = makeHarness(lifecycleOperations: operations)
        box.app = harness.appState
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin, session("chat-b")]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/btw what did we decide?")

        XCTAssertEqual(started.calls.map(\.sessionID), ["composer-origin"])
        XCTAssertFalse(harness.appState.messages.contains { $0.content.contains("Ship on Friday.") },
                       "the chat on screen doesn't show another chat's answer")
        XCTAssertTrue(harness.appState.cachedLocalNoteRowsForTesting("composer-origin")
            .contains { $0.content.contains("Ship on Friday.") }, "saved for the chat it was asked in")
    }

    /// A gateway without the side-agent RPCs keeps the old slash path, and
    /// a command without text goes there too for its usage line.
    func testSideAgentCommandFallsBackToSlashExec() async throws {
        let recorder = SlashCallRecorder()
        let started = SideAgentRecorder()
        var operations = ChatResumeLifecycleOperations(
            executeSlash: { _, _, command in
                recorder.recordSlashExec(command: command)
                return .object(["type": .string("exec"), "output": .string("legacy output")])
            }
        )
        operations.startSideAgent = { _, kind, sessionID, text in
            started.calls.append((kind, sessionID, text))
            throw RpcError(code: -32601, message: "unknown method: prompt.btw")
        }
        let harness = makeHarness(lifecycleOperations: operations)
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/btw what did we decide?")
        _ = await harness.appState.submitComposer(text: "/background")

        XCTAssertEqual(started.calls.count, 1, "no text: nothing to start")
        XCTAssertEqual(recorder.slashExecCommands, ["btw what did we decide?", "background"])
        XCTAssertEqual(harness.appState.messages.last?.content, "legacy output")
    }

    /// The answers arrive later as `btw.complete` / `background.complete`
    /// and land in the chat as a note, without touching the running turn.
    func testSideAgentAnswersLandInTheChat() throws {
        let harness = makeHarness()
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id
        harness.appState.handleStreamEvent(.messageStart(sessionId: "composer-origin"))
        XCTAssertTrue(harness.appState.isBusy)

        harness.appState.handleStreamEvent(try frame(#"""
        {"type": "btw.complete", "session_id": "composer-origin", "payload": {"task_id": "btw_1a2b3c", "question": "what did we decide?", "text": "Ship on Friday."}}
        """#))
        harness.appState.handleStreamEvent(try frame(#"""
        {"type": "background.complete", "session_id": "composer-origin", "payload": {"task_id": "bg_4d5e6f", "text": "Logs are clean."}}
        """#))

        let notes = harness.appState.messages.filter { $0.role == .system }.map(\.content)
        XCTAssertEqual(notes, ["[btw \"what did we decide?\"]\nShip on Friday.", "[bg bg_4d5e6f]\nLogs are clean."])
        XCTAssertTrue(harness.appState.isBusy, "a side agent finishing doesn't end the main turn")
    }

    /// Hermes keeps no copy of a side agent's answer, so one that lands
    /// while a reconcile is open must still show when that reconcile is
    /// dropped instead of committed (here: a compaction under a live turn).
    func testSideAgentAnswerDuringADroppedReconcileStillLands() throws {
        let harness = makeHarness()
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id
        harness.appState.handleStreamEvent(.messageStart(sessionId: origin.id))
        _ = harness.appState.beginReconciliation()

        harness.appState.handleStreamEvent(try frame(#"""
        {"type": "btw.complete", "session_id": "composer-origin", "payload": {"task_id": "btw_1a2b3c", "question": "what did we decide?", "text": "Ship on Friday."}}
        """#))
        harness.appState.handleStreamEvent(.statusUpdate(sessionId: origin.id, kind: .compacted, text: nil))

        let notes = harness.appState.messages.filter { $0.role == .system }.map(\.content)
        XCTAssertEqual(notes, ["[btw \"what did we decide?\"]\nShip on Friday."])
    }

    /// A reconcile that settles shows the answer after it, once.
    func testSideAgentAnswerDuringASettledReconcileLandsOnce() throws {
        let harness = makeHarness()
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id
        let token = harness.appState.beginReconciliation()

        harness.appState.handleStreamEvent(try frame(#"""
        {"type": "background.complete", "session_id": "composer-origin", "payload": {"task_id": "bg_4d5e6f", "text": "Logs are clean."}}
        """#))
        XCTAssertTrue(harness.appState.messages.isEmpty, "held while the reconcile is open")
        _ = harness.appState.settleReconciliationAndPublish(token)

        let notes = harness.appState.messages.filter { $0.role == .system }.map(\.content)
        XCTAssertEqual(notes, ["[bg bg_4d5e6f]\nLogs are clean."])
    }

    // MARK: - Commands slash.exec refuses for Conduit (#1078 parity)

    func testSteerWhileIdleSendsTheMessageAsATurn() async throws {
        let recorder = SlashCallRecorder()
        var sent: [String] = []
        var operations = ChatResumeLifecycleOperations()
        operations.executeSlash = { _, _, command in
            recorder.recordSlashExec(command: command)
            return .object([:])
        }
        operations.refreshContext = { _, _ in }
        operations.sendPrompt = { _, _, text in
            sent.append(text)
            return .accepted
        }
        let harness = makeHarness(lifecycleOperations: operations)
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/steer check the logs")

        XCTAssertEqual(recorder.slashExecCount, 0, "Hermes refuses /steer through slash.exec")
        XCTAssertEqual(sent, ["check the logs"])
    }

    func testRefusedSteerKeepsTheDraft() async throws {
        let defaults = UserDefaults.standard
        let savedAutomatic = defaults.object(forKey: ChatTakeoverPreference.automaticKey)
        defaults.set(false, forKey: ChatTakeoverPreference.automaticKey)
        defer { defaults.set(savedAutomatic, forKey: ChatTakeoverPreference.automaticKey) }
        var sends = 0
        var operations = ChatResumeLifecycleOperations()
        operations.refreshContext = { _, _ in }
        operations.sendPrompt = { _, _, _ in
            sends += 1
            throw RpcError(
                code: 4090,
                message: "This chat is open in another Hermes window/terminal.",
                reason: "SESSION_NOT_OWNED"
            )
        }
        let harness = makeHarness(lifecycleOperations: operations)
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        let submitted = await harness.appState.submitComposer(text: "/steer check the logs")

        XCTAssertEqual(sends, 1)
        XCTAssertFalse(submitted, "A refused /steer send goes back to the composer like any other send")
    }

    private static let rewindTurns = SessionRewindSnapshot(
        turns: [
            .init(rowID: 11, text: "first ask"),
            .init(rowID: 14, text: nil),
            .init(rowID: 17, text: "latest ask")
        ],
        revision: 5,
        generation: 2
    )

    private static let dashboard = SavedDashboard(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000001420")!,
        label: "Home",
        normalizedURL: "https://one.example"
    )

    private func rewindHarness(
        savedDashboard: Bool = false,
        rewoundText: String = "first ask",
        rollback: ((RollbackMethod, String, [String: Any]) -> AnyCodable)? = nil,
        turns: SessionRewindSnapshot = AppStateSessionCompressTests.rewindTurns,
        reopens: Bool = false,
        snapshotRead: ((String) -> Void)? = nil,
        rewound: @escaping (Int, SessionRewindSnapshot) -> Void
    ) -> (appState: AppState, defaults: UserDefaults, suite: String) {
        var operations = ChatResumeLifecycleOperations(
            openSession: { _, _, _ in
                guard reopens else { throw URLError(.networkConnectionLost) }
                return SessionResumeResult(sessionId: "composer-origin", messages: [],
                                           snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)]))
            },
            refreshContext: { _, _ in }
        )
        operations.rewindSnapshot = { _, sessionID in
            snapshotRead?(sessionID)
            return turns
        }
        if let rollback {
            operations.rollback = { _, method, session, params in rollback(method, session, params) }
        }
        operations.rewindSession = { _, _, target, snapshot in
            rewound(target, snapshot)
            return SessionRewindReceipt(rewoundCount: 4, text: target == 11 ? rewoundText : nil)
        }
        let harness = makeHarness(
            lifecycleOperations: operations,
            dashboardRegistry: savedDashboard
                ? SavedDashboardRegistry(activeDashboardID: Self.dashboard.id, dashboards: [Self.dashboard])
                : nil
        )
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id
        return harness
    }

    func testUndoRewindsToTheNthNewestTurnAndPutsItBack() async throws {
        var rewinds: [(Int, Int?, Int?)] = []
        let harness = rewindHarness { target, snapshot in rewinds.append((target, snapshot.revision, snapshot.generation)) }

        _ = await harness.appState.submitComposer(text: "/undo 3")

        XCTAssertEqual(rewinds.map { $0.0 }, [11], "/undo 3 takes back the third newest user turn and everything after it")
        XCTAssertEqual(rewinds.first?.1, 5)
        XCTAssertEqual(rewinds.first?.2, 2)
        XCTAssertEqual(harness.appState.composerPrefillText, "first ask")
        XCTAssertEqual(
            harness.appState.messages.last?.content,
            "Took the message back, but the chat couldn't reload. Open it again to see the change. The message is in the composer.",
            "the harness's reopen fails, so the note says the chat on screen is stale"
        )
    }

    func testEditAndResendRewindsToThatMessageAndPutsItBack() async throws {
        var rewinds: [Int] = []
        let harness = rewindHarness { target, _ in rewinds.append(target) }
        let earlier = ChatMessage(id: "u1", role: .user, content: "first ask", timestamp: "", rowId: 11)
        harness.appState.messages = [
            earlier,
            ChatMessage(id: "a1", role: .assistant, content: "answer", timestamp: ""),
            ChatMessage(id: "u3", role: .user, content: "latest ask", timestamp: "", rowId: 17)
        ]

        await harness.appState.editAndResend(earlier, confirmedLaterTurns: true)

        XCTAssertEqual(rewinds, [11], "Edit and resend takes back that message and everything after it")
        XCTAssertEqual(harness.appState.composerPrefillText, "first ask")
    }

    /// A call's request goes back as the words its bubble shows, never the
    /// text the call added for Hermes.
    func testACallsRequestGoesBackWithoutWhatItCarriedForHermes() async throws {
        let sent = "(voice) book it" + WatchBridgeDelegation.contextMarker + "User: book it"
        let harness = rewindHarness(rewoundText: sent) { _, _ in }

        _ = await harness.appState.submitComposer(text: "/undo 3")

        XCTAssertEqual(harness.appState.composerPrefillText, "(voice) book it")
    }

    /// `hermes dashboard` gives the open chat a runtime id its resume
    /// doesn't know ("session not found", App Store review of build 259):
    /// the rewind's snapshot reads the chat by its stored id, and the
    /// rewind still names the open chat.
    func testEditAndResendReadsTheChatByItsStoredIDWhenTheOpenOneHasARuntimeID() async throws {
        var reads: [String] = []
        var rewinds: [Int] = []
        let harness = rewindHarness(snapshotRead: { reads.append($0) }) { target, _ in rewinds.append(target) }
        harness.appState.sessions = [session("stored-1", alternateIDs: ["runtime-1"])]
        harness.appState.activeSessionId = "runtime-1"
        let earlier = ChatMessage(id: "u1", role: .user, content: "first ask", timestamp: "", rowId: 11)
        harness.appState.messages = [
            earlier,
            ChatMessage(id: "a1", role: .assistant, content: "answer", timestamp: ""),
            ChatMessage(id: "u3", role: .user, content: "latest ask", timestamp: "", rowId: 17)
        ]

        await harness.appState.editAndResend(earlier, confirmedLaterTurns: true)

        // Read twice on `hermes dashboard`: again just before its unfenced
        // `/undo N` (issue 2431).
        XCTAssertEqual(reads, ["stored-1", "stored-1"], "Hermes' resume finds a chat by its stored id, never the runtime id")
        XCTAssertEqual(rewinds, [11])
        XCTAssertEqual(harness.appState.composerPrefillText, "first ask")
    }

    /// While a rewind counts the chat's turns, nothing else goes into it:
    /// a message then would be the turn `hermes dashboard`'s `/undo N` takes
    /// back.
    func testNothingIsSentWhileARewindCountsTheChatsTurns() async throws {
        var sends = 0
        var operations = ChatResumeLifecycleOperations()
        operations.refreshContext = { _, _ in }
        operations.sendPrompt = { _, _, _ in
            sends += 1
            return .accepted
        }
        let harness = makeHarness(lifecycleOperations: operations)
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id
        harness.appState.isRewindingTurns = true

        XCTAssertFalse(harness.appState.composerIsEnabled)
        let submitted = await harness.appState.submitComposer(text: "hello")
        let sent = await harness.appState.sendMessage("hello")

        XCTAssertFalse(submitted)
        XCTAssertFalse(sent)
        XCTAssertEqual(sends, 0)

        // A slash command's prompt refused meanwhile is kept for the rewind
        // to name when it is done, leaving the composer to the rewind's
        // words; a call's request says why the chat is busy.
        let client = try XCTUnwrap(harness.appState.client)
        await harness.appState.handleSlashResult(
            .object(["type": .string("send"), "message": .string("run the plan")]),
            depth: 0,
            aliasArgument: "",
            client: client,
            sessionID: origin.id,
            context: harness.appState.composerSubmissionContext()
        )
        XCTAssertEqual(sends, 0)
        XCTAssertEqual(harness.appState.composerPrefillText, "")
        XCTAssertNotNil(harness.appState.slashPromptRefusedDuringRewindIn)
        XCTAssertEqual(
            harness.appState.callRefusalMessageForOpenChat(),
            AppLocalization.string("Still taking a message back. Try again in a moment.")
        )
    }

    func testUndoNamesTheFilesLineHermesUndoAnsweredWith() async throws {
        var listed = 0
        var operations = ChatResumeLifecycleOperations(
            openSession: { _, _, _ in throw URLError(.networkConnectionLost) },
            refreshContext: { _, _ in }
        )
        operations.rewindSnapshot = { _, _ in Self.rewindTurns }
        operations.rollback = { _, _, _, _ in
            listed += 1
            return .object([:])
        }
        operations.rewindSession = { _, _, _, _ in
            SessionRewindReceipt(rewoundCount: 2, text: "latest ask", filesLine: "Changed files: notes.md")
        }
        let harness = makeHarness(lifecycleOperations: operations)
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/undo")

        XCTAssertEqual(listed, 0, "the dashboard's /undo already named the files")
        XCTAssertTrue(harness.appState.messages.last?.content.hasSuffix("Changed files: notes.md") ?? false,
                      harness.appState.messages.last?.content ?? "")
    }

    func testASlashPromptRefusedDuringARewindIsNamedAfterTheRewindsReopen() async throws {
        weak var appState: AppState?
        var operations = ChatResumeLifecycleOperations(
            // The reopen succeeds and replaces the transcript.
            openSession: { _, _, _ in
                SessionResumeResult(
                    sessionId: "composer-origin",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in }
        )
        operations.rewindSnapshot = { _, _ in Self.rewindTurns }
        operations.rewindSession = { _, _, _, _ in
            // A slash command's prompt refused while the rewind runs.
            appState?.slashPromptRefusedDuringRewindIn = "composer-origin"
            return SessionRewindReceipt(rewoundCount: 2, text: "latest ask", filesLine: nil)
        }
        let harness = makeHarness(lifecycleOperations: operations)
        appState = harness.appState
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/undo")

        XCTAssertNil(harness.appState.slashPromptRefusedDuringRewindIn)
        XCTAssertEqual(
            harness.appState.messages.last?.content,
            AppLocalization.string("A command's message wasn't sent while a message was being taken back. Run the command again.")
        )
    }

    /// A rewind holds the chat through its reopen (issue 2381): a second
    /// rewind can't start and reopen over the first one's notes, and a
    /// prefill refused meanwhile is named once, after the reopen.
    func testASecondRewindWaitsForTheFirstsReopen() async throws {
        var rewinds = 0
        var reopens = 0
        var releaseReopen: CheckedContinuation<Void, Never>?
        var operations = ChatResumeLifecycleOperations(
            openSession: { _, _, _ in
                reopens += 1
                if reopens == 1 { await withCheckedContinuation { releaseReopen = $0 } }
                return SessionResumeResult(
                    sessionId: "composer-origin",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in }
        )
        operations.rewindSnapshot = { _, _ in Self.rewindTurns }
        operations.rewindSession = { _, _, _, _ in
            rewinds += 1
            return SessionRewindReceipt(rewoundCount: 1, text: "latest ask", filesLine: nil)
        }
        let harness = makeHarness(lifecycleOperations: operations)
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id
        let appState = harness.appState

        let first = Task { @MainActor in await appState.submitComposer(text: "/undo") }
        for _ in 0..<500 where releaseReopen == nil { await Task.yield() }
        let release = try XCTUnwrap(releaseReopen, "the first rewind reached its reopen")

        XCTAssertTrue(appState.isRewindingTurns, "the reopen is still the rewind's")
        XCTAssertFalse(appState.composerIsEnabled)
        _ = await appState.submitComposer(text: "/undo")
        XCTAssertEqual(rewinds, 1, "no second rewind starts under the first one's reopen")
        let client = try XCTUnwrap(appState.client)
        await appState.handleSlashResult(
            .object(["type": .string("prefill"), "message": .string("a command's draft")]),
            depth: 0,
            aliasArgument: "",
            client: client,
            sessionID: origin.id,
            context: appState.composerSubmissionContext()
        )
        XCTAssertNotNil(appState.slashPromptRefusedDuringRewindIn, "a prefill now would be replaced by the rewind's words")

        release.resume()
        _ = await first.value

        XCTAssertFalse(appState.isRewindingTurns)
        XCTAssertEqual(appState.composerPrefillText, "latest ask", "the composer holds the words taken back")
        let refusal = AppLocalization.string("A command's message wasn't sent while a message was being taken back. Run the command again.")
        XCTAssertEqual(appState.messages.filter { $0.content == refusal }.count, 1, "named once, after the reopen")
        XCTAssertEqual(appState.messages.last?.content, refusal)
    }

    /// A refusal an older rewind in another chat still owes isn't named by
    /// a rewind in this one (issue 2396).
    func testARewindDoesntNameAnotherChatsRefusal() async throws {
        weak var appState: AppState?
        var operations = ChatResumeLifecycleOperations(
            openSession: { _, _, _ in
                SessionResumeResult(
                    sessionId: "composer-origin",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in }
        )
        operations.rewindSnapshot = { _, _ in Self.rewindTurns }
        operations.rewindSession = { _, _, _, _ in
            // Chat A's /retry send, refused while this rewind in B runs.
            appState?.slashPromptRefusedDuringRewindIn = "chat-a"
            return SessionRewindReceipt(rewoundCount: 2, text: "latest ask", filesLine: nil)
        }
        let harness = makeHarness(lifecycleOperations: operations)
        appState = harness.appState
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin, session("chat-a")]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/undo")

        XCTAssertNil(harness.appState.slashPromptRefusedDuringRewindIn)
        XCTAssertFalse(harness.appState.messages.contains {
            $0.content == AppLocalization.string("A command's message wasn't sent while a message was being taken back. Run the command again.")
        })
    }

    func testARefusedSlashPromptsNoteStaysOutOfAChatOpenedDuringTheRewind() async throws {
        weak var appState: AppState?
        var operations = ChatResumeLifecycleOperations(
            openSession: { _, _, _ in throw URLError(.networkConnectionLost) },
            refreshContext: { _, _ in }
        )
        operations.rewindSnapshot = { _, _ in Self.rewindTurns }
        operations.rewindSession = { _, _, _, _ in
            appState?.slashPromptRefusedDuringRewindIn = "composer-origin"
            // The reader opens another chat while the rewind runs.
            appState?.activeSessionId = "elsewhere"
            return SessionRewindReceipt(rewoundCount: 2, text: "latest ask", filesLine: nil)
        }
        let harness = makeHarness(lifecycleOperations: operations)
        appState = harness.appState
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin, session("elsewhere")]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/undo")

        XCTAssertFalse(harness.appState.messages.contains {
            $0.content == AppLocalization.string("A command's message wasn't sent while a message was being taken back. Run the command again.")
        })
    }

    func testEditAndResendPutsTheWordsBackIntoTheirChatsDraftWithTheQuoteAsItsChip() async throws {
        var rewinds: [Int] = []
        let sent = ReplyQuoteEnvelope.outboundText(quoting: "Earlier answer", message: "first ask")
        let harness = rewindHarness(savedDashboard: true, rewoundText: sent) { target, _ in rewinds.append(target) }
        let earlier = ChatMessage(id: "u1", role: .user, content: sent, timestamp: "", rowId: 11)
        harness.appState.messages = [earlier]
        let key = harness.appState.durableComposerDraftKeyOnScreen

        await harness.appState.editAndResend(earlier, confirmedLaterTurns: true)

        XCTAssertEqual(rewinds, [11])
        let request = try XCTUnwrap(harness.appState.composerRestoreRequests.last)
        XCTAssertEqual(request.key, key, "Into the draft of the chat it was tapped in")
        XCTAssertEqual(request.dashboardID, Self.dashboard.id)
        XCTAssertEqual(request.draft.text, "first ask")
        XCTAssertEqual(request.draft.replyReference?.text, "Earlier answer")
        XCTAssertEqual(harness.appState.composerPrefillText, "", "Not as a prefill, which would replace what's typed")
    }

    func testEditAndResendTakesNothingBackWhenHermesHasLaterMessagesNobodyConfirmed() async throws {
        var rewinds: [Int] = []
        let harness = rewindHarness { target, _ in rewinds.append(target) }
        // The transcript here ends at this message; Hermes' history has two
        // more turns, sent from another device.
        let earlier = ChatMessage(id: "u1", role: .user, content: "first ask", timestamp: "", rowId: 11)
        harness.appState.messages = [earlier]

        await harness.appState.editAndResend(earlier, confirmedLaterTurns: false)

        XCTAssertEqual(rewinds, [])
        XCTAssertEqual(
            harness.appState.messages.last?.content,
            "This chat has newer messages. Try Edit and resend again to see what it takes back."
        )
    }

    func testEditAndResendRefusalNamesNoSlashCommand() {
        XCTAssertEqual(
            AppState.editFailureNote(error: RpcError(code: 4001, message: "unsupported_command", reason: "unsupported_command")),
            "This Hermes can't take a message back. Update Hermes to edit and resend."
        )
        XCTAssertEqual(
            AppState.editFailureNote(error: RpcError(code: 4009, message: "session_busy", reason: "session_busy")),
            "Wait for the reply to finish, or /stop it, then try again."
        )
    }

    func testEditAndResendOfAMessageNotInTheHistoryTakesNothingBack() async throws {
        var rewinds: [Int] = []
        let harness = rewindHarness { target, _ in rewinds.append(target) }
        let unknown = ChatMessage(id: "u9", role: .user, content: "never saved", timestamp: "")
        harness.appState.messages = [unknown]

        await harness.appState.editAndResend(unknown, confirmedLaterTurns: true)

        XCTAssertEqual(rewinds, [])
        XCTAssertEqual(
            harness.appState.messages.last?.content,
            "Couldn't find that message in the chat's history. Open the chat again, then try once more."
        )
    }

    func testRollbackWordsReadAsDesktopReadsThem() {
        XCTAssertEqual(RollbackRequest(argument: "")?.method, .list)
        XCTAssertEqual(RollbackRequest(argument: "ls")?.method, .list)
        XCTAssertNil(RollbackRequest(argument: "list --all"))
        XCTAssertEqual(RollbackRequest(argument: "diff 2"), RollbackRequest(method: .diff, hash: "2", filePath: nil, all: false))
        XCTAssertNil(RollbackRequest(argument: "diff"))
        XCTAssertEqual(
            RollbackRequest(argument: "3 src/my file.swift --all"),
            RollbackRequest(method: .restore, hash: "3", filePath: "src/my file.swift", all: true)
        )
        XCTAssertEqual(RollbackRequest(argument: "abc123")?.params as NSDictionary?, ["hash": "abc123"] as NSDictionary)
    }

    func testRollbackListsTheChatsCheckpointsNumberedForRestore() async throws {
        var calls: [(RollbackMethod, String)] = []
        let harness = rewindHarness(rollback: { method, session, _ in
            calls.append((method, session))
            return .object([
                "enabled": .bool(true),
                "checkpoints": .array([
                    .object(["hash": .string("0123456789abcdef"), "timestamp": .string("2026-11-13 10:00"), "message": .string("before write_file")]),
                    .object(["hash": .string("fedcba9876543210"), "timestamp": .string("2026-11-13 09:00"), "message": .string("")])
                ])
            ])
        }) { _, _ in }

        _ = await harness.appState.submitComposer(text: "/rollback")

        XCTAssertEqual(calls.map(\.0), [.list])
        XCTAssertEqual(calls.first?.1, "composer-origin")
        let note = try XCTUnwrap(harness.appState.messages.last?.content)
        XCTAssertTrue(note.contains("1. 01234567  2026-11-13 10:00  before write_file"), note)
        XCTAssertTrue(note.contains("2. fedcba98  2026-11-13 09:00"), note)
    }

    func testRollbackWithCheckpointsOffSaysHowToTurnThemOn() {
        XCTAssertEqual(
            AppState.checkpointList(["enabled": .bool(false), "checkpoints": .array([])]),
            "File checkpoints are off for this chat. Turn them on with checkpoints.enabled in Hermes' config.yaml."
        )
    }

    func testAWholeRollbackThatTookTurnsBackOpensTheChatAgain() async throws {
        var params: [[String: Any]] = []
        let harness = rewindHarness(rollback: { method, _, sent in
            XCTAssertEqual(method, .restore)
            params.append(sent)
            return .object(["success": .bool(true), "restored_to": .string("0123456789abcdef"), "history_removed": .number(2)])
        }) { _, _ in }

        _ = await harness.appState.submitComposer(text: "/rollback 1")

        XCTAssertEqual(params.first?["hash"] as? String, "1")
        XCTAssertNil(params.first?["file_path"])
        XCTAssertEqual(
            harness.appState.messages.last?.content,
            "Restored checkpoint 01234567.\nMessages taken back from this chat: 2\n\nOpen the chat again to see the messages the restore took back.",
            "the note goes under the reopen; the harness's reopen fails, so it says the chat on screen is stale"
        )
    }

    func testAWholeRollbackNoteStaysUnderTheReloadedChat() async throws {
        let harness = rewindHarness(rollback: { _, _, _ in
            .object(["success": .bool(true), "restored_to": .string("0123456789abcdef"), "history_removed": .number(2)])
        }, reopens: true) { _, _ in }

        _ = await harness.appState.submitComposer(text: "/rollback 1")

        XCTAssertEqual(
            harness.appState.messages.last?.content,
            "Restored checkpoint 01234567.\nMessages taken back from this chat: 2",
            "the reopen reloads the transcript first, then the note goes under it"
        )
    }

    func testUndoNamesTheFilesTheUndoneTurnsChangedEvenWhenTheChatCouldntReload() async throws {
        var reads: [(RollbackMethod, [String: Any])] = []
        let turns = SessionRewindSnapshot(
            turns: [.init(rowID: 11, text: "first ask", timestamp: 1_700_000_000), .init(rowID: 17, text: "latest ask")],
            revision: 5,
            generation: 2
        )
        let harness = rewindHarness(rollback: { method, _, params in
            reads.append((method, params))
            return .object(["enabled": .bool(true), "checkpoints": .array([]),
                            "undo_hint": .object(["text": .string("Files changed: app.py. /rollback 1 restores them.")])])
        }, turns: turns) { _, _ in }

        _ = await harness.appState.submitComposer(text: "/undo 2")

        XCTAssertEqual(reads.map(\.0), [.list])
        XCTAssertEqual(reads.first?.1["undo_since"] as? Double, 1_700_000_000)
        XCTAssertEqual(reads.first?.1["undo_message_id"] as? Int, 11)
        XCTAssertEqual(
            harness.appState.messages.last?.content,
            "Took the message back, but the chat couldn't reload. Open it again to see the change. The message is in the composer.\n\nFiles changed: app.py. /rollback 1 restores them.",
            "the harness's reopen fails; Hermes' files line still goes under the note"
        )
        XCTAssertEqual(harness.appState.composerPrefillText, "first ask")
    }

    func testUndoBeyondTheTranscriptRewindsNothing() async throws {
        var rewinds: [Int] = []
        let harness = rewindHarness { target, _ in rewinds.append(target) }

        _ = await harness.appState.submitComposer(text: "/undo 4")

        XCTAssertEqual(rewinds, [])
        XCTAssertEqual(harness.appState.messages.last?.content, "There's no message to undo.")
    }

    /// `hermes dashboard`'s `/undo N` counts N in the snapshot and has no
    /// fence: a turn another writer added between the snapshot and the
    /// undo would shift what it takes back. The turns are read again just
    /// before it, and a chat that moved is refused (issue 2431).
    func testADashboardUndoIsRefusedWhenTheChatMovedSinceItsSnapshot() async throws {
        var rewinds: [Int] = []
        var reads = 0
        var operations = ChatResumeLifecycleOperations()
        operations.rewindSnapshot = { _, _ in
            reads += 1
            let moved: [SessionRewindSnapshot.Turn] = reads == 1 ? [] : [.init(rowID: 20, text: "from another device")]
            return SessionRewindSnapshot(turns: Self.rewindTurns.turns + moved, revision: nil, generation: nil)
        }
        operations.rewindSession = { _, _, target, _ in
            rewinds.append(target)
            return SessionRewindReceipt(rewoundCount: 2, text: nil)
        }
        let harness = makeHarness(lifecycleOperations: operations)
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/undo 2")

        XCTAssertEqual(reads, 2)
        XCTAssertEqual(rewinds, [], "nothing is taken back from a chat that moved")
        XCTAssertEqual(
            harness.appState.messages.last?.content,
            "This chat changed while the message was being taken back, so nothing was taken back. Try again."
        )
        XCTAssertFalse(harness.appState.isRewindingTurns)
    }

    func testUndoWithAWordShowsUsage() async throws {
        var rewinds: [Int] = []
        let harness = rewindHarness { target, _ in rewinds.append(target) }

        _ = await harness.appState.submitComposer(text: "/undo all")

        XCTAssertEqual(rewinds, [])
        XCTAssertTrue(harness.appState.messages.last?.content.hasPrefix("Usage: /undo [N].") ?? false)
    }

    /// /retry is typed in the composer, but the message it sends again left
    /// it before: it doesn't come out of it a second time (SentBubbleDrip).
    func testARetriedMessageDoesntLeaveTheComposerAgain() async throws {
        let harness = rewindHarness(
            turns: SessionRewindSnapshot(turns: [.init(rowID: 11, text: "first ask")], revision: 5, generation: 2),
            reopens: true
        ) { _, _ in }
        let before = harness.appState.chatScrollRequest

        _ = await SentBubbleDeparture.$isUnderWay.withValue(true) {
            await harness.appState.submitComposer(text: "/retry")
        }

        XCTAssertGreaterThan(harness.appState.chatScrollRequest, before, "the message was sent again")
        XCTAssertNil(harness.appState.composerDeparture)
    }

    func testRetryOfAPictureTurnTakesNothingBack() async throws {
        var rewinds: [Int] = []
        var operations = ChatResumeLifecycleOperations()
        operations.rewindSnapshot = { _, _ in
            SessionRewindSnapshot(turns: [.init(rowID: 11, text: "first ask"), .init(rowID: 14, text: nil)], revision: 1, generation: 1)
        }
        operations.rewindSession = { _, _, target, _ in
            rewinds.append(target)
            return SessionRewindReceipt(rewoundCount: 2, text: nil)
        }
        let harness = makeHarness(lifecycleOperations: operations)
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/retry")

        XCTAssertEqual(rewinds, [], "Refused before anything is archived, as Hermes does")
        XCTAssertEqual(harness.appState.messages.last?.content, "/retry can only send a text message again.")
    }

    /// A turn whose stored words hold a clip line rewinds with no text, so
    /// Edit and resend refuses before taking anything back (#4762's review).
    func testEditOfATurnWithNoTextTakesNothingBack() async throws {
        var rewinds: [Int] = []
        var operations = ChatResumeLifecycleOperations()
        operations.rewindSnapshot = { _, _ in
            SessionRewindSnapshot(turns: [.init(rowID: 11, text: "first ask"), .init(rowID: 14, text: nil)], revision: 1, generation: 1)
        }
        operations.rewindSession = { _, _, target, _ in
            rewinds.append(target)
            return SessionRewindReceipt(rewoundCount: 1, text: nil)
        }
        let harness = makeHarness(lifecycleOperations: operations)
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id
        let clipTurn = ChatMessage(id: "u2", role: .user, content: "Look", timestamp: "", rowId: 14)
        harness.appState.messages = [clipTurn]

        await harness.appState.editAndResend(clipTurn, confirmedLaterTurns: true)

        XCTAssertEqual(rewinds, [], "Refused before anything is taken back")
        XCTAssertEqual(harness.appState.messages.last?.content, "Only a typed message can be edited and sent again.")
    }

    func testSteerSendsASlashMessageAsTyped() async throws {
        let recorder = SlashCallRecorder()
        var sent: [String] = []
        var operations = ChatResumeLifecycleOperations()
        operations.executeSlash = { _, _, command in
            recorder.recordSlashExec(command: command)
            return .object([:])
        }
        operations.refreshContext = { _, _ in }
        operations.sendPrompt = { _, _, text in
            sent.append(text)
            return .accepted
        }
        let harness = makeHarness(lifecycleOperations: operations)
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/s /status is wrong")

        XCTAssertEqual(recorder.slashExecCount, 0, "The message must not run as /status")
        XCTAssertEqual(sent, ["/status is wrong"])
    }

    func testBareQueueListsTheEmptyQueue() async throws {
        let recorder = SlashCallRecorder()
        var operations = ChatResumeLifecycleOperations()
        operations.executeSlash = { _, _, command in
            recorder.recordSlashExec(command: command)
            return .object([:])
        }
        let harness = makeHarness(lifecycleOperations: operations)
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/queue")

        XCTAssertEqual(recorder.slashExecCount, 0)
        XCTAssertEqual(
            harness.appState.messages.last?.content,
            "Nothing is queued. " + AppState.queueSlashUsage
        )
    }

    /// `/queue list`, `edit`, `rm`, `move` and `clear` act on the dock's
    /// rows with its own verbs, numbered as `/queue list` numbers them.
    func testQueueCommandsRunOnTheChatsQueue() async throws {
        let harness = makeHarness()
        let store = harness.appState.authorityQueue
        func row(_ id: String, _ text: String, _ sequence: Int, canEdit: Bool = true) -> QueuedPrompt {
            QueuedPrompt(object: [
                "admission_id": .string(id), "input_id": .string("in-\(id)"), "text": .string(text),
                "status": .string("queued"), "sequence": .number(Double(sequence)),
                "controls": .array(canEdit ? [.string("steer"), .string("replace")] : [.string("steer")])
            ])!
        }
        store.apply([row("a1", "first one", 1), row("a2", "second one", 2), row("a3", "third one", 3, canEdit: false)], for: "s1")
        let calls = QueueSlashCalls()
        let cancel: (QueuedPrompt) async -> Bool = { calls.cancelled.append($0.admissionID); store.drop($0.admissionID); return true }
        let cancelAll: ([QueuedPrompt]) async -> Int = { rows in
            calls.batches += 1
            for row in rows { calls.cancelled.append(row.admissionID); store.drop(row.admissionID) }
            return rows.count
        }
        let edit: (QueuedPrompt, String) async -> Bool = { calls.edited.append(($0.admissionID, $1)); store.drop($0.admissionID); return true }
        func run(_ argument: String) async -> String {
            guard case .queue(let plan) = AppState.steerOrQueueMessage(name: "queue", argument: argument) else { return "not a queue command" }
            return await harness.appState.runQueueSlash(plan, store: store, cancel: cancel, cancelAll: cancelAll, edit: edit)
        }

        let list = await run("list")
        XCTAssertEqual(list, "Queued (3):\n1. first one\n2. second one\n3. third one")
        let refusedEdit = await run("edit 3 other words")
        XCTAssertTrue(refusedEdit.contains("can’t edit queue item 3"), refusedEdit)
        XCTAssertTrue(calls.edited.isEmpty)
        let moved = await run("move 1 2")
        XCTAssertTrue(moved.contains("can’t be moved"), moved)
        let missing = await run("rm 9")
        XCTAssertEqual(missing, "Queue item 9 not found. Messages waiting: 3")
        let unchanged = await run("edit 1 first one")
        XCTAssertEqual(unchanged, "Queue item 1 already says that.")
        XCTAssertTrue(calls.edited.isEmpty, "the same words aren't sent again")
        // The dock already changing a row: said so, nothing sent, no stale notice.
        store.setWorking("a1", true)
        store.notice = "An earlier refusal."
        let busyRemove = await run("rm 1")
        XCTAssertEqual(busyRemove, "Queue item 1 is already being changed. Try again in a moment.")
        XCTAssertTrue(calls.cancelled.isEmpty)
        store.setWorking("a1", false)
        // An earlier action's notice is never reported as this one's refusal.
        guard case .queue(let rmFirst) = AppState.steerOrQueueMessage(name: "queue", argument: "rm 1") else { return XCTFail("rm") }
        let silent: (QueuedPrompt) async -> Bool = { _ in false }
        let staleRemove = await harness.appState.runQueueSlash(rmFirst, store: store, cancel: silent, cancelAll: cancelAll, edit: edit)
        XCTAssertEqual(staleRemove, "Hermes couldn't be reached. Check the queue before you try again.")
        XCTAssertTrue(calls.cancelled.isEmpty)
        store.notice = nil
        let edit1 = await run("edit 1 the first, reworded")
        XCTAssertEqual(calls.edited.map { $0.0 }, ["a1"])
        XCTAssertEqual(calls.edited.map { $0.1 }, ["the first, reworded"])
        XCTAssertTrue(edit1.hasPrefix("Updated queue item 1"), edit1)
        let removed = await run("rm 1")
        XCTAssertEqual(removed, "Removed queue item 1: second one")
        XCTAssertEqual(calls.cancelled, ["a2"])

        // A refusal leaves the row, and the note says why, as the dock would.
        let refuse: (QueuedPrompt) async -> Bool = { _ in store.notice = "That message isn't waiting any more."; return false }
        let refuseAll: ([QueuedPrompt]) async -> Int = { _ in store.notice = "That message isn't waiting any more."; return 0 }
        guard case .queue(let clear) = AppState.steerOrQueueMessage(name: "queue", argument: "clear") else { return XCTFail("clear") }
        let refused = await harness.appState.runQueueSlash(clear, store: store, cancel: refuse, cancelAll: refuseAll, edit: edit)
        XCTAssertEqual(refused, "Removed from the queue: 0\nThat message isn't waiting any more.")
        XCTAssertNil(store.notice, "said once, in the note")
        // A refused remove says why even when the row already left the store.
        guard case .queue(let rm) = AppState.steerOrQueueMessage(name: "queue", argument: "rm 1") else { return XCTFail("rm") }
        let refusedRemove = await harness.appState.runQueueSlash(rm, store: store, cancel: refuse, cancelAll: refuseAll, edit: edit)
        XCTAssertEqual(refusedRemove, "That message isn't waiting any more.")
        // A row the dock is changing is left to it and named; the rest go in one batch.
        store.setWorking("a3", true)
        let busyClear = await run("clear")
        XCTAssertEqual(busyClear, "Removed from the queue: 0\nQueue item 1 is already being changed. Try again in a moment.")
        XCTAssertEqual(calls.batches, 0, "nothing free to send")
        store.setWorking("a3", false)
        let cleared = await run("clear")
        XCTAssertEqual(cleared, "Removed from the queue: 1")
        XCTAssertEqual(calls.cancelled, ["a2", "a3"])
        XCTAssertEqual(calls.batches, 1, "clear is one batch, pinned to the chat it began in")

        // `hermes dashboard` shows the gateway's queue without its verbs.
        store.apply([row("b1", "waits", 1)], for: "s1", readOnly: true)
        let readOnlyRemove = await run("rm 1")
        XCTAssertTrue(readOnlyRemove.contains("can’t change it"), readOnlyRemove)
        XCTAssertEqual(calls.cancelled, ["a2", "a3"])
    }

    func testStopEndsThisChatsBackgroundProcesses() async throws {
        let recorder = SlashCallRecorder()
        var stopped: [String] = []
        var operations = ChatResumeLifecycleOperations()
        operations.executeSlash = { _, _, command in
            recorder.recordSlashExec(command: command)
            return .object([:])
        }
        operations.stopProcesses = { _, sessionID in
            stopped.append(sessionID)
            return 2
        }
        let harness = makeHarness(lifecycleOperations: operations)
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/stop")

        XCTAssertEqual(recorder.slashExecCount, 0)
        XCTAssertEqual(stopped, ["composer-origin"])
        XCTAssertEqual(harness.appState.messages.last?.content, "Background processes stopped: 2")
    }

    func testReloadMCPAsksFirstThenGoesAheadWithNow() async throws {
        let recorder = SlashCallRecorder()
        var calls: [(String, Bool, Bool)] = []
        var operations = ChatResumeLifecycleOperations()
        operations.executeSlash = { _, _, command in
            recorder.recordSlashExec(command: command)
            return .object([:])
        }
        operations.reloadMCP = { _, sessionID, confirm, always in
            calls.append((sessionID, confirm, always))
            return confirm
                ? MCPReloadOutcome(needsConfirmation: false, message: nil)
                : MCPReloadOutcome(needsConfirmation: true, message: "Reloading MCP refreshes every chat of this profile.")
        }
        let harness = makeHarness(lifecycleOperations: operations)
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/reload-mcp")
        XCTAssertEqual(
            harness.appState.messages.last?.content,
            "Reloading MCP refreshes every chat of this profile.\nSend /reload-mcp now to reload."
        )
        _ = await harness.appState.submitComposer(text: "/reload_mcp now")
        XCTAssertEqual(harness.appState.messages.last?.content, "MCP servers reloaded.")
        _ = await harness.appState.submitComposer(text: "/reload-mcp always")

        XCTAssertEqual(recorder.slashExecCount, 0)
        XCTAssertEqual(calls.map(\.0), ["composer-origin", "composer-origin", "composer-origin"])
        XCTAssertEqual(calls.map(\.1), [false, true, true])
        XCTAssertEqual(calls.map(\.2), [false, false, true])
    }

    func testReloadSkillsSaysWhatChangedAndRereadsTheCatalog() async throws {
        let recorder = SlashCallRecorder()
        var reloaded: [String] = []
        var catalogReads = 0
        var operations = ChatResumeLifecycleOperations()
        operations.executeSlash = { _, _, command in
            recorder.recordSlashExec(command: command)
            return .object([:])
        }
        operations.reloadSkills = { _, sessionID in
            reloaded.append(sessionID)
            return "Reloading skills...\nAdded skills:\n  - trip-planner\n12 skill(s) available"
        }
        operations.loadSlashCommands = { catalogReads += 1 }
        let harness = makeHarness(lifecycleOperations: operations)
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id
        let readsBefore = catalogReads

        _ = await harness.appState.submitComposer(text: "/reload-skills")

        XCTAssertEqual(recorder.slashExecCount, 0)
        XCTAssertEqual(reloaded, ["composer-origin"])
        XCTAssertEqual(
            harness.appState.messages.last?.content,
            "Reloading skills...\nAdded skills:\n  - trip-planner\n12 skill(s) available"
        )
        XCTAssertEqual(catalogReads, readsBefore + 1, "New skill commands reach the suggestions")
    }

    func testHermesNewReloadSpellingRunsTheSameReloads() async throws {
        let recorder = SlashCallRecorder()
        var calls: [(Bool, Bool)] = []
        var skills = 0
        var operations = ChatResumeLifecycleOperations()
        operations.executeSlash = { _, _, command in
            recorder.recordSlashExec(command: command)
            return .object([:])
        }
        operations.reloadMCP = { _, _, confirm, always in
            calls.append((confirm, always))
            return MCPReloadOutcome(needsConfirmation: false, message: nil)
        }
        operations.reloadSkills = { _, _ in
            skills += 1
            return "12 skill(s) available"
        }
        let harness = makeHarness(lifecycleOperations: operations)
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/reload mcp now")
        _ = await harness.appState.submitComposer(text: "/reload Skills")
        _ = await harness.appState.submitComposer(text: "/reload")

        XCTAssertEqual(calls.map(\.0), [true])
        XCTAssertEqual(calls.map(\.1), [false])
        XCTAssertEqual(skills, 1)
        XCTAssertEqual(recorder.slashExecCount, 1, "Bare /reload is Hermes' own")
    }

    func testReloadCommandsFallBackToSlashExecWithoutTheVerbs() async throws {
        let recorder = SlashCallRecorder()
        var operations = ChatResumeLifecycleOperations()
        operations.executeSlash = { _, _, command in
            recorder.recordSlashExec(command: command)
            return .object([:])
        }
        var nativeTries: [String] = []
        operations.reloadMCP = { _, _, _, _ in
            nativeTries.append("mcp")
            throw RpcError(code: -32601, message: "Method not found")
        }
        operations.reloadSkills = { _, _ in
            nativeTries.append("skills")
            throw RpcError(code: -32601, message: "Method not found")
        }
        let harness = makeHarness(lifecycleOperations: operations)
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/reload-mcp")
        _ = await harness.appState.submitComposer(text: "/reload-skills")
        _ = await harness.appState.submitComposer(text: "/reload mcp")
        _ = await harness.appState.submitComposer(text: "/reload skills")

        XCTAssertEqual(nativeTries, ["mcp", "skills", "mcp", "skills"], "Each spelling tries the RPC first")
        XCTAssertEqual(
            recorder.slashExecCommands,
            ["reload-mcp", "reload-skills", "reload mcp", "reload skills"],
            "Then falls back to slash.exec as typed"
        )
    }

    func testRefusedCommandShowsHermesHintNotAFailure() async throws {
        var dispatched: [String] = []
        var operations = ChatResumeLifecycleOperations()
        operations.executeSlash = { _, _, _ in
            throw RpcError(
                code: 4001,
                message: "unsupported_command",
                reason: "unsupported_command",
                detail: "Run `hermes backup --quick` in a terminal."
            )
        }
        operations.dispatchCommand = { _, _, name, _ in
            dispatched.append(name)
            throw RpcError(code: 4018, message: "not a quick/plugin/bundle/skill command: \(name)")
        }
        let harness = makeHarness(lifecycleOperations: operations)
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/snapshot")

        XCTAssertEqual(dispatched, ["snapshot"], "The hidden name still goes to command.dispatch first")
        XCTAssertEqual(
            harness.appState.messages.last?.content,
            "Hermes doesn't run /snapshot for Conduit chats.\nRun `hermes backup --quick` in a terminal."
        )
    }

    /// Issue 4142: a quick command named like a command Hermes refuses for
    /// Conduit (`/update`) is still the user's; slash.exec's refusal sends it
    /// on to command.dispatch, which runs quick commands first. The cached
    /// catalog may be missing or stale, so dispatch, not the catalog, decides
    /// whether the quick command exists.
    func testQuickCommandNamedLikeARefusedCommandFallsBackToDispatch() async throws {
        var dispatched: [String] = []
        var operations = ChatResumeLifecycleOperations()
        operations.executeSlash = { _, _, _ in
            throw RpcError(code: 4001, message: "unsupported_command", reason: "unsupported_command", detail: "Run `hermes update` in a terminal.")
        }
        operations.dispatchCommand = { _, _, name, _ in
            dispatched.append(name)
            return .object(["type": .string("exec"), "output": .string("deployed")])
        }
        let harness = makeHarness(lifecycleOperations: operations)
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/update")
        XCTAssertEqual(dispatched, ["update"], "No catalog has loaded; the user's own /update still goes on to command.dispatch")
        XCTAssertEqual(harness.appState.messages.last?.content, "deployed")
    }

    /// A quick command named like a refused built-in that fails says so; the
    /// built-in's refusal is not the answer once the user's command ran.
    func testFailingQuickCommandNamedLikeARefusedCommandShowsItsFailure() async throws {
        var operations = ChatResumeLifecycleOperations()
        operations.executeSlash = { _, _, _ in
            throw RpcError(code: 4001, message: "unsupported_command", reason: "unsupported_command", detail: "Run `hermes update` in a terminal.")
        }
        operations.dispatchCommand = { _, _, _, _ in
            throw RpcError(code: 4018, message: "quick command failed with exit code 1")
        }
        let harness = makeHarness(lifecycleOperations: operations)
        installComposerClient(in: harness)
        let origin = session("composer-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id

        _ = await harness.appState.submitComposer(text: "/update")
        XCTAssertEqual(harness.appState.messages.last?.content, "⚠️ Command failed: quick command failed with exit code 1")
    }

    // MARK: - Goal, loop and heartbeat dock; /agents; the Folder's Work Here

    private func controlHarness(_ configure: (inout ChatResumeLifecycleOperations) -> Void) -> (appState: AppState, defaults: UserDefaults, suite: String) {
        var operations = ChatResumeLifecycleOperations(
            openSession: { _, _, _ in throw URLError(.networkConnectionLost) }
        )
        configure(&operations)
        let harness = makeHarness(lifecycleOperations: operations)
        installComposerClient(in: harness)
        let origin = session("composer-origin", storedID: "stored-origin")
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = origin.id
        return harness
    }

    private static let goalSnapshot = SessionControlSnapshot(
        goal: .init(title: "Ship the release", status: "active", turnsUsed: 2, maxTurns: 20, subgoals: ["tests pass"], pausedReason: nil, lastReason: nil),
        revision: "r1"
    )

    func testAgentsOpensTheAgentsSheetInsteadOfAskingHermes() async throws {
        var slashExecs: [String] = []
        let harness = controlHarness { operations in
            operations.executeSlash = { _, _, command in
                slashExecs.append(command)
                return .object([:])
            }
        }

        _ = await harness.appState.submitComposer(text: "/tasks")

        XCTAssertTrue(harness.appState.showAgentsSheet, "/agents (and its /tasks) opens the chat's agents and processes")
        XCTAssertEqual(slashExecs, [], "slash.exec refuses /agents for app chats")
    }

    /// `/restart`, which slash.exec refuses for app chats, opens the
    /// Gateway sheet, which asks before restarting when a restart can be
    /// offered (none here: no dashboard sign-in), and suggests itself
    /// (issue 4292).
    func testRestartOpensTheGatewaySheetInsteadOfAskingHermes() async throws {
        var slashExecs: [String] = []
        let harness = controlHarness { operations in
            operations.executeSlash = { _, _, command in
                slashExecs.append(command)
                return .object([:])
            }
        }
        XCTAssertFalse(AppState.slashCommandsWithoutConduitRoute.contains("restart"))
        XCTAssertTrue(AppState.builtInSlashCommands.contains { $0.name == "restart" })

        _ = await harness.appState.submitComposer(text: "/restart")

        XCTAssertTrue(harness.appState.showGatewaySheet)
        XCTAssertFalse(harness.appState.gatewaySheetAsksRestart, "no dashboard to restart: the sheet opens on its state")
        XCTAssertEqual(slashExecs, [], "slash.exec refuses /restart for app chats")
    }

    /// A quick command of the user's own named restart is theirs: Hermes
    /// runs it before any command of its own or Conduit's, so it goes to
    /// Hermes rather than opening the Gateway sheet.
    func testTheUsersOwnRestartCommandGoesToHermes() async throws {
        var slashExecs: [String] = []
        let harness = controlHarness { operations in
            operations.executeSlash = { _, _, command in
                slashExecs.append(command)
                return .object(["type": .string("exec"), "output": .string("Restarted the dev server")])
            }
        }
        harness.appState.slashCommands = AppState.builtInSlashCommands.filter { $0.name != "restart" } + [
            SlashCommand(name: "restart", description: "Restart the dev server", category: AppState.userSlashCommandsCategory)
        ]

        _ = await harness.appState.submitComposer(text: "/restart")

        XCTAssertFalse(harness.appState.showGatewaySheet)
        XCTAssertEqual(slashExecs.count, 1)
    }

    func testTheDockShowsTheOpenChatsControlsAndNotAnotherChats() async throws {
        let harness = controlHarness { operations in
            operations.readSessionControl = { _, session in
                XCTAssertEqual(session, "composer-origin")
                return Self.goalSnapshot
            }
        }

        await harness.appState.refreshSessionControl(for: "composer-origin")
        XCTAssertEqual(harness.appState.sessionControl.snapshot.goal?.title, "Ship the release")

        let loop = SessionControlSnapshot(loop: .init(prompt: "check CI", status: "active", intervalSeconds: 300, ticksFired: 1, maxTicks: 0, until: "", nextDueAt: 0, pausedReason: nil, deferredByGoal: false), revision: "r2")
        harness.appState.handleStreamEvent(.sessionControl(sessionId: "another-chat", snapshot: loop))
        XCTAssertEqual(harness.appState.sessionControl.snapshot, Self.goalSnapshot, "another chat's update is dropped")

        harness.appState.handleStreamEvent(.sessionControl(sessionId: "composer-origin", snapshot: loop))
        XCTAssertEqual(harness.appState.sessionControl.snapshot.loop?.prompt, "check CI")
        XCTAssertNil(harness.appState.sessionControl.snapshot.goal, "Hermes' snapshot is the whole state")
    }

    func testADockActionSendsHermesItsNameAndShowsWhatHermesAnswers() async throws {
        var actions: [(String, [String: Any]?)] = []
        var fails = false
        let harness = controlHarness { operations in
            operations.readSessionControl = { _, _ in Self.goalSnapshot }
            operations.runSessionControl = { _, action, session in
                XCTAssertEqual(session, "composer-origin")
                actions.append((action.name, action.args))
                if fails { throw RpcError(code: 4004, message: "no active goal") }
                var paused = Self.goalSnapshot
                paused.goal?.status = "paused"
                return (paused, action.name == "subgoal.remove" ? "Removed criterion 1." : nil)
            }
        }
        await harness.appState.refreshSessionControl(for: "composer-origin")

        await harness.appState.runSessionControl(.goalPause)
        XCTAssertEqual(actions.last?.0, "goal.pause")
        XCTAssertEqual(harness.appState.sessionControl.snapshot.goal?.isPaused, true)
        XCTAssertNil(harness.appState.sessionControl.working)

        await harness.appState.runSessionControl(.subgoalRemove(index: 1, criterion: "tests pass"))
        XCTAssertEqual(actions.last?.0, "subgoal.remove")
        XCTAssertEqual(actions.last?.1?["index"] as? Int, 1, "Hermes counts criteria from 1")
        XCTAssertEqual(harness.appState.sessionControl.notice, "Removed criterion 1.", "what Hermes said shows under the dock")

        fails = true
        await harness.appState.runSessionControl(.goalClear)
        XCTAssertNotNil(harness.appState.sessionControl.notice, "a refusal says why under the dock")
        XCTAssertNil(harness.appState.sessionControl.working)
    }

    func testTheDockActsOnlyOnWhatThisVisitRead() async throws {
        var readFails = false
        var actions: [String] = []
        let harness = controlHarness { operations in
            operations.readSessionControl = { _, _ in
                if readFails { throw URLError(.timedOut) }
                return Self.goalSnapshot
            }
            operations.runSessionControl = { _, action, _ in
                actions.append(action.name)
                return (Self.goalSnapshot, nil)
            }
        }
        harness.appState.sessions = [session("composer-origin", storedID: "stored-origin", alternateIDs: ["runtime-2"])]
        await harness.appState.refreshSessionControl(for: "composer-origin")
        harness.appState.activeSessionId = "runtime-2"
        XCTAssertEqual(harness.appState.sessionControl.snapshot, Self.goalSnapshot, "a new id for the open chat keeps its dock")

        harness.appState.activeSessionId = nil
        XCTAssertTrue(harness.appState.sessionControl.snapshot.isEmpty, "leaving the chat clears its dock")
        harness.appState.activeSessionId = "composer-origin"
        readFails = true
        await harness.appState.refreshSessionControl(for: "composer-origin")
        XCTAssertNil(harness.appState.sessionControl.sessionID, "a failed read on the way back leaves the last visit's controls gone")
        await harness.appState.runSessionControl(.goalClear)
        XCTAssertEqual(actions, [], "nothing to act on until Hermes says what's there")

        readFails = false
        await harness.appState.refreshSessionControl(for: "composer-origin")
        await harness.appState.runSessionControl(.subgoalRemove(index: 1, criterion: "docs updated"))
        XCTAssertEqual(actions, [], "a criterion picked from a list that changed isn't removed by its old place")
        XCTAssertEqual(harness.appState.sessionControl.notice,
                       AppLocalization.string("The goal's criteria changed. Pick the one to remove again.", table: .chat))
        await harness.appState.runSessionControl(.subgoalRemove(index: 1, criterion: "tests pass"))
        XCTAssertEqual(actions, ["subgoal.remove"])
    }

    func testAFirstDockReadThatOutlivedItsVisitIsDropped() async throws {
        weak var appState: AppState?
        var leavesMidRead = true
        let harness = controlHarness { operations in
            operations.readSessionControl = { _, _ in
                if leavesMidRead {
                    leavesMidRead = false
                    appState?.activeSessionId = nil
                    appState?.activeSessionId = "composer-origin"
                }
                return Self.goalSnapshot
            }
        }
        appState = harness.appState
        harness.appState.activeSessionId = "composer-origin"

        await harness.appState.refreshSessionControl(for: "composer-origin")

        XCTAssertTrue(harness.appState.sessionControl.snapshot.isEmpty,
                      "a read from before leaving and coming back, started while the dock was empty, doesn't fill the new visit's dock")
    }

    func testADockAnswerOrReadThatWasOvertakenIsDropped() async throws {
        weak var appState: AppState?
        var clearsMidAction = false
        let loop = SessionControlSnapshot(loop: .init(prompt: "check CI", status: "active", intervalSeconds: 300, ticksFired: 1, maxTicks: 0, until: "", nextDueAt: 0, pausedReason: nil, deferredByGoal: false), revision: "r2")
        var eventMidRead = false
        let harness = controlHarness { operations in
            operations.readSessionControl = { _, _ in
                if eventMidRead {
                    appState?.handleStreamEvent(.sessionControl(sessionId: "composer-origin", snapshot: loop))
                }
                return Self.goalSnapshot
            }
            operations.runSessionControl = { _, _, _ in
                if clearsMidAction { appState?.sessionControl.clear() }
                return (Self.goalSnapshot, "Paused.")
            }
        }
        appState = harness.appState
        await harness.appState.refreshSessionControl(for: "composer-origin")

        eventMidRead = true
        await harness.appState.refreshSessionControl(for: "composer-origin")
        XCTAssertEqual(harness.appState.sessionControl.snapshot.loop?.prompt, "check CI",
                       "a read started before Hermes' newer update doesn't overwrite it")
        eventMidRead = false

        await harness.appState.refreshSessionControl(for: "composer-origin")
        clearsMidAction = true
        await harness.appState.runSessionControl(.goalPause)
        XCTAssertTrue(harness.appState.sessionControl.snapshot.isEmpty, "an answer after another chat opened doesn't come back")
        XCTAssertNil(harness.appState.sessionControl.notice)
        XCTAssertNil(harness.appState.sessionControl.working)
    }

    func testADockActionWithoutASnapshotStaysBusyUntilTheDockReadsHermes() async throws {
        weak var appState: AppState?
        var busyDuringRead: Bool?
        var reads = 0
        var paused = Self.goalSnapshot
        paused.goal?.status = "paused"
        let harness = controlHarness { operations in
            operations.readSessionControl = { _, _ in
                reads += 1
                if reads > 1 { busyDuringRead = appState?.sessionControl.working != nil }
                return reads > 1 ? paused : Self.goalSnapshot
            }
            operations.runSessionControl = { _, _, _ in (nil, "Paused.") }
        }
        appState = harness.appState
        await harness.appState.refreshSessionControl(for: "composer-origin")

        await harness.appState.runSessionControl(.goalPause)

        XCTAssertEqual(busyDuringRead, true, "the dock takes no second action on the old state while it reads the new one")
        XCTAssertEqual(harness.appState.sessionControl.snapshot.goal?.isPaused, true, "the read's state is what shows")
        XCTAssertNil(harness.appState.sessionControl.working)
        XCTAssertEqual(harness.appState.sessionControl.notice, "Paused.")
    }

    func testWorkHereThatOutlivesAProfileSwitchIsNeitherSuccessNorFailure() async throws {
        weak var appState: AppState?
        let harness = controlHarness { operations in
            operations.moveSessionWorkspace = { _, _, folder in
                appState?.activeProfile = "coder"
                return folder
            }
        }
        appState = harness.appState
        harness.appState.isConnected = true

        let result = await harness.appState.moveOpenChatFolder(to: "/srv/app")

        XCTAssertEqual(result, .superseded, "the menu neither confirms nor clears its folder for another profile's answer")
    }

    func testSettingAGoalReadsTheDockAfterHermesRunsIt() async throws {
        var reads = 0
        let harness = controlHarness { operations in
            operations.executeSlash = { _, _, _ in .object(["type": .string("exec"), "output": .string("Goal set.")]) }
            operations.readSessionControl = { _, _ in
                reads += 1
                return Self.goalSnapshot
            }
        }

        _ = await harness.appState.submitComposer(text: "/goal Ship the release")

        XCTAssertEqual(reads, 1)
        XCTAssertEqual(harness.appState.sessionControl.snapshot.goal?.title, "Ship the release")
    }

    func testBackgroundProcessesListAndStopForTheOpenChat() async throws {
        var killed: [(String, String)] = []
        let harness = controlHarness { operations in
            operations.listBackgroundProcesses = { _, session in
                XCTAssertEqual(session, "composer-origin")
                return [BackgroundProcess(id: "proc_1", command: "npm run dev", pid: 4242, uptimeSeconds: 90, output: "ready on :3000")]
            }
            operations.killBackgroundProcess = { _, session, process in killed.append((session, process)) }
        }

        let listed = await harness.appState.loadBackgroundProcesses()
        let processes = try XCTUnwrap(listed)
        XCTAssertEqual(processes.map(\.command), ["npm run dev"])
        let failure = await harness.appState.killBackgroundProcess(processes[0])
        XCTAssertNil(failure)
        XCTAssertEqual(killed.first?.0, "composer-origin")
        XCTAssertEqual(killed.first?.1, "proc_1")
    }

    func testADockAnswerForAChatThatMovedToAnotherDashboardIsDropped() async throws {
        weak var opened: AppState?
        let harness = controlHarness { operations in
            operations.readSessionControl = { _, _ in Self.goalSnapshot }
            operations.runSessionControl = { _, _, _ in
                // Meanwhile another combined dashboard's chat opens in place
                // under the same id.
                opened?.farChat = FarChatOwner(dashboardID: UUID(), profile: "work")
                var paused = Self.goalSnapshot
                paused.goal?.status = "paused"
                return (paused, "Paused.")
            }
        }
        opened = harness.appState
        await harness.appState.refreshSessionControl(for: "composer-origin")

        await harness.appState.runSessionControl(.goalPause)

        XCTAssertNotEqual(harness.appState.sessionControl.snapshot.goal?.isPaused, true,
                          "The answer was for the chat that was on screen, not this one")
        XCTAssertNil(harness.appState.sessionControl.notice)
        // Nor does that dashboard's word on the id reach the dock now.
        var cleared = Self.goalSnapshot
        cleared.goal = nil
        harness.appState.applySessionControl(cleared, for: "composer-origin")
        XCTAssertNotNil(harness.appState.sessionControl.snapshot.goal)
    }

    func testADockNoteForAChatThatMovedToAnotherDashboardIsDropped() async throws {
        weak var opened: AppState?
        var reads = 0
        let harness = controlHarness { operations in
            operations.readSessionControl = { _, _ in
                reads += 1
                guard reads > 1 else { return Self.goalSnapshot }
                // The dock reads again after an answer without a snapshot;
                // meanwhile another combined dashboard's chat opens in
                // place under the same id.
                opened?.farChat = FarChatOwner(dashboardID: UUID(), profile: "work")
                var paused = Self.goalSnapshot
                paused.goal?.status = "paused"
                return paused
            }
            operations.runSessionControl = { _, _, _ in (nil, "Paused.") }
        }
        opened = harness.appState
        await harness.appState.refreshSessionControl(for: "composer-origin")
        XCTAssertEqual(reads, 1)

        await harness.appState.runSessionControl(.goalPause)

        XCTAssertEqual(reads, 2)
        XCTAssertNotEqual(harness.appState.sessionControl.snapshot.goal?.isPaused, true,
                          "The read was for the chat that was on screen, not this one")
        XCTAssertNil(harness.appState.sessionControl.notice, "Nor is its note shown under this chat's dock")

        // A read once the other dashboard's chat is on screen never starts
        // on this dashboard's Hermes.
        await harness.appState.refreshSessionControl(for: "composer-origin")
        XCTAssertEqual(reads, 2)
    }

    func testAProcessListReadForAChatThatMovedToAnotherDashboardIsDropped() async throws {
        weak var opened: AppState?
        let harness = controlHarness { operations in
            operations.listBackgroundProcesses = { _, _ in
                // Meanwhile another combined dashboard's chat opens in place
                // under the same id.
                opened?.farChat = FarChatOwner(dashboardID: UUID(), profile: "work")
                return [BackgroundProcess(id: "proc_1", command: "npm run dev", pid: 4242, uptimeSeconds: 90, output: "")]
            }
        }
        opened = harness.appState
        let keyBefore = harness.appState.backgroundProcessChatKey

        let processes = await harness.appState.loadBackgroundProcesses()

        XCTAssertNil(processes, "The list was read for the chat that was on screen, not this one")
        // The sheet's list starts over for the chat now on screen, though
        // its id is the same.
        XCTAssertEqual(harness.appState.backgroundProcessSessionID, "composer-origin")
        XCTAssertNotEqual(harness.appState.backgroundProcessChatKey, keyBefore)
    }

    /// A far chat's title menu reads its row from its own dashboard's list,
    /// never the screen's row under the same id, and its Rename, Archive and
    /// Delete run there: with that dashboard's connection gone they reach nothing.
    func testAFarChatsTitleMenuNeverActsOnTheScreensRowUnderItsId() async throws {
        let harness = controlHarness { _ in }
        let appState = harness.appState
        appState.isConnected = true
        let screenRow = try XCTUnwrap(appState.activeChatSessionSummary)
        XCTAssertEqual(appState.chatOnScreenSessionSummary?.id, screenRow.id)

        let far = UUID()
        appState.farChat = FarChatOwner(dashboardID: far, profile: "work")
        guard case .unreachable = appState.chatRuntimeRoute else { return XCTFail("Its runtime isn't kept here") }
        XCTAssertNil(appState.chatOnScreenSessionSummary, "the screen's row under its id isn't the far chat's")

        var farRow = screenRow
        farRow.combinedDashboardID = far
        let renamed = await appState.renameSession(farRow, to: "Renamed")
        let archived = await appState.archiveSession(farRow)
        let deleted = await appState.deleteSession(farRow)

        XCTAssertFalse(renamed)
        XCTAssertFalse(archived, "Archive runs on its own dashboard too")
        XCTAssertTrue(appState.archivedSessions.isEmpty)
        XCTAssertFalse(deleted)
        XCTAssertEqual(appState.sessions.map(\.id), [screenRow.id])
        XCTAssertEqual(appState.sessions.first?.title, screenRow.title)
        XCTAssertEqual(appState.pinSyncNotice?.message, AppLocalization.string("Reconnect to Hermes to change this conversation."))
    }

    func testAnUnreachableFarChatsActionsNeverReachTheDashboardOnScreen() async throws {
        var listed = 0
        var killed = 0
        var branched = 0
        var controlled = 0
        let harness = controlHarness { operations in
            operations.listBackgroundProcesses = { _, _ in
                listed += 1
                return []
            }
            operations.killBackgroundProcess = { _, _, _ in killed += 1 }
            operations.readSessionControl = { _, _ in Self.goalSnapshot }
            operations.runSessionControl = { _, _, _ in
                controlled += 1
                return (nil, nil)
            }
            operations.branchSession = { _, _, _, _, _ in
                branched += 1
                throw URLError(.cancelled)
            }
        }
        let appState = harness.appState
        appState.isConnected = true
        // The goal dock shows the chat's goal, read before its connection dropped.
        await appState.refreshSessionControl(for: "composer-origin")
        appState.messages = [
            ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1", rowId: 1),
            ChatMessage(id: "a1", role: .assistant, content: "Hello", timestamp: "2", rowId: 2)
        ]
        // Another combined dashboard's chat, opened in place under the same
        // id, whose kept connection has dropped.
        appState.farChat = FarChatOwner(dashboardID: UUID(), profile: "work")
        guard case .unreachable = appState.chatRuntimeRoute else { return XCTFail("Its runtime isn't kept here") }
        XCTAssertNotNil(appState.client, "The dashboard on screen is connected")
        XCTAssertFalse(appState.reactionsAvailable, "Its own client is gone")

        var reacted = 0
        appState.messageReactionSender = { _, _, _ in
            reacted += 1
            return MessageReactionResult(rowId: 2, reactions: [])
        }
        await appState.react(to: "a1", with: "❤️")
        await appState.branchFromAssistantMessage("a1")
        await appState.runSessionControl(.goalPause)
        let processes = await appState.loadBackgroundProcesses()
        let failure = await appState.killBackgroundProcess(
            BackgroundProcess(id: "proc_1", command: "npm run dev", pid: 4242, uptimeSeconds: 90, output: "")
        )

        XCTAssertEqual(reacted, 0)
        XCTAssertEqual(appState.messages[1].reactions, [])
        XCTAssertEqual(branched, 0)
        XCTAssertEqual(controlled, 0, "The goal dock's Pause never reaches the dashboard on screen")
        XCTAssertNil(processes)
        XCTAssertEqual(failure, AppLocalization.string("Reconnect to Hermes to stop this process.", table: .chat))
        XCTAssertEqual(listed, 0)
        XCTAssertEqual(killed, 0)
    }

    func testWorkHereMovesTheOpenChatsStoredSessionToTheFolder() async throws {
        var moves: [(String, String)] = []
        let harness = controlHarness { operations in
            operations.moveSessionWorkspace = { _, key, folder in
                moves.append((key, folder))
                return folder
            }
        }
        harness.appState.isConnected = true

        let result = await harness.appState.moveOpenChatFolder(to: "/srv/app")

        XCTAssertEqual(result, .moved)
        XCTAssertEqual(moves.first?.0, "stored-origin", "the move names the durable session, as Move to Project does")
        XCTAssertEqual(moves.first?.1, "/srv/app")
        XCTAssertEqual(harness.appState.chatWorkspaceFolder, "/srv/app", "the Folder shows the new folder as the chat's at once")
    }

    private func makeHarness(
        lifecycleOperations: ChatResumeLifecycleOperations = .live,
        conversationIdentityIndex: ConversationIdentityIndex? = nil,
        dashboardRegistry: SavedDashboardRegistry? = nil
    ) -> (
        appState: AppState,
        defaults: UserDefaults,
        suite: String
    ) {
        let suite = "AppStateSessionCompressTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            fatalError("Failed to create test UserDefaults suite")
        }
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
        }
        let store = ChatResumeStore(defaults: defaults)
        let coordinator = ChatResumeCoordinator(store: store)
        let appState = AppState(
            defaults: defaults,
            chatResumeCoordinator: coordinator,
            recoverySequence: ChatResumeRecoverySequence(),
            loadSavedConnection: false,
            dashboardRegistry: dashboardRegistry,
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: lifecycleOperations,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults),
            conversationIdentityIndex: conversationIdentityIndex
        )
        return (appState, defaults, suite)
    }

    private func installComposerClient(
        in harness: (
            appState: AppState,
            defaults: UserDefaults,
            suite: String
        )
    ) {
        let connection = HermesConnection(
            baseUrl: "https://one.example",
            ticket: "ticket"
        )
        harness.appState.connection = connection
        harness.appState.client = HermesClient(connection: connection, profile: "default")
    }

    private func session(
        _ id: String,
        storedID: String? = nil,
        alternateIDs: [String] = [],
        profile: String = "default"
    ) -> SessionSummary {
        SessionSummary(
            id: id,
            storedSessionId: storedID,
            alternateIds: alternateIDs,
            title: id,
            model: "Hermes",
            updatedLabel: "now",
            profile: profile,
            source: .chat,
            isActive: false,
            isArchived: false,
            lineageRootId: nil
        )
    }
}

/// Side-agent starts the `startSideAgent` seam saw.
@MainActor
private final class SideAgentRecorder {
    var calls: [(kind: SideAgentKind, sessionID: String, text: String)] = []
}

/// Call recorder for the compression lifecycle seams. Everything runs on the
/// MainActor (the seams and the test body), so plain stored properties are
/// confinement-correct.
@MainActor
private final class SlashCallRecorder {
    struct CompressCall {
        let sessionID: String
        let focusTopic: String?
    }

    struct ResumeCall {
        let sessionID: String
        let compact: Bool
    }

    private(set) var compressCalls: [CompressCall] = []
    private(set) var resumeCalls: [ResumeCall] = []
    private(set) var slashExecCount = 0
    private(set) var slashExecCommands: [String] = []
    private(set) var dispatchCount = 0
    private(set) var hydrationCount = 0

    func recordCompress(sessionID: String, focusTopic: String?) {
        compressCalls.append(CompressCall(sessionID: sessionID, focusTopic: focusTopic))
    }

    func recordResume(sessionID: String, compact: Bool) {
        resumeCalls.append(ResumeCall(sessionID: sessionID, compact: compact))
    }

    func recordHydration() {
        hydrationCount += 1
    }

    func recordSlashExec(command: String = "") {
        slashExecCount += 1
        slashExecCommands.append(command)
    }

    private(set) var dispatchCalls: [(name: String, arg: String)] = []

    func recordDispatch(name: String = "", arg: String = "") {
        dispatchCount += 1
        dispatchCalls.append((name, arg))
    }
}

/// What a `/queue` command asked the dock's verbs to do.
@MainActor
private final class QueueSlashCalls {
    var cancelled: [String] = []
    var edited: [(String, String)] = []
    var batches = 0
}
