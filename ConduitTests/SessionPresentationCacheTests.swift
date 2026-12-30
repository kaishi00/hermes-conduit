import Foundation
import XCTest
@testable import Conduit

/// Tests SessionPresentationCache.merge — the logic that decides which
/// presentation metadata (timestamps, tool previews, attachments) survives
/// a reconnect or session reopen. Getting this wrong means messages lose
/// their timestamps or tool calls lose their input text.
@MainActor
final class SessionPresentationCacheTests: XCTestCase {

    // MARK: - Merge: matching rows by the pool's index (issue 1826)

    /// The merge finds each row's cached match through an index of the pool
    /// rather than scoring every cached row for every row. Over transcripts
    /// of repeated text, repeated tools with and without ids, re-rendered
    /// replies and rows with no match at all, it picks the same rows the
    /// full scan did, in the same order.
    func testTheIndexedMatcherPicksWhatTheFullScanDid() {
        var seed: UInt64 = 0x1826
        func next(_ bound: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((seed >> 33) % UInt64(bound))
        }
        let roles: [MessageRole] = [.user, .assistant, .tool]
        let texts = ["OK", "Done.", "Here it is", "  here   it is ", "Thinking", ""]
        let tools = ["read_file", "Read_File ", "terminal", "search"]
        func row(_ index: Int, prefix: String) -> ChatMessage {
            let role = roles[next(roles.count)]
            let id = next(4) == 0 ? "shared-\(next(6))" : "\(prefix)-\(index)"
            let tool: ToolActivity? = role == .tool && next(5) != 0
                ? ToolActivity(
                    id: next(3) == 0 ? nil : (next(2) == 0 ? " call-\(next(5)) " : "call-\(next(5))"),
                    name: tools[next(tools.count)],
                    input: next(3) == 0 ? nil : texts[next(texts.count)],
                    output: next(2) == 0 ? nil : texts[next(texts.count)],
                    status: next(4) == 0 ? .running : .complete
                )
                : nil
            return ChatMessage(
                id: id,
                role: role,
                content: texts[next(texts.count)],
                timestamp: next(3) == 0 ? "" : "t\(index)",
                tool: tool
            )
        }
        let cache = SessionPresentationCache.shared
        for round in 0..<200 {
            let pool = (0..<next(40)).map { row($0, prefix: "cached") }
            let transcript = (0..<next(60)).map { row($0, prefix: "live") }
            XCTAssertTrue(
                cache.indexedMatchesAgreeWithScanForTesting(transcript, pool: pool),
                "Round \(round) matched other rows than the full scan"
            )
        }
    }

    // MARK: - Merge: timestamp restoration

    func testMergeRestoresMissingTimestamp() {
        let cache = SessionPresentationCache.shared
        let sessionId = "test-merge-timestamp-\(UUID().uuidString)"
        let profile = "test"

        // Save messages WITH timestamps
        let savedMessages = [
            ChatMessage(id: "msg-1", role: .assistant, content: "Hello", timestamp: "2024-01-01T10:00:00Z"),
        ]
        cache.save(savedMessages, profile: profile, sessionIDs: [sessionId])

        // Gateway sends messages WITHOUT timestamps (compact history)
        let gatewayMessages = [
            ChatMessage(id: "msg-1", role: .assistant, content: "Hello", timestamp: ""),
        ]
        let merged = cache.merge(gatewayMessages, profile: profile, sessionIDs: [sessionId])

        XCTAssertEqual(merged[0].timestamp, "2024-01-01T10:00:00Z")

        cache.clear(profile: profile)
    }

    func testMergeDoesNotOverrideExistingTimestamp() {
        let cache = SessionPresentationCache.shared
        let sessionId = "test-merge-no-override-\(UUID().uuidString)"
        let profile = "test"

        let savedMessages = [
            ChatMessage(id: "msg-1", role: .assistant, content: "Hello", timestamp: "2024-01-01T10:00:00Z"),
        ]
        cache.save(savedMessages, profile: profile, sessionIDs: [sessionId])

        let gatewayMessages = [
            ChatMessage(id: "msg-1", role: .assistant, content: "Hello", timestamp: "2024-06-01T12:00:00Z"),
        ]
        let merged = cache.merge(gatewayMessages, profile: profile, sessionIDs: [sessionId])

        XCTAssertEqual(merged[0].timestamp, "2024-06-01T12:00:00Z")

        cache.clear(profile: profile)
    }

    // MARK: - Merge: tool input restoration

    func testMergeRestoresToolInputFromPreview() {
        let cache = SessionPresentationCache.shared
        let sessionId = "test-merge-tool-\(UUID().uuidString)"
        let profile = "test"

        let savedMessages = [
            ChatMessage(
                id: "msg-tool", role: .tool, content: "",
                timestamp: "2024-01-01",
                tool: ToolActivity(id: nil, name: "terminal", input: "ls -la", output: "output", status: .complete)
            ),
        ]
        cache.save(savedMessages, profile: profile, sessionIDs: [sessionId])

        // Gateway sends tool with empty input (compact history)
        let gatewayMessages = [
            ChatMessage(
                id: "msg-tool", role: .tool, content: "",
                timestamp: "",
                tool: ToolActivity(id: nil, name: "terminal", input: nil, output: "output", status: .complete)
            ),
        ]
        let merged = cache.merge(gatewayMessages, profile: profile, sessionIDs: [sessionId])

        XCTAssertNotNil(merged[0].tool?.input)
        XCTAssertFalse(merged[0].tool?.input?.isEmpty ?? true)

        cache.clear(profile: profile)
    }

    // MARK: - Merge: attachment restoration

    func testMergeRestoresAttachments() {
        let cache = SessionPresentationCache.shared
        let sessionId = "test-merge-attach-\(UUID().uuidString)"
        let profile = "test"

        let attachment = Attachment(id: "att-1", name: "image.png", uri: "file:///tmp/image.png", mimeType: "image/png", kind: .image)
        let savedMessages = [
            ChatMessage(id: "msg-1", role: .user, content: "Look", timestamp: "2024-01-01", attachments: [attachment]),
        ]
        cache.save(savedMessages, profile: profile, sessionIDs: [sessionId])

        let gatewayMessages = [
            ChatMessage(id: "msg-1", role: .user, content: "Look", timestamp: "", attachments: nil),
        ]
        let merged = cache.merge(gatewayMessages, profile: profile, sessionIDs: [sessionId])

        XCTAssertEqual(merged[0].attachments?.count, 1)
        XCTAssertEqual(merged[0].attachments?.first?.id, "att-1")

        cache.clear(profile: profile)
    }

    // MARK: - Merge: no cache available

