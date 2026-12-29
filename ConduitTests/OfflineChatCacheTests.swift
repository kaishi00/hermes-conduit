import XCTest
import Combine
import UIKit
@testable import Conduit

/// Read-only offline chat copy (#99): what is stored, how it is protected,
/// when it is shown, when it is replaced, and that it never becomes evidence
/// for any live decision.
@MainActor
final class OfflineChatCacheTests: XCTestCase {
    // MARK: - Store

    func testRecordKeepsNewestPageOfDisplayRowsOnly() throws {
        let store = makeStore()
        let dashboard = UUID()
        let count = OfflineChatCacheStore.maxMessagesPerTranscript + 10
        var rows = (0..<count).map { index in
            ChatMessage(id: "m\(index)", role: index.isMultiple(of: 2) ? .user : .assistant, content: "row \(index)", timestamp: "\(index)")
        }
        rows.append(ChatMessage(id: "approval", role: .approval, content: "Approve?", timestamp: "200"))
        rows.append(ChatMessage(id: "clarify", role: .clarify, content: "Which?", timestamp: "201"))
        rows.append(ChatMessage(id: "partial", role: .partial, content: "stream", timestamp: "202"))

        store.record(
            dashboardID: dashboard,
            profile: "default",
            sessionID: "stored-a",
            title: "A",
            messages: rows,
            sessions: [session("stored-a"), session("cron-1", source: .cron)]
        )

        let snapshot = try XCTUnwrap(store.load(dashboardID: dashboard, profile: "default"))
        XCTAssertNotNil(snapshot.transcript(for: "stored-a"))
        let transcript = try XCTUnwrap(store.loadTranscript("stored-a", dashboardID: dashboard, profile: "default"))
        XCTAssertEqual(transcript.messages.count, OfflineChatCacheStore.maxMessagesPerTranscript)
        XCTAssertEqual(transcript.messages.first?.id, "m10")
        XCTAssertEqual(transcript.messages.last?.id, "m\(count - 1)")
        XCTAssertFalse(transcript.messages.contains { [.approval, .clarify, .partial].contains($0.role) },
                       "Interactive decision cards and streaming partials are never stored")
        XCTAssertEqual(snapshot.lastSessionID, "stored-a")
        XCTAssertEqual(snapshot.sessions.map(\.id), ["stored-a"], "Cron rows stay out of the saved session list")
    }

    /// A conversation outside the newest `maxSessions` catalog rows still gets a saved
    /// row: without it the copy would show its transcript with no sidebar row
    /// to highlight or reopen it from.
    func testRecordedConversationKeepsItsRowPastTheSessionCap() throws {
        let store = makeStore()
        let dashboard = UUID()
        let catalog = (0..<(OfflineChatCacheStore.maxSessions + 10)).map { session("s\($0)") }
        let old = "s\(OfflineChatCacheStore.maxSessions + 5)"

        store.record(
            dashboardID: dashboard,
            profile: "default",
            sessionID: old,
            title: "Old",
            messages: [ChatMessage(id: "m", role: .user, content: "hi", timestamp: "1")],
            sessions: catalog
        )

        let snapshot = try XCTUnwrap(store.load(dashboardID: dashboard, profile: "default"))
        XCTAssertEqual(snapshot.sessions.count, OfflineChatCacheStore.maxSessions)
        XCTAssertEqual(snapshot.sessions.last?.id, old)
        XCTAssertEqual(snapshot.sessions.first?.id, "s0")
        XCTAssertNotNil(snapshot.transcript(for: old))
        XCTAssertTrue(snapshot.sessions.contains { $0.id == snapshot.lastSessionID })
    }

    /// CodeRabbit on #229: recording s65 then s0 must not drop s65's row —
    /// every retained transcript keeps its saved row.
    func testEveryRetainedTranscriptKeepsItsRowPastTheSessionCap() throws {
        let store = makeStore()
        let dashboard = UUID()
        let catalog = (0..<(OfflineChatCacheStore.maxSessions + 10)).map { session("s\($0)") }
        let row = [ChatMessage(id: "m", role: .user, content: "hi", timestamp: "1")]

        // Two rows past the cap, recorded newest last.
        let late = "s\(OfflineChatCacheStore.maxSessions + 5)"
        let earlier = "s\(OfflineChatCacheStore.maxSessions + 2)"
        for id in [late, earlier, "s0"] {
            store.record(dashboardID: dashboard, profile: "default", sessionID: id, title: id, messages: row, sessions: catalog)
        }

        let snapshot = try XCTUnwrap(store.load(dashboardID: dashboard, profile: "default"))
        XCTAssertEqual(snapshot.sessions.count, OfflineChatCacheStore.maxSessions)
        for transcript in snapshot.transcripts {
            XCTAssertTrue(snapshot.sessions.contains { $0.id == transcript.sessionID },
                          "\(transcript.sessionID) lost its saved row")
        }
        XCTAssertEqual(snapshot.transcripts.map(\.sessionID), ["s0", earlier, late])
        // Catalog order is kept: the reserved rows sit after the newest ones.
        XCTAssertEqual(snapshot.sessions.first?.id, "s0")
        XCTAssertEqual(Array(snapshot.sessions.suffix(2).map(\.id)), [earlier, late])
    }

    /// A retained transcript whose conversation the live catalog no longer
    /// lists (but the previous saved list did) keeps its saved row.
    func testRetainedTranscriptKeepsItsRowFromThePreviousSavedList() throws {
        let store = makeStore()
        let dashboard = UUID()
        let row = [ChatMessage(id: "m", role: .user, content: "hi", timestamp: "1")]
        store.record(dashboardID: dashboard, profile: "default", sessionID: "gone", title: "Gone",
                     messages: row, sessions: [session("gone"), session("a")])

        store.record(dashboardID: dashboard, profile: "default", sessionID: "a", title: "A",
                     messages: row, sessions: [session("a"), session("b")])

        let snapshot = try XCTUnwrap(store.load(dashboardID: dashboard, profile: "default"))
        XCTAssertEqual(snapshot.transcripts.map(\.sessionID), ["a", "gone"])
        XCTAssertEqual(snapshot.sessions.map(\.id), ["a", "b", "gone"])
    }

    func testRecordedConversationPastTheCapIsResolvedFromItsAlias() throws {
        let store = makeStore()
        let dashboard = UUID()
        var catalog = (0..<(OfflineChatCacheStore.maxSessions + 2)).map { session("s\($0)") }
        catalog[OfflineChatCacheStore.maxSessions + 1] = {
            var row = session("runtime-late")
            row.storedSessionId = "stored-late"
            return row
        }()

        store.record(
            dashboardID: dashboard,
            profile: "default",
            sessionID: nil,
            identities: ["runtime-late"],
            title: "Late",
            messages: [ChatMessage(id: "m", role: .user, content: "hi", timestamp: "1")],
            sessions: catalog
        )

        let snapshot = try XCTUnwrap(store.load(dashboardID: dashboard, profile: "default"))
        XCTAssertEqual(snapshot.lastSessionID, "stored-late")
        XCTAssertTrue(snapshot.sessions.contains { $0.id == "stored-late" })
    }

    func testRecentTranscriptsAreBoundedMostRecentFirst() throws {
        let store = makeStore()
        let dashboard = UUID()
        let count = OfflineChatCacheStore.maxTranscripts + 2
        for index in 0..<count {
            store.record(
                dashboardID: dashboard,
                profile: "default",
                sessionID: "s\(index)",
                title: "S\(index)",
                messages: [ChatMessage(id: "m", role: .user, content: "hi", timestamp: "1")],
                sessions: []
            )
        }
        // Reopening an older one moves it to the front.
        store.record(
            dashboardID: dashboard,
            profile: "default",
            sessionID: "s3",
            title: "S3",
            messages: [ChatMessage(id: "m", role: .user, content: "again", timestamp: "2")],
            sessions: []
        )
        let snapshot = try XCTUnwrap(store.load(dashboardID: dashboard, profile: "default"))
        let newest = (2..<count).reversed().filter { $0 != 3 }.map { "s\($0)" }
        XCTAssertEqual(snapshot.transcripts.map(\.sessionID), ["s3"] + newest)
        XCTAssertEqual(store.loadTranscript("s3", dashboardID: dashboard, profile: "default")?.messages.map(\.content), ["again"])
        // The two oldest went, rows and all.
        XCTAssertNil(store.loadTranscript("s0", dashboardID: dashboard, profile: "default"))
        XCTAssertNil(store.loadTranscript("s1", dashboardID: dashboard, profile: "default"))
    }

    /// Copies are kept while their files fit the scope's budget (#1525):
    /// the oldest go first, and the newest stays whatever its size.
    func testCopiesStayWithinTheScopeBudget() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("OfflineChatCacheTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = OfflineChatCacheStore(directory: directory, scopeBytes: 6_000)
        let dashboard = UUID()
        let words = String(repeating: "word ", count: 400)
        for index in 0..<4 {
            store.record(
                dashboardID: dashboard,
                profile: "default",
                sessionID: "s\(index)",
                title: "S\(index)",
                messages: [ChatMessage(id: "m", role: .user, content: words, timestamp: "1")],
                sessions: []
            )
        }
        let snapshot = try XCTUnwrap(store.load(dashboardID: dashboard, profile: "default"))
        let kept = snapshot.transcripts.map(\.sessionID)
        XCTAssertEqual(kept.first, "s3")
        XCTAssertLessThan(kept.count, 4, "The oldest copies left to fit the budget")
        XCTAssertLessThanOrEqual(snapshot.transcripts.compactMap(\.bytes).reduce(0, +), 6_000)
        XCTAssertNil(store.loadTranscript("s0", dashboardID: dashboard, profile: "default"))

        let huge = OfflineChatCacheStore(directory: directory, scopeBytes: 10)
        huge.record(
            dashboardID: dashboard,
            profile: "work",
            sessionID: "big",
            title: "Big",
            messages: [ChatMessage(id: "m", role: .user, content: words, timestamp: "1")],
            sessions: []
        )
        XCTAssertEqual(huge.load(dashboardID: dashboard, profile: "work")?.transcripts.map(\.sessionID), ["big"])
    }

    /// The history page's raw rows (#1525) round-trip by the id they were
    /// read by, go with their chat, and are bounded like the copies.
    func testHeldRowsRoundTripAndGoWithTheirChat() throws {
        let store = makeStore()
        let dashboard = UUID()
        let url = store.heldRowsFileURL("s1", dashboardID: dashboard, profile: "default")
        let rows: [Any] = [
            ["id": 1, "role": "user", "content": "hi"] as [String: Any],
            ["id": 2, "role": "assistant", "content": "hello"] as [String: Any],
        ]
        OfflineChatCacheStore.writeHeldRows(HistoryPage.HeldRows(sessionID: "s1", digests: ["a", "b"], rows: rows), to: url)

        let held = try XCTUnwrap(OfflineChatCacheStore.loadHeldRows(at: url, sessionID: "s1"))
        XCTAssertEqual(held.digests, ["a", "b"])
        XCTAssertEqual((held.byDigest["b"] as? [String: Any])?["content"] as? String, "hello")
        XCTAssertNil(OfflineChatCacheStore.loadHeldRows(at: url, sessionID: "other"))
        XCTAssertNotEqual(url, store.heldRowsFileURL("s1", dashboardID: dashboard, profile: "work"))

        let removals = store.removals
        store.removeTranscripts(sessionIDs: ["s1"], dashboardID: dashboard, profile: "default")
        XCTAssertNil(OfflineChatCacheStore.loadHeldRows(at: url, sessionID: "s1"))
        XCTAssertNotEqual(store.removals, removals, "A read in flight across the delete keeps nothing")
    }

    func testADeletedProfileTakesOnlyItsHeldRows() {
        let store = makeStore()
        let dashboard = UUID()
        let bot = store.heldRowsFileURL("s1", dashboardID: dashboard, profile: "bot")
        let botLonger = store.heldRowsFileURL("s1", dashboardID: dashboard, profile: "bot2")
        let other = store.heldRowsFileURL("s1", dashboardID: UUID(), profile: "bot")
        for url in [bot, botLonger, other] {
            OfflineChatCacheStore.writeHeldRows(HistoryPage.HeldRows(sessionID: "s1", digests: ["a"], rows: [["id": 1]]), to: url)
        }
        let removals = store.removals
        store.removeHeldRows(dashboardID: dashboard, profile: "bot")
        XCTAssertNil(OfflineChatCacheStore.loadHeldRows(at: bot, sessionID: "s1"))
        XCTAssertNotNil(OfflineChatCacheStore.loadHeldRows(at: botLonger, sessionID: "s1"))
        XCTAssertNotNil(OfflineChatCacheStore.loadHeldRows(at: other, sessionID: "s1"))
        XCTAssertNotEqual(store.removals, removals, "A read in flight across the delete keeps nothing")
    }

    func testHeldRowsKeepTheNewestChats() throws {
        let store = makeStore()
        let dashboard = UUID()
        let count = OfflineChatCacheStore.maxTranscripts + 2
        for index in 0..<count {
            let url = store.heldRowsFileURL("s\(index)", dashboardID: dashboard, profile: "default")
            OfflineChatCacheStore.writeHeldRows(
                HistoryPage.HeldRows(sessionID: "s\(index)", digests: ["d"], rows: [["id": index]]),
                to: url
            )
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: TimeInterval(1_000 + index))],
                ofItemAtPath: url.path
            )
        }
        // The next write prunes against the dates just set.
        let last = store.heldRowsFileURL("s\(count - 1)", dashboardID: dashboard, profile: "default")
        OfflineChatCacheStore.writeHeldRows(HistoryPage.HeldRows(sessionID: "s\(count - 1)", digests: ["d"], rows: [["id": 0]]), to: last)
        for gone in 0..<2 {
            let url = store.heldRowsFileURL("s\(gone)", dashboardID: dashboard, profile: "default")
            XCTAssertNil(OfflineChatCacheStore.loadHeldRows(at: url, sessionID: "s\(gone)"))
        }
        let kept = store.heldRowsFileURL("s2", dashboardID: dashboard, profile: "default")
        XCTAssertNotNil(OfflineChatCacheStore.loadHeldRows(at: kept, sessionID: "s2"))
    }

    func testScopesAreIsolatedAndDashboardRemovalOnlyWipesThatDashboard() {
        let store = makeStore()
        let first = UUID()
        let second = UUID()
        let row = [ChatMessage(id: "m", role: .user, content: "hi", timestamp: "1")]
        store.record(dashboardID: first, profile: "default", sessionID: "a", title: "A", messages: row, sessions: [])
        store.record(dashboardID: first, profile: "work", sessionID: "w", title: "W", messages: row, sessions: [])
        store.record(dashboardID: second, profile: "default", sessionID: "b", title: "B", messages: row, sessions: [])

        XCTAssertEqual(store.load(dashboardID: first, profile: "work")?.lastSessionID, "w")
        XCTAssertNil(store.load(dashboardID: second, profile: "work"))

        store.removeDashboard(first)
        XCTAssertNil(store.load(dashboardID: first, profile: "default"))
        XCTAssertNil(store.load(dashboardID: first, profile: "work"))
        XCTAssertNil(store.loadTranscript("a", dashboardID: first, profile: "default"), "Its chats' rows go with it")
        XCTAssertNotNil(store.loadTranscript("b", dashboardID: second, profile: "default"))
        XCTAssertEqual(store.load(dashboardID: second, profile: "default")?.lastSessionID, "b")

        store.removeAll()
        XCTAssertNil(store.load(dashboardID: second, profile: "default"))
    }

    func testCacheFilesAreProtectedAndExcludedFromBackup() throws {
        let store = makeStore()
        let dashboard = UUID()
        store.record(
            dashboardID: dashboard,
            profile: "default",
            sessionID: "a",
            title: "A",
            messages: [ChatMessage(id: "m", role: .user, content: "hi", timestamp: "1")],
            sessions: []
        )
        XCTAssertTrue(OfflineChatCacheStore.writeOptions.contains(.completeFileProtectionUntilFirstUserAuthentication))
        let file = store.fileURL(dashboardID: dashboard, profile: "default")
        // The index and the chat's own rows alike.
        for written in [file, store.transcriptFileURL("a", dashboardID: dashboard, profile: "default")] {
            let attributes = try FileManager.default.attributesOfItem(atPath: written.path)
            // The Simulator does not implement Data Protection and reports no
            // class; on a device the written class must be at least as strong.
            if let protection = attributes[.protectionKey] as? FileProtectionType {
                XCTAssertTrue(
                    [.complete, .completeUntilFirstUserAuthentication].contains(protection),
                    "Offline chat files must be at least complete-until-first-auth protected, got \(protection)"
                )
            }
        }
        let values = try file.deletingLastPathComponent().resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    /// The index lists the saved chats without their rows, so a launch
    /// reads only the chat it shows, and recording one chat leaves the
    /// others' files alone.
    func testEachSavedChatsRowsAreInAFileOfTheirOwn() throws {
        let store = makeStore()
        let dashboard = UUID()
        store.record(dashboardID: dashboard, profile: "default", sessionID: "a", title: "A",
                     messages: [ChatMessage(id: "m", role: .user, content: "First chat's row", timestamp: "1")], sessions: [])
        let first = store.transcriptFileURL("a", dashboardID: dashboard, profile: "default")
        let firstData = try Data(contentsOf: first)

        store.record(dashboardID: dashboard, profile: "default", sessionID: "b", title: "B",
                     messages: [ChatMessage(id: "m", role: .user, content: "Second chat's row", timestamp: "2")], sessions: [])

        let index = try String(contentsOf: store.fileURL(dashboardID: dashboard, profile: "default"), encoding: .utf8)
        XCTAssertFalse(index.contains("chat's row"), "No rows in the index")
        XCTAssertEqual(try Data(contentsOf: first), firstData, "Recording B leaves A's file as it was")
        XCTAssertEqual(store.load(dashboardID: dashboard, profile: "default")?.transcripts.map(\.title), ["B", "A"])
        XCTAssertEqual(store.loadTranscript("a", dashboardID: dashboard, profile: "default")?.messages.map(\.content), ["First chat's row"])
        XCTAssertEqual(store.loadTranscript("b", dashboardID: dashboard, profile: "default")?.messages.map(\.content), ["Second chat's row"])
        XCTAssertNil(store.loadTranscript("c", dashboardID: dashboard, profile: "default"))
    }

    /// A chat file its index doesn't list (its index write failed, say) goes
    /// with the next copy saved for its scope. Other scopes' files stay.
    func testChatFilesTheIndexDoesNotListGoWithTheNextCopy() throws {
        let store = makeStore()
        let dashboard = UUID()
        let row = [ChatMessage(id: "m", role: .user, content: "hi", timestamp: "1")]
        store.record(dashboardID: dashboard, profile: "default", sessionID: "a", title: "A", messages: row, sessions: [])
        store.record(dashboardID: dashboard, profile: "other", sessionID: "x", title: "X", messages: row, sessions: [])
        let stray = store.transcriptFileURL("stray", dashboardID: dashboard, profile: "default")
        try Data("{}".utf8).write(to: stray)

        store.record(dashboardID: dashboard, profile: "default", sessionID: "b", title: "B", messages: row, sessions: [])

        XCTAssertFalse(FileManager.default.fileExists(atPath: stray.path))
        XCTAssertNotNil(store.loadTranscript("a", dashboardID: dashboard, profile: "default"))
        XCTAssertNotNil(store.loadTranscript("b", dashboardID: dashboard, profile: "default"))
        XCTAssertNotNil(store.loadTranscript("x", dashboardID: dashboard, profile: "other"))
    }

    /// A deleted chat's copy goes under every id it was saved by, with its
    /// saved rows, and a launch no longer opens to it (#1040).
    func testRemovingADeletedChatsCopyLeavesNothingToOpen() throws {
        let store = makeStore()
        let dashboard = UUID()
        let row = [ChatMessage(id: "m", role: .user, content: "hi", timestamp: "1")]
        var deleted = session("runtime-a")
        deleted.storedSessionId = "stored-a"
        store.record(dashboardID: dashboard, profile: "default", sessionID: "stored-b", title: "B", messages: row, sessions: [deleted, session("stored-b")])
        store.record(dashboardID: dashboard, profile: "default", sessionID: "stored-a", title: "A", messages: row, sessions: [deleted, session("stored-b")])
        store.record(dashboardID: dashboard, profile: "work", sessionID: "stored-a", title: "A", messages: row, sessions: [deleted])
        store.recordChatList(
            SavedChatList.capture(sessions: [deleted, session("stored-b")], cronSessions: [], isPinned: { $0.id == "runtime-a" }, voiceTags: [:], projects: [], supportsProjects: false),
            dashboardID: dashboard,
            profile: "default"
        )
        let file = store.transcriptFileURL("stored-a", dashboardID: dashboard, profile: "default")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))

        // Deleted by its runtime id: the saved row's alias finds the copy.
        store.removeTranscripts(sessionIDs: ["runtime-a"], dashboardID: dashboard, profile: "default")

        let snapshot = try XCTUnwrap(store.load(dashboardID: dashboard, profile: "default"))
        XCTAssertNil(snapshot.transcript(for: "stored-a"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "The deleted chat's rows leave the phone")
        XCTAssertEqual(snapshot.lastSessionID, "stored-b", "A launch opens to a chat that still exists")
        XCTAssertEqual(snapshot.sessions.map(\.id), ["stored-b"])
        XCTAssertNotNil(store.loadTranscript("stored-b", dashboardID: dashboard, profile: "default"))
        let list = try XCTUnwrap(store.loadChatList(dashboardID: dashboard, profile: "default"))
        XCTAssertEqual(list.sessions.map(\.id), ["stored-b"])
        XCTAssertEqual(list.pinnedRowIDs, [])
        XCTAssertNotNil(store.loadTranscript("stored-a", dashboardID: dashboard, profile: "work"), "Another profile's chat of the same id stays")
    }

    /// A row can list another chat's id among its aliases. Deleting that
    /// chat, or saving the row's own, leaves the other's copy and rows alone
    /// (issue 5285).
    func testAnAliasThatIsAnotherChatsIDNeverTakesItsSavedCopy() throws {
        let store = makeStore()
        let dashboard = UUID()
        let row = [ChatMessage(id: "m", role: .user, content: "hi", timestamp: "1")]
        var a = session("a")
        a.alternateIds = ["rt-a", "st-c", "c"]
        var c = session("c")
        c.storedSessionId = "st-c"
        store.record(dashboardID: dashboard, profile: "default", sessionID: "st-c", title: "C", messages: row, sessions: [a, c])

        // Chat a's save, under every id its row lists.
        store.record(dashboardID: dashboard, profile: "default", sessionID: "a", identities: Set(a.nestingIDs), title: "A", messages: row, sessions: [a, c])
        XCTAssertNotNil(store.loadTranscript("st-c", dashboardID: dashboard, profile: "default"), "Saving a kept c's copy")
        XCTAssertEqual(store.load(dashboardID: dashboard, profile: "default")?.transcripts.map(\.sessionID), ["a", "st-c"])

        // With no live list, the saved rows say whose id it is.
        store.record(dashboardID: dashboard, profile: "default", sessionID: "a", identities: Set(a.nestingIDs), title: "A again", messages: row, sessions: [])
        XCTAssertNotNil(store.loadTranscript("st-c", dashboardID: dashboard, profile: "default"))

        store.recordChatList(
            SavedChatList.capture(sessions: [a, c], cronSessions: [], isPinned: { _ in true }, voiceTags: [:], projects: [], supportsProjects: false),
            dashboardID: dashboard,
            profile: "default"
        )
        store.removeTranscripts(sessionIDs: Set(c.nestingIDs), dashboardID: dashboard, profile: "default")

        XCTAssertNil(store.loadTranscript("st-c", dashboardID: dashboard, profile: "default"))
        XCTAssertNotNil(store.loadTranscript("a", dashboardID: dashboard, profile: "default"), "Deleting c kept a's copy")
        let snapshot = try XCTUnwrap(store.load(dashboardID: dashboard, profile: "default"))
        XCTAssertEqual(snapshot.sessions.map(\.id), ["a"])
        XCTAssertEqual(snapshot.transcripts.map(\.sessionID), ["a"])
        let list = try XCTUnwrap(store.loadChatList(dashboardID: dashboard, profile: "default"))
        XCTAssertEqual(list.sessions.map(\.id), ["a"])
        XCTAssertEqual(list.pinnedRowIDs, ["a"])
    }

    /// While older pages load, a saved row the live list doesn't have yet
    /// may be another chat; with the whole list in, an id the chat's row
    /// lists is one it had before (issue 5285).
    func testASaveBeforeTheWholeListKeepsAnUnlistedChatsCopy() {
        let store = makeStore()
        let dashboard = UUID()
        let row = [ChatMessage(id: "m", role: .user, content: "hi", timestamp: "1")]
        var a = session("a")
        a.alternateIds = ["c"]
        store.record(dashboardID: dashboard, profile: "default", sessionID: "c", title: "C", messages: row, sessions: [session("c")])

        store.record(dashboardID: dashboard, profile: "default", sessionID: "a", identities: Set(a.nestingIDs), title: "A",
                     messages: row, sessions: [a], listsEveryChat: false)
        XCTAssertNotNil(store.loadTranscript("c", dashboardID: dashboard, profile: "default"))
        XCTAssertEqual(store.load(dashboardID: dashboard, profile: "default")?.sessions.map(\.id), ["a", "c"])
        // The unlisted chat's own save, resolved to the row that lists it.
        store.record(dashboardID: dashboard, profile: "default", sessionID: "a", activeID: "c", identities: Set(a.nestingIDs), title: "C",
                     messages: row, sessions: [a], listsEveryChat: false)
        XCTAssertEqual(store.loadTranscript("c", dashboardID: dashboard, profile: "default")?.title, "C")
        XCTAssertEqual(store.loadTranscript("a", dashboardID: dashboard, profile: "default")?.title, "A")

        store.record(dashboardID: dashboard, profile: "default", sessionID: "a", identities: Set(a.nestingIDs), title: "A",
                     messages: row + [ChatMessage(id: "n", role: .assistant, content: "yes", timestamp: "2")], sessions: [a])
        XCTAssertNil(store.loadTranscript("c", dashboardID: dashboard, profile: "default"))
    }

    /// The same for a chat Hermes keeps under a stored id, which its saved
    /// row has as its own: the id on screen is one of that row's aliases.
    func testASaveBeforeTheWholeListFindsAnUnlistedChatByTheIDOnScreen() {
        let store = makeStore()
        let dashboard = UUID()
        let row = [ChatMessage(id: "m", role: .user, content: "hi", timestamp: "1")]
        var a = session("a")
        a.alternateIds = ["c"]
        var c = session("c")
        c.storedSessionId = "st-c"
        store.record(dashboardID: dashboard, profile: "default", sessionID: "st-c", title: "C", messages: row, sessions: [a, c])
        store.record(dashboardID: dashboard, profile: "default", sessionID: "a", title: "A", messages: row, sessions: [a, c])

        store.record(dashboardID: dashboard, profile: "default", sessionID: "a", activeID: "c", identities: Set(a.nestingIDs), title: "C again",
                     messages: row, sessions: [a], listsEveryChat: false)
        XCTAssertEqual(store.loadTranscript("st-c", dashboardID: dashboard, profile: "default")?.title, "C again")
        XCTAssertEqual(store.loadTranscript("a", dashboardID: dashboard, profile: "default")?.title, "A")

        // A chat the live list has is saved under that row, whatever a saved one lists.
        store.record(dashboardID: dashboard, profile: "default", sessionID: "a", activeID: "a", identities: Set(a.nestingIDs), title: "A again",
                     messages: row, sessions: [a], listsEveryChat: false)
        XCTAssertEqual(store.loadTranscript("a", dashboardID: dashboard, profile: "default")?.title, "A again")
        XCTAssertEqual(store.loadTranscript("st-c", dashboardID: dashboard, profile: "default")?.title, "C again")
    }

    /// The same from the chat on screen, with the saved list still beside a
    /// live one that has only the row listing its id.
    func testTheChatOnScreenKeepsItsOwnCopyBeforeTheWholeList() {
        let (appState, store, dashboard) = makeAppState()
        let row = [ChatMessage(id: "m", role: .user, content: "hi", timestamp: "1")]
        var a = session("a")
        a.alternateIds = ["c"]
        var c = session("c")
        c.storedSessionId = "st-c"
        store.record(dashboardID: dashboard, profile: "default", sessionID: "st-c", title: "C", messages: row, sessions: [a, c])
        store.record(dashboardID: dashboard, profile: "default", sessionID: "a", title: "A", messages: row, sessions: [a, c])
        appState.savedChatList = SavedChatListPresentation(
            dashboardID: dashboard,
            profile: "default",
            list: SavedChatList.capture(
                sessions: [a, c],
                cronSessions: [],
                isPinned: { _ in false },
                voiceTags: [:],
                projects: [],
                supportsProjects: false
            )
        )
        appState.sessions = [a]
        appState.activeSessionId = "c"
        appState.messages = [ChatMessage(id: "live", role: .user, content: "Live", timestamp: "2")]
        appState.isConnected = true

        appState.recordOfflineChatCopy()

        XCTAssertEqual(store.loadTranscript("st-c", dashboardID: dashboard, profile: "default")?.messages.map(\.id), ["live"])
        XCTAssertEqual(store.loadTranscript("a", dashboardID: dashboard, profile: "default")?.messages.map(\.id), ["m"])
    }

    /// The chat on screen is saved under its own row, not under one before
    /// it that lists its id, nor under a chat whose id its own row lists
    /// (issue 5285).
    func testAChatIsSavedUnderItsOwnRowWhenAnotherListsItsID() {
        var a = session("a")
        a.alternateIds = ["rt-a", "st-c", "c"]
        var c = session("c")
        c.storedSessionId = "st-c"
        for (open, rows, kept) in [("c", [a, c], "st-c"), ("a", [c, a], "a"), ("rt-a", [c, a], "a")] {
            let (appState, store, dashboard) = makeAppState()
            appState.sessions = rows
            appState.activeSessionId = open
            appState.messages = [ChatMessage(id: "live", role: .user, content: "Live", timestamp: "1")]
            appState.isConnected = true

            appState.recordOfflineChatCopy()

            XCTAssertEqual(store.load(dashboardID: dashboard, profile: "default")?.transcripts.map(\.sessionID), [kept], open)
        }

        // With no live list, the saved rows are read the same way.
        let store = makeStore()
        let dashboard = UUID()
        let row = [ChatMessage(id: "m", role: .user, content: "hi", timestamp: "1")]
        store.record(dashboardID: dashboard, profile: "default", sessionID: "a", title: "A", messages: row, sessions: [a, c])
        store.record(dashboardID: dashboard, profile: "default", sessionID: nil, activeID: "st-c", identities: ["c", "st-c"], title: "C", messages: row, sessions: [])
        XCTAssertEqual(store.load(dashboardID: dashboard, profile: "default")?.transcripts.map(\.sessionID), ["st-c", "a"])
    }

    /// Deleting the chat whose row lists another's id leaves the other's
    /// copy too (issue 5285).
    func testDeletingAChatLeavesTheChatsItsAliasesName() throws {
        let (appState, store, dashboard) = makeAppState()
        let row = [ChatMessage(id: "m", role: .user, content: "hi", timestamp: "1")]
        var a = session("a")
        a.alternateIds = ["rt-a", "st-c", "c"]
        var c = session("c")
        c.storedSessionId = "st-c"
        store.record(dashboardID: dashboard, profile: "default", sessionID: "st-c", title: "C", messages: row, sessions: [a, c])
        store.record(dashboardID: dashboard, profile: "default", sessionID: "a", title: "A", messages: row, sessions: [a, c])
        appState.sessions = [a, c]

        appState.removeSavedCopies(ofDeleted: appState.idsNoOtherChatHereLists(a), dashboardID: dashboard, profile: "default")

        XCTAssertNil(store.loadTranscript("a", dashboardID: dashboard, profile: "default"))
        XCTAssertNotNil(store.loadTranscript("st-c", dashboardID: dashboard, profile: "default"))
        XCTAssertEqual(store.load(dashboardID: dashboard, profile: "default")?.sessions.map(\.id), ["st-c"])
    }

    /// A copy just saved or read is kept in memory, so opening its chat
    /// again doesn't read the file (#1352), and every wipe that removes the
    /// file forgets it too.
    func testKeptCopiesGoWithTheirFiles() throws {
        let store = makeStore()
        let dashboard = UUID()
        let other = UUID()
        let row = [ChatMessage(id: "m", role: .user, content: "hi", timestamp: "1")]
        func save(_ id: String, _ dashboardID: UUID) {
            store.record(dashboardID: dashboardID, profile: "default", sessionID: id, title: id, messages: row, sessions: [session(id)])
        }
        func copy(_ id: String, _ dashboardID: UUID) -> OfflineCachedTranscript? {
            store.loadTranscript(id, dashboardID: dashboardID, profile: "default")
        }

        save("a", dashboard)
        try FileManager.default.removeItem(at: store.transcriptFileURL("a", dashboardID: dashboard, profile: "default"))
        XCTAssertEqual(copy("a", dashboard)?.messages.map(\.id), ["m"], "Read from memory, not the file")

        store.removeTranscripts(sessionIDs: ["a"], dashboardID: dashboard, profile: "default")
        XCTAssertNil(copy("a", dashboard))

        save("b", dashboard)
        save("c", other)
        store.removeDashboard(dashboard)
        XCTAssertNil(copy("b", dashboard))
        XCTAssertNotNil(copy("c", other))

        save("d", dashboard)
        store.removeSavedChats()
        XCTAssertNil(copy("c", other))
        XCTAssertNil(copy("d", dashboard))

        save("e", dashboard)
        store.removeAll()
        XCTAssertNil(copy("e", dashboard))
    }

    /// The app's store saves on its own queue, so leaving a chat never
    /// waits on encoding or the disk, and answers from memory meanwhile:
    /// the Chats list at once, a copy and the index once written.
    func testTheAppsStoreSavesOffTheCallerAndAnswersFromMemory() throws {
        let store = makeStore(writesAsynchronously: true)
        let dashboard = UUID()
        let row = [ChatMessage(id: "m", role: .user, content: "hi", timestamp: "1")]
        let list = SavedChatList.capture(sessions: [session("a")], cronSessions: [], isPinned: { _ in false }, voiceTags: [:], projects: [], supportsProjects: false, now: Date(timeIntervalSince1970: 1_790_000_000))
        store.record(dashboardID: dashboard, profile: "default", sessionID: "a", title: "A", messages: row, sessions: [session("a")])
        store.recordChatList(list, dashboardID: dashboard, profile: "default")
        XCTAssertEqual(store.loadChatList(dashboardID: dashboard, profile: "default"), list, "The list answers before its file lands")

        store.waitForPendingWrites()
        let index = store.fileURL(dashboardID: dashboard, profile: "default")
        let copy = store.transcriptFileURL("a", dashboardID: dashboard, profile: "default")
        let listFile = store.chatListFileURL(dashboardID: dashboard, profile: "default")
        for file in [index, copy, listFile] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "\(file.lastPathComponent) lands on the queue")
        }
        // The next launch reads what landed.
        let next = OfflineChatCacheStore(directory: index.deletingLastPathComponent())
        XCTAssertEqual(next.load(dashboardID: dashboard, profile: "default")?.lastSessionID, "a")
        XCTAssertEqual(next.loadTranscript("a", dashboardID: dashboard, profile: "default")?.messages.map(\.id), ["m"])
        XCTAssertEqual(next.loadChatList(dashboardID: dashboard, profile: "default"), list)

        // Memory is what this run answers from.
        for file in [index, copy, listFile] { try FileManager.default.removeItem(at: file) }
        XCTAssertEqual(store.load(dashboardID: dashboard, profile: "default")?.lastSessionID, "a")
        XCTAssertEqual(store.loadTranscript("a", dashboardID: dashboard, profile: "default")?.messages.map(\.id), ["m"])
        XCTAssertEqual(store.loadChatList(dashboardID: dashboard, profile: "default"), list)
    }

    /// A copy that isn't in memory is read on the store's queue and handed
    /// back on the main queue, so an open never reads and decodes it on the
    /// tap (issue 1826); one in memory answers at once, and a removal while
    /// the read is out hands back nothing.
    func testACopyNotInMemoryIsReadOffTheMainThread() throws {
        let writer = makeStore(writesAsynchronously: true)
        let dashboard = UUID()
        let row = [ChatMessage(id: "m", role: .user, content: "hi", timestamp: "1")]
        writer.record(dashboardID: dashboard, profile: "default", sessionID: "a", title: "A", messages: row, sessions: [session("a"), session("b")])
        writer.record(dashboardID: dashboard, profile: "default", sessionID: "b", title: "B", messages: row, sessions: [session("a"), session("b")])
        writer.waitForPendingWrites()
        let directory = writer.fileURL(dashboardID: dashboard, profile: "default").deletingLastPathComponent()

        // The next launch's store holds nothing in memory yet.
        let store = OfflineChatCacheStore(directory: directory, writesAsynchronously: true)
        var answered: OfflineCachedTranscript??
        let read = expectation(description: "the copy comes back")
        store.readTranscript("a", dashboardID: dashboard, profile: "default") { transcript in
            answered = .some(transcript)
            read.fulfill()
        }
        XCTAssertNil(answered, "The file is read on the store's queue, not on the caller")
        store.removeRows(ids: ["slash-notice-other"], identities: ["other"], dashboardID: UUID(), profile: "other", bot: nil)
        wait(for: [read], timeout: 5)
        XCTAssertEqual(answered??.messages.map(\.id), ["m"])

        // Now in memory: it answers before the call returns.
        var kept: OfflineCachedTranscript?
        store.readTranscript("a", dashboardID: dashboard, profile: "default") { kept = $0 }
        XCTAssertEqual(kept?.messages.map(\.id), ["m"])

        // A chat deleted while its copy is read shows nothing.
        let gone = expectation(description: "nothing comes back")
        store.readTranscript("b", dashboardID: dashboard, profile: "default") { transcript in
            XCTAssertNil(transcript)
            gone.fulfill()
        }
        store.removeTranscripts(sessionIDs: ["b"], dashboardID: dashboard, profile: "default")
        wait(for: [gone], timeout: 5)
    }

    /// A removal waits for the saves queued before it, so a copy or held
    /// rows queued just before a delete or a sign-out never land after it,
    /// and what it took is gone when it returns.
    func testARemovalTakesWhatWasQueuedBeforeIt() {
        let store = makeStore(writesAsynchronously: true)
        let dashboard = UUID()
        let row = [ChatMessage(id: "m", role: .user, content: "hi", timestamp: "1")]
        let copy = store.transcriptFileURL("a", dashboardID: dashboard, profile: "default")
        let held = store.heldRowsFileURL("a", dashboardID: dashboard, profile: "default")
        store.record(dashboardID: dashboard, profile: "default", sessionID: "a", title: "A", messages: row, sessions: [session("a")])
        store.recordHeldRows(HistoryPage.HeldRows(sessionID: "a", digests: ["d"], rows: [["id": 1]]), to: held)

        store.removeTranscripts(sessionIDs: ["a"], dashboardID: dashboard, profile: "default")

        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: held.path))
        XCTAssertNil(store.loadTranscript("a", dashboardID: dashboard, profile: "default"))
        XCTAssertNil(store.load(dashboardID: dashboard, profile: "default")?.transcript(for: "a"))

        store.record(dashboardID: dashboard, profile: "default", sessionID: "b", title: "B", messages: row, sessions: [session("b")])
        store.removeAll()
        store.waitForPendingWrites()
        XCTAssertNil(store.load(dashboardID: dashboard, profile: "default"))
        XCTAssertNil(store.loadTranscript("b", dashboardID: dashboard, profile: "default"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.deletingLastPathComponent().path), "Nothing came back after the wipe")
    }

    /// Leaving a chat with nothing new doesn't write its copy again, until
    /// its saved time would say it's older than it is.
    func testAnUnchangedCopyIsNotWrittenAgain() throws {
        let store = makeStore()
        let dashboard = UUID()
        let row = [ChatMessage(id: "m", role: .user, content: "hi", timestamp: "1")]
        let start = Date()
        let file = store.transcriptFileURL("a", dashboardID: dashboard, profile: "default")
        func save(after seconds: TimeInterval, _ messages: [ChatMessage] = row) {
            store.record(dashboardID: dashboard, profile: "default", sessionID: "a", title: "A",
                         messages: messages, sessions: [session("a")], now: start.addingTimeInterval(seconds))
        }
        func markWritten() throws {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: file.path)
        }
        func wasWrittenAgain() throws -> Bool {
            let date = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
            return date != Date(timeIntervalSince1970: 1_000)
        }

        save(after: 0)
        try markWritten()
        save(after: 60)
        XCTAssertFalse(try wasWrittenAgain(), "Left again with the same rows: its file stays")

        save(after: 120, row + [ChatMessage(id: "n", role: .assistant, content: "hello", timestamp: "2")])
        XCTAssertTrue(try wasWrittenAgain(), "A new row is written")

        try markWritten()
        save(after: 120 + OfflineChatCacheStore.unchangedCopyRewriteInterval + 1, row + [ChatMessage(id: "n", role: .assistant, content: "hello", timestamp: "2")])
        XCTAssertTrue(try wasWrittenAgain(), "Written again once its saved time is stale")
        XCTAssertEqual(store.loadTranscript("a", dashboardID: dashboard, profile: "default")?.messages.map(\.id), ["m", "n"])
    }

    /// A chat left again unchanged writes nothing, but a copy no index
    /// lists (its index write failed) still goes.
    func testAnUnchangedLeaveStillClearsACopyLeftBehind() throws {
        let store = makeStore()
        let dashboard = UUID()
        let row = [ChatMessage(id: "m", role: .user, content: "hi", timestamp: "1")]
        let start = Date()
        func save(after seconds: TimeInterval) {
            store.record(dashboardID: dashboard, profile: "default", sessionID: "a", title: "A",
                         messages: row, sessions: [session("a")], now: start.addingTimeInterval(seconds))
        }
        save(after: 0)
        let stray = store.transcriptFileURL("gone", dashboardID: dashboard, profile: "default")
        try Data("{}".utf8).write(to: stray)

        save(after: 60)

        XCTAssertFalse(FileManager.default.fileExists(atPath: stray.path))
        XCTAssertEqual(store.loadTranscript("a", dashboardID: dashboard, profile: "default")?.messages.map(\.id), ["m"])
    }

    /// Once the live list is in, the store reads ahead the copies of the
    /// chats opened last, so opening one doesn't read its file on the tap.
    func testRecentCopiesAreReadAheadIntoMemory() throws {
        let writer = makeStore()
        let dashboard = UUID()
        let row = [ChatMessage(id: "m", role: .user, content: "hi", timestamp: "1")]
        for id in ["a", "b", "c"] {
            writer.record(dashboardID: dashboard, profile: "default", sessionID: id, title: id, messages: row, sessions: [])
        }
        let list = SavedChatList.capture(sessions: [session("c")], cronSessions: [], isPinned: { _ in false }, voiceTags: [:], projects: [], supportsProjects: false, now: Date(timeIntervalSince1970: 1_790_000_000))
        writer.recordChatList(list, dashboardID: dashboard, profile: "default")
        let directory = writer.fileURL(dashboardID: dashboard, profile: "default").deletingLastPathComponent()
        let store = OfflineChatCacheStore(directory: directory, writesAsynchronously: true)

        store.prefetch(dashboardID: dashboard, profile: "default", transcripts: 2)
        store.waitForPendingWrites()

        for id in ["a", "b", "c"] {
            try FileManager.default.removeItem(at: store.transcriptFileURL(id, dashboardID: dashboard, profile: "default"))
        }
        try FileManager.default.removeItem(at: store.chatListFileURL(dashboardID: dashboard, profile: "default"))
        XCTAssertNotNil(store.loadTranscript("c", dashboardID: dashboard, profile: "default"), "The chat opened last is in memory")
        XCTAssertNotNil(store.loadTranscript("b", dashboardID: dashboard, profile: "default"))
        XCTAssertNil(store.loadTranscript("a", dashboardID: dashboard, profile: "default"), "Past the limit: not read ahead")
        XCTAssertEqual(store.loadChatList(dashboardID: dashboard, profile: "default"), list, "Its saved list too")
    }

    /// A row that shows warms its chat's copy (issue 1725): the tap then
    /// opens it from memory, with no file read on the main thread.
    func testARowThatShowsWarmsItsChatsCopy() throws {
        let writer = makeStore()
        let dashboard = UUID()
        let row = [ChatMessage(id: "m", role: .user, content: "hi", timestamp: "1")]
        for id in ["a", "b"] {
            writer.record(dashboardID: dashboard, profile: "default", sessionID: id, title: id, messages: row, sessions: [])
        }
        let directory = writer.fileURL(dashboardID: dashboard, profile: "default").deletingLastPathComponent()
        let store = OfflineChatCacheStore(directory: directory, writesAsynchronously: true)

        // Warmed by an alias the row answers to, after an id with no copy.
        store.warmTranscript(["runtime-a", "a"], dashboardID: dashboard, profile: "default")
        store.warmTranscript(["never-saved"], dashboardID: dashboard, profile: "default")
        store.waitForPendingWrites()

        for id in ["a", "b"] {
            try FileManager.default.removeItem(at: store.transcriptFileURL(id, dashboardID: dashboard, profile: "default"))
        }
        XCTAssertEqual(store.loadTranscript("a", dashboardID: dashboard, profile: "default")?.messages.map(\.id), ["m"], "The warmed copy is in memory")
        XCTAssertNil(store.loadTranscript("b", dashboardID: dashboard, profile: "default"), "Only the row that showed is warmed")
        XCTAssertNil(store.loadTranscript("never-saved", dashboardID: dashboard, profile: "default"))
    }

    /// A profile read ahead for a switch (its last chat) is read further
    /// once it's the one open and asks for more copies.
    func testAScopeReadAheadForASwitchIsReadFurtherOnceOpen() throws {
        let writer = makeStore()
        let dashboard = UUID()
        let row = [ChatMessage(id: "m", role: .user, content: "hi", timestamp: "1")]
        for id in ["a", "b", "c"] {
            writer.record(dashboardID: dashboard, profile: "work", sessionID: id, title: id, messages: row, sessions: [])
        }
        let directory = writer.fileURL(dashboardID: dashboard, profile: "work").deletingLastPathComponent()
        let store = OfflineChatCacheStore(directory: directory, writesAsynchronously: true)

        store.prefetch(dashboardID: dashboard, profile: "work", transcripts: 1)
        store.prefetch(dashboardID: dashboard, profile: "work", transcripts: 1)
        store.waitForPendingWrites()
        try FileManager.default.removeItem(at: store.transcriptFileURL("b", dashboardID: dashboard, profile: "work"))
        XCTAssertNil(store.loadTranscript("b", dashboardID: dashboard, profile: "work"), "For a switch, only its last chat")

        store.prefetch(dashboardID: dashboard, profile: "work", transcripts: 3)
        store.waitForPendingWrites()
        for id in ["a", "c"] {
            try FileManager.default.removeItem(at: store.transcriptFileURL(id, dashboardID: dashboard, profile: "work"))
        }
        XCTAssertNotNil(store.loadTranscript("c", dashboardID: dashboard, profile: "work"))
        XCTAssertNotNil(store.loadTranscript("a", dashboardID: dashboard, profile: "work"), "Open, it's read further")
    }

    /// Once the live list is in, the app reads ahead this profile's chats
    /// opened last and, for a switch, each other profile's saved list and
    /// last chat, so none of them reads a file on the tap.
    func testTheLiveListReadsAheadWhatATapShowsNext() async throws {
        let writer = makeStore()
        let dashboard = UUID()
        let row = [ChatMessage(id: "m", role: .user, content: "hi", timestamp: "1")]
        for (profile, id) in [("default", "a"), ("work", "w")] {
            writer.record(dashboardID: dashboard, profile: profile, sessionID: id, title: id, messages: row, sessions: [])
            seedChatList(writer, dashboard: dashboard, profile: profile, sessions: [session(id, profile: profile)])
        }
        let directory = writer.fileURL(dashboardID: dashboard, profile: "default").deletingLastPathComponent()
        let store = OfflineChatCacheStore(directory: directory, writesAsynchronously: true)
        addTeardownBlock { store.waitForPendingWrites() }
        let live = [session("a")]
        let saved = SavedDashboard(id: dashboard, label: "One", normalizedURL: "https://one.example")
        let (appState, _, _) = makeAppState(
            registry: SavedDashboardRegistry(activeDashboardID: dashboard, dashboards: [saved]),
            store: store,
            sessionCatalogLoader: { _ in live }
        )
        appState.profiles = ["default", "work"]
        appState.connection = HermesConnection(baseUrl: saved.normalizedURL, ticket: "ticket")
        appState.showLogin = false

        await appState.loadSessions()
        store.waitForPendingWrites()

        for (profile, id) in [("default", "a"), ("work", "w")] {
            try FileManager.default.removeItem(at: store.transcriptFileURL(id, dashboardID: dashboard, profile: profile))
            try FileManager.default.removeItem(at: store.chatListFileURL(dashboardID: dashboard, profile: profile))
        }
        XCTAssertNotNil(store.loadTranscript("a", dashboardID: dashboard, profile: "default"), "This profile's chat opened last")
        XCTAssertNotNil(store.loadTranscript("w", dashboardID: dashboard, profile: "work"), "Another profile's last chat, for a switch")
        XCTAssertEqual(store.loadChatList(dashboardID: dashboard, profile: "work")?.sessions.map(\.id), ["w"], "and its saved list")
    }

    /// The last chat saved being deleted leaves no chat to open to.
    func testRemovingTheOnlySavedChatClearsTheChatALaunchOpensTo() throws {
        let store = makeStore()
        let dashboard = UUID()
        seedCopy(store, dashboard: dashboard)

        store.removeTranscripts(sessionIDs: ["stored-a"], dashboardID: dashboard, profile: "default")

        let snapshot = try XCTUnwrap(store.load(dashboardID: dashboard, profile: "default"))
        XCTAssertNil(snapshot.lastSessionID)
        XCTAssertTrue(snapshot.transcripts.isEmpty)
        XCTAssertNil(store.loadTranscript("stored-a", dashboardID: dashboard, profile: "default"))
    }

    /// Copies saved by an earlier build, every chat inside the one file,
    /// still show after the update: the first read moves them to a file each.
    func testCopiesSavedInTheFirstFormatMoveToAFileEach() throws {
        struct FirstFormat: Encodable {
            let version = 1
            let lastSessionID: String?
            let sessions: [OfflineCachedSession]
            let transcripts: [OfflineCachedTranscript]
        }
        let store = makeStore()
        let dashboard = UUID()
        let rows = try XCTUnwrap(OfflineCachedMessage(ChatMessage(id: "u1", role: .user, content: "Saved before", timestamp: "1")))
        let saved = Date(timeIntervalSince1970: 1_790_000_000)
        let old = FirstFormat(
            lastSessionID: "a",
            sessions: [OfflineCachedSession(id: "a", title: "A", updatedLabel: "now", lastActivityAt: nil, source: .chat)],
            transcripts: [
                OfflineCachedTranscript(sessionID: "a", title: "A", savedAt: saved, messages: [rows]),
                OfflineCachedTranscript(sessionID: "b", title: "B", savedAt: saved, messages: [rows]),
            ]
        )
        let file = store.fileURL(dashboardID: dashboard, profile: "default")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(old).write(to: file)

        let snapshot = try XCTUnwrap(store.load(dashboardID: dashboard, profile: "default"))

        XCTAssertEqual(snapshot.version, OfflineChatSnapshot.formatVersion)
        XCTAssertEqual(snapshot.lastSessionID, "a")
        XCTAssertEqual(snapshot.sessions.map(\.id), ["a"])
        XCTAssertEqual(snapshot.transcripts.map(\.sessionID), ["a", "b"])
        XCTAssertEqual(snapshot.transcripts.first?.savedAt, saved)
        XCTAssertEqual(store.loadTranscript("b", dashboardID: dashboard, profile: "default")?.messages.map(\.id), ["u1"])
        // Moved once: the index is in the new format now.
        let index = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(index.contains("Saved before"))
        XCTAssertEqual(store.load(dashboardID: dashboard, profile: "default"), snapshot)
    }

    /// The copy draws as the live transcript does, in the chat's own scroll
    /// view: a turn's steps as one card with their times, pictures,
    /// reactions, and Hermes' row ids, so Hermes' rows sent again unchanged
    /// equal the copy's and aren't drawn again (#1533).
    func testSavedRowsKeepWhatTheLiveTranscriptDraws() throws {
        let (appState, store, dashboard) = makeAppState()
        let picture = Attachment(id: "u1-gateway-image-0", name: "photo.jpg", uri: "/files/photo.jpg", mimeType: "image/jpeg", kind: .image)
        let reaction = MessageReaction(emoji: "👍", author: MessageReaction.agentAuthor, at: 1_790_000_000)
        var thinking = ChatMessage(id: "r1", role: .reasoning, content: "Looking it up", timestamp: "2")
        thinking.stepDuration = 4
        let reply = ChatMessage(id: "a1", role: .assistant, content: "Here it is", timestamp: "4", rowId: 42)
        store.record(
            dashboardID: dashboard,
            profile: "default",
            sessionID: "stored-a",
            title: "A",
            messages: [
                ChatMessage(id: "u1", role: .user, content: "Find it", timestamp: "1", attachments: [picture], reactions: [reaction]),
                thinking,
                ChatMessage(id: "t1", role: .tool, content: "", timestamp: "3", tool: ToolActivity(name: "web_search", status: .complete, duration: 3)),
                reply,
            ],
            sessions: [session("stored-a")]
        )

        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)

        let drawn = appState.chatRowsOnScreen
        XCTAssertEqual(drawn, try XCTUnwrap(appState.offlineChatPresentation?.displayedMessages))
        XCTAssertEqual(drawn.last, reply, "Hermes' row, row id and all")
        var placed = ChatMessageScrollTargetCache()
        placed.update(for: drawn)
        let rows = placed.targets
        XCTAssertEqual(rows.map(\.id), ["u1", "r1", "t1", "a1"])
        XCTAssertEqual(rows[0].message.attachments, [picture])
        XCTAssertEqual(rows[0].message.reactions, [reaction])
        XCTAssertNil(rows[0].step)
        // The thinking and the search are one run of steps, with their times.
        let run = try XCTUnwrap(rows[1].step?.group)
        XCTAssertEqual(run.members.map(\.messageID), ["r1", "t1"])
        XCTAssertEqual(run.members.map(\.duration), [4, 3])
        XCTAssertEqual(rows[2].step, ChatStepPlacement(group: run, index: 1))
        XCTAssertNil(rows[3].step)
    }

    // MARK: - Presentation

    /// A launch resuming a Bot Chat shows only that bot's own copy: never the
    /// workspace's last chat, another bot's copy (even one kept under the
    /// same id), or the bot's copy of another chat, under the bot's title
    /// until the bot's chat lands.
    func testLaunchResumingABotChatShowsNoOtherChatsCopy() throws {
        let (appState, store, dashboard) = makeAppState(configureDefaults: { defaults in
            ChatResumeStore(defaults: defaults).setLastSession(
                SessionReference(
                    kind: .bot,
                    scopeProfile: "bee",
                    botName: "bee",
                    botLabel: "Bee",
                    sessionID: "bot-bee-chat",
                    isUnverified: false
                ),
                for: "default"
            )
        })
        seedCopy(store, dashboard: dashboard)
        store.recordBotChatCopy(botCopy("atlas", ids: ["bot-bee-chat"], rows: ["atlas-row"]), dashboardID: dashboard)
        store.recordBotChatCopy(botCopy("bee", ids: ["bee-older-chat"], rows: ["bee-row"]), dashboardID: dashboard)
        XCTAssertEqual(appState.activeSessionId, "bot-bee-chat")

        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)

        let presentation = try XCTUnwrap(appState.offlineChatPresentation, "the saved list still stands in")
        XCTAssertNil(presentation.displayedTranscript)
        XCTAssertTrue(presentation.displayedMessages.isEmpty)
        XCTAssertNil(presentation.composerSessionID, "nothing typed meanwhile goes to the other chat")
        XCTAssertEqual(appState.displayedChatTitle, "Bee")
    }

    /// A Bot Chat left keeps its copy on the phone: after a relaunch a
    /// launch resuming it shows it at once, and the Bot Chats opened from
    /// there find theirs. The profile's saved chats and the chat an ordinary
    /// launch shows don't change.
    func testABotChatCopySurvivesARelaunch() async throws {
        useInMemoryKeychain()
        let operations = ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [] },
            openSessionWithProfile: { _, _, _, profile in
                let bot = profile ?? "default"
                return SessionResumeResult(
                    sessionId: "\(bot)-runtime",
                    storedSessionId: "\(bot)-chat",
                    messages: [ChatMessage(id: "\(bot)-reply", role: .assistant, content: "Hi", timestamp: "1")],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, profile in
                [BotChatLookupRow(id: "\(profile)-chat", title: "Bot Chat")]
            }
        )
        let (first, store, dashboard) = makeAppState(lifecycleOperations: operations)
        seedCopy(store, dashboard: dashboard)
        let savedBefore = store.load(dashboardID: dashboard, profile: "default")
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        first.connection = connection
        first.client = HermesClient(connection: connection, profile: "default")
        first.isConnected = true
        first.showLogin = false
        addTeardownBlock { first.client?.disconnect() }

        let openedAtlas = await first.openBotChat(for: botProfile("atlas"))
        let openedScout = await first.openBotChat(for: botProfile("scout"))
        XCTAssertTrue(openedAtlas)
        XCTAssertTrue(openedScout)
        first.keepBotChatCopy()

        XCTAssertEqual(store.load(dashboardID: dashboard, profile: "default"), savedBefore,
                       "A Bot Chat's copy never enters the profile's saved chats or its last opened chat")
        XCTAssertNil(store.load(dashboardID: dashboard, profile: "atlas"))
        XCTAssertNil(store.loadChatList(dashboardID: dashboard, profile: "atlas"))

        // A relaunch resuming Atlas's chat.
        let registry = SavedDashboardRegistry(
            activeDashboardID: dashboard,
            dashboards: [SavedDashboard(id: dashboard, label: "One", normalizedURL: "https://one.example")]
        )
        // A fresh store over the same folder, as a relaunch has: the copies
        // come from their files, not the first run's memory.
        let relaunchedStore = OfflineChatCacheStore(
            directory: store.botChatCopyFileURL(dashboardID: dashboard, bot: "atlas").deletingLastPathComponent(),
            writesAsynchronously: false
        )
        let (relaunched, _, _) = makeAppState(registry: registry, store: relaunchedStore, configureDefaults: { defaults in
            ChatResumeStore(defaults: defaults).setLastSession(
                SessionReference(kind: .bot, scopeProfile: "atlas", botName: "atlas", botLabel: "Atlas",
                                 sessionID: "atlas-chat", isUnverified: false),
                for: "default"
            )
        })
        relaunched.presentOfflineChatIfAvailable(dashboardID: dashboard)
        let presentation = try XCTUnwrap(relaunched.offlineChatPresentation)
        XCTAssertEqual(presentation.displayedMessages.map(\.id), ["atlas-reply"])
        XCTAssertEqual(presentation.composerSessionID, "atlas-chat")
        XCTAssertTrue(relaunched.messages.isEmpty, "The copy never feeds the live transcript")
        XCTAssertEqual(Set(relaunched.keptBotChatCopies.keys), ["\(dashboard.uuidString)|atlas", "\(dashboard.uuidString)|scout"],
                       "Every bot's copy on the dashboard is read back for its Bot Chat's open")

        // An ordinary launch still shows the workspace's own chat.
        let (ordinary, _, _) = makeAppState(registry: registry, store: store)
        ordinary.presentOfflineChatIfAvailable(dashboardID: dashboard)
        XCTAssertEqual(ordinary.offlineChatPresentation?.displayedSessionID, "stored-a")
    }

    /// Kept again unchanged within five minutes, a Bot Chat's copy keeps its
    /// file; a dashboard keeps at most eight bots' copies, the least
    /// recently kept going first.
    func testBotChatCopiesKeepTheirFileWhenUnchangedAndAreCapped() throws {
        let store = makeStore()
        let dashboard = UUID()
        let atlas = botCopy("atlas", ids: ["atlas-chat"], rows: ["a1"])
        store.recordBotChatCopy(atlas, dashboardID: dashboard)
        let url = store.botChatCopyFileURL(dashboardID: dashboard, bot: "atlas")
        try Data("untouched".utf8).write(to: url)
        store.recordBotChatCopy(botCopy("atlas", ids: ["atlas-chat"], rows: ["a1"], savedAt: Date().addingTimeInterval(60)),
                                dashboardID: dashboard)
        XCTAssertEqual(try Data(contentsOf: url), Data("untouched".utf8), "Unchanged within five minutes: not written again")
        store.recordBotChatCopy(botCopy("atlas", ids: ["atlas-chat"], rows: ["a1", "a2"]), dashboardID: dashboard)
        XCTAssertEqual(store.loadBotChatCopy(dashboardID: dashboard, bot: "atlas")?.transcript.messages.map(\.id), ["a1", "a2"])

        for index in 1..<OfflineChatCacheStore.maxBotChatCopies {
            store.recordBotChatCopy(botCopy("bot\(index)", ids: ["c\(index)"], rows: ["r"]), dashboardID: dashboard)
        }
        for index in 0..<OfflineChatCacheStore.maxBotChatCopies {
            let bot = index == 0 ? "atlas" : "bot\(index)"
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: TimeInterval(1_000 + index))],
                ofItemAtPath: store.botChatCopyFileURL(dashboardID: dashboard, bot: bot).path
            )
        }
        store.recordBotChatCopy(botCopy("newest", ids: ["n"], rows: ["r"]), dashboardID: dashboard)
        XCTAssertNil(store.loadBotChatCopy(dashboardID: dashboard, bot: "atlas"), "The least recently kept goes")
        XCTAssertNotNil(store.loadBotChatCopy(dashboardID: dashboard, bot: "bot1"))
        XCTAssertNotNil(store.loadBotChatCopy(dashboardID: dashboard, bot: "newest"))
    }

    /// A Bot Chat's copy on the phone goes with the saved chats: a removed
    /// dashboard or sign-out, Delete saved chats, and its deleted bot.
    func testBotChatCopiesGoWithTheSavedChats() throws {
        let (appState, store, dashboard) = makeAppState()
        let other = UUID()
        func keep(_ bot: String, _ dashboardID: UUID) {
            store.recordBotChatCopy(botCopy(bot, ids: ["\(bot)-chat"], rows: ["r"]), dashboardID: dashboardID)
        }
        func copy(_ bot: String, _ dashboardID: UUID) -> SavedBotChatCopy? {
            store.loadBotChatCopy(dashboardID: dashboardID, bot: bot)
        }

        keep("atlas", dashboard)
        keep("scout", dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        XCTAssertEqual(appState.keptBotChatCopies.count, 2)
        appState.forgetBotChatCopy(dashboardID: dashboard, bot: "atlas")
        XCTAssertNil(copy("atlas", dashboard), "A deleted bot's copy goes")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.botChatCopyFileURL(dashboardID: dashboard, bot: "atlas").path))
        XCTAssertNotNil(copy("scout", dashboard))
        XCTAssertEqual(Array(appState.keptBotChatCopies.keys), ["\(dashboard.uuidString)|scout"])

        keep("atlas", other)
        appState.wipeOfflineChatCache(dashboardID: dashboard)
        XCTAssertNil(copy("scout", dashboard), "Sign-out or a removed dashboard takes its copies")
        XCTAssertNotNil(copy("atlas", other))
        XCTAssertTrue(appState.keptBotChatCopies.isEmpty)

        keep("scout", dashboard)
        appState.deleteSavedChats()
        XCTAssertNil(copy("scout", dashboard))
        XCTAssertNil(copy("atlas", other), "Delete saved chats takes every dashboard's")

        keep("atlas", dashboard)
        appState.wipeOfflineChatCache(dashboardID: nil)
        XCTAssertNil(copy("atlas", dashboard))
    }

    /// A launch shows the copy of the chat it resumes, not the one saved last.
    func testLaunchShowsTheCopyOfTheChatItResumes() throws {
        let (appState, store, dashboard) = makeAppState(configureDefaults: { defaults in
            ChatResumeStore(defaults: defaults).setLastSessionID("stored-b", for: "default")
        })
        store.record(
            dashboardID: dashboard,
            profile: "default",
            sessionID: "stored-b",
            title: "B",
            messages: [ChatMessage(id: "b1", role: .user, content: "B", timestamp: "1")],
            sessions: [session("stored-a"), session("stored-b")]
        )
        seedCopy(store, dashboard: dashboard)

        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)

        let presentation = try XCTUnwrap(appState.offlineChatPresentation)
        XCTAssertEqual(presentation.displayedSessionID, "stored-b")
        XCTAssertEqual(presentation.displayedMessages.map(\.id), ["b1"])
    }

    func testLaunchTranscriptFollowsTheResumedChatByIdOrAlias() {
        func entry(_ id: String) -> OfflineCachedTranscriptEntry {
            OfflineCachedTranscriptEntry(OfflineCachedTranscript(sessionID: id, title: id, savedAt: Date(), messages: []))
        }
        let snapshot = OfflineChatSnapshot(
            lastSessionID: "stored-a",
            sessions: [
                OfflineCachedSession(id: "stored-a", title: "A", updatedLabel: "", lastActivityAt: nil, source: .chat),
                OfflineCachedSession(id: "stored-b", title: "B", updatedLabel: "", lastActivityAt: nil, source: .chat, aliases: ["runtime-b"]),
            ],
            transcripts: [entry("stored-a"), entry("stored-b")]
        )

        XCTAssertEqual(AppState.launchTranscriptID(in: snapshot, resuming: nil), "stored-a", "nothing to resume: the chat saved last")
        XCTAssertEqual(AppState.launchTranscriptID(in: snapshot, resuming: "stored-b"), "stored-b")
        XCTAssertEqual(AppState.launchTranscriptID(in: snapshot, resuming: "runtime-b"), "stored-b")
        XCTAssertNil(AppState.launchTranscriptID(in: snapshot, resuming: "bot-chat"))

        // A row owning the id with its rows dropped shows none, even when
        // another row carries the id as an alias; an alias two rows carry
        // stands in for neither.
        let ambiguous = OfflineChatSnapshot(
            lastSessionID: "stored-a",
            sessions: [
                OfflineCachedSession(id: "owner", title: "O", updatedLabel: "", lastActivityAt: nil, source: .chat),
                OfflineCachedSession(id: "stored-a", title: "A", updatedLabel: "", lastActivityAt: nil, source: .chat, aliases: ["owner", "shared"]),
                OfflineCachedSession(id: "stored-b", title: "B", updatedLabel: "", lastActivityAt: nil, source: .chat, aliases: ["shared"]),
            ],
            transcripts: [entry("stored-a"), entry("stored-b")]
        )
        XCTAssertNil(AppState.launchTranscriptID(in: ambiguous, resuming: "owner"))
        XCTAssertNil(AppState.launchTranscriptID(in: ambiguous, resuming: "shared"))
    }

    func testBackgroundReplyPreviewsAndSavesTheRightChatBeforeForegroundRefresh() async throws {
        let (app, store, dashboard) = makeAppState()
        app.activeSessionId = "stored-a"
        app.sessions = [session("stored-a")]
        app.isSceneActive = false
        app.dashboardTicketBridge = DashboardTicketBridge(baseURL: "https://one.example")
        let prompt = ChatMessage(id: "local-q", role: .user, content: "Question", timestamp: "1")
        app.messages = [prompt]
        app.recordOwnTurnInFlight(sessionIDs: ["stored-a"], optimisticUserRowID: prompt.id,
                                  preSubmitOrderingBaseline: .positivelyEmpty)
        let target = ConduitNotificationTarget(profile: "default", sessionId: "stored-a",
                                               dashboardID: dashboard, type: "response.ready")
        let payload: [String: Any] = [
            "session_id": "stored-a", "pagination": ["limit": 120, "offset": 0, "order": "latest"],
            "messages": [["id": "q", "role": "user", "content": "Question"],
                         ["id": "a", "role": "assistant", "content": "Answer"]]
        ]
        var ambiguous = payload
        ambiguous["messages"] = [["id": "q", "role": "user", "content": "Question"],
                                 ["id": "q2", "role": "user", "content": "Question"],
                                 ["id": "a", "role": "assistant", "content": "Answer"]]
        let repeated = await app.prefetchBackgroundReply(target) { _, _ in ambiguous }
        XCTAssertEqual(repeated, .noData)
        let result = await app.prefetchBackgroundReply(target) { _, path in
            XCTAssertTrue(path.contains("/stored-a/messages?"))
            return payload
        }
        XCTAssertEqual(result, .newData)
        XCTAssertEqual(app.chatRowsOnScreen.last?.content, "Answer")
        XCTAssertEqual(store.loadTranscript("stored-a", dashboardID: dashboard, profile: "default")?.messages.last?.content, "Answer")
        XCTAssertEqual(app.messages, [prompt])
        let duplicate = await app.prefetchBackgroundReply(target) { _, _ in payload }
        XCTAssertEqual(duplicate, .noData)
        app.messages = [prompt, ChatMessage(id: "a", role: .assistant, content: "Answer", timestamp: "2")]
        XCTAssertNil(app.offlineChatPresentation)
        XCTAssertEqual(app.chatRowsOnScreen.count, 2)

        let other = ConduitNotificationTarget(profile: "another", sessionId: "stored-a",
                                              dashboardID: dashboard, type: "response.ready")
        let wrongProfile = await app.prefetchBackgroundReply(other) { _, _ in
            XCTFail("Another profile must never be read")
            return payload
        }
        XCTAssertEqual(wrongProfile, .noData)
        let interrupted = await app.prefetchBackgroundReply(target) { _, _ in
            app.isSceneActive = true
            return [
                "session_id": "stored-a", "pagination": ["limit": 120, "offset": 0, "order": "latest"],
                "messages": [["id": "q", "role": "user", "content": "Question"],
                             ["id": "a2", "role": "assistant", "content": "New answer"]]
            ]
        }
        XCTAssertEqual(interrupted, .noData, "A foreground return wins even when the page has a new reply")
        XCTAssertNil(app.offlineChatPresentation)
    }

    /// The ordinary warm send: the prompt on screen is this phone's
    /// optimistic row, while the page carries its persisted twin under
    /// another id. The pre-submit anchor proves the page's one new user
    /// boundary is that twin, so the finished reply still lands.
    func testBackgroundReplyMatchesALocalPromptAgainstItsPersistedTwin() async {
        let (app, store, dashboard) = makeAppState()
        app.activeSessionId = "stored-a"
        app.sessions = [session("stored-a")]
        app.isSceneActive = false
        app.dashboardTicketBridge = DashboardTicketBridge(baseURL: "https://one.example")
        app.chatOnScreenSender = { _, _ in }
        let anchor = ChatMessage(id: "anchor", role: .assistant, content: "Working", timestamp: "1")
        let prompt = ChatMessage(id: "local-q", role: .user, content: "Question", timestamp: "2")
        app.messages = [anchor, prompt]
        app.shownChat.durablePersistedRowIDs = ["anchor"]
        app.shownChat.persistedOrderingFrontier = AppState.PersistedOrderingFrontier(
            newestObservedDurableRowID: "anchor"
        )
        app.recordOwnTurnInFlight(sessionIDs: ["stored-a"], optimisticUserRowID: prompt.id,
                                  preSubmitOrderingBaseline: .anchored("anchor"))
        let target = ConduitNotificationTarget(profile: "default", sessionId: "stored-a",
                                               dashboardID: dashboard, type: "response.ready")

        let result = await app.prefetchBackgroundReply(target) { _, _ in
            ["session_id": "stored-a", "pagination": ["limit": 120, "offset": 0, "order": "latest"],
             "messages": [["id": "anchor", "role": "assistant", "content": "Working"],
                          ["id": "q", "role": "user", "content": "Question"],
                          ["id": "a", "role": "assistant", "content": "Answer"]]]
        }

        XCTAssertEqual(result, .newData)
        XCTAssertEqual(app.chatRowsOnScreen.map(\.id), ["anchor", "q", "a"])
        XCTAssertEqual(store.loadTranscript("stored-a", dashboardID: dashboard, profile: "default")?.messages.map(\.id),
                       ["anchor", "q", "a"])
        XCTAssertEqual(app.messages.map(\.id), ["anchor", "local-q"], "Live state stays the send's own")
    }

    /// A read that began in the background must not publish after the scene
    /// returned and left again: the foreground return owns the conversation,
    /// even when no rows moved in between.
    func testBackgroundReplyReadDoesNotCrossAForegroundReturn() async {
        let (app, _, dashboard) = makeAppState()
        app.activeSessionId = "stored-a"
        app.sessions = [session("stored-a")]
        app.isSceneActive = false
        app.dashboardTicketBridge = DashboardTicketBridge(baseURL: "https://one.example")
        app.chatOnScreenSender = { _, _ in }
        let prompt = ChatMessage(id: "local-q", role: .user, content: "Question", timestamp: "1")
        app.messages = [prompt]
        app.recordOwnTurnInFlight(sessionIDs: ["stored-a"], optimisticUserRowID: prompt.id,
                                  preSubmitOrderingBaseline: .positivelyEmpty)
        let target = ConduitNotificationTarget(profile: "default", sessionId: "stored-a",
                                               dashboardID: dashboard, type: "response.ready")
        func payload(id: String, answer: String) -> [String: Any] {
            ["session_id": "stored-a", "pagination": ["limit": 120, "offset": 0, "order": "latest"],
             "messages": [["id": "q", "role": "user", "content": "Question"],
                          ["id": id, "role": "assistant", "content": answer]]]
        }
        let first = await app.prefetchBackgroundReply(target) { _, _ in
            payload(id: "a", answer: "Answer")
        }
        XCTAssertEqual(first, .newData)
        XCTAssertEqual(app.chatRowsOnScreen.last?.content, "Answer")

        let interrupted = await app.prefetchBackgroundReply(target) { _, _ in
            app.isSceneActive = true
            app.isSceneActive = false
            return payload(id: "a2", answer: "New answer")
        }
        XCTAssertEqual(interrupted, .noData, "The brief return invalidates the older read")
        XCTAssertEqual(app.chatRowsOnScreen.last?.content, "Answer", "The first copy stays as it was")
    }

    /// A send queued over a background reply copy takes the live path once
    /// the live transcript is there, rather than waiting for an unrelated
    /// connection or chat event.
    func testAQueuedSendRetiresABackgroundReplyCopyOverItsTranscript() async throws {
        let sent = SentPrompts()
        let (app, _, dashboard) = makeAppState(
            lifecycleOperations: ChatResumeLifecycleOperations(sendPrompt: { _, sessionID, text in
                sent.prompts.append((sessionID, text))
                return .accepted
            })
        )
        app.activeSessionId = "stored-a"
        app.sessions = [session("stored-a")]
        app.isSceneActive = false
        app.dashboardTicketBridge = DashboardTicketBridge(baseURL: "https://one.example")
        app.chatOnScreenSender = { _, _ in }
        let prompt = ChatMessage(id: "local-q", role: .user, content: "Question", timestamp: "1")
        app.messages = [prompt]
        app.recordOwnTurnInFlight(sessionIDs: ["stored-a"], optimisticUserRowID: prompt.id,
                                  preSubmitOrderingBaseline: .positivelyEmpty)
        let target = ConduitNotificationTarget(profile: "default", sessionId: "stored-a",
                                               dashboardID: dashboard, type: "response.ready")
        let prefetched = await app.prefetchBackgroundReply(target) { _, _ in
            ["session_id": "stored-a", "pagination": ["limit": 120, "offset": 0, "order": "latest"],
             "messages": [["id": "q", "role": "user", "content": "Question"],
                          ["id": "a", "role": "assistant", "content": "Answer"]]]
        }
        XCTAssertEqual(prefetched, .newData)
        XCTAssertFalse(ChatView.liveTurn(in: app).isShown,
                       "The copy hides the unfinished live projection")
        app.isSceneActive = true
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        app.connection = connection
        app.client = HermesClient(connection: connection, profile: "default")
        app.isConnecting = false
        app.isConnected = true

        XCTAssertTrue(app.sendWhenConnected("Next question", replyReference: nil))
        XCTAssertNotNil(app.pendingComposerSend)
        app.settlePendingComposerSend()

        XCTAssertNil(app.offlineChatPresentation, "The copy yields to the live chat")
        await waitUntil { sent.prompts.count == 1 }
        XCTAssertEqual(sent.prompts.map { $0.text }, ["Next question"])
        XCTAssertNil(app.pendingComposerSend)
    }

    func testBackgroundReplyPageCannotReplaceAQueuedPromptAfterItsOverlap() async {
        let (app, store, dashboard) = makeAppState()
        app.activeSessionId = "stored-a"
        app.sessions = [session("stored-a")]
        app.isSceneActive = false
        app.dashboardTicketBridge = DashboardTicketBridge(baseURL: "https://one.example")
        let visible = [
            ChatMessage(id: "anchor", role: .assistant, content: "Working", timestamp: "1"),
            ChatMessage(id: "queued", role: .user, content: "Next question", timestamp: "2")
        ]
        app.messages = visible
        app.shownChat.durablePersistedRowIDs = ["anchor"]
        store.record(dashboardID: dashboard, profile: "default", sessionID: "stored-a",
                     title: "A", messages: visible, sessions: app.sessions)
        let target = ConduitNotificationTarget(profile: "default", sessionId: "stored-a",
                                               dashboardID: dashboard, type: "response.ready")
        let result = await app.prefetchBackgroundReply(target) { _, _ in
            ["session_id": "stored-a", "pagination": ["limit": 2, "offset": 0, "order": "latest"],
             "messages": [["id": "anchor", "role": "assistant", "content": "Working"],
                          ["id": "answer", "role": "assistant", "content": "Finished"]]]
        }
        XCTAssertEqual(result, .noData)
        XCTAssertEqual(app.chatRowsOnScreen, visible)
        XCTAssertEqual(store.loadTranscript("stored-a", dashboardID: dashboard, profile: "default")?.messages.last?.id, "queued")
    }

    func testPresentingTheCopyNeverFeedsLiveStateOrTheViewport() throws {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        let revision = appState.chatTranscriptRevision
        let transition = appState.chatViewportTransitionGeneration
        let identity = appState.activeChatScrollSessionIdentity

        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)

        let presentation = try XCTUnwrap(appState.offlineChatPresentation)
        XCTAssertEqual(presentation.displayedSessionID, "stored-a")
        XCTAssertEqual(presentation.displayedMessages.map(\.id), ["u1", "a1"])
        XCTAssertEqual(appState.displayedChatTitle, "A")
        // Not evidence: nothing the live paths read changed.
        XCTAssertTrue(appState.messages.isEmpty)
        XCTAssertTrue(appState.sessions.isEmpty)
        XCTAssertNil(appState.activeSessionId)
        XCTAssertNil(appState.persistedTranscriptWindow)
        XCTAssertFalse(appState.canLoadEarlierMessagesForActiveConversation)
        // Viewport (#147/#193): no transcript revision, transition, or scroll
        // identity change. The chat view draws the copy's rows under the
        // copy's own key until its chat resumes (#1533).
        XCTAssertEqual(appState.chatTranscriptRevision, revision)
        XCTAssertEqual(appState.chatViewportTransitionGeneration, transition)
        XCTAssertEqual(appState.activeChatScrollSessionIdentity, identity)
        XCTAssertEqual(appState.chatRowsOnScreen.map(\.id), ["u1", "a1"])
        XCTAssertEqual(appState.savedCopyScrollSessionKey, ChatScrollSessionKey(profile: "default", sessionID: "stored-a"))
        // Read-only.
        XCTAssertFalse(appState.composerIsEnabled)
        XCTAssertEqual(appState.composerAction(hasText: true, hasAttachments: false), .unavailable)
    }

    func testASavedCopyTakesItsOwnRowsDMAuthorAndNoTitleMenu() throws {
        let (appState, store, dashboard) = makeAppState()
        var listed = session("stored-a")
        listed.inboundDMAuthor = "cora"
        appState.sessions = [listed, session("stored-b")]
        seedCopy(store, dashboard: dashboard)

        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)

        XCTAssertEqual(appState.offlineChatPresentation?.displayedSessionID, "stored-a")
        XCTAssertEqual(appState.chatOnScreenInboundDMAuthor, "cora")
        XCTAssertNil(appState.chatOnScreenSessionSummary, "Rename and Delete stay off a saved copy")
    }

    /// Offline from launch the live list is empty, and only the saved one
    /// has the copy's row.
    func testASavedCopyTakesItsDMAuthorFromTheSavedListWhileNoLiveOneIsIn() throws {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        XCTAssertEqual(appState.offlineChatPresentation?.displayedSessionID, "stored-a")
        var listed = session("stored-a")
        listed.inboundDMAuthor = "cora"
        appState.sessions = []
        appState.savedChatList = SavedChatListPresentation(
            dashboardID: dashboard,
            profile: "default",
            list: SavedChatList.capture(
                sessions: [listed, session("stored-b")],
                cronSessions: [],
                isPinned: { _ in false },
                voiceTags: [:],
                projects: [],
                supportsProjects: false
            )
        )

        XCTAssertEqual(appState.chatOnScreenInboundDMAuthor, "cora")
        XCTAssertNil(appState.chatOnScreenSessionSummary, "Rename and Delete stay off a saved copy")
    }

    func testASavedCopyNeverTakesAnotherChatsDMAuthor() throws {
        let (appState, store, dashboard) = makeAppState()
        var original = session("stored-a")
        original.alternateIds = ["runtime-x"]
        store.record(
            dashboardID: dashboard, profile: "default", sessionID: "stored-a", title: "A",
            messages: [ChatMessage(id: "u1", role: .user, content: "Question", timestamp: "1")],
            sessions: [original]
        )
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        XCTAssertEqual(appState.offlineChatPresentation?.displayedSessionID, "stored-a")

        // Hermes handed A's old runtime id to B.
        var other = session("stored-b")
        other.alternateIds = ["runtime-x"]
        other.inboundDMAuthor = "wrong-sender"
        appState.sessions = [other]

        XCTAssertNil(appState.chatOnScreenInboundDMAuthor)
        XCTAssertNil(appState.chatOnScreenSessionSummary)

        // Nor one listed under A's id that names another stored chat.
        var reused = session("stored-a")
        reused.storedSessionId = "stored-b"
        reused.inboundDMAuthor = "wrong-sender"
        appState.sessions = [reused]
        XCTAssertNil(appState.chatOnScreenInboundDMAuthor)
    }

    /// A saved copy of another chat never shows the live chat's reply
    /// speeds (#3419).
    func testASavedCopyOfAnotherChatShowsNoReplySpeeds() throws {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        appState.activeSessionId = "live-b"
        appState.openChatReplySpeeds = ReplySpeeds(chatID: "live-b", byRow: [1: 40], unsaved: 30)
        XCTAssertNotNil(appState.replySpeedsOnScreen)
        XCTAssertNotNil(appState.savedCopyScrollSessionKey, "The copy is drawn under its own key")

        let rows = ChatRowState(appState)
        XCTAssertTrue(rows.replySpeeds.isEmpty)
        XCTAssertNil(rows.unsavedReplySpeed)
    }

    /// Issue 3560: the Context sheet's Prompt cache row hides under a saved
    /// copy of another chat, as Reply speed does.
    func testASavedCopyOfAnotherChatShowsNoPromptCache() throws {
        let (live, _, _) = makeAppState()
        live.activeSessionId = "live-b"
        live.updateChatRuntimeState { $0.promptCacheWarmUntil = 1_900_000_000 }
        XCTAssertNil(live.savedCopyScrollSessionKey)
        XCTAssertEqual(live.promptCacheWarmUntilOnScreen, 1_900_000_000, "the open chat's own deadline shows")

        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        appState.activeSessionId = "live-b"
        // Set after the switch, which clears the chat left's deadline.
        appState.updateChatRuntimeState { $0.promptCacheWarmUntil = 1_900_000_000 }
        XCTAssertNotNil(appState.savedCopyScrollSessionKey, "The copy is drawn under its own key")
        XCTAssertEqual(appState.chatRuntimeState.promptCacheWarmUntil, 1_900_000_000)
        XCTAssertNil(appState.promptCacheWarmUntilOnScreen)
    }

    /// While Hermes is on its way the copy reads as the chat and takes a
    /// message to send once the chat is ready. Only a real offline state
    /// calls it a copy.
    func testTheCopyReadsAsTheChatWhileHermesIsOnItsWay() {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        let placeholder = AppLocalization.string("Message \(appState.profileDisplayName(appState.activeProfile))…")

        appState.isConnecting = true
        XCTAssertEqual(appState.composerPlaceholder, placeholder)
        XCTAssertTrue(appState.composerWaitsForChat)
        XCTAssertEqual(appState.composerAction(hasText: true, hasAttachments: false), .send)
        XCTAssertEqual(
            appState.composerAction(hasText: true, hasAttachments: true), .unavailable,
            "Attachments wait for the chat itself"
        )
        appState.isConnecting = false
        appState.isConnected = true
        XCTAssertEqual(appState.composerPlaceholder, placeholder)
        XCTAssertTrue(appState.composerTakesText)
        XCTAssertFalse(appState.composerIsEnabled, "Its controls wait until the chat itself lands")

        appState.isConnected = false
        XCTAssertEqual(appState.composerPlaceholder, AppLocalization.string("Read-only saved copy"))
        XCTAssertFalse(appState.composerWaitsForChat)
        XCTAssertFalse(appState.composerTakesText)
        // With no network an attempt made anyway doesn't make it read as
        // the chat again: it stays a copy.
        appState.networkPathUsable = false
        appState.isConnecting = true
        XCTAssertEqual(appState.composerPlaceholder, AppLocalization.string("Read-only saved copy"))
        XCTAssertFalse(appState.composerWaitsForChat)
        XCTAssertFalse(appState.composerTakesText)
        appState.isConnecting = false
        appState.networkPathUsable = true
    }

    /// Guest access stage 2 (#5002 review): a Private guest's chat saved in the
    /// list before it was known as one stays out once it is.
    func testTheSavedListLeavesOutPrivateGuestChats() throws {
        let (appState, store, dashboard) = makeAppState()
        seedChatList(store, dashboard: dashboard, sessions: [session("stored-a"), session("mei-private")])
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        appState.guestPrivateSessions[dashboard] = ["mei-private"]
        XCTAssertEqual(appState.listedSessions.map(\.id), ["stored-a"])
    }

    /// A chat tapped in the saved list shows at once (its saved copy, or its
    /// title while it opens) and opens nothing until the live list lands.
    func testPickingASavedChatShowsItAtOnceWithoutOpeningIt() throws {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        seedChatList(store, dashboard: dashboard, sessions: [session("stored-a"), session("stored-b")])
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        let rows = appState.listedSessions
        XCTAssertEqual(rows.map(\.id), ["stored-a", "stored-b"])

        appState.openListedSession(rows[1])
        var presentation = try XCTUnwrap(appState.offlineChatPresentation)
        XCTAssertEqual(presentation.picked?.title, "stored-b")
        XCTAssertNil(presentation.displayedSessionID, "No saved copy of that chat: its title shows while it opens")
        XCTAssertTrue(presentation.displayedMessages.isEmpty)
        XCTAssertEqual(appState.displayedChatTitle, "stored-b")

        appState.openListedSession(rows[0])
        presentation = try XCTUnwrap(appState.offlineChatPresentation)
        XCTAssertEqual(presentation.displayedMessages.map(\.id), ["u1", "a1"])
        XCTAssertEqual(appState.chatPickedFromSavedListIDForTesting, "stored-a", "The latest tap is the one that opens")
        XCTAssertEqual(appState.chatRowsOnScreen.map(\.id), ["u1", "a1"])
        XCTAssertEqual(
            appState.savedCopyScrollSessionKey, ChatScrollSessionKey(profile: "default", sessionID: "stored-a"),
            "Drawn as the picked chat, not as the chat under it"
        )
        // Nothing live moved.
        XCTAssertNil(appState.activeSessionId)
        XCTAssertTrue(appState.messages.isEmpty)
        XCTAssertTrue(appState.sessions.isEmpty)
    }

    /// New Chat tapped after a chat was picked in the saved list is what
    /// shows and opens; a chat picked after it takes over again.
    func testNewChatAndAPickedChatTakeOverFromEachOther() throws {
        let (appState, store, dashboard) = makeAppState()
        appState.showLogin = false
        seedCopy(store, dashboard: dashboard)
        seedChatList(store, dashboard: dashboard, sessions: [session("stored-a"), session("stored-b")])
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        appState.isConnecting = true
        appState.openListedSession(appState.listedSessions[1])
        XCTAssertEqual(appState.offlineChatPresentation?.isPickedChat, true)

        appState.startNewChat()
        XCTAssertTrue(appState.showsPendingNewChat)
        XCTAssertNil(appState.chatPickedFromSavedListIDForTesting, "the new chat opens, not the chat picked before it")
        XCTAssertNil(appState.offlineChatPresentation)

        appState.openListedSession(appState.listedSessions[0])
        XCTAssertFalse(appState.showsPendingNewChat, "a chat picked after New Chat takes over")
        XCTAssertEqual(appState.chatPickedFromSavedListIDForTesting, "stored-a")
    }

    func testAuthoritativeTranscriptReplacesTheCopyWholesale() {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)

        let applied = appState.applyChatResume(
            SessionResumeResult(
                sessionId: "stored-a",
                messages: [ChatMessage(id: "server-1", role: .assistant, content: "Fresh", timestamp: "9")],
                snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
            )
        )

        XCTAssertTrue(applied)
        XCTAssertNil(appState.offlineChatPresentation)
        XCTAssertEqual(appState.messages.map(\.id), ["server-1"], "No cached row survives the server's answer")
    }

    func testEmptyAuthoritativeConversationAlsoReplacesTheCopy() {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)

        _ = appState.applyChatResume(
            SessionResumeResult(
                sessionId: "stored-a",
                messages: [],
                snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
            )
        )

        XCTAssertNil(appState.offlineChatPresentation)
        XCTAssertTrue(appState.messages.isEmpty)
    }

    func testCopyIsNotShownOverALiveTranscript() {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.messages = [ChatMessage(id: "live", role: .user, content: "Live", timestamp: "1")]

        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)

        XCTAssertNil(appState.offlineChatPresentation)
    }

    // MARK: - Sidebar

    /// With nothing saved and the list on its way, the Chats list says it's
    /// loading, not that there are no chats. A live list that came back
    /// empty is empty.
    func testChatsListSaysItIsLoadingWhileItsFirstListIsOnItsWay() async {
        XCTAssertEqual(
            SidebarOfflineLayout.visibility(showingProjects: false, displayedSessionsEmpty: true, isLoadingList: true),
            .init(liveSections: true, emptyState: false, loadingState: true)
        )
        XCTAssertEqual(
            SidebarOfflineLayout.visibility(showingProjects: false, displayedSessionsEmpty: true, isLoadingList: false),
            .init(liveSections: true, emptyState: true, loadingState: false)
        )
        XCTAssertEqual(
            SidebarOfflineLayout.visibility(showingProjects: false, displayedSessionsEmpty: false, isLoadingList: true),
            .init(liveSections: true, emptyState: false, loadingState: false)
        )
        XCTAssertEqual(
            SidebarOfflineLayout.visibility(showingProjects: true, displayedSessionsEmpty: true, isLoadingList: true),
            .init(liveSections: false, emptyState: false, loadingState: false)
        )

        let (appState, store, dashboard) = makeAppState(sessionCatalogLoader: { _ in [] })
        appState.isConnecting = true
        XCTAssertTrue(appState.isLoadingChatList)

        seedChatList(store, dashboard: dashboard, sessions: [session("stored-a")])
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        XCTAssertFalse(appState.isLoadingChatList, "The saved rows stand in while it loads")

        await appState.loadSessions()
        XCTAssertFalse(appState.isLoadingChatList)
        XCTAssertTrue(appState.listedSessions.isEmpty)
    }

    /// A saved row's time is worked out again at launch from its instant,
    /// the way the live list formats it, so yesterday's row doesn't still
    /// show only a time. A row without a plausible instant keeps its saved
    /// label.
    func testSavedRowTimesAreWorkedOutAgainFromTheirInstants() {
        var dated = session("dated")
        dated.updatedLabel = "9:41 AM"
        dated.lastActivityAt = 1_790_000_000
        var undated = session("undated")
        undated.updatedLabel = "saved label"
        var zero = session("zero")
        zero.updatedLabel = "zero label"
        zero.lastActivityAt = 0
        var future = session("future")
        future.updatedLabel = "future label"
        future.lastActivityAt = 1_790_000_000 + 7 * 86_400
        var run = session("run", source: .cron)
        run.lastActivityAt = 1_790_000_000

        let list = SavedChatList.capture(
            sessions: [dated, undated, zero, future],
            cronSessions: [run],
            isPinned: { _ in false },
            voiceTags: [:],
            projects: [],
            supportsProjects: false
        ).relabeled(now: Date(timeIntervalSince1970: 1_790_000_000))

        let expected = MessageNormalizer.formattedSessionTimestamp(1_790_000_000)
        XCTAssertEqual(list.sessions.map(\.updatedLabel), [expected, "saved label", "zero label", "future label"])
        XCTAssertEqual(list.cronSessions.map(\.updatedLabel), [expected])
    }

    // MARK: - Unreachable server vs. sign-in

    func testUnreachableRestoreKeepsTheCopyInsteadOfSignIn() {
        for failure: ConnectionFailure in [.offline, .localNetworkDenied, .hostNotFound, .unreachable, .connectionRefused, .timedOut, .dashboardUnavailable, .accessDenied] {
            let (appState, store, dashboard) = makeAppState()
            seedCopy(store, dashboard: dashboard)
            appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
            appState.showLogin = false

            XCTAssertTrue(appState.presentCredentialRestoreFailure(failure, switchGeneration: nil))

            XCTAssertFalse(appState.showLogin, "\(failure)")
            XCTAssertNotNil(appState.offlineChatPresentation, "\(failure)")
            XCTAssertEqual(appState.lastConnectionFailure, failure)
            XCTAssertFalse(appState.isConnecting)
            // Matches the saved-ticket path: recovery pending, never left
            // .synchronizing by the native-OAuth cold-launch restore.
            XCTAssertEqual(appState.turnState, .reconnecting, "\(failure)")
        }
    }

    func testAuthenticationFailureStillGoesToSignIn() {
        for failure: ConnectionFailure in [.authenticationRejected, .loginRequired, .rateLimited, .tlsUntrusted] {
            let (appState, store, dashboard) = makeAppState()
            seedCopy(store, dashboard: dashboard)
            appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
            appState.showLogin = false

            _ = appState.presentCredentialRestoreFailure(failure, switchGeneration: nil)

            XCTAssertTrue(appState.showLogin, "\(failure)")
            XCTAssertNil(
                appState.offlineChatPresentation,
                "An auth failure must not keep the copy in memory for the next sign-in (\(failure))"
            )
        }
    }

    func testSignInFromTheCopyLeavesNoCopyInMemory() {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        appState.showLogin = false

        appState.signInFromOfflineChat()

        XCTAssertTrue(appState.showLogin)
        XCTAssertNil(appState.offlineChatPresentation)
        XCTAssertNotNil(store.load(dashboardID: dashboard, profile: "default"), "Files stay until a wipe boundary")
    }

    func testReadAloudIsInertOverTheCopy() throws {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        let row = try XCTUnwrap(appState.offlineChatPresentation?.displayedMessages.last)

        appState.toggleReadAloud(message: row)

        XCTAssertNil(appState.errorMessage, "Read aloud must not surface a gateway error over the saved copy")
        XCTAssertFalse(appState.messageReadAloudController.isActiveMessage(row.id))
    }

    /// Re-selecting the same server with saved (non-Face ID) credentials
    /// mirrors cold launch: the copy shows, and an unreachable server keeps
    /// it instead of sending the user to sign-in.
    func testDashboardReselectWithSavedCredentialsKeepsTheCopyWhenUnreachable() async {
        let loopback = SavedDashboard(id: UUID(), label: "Local", normalizedURL: "http://127.0.0.1:1")
        let (appState, store, _) = makeAppState(
            registry: SavedDashboardRegistry(activeDashboardID: loopback.id, dashboards: [loopback])
        )
        seedCopy(store, dashboard: loopback.id)
        // The in-memory keychain every multi-dashboard suite uses: an
        // unsigned simulator test host (CODE_SIGNING_ALLOWED=NO, as in the
        // gate and hosted CI) can't write the system keychain, so the saved
        // credentials would silently not exist and the switch would take
        // the no-credentials branch instead. Restoring the system backend
        // discards the in-memory credentials, so no separate clear is needed.
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        addTeardownBlock { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: loopback.normalizedURL, username: "hermes", password: "unused", requiresFaceID: false),
            dashboardID: loopback.id
        )

        await appState.switchDashboard(to: loopback.id)

        XCTAssertFalse(appState.showLogin)
        XCTAssertEqual(appState.offlineChatPresentation?.displayedSessionID, "stored-a")
        XCTAssertEqual(appState.turnState, .reconnecting)
    }

    /// Account boundary: A's saved conversations must never be presented to
    /// B on the same dashboard. A's credentials are rejected (files wiped),
    /// B signs in interactively (files wiped again before connect), and a
    /// later offline cold launch finds nothing of A's.
    func testAuthFailureThenOtherAccountSignInNeverPresentsTheFirstAccountsCopy() {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard) // account A

        _ = appState.presentCredentialRestoreFailure(.authenticationRejected, switchGeneration: nil)
        XCTAssertNil(store.load(dashboardID: dashboard, profile: "default"),
                     "An authentication failure wipes the dashboard's saved files")

        seedCopy(store, dashboard: dashboard) // anything left behind by A
        appState.prepareInteractiveSignIn(baseURL: "https://one.example") // account B signs in

        let (relaunched, _, _) = makeAppState(sharing: store, dashboard: dashboard)
        relaunched.presentOfflineChatIfAvailable(dashboardID: dashboard)
        XCTAssertNil(relaunched.offlineChatPresentation, "B's offline cold launch must not show A's transcript")
    }

    func testUnreachableFailureKeepsTheSavedFiles() {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)

        _ = appState.presentCredentialRestoreFailure(.offline, switchGeneration: nil)

        XCTAssertNotNil(store.load(dashboardID: dashboard, profile: "default"))
    }

    func testUnreachableRestoreWithoutACopyGoesToSignIn() {
        let (appState, _, _) = makeAppState()
        appState.showLogin = false

        _ = appState.presentCredentialRestoreFailure(.offline, switchGeneration: nil)

        XCTAssertTrue(appState.showLogin)
    }

    // MARK: - Recording

    func testRecordsOnlyConnectedAuthoritativeState() throws {
        let (appState, store, dashboard) = makeAppState()
        appState.sessions = [session("stored-a")]
        appState.activeSessionId = "stored-a"
        appState.messages = [ChatMessage(id: "live", role: .user, content: "Live", timestamp: "1")]

        appState.recordOfflineChatCopy()
        XCTAssertNil(store.load(dashboardID: dashboard, profile: "default"), "Disconnected state is never recorded")

        appState.isConnected = true
        appState.recordOfflineChatCopy()
        XCTAssertEqual(store.loadTranscript("stored-a", dashboardID: dashboard, profile: "default")?.messages.map(\.id), ["live"])
    }

    /// Servers that report a runtime `session_id` distinct from the durable
    /// stored id: the transcript must be keyed like its saved session-list
    /// row, or the sidebar shows the displayed chat as "Not saved offline".
    func testTranscriptIsKeyedLikeItsSessionRowWhenRuntimeAndStoredIdsDiffer() throws {
        let (appState, store, dashboard) = makeAppState()
        var row = session("runtime-1")
        row.storedSessionId = "stored-1"
        appState.sessions = [row]
        appState.activeSessionId = "runtime-1"
        appState.messages = [ChatMessage(id: "live", role: .user, content: "Live", timestamp: "1")]
        appState.isConnected = true

        appState.recordOfflineChatCopy()

        let snapshot = try XCTUnwrap(store.load(dashboardID: dashboard, profile: "default"))
        XCTAssertEqual(snapshot.sessions.map(\.id), ["stored-1"])
        XCTAssertEqual(snapshot.lastSessionID, "stored-1")
        XCTAssertNotNil(snapshot.transcript(for: "stored-1"))
        XCTAssertNil(snapshot.transcript(for: "runtime-1"))

        // Cold launch: the displayed transcript and its sidebar row agree.
        let (relaunched, _, _) = makeAppState(sharing: store, dashboard: dashboard)
        relaunched.presentOfflineChatIfAvailable(dashboardID: dashboard)
        let presentation = try XCTUnwrap(relaunched.offlineChatPresentation)
        let displayed = try XCTUnwrap(presentation.displayedSessionID)
        XCTAssertTrue(presentation.snapshot.sessions.contains { $0.id == displayed })
    }

    /// Recording while the live catalog is empty (not loaded yet) resolves
    /// the key from the saved session list's aliases, drops the transcript
    /// stored under the conversation's other id, and keeps the sidebar row
    /// matching its transcript.
    func testRecordWithEmptyCatalogKeysTranscriptByTheSavedRow() throws {
        let (appState, store, dashboard) = makeAppState()
        var row = session("runtime-1")
        row.storedSessionId = "stored-1"
        store.record(
            dashboardID: dashboard,
            profile: "default",
            sessionID: "stored-1",
            title: "One",
            messages: [ChatMessage(id: "old", role: .user, content: "Old", timestamp: "1")],
            sessions: [row]
        )
        // A transcript an earlier build stored under the runtime id.
        store.record(
            dashboardID: dashboard,
            profile: "default",
            sessionID: "runtime-1",
            title: "One",
            messages: [ChatMessage(id: "orphan", role: .user, content: "Orphan", timestamp: "1")],
            sessions: []
        )

        appState.sessions = []
        appState.activeSessionId = "runtime-1"
        appState.messages = [ChatMessage(id: "new", role: .user, content: "New", timestamp: "2")]
        appState.isConnected = true
        appState.recordOfflineChatCopy()

        let snapshot = try XCTUnwrap(store.load(dashboardID: dashboard, profile: "default"))
        XCTAssertEqual(snapshot.sessions.map(\.id), ["stored-1"], "An empty catalog never erases the saved list")
        XCTAssertEqual(store.loadTranscript("stored-1", dashboardID: dashboard, profile: "default")?.messages.map(\.id), ["new"])
        XCTAssertNil(snapshot.transcript(for: "runtime-1"), "The differently keyed transcript is dropped")
        XCTAssertNil(store.loadTranscript("runtime-1", dashboardID: dashboard, profile: "default"), "and its rows with it")
        XCTAssertEqual(snapshot.lastSessionID, "stored-1")
        XCTAssertTrue(snapshot.sessions.contains { snapshot.transcript(for: $0.id) != nil })
    }

    func testRecordWithNoResolvableDurableIdWritesNothing() {
        let (appState, store, dashboard) = makeAppState()
        appState.sessions = []
        appState.activeSessionId = "runtime-unknown"
        appState.messages = [ChatMessage(id: "live", role: .user, content: "Live", timestamp: "1")]
        appState.isConnected = true

        appState.recordOfflineChatCopy()

        XCTAssertNil(store.load(dashboardID: dashboard, profile: "default"))
    }

    func testProfileChangeDismissesTheCopy() {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        XCTAssertNotNil(appState.offlineChatPresentation)

        appState.setActiveProfileForTesting("work")

        XCTAssertNil(appState.offlineChatPresentation, "A copy saved for one profile never shows under another")
    }

    func testBackgroundFlushRecordsTheOnScreenConversation() throws {
        let (appState, store, dashboard) = makeAppState()
        appState.connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        appState.isConnected = true
        appState.sessions = [session("stored-a")]
        appState.activeSessionId = "stored-a"
        appState.messages = [ChatMessage(id: "live", role: .assistant, content: "Answer", timestamp: "1")]

        appState.handleScenePhase(.background)

        let snapshot = try XCTUnwrap(store.load(dashboardID: dashboard, profile: "default"))
        XCTAssertEqual(snapshot.lastSessionID, "stored-a")
    }

    // MARK: - Wipes

    /// A PDF, video, or picture that couldn't render is remembered by key and
    /// size, so its row doesn't read it again; a replaced file gets another
    /// try and Sign Out's purge clears it (issue 4135).
    func testAFailedPreviewIsRememberedUntilTheFileChangesOrTheCacheIsPurged() async {
        let key = ArtifactsListKey.thumbnailCacheKey(
            dashboard: nil, profile: "default", path: "/root/out/broken.pdf"
        )
        let failedAtOneSize = ArtifactThumbnailCache.unrenderableKey(for: key, size: 1024)
        let failedAtAnother = ArtifactThumbnailCache.unrenderableKey(for: key, size: 2048)
        XCTAssertFalse(ArtifactThumbnailCache.isUnrenderable(forKey: failedAtOneSize))

        let started = ArtifactThumbnailCache.currentGeneration
        ArtifactThumbnailCache.markUnrenderable(forKey: failedAtOneSize, generation: started)
        XCTAssertTrue(ArtifactThumbnailCache.isUnrenderable(forKey: failedAtOneSize))
        XCTAssertFalse(
            ArtifactThumbnailCache.isUnrenderable(forKey: failedAtAnother),
            "A file replaced at the same path gets another try"
        )

        await ArtifactThumbnailCache.purge().value
        XCTAssertFalse(ArtifactThumbnailCache.isUnrenderable(forKey: failedAtOneSize))

        // A render that fails after the purge, from a load begun before it,
        // leaves the file its promised try.
        ArtifactThumbnailCache.markUnrenderable(forKey: failedAtOneSize, generation: started)
        XCTAssertFalse(ArtifactThumbnailCache.isUnrenderable(forKey: failedAtOneSize))
    }

    /// A thumbnail is kept on the phone for the next launch, by key and
    /// size (a file replaced at the same path draws anew), and a purge takes
    /// the kept files too, and what a load begun before it finds.
    func testAnArtifactThumbnailIsKeptOnThePhoneUntilThePurge() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ArtifactThumbnails-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = ArtifactsListKey.thumbnailCacheKey(dashboard: nil, profile: "default", path: "/root/out/kept.png")
        let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        ArtifactThumbnailCache.store(image, forKey: key, size: 1024, generation: ArtifactThumbnailCache.currentGeneration, in: directory)
        let file = ArtifactThumbnailCache.diskFile(forKey: key, size: 1024, in: directory)
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: file.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        // The next launch: nothing in memory, the kept file draws.
        ArtifactThumbnailCache.shared.removeAllObjects()
        let kept = await ArtifactThumbnailCache.keptImage(forKey: key, size: 1024, generation: ArtifactThumbnailCache.currentGeneration, in: directory)
        XCTAssertNotNil(kept)
        XCTAssertNotNil(ArtifactThumbnailCache.shared.object(forKey: key), "held in memory once read")
        let replaced = await ArtifactThumbnailCache.keptImage(forKey: key, size: 2048, generation: ArtifactThumbnailCache.currentGeneration, in: directory)
        XCTAssertNil(replaced, "a file replaced at the same path draws anew")

        await ArtifactThumbnailCache.purge(in: directory).value
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNil(ArtifactThumbnailCache.shared.object(forKey: key))

        // A load that began before the purge keeps nothing, in memory or on
        // disk: its render lands after the folder went.
        let before = ArtifactThumbnailCache.currentGeneration
        await ArtifactThumbnailCache.purge(in: directory).value
        ArtifactThumbnailCache.store(image, forKey: key, size: 1024, generation: before, in: directory)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(ArtifactThumbnailCache.shared.object(forKey: key))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    /// A thumbnail with transparency is kept as PNG, so its clear parts
    /// stay clear; an opaque one as JPEG.
    func testAnArtifactThumbnailWithTransparencyIsKeptAsPNG() throws {
        let opaqueFormat = UIGraphicsImageRendererFormat()
        opaqueFormat.opaque = true
        let opaque = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4), format: opaqueFormat).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        let clearFormat = UIGraphicsImageRendererFormat()
        clearFormat.opaque = false
        let clear = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4), format: clearFormat).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }
        let jpeg = try XCTUnwrap(ArtifactThumbnailCache.encoded(opaque))
        let png = try XCTUnwrap(ArtifactThumbnailCache.encoded(clear))
        XCTAssertEqual(Array(jpeg.prefix(2)), [0xFF, 0xD8], "opaque is JPEG")
        XCTAssertEqual(Array(png.prefix(4)), [0x89, 0x50, 0x4E, 0x47], "transparent is PNG")
    }

    func testSignOutWipesTheCopy() {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        // The Artifacts page's thumbnails go with the chats' pictures
        // (issue 2512), and location's host pass with the sign-in it was
        // made from (issue 2482).
        let thumbnailKey = ArtifactsListKey.thumbnailCacheKey(dashboard: dashboard, profile: "default", path: "/root/out/map.png")
        ArtifactThumbnailCache.store(UIImage(), forKey: thumbnailKey)
        let pass = LocationHostPass(dashboardID: dashboard, baseURL: "https://one.example", headers: ["X-Hermes-Session-Token": "t"], expiresAt: nil, savedAt: Date())
        let passSaved = LocationKeychain.saveHostPass(pass)
        defer { LocationKeychain.clearHostPass() }

        appState.disconnect()

        XCTAssertNil(store.load(dashboardID: dashboard, profile: "default"))
        XCTAssertNil(appState.offlineChatPresentation)
        XCTAssertNil(ArtifactThumbnailCache.shared.object(forKey: thumbnailKey))
        if passSaved { XCTAssertNil(LocationKeychain.loadHostPass()) }
    }

    /// Another dashboard's host pass (the one sharing is bound to) stays
    /// through this one's Sign Out (issue 2482).
    func testSignOutKeepsAnotherDashboardsHostPass() throws {
        let (appState, _, _) = makeAppState()
        let pass = LocationHostPass(dashboardID: UUID(), baseURL: "https://two.example", headers: [:], expiresAt: nil, savedAt: Date())
        guard LocationKeychain.saveHostPass(pass) else { throw XCTSkip("No App Group Keychain in this test host") }
        defer { LocationKeychain.clearHostPass() }

        appState.disconnect()

        XCTAssertEqual(LocationKeychain.loadHostPass()?.dashboardID, pass.dashboardID)
    }

    /// Sign Out of a dashboard that isn't the one in use takes its own
    /// host pass too (issue 2482).
    func testSigningOutAnInactiveDashboardForgetsItsHostPass() throws {
        let active = SavedDashboard(id: UUID(), label: "One", normalizedURL: "https://one.example")
        let other = SavedDashboard(id: UUID(), label: "Two", normalizedURL: "https://two.example")
        let (appState, _, _) = makeAppState(
            registry: SavedDashboardRegistry(activeDashboardID: active.id, dashboards: [active, other])
        )
        let pass = LocationHostPass(dashboardID: other.id, baseURL: other.normalizedURL, headers: ["X-Hermes-Session-Token": "t"], expiresAt: nil, savedAt: Date())
        guard LocationKeychain.saveHostPass(pass) else { throw XCTSkip("No App Group Keychain in this test host") }
        defer { LocationKeychain.clearHostPass() }

        appState.signOutDashboard(other.id)
        XCTAssertNil(LocationKeychain.loadHostPass())
    }

    /// Deleting a chat takes its saved copy off the phone and off the
    /// screen, so the next launch can't show it as the saved copy (#1040).
    func testDeletingAChatRemovesItsSavedCopy() async throws {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        XCTAssertEqual(appState.offlineChatPresentation?.displayedSessionID, "stored-a")

        appState.widgetSessionMutationRequestOverride = { _, method, _ in
            method == "GET" ? ["runtime_revision": 3, "runtime_generation": 1] : ["ok": true]
        }
        var deleted = session("runtime-a")
        deleted.storedSessionId = "stored-a"

        let removed = await appState.deleteSession(deleted)

        XCTAssertTrue(removed)
        XCTAssertNil(appState.offlineChatPresentation)
        XCTAssertNil(store.loadTranscript("stored-a", dashboardID: dashboard, profile: "default"))
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        XCTAssertNil(appState.offlineChatPresentation?.displayedTranscript, "The next launch has no deleted chat to show")
    }

    func testRemovingAnInactiveDashboardWipesOnlyItsCopy() {
        // Removal saves the list first (issue 4710): the unsigned test host can't write the system Keychain.
        useInMemoryKeychain()
        let active = SavedDashboard(id: UUID(), label: "One", normalizedURL: "https://one.example")
        let other = SavedDashboard(id: UUID(), label: "Two", normalizedURL: "https://two.example")
        let (appState, store, _) = makeAppState(
            registry: SavedDashboardRegistry(activeDashboardID: active.id, dashboards: [active, other])
        )
        seedCopy(store, dashboard: active.id)
        seedCopy(store, dashboard: other.id)

        appState.removeDashboard(other.id)

        XCTAssertNil(store.load(dashboardID: other.id, profile: "default"))
        XCTAssertNotNil(store.load(dashboardID: active.id, profile: "default"))
    }

    /// A switch to another dashboard saves the outgoing one's Chats list as
    /// it shows and keeps its saved chats for the next visit there, and lists
    /// the target's own while it answers.
    func testDashboardSwitchKeepsEachDashboardsSavedChats() async {
        useInMemoryKeychain()
        let one = SavedDashboard(id: UUID(), label: "One", normalizedURL: "https://one.example")
        let loopback = SavedDashboard(id: UUID(), label: "Local", normalizedURL: "http://127.0.0.1:1")
        let live = [session("live-a"), session("live-b")]
        let (appState, store, _) = makeAppState(
            registry: SavedDashboardRegistry(activeDashboardID: one.id, dashboards: [one, loopback]),
            sessionCatalogLoader: { _ in live }
        )
        seedCopy(store, dashboard: one.id)
        seedCopy(store, dashboard: loopback.id)
        seedChatList(store, dashboard: loopback.id, sessions: [session("local-a")])
        // The closed port fails the restore as unreachable, which keeps
        // the target's saved chats up instead of sending it to sign-in.
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: loopback.normalizedURL, username: "hermes", password: "unused", requiresFaceID: false),
            dashboardID: loopback.id
        )
        appState.prepareChatResumeForConnection(to: one.normalizedURL, dashboardID: one.id)
        XCTAssertFalse(appState.prepareChatResumeForConnection(to: one.normalizedURL, dashboardID: one.id),
                       "Re-establishing the same server is not a switch")
        appState.connection = HermesConnection(baseUrl: one.normalizedURL, ticket: "ticket")
        appState.showLogin = false
        await appState.loadSessions()

        await appState.switchDashboard(to: loopback.id)

        XCTAssertEqual(appState.offlineChatPresentation?.dashboardID, loopback.id)
        XCTAssertTrue(appState.isShowingSavedChatList)
        XCTAssertEqual(appState.listedSessions.map(\.id), ["local-a"])
        XCTAssertNotNil(store.load(dashboardID: one.id, profile: "default"), "The outgoing dashboard's copy stays")
        XCTAssertEqual(store.loadChatList(dashboardID: one.id, profile: "default")?.sessions.map(\.id), ["live-a", "live-b"],
                       "The outgoing dashboard's list was saved as it showed")
    }

    /// Settings' Delete Saved Chats wipes every dashboard's saved chats and
    /// what of them shows. The list is saved again only from one Hermes
    /// sends after it.
    func testDeleteSavedChatsWipesEveryDashboardsSavedChats() async throws {
        let other = UUID()
        let live = [session("live-a")]
        let (appState, store, dashboard) = makeAppState(sessionCatalogLoader: { _ in live })
        seedCopy(store, dashboard: dashboard)
        seedChatList(store, dashboard: dashboard, sessions: [session("stored-a")])
        seedCopy(store, dashboard: other)
        seedChatList(store, dashboard: other, sessions: [session("other-a")])
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        XCTAssertNotNil(appState.offlineChatPresentation)
        XCTAssertTrue(appState.isShowingSavedChatList)

        appState.deleteSavedChats()

        let copy = try XCTUnwrap(appState.offlineChatPresentation, "Before the sign-in goes through, the copy keeps the app up")
        XCTAssertNil(copy.displayedTranscript, "with nothing saved left in it")
        XCTAssertNil(appState.savedChatList)
        XCTAssertTrue(appState.listedSessions.isEmpty)
        for id in [dashboard, other] {
            XCTAssertNil(store.load(dashboardID: id, profile: "default"))
            XCTAssertNil(store.loadChatList(dashboardID: id, profile: "default"))
        }

        appState.connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        appState.showLogin = false
        await appState.loadSessions()
        appState.deleteSavedChats()
        appState.recordSavedChatList()
        XCTAssertNil(store.loadChatList(dashboardID: dashboard, profile: "default"),
                     "The list already in memory isn't saved straight back")
        XCTAssertEqual(appState.listedSessions.map(\.id), ["live-a"], "The live list stays")

        await appState.loadSessions()
        appState.recordSavedChatList()
        let saved = try XCTUnwrap(store.loadChatList(dashboardID: dashboard, profile: "default"))
        XCTAssertEqual(saved.sessions.map(\.id), ["live-a"])
    }

    /// Delete Saved Chats while the server can't be reached keeps the app
    /// and its Retry up instead of falling back to the sign-in screen, with
    /// nothing saved left on screen.
    func testDeleteSavedChatsBeforeSignInKeepsTheAppUp() throws {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        appState.showLogin = false
        XCTAssertTrue(appState.presentCredentialRestoreFailure(.unreachable, switchGeneration: nil))
        XCTAssertNil(appState.connection)

        appState.deleteSavedChats()

        XCTAssertFalse(appState.showLogin)
        let copy = try XCTUnwrap(appState.offlineChatPresentation)
        XCTAssertNil(copy.displayedTranscript)
        XCTAssertTrue(copy.displayedMessages.isEmpty)
        XCTAssertEqual(appState.lastConnectionFailure, .unreachable)
        XCTAssertNil(store.load(dashboardID: dashboard, profile: "default"))
    }

    /// A copy waiting for Hermes, or picked in the saved list, stays one
    /// after Delete Saved Chats empties it: its error stays under the banner
    /// and a refusal still takes it down (issue 5287).
    func testDeleteSavedChatsKeepsWhatTheCopyWaitsFor() throws {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        let shown = try XCTUnwrap(appState.offlineChatPresentation)
        let picked = OfflineChatPresentation.PickedChat(title: "A", sessionIDs: ["stored-a"], durableSessionID: "stored-a")
        var waiting = OfflineChatPresentation(
            dashboardID: dashboard,
            profile: shown.profile,
            snapshot: shown.snapshot,
            displayedTranscript: shown.displayedTranscript,
            picked: picked
        )
        waiting.waitsForHermes = true
        appState.offlineChatPresentation = waiting
        XCTAssertNil(appState.connection)

        appState.deleteSavedChats()

        let copy = try XCTUnwrap(appState.offlineChatPresentation)
        XCTAssertTrue(copy.displayedMessages.isEmpty)
        XCTAssertEqual(copy.picked, picked)
        XCTAssertTrue(appState.copyWaitsForHermes)
        appState.dropCopyWaitingForHermes()
        XCTAssertNil(appState.offlineChatPresentation)
    }

    /// Offline with a Face ID dashboard: closing the Face ID sheet makes
    /// Conduit active again, which retries the restore. One unlock holds,
    /// so the retries don't bring the sheet back in a loop; a newly saved
    /// password or signing out of the dashboard asks again.
    /// Face ID passing while the scene is inactive (its prompt up) holds the
    /// privacy shield down until the scene is active again; leaving to the
    /// background ends the hold, so the switcher's snapshot is shielded.
    func testAFaceIDUnlockHoldsThePrivacyShieldDownUntilTheSceneIsActive() async {
        useInMemoryKeychain()
        let loopback = SavedDashboard(id: UUID(), label: "Local", normalizedURL: "http://127.0.0.1:1")
        let (appState, store, dashboard) = makeAppState(
            registry: SavedDashboardRegistry(activeDashboardID: loopback.id, dashboards: [loopback])
        )
        seedCopy(store, dashboard: dashboard)
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: loopback.normalizedURL, username: "hermes", password: "unused", requiresFaceID: true),
            dashboardID: dashboard
        )
        appState.noteScenePhase(.inactive, scene: AppState.mainWindowScene)
        appState.unlockWithFaceID = { true }

        appState.loadSavedConnection()
        await waitUntil { appState.faceIDUnlockedThisLaunch }
        XCTAssertTrue(appState.biometricUnlockAwaitsActive, "the prompt's inactive stretch holds the shield down")

        appState.noteScenePhase(.active, scene: AppState.mainWindowScene)
        XCTAssertFalse(appState.biometricUnlockAwaitsActive, "an active scene ends the hold")

        appState.biometricUnlockAwaitsActive = true
        appState.noteScenePhase(.background, scene: AppState.mainWindowScene)
        XCTAssertFalse(appState.biometricUnlockAwaitsActive, "leaving to the background ends it too")
    }

    /// An unlock in a scene whose first frame was already active, before
    /// any phase was handled, arms no hold, and a first frame counted
    /// active ends one already armed.
    func testAFaceIDUnlockInAnActiveFirstFrameHoldsNothing() {
        let (appState, _, _) = makeAppState()
        appState.countScenePhaseBeforeAnyHeard(.active, scene: AppState.mainWindowScene)
        appState.noteBiometricUnlockPassed()
        XCTAssertFalse(appState.biometricUnlockAwaitsActive, "already active: nothing to wait out")

        let (launching, _, _) = makeAppState()
        launching.noteBiometricUnlockPassed()
        XCTAssertTrue(launching.biometricUnlockAwaitsActive, "no phase yet: the launch's inactive stretch is ahead")
        launching.countScenePhaseBeforeAnyHeard(.active, scene: AppState.mainWindowScene)
        XCTAssertFalse(launching.biometricUnlockAwaitsActive, "a first frame counted active ends it")

        // A chat window still inactive keeps the merged phase inactive while
        // the main window goes to the background: the hold ends all the same.
        let windows = makeAppState().0
        windows.noteScenePhase(.inactive, scene: AppState.mainWindowScene)
        windows.noteScenePhase(.inactive, scene: "chat-window:a")
        windows.noteBiometricUnlockPassed()
        XCTAssertTrue(windows.biometricUnlockAwaitsActive)
        windows.noteScenePhase(.background, scene: AppState.mainWindowScene)
        XCTAssertFalse(windows.biometricUnlockAwaitsActive, "the main window left the prompt's stretch")
        windows.noteScenePhase(.inactive, scene: AppState.mainWindowScene)
        XCTAssertFalse(windows.biometricUnlockAwaitsActive, "a later inactive stretch shields again")

        // An unlock that lands while away holds nothing for the return.
        windows.noteScenePhase(.background, scene: AppState.mainWindowScene)
        windows.noteScenePhase(.background, scene: "chat-window:a")
        windows.noteBiometricUnlockPassed()
        XCTAssertFalse(windows.biometricUnlockAwaitsActive, "unlocked in the background: the return shields")
    }

    /// An inactive stretch past the prompt's own (the app switcher opened
    /// before the scene came back) is shielded again: the hold has a limit.
    func testAFaceIDUnlocksHoldEndsAtItsLimit() async {
        let (appState, _, _) = makeAppState()
        appState.biometricUnlockHoldLimit = 0.05
        appState.noteScenePhase(.inactive, scene: AppState.mainWindowScene)
        appState.noteBiometricUnlockPassed()
        XCTAssertTrue(appState.biometricUnlockAwaitsActive)
        await waitUntil { !appState.biometricUnlockAwaitsActive }
        XCTAssertFalse(appState.biometricUnlockAwaitsActive, "still inactive past the limit: shielded")

        // A newer unlock's hold isn't ended by an older one's limit.
        appState.biometricUnlockHoldLimit = 0.05
        appState.noteBiometricUnlockPassed()
        appState.biometricUnlockHoldLimit = 30
        appState.noteBiometricUnlockPassed()
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(appState.biometricUnlockAwaitsActive, "the first hold's limit passed, the newer one stands")
        appState.noteScenePhase(.active, scene: AppState.mainWindowScene)
        XCTAssertTrue(RootView.shouldShowPrivacyShield(
            scenePhase: .inactive, showLogin: false, showingContent: true, requiresBiometricLock: true,
            unlockAwaitsActive: appState.biometricUnlockAwaitsActive
        ))
    }

    func testOneFaceIDUnlockHoldsWhileTheServerCantBeReached() async {
        useInMemoryKeychain()
        // Loopback port 1: nothing listens, so the restore fails as
        // unreachable and the saved copy stays up.
        let loopback = SavedDashboard(id: UUID(), label: "Local", normalizedURL: "http://127.0.0.1:1")
        let (appState, store, dashboard) = makeAppState(
            registry: SavedDashboardRegistry(activeDashboardID: loopback.id, dashboards: [loopback])
        )
        seedCopy(store, dashboard: dashboard)
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: loopback.normalizedURL, username: "hermes", password: "unused", requiresFaceID: true),
            dashboardID: dashboard
        )
        var unlocks = 0
        appState.unlockWithFaceID = {
            unlocks += 1
            return true
        }
        let passwordTries: @MainActor () -> Int = {
            appState.connectionTimeline?.events.filter { $0.label.hasPrefix("Password sign-in") }.count ?? 0
        }

        appState.loadSavedConnection()
        await waitUntil { passwordTries() == 1 && !appState.isConnecting }
        XCTAssertEqual(unlocks, 1)
        XCTAssertNotNil(appState.offlineChatPresentation)
        XCTAssertNil(appState.connection)
        XCTAssertFalse(appState.showLogin)

        for round in 1...3 {
            // Each retry starts its own timeline.
            let previous = appState.connectionTimeline?.startedAt
            _ = appState.handleScenePhase(.inactive)
            _ = appState.handleScenePhase(.active)
            await waitUntil {
                appState.connectionTimeline?.startedAt != previous
                    && appState.connectionTimeline?.trigger.hasPrefix("retry from offline copy") == true
                    && passwordTries() == 1 && !appState.isConnecting
            }
            XCTAssertEqual(unlocks, 1, "Retry \(round) asked for Face ID again")
            XCTAssertNotNil(appState.offlineChatPresentation)
            XCTAssertFalse(appState.showLogin)
        }

        // A password saved later for the dashboard wasn't unlocked yet.
        let previous = appState.connectionTimeline?.startedAt
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: loopback.normalizedURL, username: "hermes", password: "changed", requiresFaceID: true),
            dashboardID: dashboard
        )
        appState.loadSavedConnection()
        await waitUntil {
            appState.connectionTimeline?.startedAt != previous && passwordTries() == 1 && !appState.isConnecting
        }
        XCTAssertEqual(unlocks, 2)

        appState.signOutDashboard(dashboard)
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: loopback.normalizedURL, username: "hermes", password: "changed", requiresFaceID: true),
            dashboardID: dashboard
        )
        appState.loadSavedConnection()
        await waitUntil { unlocks == 3 }
    }

    /// One Face ID unlock opens every saved dashboard for the launch: a
    /// switch to another Face ID dashboard doesn't ask again. One whose
    /// saved password was cleared since (sign-out, removal) asks again.
    func testOneFaceIDUnlockOpensEverySavedDashboardForTheLaunch() async {
        useInMemoryKeychain()
        let home = SavedDashboard(id: UUID(), label: "Home", normalizedURL: "http://127.0.0.1:1")
        let work = SavedDashboard(id: UUID(), label: "Work", normalizedURL: "http://127.0.0.1:2")
        let (appState, _, _) = makeAppState(
            registry: SavedDashboardRegistry(activeDashboardID: home.id, dashboards: [home, work])
        )
        func saved(_ dashboard: SavedDashboard) -> DashboardCredentials {
            DashboardCredentials(baseURL: dashboard.normalizedURL, username: "hermes", password: "unused", requiresFaceID: true)
        }
        var unlocks = 0
        appState.unlockWithFaceID = {
            unlocks += 1
            return true
        }

        await appState.restoreSavedCredentials(saved(home), dashboardID: home.id)
        XCTAssertEqual(unlocks, 1)

        await appState.restoreSavedCredentials(saved(work), dashboardID: work.id)
        XCTAssertEqual(unlocks, 1, "The launch's unlock covers the other dashboard")

        // A different password saved for it later (Edit Connection, no
        // sign-out) wasn't unlocked yet.
        let replaced = DashboardCredentials(baseURL: work.normalizedURL, username: "hermes", password: "changed", requiresFaceID: true)
        await appState.restoreSavedCredentials(replaced, dashboardID: work.id)
        XCTAssertEqual(unlocks, 2, "A replaced password asks again")

        appState.clearSavedPassword(dashboardID: work.id)
        await appState.restoreSavedCredentials(saved(work), dashboardID: work.id)
        XCTAssertEqual(unlocks, 3, "A cleared password asks again")
        await appState.restoreSavedCredentials(saved(work), dashboardID: work.id)
        XCTAssertEqual(unlocks, 3, "Its new unlock holds")

        // A refused first unlock opens nothing.
        let (fresh, freshStore, _) = makeAppState(
            registry: SavedDashboardRegistry(activeDashboardID: home.id, dashboards: [home, work])
        )
        seedCopy(freshStore, dashboard: home.id)
        seedCopy(freshStore, dashboard: work.id)
        fresh.phoneScreenIsAway = { false }
        // Records a password sign-in if a refused unlock went on to one.
        fresh.beginConnectionTimeline("test")
        var freshAsks = 0
        fresh.unlockWithFaceID = {
            freshAsks += 1
            return false
        }
        await fresh.restoreSavedCredentials(saved(home), dashboardID: home.id)
        XCTAssertTrue(fresh.showLogin, "A refused unlock goes to sign-in")
        XCTAssertNil(fresh.offlineChatPresentation, "and shows no saved chats")
        XCTAssertNotNil(fresh.connectionTimeline)
        XCTAssertNil(fresh.connectionTimeline?.events.first { $0.label.hasPrefix("Password sign-in") }, "and starts no sign-in")
        await fresh.restoreSavedCredentials(saved(work), dashboardID: work.id)
        XCTAssertEqual(freshAsks, 2)
        XCTAssertTrue(fresh.showLogin)
        XCTAssertNil(fresh.offlineChatPresentation)
        XCTAssertNil(fresh.connectionTimeline?.events.first { $0.label.hasPrefix("Password sign-in") })
    }

    /// A dashboard switch starts the phone's pins over until Hermes' arrive
    /// with its list. The saved rows keep the pins they showed until then,
    /// and only until then.
    func testSavedRowsKeepTheirPinsUntilTheLiveListLands() async {
        let live = [session("pinned"), session("plain")]
        let (appState, store, dashboard) = makeAppState(sessionCatalogLoader: { _ in live })
        store.recordChatList(
            SavedChatList.capture(
                sessions: live,
                cronSessions: [],
                isPinned: { $0.id == "pinned" },
                voiceTags: [:],
                projects: [],
                supportsProjects: false
            ),
            dashboardID: dashboard,
            profile: "default"
        )
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)

        XCTAssertTrue(appState.isSessionPinned(session("pinned")))
        XCTAssertFalse(appState.isSessionPinned(session("plain")))

        await appState.loadSessions()

        XCTAssertFalse(appState.isSessionPinned(session("pinned")), "The live list's pins decide once it lands")
    }

    // MARK: - Saved Chats list

    func testSavedChatListKeepsTheNewestRowsAndEveryPinnedOne() {
        let chats = (0..<(SavedChatList.maxSessions + 5)).map { session("s\($0)") }
        var archived = session("archived")
        archived.isArchived = true
        let runs = (0..<(SavedChatList.maxCronSessions + 3)).map { session("cron-\($0)", source: .cron) }
        let oldPinned = "s\(SavedChatList.maxSessions + 3)"
        let oldPinnedRun = "cron-\(SavedChatList.maxCronSessions + 1)"
        let project = ProjectSummary(
            id: "project",
            title: "Project",
            isHome: false,
            sessionCount: 1,
            previewSessions: [session("s1")]
        )

        let list = SavedChatList.capture(
            sessions: [archived] + chats,
            cronSessions: runs,
            isPinned: { [oldPinned, oldPinnedRun].contains($0.id) },
            voiceTags: [
                "s0": VoiceSessionTag(kind: .call, engine: "gemini-live"),
                oldPinned: VoiceSessionTag(kind: .job, parentID: "s0", parentTitle: "s0"),
                "s\(SavedChatList.maxSessions + 4)": VoiceSessionTag(kind: .classic),
            ],
            projects: [project],
            supportsProjects: true
        )

        XCTAssertEqual(list.sessions.count, SavedChatList.maxSessions + 1)
        XCTAssertEqual(list.sessions.first?.id, "s0")
        XCTAssertEqual(list.sessions.last?.id, oldPinned, "A pinned chat past the newest rows is kept")
        XCTAssertFalse(list.sessions.contains { $0.id == "archived" })
        XCTAssertEqual(list.cronSessions.count, SavedChatList.maxCronSessions + 1)
        XCTAssertEqual(list.cronSessions.last?.id, oldPinnedRun)
        XCTAssertEqual(Set(list.voiceTags.keys), ["s0", oldPinned], "Only the saved rows' tags are kept")
        XCTAssertEqual(list.projects, [project])
        XCTAssertTrue(list.supportsProjects)
    }

    func testSavedChatListIsKeptPerScopeBesideTheTranscriptsAndWipedWithThem() throws {
        let store = makeStore()
        let first = UUID()
        let second = UUID()
        var row = session("a")
        row.storedSessionId = "stored-a"
        row.preview = "First message"
        row.isUnread = true
        row.lastActivityAt = 1_790_000_000
        let list = SavedChatList.capture(
            sessions: [row],
            cronSessions: [session("cron-1", source: .cron)],
            isPinned: { _ in false },
            voiceTags: ["a": VoiceSessionTag(kind: .call, engine: "gpt-live")],
            projects: [],
            supportsProjects: false,
            now: Date(timeIntervalSince1970: 1_790_000_000)
        )
        store.recordChatList(list, dashboardID: first, profile: "default")
        store.recordChatList(list, dashboardID: second, profile: "work")

        XCTAssertEqual(store.loadChatList(dashboardID: first, profile: "default"), list)
        XCTAssertNil(store.loadChatList(dashboardID: first, profile: "work"))
        XCTAssertNil(store.load(dashboardID: first, profile: "default"), "The list is not a saved transcript")
        let file = store.chatListFileURL(dashboardID: first, profile: "default")
        XCTAssertEqual(file.deletingLastPathComponent(), store.fileURL(dashboardID: first, profile: "default").deletingLastPathComponent())

        // Another build's format is not read.
        var other = list
        other.version = SavedChatList.formatVersion + 1
        store.recordChatList(other, dashboardID: first, profile: "default")
        XCTAssertNil(store.loadChatList(dashboardID: first, profile: "default"))

        store.recordChatList(list, dashboardID: first, profile: "default")
        store.removeDashboard(first)
        XCTAssertNil(store.loadChatList(dashboardID: first, profile: "default"))
        XCTAssertEqual(store.loadChatList(dashboardID: second, profile: "work"), list)

        store.removeAll()
        XCTAssertNil(store.loadChatList(dashboardID: second, profile: "work"))
    }

    /// A launch lists last time's rows (with their voice icons and project
    /// pages) through the live list's own accessors, while nothing a resume,
    /// route or send reads changes.
    func testLaunchListsTheSavedRowsWithoutFeedingLiveState() throws {
        let (appState, store, dashboard) = makeAppState()
        var call = session("call")
        call.preview = "Call summary"
        let project = ProjectSummary(
            id: "project",
            title: "Project",
            isHome: false,
            sessionCount: 1,
            previewSessions: [session("in-project")]
        )
        seedChatList(
            store,
            dashboard: dashboard,
            sessions: [call, session("in-project"), session("plain")],
            cronSessions: [session("cron-1", source: .cron)],
            voiceTags: ["call": VoiceSessionTag(kind: .call, engine: "gemini-live")],
            projects: [project],
            supportsProjects: true
        )

        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)

        XCTAssertTrue(appState.isShowingSavedChatList)
        XCTAssertEqual(appState.listedSessions.map(\.id), ["call", "in-project", "plain"])
        XCTAssertEqual(appState.listedSessions.first?.preview, "Call summary")
        XCTAssertEqual(appState.listedCronSessions.map(\.id), ["cron-1"])
        XCTAssertEqual(appState.voiceSessionTag(for: call)?.tag.kind, .call)
        XCTAssertEqual(appState.projects, [project])
        XCTAssertTrue(appState.supportsProjects)
        XCTAssertEqual(appState.knownProjectID(for: session("in-project")), "project")
        // Not evidence.
        XCTAssertTrue(appState.sessions.isEmpty)
        XCTAssertTrue(appState.cronSessions.isEmpty)
        XCTAssertTrue(appState.activeProfileSessions.isEmpty)
        XCTAssertNil(appState.activeSessionId)
    }

    /// Project pages that came from the saved list leave with it, so the
    /// sign-in screen after an auth failure, or Delete Saved Chats, doesn't
    /// keep them for whoever signs in next.
    func testProjectsFromTheSavedListLeaveWithIt() {
        let (appState, store, dashboard) = makeAppState()
        let project = ProjectSummary(id: "project", title: "Project", isHome: false, sessionCount: 1, previewSessions: [])
        seedChatList(store, dashboard: dashboard, sessions: [session("stored-a")], projects: [project], supportsProjects: true)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        XCTAssertEqual(appState.projects, [project])

        appState.showLogin = true

        XCTAssertTrue(appState.projects.isEmpty)
        XCTAssertFalse(appState.supportsProjects)

        appState.showLogin = false
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        XCTAssertEqual(appState.projects, [project])
        appState.deleteSavedChats()
        XCTAssertTrue(appState.projects.isEmpty)
        XCTAssertFalse(appState.supportsProjects)
    }

    func testLiveListReplacesTheSavedRows() async {
        let live = [session("live-a"), session("stored-a")]
        let (appState, store, dashboard) = makeAppState(sessionCatalogLoader: { _ in live })
        seedChatList(store, dashboard: dashboard, sessions: [session("stored-a"), session("gone")])
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)

        await appState.loadSessions()

        XCTAssertNil(appState.savedChatList)
        XCTAssertFalse(appState.isShowingSavedChatList)
        XCTAssertEqual(appState.listedSessions.map(\.id), ["live-a", "stored-a"])

        // The live list is in: a later presentation (another restore) keeps it.
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        XCTAssertNil(appState.savedChatList)
    }

    /// Issue 2706: the saved rows say "Updating…" while the live read
    /// runs, and stop once it lands.
    func testTheSavedListSaysUpdatingWhileTheLiveReadRuns() async {
        let gate = ChatListReadGate(blocking: true)
        let live = [session("live-a")]
        let (appState, store, dashboard) = makeAppState(sessionCatalogLoader: { _ in
            await gate.pass()
            return live
        })
        seedChatList(store, dashboard: dashboard, sessions: [session("stored-a")])
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        XCTAssertTrue(appState.chatListShownIsStale)
        // Nothing is reading it yet, and no connection is on its way.
        XCTAssertFalse(appState.showsChatListUpdating())

        let read = Task { await appState.loadSessions() }
        await gate.untilReading()
        XCTAssertTrue(appState.isReadingStaleChatList)
        XCTAssertTrue(appState.showsChatListUpdating())

        await gate.release()
        await read.value
        XCTAssertFalse(appState.isReadingStaleChatList)
        XCTAssertFalse(appState.chatListShownIsStale)
        XCTAssertFalse(appState.showsChatListUpdating())
    }

    /// Issue 2706: a connection on its way says "Updating…" over the saved
    /// rows, but never under a pull to refresh's own spinner; and a chat
    /// sync's commit of the live list (not only a list read's) marks a list
    /// from before the background current again.
    func testUpdatingStaysOutOfAPullAndAnyLiveCommitClearsTheBackgroundMark() {
        let (appState, store, dashboard) = makeAppState()
        seedChatList(store, dashboard: dashboard, sessions: [session("stored-a")])
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        appState.isConnecting = true
        XCTAssertTrue(appState.showsChatListUpdating())
        // The Projects page says it only over what it draws: its projects,
        // or pinned chats, and not while its projects load (issue 2770).
        appState.projects = []
        XCTAssertFalse(appState.showsChatListUpdating(overProjects: true), "nothing drawn on Projects")
        appState.projects = [ProjectSummary(id: "project", title: "Project", isHome: false, sessionCount: 1,
                                            previewSessions: [session("stored-a")])]
        XCTAssertTrue(appState.showsChatListUpdating(overProjects: true))
        appState.projectsLoading = true
        XCTAssertFalse(appState.showsChatListUpdating(overProjects: true), "its own loading says so")
        appState.projectsLoading = false
        appState.projects = []

        appState.isRefreshingSessionCatalog = true
        XCTAssertFalse(appState.showsChatListUpdating())
        appState.isRefreshingSessionCatalog = false

        appState.noteStaleChatListRead(started: true, owner: appState.sessionCatalogOwner)
        appState.isConnecting = false
        XCTAssertTrue(appState.showsChatListUpdating())
        appState.isRefreshingSessionCatalog = true
        XCTAssertFalse(appState.showsChatListUpdating())
        appState.isRefreshingSessionCatalog = false
        appState.noteStaleChatListRead(started: false, owner: appState.sessionCatalogOwner)
        XCTAssertFalse(appState.showsChatListUpdating())

        appState.chatListPredatesBackground = true
        appState.savedChatListReplacedByLiveList(newestPageOnly: false, dashboardID: dashboard)
        XCTAssertFalse(appState.chatListPredatesBackground)
    }

    /// Issue 3607's review: a Pulse reply answered with Reply opens Pulse's
    /// chat, not its screen, and the words go only to the push's own chat.
    func testANotificationReplyOpensPulsesChatAndSendsOnlyThere() async throws {
        let (appState, _, _) = makeAppState()
        appState.pulseHomeChatID = "pulse-home"
        var answered = ConduitNotificationTarget(profile: nil, sessionId: "pulse-home", type: "response.ready")
        answered.reply = "Yes, book it"
        let replyOpensScreen = await appState.opensPulseScreen(for: answered)
        XCTAssertFalse(replyOpensScreen, "a Reply opens Pulse's chat, where its words go")
        XCTAssertFalse(appState.isShowingNotificationChat(answered), "no chat on screen: the words aren't sent")
        appState.sendNotificationReply("Yes, book it", for: answered)
        let key = ComposerBar.composerDraftKey(for: "pulse-home", profile: appState.activeProfile,
                                               dashboard: appState.activeDashboardID)
        let kept = appState.composerRestoreRequests.last.map { $0.key == key && $0.draft.text == "Yes, book it" }
            ?? (appState.composerDraftStore.draft(for: key).text == "Yes, book it")
        XCTAssertTrue(kept, "kept for its chat's composer")
        let tapOpensScreen = await appState.opensPulseScreen(for: ConduitNotificationTarget(profile: nil, sessionId: "pulse-home", type: "response.ready"))
        XCTAssertTrue(tapOpensScreen, "a plain tap still opens the Pulse screen")
    }

    /// Issue 3607's review: a Reply a newer tap replaces keeps its words
    /// for its chat, even with no route running (offline, between
    /// retries); an identical tap carries them on.
    func testAReplyANewerTapReplacesIsKeptForItsChat() {
        let service = PushNotificationService(retryDelay: .zero)
        var replied = ConduitNotificationTarget(profile: "default", sessionId: "st-1", type: "reply")
        replied.reply = "Yes, book it"
        service.routeChatLink(replied)
        service.routeChatLink(replied)
        XCTAssertTrue(service.replacedReplies.isEmpty, "the same tap again carries its words on")
        service.routeChatLink(ConduitNotificationTarget(profile: "default", sessionId: "st-2", type: "reply"))
        XCTAssertEqual(service.takeReplacedReplies(), [replied])
        XCTAssertTrue(service.replacedReplies.isEmpty)
    }

    /// Issue 2706: another profile's read left running after a switch
    /// says nothing over this scope's list, and a scope with no rows yet
    /// leaves the saying to "Loading chats…".
    func testUpdatingCountsOnlyThisScopesReadAndNeedsRows() throws {
        let (appState, store, dashboard) = makeAppState()
        appState.isConnecting = true
        // No saved rows and no live list yet: "Loading chats…" says it.
        XCTAssertFalse(appState.showsChatListUpdating())
        appState.isConnecting = false

        seedChatList(store, dashboard: dashboard, sessions: [session("stored-a")])
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        let other = SessionCatalogOwner(dashboardID: dashboard, profile: "other")
        appState.noteStaleChatListRead(started: true, owner: other)
        XCTAssertFalse(appState.isReadingStaleChatList)
        XCTAssertFalse(appState.showsChatListUpdating())

        appState.noteStaleChatListRead(started: true, owner: appState.sessionCatalogOwner)
        XCTAssertTrue(appState.showsChatListUpdating())
        // Projects with none listed say nothing over the empty page.
        XCTAssertFalse(appState.showsChatListUpdating(overProjects: true))
        // Its pinned chats are rows it shows, projects or none (issue 2736).
        appState.pinnedSessionIDs = ["stored-a"]
        XCTAssertTrue(appState.showsChatListUpdating(overProjects: true), "pinned chats over no projects")
        appState.pinnedSessionIDs = []
        // Pulse's own chat as the only row: V2 leaves it out of its list,
        // so says nothing; V1's sidebar draws it (#2766's review).
        appState.pulseHomeChatID = "stored-a"
        let pulseRow = try XCTUnwrap(appState.chatListSessions.first)
        XCTAssertTrue(appState.isPulseHomeChat(pulseRow), "precondition: the row is Pulse's chat")
        XCTAssertFalse(appState.showsChatListUpdating(hidesPulseHomeChat: true), "V2: nothing drawn")
        XCTAssertTrue(appState.showsChatListUpdating(), "V1 draws it")
        appState.pulseHomeChatID = nil
        appState.projects = [ProjectSummary(id: "home", title: "Home", primaryPath: "/home/me", isHome: true, sessionCount: 0, previewSessions: [])]
        XCTAssertTrue(appState.showsChatListUpdating(overProjects: true), "projects listed")
        appState.projectsLoading = true
        XCTAssertFalse(appState.showsChatListUpdating(overProjects: true), "a projects read says its own")
        appState.projectsLoading = false
        appState.projects = []
        appState.noteStaleChatListRead(started: false, owner: appState.sessionCatalogOwner)
        appState.noteStaleChatListRead(started: false, owner: other)
        XCTAssertTrue(appState.staleChatListReads.isEmpty)
    }

    /// Issue 2706: a read over the live list says nothing (the list's
    /// polls), while one over a list from before the app went to the
    /// background says "Updating…" until it lands, failed or not.
    func testOnlyAListFromBeforeTheBackgroundSaysUpdatingWhileRead() async {
        let gate = ChatListReadGate(blocking: false)
        let live = [session("live-a")]
        let (appState, _, _) = makeAppState(sessionCatalogLoader: { _ in
            await gate.pass()
            if await gate.fails { throw URLError(.timedOut) }
            return live
        })
        await appState.loadSessions()
        XCTAssertFalse(appState.chatListShownIsStale)

        await gate.block()
        var read = Task { await appState.loadSessions() }
        await gate.untilReading()
        XCTAssertFalse(appState.isReadingStaleChatList)
        await gate.release()
        await read.value

        appState.handleScenePhase(.background)
        XCTAssertTrue(appState.chatListShownIsStale)
        await gate.block(failing: true)
        read = Task { await appState.loadSessions() }
        await gate.untilReading()
        XCTAssertTrue(appState.isReadingStaleChatList)
        await gate.release()
        await read.value
        // The failed read stops saying it; the list is still the old one.
        XCTAssertFalse(appState.isReadingStaleChatList)
        XCTAssertTrue(appState.chatListShownIsStale)

        await gate.block()
        read = Task { await appState.loadSessions() }
        await gate.untilReading()
        XCTAssertTrue(appState.isReadingStaleChatList)
        await gate.release()
        await read.value
        XCTAssertFalse(appState.isReadingStaleChatList)
        XCTAssertFalse(appState.chatListShownIsStale)
    }

    /// The live list's newest page alone keeps the saved pinned chats it
    /// lacks under it, so an older pinned chat doesn't blink out while the
    /// rest loads; a chat the live list gains is then listed once, as live.
    func testNewestPageKeepsTheSavedPinnedChatsItLacks() throws {
        var oldPinned = session("old-pinned")
        oldPinned.storedSessionId = "old-pinned-stored"
        let saved = SavedChatListPresentation(
            dashboardID: UUID(),
            profile: "default",
            list: SavedChatList.capture(
                sessions: [session("a"), session("b-pinned"), oldPinned, session("old")],
                cronSessions: [],
                isPinned: { _ in false },
                voiceTags: [:],
                projects: [],
                supportsProjects: false
            )
        )
        let pinned: Set<String> = ["b-pinned", "old-pinned"]
        let isPinned: (SessionSummary) -> Bool = { pinned.contains($0.id) }
        let newestPage = [session("new"), session("a"), session("b-pinned")]
        XCTAssertEqual(saved.listedRows(live: newestPage).map(\.id), ["a", "b-pinned", "old-pinned", "old"],
                       "The saved rows show until a live list lands")

        let kept = try XCTUnwrap(saved.keepingPinnedRows(missingFrom: newestPage, isPinned: isPinned))
        XCTAssertFalse(kept.isShowingSavedRows)
        XCTAssertEqual(kept.keptPinnedRows?.map(\.id), ["old-pinned"])
        XCTAssertEqual(kept.listedRows(live: newestPage).map(\.id), ["new", "a", "b-pinned", "old-pinned"])
        XCTAssertEqual(
            kept.listedRows(live: newestPage + [session("old-pinned-stored")]).map(\.id),
            ["new", "a", "b-pinned", "old-pinned-stored"],
            "A kept chat the live list gained under another of its ids is listed once"
        )
        XCTAssertNil(saved.keepingPinnedRows(missingFrom: newestPage + [oldPinned], isPinned: isPinned),
                     "A page with every pinned chat keeps nothing")
    }

    /// Leaving while the older chats still load saves the live rows and the
    /// pins the phone or Hermes has, never a row only the last saved list
    /// calls pinned: a chat gone from Hermes would stay in it (issue 5286).
    func testAListSavedWhileOlderChatsLoadDropsPinsOnlyTheSavedListHas() throws {
        let (appState, store, dashboard) = makeAppState()
        store.recordChatList(
            SavedChatList.capture(
                sessions: [session("a"), session("still-pinned"), session("gone")],
                cronSessions: [],
                isPinned: { $0.id != "a" },
                voiceTags: [:],
                projects: [],
                supportsProjects: false
            ),
            dashboardID: dashboard,
            profile: "default"
        )
        appState.presentSavedChatListIfAvailable(dashboardID: dashboard)
        appState.connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        appState.showLogin = false
        appState.pinnedSessionIDs = ["still-pinned"]
        appState.sessions = [session("new"), session("a")]
        appState.savedChatListReplacedByLiveList(newestPageOnly: true, dashboardID: dashboard)
        XCTAssertEqual(appState.listedSessions.map(\.id), ["new", "a", "still-pinned", "gone"], "Both stay listed meanwhile")

        appState.recordSavedChatList()

        let saved = try XCTUnwrap(store.loadChatList(dashboardID: dashboard, profile: "default"))
        XCTAssertEqual(saved.sessions.map(\.id), ["new", "a", "still-pinned"])
        XCTAssertEqual(saved.pinnedRowIDs, ["still-pinned"])
    }

    /// A chat pinned elsewhere and since gone from Hermes: the pinned flag on
    /// its row came with the saved list, so it isn't Hermes naming the chat
    /// now, and the next save lets it go (issue 5305). A listed row's flag
    /// is Hermes' own word, and still counts.
    func testAKeptRowsOwnPinnedFlagDoesNotSaveItAgain() throws {
        let (appState, store, dashboard) = makeAppState()
        let host = "https://one.example"
        var gone = session("gone")
        gone.isPinned = true
        var listed = session("listed-pinned")
        listed.isPinned = true
        store.recordChatList(
            SavedChatList.capture(
                sessions: [session("a"), gone],
                cronSessions: [],
                isPinned: { $0.id == "gone" },
                voiceTags: [:],
                projects: [],
                supportsProjects: false
            ),
            dashboardID: dashboard,
            profile: "default"
        )
        appState.presentSavedChatListIfAvailable(dashboardID: dashboard)
        appState.connection = HermesConnection(baseUrl: host, ticket: "ticket")
        appState.showLogin = false
        appState.dashboardTicketBridge = DashboardTicketBridge(baseURL: host)
        appState.sessionPinSync.setHost(host)
        _ = appState.sessionPinSync.reconcile(pins: [], listed: [listed], profile: "default")
        appState.sessions = [listed, session("a")]
        appState.savedChatListReplacedByLiveList(newestPageOnly: true, dashboardID: dashboard)
        XCTAssertTrue(appState.isPinnedWithoutTheSavedList(gone), "Hermes' flags are trusted for this profile")
        XCTAssertEqual(appState.listedSessions.map(\.id), ["listed-pinned", "a", "gone"], "It stays listed meanwhile")

        appState.recordSavedChatList()

        let saved = try XCTUnwrap(store.loadChatList(dashboardID: dashboard, profile: "default"))
        XCTAssertEqual(saved.sessions.map(\.id), ["listed-pinned", "a"])
        XCTAssertEqual(saved.pinnedRowIDs, ["listed-pinned"])
    }

    /// After a dashboard switch the phone's pins start over from the newest
    /// page's alone: the saved list's own pins still keep its older pinned
    /// chats, which then count as kept rows.
    func testSavedListsOwnPinsKeepItsOlderPinnedChats() throws {
        let saved = SavedChatListPresentation(
            dashboardID: UUID(),
            profile: "default",
            list: SavedChatList.capture(
                sessions: [session("a"), session("old-pinned"), session("old")],
                cronSessions: [],
                isPinned: { $0.id == "old-pinned" },
                voiceTags: [:],
                projects: [],
                supportsProjects: false
            )
        )
        XCTAssertTrue(saved.showedAsPinned(session("old-pinned")))
        XCTAssertFalse(saved.showedAsPinned(session("a")))
        XCTAssertFalse(saved.isKeptRow(session("old-pinned")), "Nothing is kept while the saved rows show")

        let newestPage = [session("new"), session("a")]
        let kept = try XCTUnwrap(saved.keepingPinnedRows(missingFrom: newestPage, isPinned: saved.showedAsPinned))
        XCTAssertEqual(kept.keptPinnedRows?.map(\.id), ["old-pinned"])
        XCTAssertTrue(kept.isKeptRow(session("old-pinned")))
        XCTAssertFalse(kept.isKeptRow(session("a")))
        XCTAssertFalse(kept.isKeptRow(session("new")))
    }

    /// A chat tapped in the saved list before the live one lands opens once
    /// it does, instead of the chat the automatic resume would have picked.
    func testAChatPickedInTheSavedListOpensAheadOfTheAutomaticResume() async throws {
        useInMemoryKeychain()
        let live = [session("stored-a"), session("stored-b")]
        let opened = OpenedChats()
        let (appState, store, dashboard) = makeAppState(
            configureDefaults: { defaults in
                ChatResumeStore(defaults: defaults).setLastSessionID("stored-a", for: "default")
            },
            lifecycleOperations: connectedLifecycle(catalog: { _ in live }, opened: opened)
        )
        addTeardownBlock { appState.client?.disconnect() }
        seedCopy(store, dashboard: dashboard)
        seedChatList(store, dashboard: dashboard, sessions: live)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        appState.openListedSession(appState.listedSessions[1])

        await appState.connect(with: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"))
        XCTAssertFalse(opened.ids.contains("stored-a"), "The automatic resume gave way to the pick")

        await waitUntil { opened.ids.contains("stored-b") && appState.offlineChatPresentation == nil }
        XCTAssertEqual(Set(opened.ids), ["stored-b"])
        XCTAssertEqual(appState.activeSessionId, "stored-b")
        XCTAssertEqual(appState.messages.map(\.id), ["live-stored-b"])
        XCTAssertNil(appState.savedChatList)
        XCTAssertEqual(appState.listedSessions.map(\.id), ["stored-a", "stored-b"])
    }

    /// A picked chat whose open fails takes its read-only stand-in down with
    /// it, rather than leaving it up with nothing on its way.
    func testAPickedChatsStandInGoesWhenItsOpenFails() async throws {
        useInMemoryKeychain()
        // Hermes lists the picked chat under another profile.
        let live = [session("live-a"), session("elsewhere", profile: "work")]
        let opened = OpenedChats()
        let (appState, store, dashboard) = makeAppState(
            lifecycleOperations: connectedLifecycle(catalog: { _ in live }, opened: opened)
        )
        addTeardownBlock { appState.client?.disconnect() }
        seedChatList(store, dashboard: dashboard, sessions: [session("live-a"), session("elsewhere")])
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        appState.openListedSession(appState.listedSessions[1])
        XCTAssertEqual(appState.offlineChatPresentation?.isPickedChat, true)

        await appState.connect(with: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"))

        await waitUntil { appState.offlineChatPresentation == nil }
        XCTAssertFalse(opened.ids.contains("elsewhere"))
    }

    /// Going back to a chat shows its saved copy at once while Hermes sends
    /// its transcript, instead of a blank chat (#1352), drawn as the chat's
    /// own rows, and Hermes' rows take over from them in the same update
    /// (#1533).
    func testAChatOpenedAgainShowsItsSavedCopyUntilItsTranscriptLands() async throws {
        useInMemoryKeychain()
        let gate = ControlledSuspension()
        var gated = false
        let live = [session("stored-a"), session("stored-b")]
        let opened = OpenedChats()
        let (appState, store, dashboard) = makeAppState(
            configureDefaults: { defaults in
                ChatResumeStore(defaults: defaults).setLastSessionID("stored-b", for: "default")
            },
            lifecycleOperations: connectedLifecycle(
                catalog: { _ in live },
                opened: opened,
                beforeOpen: { sessionID in
                    // Only the first open of it waits: the gate holds one
                    // suspension, and a later one would never be resumed.
                    guard sessionID == "stored-a", !gated else { return }
                    gated = true
                    await gate.suspend()
                }
            )
        )
        addTeardownBlock { appState.client?.disconnect() }
        // Connected through the seams, with stored-b on screen.
        await appState.connect(with: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"))
        await waitUntil { appState.activeSessionId == "stored-b" && appState.messages.map(\.id) == ["live-stored-b"] }
        seedCopy(store, dashboard: dashboard)

        let opening = Task { @MainActor in await appState.openSession("stored-a") }
        await gate.waitUntilSuspended()

        let copy = try XCTUnwrap(appState.offlineChatPresentation)
        XCTAssertEqual(copy.displayedMessages.map(\.id), ["u1", "a1"])
        XCTAssertTrue(appState.showsOfflineChatCopy)
        XCTAssertEqual(appState.displayedChatTitle, "stored-a")
        XCTAssertTrue(appState.messages.isEmpty, "The copy never feeds the live transcript")
        XCTAssertEqual(appState.chatRowsOnScreen.map(\.id), ["u1", "a1"], "The chat's own scroll view draws them")
        XCTAssertNil(
            appState.savedCopyScrollSessionKey,
            "Drawn under the opening chat's own key, so Hermes' rows taking over isn't a switch"
        )
        XCTAssertEqual(
            ChatRowState(appState).latestAssistantMessageID, "a1",
            "Its rows fold and hide as Hermes' will"
        )
        XCTAssertTrue(ChatRowState(appState).isOffline, "Nothing needing Hermes' word acts on them")

        gate.resume()
        let landed = await opening.value
        XCTAssertTrue(landed)
        XCTAssertNil(appState.offlineChatPresentation)
        XCTAssertEqual(appState.messages.map(\.id), ["live-stored-a"])
        XCTAssertEqual(appState.chatRowsOnScreen.map(\.id), ["live-stored-a"])
    }

    /// A chat whose saved copy isn't in memory (a cold launch's store, a
    /// notification's chat) still shows it while it opens: the copy is read
    /// on the store's queue and comes up while the resume waits, never
    /// feeding the live transcript, and Hermes' rows take over (issue 1826).
    func testACopyReadOffTheMainThreadShowsWhileTheChatOpens() async throws {
        useInMemoryKeychain()
        let gate = ControlledSuspension()
        var gated = false
        let live = [session("stored-a"), session("stored-b")]
        let opened = OpenedChats()
        let dashboard = UUID()
        let writer = makeStore()
        seedCopy(writer, dashboard: dashboard)
        let directory = writer.fileURL(dashboardID: dashboard, profile: "default").deletingLastPathComponent()
        let coldStore = OfflineChatCacheStore(directory: directory, writesAsynchronously: true)
        addTeardownBlock { coldStore.waitForPendingWrites() }
        let saved = SavedDashboard(id: dashboard, label: "One", normalizedURL: "https://one.example")
        let (appState, _, _) = makeAppState(
            registry: SavedDashboardRegistry(activeDashboardID: dashboard, dashboards: [saved]),
            store: coldStore,
            configureDefaults: { defaults in
                ChatResumeStore(defaults: defaults).setLastSessionID("stored-b", for: "default")
            },
            lifecycleOperations: connectedLifecycle(
                catalog: { _ in live },
                opened: opened,
                beforeOpen: { sessionID in
                    guard sessionID == "stored-a", !gated else { return }
                    gated = true
                    await gate.suspend()
                }
            )
        )
        addTeardownBlock { appState.client?.disconnect() }
        await appState.connect(with: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"))
        await waitUntil { appState.activeSessionId == "stored-b" && appState.messages.map(\.id) == ["live-stored-b"] }

        let opening = Task { @MainActor in await appState.openSession("stored-a") }
        await gate.waitUntilSuspended()
        await waitUntil { appState.offlineChatPresentation?.displayedMessages.map(\.id) == ["u1", "a1"] }
        XCTAssertTrue(appState.messages.isEmpty, "The copy never feeds the live transcript")

        gate.resume()
        let landed = await opening.value
        XCTAssertTrue(landed)
        XCTAssertNil(appState.offlineChatPresentation)
        XCTAssertEqual(appState.messages.map(\.id), ["live-stored-a"])
    }

    /// An unread chat left while its turn ran lands at that turn's reply
    /// start from its saved rows as it opens: Hermes' rows start there too,
    /// so nothing moves when they land, and they don't land it again
    /// (#1533).
    func testAnUnreadChatLeftMidTurnLandsFromItsSavedRows() async throws {
        useInMemoryKeychain()
        let gate = ControlledSuspension()
        var gated = false
        var unread = session("stored-a")
        unread.isUnread = true
        let live = [unread, session("stored-b")]
        let opened = OpenedChats()
        let (appState, store, dashboard) = makeAppState(
            configureDefaults: { defaults in
                ChatResumeStore(defaults: defaults).setLastSessionID("stored-b", for: "default")
            },
            lifecycleOperations: connectedLifecycle(
                catalog: { _ in live },
                opened: opened,
                beforeOpen: { sessionID in
                    guard sessionID == "stored-a", !gated else { return }
                    gated = true
                    await gate.suspend()
                }
            )
        )
        addTeardownBlock { appState.client?.disconnect() }
        await appState.connect(with: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"))
        await waitUntil { appState.activeSessionId == "stored-b" && appState.messages.map(\.id) == ["live-stored-b"] }
        store.record(
            dashboardID: dashboard,
            profile: "default",
            sessionID: "stored-a",
            title: "A",
            messages: [
                ChatMessage(id: "u1", role: .user, content: "Question", timestamp: "1"),
                ChatMessage(id: "t1", role: .tool, content: "Searching", timestamp: "2"),
            ],
            sessions: live
        )
        XCTAssertTrue(appState.isSessionUnread(unread))
        let landingsBefore = appState.chatReplyStartLandingRequest

        let opening = Task { @MainActor in await appState.openSession("stored-a") }
        await gate.waitUntilSuspended()

        XCTAssertEqual(appState.chatRowsOnScreen.map(\.id), ["u1", "t1"])
        XCTAssertEqual(appState.chatReplyStartLandingRequest, landingsBefore + 1, "It lands from the saved rows")

        gate.resume()
        let landed = await opening.value
        XCTAssertTrue(landed)
        XCTAssertEqual(appState.chatRowsOnScreen.map(\.id), ["live-stored-a"])
        XCTAssertEqual(appState.chatReplyStartLandingRequest, landingsBefore + 1, "Hermes' rows don't land it again")
    }

    /// Saved rows end mid-turn while the user's latest message has no reply
    /// after it, only steps or nothing.
    func testSavedRowsEndMidTurnUntilTheReply() {
        let question = ChatMessage(id: "u", role: .user, content: "Question", timestamp: "1")
        let step = ChatMessage(id: "t", role: .tool, content: "Searching", timestamp: "2")
        let reply = ChatMessage(id: "a", role: .assistant, content: "Answer", timestamp: "3")
        XCTAssertTrue(AppState.savedRowsEndMidTurn([reply, question]))
        XCTAssertTrue(AppState.savedRowsEndMidTurn([reply, question, step]))
        XCTAssertFalse(AppState.savedRowsEndMidTurn([question, step, reply]))
        XCTAssertFalse(AppState.savedRowsEndMidTurn([reply]), "No question: no turn to land in")
        XCTAssertFalse(AppState.savedRowsEndMidTurn([]))
    }

    // MARK: - Opening chats while Hermes can't be reached (2026-12-23)

    /// Whether the test's Hermes can be reached, for `reachable(_:when:)`.
    @MainActor
    private final class HermesLink {
        var isDown = false
        var refusal: RpcError?
    }

    /// `operations` whose resumes fail as a closed socket's do while `link`
    /// is down, or as Hermes refusing them when it says so.
    private func reachable(_ operations: ChatResumeLifecycleOperations, when link: HermesLink) -> ChatResumeLifecycleOperations {
        var operations = operations
        let open = operations.openSession
        operations.openSession = { client, sessionID, compact in
            if link.isDown { throw HermesError.notConnected }
            if let refusal = link.refusal { throw refusal }
            guard let open else { throw HermesError.notConnected }
            return try await open(client, sessionID, compact)
        }
        return operations
    }

    /// A chat opened after the connection dropped shows its saved copy until
    /// the reconnect resumes it in place. Its open failing used to take the
    /// copy down, so every chat opened offline was blank. The chat that was
    /// open when the connection went comes back with the rows it had.
    func testAChatOpenedOfflineKeepsItsSavedCopyUntilTheReconnect() async throws {
        useInMemoryKeychain()
        let link = HermesLink()
        let live = [session("stored-a"), session("stored-b")]
        let (appState, store, dashboard) = makeAppState(
            configureDefaults: { defaults in
                ChatResumeStore(defaults: defaults).setLastSessionID("stored-b", for: "default")
            },
            lifecycleOperations: reachable(connectedLifecycle(catalog: { _ in live }, opened: OpenedChats()), when: link),
            reconnectScheduler: { _, _ in {} }
        )
        addTeardownBlock { appState.client?.disconnect() }
        await appState.connect(with: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"))
        await waitUntil { appState.activeSessionId == "stored-b" && appState.messages.map(\.id) == ["live-stored-b"] }
        seedCopy(store, dashboard: dashboard)

        link.isDown = true
        appState.handleDisconnectForTesting()
        XCTAssertFalse(appState.isConnected)
        XCTAssertEqual(appState.messages.map(\.id), ["live-stored-b"], "The chat on screen stays")

        let opened = await appState.openSession("stored-a")
        XCTAssertFalse(opened)
        XCTAssertEqual(appState.activeSessionId, "stored-a")
        XCTAssertEqual(appState.chatRowsOnScreen.map(\.id), ["u1", "a1"], "Its copy stays up")
        XCTAssertTrue(appState.copyWaitsForHermes)
        XCTAssertTrue(appState.messages.isEmpty, "The copy never feeds the live transcript")
        XCTAssertNil(appState.errorMessage, "The banner over the copy says Hermes can't be reached")

        _ = await appState.openSession("stored-b")
        XCTAssertEqual(appState.chatRowsOnScreen.map(\.id), ["live-stored-b"], "Saved as the connection went")

        link.isDown = false
        await appState.reconnectForRetry(purpose: .preserveCurrent)
        await waitUntil { appState.messages.map(\.id) == ["live-stored-b"] && appState.offlineChatPresentation == nil }
        XCTAssertEqual(appState.activeSessionId, "stored-b")
        XCTAssertTrue(appState.isConnected)
    }

    /// A chat with no saved copy opened offline says so, rather than showing
    /// an empty chat under an error.
    func testAChatWithNoSavedCopyOpenedOfflineSaysSo() async throws {
        useInMemoryKeychain()
        let link = HermesLink()
        let live = [session("stored-a"), session("stored-b")]
        let (appState, _, _) = makeAppState(
            configureDefaults: { defaults in
                ChatResumeStore(defaults: defaults).setLastSessionID("stored-b", for: "default")
            },
            lifecycleOperations: reachable(connectedLifecycle(catalog: { _ in live }, opened: OpenedChats()), when: link),
            reconnectScheduler: { _, _ in {} }
        )
        addTeardownBlock { appState.client?.disconnect() }
        await appState.connect(with: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"))
        await waitUntil { appState.activeSessionId == "stored-b" && appState.messages.map(\.id) == ["live-stored-b"] }

        link.isDown = true
        appState.handleDisconnectForTesting()
        _ = await appState.openSession("stored-a")

        XCTAssertTrue(appState.showsOfflineChatCopy)
        XCTAssertNil(appState.offlineChatPresentation?.displayedTranscript)
        XCTAssertEqual(appState.displayedChatTitle, "stored-a")
        XCTAssertNil(appState.errorMessage)
        var transcript = TranscriptModel()
        _ = transcript.update(
            TranscriptModel.Input(showsSavedCopy: true, hasSavedCopy: true, savedCopyIsOpening: false),
            targets: [], disclosure: ChatRowDisclosure()
        )
        XCTAssertEqual(transcript.rows.map(\.id), [TranscriptRow.savedCopyStatusID])
    }

    /// The chat `stored-a`, opened offline from its saved copy, with the
    /// connection back and Hermes about to answer its resume with `refusal`.
    private func reconnectOverWaitingCopy(refusal: RpcError) async -> (appState: AppState, link: HermesLink) {
        useInMemoryKeychain()
        let link = HermesLink()
        let live = [session("stored-a"), session("stored-b")]
        let (appState, store, dashboard) = makeAppState(
            configureDefaults: { defaults in
                ChatResumeStore(defaults: defaults).setLastSessionID("stored-b", for: "default")
            },
            lifecycleOperations: reachable(connectedLifecycle(catalog: { _ in live }, opened: OpenedChats()), when: link),
            reconnectScheduler: { _, _ in {} }
        )
        addTeardownBlock { appState.client?.disconnect() }
        await appState.connect(with: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"))
        await waitUntil { appState.activeSessionId == "stored-b" && appState.messages.map(\.id) == ["live-stored-b"] }
        seedCopy(store, dashboard: dashboard)
        link.isDown = true
        appState.handleDisconnectForTesting()
        _ = await appState.openSession("stored-a")
        XCTAssertTrue(appState.copyWaitsForHermes)

        link.isDown = false
        link.refusal = refusal
        await appState.reconnectForRetry(purpose: .preserveCurrent)
        return (appState, link)
    }

    /// A copy waiting for Hermes comes down once Hermes answers and won't
    /// open the chat: a read-only chat never stays up with nothing coming.
    func testACopyWaitingForHermesGoesWhenHermesRefusesItsChat() async throws {
        let (appState, _) = await reconnectOverWaitingCopy(
            refusal: RpcError(code: 4130, message: "too long to resume")
        )
        await waitUntil { appState.offlineChatPresentation == nil }
        XCTAssertNotNil(appState.errorMessage, "What Hermes answered shows instead")
        XCTAssertFalse(appState.showsChatRestorePill)
    }

    /// Hermes answering the reconnect with an error that can pass keeps the
    /// copy up under the pill, and its Retry opens the chat (Eric,
    /// 2026-12-24).
    func testACopyWaitingForHermesStaysUnderARetryWhenItsChatCantBeRestoredForNow() async throws {
        let (appState, link) = await reconnectOverWaitingCopy(
            refusal: RpcError(code: 5000, message: "the database is locked")
        )
        await waitUntil { appState.showsChatRestorePill }
        XCTAssertEqual(appState.activeSessionId, "stored-a")
        XCTAssertEqual(appState.chatRowsOnScreen.map(\.id), ["u1", "a1"], "Its copy stays up")
        XCTAssertFalse(appState.copyWaitsForHermes, "The pill speaks, not the offline banner")
        XCTAssertNil(appState.errorMessage)

        link.refusal = nil
        appState.retryOpenChatRead()
        await waitUntil { appState.messages.map(\.id) == ["live-stored-a"] && appState.offlineChatPresentation == nil }
        XCTAssertFalse(appState.showsChatRestorePill)
    }

    /// Kept under a Retry, the copy waits again when the connection goes,
    /// and comes down once Hermes refuses its chat.
    func testACopyKeptUnderARetryFollowsTheNextReconnect() async throws {
        let (appState, link) = await reconnectOverWaitingCopy(
            refusal: RpcError(code: 5000, message: "the database is locked")
        )
        await waitUntil { appState.showsChatRestorePill }

        link.isDown = true
        await appState.reconnectForRetry(purpose: .preserveCurrent)
        await waitUntil { appState.copyWaitsForHermes }
        XCTAssertFalse(appState.showsChatRestorePill)
        XCTAssertEqual(appState.chatRowsOnScreen.map(\.id), ["u1", "a1"])

        link.isDown = false
        link.refusal = RpcError(code: 4130, message: "too long to resume")
        await appState.reconnectForRetry(purpose: .preserveCurrent)
        await waitUntil { appState.offlineChatPresentation == nil }
        XCTAssertNotNil(appState.errorMessage)
    }

    /// A Bot Chat opens from its saved copy while Hermes can't be reached,
    /// and the reconnect resumes it in place on its bot's profile. A bot
    /// with no copy goes back to the list, which says why.
    func testABotChatOpensOfflineFromItsSavedCopy() async throws {
        useInMemoryKeychain()
        let link = HermesLink()
        var timesOut = false
        var lookupTimesOut = false
        var lookupRefused = false
        var dropsAsItRefuses: () -> Void = {}
        var resumed: [String] = []
        var operations = connectedLifecycle(catalog: { _ in [] }, opened: OpenedChats())
        operations.openSession = nil
        operations.openSessionWithProfile = { _, sessionID, _, profile in
            if link.isDown { throw HermesError.notConnected }
            if timesOut { throw HermesError.timeout("session.resume") }
            let bot = profile ?? "default"
            resumed.append("\(bot):\(sessionID)")
            return SessionResumeResult(
                sessionId: "\(bot)-runtime-\(resumed.count)",
                storedSessionId: "\(bot)-chat",
                messages: [ChatMessage(id: "\(bot)-reply-\(resumed.count)", role: .assistant, content: "Hi", timestamp: "1")],
                snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
            )
        }
        operations.findBotChat = { _, profile in
            if link.isDown { throw HermesError.notConnected }
            if lookupTimesOut { throw HermesError.timeout("session.find") }
            if lookupRefused {
                dropsAsItRefuses()
                throw RpcError(code: 5000, message: "database is locked")
            }
            return [BotChatLookupRow(id: "\(profile)-chat", title: "Bot Chat")]
        }
        let (appState, _, _) = makeAppState(lifecycleOperations: operations, reconnectScheduler: { _, _ in {} })
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.isConnected = true
        appState.showLogin = false
        addTeardownBlock { appState.client?.disconnect() }
        let atlas = botProfile("atlas")
        _ = await appState.openBotChat(for: atlas)
        let atlasRows = appState.messages.map(\.id)
        XCTAssertEqual(atlasRows.count, 1)
        _ = await appState.openBotChat(for: botProfile("scout"))
        let scoutRows = appState.messages.map(\.id)
        XCTAssertEqual(scoutRows.count, 1)
        XCTAssertNotEqual(scoutRows, atlasRows)

        link.isDown = true
        appState.handleDisconnectForTesting()
        appState.reconnectAttempts = AppState.quietReconnectAttempts
        appState.showSidebar = true
        appState.beginOpeningBotChat("atlas", label: "atlas")
        let shown = await appState.openBotChatFromList(atlas)
        XCTAssertTrue(shown, "Its saved copy is its chat")
        XCTAssertFalse(appState.showSidebar)
        XCTAssertNil(appState.botsListNotice)
        XCTAssertNil(appState.errorMessage)
        XCTAssertEqual(appState.activeBotChatProfile, "atlas")
        XCTAssertEqual(appState.activeSessionId, "atlas-chat", "Opened by its stored id")
        XCTAssertEqual(appState.chatRowsOnScreen.map(\.id), atlasRows)
        XCTAssertTrue(appState.copyWaitsForHermes)

        // No copy: back to the list, and the chat on screen stays.
        appState.showSidebar = true
        appState.beginOpeningBotChat("nova", label: "nova")
        let missing = await appState.openBotChatFromList(botProfile("nova"))
        XCTAssertFalse(missing)
        XCTAssertTrue(appState.showSidebar)
        XCTAssertEqual(appState.botsListNotice, AppState.connectToChatWithBotsMessage)
        XCTAssertEqual(appState.chatRowsOnScreen.map(\.id), atlasRows)

        // A link to a bot does the same: the chat that was open as the
        // connection went, saved then.
        appState.botRoster = [atlas, botProfile("scout")]
        appState.openLinkedBotChat("scout")
        await waitUntil { appState.activeBotChatProfile == "scout" && appState.copyWaitsForHermes }
        XCTAssertEqual(appState.chatRowsOnScreen.map(\.id), scoutRows)
        XCTAssertNil(appState.errorMessage)

        link.isDown = false
        await appState.reconnectForRetry(purpose: .preserveCurrent)
        await waitUntil { appState.offlineChatPresentation == nil && !appState.messages.isEmpty }
        XCTAssertEqual(resumed.last, "scout:scout-chat", "The reconnect resumed it in place")
        XCTAssertEqual(appState.activeBotChatProfile, "scout")

        // Hermes not answering in time, with the connection still up, leaves
        // the copy up too, under the reason rather than back on the list.
        timesOut = true
        appState.showSidebar = true
        appState.beginOpeningBotChat("atlas", label: "atlas")
        let unanswered = await appState.openBotChatFromList(atlas)
        XCTAssertTrue(unanswered)
        XCTAssertTrue(appState.isConnected)
        XCTAssertFalse(appState.showSidebar)
        XCTAssertEqual(appState.activeBotChatProfile, "atlas")
        XCTAssertEqual(appState.chatRowsOnScreen.map(\.id), atlasRows)
        XCTAssertTrue(appState.copyWaitsForHermes)
        XCTAssertNotNil(appState.errorMessage)

        // Nor does a lookup it never answered, from a link too.
        lookupTimesOut = true
        appState.openLinkedBotChat("scout")
        await waitUntil { appState.activeBotChatProfile == "scout" && appState.copyWaitsForHermes }
        XCTAssertFalse(appState.chatRowsOnScreen.isEmpty)
        XCTAssertNotNil(appState.errorMessage)
        // Nothing is bringing the chat: the copy says so and takes no
        // message that would wait for nothing.
        await waitUntil { appState.copyWaitsWithNothingComing }
        XCTAssertFalse(appState.composerTakesText)
        XCTAssertEqual(appState.composerPlaceholder, AppLocalization.string("Read-only saved copy"))

        // Its banner's Retry connects again and resumes it in place.
        timesOut = false
        lookupTimesOut = false
        appState.retryFromOfflineChat()
        await waitUntil { appState.offlineChatPresentation == nil && !appState.messages.isEmpty && appState.isConnected }
        XCTAssertEqual(resumed.last, "scout:scout-chat")
        XCTAssertEqual(appState.activeBotChatProfile, "scout")
        XCTAssertFalse(appState.copyWaitsWithNothingComing)

        // A try that Hermes refuses after one it never answered is an answer:
        // the copy that waited doesn't stand in for the chat again.
        lookupTimesOut = true
        let waiting = await appState.openBotChatFromList(atlas)
        XCTAssertTrue(waiting)
        XCTAssertTrue(appState.copyWaitsForHermes)
        lookupTimesOut = false
        lookupRefused = true
        appState.showSidebar = true
        appState.beginOpeningBotChat("atlas", label: "atlas")
        let refused = await appState.openBotChatFromList(atlas)
        XCTAssertFalse(refused)
        XCTAssertFalse(appState.copyWaitsForHermes)
        XCTAssertNotNil(appState.botsListNotice)

        // Nor when the connection goes with the answer.
        dropsAsItRefuses = { [weak appState] in appState?.handleDisconnectForTesting() }
        appState.showSidebar = true
        appState.beginOpeningBotChat("atlas", label: "atlas")
        let refusedThenDropped = await appState.openBotChatFromList(atlas)
        XCTAssertFalse(refusedThenDropped)
        XCTAssertFalse(appState.isConnected)
        XCTAssertFalse(appState.copyWaitsForHermes)
    }

    /// Opened offline at launch, before there is any connection, a Bot Chat
    /// shows the copy an earlier run left, and opens once the list lands, as
    /// a chat picked in the saved list does.
    func testABotChatOpensFromItsCopyAtAnOfflineLaunch() async throws {
        useInMemoryKeychain()
        let live = [session("stored-a")]
        let opened = OpenedChats()
        let (appState, store, dashboard) = makeAppState(
            lifecycleOperations: connectedLifecycle(catalog: { _ in live }, opened: opened)
        )
        addTeardownBlock { appState.client?.disconnect() }
        seedCopy(store, dashboard: dashboard)
        seedChatList(store, dashboard: dashboard, sessions: live)
        store.recordBotChatCopy(botCopy("atlas", ids: ["atlas-chat"], rows: ["kept"]), dashboardID: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)

        let shown = await appState.openBotChatFromList(botProfile("atlas"))
        XCTAssertTrue(shown)
        XCTAssertEqual(appState.chatRowsOnScreen.map(\.id), ["kept"])
        XCTAssertEqual(appState.activeBotChatProfile, "atlas")
        XCTAssertEqual(appState.chatPickedFromSavedListIDForTesting, "atlas-chat")

        await appState.connect(with: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"))
        await waitUntil { appState.messages.map(\.id) == ["live-atlas-chat"] && appState.offlineChatPresentation == nil }
        XCTAssertEqual(appState.activeSessionId, "atlas-chat")
    }

    /// Only a Hermes that couldn't be reached keeps a copy up: a refusal, a
    /// cancel or a certificate's failure doesn't.
    func testWhatCountsAsAHermesThatCouldNotBeReached() {
        for error: Error in [
            HermesError.notConnected, HermesError.connectionClosed, HermesError.timeout("session.resume"),
            URLError(.notConnectedToInternet), URLError(.networkConnectionLost), URLError(.timedOut),
            NSError(domain: NSPOSIXErrorDomain, code: 57),
            DashboardTicketBridgeError.http(status: 0, detail: ""),
        ] {
            XCTAssertTrue(AppState.couldNotReachHermes(error), "\(error)")
        }
        for error: Error in [
            RpcError(code: 4007, message: "session not found"), CancellationError(), URLError(.cancelled),
            URLError(.badServerResponse), URLError(.serverCertificateUntrusted),
        ] {
            XCTAssertFalse(AppState.couldNotReachHermes(error), "\(error)")
        }
    }

    /// A Bot Chat keeps no copy on the phone; the one left this run shows
    /// while it opens again, and only while it is still the bot's chat.
    func testABotChatOpenedAgainShowsTheCopyKeptWhenItWasLeft() async throws {
        useInMemoryKeychain()
        var opens = 0
        var gate: ControlledSuspension?
        let (appState, _, _) = makeAppState(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [] },
            openSessionWithProfile: { _, _, _, profile in
                opens += 1
                if let gate { await gate.suspend() }
                let bot = profile ?? "default"
                return SessionResumeResult(
                    sessionId: "\(bot)-runtime-\(opens)",
                    storedSessionId: "\(bot)-chat",
                    messages: [ChatMessage(id: "\(bot)-reply-\(opens)", role: .assistant, content: "Hi", timestamp: "1")],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, profile in
                [BotChatLookupRow(id: "\(profile)-chat", title: "Bot Chat")]
            }
        ))
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.isConnected = true
        appState.showLogin = false
        addTeardownBlock { appState.client?.disconnect() }
        let atlas = botProfile("atlas")

        let openedAtlas = await appState.openBotChat(for: atlas)
        let openedScout = await appState.openBotChat(for: botProfile("scout"))
        XCTAssertTrue(openedAtlas)
        XCTAssertTrue(openedScout)

        let suspension = ControlledSuspension()
        gate = suspension
        let reopening = Task { @MainActor in await appState.openBotChat(for: atlas) }
        await suspension.waitUntilSuspended()
        XCTAssertEqual(appState.offlineChatPresentation?.displayedMessages.map(\.id), ["atlas-reply-1"])
        XCTAssertEqual(appState.offlineChatPresentation?.composerSessionID, "atlas-chat",
                       "Words typed while it opens keep to the Bot Chat's own draft, not a runtime id")
        XCTAssertTrue(appState.messages.isEmpty, "The copy never feeds the live transcript")

        gate = nil
        suspension.resume()
        let reopened = await reopening.value
        XCTAssertTrue(reopened)
        XCTAssertNil(appState.offlineChatPresentation)
        XCTAssertEqual(appState.messages.map(\.id), ["atlas-reply-3"])
    }

    /// Each bot's copy is kept for the bot its chat was open for, even when
    /// its stored id names a different bot too (a profile copied with its
    /// chats keeps their ids): reopening one bot never shows the other's
    /// chat.
    func testABotChatCopyIsKeptForTheBotItWasOpenFor() async throws {
        useInMemoryKeychain()
        var opens = 0
        var gate: ControlledSuspension?
        let (appState, _, _) = makeAppState(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [] },
            openSessionWithProfile: { _, _, _, profile in
                opens += 1
                if let gate { await gate.suspend() }
                let bot = profile ?? "default"
                return SessionResumeResult(
                    sessionId: "\(bot)-runtime-\(opens)",
                    // Sorts ahead of either runtime id.
                    storedSessionId: "aa-shared-chat",
                    messages: [ChatMessage(id: "\(bot)-reply-\(opens)", role: .assistant, content: "Hi", timestamp: "1")],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, _ in
                [BotChatLookupRow(id: "aa-shared-chat", title: "Bot Chat")]
            }
        ))
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.isConnected = true
        appState.showLogin = false
        addTeardownBlock { appState.client?.disconnect() }
        let atlas = botProfile("atlas")
        let scout = botProfile("scout")

        let openedAtlas = await appState.openBotChat(for: atlas)
        let openedScout = await appState.openBotChat(for: scout)
        XCTAssertTrue(openedAtlas)
        XCTAssertTrue(openedScout)

        let suspension = ControlledSuspension()
        gate = suspension
        let reopening = Task { @MainActor in await appState.openBotChat(for: atlas) }
        await suspension.waitUntilSuspended()
        XCTAssertEqual(appState.offlineChatPresentation?.displayedMessages.map(\.id), ["atlas-reply-1"],
                       "Atlas shows its own chat while it opens, never Scout's")

        gate = nil
        suspension.resume()
        let reopened = await reopening.value
        XCTAssertTrue(reopened)
        XCTAssertEqual(appState.messages.map(\.id), ["atlas-reply-3"])
    }

    /// A bot opening as the id the chat on screen is open as notes that id
    /// as its own before the chat being left is kept: the copy still goes
    /// to the bot it was open for, and the bot opening shows none of it.
    func testABotChatCopyIsKeptForItsBotWhenTheNextBotOpensAsTheSameID() async throws {
        useInMemoryKeychain()
        var opens = 0
        var gate: ControlledSuspension?
        let (appState, _, _) = makeAppState(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [] },
            openSessionWithProfile: { _, _, _, profile in
                opens += 1
                if let gate { await gate.suspend() }
                let bot = profile ?? "default"
                return SessionResumeResult(
                    sessionId: "shared-chat",
                    storedSessionId: "shared-chat",
                    messages: [ChatMessage(id: "\(bot)-reply-\(opens)", role: .assistant, content: "Hi", timestamp: "1")],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, _ in
                [BotChatLookupRow(id: "shared-chat", title: "Bot Chat")]
            }
        ))
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.isConnected = true
        appState.showLogin = false
        addTeardownBlock { appState.client?.disconnect() }
        let atlas = botProfile("atlas")
        let scout = botProfile("scout")

        let openedAtlas = await appState.openBotChat(for: atlas)
        XCTAssertTrue(openedAtlas)
        XCTAssertEqual(appState.activeSessionId, "shared-chat")

        let scoutGate = ControlledSuspension()
        gate = scoutGate
        let openingScout = Task { @MainActor in await appState.openBotChat(for: scout) }
        await scoutGate.waitUntilSuspended()
        XCTAssertNil(appState.offlineChatPresentation, "Scout has no copy, and never shows Atlas's")
        gate = nil
        scoutGate.resume()
        let openedScout = await openingScout.value
        XCTAssertTrue(openedScout)

        let atlasGate = ControlledSuspension()
        gate = atlasGate
        let reopening = Task { @MainActor in await appState.openBotChat(for: atlas) }
        await atlasGate.waitUntilSuspended()
        XCTAssertEqual(appState.offlineChatPresentation?.displayedMessages.map(\.id), ["atlas-reply-1"],
                       "Atlas's copy was kept for Atlas, not for Scout opening as its id")
        gate = nil
        atlasGate.resume()
        let reopened = await reopening.value
        XCTAssertTrue(reopened)
        XCTAssertEqual(appState.messages.map(\.id), ["atlas-reply-3"])
    }

    /// An ordinary chat whose other ids name a bot (here its stored id, in
    /// the registry as Atlas's, as the chat a Bot Chat replaced can be,
    /// #1352) keeps no copy for that bot: only the id it is open as
    /// decides, so reopening the bot still shows the bot's own chat.
    func testAnOrdinaryChatNamingABotKeepsNoCopyForIt() async throws {
        useInMemoryKeychain()
        var opens = 0
        var gate: ControlledSuspension?
        let (appState, _, _) = makeAppState(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [] },
            openSessionWithProfile: { _, sessionID, _, profile in
                opens += 1
                if let gate { await gate.suspend() }
                let owner = profile ?? "ordinary"
                return SessionResumeResult(
                    sessionId: profile == nil ? sessionID : "\(owner)-runtime-\(opens)",
                    storedSessionId: profile == nil ? "ordinary-stored" : "atlas-chat",
                    messages: [ChatMessage(id: "\(owner)-reply-\(opens)", role: .assistant, content: "Hi", timestamp: "1")],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, _ in
                [BotChatLookupRow(id: "atlas-chat", title: "Bot Chat")]
            }
        ))
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.isConnected = true
        appState.showLogin = false
        addTeardownBlock { appState.client?.disconnect() }
        let atlas = botProfile("atlas")

        let openedAtlas = await appState.openBotChat(for: atlas)
        XCTAssertTrue(openedAtlas)
        appState.noteBotChatSessionForTesting("ordinary-stored", profile: "atlas")
        let openedOrdinary = await appState.openSession("ordinary-chat")
        XCTAssertTrue(openedOrdinary)
        XCTAssertEqual(appState.messages.map(\.id), ["ordinary-reply-2"])

        let suspension = ControlledSuspension()
        gate = suspension
        let reopening = Task { @MainActor in await appState.openBotChat(for: atlas) }
        await suspension.waitUntilSuspended()
        XCTAssertEqual(appState.offlineChatPresentation?.displayedMessages.map(\.id), ["atlas-reply-1"],
                       "Atlas shows its own chat while it opens, never the ordinary chat")
        gate = nil
        suspension.resume()
        let reopened = await reopening.value
        XCTAssertTrue(reopened)
        XCTAssertEqual(appState.messages.map(\.id), ["atlas-reply-3"])
    }

    /// Opening a chat left mid-reply shows its rows and the reply so far
    /// while it loads, and lets go of the followed copy once it lands.
    func testOpeningAFollowedChatShowsItAndReleasesItWhenItLands() async throws {
        useInMemoryKeychain()
        let gate = ControlledSuspension()
        var gatesNextOpenOfB = false
        let live = [session("stored-a"), session("stored-b"), session("stored-c")]
        let opened = OpenedChats()
        let (appState, _, _) = makeAppState(
            configureDefaults: { defaults in
                ChatResumeStore(defaults: defaults).setLastSessionID("stored-b", for: "default")
            },
            lifecycleOperations: connectedLifecycle(
                catalog: { _ in live },
                opened: opened,
                beforeOpen: { sessionID in
                    guard sessionID == "stored-b", gatesNextOpenOfB else { return }
                    gatesNextOpenOfB = false
                    await gate.suspend()
                }
            )
        )
        addTeardownBlock { appState.client?.disconnect() }
        await appState.connect(with: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"))
        await waitUntil { appState.activeSessionId == "stored-b" && appState.messages.map(\.id) == ["live-stored-b"] }

        appState.turnState = .running
        appState.handleStreamEvent(.messageDelta(sessionId: "stored-b", text: "Still going"))
        let openedC = await appState.openSession("stored-c")
        XCTAssertTrue(openedC)
        XCTAssertNotNil(appState.followedChat(answering: ["stored-b"]))

        gatesNextOpenOfB = true
        let opening = Task { @MainActor in await appState.openSession("stored-b") }
        await gate.waitUntilSuspended()
        XCTAssertEqual(appState.offlineChatPresentation?.displayedMessages.last?.content, "Still going")
        XCTAssertNotNil(appState.followedChat(answering: ["stored-b"]), "Followed until the open lands")
        gate.resume()
        let landed = await opening.value
        XCTAssertTrue(landed)
        XCTAssertNil(appState.followedChat(answering: ["stored-b"]), "Its own transcript took over")
    }

    /// A chat with no saved copy opens as it always has.
    func testAChatWithNoSavedCopyOpensWithoutOne() async throws {
        useInMemoryKeychain()
        let gate = ControlledSuspension()
        var gated = false
        let live = [session("stored-a"), session("stored-b"), session("stored-c")]
        let opened = OpenedChats()
        let (appState, store, dashboard) = makeAppState(
            configureDefaults: { defaults in
                ChatResumeStore(defaults: defaults).setLastSessionID("stored-b", for: "default")
            },
            lifecycleOperations: connectedLifecycle(
                catalog: { _ in live },
                opened: opened,
                beforeOpen: { sessionID in
                    // Only the first open of it waits: the gate holds one
                    // suspension, and a later one would never be resumed.
                    guard sessionID == "stored-c", !gated else { return }
                    gated = true
                    await gate.suspend()
                }
            )
        )
        addTeardownBlock { appState.client?.disconnect() }
        // Connected through the seams, with stored-b on screen.
        await appState.connect(with: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"))
        await waitUntil { appState.activeSessionId == "stored-b" && appState.messages.map(\.id) == ["live-stored-b"] }
        seedCopy(store, dashboard: dashboard)

        let opening = Task { @MainActor in await appState.openSession("stored-c") }
        await gate.waitUntilSuspended()
        XCTAssertNil(appState.offlineChatPresentation)
        XCTAssertTrue(appState.messages.isEmpty)

        gate.resume()
        let landed = await opening.value
        XCTAssertTrue(landed)
        XCTAssertEqual(appState.messages.map(\.id), ["live-stored-c"])
    }

    /// A profile switch lists the target profile's rows as they showed last
    /// time until its own list lands, and saves the outgoing profile's.
    func testProfileSwitchListsTheTargetsSavedRowsUntilItsOwnListLands() async throws {
        useInMemoryKeychain()
        let gate = ControlledSuspension()
        let defaultLive = [session("default-a"), session("default-b")]
        let workLive = [session("work-live", profile: "work")]
        let opened = OpenedChats()
        let (appState, store, dashboard) = makeAppState(
            sessionCatalogLoader: { _ in defaultLive },
            lifecycleOperations: connectedLifecycle(
                catalog: { profile in
                    guard profile == "work" else { return defaultLive }
                    await gate.suspend()
                    return workLive
                },
                opened: opened
            )
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.isConnected = true
        appState.showLogin = false
        addTeardownBlock { appState.client?.disconnect() }
        await appState.loadSessions()
        seedChatList(store, dashboard: dashboard, profile: "work", sessions: [session("work-saved", profile: "work")])

        let switching = Task { @MainActor in await appState.switchProfile(to: "work") }
        await gate.waitUntilSuspended()

        XCTAssertEqual(appState.activeProfile, "work")
        XCTAssertTrue(appState.isShowingSavedChatList)
        XCTAssertEqual(appState.listedSessions.map(\.id), ["work-saved"])
        XCTAssertFalse(appState.isLoadingChatList)
        let outgoing = try XCTUnwrap(store.loadChatList(dashboardID: dashboard, profile: "default"))
        XCTAssertEqual(outgoing.sessions.map(\.id), ["default-a", "default-b"], "The outgoing profile's list was saved")

        gate.resume()
        await switching.value

        XCTAssertNil(appState.savedChatList)
        XCTAssertEqual(appState.listedSessions.map(\.id), ["work-live"])
    }

    /// Only a list Hermes sent since the saved files were last wiped is
    /// saved, and never from the sign-in screen: one still in memory may be
    /// another account's.
    func testSavedListIsRecordedOnlyFromALiveListWhileSignedIn() async throws {
        let live = [session("live-a"), session("live-b")]
        let (appState, store, dashboard) = makeAppState(sessionCatalogLoader: { _ in live })
        appState.connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        appState.showLogin = false
        appState.sessions = live

        appState.recordSavedChatList()
        XCTAssertNil(store.loadChatList(dashboardID: dashboard, profile: "default"),
                     "Rows Hermes didn't send in this process are never saved")

        await appState.loadSessions()
        appState.showLogin = true
        appState.recordSavedChatList()
        XCTAssertNil(store.loadChatList(dashboardID: dashboard, profile: "default"), "Never saved from sign-in")

        appState.showLogin = false
        appState.handleScenePhase(.background)
        let saved = try XCTUnwrap(store.loadChatList(dashboardID: dashboard, profile: "default"))
        XCTAssertEqual(saved.sessions.map(\.id), ["live-a", "live-b"])

        // A wipe (a sign-in, an auth failure) forgets that the list may be saved.
        appState.prepareInteractiveSignIn(baseURL: "https://one.example")
        appState.recordSavedChatList()
        XCTAssertNil(store.loadChatList(dashboardID: dashboard, profile: "default"))
    }

    func testDeletingAChatTakesItOutOfTheSavedList() {
        let (appState, store, dashboard) = makeAppState()
        seedChatList(store, dashboard: dashboard, sessions: [session("keep"), session("delete")])
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)

        appState.removeSessionFromLiveCatalog(session("delete"))

        XCTAssertEqual(appState.listedSessions.map(\.id), ["keep"])
    }

    func testSavedListLeavesWithItsScope() {
        let (appState, store, dashboard) = makeAppState()
        seedChatList(store, dashboard: dashboard, sessions: [session("stored-a")])
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        XCTAssertTrue(appState.isShowingSavedChatList)

        appState.setActiveProfileForTesting("work")
        XCTAssertNil(appState.savedChatList, "A list saved for one profile never shows under another")
        XCTAssertTrue(appState.listedSessions.isEmpty)

        appState.setActiveProfileForTesting("default")
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        XCTAssertTrue(appState.isShowingSavedChatList)
        appState.disconnect()
        XCTAssertNil(appState.savedChatList)
        XCTAssertNil(store.loadChatList(dashboardID: dashboard, profile: "default"), "Sign-out wipes the saved list")
    }

    // MARK: - Sending while connecting

    /// A message sent over the copy waits in it and in its file; the next
    /// one joins it, and a slash command isn't taken.
    func testAMessageSentOverTheCopyWaitsInItsChat() throws {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        appState.isConnecting = true

        XCTAssertTrue(appState.sendWhenConnected("  Hello  ", replyReference: nil))
        let pending = try XCTUnwrap(appState.pendingComposerSendOnScreen)
        XCTAssertEqual(pending.draftText, "Hello")
        XCTAssertEqual(pending.draftSessionID, "stored-a")
        XCTAssertTrue(pending.sessionIDs.contains("stored-a"))
        XCTAssertFalse(pending.isNewChat)
        XCTAssertEqual(pending.title, "A")
        XCTAssertEqual(store.loadPendingSends(dashboardID: dashboard).map(\.id), [pending.id])

        XCTAssertTrue(appState.sendWhenConnected("Again", replyReference: nil))
        XCTAssertEqual(appState.pendingComposerSendOnScreen?.draftText, "Hello\n\nAgain")
        XCTAssertEqual(appState.pendingComposerSendOnScreen?.id, pending.id, "One waiting message per chat")
        XCTAssertEqual(store.loadPendingSends(dashboardID: dashboard).map(\.draftText), ["Hello\n\nAgain"])

        XCTAssertFalse(appState.sendWhenConnected("/new", replyReference: nil))
        XCTAssertTrue(appState.messages.isEmpty, "Nothing went into the live transcript")
    }

    /// Back in the app, a reconnect stays quiet until a message waits for
    /// it: then the header says why the message hasn't gone (#1624).
    func testAMessageThatWaitsEndsTheQuietReturn() {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        appState.isConnecting = true
        appState.beginQuietReturnForTesting()
        XCTAssertTrue(appState.hidesBriefReconnect)

        XCTAssertTrue(appState.sendWhenConnected("Hello", replyReference: nil))

        XCTAssertFalse(appState.isReturningQuietly)
        XCTAssertFalse(appState.hidesBriefReconnect)
    }

    /// Typing over the copy picks its chat, so the one being typed in is
    /// the one that opens.
    func testTypingOverTheCopyPicksItsChat() throws {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        appState.isConnecting = true
        XCTAssertNil(appState.chatPickedFromSavedListIDForTesting)

        appState.noteComposerUserEdit()

        XCTAssertEqual(appState.chatPickedFromSavedListIDForTesting, "stored-a")
        let presentation = try XCTUnwrap(appState.offlineChatPresentation)
        XCTAssertTrue(presentation.isPickedChat)
        XCTAssertEqual(presentation.displayedMessages.map(\.id), ["u1", "a1"], "The copy stays on screen")
        XCTAssertEqual(appState.composerDraftKeyOnScreen.sessionID, "stored-a")
    }

    /// Edit puts the waiting message back in the composer; once it's there
    /// its file goes.
    func testEditingTheWaitingMessagePutsItBackInTheComposer() throws {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        appState.isConnecting = true
        appState.sendWhenConnected("Hello", replyReference: nil)

        appState.editPendingComposerSend()

        XCTAssertNil(appState.pendingComposerSend)
        let request = try XCTUnwrap(appState.composerRestoreRequests.first)
        XCTAssertEqual(appState.composerRestoreRequests.count, 1)
        XCTAssertEqual(request.draft.text, "Hello")
        XCTAssertTrue(request.focuses)
        XCTAssertEqual(request.key, appState.composerDraftKeyOnScreen)
        XCTAssertNil(appState.composerNotice)
        XCTAssertEqual(store.loadPendingSends(dashboardID: dashboard).count, 1, "Kept until the words are back")

        appState.consumeComposerRestoreRequest(request.id)
        XCTAssertTrue(appState.composerRestoreRequests.isEmpty)
        XCTAssertTrue(store.loadPendingSends(dashboardID: dashboard).isEmpty)
    }

    /// Another chat landing sends it nowhere: it goes back to its own
    /// chat's draft, with a line saying so.
    func testAMessageForAChatThatDidNotLandGoesBackToItsDraft() throws {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        appState.isConnecting = true
        appState.sendWhenConnected("Hello", replyReference: nil)

        appState.dismissOfflineChatPresentation()
        appState.sessions = [session("stored-b")]
        appState.activeSessionId = "stored-b"
        appState.settlePendingComposerSend()

        XCTAssertNil(appState.pendingComposerSend)
        let request = try XCTUnwrap(appState.composerRestoreRequests.first)
        XCTAssertEqual(request.key, ComposerDraftKey(dashboard: appState.activeDashboardID, profile: "default", sessionID: "stored-a"))
        XCTAssertEqual(request.draft.text, "Hello")
        XCTAssertFalse(request.focuses)
        XCTAssertEqual(
            appState.composerNotice,
            AppLocalization.string("Your message to “\("A")” wasn't sent. It's back in that chat's draft.", table: .chat)
        )
        XCTAssertTrue(appState.messages.isEmpty, "Nothing was sent")
    }

    /// Once its chat lands and is ready, it goes through the normal send,
    /// and its file goes with it.
    func testTheWaitingMessageSendsOnceItsChatIsReady() async throws {
        let sent = SentPrompts()
        let (appState, store, dashboard) = makeAppState(
            lifecycleOperations: ChatResumeLifecycleOperations(sendPrompt: { _, sessionID, text in
                sent.prompts.append((sessionID, text))
                return .accepted
            })
        )
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        appState.isConnecting = true
        appState.sendWhenConnected("Hello", replyReference: nil)
        XCTAssertTrue(sent.prompts.isEmpty)

        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.dismissOfflineChatPresentation()
        appState.sessions = [session("stored-a")]
        appState.activeSessionId = "stored-a"
        appState.isConnecting = false
        appState.isConnected = true

        await waitUntil { !sent.prompts.isEmpty }
        XCTAssertEqual(sent.prompts.map { $0.text }, ["Hello"])
        XCTAssertEqual(sent.prompts.map { $0.sessionID }, ["stored-a"])
        XCTAssertNil(appState.pendingComposerSend)
        await waitUntil { store.loadPendingSends(dashboardID: dashboard).isEmpty }
        XCTAssertTrue(appState.composerRestoreRequests.isEmpty)
    }

    /// Issue 2095: a send `rpc` refused before writing it (the socket had
    /// closed under it, its receive not failed yet) waits in its chat for
    /// the reconnect it starts, rather than coming back to the composer.
    func testASendThatFoundTheSocketClosedWaitsForTheReconnect() async throws {
        let sent = SentPrompts()
        var attempts = 0
        let (appState, store, dashboard) = makeAppState(
            lifecycleOperations: ChatResumeLifecycleOperations(sendPrompt: { _, sessionID, text in
                attempts += 1
                if attempts == 1 { throw HermesError.notConnected }
                sent.prompts.append((sessionID, text))
                return .accepted
            }),
            reconnectScheduler: { _, _ in {} }
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.sessions = [session("stored-a")]
        appState.activeSessionId = "stored-a"
        appState.isConnected = true

        let went = await appState.submitComposer(text: "Hello")

        XCTAssertTrue(went, "Kept, so the composer doesn't put the words back")
        XCTAssertEqual(attempts, 1)
        XCTAssertTrue(sent.prompts.isEmpty)
        XCTAssertEqual(appState.pendingComposerSend?.draftText, "Hello")
        XCTAssertFalse(appState.isConnected, "The drop is known at once")
        XCTAssertEqual(appState.turnState, .reconnecting)
        XCTAssertFalse(appState.messages.contains { $0.content == "Hello" }, "The waiting message shows in its place")
        XCTAssertNil(appState.errorMessage)
        XCTAssertTrue(appState.composerRestoreRequests.isEmpty)
        await waitUntil { store.loadPendingSends(dashboardID: dashboard).count == 1 }
    }

    /// A send with a picture can't wait as text: it still comes back, and
    /// says why.
    func testAPictureWhoseUploadFoundTheSocketClosedSaysWhyUntilItsChatIsLeft() async throws {
        var operations = ChatResumeLifecycleOperations(sendPrompt: { _, _, _ in .accepted })
        // The upload is what finds the socket closed.
        operations.uploadAttachment = { _, _, _ in throw HermesError.notConnected }
        let (appState, _, _) = makeAppState(lifecycleOperations: operations, reconnectScheduler: { _, _ in {} })
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.sessions = [session("stored-a")]
        appState.activeSessionId = "stored-a"
        appState.isConnected = true
        let photo = Attachment(
            id: UUID().uuidString,
            name: "photo.jpg",
            uri: "file:///tmp/photo.jpg",
            mimeType: "image/jpeg",
            kind: .image
        )

        let went = await appState.submitComposer(text: "What is this?", attachments: [photo])

        XCTAssertFalse(went)
        XCTAssertNil(appState.pendingComposerSend)
        XCTAssertFalse(appState.isConnected, "The reconnect starts all the same")
        XCTAssertNotNil(appState.errorMessage, "Said under the composer, now shown while it's unlocked too")
        let failure = try XCTUnwrap(appState.sendFailureShown)

        // Leaving its chat takes the line with it.
        appState.sessions.append(session("stored-b"))
        appState.activeSessionId = "stored-b"
        // The recovery's own sync may have said something since: that stays.
        XCTAssertNotEqual(appState.errorMessage, failure)
        XCTAssertNil(appState.sendFailureShown)
    }

    /// Queue (#842): Hermes keeps the message as the next turn, so it goes
    /// even if the app closes. It is sent at once, marked queued, and the
    /// running reply goes on streaming meanwhile.
    func testQueueHandsTheMessageToHermesAndKeepsTheReplyStreaming() async throws {
        let plain = SentPrompts()
        let queued = SentPrompts()
        var operations = ChatResumeLifecycleOperations(sendPrompt: { _, sessionID, text in
            plain.prompts.append((sessionID, text))
            return .accepted
        })
        operations.sendQueuedPrompt = { _, sessionID, text in
            queued.prompts.append((sessionID, text))
            return .queued
        }
        let (appState, _, _) = makeAppState(lifecycleOperations: operations)
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.sessions = [session("stored-a")]
        appState.activeSessionId = "stored-a"
        appState.isConnected = true
        appState.handleStreamEvent(.sessionBusy(sessionId: "stored-a", busy: true))
        appState.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "Partial answer"))
        await waitUntil { appState.streamingText == "Partial answer" }

        let sent = await appState.submitComposer(text: "Next one", busyMode: .queue)

        XCTAssertTrue(sent)
        XCTAssertEqual(queued.prompts.map { $0.text }, ["Next one"])
        XCTAssertEqual(queued.prompts.map { $0.sessionID }, ["stored-a"])
        XCTAssertTrue(plain.prompts.isEmpty, "Queue never goes as a plain send, which would steer or interrupt")
        XCTAssertEqual(appState.messages.last?.content, "Next one")
        XCTAssertEqual(appState.streamingText, "Partial answer")
        XCTAssertEqual(appState.turnState, .running)
        XCTAssertNil(appState.pendingComposerSend, "Nothing waits on the phone")
    }

    /// #1146: a photo sent while Hermes replies goes up and is queued as
    /// the next turn, whatever the chat's busy mode.
    func testAttachmentsWhileRunningGoAsQueue() async throws {
        let plain = SentPrompts()
        let queued = SentPrompts()
        let uploads = SentPrompts()
        let steers = SentPrompts()
        var operations = ChatResumeLifecycleOperations(
            sendPrompt: { _, sessionID, text in
                plain.prompts.append((sessionID, text))
                return .accepted
            },
            steer: { _, sessionID, text in steers.prompts.append((sessionID, text)) }
        )
        operations.sendQueuedPrompt = { _, sessionID, text in
            queued.prompts.append((sessionID, text))
            return .queued
        }
        operations.uploadAttachment = { _, sessionID, attachment in
            uploads.prompts.append((sessionID, attachment.name))
            return nil
        }
        let (appState, _, _) = makeAppState(lifecycleOperations: operations)
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.sessions = [session("stored-a")]
        appState.activeSessionId = "stored-a"
        appState.isConnected = true
        appState.handleStreamEvent(.sessionBusy(sessionId: "stored-a", busy: true))
        let photo = Attachment(
            id: UUID().uuidString,
            name: "photo.jpg",
            uri: "file:///tmp/photo.jpg",
            mimeType: "image/jpeg",
            kind: .image
        )

        XCTAssertEqual(appState.composerAction(hasText: true, hasAttachments: true), .queue)
        let sent = await appState.submitComposer(text: "What is this?", attachments: [photo])

        XCTAssertTrue(sent)
        XCTAssertEqual(uploads.prompts.map { $0.text }, ["photo.jpg"])
        XCTAssertEqual(queued.prompts.map { $0.text }, ["What is this?"])
        XCTAssertTrue(steers.prompts.isEmpty, "Steer takes text alone")
        XCTAssertTrue(plain.prompts.isEmpty, "Never a plain send, which would steer or interrupt")
        XCTAssertEqual(appState.messages.last?.attachments?.map(\.name), ["photo.jpg"])
        XCTAssertEqual(appState.turnState, .running)
        XCTAssertNil(appState.errorMessage)
    }

    /// A Hermes without Queue can't take the files mid-reply, and has no
    /// steer or interrupt to point at for them.
    func testAttachmentsWhileRunningOnAHermesWithoutQueueSayWhy() async throws {
        var operations = ChatResumeLifecycleOperations(sendPrompt: { _, _, _ in .accepted })
        operations.sendQueuedPrompt = { _, _, _ in throw HermesClient.QueueUnsupportedError() }
        operations.uploadAttachment = { _, _, _ in nil }
        let (appState, _, _) = makeAppState(lifecycleOperations: operations)
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.sessions = [session("stored-a")]
        appState.activeSessionId = "stored-a"
        appState.isConnected = true
        appState.handleStreamEvent(.sessionBusy(sessionId: "stored-a", busy: true))
        let photo = Attachment(
            id: UUID().uuidString,
            name: "photo.jpg",
            uri: "file:///tmp/photo.jpg",
            mimeType: "image/jpeg",
            kind: .image
        )

        // The chat re-sync after the refusal may post its own error later.
        var shown: [String?] = []
        let subscription = appState.$errorMessage.dropFirst().sink { shown.append($0) }
        defer { subscription.cancel() }

        let sent = await appState.submitComposer(text: "", attachments: [photo])

        XCTAssertFalse(sent, "The composer keeps the files")
        XCTAssertTrue(shown.contains(HermesClient.QueueUnsupportedError.attachmentsMessage), "\(shown)")
    }

    /// A message an earlier run left waiting comes back as a draft at
    /// launch and is never sent on its own.
    func testAMessageLeftWaitingComesBackAsADraftAtLaunch() throws {
        let store = makeStore()
        let dashboard = UUID()
        let left = PendingComposerSend(
            draftText: "Left behind",
            replyReference: nil,
            dashboardID: dashboard,
            profile: "default",
            sessionIDs: ["stored-a"],
            draftSessionID: "stored-a",
            isNewChat: false,
            title: "A"
        )
        store.recordPendingSend(left)
        seedCopy(store, dashboard: dashboard)
        let (appState, _, _) = makeAppState(sharing: store, dashboard: dashboard)

        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)

        XCTAssertNil(appState.pendingComposerSend, "Not sent on its own")
        let request = try XCTUnwrap(appState.composerRestoreRequests.first)
        XCTAssertEqual(request.pending?.id, left.id)
        XCTAssertEqual(request.draft.text, "Left behind")
        XCTAssertEqual(request.key, left.draftKey)
        XCTAssertNotNil(appState.composerNotice)
    }

    /// Away a long time, the chat may have moved on: the message comes back
    /// as a draft. A short time away keeps it waiting.
    func testALongAbsenceReturnsTheWaitingMessageToItsDraft() throws {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        appState.isConnecting = true
        appState.sendWhenConnected("Hello", replyReference: nil)
        let queuedAt = try XCTUnwrap(appState.pendingComposerSend?.queuedAt)
        let leftAt = queuedAt.addingTimeInterval(1)
        appState.lastLeftForegroundAt = leftAt

        appState.returnPendingComposerSendAfterLongAbsence(now: leftAt.addingTimeInterval(60))
        XCTAssertNotNil(appState.pendingComposerSend)

        appState.returnPendingComposerSendAfterLongAbsence(
            now: leftAt.addingTimeInterval(AppState.pendingComposerSendAbsenceLimit + 1)
        )
        XCTAssertNil(appState.pendingComposerSend)
        XCTAssertEqual(appState.composerRestoreRequests.first?.draft.text, "Hello")
        XCTAssertEqual(
            appState.composerNotice,
            AppLocalization.string("Your message wasn't sent. It's back in the composer.", table: .chat)
        )
    }

    /// The waiting file goes with its dashboard and with a full wipe, but a
    /// dashboard switch keeps it for the next visit.
    func testTheWaitingFileLeavesWithItsDashboard() {
        let store = makeStore()
        let one = UUID()
        let two = UUID()
        for dashboard in [one, two] {
            store.recordPendingSend(PendingComposerSend(
                draftText: "Hello",
                replyReference: nil,
                dashboardID: dashboard,
                profile: "default",
                sessionIDs: [],
                draftSessionID: ComposerDraftKey.newConversationSessionID,
                isNewChat: true,
                title: "New conversation"
            ))
        }
        XCTAssertEqual(store.loadPendingSends(dashboardID: one).count, 1)

        store.removeDashboard(one)
        XCTAssertTrue(store.loadPendingSends(dashboardID: one).isEmpty)
        XCTAssertEqual(store.loadPendingSends(dashboardID: two).count, 1)

        store.removeAll()
        XCTAssertTrue(store.loadPendingSends(dashboardID: two).isEmpty)
    }

    /// A newer message in the same chat's file isn't removed by the older
    /// one's words coming back.
    func testRemovingAnOlderWaitingMessageKeepsANewerOne() {
        let store = makeStore()
        let dashboard = UUID()
        func pending(_ text: String) -> PendingComposerSend {
            PendingComposerSend(
                draftText: text,
                replyReference: nil,
                dashboardID: dashboard,
                profile: "default",
                sessionIDs: ["stored-a"],
                draftSessionID: "stored-a",
                isNewChat: false,
                title: "A"
            )
        }
        let older = pending("Older")
        let newer = pending("Newer")
        store.recordPendingSend(older)
        store.recordPendingSend(newer)

        store.removePendingSend(id: older.id, dashboardID: dashboard, profile: "default")
        XCTAssertEqual(store.loadPendingSends(dashboardID: dashboard).map(\.id), [newer.id])
    }

    func testACardsChatIsTheSameUnderItsOtherIds() throws {
        let (appState, _, _) = makeAppState()
        var row = session("stored-a")
        row.storedSessionId = "stored-a"
        row.alternateIds = ["runtime-a"]
        appState.sessions = [row]
        func chat(_ dashboard: String, _ profile: String, _ id: String) throws -> String {
            try XCTUnwrap(RichCardActionContext.chat(dashboard: dashboard, profile: profile, sessionID: id))
        }
        XCTAssertTrue(appState.richCardChatsAreSame(try chat("d", "default", "runtime-a"), try chat("d", "default", "stored-a")),
                      "a new chat's durable id is the same chat, so its card keeps what was typed")
        XCTAssertFalse(appState.richCardChatsAreSame(try chat("d", "default", "runtime-a"), try chat("e", "default", "stored-a")))
        XCTAssertFalse(appState.richCardChatsAreSame(try chat("d", "default", "stored-a"), try chat("d", "work", "stored-a")))
        XCTAssertFalse(appState.richCardChatsAreSame(try chat("d", "default", "stored-a"), try chat("d", "default", "stored-b")))
        XCTAssertFalse(RichCardActionContext.mayFollowUp(tappedIn: try chat("d", "default", "runtime-a"),
                                                         openChat: try chat("d", "default", "stored-b"),
                                                         composerIsEnabled: true, draft: "",
                                                         sameChat: appState.richCardChatsAreSame))
        XCTAssertTrue(RichCardActionContext.mayFollowUp(tappedIn: try chat("d", "default", "runtime-a"),
                                                        openChat: try chat("d", "default", "stored-a"),
                                                        composerIsEnabled: true, draft: "",
                                                        sameChat: appState.richCardChatsAreSame),
                      "a tap's message still goes once the chat gets its durable id")
    }

    /// Issue 4127: a Bot Chat opened from the "default" workspace keeps its
    /// draft under that profile; opening one of its workstreams moves the
    /// workspace to the bot's profile, and the Bot Chat reopened there asks
    /// for the draft under that one. Nothing else matches: not a workstream
    /// or an ordinary chat, a profile the Bot Chat wasn't opened from, a New
    /// Chat or another dashboard's key.
    func testABotChatsDraftSurvivesAWorkstreamAndBack() throws {
        let (appState, dashboard) = makeAppStateAfterABotChatTrip(bot: "nova", sessionID: "bot-chat")
        func key(_ profile: String, _ id: String) -> ComposerDraftKey {
            ComposerDraftKey(dashboard: dashboard, profile: profile, sessionID: id)
        }
        XCTAssertEqual(appState.composerDraftKeyOnScreen, key("nova", "bot-chat"))
        XCTAssertTrue(appState.composerDraftKeysAreSameChat(key("default", "bot-chat"), key("nova", "bot-chat")))
        XCTAssertTrue(appState.composerDraftKeysAreSameChat(key("nova", "bot-chat"), key("default", "bot-chat")))
        XCTAssertFalse(appState.composerDraftKeysAreSameChat(key("default", "workstream"), key("nova", "bot-chat")),
                       "A workstream's key is no Bot Chat's")
        XCTAssertFalse(appState.composerDraftKeysAreSameChat(key("default", "ordinary"), key("nova", "ordinary")),
                       "An ordinary chat's key on another profile is another chat's")
        XCTAssertFalse(appState.composerDraftKeysAreSameChat(key("scout", "bot-chat"), key("nova", "bot-chat")),
                       "Nova's Bot Chat was never opened from the scout workspace")
        XCTAssertFalse(appState.composerDraftKeysAreSameChat(
            key("default", "bot-chat"),
            ComposerDraftKey(dashboard: dashboard, profile: "nova", sessionID: ComposerDraftKey.newConversationSessionID)
        ))
        XCTAssertFalse(appState.composerDraftKeysAreSameChat(
            key("default", "bot-chat"),
            ComposerDraftKey(dashboard: UUID(), profile: "nova", sessionID: "bot-chat")
        ), "Another dashboard's")
    }

    /// A draft moved to the bot's key by Back is still the Bot Chat's when it
    /// is opened again from the workspace it came from (the review of #4147).
    func testABotChatsDraftFollowsItBackToItsOriginalWorkspace() throws {
        let (appState, dashboard) = makeAppStateAfterABotChatTrip(bot: "nova", sessionID: "bot-chat")
        func key(_ profile: String, _ id: String) -> ComposerDraftKey {
            ComposerDraftKey(dashboard: dashboard, profile: profile, sessionID: id)
        }
        // The workspace is the one the Bot Chat was opened from.
        appState.activeProfile = "default"
        XCTAssertEqual(appState.composerDraftKeyOnScreen, key("default", "bot-chat"))
        XCTAssertTrue(appState.composerDraftKeysAreSameChat(key("default", "bot-chat"), key("nova", "bot-chat")))
        XCTAssertTrue(appState.composerDraftKeysAreSameChat(key("nova", "bot-chat"), key("default", "bot-chat")))
        // Still no other chat's, nor another bot's workspace.
        XCTAssertFalse(appState.composerDraftKeysAreSameChat(key("default", "ordinary"), key("nova", "ordinary")))
        XCTAssertFalse(appState.composerDraftKeysAreSameChat(key("default", "workstream"), key("nova", "bot-chat")))
        XCTAssertFalse(appState.composerDraftKeysAreSameChat(key("scout", "bot-chat"), key("nova", "bot-chat")))
        // Another chat on screen: the pair is no longer the open Bot Chat's.
        appState.activeSessionId = "other-chat"
        XCTAssertFalse(appState.composerDraftKeysAreSameChat(key("default", "bot-chat"), key("nova", "bot-chat")))
    }

    /// Two bots whose Bot Chats share a session id keep their own drafts:
    /// neither bot's key matches the other's, whichever is on screen.
    func testTwoBotsSharingASessionIDNeverExchangeDrafts() throws {
        let (appState, dashboard) = makeAppStateAfterABotChatTrip(bot: "atlas", sessionID: "shared-chat")
        appState.activeProfile = "default"
        appState.noteBotChatSessionForTesting("shared-chat", profile: "scout")
        func key(_ profile: String, _ id: String) -> ComposerDraftKey {
            ComposerDraftKey(dashboard: dashboard, profile: profile, sessionID: id)
        }
        appState.activeProfile = "scout"
        XCTAssertFalse(appState.composerDraftKeysAreSameChat(key("atlas", "shared-chat"), key("scout", "shared-chat")),
                       "Atlas's draft never moves into Scout's composer")
        XCTAssertFalse(appState.composerDraftKeysAreSameChat(key("scout", "shared-chat"), key("atlas", "shared-chat")))
        XCTAssertTrue(appState.composerDraftKeysAreSameChat(key("default", "shared-chat"), key("scout", "shared-chat")),
                      "Scout's own trip still keeps its draft")

        appState.activeProfile = "default"
        appState.noteBotChatSessionForTesting("shared-chat", profile: "atlas")
        appState.activeProfile = "atlas"
        XCTAssertFalse(appState.composerDraftKeysAreSameChat(key("scout", "shared-chat"), key("atlas", "shared-chat")),
                       "Nor Scout's into Atlas's")
        XCTAssertTrue(appState.composerDraftKeysAreSameChat(key("default", "shared-chat"), key("atlas", "shared-chat")))
    }

    /// The cross-profile variant of
    /// `testAWaitingSendCannotFollowAReattributedRuntimeAlias`: a runtime id
    /// the Bot Chat answered to before the trip, which Hermes has since
    /// handed to another chat in the bot's list, carries no draft into it.
    func testABotChatsDraftCannotFollowAReattributedRuntimeAlias() throws {
        let (appState, dashboard) = makeAppStateAfterABotChatTrip(bot: "nova", sessionID: "bot-chat") { appState in
            var botRow = self.session("bot-chat", profile: "nova")
            botRow.storedSessionId = "bot-chat"
            botRow.alternateIds = ["runtime-x"]
            appState.sessions = [botRow]
        }
        let beforeTheTrip = ComposerDraftKey(dashboard: dashboard, profile: "default", sessionID: "runtime-x")
        let afterBack = ComposerDraftKey(dashboard: dashboard, profile: "nova", sessionID: "bot-chat")
        XCTAssertTrue(appState.composerDraftKeysAreSameChat(beforeTheTrip, afterBack),
                      "The Bot Chat under another of its own ids")

        var botRow = session("bot-chat", profile: "nova")
        botRow.storedSessionId = "bot-chat"
        var other = session("stored-b", profile: "nova")
        other.storedSessionId = "stored-b"
        other.alternateIds = ["runtime-x"]
        appState.sessions = [botRow, other]

        XCTAssertFalse(appState.composerDraftKeysAreSameChat(beforeTheTrip, afterBack),
                       "The old alias now belongs to another chat")
        XCTAssertFalse(appState.composerDraftKeysAreSameChat(afterBack, beforeTheTrip))
    }

    /// A send that failed while the Bot Chat's workstream was open comes
    /// back after Back: its words go to the field of the Bot Chat reopened
    /// under the bot's profile, and the composer says so.
    func testAFailedSendReturnedAfterBackLandsInTheBotChatsComposer() throws {
        let (appState, dashboard) = makeAppStateAfterABotChatTrip(bot: "nova", sessionID: "bot-chat")
        let sentFrom = ComposerDraftKey(dashboard: dashboard, profile: "default", sessionID: "bot-chat")

        appState.returnFailedComposerSubmission(
            ComposerDraft(text: "Words that didn't go", attachments: [], replyReference: nil),
            key: sentFrom,
            dashboardID: dashboard,
            title: "Nova",
            stoppedQuietly: true
        )

        let request = try XCTUnwrap(appState.composerRestoreRequests.first)
        XCTAssertEqual(request.draft.text, "Words that didn't go")
        XCTAssertTrue(appState.composerDraftKeysAreSameChat(request.key, appState.composerDraftKeyOnScreen),
                      "The composer's field takes the request, as its lookup and its field check read it")
        XCTAssertEqual(
            appState.composerNotice,
            AppLocalization.string("Your message wasn't sent. It's back in the composer.", table: .chat)
        )
    }

    /// The waiting-message path of the same trip (issue 4168): a message
    /// queued in the Bot Chat under the workspace profile, handed back once
    /// the Bot Chat is reopened under the bot's profile, goes to that
    /// composer's field and the composer says why.
    func testAWaitingMessageHandedBackAfterBackLandsInTheBotChatsComposerAndSaysSo() throws {
        let (appState, dashboard) = makeAppStateAfterABotChatTrip(bot: "nova", sessionID: "bot-chat")
        let pending = PendingComposerSend(
            draftText: "Words still waiting", replyReference: nil, dashboardID: dashboard,
            profile: "default", sessionIDs: ["bot-chat"],
            draftSessionID: "bot-chat", isNewChat: false, title: "Nova"
        )
        appState.pendingComposerSend = pending

        appState.returnPendingComposerSendToDraft(pending)

        XCTAssertNil(appState.pendingComposerSend)
        let request = try XCTUnwrap(appState.composerRestoreRequests.first)
        XCTAssertEqual(request.draft.text, "Words still waiting")
        XCTAssertTrue(appState.composerDraftKeysAreSameChat(request.key, appState.composerDraftKeyOnScreen),
                      "The Bot Chat's field takes the words under the bot's profile")
        XCTAssertNotNil(appState.composerNotice, "The composer on screen is that chat's, so it says the words came back")

        // Another chat on screen is not that Bot Chat: its composer says nothing about them.
        let (other, otherDashboard) = makeAppStateAfterABotChatTrip(bot: "nova", sessionID: "bot-chat")
        other.activeSessionId = "other-chat"
        let left = PendingComposerSend(
            draftText: "Words still waiting", replyReference: nil, dashboardID: otherDashboard,
            profile: "default", sessionIDs: ["bot-chat"],
            draftSessionID: "bot-chat", isNewChat: false, title: "Nova"
        )
        other.pendingComposerSend = left
        other.returnPendingComposerSendToDraft(left)
        XCTAssertNil(other.composerNotice)
    }

    func testAWaitingSendCannotFollowAReattributedRuntimeAlias() throws {
        let (appState, _, dashboard) = makeAppState()
        let pending = PendingComposerSend(
            draftText: "Only for A", replyReference: nil, dashboardID: dashboard,
            profile: "default", sessionIDs: ["stored-a", "runtime-x"],
            draftSessionID: "stored-a", isNewChat: false, title: "A"
        )
        var original = session("stored-a")
        original.storedSessionId = "stored-a"
        original.alternateIds = ["runtime-x"]
        appState.sessions = [original]
        appState.activeSessionId = "runtime-x"
        XCTAssertTrue(appState.isOnScreen(pending))
        var other = session("stored-b")
        other.storedSessionId = "stored-b"
        other.alternateIds = ["runtime-x"]
        appState.sessions = [other]
        appState.activeSessionId = "runtime-x"
        appState.pendingComposerSend = pending
        appState.isConnected = true

        XCTAssertFalse(appState.isOnScreen(pending), "The old alias now belongs to B")
        XCTAssertFalse(appState.composerDraftKeysAreSameChat(
            pending.draftKey, ComposerDraftKey(dashboard: appState.activeDashboardID, profile: "default", sessionID: "runtime-x")
        ), "Restoration must not follow the stale scroll alias either")
        appState.settlePendingComposerSend()
        XCTAssertNil(appState.pendingComposerSend)
        XCTAssertEqual(appState.composerRestoreRequests.first?.key.sessionID, "stored-a")
        XCTAssertTrue(appState.messages.isEmpty)
    }

    /// Issues 2781, 2782: an alias two listed rows carry is neither's, in
    /// either row order, and a draft saved under a runtime id Hermes later
    /// handed to another chat goes back to its own chat's durable id.
    func testADraftNeverFollowsARuntimeIdToAnotherChat() throws {
        let (appState, _, dashboard) = makeAppState()
        var original = session("stored-a")
        original.storedSessionId = "stored-a"
        original.alternateIds = ["runtime-x"]
        var other = session("stored-b")
        other.storedSessionId = "stored-b"
        other.alternateIds = ["runtime-x"]
        let storedA = ComposerDraftKey(dashboard: dashboard, profile: "default", sessionID: "stored-a")
        let runtimeX = ComposerDraftKey(dashboard: dashboard, profile: "default", sessionID: "runtime-x")
        let storedB = ComposerDraftKey(dashboard: dashboard, profile: "default", sessionID: "stored-b")

        let pending = PendingComposerSend(
            draftText: "Only for A", replyReference: nil, dashboardID: dashboard,
            profile: "default", sessionIDs: ["stored-a", "runtime-x"],
            draftSessionID: "stored-a", isNewChat: false, title: "A"
        )
        for rows in [[original, other], [other, original]] {
            appState.sessions = rows
            XCTAssertFalse(appState.composerDraftKeysAreSameChat(storedA, runtimeX), "A shared alias is neither chat's")
            XCTAssertFalse(appState.composerDraftKeysAreSameChat(runtimeX, storedB))
            XCTAssertNil(appState.composerDraftOwner(for: runtimeX))
            // A waiting message's on-screen check doesn't go by row order
            // either: the row recorded as the chat opened decides, and with
            // none, neither chat is taken for the one on screen (#2794 review).
            appState.activeSessionId = "runtime-x"
            appState.rowOfChatOnScreen = nil
            XCTAssertFalse(appState.liveChatOwnsComposerDraftSessionID("stored-a"))
            XCTAssertFalse(appState.liveChatOwnsComposerDraftSessionID("stored-b"))
            appState.rowOfChatOnScreen = (original, ["runtime-x"], appState.activeDashboardID, appState.activeProfile)
            XCTAssertTrue(appState.isOnScreen(pending), "A is on screen, in either order")
            XCTAssertFalse(appState.liveChatOwnsComposerDraftSessionID("stored-b"))
            appState.rowOfChatOnScreen = nil
            appState.activeSessionId = nil
        }

        // Two rows owning the id directly (the old row still listed under
        // it) is neither's too, in either order (#2794 review).
        var ownA = session("runtime-x")
        ownA.storedSessionId = "stored-a"
        var ownB = session("runtime-x")
        ownB.storedSessionId = "stored-b"
        for rows in [[ownA, ownB], [ownB, ownA]] {
            appState.sessions = rows
            XCTAssertNil(appState.composerDraftOwner(for: runtimeX))
            XCTAssertTrue(appState.composerDraftKey(runtimeX, isNotChatOf: "stored-a"), "B opening as runtime-x doesn't get A's draft")
            XCTAssertFalse(appState.composerDraftKeysAreSameChat(runtimeX, storedB))
        }

        // While only A carries it, the alias is A's: a rotation keeps the draft.
        appState.sessions = [original]
        XCTAssertTrue(appState.composerDraftKeysAreSameChat(storedA, runtimeX))
        XCTAssertEqual(appState.composerDraftOwner(for: runtimeX), "stored-a")

        let store = ComposerDraftStore()
        store.save(ComposerDraft(text: "Only for A", attachments: []), for: runtimeX,
                   owner: appState.composerDraftOwner(for: runtimeX))
        XCTAssertFalse(appState.composerDraftKey(runtimeX, isNotChatOf: "stored-a"))

        // Hermes hands runtime-x to B, alone or with A still carrying it.
        for rows in [[other], [original, other]] {
            appState.sessions = rows
            XCTAssertTrue(appState.composerDraftKey(runtimeX, isNotChatOf: "stored-a"), "runtime-x isn't A's any more")
        }
        // An id no row lists says nothing: the draft stays where it is.
        appState.sessions = []
        XCTAssertFalse(appState.composerDraftKey(runtimeX, isNotChatOf: "stored-a"))

        store.save(ComposerDraft(text: "Earlier words", attachments: []), for: storedA)
        store.returnDraft(from: runtimeX, toOwner: "stored-a")
        XCTAssertFalse(store.hasDraft(for: runtimeX), "B opening as runtime-x starts empty")
        XCTAssertTrue(store.draft(for: storedA).text.contains("Only for A"))
        XCTAssertTrue(store.draft(for: storedA).text.contains("Earlier words"), "Neither draft is lost")
        XCTAssertEqual(store.owner(of: storedA), "stored-a")
    }

    func testACardTapKeepsToItsChatAcrossARotationButNotAReattribution() throws {
        let (appState, _, _) = makeAppState()
        var original = session("stored-a")
        original.storedSessionId = "stored-a"
        original.alternateIds = ["runtime-old", "runtime-new"]
        appState.sessions = [original]
        appState.activeSessionId = "runtime-old"
        let tapped = try XCTUnwrap(appState.richCardChat)
        appState.activeSessionId = "runtime-new"
        XCTAssertEqual(appState.richCardChat, tapped, "the same chat under its next runtime id")
        var other = session("stored-b")
        other.storedSessionId = "stored-b"
        other.alternateIds = ["runtime-new"]
        appState.sessions = [other]
        XCTAssertNotEqual(appState.richCardChat, tapped, "the runtime id now belongs to B")
        XCTAssertFalse(RichCardActionContext.mayFollowUp(
            tappedIn: tapped, openChat: appState.richCardChat, composerIsEnabled: true, draft: ""))
    }

    func testANewChatsWaitingMessageCannotFollowAReattributedCreatedRuntime() throws {
        let (appState, store, dashboard) = makeAppState()
        let pending = PendingComposerSend(
            draftText: "Only for the new chat", replyReference: nil, dashboardID: dashboard,
            profile: "default", sessionIDs: [],
            draftSessionID: ComposerDraftKey.newConversationSessionID, isNewChat: true, title: "New conversation"
        )
        XCTAssertTrue(store.recordPendingSend(pending))
        var created = session("stored-a")
        created.storedSessionId = "stored-a"
        created.alternateIds = ["runtime-x"]
        appState.sessions = [created]
        appState.activeSessionId = "runtime-x"
        appState.shownChat.newChatOpenedSessionID = "runtime-x"
        appState.shownChat.newChatOpenedDurableSessionID = "stored-a"
        XCTAssertTrue(appState.isOnScreen(pending))
        var other = session("stored-b")
        other.storedSessionId = "stored-b"
        other.alternateIds = ["runtime-x"]
        appState.sessions = [other]

        XCTAssertFalse(appState.isOnScreen(pending))
        appState.restoreFailedPendingComposerSend(
            pending, submittedDraftKey: ComposerDraftKey(dashboard: appState.activeDashboardID, profile: "default", sessionID: "stored-a")
        )
        XCTAssertEqual(appState.composerRestoreRequests.first?.key.sessionID, "stored-a")
    }

    func testFailedPendingSubmissionDoesNotRestoreIntoAReattributedRuntimeDraft() throws {
        let (appState, store, dashboard) = makeAppState()
        let pending = PendingComposerSend(
            draftText: "Only for A", replyReference: nil, dashboardID: dashboard,
            profile: "default", sessionIDs: ["stored-a", "runtime-x"],
            draftSessionID: "stored-a", isNewChat: false, title: "A"
        )
        XCTAssertTrue(store.recordPendingSend(pending))
        var other = session("stored-b")
        other.storedSessionId = "stored-b"
        other.alternateIds = ["runtime-x"]
        appState.sessions = [other]
        appState.activeSessionId = "runtime-x"

        appState.restoreFailedPendingComposerSend(
            pending, submittedDraftKey: ComposerDraftKey(dashboard: appState.activeDashboardID, profile: "default", sessionID: "runtime-x")
        )

        XCTAssertEqual(appState.composerRestoreRequests.first?.key, pending.draftKey)
    }

    func testAWaitingSendStillMatchesItsDurableChatAfterRuntimeRotation() {
        let (appState, _, dashboard) = makeAppState()
        let pending = PendingComposerSend(
            draftText: "Only for A", replyReference: nil, dashboardID: dashboard,
            profile: "default", sessionIDs: ["stored-a", "runtime-old"],
            draftSessionID: "stored-a", isNewChat: false, title: "A"
        )
        var current = session("stored-a")
        current.storedSessionId = "stored-a"
        current.alternateIds = ["runtime-new"]
        appState.sessions = [current]
        appState.activeSessionId = "runtime-new"

        XCTAssertTrue(appState.isOnScreen(pending))
    }

    /// With no network, an attempt the reconnect timer makes anyway leaves a
    /// pending New Chat saying Connecting…, not flipping to take text.
    func testAPendingNewChatStaysConnectingThroughAnAttemptWithNoNetwork() {
        let (appState, store, dashboard) = makeAppState()
        appState.networkPathUsable = true
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        appState.showLogin = false
        appState.isConnecting = true
        appState.startNewChat()
        XCTAssertTrue(appState.showsPendingNewChat)
        XCTAssertEqual(appState.composerChatOnScreen, .newChat)
        XCTAssertTrue(appState.composerWaitsForChat, "With a network an attempt takes the message")

        appState.networkPathUsable = false
        XCTAssertEqual(appState.composerPlaceholder, AppLocalization.string("Connecting…"))
        XCTAssertFalse(appState.composerWaitsForChat)
        XCTAssertFalse(appState.composerTakesText)
        appState.isConnecting = false
        XCTAssertEqual(appState.composerPlaceholder, AppLocalization.string("Connecting…"))
        XCTAssertFalse(appState.composerTakesText)
        appState.networkPathUsable = true
    }

    func testTypingInAPendingNewChatDoesNotPickTheHiddenSavedCopy() {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        appState.showLogin = false
        appState.isConnecting = true
        appState.startNewChat()
        XCTAssertTrue(appState.showsPendingNewChat)

        appState.noteComposerUserEdit()

        XCTAssertNil(appState.chatPickedFromSavedListIDForTesting)
        XCTAssertEqual(appState.composerChatOnScreen, .newChat)
        XCTAssertFalse(appState.offlineChatPresentation?.isPickedChat == true)
    }

    func testFailedPendingSubmissionCannotRestoreWordsAfterSignOut() throws {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        appState.isConnecting = true
        appState.sendWhenConnected("Account A's words", replyReference: nil)
        let pending = try XCTUnwrap(appState.pendingComposerSend)
        let key = appState.composerDraftKeyOnScreen
        appState.pendingComposerSend = nil // Delivery has taken ownership.
        appState.disconnect()
        XCTAssertTrue(store.loadPendingSends(dashboardID: dashboard).isEmpty)

        // The suspended submission's failure arrives after account cleanup.
        appState.restoreFailedPendingComposerSend(pending, submittedDraftKey: key)

        XCTAssertTrue(appState.composerRestoreRequests.isEmpty)
        XCTAssertNil(appState.composerNotice)
    }

    func testFailedPendingSubmissionRestoresWordsWhileTheirFileStillBelongsToTheAccount() throws {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        appState.isConnecting = true
        appState.sendWhenConnected("Restore these words", replyReference: nil)
        let pending = try XCTUnwrap(appState.pendingComposerSend)
        let key = appState.composerDraftKeyOnScreen
        appState.pendingComposerSend = nil

        appState.restoreFailedPendingComposerSend(pending, submittedDraftKey: key)

        XCTAssertEqual(appState.composerRestoreRequests.map(\.draft.text), [pending.draftText])
        XCTAssertEqual(store.loadPendingSends(dashboardID: dashboard).map(\.id), [pending.id])
    }

    func testFailedPendingSubmissionDoesNotRestoreWordsTwice() throws {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        appState.isConnecting = true
        appState.sendWhenConnected("Only once", replyReference: nil)
        let pending = try XCTUnwrap(appState.pendingComposerSend)
        let key = appState.composerDraftKeyOnScreen
        appState.pendingComposerSend = nil
        appState.shownChat.deliveringPendingComposerSendIDs.insert(pending.id)

        // A switch back to the dashboard while the send is out leaves it be.
        appState.restorePendingSendsLeftBehind(dashboardID: dashboard)
        XCTAssertTrue(appState.composerRestoreRequests.isEmpty)

        appState.shownChat.deliveringPendingComposerSendIDs.remove(pending.id)
        appState.restoreFailedPendingComposerSend(pending, submittedDraftKey: key)
        appState.restorePendingSendsLeftBehind(dashboardID: dashboard)
        appState.restoreFailedPendingComposerSend(pending, submittedDraftKey: key)

        XCTAssertEqual(appState.composerRestoreRequests.map(\.draft.text), [pending.draftText])
    }

    /// A waiting message whose chat Hermes no longer has, failed or handed
    /// back while another combined dashboard's chat is open in place: its
    /// words go to their own dashboard's New Chat draft, not the far chat's,
    /// also when rebuilt from their file after the dashboard was left, and
    /// the far chat's composer doesn't say they're in it. Back on their own
    /// dashboard with another of its chats open, that chat's composer takes
    /// them and says why.
    func testAGoneChatsWaitingWordsSkipAFarChatOnScreen() throws {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        appState.isConnecting = true
        appState.sendWhenConnected("Words for a gone chat", replyReference: nil)
        let pending = try XCTUnwrap(appState.pendingComposerSend)
        let key = appState.composerDraftKeyOnScreen
        appState.pendingComposerSend = nil // Delivery has taken ownership.

        // Another dashboard's chat opens in place, and Hermes says the
        // waiting message's chat is gone.
        let far = UUID()
        appState.offlineChatPresentation = nil
        appState.activeSessionId = "far-chat"
        appState.farChat = FarChatOwner(dashboardID: far, profile: "default")
        XCTAssertEqual(appState.composerDraftKeyOnScreen.dashboard, far)
        appState.deadResumeRowIDs["\(dashboard.uuidString)|default"] = [pending.draftSessionID]
        let ownNewChat = ComposerDraftKey(dashboard: dashboard, profile: "default",
                                          sessionID: ComposerDraftKey.newConversationSessionID)

        appState.restoreFailedPendingComposerSend(pending, submittedDraftKey: key)
        XCTAssertEqual(appState.composerRestoreRequests.map(\.key), [ownNewChat])
        XCTAssertNil(appState.composerNotice)

        appState.composerRestoreRequests.removeAll()
        appState.returnPendingComposerSendToDraft(pending)
        XCTAssertEqual(appState.composerRestoreRequests.map(\.key), [ownNewChat])
        XCTAssertNil(appState.composerNotice)

        // Left and visited again: the request rebuilt from its file goes
        // the same way, not to the gone chat's own draft.
        appState.leaveComposerSends(dashboardID: dashboard, keepingWordsOnTheirWay: true)
        XCTAssertTrue(appState.composerRestoreRequests.isEmpty)
        appState.restorePendingSendsLeftBehind(dashboardID: dashboard)
        XCTAssertEqual(appState.composerRestoreRequests.map(\.key), [ownNewChat])
        XCTAssertNil(appState.composerNotice)

        // Back on its own dashboard with another of its chats open: that
        // chat's composer takes the words and says why.
        appState.leaveComposerSends(dashboardID: dashboard, keepingWordsOnTheirWay: true)
        appState.farChat = nil
        appState.activeSessionId = "stored-b"
        let screenKey = appState.durableComposerDraftKeyOnScreen
        XCTAssertEqual(screenKey, ComposerDraftKey(dashboard: dashboard, profile: "default", sessionID: "stored-b"))
        appState.restorePendingSendsLeftBehind(dashboardID: dashboard)
        XCTAssertEqual(appState.composerRestoreRequests.map(\.key), [screenKey])
        XCTAssertEqual(appState.composerNotice,
                       appState.pendingComposerSendNotice(for: pending, onScreen: false, chatIsGone: true))
    }

    /// A message that waits in another combined dashboard's chat, open in
    /// place, is that dashboard's: filed under it and its profile, sent only
    /// once its own connection is up, and, when the chat is left, back as a
    /// draft the next time that dashboard's chat opens in place.
    func testAFarChatsWaitingMessageIsItsOwnDashboards() throws {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        appState.isConnecting = true
        let far = FarChatOwner(dashboardID: UUID(), profile: "work")
        appState.farChat = far

        XCTAssertTrue(appState.sendWhenConnected("For the far chat", replyReference: nil))
        let pending = try XCTUnwrap(appState.pendingComposerSend)
        XCTAssertEqual(pending.dashboardID, far.dashboardID)
        XCTAssertEqual(pending.profile, "work")
        XCTAssertEqual(store.loadPendingSends(dashboardID: far.dashboardID).map(\.id), [pending.id])
        XCTAssertTrue(store.loadPendingSends(dashboardID: dashboard).isEmpty)
        XCTAssertTrue(appState.isOnScreen(pending))
        XCTAssertFalse(appState.chatIsConnected, "Its dashboard's connection isn't up here")

        // Left: it leaves memory, its file stays.
        appState.farChat = nil
        appState.settlePendingComposerSend()
        XCTAssertNil(appState.pendingComposerSend)
        XCTAssertTrue(appState.composerRestoreRequests.isEmpty)
        XCTAssertEqual(store.loadPendingSends(dashboardID: far.dashboardID).map(\.id), [pending.id])

        // Its dashboard's chat opens in place again: back as a draft there.
        appState.farChat = far
        XCTAssertEqual(appState.composerRestoreRequests.map(\.pending?.id), [pending.id])
        XCTAssertEqual(appState.composerRestoreRequests.map(\.dashboardID), [far.dashboardID])
    }

    /// A far chat whose connection dropped stays open: its waiting
    /// message is matched by its own row as it opened, never by the
    /// dashboard on screen's rows that happen to share its open id.
    func testAnUnreachableFarChatIsToldByItsOwnRow() throws {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        appState.offlineChatPresentation = nil
        // The dashboard on screen lists a chat under the same open id.
        var screenRow = session("stored-b")
        screenRow.storedSessionId = "screen-durable"
        appState.sessions = [screenRow]
        appState.activeSessionId = "stored-b"
        let far = FarChatOwner(dashboardID: UUID(), profile: "work")
        appState.farChat = far
        appState.rowOfChatOnScreen = (row: session("far-durable", profile: "work"), openIDs: ["stored-b"],
                                      dashboardID: far.dashboardID, profile: "work")
        guard case .unreachable = appState.chatRuntimeRoute else { return XCTFail("Its runtime isn't kept here") }

        XCTAssertTrue(appState.liveChatOwnsComposerDraftSessionID("far-durable"))
        XCTAssertFalse(appState.liveChatOwnsComposerDraftSessionID("stored-a"))
        XCTAssertFalse(appState.liveChatOwnsComposerDraftSessionID("screen-durable"))

        // A message it keeps meanwhile records the same identity.
        appState.isConnected = true
        appState.turnState = .reconnecting
        XCTAssertTrue(appState.sendWhenConnected("While it's down", replyReference: nil))
        let pending = try XCTUnwrap(appState.pendingComposerSend)
        XCTAssertEqual(pending.draftSessionID, "far-durable")
        XCTAssertEqual(pending.chatSessionIDs, ["far-durable", "stored-b"])
        XCTAssertTrue(appState.isOnScreen(pending))
        // Its open id still names it while the row is recorded.
        XCTAssertTrue(appState.liveChatOwnsComposerDraftSessionID("stored-b"))

        // With no row of its own recorded, only its open id says.
        appState.pendingComposerSend = nil
        appState.rowOfChatOnScreen = nil
        XCTAssertTrue(appState.liveChatOwnsComposerDraftSessionID("stored-b"))
        XCTAssertFalse(appState.liveChatOwnsComposerDraftSessionID("far-durable"))
        XCTAssertFalse(appState.liveChatOwnsComposerDraftSessionID("screen-durable"))
        XCTAssertTrue(appState.sendWhenConnected("Again", replyReference: nil))
        let bare = try XCTUnwrap(appState.pendingComposerSend)
        XCTAssertEqual(bare.draftSessionID, "stored-b")
        XCTAssertEqual(bare.chatSessionIDs, ["stored-b"])
        // The row recorded after it, the message kept under the bare id
        // stays on screen.
        appState.rowOfChatOnScreen = (row: session("far-durable", profile: "work"), openIDs: ["stored-b"],
                                      dashboardID: far.dashboardID, profile: "work")
        XCTAssertTrue(appState.isOnScreen(bare))
    }

    func testDeletingSavedChatsKeepsWaitingFilesFromOtherDashboards() throws {
        let (appState, store, dashboard) = makeAppState()
        let otherDashboard = UUID()
        seedCopy(store, dashboard: otherDashboard)
        let leftBehind = PendingComposerSend(
            draftText: "Waiting on the other dashboard", replyReference: nil,
            dashboardID: otherDashboard, profile: "default", sessionIDs: ["stored-a"],
            draftSessionID: "stored-a", isNewChat: false, title: "A"
        )
        XCTAssertTrue(store.recordPendingSend(leftBehind))
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        appState.isConnecting = true
        XCTAssertTrue(appState.sendWhenConnected("Waiting here", replyReference: nil))
        let here = try XCTUnwrap(appState.pendingComposerSend)

        appState.deleteSavedChats()

        XCTAssertNil(store.load(dashboardID: otherDashboard, profile: "default"))
        XCTAssertNil(store.load(dashboardID: dashboard, profile: "default"))
        XCTAssertEqual(store.loadPendingSends(dashboardID: otherDashboard).map(\.id), [leftBehind.id])
        XCTAssertEqual(store.loadPendingSends(dashboardID: dashboard).map(\.id), [here.id])
    }

    func testFailedPersistenceDoesNotAcceptOrReplaceAWaitingSend() throws {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        appState.isConnecting = true
        let directory = store.pendingSendFileURL(dashboardID: dashboard, profile: "default").deletingLastPathComponent()
        try FileManager.default.removeItem(at: directory)
        try Data().write(to: directory) // A file cannot contain the cache's files.

        XCTAssertFalse(appState.sendWhenConnected("Keep in composer", replyReference: nil))
        XCTAssertNil(appState.pendingComposerSend)
        XCTAssertTrue(appState.composerRestoreRequests.isEmpty)

        try FileManager.default.removeItem(at: directory)
        XCTAssertTrue(appState.sendWhenConnected("Already waiting", replyReference: nil))
        let pending = try XCTUnwrap(appState.pendingComposerSend)
        try FileManager.default.removeItem(at: directory)
        try Data().write(to: directory)

        XCTAssertFalse(appState.sendWhenConnected("Keep this addition in composer", replyReference: nil))
        XCTAssertEqual(appState.pendingComposerSend, pending, "A failed append cannot change the accepted message")
    }

    func testStopRemainsAvailableWhileAMessageWaitsOnARunningLiveChat() throws {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        appState.isConnecting = true
        appState.sendWhenConnected("Waiting", replyReference: nil)
        appState.dismissOfflineChatPresentation()
        appState.sessions = [session("stored-a")]
        appState.activeSessionId = "stored-a"
        appState.isConnected = true
        appState.handleStreamEvent(.sessionBusy(sessionId: "stored-a", busy: true))

        XCTAssertEqual(appState.turnState, .running)
        XCTAssertNotNil(appState.pendingComposerSendOnScreen)
        XCTAssertEqual(appState.composerAction(hasText: false, hasAttachments: false), .stop)
        XCTAssertEqual(appState.composerAction(hasText: false, hasAttachments: true), .stop)
        XCTAssertEqual(appState.composerAction(hasText: true, hasAttachments: false), .send,
                       "Further text joins the waiting message in order")
        XCTAssertEqual(appState.composerAction(hasText: true, hasAttachments: true), .unavailable)
    }

    func testRestoringOneMessageDoesNotOverwriteAnotherWaitingMessage() throws {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        appState.isConnecting = true
        XCTAssertTrue(appState.sendWhenConnected("First", replyReference: nil))
        appState.editPendingComposerSend()
        let request = try XCTUnwrap(appState.composerRestoreRequests.first)

        XCTAssertTrue(appState.sendWhenConnected("Second", replyReference: nil))
        let waiting = try XCTUnwrap(appState.pendingComposerSend)
        XCTAssertEqual(Set(store.loadPendingSends(dashboardID: dashboard).map(\.id)),
                       [try XCTUnwrap(request.pending).id, waiting.id])

        appState.consumeComposerRestoreRequest(request.id)
        XCTAssertEqual(store.loadPendingSends(dashboardID: dashboard).map(\.id), [waiting.id])
    }

    func testRestoreNoticeUsesTheActiveProfileEvenWhenAnotherProfileIsNewer() throws {
        let (appState, store, dashboard) = makeAppState()
        for (offset, profile) in ["default", "work"].enumerated() {
            store.recordPendingSend(PendingComposerSend(
                draftText: profile, replyReference: nil, dashboardID: dashboard,
                profile: profile, sessionIDs: [profile], draftSessionID: profile,
                isNewChat: false, title: profile,
                queuedAt: Date(timeIntervalSince1970: Double(offset))
            ))
        }
        appState.restorePendingSendsLeftBehind(dashboardID: dashboard)
        XCTAssertEqual(appState.composerRestoreRequests.count, 2)
        let active = try XCTUnwrap(appState.composerRestoreRequests.first { $0.key.profile == "default" }?.pending)
        XCTAssertEqual(appState.composerNotice, appState.pendingComposerSendNotice(for: active, onScreen: false))
    }

    func testProfileSwitchClearsNoticeAndDoesNotReplaceItWithTheOutgoingProfilesNotice() throws {
        let (appState, store, dashboard) = makeAppState()
        seedCopy(store, dashboard: dashboard)
        appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
        appState.isConnecting = true
        appState.sendWhenConnected("Hello", replyReference: nil)
        let pending = try XCTUnwrap(appState.pendingComposerSend)
        appState.returnPendingComposerSendToDraft(pending)
        XCTAssertNotNil(appState.composerNotice)

        appState.setActiveProfileForTesting("work")
        XCTAssertNil(appState.composerNotice)
        appState.returnPendingComposerSendToDraft(pending)
        XCTAssertNil(appState.composerNotice)
    }

    // MARK: - A chat left mid-reply (all-live stage 2, BackgroundChat)

    /// Leaving a chat while its reply streams keeps its rows and the reply
    /// so far; the rest of the reply grows the copy, the finished one is
    /// saved without becoming the chat a cold launch shows, and opening
    /// the chat again shows the reply as far as it got.
    func testAChatLeftMidReplyFollowsTheRestOfItsReply() throws {
        let store = makeStore()
        let (state, _, dashboard) = makeAppState(store: store)
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Tell me a story", timestamp: "1")]
        state.turnState = .running
        state.handleStreamEvent(.messageDelta(sessionId: "a", text: "Once upon"))

        state.setActiveSessionState(id: "b")
        // As an open does: chat b starts empty and idle.
        state.messages = []
        state.clearStreamingText()
        state.turnState = .idle
        XCTAssertEqual(state.backgroundChats.count, 1)
        XCTAssertEqual(state.backgroundChats.first?.rows.last?.content, "Once upon")

        state.handleStreamEvent(.messageDelta(sessionId: "a", text: " a time"))
        XCTAssertEqual(state.backgroundChats.first?.rows.last?.content, "Once upon a time")
        XCTAssertTrue(state.messages.isEmpty, "The chat on screen never takes the left chat's words")

        state.handleStreamEvent(.messageComplete(sessionId: "a", messageId: "r1", content: "Once upon a time, the end.", reasoning: nil))
        let left = try XCTUnwrap(state.backgroundChats.first)
        XCTAssertFalse(left.isRunning)
        XCTAssertEqual(left.rows.map(\.content), ["Tell me a story", "Once upon a time, the end."])

        store.waitForPendingWrites()
        let saved = try XCTUnwrap(store.loadTranscript("a", dashboardID: dashboard, profile: state.activeProfile))
        XCTAssertEqual(saved.messages.last?.content, "Once upon a time, the end.")
        XCTAssertNotEqual(store.load(dashboardID: dashboard, profile: state.activeProfile)?.lastSessionID, "a",
                          "A copy saved in the background doesn't become the chat a cold launch opens")

        let followed = try XCTUnwrap(state.followedChat(answering: ["a"]))
        state.setActiveSessionState(id: "a")
        state.messages = []
        XCTAssertTrue(state.presentBackgroundChat(followed, openedAs: "a"))
        XCTAssertEqual(state.offlineChatPresentation?.displayedMessages.last?.content, "Once upon a time, the end.")
        XCTAssertEqual(state.backgroundChats.count, 1, "Followed until the open lands")
        // An open that lands after a switch to another dashboard releases
        // only that dashboard's chats.
        state.savedDashboardRegistry.activeDashboardID = UUID()
        state.releaseFollowedChat(answering: ["a"])
        XCTAssertEqual(state.backgroundChats.count, 1, "Another dashboard's open leaves this one's chat followed")
        state.savedDashboardRegistry.activeDashboardID = dashboard
        state.releaseFollowedChat(answering: ["a"])
        XCTAssertTrue(state.backgroundChats.isEmpty)
    }

    /// A followed chat Hermes deleted stops being followed, so its reply's
    /// end doesn't save the deleted chat's copy again.
    func testADeletedChatLeftMidReplyIsNotSavedAgain() {
        let store = makeStore()
        let (state, _, dashboard) = makeAppState(store: store)
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Tell me a story", timestamp: "1")]
        state.turnState = .running
        state.handleStreamEvent(.messageDelta(sessionId: "a", text: "Once upon"))
        state.setActiveSessionState(id: "b")
        state.messages = []
        state.clearStreamingText()
        state.turnState = .idle
        XCTAssertEqual(state.backgroundChats.count, 1)

        state.removeSavedCopies(ofDeleted: ["a"], dashboardID: dashboard, profile: state.activeProfile)
        XCTAssertTrue(state.backgroundChats.isEmpty)
        state.handleStreamEvent(.messageComplete(sessionId: "a", messageId: "r1", content: "Once upon a time.", reasoning: nil))
        store.waitForPendingWrites()
        XCTAssertNil(store.loadTranscript("a", dashboardID: dashboard, profile: state.activeProfile))
        XCTAssertTrue(state.messages.isEmpty)

        // Deleted while an open shows it: it's no longer followed either.
        state.turnState = .running
        state.messages = [ChatMessage(id: "u2", role: .user, content: "Hello", timestamp: "2")]
        state.setActiveSessionState(id: "a")
        XCTAssertNotNil(state.followedChat(answering: ["b"]))
        state.setActiveSessionState(id: "b")
        state.removeSavedCopies(ofDeleted: ["b"], dashboardID: dashboard, profile: state.activeProfile)
        XCTAssertNil(state.followedChat(answering: ["b"]))
    }

    /// Hermes saying a left chat's turn isn't running ends its turn as its
    /// own end does: the flag goes, the words so far stay buffered, and a
    /// completion after it with no words of its own settles them as its row.
    func testALeftChatsTurnSettledBySessionInfoKeepsItsWordsForTheCompletion() throws {
        let (state, _, _) = makeAppState()
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Tell me a story", timestamp: "1")]
        state.turnState = .running
        state.handleStreamEvent(.messageDelta(sessionId: "a", text: "Once upon"))
        state.setActiveSessionState(id: "b")
        state.messages = []
        state.clearStreamingText()
        state.turnState = .idle
        XCTAssertEqual(state.backgroundChats.first?.isRunning, true)

        state.handleStreamEvent(.sessionInfo(sessionId: "a", snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])))
        let settled = try XCTUnwrap(state.backgroundChats.first)
        XCTAssertFalse(settled.isRunning)
        XCTAssertEqual(settled.state.streamingBuffer, "Once upon", "The words so far stay the reply's")

        state.handleStreamEvent(.messageComplete(sessionId: "a", messageId: "r1", content: nil, reasoning: nil))
        let left = try XCTUnwrap(state.backgroundChats.first)
        XCTAssertEqual(left.rows.map(\.content), ["Tell me a story", "Once upon"])
        XCTAssertTrue(left.state.streamingBuffer.isEmpty)
        XCTAssertTrue(state.messages.isEmpty, "The chat on screen never takes the left chat's words")
    }

    /// The main window's phase at launch counts before any change was
    /// heard, without running a change's steps: a chat window that opened
    /// and closed after it never leaves the app's phase without it.
    func testTheMainWindowsLaunchPhaseCountsBeforeAnyChange() {
        let (state, _, _) = makeAppState()
        state.countScenePhaseBeforeAnyHeard(.active, scene: AppState.mainWindowScene)
        XCTAssertNil(state.mergedScenePhase, "Nothing handled yet: its first change runs the steps")
        state.noteScenePhase(.active, scene: "chat-window:launch")
        XCTAssertEqual(state.mergedScenePhase, .active)
        state.noteScenePhase(.background, scene: "chat-window:launch")
        state.noteScenePhase(nil, scene: "chat-window:launch")
        XCTAssertEqual(state.mergedScenePhase, .active, "The main window on screen keeps the app active")
    }

    /// Runs `body` with the kept chat windows list put back afterwards: the
    /// list lives in the standard defaults (SavedChatWindows).
    private func keepingSavedChatWindows(_ body: () async throws -> Void) async rethrows {
        let standard = UserDefaults.standard
        let list = standard.data(forKey: SavedChatWindows.listKey)
        let enabled = standard.object(forKey: SavedChatWindows.enabledKey)
        standard.removeObject(forKey: SavedChatWindows.enabledKey)
        defer {
            standard.set(list, forKey: SavedChatWindows.listKey)
            standard.set(enabled, forKey: SavedChatWindows.enabledKey)
        }
        try await body()
    }

    /// A window still waiting to reopen never counts in the merged phase,
    /// so its close reads its own phase (issue 3676): active, the user
    /// closed it and it's forgotten, even with the merged phase stale in the
    /// background (the main window gone); in the background, a quit, and
    /// it stays kept even with a stale active merged phase.
    func testAWaitingChatWindowsCloseReadsItsOwnPhase() async {
        await keepingSavedChatWindows {
            let (state, _, dashboard) = makeAppState()
            let saved = SavedChatWindow(
                key: "chat-window-a", dashboardID: dashboard, profile: "default",
                sessionIDs: ["a"], durableSessionID: "a", title: "Chat A"
            )
            state.noteScenePhase(.active, scene: AppState.mainWindowScene)
            state.noteScenePhase(.background, scene: AppState.mainWindowScene)
            XCTAssertEqual(state.mergedScenePhase, .background)
            SavedChatWindows.write([saved])
            state.reopeningChatWindowKeys.insert(saved.key)
            state.abandonChatWindowReopen(saved.key, windowPhase: .active)
            XCTAssertFalse(state.reopeningChatWindowKeys.contains(saved.key), "The reopen stops")
            XCTAssertEqual(SavedChatWindows.read(), [], "The user's close forgets it")

            state.noteScenePhase(.active, scene: AppState.mainWindowScene)
            XCTAssertEqual(state.mergedScenePhase, .active)
            SavedChatWindows.write([saved])
            state.reopeningChatWindowKeys.insert(saved.key)
            state.abandonChatWindowReopen(saved.key, windowPhase: .background)
            XCTAssertFalse(state.reopeningChatWindowKeys.contains(saved.key))
            XCTAssertEqual(SavedChatWindows.read(), [saved], "A quit's window stays kept")
        }
    }

    /// A waiting window closed while its chat resumes says nothing about
    /// the chat not reopening (issue 3676); the same failure with the
    /// window still there says so and keeps it for the next launch.
    func testAChatWindowClosedDuringItsResumeShowsNoNotice() async {
        await keepingSavedChatWindows {
            final class Hook { var duringResume: (() -> Void)? }
            let hook = Hook()
            let operations = ChatResumeLifecycleOperations(
                openSessionWithProfile: { _, _, _, _ in
                    hook.duringResume?()
                    throw HermesError.connectionClosed
                }
            )
            let (state, _, dashboard) = makeAppState(lifecycleOperations: operations)
            state.client = HermesClient(
                connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
                profile: "default"
            )
            state.isConnected = true
            let saved = SavedChatWindow(
                key: "chat-window-a", dashboardID: dashboard, profile: "default",
                sessionIDs: ["a"], durableSessionID: "a", title: "Chat A"
            )

            SavedChatWindows.write([saved])
            hook.duringResume = { state.abandonChatWindowReopen(saved.key, windowPhase: .active) }
            let closed = await state.reopenChatWindow(saved.key)
            XCTAssertFalse(closed)
            XCTAssertNil(state.pinSyncNotice, "A window the user closed meanwhile says nothing")
            XCTAssertEqual(SavedChatWindows.read(), [], "The user's close forgets it")

            SavedChatWindows.write([saved])
            hook.duringResume = nil
            let failed = await state.reopenChatWindow(saved.key)
            XCTAssertFalse(failed)
            XCTAssertNotNil(state.pinSyncNotice, "A window still there says its chat didn't reopen")
            XCTAssertEqual(SavedChatWindows.read(), [saved], "A dropped connection keeps it for the next launch")
        }
    }

    /// A window's chat that runs in another profile than the one it was
    /// opened on (a voice job's) reopens there.
    func testAChatWindowReopensInTheProfileItsChatRunsIn() async {
        await keepingSavedChatWindows {
            final class Asked { var profiles: [String?] = []; var answers = false }
            let asked = Asked()
            let operations = ChatResumeLifecycleOperations(
                openSessionWithProfile: { _, id, _, profile in
                    asked.profiles.append(profile)
                    guard asked.answers else { throw HermesError.connectionClosed }
                    return SessionResumeResult(
                        sessionId: id, storedSessionId: id, messages: [],
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                }
            )
            let (state, _, dashboard) = makeAppState(lifecycleOperations: operations)
            state.client = HermesClient(
                connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
                profile: "default"
            )
            state.isConnected = true
            for runsIn in ["atlas", nil] {
                SavedChatWindows.write([SavedChatWindow(
                    key: "chat-window-a", dashboardID: dashboard, profile: "default",
                    sessionIDs: ["a"], durableSessionID: "a", title: "Chat A", runsIn: runsIn
                )])
                _ = await state.reopenChatWindow("chat-window-a")
            }
            XCTAssertEqual(asked.profiles, ["atlas", nil])

            // On a bot's connection, the default profile has to be named.
            let onAtlas = HermesClient(
                connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
                profile: "atlas"
            )
            _ = try? await state.resumeFollowedChat("a", using: onAtlas, profile: "default")
            XCTAssertEqual(asked.profiles, ["atlas", nil, "default"])

            // Reopened, its chat keeps that profile, and so does the window
            // saved for the launch after.
            asked.answers = true
            SavedChatWindows.write([SavedChatWindow(
                key: "chat-window-b", dashboardID: dashboard, profile: "default",
                sessionIDs: ["b"], durableSessionID: "b", title: "Chat B", runsIn: "atlas"
            )])
            let reopened = await state.reopenChatWindow("chat-window-b")
            XCTAssertTrue(reopened)
            XCTAssertEqual(state.windowChat("chat-window-b").map { state.keptChatRunsIn($0) }, "atlas")
            state.shownChatWindowKeys = ["chat-window-b"]
            state.rememberChatWindows()
            XCTAssertEqual(SavedChatWindows.read().map(\.runsIn), ["atlas"])
        }
    }

    /// A left chat's tool result resolves only its own crash-recovery
    /// record: a same-named tool still running in the chat on screen keeps
    /// its record, so a relaunch restores it as running.
    func testALeftChatsToolResultLeavesTheChatOnScreensRunningToolRecorded() throws {
        let (state, _, _) = makeAppState()
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "List the files", timestamp: "1")]
        state.turnState = .running
        state.handleStreamEvent(.messageDelta(sessionId: "a", text: "Looking"))
        state.setActiveSessionState(id: "b")
        state.messages = [ChatMessage(id: "u2", role: .user, content: "Where am I", timestamp: "2")]
        state.clearStreamingText()
        state.turnState = .running
        XCTAssertEqual(state.backgroundChats.count, 1)

        state.handleStreamEvent(.toolStart(sessionId: "b", toolName: "terminal", toolInput: "pwd"))
        let profile = state.activeProfile
        func recordedOnScreen() -> [String] {
            state.sessionPresentationCache
                .merge([], profile: profile, sessionIDs: ["b"], includePendingTools: true)
                .filter { $0.role == .tool }
                .map { $0.tool?.input ?? "" }
        }
        XCTAssertEqual(recordedOnScreen(), ["pwd"])

        // The left chat's result for a call whose start never reached it.
        state.handleStreamEvent(.toolComplete(sessionId: "a", toolName: "terminal", toolOutput: "a.txt"))
        XCTAssertEqual(state.backgroundChats.first?.state.messages.last?.tool?.status, .complete)
        XCTAssertEqual(recordedOnScreen(), ["pwd"], "The chat on screen's running tool stays recorded")
        XCTAssertEqual(state.messages.last?.tool?.status, .running)
    }

    /// A profile switch leaves the chat on screen mid-reply: it's followed
    /// under its own profile, and only opened again there. The same chat
    /// under a new runtime id (a voice thread's rebind) isn't left at all.
    func testAChatLeftByAProfileSwitchFollowsItsReplyUnderItsProfile() {
        let (state, _, _) = makeAppState()
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Tell me a story", timestamp: "1")]
        // Running, with no reply words yet (just sent, or a tool step).
        state.turnState = .running
        let home = state.activeProfile

        // The switch sets the turn to synchronizing before it follows.
        state.turnState = .synchronizing
        state.followChatBeingLeft(turnWasRunning: true)
        // As the switch does: the target profile's chat is adopted as is.
        state.activeProfile = "work"
        state.activeSessionId = "b"
        state.messages = []
        state.clearStreamingText()
        state.turnState = .idle
        XCTAssertEqual(state.backgroundChats.first?.profile, home)
        state.handleStreamEvent(.messageDelta(sessionId: "a", text: "Once upon a time"))
        XCTAssertEqual(state.backgroundChats.first?.rows.last?.content, "Once upon a time")
        XCTAssertNil(state.followedChat(answering: ["a"]), "Another profile doesn't open it")

        state.activeProfile = home
        state.activeSessionId = "a"
        state.messages = []
        XCTAssertTrue(state.presentFollowedChatAfterProfileChange("a"), "Switching back shows it")
        XCTAssertEqual(state.offlineChatPresentation?.displayedMessages.last?.content, "Once upon a time")
        XCTAssertEqual(state.backgroundChats.count, 1, "Followed until the switch lands")
        // The switch's resume can move the chat to a runtime id the
        // followed copy never knew; it's released all the same.
        state.activeSessionId = "rt-a"
        state.releaseFollowedChatOnScreen()
        XCTAssertTrue(state.backgroundChats.isEmpty, "It's the chat on screen again")
        state.dismissOfflineChatPresentation()
        state.activeSessionId = nil

        state.conversationIdentityIndex.recordAuthoritative(runtimeID: "rt-old", durableID: "st", profile: home, source: .resume)
        state.conversationIdentityIndex.recordAuthoritative(runtimeID: "rt-new", durableID: "st", profile: home, source: .resume)
        state.setActiveSessionState(id: "rt-old")
        state.messages = [ChatMessage(id: "u2", role: .user, content: "Hello", timestamp: "2")]
        state.turnState = .running
        state.setActiveSessionState(id: "rt-new")
        XCTAssertTrue(state.backgroundChats.isEmpty, "A rebind keeps the chat on screen")
    }

    /// The open chat's Usage card asks for the id Hermes stores the chat
    /// under, as Usage Details does for its row, and an id two rows carry
    /// isn't asked about (issue 2739). Usage Details goes down when another
    /// chat takes the screen (issue 2740).
    func testTheOpenChatsUsageAsksForItsStoredID() {
        let (state, _, _) = makeAppState()
        var listed = session("rt-a")
        listed.storedSessionId = "st-a"
        var shared = session("b")
        shared.alternateIds = ["alias"]
        var sharedToo = session("c")
        sharedToo.alternateIds = ["alias"]
        var borrowed = session("d")
        borrowed.storedSessionId = "st-d"
        borrowed.alternateIds = ["rt-d"]
        state.sessions = [listed, shared, sharedToo, borrowed]

        state.activeSessionId = "rt-a"
        XCTAssertEqual(state.openChatUsageSessionID(), "st-a", "its row's stored id, not the runtime id")
        state.activeSessionId = "rt-d"
        XCTAssertEqual(state.openChatUsageSessionID(), "st-d", "the one row carrying it")
        state.activeSessionId = "alias"
        XCTAssertNil(state.openChatUsageSessionID(), "two rows carry it: neither's")
        state.conversationIdentityIndex.recordAuthoritative(runtimeID: "alias", durableID: "st-c", profile: state.activeProfile, source: .resume)
        XCTAssertEqual(state.openChatUsageSessionID(), "st-c", "the binding the open confirmed wins")
        state.activeSessionId = "new"
        XCTAssertEqual(state.openChatUsageSessionID(), "new", "a chat not listed yet is asked as it is")

        state.activeSessionId = "rt-a"
        state.sessionUsageTarget = borrowed
        state.activeSessionId = "b"
        XCTAssertNil(state.sessionUsageTarget, "another chat on screen takes Usage Details down")
        state.sessionUsageTarget = borrowed
        state.revealChatForWidgetLaunch()
        XCTAssertNil(state.sessionUsageTarget, "so does a widget launch")
    }

    /// A chat left while nothing runs isn't followed, and a followed chat
    /// on screen again without an open stays followed (an open lets go of
    /// it as it lands) while its events still reach the screen.
    func testOnlyAChatLeftWhileItRepliesIsFollowed() {
        let (state, _, _) = makeAppState()
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        state.turnState = .idle
        state.setActiveSessionState(id: "b")
        XCTAssertTrue(state.backgroundChats.isEmpty)

        state.messages = [ChatMessage(id: "u2", role: .user, content: "Hello", timestamp: "2")]
        state.turnState = .running
        state.setActiveSessionState(id: "a")
        XCTAssertEqual(state.backgroundChats.first?.sessionIDs, ["b"])
        state.turnState = .idle
        state.setActiveSessionState(id: "b")
        XCTAssertEqual(state.backgroundChats.count, 1, "Followed until an open lands")
        XCTAssertFalse(state.applyBackgroundChatEvent(.messageDelta(sessionId: "b", text: "Hi there")),
                       "The chat on screen takes its own events")
        XCTAssertEqual(state.backgroundChats.first?.rows.last?.content, "Hi there",
                       "and its followed copy keeps up")
    }

    // MARK: - A chat kept beside the one on screen (all-live stage 2, slice 3)

    /// #2645's review (issue 2655): Open Beside keeps the chat on screen
    /// under its own row's ids, never an alias another listed chat owns,
    /// and not the id it's open under once Hermes made that another chat's.
    func testTheChatKeptBesideTakesOnlyItsOwnRowsIDs() throws {
        let (state, _, _) = makeAppState()
        var a = session("a")
        a.alternateIds = ["rt-a", "c"]
        state.sessions = [a, session("b"), session("c")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [
            ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1"),
            ChatMessage(id: "r1", role: .assistant, content: "Hello", timestamp: "2"),
        ]
        state.turnState = .idle
        XCTAssertTrue(state.keepChatOnScreenBeside())
        XCTAssertEqual(state.besideChatIDs, ["a", "rt-a"], "not chat c's id, which its row carries")
        XCTAssertEqual(state.besideChat?.sessionIDs, ["a", "rt-a"])

        // Open under a runtime id Hermes has since made another chat's own.
        let (handed, _, _) = makeAppState()
        var own = session("a")
        own.alternateIds = ["rt-a"]
        handed.sessions = [own, session("b")]
        handed.isConnected = true
        handed.setActiveSessionState(id: "rt-a")
        handed.messages = state.messages
        handed.turnState = .idle
        own.alternateIds = []
        handed.sessions = [own, session("rt-a"), session("b")]
        XCTAssertTrue(handed.keepChatOnScreenBeside())
        XCTAssertEqual(handed.besideChatIDs, ["a"])
        XCTAssertEqual(handed.besideChat?.durableSessionID, "a")
    }

    /// The chat picked to stay beside the next one is followed from the
    /// moment it's left, with no reply running in it; a reply that starts
    /// there later reaches it and tells the pane; and its pane closes once
    /// the chat is opened in the chat's own column again.
    func testAChatKeptBesideIsFollowedWithNoReplyRunning() throws {
        let (state, _, _) = makeAppState()
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [
            ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1"),
            ChatMessage(id: "r1", role: .assistant, content: "Hello", timestamp: "2"),
            ChatMessage(id: "c1", role: .approval, content: "Run it?", timestamp: "3")
        ]
        state.turnState = .idle
        XCTAssertTrue(state.canKeepChatOnScreenBeside)
        XCTAssertTrue(state.canOpenBeside(session("b")))
        XCTAssertFalse(state.canOpenBeside(session("a")), "The open chat isn't beside itself")

        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "b")
        state.messages = []
        let beside = try XCTUnwrap(state.besideChat)
        XCTAssertFalse(beside.isRunning)
        XCTAssertEqual(beside.newestSettledRows(10).map(\.id), ["u1", "r1"], "A card that waits for an answer isn't drawn where nothing acts")
        XCTAssertEqual(beside.newestSettledRows(1).map(\.id), ["r1"])

        let notice = state.besideChatLive.notice(for: beside)
        let before = notice.revision
        XCTAssertTrue(state.applyBackgroundChatEvent(.messageStart(sessionId: "a")))
        XCTAssertTrue(state.applyBackgroundChatEvent(.messageDelta(sessionId: "a", text: "More")))
        XCTAssertTrue(beside.isRunning)
        XCTAssertEqual(beside.state.streamingBuffer, "More")
        XCTAssertGreaterThan(notice.revision, before)
        XCTAssertTrue(state.messages.isEmpty)

        // Each kept chat has its own notice: one chat's reply redraws that
        // chat only; a close or a pane opening redraws every kept chat and
        // drops the notices of chats no longer kept (issue 2625).
        let live = BesideChatLive()
        let other = BackgroundChat(sessionIDs: ["w"], durableSessionID: nil, title: "", dashboardID: beside.dashboardID,
                                   profile: beside.profile, isBotChat: false, rows: [], streamingText: "")
        let besideNotice = live.notice(for: beside)
        let otherNotice = live.notice(for: other)
        XCTAssertTrue(live.notice(for: beside) === besideNotice, "one notice per chat")
        live.moved(beside)
        XCTAssertEqual(besideNotice.revision, 1)
        XCTAssertEqual(otherNotice.revision, 0, "another window's chat isn't redrawn")
        live.moved(keeping: [beside, other])
        XCTAssertEqual(besideNotice.revision, 2)
        XCTAssertEqual(otherNotice.revision, 1)
        live.moved(keeping: [beside])
        XCTAssertFalse(live.notice(for: other) === otherNotice, "a chat no longer kept loses its notice")
        // A chat no longer followed drops its notice at once, without the
        // others redrawing (issue 2655).
        let quiet = live.notice(for: beside)
        let quietRevision = quiet.revision
        _ = live.notice(for: other)
        live.forget(keeping: [beside])
        XCTAssertEqual(live.noticeCount, 1)
        XCTAssertEqual(quiet.revision, quietRevision)
        XCTAssertTrue(live.notice(for: beside) === quiet)
        let unfollowed = BackgroundChat(sessionIDs: ["z"], durableSessionID: nil, title: "", dashboardID: beside.dashboardID,
                                        profile: beside.profile, isBotChat: false, rows: [], streamingText: "")
        _ = state.besideChatLive.notice(for: unfollowed)
        let withUnfollowed = state.besideChatLive.noticeCount
        // Assigning the list again runs its didSet, which prunes notices.
        let followed = state.backgroundChats
        state.backgroundChats = followed
        XCTAssertEqual(state.besideChatLive.noticeCount, withUnfollowed - 1, "a chat not followed has no notice kept")
        XCTAssertTrue(state.besideChatLive.notice(for: beside) === notice, "a followed chat keeps its notice")

        // A message another device sends to it shows in the pane once.
        state.handleStreamEvent(.userMessage(sessionId: "a", rowId: 7, text: "From my Mac", origin: nil))
        state.handleStreamEvent(.userMessage(sessionId: "a", rowId: 7, text: "From my Mac", origin: nil))
        XCTAssertEqual(beside.state.messages.filter { $0.rowId == 7 }.map(\.content), ["From my Mac"])
        XCTAssertTrue(state.messages.isEmpty)

        // Chats left after it never push it out, finished or not, and it
        // takes none of their places.
        var list = state.backgroundChats
        for index in 0..<BackgroundChat.limit {
            list = BackgroundChat.adding(
                BackgroundChat(sessionIDs: ["x\(index)"], durableSessionID: nil, title: "", dashboardID: beside.dashboardID,
                               profile: beside.profile, isBotChat: false, rows: [], streamingText: "…"),
                to: list, keeping: state.besideChatIDs
            )
        }
        XCTAssertEqual(list.count, BackgroundChat.limit + 1)
        XCTAssertTrue(list.contains { $0.answers(to: "a") })

        // Opened in the chat's own column, it's beside no longer.
        state.releaseFollowedChat(answering: ["a"])
        XCTAssertNil(state.besideChatIDs)
        XCTAssertNil(state.besideChat)
    }

    /// The pane's chat moves to a window of its own and is followed there
    /// with no reply running, its events telling the window; closing the
    /// window lets go of it; and the window closes once its chat opens in
    /// the main window, or on a profile or dashboard switch.
    func testAChatMovesFromThePaneToAWindowOfItsOwn() async throws {
        let (state, _, _) = makeAppState()
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        func keepABesideB() {
            state.setActiveSessionState(id: "a")
            state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
            state.turnState = .idle
            state.besideChatIDs = ["a"]
            state.setActiveSessionState(id: "b")
            state.messages = [ChatMessage(id: "u2", role: .user, content: "Hello", timestamp: "2")]
        }
        keepABesideB()
        XCTAssertTrue(state.canMoveBesideChatToWindow)
        let key = try XCTUnwrap(state.moveBesideChatToWindow())
        XCTAssertNil(state.besideChatIDs, "The pane closes")
        XCTAssertNil(state.besideChat)
        XCTAssertFalse(state.canMoveBesideChatToWindow)
        XCTAssertEqual(state.windowChat(key)?.answers(to: "a"), true)
        XCTAssertEqual(state.windowChat(key)?.isRunning, false)
        XCTAssertNil(state.windowChat("b"))

        // A message another device sends to it shows in the window.
        let notice = state.besideChatLive.notice(for: try XCTUnwrap(state.windowChat(key)))
        let before = notice.revision
        state.handleStreamEvent(.userMessage(sessionId: "a", rowId: 9, text: "From my Mac", origin: nil))
        XCTAssertEqual(state.windowChat(key)?.state.messages.last?.content, "From my Mac")
        XCTAssertGreaterThan(notice.revision, before)
        // Hermes' word of a message whose row is here already adds none;
        // the same words again after a reply are a new message.
        state.handleStreamEvent(.userMessage(sessionId: "a", rowId: nil, text: "From my Mac", origin: nil))
        XCTAssertEqual(state.windowChat(key)?.state.messages.count, 2)
        state.windowChat(key)?.state.messages.append(ChatMessage(id: "r9", role: .assistant, content: "Done", timestamp: "3"))
        state.handleStreamEvent(.userMessage(sessionId: "a", rowId: nil, text: "From my Mac", origin: nil))
        state.handleStreamEvent(.userMessage(sessionId: "a", rowId: nil, text: "From my Mac", origin: nil))
        XCTAssertEqual(state.windowChat(key)?.state.messages.map(\.role), [.user, .user, .assistant, .user])
        // One that only starts with the same words is another message.
        let long = String(repeating: "Same opening words. ", count: 12)
        state.windowChat(key)?.state.messages[3].content = long + "Then one thing."
        state.handleStreamEvent(.userMessage(sessionId: "a", rowId: 12, text: long + "Then another.", origin: nil))
        XCTAssertEqual(state.windowChat(key)?.state.messages.last?.rowId, 12)
        XCTAssertEqual(state.windowChat(key)?.state.messages.count, 5)
        state.windowChat(key)?.state.messages.removeLast(3)

        // It takes a message by its own id, only between turns and
        // connected (with a client to send through), and never by an id
        // Hermes has since bound to another chat.
        let windowed = try XCTUnwrap(state.windowChat(key))
        XCTAssertEqual(state.keptChatSendTarget(windowed), "a")
        XCTAssertTrue(state.keptChatCardSessions(windowed).contains("a"))
        state.conversationIdentityIndex.recordAuthoritative(runtimeID: "a", durableID: "other", profile: state.activeProfile, source: .resume)
        XCTAssertNil(state.keptChatSendTarget(windowed), "Its id now goes to another chat")
        XCTAssertFalse(state.keptChatCardSessions(windowed).contains("a"), "Nor do its cards name it (#5265)")
        state.conversationIdentityIndex.removeSessionIDs(["other"], profile: state.activeProfile)
        XCTAssertFalse(state.canSendInKeptChat(windowed), "No client to send through here")
        let sent = await state.sendInKeptChat(windowed, text: "Hello there")
        XCTAssertFalse(sent)
        XCTAssertFalse(windowed.state.messages.contains { $0.content == "Hello there" }, "Nothing shows that didn't go")
        XCTAssertFalse(windowed.isRunning)

        // The app is in the background only once every window is.
        XCTAssertEqual(AppState.mergedScenePhase([.background, .active]), .active)
        XCTAssertEqual(AppState.mergedScenePhase([.background, .inactive]), .inactive)
        XCTAssertEqual(AppState.mergedScenePhase([.background]), .background)
        XCTAssertNil(AppState.mergedScenePhase([]))
        state.noteScenePhase(.active, scene: AppState.mainWindowScene)
        state.noteScenePhase(.active, scene: "chat-window:\(key)")
        state.noteScenePhase(.background, scene: AppState.mainWindowScene)
        XCTAssertTrue(state.isSceneActive, "A chat window on screen keeps the app active")
        state.noteScenePhase(nil, scene: "chat-window:\(key)")
        XCTAssertFalse(state.isSceneActive)
        state.noteScenePhase(.active, scene: AppState.mainWindowScene)

        // Closing the window lets go of a chat with no reply running.
        state.closeChatWindow(key)
        XCTAssertTrue(state.windowChatIDs.isEmpty)
        XCTAssertTrue(state.backgroundChats.isEmpty)

        // A message under a runtime id Hermes bound to it since (another
        // device resumed it) reaches it too.
        keepABesideB()
        let second = try XCTUnwrap(state.moveBesideChatToWindow())
        state.conversationIdentityIndex.recordAuthoritative(runtimeID: "rt-a", durableID: "a", profile: state.activeProfile, source: .resume)
        state.handleStreamEvent(.userMessage(sessionId: "rt-a", rowId: 21, text: "Resumed elsewhere", origin: nil))
        XCTAssertEqual(state.windowChat(second)?.state.messages.last?.rowId, 21)
        XCTAssertEqual(state.windowChat(second).flatMap(state.keptChatSendTarget), "rt-a", "Its next message goes where its turns now run")

        // Open in Main Window shows the chat whatever the main window
        // showed; its window closes once the open lands.
        state.showSidebar = true
        state.windowScenePhases[AppState.mainWindowScene] = .background
        XCTAssertFalse(state.openWindowChatInMainWindow(second), "a main window is open, behind or not")
        XCTAssertFalse(state.showSidebar)
        XCTAssertFalse(state.mainWindowOpensChat)
        state.windowScenePhases.removeValue(forKey: AppState.mainWindowScene)
        XCTAssertTrue(state.openWindowChatInMainWindow(second), "with the main window closed, one opens to show the chat")
        XCTAssertTrue(state.mainWindowOpensChat, "and it opens on the chat, not the list")
        state.mainWindowOpensChat = false
        XCTAssertNotNil(state.windowChat(second), "Shown until the open lands")
        // Meanwhile its events are the screen's, and the window's box still
        // hears its turn end, from the notice (#3180's review).
        let opening = try XCTUnwrap(state.windowChat(second))
        let openingNotice = state.besideChatLive.notice(for: opening)
        state.act(on: opening) { state.setRunning(true) }
        let shownBefore = state.activeSessionId
        state.activeSessionId = "a"
        let beforeEnd = openingNotice.revision
        state.handleStreamEvent(.sessionBusy(sessionId: "a", busy: false))
        XCTAssertFalse(opening.isRunning)
        XCTAssertGreaterThan(openingNotice.revision, beforeEnd, "the window's box reads the turn's end")
        state.activeSessionId = shownBefore
        state.releaseFollowedChat(answering: ["a"])
        XCTAssertTrue(state.windowChatIDs.isEmpty)

        // A profile change of any kind closes every window.
        keepABesideB()
        XCTAssertNotNil(state.moveBesideChatToWindow())
        let home = state.activeProfile
        state.setActiveProfileForTesting(home + "-other")
        XCTAssertTrue(state.windowChatIDs.isEmpty)
        state.setActiveProfileForTesting(home)
        state.stopFollowingChats(dashboardID: nil)

        // A profile or dashboard switch closes the pane and every window.
        keepABesideB()
        XCTAssertNotNil(state.moveBesideChatToWindow())
        state.closeKeptChats()
        XCTAssertTrue(state.windowChatIDs.isEmpty)
        XCTAssertTrue(state.backgroundChats.isEmpty)
    }

    /// A message from the pane's box shows at once, runs a turn, and goes
    /// to the chat's own session; one that fails comes off again, unless
    /// Hermes' word of it came first.
    /// A switch to another profile landing while a kept chat's message
    /// reports its surface sends nothing: the row comes off, the turn
    /// isn't running, and the box keeps the words.
    func testAKeptChatsMessageSendsNothingWhenASwitchLandsDuringItsReport() async throws {
        let sent = SentPrompts()
        let (state, _, _) = makeAppState(
            lifecycleOperations: ChatResumeLifecycleOperations(sendPrompt: { _, sessionID, text in
                sent.prompts.append((sessionID, text))
                return .accepted
            })
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        state.connection = connection
        state.client = HermesClient(connection: connection, profile: "default")
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        state.turnState = .idle
        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "b")
        let kept = try XCTUnwrap(state.besideChat)
        XCTAssertTrue(state.canSendInKeptChat(kept))
        state.turnSurfaceSender = { [weak state] _ in
            await MainActor.run { state?.setActiveProfileForTesting("work") }
        }

        let went = await state.sendInKeptChat(kept, text: "Quick one")
        XCTAssertFalse(went, "the box keeps the words")
        XCTAssertTrue(sent.prompts.isEmpty, "nothing goes to the new workspace")
        XCTAssertFalse(kept.state.messages.contains { $0.content == "Quick one" })
        XCTAssertFalse(kept.isRunning)
        XCTAssertEqual(state.composerRestoreRequests.last?.draft.text, "Quick one", "kept in that chat's draft")
    }

    /// The pane closing, or its chat opening in the chat's own column,
    /// during the report: same dashboard and profile, but no pane to keep
    /// the words. Nothing goes, and the words go to the chat's draft.
    func testAKeptChatsWordsGoToItsDraftWhenItsPaneGoesDuringItsReport() async throws {
        let sent = SentPrompts()
        let (state, _, _) = makeAppState(
            lifecycleOperations: ChatResumeLifecycleOperations(sendPrompt: { _, sessionID, text in
                sent.prompts.append((sessionID, text))
                return .accepted
            })
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        state.connection = connection
        state.client = HermesClient(connection: connection, profile: "default")
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        state.turnState = .idle
        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "b")
        let kept = try XCTUnwrap(state.besideChat)
        let profile = state.activeProfile
        state.turnSurfaceSender = { [weak state] _ in
            await MainActor.run { state?.besideChatIDs = nil }
        }

        let went = await state.sendInKeptChat(kept, text: "Quick one")
        XCTAssertFalse(went)
        XCTAssertEqual(state.activeProfile, profile, "no switch: the keep alone ended")
        XCTAssertTrue(sent.prompts.isEmpty, "a closed pane sends nothing")
        XCTAssertFalse(kept.state.messages.contains { $0.content == "Quick one" })
        let request = try XCTUnwrap(state.composerRestoreRequests.last)
        XCTAssertEqual(request.draft.text, "Quick one", "the words aren't lost with the pane")
        XCTAssertEqual(request.key.sessionID, "a")
        XCTAssertNotNil(state.composerNotice, "a notice says where they went")
    }

    /// Signed out during the report: the words were the outgoing
    /// account's, and go with its drafts.
    func testAKeptChatsWordsDontComeBackAfterASignOutDuringItsReport() async throws {
        let sent = SentPrompts()
        let (state, _, _) = makeAppState(
            lifecycleOperations: ChatResumeLifecycleOperations(sendPrompt: { _, sessionID, text in
                sent.prompts.append((sessionID, text))
                return .accepted
            })
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        state.connection = connection
        state.client = HermesClient(connection: connection, profile: "default")
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        state.turnState = .idle
        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "b")
        let kept = try XCTUnwrap(state.besideChat)
        state.turnSurfaceSender = { [weak state] _ in
            await MainActor.run { state?.disconnect() }
        }

        let went = await state.sendInKeptChat(kept, text: "Account A's words")
        XCTAssertFalse(went)
        XCTAssertTrue(sent.prompts.isEmpty)
        XCTAssertTrue(state.composerRestoreRequests.isEmpty, "no draft of the next account gets them")
    }

    /// The pane going while the send is out, and the send then failing:
    /// the words go to the chat's draft too.
    func testAKeptChatsWordsGoToItsDraftWhenItsPaneGoesDuringAFailedSend() async throws {
        final class Box { weak var state: AppState? }
        let box = Box()
        let (state, _, _) = makeAppState(
            lifecycleOperations: ChatResumeLifecycleOperations(sendPrompt: { _, _, _ in
                await MainActor.run { box.state?.besideChatIDs = nil }
                throw HermesError.timeout("prompt.submit")
            })
        )
        box.state = state
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        state.connection = connection
        state.client = HermesClient(connection: connection, profile: "default")
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        state.turnState = .idle
        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "b")
        let kept = try XCTUnwrap(state.besideChat)

        let went = await state.sendInKeptChat(kept, text: "Quick one")
        XCTAssertFalse(went)
        XCTAssertFalse(kept.state.messages.contains { $0.content == "Quick one" })
        XCTAssertEqual(state.composerRestoreRequests.last?.draft.text, "Quick one", "the words aren't lost with the pane")
    }

    /// A kept chat's box sends into its running turn by the profile's busy
    /// mode, as the composer does, and its Stop interrupts the turn (Eric
    /// 2026-12-05: a workstream pane's message mid-turn never went).
    func testAKeptChatsBoxSendsIntoItsRunningTurnByTheBusyMode() async throws {
        let sent = SentPrompts()
        let queuedSends = SentPrompts()
        var steers: [(sessionID: String, text: String)] = []
        var redirects: [(sessionID: String, text: String)] = []
        var redirectOutcome = SessionRedirectOutcome.redirected
        var redirectError: Error?
        var steerError: Error?
        var interrupts: [String] = []
        var operations = ChatResumeLifecycleOperations(
            sendPrompt: { _, sessionID, text in
                sent.prompts.append((sessionID, text))
                return .queued
            },
            steer: { _, sessionID, text in
                if let steerError { throw steerError }
                steers.append((sessionID, text))
            },
            redirect: { _, sessionID, text in
                if let redirectError { throw redirectError }
                redirects.append((sessionID, text))
                return redirectOutcome
            },
            interrupt: { _, sessionID in interrupts.append(sessionID) }
        )
        var queuedWordFirst: (() -> Void)?
        var queuedError: Error?
        operations.sendQueuedPrompt = { _, sessionID, text in
            queuedSends.prompts.append((sessionID, text))
            queuedWordFirst?()
            if let queuedError { throw queuedError }
            return .queued
        }
        let (state, _, _) = makeAppState(lifecycleOperations: operations)
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        state.connection = connection
        state.client = HermesClient(connection: connection, profile: "default")
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        state.turnState = .idle
        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "b")
        let kept = try XCTUnwrap(state.besideChat)
        state.act(on: kept) { state.setRunning(true) }
        XCTAssertTrue(kept.isRunning)
        XCTAssertTrue(state.canSendInKeptChat(kept))

        // Steer joins the reply, shown as a steer row.
        state.busyInputMode = .steer
        let steered = await state.sendInKeptChat(kept, text: " Also check the tests ")
        XCTAssertTrue(steered)
        XCTAssertEqual(steers.map(\.sessionID), ["a"])
        XCTAssertEqual(steers.map(\.text), ["Also check the tests"])
        XCTAssertEqual(kept.state.messages.last?.content, "Also check the tests")
        XCTAssertTrue(kept.state.messages.last?.isSteer == true)
        XCTAssertTrue(sent.prompts.isEmpty, "a steer is no new prompt")

        // Interrupt turns the reply to it.
        state.busyInputMode = .interrupt
        let redirected = await state.sendInKeptChat(kept, text: "i want #1334 in this")
        XCTAssertTrue(redirected)
        XCTAssertEqual(redirects.map(\.text), ["i want #1334 in this"])
        XCTAssertEqual(kept.state.messages.last?.content, "i want #1334 in this")
        XCTAssertFalse(kept.state.messages.last?.isSteer == true)
        XCTAssertTrue(sent.prompts.isEmpty)

        // A redirect rejected while the turn is still running stops it first, then sends.
        redirectOutcome = .rejected
        let whileRunning = await state.sendInKeptChat(kept, text: "Then this")
        XCTAssertTrue(whileRunning)
        XCTAssertEqual(interrupts, ["a"])
        XCTAssertEqual(sent.prompts.map(\.text), ["Then this"])

        // A Hermes without redirect: the turn stops, then the words go.
        redirectError = RpcError(code: -32601, message: "unknown method: session.redirect")
        let legacy = await state.sendInKeptChat(kept, text: "Instead this")
        XCTAssertTrue(legacy)
        XCTAssertEqual(interrupts, ["a", "a"])
        XCTAssertEqual(sent.prompts.map(\.text), ["Then this", "Instead this"])
        redirectError = nil

        // Queue has Hermes keep it as the next turn.
        state.busyInputMode = .queue
        let queued = await state.sendInKeptChat(kept, text: "Later")
        XCTAssertTrue(queued)
        XCTAssertEqual(queuedSends.prompts.map(\.text), ["Later"])
        XCTAssertEqual(sent.prompts.map(\.text), ["Then this", "Instead this"], "a queued send is no plain prompt")
        XCTAssertEqual(kept.state.messages.last?.content, "Later")
        XCTAssertTrue(kept.isRunning, "its turn still runs")

        // A send that didn't go takes its row off again.
        state.busyInputMode = .steer
        steerError = HermesError.timeout("session.steer")
        let rowsBefore = kept.state.messages.count
        let failed = await state.sendInKeptChat(kept, text: "Lost")
        XCTAssertFalse(failed)
        XCTAssertEqual(kept.state.messages.count, rowsBefore)
        XCTAssertFalse(kept.state.messages.contains { $0.content == "Lost" })
        steerError = nil

        // One whose echo from Hermes came before the failure stays.
        state.busyInputMode = .queue
        queuedError = HermesError.timeout("prompt.submit")
        queuedWordFirst = {
            state.handleStreamEvent(.userMessage(sessionId: "a", rowId: 41, text: "Taken anyway", origin: nil))
        }
        let echoed = await state.sendInKeptChat(kept, text: "Taken anyway")
        XCTAssertTrue(echoed)
        XCTAssertEqual(kept.state.messages.last?.content, "Taken anyway")
        XCTAssertEqual(kept.state.messages.last?.rowId, 41)
        XCTAssertEqual(kept.state.messages.filter { $0.content == "Taken anyway" }.count, 1)
        // The seam's closure holds this one, which holds the state.
        queuedWordFirst = nil
        queuedError = nil

        // Stop interrupts the kept chat's own turn, not the chat on screen's.
        let stopped = await state.stopKeptChatTurn(kept)
        XCTAssertTrue(stopped)
        XCTAssertEqual(interrupts, ["a", "a", "a"])
        state.act(on: kept) { state.setRunning(false) }
        let idle = await state.stopKeptChatTurn(kept)
        XCTAssertFalse(idle, "nothing runs to stop")
        XCTAssertEqual(interrupts, ["a", "a", "a"])
    }

    func testAKeptChatsComposerWritesToThatChat() async throws {
        var steers: [(sessionID: String, text: String)] = []
        var interrupts: [String] = []
        var interruptFails = false
        var queuedPrompts: [(sessionID: String, text: String)] = []
        var operations = ChatResumeLifecycleOperations(
            sendPrompt: { _, _, _ in .accepted },
            steer: { _, sessionID, text in steers.append((sessionID, text)) },
            interrupt: { _, sessionID in
                if interruptFails { throw HermesError.timeout("session.interrupt") }
                interrupts.append(sessionID)
            }
        )
        var whileUploading: (() -> Void)?
        operations.uploadAttachment = { _, _, attachment in
            whileUploading?()
            return "@file:/uploads/\(attachment.name)"
        }
        operations.sendQueuedPrompt = { _, sessionID, text in
            queuedPrompts.append((sessionID, text))
            return .accepted
        }
        let (state, _, _) = makeAppState(lifecycleOperations: operations)
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        state.connection = connection
        state.client = HermesClient(connection: connection, profile: "default")
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        state.turnState = .idle
        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "b")
        let kept = try XCTUnwrap(state.besideChat)
        let composer = KeptComposerChat(kept, appState: state)

        // Its own chat's draft, profile and turn, not the chat on screen's.
        XCTAssertEqual(composer.activeProfile, kept.profile)
        XCTAssertEqual(composer.composerDraftKeyOnScreen.sessionID, ComposerBar.composerDraftKey(for: "a", profile: kept.profile, dashboard: kept.dashboardID).sessionID)
        XCTAssertNotEqual(composer.composerDraftKeyOnScreen, state.composerDraftKeyOnScreen)
        XCTAssertTrue(composer.composerIsEnabled)
        XCTAssertEqual(composer.slashCommands.map(\.name), state.slashCommands.map(\.name), "its dashboard's commands")
        // Files staged in the chat's own column: no Send that would refuse.
        XCTAssertEqual(composer.composerAction(hasText: true, hasAttachments: true), .send)
        XCTAssertEqual(composer.composerAction(hasText: true, hasAttachments: false), .send)

        // Mid-turn: the empty field's action stops that chat's turn.
        state.act(on: kept) { state.setRunning(true) }
        XCTAssertEqual(composer.composerAction(hasText: false, hasAttachments: false), .stop)
        // A stop that didn't go says so in the box; one that went says nothing.
        interruptFails = true
        let refused = await composer.cancelCurrent(stopsWorkstream: true)
        XCTAssertFalse(refused)
        XCTAssertEqual(composer.composerNotice, AppLocalization.string("Couldn't stop it. Try again.", table: .chat))
        interruptFails = false
        let stopped = await composer.cancelCurrent(stopsWorkstream: true)
        XCTAssertTrue(stopped)
        XCTAssertEqual(interrupts, ["a"])
        XCTAssertNil(composer.composerNotice, "a stop that went clears it")
        kept.state.composerNotice = "Earlier"

        // A send goes by the choice from Send's menu, into that chat.
        let sent = await composer.submitComposer(
            text: "Also this", attachments: [], context: composer.composerSubmissionContext(),
            onBusy: nil, busyMode: .steer, runsSlashCommands: true
        )
        XCTAssertTrue(sent)
        XCTAssertNil(composer.composerNotice, "a send that went clears the box's notice")
        XCTAssertEqual(steers.map(\.sessionID), ["a"])
        XCTAssertEqual(kept.state.messages.last?.content, "Also this")
        // Files go too: mid-turn as Queue whatever the busy mode, uploaded
        // to that chat, their references ahead of the words (stage 3b).
        XCTAssertEqual(composer.composerAction(hasText: true, hasAttachments: true), .queue)
        let file = Attachment(id: "f1", name: "screen.png", uri: "file:///tmp/screen.png", mimeType: "image/png", kind: .image)
        // While its files go up the box says it's sending and offers no
        // other send: Hermes hands staged images to the next message.
        var sendingWhileUploading = false
        var actionWhileUploading: ComposerAction?
        whileUploading = {
            sendingWhileUploading = composer.composerSendIsChecking
            actionWhileUploading = composer.composerAction(hasText: true, hasAttachments: false)
        }
        let withFile = await composer.submitComposer(
            text: "File", attachments: [file],
            context: nil, onBusy: nil, busyMode: .steer, runsSlashCommands: true
        )
        XCTAssertTrue(withFile)
        XCTAssertTrue(sendingWhileUploading)
        XCTAssertEqual(actionWhileUploading, .stop)
        XCTAssertFalse(composer.composerSendIsChecking)
        XCTAssertEqual(queuedPrompts.map(\.sessionID), ["a"])
        XCTAssertEqual(queuedPrompts.last?.text, AppState.promptText("File", fileReferences: ["@file:/uploads/screen.png"]))
        XCTAssertEqual(steers.count, 1, "files never go as a steer")
        XCTAssertEqual(kept.state.messages.last?.attachments?.map(\.id), ["f1"])
        XCTAssertEqual(kept.state.messages.last?.content, "File")
        // A Hermes that refuses Queue takes no files mid-turn: nothing goes
        // up, nothing is sent, and its box says why.
        state.client?.gatewayRefusesQueued = true
        var uploadedWhileRefused = false
        whileUploading = { uploadedWhileRefused = true }
        let filesRefused = await composer.submitComposer(
            text: "More", attachments: [file],
            context: nil, onBusy: nil, busyMode: nil, runsSlashCommands: true
        )
        XCTAssertFalse(filesRefused)
        XCTAssertFalse(uploadedWhileRefused)
        XCTAssertEqual(queuedPrompts.count, 1)
        XCTAssertFalse(composer.composerSendIsChecking)
        XCTAssertEqual(composer.composerNotice, HermesClient.QueueUnsupportedError.attachmentsMessage)
        XCTAssertFalse(kept.state.messages.contains { $0.content == "More" })
        state.client?.gatewayRefusesQueued = false
        composer.noteComposerUserEdit()

        // Requests for its composer are that chat's, each taken once.
        kept.state.composerFocusRequest = ComposerFocusRequest(sessionID: "a")
        let focus = try XCTUnwrap(composer.composerFocusRequest)
        composer.consumeComposerFocusRequest(focus.id)
        XCTAssertNil(kept.state.composerFocusRequest)

        // A failed send's words come back to its own field while it's kept.
        let key = composer.composerDraftKeyOnScreen
        composer.returnFailedComposerSubmission(
            ComposerDraft(text: "Back", attachments: []), key: key, dashboardID: kept.dashboardID,
            title: kept.title, stoppedQuietly: false
        )
        XCTAssertEqual(kept.state.composerRestoreRequests.last?.draft.text, "Back")
        XCTAssertFalse(state.composerRestoreRequests.contains { $0.draft.text == "Back" })
        // ... and its box says so.
        XCTAssertEqual(composer.composerNotice, AppLocalization.string(
            "Couldn't send here. Try again, or open the chat to send from there.", table: .chat
        ))
        // Until the next edit, as on screen.
        composer.noteComposerUserEdit()
        XCTAssertNil(composer.composerNotice)

        // The pane closing before its box took them back: they go to the
        // chat's draft by the composer on screen, not with the chat.
        state.act(on: kept) { state.setRunning(false) }
        // A stop whose turn already ended needed none: it says nothing.
        let idleStop = await composer.cancelCurrent(stopsWorkstream: true)
        XCTAssertTrue(idleStop)
        XCTAssertNil(composer.composerNotice)
        state.closeBesideChat()
        XCTAssertFalse(state.backgroundChats.contains { $0.sessionIDs.contains("a") })
        XCTAssertTrue(state.composerRestoreRequests.contains { $0.draft.text == "Back" && $0.key == key })
    }

    /// Issue 3991: a redirect the ended turn rejects goes as the next turn,
    /// which is accepted and runs from then.
    func testARejectedRedirectGoesAsAnAcceptedNewTurnThatRuns() async throws {
        var onRedirect: (() -> Void)?
        let operations = ChatResumeLifecycleOperations(
            sendPrompt: { _, _, _ in .accepted },
            redirect: { _, _, _ in
                onRedirect?()
                return .rejected
            }
        )
        let (state, _, _) = makeAppState(lifecycleOperations: operations)
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        state.connection = connection
        state.client = HermesClient(connection: connection, profile: "default")
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        state.turnState = .idle
        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "b")
        let kept = try XCTUnwrap(state.besideChat)

        state.act(on: kept) { state.setRunning(true) }
        // The turn wins the race to its end before the redirect lands.
        onRedirect = { state.act(on: kept) { state.setRunning(false) } }
        let sent = await state.sendInKeptChat(kept, text: "Redo", busyMode: .interrupt)
        XCTAssertTrue(sent)
        XCTAssertTrue(kept.isRunning, "the accepted new turn runs")
    }

    /// #4122 review: the ended turn's blank completion finalizes the reply a
    /// kept send settled into rows, rather than erasing it.
    func testABlankCompletionKeepsTheReplyAKeptSendSettled() async throws {
        var onRedirect: (() -> Void)?
        let operations = ChatResumeLifecycleOperations(
            sendPrompt: { _, _, _ in .accepted },
            redirect: { _, _, _ in
                onRedirect?()
                return .rejected
            }
        )
        let (state, _, _) = makeAppState(lifecycleOperations: operations)
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        state.connection = connection
        state.client = HermesClient(connection: connection, profile: "default")
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        state.turnState = .idle
        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "b")
        let kept = try XCTUnwrap(state.besideChat)

        state.act(on: kept) { state.setRunning(true) }
        state.handleStreamEvent(.messageDelta(sessionId: "a", text: "Half an answer."))
        onRedirect = { state.act(on: kept) { state.setRunning(false) } }
        let sent = await state.sendInKeptChat(kept, text: "Next", busyMode: .interrupt)
        XCTAssertTrue(sent)
        XCTAssertTrue(kept.state.messages.contains { $0.role == .partial }, "the ended reply is settled for its own completion")

        // The ended turn's own completion arrives late, with no words.
        state.handleStreamEvent(.messageComplete(sessionId: "a", messageId: nil, content: nil, reasoning: nil, alreadyShown: false))
        XCTAssertTrue(kept.state.messages.contains { $0.content == "Half an answer." && $0.role == .assistant },
                      "the settled reply stays as a finished row")
        XCTAssertFalse(kept.state.messages.contains { $0.role == .partial })

        // The new turn's own blank completion settles its words, not the old
        // reply again (GLM review).
        state.handleStreamEvent(.messageStart(sessionId: "a"))
        state.handleStreamEvent(.messageDelta(sessionId: "a", text: "The new answer."))
        state.handleStreamEvent(.messageComplete(sessionId: "a", messageId: nil, content: nil, reasoning: nil, alreadyShown: false))
        XCTAssertTrue(kept.state.messages.contains { $0.content == "The new answer." && $0.role == .assistant },
                      "the new turn's reply lands as its own row")
        XCTAssertEqual(kept.state.messages.filter { $0.content == "Half an answer." }.count, 1,
                       "the earlier reply isn't reused")
        XCTAssertFalse(kept.state.messages.contains { $0.role == .partial })
        XCTAssertFalse(kept.isRunning)
    }

    /// Issue 3991 + #4122 review: a failed send whose `messageStart` arrived
    /// during the await is a turn that started; the failure cleanup must not
    /// mark it idle.
    func testAFailedSendAfterANewerTurnStartedKeepsItRunning() async throws {
        var onSend: (() -> Void)?
        var onRedirect: (() -> Void)?
        let operations = ChatResumeLifecycleOperations(
            sendPrompt: { _, _, _ in
                onSend?()
                throw HermesError.timeout("prompt.submit")
            },
            redirect: { _, _, _ in
                onRedirect?()
                return .rejected
            }
        )
        let (state, _, _) = makeAppState(lifecycleOperations: operations)
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        state.connection = connection
        state.client = HermesClient(connection: connection, profile: "default")
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        state.turnState = .idle
        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "b")
        let kept = try XCTUnwrap(state.besideChat)

        state.act(on: kept) { state.setRunning(true) }
        onRedirect = { state.act(on: kept) { state.setRunning(false) } }
        onSend = { state.handleStreamEvent(.messageStart(sessionId: "a")) }
        let sent = await state.sendInKeptChat(kept, text: "Next", busyMode: .interrupt)
        XCTAssertFalse(sent)
        XCTAssertTrue(kept.isRunning, "the turn that started during the send still runs")
        XCTAssertFalse(kept.state.messages.contains { $0.content == "Next" }, "its row comes off")
    }

    /// Issue 3991: a stop that didn't go speaks for the turn it was asked to
    /// end, so that turn ending elsewhere clears the notice.
    func testAKeptChatsFailedStopNoticeGoesWhenItsTurnEndsElsewhere() async throws {
        let operations = ChatResumeLifecycleOperations(
            sendPrompt: { _, _, _ in .accepted },
            interrupt: { _, _ in throw HermesError.timeout("session.interrupt") }
        )
        let (state, _, _) = makeAppState(lifecycleOperations: operations)
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        state.connection = connection
        state.client = HermesClient(connection: connection, profile: "default")
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        state.turnState = .idle
        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "b")
        let kept = try XCTUnwrap(state.besideChat)
        let composer = KeptComposerChat(kept, appState: state)

        state.act(on: kept) { state.setRunning(true) }
        let refused = await composer.cancelCurrent(stopsWorkstream: true)
        XCTAssertFalse(refused)
        XCTAssertEqual(composer.composerNotice, AppLocalization.string("Couldn't stop it. Try again.", table: .chat))

        // The turn ends by itself: the stop it asked for is over, so the box
        // offers Stop again rather than the old failure.
        state.act(on: kept) { state.setRunning(false) }
        XCTAssertNil(composer.composerNotice)
    }

    /// A kept chat dictates on the profile it runs in, not the one that was
    /// in use as it was left (issue 5623).
    @MainActor
    func testAKeptChatDictatesOnTheProfileItRunsIn() throws {
        let (state, _, _) = makeAppState()
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        let client = HermesClient(connection: connection, profile: "default")
        client.noteSessionProfile("atlas", for: ["a"])
        state.connection = connection
        state.client = client
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.installVoiceCapabilityStateForTesting(
            bridge: DashboardTicketBridge(baseURL: "https://one.example"), snapshot: .unavailable, isVoiceEnabled: true
        )
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        state.turnState = .idle
        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "b")
        let kept = try XCTUnwrap(state.besideChat)
        XCTAssertEqual(kept.profile, "default")
        XCTAssertEqual(KeptComposerChat(kept, appState: state).makeDictationGateway()?.profile, "atlas")
    }

    /// A compaction before a reply shows in the pane whose chat waits on it,
    /// not in the chat on screen, and goes as the reply comes.
    @MainActor
    func testAKeptChatsComposerSaysItCompresses() throws {
        let (state, _, _) = makeAppState()
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        state.connection = connection
        state.client = HermesClient(connection: connection, profile: "default")
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        state.turnState = .idle
        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "b")
        let composer = KeptComposerChat(try XCTUnwrap(state.besideChat), appState: state)
        XCTAssertFalse(composer.isCompressingActiveSession)

        state.handleStreamEvent(.statusUpdate(sessionId: "a", kind: .compacting, text: nil))
        XCTAssertTrue(composer.isCompressingActiveSession)
        XCTAssertFalse(state.isCompressingActiveSession)

        state.handleStreamEvent(.messageDelta(sessionId: "a", text: "Hi"))
        XCTAssertFalse(composer.isCompressingActiveSession)
    }

    /// Issue 3991: a send whose answer was lost but whose row Hermes' echo
    /// kept, that went as a new turn after the running one ended, runs as an
    /// accepted one does.
    func testAFailedSendThatWentAsANewTurnMarksTheKeptChatRunning() async throws {
        var onSend: (() -> Void)?
        var onRedirect: (() -> Void)?
        let operations = ChatResumeLifecycleOperations(
            sendPrompt: { _, _, _ in
                onSend?()
                throw HermesError.timeout("prompt.submit")
            },
            redirect: { _, _, _ in
                onRedirect?()
                return .rejected
            }
        )
        let (state, _, _) = makeAppState(lifecycleOperations: operations)
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        state.connection = connection
        state.client = HermesClient(connection: connection, profile: "default")
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        state.turnState = .idle
        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "b")
        let kept = try XCTUnwrap(state.besideChat)

        state.act(on: kept) { state.setRunning(true) }
        // The running turn ends as the redirect lands, as a rejected one has.
        onRedirect = { state.act(on: kept) { state.setRunning(false) } }
        onSend = {
            state.handleStreamEvent(.userMessage(sessionId: "a", rowId: 7, text: "Instead this", origin: nil))
        }
        let sent = await state.sendInKeptChat(kept, text: "Instead this", busyMode: .interrupt)
        XCTAssertTrue(sent, "Hermes' echo kept the row")
        XCTAssertTrue(kept.isRunning, "the new turn it went as is marked running, as an accepted one is")
        XCTAssertEqual(kept.state.messages.filter { $0.content == "Instead this" }.count, 1)
    }

    /// Issue 3991: the same, with the evidence that it went a reply
    /// streaming after the ended turn was settled into its rows.
    func testAFailedNewTurnSendThatStreamsKeepsItsRow() async throws {
        var onSend: (() -> Void)?
        var onRedirect: (() -> Void)?
        let operations = ChatResumeLifecycleOperations(
            sendPrompt: { _, _, _ in
                onSend?()
                throw HermesError.timeout("prompt.submit")
            },
            redirect: { _, _, _ in
                onRedirect?()
                return .rejected
            }
        )
        let (state, _, _) = makeAppState(lifecycleOperations: operations)
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        state.connection = connection
        state.client = HermesClient(connection: connection, profile: "default")
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        state.turnState = .idle
        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "b")
        let kept = try XCTUnwrap(state.besideChat)

        state.act(on: kept) { state.setRunning(true) }
        onRedirect = { state.act(on: kept) { state.setRunning(false) } }
        onSend = {
            state.handleStreamEvent(.messageDelta(sessionId: "a", text: "On it."))
        }
        let sent = await state.sendInKeptChat(kept, text: "Instead this", busyMode: .interrupt)
        XCTAssertTrue(sent, "A reply streaming after the ended turn is this send's")
        XCTAssertTrue(kept.isRunning)
        XCTAssertEqual(kept.state.messages.filter { $0.content == "Instead this" }.count, 1)
        XCTAssertFalse(kept.state.streamingBuffer.isEmpty)
    }

    func testKeptChatInterruptFallsBackToInterruptOnRejectedAndAuthorityRefusalsWhileRunning() async throws {
        let sent = SentPrompts()
        var redirects: [String] = []
        var interrupts: [String] = []
        var redirectBehavior: @MainActor () throws -> SessionRedirectOutcome = { .rejected }
        var interruptError: Error?
        var steerError: Error?
        let operations = ChatResumeLifecycleOperations(
            sendPrompt: { _, sessionID, text in
                sent.prompts.append((sessionID, text))
                return .accepted
            },
            steer: { _, _, _ in
                if let steerError { throw steerError }
            },
            redirect: { _, _, text in
                redirects.append(text)
                return try redirectBehavior()
            },
            interrupt: { _, sessionID in
                interrupts.append(sessionID)
                if let interruptError { throw interruptError }
            }
        )
        let (state, _, _) = makeAppState(lifecycleOperations: operations)
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        state.connection = connection
        state.client = HermesClient(connection: connection, profile: "default")
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        state.turnState = .idle
        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "b")
        let kept = try XCTUnwrap(state.besideChat)
        state.busyInputMode = .interrupt

        // 1. Rejected while still running -> interrupts first, then submits replacement.
        state.act(on: kept) { state.setRunning(true) }
        redirectBehavior = { .rejected }
        let rejectedWhileRunning = await state.sendInKeptChat(kept, text: "Do this instead")
        XCTAssertTrue(rejectedWhileRunning)
        XCTAssertEqual(interrupts, ["a"])
        XCTAssertEqual(sent.prompts.map(\.text), ["Do this instead"])

        // 2. Rejected because the turn already ended -> skips interrupt, submits directly.
        redirectBehavior = {
            state.act(on: kept) { state.setRunning(false) }
            return .rejected
        }
        let rejectedAfterEnd = await state.sendInKeptChat(kept, text: "Fresh turn")
        XCTAssertTrue(rejectedAfterEnd)
        XCTAssertEqual(interrupts, ["a"], "ended turn does not need session.interrupt")
        XCTAssertEqual(sent.prompts.map(\.text), ["Do this instead", "Fresh turn"])

        // 3. Authority refusals (`execution_not_ready`, `unsupported_control`) -> interrupt, then submit.
        for reason in ["execution_not_ready", "unsupported_control"] {
            state.act(on: kept) { state.setRunning(true) }
            redirectBehavior = { throw RpcError(code: 4001, message: reason, reason: reason) }
            let ok = await state.sendInKeptChat(kept, text: "After \(reason)")
            XCTAssertTrue(ok, reason)
        }
        XCTAssertEqual(interrupts, ["a", "a", "a"])
        XCTAssertEqual(sent.prompts.map(\.text), [
            "Do this instead", "Fresh turn", "After execution_not_ready", "After unsupported_control"
        ])

        // 4. If `session.interrupt` itself is unsupported, fall through to `prompt.submit`
        // without prematurely settling the still-running turn's streaming buffer.
        state.act(on: kept) { state.setRunning(true) }
        state.handleStreamEvent(.messageDelta(sessionId: "a", text: "Still writing"))
        redirectBehavior = { .rejected }
        interruptError = RpcError(code: 4001, message: "unsupported_control", reason: "unsupported_control")
        let fellThrough = await state.sendInKeptChat(kept, text: "Fall through")
        XCTAssertTrue(fellThrough)
        XCTAssertEqual(kept.state.streamingBuffer, "Still writing")
        XCTAssertEqual(sent.prompts.last?.text, "Fall through")
        interruptError = nil

        // 5. `tool.start` without `message.start` marks the kept chat running so Interrupt redirects.
        state.act(on: kept) { state.setRunning(false) }
        state.handleStreamEvent(.toolStart(sessionId: "a", toolName: "terminal", toolInput: "pwd", toolID: "k1"))
        XCTAssertTrue(kept.isRunning)
        redirectBehavior = { .redirected }
        let afterTool = await state.sendInKeptChat(kept, text: "Stop tool")
        XCTAssertTrue(afterTool)
        XCTAssertEqual(redirects.last, "Stop tool")
        XCTAssertEqual(sent.prompts.last?.text, "Fall through", "redirected in place without prompt.submit")

        // 6. Steer never escalates to session.interrupt.
        let interruptsBeforeSteer = interrupts.count
        steerError = HermesError.steerRejected
        let failedSteer = await state.sendInKeptChat(kept, text: "Gentle nudge", busyMode: .steer)
        XCTAssertFalse(failedSteer)
        XCTAssertEqual(interrupts.count, interruptsBeforeSteer)
    }

    func testAKeptChatsComposerSendsFilesBetweenTurns() async throws {
        let sent = SentPrompts()
        var uploadFails = false
        var whileUploading: (() -> Void)?
        var operations = ChatResumeLifecycleOperations(sendPrompt: { _, sessionID, text in
            sent.prompts.append((sessionID, text))
            return .accepted
        })
        operations.uploadAttachment = { _, _, attachment in
            whileUploading?()
            if uploadFails { throw HermesError.timeout("file.attach") }
            return "@file:/uploads/\(attachment.name)"
        }
        let (state, _, _) = makeAppState(lifecycleOperations: operations)
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        state.connection = connection
        state.client = HermesClient(connection: connection, profile: "default")
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        state.turnState = .idle
        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "b")
        let kept = try XCTUnwrap(state.besideChat)
        let composer = KeptComposerChat(kept, appState: state)
        let file = Attachment(id: "f1", name: "notes.pdf", uri: "file:///tmp/notes.pdf", mimeType: "application/pdf", kind: .document)

        // Between turns: "Sending…" and nothing to stop while it goes up,
        // then the references ahead of the words, the row showing both.
        var actionWhileUploading: ComposerAction?
        var sendingWhileUploading = false
        whileUploading = {
            actionWhileUploading = composer.composerAction(hasText: true, hasAttachments: false)
            sendingWhileUploading = composer.composerSendIsChecking
        }
        let went = await composer.submitComposer(
            text: "Read this", attachments: [file], context: nil, onBusy: nil, busyMode: nil, runsSlashCommands: true
        )
        XCTAssertTrue(went)
        XCTAssertEqual(actionWhileUploading, .unavailable, "no Stop for a turn not started yet")
        XCTAssertTrue(sendingWhileUploading)
        XCTAssertFalse(composer.composerSendIsChecking)
        XCTAssertEqual(sent.prompts.map(\.sessionID), ["a"])
        XCTAssertEqual(sent.prompts.last?.text, AppState.promptText("Read this", fileReferences: ["@file:/uploads/notes.pdf"]))
        let row = try XCTUnwrap(kept.state.messages.last)
        XCTAssertEqual(row.content, "Read this")
        XCTAssertEqual(row.attachments?.map(\.id), ["f1"])
        // Its echo, references first, takes that row rather than adding one.
        let rowsBefore = kept.state.messages.count
        _ = state.noteUserMessageInBesideChat(sessionId: "a", rowId: 41, text: sent.prompts.last?.text ?? "")
        XCTAssertEqual(kept.state.messages.count, rowsBefore)
        XCTAssertEqual(kept.state.messages.last?.rowId, 41)

        // An upload that fails takes the row off and the turn with it.
        state.act(on: kept) { state.setRunning(false) }
        uploadFails = true
        whileUploading = nil
        let failed = await composer.submitComposer(
            text: "And this", attachments: [file], context: nil, onBusy: nil, busyMode: nil, runsSlashCommands: true
        )
        XCTAssertFalse(failed)
        XCTAssertFalse(kept.state.messages.contains { $0.content == "And this" })
        XCTAssertFalse(kept.isRunning)
        XCTAssertFalse(composer.composerSendIsChecking)
        XCTAssertEqual(sent.prompts.count, 1)
    }

    /// The pane's ring reads the kept chat's own context and model: what
    /// the screen read as it left, then that chat's own events, never the
    /// chat on screen's (stage 3c).
    func testAKeptChatsComposerReadsItsOwnContext() throws {
        let (state, _, _) = makeAppState()
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        state.connection = connection
        state.client = HermesClient(connection: connection, profile: "default")
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        var onScreen = state.runtime
        onScreen.contextPercent = 30
        onScreen.contextUsed = 300
        onScreen.contextMax = 1000
        onScreen.model = "model-a"
        onScreen.provider = "provider-a"
        state.runtime = onScreen
        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "b")
        let kept = try XCTUnwrap(state.besideChat)
        let composer = KeptComposerChat(kept, appState: state)
        XCTAssertEqual(composer.chatRuntimeState.contextPercent, 30, accuracy: 0.001)
        XCTAssertEqual(composer.chatRuntimeState.model, "model-a")

        // The chat on screen's own reading is its alone.
        var screen = state.runtime
        screen.contextPercent = 5
        screen.contextUsed = 50
        screen.contextMax = 1000
        state.runtime = screen
        state.handleStreamEvent(.contextUpdate(sessionId: "a", percent: 50, used: 500, max: 1000))
        XCTAssertEqual(composer.chatRuntimeState.contextPercent, 50, accuracy: 0.001)
        XCTAssertEqual(state.runtime.contextPercent, 5, accuracy: 0.001)

        state.handleStreamEvent(.usageTick(
            sessionId: "a", context: ContextReading(percent: 0, used: 700, max: 1000), promptCache: .unchanged
        ))
        XCTAssertEqual(composer.chatRuntimeState.contextPercent, 70, accuracy: 0.001)
        XCTAssertEqual(composer.chatRuntimeState.contextUsed, 700)
        // A tick with no context leaves it.
        state.handleStreamEvent(.usageTick(sessionId: "a", context: nil, promptCache: .unchanged))
        XCTAssertEqual(composer.chatRuntimeState.contextPercent, 70, accuracy: 0.001)

        state.handleStreamEvent(.modelUpdate(sessionId: "a", model: "model-b", provider: "provider-b"))
        XCTAssertEqual(composer.chatRuntimeState.model, "model-b")
        XCTAssertEqual(composer.chatRuntimeState.provider, "provider-b")

        state.handleStreamEvent(.sessionInfo(
            sessionId: "a",
            snapshot: SessionRuntimeSnapshot(object: ["context_used": .number(900), "context_max": .number(1000)])
        ))
        XCTAssertEqual(composer.chatRuntimeState.contextPercent, 90, accuracy: 0.001)
        XCTAssertEqual(state.runtime.contextPercent, 5, accuracy: 0.001)

        // Its plan dot: its own provider's quota as last read for its
        // dashboard and profile, never another profile's read.
        let quotas = ProviderQuota.list(from: ["providers": [
            ["slug": "provider-b", "name": "Provider B", "usage": ["windows": [["label": "Session", "used_percent": 84] as [String: Any]]]] as [String: Any],
        ] as [[String: Any]]])
        state.planLimits = [PlanLimitsOwner(dashboardID: kept.dashboardID, profile: kept.profile): PlanLimitsRead(quotas: quotas, askedAt: Date())]
        XCTAssertEqual(composer.planAlertOnScreen?.alert, .low)
        XCTAssertTrue(composer.planAlertOnScreen?.text.hasPrefix("Provider B: ") == true)
        state.planLimits = [PlanLimitsOwner(dashboardID: kept.dashboardID, profile: kept.profile + "-other"): PlanLimitsRead(quotas: quotas, askedAt: Date())]
        XCTAssertNil(composer.planAlertOnScreen)

        // Counts alone against the window the chat already has (a zero in
        // the snapshot is no window): the percent follows them.
        state.handleStreamEvent(.sessionInfo(
            sessionId: "a",
            snapshot: SessionRuntimeSnapshot(object: ["context_used": .number(500), "context_max": .number(0)])
        ))
        XCTAssertEqual(composer.chatRuntimeState.contextPercent, 50, accuracy: 0.001)
        XCTAssertEqual(composer.chatRuntimeState.contextMax, 1000)
        // Counts with no window known anywhere can't move the percent: the
        // last reading stands rather than dropping to 0%.
        var noWindow = RuntimeState()
        noWindow.contextPercent = 40
        kept.state.followedRuntime = noWindow
        state.handleStreamEvent(.sessionInfo(
            sessionId: "a",
            snapshot: SessionRuntimeSnapshot(object: ["context_used": .number(900)])
        ))
        XCTAssertEqual(composer.chatRuntimeState.contextPercent, 40, accuracy: 0.001)
        XCTAssertEqual(composer.chatRuntimeState.contextUsed, 900)
    }

    /// A slash command typed in the pane runs on its chat, never the one
    /// on screen: Hermes' commands in its session, printed under its rows;
    /// a prompt or words they give back go to it; /steer and /queue send by
    /// that mode; what needs the chat's own column says so (stage 3c).
    func testAKeptChatsComposerRunsItsOwnSlashCommands() async throws {
        let sent = SentPrompts()
        var executed: [(sessionID: String, command: String)] = []
        var answer: AnyCodable = .object(["type": .string("exec"), "output": .string("Goal set.")])
        var fails = false
        var sendFails = false
        var answers: [AnyCodable] = []
        var cancelOnceAnswered = false
        var processStops: [String] = []
        var operations = ChatResumeLifecycleOperations(sendPrompt: { _, sessionID, text in
            sent.prompts.append((sessionID, text))
            if sendFails { throw HermesError.timeout("prompt.submit") }
            return .accepted
        })
        operations.stopProcesses = { _, sessionID in
            processStops.append(sessionID)
            return 2
        }
        operations.executeSlash = { _, sessionID, command in
            executed.append((sessionID, command))
            if fails { throw HermesError.timeout("slash.exec") }
            if !answers.isEmpty { return answers.removeFirst() }
            if cancelOnceAnswered { throw CancellationError() }
            return answer
        }
        let (state, _, _) = makeAppState(lifecycleOperations: operations)
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        state.connection = connection
        state.client = HermesClient(connection: connection, profile: "default")
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        state.turnState = .idle
        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "b")
        let kept = try XCTUnwrap(state.besideChat)
        let composer = KeptComposerChat(kept, appState: state)
        let screenRows = state.messages.count
        func run(_ text: String) async -> Bool {
            await composer.submitComposer(text: text, attachments: [], context: nil, onBusy: nil, busyMode: nil, runsSlashCommands: true)
        }

        // Its dashboard's commands are suggested.
        XCTAssertEqual(composer.slashCommands.map(\.name), state.slashCommands.map(\.name))

        // Hermes' own command: run in its session, printed under its rows.
        let ranGoal = await run("/goal ship it")
        XCTAssertTrue(ranGoal)
        XCTAssertEqual(executed.map(\.sessionID), ["a"])
        XCTAssertEqual(executed.last?.command, "goal ship it")
        XCTAssertEqual(kept.state.messages.last?.role, .system)
        XCTAssertEqual(kept.state.messages.last?.content, "Goal set.")
        XCTAssertEqual(state.messages.count, screenRows, "the chat on screen gets nothing")
        XCTAssertTrue(sent.prompts.isEmpty)

        // A prompt it gives back goes to that chat.
        answer = .object(["type": .string("skill"), "message": .string("Run the skill")])
        let ranSkill = await run("/myskill")
        XCTAssertTrue(ranSkill)
        XCTAssertEqual(sent.prompts.map(\.sessionID), ["a"])
        XCTAssertEqual(sent.prompts.last?.text, "Run the skill")
        state.act(on: kept) { state.setRunning(false) }

        // Words it gives back go in that chat's own box.
        answer = .object(["type": .string("prefill"), "message": .string("Draft words")])
        let ranPrefill = await run("/draft")
        XCTAssertTrue(ranPrefill)
        XCTAssertEqual(composer.composerPrefillText, "Draft words")
        XCTAssertEqual(composer.composerPrefillDraftKey, composer.composerDraftKeyOnScreen)

        // A failure says so under its rows.
        fails = true
        let ranFailing = await run("/goal again")
        XCTAssertTrue(ranFailing)
        XCTAssertTrue(kept.state.messages.last?.content.hasPrefix("⚠️") == true, kept.state.messages.last?.content ?? "")
        fails = false

        // What needs the chat's own column says to open the chat, and runs nothing.
        let executedBefore = executed.count
        let ranNew = await run("/new")
        XCTAssertTrue(ranNew)
        XCTAssertEqual(composer.composerNotice, AppLocalization.string("Open the chat to run /\("new").", table: .chat))
        let ranModel = await run("/model")
        XCTAssertTrue(ranModel)
        XCTAssertEqual(executed.count, executedBefore)
        XCTAssertFalse(state.showModelPicker, "the chat on screen's Model sheet doesn't open")

        // /help prints under its rows; /queue with nothing lists its empty queue.
        let ranHelp = await run("/help")
        XCTAssertTrue(ranHelp)
        XCTAssertEqual(kept.state.messages.last?.content, AppState.formatSlashHelp())
        let ranEmptyQueue = await run("/queue")
        XCTAssertTrue(ranEmptyQueue)
        XCTAssertEqual(kept.state.messages.last?.content, AppLocalization.string("Nothing is queued.") + " " + AppState.queueSlashUsage)
        // /queue with words sends them, between turns as a turn of their own.
        let queued = await run("/queue add Next thing")
        XCTAssertTrue(queued)
        XCTAssertEqual(sent.prompts.last?.text, "Next thing")
        XCTAssertEqual(sent.prompts.last?.sessionID, "a")
        XCTAssertEqual(state.messages.count, screenRows)
        state.act(on: kept) { state.setRunning(false) }

        // /queue's words act on its own queue, never the chat on screen's.
        let keptRow = try XCTUnwrap(QueuedPrompt(object: [
            "admission_id": .string("k1"), "input_id": .string("in-k1"), "text": .string("kept words"),
            "status": .string("queued"), "sequence": .number(1),
            "controls": .array([.string("steer"), .string("replace")])
        ]))
        kept.state.authorityQueue.apply([keptRow], for: "a")
        let ranList = await run("/queue list")
        XCTAssertTrue(ranList)
        XCTAssertEqual(kept.state.messages.last?.content, "Queued (1):\n1. kept words")
        XCTAssertTrue(state.authorityQueue.queued.isEmpty, "the chat on screen's queue is untouched")
        let ranSameEdit = await run("/queue edit 1 kept words")
        XCTAssertTrue(ranSameEdit)
        XCTAssertEqual(kept.state.messages.last?.content, "Queue item 1 already says that.")
        // Hermes' answer decides the note: none here, so the row stays and the note says why.
        let ranRemove = await run("/queue rm 1")
        XCTAssertTrue(ranRemove)
        XCTAssertFalse(kept.state.messages.last?.content.hasPrefix("Removed queue item") ?? true)
        let ranClear = await run("/queue clear")
        XCTAssertTrue(ranClear)
        XCTAssertTrue(kept.state.messages.last?.content.hasPrefix("Removed from the queue: 0") ?? false)
        XCTAssertEqual(kept.state.authorityQueue.queued.map(\.admissionID), ["k1"])
        XCTAssertEqual(state.messages.count, screenRows)
        kept.state.authorityQueue.apply([], for: "a")

        // /reload mcp says to open the chat too, as /reload-mcp does.
        let executedBeforeReload = executed.count
        let ranReload = await run("/reload mcp")
        XCTAssertTrue(ranReload)
        XCTAssertEqual(composer.composerNotice, AppLocalization.string("Open the chat to run /\("reload mcp").", table: .chat))
        XCTAssertEqual(executed.count, executedBeforeReload)
        // Bare /reload is Hermes', as on screen: it goes to slash.exec.
        let ranBareReload = await run("/reload")
        XCTAssertTrue(ranBareReload)
        XCTAssertEqual(executed.last?.command, "reload")

        // An alias runs its target with the typed argument, at each hop.
        answers = [
            .object(["type": .string("alias"), "target": .string("second")]),
            .object(["type": .string("alias"), "target": .string("third")]),
            .object(["type": .string("exec"), "output": .string("Third ran.")]),
        ]
        let ranAlias = await run("/first topic")
        XCTAssertTrue(ranAlias)
        XCTAssertEqual(executed.suffix(3).map(\.command), ["first topic", "second topic", "third topic"])
        XCTAssertEqual(executed.suffix(3).map(\.sessionID), ["a", "a", "a"])
        XCTAssertEqual(kept.state.messages.last?.content, "Third ran.")
        // A hop cancelled before Hermes answered: the box keeps the command.
        answers = [.object(["type": .string("alias"), "target": .string("second")])]
        cancelOnceAnswered = true
        let ranCancelledAlias = await run("/first topic")
        XCTAssertFalse(ranCancelledAlias)
        cancelOnceAnswered = false

        // /stop stops the chat's background processes too, and says so.
        let ranStop = await run("/stop")
        XCTAssertTrue(ranStop)
        XCTAssertEqual(processStops, ["a"])
        XCTAssertEqual(kept.state.messages.last?.content, AppLocalization.string("Background processes stopped: \(2)"))

        // A skill's message that doesn't go waits in the chat's box.
        sendFails = true
        answer = .object(["type": .string("skill"), "message": .string("Run it again")])
        let ranFailedSkill = await run("/myskill")
        XCTAssertTrue(ranFailedSkill)
        XCTAssertEqual(composer.composerPrefillText, "Run it again")
        XCTAssertEqual(composer.composerNotice, AppLocalization.string("Couldn't send here. Try again, or open the chat to send from there.", table: .chat))
        XCTAssertEqual(state.messages.count, screenRows)
    }


    func testAKeptChatsQueueShowsInItsOwnDockAndItsTurnTakesItsMessageBack() throws {
        let (state, _, _) = makeAppState()
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        state.connection = connection
        state.client = HermesClient(connection: connection, profile: "default")
        state.isConnected = true
        state.sessions = [session("a"), session("b")]
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        state.turnState = .running
        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "b")
        let kept = try XCTUnwrap(state.besideChat)
        // Its own message, sent from its box while its turn ran.
        kept.state.messages.append(ChatMessage(id: "q1", role: .user, content: "Next", timestamp: "2"))
        kept.state.ownSendRowIDs["adm-1"] = "q1"

        // Its session.info lists its queue: the pane's dock shows it, and
        // its own message moves there from its rows.
        let pending: AnyCodable = .array([.object([
            "admission_id": .string("adm-1"), "status": .string("queued"), "text": .string("Next"),
        ])])
        state.handleStreamEvent(.sessionInfo(sessionId: "a", snapshot: SessionRuntimeSnapshot(object: ["pending": pending])))
        XCTAssertEqual(kept.state.authorityQueue.queued.map(\.admissionID), ["adm-1"])
        XCTAssertEqual(kept.state.authorityQueue.sessionID, "a")
        XCTAssertFalse(kept.state.messages.contains { $0.id == "q1" }, "its bubble waits in the pane's dock")
        XCTAssertTrue(state.authorityQueue.isEmpty, "the chat on screen's dock shows none of it")

        // Its turn starts: the message takes its place in its rows.
        state.noteQueuedTurnStarted(sessionID: "a", admissionID: "adm-1")
        XCTAssertEqual(kept.state.messages.last?.id, "q1")
        XCTAssertTrue(kept.state.authorityQueue.isEmpty)
        XCTAssertFalse(state.messages.contains { $0.id == "q1" }, "never the chat on screen's")

        // A start that lands before its queue read: the message stays in
        // its rows, and the read that lists it late doesn't dock it.
        kept.state.messages.append(ChatMessage(id: "q2", role: .user, content: "Then", timestamp: "3"))
        kept.state.ownSendRowIDs["adm-2"] = "q2"
        state.noteQueuedTurnStarted(sessionID: "a", admissionID: "adm-2")
        XCTAssertTrue(kept.state.startedAdmissionIDs.contains("adm-2"), "the start is that chat's")
        XCTAssertFalse(state.shownChat.startedAdmissionIDs.contains("adm-2"))
        let late: AnyCodable = .array([.object([
            "admission_id": .string("adm-2"), "status": .string("queued"), "text": .string("Then"),
        ])])
        state.handleStreamEvent(.sessionInfo(sessionId: "a", snapshot: SessionRuntimeSnapshot(object: ["pending": late])))
        XCTAssertTrue(kept.state.messages.contains { $0.id == "q2" }, "its bubble stays in its rows")
        XCTAssertNil(kept.state.queuedSendRows["adm-2"])
    }

    /// Hermes 1.0.7 runs a kept chat's waiting messages as one turn, begun
    /// by a message it doesn't hold (another client's): it still learns
    /// the turn, and its own later message comes back in its rows at the
    /// push that lists it started, never in the chat on screen's.
    func testAKeptChatsBatchedTurnBringsItsLaterMessageBack() throws {
        let (state, _, _) = makeAppState()
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        state.connection = connection
        state.client = HermesClient(connection: connection, profile: "default")
        state.isConnected = true
        state.sessions = [session("a"), session("b")]
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        state.turnState = .running
        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "b")
        let kept = try XCTUnwrap(state.besideChat)
        // Its own message, waiting in its dock.
        kept.state.queuedSendRows["adm-2"] = ChatMessage(id: "q1", role: .user, content: "Mine", timestamp: "2")
        kept.state.queuedSendOrder = ["adm-2"]

        state.noteQueuedTurnStarted(sessionID: "a", admissionID: "adm-1")
        XCTAssertEqual(kept.state.turnAdmissionID, "adm-1", "the kept chat learns the turn")
        XCTAssertNil(state.shownChat.turnAdmissionID, "never the chat on screen's")

        let pending: AnyCodable = .array([
            .object(["admission_id": .string("adm-1"), "status": .string("started"), "text": .string("Theirs"),
                     "sequence": .number(1), "execution_generation": .number(4)]),
            .object(["admission_id": .string("adm-2"), "status": .string("started"), "text": .string("Mine"),
                     "sequence": .number(2), "execution_generation": .number(4)])
        ])
        state.handleStreamEvent(.sessionInfo(sessionId: "a", snapshot: SessionRuntimeSnapshot(object: ["pending": pending, "running": .bool(true)])))
        XCTAssertEqual(kept.state.messages.map(\.id), ["u1", "q1"])
        XCTAssertNil(kept.state.queuedSendRows["adm-2"])
        XCTAssertFalse(state.messages.contains { $0.id == "q1" })
    }

    /// The same with the kept chat's waiting messages read back as stored
    /// queued rows: the turn's start takes the first, and the batch's
    /// later one joins it, so none stays behind looking queued.
    func testAKeptChatsStoredQueuedRowsJoinTheirBatchedTurn() throws {
        let (state, _, _) = makeAppState()
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        state.connection = connection
        state.client = HermesClient(connection: connection, profile: "default")
        state.isConnected = true
        state.sessions = [session("a"), session("b")]
        state.setActiveSessionState(id: "a")
        var first = ChatMessage(id: "s1", role: .user, content: "First", timestamp: "2")
        first.isQueuedPrompt = true
        var second = ChatMessage(id: "s2", role: .user, content: "Second", timestamp: "3")
        second.isQueuedPrompt = true
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1"), first, second]
        state.turnState = .running
        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "b")
        let kept = try XCTUnwrap(state.besideChat)

        state.noteQueuedTurnStarted(sessionID: "a", admissionID: "adm-1")
        let pending: AnyCodable = .array([
            .object(["admission_id": .string("adm-1"), "status": .string("started"), "text": .string("First"),
                     "sequence": .number(1), "execution_generation": .number(4)]),
            .object(["admission_id": .string("adm-2"), "status": .string("started"), "text": .string("Second"),
                     "sequence": .number(2), "execution_generation": .number(4)])
        ])
        state.handleStreamEvent(.sessionInfo(sessionId: "a", snapshot: SessionRuntimeSnapshot(object: ["pending": pending, "running": .bool(true)])))
        XCTAssertEqual(kept.state.messages.map(\.id), ["u1", "s1"])
        XCTAssertEqual(kept.state.messages.last?.content, "First\n\nSecond")
    }

    /// A kept chat's turn starting under a runtime id Hermes bound to it
    /// while it was away (`followedChatIndex(reboundTo:)`, issue 4884): its
    /// held message takes its place in its rows, and a turn begun by one it
    /// doesn't hold claims its first stored queued row once, a start come
    /// again claiming no other.
    func testAKeptChatsTurnStartsUnderAnIdHermesReboundToIt() throws {
        let (state, _, _) = makeAppState()
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        state.connection = connection
        state.client = HermesClient(connection: connection, profile: "default")
        state.isConnected = true
        state.sessions = [session("a"), session("b")]
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        state.turnState = .running
        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "b")
        let kept = try XCTUnwrap(state.besideChat)
        XCTAssertFalse(kept.answers(to: "rt-a"), "the start's id isn't one the chat lists")
        state.conversationIdentityIndex.recordAuthoritative(runtimeID: "rt-a", durableID: "a", profile: kept.profile, source: .resume)
        XCTAssertNotNil(state.followedChatIndex(reboundTo: "rt-a"))

        // Its own message, waiting in its dock.
        kept.state.queuedSendRows["adm-1"] = ChatMessage(id: "q1", role: .user, content: "Mine", timestamp: "2")
        kept.state.queuedSendOrder = ["adm-1"]
        state.noteQueuedTurnStarted(sessionID: "rt-a", admissionID: "adm-1")
        XCTAssertEqual(kept.state.messages.map(\.id), ["u1", "q1"])
        XCTAssertNil(kept.state.queuedSendRows["adm-1"])
        XCTAssertFalse(state.messages.contains { $0.id == "q1" }, "never the chat on screen's")
        XCTAssertFalse(state.shownChat.startedAdmissionIDs.contains("adm-1"))

        // Its waiting messages read back as stored queued rows, and a turn
        // begun by one it doesn't hold: the first still waiting starts it.
        var first = ChatMessage(id: "s1", role: .user, content: "First", timestamp: "3")
        first.isQueuedPrompt = true
        var second = ChatMessage(id: "s2", role: .user, content: "Second", timestamp: "4")
        second.isQueuedPrompt = true
        kept.state.messages += [first, second]
        state.noteQueuedTurnStarted(sessionID: "rt-a", admissionID: "adm-2")
        XCTAssertEqual(kept.state.turnAdmissionID, "adm-2", "the kept chat learns the turn")
        XCTAssertNil(state.shownChat.turnAdmissionID, "never the chat on screen's")
        XCTAssertEqual(kept.state.messages.map(\.id), ["u1", "q1", "s2", "s1"])
        XCTAssertEqual(kept.state.startedAdmissionRowIDs["adm-2"], "s1")

        // The same start come again (a read, then its `message.start`)
        // leaves the next one waiting.
        state.noteQueuedTurnStarted(sessionID: "rt-a", admissionID: "adm-2")
        XCTAssertEqual(kept.state.messages.map(\.id), ["u1", "q1", "s2", "s1"])
        XCTAssertEqual(kept.state.messages.first { $0.id == "s2" }?.queuedTurnStarted, false)
        XCTAssertEqual(kept.state.startedAdmissionRowIDs["adm-2"], "s1")
    }

    func testAKeptChatsComposerTagsItsOwnBotsAndDictatesIntoItsOwnField() async throws {
        let sent = SentPrompts()
        let (state, _, _) = makeAppState(
            lifecycleOperations: ChatResumeLifecycleOperations(sendPrompt: { _, sessionID, text in
                sent.prompts.append((sessionID, text))
                return .accepted
            })
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        state.connection = connection
        state.client = HermesClient(connection: connection, profile: "default")
        state.isConnected = true
        state.sessions = [session("a"), session("b")]
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        state.turnState = .idle
        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "b")
        let kept = try XCTUnwrap(state.besideChat)
        func bot(_ name: String) -> BotProfile {
            BotProfile(name: name, botTitle: nil, displayName: name.capitalized, profileDescription: "", model: nil,
                       provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false,
                       appearanceColor: nil, canonicalSession: nil, lastActive: nil)
        }
        state.botModePhase = .available
        state.botRoster = [bot("raiden"), bot("furina")]
        // The pane's chat is Furina's Bot Chat: she listens, so isn't offered.
        state.noteBotChatSessionForTesting("a", profile: "furina")
        let composer = KeptComposerChat(kept, appState: state)
        XCTAssertEqual(composer.composerMentionCandidates.map(\.title), ["Raiden"], "the @ list and Mention a Bot")

        // A tag goes with its note, as the composer's sends do; the row
        // shows the words alone, and the echo carrying the note is its own.
        let went = await state.sendInKeptChat(kept, text: "Ask @raiden about it")
        XCTAssertTrue(went)
        let prompt = try XCTUnwrap(sent.prompts.last?.text)
        XCTAssertTrue(prompt.hasPrefix("Ask @raiden about it\n\n[@mentions resolved"), prompt)
        XCTAssertEqual(kept.state.messages.last?.content, "Ask @raiden about it")
        let rows = kept.state.messages.count
        _ = state.noteUserMessageInBesideChat(sessionId: "a", rowId: 9, text: prompt)
        XCTAssertEqual(kept.state.messages.count, rows, "no second row for its echo")
        XCTAssertEqual(kept.state.messages.last?.rowId, 9)
        // A tagged message from another device, told twice with no row id:
        // one row, its note matched on both sides.
        kept.state.messages.append(ChatMessage(id: "r1", role: .assistant, content: "Sure", timestamp: "3"))
        let elsewhere = prompt.replacingOccurrences(of: "Ask", with: "Then ask")
        _ = state.noteUserMessageInBesideChat(sessionId: "a", rowId: nil, text: elsewhere)
        _ = state.noteUserMessageInBesideChat(sessionId: "a", rowId: nil, text: elsewhere)
        XCTAssertEqual(kept.state.messages.filter { $0.role == .user && $0.content.hasPrefix("Then ask") }.count, 1)

        // A retried dictation's words come back to the pane's own field,
        // and the recording goes once they're in.
        let clip = UUID()
        composer.restoreRetriedDictation("Spoken", clipID: clip, dashboardID: kept.dashboardID, key: composer.durableComposerDraftKeyOnScreen)
        XCTAssertEqual(kept.state.composerRestoreRequests.map(\.dictationClipID), [clip])
        XCTAssertTrue(composer.dictationClipsOnTheirWay.contains(clip))
        XCTAssertTrue(state.dictationClipsOnTheirWay.contains(clip), "the chat on screen's composer doesn't offer it again")
        XCTAssertTrue(state.composerRestoreRequests.isEmpty, "never the chat on screen's")
        composer.consumeComposerRestoreRequest(try XCTUnwrap(kept.state.composerRestoreRequests.first?.id))
        XCTAssertTrue(kept.state.composerRestoreRequests.isEmpty)
    }

    func testAKeptChatsComposerOffersItsOwnGuessesAndSendsThemThere() async throws {
        let keys = [Predictive.repliesKey, Predictive.pauseKey]
        keys.forEach { UserDefaults.standard.set(true, forKey: $0) }
        defer { keys.forEach { UserDefaults.standard.removeObject(forKey: $0) } }
        let (state, _, _) = makeAppState()
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        state.connection = connection
        state.client = HermesClient(connection: connection, profile: "default")
        state.isConnected = true
        state.sessions = [session("a"), session("b")]
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        state.turnState = .idle
        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "b")
        let kept = try XCTUnwrap(state.besideChat)
        final class Asked { var bodies: [[String: Any]] = [] }
        let asked = Asked()
        state.predictiveSender = { body in
            asked.bodies.append(body)
            return ["replies": [["text": "Ship it", "p": 0.9]], "next": [["text": " today", "p": 0.8]]]
        }

        // No reply yet: nothing to guess for.
        XCTAssertNil(state.keptChatPredictiveAnchor(kept))
        kept.state.messages.append(ChatMessage(id: "r1", role: .assistant, content: "Done.", timestamp: "2"))
        let anchor = try XCTUnwrap(state.keptChatPredictiveAnchor(kept))
        XCTAssertEqual(anchor.messageID, "r1")
        XCTAssertNil(state.predictiveAnchor, "the chat on screen has no reply of its own to guess for")

        // Its reply's guesses are asked once, under its own session, and kept in its own store.
        state.updateKeptChatPredictive(kept)
        let ask = try XCTUnwrap(state.requestKeptChatPredictedReplies(kept, for: anchor, again: true))
        await ask.value
        XCTAssertEqual(asked.bodies.last?["session_id"] as? String, anchor.sessionID)
        XCTAssertEqual(kept.state.predictive.currentReplies.map(\.text), ["Ship it"])
        XCTAssertTrue(kept.state.predictive.isShowing)
        XCTAssertTrue(state.predictive.currentReplies.isEmpty, "never the chat on screen's row")

        let review = ReviewActivity(summary: "Skill updated", details: nil, fullSessionId: nil)
        kept.state.messages.append(ChatMessage(id: "review", role: .system, content: review.summary, timestamp: "3", review: review))
        state.updateKeptChatPredictive(kept)
        XCTAssertEqual(state.keptChatPredictiveAnchor(kept), anchor)
        XCTAssertEqual(kept.state.predictive.currentReplies.map(\.text), ["Ship it"])
        XCTAssertTrue(kept.state.predictive.isShowing)
        XCTAssertNil(state.requestKeptChatPredictedReplies(kept, for: anchor), "a review never asks again")

        // A tap goes to its own composer, under its own draft key.
        state.requestKeptChatPredictiveComposer(kept, .send, text: "Ship it")
        let request = try XCTUnwrap(kept.state.predictiveComposerRequest)
        let composer = KeptComposerChat(kept, appState: state)
        XCTAssertEqual(request.sessionID, composer.activeSessionId)
        XCTAssertEqual(request.draftKey, composer.composerDraftKeyOnScreen)
        XCTAssertNil(state.predictiveComposerRequest)

        // Its draft feeds its own store, and Refresh asks about it.
        composer.predictiveDraftChanged("Let us ship")
        XCTAssertEqual(kept.state.predictive.draft, "Let us ship")
        XCTAssertEqual(state.predictive.draft, "")
        let draftAsk = try XCTUnwrap(state.refreshKeptChatPredictions(kept))
        await draftAsk.value
        XCTAssertEqual(asked.bodies.last?["draft"] as? String, "Let us ship")
        XCTAssertEqual(kept.state.predictive.currentNext.map(\.text), [" today"])

        // A running turn takes the row away; Hide keeps it away for this chat.
        kept.state.turnState = .running
        XCTAssertNil(state.keptChatPredictiveAnchor(kept))
        kept.state.turnState = .idle
        state.hideKeptChatPredictions(kept)
        XCTAssertFalse(kept.state.predictive.isShowing)
        XCTAssertNil(state.requestKeptChatPredictedReplies(kept, for: anchor, again: true), "a hidden chat isn't asked")

        // Leaving the pane takes its row with it.
        state.keptChatPredictiveLeft(kept)
        XCTAssertNil(kept.state.predictive.screen)
    }

    func testAKeptChatsVoiceButtonOpensItsChatThenCallsThere() throws {
        // The call waits for that chat on screen, its open settled: by any
        // of its ids, or the stored id of the one open.
        let ids: Set<String> = ["a", "stored-a"]
        let home = UUID()
        XCTAssertFalse(AppState.chatOnScreenIsKeptChat(activeSessionID: "a", canonicalID: nil, openInFlight: false, keptIDs: ids, dashboardOnScreen: UUID(), keptDashboard: home), "the same id on another dashboard")
        XCTAssertTrue(AppState.chatOnScreenIsKeptChat(activeSessionID: "a", canonicalID: nil, openInFlight: false, keptIDs: ids, dashboardOnScreen: home, keptDashboard: home))
        XCTAssertTrue(AppState.chatOnScreenIsKeptChat(activeSessionID: "runtime-2", canonicalID: "stored-a", openInFlight: false, keptIDs: ids, dashboardOnScreen: home, keptDashboard: home))
        XCTAssertFalse(AppState.chatOnScreenIsKeptChat(activeSessionID: "a", canonicalID: nil, openInFlight: true, keptIDs: ids, dashboardOnScreen: home, keptDashboard: home), "still opening")
        XCTAssertFalse(AppState.chatOnScreenIsKeptChat(activeSessionID: "b", canonicalID: "stored-b", openInFlight: false, keptIDs: ids, dashboardOnScreen: home, keptDashboard: home), "another chat")
        XCTAssertFalse(AppState.chatOnScreenIsKeptChat(activeSessionID: nil, canonicalID: nil, openInFlight: false, keptIDs: ids, dashboardOnScreen: home, keptDashboard: home))

        // The pane's chat opens by Swap; a chat no longer kept opens nothing.
        let (state, _, _) = makeAppState()
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        state.connection = connection
        state.client = HermesClient(connection: connection, profile: "default")
        state.isConnected = true
        state.sessions = [session("a"), session("b")]
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "b")
        let kept = try XCTUnwrap(state.besideChat)
        state.closeBesideChat()
        XCTAssertEqual(state.openKeptChatForCall(kept), .refused)
        XCTAssertNil(state.besideChatIDs, "nothing opened, nothing swapped")
    }

    func testAKeptChatsTwoFileOnlyEchoesTakeTheirOwnRows() async throws {
        let (state, _, _) = makeAppState()
        // Connected, as a chat is kept beside only then (`followChatOnScreen`).
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        state.connection = connection
        state.client = HermesClient(connection: connection, profile: "default")
        state.isConnected = true
        state.sessions = [session("a"), session("b")]
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "b")
        let kept = try XCTUnwrap(state.besideChat)
        let file = Attachment(id: "f1", name: "a.png", uri: "file:///tmp/a.png", mimeType: "image/png", kind: .image)
        kept.state.messages.append(ChatMessage(id: "first", role: .user, content: "", timestamp: "2", attachments: [file]))
        kept.state.messages.append(ChatMessage(id: "second", role: .user, content: "", timestamp: "3", attachments: [file]))
        // Echoes come in the order the messages went: each takes its own.
        _ = state.noteUserMessageInBesideChat(sessionId: "a", rowId: 7, text: "@file:/uploads/a.png")
        _ = state.noteUserMessageInBesideChat(sessionId: "a", rowId: 8, text: "@file:/uploads/a.png")
        XCTAssertEqual(kept.state.messages.first { $0.id == "first" }?.rowId, 7)
        XCTAssertEqual(kept.state.messages.first { $0.id == "second" }?.rowId, 8)
        XCTAssertEqual(kept.state.messages.filter { $0.role == .user }.count, 3, "no row added for either echo")
    }

    func testAKeptChatTakesAMessageFromItsBox() async throws {
        let sent = SentPrompts()
        var fails = false
        var outcome = PromptSubmissionOutcome.accepted
        var hermesWordFirst: (() -> Void)?
        let (state, _, _) = makeAppState(
            lifecycleOperations: ChatResumeLifecycleOperations(sendPrompt: { _, sessionID, text in
                sent.prompts.append((sessionID, text))
                hermesWordFirst?()
                if fails { throw HermesError.timeout("prompt.submit") }
                return outcome
            })
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        state.connection = connection
        state.client = HermesClient(connection: connection, profile: "default")
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        state.turnState = .idle
        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "b")
        let kept = try XCTUnwrap(state.besideChat)
        XCTAssertTrue(state.canSendInKeptChat(kept))
        // The pane reads what it shows from AppState once per publish and
        // redraws only when that changes (issue 1722).
        let shown = V2BesideChatPaneInputs(appState: state, chat: kept)
        XCTAssertTrue(shown.takesMessages)
        state.sessions.append(session("c"))
        XCTAssertEqual(V2BesideChatPaneInputs(appState: state, chat: kept), shown, "a publish that changes nothing it shows")

        let notice = state.besideChatLive.notice(for: kept)
        XCTAssertTrue(shown.live === notice)
        let before = notice.revision
        let went = await state.sendInKeptChat(kept, text: "  Quick one  ")
        XCTAssertTrue(went)
        XCTAssertEqual(sent.prompts.map(\.sessionID), ["a"])
        XCTAssertEqual(sent.prompts.map(\.text), ["Quick one"])
        XCTAssertEqual(kept.state.messages.last?.content, "Quick one")
        XCTAssertTrue(kept.isRunning)
        XCTAssertGreaterThan(notice.revision, before, "the box reads the turn from the notice")
        XCTAssertTrue(state.canSendInKeptChat(kept), "Mid-turn too, by the busy mode")
        XCTAssertTrue(state.keptChatTakesMessages(kept), "the turn is the box's to read, not the pane's")
        XCTAssertEqual(V2BesideChatPaneInputs(appState: state, chat: kept), shown)

        // A send that fails with no word from Hermes comes off.
        kept.state.messages.append(ChatMessage(id: "r1", role: .assistant, content: "Sure", timestamp: "2"))
        state.act(on: kept) { state.setRunning(false) }
        fails = true
        let failed = await state.sendInKeptChat(kept, text: "Another")
        XCTAssertFalse(failed)
        XCTAssertFalse(kept.state.messages.contains { $0.content == "Another" })
        XCTAssertFalse(kept.isRunning)

        // The last turn's reply still settling is no word of this one.
        kept.state.streamingBuffer = "The last reply's words"
        let unsettled = await state.sendInKeptChat(kept, text: "Again")
        XCTAssertEqual(sent.prompts.last?.text, "Again", "It went to Hermes, which gave no word of it")
        XCTAssertFalse(unsettled)
        XCTAssertFalse(kept.state.messages.contains { $0.content == "Again" })
        XCTAssertFalse(kept.isRunning)
        kept.state.streamingBuffer = ""

        // One Hermes queued behind a turn already running stays, running.
        fails = false
        outcome = .queued
        let queued = await state.sendInKeptChat(kept, text: "After that")
        XCTAssertTrue(queued)
        XCTAssertEqual(kept.state.messages.last?.content, "After that")
        XCTAssertTrue(kept.isRunning)
        state.act(on: kept) { state.setRunning(false) }
        fails = true
        outcome = .accepted

        // A row from elsewhere landing during a failed send is no word of
        // it: the send still comes off.
        hermesWordFirst = {
            kept.state.messages.append(ChatMessage(id: "job-post", role: .assistant, content: "A job's post", timestamp: "9"))
        }
        let elsewhere = await state.sendInKeptChat(kept, text: "Fourth")
        XCTAssertFalse(elsewhere)
        XCTAssertFalse(kept.state.messages.contains { $0.content == "Fourth" })
        XCTAssertFalse(kept.isRunning)

        // One whose word from Hermes came before the failure stays, its
        // turn running.
        hermesWordFirst = {
            state.handleStreamEvent(.userMessage(sessionId: "a", rowId: 30, text: "Third", origin: nil))
        }
        let kept3 = await state.sendInKeptChat(kept, text: "Third")
        XCTAssertTrue(kept3)
        XCTAssertEqual(kept.state.messages.last?.content, "Third")
        XCTAssertEqual(kept.state.messages.last?.rowId, 30)
        XCTAssertTrue(kept.isRunning)
        // The seam's closure holds this one, which holds the state.
        hermesWordFirst = nil

        // A socket that closes mid-turn ends the turn as far as this phone
        // knows: Hermes doesn't replay its end, and the box sends again.
        state.handleDisconnectForTesting()
        XCTAssertFalse(kept.isRunning)
        XCTAssertTrue(kept.state.messages.contains { $0.content == "Third" })
        // Offline, the box takes nothing: the pane redraws for that.
        state.isConnected = false
        XCTAssertFalse(V2BesideChatPaneInputs(appState: state, chat: kept).takesMessages)
        XCTAssertNotEqual(V2BesideChatPaneInputs(appState: state, chat: kept), shown)
        state.besideChatIDs = nil
    }


    /// Closing the pane lets go of a chat with no reply running, and goes
    /// on following one whose reply still comes; a chat that couldn't be
    /// followed as it was left (a saved copy still opening) isn't beside.
    /// A workstream in its Bot Chat's Work panel (issue 3771) is followed
    /// as the pane's chat is: kept with no reply running, live from its
    /// events, let go on Back unless a reply still runs, and closed with
    /// the other kept chats on a switch.
    func testAWorkstreamInTheWorkPanelIsKeptLikeThePanesChat() throws {
        let (state, _, dashboard) = makeAppState()
        state.isConnected = true
        let item = try XCTUnwrap(BotWorkItem(row: ["ref": "W1", "kind": "workstream", "session_id": "w1", "title": "Fix it"]))
        let copy = BackgroundChat(sessionIDs: ["w1", "rt-w1"], durableSessionID: "w1", title: "Fix it",
                                  dashboardID: dashboard, profile: state.runtimeOnScreen.activeProfile,
                                  isBotChat: false, state: ChatState())
        state.workBeside = WorkBesideChat(ids: copy.sessionIDs, owner: nil, botProfile: "carl", item: item,
                                          farDashboardID: nil, isOpening: false)
        state.backgroundChats = BackgroundChat.adding(copy, to: [], keeping: state.keptChatIDs)
        XCTAssertEqual(state.keptChatIDs, ["w1", "rt-w1"])
        XCTAssertNotNil(state.workBesideChat)
        XCTAssertTrue(state.isKeptChat(copy))
        XCTAssertTrue(state.applyBackgroundChatEvent(.sessionBusy(sessionId: "rt-w1", busy: true)))
        XCTAssertEqual(state.workBesideChat?.isRunning, true, "Its turns reach the copy the panel draws")

        state.closeWorkBeside()
        XCTAssertNil(state.workBeside)
        XCTAssertEqual(state.backgroundChats.count, 1, "A reply still coming is followed as any left chat's")
        state.stopFollowingChats(dashboardID: nil)
        state.backgroundChats = []

        let idle = BackgroundChat(sessionIDs: ["w1"], durableSessionID: "w1", title: "Fix it",
                                  dashboardID: dashboard, profile: state.runtimeOnScreen.activeProfile,
                                  isBotChat: false, state: ChatState())
        state.workBeside = WorkBesideChat(ids: ["w1"], owner: nil, botProfile: "carl", item: item,
                                          farDashboardID: nil, isOpening: false)
        state.backgroundChats = BackgroundChat.adding(idle, to: [], keeping: state.keptChatIDs)
        state.closeKeptChats()
        XCTAssertNil(state.workBeside, "A switch closes it with the pane and the windows")
        XCTAssertTrue(state.backgroundChats.isEmpty, "An idle copy is let go")

        // Its copy gone (opened in the chat's own column, deleted): the
        // panel goes back to the list.
        state.workBeside = WorkBesideChat(ids: ["w1"], owner: nil, botProfile: "carl", item: item,
                                          farDashboardID: nil, isOpening: false)
        state.closeBesideChatWithoutItsChat()
        XCTAssertNil(state.workBeside)
        // Still opening, it waits for its resume.
        state.workBeside = WorkBesideChat(ids: ["w1"], owner: nil, botProfile: "carl", item: item,
                                          farDashboardID: nil, isOpening: true)
        state.closeBesideChatWithoutItsChat()
        XCTAssertNotNil(state.workBeside)
    }

    /// A bot's film chat in Studio's Room (Eric 2026-12-19) is followed as
    /// the Work panel's workstream is: kept with no reply running, live from
    /// its events, let go when the Room goes unless a reply still runs,
    /// closed with the other kept chats on a switch, and given up once its
    /// copy is gone.
    func testAFilmChatInStudiosRoomIsKeptLikeTheWorkPanelsWorkstream() throws {
        let (state, _, dashboard) = makeAppState()
        state.isConnected = true
        let profile = state.runtimeOnScreen.activeProfile
        func room(_ ids: Set<String>, opening: Bool = false) -> StudioRoomChat {
            StudioRoomChat(ids: ids, session: "f1", profile: profile, title: "Duel · Studio",
                           dashboardID: dashboard, isOpening: opening)
        }
        let copy = BackgroundChat(sessionIDs: ["f1", "rt-f1"], durableSessionID: "f1", title: "Duel · Studio",
                                  dashboardID: dashboard, profile: profile, isBotChat: false, state: ChatState())
        state.studioRoom = room(copy.sessionIDs)
        state.backgroundChats = BackgroundChat.adding(copy, to: [], keeping: state.keptChatIDs)
        XCTAssertEqual(state.keptChatIDs, ["f1", "rt-f1"])
        XCTAssertNotNil(state.studioRoomChat)
        XCTAssertTrue(state.isKeptChat(copy))
        // A window or the pane letting the same chat go leaves the Room's copy.
        state.letGoOfIdleFollowedChat(answering: copy.sessionIDs, dashboardID: dashboard, profile: profile)
        XCTAssertNotNil(state.studioRoomChat)
        XCTAssertTrue(state.applyBackgroundChatEvent(.sessionBusy(sessionId: "rt-f1", busy: true)))
        XCTAssertEqual(state.studioRoomChat?.isRunning, true, "Its turns reach the copy the Room draws")

        state.closeStudioRoomChat()
        XCTAssertNil(state.studioRoom)
        XCTAssertEqual(state.backgroundChats.count, 1, "A reply still coming is followed as any left chat's")
        state.stopFollowingChats(dashboardID: nil)
        state.backgroundChats = []

        let idle = BackgroundChat(sessionIDs: ["f1"], durableSessionID: "f1", title: "Duel · Studio",
                                  dashboardID: dashboard, profile: profile, isBotChat: false, state: ChatState())
        state.studioRoom = room(["f1"])
        state.backgroundChats = BackgroundChat.adding(idle, to: [], keeping: state.keptChatIDs)
        state.closeKeptChats()
        XCTAssertNil(state.studioRoom, "A switch closes it with the pane and the windows")
        XCTAssertTrue(state.backgroundChats.isEmpty, "An idle copy is let go")

        // A copy a window still shows stays when the Room lets it go.
        state.windowChatIDs = [["f1"]]
        state.studioRoom = room(["f1"])
        state.backgroundChats = BackgroundChat.adding(idle, to: [], keeping: state.keptChatIDs)
        state.closeStudioRoomChat()
        XCTAssertNil(state.studioRoom)
        XCTAssertEqual(state.backgroundChats.count, 1, "The window still draws it")
        state.windowChatIDs = []
        state.backgroundChats = []

        // Its copy gone (opened in Conduit's chats, deleted): the Room offers it again.
        state.studioRoom = room(["f1"])
        state.closeBesideChatWithoutItsChat()
        XCTAssertNil(state.studioRoom)
        // Still opening, it waits for its resume.
        state.studioRoom = room(["f1"], opening: true)
        state.closeBesideChatWithoutItsChat()
        XCTAssertNotNil(state.studioRoom)
    }

    /// A message another device sent to the film chat reaches the Room's copy
    /// too while that chat is also the one on screen (#5023): the copy follows
    /// the same turn's replies, so it must hold the turn's user row as well.
    @MainActor
    func testAnotherDevicesMessageReachesTheRoomsCopyWhileItsChatIsAlsoOnScreen() throws {
        let (state, _, dashboard) = makeAppState()
        let profile = state.runtimeOnScreen.activeProfile
        let copy = BackgroundChat(sessionIDs: ["f1", "rt-f1"], durableSessionID: "f1", title: "Duel · Studio",
                                  dashboardID: dashboard, profile: profile, isBotChat: false, state: ChatState())
        state.studioRoom = StudioRoomChat(ids: copy.sessionIDs, session: "f1", profile: profile, title: "Duel · Studio",
                                          dashboardID: dashboard, isOpening: false)
        state.backgroundChats = BackgroundChat.adding(copy, to: [], keeping: state.keptChatIDs)
        state.setActiveSessionState(id: "f1")
        XCTAssertTrue(state.eventBelongsToActiveSession("f1"), "the film chat is the chat on screen")

        state.handleStreamEvent(.userMessage(sessionId: "f1", rowId: 12, text: "From my laptop", origin: nil))
        let mirrored = try XCTUnwrap(copy.state.messages.last)
        XCTAssertEqual(mirrored.role, .user)
        XCTAssertEqual(mirrored.content, "From my laptop")
        XCTAssertEqual(mirrored.rowId, 12)
        // The same announcement again is the row already shown, never a second one.
        state.handleStreamEvent(.userMessage(sessionId: "f1", rowId: 12, text: "From my laptop", origin: nil))
        XCTAssertEqual(copy.state.messages.filter { $0.rowId == 12 }.count, 1)
        // And the reply of that turn still reaches the copy beside its user row.
        state.handleStreamEvent(.messageStart(sessionId: "f1"))
        XCTAssertTrue(copy.isRunning)
        state.handleStreamEvent(.messageDelta(sessionId: "f1", text: "Got"))
        state.handleStreamEvent(.messageComplete(sessionId: "f1", messageId: "r1", content: "Got it.", reasoning: nil))
        XCTAssertEqual(copy.state.messages.map(\.role), [.user, .assistant])
        XCTAssertEqual(copy.state.messages.map(\.content), ["From my laptop", "Got it."])
    }

    func testOnScreenKeptCopyStartsOneStoredPromptReadAndEndsItWithTheTurn() throws {
        let (state, _, dashboard) = makeAppState()
        state.setActiveSessionState(id: "film")
        let copy = BackgroundChat(sessionIDs: ["film"], durableSessionID: "film", title: "Film",
                                  dashboardID: dashboard, profile: state.activeProfile, isBotChat: false, state: ChatState())
        state.besideChatIDs = copy.sessionIDs
        state.backgroundChats = [copy]
        let key = ObjectIdentifier(copy.state)
        // No user.message. The screen still consumes the event after the kept copy sees it.
        XCTAssertFalse(state.applyBackgroundChatEvent(.messageStart(sessionId: "film")))
        let read = try XCTUnwrap(state.keptTurnElsewhereReads[key])
        XCTAssertTrue(copy.state.keptTurnElsewhereMessageMissing)
        XCTAssertFalse(state.applyBackgroundChatEvent(.messageStart(sessionId: "film")))
        XCTAssertEqual(state.keptTurnElsewhereReads[key], read)
        XCTAssertFalse(state.applyBackgroundChatEvent(.messageInterrupted(sessionId: "film")))
        XCTAssertNil(state.keptTurnElsewhereReads[key])
    }

    /// The Room's open says why it can't show a chat, and shows a copy
    /// already followed as it is (DeepSeek on #5022).
    func testTheRoomsOpenSaysWhyAndAdoptsACopyAlreadyFollowed() async throws {
        let (state, store, dashboard) = makeAppState()
        let profile = state.runtimeOnScreen.activeProfile
        let gone = AppLocalization.string("That chat is no longer available.")
        let offline = AppLocalization.string(
            "Conduit isn't connected to Hermes right now. It reconnects on its own, so try again in a moment."
        )
        let elsewhere = await state.openStudioRoomChat(session: "f1", profile: profile, title: "Duel", dashboardID: UUID())
        XCTAssertEqual(elsewhere, gone, "A film read on another dashboard isn't this one's")
        let disconnected = await state.openStudioRoomChat(session: "f1", profile: profile, title: "Duel", dashboardID: dashboard)
        XCTAssertEqual(disconnected, offline)
        XCTAssertNil(state.studioRoom)
        XCTAssertNil(state.studioRoomRequest)
        // A profile the saved list doesn't name yet is read for first; a
        // list that can't be read says nothing about it.
        let unlisted = "not-\(profile)"
        XCTAssertFalse(state.profiles.contains(unlisted))
        let unread = await state.openStudioRoomChat(session: "f1", profile: unlisted, title: "Duel", dashboardID: dashboard)
        XCTAssertEqual(unread, offline, "Not \"no longer available\" while the list can't be read")
        XCTAssertEqual(state.runtimeOnScreen.activeProfile, profile)

        state.isConnected = true
        let rows = ChatState()
        rows.messages = [ChatMessage(id: "a1", role: .assistant, content: "Done", timestamp: "1")]
        let copy = BackgroundChat(sessionIDs: ["f1", "rt-f1"], durableSessionID: "f1", title: "Duel",
                                  dashboardID: dashboard, profile: profile, isBotChat: false, state: rows)
        state.backgroundChats = [copy]
        let adopted = await state.openStudioRoomChat(session: "f1", profile: profile, title: "Duel", dashboardID: dashboard)
        XCTAssertNil(adopted)
        XCTAssertEqual(store.loadTranscript("f1", dashboardID: dashboard, profile: profile)?.messages.map(\.id), ["a1"],
                       "Saved as it opens")
        XCTAssertEqual(state.studioRoom?.ids, ["f1", "rt-f1"])
        XCTAssertEqual(state.studioRoom?.isOpening, false)
        XCTAssertNotNil(state.studioRoomChat)
        let shown = state.studioRoom
        let again = await state.openStudioRoomChat(session: "f1", profile: profile, title: "Duel", dashboardID: dashboard)
        XCTAssertNil(again)
        XCTAssertEqual(state.studioRoom, shown, "The one shown stays as it is")
        // A page that comes to the chat shown holds it with the others, and
        // the open's task changes no hold.
        let tab = UUID(), cover = UUID()
        state.studioRoomOwners = [tab]
        _ = await state.showStudioRoomChat(session: "f1", profile: profile, title: "Duel",
                                           dashboardID: dashboard, owner: cover)
        XCTAssertEqual(state.studioRoomOwners, [tab, cover])
        state.closeStudioRoomChat(ownedBy: cover)
        XCTAssertEqual(state.studioRoom, shown, "The tab's Room still shows it")
        // With another open waiting to replace it, the page holds what comes next alone.
        state.studioRoomOwners = [tab]
        state.studioRoomOpenTask = StudioRoomOpenTask(session: "f2", profile: profile, dashboardID: dashboard,
                                                      task: Task { () -> String? in nil })
        _ = await state.showStudioRoomChat(session: "f1", profile: profile, title: "Duel",
                                           dashboardID: dashboard, owner: cover)
        XCTAssertEqual(state.studioRoomOwners, [cover])
        XCTAssertNil(state.studioRoomOpenTask)
        state.closeStudioRoomChat()
        XCTAssertNil(state.studioRoom)
        XCTAssertTrue(state.backgroundChats.isEmpty, "Left idle, the copy is let go")
    }

    /// While its open runs, the Room draws the chat's saved copy, which
    /// acts on nothing; the copy it follows is saved as it's left, for the
    /// next open to draw (Eric 2026-12-24: "still pretty laggy").
    func testTheRoomDrawsTheSavedCopyWhileItOpensAndSavesTheOneItLeaves() async throws {
        let (state, store, dashboard) = makeAppState()
        state.isConnected = true
        let profile = state.runtimeOnScreen.activeProfile
        let followed = ChatState()
        followed.messages = [ChatMessage(id: "u1", role: .user, content: "Cut the intro", timestamp: "1"),
                             ChatMessage(id: "a1", role: .assistant, content: "Done", timestamp: "2")]
        let copy = BackgroundChat(sessionIDs: ["f1", "rt-f1"], durableSessionID: "f1", title: "Duel",
                                  dashboardID: dashboard, profile: profile, isBotChat: false, state: followed)
        state.backgroundChats = [copy]
        state.studioRoom = StudioRoomChat(ids: copy.sessionIDs, session: "f1", profile: profile, title: "Duel",
                                          dashboardID: dashboard, isOpening: false, savedRows: 0)
        // Studio over Studio's tab, both Rooms on the same chat: a page
        // that never showed it, then one of the two, leaving leaves it;
        // the last one's leaving closes it.
        let tab = UUID(), cover = UUID()
        state.studioRoomOwners = [tab, cover]
        state.closeStudioRoomChat(ownedBy: UUID())
        XCTAssertNotNil(state.studioRoomChat)
        state.closeStudioRoomChat(ownedBy: cover)
        XCTAssertNotNil(state.studioRoomChat, "The tab's Room still shows it")
        state.closeStudioRoomChat(ownedBy: tab)
        XCTAssertNil(state.studioRoom)
        XCTAssertTrue(state.backgroundChats.isEmpty, "An idle copy is let go")
        XCTAssertEqual(store.loadTranscript("f1", dashboardID: dashboard, profile: profile)?.messages.map(\.id), ["u1", "a1"],
                       "Saved as it was left")

        // A shorter copy (a long chat's compact resume) leaves the saved one be.
        let shorter = ChatState()
        shorter.messages = [ChatMessage(id: "a1", role: .assistant, content: "Done", timestamp: "2")]
        state.backgroundChats = [BackgroundChat(sessionIDs: ["f1"], durableSessionID: "f1", title: "Duel",
                                                dashboardID: dashboard, profile: profile, isBotChat: false, state: shorter)]
        state.studioRoom = StudioRoomChat(ids: ["f1"], session: "f1", profile: profile, title: "Duel",
                                          dashboardID: dashboard, isOpening: false, savedRows: 2)
        state.closeStudioRoomChat()
        XCTAssertEqual(store.loadTranscript("f1", dashboardID: dashboard, profile: profile)?.messages.count, 2)
        state.backgroundChats = []

        let request = UUID()
        state.studioRoomRequest = request
        state.studioRoomOpening = StudioRoomOpening(request: request, session: "f1", profile: profile, dashboardID: dashboard)
        XCTAssertNotNil(state.studioRoomOpening(for: "f1"))
        XCTAssertNil(state.studioRoomOpening(for: "f1")?.saved, "A spinner until the copy is read")
        state.showSavedStudioRoomCopy(session: "f1", profile: profile, title: "Duel", dashboardID: dashboard, request: request)
        let saved = try XCTUnwrap(state.studioRoomOpening(for: "f1")?.saved)
        XCTAssertEqual(saved.rows.map(\.id), ["u1", "a1"])
        XCTAssertEqual(state.studioRoomOpening?.savedRows, 2, "The floor a later save keeps to")
        XCTAssertNil(state.studioRoomOpening(for: "f2"), "Another agent's chat isn't this open's")
        XCTAssertFalse(state.backgroundChats.contains { $0.answers(to: "f1") }, "Drawn only, not followed")
        // The Room coming back while it runs (its own open's task already
        // gone) carries on with this open; another profile's chat is another.
        let page = UUID()
        let back = await state.openStudioRoomChat(session: "f1", profile: profile, title: "Duel",
                                                  dashboardID: dashboard, owner: page)
        XCTAssertNil(back)
        XCTAssertEqual(state.studioRoomOpening?.request, request, "The open under way carries on")
        XCTAssertNotNil(state.studioRoomOpening?.saved)
        XCTAssertTrue(state.studioRoomOwners.contains(page))
        // Delete Saved Chats takes the copy drawn, and the floor, with it.
        state.deleteSavedChats()
        XCTAssertNotNil(state.studioRoomOpening(for: "f1"), "The open still runs")
        XCTAssertNil(state.studioRoomOpening?.saved)
        XCTAssertNil(state.studioRoomOpening?.savedRows)
        state.closeStudioRoomChat()
        XCTAssertNil(state.studioRoomOpening)

        // A read that answers once another open took over draws nothing.
        let newer = UUID()
        state.studioRoomRequest = newer
        state.studioRoomOpening = StudioRoomOpening(request: newer, session: "f1", profile: profile, dashboardID: dashboard)
        state.showSavedStudioRoomCopy(session: "f1", profile: profile, title: "Duel", dashboardID: dashboard, request: request)
        let kept = try XCTUnwrap(state.studioRoomOpening, "The newer open stays")
        XCTAssertEqual(kept.request, newer)
        XCTAssertEqual(state.studioRoomRequest, newer)
        XCTAssertNil(kept.saved)
        XCTAssertNil(kept.savedRows)
        state.closeStudioRoomChat()

        // A read that answers once Hermes sent the chat sets the floor of
        // the chat shown and saves it (none was left by Delete Saved Chats).
        let late = UUID()
        state.studioRoomRequest = late
        state.backgroundChats = [BackgroundChat(sessionIDs: ["f1"], durableSessionID: "f1", title: "Duel",
                                                dashboardID: dashboard, profile: profile, isBotChat: false, state: followed)]
        state.studioRoom = StudioRoomChat(ids: ["f1"], session: "f1", profile: profile, title: "Duel",
                                          dashboardID: dashboard, isOpening: false)
        XCTAssertNil(store.loadTranscript("f1", dashboardID: dashboard, profile: profile))
        state.showSavedStudioRoomCopy(session: "f1", profile: profile, title: "Duel", dashboardID: dashboard, request: late)
        XCTAssertEqual(state.studioRoom?.savedRows, 0)
        XCTAssertEqual(store.loadTranscript("f1", dashboardID: dashboard, profile: profile)?.messages.map(\.id), ["u1", "a1"])
        XCTAssertNil(state.studioRoomOpening, "No stand-in comes back")
        state.closeStudioRoomChat()

        // A Room back while the open's own task runs waits on that task and
        // gets its answer, why it couldn't open included.
        let why = "Couldn't open that chat. Try again."
        state.studioRoomOpenTask = StudioRoomOpenTask(session: "f1", profile: profile, dashboardID: dashboard,
                                                      task: Task { () -> String? in why })
        let answer = await state.showStudioRoomChat(session: "f1", profile: profile, title: "Duel",
                                                    dashboardID: dashboard, owner: page)
        XCTAssertEqual(answer, why)
        XCTAssertTrue(state.studioRoomOwners.contains(page))
        state.closeStudioRoomChat()
        XCTAssertNil(state.studioRoomOpenTask)

        // An open that fails takes its copy down with it.
        state.isConnected = false
        let failed = await state.openStudioRoomChat(session: "f1", profile: profile, title: "Duel", dashboardID: dashboard)
        XCTAssertNotNil(failed)
        XCTAssertNil(state.studioRoomOpening)
    }

    /// A saved copy's read that Delete Saved Chats overtakes sets no floor,
    /// so the Room's chat saves no copy back (GLM on #5343).
    func testTheRoomsReadOvertakenByDeleteSavedChatsSetsNoFloor() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("OfflineChatCacheTests-\(UUID().uuidString)", isDirectory: true)
        let reader = OfflineChatCacheStore(directory: directory, writesAsynchronously: true)
        addTeardownBlock {
            reader.waitForPendingWrites()
            try? FileManager.default.removeItem(at: directory)
        }
        let (state, _, dashboard) = makeAppState(store: reader)
        let profile = state.runtimeOnScreen.activeProfile
        // Written by another store, so the reader reads it off disk.
        OfflineChatCacheStore(directory: directory, writesAsynchronously: false).record(
            dashboardID: dashboard, profile: profile, sessionID: "f1", identities: ["f1"], title: "Duel",
            messages: [ChatMessage(id: "u1", role: .user, content: "Cut the intro", timestamp: "1")], sessions: []
        )
        let request = UUID()
        state.studioRoomRequest = request
        state.studioRoomOpening = StudioRoomOpening(request: request, session: "f1", profile: profile, dashboardID: dashboard)
        reader.readAnswersHeldForTesting = []
        state.showSavedStudioRoomCopy(session: "f1", profile: profile, title: "Duel", dashboardID: dashboard, request: request)
        let deadline = Date().addingTimeInterval(5)
        while reader.readAnswersHeldForTesting?.isEmpty != false, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(reader.readAnswersHeldForTesting?.count, 1, "The read is held before it answers")
        state.deleteSavedChats()
        let held = reader.readAnswersHeldForTesting ?? []
        reader.readAnswersHeldForTesting = nil
        held.forEach { $0() }
        XCTAssertNotNil(state.studioRoomOpening(for: "f1"), "The open still runs")
        XCTAssertNil(state.studioRoomOpening?.saved)
        XCTAssertNil(state.studioRoomOpening?.savedRows, "No floor that would save a copy back")
        state.closeStudioRoomChat()
    }

    /// A chat window (or the pane) whose copy the Work panel adopted closes:
    /// the copy stays followed for the panel, which never sits on its
    /// opening spinner; Back then lets it go (Yelan audit, issue 3815).
    func testClosingAWindowKeepsTheCopyTheWorkPanelAdopted() throws {
        let (state, _, dashboard) = makeAppState()
        state.isConnected = true
        let item = try XCTUnwrap(BotWorkItem(row: ["ref": "W1", "kind": "workstream", "session_id": "w1", "title": "Fix it"]))
        let copy = BackgroundChat(sessionIDs: ["w1", "rt-w1"], durableSessionID: "w1", title: "Fix it",
                                  dashboardID: dashboard, profile: state.runtimeOnScreen.activeProfile,
                                  isBotChat: false, state: ChatState())
        state.windowChatIDs = [copy.sessionIDs]
        state.workBeside = WorkBesideChat(ids: copy.sessionIDs, owner: nil, botProfile: "carl", item: item,
                                          farDashboardID: nil, isOpening: false)
        state.backgroundChats = BackgroundChat.adding(copy, to: [], keeping: state.keptChatIDs)

        state.closeChatWindow("w1")
        XCTAssertTrue(state.windowChatIDs.isEmpty)
        XCTAssertNotNil(state.workBeside)
        XCTAssertNotNil(state.workBesideChat, "The panel still draws the copy, not an opening spinner")

        state.besideChatIDs = copy.sessionIDs
        state.closeBesideChat()
        XCTAssertNotNil(state.workBesideChat, "The pane closing doesn't take it either")

        state.closeWorkBeside()
        XCTAssertTrue(state.backgroundChats.isEmpty, "Back lets the idle copy go")
    }

    /// Where its bot isn't the profile on screen here, a workstream tapped
    /// in the Work panel opens as before, in the chat's own column.
    func testAWorkstreamOffTheProfileOnScreenOpensInTheChatsColumn() throws {
        let (state, _, _) = makeAppState()
        state.isConnected = true
        let item = try XCTUnwrap(BotWorkItem(row: ["ref": "W1", "kind": "workstream", "session_id": "w1", "title": "Fix it"]))
        state.openWorkstreamBeside(item, profile: "not-\(state.runtimeOnScreen.activeProfile)")
        XCTAssertNil(state.workBeside)
        state.isConnected = false
        state.openWorkstreamBeside(item, profile: state.runtimeOnScreen.activeProfile)
        XCTAssertNil(state.workBeside, "Disconnected, nothing can follow it")
    }

    /// The same workstream id tapped from another dashboard is another
    /// workstream: it opens rather than reading as the one already shown.
    func testTheSameWorkstreamIDFromAnotherDashboardOpensInThePanel() throws {
        let (state, _, _) = makeAppState()
        state.isConnected = true
        let profile = state.runtimeOnScreen.activeProfile
        let item = try XCTUnwrap(BotWorkItem(row: ["ref": "W1", "kind": "workstream", "session_id": "w1", "title": "Fix it"]))
        state.workBeside = WorkBesideChat(ids: ["w1"], owner: nil, botProfile: profile, item: item,
                                          farDashboardID: UUID(), isOpening: false)
        state.openWorkstreamBeside(item, profile: profile)
        XCTAssertNil(state.workBeside?.farDashboardID, "The one on this dashboard opens in its place")
        XCTAssertEqual(state.workBeside?.isOpening, true)
        state.closeWorkBeside()
    }

    /// A followed copy resumed mid-reply starts from the words already
    /// written, so its next deltas carry on from them.
    func testAFollowedCopyResumedMidReplyKeepsTheWordsSoFar() {
        let (state, _, _) = makeAppState()
        let live = SessionResumeResult(
            sessionId: "rt-w1", messages: [ChatMessage(id: "u1", role: .user, content: "Go", timestamp: "1")],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(true)], inflight: .object(["assistant": .string("Hello")])))
        let copy = state.followedChatState(from: live)
        XCTAssertEqual(copy.turnState, .running)
        XCTAssertEqual(copy.streamingBuffer, "Hello")
        let idle = SessionResumeResult(sessionId: "rt-w1", messages: [], snapshot: SessionRuntimeSnapshot(object: [:]))
        XCTAssertEqual(state.followedChatState(from: idle).streamingBuffer, "")
        // No running state but words in flight: a reply still being written.
        let unsaid = SessionResumeResult(sessionId: "rt-w1", messages: [],
                                         snapshot: SessionRuntimeSnapshot(object: [:], inflight: .object(["assistant": .string("Hi")])))
        XCTAssertEqual(state.followedChatState(from: unsaid).turnState, .running)
    }

    /// The Work panel's waiting line follows its bot's work list: answered
    /// or gone from the list, the workstream waits on nothing.
    func testTheWorkPanelsWaitingLineFollowsTheWorkList() throws {
        let (state, _, _) = makeAppState()
        let item = try XCTUnwrap(BotWorkItem(row: ["ref": "W1", "kind": "workstream", "status": "needs_you",
                                                   "session_id": "w1", "title": "Sign in"]))
        XCTAssertTrue(item.needsYou)
        state.workBeside = WorkBesideChat(ids: ["w1"], owner: nil, botProfile: "carl", item: item,
                                          farDashboardID: nil, isOpening: false)
        let work = BotWorkStore()
        func list(_ rows: [[String: Any]]) throws -> BotWorkSnapshot {
            try XCTUnwrap(BotWorkSnapshot(response: ["ok": true, "policy": "open", "work": rows], profile: "carl"))
        }
        work.set(try list([["ref": "W1", "kind": "workstream", "status": "needs_you", "session_id": "w1", "title": "Sign in"]]))
        XCTAssertTrue(state.workBesideWaitsOnUser(in: work))
        work.set(try list([["ref": "W1", "kind": "workstream", "status": "running", "session_id": "w1", "title": "Sign in"]]))
        XCTAssertFalse(state.workBesideWaitsOnUser(in: work), "Answered, the line goes")
        XCTAssertEqual(state.workBesideItem(in: work)?.status, "running")
        work.set(try list([]))
        XCTAssertFalse(state.workBesideWaitsOnUser(in: work), "Gone from the list, it waits on nothing")
        XCTAssertEqual(state.workBesideItem(in: work)?.ref, "W1", "The panel keeps the one it opened as")
        state.workBeside = nil
    }

    func testClosingThePaneKeepsFollowingOnlyAReplyStillComing() {
        let (state, _, _) = makeAppState()
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        state.turnState = .idle
        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "b")
        state.messages = [ChatMessage(id: "u2", role: .user, content: "Hello", timestamp: "2")]
        XCTAssertNotNil(state.besideChat)
        state.closeBesideChat()
        XCTAssertNil(state.besideChatIDs)
        XCTAssertTrue(state.backgroundChats.isEmpty)

        state.turnState = .running
        state.besideChatIDs = ["b"]
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        state.turnState = .idle
        XCTAssertEqual(state.besideChat?.isRunning, true)
        state.closeBesideChat()
        XCTAssertEqual(state.backgroundChats.count, 1, "Its reply is followed as any left chat's")

        // A turn Hermes reports starting in an idle pane's chat, before
        // any word of it, is a reply still coming.
        state.setActiveSessionState(id: "b")
        state.messages = [ChatMessage(id: "u2", role: .user, content: "Hello", timestamp: "2")]
        state.releaseFollowedChat(answering: ["b"])
        state.besideChatIDs = ["b"]
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        XCTAssertEqual(state.besideChat?.isRunning, false)
        XCTAssertTrue(state.applyBackgroundChatEvent(.sessionBusy(sessionId: "b", busy: true)))
        XCTAssertEqual(state.besideChat?.isRunning, true)
        state.closeBesideChat()
        XCTAssertEqual(state.backgroundChats.count, 1)
        state.stopFollowingChats(dashboardID: nil)

        // Disconnected, the chat being left isn't followed: no pane.
        state.isConnected = false
        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "c")
        XCTAssertNil(state.besideChatIDs)
    }

    /// A followed chat of another dashboard is let go on its next event,
    /// which reaches neither the chat on screen nor a saved copy.
    func testAnotherDashboardsFollowedChatIsLetGoOnItsNextEvent() {
        let store = makeStore()
        let (state, _, dashboard) = makeAppState(store: store)
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Tell me a story", timestamp: "1")]
        state.turnState = .running
        state.handleStreamEvent(.messageDelta(sessionId: "a", text: "Once upon"))
        state.setActiveSessionState(id: "b")
        state.messages = []
        state.clearStreamingText()
        state.turnState = .idle
        XCTAssertEqual(state.backgroundChats.count, 1)

        state.savedDashboardRegistry.activeDashboardID = UUID()
        XCTAssertFalse(state.applyBackgroundChatEvent(.messageDelta(sessionId: "a", text: " a time")))
        XCTAssertTrue(state.backgroundChats.isEmpty)
        XCTAssertFalse(state.applyBackgroundChatEvent(.messageComplete(sessionId: "a", messageId: "r1", content: "Once upon a time.", reasoning: nil)))
        store.waitForPendingWrites()
        XCTAssertNotEqual(store.loadTranscript("a", dashboardID: dashboard, profile: state.activeProfile)?.messages.last?.content,
                          "Once upon a time.", "The reply's end saves nothing once it's let go")

        // The same for one whose id is the chat on screen's (one host saved
        // as two dashboards): let go, and the screen still takes the event.
        state.savedDashboardRegistry.activeDashboardID = dashboard
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u2", role: .user, content: "Again", timestamp: "2")]
        state.turnState = .running
        state.handleStreamEvent(.messageDelta(sessionId: "a", text: "Twice"))
        state.setActiveSessionState(id: "b")
        state.messages = []
        state.clearStreamingText()
        state.turnState = .idle
        XCTAssertEqual(state.backgroundChats.count, 1)
        state.savedDashboardRegistry.activeDashboardID = UUID()
        state.setActiveSessionState(id: "a")
        state.messages = []
        state.clearStreamingText()
        state.handleStreamEvent(.messageDelta(sessionId: "a", text: " more"))
        XCTAssertTrue(state.backgroundChats.isEmpty)
        XCTAssertEqual(state.shownChat.streamingBuffer, " more", "The screen still takes the event")
    }

    /// A chat left while its finished reply's last words still drain on
    /// screen: the reply settles in the left chat's rows and is saved.
    func testAChatLeftWhileItsReplyDrainsSavesTheFinalReply() throws {
        let store = makeStore()
        let (state, _, dashboard) = makeAppState(store: store)
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Tell me a story", timestamp: "1")]
        state.turnState = .running
        state.handleStreamEvent(.messageDelta(sessionId: "a", text: "Once upon"))
        state.handleStreamEvent(.messageComplete(sessionId: "a", messageId: "r1", content: "Once upon a time.", reasoning: nil))

        state.setActiveSessionState(id: "b")
        let left = try XCTUnwrap(state.followedChat(answering: ["a"]))
        XCTAssertFalse(left.isRunning)
        XCTAssertEqual(left.rows.map(\.content), ["Tell me a story", "Once upon a time."])
        store.waitForPendingWrites()
        XCTAssertEqual(store.loadTranscript("a", dashboardID: dashboard, profile: state.activeProfile)?.messages.last?.content,
                       "Once upon a time.")
    }

    /// New Chat follows the chat on screen at the tap; a reply that ends
    /// before the create's adoption reaches the copy through the on-screen
    /// branch, which leaves the save to the screen. Leaving the chat keeps
    /// that copy and saves it (issue 2523's follow-up).
    func testAReplyEndingBeforeNewChatsAdoptionIsSavedFromTheFollowedCopy() throws {
        let store = makeStore()
        let (state, _, dashboard) = makeAppState(store: store)
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Tell me a story", timestamp: "1")]
        state.turnState = .running
        state.handleStreamEvent(.messageDelta(sessionId: "a", text: "Once upon"))
        state.newChatRunFollowedIDs = try XCTUnwrap(state.followChatBeingLeft(turnWasRunning: true))
        state.handleStreamEvent(.messageComplete(sessionId: "a", messageId: "r1", content: "Once upon a time.", reasoning: nil))
        let settled = try XCTUnwrap(state.followedChat(answering: ["a"]))
        XCTAssertFalse(settled.isRunning)

        // The create's adoption, while its New Chat is under way.
        state.newSessionCreationsInFlight += 1
        state.setActiveSessionState(id: "b")
        state.newSessionCreationsInFlight -= 1
        state.newChatRunFollowedIDs = nil
        XCTAssertEqual(state.backgroundChats.count, 1, "The adoption keeps the one follow")
        store.waitForPendingWrites()
        XCTAssertEqual(store.loadTranscript("a", dashboardID: dashboard, profile: state.activeProfile)?.messages.last?.content,
                       "Once upon a time.")
    }

    /// Issue 2617 (#2645's review, issue 2655): a copy followed before the
    /// New Chat run under way whose reply ends during its create isn't
    /// saved, so it never replaces the fuller saved copy; once no create is
    /// under way, its reply's end saves it as before.
    func testACopyFollowedBeforeANewChatRunIsNotSavedDuringItsCreate() throws {
        let store = makeStore()
        let (state, _, dashboard) = makeAppState(store: store)
        state.sessions = [session("a"), session("b"), session("k")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Tell me a story", timestamp: "1")]
        state.turnState = .running
        state.handleStreamEvent(.messageDelta(sessionId: "a", text: "Once upon"))
        state.setActiveSessionState(id: "b")
        state.messages = []
        state.clearStreamingText()
        state.turnState = .idle

        state.newSessionCreationsInFlight += 1
        state.newChatRunFollowedIDs = ["k"]
        XCTAssertTrue(state.predatesNewChatRun(try XCTUnwrap(state.followedChat(answering: ["a"]))))
        state.handleStreamEvent(.messageComplete(sessionId: "a", messageId: "r1", content: "Once upon a time.", reasoning: nil))
        store.waitForPendingWrites()
        XCTAssertNotEqual(store.loadTranscript("a", dashboardID: dashboard, profile: state.activeProfile)?.messages.last?.content,
                          "Once upon a time.", "the pre-run copy isn't saved during the create")
        XCTAssertEqual(state.followedChat(answering: ["a"])?.rows.last?.content, "Once upon a time.", "…though it takes the reply")

        // The run's own copy is saved as before.
        state.newChatRunFollowedIDs = ["a"]
        XCTAssertFalse(state.predatesNewChatRun(try XCTUnwrap(state.followedChat(answering: ["a"]))))
        state.newSessionCreationsInFlight -= 1
        state.newChatRunFollowedIDs = nil
        XCTAssertFalse(state.predatesNewChatRun(try XCTUnwrap(state.followedChat(answering: ["a"]))))
    }

    /// Issue 2617: a chat left during another chat's New Chat, whose copy
    /// was followed before that run, takes a fresh copy of the screen: the
    /// old one never took the rows its later open showed.
    func testAChatFollowedBeforeAnotherChatsNewChatIsCopiedAfresh() throws {
        let (state, _, _) = makeAppState()
        state.sessions = [session("a"), session("b"), session("k")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Tell me a story", timestamp: "1")]
        state.turnState = .running
        state.handleStreamEvent(.messageDelta(sessionId: "a", text: "Once upon"))
        state.setActiveSessionState(id: "b")
        state.messages = []
        state.clearStreamingText()
        state.turnState = .idle
        XCTAssertEqual(state.followedChat(answering: ["a"])?.rows.count, 2)

        // Opened again, with older rows its open brought, while chat k's
        // New Chat is under way (it followed k, not a).
        state.setActiveSessionState(id: "a")
        state.messages = [
            ChatMessage(id: "u0", role: .user, content: "Earlier", timestamp: "0"),
            ChatMessage(id: "u1", role: .user, content: "Tell me a story", timestamp: "1"),
        ]
        state.turnState = .running
        state.handleStreamEvent(.messageDelta(sessionId: "a", text: "Once upon"))
        state.newSessionCreationsInFlight += 1
        state.newChatRunFollowedIDs = ["k"]
        state.setActiveSessionState(id: "b")
        state.newSessionCreationsInFlight -= 1
        state.newChatRunFollowedIDs = nil
        XCTAssertEqual(state.followedChat(answering: ["a"])?.rows.first?.content, "Earlier", "a fresh copy of the screen")
    }

    /// Issues 2602 and 2603: a followed copy answers to its own chat's ids.
    /// A row that only borrows its id, or an alias another row owns, never
    /// redirects its save, and an id it was left with that Hermes binds to
    /// another chat reaches that chat's copy, not this one.
    func testAFollowedChatAnswersOnlyToItsOwnChatsIDs() throws {
        let store = makeStore()
        let (state, _, dashboard) = makeAppState(store: store)
        var borrower = session("p")
        borrower.alternateIds = ["a"]
        var own = session("a")
        own.alternateIds = ["rt-a", "b"]
        state.sessions = [borrower, own, session("b"), session("c")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Tell me a story", timestamp: "1")]
        state.turnState = .running
        state.handleStreamEvent(.messageDelta(sessionId: "a", text: "Once upon"))
        state.setActiveSessionState(id: "c")
        state.messages = []
        state.clearStreamingText()
        state.turnState = .idle

        let left = try XCTUnwrap(state.followedChat(answering: ["a"]))
        XCTAssertEqual(left.durableSessionID, "a", "its own row, not the one listed first that borrows its id")
        XCTAssertEqual(left.sessionIDs, ["a", "rt-a"], "not chat b's id, which its row carries")

        state.conversationIdentityIndex.recordAuthoritative(runtimeID: "rt-a", durableID: "b", profile: state.activeProfile, source: .resume)
        XCTAssertFalse(state.applyBackgroundChatEvent(.messageDelta(sessionId: "rt-a", text: " Not ours")))
        XCTAssertEqual(state.backgroundChats.first?.rows.last?.content, "Once upon")

        state.handleStreamEvent(.messageComplete(sessionId: "a", messageId: "r1", content: "Once upon a time.", reasoning: nil))
        store.waitForPendingWrites()
        XCTAssertEqual(store.loadTranscript("a", dashboardID: dashboard, profile: state.activeProfile)?.messages.last?.content,
                       "Once upon a time.")
        XCTAssertNil(store.loadTranscript("p", dashboardID: dashboard, profile: state.activeProfile))
        XCTAssertNil(store.loadTranscript("b", dashboardID: dashboard, profile: state.activeProfile))
    }

    /// Issue 2655 (#2645's reviews): a chat left while open under a runtime
    /// id Hermes has since made another listed chat's own id is copied as the
    /// chat it opened as, from the row recorded at the open, never as that
    /// other chat; leaving it for that chat is a leave, not the same chat.
    func testAChatLeftUnderAHandedOnIDIsCopiedAsTheChatItOpenedAs() throws {
        let (state, _, _) = makeAppState()
        var a = session("a")
        a.alternateIds = ["rt-a"]
        state.sessions = [a, session("c")]
        state.isConnected = true
        state.setActiveSessionState(id: "rt-a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Tell me a story", timestamp: "1")]
        state.turnState = .running
        state.handleStreamEvent(.messageDelta(sessionId: "rt-a", text: "Once upon"))

        a.alternateIds = []
        state.sessions = [a, session("rt-a"), session("c")]
        XCTAssertEqual(state.rowOfChat(openAs: "rt-a")?.id, "a", "the row recorded at the open")
        state.setActiveSessionState(id: "c")

        let left = try XCTUnwrap(state.followedChat(answering: ["a"]))
        XCTAssertEqual(left.durableSessionID, "a", "not the chat that owns its id now")
        XCTAssertEqual(left.sessionIDs, ["a"])
        XCTAssertNil(state.followedChat(answering: ["rt-a"]))
    }

    /// Issue 2764 (#2756's reviews): a chat restored under a runtime id
    /// records the row it opens as, as an open does; one restored before
    /// the catalog listed it records it once a catalog lists it, and keeps
    /// it once that row leaves the catalog and Hermes gives its id to
    /// another chat. A new id the chat moves to keeps the row only by the
    /// ids still the chat's.
    func testARestoredChatKeepsTheRowItOpenedAs() throws {
        let (state, _, _) = makeAppState()
        var a = session("a")
        a.alternateIds = ["rt-a"]
        state.sessions = [a, session("c")]
        state.isConnected = true
        state.adoptSessionReference(.dashboard(profile: state.activeProfile, sessionID: "rt-a"), for: state.activeProfile)
        XCTAssertEqual(state.rowOfChatOnScreen?.row.id, "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Tell me a story", timestamp: "1")]
        state.turnState = .running
        state.handleStreamEvent(.messageDelta(sessionId: "rt-a", text: "Once upon"))
        a.alternateIds = []
        state.sessions = [a, session("rt-a"), session("c")]
        state.setActiveSessionState(id: "c")
        let left = try XCTUnwrap(state.followedChat(answering: ["a"]))
        XCTAssertEqual(left.durableSessionID, "a", "not the chat that owns its id now")
        XCTAssertNil(state.followedChat(answering: ["rt-a"]))

        // Restored with nothing listed yet.
        let (empty, _, _) = makeAppState()
        empty.adoptSessionReference(.dashboard(profile: empty.activeProfile, sessionID: "rt-a"), for: empty.activeProfile)
        XCTAssertNil(empty.rowOfChatOnScreen)
        var listed = session("a")
        listed.alternateIds = ["rt-a"]
        empty.sessions = [listed, session("c")]
        XCTAssertEqual(empty.rowOfChatOnScreen?.row.id, "a", "recorded once a catalog lists it")
        // Its row leaves the catalog, and Hermes makes its id another chat's.
        empty.sessions = [session("rt-a"), session("c")]
        XCTAssertEqual(empty.rowOfChat(openAs: "rt-a")?.id, "a", "the row as it was read, not the chat that owns its id now")
        XCTAssertEqual(empty.followedSessionIDs(forChatOpenAs: "rt-a"), ["a"])

        // The same chat under a new runtime id keeps its row…
        let (moved, _, _) = makeAppState()
        var m = session("a")
        m.alternateIds = ["rt-a"]
        moved.sessions = [m, session("c")]
        moved.setActiveSessionState(id: "rt-a")
        let profile = moved.activeProfile
        moved.conversationIdentityIndex.recordAuthoritative(runtimeID: "rt-b", durableID: "a", profile: profile, source: .resume)
        moved.setActiveSessionState(id: "rt-b")
        XCTAssertEqual(moved.rowOfChatOnScreen?.row.id, "a")
        // …but an id Hermes has bound to another chat since carries no row
        // to the chat it's left for.
        let (handed, _, _) = makeAppState()
        handed.sessions = [m, session("c")]
        handed.setActiveSessionState(id: "rt-a")
        handed.conversationIdentityIndex.recordAuthoritative(runtimeID: "rt-a", durableID: "x", profile: handed.activeProfile, source: .resume)
        handed.setActiveSessionState(id: "x")
        XCTAssertNil(handed.rowOfChatOnScreen, "chat x isn't chat a")

        // A row listed again under the recorded runtime id with another
        // stored id is the chat Hermes gave that id to.
        let (reused, _, _) = makeAppState()
        var runtime = session("rt-a")
        runtime.storedSessionId = "a"
        reused.sessions = [runtime, session("c")]
        reused.setActiveSessionState(id: "rt-a")
        var other = session("rt-a")
        other.storedSessionId = "b"
        reused.sessions = [other, session("c")]
        XCTAssertEqual(reused.rowOfChat(openAs: "rt-a")?.storedSessionId, "a", "the row as read, not chat b's")
        XCTAssertEqual(reused.followedSessionIDs(forChatOpenAs: "rt-a"), ["a"], "not the runtime id chat b has now")
        // A resume onto the same id keeps the row while the id is still its.
        reused.sessions = [session("c")]
        reused.setActiveSessionState(id: "rt-a")
        XCTAssertEqual(reused.rowOfChatOnScreen?.row.storedSessionId, "a")
        // …and while its own row is still listed under that id beside the
        // row Hermes gave it to, in either order (issue 2767).
        for rows in [[runtime, other, session("c")], [other, runtime, session("c")]] {
            reused.sessions = rows
            reused.setActiveSessionState(id: "rt-a")
            XCTAssertEqual(reused.rowOfChatOnScreen?.row.storedSessionId, "a", "not the other row listing rt-a")
        }

        // Issue 2767: a recorded row refreshed by a listing with no stored
        // id keeps its stored id; an agreeing listing refreshes it; another
        // profile's record is left alone.
        let (refreshed, _, _) = makeAppState()
        refreshed.sessions = [runtime, session("c")]
        refreshed.setActiveSessionState(id: "rt-a")
        var titled = session("rt-a")
        titled.title = "Renamed"
        refreshed.sessions = [titled, session("c")]
        XCTAssertEqual(refreshed.rowOfChatOnScreen?.row.storedSessionId, "a", "the recorded stored id survives")
        XCTAssertEqual(refreshed.rowOfChatOnScreen?.row.title, "Renamed")
        var agreeing = runtime
        agreeing.title = "Agreed"
        refreshed.sessions = [agreeing, session("c")]
        XCTAssertEqual(refreshed.rowOfChatOnScreen?.row.title, "Agreed")
        let recordedElsewhere = (runtime, Set(["rt-a"]), refreshed.activeDashboardID, "someone-else")
        refreshed.rowOfChatOnScreen = recordedElsewhere
        refreshed.sessions = [other, session("c")]
        XCTAssertEqual(refreshed.rowOfChatOnScreen?.profile, "someone-else")
        XCTAssertEqual(refreshed.rowOfChatOnScreen?.row.storedSessionId, "a", "another profile's record is skipped")

        // A row read with no stored id doesn't take the stored id of the
        // chat the index binds its runtime id away from (issue 2767).
        let (unstored, _, _) = makeAppState()
        unstored.sessions = [session("rt-a"), session("c")]
        unstored.setActiveSessionState(id: "rt-a")
        unstored.conversationIdentityIndex.recordAuthoritative(runtimeID: "rt-a", durableID: "a", profile: unstored.activeProfile, source: .resume)
        unstored.sessions = [other, session("c")]
        XCTAssertNil(unstored.rowOfChat(openAs: "rt-a")?.storedSessionId, "chat b's stored id isn't this chat's")
        // …nor on a resume onto the same id with that one listing (#2794 review).
        unstored.setActiveSessionState(id: "rt-a")
        XCTAssertNil(try XCTUnwrap(unstored.rowOfChatOnScreen, "the recorded row survives").row.storedSessionId, "still not chat b's row")
        // …nor with two rival listings under the id, in either order.
        var rival = session("rt-a")
        rival.storedSessionId = "c"
        for rows in [[other, rival, session("c")], [rival, other, session("c")]] {
            unstored.sessions = rows
            unstored.setActiveSessionState(id: "rt-a")
            XCTAssertNil(try XCTUnwrap(unstored.rowOfChatOnScreen, "the recorded row survives").row.storedSessionId, "neither rival's row")
        }
    }

    /// Issues 2602 and 2603: an alias two rows carry is neither's, an
    /// alias the chat was left with that Hermes later makes a chat of its
    /// own isn't its, and an id the index has already bound to another
    /// chat doesn't join it.
    func testAFollowedChatLeavesSharedAndReboundAliases() throws {
        func leave(_ state: AppState, openAs id: String) {
            state.isConnected = true
            state.setActiveSessionState(id: id)
            state.messages = [ChatMessage(id: "u1", role: .user, content: "Tell me a story", timestamp: "1")]
            state.turnState = .running
            state.handleStreamEvent(.messageDelta(sessionId: id, text: "Once upon"))
            state.setActiveSessionState(id: "c")
            state.messages = []
            state.clearStreamingText()
            state.turnState = .idle
        }

        // Shared alias, no index mapping.
        let (shared, _, _) = makeAppState()
        var a = session("a")
        a.alternateIds = ["x"]
        var b = session("b")
        b.alternateIds = ["x"]
        shared.sessions = [a, b, session("c")]
        leave(shared, openAs: "a")
        XCTAssertEqual(try XCTUnwrap(shared.followedChat(answering: ["a"])).sessionIDs, ["a"])
        XCTAssertFalse(shared.applyBackgroundChatEvent(.messageDelta(sessionId: "x", text: " Not ours")))

        // An alias only its row carried when it was left, another row
        // carries too since.
        let (sharedLater, _, _) = makeAppState()
        var alone = session("a")
        alone.alternateIds = ["x"]
        sharedLater.sessions = [alone, session("b"), session("c")]
        leave(sharedLater, openAs: "a")
        XCTAssertEqual(try XCTUnwrap(sharedLater.followedChat(answering: ["a"])).sessionIDs, ["a", "x"])
        sharedLater.sessions = [alone, b, session("c")]
        XCTAssertFalse(sharedLater.applyBackgroundChatEvent(.messageDelta(sessionId: "x", text: " Not ours")))
        XCTAssertTrue(sharedLater.applyBackgroundChatEvent(.messageDelta(sessionId: "a", text: " a time")))

        // An alias moved to another row, which carries it as an alias only
        // (issue 2655).
        let (moved, _, _) = makeAppState()
        var movedFrom = session("a")
        movedFrom.alternateIds = ["x"]
        moved.sessions = [movedFrom, session("b"), session("c")]
        leave(moved, openAs: "a")
        movedFrom.alternateIds = []
        moved.sessions = [movedFrom, b, session("c")]
        XCTAssertFalse(moved.applyBackgroundChatEvent(.messageDelta(sessionId: "x", text: " Not ours")),
                       "chat b's row carries it now")
        XCTAssertTrue(moved.applyBackgroundChatEvent(.messageDelta(sessionId: "a", text: " a time")))

        // The same, with the chat's own row no longer listed: the alias
        // another row carries still leaves it, its own id doesn't.
        let (unlisted, _, _) = makeAppState()
        var gone = session("a")
        gone.alternateIds = ["x"]
        unlisted.sessions = [gone, session("b"), session("c")]
        leave(unlisted, openAs: "a")
        unlisted.sessions = [b, session("c")]
        XCTAssertFalse(unlisted.applyBackgroundChatEvent(.messageDelta(sessionId: "x", text: " Not ours")),
                       "chat b's row carries it and the chat's own row isn't listed")
        XCTAssertTrue(unlisted.applyBackgroundChatEvent(.messageDelta(sessionId: "a", text: " a time")))

        // Its own row no longer listed, and another row carrying both its
        // durable id and the alias among its aliases: that row isn't the
        // chat's own, so the alias leaves it (issue 2764).
        let (borrowed, _, _) = makeAppState()
        var lent = session("a")
        lent.alternateIds = ["x"]
        borrowed.sessions = [lent, session("c")]
        leave(borrowed, openAs: "a")
        var borrower = session("d")
        borrower.alternateIds = ["a", "x"]
        borrowed.sessions = [borrower, session("c")]
        XCTAssertFalse(borrowed.applyBackgroundChatEvent(.messageDelta(sessionId: "x", text: " Not ours")),
                       "chat d's row lists the chat's id only as an alias")
        XCTAssertTrue(borrowed.applyBackgroundChatEvent(.messageDelta(sessionId: "a", text: " a time")))
        // Nor does an id the index binds to chat d's own id.
        borrowed.conversationIdentityIndex.recordAuthoritative(runtimeID: "rt-d", durableID: "d", profile: borrowed.activeProfile, source: .resume)
        XCTAssertNil(borrowed.followedChatIndex(reboundTo: "rt-d"), "chat d's, not the chat whose id it lists")

        // An id the index binds to a conversation the chat's row lists only
        // as an alias, that conversation's row not listed yet (#2765's review).
        let (aliased, _, _) = makeAppState()
        var withAlias = session("a")
        withAlias.alternateIds = ["x"]
        aliased.sessions = [withAlias, session("c")]
        leave(aliased, openAs: "a")
        aliased.conversationIdentityIndex.recordAuthoritative(runtimeID: "rt-x", durableID: "x", profile: aliased.activeProfile, source: .resume)
        XCTAssertNil(aliased.followedChatIndex(reboundTo: "rt-x"), "chat x's, though chat a's row lists its id")
        aliased.conversationIdentityIndex.recordAuthoritative(runtimeID: "rt-a2", durableID: "a", profile: aliased.activeProfile, source: .resume)
        XCTAssertNotNil(aliased.followedChatIndex(reboundTo: "rt-a2"), "a binding to the chat's own id still reaches it")

        // The same ids on two combined dashboards: the dashboard in scope's
        // chat, though the other's comes first.
        let (twoHermes, _, _) = makeAppState()
        let elsewhere = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://127.0.0.1:1", combined: true)
        let here = SavedDashboard(id: UUID(), label: "VPS", normalizedURL: "https://127.0.0.2:1", combined: true)
        twoHermes.savedDashboardRegistry = SavedDashboardRegistry(activeDashboardID: here.id, dashboards: [elsewhere, here])
        func sharedChat(on dashboard: SavedDashboard) -> BackgroundChat {
            BackgroundChat(sessionIDs: ["shared"], durableSessionID: nil, title: "Shared", dashboardID: dashboard.id,
                           profile: twoHermes.activeProfile, isBotChat: false, rows: [], streamingText: "Half")
        }
        twoHermes.backgroundChats = [sharedChat(on: elsewhere), sharedChat(on: here)]
        twoHermes.conversationIdentityIndex.recordAuthoritative(runtimeID: "rt-shared", durableID: "shared",
                                                                profile: twoHermes.activeProfile, source: .resume)
        XCTAssertEqual(twoHermes.followedChatIndex(reboundTo: "rt-shared"), 1, "the dashboard in scope's")
        // The pane's chat is found by the rebound id, though another
        // dashboard's chat answers that id as its own.
        let raw = BackgroundChat(sessionIDs: ["rt-shared"], durableSessionID: nil, title: "Shared", dashboardID: elsewhere.id,
                                 profile: twoHermes.activeProfile, isBotChat: false, rows: [], streamingText: "Half")
        twoHermes.backgroundChats = [raw, sharedChat(on: here)]
        twoHermes.besideChatIDs = ["shared"]
        XCTAssertEqual(twoHermes.keptChat(answering: "rt-shared")?.dashboardID, here.id,
                       "this dashboard's, never lost to the other's raw id")
        twoHermes.besideChatIDs = nil
        twoHermes.backgroundChats = []

        // An alias no row owned yet, made a chat of its own later.
        let (later, _, _) = makeAppState()
        var own = session("a")
        own.alternateIds = ["rt-a", "y"]
        later.sessions = [own, session("c")]
        leave(later, openAs: "a")
        XCTAssertEqual(try XCTUnwrap(later.followedChat(answering: ["a"])).sessionIDs, ["a", "rt-a", "y"])
        own.alternateIds = ["rt-a"]
        later.sessions = [own, session("y"), session("c")]
        XCTAssertFalse(later.applyBackgroundChatEvent(.messageDelta(sessionId: "y", text: " Not ours")),
                       "an alias it kept that is another listed chat's own now")
        later.conversationIdentityIndex.recordAuthoritative(runtimeID: "rt-a", durableID: "y", profile: later.activeProfile, source: .resume)
        XCTAssertFalse(later.applyBackgroundChatEvent(.messageDelta(sessionId: "rt-a", text: " Not ours")))
        XCTAssertEqual(later.backgroundChats.first?.rows.last?.content, "Once upon")

        // The index binds the screen's id to another chat before it's left.
        let (bound, _, _) = makeAppState()
        var boundOwn = session("a")
        boundOwn.alternateIds = ["rt-a"]
        bound.sessions = [boundOwn, session("b"), session("c")]
        bound.conversationIdentityIndex.recordAuthoritative(runtimeID: "rt-a", durableID: "b", profile: bound.activeProfile, source: .resume)
        leave(bound, openAs: "rt-a")
        let left = try XCTUnwrap(bound.backgroundChats.first)
        XCTAssertEqual(left.durableSessionID, "a")
        XCTAssertFalse(left.sessionIDs.contains("b"), "not the other chat's durable id")
    }

    /// A runtime id Hermes binds to a followed chat while it's away
    /// (another device resumed it), as the identity index knows it, still
    /// reaches the followed chat, only while the index maps it there.
    func testAFollowedChatTakesARuntimeIDBoundWhileItsAway() {
        let (state, _, _) = makeAppState()
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Tell me a story", timestamp: "1")]
        state.turnState = .running
        state.handleStreamEvent(.messageDelta(sessionId: "a", text: "Once upon"))
        state.setActiveSessionState(id: "b")
        state.messages = []
        state.clearStreamingText()
        state.turnState = .idle

        XCTAssertFalse(state.applyBackgroundChatEvent(.messageDelta(sessionId: "rt-elsewhere", text: " a time")),
                       "An id the index doesn't know isn't the followed chat's")
        state.conversationIdentityIndex.recordAuthoritative(runtimeID: "rt-elsewhere", durableID: "a", profile: state.activeProfile, source: .resume)
        XCTAssertTrue(state.applyBackgroundChatEvent(.messageDelta(sessionId: "rt-elsewhere", text: " a time")))
        XCTAssertEqual(state.backgroundChats.first?.rows.last?.content, "Once upon a time")
        XCTAssertTrue(state.messages.isEmpty)

        // Opened again under that id: its events reach the screen, and the
        // followed copy keeps up until the open lands.
        state.setActiveSessionState(id: "rt-elsewhere")
        XCTAssertFalse(state.applyBackgroundChatEvent(.messageDelta(sessionId: "rt-elsewhere", text: ", the end")),
                       "The chat on screen takes its own events")
        XCTAssertEqual(state.backgroundChats.first?.rows.last?.content, "Once upon a time, the end")
        state.setActiveSessionState(id: "b")

        // Hermes binds the id to another chat: it no longer reaches this one.
        state.conversationIdentityIndex.recordAuthoritative(runtimeID: "rt-elsewhere", durableID: "z", profile: state.activeProfile, source: .resume)
        XCTAssertFalse(state.applyBackgroundChatEvent(.messageDelta(sessionId: "rt-elsewhere", text: " Not ours")))
        XCTAssertEqual(state.backgroundChats.first?.rows.last?.content, "Once upon a time, the end")
    }

    /// A Bot Chat left mid-reply keeps its finished rows as its bot's copy
    /// (in memory and on the phone, never the profile's saved chats); a
    /// deleted bot's Bot Chat is no longer followed, so a late reply keeps
    /// none.
    func testAFollowedBotChatsFinishedReplyBecomesItsBotsCopy() {
        let store = makeStore()
        let (state, _, dashboard) = makeAppState(store: store)
        func leaveRunning(_ id: String, bot: String) {
            state.botChatSessionProfiles[id] = bot
            state.isConnected = true
            state.setActiveSessionState(id: id)
            state.messages = [ChatMessage(id: "u-\(id)", role: .user, content: "Tell me a story", timestamp: "1")]
            state.turnState = .running
            state.handleStreamEvent(.messageDelta(sessionId: id, text: "Once upon"))
            state.setActiveSessionState(id: "elsewhere")
            state.messages = []
            state.clearStreamingText()
            state.turnState = .idle
        }

        leaveRunning("atlas-chat", bot: "atlas")
        XCTAssertEqual(state.backgroundChats.first?.botChatCopyOwner, BackgroundChat.BotChatCopyOwner(bot: "atlas", openAs: "atlas-chat"))
        state.handleStreamEvent(.messageComplete(sessionId: "atlas-chat", messageId: "r1", content: "Once upon a time.", reasoning: nil))
        store.waitForPendingWrites()
        let kept = state.keptBotChatCopies["\(dashboard.uuidString)|atlas"]
        XCTAssertEqual(kept?.transcript.messages.last?.content, "Once upon a time.")
        XCTAssertEqual(store.loadBotChatCopy(dashboardID: dashboard, bot: "atlas")?.transcript.messages.last?.content, "Once upon a time.")
        XCTAssertNil(store.loadTranscript("atlas-chat", dashboardID: dashboard, profile: state.activeProfile),
                     "never the profile's saved chats")

        // The bot is deleted while its reply still runs: no copy comes back.
        leaveRunning("scout-chat", bot: "scout")
        state.forgetBotChatCopy(dashboardID: dashboard, bot: "scout")
        XCTAssertFalse(state.backgroundChats.contains { $0.botChatCopyOwner?.bot == "scout" })
        state.handleStreamEvent(.messageComplete(sessionId: "scout-chat", messageId: "r2", content: "The end.", reasoning: nil))
        store.waitForPendingWrites()
        XCTAssertNil(state.keptBotChatCopies["\(dashboard.uuidString)|scout"])
        XCTAssertNil(store.loadBotChatCopy(dashboardID: dashboard, bot: "scout"))
    }

    /// Issue 2566: a message another device sends to the chat kept beside
    /// comes before its reply in the copy saved as the turn ends.
    func testAnotherDevicesMessageIsSavedBeforeItsReplyInTheKeptChatsCopy() {
        let store = makeStore()
        let (state, _, dashboard) = makeAppState(store: store)
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [
            ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1"),
            ChatMessage(id: "r1", role: .assistant, content: "Hello", timestamp: "2")
        ]
        state.turnState = .idle
        state.besideChatIDs = ["a"]
        state.setActiveSessionState(id: "b")
        state.messages = []

        state.handleStreamEvent(.userMessage(sessionId: "a", rowId: 7, text: "From my Mac", origin: nil))
        state.handleStreamEvent(.messageStart(sessionId: "a"))
        state.handleStreamEvent(.messageDelta(sessionId: "a", text: "Got it"))
        state.handleStreamEvent(.messageComplete(sessionId: "a", messageId: "r2", content: "Got it.", reasoning: nil))

        store.waitForPendingWrites()
        let saved = store.loadTranscript("a", dashboardID: dashboard, profile: state.activeProfile)?.messages.map(\.content) ?? []
        XCTAssertEqual(Array(saved.suffix(2)), ["From my Mac", "Got it."], "The prompt is saved before its reply")
    }

    /// Issue 2503: a chat opened again by its old id while Hermes streams
    /// under a runtime id it bound while the chat was away: the event
    /// reaches the followed copy and is left for the screen (or the open's
    /// reconcile buffer) too.
    func testAReboundIDsEventDuringAnOpenByTheOldIDReachesTheScreen() {
        let (state, _, _) = makeAppState()
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Tell me a story", timestamp: "1")]
        state.turnState = .running
        state.handleStreamEvent(.messageDelta(sessionId: "a", text: "Once upon"))
        state.setActiveSessionState(id: "b")
        state.messages = []
        state.clearStreamingText()
        state.turnState = .idle
        state.conversationIdentityIndex.recordAuthoritative(runtimeID: "rt-elsewhere", durableID: "a", profile: state.activeProfile, source: .resume)

        state.setActiveSessionState(id: "a")
        XCTAssertFalse(state.applyBackgroundChatEvent(.messageDelta(sessionId: "rt-elsewhere", text: " a time")),
                       "The chat being opened takes the rebound id's events too")
        XCTAssertEqual(state.followedChat(answering: ["a"])?.rows.last?.content, "Once upon a time",
                       "…and the followed copy keeps up")

        // The open's reconcile, narrowed to the ids its resume addressed,
        // still takes the rebound id: it's buffered for the screen, and
        // kept across a later narrowing.
        state.reconciliation = AppState.Reconciliation(token: UUID(), requestedSessionId: "a", acceptedSessionIDs: ["a"])
        state.handleStreamEvent(.messageDelta(sessionId: "rt-elsewhere", text: ","))
        XCTAssertEqual(state.reconciliation?.reboundSessionIDs, ["rt-elsewhere": "a"])
        XCTAssertEqual(state.reconciliation?.bufferedEvents.count, 1, "The screen's reconcile buffer takes the rebound delta")
        XCTAssertTrue(state.eventBelongsToActiveSession("rt-elsewhere"), "…and the screen applies it when it replays")
        XCTAssertEqual(state.followedChat(answering: ["a"])?.rows.last?.content, "Once upon a time,")

        // A resume of the same chat keeps the rebound id; one of another
        // chat, which overtook this open, drops it (and the replay filter
        // drops its buffered words with it).
        let rebound = state.reconciliation?.reboundSessionIDs ?? [:]
        XCTAssertEqual(AppState.Reconciliation.rebound(rebound, keptFor: ["a", "rt-a"]), ["rt-elsewhere": "a"])
        XCTAssertEqual(AppState.Reconciliation.rebound(rebound, keptFor: ["b"]), [:],
                       "Chat b's open never takes chat a's rebound id")

        // Hermes binds the id to another chat while this open is pending:
        // that chat's words aren't buffered for this one.
        state.conversationIdentityIndex.recordAuthoritative(runtimeID: "rt-elsewhere", durableID: "c", profile: state.activeProfile, source: .resume)
        state.handleStreamEvent(.messageDelta(sessionId: "rt-elsewhere", text: " Chat c's words."))
        XCTAssertNil(state.reconciliation?.reboundSessionIDs["rt-elsewhere"])
        XCTAssertEqual(state.reconciliation?.bufferedEvents.count, 1, "Chat c's delta isn't buffered for chat a's open")
        XCTAssertFalse(state.eventBelongsToActiveSession("rt-elsewhere"))
        // Its buffered words stay out of the replay, and a reconcile that
        // takes any chat's events still turns it away (#2612's review).
        XCTAssertEqual(state.reconciliation?.movedOnSessionIDs, ["rt-elsewhere"])
        XCTAssertFalse(state.reconciliation?.accepts("rt-elsewhere") ?? true)
        _ = state.beginReconciliation()
        XCTAssertEqual(state.reconciliation?.acceptsAnySession, true)
        XCTAssertFalse(state.reconciliation?.accepts("rt-elsewhere") ?? true, "An any-chat reconcile carries the moved-on id")
        XCTAssertTrue(state.reconciliation?.accepts("a") ?? false)

        // A failed resume replays the decision cards it buffered, but not
        // one under the moved-on id (#2613's review).
        guard let token = state.reconciliation?.token else { return XCTFail("The open is reconciling") }
        func approval(_ session: String, _ text: String) -> StreamEvent {
            .approval(sessionId: session, activity: ApprovalActivity(
                sessionId: session, requestId: nil, command: "deploy", description: text, choices: nil,
                allowPermanent: false, smartDenied: false, status: .pending, choice: nil, error: nil))
        }
        state.reconciliation?.bufferedEvents = [approval("rt-elsewhere", "Chat c's card"), approval("a", "Chat a's card")]
        state.reconciliation?.bufferedGenerations = [nil, nil]
        state.replayBufferedDecisionPrompts(for: token)
        let cards = state.messages.compactMap(\.approval?.description)
        XCTAssertFalse(cards.contains("Chat c's card"), "Chat c's card never lands on chat a")
        XCTAssertTrue(cards.contains("Chat a's card"))
    }

    /// Issue 2655 (#2647's review): with no binding in the identity index,
    /// an alias the chat's row lists that is another row's own or stored id
    /// is that chat's once the open has settled; a second row of the same
    /// chat doesn't count, and a binding in the index decides.
    func testAnAliasThatIsAnotherRowsStoredIDStaysOffTheChat() {
        let (state, _, _) = makeAppState()
        var a = session("a")
        a.alternateIds = ["rt-a", "st-c", "c"]
        var c = session("c")
        c.storedSessionId = "st-c"
        state.sessions = [a, c]
        state.setActiveSessionState(id: "a")
        state.reconciliation = nil
        XCTAssertTrue(state.eventBelongsToActiveSession("rt-a"))
        XCTAssertFalse(state.eventBelongsToActiveSession("st-c"), "chat c's stored id")
        XCTAssertFalse(state.eventBelongsToActiveSession("c"), "chat c's own id")

        var runtimeRow = session("rt-a")
        runtimeRow.storedSessionId = "a"
        state.sessions = [a, c, runtimeRow]
        XCTAssertTrue(state.eventBelongsToActiveSession("rt-a"), "a row of the same chat")
        // A row that owns the id and lists this chat's only as an alias is
        // another chat's (issue 2764).
        var borrower = session("rt-a")
        borrower.alternateIds = ["a"]
        state.sessions = [a, c, borrower]
        XCTAssertFalse(state.eventBelongsToActiveSession("rt-a"), "chat rt-a's own id, though it lists this chat's")
        state.sessions = [a, c, runtimeRow]

        state.conversationIdentityIndex.recordAuthoritative(runtimeID: "st-c", durableID: "a", profile: state.activeProfile, source: .resume)
        XCTAssertTrue(state.eventBelongsToActiveSession("st-c"), "the index bound it to this chat")
    }

    /// Issue 2619 (#2618's review leftovers): an alias the identity index
    /// gave another chat stays off the chat on screen once its open has
    /// settled, though a stale row still lists it; a rebind recorded during
    /// the foreground probe is caught before the replay; an open of the
    /// chat the id moved to takes it again, by its runtime id too.
    func testAMovedOnIDStaysOffTheChatOnceItsOpenSettles() {
        let (state, _, _) = makeAppState()
        var a = session("a")
        a.alternateIds = ["rt-x"]
        state.sessions = [a, session("c")]
        state.setActiveSessionState(id: "a")
        state.reconciliation = nil
        XCTAssertTrue(state.eventBelongsToActiveSession("rt-x"))
        state.conversationIdentityIndex.recordAuthoritative(runtimeID: "rt-x", durableID: "c", profile: state.activeProfile, source: .resume)
        XCTAssertFalse(state.eventBelongsToActiveSession("rt-x"), "the index gave it to chat c, though chat a's row lists it")

        state.conversationIdentityIndex.recordAuthoritative(runtimeID: "rt-y", durableID: "a", profile: state.activeProfile, source: .resume)
        state.reconciliation = AppState.Reconciliation(
            token: UUID(), requestedSessionId: "a", acceptedSessionIDs: ["a", "rt-y"], reboundSessionIDs: ["rt-y": "a"]
        )
        state.reconciliation?.bufferedEvents = [.messageDelta(sessionId: "rt-y", text: "Chat c's words")]
        state.reconciliation?.bufferedGenerations = [nil]
        state.conversationIdentityIndex.recordAuthoritative(runtimeID: "rt-y", durableID: "c", profile: state.activeProfile, source: .resume)
        state.replayForegroundBufferedEntries()
        XCTAssertEqual(state.reconciliation?.movedOnSessionIDs, ["rt-y"], "asked of the index again before the replay")
        XCTAssertTrue(state.shownChat.streamingBuffer.isEmpty, "chat c's words never reach chat a")

        let indexed = ["rt-x": "c"]
        XCTAssertEqual(AppState.Reconciliation.movedOn(["rt-x", "rt-z"], keptFor: ["rt-c"], durableIDs: ["rt-c", "c"]) { indexed[$0] },
                       ["rt-z"], "an open of chat c by its runtime id takes the id again")
        XCTAssertEqual(AppState.Reconciliation.movedOn(["rt-x"], keptFor: ["a", "rt-x"], durableIDs: ["a", "rt-x"]) { indexed[$0] },
                       ["rt-x"], "the index first: a stale row listing it under chat a doesn't take it back")
    }

    /// #2656's review (issue 2655): a resume's moved-on ids, as reconcile
    /// works them out: one the index binds to an alias of the resumed chat's
    /// row stays turned away, one it binds to the row's stored id is taken
    /// back.
    func testAResumeKeepsAMovedOnIDBoundToAnAliasAndTakesBackOneBoundToItsStoredID() {
        let (state, _, _) = makeAppState()
        var a = session("a")
        a.alternateIds = ["rt-a", "shared"]
        a.storedSessionId = "st-a"
        state.sessions = [a, session("c")]
        let profile = state.activeProfile
        state.conversationIdentityIndex.recordAuthoritative(runtimeID: "rt-1", durableID: "shared", profile: profile, source: .resume)
        state.conversationIdentityIndex.recordAuthoritative(runtimeID: "rt-2", durableID: "st-a", profile: profile, source: .resume)
        let addressed = state.knownSessionIDs(for: "a").union(["a"])
        XCTAssertEqual(state.movedOnSessionIDs(["rt-1", "rt-2"], resuming: "a", addressedIDs: addressed, profile: profile), ["rt-1"])
        // Resumed by its runtime id, the chat's row still decides.
        XCTAssertEqual(state.movedOnSessionIDs(["rt-1", "rt-2"], resuming: "rt-a", addressedIDs: addressed, profile: profile), ["rt-1"])
    }

    /// #2612's review: a rebound id is noticed as moved on before a chat
    /// that's followed takes the event, and only a followed chat of the
    /// profile on screen hands its rebound id to the open.
    func testAReboundIDMovedToAFollowedChatOrAnotherProfileStaysOffTheOpen() {
        let (state, _, _) = makeAppState()
        state.sessions = [session("a"), session("b"), session("c")]
        state.isConnected = true
        // Chats a and c are both left mid-reply, for b.
        for id in ["a", "c"] {
            state.setActiveSessionState(id: id)
            state.messages = [ChatMessage(id: "u-\(id)", role: .user, content: "Hello", timestamp: "1")]
            state.turnState = .running
            state.handleStreamEvent(.messageDelta(sessionId: id, text: "Hi"))
            state.setActiveSessionState(id: "b")
            state.messages = []
            state.clearStreamingText()
            state.turnState = .idle
        }
        XCTAssertNotNil(state.followedChat(answering: ["c"]))
        state.conversationIdentityIndex.recordAuthoritative(runtimeID: "rt-a", durableID: "a", profile: state.activeProfile, source: .resume)

        // Chat a opens again and takes its rebound id.
        state.setActiveSessionState(id: "a")
        state.reconciliation = AppState.Reconciliation(token: UUID(), requestedSessionId: "a", acceptedSessionIDs: ["a"])
        state.handleStreamEvent(.messageDelta(sessionId: "rt-a", text: " there"))
        XCTAssertEqual(state.reconciliation?.reboundSessionIDs, ["rt-a": "a"])

        // Hermes binds it to chat c, which is followed: c takes the words,
        // and the open lets the id go before it does, with a side agent's
        // completion it held for that id.
        state.shownChat.heldSideAgentCompletions = [
            .sideAgentComplete(sessionId: "rt-a", kind: .btw, taskId: "btw_1", text: "Chat c's answer", question: nil),
        ]
        state.conversationIdentityIndex.recordAuthoritative(runtimeID: "rt-a", durableID: "c", profile: state.activeProfile, source: .resume)
        state.handleStreamEvent(.messageDelta(sessionId: "rt-a", text: " from c"))
        XCTAssertTrue(state.shownChat.heldSideAgentCompletions.isEmpty, "The completion held for the moved-on id is let go")
        XCTAssertNil(state.reconciliation?.reboundSessionIDs["rt-a"])
        XCTAssertFalse(state.reconciliation?.accepts("rt-a") ?? true)
        XCTAssertEqual(state.followedChat(answering: ["c"])?.rows.last?.content, "Hi from c", "Chat c follows its own words")

        // A followed chat of another profile never hands the open its
        // rebound id, though its ids match the chat on screen's.
        guard let followedA = state.followedChat(answering: ["a"]),
              let index = state.backgroundChats.firstIndex(of: followedA) else {
            return XCTFail("Chat a is followed")
        }
        state.backgroundChats[index] = BackgroundChat(
            sessionIDs: followedA.sessionIDs, durableSessionID: followedA.durableSessionID, title: followedA.title,
            dashboardID: followedA.dashboardID, profile: "elsewhere", isBotChat: false, state: followedA.state
        )
        state.conversationIdentityIndex.recordAuthoritative(runtimeID: "rt-other", durableID: "a", profile: "elsewhere", source: .resume)
        state.handleStreamEvent(.messageDelta(sessionId: "rt-other", text: " other profile"))
        XCTAssertNil(state.reconciliation?.reboundSessionIDs["rt-other"])
        XCTAssertFalse(state.reconciliation?.accepts("rt-other") ?? true)
    }

    /// Issue 2577: a followed chat's reply that ends while its open is still
    /// in flight is saved then, so leaving before the open lands keeps it.
    func testAFollowedChatsReplyEndingWhileItsOpenLandsIsSaved() {
        let store = makeStore()
        let (state, _, dashboard) = makeAppState(store: store)
        state.sessions = [session("a"), session("b")]
        state.isConnected = true
        state.setActiveSessionState(id: "a")
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Tell me a story", timestamp: "1")]
        state.turnState = .running
        state.handleStreamEvent(.messageDelta(sessionId: "a", text: "Once upon"))
        state.setActiveSessionState(id: "b")
        state.messages = []
        state.clearStreamingText()
        state.turnState = .idle
        guard let followed = state.followedChat(answering: ["a"]) else {
            return XCTFail("Chat a is followed once left mid-reply")
        }

        // Opened again: its copy shows while the open is in flight.
        state.setActiveSessionState(id: "a")
        state.messages = []
        XCTAssertTrue(state.presentBackgroundChat(followed, openedAs: "a"))
        state.turnState = .synchronizing
        state.handleStreamEvent(.messageComplete(sessionId: "a", messageId: "r1", content: "Once upon a time.", reasoning: nil))

        store.waitForPendingWrites()
        XCTAssertEqual(store.loadTranscript("a", dashboardID: dashboard, profile: state.activeProfile)?.messages.last?.content,
                       "Once upon a time.")
    }

    /// The reply's events, one by one: an interim note Hermes already
    /// streamed is sealed in place, a failure ends it, and five left
    /// chats keep four, letting go of a finished one first.
    func testABackgroundChatFollowsTheReplyEventByEvent() {
        let store = makeStore()
        let (state, _, dashboard) = makeAppState(store: store)
        state.sessions = [session("a"), session("b"), session("c"), session("e")]
        state.isConnected = true
        // Leaves chat `id` mid-turn, the words a tool step cut off on
        // screen, for chat b, which opens empty and idle.
        func leave(_ id: String) {
            state.setActiveSessionState(id: id)
            state.messages = [ChatMessage(id: "p-\(id)", role: .partial, content: "Looking", timestamp: "1")]
            state.turnState = .running
            state.setActiveSessionState(id: "b")
            state.messages = []
            state.clearStreamingText()
            state.turnState = .idle
        }
        func rows(_ id: String) -> [ChatMessage] { state.followedChat(answering: [id])?.rows ?? [] }

        leave("a")
        XCTAssertEqual(rows("a").first?.role, .assistant, "A partial reads as the reply's words")
        state.handleStreamEvent(.messageDelta(sessionId: "a", text: "Checking the map"))
        state.handleStreamEvent(.messageInterim(sessionId: "a", text: "Checking the map.", alreadyStreamed: true))
        XCTAssertEqual(rows("a").last?.content, "Checking the map.")
        // Its tool steps and thinking follow it too, through the chat's own
        // stream handling.
        state.handleStreamEvent(.toolStart(sessionId: "a", toolName: "maps", toolInput: nil, toolID: "t1"))
        XCTAssertEqual(rows("a").last?.tool?.status, .running)
        state.handleStreamEvent(.toolComplete(sessionId: "a", toolName: "maps", toolOutput: "Found", toolID: "t1"))
        XCTAssertEqual(rows("a").last?.tool?.status, .complete, "The card completes in place")
        XCTAssertEqual(rows("a").filter { $0.role == .tool }.count, 1)
        state.handleStreamEvent(.reasoningDelta(sessionId: "a", text: "The cafe is close"))
        XCTAssertEqual(rows("a").last?.role, .reasoning)
        state.handleStreamEvent(.messageDelta(sessionId: "a", text: "Found it"))
        XCTAssertEqual(rows("a").last?.content, "Found it")
        state.handleStreamEvent(.messageError(sessionId: "a", message: "boom"))
        XCTAssertEqual(state.followedChat(answering: ["a"])?.isRunning, false)
        XCTAssertEqual(rows("a").map(\.content), ["Looking", "Checking the map.", "", "The cafe is close", "Found it"],
                       "A reply that never finished keeps the words that came")
        XCTAssertNotEqual(state.errorMessage, "boom", "A left chat's error isn't the chat on screen's")
        state.handleStreamEvent(.sessionBusy(sessionId: "a", busy: true))
        XCTAssertEqual(state.followedChat(answering: ["a"])?.isRunning, false, "A left chat's turn only ever ends")

        // An interim note Hermes didn't stream cuts the reply off: the
        // reply so far shows until the final row takes its place.
        leave("c")
        state.handleStreamEvent(.messageDelta(sessionId: "c", text: "Let me look"))
        state.handleStreamEvent(.messageInterim(sessionId: "c", text: "Checking the map.", alreadyStreamed: false))
        XCTAssertEqual(rows("c").map(\.content), ["Looking", "Let me look", "Checking the map."])
        state.handleStreamEvent(.messageComplete(sessionId: "c", messageId: "r1", content: "Let me look. Found it.", reasoning: nil))
        XCTAssertEqual(rows("c").map(\.content), ["Checking the map.", "Let me look. Found it."],
                       "The reply's opening words show once, whether cut off before or after it was left")
        XCTAssertEqual(state.followedChat(answering: ["c"])?.isRunning, false)
        // A completion with no words still lets go of the cut-off words,
        // as the screen removes its partials.
        leave("e")
        state.handleStreamEvent(.messageDelta(sessionId: "e", text: "Let me look"))
        state.handleStreamEvent(.messageInterim(sessionId: "e", text: "Checking the map.", alreadyStreamed: false))
        state.handleStreamEvent(.messageComplete(sessionId: "e", messageId: "r2", content: "", reasoning: nil))
        XCTAssertEqual(rows("e").map(\.content), ["Checking the map."])

        // A turn's end that comes before its completion: the completion's
        // reasoning isn't added twice, and its final row is what's saved.
        leave("a")
        state.handleStreamEvent(.reasoningDelta(sessionId: "a", text: "Weighing it"))
        state.handleStreamEvent(.messageDelta(sessionId: "a", text: "Half"))
        state.handleStreamEvent(.sessionBusy(sessionId: "a", busy: false))
        state.handleStreamEvent(.messageComplete(sessionId: "a", messageId: "r3", content: "Half of it, then all.", reasoning: "Weighing it"))
        XCTAssertEqual(rows("a").filter { $0.role == .reasoning }.count, 1)
        XCTAssertEqual(rows("a").last?.content, "Half of it, then all.")
        store.waitForPendingWrites()
        XCTAssertEqual(store.loadTranscript("a", dashboardID: dashboard, profile: state.activeProfile)?.messages.last?.content,
                       "Half of it, then all.")

        // A completion with no words of its own after the turn's end
        // settles the words that came as the reply.
        leave("c")
        state.handleStreamEvent(.messageDelta(sessionId: "c", text: "All of it"))
        state.handleStreamEvent(.sessionBusy(sessionId: "c", busy: false))
        XCTAssertEqual(rows("c").last?.content, "All of it")
        state.handleStreamEvent(.messageComplete(sessionId: "c", messageId: "r4", content: nil, reasoning: nil))
        XCTAssertEqual(rows("c").last?.content, "All of it")
        XCTAssertEqual(rows("c").last?.id, "r4")
        // A new turn after one that never completed keeps those words apart.
        leave("e")
        state.handleStreamEvent(.messageDelta(sessionId: "e", text: "Cut short"))
        state.handleStreamEvent(.sessionBusy(sessionId: "e", busy: false))
        state.handleStreamEvent(.messageStart(sessionId: "e"))
        state.handleStreamEvent(.messageDelta(sessionId: "e", text: "Next reply"))
        XCTAssertEqual(rows("e").suffix(2).map(\.content), ["Cut short", "Next reply"])
        // Words a tool step cut off in that unfinished turn stay too, once
        // the new reply completes.
        state.handleStreamEvent(.messageComplete(sessionId: "e", messageId: "r5", content: "Next reply.", reasoning: nil))
        XCTAssertEqual(rows("e").map(\.content), ["Looking", "Cut short", "Next reply."])
        XCTAssertTrue(state.messages.isEmpty, "The chat on screen never takes a left chat's events")

        func chat(_ id: String, running: Bool = true) -> BackgroundChat {
            let chat = BackgroundChat(
                sessionIDs: [id], durableSessionID: id, title: id, dashboardID: dashboard,
                profile: "default", isBotChat: false,
                rows: [ChatMessage(id: "p", role: .partial, content: "Looking", timestamp: "1")],
                streamingText: ""
            )
            if !running { chat.state.turnState = .idle }
            return chat
        }
        var list: [BackgroundChat] = []
        list = BackgroundChat.adding(chat("1"), to: list)
        list = BackgroundChat.adding(chat("2", running: false), to: list)
        list = BackgroundChat.adding(chat("3"), to: list)
        list = BackgroundChat.adding(chat("4"), to: list)
        list = BackgroundChat.adding(chat("5"), to: list)
        XCTAssertEqual(list.map { $0.sessionIDs.first }, ["5", "4", "3", "1"])
        list = BackgroundChat.adding(chat("3"), to: list)
        XCTAssertEqual(list.map { $0.sessionIDs.first }, ["3", "5", "4", "1"], "One entry per chat, newest first")
    }

    // MARK: - Helpers

    private func makeStore(writesAsynchronously: Bool = false) -> OfflineChatCacheStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("OfflineChatCacheTests-\(UUID().uuidString)", isDirectory: true)
        let store = OfflineChatCacheStore(directory: directory, writesAsynchronously: writesAsynchronously)
        addTeardownBlock {
            store.waitForPendingWrites()
            try? FileManager.default.removeItem(at: directory)
        }
        return store
    }

    private func makeAppState(sharing store: OfflineChatCacheStore, dashboard: UUID) -> (AppState, OfflineChatCacheStore, UUID) {
        let saved = SavedDashboard(id: dashboard, label: "One", normalizedURL: "https://one.example")
        return makeAppState(
            registry: SavedDashboardRegistry(activeDashboardID: dashboard, dashboards: [saved]),
            store: store
        )
    }

    private func makeAppState(
        registry: SavedDashboardRegistry? = nil,
        store existingStore: OfflineChatCacheStore? = nil,
        configureDefaults: (UserDefaults) -> Void = { _ in },
        sessionCatalogLoader: ((Bool) async throws -> [SessionSummary])? = nil,
        lifecycleOperations: ChatResumeLifecycleOperations = .live,
        reconnectScheduler: ChatResumeReconnectScheduler? = nil
    ) -> (AppState, OfflineChatCacheStore, UUID) {
        let defaults = makeScratchDefaults("OfflineChatCacheTests")
        configureDefaults(defaults)
        let dashboard = SavedDashboard(id: UUID(), label: "One", normalizedURL: "https://one.example")
        let registry = registry ?? SavedDashboardRegistry(activeDashboardID: dashboard.id, dashboards: [dashboard])
        let store = existingStore ?? makeStore()
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: registry,
            clearSessionPresentationCache: {},
            sessionCatalogLoader: sessionCatalogLoader,
            reconnectScheduler: reconnectScheduler,
            chatResumeLifecycleOperations: lifecycleOperations,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults),
            offlineChatCache: store
        )
        return (appState, store, registry.activeDashboardID ?? dashboard.id)
    }

    /// Lifecycle seams for a connect or profile switch that never leaves
    /// the process: each profile's catalog comes from `catalog`, and every
    /// chat open is recorded in `opened`.
    private func connectedLifecycle(
        catalog: @escaping @MainActor (String) async -> [SessionSummary],
        opened: OpenedChats,
        beforeOpen: @escaping @MainActor (String) async -> Void = { _ in }
    ) -> ChatResumeLifecycleOperations {
        ChatResumeLifecycleOperations(
            connectClient: { _ in },
            loadCatalog: { client, _ in await catalog(client.profile ?? "default") },
            mintTicket: { _ in "profile-ticket" },
            openSession: { _, sessionID, _ in
                opened.ids.append(sessionID)
                await beforeOpen(sessionID)
                return SessionResumeResult(
                    sessionId: sessionID,
                    messages: [ChatMessage(id: "live-\(sessionID)", role: .assistant, content: "Live", timestamp: "9")],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            persistedTranscript: { _, _, _ in .unavailable },
            refreshContext: { _, _ in },
            pendingApprovals: { _, _ in [] },
            loadProfiles: {},
            loadBusyInputMode: { _ in },
            loadProfileDisplayPreferences: {},
            loadSlashCommands: {},
            loadBotRoster: {},
            botRoster: { _ in BotRosterSnapshot(bots: [], supportsBotProtocol: false) }
        )
    }

    /// Connects and switches with an in-memory keychain: the unsigned test
    /// host can't write the system one.
    private func useInMemoryKeychain() {
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        addTeardownBlock { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }
    }

    /// Polls until `condition` holds, so a test waits on the state it checks
    /// rather than on a guessed number of yields.
    private func waitUntil(
        timeout: Duration = .seconds(5),
        _ condition: @MainActor () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for the condition", file: file, line: line)
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// The Chats list a previous run saved for the scope.
    private func seedChatList(
        _ store: OfflineChatCacheStore,
        dashboard: UUID,
        profile: String = "default",
        sessions: [SessionSummary],
        cronSessions: [SessionSummary] = [],
        voiceTags: [String: VoiceSessionTag] = [:],
        projects: [ProjectSummary] = [],
        supportsProjects: Bool = false
    ) {
        store.recordChatList(
            SavedChatList.capture(
                sessions: sessions,
                cronSessions: cronSessions,
                isPinned: { _ in false },
                voiceTags: voiceTags,
                projects: projects,
                supportsProjects: supportsProjects
            ),
            dashboardID: dashboard,
            profile: profile
        )
    }

    /// Issue 4299: a notice arriving or changing rewrites the chat's saved
    /// offline copy, not only the saved note list, so an offline reopen
    /// shows the notice and its latest text.
    func testANoticeArrivesAndChangesInTheOfflineCopy() throws {
        let store = makeStore()
        let (state, _, dashboard) = makeAppState(store: store)
        state.sessions = [session("chat-a")]
        state.isConnected = true
        state.setActiveSessionState(id: "chat-a")
        state.messages = [ChatMessage(id: "row-1", role: .user, content: "Hi", timestamp: "1")]

        state.handleStreamEvent(.notice(sessionId: "chat-a", notice: HermesNotice(
            key: "credits.usage", id: nil, text: "• used $10", level: .info, detail: nil)))
        store.waitForPendingWrites()
        var saved = try XCTUnwrap(store.loadTranscript("chat-a", dashboardID: dashboard, profile: state.activeProfile))
        XCTAssertEqual(saved.messages.map(\.content), ["Hi", "• used $10"])
        XCTAssertEqual(saved.messages.last?.id, "slash-notice-chat-a-credits.usage")
        XCTAssertEqual(saved.messages.last?.role, .system)

        state.handleStreamEvent(.notice(sessionId: "chat-a", notice: HermesNotice(
            key: "credits.usage", id: nil, text: "⚠ used $18", level: .warn, detail: "Resets Thursday")))
        store.waitForPendingWrites()
        saved = try XCTUnwrap(store.loadTranscript("chat-a", dashboardID: dashboard, profile: state.activeProfile))
        XCTAssertEqual(saved.messages.map(\.content), ["Hi", "⚠ used $18"])
        XCTAssertEqual(saved.messages.last?.rawContent, "Resets Thursday")
        XCTAssertEqual(HermesNotice.level(displayKind: saved.messages.last?.displayKind), .warn)

        // A partial reconnect transcript cannot replace the saved chat.
        // The old row must migrate, not disappear with its runtime alias.
        state.turnState = .synchronizing
        state.conversationIdentityIndex.recordAuthoritative(
            runtimeID: "chat-a", durableID: "stored-a", profile: state.activeProfile, source: .activeList
        )
        state.applyHermesNotice(HermesNotice(key: "credits.usage", id: nil, text: "Paused", level: .error, detail: nil),
                                sessionId: "chat-a")
        store.waitForPendingWrites()
        saved = try XCTUnwrap(store.loadTranscript("chat-a", dashboardID: dashboard, profile: state.activeProfile))
        XCTAssertEqual(saved.messages.map(\.content), ["Hi", "Paused"])
        XCTAssertEqual(saved.messages.last?.id, "slash-notice-stored-a-credits.usage")

        // The list still names only the runtime id. A later offscreen
        // clear must follow the confirmed mapping in reverse as well.
        state.setActiveSessionState(id: "chat-b")
        state.messages = []
        state.clearHermesNotice(key: "credits.usage", sessionId: "stored-a")
        saved = try XCTUnwrap(store.loadTranscript("chat-a", dashboardID: dashboard, profile: state.activeProfile))
        XCTAssertEqual(saved.messages.map(\.id), ["row-1"])
    }

    func testClearingANoticeDoesNotFollowAnotherChatsOwnIDAsAnAlias() throws {
        let store = makeStore()
        let (state, _, dashboard) = makeAppState(store: store)
        state.isConnected = true
        for (chat, key) in [("a", "b-c"), ("a-b", "c")] {
            state.sessions = [session("a"), session("a-b")]
            state.setActiveSessionState(id: chat)
            state.messages = [ChatMessage(id: "row", role: .user, content: "Hi", timestamp: "1")]
            state.applyHermesNotice(HermesNotice(key: key, id: nil, text: chat, level: .warn, detail: nil), sessionId: chat)
        }
        store.waitForPendingWrites()
        var other = session("a-b")
        other.alternateIds = ["a"]
        state.sessions = [session("a"), other]
        state.setActiveSessionState(id: "third")
        state.messages = []
        state.clearHermesNotice(key: "c", sessionId: "a-b")
        let first = try XCTUnwrap(store.loadTranscript("a", dashboardID: dashboard, profile: state.activeProfile))
        let second = try XCTUnwrap(store.loadTranscript("a-b", dashboardID: dashboard, profile: state.activeProfile))
        XCTAssertEqual(first.messages.map(\.content), ["Hi", "a"])
        XCTAssertEqual(second.messages.map(\.content), ["Hi"])
    }

    /// Issue 4299: clearing a notice from another chat rewrites that chat's
    /// saved offline copy too, so an offline reopen doesn't draw it again.
    func testClearingANoticeFromAnotherChatRewritesItsOfflineCopy() async throws {
        let store = makeStore(writesAsynchronously: true)
        let (state, _, dashboard) = makeAppState(store: store)
        state.sessions = [session("chat-a"), session("chat-b")]
        state.isConnected = true
        state.setActiveSessionState(id: "chat-a")
        state.messages = [ChatMessage(id: "row-1", role: .user, content: "Hi", timestamp: "1")]
        state.handleStreamEvent(.notice(sessionId: "chat-a", notice: HermesNotice(
            key: "credits.depleted", id: nil, text: "✕ Credit access paused", level: .error, detail: nil)))
        store.waitForPendingWrites()
        XCTAssertNotNil(store.loadTranscript("chat-a", dashboardID: dashboard, profile: state.activeProfile)?
            .messages.first { $0.id == "slash-notice-chat-a-credits.depleted" })

        let followed = ChatState()
        followed.messages = state.messages
        state.setActiveSessionState(id: "chat-b")
        state.messages = [ChatMessage(id: "row-2", role: .user, content: "Other", timestamp: "2")]
        state.backgroundChats = [BackgroundChat(sessionIDs: ["chat-a"], durableSessionID: "chat-a", title: "A",
                                                dashboardID: dashboard, profile: state.activeProfile,
                                                isBotChat: false, state: followed)]
        state.handleStreamEvent(.noticeClear(sessionId: "chat-a", key: "credits.depleted", everyChat: false))
        XCTAssertEqual(followed.messages.map(\.id), ["row-1"], "a later completion must not save the cleared note again")
        let saved = try XCTUnwrap(store.loadTranscript("chat-a", dashboardID: dashboard, profile: state.activeProfile))
        XCTAssertEqual(saved.messages.map(\.id), ["row-1"])
        XCTAssertTrue(state.cachedLocalNoteRowsForTesting("chat-a").isEmpty)
        XCTAssertEqual(state.messages.map(\.id), ["row-2"], "the chat on screen is untouched")
    }

    func testClearingABotNoticeRetiresAQueuedReadButPreservesACopiedBot() async throws {
        let store = makeStore(writesAsynchronously: true)
        let (state, _, dashboard) = makeAppState(store: store)
        let note = HermesNotice(key: "credits.depleted", id: nil, text: "Paused", level: .error, detail: nil)
        let id = AppState.noticeRowID(note, chat: "shared")
        let rows = [ChatMessage(id: "row-1", role: .user, content: "Hi", timestamp: "1"),
                    ChatMessage(id: id, role: .system, content: note.text, timestamp: "2", displayKind: note.displayKind)]
        for bot in ["atlas", "scout"] {
            state.persistLocalNote(LocalChatNoteRecord(id: id, profile: state.activeProfile, sessionId: "shared",
                timestamp: "2", content: note.text, displayKind: note.displayKind, dashboardID: dashboard, noticeBot: bot))
            state.keepBotChatCopy(of: rows, bot: bot, dashboardID: dashboard, sessionIDs: ["shared"], openAs: "shared", title: bot)
        }
        state.noteBotChatSessionForTesting("shared", profile: "scout")
        state.clearHermesNotice(key: "credits.depleted", sessionId: "shared")
        XCTAssertEqual(state.localNotes(where: { $0.id == id }).count, 2, "offscreen, a registry handoff cannot authorize a clear")
        state.noteBotChatSessionForTesting("shared", profile: "atlas")
        state.activeSessionId = "shared"
        state.messages = rows
        let late: [SavedBotChatCopy] = await withCheckedContinuation { continuation in
            store.readBotChatCopies(dashboardID: dashboard) { copies in continuation.resume(returning: copies) }
            // Finish disk work but hold delivery on this same main actor until
            // after the clear. Startup must retry rather than losing Scout.
            store.waitForPendingWrites()
            XCTAssertEqual(store.loadBotChatCopy(dashboardID: dashboard, bot: "atlas")?.transcript.messages.count, 2)
            state.clearHermesNotice(key: "credits.depleted", sessionId: "shared")
        }
        XCTAssertEqual(late.first { $0.bot == "atlas" }?.transcript.messages.map(\.id), ["row-1"])
        XCTAssertEqual(late.first { $0.bot == "scout" }?.transcript.messages.map(\.id), ["row-1", id])
        XCTAssertEqual(state.localNotes(where: { $0.id == id }).compactMap(\.noticeBot), ["scout"])
        for bot in ["atlas", "scout"] {
            let key = AppState.keptBotChatCopyKey(dashboardID: dashboard, bot: bot)
            XCTAssertEqual(state.keptBotChatCopies[key]?.transcript.messages.count, bot == "atlas" ? 1 : 2)
        }
    }

    private func seedCopy(_ store: OfflineChatCacheStore, dashboard: UUID) {
        store.record(
            dashboardID: dashboard,
            profile: "default",
            sessionID: "stored-a",
            title: "A",
            messages: [
                ChatMessage(id: "u1", role: .user, content: "Question", timestamp: "1"),
                ChatMessage(id: "a1", role: .assistant, content: "Answer", timestamp: "2"),
            ],
            sessions: [session("stored-a"), session("stored-b")]
        )
    }

    private func botCopy(_ bot: String, ids: [String], rows: [String], savedAt: Date = Date()) -> SavedBotChatCopy {
        SavedBotChatCopy(
            bot: bot,
            sessionIDs: ids.sorted(),
            transcript: OfflineCachedTranscript(
                sessionID: ids[0],
                title: bot,
                savedAt: savedAt,
                messages: rows.compactMap { OfflineCachedMessage(ChatMessage(id: $0, role: .assistant, content: $0, timestamp: "1")) }
            )
        )
    }

    /// A Bot Chat of `bot` opened from the "default" workspace, then the
    /// workspace moved to the bot's profile (a workstream was opened) with
    /// the Bot Chat reopened there. `rows` sets the bot's list first.
    private func makeAppStateAfterABotChatTrip(
        bot: String,
        sessionID: String,
        rows: ((AppState) -> Void)? = nil
    ) -> (AppState, UUID) {
        let (appState, _, dashboard) = makeAppState()
        appState.activeProfile = "default"
        appState.noteBotChatSessionForTesting(sessionID, profile: bot)
        appState.activeProfile = bot
        rows?(appState)
        appState.activeSessionId = sessionID
        return (appState, dashboard)
    }

    private func botProfile(_ name: String) -> BotProfile {
        BotProfile(
            name: name,
            botTitle: nil,
            displayName: name,
            profileDescription: "",
            model: nil,
            provider: nil,
            hasAvatar: false,
            isPinned: false,
            isHiddenByMeta: false,
            appearanceColor: nil,
            canonicalSession: nil,
            lastActive: nil
        )
    }

    private func session(_ id: String, source: SessionSource = .chat, profile: String = "default") -> SessionSummary {
        SessionSummary(
            id: id,
            alternateIds: [],
            title: id,
            model: "Hermes",
            updatedLabel: "now",
            profile: profile,
            source: source,
            isActive: false,
            isArchived: false,
            lineageRootId: nil
        )
    }
}

/// The chats a test's lifecycle seams opened, in order.
@MainActor
private final class OpenedChats {
    var ids: [String] = []
}

/// The prompts a test's send seam received, in order.
@MainActor
private final class SentPrompts {
    var prompts: [(sessionID: String, text: String)] = []
}

// MARK: - Kept answers (#1533)

extension OfflineChatCacheTests {
    /// A screen's answer is kept for its dashboard, profile and route, and
    /// the next launch's store reads it from its file.
    func testAKeptAnswerIsReadBackForItsDashboardProfileAndRoute() throws {
        let store = makeStore()
        let dashboard = UUID()
        store.recordAnswer(["display": ["skin": "ares"]], route: "/api/config", dashboardID: dashboard, profile: "default")

        let kept = store.keptAnswer("/api/config", dashboardID: dashboard, profile: "default")
        XCTAssertEqual(kept?["display"] as? [String: String], ["skin": "ares"])
        XCTAssertNil(store.keptAnswer("/api/config/schema", dashboardID: dashboard, profile: "default"), "Another route")
        XCTAssertNil(store.keptAnswer("/api/config", dashboardID: dashboard, profile: "work"), "Another profile")
        XCTAssertNil(store.keptAnswer("/api/config", dashboardID: UUID(), profile: "default"), "Another dashboard")

        let file = store.keptAnswerFileURL("/api/config", dashboardID: dashboard, profile: "default")
        let next = OfflineChatCacheStore(directory: file.deletingLastPathComponent())
        let read = next.keptAnswer("/api/config", dashboardID: dashboard, profile: "default")
        XCTAssertEqual(read?["display"] as? [String: String], ["skin": "ares"], "Read from its file")
    }

    /// Every wipe that takes the saved chats takes the kept answers:
    /// Delete Saved Chats, a dashboard signed out of or removed, a wipe of
    /// everything.
    func testKeptAnswersGoWithTheSavedChats() {
        let dashboard = UUID()
        let wipes: [(OfflineChatCacheStore) -> Void] = [
            { $0.removeSavedChats() },
            { $0.removeDashboard(dashboard) },
            { $0.removeAll() },
        ]
        for wipe in wipes {
            let store = makeStore()
            store.recordAnswer(["model": "m"], route: "/api/config", dashboardID: dashboard, profile: "default")
            let file = store.keptAnswerFileURL("/api/config", dashboardID: dashboard, profile: "default")
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))

            wipe(store)

            XCTAssertNil(store.keptAnswer("/api/config", dashboardID: dashboard, profile: "default"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }
    }

    /// A deleted bot's kept answers go, and only its: a new bot of the same
    /// name doesn't open its settings on them.
    func testADeletedProfileTakesOnlyItsKeptAnswers() {
        let store = makeStore()
        let dashboard = UUID()
        // A Bot Chat's own Artifacts list too, kept as one chat's of many.
        let chat = OfflineChatCacheStore.lastOpenedRoutePrefix + "/api/plugins/conduit_push/artifacts?session_id=s1"
        for profile in ["bot", "bot2", "default"] {
            for route in ["/api/config", chat] {
                store.recordAnswer(["profile": profile], route: route, dashboardID: dashboard, profile: profile)
            }
        }
        let removals = store.removals

        store.removeKeptAnswers(dashboardID: dashboard, profile: "bot")

        for route in ["/api/config", chat] {
            XCTAssertNil(store.keptAnswer(route, dashboardID: dashboard, profile: "bot"), route)
            let file = store.keptAnswerFileURL(route, dashboardID: dashboard, profile: "bot")
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), route)
            for profile in ["bot2", "default"] {
                XCTAssertEqual(store.keptAnswer(route, dashboardID: dashboard, profile: profile)?["profile"] as? String, profile)
            }
        }
        XCTAssertNotEqual(store.removals, removals, "A read in flight across the delete keeps nothing")
    }

    /// An answer about one chat or folder of many (a chat's own Artifacts
    /// list, a folder's listing) is kept for the newest ones only, as the
    /// saved copies are, beside the settings pages' answers, and never read
    /// ahead, so it doesn't take the room theirs would.
    func testAnswersAboutOneChatOrFolderOfManyKeepTheNewest() throws {
        let store = makeStore()
        let dashboard = UUID()
        let file = { (route: String) in store.keptAnswerFileURL(route, dashboardID: dashboard, profile: "default") }
        store.recordAnswer(["model": "m"], route: "/api/config", dashboardID: dashboard, profile: "default")
        let routes = (0...OfflineChatCacheStore.maxLastOpenedAnswers).map {
            OfflineChatCacheStore.lastOpenedRoutePrefix + "/api/plugins/conduit_push/workspace/list?root=%2Fw\($0)"
        }
        for (index, route) in routes.enumerated() {
            store.recordAnswer(["entries": [String]()], route: route, dashboardID: dashboard, profile: "default")
            // Older than the next one written, which lets go of the oldest
            // beyond the cap.
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: TimeInterval(1_000 + index))], ofItemAtPath: file(route).path
            )
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: file(routes[0]).path), "The oldest goes")
        XCTAssertNil(store.keptAnswer(routes[0], dashboardID: dashboard, profile: "default"))
        for route in routes.dropFirst() {
            XCTAssertTrue(FileManager.default.fileExists(atPath: file(route).path), route)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: file("/api/config").path), "A settings page's answer stays")

        let next = OfflineChatCacheStore(directory: file("/api/config").deletingLastPathComponent(), writesAsynchronously: true)
        addTeardownBlock { next.waitForPendingWrites() }
        next.prefetch(dashboardID: dashboard, profile: "default", transcripts: 0, answers: true)
        next.waitForPendingWrites()
        for route in ["/api/config", routes[1]] {
            try FileManager.default.removeItem(at: file(route))
        }
        XCTAssertEqual(next.keptAnswer("/api/config", dashboardID: dashboard, profile: "default")?["model"] as? String, "m")
        XCTAssertNil(next.keptAnswer(routes[1], dashboardID: dashboard, profile: "default"), "Not read ahead")
    }

    /// A deleted chat takes its own Artifacts list with it, by any id it's
    /// known by, and leaves the other chats' and the folders' answers.
    func testADeletedChatTakesItsKeptArtifactsList() throws {
        let store = makeStore()
        let dashboard = UUID()
        let route = { (query: String) in
            OfflineChatCacheStore.lastOpenedRoutePrefix + "/api/plugins/conduit_push/artifacts?limit=60&" + query
        }
        let deleted = route("session_id=old-id&session_id=s%201")
        let other = route("session_id=s2")
        let folder = OfflineChatCacheStore.lastOpenedRoutePrefix + "/api/plugins/conduit_push/workspace/list?root=%2Fw"
        for kept in [deleted, other, folder] {
            store.recordAnswer(["items": [String]()], route: kept, dashboardID: dashboard, profile: "default")
        }
        XCTAssertEqual(OfflineChatCacheStore.sessionIDs(namedIn: deleted), ["old-id", "s 1"])

        store.removeTranscripts(sessionIDs: ["s 1"], dashboardID: dashboard, profile: "default")

        XCTAssertNil(store.keptAnswer(deleted, dashboardID: dashboard, profile: "default"))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: store.keptAnswerFileURL(deleted, dashboardID: dashboard, profile: "default").path
        ))
        XCTAssertNotNil(store.keptAnswer(other, dashboardID: dashboard, profile: "default"))
        XCTAssertNotNil(store.keptAnswer(folder, dashboardID: dashboard, profile: "default"))
    }

    /// The open profile's kept answers are read ahead with its chats, so
    /// its settings pages open on them without reading a file; a profile
    /// read ahead only for a switch keeps its answers on disk.
    func testTheOpenProfilesKeptAnswersAreReadAhead() throws {
        let writer = makeStore()
        let dashboard = UUID()
        for profile in ["default", "work"] {
            writer.recordAnswer(["profile": profile], route: "/api/config", dashboardID: dashboard, profile: profile)
        }
        let directory = writer.keptAnswerFileURL("/api/config", dashboardID: dashboard, profile: "default")
            .deletingLastPathComponent()
        let store = OfflineChatCacheStore(directory: directory, writesAsynchronously: true)
        addTeardownBlock { store.waitForPendingWrites() }

        store.prefetch(dashboardID: dashboard, profile: "default", transcripts: 0, answers: true)
        store.prefetch(dashboardID: dashboard, profile: "work", transcripts: 1)
        store.waitForPendingWrites()
        for profile in ["default", "work"] {
            try FileManager.default.removeItem(at: store.keptAnswerFileURL("/api/config", dashboardID: dashboard, profile: profile))
        }

        XCTAssertEqual(store.keptAnswer("/api/config", dashboardID: dashboard, profile: "default")?["profile"] as? String, "default")
        XCTAssertNil(store.keptAnswer("/api/config", dashboardID: dashboard, profile: "work"), "Only the open profile's")
    }

    /// Memory holds the answers used last, up to its cap; an older one is
    /// read from its file again.
    func testMemoryHoldsTheKeptAnswersUsedLast() throws {
        let store = makeStore(writesAsynchronously: true)
        let dashboard = UUID()
        let routes = (0...OfflineChatCacheStore.maxKeptAnswersInMemory).map { "/route/\($0)" }
        for route in routes {
            store.recordAnswer(["route": route], route: route, dashboardID: dashboard, profile: "default")
        }
        store.waitForPendingWrites()
        let oldest = try XCTUnwrap(routes.first)
        let newest = try XCTUnwrap(routes.last)
        for route in [oldest, newest] {
            try FileManager.default.removeItem(at: store.keptAnswerFileURL(route, dashboardID: dashboard, profile: "default"))
        }

        XCTAssertNil(store.keptAnswer(oldest, dashboardID: dashboard, profile: "default"), "Past the cap, and its file is gone")
        XCTAssertEqual(store.keptAnswer(newest, dashboardID: dashboard, profile: "default")?["route"] as? String, newest)
    }

    /// An answer too big to keep isn't written, and the older one goes, so
    /// the screen doesn't open on it next time.
    func testAnAnswerTooBigToKeepDropsTheOlderOne() throws {
        let store = makeStore()
        let dashboard = UUID()
        let route = AppState.KeptRoute.modelOptions
        store.recordAnswer(["providers": [String]()], route: route, dashboardID: dashboard, profile: "default")
        let file = store.keptAnswerFileURL(route, dashboardID: dashboard, profile: "default")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))

        let huge = String(repeating: "x", count: OfflineChatCacheStore.maxKeptAnswerBytes)
        store.recordAnswer(["providers": [huge]], route: route, dashboardID: dashboard, profile: "default")

        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNil(store.keptAnswer(route, dashboardID: dashboard, profile: "default"), "Not from memory either")
        let next = OfflineChatCacheStore(directory: file.deletingLastPathComponent())
        XCTAssertNil(next.keptAnswer(route, dashboardID: dashboard, profile: "default"))
    }

    /// Memory holds kept answers within its bytes as well as its count: the
    /// least recently used goes first.
    func testMemoryKeepsTheKeptAnswersWithinItsBytes() throws {
        let store = makeStore()
        let dashboard = UUID()
        // Five answers of about 1.9 MB pass memory's 8 MB.
        let big = String(repeating: "x", count: 1_900_000)
        let routes = (0..<5).map { "/route/\($0)" }
        for route in routes {
            store.recordAnswer(["text": big], route: route, dashboardID: dashboard, profile: "default")
        }
        for route in routes {
            try FileManager.default.removeItem(at: store.keptAnswerFileURL(route, dashboardID: dashboard, profile: "default"))
        }

        XCTAssertNil(store.keptAnswer(routes[0], dashboardID: dashboard, profile: "default"), "Left memory, and its file is gone")
        for route in routes.dropFirst() {
            XCTAssertNotNil(store.keptAnswer(route, dashboardID: dashboard, profile: "default"), route)
        }
    }

    /// Memory and the file leave out credentials at any depth (a custom
    /// endpoint's API key, an MCP server's token and Authorization header,
    /// a fallback's key, a provider's secret key, key list, credentials,
    /// passphrase, bare auth or key, and a URL's user and password or a
    /// credential in its query, in text the URL parser rejects too), and
    /// keep settings that only mention them, and the prose around a URL.
    func testAKeptAnswersFileLeavesOutCredentials() throws {
        let store = makeStore()
        let dashboard = UUID()
        let config: [String: Any] = [
            "model": ["default": "m", "api_key": "sk-live-1"],
            "mcp_servers": ["github": [
                "env": ["GITHUB_TOKEN": "ghp-2"],
                "headers": ["Authorization": "Bearer three", "X-Api-Key": "key-4"],
            ]],
            "fallback_providers": [["provider": "custom", "model": "f", "api_key": "sk-fallback-5"]],
            "providers": ["custom": [
                "secret_key": "sk-6",
                "api_keys": ["k-7", "k-8"],
                "credentials": ["user": "u", "pass": "p-9"],
                "passphrase": "pp-10",
                "auth": "a-11",
                "key": "k-12",
                "clientSecret": "cs-13",
                "base_url": "https://u:pw-14@llm.example/v1",
                "signing_key": "sk-15",
                "ssh_key": "ssh-16",
                "proxy_authorization": "Basic 17",
                "session_cookie": "c-18",
                "auth_header": "h-19",
                "password_required": false,
                "max_tokens": 4096,
                "author": "ann",
                "access_tokens": ["t-20", "t-21"],
                "stream_url": "wss://relay.example/ws?region=eu&api_key=sk-25&access_token=t-26",
                "hook_url": "https://hooks.example/in?token=t-27",
            ]],
            "security": ["redact_secrets": true],
            "agent": ["max_turns": 90],
            // A header or variable as a pair: its value goes when its name is a credential's.
            "extra_headers": [["name": "Authorization", "value": "Bearer 22"], ["name": "Accept", "value": "json"]],
            "env_pairs": [["key": "OPENAI_API_KEY", "value": "sk-23"]],
            // A count in a pair named like tokens is no credential.
            "limits": [["name": "max_tokens", "value": 4096], ["key": "max_tokens", "value": 4096], ["name": "API_TOKEN", "value": "t-28"]],
            // Hermes' row for a variable says only whether it's set, by its name.
            "env_vars": [["key": "ELEVENLABS_API_KEY", "is_set": true, "prompt": "ElevenLabs", "value": "sk-24"]],
            // Text with a space in it loses them too, a space in them
            // included, and keeps the prose after a URL.
            "notes": "see https://ann:pw-29@docs.example/a b?api_key=sk-30&page=2 for more",
            "mirror": "https://bo:my pw-31@mirror.example/x",
            "relay_address": "https://relay.example/in?password=my pw-32&page=2",
            "nearby": "https://me:pw-33@host.example and mail bob@corp.example",
            "reminder": "Check https://example.com and ask alice@corp.example",
            "dashboard": "Open http://localhost:9119 and mail me@corp.example\nor see http://wiki:home\nadmin@corp.example",
            "access": "Docs at https://docs.example: ask bob@corp.example for access",
        ]
        let secrets = [
            "sk-live-1", "ghp-2", "Bearer three", "key-4", "sk-fallback-5", "sk-6", "k-7", "k-8",
            "p-9", "pp-10", "a-11", "k-12", "cs-13", "pw-14", "sk-15", "ssh-16", "Basic 17", "c-18", "h-19",
            "t-20", "t-21", "Bearer 22", "sk-23", "sk-24", "sk-25", "t-26", "t-27", "t-28", "pw-29", "sk-30", "pw-31",
            "pw-32", "pw-33",
        ]

        store.recordAnswer(config, route: AppState.KeptRoute.config, dashboardID: dashboard, profile: "default")

        let memory = try XCTUnwrap(store.keptAnswer(AppState.KeptRoute.config, dashboardID: dashboard, profile: "default"))
        let memoryText = try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: memory), encoding: .utf8))
        let file = store.keptAnswerFileURL(AppState.KeptRoute.config, dashboardID: dashboard, profile: "default")
        let text = try XCTUnwrap(String(data: Data(contentsOf: file), encoding: .utf8))
        for secret in secrets {
            XCTAssertFalse(memoryText.contains(secret), "memory: \(secret)")
            XCTAssertFalse(text.contains(secret), secret)
        }
        let next = OfflineChatCacheStore(directory: file.deletingLastPathComponent())
        let kept = try XCTUnwrap(next.keptAnswer(AppState.KeptRoute.config, dashboardID: dashboard, profile: "default"))
        XCTAssertEqual(kept["model"] as? [String: String], ["default": "m"])
        let github = (kept["mcp_servers"] as? [String: Any])?["github"] as? [String: Any]
        XCTAssertEqual(github?["env"] as? [String: String], [:])
        XCTAssertEqual(github?["headers"] as? [String: String], [:])
        XCTAssertEqual((kept["fallback_providers"] as? [[String: String]])?.first, ["provider": "custom", "model": "f"])
        XCTAssertEqual((kept["security"] as? [String: Bool])?["redact_secrets"], true, "A setting about secrets stays")
        XCTAssertEqual((kept["agent"] as? [String: Int])?["max_turns"], 90)
        let custom = try XCTUnwrap((kept["providers"] as? [String: Any])?["custom"] as? [String: Any])
        XCTAssertEqual(
            NSDictionary(dictionary: custom),
            [
                "base_url": "https://llm.example/v1", "stream_url": "wss://relay.example/ws?region=eu",
                "hook_url": "https://hooks.example/in", "password_required": false, "max_tokens": 4096, "author": "ann",
            ] as NSDictionary,
            "URLs without their user or a key in their query, true or false and numbers that only mention them, and a name that only starts like auth"
        )
        XCTAssertEqual(kept["notes"] as? String, "see https://docs.example/a b?api_key=&page=2 for more", "Text with a space keeps the rest")
        XCTAssertEqual(kept["mirror"] as? String, "https://mirror.example/x", "A space in the password")
        XCTAssertEqual(kept["relay_address"] as? String, "https://relay.example/in?password=&page=2", "and one in a query's credential")
        XCTAssertEqual(kept["nearby"] as? String, "https://host.example and mail bob@corp.example", "An address after the host stays")
        XCTAssertEqual(kept["reminder"] as? String, "Check https://example.com and ask alice@corp.example", "and so does one after a URL without a user")
        XCTAssertEqual(
            kept["dashboard"] as? String,
            "Open http://localhost:9119 and mail me@corp.example\nor see http://wiki:home\nadmin@corp.example",
            "A port isn't a password, and none runs past the line's end"
        )
        XCTAssertEqual(
            kept["access"] as? String,
            "Docs at https://docs.example: ask bob@corp.example for access",
            "nor starts with a space"
        )
        XCTAssertEqual(kept["extra_headers"] as? [[String: String]], [["name": "Authorization"], ["name": "Accept", "value": "json"]])
        XCTAssertEqual(
            (kept["limits"] as? [[String: Any]])?.map { NSDictionary(dictionary: $0) },
            [
                ["name": "max_tokens", "value": 4096] as NSDictionary,
                ["key": "max_tokens", "value": 4096] as NSDictionary,
                ["name": "API_TOKEN"] as NSDictionary,
            ],
            "A count keeps its name, by `name` or by `key`"
        )
        XCTAssertEqual(
            (kept["env_vars"] as? [[String: Any]])?.map { NSDictionary(dictionary: $0) },
            [["key": "ELEVENLABS_API_KEY", "is_set": true, "prompt": "ElevenLabs"] as NSDictionary],
            "A row saying whether a variable is set keeps its name"
        )
    }

    /// A schema's fields are named by config path, so a field about a key
    /// keeps its name; what each holds still goes through the filter, and
    /// only the names under `fields` are spared (#1533).
    func testAKeptSchemaKeepsItsFieldNames() throws {
        let store = makeStore()
        let dashboard = UUID()
        let schema: [String: Any] = [
            "fields": [
                "providers.custom.api_key": ["type": "string", "secret": true, "description": "The provider's key"],
                "model.default": ["type": "string", "options": ["a", "b"], "api_key": "sk-25"],
            ],
            "category_order": ["model", "providers"],
            "api_key": "sk-26",
        ]

        store.recordAnswer(schema, route: AppState.KeptRoute.configSchema, dashboardID: dashboard, profile: "default", namesUnder: ["fields"])

        let kept = try XCTUnwrap(store.keptAnswer(AppState.KeptRoute.configSchema, dashboardID: dashboard, profile: "default"))
        let fields = try XCTUnwrap(kept["fields"] as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["providers.custom.api_key", "model.default"], "Config paths, not credentials")
        XCTAssertEqual((fields["providers.custom.api_key"] as? [String: Any])?["secret"] as? Bool, true)
        XCTAssertNil((fields["model.default"] as? [String: Any])?["api_key"], "What a field holds is filtered")
        XCTAssertNil(kept["api_key"], "Only the names under fields are spared")
        XCTAssertEqual(kept["category_order"] as? [String], ["model", "providers"])
    }

    /// A copy keeps the last saved rows, mapping only those (issue 1725):
    /// rows that aren't saved, at the end, don't shorten it.
    func testACopyKeepsTheLastRowsItSaves() {
        let limit = OfflineChatCacheStore.maxMessagesPerTranscript
        var messages = (0..<(limit + 100)).map { index in
            ChatMessage(id: "m\(index)", role: index.isMultiple(of: 2) ? .user : .assistant, content: "row \(index)", timestamp: "\(index)")
        }
        messages.append(ChatMessage(id: "approval", role: .approval, content: "Approve?", timestamp: "x"))
        let rows = OfflineChatCacheStore.keptRows(of: messages)
        XCTAssertEqual(rows.count, limit)
        XCTAssertEqual(rows.first?.id, "m100")
        XCTAssertEqual(rows.last?.id, "m\(limit + 99)")
        XCTAssertEqual(OfflineChatCacheStore.keptRows(of: Array(messages.prefix(3))).map(\.id), ["m0", "m1", "m2"])
    }
}

/// Holds a catalog read until the test lets it go (issue 2706's tests).
private actor ChatListReadGate {
    private var blocking: Bool
    private(set) var fails = false
    private var reading = false
    private var held: CheckedContinuation<Void, Never>?
    private var readingWaiter: CheckedContinuation<Void, Never>?

    init(blocking: Bool) { self.blocking = blocking }

    func pass() async {
        reading = true
        readingWaiter?.resume()
        readingWaiter = nil
        guard blocking else { return }
        await withCheckedContinuation { held = $0 }
    }

    func untilReading() async {
        guard !reading else { return }
        await withCheckedContinuation { readingWaiter = $0 }
    }

    func block(failing: Bool = false) {
        blocking = true
        fails = failing
        reading = false
    }

    func release() {
        blocking = false
        held?.resume()
        held = nil
    }
}
