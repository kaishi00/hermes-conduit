import XCTest
@testable import Conduit

/// Regression tests for incremental target-cache fingerprinting (Fix 5):
/// appending or replacing a transcript tail must hash only the changed
/// suffix, and every incremental result must be identical to the existing
/// full-rebuild reference. Deterministic via TranscriptPerf counters.
final class ChatMessageScrollTargetCacheIncrementalTests: XCTestCase {

    private func message(_ id: String, _ content: String, role: MessageRole = .assistant) -> ChatMessage {
        ChatMessage(
            id: id,
            role: role,
            content: content,
            timestamp: "2026-01-01T00:00:00Z"
        )
    }

    /// The full-rebuild reference: exactly what the pre-incremental
    /// implementation produced for any transcript.
    private func referenceTargets(for messages: [ChatMessage]) -> [ChatMessageScrollTarget] {
        ChatMessageScrollTargets.make(for: messages)
    }

    /// Drives the incremental cache through a sequence of transcripts and
    /// asserts each result equals the full-rebuild reference.
    private func assertSequence(
        _ transcripts: [[ChatMessage]],
        file: StaticString = #file,
        line: UInt = #line
    ) {
        var cache = ChatMessageScrollTargetCache()
        for messages in transcripts {
            let result = cache.update(for: messages)
            XCTAssertNotEqual(
                result, .unchanged,
                "a real transcript change must not report unchanged",
                file: file, line: line
            )
            XCTAssertEqual(
                cache.targets, referenceTargets(for: messages),
                "incremental result must equal the full-rebuild reference",
                file: file, line: line
            )
        }
    }

    private func prime(_ messages: [ChatMessage]) -> ChatMessageScrollTargetCache {
        var cache = ChatMessageScrollTargetCache()
        _ = cache.update(for: messages)
        return cache
    }

    private func folded(_ messages: [ChatMessage]) -> ChatMessageScrollTargetCache {
        var cache = ChatMessageScrollTargetCache()
        _ = cache.update(for: messages, foldsNotes: true)
        return cache
    }

    /// Fold progress notes switched with the same rows on screen folds them
    /// the other way, and off is how they fold without it.
    func testSwitchingFoldProgressNotesPlacesTheSameRowsAgain() {
        var note = message("n", "Checking")
        note.aside = .live
        func call(_ id: String) -> ChatMessage {
            ChatMessage(id: id, role: .tool, content: "", timestamp: "2026-01-01T00:00:01Z",
                        tool: ToolActivity(id: id, name: "search", input: nil, output: "ok", status: .complete))
        }
        let rows = [message("u", "Check the build", role: .user), call("t1"), note, call("t2"), message("r", "Done")]
        var cache = ChatMessageScrollTargetCache()
        _ = cache.update(for: rows)
        let plain = cache.targets
        XCTAssertEqual(plain.map { $0.step?.group.members.count }, [nil, 1, nil, 1, nil])
        XCTAssertTrue(plain.allSatisfy { $0.step?.group.worked == nil })
        XCTAssertEqual(cache.update(for: rows, foldsNotes: true), .renderingChanged)
        XCTAssertEqual(cache.targets.map { $0.step?.index }, [nil, 0, 1, 2, nil])
        XCTAssertEqual(cache.targets, folded(rows).targets)
        XCTAssertEqual(cache.update(for: rows, foldsNotes: true), .unchanged)
        XCTAssertEqual(cache.update(for: rows), .renderingChanged)
        XCTAssertEqual(cache.targets, plain)
    }

    /// Words stored with a tool call fold once a reply follows them; with
    /// nothing after, they are the reply.
    func testWordsBeforeAToolFoldOnceAReplyFollows() {
        var said = message("s", "Looking now")
        said.aside = .beforeTool
        let call = ChatMessage(id: "t", role: .tool, content: "", timestamp: "2026-01-01T00:00:01Z",
                               tool: ToolActivity(id: "call-1", name: "search", input: nil, output: "ok", status: .complete))
        let rows = [message("u", "Check the build", role: .user), said, call]
        var cache = folded(rows)
        XCTAssertEqual(cache.targets.map { $0.step?.index }, [nil, nil, 0])
        _ = cache.update(for: rows + [message("r", "Done")], foldsNotes: true)
        XCTAssertEqual(cache.targets.map { $0.step?.index }, [nil, 0, 1, nil])
    }