    func testMergeReturnsOriginalWhenNoCache() {
        let cache = SessionPresentationCache.shared
        let sessionId = "test-no-cache-\(UUID().uuidString)"

        let messages = [
            ChatMessage(id: "msg-1", role: .user, content: "Hello", timestamp: "2024-01-01"),
        ]
        let merged = cache.merge(messages, profile: "test", sessionIDs: [sessionId])

        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].content, "Hello")
    }

    // MARK: - Merge: ID-based matching

    func testMergeMatchesByExactId() {
        let cache = SessionPresentationCache.shared
        let sessionId = "test-merge-id-\(UUID().uuidString)"
        let profile = "test"

        let savedMessages = [
            ChatMessage(id: "unique-id-123", role: .assistant, content: "Response", timestamp: "2024-01-01T10:00:00Z"),
        ]
        cache.save(savedMessages, profile: profile, sessionIDs: [sessionId])

        let gatewayMessages = [
            ChatMessage(id: "unique-id-123", role: .assistant, content: "Response", timestamp: ""),
        ]
        let merged = cache.merge(gatewayMessages, profile: profile, sessionIDs: [sessionId])

        XCTAssertEqual(merged[0].timestamp, "2024-01-01T10:00:00Z")

        cache.clear(profile: profile)
    }

    // MARK: - Merge: role mismatch prevention

    func testMergeDoesNotMatchAcrossRoles() {
        let cache = SessionPresentationCache.shared
        let sessionId = "test-merge-role-\(UUID().uuidString)"
        let profile = "test"

        let savedMessages = [
            ChatMessage(id: "msg-1", role: .assistant, content: "Response", timestamp: "2024-01-01"),
        ]
        cache.save(savedMessages, profile: profile, sessionIDs: [sessionId])

        let gatewayMessages = [
            ChatMessage(id: "msg-1", role: .user, content: "Response", timestamp: ""),
        ]
        let merged = cache.merge(gatewayMessages, profile: profile, sessionIDs: [sessionId])

        // Different role = no match = timestamp not restored
        XCTAssertEqual(merged[0].timestamp, "")

        cache.clear(profile: profile)
    }

    // MARK: - Save + clear isolation

    func testClearRemovesSpecificProfile() {
        let cache = SessionPresentationCache.shared
        let sessionId = "test-clear-\(UUID().uuidString)"
        let profile = "test-clear-profile"

        let messages = [
            ChatMessage(id: "msg-1", role: .user, content: "data", timestamp: "2024-01-01"),
        ]
        cache.save(messages, profile: profile, sessionIDs: [sessionId])
        cache.clear(profile: profile)

        let merged = cache.merge(messages, profile: profile, sessionIDs: [sessionId])
        // After clear, no cache to restore from, but messages still returned
        XCTAssertEqual(merged.count, 1)
    }

    func testRemoveSessionsDropsEveryAliasRecordButLeavesSiblings() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "remove-test"
        let deletedPrimary = "remove-deleted-primary"
        let deletedAlias = "remove-deleted-alias"
        let sibling = "remove-sibling"

        let messages = [
            ChatMessage(id: "msg-1", role: .user, content: "Remove me", timestamp: "2024-01-01"),
        ]
        cache.save(messages, profile: profile, sessionIDs: [deletedPrimary, deletedAlias])
        cache.save(
            [ChatMessage(id: "msg-2", role: .user, content: "Keep me", timestamp: "2024-01-02")],
            profile: profile,
            sessionIDs: [sibling]
        )

        cache.removeSessions(profile: profile, sessionIDs: [deletedPrimary, deletedAlias])

        let probe = ChatMessage(id: "msg-1", role: .user, content: "Remove me", timestamp: "")
        for alias in [deletedPrimary, deletedAlias] {
            XCTAssertEqual(
                cache.merge([probe], profile: profile, sessionIDs: [alias]).first?.timestamp,
                "",
                "A deleted conversation's cached presentation must not survive under any alias"
            )
        }
        XCTAssertEqual(
            cache.merge(
                [ChatMessage(id: "msg-2", role: .user, content: "Keep me", timestamp: "")],
                profile: profile,
                sessionIDs: [sibling]
            ).first?.timestamp,
            "2024-01-02",
            "Sibling conversations keep their cached presentation"
        )
    }

    // MARK: - Durable-owned persistence (runtime alias retirement)

    func testConsolidationMigratesRuntimeOnlyRecordToDurableKeyWithoutLoss() throws {
        // Runtime-only establishment: presentation cached under runtime-x
        // must MIGRATE to the durable key when stored-A is established —
        // never be lost — and the mutable runtime key must be retired.
        let (cache, _, tickClock, _) = try makeIsolatedCache()
        let profile = "consolidate"
        let messages = [
            ChatMessage(id: "m1", role: .assistant, content: "Answer", timestamp: "ts-1"),
            ChatMessage(
                id: "m2",
                role: .user,
                content: "Question",
                timestamp: "ts-2",
                tool: ToolActivity(id: "t1", name: "shell", input: "", output: "files", status: .complete)
            ),
        ]
        cache.save(messages, profile: profile, sessionIDs: ["runtime-x"])
        tickClock()

        cache.consolidateUnderDurableKey(
            profile: profile,
            durableSessionID: "stored-a",
            runtimeAliases: ["runtime-x"]
        )

        let probe = messages.map { message -> ChatMessage in
            var row = ChatMessage(id: message.id, role: message.role, content: message.content, timestamp: "")
            // The merge only ENRICHES an existing tool row — mirror the
            // gateway's compact shape (tool present, details omitted).
            if let tool = message.tool {
                row.tool = ToolActivity(id: tool.id, name: tool.name, input: "", output: nil, status: tool.status)
            }
            return row
        }
        let merged = cache.merge(probe, profile: profile, sessionIDs: ["stored-a"])
        XCTAssertEqual(merged.map(\.timestamp), ["ts-1", "ts-2"], "Establishment migrates the record")
        XCTAssertEqual(merged[1].tool?.input, "files", "Tool metadata migrates with the record")
        XCTAssertEqual(
            cache.merge(probe, profile: profile, sessionIDs: ["runtime-x"]).map(\.timestamp),
            ["", ""],
            "The runtime-keyed copy is retired"
        )
    }

    func testReattributedRuntimeCannotLeakPresentationIntoAnotherConversation() throws {
        // The reported bleed: A's presentation (pending approval card
        // included) was cached under runtime-x; the gateway later
        // re-attributes runtime-x to stored-B. After consolidation retired
        // the runtime key, restoring B through runtime-x must find NOTHING
        // of A's — while A's own presentation survives under its durable key.
        let (cache, _, tickClock, _) = try makeIsolatedCache()
        let profile = "bleed"
        let approval = ApprovalActivity(
            sessionId: "runtime-x",
            command: "",
            description: "A's pending approval",
            choices: ["once", "deny"],
            allowPermanent: false,
            smartDenied: false,
            status: .pending,
            choice: nil,
            error: nil
        )
        let aMessages = [
            ChatMessage(
                id: "a-approval",
                role: .approval,
                content: "A's pending approval",
                timestamp: "a-ts",
                approval: approval
            ),
        ]
        cache.save(aMessages, profile: profile, sessionIDs: ["stored-a", "runtime-x"])
        tickClock()

        cache.consolidateUnderDurableKey(
            profile: profile,
            durableSessionID: "stored-a",
            runtimeAliases: ["runtime-x"]
        )

        // Restore B using the re-attributed runtime id.
        let bProbe = [
            ChatMessage(id: "b-row", role: .assistant, content: "B's own reply", timestamp: "")
        ]
        let restoredForB = cache.merge(
            bProbe,
            profile: profile,
            sessionIDs: ["runtime-x"],
            includePendingApprovals: true
        )
        XCTAssertNil(restoredForB[0].approval, "A's pending approval must not cross into B")
        XCTAssertEqual(restoredForB[0].timestamp, "", "A's timestamps must not cross into B")
        XCTAssertFalse(restoredForB.contains { $0.role == .approval })

        // Positive control: A still restores through its durable key, and the
        // migrated card now answers against the DURABLE session — after a
        // later rotation of runtime-x, an approve tap can never dispatch to
        // whatever the old runtime id routes to.
        let aProbe = [
            ChatMessage(id: "a-approval", role: .approval, content: "A's pending approval", timestamp: "")
        ]
        let restoredForA = cache.merge(
            aProbe,
            profile: profile,
            sessionIDs: ["stored-a"],
            includePendingApprovals: true
        )
        XCTAssertEqual(restoredForA[0].approval?.description, "A's pending approval")
        XCTAssertEqual(restoredForA[0].timestamp, "a-ts")
        XCTAssertEqual(
            restoredForA[0].approval?.sessionId, "stored-a",
            "Consolidation rewrites the card's routing identity to the durable session"
        )
    }

    func testConsolidationKeepsExistingDurableRecordOverAliasCopy() throws {
        // When the durable key already holds the live write, consolidation
        // must keep it (dropping stale alias copies), not overwrite it with
        // an older alias snapshot.
        let (cache, _, tickClock, _) = try makeIsolatedCache()
        let profile = "keep-live"
        cache.save(
            [ChatMessage(id: "live", role: .assistant, content: "Live durable write", timestamp: "live-ts")],
            profile: profile,
            sessionIDs: ["stored-a"]
        )
        tickClock()
        cache.save(
            [ChatMessage(id: "stale", role: .assistant, content: "Stale alias copy", timestamp: "stale-ts")],
            profile: profile,
            sessionIDs: ["runtime-x"]
        )

        cache.consolidateUnderDurableKey(
            profile: profile,
            durableSessionID: "stored-a",
            runtimeAliases: ["runtime-x"]
        )

        let probe = [ChatMessage(id: "live", role: .assistant, content: "Live durable write", timestamp: "")]
        XCTAssertEqual(
            cache.merge(probe, profile: profile, sessionIDs: ["stored-a"]).first?.timestamp,
            "live-ts",
            "The durable record is the live write and survives"
        )
        XCTAssertEqual(
            cache.merge(
                [ChatMessage(id: "stale", role: .assistant, content: "Stale alias copy", timestamp: "")],
                profile: profile,
                sessionIDs: ["runtime-x"]
            ).map(\.timestamp),
            [""],
            "The alias copy is retired"
        )
    }

    func testConsolidationPromotesNewPendingApprovalIntoExistingDurableRecord() throws {
        // The notification-promotion case: the durable record already holds
        // normal presentation when a fresh pending approval arrives under a
        // runtime alias. Consolidation must promote the CARD (deduped,
        // routing id rewritten to the durable session) while keeping the
        // durable transcript authoritative — and retire the alias key.
        let (cache, _, tickClock, _) = try makeIsolatedCache()
        let profile = "promote"
        cache.save(
            [ChatMessage(id: "d1", role: .assistant, content: "Durable transcript", timestamp: "durable-ts")],
            profile: profile,
            sessionIDs: ["stored-a"]
        )
        tickClock()
        let approval = ApprovalActivity(
            sessionId: "runtime-x",
            command: "",
            description: "Fresh push approval",
            choices: ["once", "deny"],
            allowPermanent: false,
            smartDenied: false,
            status: .pending,
            choice: nil,
            error: nil
        )
        cache.save(
            [
                ChatMessage(
                    id: "approval-runtime-x",
                    role: .approval,
                    content: "Fresh push approval",
                    timestamp: "push-ts",
                    approval: approval
                )
            ],
            profile: profile,
            sessionIDs: ["runtime-old"]
        )

        cache.consolidateUnderDurableKey(
            profile: profile,
            durableSessionID: "stored-a",
            // Production unions every runtime the admitted resume knows: the
            // push-named key (runtime-old) AND the card's own embedded
            // session key (runtime-x) — both are retired by promotion.
            runtimeAliases: ["runtime-old", "runtime-x"]
        )

        let probe = [
            ChatMessage(id: "d1", role: .assistant, content: "Durable transcript", timestamp: ""),
            ChatMessage(id: "approval-runtime-x", role: .approval, content: "Fresh push approval", timestamp: ""),
        ]
        let merged = cache.merge(
            probe,
            profile: profile,
            sessionIDs: ["stored-a"],
            includePendingApprovals: true
        )
        XCTAssertEqual(merged[0].timestamp, "durable-ts", "The durable transcript stays authoritative")
        XCTAssertEqual(
            merged[1].approval?.sessionId, "stored-a",
            "The promoted card answers against the durable session"
        )
        XCTAssertEqual(merged[1].approval?.status, .pending)
        // No duplicates, no runtime key: consolidating again must not add a
        // second card, and the runtime-old copy is gone.
        cache.consolidateUnderDurableKey(
            profile: profile,
            durableSessionID: "stored-a",
            runtimeAliases: ["runtime-old", "runtime-x"]
        )
        let mergedAgain = cache.merge(
            probe,
            profile: profile,
            sessionIDs: ["stored-a"],
            includePendingApprovals: true
        )
        XCTAssertEqual(mergedAgain.filter { $0.role == .approval }.count, 1)
        XCTAssertNil(
            cache.merge([probe[1]], profile: profile, sessionIDs: ["runtime-old"], includePendingApprovals: true)
                .first?.approval,
            "The runtime alias key is retired — no card answers from it"
        )
    }

    func testConsolidationPromotesPendingClarifyIntoExistingDurableRecordWithoutRewritingRequestId() throws {
        // Clarify request ids are request identity (relay-minted), not
        // session routing identity: promotion must preserve them verbatim,
        // dedupe on a second pass, and retire the alias key.
        let (cache, _, tickClock, _) = try makeIsolatedCache()
        let profile = "promote-clarify"
        cache.save(
            [ChatMessage(id: "d1", role: .assistant, content: "Durable transcript", timestamp: "durable-ts")],
            profile: profile,
            sessionIDs: ["stored-a"]
        )
        tickClock()
        cache.save(
            [
                ChatMessage(
                    id: "clarify-conduit-push-q1",
                    role: .clarify,
                    content: "Which env?",
                    timestamp: "push-ts",
                    clarify: ClarifyActivity(
                        requestId: "conduit-push-q1",
                        question: "Which env?",
                        choices: [ClarifyChoice(label: "staging", value: "staging")],
                        status: .pending,
                        answer: nil,
                        error: nil
                    )
                )
            ],
            profile: profile,
            sessionIDs: ["runtime-old"]
        )

        cache.consolidateUnderDurableKey(
            profile: profile,
            durableSessionID: "stored-a",
            runtimeAliases: ["runtime-old"]
        )

        let probe = [ChatMessage(id: "p", role: .assistant, content: "probe", timestamp: "")]
        let merged = cache.merge(probe, profile: profile, sessionIDs: ["stored-a"], includePendingClarifications: true)
        let cards = merged.filter { $0.clarify?.requestId == "conduit-push-q1" }
        XCTAssertEqual(cards.count, 1, "Exactly one promoted clarify card")
        XCTAssertEqual(cards.first?.clarify?.requestId, "conduit-push-q1", "Request ids are never rewritten")
        cache.consolidateUnderDurableKey(
            profile: profile,
            durableSessionID: "stored-a",
            runtimeAliases: ["runtime-old"]
        )
        let mergedAgain = cache.merge(probe, profile: profile, sessionIDs: ["stored-a"], includePendingClarifications: true)
        XCTAssertEqual(
            mergedAgain.filter { $0.clarify?.requestId == "conduit-push-q1" }.count, 1,
            "Promotion dedupes by decision key"
        )
        XCTAssertTrue(
            cache.merge(probe, profile: profile, sessionIDs: ["runtime-old"], includePendingClarifications: true)
                .filter { $0.clarify?.requestId == "conduit-push-q1" }.isEmpty,
            "The runtime alias key is retired"
        )
    }

    func testConsolidationRefreshesExpiredDurableMarkerSoPromotedCardStaysVisible() throws {
        // A durable record whose unconfirmed marker has expired must not
        // kill a freshly promoted card: promotion refreshes the marker from
        // the contributing alias so the card renders after the promotion.
        let (cache, cacheDefaults, tickClock, _) = try makeIsolatedCache()
        let profile = "expired-marker"
        let expiredApproval = ApprovalActivity(
            sessionId: "stored-a",
            command: "",
            description: "Old durable card",
            choices: ["once", "deny"],
            allowPermanent: false,
            smartDenied: false,
            status: .pending,
            choice: nil,
            error: nil
        )
        cache.save(
            [
                ChatMessage(
                    id: "approval-old",
                    role: .approval,
                    content: "Old durable card",
                    timestamp: "old-ts",
                    approval: expiredApproval
                )
            ],
            profile: profile,
            sessionIDs: ["stored-a"],
            unconfirmedPendingDecisionKeys: ["approval:stored-a"]
        )
        // Age the durable record's marker past the 24h unconfirmed window.
        for _ in 0..<8_700 { tickClock() }
        let freshApproval = ApprovalActivity(
            sessionId: "runtime-x",
            command: "",
            description: "Fresh push approval",
            choices: ["once", "deny"],
            allowPermanent: false,
            smartDenied: false,
            status: .pending,
            choice: nil,
            error: nil
        )
        cache.recordPendingDecision(
            ChatMessage(
                id: "approval-fresh",
                role: .approval,
                content: "Fresh push approval",
                timestamp: "fresh-ts",
                approval: freshApproval
            ),
            profile: profile,
            sessionIDs: ["runtime-x"]
        )
        XCTAssertEqual(
            cache.storedPendingDecisionKeys(profile: profile, sessionIDs: ["runtime-x"]),
            ["approval:runtime-x"],
            "Fixture check: the fresh card is staged under the runtime key"
        )
        XCTAssertTrue(
            cache.unconfirmedPendingDecisionDate(profile: profile, sessionIDs: ["stored-a"]).map {
                cache.isUnconfirmedPendingDecisionExpired(since: $0)
            } ?? false,
            "Fixture check: the durable marker is expired at consolidation time"
        )

        cache.consolidateUnderDurableKey(
            profile: profile,
            durableSessionID: "stored-a",
            runtimeAliases: ["runtime-x"]
        )

        XCTAssertEqual(
            cache.storedPendingDecisionKeys(profile: profile, sessionIDs: ["stored-a"]),
            ["approval:stored-a"],
            "Promotion must land the fresh card in the durable record"
        )

        let probe = [
            ChatMessage(id: "approval-fresh", role: .approval, content: "Fresh push approval", timestamp: "")
        ]
        let merged = cache.merge(
            probe,
            profile: profile,
            sessionIDs: ["stored-a"],
            includePendingApprovals: true
        )
        XCTAssertEqual(
            merged.first?.approval?.description, "Fresh push approval",
            "The freshly promoted card must not be killed by the durable record's expired marker"
        )
        XCTAssertEqual(merged.first?.approval?.sessionId, "stored-a")
    }

    func testConsolidationStaleAliasNeverOverwritesDurableTranscript() throws {
        // Inverse protection: a stale alias snapshot with NO new pending
        // decision must not touch the durable transcript presentation at
        // all — the alias key is simply retired.
        let (cache, _, tickClock, _) = try makeIsolatedCache()
        let profile = "stale-alias"
        let durableMessages = [
            ChatMessage(id: "d1", role: .assistant, content: "Fresh row", timestamp: "fresh-ts"),
            ChatMessage(id: "d2", role: .user, content: "Second", timestamp: "fresh-ts-2"),
        ]
        cache.save(durableMessages, profile: profile, sessionIDs: ["stored-a"])
        tickClock()
        let staleMessages = [
            ChatMessage(id: "s1", role: .assistant, content: "Stale row", timestamp: "stale-ts"),
        ]
        cache.save(staleMessages, profile: profile, sessionIDs: ["runtime-x"])

        cache.consolidateUnderDurableKey(
            profile: profile,
            durableSessionID: "stored-a",
            runtimeAliases: ["runtime-x"]
        )

        let probe = durableMessages.map { message in
            ChatMessage(id: message.id, role: message.role, content: message.content, timestamp: "")
        }
        XCTAssertEqual(
            cache.merge(probe, profile: profile, sessionIDs: ["stored-a"]).map(\.timestamp),
            ["fresh-ts", "fresh-ts-2"],
            "The durable transcript presentation is unchanged"
        )
        XCTAssertTrue(
            cache.merge(
                staleMessages.map { message in
                    ChatMessage(id: message.id, role: message.role, content: message.content, timestamp: "")
                },
                profile: profile,
                sessionIDs: ["runtime-x"]
            ).allSatisfy { $0.timestamp.isEmpty },
            "The stale alias key is retired"
        )
    }

    func testConsolidationPreservesPendingClarifyThroughEstablishment() throws {
        // A pending clarify recorded under a runtime-only identity survives
        // the runtime→durable establishment migration.
        let (cache, _, tickClock, _) = try makeIsolatedCache()
        let profile = "clarify-migrate"
        let clarify = ClarifyActivity(
            requestId: "conduit-push-xyz",
            question: "Which env?",
            choices: [ClarifyChoice(label: "staging", value: "staging")],
            status: .pending,
            answer: nil,
            error: nil
        )
        cache.save(
            [
                ChatMessage(
                    id: "clarify-conduit-push-xyz",
                    role: .clarify,
                    content: "Which env?",
                    timestamp: "c-ts",
                    clarify: clarify
                )
            ],
            profile: profile,
            sessionIDs: ["runtime-only"]
        )
        tickClock()

        cache.consolidateUnderDurableKey(
            profile: profile,
            durableSessionID: "stored-a",
            runtimeAliases: ["runtime-only"]
        )

        let probe = [ChatMessage(id: "probe", role: .assistant, content: "p", timestamp: "")]
        let restored = cache.merge(probe, profile: profile, sessionIDs: ["stored-a"], includePendingClarifications: true)
        XCTAssertTrue(
            restored.contains { $0.clarify?.requestId == "conduit-push-xyz" && $0.clarify?.status == .pending },
            "The pending clarify migrates with the record"
        )
    }


    // MARK: - Multiple session IDs

    func testSaveAndMergeAcrossLineageSessionIds() {
        let cache = SessionPresentationCache.shared
        let primaryId = "test-lineage-primary-\(UUID().uuidString)"
        let altId = "test-lineage-alt-\(UUID().uuidString)"
        let profile = "test"

        let messages = [
            ChatMessage(id: "msg-1", role: .user, content: "Hello", timestamp: "2024-01-01"),
        ]
        cache.save(messages, profile: profile, sessionIDs: [primaryId, altId])

        // Merging with altId should still find the cache
        let gatewayMessages = [
            ChatMessage(id: "msg-1", role: .user, content: "Hello", timestamp: ""),
        ]
        let merged = cache.merge(gatewayMessages, profile: profile, sessionIDs: [altId])

        XCTAssertEqual(merged[0].timestamp, "2024-01-01")

        cache.clear(profile: profile)
    }

    // MARK: - Masked input prompts

    func testSaveNeverPersistsMaskedInputPromptCards() throws {
        let (cache, defaults, _, _) = try makeIsolatedCache()
        let prompt = try XCTUnwrap(InputPromptActivity.from(
            requestId: "srq-inputprompt1",
            method: "sudo",
            params: ["session_id": .string("runtime-1"), "command": .string("sudo apt install marker-command")]
        ))
        let messages = [
            ChatMessage(id: "msg-1", role: .user, content: "Hello cache marker", timestamp: "2024-01-01"),
            ChatMessage(id: "input-prompt-srq-inputprompt1", role: .inputPrompt, content: prompt.title,
                        timestamp: "2024-01-01", inputPrompt: prompt)
        ]
        cache.save(messages, profile: "test", sessionIDs: ["runtime-1"])
        cache.waitForPendingWrites()

        let stored = defaults.dictionaryRepresentation().values.compactMap { value -> String? in
            if let data = value as? Data { return String(decoding: data, as: UTF8.self) }
            return value as? String
        }.joined(separator: "\n")
        XCTAssertTrue(stored.contains("msg-1"), "The ordinary row must still be cached")
        XCTAssertFalse(stored.contains("srq-inputprompt1"), "A masked input card must never reach disk")
        XCTAssertFalse(stored.contains("marker-command"))
    }

    // MARK: - Multi-alias merge: logical-snapshot deduplication

    /// Isolated cache with a manually advanced clock so alias-write order
    /// (and therefore CachedSession.updatedAt comparisons) is deterministic.
    private func makeIsolatedCache() throws -> (cache: SessionPresentationCache, defaults: UserDefaults, tickClock: () -> Void, suiteName: String) {
        let suiteName = "SessionPresentationCacheTests.dedup." + UUID().uuidString
        let defaults = try XCTUnwrap(
            UserDefaults(suiteName: suiteName),
            "Could not create isolated UserDefaults suite"
        )
        let clock = DeterministicClock()
        let cache = SessionPresentationCache(defaults: defaults, now: { clock.currentValue() })
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        return (cache, defaults, { clock.advance() }, suiteName)
    }

    /// THE reported bug shape: one transcript saved under [primary,
    /// resolved] and later REWRITTEN through only one alias with fresher
    /// presentation metadata (same messages - Hermes re-stamped them).
    /// Merging through both aliases must yield the freshest snapshot's
    /// metadata exactly once per row. The old duplicated-candidate pool
    /// flattened both generations and could attach stale metadata.
    func testDualAliasMergeYieldsFreshestSnapshotOncePerRow() throws {
        let (cache, _, tickClock, _) = try makeIsolatedCache()
        let primaryId = "alias-primary-" + UUID().uuidString
        let resolvedId = "alias-resolved-" + UUID().uuidString
        let profile = "test"

        func generation(prefix: String) -> [ChatMessage] {
            (1...5).map { index in
                ChatMessage(
                    id: "gen-row-" + String(index),
                    role: .assistant,
                    content: "Status digest " + String(index),
                    timestamp: prefix + String(index)
                )
            }
        }

        cache.save(generation(prefix: "stale-"), profile: profile, sessionIDs: [primaryId, resolvedId])
        tickClock()
        cache.save(generation(prefix: "fresh-"), profile: profile, sessionIDs: [resolvedId])

        // Regenerated ids force fingerprint-based matching instead of the
        // exact-id path.
        let gatewayMessages = (1...5).map { index in
            ChatMessage(id: "gw-" + String(index), role: .assistant, content: "Status digest " + String(index), timestamp: "")
        }
        let merged = cache.merge(gatewayMessages, profile: profile, sessionIDs: [primaryId, resolvedId])

        XCTAssertEqual(
            merged.map(\.timestamp),
            ["fresh-1", "fresh-2", "fresh-3", "fresh-4", "fresh-5"]
        )
        cache.clear(profile: profile)
    }

    /// Tool-call flavor of the same drift: same tool name, fresher input
    /// preview. Duplicated candidates must not cross-wire row one's input
    /// with row two's.
    func testRepeatedToolCallsKeepDistinctFreshMetadataAcrossAliases() throws {
        let (cache, _, tickClock, _) = try makeIsolatedCache()
        let primaryId = "tool-primary-" + UUID().uuidString
        let resolvedId = "tool-resolved-" + UUID().uuidString
        let profile = "test"

        func toolGeneration(prefix: String) -> [ChatMessage] {
            (1...2).map { index in
                ChatMessage(
                    id: "tool-row-" + String(index),
                    role: .tool,
                    content: "",
                    timestamp: prefix + "ts-" + String(index),
                    tool: ToolActivity(
                        id: nil,
                        name: "deploy",
                        input: prefix + "input-" + String(index),
                        output: prefix + "output-" + String(index),
                        status: .complete
                    )
                )
            }
        }

        cache.save(toolGeneration(prefix: "stale-"), profile: profile, sessionIDs: [primaryId, resolvedId])
        tickClock()
        cache.save(toolGeneration(prefix: "fresh-"), profile: profile, sessionIDs: [resolvedId])

        let gatewayMessages = (1...2).map { index in
            ChatMessage(
                id: "gw-tool-" + String(index),
                role: .tool,
                content: "",
                timestamp: "",
                tool: ToolActivity(id: nil, name: "deploy", input: nil, output: nil, status: .complete)
            )
        }
        let merged = cache.merge(gatewayMessages, profile: profile, sessionIDs: [primaryId, resolvedId])

        XCTAssertEqual(merged[0].tool?.input, "fresh-input-1")
        XCTAssertEqual(merged[1].tool?.input, "fresh-input-2")
        XCTAssertEqual(merged[0].timestamp, "fresh-ts-1")
        cache.clear(profile: profile)
    }

    // MARK: - Merge: pending tool restoration

    func testPendingToolStartUsesSideRecordUntilFullSave() throws {
        let (cache, defaults, _, _) = try makeIsolatedCache()
        let profile = "pending-side-record"
        let sessionID = "pending-side-" + UUID().uuidString
        cache.save(
            [ChatMessage(id: "history", role: .assistant, content: "History", timestamp: "old")],
            profile: profile,
            sessionIDs: [sessionID]
        )
        let fullStoreBefore = defaults.data(forKey: "conduit.sessionPresentation.v1")
        let pending = ChatMessage(
            id: "pending", role: .tool, content: "", timestamp: "now",
            tool: ToolActivity(id: "call-1", name: "terminal", input: "pwd", output: nil, status: .running)
        )

        cache.recordPendingToolStart(pending, profile: profile, sessionIDs: [sessionID])

        XCTAssertEqual(defaults.data(forKey: "conduit.sessionPresentation.v1"), fullStoreBefore)
        XCTAssertNotNil(defaults.data(forKey: "conduit.sessionPresentation.pendingTools.v1"))
        XCTAssertEqual(cache.merge([], profile: profile, sessionIDs: [sessionID], includePendingTools: true).map(\.id), [pending.id])

        cache.save([pending], profile: profile, sessionIDs: [sessionID])
        XCTAssertNil(defaults.data(forKey: "conduit.sessionPresentation.pendingTools.v1"))
        XCTAssertEqual(cache.merge([], profile: profile, sessionIDs: [sessionID], includePendingTools: true).map(\.id), [pending.id])
    }

    func testARunningCallComesBackWithItsLimit() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let sessionID = "limit-" + UUID().uuidString
        let limit = ToolStepLimit(seconds: 60, isWait: true)
        let running = ChatMessage(
            id: "wait", role: .tool, content: "", timestamp: "2026-12-30T09:00:00Z",
            tool: ToolActivity(id: "t1", name: "process_manage", input: nil, output: nil, status: .running, limit: limit)
        )
        cache.recordPendingToolStart(running, profile: "limit", sessionIDs: [sessionID])
        XCTAssertEqual(cache.merge([], profile: "limit", sessionIDs: [sessionID], includePendingTools: true).map(\.tool?.limit), [limit])
        // Not from a host that doesn't say the turn still runs (issue 5668).
        XCTAssertEqual(
            cache.merge([], profile: "limit", sessionIDs: [sessionID], includePendingTools: true, restoresToolLimits: false).map(\.tool?.limit),
            [nil]
        )
    }

    func testAmbiguousIdlessCompletionDoesNotRemovePendingCalls() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "legacy-idless-pending"
        let sessionID = "legacy-idless-" + UUID().uuidString
        for (id, input) in [("first", "pwd"), ("second", "git status")] {
            cache.recordPendingToolStart(
                ChatMessage(
                    id: id, role: .tool, content: "", timestamp: id,
                    tool: ToolActivity(id: nil, name: "terminal", input: input, output: nil, status: .running)
                ),
                profile: profile,
                sessionIDs: [sessionID]
            )
        }

        cache.resolvePendingTool(named: "terminal", profile: profile, sessionIDs: [sessionID])

        XCTAssertEqual(
            cache.merge([], profile: profile, sessionIDs: [sessionID], includePendingTools: true).map(\.id),
            ["first", "second"],
            "Ambiguous ID-less completions without an exact message ID must not guess or remove either candidate"
        )
    }

    func testUniqueIdlessCompletionRemovesSinglePendingCall() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "legacy-idless-unique"
        let sessionID = "legacy-idless-unique-" + UUID().uuidString
        cache.recordPendingToolStart(
            ChatMessage(
                id: "only", role: .tool, content: "", timestamp: "only",
                tool: ToolActivity(id: nil, name: "terminal", input: "pwd", output: nil, status: .running)
            ),
            profile: profile,
            sessionIDs: [sessionID]
        )

        cache.resolvePendingTool(named: "terminal", profile: profile, sessionIDs: [sessionID])

        XCTAssertEqual(
            cache.merge([], profile: profile, sessionIDs: [sessionID], includePendingTools: true).map(\.id),
            [],
            "A unique ID-less completion safely resolves the single running candidate"
        )
    }

    func testResolvingSpecificMessageDoesNotEvictSubsequentIdentifiedCall() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "mixed-tool-order"
        let sessionID = "mixed-" + UUID().uuidString
        let idless = ChatMessage(
            id: "msg-1", role: .tool, content: "", timestamp: "1",
            tool: ToolActivity(id: nil, name: "terminal", input: "pwd", output: nil, status: .running)
        )
        let identified = ChatMessage(
            id: "msg-2", role: .tool, content: "", timestamp: "2",
            tool: ToolActivity(id: "call-b", name: "terminal", input: "git status", output: nil, status: .running)
        )
        cache.recordPendingToolStart(idless, profile: profile, sessionIDs: [sessionID])
        cache.recordPendingToolStart(identified, profile: profile, sessionIDs: [sessionID])

        // Resolve the ID-less card by its exact message ID
        cache.resolvePendingTool(
            named: "terminal",
            toolID: nil,
            messageID: "msg-1",
            profile: profile,
            sessionIDs: [sessionID]
        )

        // msg-1 is resolved, msg-2 remains in side-store
        XCTAssertEqual(
            cache.merge([], profile: profile, sessionIDs: [sessionID], includePendingTools: true).map(\.id),
            ["msg-2"],
            "Resolving an ID-less card by message ID must never evict subsequent identified tool calls"
        )
    }

    func testIdlessCompletionResolvesMirroredCandidateAcrossPendingAndFullStores() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "mirrored-cross-store"
        let sessionID = "mirrored-" + UUID().uuidString
        let message = ChatMessage(
            id: "msg-shared", role: .tool, content: "", timestamp: "1",
            tool: ToolActivity(id: nil, name: "terminal", input: "pwd", output: nil, status: .running)
        )
        // Saved in full store
        cache.save([message], profile: profile, sessionIDs: [sessionID])
        // Also recorded in pending side-store
        cache.recordPendingToolStart(message, profile: profile, sessionIDs: [sessionID])

        cache.resolvePendingTool(named: "terminal", profile: profile, sessionIDs: [sessionID])

        XCTAssertEqual(
            cache.merge([], profile: profile, sessionIDs: [sessionID], includePendingTools: true).map(\.id),
            [],
            "A mirrored candidate across both stores has a single logical message ID and resolves cleanly"
        )
    }

    func testCrossStoreAmbiguityPreventsIdlessResolution() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "cross-store-ambiguous"
        let sessionID = "ambiguous-" + UUID().uuidString
        let savedMessage = ChatMessage(
            id: "msg-saved", role: .tool, content: "", timestamp: "1",
            tool: ToolActivity(id: nil, name: "terminal", input: "pwd", output: nil, status: .running)
        )
        let pendingMessage = ChatMessage(
            id: "msg-pending", role: .tool, content: "", timestamp: "2",
            tool: ToolActivity(id: nil, name: "terminal", input: "git status", output: nil, status: .running)
        )
        // One in full store, one in pending side-store
        cache.save([savedMessage], profile: profile, sessionIDs: [sessionID])
        cache.recordPendingToolStart(pendingMessage, profile: profile, sessionIDs: [sessionID])

        // ID-less completion must inspect both stores and refuse to resolve either because there are 2 distinct candidates
        cache.resolvePendingTool(named: "terminal", profile: profile, sessionIDs: [sessionID])

        let remainingIDs = Set(cache.merge([], profile: profile, sessionIDs: [sessionID], includePendingTools: true).map(\.id))
        XCTAssertTrue(remainingIDs.contains("msg-saved"))
        XCTAssertTrue(remainingIDs.contains("msg-pending"))
    }

    func testExactMessageIDResolvesAcrossStoresWithoutIdlessAmbiguity() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "exact-cross-store"
        let sessionID = "exact-" + UUID().uuidString
        let savedMessage = ChatMessage(
            id: "msg-saved", role: .tool, content: "", timestamp: "1",
            tool: ToolActivity(id: nil, name: "terminal", input: "pwd", output: nil, status: .running)
        )
        let pendingMessage = ChatMessage(
            id: "msg-pending", role: .tool, content: "", timestamp: "2",
            tool: ToolActivity(id: nil, name: "terminal", input: "git status", output: nil, status: .running)
        )
        cache.save([savedMessage], profile: profile, sessionIDs: [sessionID])
        cache.recordPendingToolStart(pendingMessage, profile: profile, sessionIDs: [sessionID])

        // Exact messageID resolution targets msg-pending and ignores ambiguity
        cache.resolvePendingTool(
            named: "terminal",
            messageID: "msg-pending",
            profile: profile,
            sessionIDs: [sessionID]
        )

        let remainingIDs = cache.merge([], profile: profile, sessionIDs: [sessionID], includePendingTools: true).map(\.id)
        XCTAssertEqual(remainingIDs, ["msg-saved"])
    }

    func testFullSaveDoesNotFoldPendingMarkerSupersededByStableCompletion() throws {
        let (cache, defaults, _, _) = try makeIsolatedCache()
        let profile = "pending-completed-before-flush"
        let sessionID = "pending-completed-" + UUID().uuidString
        let pending = ChatMessage(
            id: "local-running", role: .tool, content: "", timestamp: "start",
            tool: ToolActivity(id: "call-1", name: "terminal", input: "pwd", output: nil, status: .running)
        )
        cache.recordPendingToolStart(pending, profile: profile, sessionIDs: [sessionID])

        let completion = ChatMessage(
            id: "gateway-complete", role: .tool, content: "", timestamp: "done",
            tool: ToolActivity(id: "call-1", name: "terminal", input: nil, output: "/repo", status: .complete)
        )
        cache.save([completion], profile: profile, sessionIDs: [sessionID])

        XCTAssertNil(defaults.data(forKey: "conduit.sessionPresentation.pendingTools.v1"))
        let restored = cache.merge([], profile: profile, sessionIDs: [sessionID], includePendingTools: true)
        XCTAssertFalse(restored.contains { $0.tool?.status == .running })
    }

    func testProfileClearAndAliasConsolidationCoverPendingSideRecords() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "pending-side-lifecycle"
        let runtimeID = "runtime-" + UUID().uuidString
        let durableID = "durable-" + UUID().uuidString
        let pending = ChatMessage(
            id: "pending", role: .tool, content: "", timestamp: "now",
            tool: ToolActivity(id: "call-1", name: "terminal", input: "pwd", output: nil, status: .running)
        )
        cache.recordPendingToolStart(pending, profile: profile, sessionIDs: [runtimeID])

        cache.consolidateUnderDurableKey(
            profile: profile,
            durableSessionID: durableID,
            runtimeAliases: [runtimeID]
        )

        XCTAssertTrue(cache.merge([], profile: profile, sessionIDs: [runtimeID], includePendingTools: true).isEmpty)
        XCTAssertEqual(
            cache.merge([], profile: profile, sessionIDs: [durableID], includePendingTools: true).map(\.id),
            [pending.id]
        )
        cache.clear(profile: profile)
        XCTAssertTrue(cache.merge([], profile: profile, sessionIDs: [durableID], includePendingTools: true).isEmpty)
    }

    func testLegacyIDLessResolutionKeepsBothDistinctRecordsOnCrossStoreAmbiguity() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "legacy-split-store"
        let sessionID = "legacy-split-" + UUID().uuidString
        let older = ChatMessage(
            id: "older-full", role: .tool, content: "", timestamp: "older",
            tool: ToolActivity(id: nil, name: "terminal", input: "pwd", output: nil, status: .running)
        )
        cache.save([older], profile: profile, sessionIDs: [sessionID])
        let newer = ChatMessage(
            id: "newer-side", role: .tool, content: "", timestamp: "newer",
            tool: ToolActivity(id: nil, name: "terminal", input: "git status", output: nil, status: .running)
        )
        cache.recordPendingToolStart(newer, profile: profile, sessionIDs: [sessionID])

        cache.resolvePendingTool(named: "terminal", profile: profile, sessionIDs: [sessionID])

        let remaining = Set(cache.merge([], profile: profile, sessionIDs: [sessionID], includePendingTools: true).map(\.id))
        XCTAssertEqual(
            remaining,
            [older.id, newer.id],
            "Cross-store ambiguity must not guess or remove distinct calls from either persistence layer"
        )
    }

    func testMergeRestoresLaterPendingToolAfterHistoricalCompletionWithSameInput() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "pending-tool-same-input"
        let sessionID = "pending-tool-" + UUID().uuidString
        let historical = ChatMessage(
            id: "cached-historical",
            role: .tool,
            content: "",
            timestamp: "older",
            tool: ToolActivity(id: nil, name: "terminal", input: "git status", output: "clean", status: .complete)
        )
        let pending = ChatMessage(
            id: "cached-pending",
            role: .tool,
            content: "",
            timestamp: "newer",
            tool: ToolActivity(id: nil, name: "terminal", input: "git status", output: nil, status: .running)
        )
        cache.save([historical], profile: profile, sessionIDs: [sessionID])
        cache.recordPendingToolStart(pending, profile: profile, sessionIDs: [sessionID])

        let gatewayHistorical = ChatMessage(
            id: "gateway-historical",
            role: .tool,
            content: "",
            timestamp: "",
            tool: ToolActivity(id: nil, name: "terminal", input: "git status", output: "clean", status: .complete)
        )
        let merged = cache.merge(
            [gatewayHistorical],
            profile: profile,
            sessionIDs: [sessionID],
            includePendingTools: true
        )

        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged.last?.id, pending.id)
        XCTAssertEqual(merged.last?.tool?.status, .running)
    }

    /// A provider that numbers its calls per turn gives the running turn's
    /// call an earlier turn's id: the earlier turn's completion doesn't
    /// resolve the running card (issue 3765). One from before the cache's
    /// last prompt still does.
    func testMergeKeepsTheRunningTurnsToolWhenAnEarlierTurnUsedItsID() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "per-turn-tool-ids"
        let sessionID = "per-turn-" + UUID().uuidString
        let id = "functions.web_search:0"
        let first = ChatMessage(id: "u1", role: .user, content: "Search it", timestamp: "1")
        let earlier = ChatMessage(
            id: "tool-1", role: .tool, content: "", timestamp: "2",
            tool: ToolActivity(id: id, name: "web_search", input: "first", output: "found", status: .complete)
        )
        let reply = ChatMessage(id: "a1", role: .assistant, content: "Found it.", timestamp: "3")
        let second = ChatMessage(id: "u2", role: .user, content: "And again", timestamp: "4")
        let running = ChatMessage(
            id: "tool-2", role: .tool, content: "", timestamp: "5",
            tool: ToolActivity(id: id, name: "web_search", input: "second", output: nil, status: .running)
        )
        cache.save([first, earlier, reply, second, running], profile: profile, sessionIDs: [sessionID])

        let merged = cache.merge(
            [first, earlier, reply, second],
            profile: profile,
            sessionIDs: [sessionID],
            includePendingTools: true
        )

        XCTAssertEqual(merged.map(\.id), ["u1", "tool-1", "a1", "u2", "tool-2"])
        XCTAssertEqual(merged.last?.tool?.status, .running)
    }

    /// The earlier turn's row is gone from the cache (past its window), so
    /// nothing matches the gateway's completion by row id: it still mustn't
    /// take the running turn's side record by their shared tool id (issue 3913).
    func testAnEarlierTurnsCompletionNeverTakesTheRunningSideRecordByToolID() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "per-turn-tool-ids-evicted"
        let sessionID = "per-turn-evicted-" + UUID().uuidString
        let id = "functions.web_search:0"
        let second = ChatMessage(id: "u2", role: .user, content: "And again", timestamp: "4")
        cache.save([second], profile: profile, sessionIDs: [sessionID])
        let running = ChatMessage(
            id: "tool-2", role: .tool, content: "", timestamp: "5",
            tool: ToolActivity(id: id, name: "web_search", input: "second", output: nil, status: .running)
        )
        cache.recordPendingToolStart(running, profile: profile, sessionIDs: [sessionID])

        let first = ChatMessage(id: "u1", role: .user, content: "Search it", timestamp: "1")
        let earlier = ChatMessage(
            id: "gateway-tool-1", role: .tool, content: "", timestamp: "2",
            tool: ToolActivity(id: id, name: "web_search", input: "first", output: "found", status: .complete)
        )
        let reply = ChatMessage(id: "a1", role: .assistant, content: "Found it.", timestamp: "3")
        let merged = cache.merge(
            [first, earlier, reply, second],
            profile: profile,
            sessionIDs: [sessionID],
            includePendingTools: true
        )

        XCTAssertEqual(merged.map(\.id), ["u1", "gateway-tool-1", "a1", "u2", "tool-2"])
        XCTAssertEqual(merged.last?.tool?.status, .running)
        XCTAssertEqual(merged[1].tool?.input, "first")
    }

    /// The same, once a save folded the side record into the cached session.
    func testAnEarlierTurnsCompletionNeverTakesASavedRunningCardByToolID() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "per-turn-tool-ids-folded"
        let sessionID = "per-turn-folded-" + UUID().uuidString
        let id = "functions.web_search:0"
        let second = ChatMessage(id: "u2", role: .user, content: "And again", timestamp: "4")
        cache.save([second], profile: profile, sessionIDs: [sessionID])
        let running = ChatMessage(
            id: "tool-2", role: .tool, content: "", timestamp: "5",
            tool: ToolActivity(id: id, name: "web_search", input: "second", output: nil, status: .running)
        )
        cache.recordPendingToolStart(running, profile: profile, sessionIDs: [sessionID])
        cache.save([second], profile: profile, sessionIDs: [sessionID])

        let first = ChatMessage(id: "u1", role: .user, content: "Search it", timestamp: "1")
        let earlier = ChatMessage(
            id: "gateway-tool-1", role: .tool, content: "", timestamp: "2",
            tool: ToolActivity(id: id, name: "web_search", input: "first", output: "found", status: .complete)
        )
        let reply = ChatMessage(id: "a1", role: .assistant, content: "Found it.", timestamp: "3")
        let merged = cache.merge(
            [first, earlier, reply, second],
            profile: profile,
            sessionIDs: [sessionID],
            includePendingTools: true
        )

        XCTAssertEqual(merged.map(\.id), ["u1", "gateway-tool-1", "a1", "u2", "tool-2"])
        XCTAssertEqual(merged.last?.tool?.status, .running)
    }

    /// A call recorded in the cached turn that Hermes finished, with a new
    /// turn started, while Conduit was away still takes its side record.
    func testACompletionFromTheSideRecordsOwnTurnTakesItAfterTheGatewayMovedOn() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "per-turn-tool-ids-away"
        let sessionID = "per-turn-away-" + UUID().uuidString
        let id = "functions.web_search:0"
        let first = ChatMessage(id: "u1", role: .user, content: "Search it", timestamp: "1")
        cache.save([first], profile: profile, sessionIDs: [sessionID])
        let running = ChatMessage(
            id: "tool-1", role: .tool, content: "", timestamp: "2",
            tool: ToolActivity(id: id, name: "web_search", input: "first", output: nil, status: .running)
        )
        cache.recordPendingToolStart(running, profile: profile, sessionIDs: [sessionID])

        let completed = ChatMessage(
            id: "gateway-tool-1", role: .tool, content: "", timestamp: "2",
            tool: ToolActivity(id: id, name: "web_search", input: "first", output: "found", status: .complete)
        )
        let second = ChatMessage(id: "u2", role: .user, content: "And again", timestamp: "4")
        let merged = cache.merge(
            [first, completed, second],
            profile: profile,
            sessionIDs: [sessionID],
            includePendingTools: true
        )

        XCTAssertFalse(merged.contains { $0.tool?.status == .running })
    }

    /// The same with the cached prompt still under its local id: it's found
    /// by its words, not taken for the gateway's newer turn (issue 3993).
    func testACompletionTakesItsSideRecordWhenTheCachedPromptHasALocalID() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "per-turn-tool-ids-local-prompt"
        let sessionID = "per-turn-local-prompt-" + UUID().uuidString
        let id = "functions.web_search:0"
        let localPrompt = ChatMessage(id: "local-1733700000.5", role: .user, content: "Search it", timestamp: "1")
        cache.save([localPrompt], profile: profile, sessionIDs: [sessionID])
        let running = ChatMessage(
            id: "tool-1", role: .tool, content: "", timestamp: "2",
            tool: ToolActivity(id: id, name: "web_search", input: "first", output: nil, status: .running)
        )
        cache.recordPendingToolStart(running, profile: profile, sessionIDs: [sessionID])

        let first = ChatMessage(id: "u1", role: .user, content: "Search it", timestamp: "1")
        let completed = ChatMessage(
            id: "gateway-tool-1", role: .tool, content: "", timestamp: "2",
            tool: ToolActivity(id: id, name: "web_search", input: "first", output: "found", status: .complete)
        )
        let second = ChatMessage(id: "u2", role: .user, content: "And again", timestamp: "4")
        let merged = cache.merge(
            [first, completed, second],
            profile: profile,
            sessionIDs: [sessionID],
            includePendingTools: true
        )

        XCTAssertFalse(merged.contains { $0.tool?.status == .running })
    }

    /// The same words start a later gateway turn too (issue 4235): the cached
    /// prompt, still under its local id, is the first one that says them, so
    /// its completed tool resolves the card.
    func testACompletionTakesItsCardWhenALaterTurnRepeatsThePromptsWords() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "repeated-prompt-words"
        let sessionID = "repeated-prompt-" + UUID().uuidString
        let id = "functions.read_file:0"
        let localPrompt = ChatMessage(id: "local-1733700000.5", role: .user, content: "continue", timestamp: "1")
        let running = ChatMessage(
            id: "tool-1", role: .tool, content: "", timestamp: "2",
            tool: ToolActivity(id: id, name: "read_file", input: "a.txt", output: nil, status: .running)
        )
        cache.save([localPrompt, running], profile: profile, sessionIDs: [sessionID])

        let first = ChatMessage(id: "u1", role: .user, content: "continue", timestamp: "1")
        let completed = ChatMessage(
            id: "gateway-tool-1", role: .tool, content: "", timestamp: "2",
            tool: ToolActivity(id: id, name: "read_file", input: "a.txt", output: "read", status: .complete)
        )
        let second = ChatMessage(id: "u2", role: .user, content: "continue", timestamp: "4")
        let merged = cache.merge(
            [first, completed, second],
            profile: profile,
            sessionIDs: [sessionID],
            includePendingTools: true
        )

        XCTAssertFalse(merged.contains { $0.tool?.status == .running })
    }

    /// And the other way round: the words started an earlier turn the cache
    /// already holds under its gateway id, so the local prompt is the later
    /// one, and its running card isn't resolved by the earlier turn's call of
    /// the same per-turn id.
    func testARepeatedPromptAfterACachedTurnKeepsItsRunningCard() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "repeated-prompt-words-later"
        let sessionID = "repeated-prompt-later-" + UUID().uuidString
        let id = "functions.read_file:0"
        let first = ChatMessage(id: "u1", role: .user, content: "continue", timestamp: "1")
        let completed = ChatMessage(
            id: "gateway-tool-1", role: .tool, content: "", timestamp: "2",
            tool: ToolActivity(id: id, name: "read_file", input: "a.txt", output: "read", status: .complete)
        )
        let localPrompt = ChatMessage(id: "local-1733700009.5", role: .user, content: "continue", timestamp: "4")
        let running = ChatMessage(
            id: "tool-2", role: .tool, content: "", timestamp: "5",
            tool: ToolActivity(id: id, name: "read_file", input: "b.txt", output: nil, status: .running)
        )
        cache.save([first, completed, localPrompt, running], profile: profile, sessionIDs: [sessionID])

        let second = ChatMessage(id: "u2", role: .user, content: "continue", timestamp: "4")
        let merged = cache.merge(
            [first, completed, second],
            profile: profile,
            sessionIDs: [sessionID],
            includePendingTools: true
        )

        XCTAssertTrue(merged.contains { $0.tool?.status == .running && $0.tool?.input == "b.txt" })
    }

    /// #4247 review: with every row before it still under a local id, the
    /// prompts that say the same words pair up in order.
    func testARepeatedPromptWithNoRowFoundByIDPairsInOrder() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "repeated-prompt-words-local"
        let sessionID = "repeated-prompt-local-" + UUID().uuidString
        let id = "functions.read_file:0"
        let firstLocal = ChatMessage(id: "local-1733700001.5", role: .user, content: "continue", timestamp: "1")
        let secondLocal = ChatMessage(id: "local-1733700009.5", role: .user, content: "continue", timestamp: "4")
        let running = ChatMessage(
            id: "tool-2", role: .tool, content: "", timestamp: "5",
            tool: ToolActivity(id: id, name: "read_file", input: "b.txt", output: nil, status: .running)
        )
        cache.save([firstLocal, secondLocal, running], profile: profile, sessionIDs: [sessionID])

        let first = ChatMessage(id: "u1", role: .user, content: "continue", timestamp: "1")
        let completed = ChatMessage(
            id: "gateway-tool-1", role: .tool, content: "", timestamp: "2",
            tool: ToolActivity(id: id, name: "read_file", input: "a.txt", output: "read", status: .complete)
        )
        let second = ChatMessage(id: "u2", role: .user, content: "continue", timestamp: "4")
        let merged = cache.merge(
            [first, completed, second],
            profile: profile,
            sessionIDs: [sessionID],
            includePendingTools: true
        )

        XCTAssertTrue(merged.contains { $0.tool?.status == .running && $0.tool?.input == "b.txt" })
    }

    /// Issue 4255: with a row before them found by id, two local prompts
    /// that say the same words still pair up in order after it. The first
    /// one was taken for the cache's second, so the earlier turn's call of
    /// the same per-turn id resolved the running card.
    func testRepeatedPromptsAfterARowFoundByIDPairInOrder() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "repeated-prompt-words-anchored"
        let sessionID = "repeated-prompt-anchored-" + UUID().uuidString
        let id = "functions.read_file:0"
        let opening = ChatMessage(id: "u0", role: .user, content: "Read the files", timestamp: "0")
        let firstLocal = ChatMessage(id: "local-1733700001.5", role: .user, content: "continue", timestamp: "1")
        let secondLocal = ChatMessage(id: "local-1733700009.5", role: .user, content: "continue", timestamp: "4")
        let running = ChatMessage(
            id: "tool-2", role: .tool, content: "", timestamp: "5",
            tool: ToolActivity(id: id, name: "read_file", input: "b.txt", output: nil, status: .running)
        )
        cache.save([opening, firstLocal, secondLocal, running], profile: profile, sessionIDs: [sessionID])

        let first = ChatMessage(id: "u1", role: .user, content: "continue", timestamp: "1")
        let completed = ChatMessage(
            id: "gateway-tool-1", role: .tool, content: "", timestamp: "2",
            tool: ToolActivity(id: id, name: "read_file", input: "a.txt", output: "read", status: .complete)
        )
        let second = ChatMessage(id: "u2", role: .user, content: "continue", timestamp: "4")
        let merged = cache.merge(
            [opening, first, completed, second],
            profile: profile,
            sessionIDs: [sessionID],
            includePendingTools: true
        )

        XCTAssertTrue(merged.contains { $0.tool?.status == .running && $0.tool?.input == "b.txt" })
    }

    /// Issue 4255: a steer that says the prompt's words starts no turn on
    /// the gateway, so it isn't counted among the prompts before it: the
    /// cached prompt is the gateway's first, and its completed call
    /// resolves the card.
    func testASteerWithThePromptsWordsIsNotCountedAsAnEarlierPrompt() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "repeated-prompt-words-steer"
        let sessionID = "repeated-prompt-steer-" + UUID().uuidString
        let id = "functions.read_file:0"
        let opening = ChatMessage(id: "local-1733700000.5", role: .user, content: "Read the files", timestamp: "0")
        var steer = ChatMessage(id: "local-1733700001.5", role: .user, content: "continue", timestamp: "1")
        steer.displayKind = ChatMessage.steerDisplayKind
        XCTAssertTrue(steer.isSteer)
        let localPrompt = ChatMessage(id: "local-1733700009.5", role: .user, content: "continue", timestamp: "4")
        let running = ChatMessage(
            id: "tool-2", role: .tool, content: "", timestamp: "5",
            tool: ToolActivity(id: id, name: "read_file", input: "b.txt", output: nil, status: .running)
        )
        cache.save([opening, steer, localPrompt, running], profile: profile, sessionIDs: [sessionID])

        let gatewayOpening = ChatMessage(id: "u0", role: .user, content: "Read the files", timestamp: "0")
        let prompt = ChatMessage(id: "u1", role: .user, content: "continue", timestamp: "4")
        let completed = ChatMessage(
            id: "gateway-tool-2", role: .tool, content: "", timestamp: "5",
            tool: ToolActivity(id: id, name: "read_file", input: "b.txt", output: "read", status: .complete)
        )
        let later = ChatMessage(id: "u2", role: .user, content: "continue", timestamp: "8")
        let merged = cache.merge(
            [gatewayOpening, prompt, completed, later],
            profile: profile,
            sessionIDs: [sessionID],
            includePendingTools: true
        )

        XCTAssertFalse(merged.contains { $0.tool?.status == .running })
    }

    /// A prompt kept while it was still queued counts: the gateway shows it
    /// as a turn's start once it ran, so the cache's later prompt with its
    /// words is the gateway's second.
    func testAQueuedPromptWithThePromptsWordsCountsAsAnEarlierPrompt() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "repeated-prompt-words-queued"
        let sessionID = "repeated-prompt-queued-" + UUID().uuidString
        let id = "functions.read_file:0"
        var queued = ChatMessage(id: "local-1733700001.5", role: .user, content: "continue", timestamp: "1")
        queued.isQueuedPrompt = true
        XCTAssertFalse(queued.startsATurn)
        let localPrompt = ChatMessage(id: "local-1733700009.5", role: .user, content: "continue", timestamp: "4")
        let running = ChatMessage(
            id: "tool-2", role: .tool, content: "", timestamp: "5",
            tool: ToolActivity(id: id, name: "read_file", input: "b.txt", output: nil, status: .running)
        )
        cache.save([queued, localPrompt, running], profile: profile, sessionIDs: [sessionID])

        let first = ChatMessage(id: "u1", role: .user, content: "continue", timestamp: "1")
        let completed = ChatMessage(
            id: "gateway-tool-1", role: .tool, content: "", timestamp: "2",
            tool: ToolActivity(id: id, name: "read_file", input: "a.txt", output: "read", status: .complete)
        )
        let second = ChatMessage(id: "u2", role: .user, content: "continue", timestamp: "4")
        let merged = cache.merge(
            [first, completed, second],
            profile: profile,
            sessionIDs: [sessionID],
            includePendingTools: true
        )

        XCTAssertTrue(merged.contains { $0.tool?.status == .running && $0.tool?.input == "b.txt" })
    }

    func testMergeStillDropsARunningCardFromBeforeTheLastPromptThatHistoryCompleted() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "per-turn-tool-ids-stale"
        let sessionID = "per-turn-stale-" + UUID().uuidString
        let id = "functions.web_search:0"
        let first = ChatMessage(id: "u1", role: .user, content: "Search it", timestamp: "1")
        let staleRunning = ChatMessage(
            id: "cached-tool-1", role: .tool, content: "", timestamp: "2",
            tool: ToolActivity(id: id, name: "web_search", input: "first", output: nil, status: .running)
        )
        let second = ChatMessage(id: "u2", role: .user, content: "And again", timestamp: "4")
        cache.save([first, staleRunning, second], profile: profile, sessionIDs: [sessionID])

        let completed = ChatMessage(
            id: "gateway-tool-1", role: .tool, content: "", timestamp: "2",
            tool: ToolActivity(id: id, name: "web_search", input: "first", output: "found", status: .complete)
        )
        let merged = cache.merge(
            [first, completed, second],
            profile: profile,
            sessionIDs: [sessionID],
            includePendingTools: true
        )

        XCTAssertFalse(merged.contains { $0.tool?.status == .running })
    }

    /// The gateway moved on past the cache's last turn: that turn's
    /// completion, now before the gateway's latest prompt, still resolves
    /// the cache's running card from that turn.
    func testMergeDropsTheCachedTurnsRunningCardOnceTheGatewayMovedOn() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "per-turn-tool-ids-moved-on"
        let sessionID = "per-turn-moved-on-" + UUID().uuidString
        let first = ChatMessage(id: "u1", role: .user, content: "Read it", timestamp: "1")
        let running = ChatMessage(
            id: "cached-tool-1", role: .tool, content: "", timestamp: "2",
            tool: ToolActivity(id: nil, name: "read_file", input: "a.txt", output: nil, status: .running)
        )
        cache.save([first, running], profile: profile, sessionIDs: [sessionID])

        let completed = ChatMessage(
            id: "gateway-tool-1", role: .tool, content: "", timestamp: "2",
            tool: ToolActivity(id: "call_1", name: "read_file", input: "a.txt", output: "text", status: .complete)
        )
        let second = ChatMessage(id: "u2", role: .user, content: "Now the next one", timestamp: "3")
        let merged = cache.merge(
            [first, completed, second],
            profile: profile,
            sessionIDs: [sessionID],
            includePendingTools: true
        )

        XCTAssertFalse(merged.contains { $0.tool?.status == .running })
    }

    func testMergeKeepsPendingOnlyCacheWhenGatewayHasHistoricalSameNameCompletion() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "pending-tool-only"
        let sessionID = "pending-only-" + UUID().uuidString
        let pending = ChatMessage(
            id: "cached-pending-only",
            role: .tool,
            content: "",
            timestamp: "newer",
            tool: ToolActivity(id: nil, name: "terminal", input: "git status", output: nil, status: .running)
        )
        cache.recordPendingToolStart(pending, profile: profile, sessionIDs: [sessionID])

        let merged = cache.merge(
            [
                ChatMessage(
                    id: "gateway-historical",
                    role: .tool,
                    content: "",
                    timestamp: "",
                    tool: ToolActivity(id: nil, name: "terminal", input: "pwd", output: "/repo", status: .complete)
                ),
            ],
            profile: profile,
            sessionIDs: [sessionID],
            includePendingTools: true
        )

        XCTAssertEqual(merged.map(\.id), ["gateway-historical", pending.id])
        XCTAssertEqual(merged.last?.tool?.status, .running)
    }

    func testMergeDoesNotResurrectPendingToolWhenCompletionSharesMessageIdentity() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "resolved-pending-tool"
        let sessionID = "resolved-pending-" + UUID().uuidString
        let historical = ChatMessage(
            id: "cached-historical",
            role: .tool,
            content: "",
            timestamp: "older",
            tool: ToolActivity(id: nil, name: "terminal", input: "pwd", output: "/repo", status: .complete)
        )
        let pending = ChatMessage(
            id: "cached-pending",
            role: .tool,
            content: "",
            timestamp: "newer",
            tool: ToolActivity(id: nil, name: "terminal", input: "git status", output: nil, status: .running)
        )
        cache.save([historical], profile: profile, sessionIDs: [sessionID])
        cache.recordPendingToolStart(pending, profile: profile, sessionIDs: [sessionID])

        let gatewayMessages = [
            ChatMessage(
                id: "gateway-before-cache-window",
                role: .tool,
                content: "",
                timestamp: "",
                tool: ToolActivity(id: nil, name: "terminal", input: "echo earlier", output: "earlier", status: .complete)
            ),
            ChatMessage(
                id: "gateway-historical",
                role: .tool,
                content: "",
                timestamp: "",
                tool: ToolActivity(id: nil, name: "terminal", input: "pwd", output: "/repo", status: .complete)
            ),
            ChatMessage(
                id: pending.id,
                role: .tool,
                content: "",
                timestamp: "",
                tool: ToolActivity(id: nil, name: "terminal", input: "git status", output: "clean", status: .complete)
            ),
        ]
        let merged = cache.merge(
            gatewayMessages,
            profile: profile,
            sessionIDs: [sessionID],
            includePendingTools: true
        )

        XCTAssertEqual(merged.count, gatewayMessages.count)
        XCTAssertEqual(merged.last?.id, pending.id)
        XCTAssertEqual(merged.last?.tool?.status, .complete)
        XCTAssertFalse(merged.contains { $0.tool?.status == .running })
    }

    func testMergeKeepsPendingToolWhenCompletionHasDifferentKnownIdentity() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "ambiguous-completed-tool"
        let sessionID = "ambiguous-completed-" + UUID().uuidString
        let pending = ChatMessage(
            id: "cached-pending",
            role: .tool,
            content: "",
            timestamp: "newer",
            tool: ToolActivity(id: "cached-tool", name: "terminal", input: "git status", output: nil, status: .running)
        )
        cache.recordPendingToolStart(pending, profile: profile, sessionIDs: [sessionID])

        let gatewayCompletion = ChatMessage(
            id: "gateway-completion",
            role: .tool,
            content: "",
            timestamp: "",
            tool: ToolActivity(id: "gateway-tool", name: "terminal", input: "git status", output: "clean", status: .complete)
        )
        let merged = cache.merge(
            [gatewayCompletion],
            profile: profile,
            sessionIDs: [sessionID],
            includePendingTools: true
        )

        XCTAssertEqual(merged.map(\.id), [gatewayCompletion.id, pending.id])
        XCTAssertEqual(merged.last?.tool?.status, .running)
    }

    func testMergeKeepsDistinctRunningToolWhenKnownToolIDsConflict() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "ambiguous-running-tool"
        let sessionID = "ambiguous-running-" + UUID().uuidString
        let pending = ChatMessage(
            id: "cached-pending",
            role: .tool,
            content: "",
            timestamp: "newer",
            tool: ToolActivity(id: "cached-tool", name: "terminal", input: "git status", output: nil, status: .running)
        )
        cache.recordPendingToolStart(pending, profile: profile, sessionIDs: [sessionID])

        let gatewayRunning = ChatMessage(
            id: "gateway-running",
            role: .tool,
            content: "",
            timestamp: "",
            tool: ToolActivity(id: "gateway-tool", name: "terminal", input: "git status", output: nil, status: .running)
        )
        let merged = cache.merge(
            [gatewayRunning],
            profile: profile,
            sessionIDs: [sessionID],
            includePendingTools: true
        )

        XCTAssertEqual(merged.map(\.id), [gatewayRunning.id, pending.id])
        XCTAssertEqual(merged.filter { $0.tool?.status == .running }.count, 2)
    }

    func testResolvePendingToolByIDKeepsOtherSameNameCallsAndIgnoresUnknownID() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "pending-tool-id-resolution"
        let sessionID = "pending-tool-id-" + UUID().uuidString
        let first = ChatMessage(
            id: "cached-a",
            role: .tool,
            content: "",
            timestamp: "a",
            tool: ToolActivity(id: "call-a", name: "terminal", input: "git status", output: nil, status: .running)
        )
        let second = ChatMessage(
            id: "cached-b",
            role: .tool,
            content: "",
            timestamp: "b",
            tool: ToolActivity(id: "call-b", name: "terminal", input: "git status", output: nil, status: .running)
        )
        cache.recordPendingToolStart(first, profile: profile, sessionIDs: [sessionID])
        cache.recordPendingToolStart(second, profile: profile, sessionIDs: [sessionID])

        cache.resolvePendingTool(
            named: "terminal",
            toolID: "unknown-call",
            profile: profile,
            sessionIDs: [sessionID]
        )
        XCTAssertEqual(
            cache.merge([], profile: profile, sessionIDs: [sessionID], includePendingTools: true)
                .compactMap(\.tool).compactMap(\.id),
            ["call-a", "call-b"],
            "An unmatched stable completion must not fall back to the newest same-name cache record"
        )

        cache.resolvePendingTool(
            named: "terminal",
            toolID: "call-a",
            profile: profile,
            sessionIDs: [sessionID]
        )
        XCTAssertEqual(
            cache.merge([], profile: profile, sessionIDs: [sessionID], includePendingTools: true)
                .compactMap(\.tool).compactMap(\.id),
            ["call-b"],
            "An out-of-order completion removes only its exact pending tool"
        )
    }

    func testMergeRestoresLaterPendingToolOnceAcrossAliasesAfterDifferentHistoricalInput() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "pending-tool-aliases"
        let requestedID = "pending-tool-requested-" + UUID().uuidString
        let resolvedID = "pending-tool-resolved-" + UUID().uuidString
        let historical = ChatMessage(
            id: "cached-historical",
            role: .tool,
            content: "",
            timestamp: "older",
            tool: ToolActivity(id: nil, name: "terminal", input: "pwd", output: "/repo", status: .complete)
        )
        let pending = ChatMessage(
            id: "cached-pending",
            role: .tool,
            content: "",
            timestamp: "newer",
            tool: ToolActivity(id: nil, name: "terminal", input: "git status", output: nil, status: .running)
        )
        cache.save([historical], profile: profile, sessionIDs: [requestedID, resolvedID])
        cache.recordPendingToolStart(pending, profile: profile, sessionIDs: [requestedID, resolvedID])

        let merged = cache.merge(
            [
                ChatMessage(
                    id: "gateway-historical",
                    role: .tool,
                    content: "",
                    timestamp: "",
                    tool: ToolActivity(id: nil, name: " TERMINAL ", input: "pwd", output: "/repo", status: .complete)
                ),
            ],
            profile: profile,
            sessionIDs: [resolvedID, requestedID],
            includePendingTools: true
        )

        XCTAssertEqual(merged.filter { $0.tool?.status == .running }.map(\.id), [pending.id])
        XCTAssertEqual(merged.count, 2)
    }

    func testToolResolutionMatchesSameStableIDWithDifferentNames() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "stable-id-rename"
        let sessionID = "sess-" + UUID().uuidString

        let running = ChatMessage(
            id: "msg-start",
            role: .tool,
            content: "",
            timestamp: "start-ts",
            tool: ToolActivity(id: "call-123", name: "bash", input: "echo hi", output: nil, status: .running)
        )
        cache.recordPendingToolStart(running, profile: profile, sessionIDs: [sessionID])

        // Gateway completion reports a different tool name (e.g. terminal vs bash), but same stable call ID
        let completed = ChatMessage(
            id: "msg-complete",
            role: .tool,
            content: "",
            timestamp: "complete-ts",
            tool: ToolActivity(id: "call-123", name: "terminal", input: "echo hi", output: "hi\n", status: .complete)
        )

        let merged = cache.merge([completed], profile: profile, sessionIDs: [sessionID], includePendingTools: true)
        XCTAssertEqual(merged.count, 1, "Completed ID-bearing tool must resolve the running card despite renamed tool")
        XCTAssertEqual(merged.first?.tool?.status, .complete)
        XCTAssertEqual(merged.first?.tool?.id, "call-123")
    }

    func testToolResolutionKeepsDifferentStableIDsDistinctEvenWithSameName() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "distinct-stable-ids"
        let sessionID = "sess-" + UUID().uuidString

        let running = ChatMessage(
            id: "msg-start-1",
            role: .tool,
            content: "",
            timestamp: "start-ts-1",
            tool: ToolActivity(id: "call-alpha", name: "search", input: "query1", output: nil, status: .running)
        )
        cache.recordPendingToolStart(running, profile: profile, sessionIDs: [sessionID])

        // Completion has a DIFFERENT stable ID with the same tool name
        let completed = ChatMessage(
            id: "msg-complete-2",
            role: .tool,
            content: "",
            timestamp: "complete-ts-2",
            tool: ToolActivity(id: "call-beta", name: "search", input: "query2", output: "result2", status: .complete)
        )

        let merged = cache.merge([completed], profile: profile, sessionIDs: [sessionID], includePendingTools: true)
        XCTAssertEqual(merged.count, 2, "Different stable tool IDs must remain distinct even with identical names")
        let runningCards = merged.filter { $0.tool?.status == .running }
        XCTAssertEqual(runningCards.map { $0.tool?.id }, ["call-alpha"])
    }

    func testRelaunchUniqueIdlessStartResolvesAgainstIdentifiedCompletion() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "unique-idless"
        let sessionID = "sess-" + UUID().uuidString

        let running = ChatMessage(
            id: "msg-idless-start",
            role: .tool,
            content: "",
            timestamp: "start-ts",
            tool: ToolActivity(id: nil, name: "read_file", input: "path.txt", output: nil, status: .running)
        )
        cache.recordPendingToolStart(running, profile: profile, sessionIDs: [sessionID])

        let completed = ChatMessage(
            id: "msg-completed",
            role: .tool,
            content: "",
            timestamp: "complete-ts",
            tool: ToolActivity(id: "call-complete-1", name: "read_file", input: "path.txt", output: "file contents", status: .complete)
        )

        let merged = cache.merge([completed], profile: profile, sessionIDs: [sessionID], includePendingTools: true)
        XCTAssertEqual(merged.count, 1, "Unique ID-less running start must resolve against identified completion")
        XCTAssertEqual(merged.first?.tool?.status, .complete)
        XCTAssertEqual(merged.first?.tool?.id, "call-complete-1")
    }

    func testRelaunchAmbiguousIdlessStartsRemainConservative() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "ambiguous-idless"
        let sessionID = "sess-" + UUID().uuidString

        let running1 = ChatMessage(
            id: "msg-idless-1",
            role: .tool,
            content: "",
            timestamp: "start-ts-1",
            tool: ToolActivity(id: nil, name: "search", input: "q1", output: nil, status: .running)
        )
        let running2 = ChatMessage(
            id: "msg-idless-2",
            role: .tool,
            content: "",
            timestamp: "start-ts-2",
            tool: ToolActivity(id: nil, name: "search", input: "q2", output: nil, status: .running)
        )
        cache.recordPendingToolStart(running1, profile: profile, sessionIDs: [sessionID])
        cache.recordPendingToolStart(running2, profile: profile, sessionIDs: [sessionID])

        let completed = ChatMessage(
            id: "msg-completed",
            role: .tool,
            content: "",
            timestamp: "complete-ts",
            tool: ToolActivity(id: "call-search-done", name: "search", input: "q1", output: "done", status: .complete)
        )

        let merged = cache.merge([completed], profile: profile, sessionIDs: [sessionID], includePendingTools: true)
        // With 2 ambiguous ID-less running starts for "search", cache must refuse to guess which resolved
        XCTAssertTrue(merged.contains { $0.id == "msg-idless-1" && $0.tool?.status == .running })
        XCTAssertTrue(merged.contains { $0.id == "msg-idless-2" && $0.tool?.status == .running })
        XCTAssertEqual(merged.count, 3, "Ambiguous ID-less running starts must be conservatively preserved")
    }

    func testRelaunchStableIdExactMatchResolvesDespiteAmbiguity() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "stable-id-exact"
        let sessionID = "sess-" + UUID().uuidString

        let running = ChatMessage(
            id: "msg-running-exact",
            role: .tool,
            content: "",
            timestamp: "start-ts",
            tool: ToolActivity(id: "call-exact-42", name: "bash", input: "echo hi", output: nil, status: .running)
        )
        cache.recordPendingToolStart(running, profile: profile, sessionIDs: [sessionID])

        let completed = ChatMessage(
            id: "msg-completed-exact",
            role: .tool,
            content: "",
            timestamp: "complete-ts",
            tool: ToolActivity(id: "call-exact-42", name: "bash", input: "echo hi", output: "hi\n", status: .complete)
        )

        let merged = cache.merge([completed], profile: profile, sessionIDs: [sessionID], includePendingTools: true)
        XCTAssertEqual(merged.count, 1, "Stable-ID exact match resolves the running tool card")
        XCTAssertEqual(merged.first?.tool?.status, .complete)
        XCTAssertEqual(merged.first?.tool?.id, "call-exact-42")
    }

    func testRelaunchStableIdConflictRemainsConservative() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let profile = "stable-id-conflict"
        let sessionID = "sess-" + UUID().uuidString

        let running = ChatMessage(
            id: "msg-running-x",
            role: .tool,
            content: "",
            timestamp: "start-ts",
            tool: ToolActivity(id: "call-X", name: "bash", input: "ls", output: nil, status: .running)
        )
        cache.recordPendingToolStart(running, profile: profile, sessionIDs: [sessionID])

        let completed = ChatMessage(
            id: "msg-completed-y",
            role: .tool,
            content: "",
            timestamp: "complete-ts",
            tool: ToolActivity(id: "call-Y", name: "bash", input: "ls", output: "file.txt", status: .complete)
        )

        let merged = cache.merge([completed], profile: profile, sessionIDs: [sessionID], includePendingTools: true)
        XCTAssertEqual(merged.count, 2, "Conflicting stable IDs must not collapse by tool name")
        XCTAssertTrue(merged.contains { $0.tool?.id == "call-X" && $0.tool?.status == .running })
        XCTAssertTrue(merged.contains { $0.tool?.id == "call-Y" && $0.tool?.status == .complete })
    }

    /// Duplicate STRINGS inside sessionIDs behave like any other
    /// multi-alias lookup rather than a doubled pool.
    func testDuplicateStringsInsideSessionIDsDoNotDuplicateCandidates() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let sessionId = "dup-string-" + UUID().uuidString
        let profile = "test"

        let savedMessages = [
            ChatMessage(id: "twin-a", role: .assistant, content: "Twin status A", timestamp: "twin-ts-a"),
            ChatMessage(id: "twin-b", role: .assistant, content: "Twin status B", timestamp: "twin-ts-b"),
        ]
        cache.save(savedMessages, profile: profile, sessionIDs: [sessionId])

        let gatewayMessages = [
            ChatMessage(id: "gw-twin-a", role: .assistant, content: "Twin status A", timestamp: ""),
            ChatMessage(id: "gw-twin-b", role: .assistant, content: "Twin status B", timestamp: ""),
        ]
        let merged = cache.merge(gatewayMessages, profile: profile, sessionIDs: [sessionId, sessionId])

        XCTAssertEqual(merged[0].timestamp, "twin-ts-a")
        XCTAssertEqual(merged[1].timestamp, "twin-ts-b")
        cache.clear(profile: profile)
    }

    /// Single-alias lookup keeps working exactly as before.
    func testSingleAliasMergeUnchangedByDeduplication() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let sessionId = "single-" + UUID().uuidString
        let profile = "test"

        cache.save(
            [ChatMessage(id: "keep-1", role: .assistant, content: "Saved once", timestamp: "kept-ts")],
            profile: profile,
            sessionIDs: [sessionId]
        )
        let merged = cache.merge(
            [ChatMessage(id: "keep-1", role: .assistant, content: "Saved once", timestamp: "")],
            profile: profile,
            sessionIDs: [sessionId]
        )
        XCTAssertEqual(merged[0].timestamp, "kept-ts")
        cache.clear(profile: profile)
    }

    /// Two supplied IDs that hold genuinely DIFFERENT snapshots must both
    /// stay available to the matcher: dedup keys on whole-record logical
    /// identity, never on surface similarity of individual rows.
    func testDifferentSnapshotsRemainAvailableToMatcher() throws {
        let (cache, _, _, _) = try makeIsolatedCache()
        let primaryId = "distinct-primary-" + UUID().uuidString
        let resolvedId = "distinct-resolved-" + UUID().uuidString
        let profile = "test"

        cache.save(
            [ChatMessage(id: "a-row", role: .assistant, content: "snapshot alpha", timestamp: "alpha-ts")],
            profile: profile,
            sessionIDs: [primaryId]
        )
        cache.save(
            [
                ChatMessage(id: "b-row", role: .assistant, content: "snapshot beta", timestamp: "beta-ts"),
                ChatMessage(id: "c-row", role: .user, content: "snapshot gamma", timestamp: "gamma-ts"),
            ],
            profile: profile,
            sessionIDs: [resolvedId]
        )

        let gatewayMessages = [
            ChatMessage(id: "a-row", role: .assistant, content: "snapshot alpha", timestamp: ""),
            ChatMessage(id: "b-row", role: .assistant, content: "snapshot beta", timestamp: ""),
            ChatMessage(id: "c-row", role: .user, content: "snapshot gamma", timestamp: ""),
        ]
        let merged = cache.merge(gatewayMessages, profile: profile, sessionIDs: [primaryId, resolvedId])

        XCTAssertEqual(merged[0].timestamp, "alpha-ts")
        XCTAssertEqual(merged[1].timestamp, "beta-ts")
        XCTAssertEqual(merged[2].timestamp, "gamma-ts")
        cache.clear(profile: profile)
    }

    /// Pins the documented tie contract for DIVERGENT snapshots: equal-
    /// scoring rows resolve to the earliest pool position, which is this
    /// call's argument order (production passes [resolved, requested] so
    /// the live write leads). Here the newer-written alias is listed
    /// second; precedence still follows argument order by design.
    func testDivergentSnapshotTieResolvesByAliasArgumentOrder() throws {
        let (cache, _, tickClock, _) = try makeIsolatedCache()
        let requestedId = "tie-requested-" + UUID().uuidString
        let resolvedId = "tie-resolved-" + UUID().uuidString
        let profile = "test"

        // Older write lands under the SECOND-listed alias...
        cache.save(
            [ChatMessage(id: "", role: .assistant, content: "Drifted row", timestamp: "older-ts")],
            profile: profile,
            sessionIDs: [requestedId]
        )
        tickClock()
        // ...and the newer write under the FIRST-listed alias. Rows share
        // role+signature shape via identical content; identities diverge
        // only through their stamps being absent from the identity key.
        // Different toolName-free assistant rows with the same text and
        // id have the SAME identity, so instead give genuinely different
        // ids: both records stay in the pool and the tie must follow
        // argument order.
        cache.save(
            [ChatMessage(id: "drift-b", role: .assistant, content: "Drifted row", timestamp: "newer-ts")],
            profile: profile,
            sessionIDs: [resolvedId]
        )

        let gatewayMessages = [
            ChatMessage(id: "gw-drift-a", role: .assistant, content: "Drifted row", timestamp: ""),
            ChatMessage(id: "gw-drift-b", role: .assistant, content: "Drifted row", timestamp: ""),
        ]
        let merged = cache.merge(gatewayMessages, profile: profile, sessionIDs: [resolvedId, requestedId])

        XCTAssertEqual(
            Set(merged.compactMap(\.timestamp)),
            Set(["older-ts", "newer-ts"]),
            "both divergent snapshots stay available to the matcher"
        )
        XCTAssertNotEqual(
            merged[0].timestamp, merged[1].timestamp,
            "distinct gateway rows must consume distinct candidates"
        )
        cache.clear(profile: profile)
    }

    // MARK: - Merge: pending clarification restoration

    func testMergeRestoresPendingClarificationWhenRequested() {
        let cache = SessionPresentationCache.shared
        let sessionId = "test-merge-clarify-\(UUID().uuidString)"
        let profile = "test"

        let clarify = ClarifyActivity(
            requestId: "req-123",
            question: "Which color?",
            choices: [
                ClarifyChoice(label: "Red", value: "red"),
                ClarifyChoice(label: "Blue", value: "blue"),
            ],
            status: .pending
        )
        let savedMessages = [
            ChatMessage(
                id: "clarify-req-123",
                role: .clarify,
                content: "Which color?",
                timestamp: "2024-01-01T10:00:00Z",
                clarify: clarify
            ),
        ]
        cache.save(savedMessages, profile: profile, sessionIDs: [sessionId])
        defer { cache.clear(profile: profile) }

        // Gateway resume omits the clarify card (compact history)
        let gatewayMessages: [ChatMessage] = []
        let merged = cache.merge(
            gatewayMessages,
            profile: profile,
            sessionIDs: [sessionId],
            includePendingClarifications: true
        )

        let restoredClarify = merged.first { $0.role == .clarify }
        XCTAssertNotNil(restoredClarify, "Pending clarification should be restored from cache")
        XCTAssertEqual(restoredClarify?.clarify?.requestId, "req-123")
        XCTAssertEqual(restoredClarify?.clarify?.status, .pending)
        XCTAssertEqual(restoredClarify?.clarify?.questions.first?.choices.count, 2)
    }

    func testMergeDoesNotRestoreClarificationWhenNotRequested() {
        let cache = SessionPresentationCache.shared
        let sessionId = "test-merge-clarify-off-\(UUID().uuidString)"
        let profile = "test"

        let clarify = ClarifyActivity(
            requestId: "req-456",
            question: "Pick one",
            choices: [ClarifyChoice(label: "A", value: "a")],
            status: .pending
        )
        let savedMessages = [
            ChatMessage(
                id: "clarify-req-456",
                role: .clarify,
                content: "Pick one",
                timestamp: "2024-01-01",
                clarify: clarify
            ),
        ]
        cache.save(savedMessages, profile: profile, sessionIDs: [sessionId])
        defer { cache.clear(profile: profile) }

        let gatewayMessages: [ChatMessage] = []
        let merged = cache.merge(
            gatewayMessages,
            profile: profile,
            sessionIDs: [sessionId],
            includePendingClarifications: false
        )

        XCTAssertFalse(merged.contains { $0.role == .clarify },
                       "Clarification should not be restored when includePendingClarifications is false")
    }

    func testMergeDoesNotRestoreAnsweredClarification() {
        let cache = SessionPresentationCache.shared
        let sessionId = "test-merge-clarify-answered-\(UUID().uuidString)"
        let profile = "test"

        let clarify = ClarifyActivity(
            requestId: "req-789",
            question: "Done?",
            choices: [ClarifyChoice(label: "Yes", value: "yes")],
            status: .answered,
            answer: "yes"
        )
        let savedMessages = [
            ChatMessage(
                id: "clarify-req-789",
                role: .clarify,
                content: "Done?",
                timestamp: "2024-01-01",
                clarify: clarify
            ),
        ]
        cache.save(savedMessages, profile: profile, sessionIDs: [sessionId])
        defer { cache.clear(profile: profile) }

        let gatewayMessages: [ChatMessage] = []
        let merged = cache.merge(
            gatewayMessages,
            profile: profile,
            sessionIDs: [sessionId],
            includePendingClarifications: true
        )

        XCTAssertFalse(merged.contains { $0.role == .clarify },
                       "Answered clarification should not be restored as pending")
    }

    func testMergeRestoresClarificationWhenRunningIsNil() {
        let cache = SessionPresentationCache.shared
        let sessionId = "test-merge-clarify-nil-\(UUID().uuidString)"
        let profile = "test"

        let clarify = ClarifyActivity(
            requestId: "req-nil",
            question: "Pick?",
            choices: [ClarifyChoice(label: "X", value: "x")],
            status: .pending
        )
        let savedMessages = [
            ChatMessage(
                id: "clarify-req-nil",
                role: .clarify,
                content: "Pick?",
                timestamp: "2024-01-01",
                clarify: clarify
            ),
        ]
        cache.save(savedMessages, profile: profile, sessionIDs: [sessionId])
        defer { cache.clear(profile: profile) }

        let gatewayMessages: [ChatMessage] = []
        let merged = cache.merge(
            gatewayMessages,
            profile: profile,
            sessionIDs: [sessionId],
            includePendingClarifications: true
        )

        XCTAssertTrue(merged.contains { $0.role == .clarify },
                      "Clarification should be restored when running state is omitted (nil)")
    }

    // MARK: - Merge: pending approval restoration

    func testApplyChatResumeRestoresAuthoritativePendingApprovalWithoutCache() throws {
        let suiteName = "conduit.tests.pending-approval-snapshot-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let cache = SessionPresentationCache(defaults: defaults)
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: { cache.clear() },
            sessionPresentationCache: cache
        )
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertTrue(appState.applyChatResume(SessionResumeResult(
            sessionId: "runtime-approval",
            messages: [],
            snapshot: SessionRuntimeSnapshot(object: [
                "running": .bool(true),
                "pending_approval": .object([
                    "request_id": .string("approval-42"),
                    "command": .string("deploy"),
                    "description": .string("Deploy now?"),
                    "choices": .array([.string("once"), .string("deny")])
                ])
            ])
        )))

        let card = try XCTUnwrap(appState.messages.first?.approval)
        XCTAssertEqual(card.requestId, "approval-42")
        XCTAssertEqual(card.sessionId, "runtime-approval")
        XCTAssertEqual(card.status, .pending)
    }

    func testAuthoritativeApprovalResetsSameCachedSubmittingRequestAndDropsLegacyAmbiguity() throws {
        let suiteName = "conduit.tests.pending-approval-authority-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let cache = SessionPresentationCache(defaults: defaults)
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: { cache.clear() },
            sessionPresentationCache: cache
        )
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let sessionId = "approval-authority"
        let cards = [
            ApprovalActivity(sessionId: sessionId, requestId: "req-current", command: "old", description: "Old text", choices: nil, allowPermanent: false, smartDenied: false, status: .submitting),
            ApprovalActivity(sessionId: sessionId, command: "legacy", description: "Legacy card", choices: nil, allowPermanent: false, smartDenied: false, status: .pending)
        ].enumerated().map { index, approval in
            ChatMessage(id: "approval-\(index)", role: .approval, content: approval.description, timestamp: "1", approval: approval)
        }
        cache.save(cards, profile: appState.activeProfile, sessionIDs: [sessionId])

        XCTAssertTrue(appState.applyChatResume(SessionResumeResult(
            sessionId: sessionId,
            messages: [],
            snapshot: SessionRuntimeSnapshot(object: [
                "pending_approval": .object([
                    "request_id": .string("req-current"),
                    "command": .string("new"),
                    "description": .string("Current text")
                ])
            ])
        )))

        let approvals = appState.messages.compactMap(\.approval)
        XCTAssertEqual(approvals.count, 1)
        XCTAssertEqual(approvals[0].requestId, "req-current")
        XCTAssertEqual(approvals[0].description, "Current text")
        XCTAssertEqual(approvals[0].status, .pending)
    }

    func testCacheKeepsTwoRequestIdentifiedApprovalsForOneSessionDistinct() throws {
        let suiteName = "conduit.tests.approval-request-identity-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let cache = SessionPresentationCache(defaults: defaults)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let sessionId = "same-session"
        for requestId in ["req-a", "req-b"] {
            let approval = ApprovalActivity(
                sessionId: sessionId,
                requestId: requestId,
                command: requestId,
                description: requestId,
                choices: nil,
                allowPermanent: false,
                smartDenied: false,
                status: .pending
            )
            cache.recordPendingDecision(
                ChatMessage(id: requestId, role: .approval, content: requestId, timestamp: "1", approval: approval),
                profile: "default",
                sessionIDs: [sessionId]
            )
        }

        let restored = cache.merge(
            [], profile: "default", sessionIDs: [sessionId], includePendingApprovals: true
        ).compactMap(\.approval)
        XCTAssertEqual(Set(restored.compactMap(\.requestId)), Set(["req-a", "req-b"]))
    }

    func testMergeRestoresPendingApprovalWhenRequested() {
        let cache = SessionPresentationCache.shared
        let sessionId = "test-merge-approval-\(UUID().uuidString)"
        let profile = "test"

        let approval = ApprovalActivity(
            sessionId: sessionId,
            command: "rm -rf /tmp",
            description: "Delete temp files",
            choices: ["once", "session", "always", "deny"],
            allowPermanent: true,
            smartDenied: false,
            status: .pending
        )
        let savedMessages = [
            ChatMessage(
                id: "approval-\(sessionId)",
                role: .approval,
                content: "Delete temp files",
                timestamp: "2024-01-01T10:00:00Z",
                approval: approval
            ),
        ]
        cache.save(savedMessages, profile: profile, sessionIDs: [sessionId])
        defer { cache.clear(profile: profile) }

        // Gateway resume omits the approval card
        let gatewayMessages: [ChatMessage] = []
        let merged = cache.merge(
            gatewayMessages,
            profile: profile,
            sessionIDs: [sessionId],
            includePendingApprovals: true
        )

        let restoredApproval = merged.first { $0.role == .approval }
        XCTAssertNotNil(restoredApproval, "Pending approval should be restored from cache")
        XCTAssertEqual(restoredApproval?.approval?.sessionId, sessionId)
        XCTAssertEqual(restoredApproval?.approval?.status, .pending)
    }

    func testRecordPendingDecisionRestoresApprovalWithoutDisturbingTranscript() {
        let suiteName = "conduit.tests.record-decision-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        let cache = SessionPresentationCache(defaults: defaults)
        let sessionId = "test-record-\(UUID().uuidString)"
        let profile = "test"
        defer {
            cache.clear(profile: profile)
            defaults.removePersistentDomain(forName: suiteName)
        }

        // Seed the cached transcript the way a normal save would.
        let transcript = [
            ChatMessage(id: "u1", role: .user, content: "please clean tmp", timestamp: "t1"),
            ChatMessage(id: "a1", role: .assistant, content: "on it", timestamp: "t2"),
        ]
        cache.save(transcript, profile: profile, sessionIDs: [sessionId])

        // A push delivers a pending approval card that arrived while backgrounded.
        let approval = ApprovalActivity(
            sessionId: sessionId,
            command: "",
            description: "Delete temp files",
            choices: ["once", "deny"],
            allowPermanent: false,
            smartDenied: false,
            status: .pending,
            choice: nil,
            error: nil
        )
        let card = ChatMessage(
            id: "approval-\(sessionId)",
            role: .approval,
            content: "Delete temp files",
            timestamp: "t3",
            approval: approval
        )
        cache.recordPendingDecision(card, profile: profile, sessionIDs: [sessionId])

        // Gateway resume replays the transcript but omits the one-shot approval event.
        let merged = cache.merge(
            transcript,
            profile: profile,
            sessionIDs: [sessionId],
            includePendingApprovals: true
        )

        let restored = merged.first { $0.role == .approval }
        XCTAssertEqual(restored?.approval?.sessionId, sessionId)
        XCTAssertEqual(restored?.approval?.status, .pending)
        // The transcript rows survive the upsert (non-destructive).
        XCTAssertTrue(merged.contains { $0.id == "u1" })
        XCTAssertTrue(merged.contains { $0.id == "a1" })
    }

    func testRecordPendingDecisionReplacesExistingCardForSameDecision() {
        let suiteName = "conduit.tests.record-decision-dedupe-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        let cache = SessionPresentationCache(defaults: defaults)
        let sessionId = "test-record-dedupe-\(UUID().uuidString)"
        let profile = "test"
        defer {
            cache.clear(profile: profile)
            defaults.removePersistentDomain(forName: suiteName)
        }

        func card(description: String) -> ChatMessage {
            ChatMessage(
                id: "approval-\(sessionId)",
                role: .approval,
                content: description,
                timestamp: "t",
                approval: ApprovalActivity(
                    sessionId: sessionId,
                    command: "",
                    description: description,
                    choices: ["once", "deny"],
                    allowPermanent: false,
                    smartDenied: false,
                    status: .pending,
                    choice: nil,
                    error: nil
                )
            )
        }
        cache.recordPendingDecision(card(description: "old"), profile: profile, sessionIDs: [sessionId])
        cache.recordPendingDecision(card(description: "new"), profile: profile, sessionIDs: [sessionId])

        let merged = cache.merge([], profile: profile, sessionIDs: [sessionId], includePendingApprovals: true)
        let approvals = merged.filter { $0.role == .approval }
        XCTAssertEqual(approvals.count, 1, "Recording the same decision twice must not duplicate the card")
        XCTAssertEqual(approvals.first?.approval?.description, "new")
    }

    func testRecordPendingDecisionAppliesAcrossRuntimeAndStoredSessionIDs() {
        let suiteName = "conduit.tests.record-decision-ids-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        let cache = SessionPresentationCache(defaults: defaults)
        let profile = "test"
        let runtimeID = "runtime-\(UUID().uuidString)"
        let storedID = "stored-\(UUID().uuidString)"
        defer {
            cache.clear(profile: profile)
            defaults.removePersistentDomain(forName: suiteName)
        }

        let card = ChatMessage(
            id: "approval-\(runtimeID)",
            role: .approval,
            content: "Delete temp files",
            timestamp: "t",
            approval: ApprovalActivity(
                sessionId: runtimeID,
                command: "",
                description: "Delete temp files",
                choices: ["once", "deny"],
                allowPermanent: false,
                smartDenied: false,
                status: .pending,
                choice: nil,
                error: nil
            )
        )
        // Written under both identities, as openNotificationTarget does.
        cache.recordPendingDecision(card, profile: profile, sessionIDs: [storedID, runtimeID])

        XCTAssertTrue(
            cache.merge([], profile: profile, sessionIDs: [storedID], includePendingApprovals: true)
                .contains { $0.role == .approval },
            "Card recorded under the stored id should restore on merge"
        )
        XCTAssertTrue(
            cache.merge([], profile: profile, sessionIDs: [runtimeID], includePendingApprovals: true)
                .contains { $0.role == .approval },
            "Card recorded under the runtime id should restore on merge"
        )
    }

    func testRecordPendingDecisionRestartsExpiryWindowForFreshObservation() {
        let suiteName = "conduit.tests.record-decision-expiry-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let cache = SessionPresentationCache(defaults: defaults, now: { now })
        let sessionId = "test-record-expiry-\(UUID().uuidString)"
        let profile = "test"
        defer {
            cache.clear(profile: profile)
            defaults.removePersistentDomain(forName: suiteName)
        }

        func card(description: String) -> ChatMessage {
            ChatMessage(
                id: "approval-\(sessionId)",
                role: .approval,
                content: description,
                timestamp: "t",
                approval: ApprovalActivity(
                    sessionId: sessionId,
                    command: "",
                    description: description,
                    choices: ["once", "deny"],
                    allowPermanent: false,
                    smartDenied: false,
                    status: .pending,
                    choice: nil,
                    error: nil
                )
            )
        }

        // A card recorded yesterday, beyond the 24h unconfirmed window...
        cache.recordPendingDecision(card(description: "stale"), profile: profile, sessionIDs: [sessionId])
        // ...then a fresh push-delivered observation for the same decision today.
        now = now.addingTimeInterval(25 * 60 * 60)
        cache.recordPendingDecision(card(description: "fresh"), profile: profile, sessionIDs: [sessionId])
        // An hour later the fresh card must still restore: recording it
        // restarted the bounded window instead of inheriting yesterday's stamp.
        now = now.addingTimeInterval(60 * 60)

        let merged = cache.merge([], profile: profile, sessionIDs: [sessionId], includePendingApprovals: true)
        let restored = merged.first { $0.role == .approval }
        XCTAssertEqual(
            restored?.approval?.description,
            "fresh",
            "A freshly recorded decision must not inherit an expired session marker"
        )
    }

    func testMergeDoesNotRestoreApprovalWhenNotRequested() {
        let cache = SessionPresentationCache.shared
        let sessionId = "test-merge-approval-off-\(UUID().uuidString)"
        let profile = "test"

        let approval = ApprovalActivity(
            sessionId: sessionId,
            command: "ls",
            description: "List files",
            choices: nil,
            allowPermanent: false,
            smartDenied: false,
            status: .pending
        )
        let savedMessages = [
            ChatMessage(
                id: "approval-\(sessionId)",
                role: .approval,
                content: "List files",
                timestamp: "2024-01-01",
                approval: approval
            ),
        ]
        cache.save(savedMessages, profile: profile, sessionIDs: [sessionId])
        defer { cache.clear(profile: profile) }

        let gatewayMessages: [ChatMessage] = []
        let merged = cache.merge(
            gatewayMessages,
            profile: profile,
            sessionIDs: [sessionId],
            includePendingApprovals: false
        )

        XCTAssertFalse(merged.contains { $0.role == .approval },
                       "Approval should not be restored when includePendingApprovals is false")
    }

    // MARK: - Save preserves restored pending cards

    func testSavePreservesRestoredClarificationCard() {
        let cache = SessionPresentationCache.shared
        let sessionId = "test-save-clarify-\(UUID().uuidString)"
        let profile = "test"

        let clarify = ClarifyActivity(
            requestId: "req-save",
            question: "Which?",
            choices: [ClarifyChoice(label: "A", value: "a")],
            status: .pending
        )
        let savedMessages = [
            ChatMessage(
                id: "clarify-req-save",
                role: .clarify,
                content: "Which?",
                timestamp: "2024-01-01T10:00:00Z",
                clarify: clarify
            ),
        ]
        cache.save(savedMessages, profile: profile, sessionIDs: [sessionId])
        defer { cache.clear(profile: profile) }

        // Merge restores the pending card
        let gatewayMessages: [ChatMessage] = []
        let merged = cache.merge(
            gatewayMessages,
            profile: profile,
            sessionIDs: [sessionId],
            includePendingClarifications: true
        )
        XCTAssertTrue(merged.contains { $0.role == .clarify },
                      "Card should be restored from cache")

        // Save the merged result (as applyResume does when running == true)
        cache.save(merged, profile: profile, sessionIDs: [sessionId])

        // Re-merge: the card should survive because save persisted it
        let remerged = cache.merge(
            gatewayMessages,
            profile: profile,
            sessionIDs: [sessionId],
            includePendingClarifications: true
        )
        XCTAssertTrue(remerged.contains { $0.role == .clarify },
                      "Restored clarification card must survive a save-then-merge cycle")
    }

    func testSavePreservesRestoredApprovalCard() {
        let cache = SessionPresentationCache.shared
        let sessionId = "test-save-approval-\(UUID().uuidString)"
        let profile = "test"

        let approval = ApprovalActivity(
            sessionId: sessionId,
            command: "ls",
            description: "List files",
            choices: ["once", "session", "always", "deny"],
            allowPermanent: true,
            smartDenied: false,
            status: .pending
        )
        let savedMessages = [
            ChatMessage(
                id: "approval-save",
                role: .approval,
                content: "List files",
                timestamp: "2024-01-01T10:00:00Z",
                approval: approval
            ),
        ]
        cache.save(savedMessages, profile: profile, sessionIDs: [sessionId])
        defer { cache.clear(profile: profile) }

        // Merge restores the pending card
        let gatewayMessages: [ChatMessage] = []
        let merged = cache.merge(
            gatewayMessages,
            profile: profile,
            sessionIDs: [sessionId],
            includePendingApprovals: true
        )
        XCTAssertTrue(merged.contains { $0.role == .approval },
                      "Card should be restored from cache")

        // Save the merged result (as applyResume does when running == true)
        cache.save(merged, profile: profile, sessionIDs: [sessionId])

        // Re-merge: the card should survive
        let remerged = cache.merge(
            gatewayMessages,
            profile: profile,
            sessionIDs: [sessionId],
            includePendingApprovals: true
        )
        XCTAssertTrue(remerged.contains { $0.role == .approval },
                      "Restored approval card must survive a save-then-merge cycle")
    }

    // MARK: - AppState resume integration

    func testApplyChatResumeRestoresPendingClarificationWhenRunningIsNil() {
        let suiteName = "conduit.tests.session-presentation-clarify-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        let cache = SessionPresentationCache(defaults: defaults)
        let sessionId = "test-apply-resume-clarify-\(UUID().uuidString)"
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: { cache.clear() },
            sessionPresentationCache: cache
        )
        let profile = appState.activeProfile
        let clarify = ClarifyActivity(
            requestId: "req-apply-resume",
            question: "Which color?",
            choices: [ClarifyChoice(label: "Red", value: "red")],
            status: .pending
        )
        cache.save([
            ChatMessage(
                id: "clarify-req-apply-resume",
                role: .clarify,
                content: clarify.displayQuestion,
                timestamp: "2024-01-01",
                clarify: clarify
            )
        ], profile: profile, sessionIDs: [sessionId])
        defer {
            cache.clear()
            defaults.removePersistentDomain(forName: suiteName)
        }

        appState.applyChatResume(SessionResumeResult(
            sessionId: sessionId,
            messages: [],
            snapshot: SessionRuntimeSnapshot(object: [:])
        ))

        XCTAssertEqual(appState.messages.first?.clarify?.requestId, clarify.requestId)
        XCTAssertEqual(appState.messages.first?.clarify?.status, .pending)
        XCTAssertEqual(appState.turnState, TurnState.running,
                       "A restored pending clarification must keep the composer answerable")
        XCTAssertTrue(
            cache.merge(
                [],
                profile: profile,
                sessionIDs: [sessionId],
                includePendingClarifications: true
            ).contains { $0.clarify?.requestId == clarify.requestId },
            "An unconfirmed clarification card should survive a cold launch during its grace period"
        )
        appState.applyChatResume(SessionResumeResult(
            sessionId: sessionId,
            messages: [],
            snapshot: SessionRuntimeSnapshot(object: [:])
        ))
        XCTAssertEqual(
            appState.messages.first?.clarify?.requestId,
            clarify.requestId,
            "The active AppState should retain the card for a subsequent foreground resume"
        )
    }

    /// Issue 3276: a kept question card the session authority no longer
    /// lists as open was answered or withdrawn: it isn't shown again at the
    /// end of the chat, and the cache lets it go, whether kept on the phone
    /// or by an earlier restore. One it lists, one with an answer on its way
    /// and a relay card stay.
    func testApplyChatResumeLetsGoOfAKeptQuestionTheAuthorityNoLongerLists() {
        let suiteName = "conduit.tests.session-presentation-closed-clarify-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        let cache = SessionPresentationCache(defaults: defaults)
        let sessionId = "test-apply-resume-closed-clarify-\(UUID().uuidString)"
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: { cache.clear() },
            sessionPresentationCache: cache
        )
        let profile = appState.activeProfile
        let card = { (id: String, status: ClarifyQuestion.Status) -> ChatMessage in
            // Each its own question: a relay card asking what a gateway card
            // asks is superseded by it, which isn't what this tests.
            let clarify = ClarifyActivity(
                requestId: id,
                question: "Which color for \(id)?",
                choices: [ClarifyChoice(label: "Red", value: "red")],
                status: status
            )
            return ChatMessage(id: "clarify-\(id)", role: .clarify, content: clarify.displayQuestion, timestamp: "2024-01-01", clarify: clarify)
        }
        let relayID = PendingDecisionPayload.relayRequestPrefix + "q1"
        cache.save([card("req-answered", .pending), card("req-open", .pending), card("req-sending", .submitting), card(relayID, .pending)],
                   profile: profile, sessionIDs: [sessionId])
        // Cards a resume restored earlier, still waiting on Hermes' word.
        appState.restoredPendingDecisionCardsAwaitingConfirmation = AppState.PendingDecisionRestorationGuard(
            profile: profile,
            sessionID: sessionId,
            pendingDecisionKeys: ["clarify:req-guard", "clarify:req-guard-sending"],
            restoredAt: Date(),
            messages: [card("req-guard", .pending), card("req-guard-sending", .submitting)]
        )
        // This process is still sending them.
        for id in ["req-sending", "req-guard-sending"] { appState.liveClarifySubmissions[appState.clarifySendKey(id)] = 1 }
        defer {
            cache.clear()
            defaults.removePersistentDomain(forName: suiteName)
        }

        appState.applyChatResume(SessionResumeResult(
            sessionId: sessionId,
            messages: [ChatMessage(id: "a1", role: .assistant, content: "Done.", timestamp: "2024-01-01")],
            snapshot: SessionRuntimeSnapshot(object: [
                "running": .bool(false),
                "prompts": .array([
                    .object(["kind": .string("clarify"), "prompt_id": .string("req-open"), "question": .string("Which color for req-open?"), "choices": .array([.string("Red")])])
                ])
            ])
        ))

        XCTAssertEqual(Set(appState.messages.compactMap(\.clarify?.requestId)), ["req-open", "req-sending", "req-guard-sending", relayID],
                       "an answer on its way keeps its card, as only its completion settles it; a relay card isn't the authority's to list")
        let kept = cache.storedPendingDecisionKeys(profile: profile, sessionIDs: [sessionId])
        XCTAssertTrue(kept.isSuperset(of: ["clarify:req-open", "clarify:req-sending", "clarify:\(relayID)"]))
        XCTAssertTrue(kept.isDisjoint(with: ["clarify:req-answered", "clarify:req-guard"]))

        // A resume that doesn't list them (no session authority) keeps the
        // kept cards, as before.
        cache.save([card("req-kept", .pending)], profile: profile, sessionIDs: [sessionId])
        appState.applyChatResume(SessionResumeResult(
            sessionId: sessionId,
            messages: [],
            snapshot: SessionRuntimeSnapshot(object: [:])
        ))
        XCTAssertTrue(appState.messages.contains { $0.clarify?.requestId == "req-kept" })

        // A standalone dashboard's Hermes speaks for the requests it sent
        // itself, and for no other card (desktop#2568).
        cache.save([card("srq-answered", .pending), card("srq-open", .pending), card("srq-sending", .submitting), card("req-kept", .pending), card(relayID, .pending)],
                   profile: profile, sessionIDs: [sessionId])
        // This process is still sending it, so a resume leaves it alone.
        appState.liveClarifySubmissions[appState.clarifySendKey("srq-sending")] = 1
        let unknown = SessionResumeResult(sessionId: sessionId, messages: [], snapshot: SessionRuntimeSnapshot(object: [:]))
        appState.applyChatResume(unknown)
        XCTAssertTrue(appState.messages.contains { $0.clarify?.requestId == "srq-answered" }, "nothing said which are open")
        var listed = unknown
        listed.standaloneOpenRequestIDs = ["srq-open"]
        appState.applyChatResume(listed)
        XCTAssertFalse(appState.messages.contains { $0.clarify?.requestId == "srq-answered" })
        XCTAssertTrue(Set(appState.messages.compactMap(\.clarify?.requestId)).isSuperset(of: ["srq-open", "srq-sending", "req-kept", relayID]))
        let left = cache.storedPendingDecisionKeys(profile: profile, sessionIDs: [sessionId])
        XCTAssertFalse(left.contains("clarify:srq-answered"))
        XCTAssertTrue(left.isSuperset(of: ["clarify:srq-open", "clarify:srq-sending", "clarify:req-kept", "clarify:\(relayID)"]))
    }

    /// Opens a settled chat whose kept question cards are `cards`, as a tap
    /// on it does: its compact resume brings no rows, so they come from
    /// Hermes' stored ones, and what the resume says is still open has to
    /// come along. `sending`: the requests with an answer on its way,
    /// `sendingElsewhere` those of another dashboard's or profile's cards.
    private func openChat(
        keeping cards: [ClarifyActivity],
        sending: [String] = [],
        sendingElsewhere: [AppState.ClarifySendKey] = [],
        snapshot: [String: AnyCodable] = [:],
        standaloneOpen: Set<String>? = nil
    ) async throws -> (shown: [ClarifyActivity], kept: Set<String>) {
        let suiteName = "conduit.tests.session-presentation-open-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let chat = SessionSummary(
            id: "stored-a", alternateIds: [], title: "Paint", model: "Hermes", updatedLabel: "now",
            profile: "default", source: .chat, isActive: false, isArchived: false, lineageRootId: nil
        )
        let object = snapshot.merging(["running": .bool(false)]) { current, _ in current }
        let cache = SessionPresentationCache(defaults: defaults)
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: { cache.clear() },
            chatResumeLifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [chat] },
                openSession: { _, _, _ in
                    SessionResumeResult(
                        sessionId: "stored-a",
                        storedSessionId: "stored-a",
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: object),
                        standaloneOpenRequestIDs: standaloneOpen
                    )
                },
                persistedTranscript: { _, _, _ in .payload([
                    "session_id": "stored-a",
                    "messages": [["id": "101", "role": "assistant", "content": "Done.", "timestamp": "2"]],
                    "pagination": ["limit": 120, "offset": 0, "order": "latest", "returned": 1]
                ]) },
                refreshContext: { _, _ in }
            ),
            sessionPresentationCache: cache
        )
        appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        cache.save(
            cards.map {
                ChatMessage(id: "clarify-\($0.requestId)", role: .clarify, content: $0.displayQuestion, timestamp: "3", clarify: $0)
            },
            profile: appState.activeProfile,
            sessionIDs: ["stored-a"]
        )
        appState.sessions = [chat]
        appState.activeSessionId = "stored-a"
        for id in sending { appState.liveClarifySubmissions[appState.clarifySendKey(id)] = 1 }
        for key in sendingElsewhere { appState.liveClarifySubmissions[key] = 1 }

        await appState.syncSession()

        XCTAssertTrue(appState.messages.contains { $0.content == "Done." }, "the stored rows show")
        return (
            appState.messages.compactMap(\.clarify),
            cache.storedPendingDecisionKeys(profile: appState.activeProfile, sessionIDs: ["stored-a"])
        )
    }

    /// The same through the chat's whole open (desktop#2568).
    func testOpeningAChatWithStoredRowsLetsGoOfAQuestionAnsweredElsewhere() async throws {
        let cards = ["srq-answered", "srq-open"].map { id in
            ClarifyActivity(
                requestId: id,
                question: "Which color for \(id)?",
                choices: [ClarifyChoice(label: "Red", value: "red")],
                status: .pending
            )
        }
        let unknown = try await openChat(keeping: cards)
        XCTAssertEqual(Set(unknown.shown.map(\.requestId)), ["srq-answered", "srq-open"])
        let listed = try await openChat(keeping: cards, standaloneOpen: ["srq-open"])
        XCTAssertEqual(listed.shown.map(\.requestId), ["srq-open"])
    }

    /// A card of several questions, one answered here and the rest on
    /// another device, isn't open any more: the chat's open lets it go
    /// instead of offering the rest, on the session authority and on a
    /// standalone dashboard alike (desktop#2586). One still open keeps the
    /// answer given and offers the rest; one whose answer is on its way (a
    /// form between its sends too) and a relay card stay, and so does every
    /// card when nothing says which are open.
    func testOpeningAChatLetsGoOfAPartlyAnsweredCardFinishedElsewhere() async throws {
        let card = { (id: String, rest: ClarifyQuestion.Status) -> ClarifyActivity in
            var questions = ["color", "size"].map { qid in
                ClarifyQuestion(id: qid, question: "Which \(qid) for \(id)?", choices: [ClarifyChoice(label: "A", value: "a")])
            }
            questions[0].status = .answered
            questions[0].answer = "a"
            questions[1].status = rest
            return ClarifyActivity(requestId: id, questions: questions)
        }
        let relayID = PendingDecisionPayload.relayRequestPrefix + "partly"
        let cards = [card("srq-finished", .pending), card("srq-open", .pending), card("srq-sending", .submitting), card(relayID, .pending)]
        let all: Set<String> = ["srq-finished", "srq-open", "srq-sending", relayID]
        let prompts: [String: AnyCodable] = ["prompts": .array([
            .object(["kind": .string("clarify"), "prompt_id": .string("srq-open"), "question": .string("Which size for srq-open?"), "choices": .array([.string("a")])])
        ])]

        let onAuthority = try await openChat(keeping: cards, sending: ["srq-sending"], snapshot: prompts)
        let onStandalone = try await openChat(keeping: cards, sending: ["srq-sending"], standaloneOpen: ["srq-open"])
        for (name, opened) in [("session authority", onAuthority), ("standalone dashboard", onStandalone)] {
            XCTAssertEqual(Set(opened.shown.map(\.requestId)), all.subtracting(["srq-finished"]), name)
            XCTAssertEqual(opened.kept, Set(all.subtracting(["srq-finished"]).map { "clarify:\($0)" }), name)
            let open = try XCTUnwrap(opened.shown.first { $0.requestId == "srq-open" }, name)
            XCTAssertEqual(open.questions.map(\.status), [.answered, .pending], name)
            XCTAssertEqual(open.questions[0].answer, "a", name)
            XCTAssertEqual(opened.shown.first { $0.requestId == "srq-sending" }?.questions.map(\.status), [.answered, .submitting], name)
        }

        let unknown = try await openChat(keeping: cards, sending: ["srq-sending"])
        XCTAssertEqual(Set(unknown.shown.map(\.requestId)), all, "nothing said which are open")
    }

    /// An answer on its way to another dashboard's or profile's card with the
    /// same id doesn't keep this chat's closed one (desktop#2586).
    func testOpeningAChatLetsGoOfAClosedCardWhileAnotherDashboardSendsTheSameID() async throws {
        let card = ClarifyActivity(requestId: "srq-closed", question: "Which color?", choices: [ClarifyChoice(label: "Red", value: "red")], status: .pending)
        for key in [
            AppState.ClarifySendKey(requestId: "srq-closed", dashboardID: UUID(), profile: "default"),
            AppState.ClarifySendKey(requestId: "srq-closed", dashboardID: nil, profile: "other")
        ] {
            let onAuthority = try await openChat(keeping: [card], sendingElsewhere: [key], snapshot: ["prompts": .array([])])
            let onStandalone = try await openChat(keeping: [card], sendingElsewhere: [key], standaloneOpen: [])
            for opened in [onAuthority, onStandalone] {
                XCTAssertEqual(opened.shown.map(\.requestId), [])
                XCTAssertEqual(opened.kept, [])
            }
            let ours = try await openChat(keeping: [card], sending: ["srq-closed"], sendingElsewhere: [key], standaloneOpen: [])
            XCTAssertEqual(ours.shown.map(\.requestId), ["srq-closed"], "this chat's own answer still keeps it")
        }
    }

    /// A live turn's rows, and any others shown in the resume's place, keep
    /// what it said is open.
    func testAResumeOverOtherRowsKeepsWhatItSaidIsOpen() {
        let row = ChatMessage(id: "0", role: .user, content: "Hi", timestamp: "1")
        let resume = SessionResumeResult(
            sessionId: "runtime-a",
            storedSessionId: "stored-a",
            messages: [row],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(true)]),
            standaloneOpenRequestIDs: ["srq-open"]
        )
        let live = AppState.keepingStoredRowIDs(resume, from: [row.withID("100.0")])
        XCTAssertEqual(live.messages.map(\.id), ["100.0"])
        XCTAssertEqual(live.standaloneOpenRequestIDs, ["srq-open"])
        XCTAssertEqual(live.storedSessionId, "stored-a")
        XCTAssertEqual(resume.carrying([]).standaloneOpenRequestIDs, ["srq-open"])
    }

    /// The session authority's resume carries no `pending_approval`: an
    /// approval asked while Conduit was in the background is listed in its
    /// `prompts`, and shows as the chat lands, by its prompt id, once
    /// (Eric 2026-12-03: Furina's calendar approval showed only after the
    /// next message).
    func testApplyChatResumeDrawsTheAuthoritysOpenApprovals() {
        let suiteName = "conduit.tests.session-presentation-prompt-approval-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        let cache = SessionPresentationCache(defaults: defaults)
        let sessionId = "test-apply-resume-prompt-approval-\(UUID().uuidString)"
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: { cache.clear() },
            sessionPresentationCache: cache
        )
        defer {
            cache.clear()
            defaults.removePersistentDomain(forName: suiteName)
        }
        let resume = SessionResumeResult(
            sessionId: sessionId,
            messages: [ChatMessage(id: "a1", role: .assistant, content: "Want me to add it?", timestamp: "2024-01-01")],
            snapshot: SessionRuntimeSnapshot(object: [
                "running": .bool(true),
                "prompts": .array([
                    .object([
                        "kind": .string("approval"), "prompt_id": .string("appr-1"), "execution_generation": .number(4),
                        "command": .string("gws calendar events insert"), "description": .string("Add a calendar event"),
                        "choices": .array([.string("once"), .string("deny")])
                    ]),
                    .object(["kind": .string("clarify"), "prompt_id": .string("q-1"), "question": .string("Which?"),
                             "choices": .array([.string("A")])])
                ])
            ])
        )
        XCTAssertEqual(resume.snapshot.promptApprovalPayloads.count, 1, "only the approval prompts")

        XCTAssertTrue(appState.applyChatResume(resume))
        let approvals = appState.messages.compactMap(\.approval)
        XCTAssertEqual(approvals.map(\.requestId), ["appr-1"])
        XCTAssertEqual(approvals.first?.command, "gws calendar events insert")
        XCTAssertEqual(approvals.first?.status, .pending)

        XCTAssertTrue(appState.applyChatResume(resume))
        XCTAssertEqual(appState.messages.compactMap(\.approval).count, 1, "a second resume draws it once")
    }

    func testApplyChatResumeRestoresPendingApprovalWhenRunningIsNil() {
        let suiteName = "conduit.tests.session-presentation-approval-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        let cache = SessionPresentationCache(defaults: defaults)
        let sessionId = "test-apply-resume-approval-\(UUID().uuidString)"
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: { cache.clear() },
            sessionPresentationCache: cache
        )
        let profile = appState.activeProfile
        let approval = ApprovalActivity(
            sessionId: sessionId,
            command: "ls",
            description: "List files",
            choices: ["once", "deny"],
            allowPermanent: false,
            smartDenied: false,
            status: .pending
        )
        cache.save([
            ChatMessage(
                id: "approval-\(sessionId)",
                role: .approval,
                content: approval.description,
                timestamp: "2024-01-01",
                approval: approval
            )
        ], profile: profile, sessionIDs: [sessionId])
        defer {
            cache.clear()
            defaults.removePersistentDomain(forName: suiteName)
        }

        appState.applyChatResume(SessionResumeResult(
            sessionId: sessionId,
            messages: [],
            snapshot: SessionRuntimeSnapshot(object: [:])
        ))

        XCTAssertEqual(appState.messages.first?.approval?.sessionId, sessionId)
        XCTAssertEqual(appState.messages.first?.approval?.status, .pending)
        XCTAssertEqual(appState.turnState, TurnState.running,
                       "A restored pending approval must keep the composer answerable")
        XCTAssertTrue(
            cache.merge(
                [],
                profile: profile,
                sessionIDs: [sessionId],
                includePendingApprovals: true
            ).contains { $0.approval?.sessionId == sessionId },
            "An unconfirmed approval card should survive a cold launch during its grace period"
        )
        appState.applyChatResume(SessionResumeResult(
            sessionId: sessionId,
            messages: [],
            snapshot: SessionRuntimeSnapshot(object: [:])
        ))
        XCTAssertEqual(
            appState.messages.first?.approval?.sessionId,
            sessionId,
            "The active AppState should retain the card for a subsequent foreground resume"
        )
    }

    func testApplyChatResumePreservesGatewayPendingDecisionWhenRunningIsNil() {
        let suiteName = "conduit.tests.session-presentation-gateway-pending-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        let cache = SessionPresentationCache(defaults: defaults)
        let sessionId = "test-apply-resume-gateway-pending-\(UUID().uuidString)"
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: { cache.clear() },
            sessionPresentationCache: cache
        )
        let profile = appState.activeProfile
        let clarify = ClarifyActivity(
            requestId: "req-gateway-pending",
            question: "Which color?",
            choices: [ClarifyChoice(label: "Red", value: "red")],
            status: .pending
        )
        let gatewayMessage = ChatMessage(
            id: "clarify-gateway-pending",
            role: .clarify,
            content: clarify.displayQuestion,
            timestamp: "2024-01-01",
            clarify: clarify
        )
        defer {
            cache.clear()
            defaults.removePersistentDomain(forName: suiteName)
        }

        appState.applyChatResume(SessionResumeResult(
            sessionId: sessionId,
            messages: [gatewayMessage],
            snapshot: SessionRuntimeSnapshot(object: [:])
        ))

        let persisted = cache.merge(
            [],
            profile: profile,
            sessionIDs: [sessionId],
            includePendingClarifications: true
        )
        XCTAssertTrue(
            persisted.contains { $0.clarify?.requestId == clarify.requestId },
            "A pending decision sent by the gateway is authoritative and must remain cached"
        )
        XCTAssertEqual(appState.turnState, TurnState.running)
    }

    func testApplyChatResumePersistsGatewayMessagesAndRetainsRestoredCardsWhenRunningIsNil() {
        let suiteName = "conduit.tests.session-presentation-cache-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        let cache = SessionPresentationCache(defaults: defaults)
        let sessionId = "test-apply-resume-cache-\(UUID().uuidString)"
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: { cache.clear() },
            sessionPresentationCache: cache
        )
        let profile = appState.activeProfile
        let approval = ApprovalActivity(
            sessionId: sessionId,
            command: "ls",
            description: "List files",
            choices: ["once", "deny"],
            allowPermanent: false,
            smartDenied: false,
            status: .pending
        )
        cache.save([
            ChatMessage(
                id: "approval-\(sessionId)",
                role: .approval,
                content: approval.description,
                timestamp: "2024-01-01",
                approval: approval
            )
        ], profile: profile, sessionIDs: [sessionId])
        defer {
            cache.clear()
            defaults.removePersistentDomain(forName: suiteName)
        }

        let gatewayMessage = ChatMessage(
            id: "gateway-user",
            role: .user,
            content: "Fresh transcript row",
            timestamp: "2024-02-02"
        )
        appState.applyChatResume(SessionResumeResult(
            sessionId: sessionId,
            messages: [gatewayMessage],
            snapshot: SessionRuntimeSnapshot(object: [:])
        ))

        let persisted = cache.merge(
            [],
            profile: profile,
            sessionIDs: [sessionId],
            includePendingClarifications: true,
            includePendingApprovals: true
        )
        XCTAssertTrue(persisted.contains { $0.approval?.sessionId == sessionId },
                      "An unconfirmed restored card should survive a cold launch during its grace period")
        XCTAssertTrue(
            appState.messages.contains { $0.approval?.sessionId == sessionId },
            "The active AppState should retain the restored card while the gateway is inconclusive"
        )
        let compactGatewayMessage = ChatMessage(
            id: gatewayMessage.id,
            role: gatewayMessage.role,
            content: gatewayMessage.content,
            timestamp: ""
        )
        XCTAssertEqual(
            cache.merge(
                [compactGatewayMessage],
                profile: profile,
                sessionIDs: [sessionId]
            ).first?.timestamp,
            gatewayMessage.timestamp,
            "Fresh gateway transcript presentation must be persisted on resume"
        )
    }

    func testUnconfirmedPendingDecisionExpiresFromPresentationCache() {
        let suiteName = "conduit.tests.session-presentation-expiry-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        var currentDate = Date(timeIntervalSince1970: 1_000_000)
        let cache = SessionPresentationCache(defaults: defaults, now: { currentDate })
        let sessionId = "test-presentation-expiry-\(UUID().uuidString)"
        let profile = "default"
        let clarify = ClarifyActivity(
            requestId: "req-expiring",
            question: "Which color?",
            choices: [ClarifyChoice(label: "Red", value: "red")],
            status: .pending
        )
        let message = ChatMessage(
            id: "clarify-expiring",
            role: .clarify,
            content: clarify.displayQuestion,
            timestamp: "2024-01-01",
            clarify: clarify
        )
        defer {
            cache.clear()
            defaults.removePersistentDomain(forName: suiteName)
        }

        cache.save(
            [message],
            profile: profile,
            sessionIDs: [sessionId],
            preservePendingDecisionCards: true,
            unconfirmedPendingDecisionKeys: ["clarify:\(clarify.requestId)"]
        )
        XCTAssertTrue(
            cache.merge(
                [],
                profile: profile,
                sessionIDs: [sessionId],
                includePendingClarifications: true
            ).contains { $0.clarify?.requestId == clarify.requestId }
        )

        currentDate.addTimeInterval(SessionPresentationCache.maxUnconfirmedPendingDecisionAge + 1)
        XCTAssertFalse(
            cache.merge(
                [],
                profile: profile,
                sessionIDs: [sessionId],
                includePendingClarifications: true
            ).contains { $0.clarify?.requestId == clarify.requestId },
            "An unconfirmed card must not remain answerable forever without gateway confirmation"
        )
    }

    func testApplyChatResumeExpiresWarmRestoredPendingDecision() {
        let suiteName = "conduit.tests.session-presentation-warm-expiry-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        var currentDate = Date(timeIntervalSince1970: 2_000_000)
        let cache = SessionPresentationCache(defaults: defaults, now: { currentDate })
        let sessionId = "test-warm-presentation-expiry-\(UUID().uuidString)"
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: { cache.clear() },
            sessionPresentationCache: cache
        )
        let profile = appState.activeProfile
        let clarify = ClarifyActivity(
            requestId: "req-warm-expiring",
            question: "Which color?",
            choices: [ClarifyChoice(label: "Red", value: "red")],
            status: .pending
        )
        cache.save([
            ChatMessage(
                id: "clarify-warm-expiring",
                role: .clarify,
                content: clarify.displayQuestion,
                timestamp: "2024-01-01",
                clarify: clarify
            )
        ], profile: profile, sessionIDs: [sessionId])
        defer {
            cache.clear()
            defaults.removePersistentDomain(forName: suiteName)
        }

        appState.applyChatResume(SessionResumeResult(
            sessionId: sessionId,
            messages: [],
            snapshot: SessionRuntimeSnapshot(object: [:])
        ))
        XCTAssertTrue(appState.messages.contains { $0.clarify?.requestId == clarify.requestId })

        currentDate.addTimeInterval(SessionPresentationCache.maxUnconfirmedPendingDecisionAge + 1)
        appState.applyChatResume(SessionResumeResult(
            sessionId: sessionId,
            messages: [],
            snapshot: SessionRuntimeSnapshot(object: [:])
        ))

        XCTAssertFalse(
            appState.messages.contains { $0.clarify?.requestId == clarify.requestId },
            "Warm resumes must stop retaining an unconfirmed card after its grace period"
        )
    }

    func testApplyChatResumeRestoresPendingClarificationWhenRunningIsFalse() {
        let suiteName = "conduit.tests.session-presentation-background-clarify-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        let cache = SessionPresentationCache(defaults: defaults)
        let sessionId = "test-apply-resume-background-clarify-\(UUID().uuidString)"
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: { cache.clear() },
            sessionPresentationCache: cache
        )
        let profile = appState.activeProfile
        let clarify = ClarifyActivity(
            requestId: "req-settled",
            question: "Which color?",
            choices: [ClarifyChoice(label: "Red", value: "red")],
            status: .pending
        )
        cache.save([
            ChatMessage(
                id: "clarify-background",
                role: .clarify,
                content: clarify.displayQuestion,
                timestamp: "2024-01-01",
                clarify: clarify
            )
        ], profile: profile, sessionIDs: [sessionId])
        defer {
            cache.clear()
            defaults.removePersistentDomain(forName: suiteName)
        }

        appState.applyChatResume(SessionResumeResult(
            sessionId: sessionId,
            messages: [ChatMessage(
                id: "assistant-before-clarify",
                role: .assistant,
                content: "I need one more detail before I continue.",
                timestamp: "2024-01-02"
            )],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
        ))

        XCTAssertTrue(appState.messages.contains { $0.content == "I need one more detail before I continue." })
        XCTAssertEqual(
            appState.messages.first(where: { $0.clarify?.requestId == clarify.requestId })?.clarify?.status,
            ClarifyActivity.Status.pending
        )
        XCTAssertEqual(appState.turnState, TurnState.idle)
        XCTAssertTrue(appState.composerIsEnabled)
        XCTAssertEqual(
            appState.composerAction(hasText: true, hasAttachments: false),
            ComposerAction.send
        )
        XCTAssertTrue(
            cache.merge(
                [],
                profile: profile,
                sessionIDs: [sessionId],
                includePendingClarifications: true
            ).contains { $0.clarify?.requestId == clarify.requestId },
            "An unresolved clarification must remain cached after a settled-looking background resume"
        )
    }

    func testApplyChatResumeRestoresPendingApprovalWhenRunningIsFalse() {
        let suiteName = "conduit.tests.session-presentation-background-approval-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        let cache = SessionPresentationCache(defaults: defaults)
        let sessionId = "test-apply-resume-background-approval-\(UUID().uuidString)"
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: { cache.clear() },
            sessionPresentationCache: cache
        )
        let profile = appState.activeProfile
        let approval = ApprovalActivity(
            sessionId: sessionId,
            command: "ls",
            description: "List files",
            choices: ["once", "deny"],
            allowPermanent: false,
            smartDenied: false,
            status: .pending
        )
        cache.save([
            ChatMessage(
                id: "approval-background",
                role: .approval,
                content: approval.description,
                timestamp: "2024-01-01",
                approval: approval
            )
        ], profile: profile, sessionIDs: [sessionId])
        defer {
            cache.clear()
            defaults.removePersistentDomain(forName: suiteName)
        }

        appState.applyChatResume(SessionResumeResult(
            sessionId: sessionId,
            messages: [ChatMessage(
                id: "assistant-before-approval",
                role: .assistant,
                content: "I need permission before I continue.",
                timestamp: "2024-01-02"
            )],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
        ))

        XCTAssertTrue(appState.messages.contains { $0.content == "I need permission before I continue." })
        XCTAssertEqual(
            appState.messages.first(where: { $0.approval?.sessionId == sessionId })?.approval?.status,
            ApprovalActivity.Status.pending
        )
        XCTAssertTrue(AppState.hasPendingDecision(in: appState.messages))
        XCTAssertEqual(appState.turnState, TurnState.idle)
        XCTAssertTrue(appState.composerIsEnabled)
        XCTAssertEqual(
            appState.composerAction(hasText: true, hasAttachments: false),
            ComposerAction.send
        )
        XCTAssertTrue(
            cache.merge(
                [],
                profile: profile,
                sessionIDs: [sessionId],
                includePendingApprovals: true
            ).contains { $0.approval?.sessionId == sessionId },
            "An unresolved approval must remain cached after a settled-looking background resume"
        )
    }

    func testApplyChatResumeSuppressesCachedPendingApprovalWhenGatewayResolvedIt() {
        let suiteName = "conduit.tests.session-presentation-resolved-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        let cache = SessionPresentationCache(defaults: defaults)
        let sessionId = "test-apply-resume-resolved-\(UUID().uuidString)"
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: { cache.clear() },
            sessionPresentationCache: cache
        )
        let profile = appState.activeProfile
        let pendingApproval = ApprovalActivity(
            sessionId: sessionId,
            command: "ls",
            description: "List files",
            choices: ["once", "deny"],
            allowPermanent: false,
            smartDenied: false,
            status: .pending
        )
        cache.save([
            ChatMessage(
                id: "approval-\(sessionId)",
                role: .approval,
                content: pendingApproval.description,
                timestamp: "2024-01-01",
                approval: pendingApproval
            )
        ], profile: profile, sessionIDs: [sessionId])
        let resolvedApproval = ApprovalActivity(
            sessionId: sessionId,
            command: pendingApproval.command,
            description: pendingApproval.description,
            choices: pendingApproval.choices,
            allowPermanent: pendingApproval.allowPermanent,
            smartDenied: pendingApproval.smartDenied,
            status: .approved,
            choice: "once"
        )
        let gatewayMessage = ChatMessage(
            id: "approval-\(sessionId)",
            role: .approval,
            content: resolvedApproval.description,
            timestamp: "2024-01-02",
            approval: resolvedApproval
        )
        defer {
            cache.clear()
            defaults.removePersistentDomain(forName: suiteName)
        }

        appState.applyChatResume(SessionResumeResult(
            sessionId: sessionId,
            messages: [gatewayMessage],
            snapshot: SessionRuntimeSnapshot(object: [:])
        ))

        XCTAssertEqual(
            appState.messages.filter { $0.approval?.sessionId == sessionId }.count,
            1,
            "A resolved gateway approval must replace, not coexist with, the cached pending card"
        )
        XCTAssertEqual(
            appState.messages.first?.approval?.status,
            ApprovalActivity.Status.approved
        )
        XCTAssertFalse(AppState.hasPendingDecision(in: appState.messages))
        XCTAssertFalse(
            cache.merge(
                [],
                profile: profile,
                sessionIDs: [sessionId],
                includePendingApprovals: true
            ).contains { $0.approval?.status == .pending }
        )
    }

    func testApplyChatResumeSuppressesCachedPendingClarificationWhenGatewayResolvedIt() {
        let suiteName = "conduit.tests.session-presentation-resolved-clarify-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        let cache = SessionPresentationCache(defaults: defaults)
        let sessionId = "test-apply-resume-resolved-clarify-\(UUID().uuidString)"
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: { cache.clear() },
            sessionPresentationCache: cache
        )
        let profile = appState.activeProfile
        let pendingClarify = ClarifyActivity(
            requestId: "req-resolved-clarify",
            question: "Which color?",
            choices: [ClarifyChoice(label: "Red", value: "red")],
            status: .pending
        )
        cache.save([
            ChatMessage(
                id: "clarify-\(pendingClarify.requestId)",
                role: .clarify,
                content: pendingClarify.displayQuestion,
                timestamp: "2024-01-01",
                clarify: pendingClarify
            )
        ], profile: profile, sessionIDs: [sessionId])
        let resolvedClarify = ClarifyActivity(
            requestId: pendingClarify.requestId,
            question: pendingClarify.questions[0].question,
            choices: pendingClarify.questions[0].choices,
            status: .answered,
            answer: "red"
        )
        let gatewayMessage = ChatMessage(
            id: "clarify-\(pendingClarify.requestId)",
            role: .clarify,
            content: resolvedClarify.displayQuestion,
            timestamp: "2024-01-02",
            clarify: resolvedClarify
        )
        defer {
            cache.clear()
            defaults.removePersistentDomain(forName: suiteName)
        }

        appState.applyChatResume(SessionResumeResult(
            sessionId: sessionId,
            messages: [gatewayMessage],
            snapshot: SessionRuntimeSnapshot(object: [:])
        ))

        XCTAssertEqual(
            appState.messages.filter { $0.clarify?.requestId == pendingClarify.requestId }.count,
            1
        )
        XCTAssertEqual(appState.messages.first?.clarify?.status, ClarifyActivity.Status.answered)
        XCTAssertFalse(AppState.hasPendingDecision(in: appState.messages))
        XCTAssertFalse(
            cache.merge(
                [],
                profile: profile,
                sessionIDs: [sessionId],
                includePendingClarifications: true
            ).contains { $0.clarify?.requestId == pendingClarify.requestId && $0.clarify?.status == .pending },
            "A resolved gateway clarification must suppress the cached pending card"
        )
    }

    func testApplyChatResumeMakesRestoredSubmittingApprovalRetryable() {
        let suiteName = "conduit.tests.session-presentation-submitting-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        let cache = SessionPresentationCache(defaults: defaults)
        let sessionId = "test-apply-resume-submitting-\(UUID().uuidString)"
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: { cache.clear() },
            sessionPresentationCache: cache
        )
        let profile = appState.activeProfile
        let approval = ApprovalActivity(
            sessionId: sessionId,
            command: "ls",
            description: "List files",
            choices: ["once", "deny"],
            allowPermanent: false,
            smartDenied: false,
            status: .submitting,
            choice: "once"
        )
        cache.save([
            ChatMessage(
                id: "approval-\(sessionId)",
                role: .approval,
                content: approval.description,
                timestamp: "2024-01-01",
                approval: approval
            )
        ], profile: profile, sessionIDs: [sessionId])
        defer {
            cache.clear()
            defaults.removePersistentDomain(forName: suiteName)
        }

        appState.applyChatResume(SessionResumeResult(
            sessionId: sessionId,
            messages: [],
            snapshot: SessionRuntimeSnapshot(object: [:])
        ))

        XCTAssertEqual(
            appState.messages.first?.approval?.status,
            ApprovalActivity.Status.pending,
            "A restored in-flight decision must be retryable after the app resumes"
        )
        XCTAssertNil(appState.messages.first?.approval?.choice)
    }

    func testApplyChatResumePersistsRestoredCardWhenRunningIsTrue() {
        let suiteName = "conduit.tests.session-presentation-running-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        let cache = SessionPresentationCache(defaults: defaults)
        let sessionId = "test-apply-resume-running-\(UUID().uuidString)"
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: { cache.clear() },
            sessionPresentationCache: cache
        )
        let profile = appState.activeProfile
        let clarify = ClarifyActivity(
            requestId: "req-running",
            question: "Which color?",
            choices: [ClarifyChoice(label: "Red", value: "red")],
            status: .pending
        )
        cache.save([
            ChatMessage(
                id: "clarify-running",
                role: .clarify,
                content: clarify.displayQuestion,
                timestamp: "2024-01-01",
                clarify: clarify
            )
        ], profile: profile, sessionIDs: [sessionId])
        defer {
            cache.clear()
            defaults.removePersistentDomain(forName: suiteName)
        }

        appState.applyChatResume(SessionResumeResult(
            sessionId: sessionId,
            messages: [],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(true)])
        ))

        XCTAssertTrue(
            cache.merge(
                [],
                profile: profile,
                sessionIDs: [sessionId],
                includePendingClarifications: true
            ).contains { $0.clarify?.requestId == clarify.requestId }
        )
    }

    func testApplyChatResumePreservesGatewayPendingClarificationWhenRunningIsFalse() {
        let suiteName = "conduit.tests.session-presentation-gateway-pending-clarify-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        let cache = SessionPresentationCache(defaults: defaults)
        let sessionId = "test-apply-resume-gateway-pending-clarify-\(UUID().uuidString)"
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: { cache.clear() },
            sessionPresentationCache: cache
        )
        let profile = appState.activeProfile
        let clarify = ClarifyActivity(
            requestId: "req-gateway-pending-false",
            question: "Which color?",
            choices: [ClarifyChoice(label: "Red", value: "red")],
            status: .pending
        )
        let gatewayMessage = ChatMessage(
            id: "clarify-gateway-pending-false",
            role: .clarify,
            content: clarify.displayQuestion,
            timestamp: "2024-01-01",
            clarify: clarify
        )
        defer {
            cache.clear()
            defaults.removePersistentDomain(forName: suiteName)
        }

        appState.applyChatResume(SessionResumeResult(
            sessionId: sessionId,
            messages: [gatewayMessage],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
        ))

        XCTAssertEqual(appState.turnState, TurnState.idle)
        XCTAssertTrue(
            AppState.hasPendingDecision(in: appState.messages),
            "A gateway clarification without a resolved record must remain answerable"
        )
        XCTAssertTrue(appState.composerIsEnabled)
        XCTAssertEqual(
            appState.composerAction(hasText: true, hasAttachments: false),
            ComposerAction.send
        )
        XCTAssertTrue(
            cache.merge(
                [],
                profile: profile,
                sessionIDs: [sessionId],
                includePendingClarifications: true
            ).contains { $0.clarify?.requestId == clarify.requestId },
            "An unresolved gateway clarification must remain cached when running is false"
        )
    }

    func testApplyChatResumePreservesGatewayPendingApprovalWhenRunningIsFalse() {
        let suiteName = "conduit.tests.session-presentation-gateway-settled-approval-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        let cache = SessionPresentationCache(defaults: defaults)
        let sessionId = "test-apply-resume-gateway-settled-approval-\(UUID().uuidString)"
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: { cache.clear() },
            sessionPresentationCache: cache
        )
        let profile = appState.activeProfile
        let approval = ApprovalActivity(
            sessionId: sessionId,
            command: "ls",
            description: "List files",
            choices: ["once", "deny"],
            allowPermanent: false,
            smartDenied: false,
            status: .pending
        )
        let gatewayMessage = ChatMessage(
            id: "approval-gateway-settled",
            role: .approval,
            content: approval.description,
            timestamp: "2024-01-01",
            approval: approval
        )
        defer {
            cache.clear()
            defaults.removePersistentDomain(forName: suiteName)
        }

        appState.applyChatResume(SessionResumeResult(
            sessionId: sessionId,
            messages: [gatewayMessage],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
        ))

        XCTAssertEqual(appState.turnState, TurnState.idle)
        XCTAssertTrue(
            AppState.hasPendingDecision(in: appState.messages),
            "A gateway approval without a resolved record must remain answerable"
        )
        XCTAssertEqual(
            appState.messages.first(where: { $0.approval?.sessionId == sessionId })?.approval?.status,
            ApprovalActivity.Status.pending
        )
        XCTAssertTrue(appState.composerIsEnabled)
        XCTAssertEqual(
            appState.composerAction(hasText: true, hasAttachments: false),
            ComposerAction.send
        )
        XCTAssertTrue(
            cache.merge(
                [],
                profile: profile,
                sessionIDs: [sessionId],
                includePendingApprovals: true
            ).contains { $0.approval?.sessionId == sessionId },
            "An unresolved gateway approval must remain cached when running is false"
        )
    }

    func testBackgroundCacheFlushPreservesGatewayPendingDecisionExpiryMarker() {
        let suiteName = "conduit.tests.session-presentation-gateway-flush-marker-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        var currentDate = Date(timeIntervalSince1970: 3_000_000)
        let cache = SessionPresentationCache(defaults: defaults, now: { currentDate })
        let sessionId = "test-apply-resume-gateway-flush-marker-\(UUID().uuidString)"
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: { cache.clear() },
            sessionPresentationCache: cache
        )
        let profile = appState.activeProfile
        let approval = ApprovalActivity(
            sessionId: sessionId,
            command: "ls",
            description: "List files",
            choices: ["once", "deny"],
            allowPermanent: false,
            smartDenied: false,
            status: .pending
        )
        let gatewayMessage = ChatMessage(
            id: "approval-gateway-flush-marker",
            role: .approval,
            content: approval.description,
            timestamp: "2024-01-01",
            approval: approval
        )
        defer {
            cache.clear()
            defaults.removePersistentDomain(forName: suiteName)
        }

        appState.applyChatResume(SessionResumeResult(
            sessionId: sessionId,
            messages: [gatewayMessage],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
        ))
        let initialMarker = cache.unconfirmedPendingDecisionDate(
            profile: profile,
            sessionIDs: [sessionId]
        )
        XCTAssertEqual(initialMarker, currentDate)

        currentDate.addTimeInterval(60)
        appState.handleScenePhase(.background)

        XCTAssertEqual(
            cache.unconfirmedPendingDecisionDate(profile: profile, sessionIDs: [sessionId]),
            initialMarker,
            "A guard-less cache flush must preserve the original pending-decision expiry marker"
        )
    }

    func testApplyChatResumeExpiresGatewayPendingApprovalAfterGracePeriod() {
        let suiteName = "conduit.tests.session-presentation-gateway-approval-expiry-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        var currentDate = Date(timeIntervalSince1970: 3_000_000)
        let cache = SessionPresentationCache(defaults: defaults, now: { currentDate })
        let sessionId = "test-apply-resume-gateway-approval-expiry-\(UUID().uuidString)"
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: { cache.clear() },
            sessionPresentationCache: cache
        )
        let profile = appState.activeProfile
        let approval = ApprovalActivity(
            sessionId: sessionId,
            command: "ls",
            description: "List files",
            choices: ["once", "deny"],
            allowPermanent: false,
            smartDenied: false,
            status: .pending
        )
        let gatewayMessage = ChatMessage(
            id: "approval-gateway-expiring",
            role: .approval,
            content: approval.description,
            timestamp: "2024-01-01",
            approval: approval
        )
        defer {
            cache.clear()
            defaults.removePersistentDomain(forName: suiteName)
        }

        appState.applyChatResume(SessionResumeResult(
            sessionId: sessionId,
            messages: [gatewayMessage],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
        ))
        XCTAssertTrue(
            cache.merge(
                [],
                profile: profile,
                sessionIDs: [sessionId],
                includePendingApprovals: true
            ).contains { $0.approval?.sessionId == sessionId },
            "A gateway-provided pending approval should be cached during its grace period"
        )

        currentDate.addTimeInterval(SessionPresentationCache.maxUnconfirmedPendingDecisionAge + 1)
        appState.applyChatResume(SessionResumeResult(
            sessionId: sessionId,
            messages: [],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
        ))

        XCTAssertFalse(
            appState.messages.contains { $0.approval?.sessionId == sessionId },
            "An unconfirmed gateway approval must not remain answerable forever"
        )
        XCTAssertFalse(
            cache.merge(
                [],
                profile: profile,
                sessionIDs: [sessionId],
                includePendingApprovals: true
            ).contains { $0.approval?.sessionId == sessionId },
            "An expired gateway approval must be removed from the presentation cache"
        )
    }
}

/// Storage and normalization contracts behind the presentation cache's
/// main-thread cost fixes: the decoded store is reused instead of re-read on
/// every call, the app's instance writes to disk off the main thread, and
/// signatures come from a scalar pass instead of a regex.
extension SessionPresentationCacheTests {

    /// Stored signatures from earlier builds were made with the regex. The
    /// scalar pass must produce byte-identical text or every cached row would
    /// stop matching its fresh counterpart by content after an update.
    func testCollapsingWhitespaceMatchesRegexNormalization() {
        let samples = [
            "",
            " ",
            "plain",
            "  leading and trailing  ",
            "tabs\tand\nnewlines\r\nmixed \t \n here",
            "vertical\u{0B}tab and form\u{0C}feed",
            "next\u{85}line",
            "no-break\u{A0}space and ideographic\u{3000}space",
            "line\u{2028}separator and paragraph\u{2029}separator",
            "thin\u{2009}space, narrow\u{202F}no-break, medium\u{205F}math",
            "ogham\u{1680}space mark",
            "zero\u{200B}width is not whitespace",
            "e\u{301} combining after space: a \u{301}b",
            "emoji 👩‍👩‍👧 family   and flags 🇯🇵\n\n",
            "\n\n```swift\nlet x = 1\n    return x\n```\n",
            "info separators \u{1C}\u{1D}\u{1E}\u{1F} are not whitespace"
        ]
        for sample in samples {
            let expected = sample
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertEqual(
                SessionPresentationCache.collapsingWhitespace(sample),
                expected,
                "Mismatch for \(sample.debugDescription)"
            )
        }
    }