    /// Words stored with a tool call fold while their turn runs, and are the
    /// reply again when it ends with nothing after them.
    func testWordsBeforeAToolFoldWhileTheTurnRuns() {
        var said = message("s", "Looking now")
        said.aside = .beforeTool
        let call = ChatMessage(id: "t", role: .tool, content: "", timestamp: "2026-01-01T00:00:01Z",
                               tool: ToolActivity(id: "call-1", name: "search", input: nil, output: nil, status: .running))
        let rows = [message("u", "Check the build", role: .user), said, call]
        var cache = ChatMessageScrollTargetCache()
        XCTAssertEqual(cache.update(for: rows, foldsNotes: true, running: true), .semanticsChanged)
        XCTAssertEqual(cache.targets.map { $0.step?.index }, [nil, 0, 1])
        XCTAssertEqual(cache.update(for: rows, foldsNotes: true, running: false), .renderingChanged)
        XCTAssertEqual(cache.targets.map { $0.step?.index }, [nil, nil, 0])
    }

    /// Words leading into a question (or a board, told only once its result
    /// is in) stay out, live or read back.
    func testWordsIntoAQuestionStayOutOfTheWorkedSection() {
        let question = ChatMessage(id: "t", role: .tool, content: "", timestamp: "2026-01-01T00:00:01Z",
                                   tool: ToolActivity(id: "call-1", name: "clarify", input: nil, output: "ok", status: .complete))
        for aside in [ChatMessage.Aside.beforeTool, .live] {
            var said = message("s", "One question first")
            said.aside = aside
            let rows = [message("u", "Check the build", role: .user), said, question, message("r", "Done")]
            XCTAssertEqual(folded(rows).targets.map { $0.step?.index }, [nil, nil, nil, nil])
        }
        let tool = ChatMessage(id: "t2", role: .tool, content: "", timestamp: "2026-01-01T00:00:02Z",
                               tool: ToolActivity(id: "call-2", name: "search", input: nil, output: "ok", status: .complete))
        var saved = message("s", "One question first")
        saved.historyCommentary = .init(sourceRowId: 1, sourceTranscriptID: "row")
        let card = ChatMessage(id: "c", role: .clarify, content: "Which one?", timestamp: "2026-01-01T00:00:01Z")
        XCTAssertEqual(folded([saved, question]).targets.map { $0.step?.index }, [nil, nil])
        let thought = ChatMessage(id: "th", role: .reasoning, content: "Which day", timestamp: "2026-01-01T00:00:01Z")
        XCTAssertNil(folded([saved, thought, card]).targets.first?.step, "thinking between them")
        saved.content = "::conduit-board{id=\"cb-0123456789ab\"}"
        XCTAssertNil(folded([saved, tool]).targets.first?.step, "words that draw a board")
        saved.content = "One question first"
        XCTAssertEqual(folded([saved, card]).targets.map { $0.step?.index }, [nil, nil], "the live question's card")
    }

    /// A board still being drawn counts as one, so the words before it
    /// don't fold and then come back out.
    func testWordsBeforeAShowStillRunningStayOut() {
        var said = message("s", "Here is the plan")
        said.aside = .live
        let thought = ChatMessage(id: "th", role: .reasoning, content: "Lay it out", timestamp: "2026-01-01T00:00:01Z")
        func call(_ name: String) -> ChatMessage {
            ChatMessage(id: "t", role: .tool, content: "", timestamp: "2026-01-01T00:00:02Z",
                        tool: ToolActivity(id: "call-1", name: name, input: nil, output: nil, status: .running))
        }
        XCTAssertNil(folded([said, thought, call(RichCard.toolName)]).targets.first?.step)
        XCTAssertNotNil(folded([said, thought, call("search")]).targets.first?.step, "another call folds them")
    }