    func testAsynchronousWritesReachDiskInOrder() throws {
        let suiteName = "conduit.tests.presentation-async-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let cache = SessionPresentationCache(defaults: defaults, writesAsynchronously: true)

        cache.save(
            [ChatMessage(id: "row-1", role: .assistant, content: "Hello", timestamp: "2024-01-01T10:00:00Z")],
            profile: "default",
            sessionIDs: ["session-a"]
        )
        // The writing instance answers from memory right away.
        XCTAssertEqual(
            cache.merge(
                [ChatMessage(id: "row-1", role: .assistant, content: "Hello", timestamp: "")],
                profile: "default",
                sessionIDs: ["session-a"]
            ).first?.timestamp,
            "2024-01-01T10:00:00Z"
        )

        // What landed on disk is what a fresh launch reads.
        cache.waitForPendingWrites()
        let relaunched = SessionPresentationCache(defaults: defaults)
        XCTAssertEqual(
            relaunched.merge(
                [ChatMessage(id: "row-1", role: .assistant, content: "Hello", timestamp: "")],
                profile: "default",
                sessionIDs: ["session-a"]
            ).first?.timestamp,
            "2024-01-01T10:00:00Z"
        )

        // A delete holds across a relaunch as soon as it returns, even with
        // the save queued before it still unwritten or landing after it.
        cache.save(
            [ChatMessage(id: "row-3", role: .assistant, content: "Doomed", timestamp: "2024-01-03T10:00:00Z")],
            profile: "default",
            sessionIDs: ["session-c"]
        )
        cache.removeSessions(profile: "default", sessionIDs: ["session-c"])
        let doomedRow = [ChatMessage(id: "row-3", role: .assistant, content: "Doomed", timestamp: "")]
        XCTAssertEqual(
            SessionPresentationCache(defaults: defaults)
                .merge(doomedRow, profile: "default", sessionIDs: ["session-c"]).first?.timestamp,
            ""
        )
        cache.waitForPendingWrites()
        XCTAssertEqual(
            SessionPresentationCache(defaults: defaults)
                .merge(doomedRow, profile: "default", sessionIDs: ["session-c"]).first?.timestamp,
            ""
        )

        // Same for a clear queued behind a save.
        cache.save(
            [ChatMessage(id: "row-2", role: .assistant, content: "Again", timestamp: "2024-01-02T10:00:00Z")],
            profile: "default",
            sessionIDs: ["session-b"]
        )
        cache.clear()
        let againRow = [ChatMessage(id: "row-2", role: .assistant, content: "Again", timestamp: "")]
        XCTAssertEqual(
            SessionPresentationCache(defaults: defaults)
                .merge(againRow, profile: "default", sessionIDs: ["session-b"]).first?.timestamp,
            ""
        )
        cache.waitForPendingWrites()
        XCTAssertNil(defaults.data(forKey: "conduit.sessionPresentation.v1"))
        XCTAssertNil(defaults.data(forKey: "conduit.sessionPresentation.pendingTools.v1"))

        // Once both stores on disk reflect the removals, the tombstones go.
        let retired = expectation(description: "tombstones retired")
        cache.notifyWhenPendingWritesLand {
            XCTAssertNil(defaults.data(forKey: "conduit.sessionPresentation.tombstones.v1"))
            retired.fulfill()
        }
        wait(for: [retired], timeout: 5)
        XCTAssertEqual(
            cache.merge(
                [ChatMessage(id: "row-2", role: .assistant, content: "Again", timestamp: "")],
                profile: "default",
                sessionIDs: ["session-b"]
            ).first?.timestamp,
            ""
        )
    }

    /// The app's stores are files of their own, out of UserDefaults.standard
    /// (a write there redraws every `@AppStorage` view): what one run saves,
    /// the next reads from the files, and a removal goes from them too.
    func testTheAppsStoresAreFilesOfTheirOwn() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionPresentationFiles-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = SessionPresentationCache(storage: SessionPresentationFiles(directory: directory), writesAsynchronously: true)
        let row = [ChatMessage(id: "row-1", role: .assistant, content: "Hello", timestamp: "")]

        cache.save(
            [ChatMessage(id: "row-1", role: .assistant, content: "Hello", timestamp: "2024-01-01T10:00:00Z")],
            profile: "default",
            sessionIDs: ["session-a"]
        )
        cache.waitForPendingWrites()
        let files = SessionPresentationFiles(directory: directory)
        XCTAssertNotNil(files.data(forKey: "conduit.sessionPresentation.v1"))
        XCTAssertEqual(
            SessionPresentationCache(storage: files).merge(row, profile: "default", sessionIDs: ["session-a"]).first?.timestamp,
            "2024-01-01T10:00:00Z",
            "The next launch reads the file"
        )

        cache.removeSessions(profile: "default", sessionIDs: ["session-a"])
        XCTAssertEqual(
            SessionPresentationCache(storage: files).merge(row, profile: "default", sessionIDs: ["session-a"]).first?.timestamp,
            "",
            "A removal holds in the files at once"
        )
        cache.waitForPendingWrites()
    }

    /// The first launch with the files moves the stores an earlier build
    /// kept in the defaults into them, and removes them from the defaults.
    func testStoresKeptInTheDefaultsMoveToTheFiles() throws {
        let suiteName = "conduit.tests.presentation-move-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionPresentationFiles-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        SessionPresentationCache(defaults: defaults).save(
            [ChatMessage(id: "row-1", role: .assistant, content: "Hello", timestamp: "2024-01-01T10:00:00Z")],
            profile: "default",
            sessionIDs: ["session-a"]
        )
        XCTAssertNil(defaults.data(forKey: "conduit.sessionPresentation.pendingTools.v1"))
        let files = SessionPresentationFiles(directory: directory)
        // Files from an earlier run of a build with them: the defaults were
        // written since, by a build from before.
        files.storeData(Data("{}".utf8), forKey: "conduit.sessionPresentation.v1")
        files.storeData(Data("{}".utf8), forKey: "conduit.sessionPresentation.pendingTools.v1")

        let storage = SessionPresentationCache.storage(movingFrom: defaults, to: files)

        XCTAssertTrue(storage === files)
        XCTAssertNil(defaults.data(forKey: "conduit.sessionPresentation.v1"), "Gone from the defaults")
        XCTAssertNil(
            files.data(forKey: "conduit.sessionPresentation.pendingTools.v1"),
            "A store the newer set doesn't hold is empty"
        )
        XCTAssertEqual(
            SessionPresentationCache(storage: storage).merge(
                [ChatMessage(id: "row-1", role: .assistant, content: "Hello", timestamp: "")],
                profile: "default",
                sessionIDs: ["session-a"]
            ).first?.timestamp,
            "2024-01-01T10:00:00Z",
            "The defaults' store replaced the older file"
        )
    }

    /// A store that can't be written to its file leaves every store in the
    /// defaults and the cache on them for that launch: nothing reads as
    /// empty, and nothing newer goes to a file the next move would replace.
    func testStoresThatCantMoveStayInTheDefaultsThatLaunch() throws {
        let suiteName = "conduit.tests.presentation-move-failed-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        SessionPresentationCache(defaults: defaults).save(
            [ChatMessage(id: "row-1", role: .assistant, content: "Hello", timestamp: "2024-01-01T10:00:00Z")],
            profile: "default",
            sessionIDs: ["session-a"]
        )
        // A file where the directory goes: nothing can be written there.
        let blocked = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionPresentationFiles-\(UUID().uuidString)")
        try Data().write(to: blocked)
        defer { try? FileManager.default.removeItem(at: blocked) }

        let storage = SessionPresentationCache.storage(movingFrom: defaults, to: SessionPresentationFiles(directory: blocked))

        XCTAssertTrue(storage === defaults)
        XCTAssertNotNil(defaults.data(forKey: "conduit.sessionPresentation.v1"), "Still in the defaults")
        XCTAssertEqual(
            SessionPresentationCache(storage: storage).merge(
                [ChatMessage(id: "row-1", role: .assistant, content: "Hello", timestamp: "")],
                profile: "default",
                sessionIDs: ["session-a"]
            ).first?.timestamp,
            "2024-01-01T10:00:00Z"
        )
    }

    /// A move cut short while it took the stores out of the defaults left
    /// the files holding what the defaults still do: the next launch
    /// finishes it and keeps the stores already taken out, which only the
    /// files hold.
    func testAMoveCutShortKeepsTheStoresAlreadyTakenOut() throws {
        let suiteName = "conduit.tests.presentation-move-cut-short-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionPresentationFiles-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = SessionPresentationFiles(directory: directory)
        SessionPresentationCache(storage: files).save(
            [ChatMessage(id: "row-1", role: .assistant, content: "Hello", timestamp: "2024-01-01T10:00:00Z")],
            profile: "default",
            sessionIDs: ["session-a"]
        )
        let tombstones = Data("{}".utf8)
        files.storeData(tombstones, forKey: "conduit.sessionPresentation.tombstones.v1")
        // The main store was taken out of the defaults; the tombstones
        // weren't yet.
        defaults.set(tombstones, forKey: "conduit.sessionPresentation.tombstones.v1")

        let storage = SessionPresentationCache.storage(movingFrom: defaults, to: files)

        XCTAssertTrue(storage === files)
        XCTAssertNil(defaults.data(forKey: "conduit.sessionPresentation.tombstones.v1"), "The move is finished")
        XCTAssertEqual(
            SessionPresentationCache(storage: storage).merge(
                [ChatMessage(id: "row-1", role: .assistant, content: "Hello", timestamp: "")],
                profile: "default",
                sessionIDs: ["session-a"]
            ).first?.timestamp,
            "2024-01-01T10:00:00Z",
            "The store only the files held is kept"
        )
    }

    /// The app's sessions store reaches disk at most once per interval while
    /// chats change, the newest memory copy landing (App Store Connect's
    /// disk writes report: 2 to 4 GB a day while replies streamed), and
    /// leaving for the background writes what waits at once.
    func testStoreWritesWaitOutTheIntervalAndTheNewestLands() throws {
        let storage = FailingPresentationStorage()
        let cache = SessionPresentationCache(storage: storage, writesAsynchronously: true, writeInterval: 60)
        let key = "conduit.sessionPresentation.v1"
        func save(_ id: String) {
            cache.save(
                [ChatMessage(id: id, role: .assistant, content: "Reply", timestamp: "2024-01-01T10:00:00Z")],
                profile: "default",
                sessionIDs: ["session-a"]
            )
        }
        func onDisk() -> String { storage.data(forKey: key).flatMap { String(data: $0, encoding: .utf8) } ?? "" }
        save("row-first")
        cache.waitForQueuedWrites()
        XCTAssertEqual(storage.writeCount(key), 1, "The first write goes at once")
        save("row-streaming")
        save("row-streamed")
        cache.waitForQueuedWrites()
        XCTAssertEqual(storage.writeCount(key), 1, "Later ones wait out the interval")
        XCTAssertTrue(onDisk().contains("row-first"))

        let landed = expectation(description: "writes landed")
        cache.notifyWhenPendingWritesLand { landed.fulfill() }
        wait(for: [landed], timeout: 5)
        XCTAssertEqual(storage.writeCount(key), 2, "Leaving for the background writes what waits, once")
        XCTAssertTrue(onDisk().contains("row-streamed"), "The newest memory copy lands")
        XCTAssertFalse(onDisk().contains("row-streaming"))
    }

    /// A running tool's start reaches disk at once, as the crash-recovery
    /// marker it is, while the sessions store keeps waiting out its
    /// interval; a record only the waiting sessions write has folded in
    /// stays on disk until that write lands (#3374's review).
    func testAToolStartGoesAtOnceAndKeepsWhatTheWaitingSessionsWriteFolded() throws {
        let storage = FailingPresentationStorage()
        let cache = SessionPresentationCache(storage: storage, writesAsynchronously: true, writeInterval: 60)
        let key = "conduit.sessionPresentation.v1"
        let toolsKey = "conduit.sessionPresentation.pendingTools.v1"
        func onDisk(_ key: String) -> String { storage.data(forKey: key).flatMap { String(data: $0, encoding: .utf8) } ?? "" }
        func save(_ id: String, _ session: String) {
            cache.save(
                [ChatMessage(id: id, role: .assistant, content: "Reply", timestamp: "2024-01-01T10:00:00Z")],
                profile: "default",
                sessionIDs: [session]
            )
        }
        func start(_ call: String) {
            cache.recordPendingToolStart(
                ChatMessage(
                    id: "pending-\(call)", role: .tool, content: "", timestamp: "now",
                    tool: ToolActivity(id: call, name: "terminal", input: "pwd", output: nil, status: .running)
                ),
                profile: "default",
                sessionIDs: ["session-b"]
            )
        }
        save("row-first", "session-a")
        cache.waitForQueuedWrites()
        save("row-waiting", "session-a")
        cache.waitForQueuedWrites()
        XCTAssertEqual(storage.writeCount(key), 1, "The sessions write waits out its interval")

        start("call-1")
        cache.waitForQueuedWrites()
        XCTAssertTrue(onDisk(toolsKey).contains("call-1"), "A start goes at once")
        // The save folds call-1 into the sessions store, whose write waits.
        save("row-b", "session-b")
        start("call-2")
        cache.waitForQueuedWrites()
        XCTAssertEqual(storage.writeCount(key), 1, "The sessions store keeps its pacing")
        XCTAssertTrue(onDisk(toolsKey).contains("call-2"), "A second start goes at once too")
        XCTAssertTrue(onDisk(toolsKey).contains("call-1"), "Kept until the sessions write holding it lands")

        let landed = expectation(description: "writes landed")
        cache.notifyWhenPendingWritesLand { landed.fulfill() }
        wait(for: [landed], timeout: 5)
        XCTAssertTrue(onDisk(key).contains("row-b"))
        XCTAssertTrue(onDisk(key).contains("call-1"), "The sessions store holds the folded tool")
        XCTAssertFalse(onDisk(toolsKey).contains("call-1"), "Then the side record goes")
    }

    /// A start reaches disk even when a save folds it in before its write
    /// runs, and a call re-issued under a new row replaces its old record
    /// on disk too (#3374's reviews).
    func testAToolStartFoldedAtOnceOrReissuedReachesDiskOnce() throws {
        let storage = FailingPresentationStorage()
        let cache = SessionPresentationCache(storage: storage, writesAsynchronously: true, writeInterval: 60)
        let toolsKey = "conduit.sessionPresentation.pendingTools.v1"
        func onDisk() -> String { storage.data(forKey: toolsKey).flatMap { String(data: $0, encoding: .utf8) } ?? "" }
        func save(_ id: String, _ session: String) {
            cache.save(
                [ChatMessage(id: id, role: .assistant, content: "Reply", timestamp: "2024-01-01T10:00:00Z")],
                profile: "default",
                sessionIDs: [session]
            )
        }
        func start(_ row: String, _ call: String, _ session: String) {
            cache.recordPendingToolStart(
                ChatMessage(
                    id: row, role: .tool, content: "", timestamp: "now",
                    tool: ToolActivity(id: call, name: "terminal", input: "pwd", output: nil, status: .running)
                ),
                profile: "default",
                sessionIDs: [session]
            )
        }
        save("row-first", "session-a")
        cache.waitForQueuedWrites()
        save("row-waiting", "session-a")

        // Folded by the save before its write may have run.
        start("pending-folded", "call-folded", "session-b")
        save("row-b", "session-b")
        cache.waitForQueuedWrites()
        XCTAssertTrue(onDisk().contains("pending-folded"), "The start reached disk")

        start("pending-old", "call-1", "session-c")
        cache.waitForQueuedWrites()
        XCTAssertTrue(onDisk().contains("pending-old"))
        start("pending-new", "call-1", "session-c")
        cache.waitForQueuedWrites()
        XCTAssertTrue(onDisk().contains("pending-new"))
        XCTAssertFalse(onDisk().contains("pending-old"), "The re-issued call's old record is gone from disk too")
    }

    /// The same start twice while a sessions write waits merges to the
    /// bytes already on disk, so the second isn't written (#3385's review).
    func testTheSameToolStartTwiceIsWrittenOnce() throws {
        let storage = FailingPresentationStorage()
        let cache = SessionPresentationCache(storage: storage, writesAsynchronously: true, writeInterval: 60)
        let toolsKey = "conduit.sessionPresentation.pendingTools.v1"
        func save(_ id: String) {
            cache.save(
                [ChatMessage(id: id, role: .assistant, content: "Reply", timestamp: "2024-01-01T10:00:00Z")],
                profile: "default",
                sessionIDs: ["session-a"]
            )
        }
        func start() {
            cache.recordPendingToolStart(
                ChatMessage(
                    id: "pending-1", role: .tool, content: "", timestamp: "now",
                    tool: ToolActivity(id: "call-1", name: "terminal", input: "pwd", output: nil, status: .running)
                ),
                profile: "default",
                sessionIDs: ["session-b"]
            )
        }
        save("row-first")
        cache.waitForQueuedWrites()
        save("row-waiting")
        start()
        cache.waitForQueuedWrites()
        let writes = storage.writeCount(toolsKey)
        XCTAssertGreaterThan(writes, 0, "The first start went at once")
        start()
        cache.waitForQueuedWrites()
        XCTAssertEqual(storage.writeCount(toolsKey), writes, "The same bytes weren't written again")
        XCTAssertTrue(storage.data(forKey: toolsKey).flatMap { String(data: $0, encoding: .utf8) }?.contains("pending-1") ?? false)
    }

    /// A store whose bytes haven't changed since its last write isn't
    /// written again.
    func testAStoreWithTheSameBytesIsntWrittenAgain() throws {
        let storage = FailingPresentationStorage()
        // A fixed clock, so the second save stamps the same time.
        let cache = SessionPresentationCache(storage: storage, now: { Date(timeIntervalSince1970: 1_000) }, writesAsynchronously: true)
        let rows = [ChatMessage(id: "row-1", role: .assistant, content: "Same", timestamp: "2024-01-01T10:00:00Z")]
        cache.save(rows, profile: "default", sessionIDs: ["session-a"])
        cache.waitForPendingWrites()
        cache.save(rows, profile: "default", sessionIDs: ["session-a"])
        cache.waitForPendingWrites()
        XCTAssertEqual(storage.writeCount("conduit.sessionPresentation.v1"), 1)
    }

    /// A store write that doesn't land (a full disk) keeps a delete's
    /// tombstone: the store on disk still holds the deleted chat, and the
    /// tombstone keeps it from coming back on the next launch.
    func testADeleteHoldsWhileTheStoreCantBeWritten() throws {
        let storage = FailingPresentationStorage()
        let cache = SessionPresentationCache(storage: storage, writesAsynchronously: true)
        cache.save(
            [ChatMessage(id: "row-1", role: .assistant, content: "Kept", timestamp: "2024-01-01T10:00:00Z")],
            profile: "default",
            sessionIDs: ["session-a"]
        )
        cache.save(
            [ChatMessage(id: "row-3", role: .assistant, content: "Doomed", timestamp: "2024-01-03T10:00:00Z")],
            profile: "default",
            sessionIDs: ["session-c"]
        )
        cache.waitForPendingWrites()
        storage.failsStoreWrites = true

        cache.removeSessions(profile: "default", sessionIDs: ["session-c"])
        let settled = expectation(description: "writes settled")
        cache.notifyWhenPendingWritesLand { settled.fulfill() }
        wait(for: [settled], timeout: 5)

        XCTAssertNotNil(storage.data(forKey: "conduit.sessionPresentation.tombstones.v1"), "The tombstone stays")
        XCTAssertEqual(
            SessionPresentationCache(storage: storage).merge(
                [ChatMessage(id: "row-3", role: .assistant, content: "Doomed", timestamp: "")],
                profile: "default",
                sessionIDs: ["session-c"]
            ).first?.timestamp,
            "",
            "The next launch doesn't bring the deleted chat back"
        )
    }

    /// Tombstones whose write didn't land (a full disk) are written again
    /// once a store write lands: from then a kill no longer loses the
    /// delete, even while the other store still holds the deleted chat.
    func testTombstonesThatDidntLandAreWrittenAgain() throws {
        let storage = FailingPresentationStorage()
        let cache = SessionPresentationCache(storage: storage, writesAsynchronously: true)
        cache.save(
            [ChatMessage(id: "row-3", role: .assistant, content: "Doomed", timestamp: "2024-01-03T10:00:00Z")],
            profile: "default",
            sessionIDs: ["session-c"]
        )
        // The deleted chat's running tool changes the pending tools store
        // on removal (bytes unchanged since the last write aren't written
        // again, and count as landed), and another chat's keeps it from
        // emptying, so the removal's write to it needs the disk too (an
        // empty store is removed, which always lands).
        for (call, session) in [("call-1", "session-b"), ("call-2", "session-c")] {
            cache.recordPendingToolStart(
                ChatMessage(
                    id: "pending-\(call)", role: .tool, content: "", timestamp: "now",
                    tool: ToolActivity(id: call, name: "terminal", input: "pwd", output: nil, status: .running)
                ),
                profile: "default",
                sessionIDs: [session]
            )
        }
        cache.waitForPendingWrites()
        storage.failsStoreWrites = true
        storage.failsTombstoneWrites = true

        cache.removeSessions(profile: "default", sessionIDs: ["session-c"])
        let failed = expectation(description: "the full disk's writes settled")
        cache.notifyWhenPendingWritesLand { failed.fulfill() }
        wait(for: [failed], timeout: 5)
        XCTAssertNil(storage.data(forKey: FailingPresentationStorage.tombstonesKey), "Nothing landed")

        // The pending tools store still can't be written, so its removal
        // stays unlanded when the flush below retries it.
        storage.failsPendingToolsWrites = true
        storage.failsStoreWrites = false
        storage.failsTombstoneWrites = false
        cache.save(
            [ChatMessage(id: "row-1", role: .assistant, content: "Later", timestamp: "2024-01-04T10:00:00Z")],
            profile: "default",
            sessionIDs: ["session-a"]
        )
        let landed = expectation(description: "a store write landed")
        cache.notifyWhenPendingWritesLand { landed.fulfill() }
        wait(for: [landed], timeout: 5)

        XCTAssertNotNil(storage.data(forKey: FailingPresentationStorage.tombstonesKey), "Written again")
    }

    /// A save reuses a row's record only while the row is as it was saved:
    /// a row whose text changed is fingerprinted again, so what's restored
    /// later belongs to its new text.
    func testASavedRowThatChangesIsSavedAgain() throws {
        let suiteName = "conduit.tests.presentation-records-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let cache = SessionPresentationCache(defaults: defaults)
        func save(_ content: String, _ timestamp: String) {
            cache.save(
                [ChatMessage(id: "row-1", role: .assistant, content: content, timestamp: timestamp)],
                profile: "default",
                sessionIDs: ["session-a"]
            )
        }
        func restoredTimestamp(_ content: String) -> String? {
            SessionPresentationCache(defaults: defaults).merge(
                [ChatMessage(id: "row-1", role: .assistant, content: content, timestamp: "")],
                profile: "default",
                sessionIDs: ["session-a"]
            ).first?.timestamp
        }

        save("Hel", "2024-01-01T10:00:00Z")
        save("Hel", "2024-01-01T10:00:00Z")
        XCTAssertEqual(restoredTimestamp("Hel"), "2024-01-01T10:00:00Z")

        save("Hello, all done", "2024-01-01T10:00:05Z")
        XCTAssertEqual(restoredTimestamp("Hello, all done"), "2024-01-01T10:00:05Z", "The streamed row's new text and time")
    }

    /// A saved row takes its kept presentation from the first cached row
    /// that matches it by id or by content, whichever comes first: here
    /// the content match, ahead of the row with its id.
    func testASavedRowKeepsTheEarliestMatchingRowsPresentation() throws {
        let suiteName = "conduit.tests.presentation-first-match-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let cache = SessionPresentationCache(defaults: defaults)
        cache.save(
            [
                ChatMessage(id: "old", role: .assistant, content: "Same words", timestamp: "2024-01-01T10:00:00Z"),
                ChatMessage(id: "new", role: .assistant, content: "Other words", timestamp: "2024-01-01T10:00:09Z")
            ],
            profile: "default",
            sessionIDs: ["session-a"]
        )
        cache.save(
            [ChatMessage(id: "new", role: .assistant, content: "Same words", timestamp: "")],
            profile: "default",
            sessionIDs: ["session-a"]
        )

        let restored = SessionPresentationCache(defaults: defaults).merge(
            [ChatMessage(id: "new", role: .assistant, content: "Same words", timestamp: "")],
            profile: "default",
            sessionIDs: ["session-a"]
        )
        XCTAssertEqual(restored.map(\.timestamp), ["2024-01-01T10:00:00Z"])
    }

    /// The chats are written in key order, in both stores the move out of
    /// UserDefaults compares byte for byte, so the same chats always write
    /// the same bytes, whatever order they were saved in.
    func testChatsAreWrittenInKeyOrder() throws {
        let suiteName = "conduit.tests.presentation-key-order-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let cache = SessionPresentationCache(defaults: defaults)
        let chats = (10...21).map { "chat-\($0)" }
        for sessionID in chats.reversed() {
            cache.save(
                [ChatMessage(id: "row-\(sessionID)", role: .user, content: sessionID, timestamp: "2024-01-01T10:00:00Z")],
                profile: "default",
                sessionIDs: [sessionID]
            )
        }
        let stored = String(decoding: try XCTUnwrap(defaults.data(forKey: "conduit.sessionPresentation.v1")), as: UTF8.self)
        let positions = try chats.map { sessionID in
            try XCTUnwrap(stored.range(of: "\"default|\(sessionID)\":")?.lowerBound, sessionID)
        }
        XCTAssertEqual(positions, positions.sorted(), "Chats in key order")

        for sessionID in chats.reversed() {
            cache.recordPendingToolStart(
                ChatMessage(
                    id: "tool-\(sessionID)", role: .tool, content: "", timestamp: "now",
                    tool: ToolActivity(id: "call-\(sessionID)", name: "terminal", input: "pwd", output: nil, status: .running)
                ),
                profile: "default",
                sessionIDs: [sessionID]
            )
        }
        let pendingTools = String(
            decoding: try XCTUnwrap(defaults.data(forKey: "conduit.sessionPresentation.pendingTools.v1")),
            as: UTF8.self
        )
        let pendingPositions = try chats.map { sessionID in
            try XCTUnwrap(pendingTools.range(of: "\"default|\(sessionID)\":")?.lowerBound, sessionID)
        }
        XCTAssertEqual(pendingPositions, pendingPositions.sorted(), "Pending tools in key order")
    }

    /// The suspend path must not block the main thread on the write queue
    /// (a UserDefaults write there can wait on SwiftUI's lock, which the
    /// main thread holds during a view update: a watchdog-killed deadlock).
    /// It is told on the main queue once the writes queued before it land.
    func testPendingWriteNotificationArrivesOnMainAfterQueuedWrites() throws {
        let suiteName = "conduit.tests.presentation-notify-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let cache = SessionPresentationCache(defaults: defaults, writesAsynchronously: true)
        cache.save(
            [ChatMessage(id: "row-1", role: .assistant, content: "Hello", timestamp: "2024-01-01T10:00:00Z")],
            profile: "default",
            sessionIDs: ["session-a"]
        )
        let landed = expectation(description: "queued writes landed")
        cache.notifyWhenPendingWritesLand {
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertNotNil(defaults.data(forKey: "conduit.sessionPresentation.v1"))
            landed.fulfill()
        }
        wait(for: [landed], timeout: 5)
    }

    /// Synchronous instances reuse their decoded store only while the bytes
    /// on disk are the ones they read or wrote, so another writer's change
    /// is still seen.
    func testSynchronousCacheSeesAnotherInstancesWrite() throws {
        let suiteName = "conduit.tests.presentation-sync-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let first = SessionPresentationCache(defaults: defaults)
        let second = SessionPresentationCache(defaults: defaults)
        let gatewayRow = [ChatMessage(id: "row-1", role: .assistant, content: "Hello", timestamp: "")]

        first.save(
            [ChatMessage(id: "row-1", role: .assistant, content: "Hello", timestamp: "2024-01-01T10:00:00Z")],
            profile: "default",
            sessionIDs: ["session-a"]
        )
        XCTAssertEqual(
            first.merge(gatewayRow, profile: "default", sessionIDs: ["session-a"]).first?.timestamp,
            "2024-01-01T10:00:00Z"
        )

        second.clear(profile: "default")
        XCTAssertEqual(
            first.merge(gatewayRow, profile: "default", sessionIDs: ["session-a"]).first?.timestamp,
            ""
        )
    }

    /// A save re-encodes only the rows that changed (#1730); the store it
    /// writes must still read back whole, for every chat, as a fresh
    /// instance reads it at launch.
    func testStreamingSavesWriteAStoreAnotherInstanceReadsWhole() throws {
        let suiteName = "conduit.tests.presentation-rows-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let writer = SessionPresentationCache(defaults: defaults)
        let quietChat = #"quiet "chat"/1"#
        writer.save(
            [ChatMessage(id: "q-1", role: .user, content: "Hi", timestamp: "2024-01-01T09:00:00Z")],
            profile: "default",
            sessionIDs: [quietChat]
        )
        var streamed = [
            ChatMessage(id: "s-1", role: .user, content: "Tell me", timestamp: "2024-01-01T10:00:00Z"),
            ChatMessage(id: "s-2", role: .assistant, content: "Once", timestamp: "2024-01-01T10:00:01Z")
        ]
        for word in ["upon", "a", "time"] {
            streamed[1].content += " " + word
            writer.save(streamed, profile: "default", sessionIDs: ["streaming"])
        }
        streamed.append(ChatMessage(id: "s-3", role: .user, content: "More", timestamp: "2024-01-01T10:00:09Z"))
        writer.save(streamed, profile: "default", sessionIDs: ["streaming"])

        let stored = try XCTUnwrap(defaults.data(forKey: "conduit.sessionPresentation.v1"))
        let sessions = try XCTUnwrap(JSONSerialization.jsonObject(with: stored) as? [String: [String: Any]])
        XCTAssertEqual(Set(sessions.keys), ["default|" + quietChat, "default|streaming"])
        XCTAssertEqual((sessions["default|streaming"]?["messages"] as? [Any])?.count, 3)

        let reader = SessionPresentationCache(defaults: defaults)
        let gatewayStream = streamed.map {
            ChatMessage(id: $0.id, role: $0.role, content: $0.content, timestamp: "")
        }
        XCTAssertEqual(
            reader.merge(gatewayStream, profile: "default", sessionIDs: ["streaming"]).map(\.timestamp),
            ["2024-01-01T10:00:00Z", "2024-01-01T10:00:01Z", "2024-01-01T10:00:09Z"]
        )
        XCTAssertEqual(
            reader.merge(
                [ChatMessage(id: "q-1", role: .user, content: "Hi", timestamp: "")],
                profile: "default",
                sessionIDs: [quietChat]
            ).map(\.timestamp),
            ["2024-01-01T09:00:00Z"]
        )
    }
}