    func testReplyAfterSteerRefreshesEarlierGroupsTiming() {
        let user = message("u", "Check the build", role: .user)
        var note = message("n", "Checking")
        note.aside = .live
        let tool = ChatMessage(
            id: "t", role: .tool, content: "", timestamp: "2026-01-01T00:00:01Z",
            tool: ToolActivity(id: "call-1", name: "search", input: nil, output: "ok", status: .complete)
        )
        let steer = ChatMessage(
            id: "s", role: .user, content: "Also check the logs", timestamp: "2026-01-01T00:00:02Z",
            displayKind: ChatMessage.steerDisplayKind
        )
        var reply = message("r", "Done")
        reply.turnDuration = 72
        var cache = ChatMessageScrollTargetCache()
        _ = cache.update(for: [user, note, tool, steer], foldsNotes: true)
        let change = cache.update(for: [user, note, tool, steer, reply], foldsNotes: true)
        XCTAssertEqual(change, .semanticsChanged)
        let group = cache.targets.compactMap(\.step?.group).first
        XCTAssertEqual(group?.worked?.duration, 72)
        var full = ChatMessageScrollTargetCache()
        _ = full.update(for: [user, note, tool, steer, reply], foldsNotes: true)
        XCTAssertEqual(cache.targets, full.targets)
    }

    func testTurnsAndSectionsWithIdenticalWordsGetDistinctKeys() throws {
        func note(_ id: String) -> ChatMessage {
            var message = message(id, "Checking")
            message.aside = .live
            return message
        }
        let firstTurn = [
            message("u1", "Continue", role: .user), note("n1"),
            message("a1", "Done"), message("u2", "Continue", role: .user), note("n2")
        ]
        let acrossTurns = folded(firstTurn).targets.compactMap(\.step?.group)
        XCTAssertEqual(acrossTurns.map(\.worked?.promptOrdinal), [1, 2])
        XCTAssertEqual(acrossTurns.map(\.worked?.section), [0, 0])
        XCTAssertNotEqual(acrossTurns[0].sectionKey, acrossTurns[1].sectionKey)

        let oneTurn = [
            message("u1", "Continue", role: .user), note("n1"),
            message("a1", "Done"), note("n2")
        ]
        let sections = folded(oneTurn).targets.compactMap(\.step?.group)
        XCTAssertEqual(sections.map(\.worked?.promptOrdinal), [1, 1])
        XCTAssertEqual(sections.map(\.worked?.section), [0, 1])
        XCTAssertNotEqual(sections[0].sectionKey, sections[1].sectionKey)
    }

    func testClarifyCarrierSuppliesDurationToTheWorkedSection() throws {
        let messages = MessageNormalizer.normalizeMessages([
            .object(["id": .number(1), "role": .string("user"), "content": .string("Check the build")]),
            .object([
                "id": .number(2), "role": .string("assistant"), "content": .string(""),
                "_turnDuration": .number(72),
                "tool_calls": .array([
                    .object(["id": .string("call_clarify_123456"), "name": .string("clarify")]),
                    .object(["id": .string("call_search_123456"), "name": .string("search")])
                ])
            ])
        ])
        let cache = folded(messages)
        let group = try XCTUnwrap(cache.targets.compactMap(\.step?.group).first)
        XCTAssertEqual(group.worked?.duration, 72, "the duration on the excluded clarify carrier reaches the search group")
        XCTAssertEqual(group.members.map(\.kind), [.tool])
    }

    // MARK: - Incremental work bounds (counters)

    func testAppendHashesOnlyTheAppendedMessage() {
        let base = (0..<200).map { message("m\($0)", "settled content \($0) with some length") }
        var cache = prime(base)

        TranscriptPerf.reset()
        _ = cache.update(for: base + [message("m200", "the new final message")])

        XCTAssertEqual(
            TranscriptPerf.lastFingerprintedMessageCount, 1,
            "an append must fingerprint only the appended message"
        )
    }

    func testTailReplacementHashesOnlyTheChangedTail() {
        let base = (0..<200).map { message("m\($0)", "settled content \($0) with some length") }
        var cache = prime(base)

        var replaced = base
        replaced[199] = message("m199", "edited final message")

        TranscriptPerf.reset()
        _ = cache.update(for: replaced)

        XCTAssertEqual(
            TranscriptPerf.lastFingerprintedMessageCount, 1,
            "a tail replacement must fingerprint only the changed tail"
        )
    }

    /// Load earlier messages: only the page put in above is hashed, and the
    /// result is the full rebuild's, duplicates across the page included
    /// (issue 1726).
    func testPrependHashesOnlyThePrependedPage() {
        let loaded = (120..<240).map { message("m\($0)", "settled content \($0)") }
            + [message("dup-late", "ok", role: .user)]
        var cache = prime(loaded)
        let page = (0..<120).map { message("m\($0)", "settled content \($0)") }
            + [message("dup-early", "ok", role: .user)]

        TranscriptPerf.reset()
        let result = cache.update(for: page + loaded)

        XCTAssertEqual(result, .semanticsChanged)
        XCTAssertEqual(
            TranscriptPerf.lastFingerprintedMessageCount, page.count,
            "a prepend must fingerprint only the prepended page"
        )
        XCTAssertEqual(cache.targets, referenceTargets(for: page + loaded))
        XCTAssertEqual(cache.targets.map(\.order), Array(0..<(page.count + loaded.count)))
    }

    func testUnchangedTranscriptHashesNothing() {
        let base = (0..<50).map { message("m\($0)", "content \($0)") }
        var cache = prime(base)

        TranscriptPerf.reset()
        let result = cache.update(for: base)
        XCTAssertEqual(result, .unchanged)
        XCTAssertEqual(TranscriptPerf.lastFingerprintedMessageCount, 0)
    }

    /// The same array handed in again is told by its storage: no message
    /// is compared. An equal array of its own still is.
    func testTheSameArrayAgainComparesNoMessage() {
        let base = (0..<50).map { message("m\($0)", "content \($0)") }
        var cache = prime(base)

        TranscriptPerf.reset()
        XCTAssertEqual(cache.update(for: base), .unchanged)
        XCTAssertEqual(TranscriptPerf.scrollTargetCommonPrefixComparisons, 0)

        var copy = base
        copy.append(message("x", "x"))
        copy.removeLast()
        XCTAssertEqual(cache.update(for: copy), .unchanged)
        XCTAssertEqual(TranscriptPerf.scrollTargetCommonPrefixComparisons, 50)
        XCTAssertEqual(cache.targets, referenceTargets(for: base))
    }

    // MARK: - Incremental equivalence vs full rebuild

    func testAppendResultMatchesFullRebuild() {
        assertSequence([
            [message("a", "one")],
            [message("a", "one"), message("b", "two")],
            [message("a", "one"), message("b", "two"), message("c", "three")],
        ])
    }

    func testTailReplacementResultMatchesFullRebuild() {
        assertSequence([
            [message("a", "one"), message("b", "two"), message("c", "three"), message("d", "four")],
            [message("a", "one"), message("b", "two"), message("c", "three"), message("d", "EDITED")],
        ])
    }

    func testRenderingOnlyReplacementPreservesSemanticIDsAndReportsRenderingChanged() {
        var cache = prime([message("a", "one"), message("b", "two")])
        let originalIDs = cache.targets.map(\.semanticID)

        // Same fingerprints (same content), different message object (e.g.
        // normalized attachment metadata elsewhere on the value).
        let reprojected = [
            ChatMessage(id: "a", role: .assistant, content: "one", timestamp: "2026-01-02T00:00:00Z"),
            ChatMessage(id: "b", role: .assistant, content: "two", timestamp: "2026-01-02T00:00:00Z"),
        ]

        TranscriptPerf.reset()
        let result = cache.update(for: reprojected)
        XCTAssertEqual(result, .renderingChanged)
        XCTAssertEqual(cache.targets.map(\.semanticID), originalIDs)
        XCTAssertEqual(cache.targets, referenceTargets(for: reprojected))
        // Fingerprinting still hashes only the diverging suffix (timestamp
        // differs from the first element, so the whole array is the suffix
        // here — but the reference comparison above proves correctness).
        XCTAssertGreaterThan(TranscriptPerf.lastFingerprintedMessageCount, 0)
    }