/// Test-scope clock whose value only moves when a test advances it. Gives
/// multi-write alias scenarios strictly increasing, deterministic
/// CachedSession.updatedAt ordering without wall-clock dependence.
final class DeterministicClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 1_000_000

    func currentValue() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return Date(timeIntervalSince1970: value)
    }

    func advance() {
        lock.lock()
        defer { lock.unlock() }
        value += 10
    }
}

/// A presentation store whose writes can be made to fail, as a full disk
/// fails a file's: the stores', and on their own the tombstones'.
private final class FailingPresentationStorage: SessionPresentationStorage {
    static let tombstonesKey = "conduit.sessionPresentation.tombstones.v1"
    private let lock = NSLock()
    private var stored: [String: Data] = [:]
    private var failing = false
    private var failingTombstones = false
    private var failingPendingTools = false

    var failsPendingToolsWrites: Bool {
        get { lock.withLock { failingPendingTools } }
        set { lock.withLock { failingPendingTools = newValue } }
    }

    var failsStoreWrites: Bool {
        get { lock.withLock { failing } }
        set { lock.withLock { failing = newValue } }
    }

    var failsTombstoneWrites: Bool {
        get { lock.withLock { failingTombstones } }
        set { lock.withLock { failingTombstones = newValue } }
    }

    func data(forKey key: String) -> Data? {
        lock.withLock { stored[key] }
    }

    private var writes: [String: Int] = [:]

    /// How many times `key` was written.
    func writeCount(_ key: String) -> Int {
        lock.withLock { writes[key] ?? 0 }
    }

    func storeData(_ data: Data, forKey key: String) -> Bool {
        lock.withLock {
            guard key == Self.tombstonesKey ? !failingTombstones : !failing else { return false }
            guard key != "conduit.sessionPresentation.pendingTools.v1" || !failingPendingTools else { return false }
            stored[key] = data
            writes[key, default: 0] += 1
            return true
        }
    }

    func removeObject(forKey key: String) {
        lock.withLock { stored[key] = nil }
    }
}