    func testRenderingOnlyUpdateReclassifiesAStepThatBecomesACard() throws {
        // A conduit_show call is a step while it runs and part of the reply
        // once its answer carries a card. The tool's status and output are
        // not fingerprinted, so that change takes the rendering-only path,
        // which must re-derive isStep rather than copy the cached value.
        let user = message("u", "show me dinner", role: .user)
        func show(_ status: ToolActivity.Status, output: String?) -> ChatMessage {
            ChatMessage(
                id: "t", role: .tool, content: "", timestamp: "2026-01-01T00:00:00Z",
                tool: ToolActivity(id: "t1", name: "conduit_show", input: nil, output: output, status: status)
            )
        }
        var cache = prime([user, show(.running, output: nil)])
        let running = try XCTUnwrap(cache.targets.last)
        XCTAssertTrue(running.isStep)
        XCTAssertNotNil(running.step, "a running step is placed in its run")

        let answer = #"{"ok": true, "cards": [{"type": "place", "places": [{"name": "Tartine"}]}]}"#
        let result = cache.update(for: [user, show(.complete, output: answer)])

        XCTAssertEqual(result, .renderingChanged)
        let card = try XCTUnwrap(cache.targets.last)
        XCTAssertFalse(card.isStep, "a shown card reads as part of the reply")
        XCTAssertNil(card.step)
    }

    func testDuplicateContentsFallBackToFullRebuildAndMatchReference() {
        // Appending a duplicate of an existing fingerprint must not take an
        // incremental path that would mis-number occurrences.
        let a1 = message("a1", "identical body")
        let a2 = message("a2", "identical body")
        let b = message("b", "different body")

        var cache = prime([a1, a2, b])
        XCTAssertEqual(cache.targets.map(\.semanticID), referenceTargets(for: [a1, a2, b]).map(\.semanticID))

        TranscriptPerf.reset()
        _ = cache.update(for: [a1, a2, b, message("a3", "identical body")])

        XCTAssertEqual(
            cache.targets, referenceTargets(for: [a1, a2, b, message("a3", "identical body")]),
            "duplicate-crossing append must still match the full-rebuild reference"
        )
        XCTAssertEqual(
            TranscriptPerf.lastFingerprintedMessageCount, 4,
            "duplicate-crossing mutations must fall back to a full rebuild"
        )
    }

    func testMiddleInsertionMatchesFullRebuild() {
        assertSequence([
            [message("a", "one"), message("c", "three")],
            [message("a", "one"), message("b", "inserted"), message("c", "three")],
        ])
    }

    func testDeletionMatchesFullRebuild() {
        assertSequence([
            [message("a", "one"), message("b", "two"), message("c", "three"), message("d", "four")],
            [message("a", "one"), message("b", "two"), message("d", "four")],
        ])
    }

    func testReorderFallsBackToFullRebuildAndMatchesReference() {
        assertSequence([
            [message("a", "one"), message("b", "two"), message("c", "three")],
            [message("c", "three"), message("a", "one"), message("b", "two")],
        ])
    }

    func testFullReplacementMatchesFullRebuild() {
        assertSequence([
            [message("a", "one"), message("b", "two")],
            [message("x", "completely"), message("y", "different"), message("z", "transcript")],
        ])
    }

    /// Property-style sweep: randomized mutations over a transcript with a
    /// colliding fingerprint pool, incremental vs reference, always equal.
    func testRandomizedMutationsAlwaysMatchFullRebuild() {
        var messages = (0..<40).map { message("m\($0)", "body \($0 % 7) of message \($0)") }
        var cache = prime(messages)
        XCTAssertEqual(cache.targets, referenceTargets(for: messages))

        // Deterministic pseudo-random sequence: seeded LCG.
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func next() -> UInt64 {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return seed
        }

        for step in 0..<60 {
            switch next() % 5 {
            case 0: // append
                messages.append(message("s\(step)-append", "body \(next() % 9) appended"))
            case 1: // delete
                guard messages.count > 1 else { break }
                messages.remove(at: Int(next() % UInt64(messages.count)))
            case 2: // insert middle
                messages.insert(
                    message("s\(step)-insert", "body \(next() % 9) inserted"),
                    at: Int(next() % UInt64(messages.count))
                )
            case 3: // edit near the tail (clamped to valid indices)
                if !messages.isEmpty {
                    let idx = max(0, messages.count - 1 - Int(next() % 3))
                    messages[idx] = message(messages[idx].id, "body \(next() % 9) edited")
                }
            default: // duplicate an existing body
                if !messages.isEmpty {
                    let source = messages[Int(next() % UInt64(messages.count))]
                    messages.append(message("s\(step)-dup", source.content))
                }
            }
            _ = cache.update(for: messages)
            XCTAssertEqual(
                cache.targets, referenceTargets(for: messages),
                "step \(step): incremental result diverged from the full-rebuild reference"
            )
        }
    }
}
