//
//  HermesInboxTests.swift
//  ConduitTests
//
//  Unit tests for Hermes scheduled-job Inbox decoding, scope isolation,
//  optimistic read/unread state, unsupported-server handling, and V2 tab/route
//  integration (issue #4143).
//

import XCTest
@testable import Conduit

final class HermesInboxTests: XCTestCase {
    /// Issue 5309: the rows drew the report's Markdown as written.
    func testPreviewDrawsFlattenedMarkdownAsPlainText() {
        XCTAssertEqual(HermesInboxItem.plainPreview("## Health check **All services are up.** - Last backup: 2:10 am - Certificates: valid for 71 days"), "Health check All services are up. - Last backup: 2:10 am - Certificates: valid for 71 days")
        XCTAssertEqual(HermesInboxItem.plainPreview("# Report ### Disks `/var` is 91% full"), "Report Disks /var is 91% full")
        XCTAssertEqual(HermesInboxItem.plainPreview("| Host | State | |---|:---:| | web | up |"), "Host · State · web · up")
        XCTAssertEqual(HermesInboxItem.plainPreview("```text all good ```"), "all good")
        XCTAssertEqual(HermesInboxItem.plainPreview("> - [The log](https://example.com/log) is clean"), "The log is clean")
        XCTAssertEqual(HermesInboxItem.plainPreview("Ticket # 4 is open in C# and a | b stays"), "Ticket # 4 is open in C# and a | b stays")
        XCTAssertEqual(HermesInboxItem.plainPreview("  Working...  "), "Working...")
        XCTAssertEqual(HermesInboxItem.plainPreview("~~~~ code here and more"), "code here and more")
        XCTAssertEqual(HermesInboxItem.plainPreview("```c# var x = 1;"), "var x = 1;")
        XCTAssertEqual(HermesInboxItem.plainPreview("```python3.11 import os"), "import os")
        XCTAssertEqual(HermesInboxItem.plainPreview(">= 3 hosts down"), ">= 3 hosts down")
    }

    /// What's in a code block or span is the report's own text: taking marks
    /// out of it changed it ("2**3" read as "23").
    func testPreviewKeepsCodeAsWritten() {
        XCTAssertEqual(HermesInboxItem.plainPreview("``` x = 2**3 + 4**5 ```"), "x = 2**3 + 4**5")
        XCTAssertEqual(HermesInboxItem.plainPreview("Changed: ```python class A: def __init__(self): pass ``` **Done**"), "Changed: class A: def __init__(self): pass Done")
        XCTAssertEqual(HermesInboxItem.plainPreview("```bash ## restart systemctl restart x ```"), "## restart systemctl restart x")
        XCTAssertEqual(HermesInboxItem.plainPreview("Copied ``` cp src/**/*.ts test/**/*.ts"), "Copied cp src/**/*.ts test/**/*.ts")
        XCTAssertEqual(HermesInboxItem.plainPreview("Use `handlers[name](event)` and `## Notes`"), "Use handlers[name](event) and ## Notes")
        XCTAssertEqual(HermesInboxItem.plainPreview("**Run `make **all**` now**"), "Run make **all** now")
        XCTAssertEqual(HermesInboxItem.plainPreview("| A | B | |:-:|--| | 1 | **2** |"), "A · B · 1 · 2")
        XCTAssertEqual(HermesInboxItem.plainPreview("| A | |---| | - | - |"), "A · - · -")
        // A backtick in it, a pipe beside a table, a fence closed by a longer one (issue 5350).
        XCTAssertEqual(HermesInboxItem.plainPreview("```python print('`'); x = 2**3 + 4**5 ``` **Done**"), "print('`'); x = 2**3 + 4**5 Done")
        XCTAssertEqual(HermesInboxItem.plainPreview("Run ``echo `2**3` 4**5`` **now**"), "Run echo `2**3` 4**5 now")
        XCTAssertEqual(HermesInboxItem.plainPreview("| A | |---| | `cat a | grep b` |"), "A · cat a | grep b")
        XCTAssertEqual(HermesInboxItem.plainPreview("~~~text x ~~~~ **Done**"), "x Done")
        XCTAssertEqual(HermesInboxItem.plainPreview("~~~~text x ~~~ y"), "x ~~~ y", "a shorter fence is the block's text")
        XCTAssertEqual(HermesInboxItem.plainPreview("Run `foo ``` 2**3 ``` 4**5` **now**"), "Run foo 2**3 4**5 now", "a block inside a span")
    }

    func testDecodesInboxListResponse() {
        let payload = AnyCodable.from([
            "items": [
                [
                    "session_id": "local-run-1",
                    "job_id": "job-1",
                    "job_name": "Release Brief",
                    "delivered_at": 1_765_000_000.5,
                    "preview": "All checks passed.",
                    "unread": true,
                    "running": false,
                ],
                [
                    "session_id": "local-run-2",
                    "job_id": "job-2",
                    "job_name": "",
                    "delivered_at": 1_765_000_100,
                    "preview": "  Working...  ",
                    "unread": false,
                    "running": true,
                ],
            ],
            "unread_count": 1,
        ])

        let response = HermesInboxListResponse.decode(from: payload)
        XCTAssertEqual(response.unreadCount, 1)
        XCTAssertEqual(response.items.count, 2)

        XCTAssertEqual(response.items[0].sessionID, "local-run-1")
        XCTAssertEqual(response.items[0].displayName, "Release Brief")
        XCTAssertEqual(response.items[0].deliveredAt.timeIntervalSince1970, 1_765_000_000.5, accuracy: 0.001)
        XCTAssertEqual(response.items[0].trimmedPreview, "All checks passed.")
        XCTAssertTrue(response.items[0].unread)
        XCTAssertFalse(response.items[0].running)

        XCTAssertEqual(response.items[1].sessionID, "local-run-2")
        XCTAssertEqual(response.items[1].displayName, "job-2")
        XCTAssertEqual(response.items[1].trimmedPreview, "Working...")
        XCTAssertFalse(response.items[1].unread)
        XCTAssertTrue(response.items[1].running)
    }

    func testOptimisticReadSurvivesStaleListAndRollsBackOnFailure() throws {
        let scope = HermesInboxState.scopeKey(dashboardID: UUID(), profile: "default")
        var state = HermesInboxState()
        state.enterScope(scope)

        let item1 = HermesInboxItem(
            sessionID: "s1", jobID: "j1", jobName: "Brief",
            deliveredAt: Date(timeIntervalSince1970: 100),
            preview: "Summary", unread: true, running: false
        )
        let item2 = HermesInboxItem(
            sessionID: "s2", jobID: "j2", jobName: "Build",
            deliveredAt: Date(timeIntervalSince1970: 200),
            preview: "Running", unread: true, running: true
        )
        state.applyList(HermesInboxListResponse(items: [item2, item1], unreadCount: 2), inScope: scope)
        XCTAssertTrue(state.available)
        XCTAssertTrue(state.loaded)
        XCTAssertEqual(state.unreadCount, 2)
        XCTAssertTrue(state.isRunningSession("s2"))
        XCTAssertFalse(state.isRunningSession("s1"))

        // Optimistically mark s1 read.
        let token = try XCTUnwrap(
            state.beginOptimisticRead(sessionID: "s1", read: true, inScope: scope)
        )
        XCTAssertEqual(state.unreadCount, 1)
        XCTAssertFalse(try XCTUnwrap(state.items.first(where: { $0.sessionID == "s1" })).unread)

        // A stale inbox.list still reporting s1 unread must not overwrite the optimistic write.
        state.applyList(HermesInboxListResponse(items: [item2, item1], unreadCount: 2), inScope: scope)
        XCTAssertEqual(state.unreadCount, 1)
        XCTAssertFalse(try XCTUnwrap(state.items.first(where: { $0.sessionID == "s1" })).unread)

        // Failure rolls back s1 to unread.
        state.rollbackOptimisticRead(sessionID: "s1", read: true, token: token, inScope: scope)
        XCTAssertEqual(state.unreadCount, 2)
        XCTAssertTrue(try XCTUnwrap(state.items.first(where: { $0.sessionID == "s1" })).unread)
    }

    func testAListUnderAPendingUnreadStepsASaturatedCountWithoutTrapping() throws {
        let scope = HermesInboxState.scopeKey(dashboardID: UUID(), profile: "default")
        var state = HermesInboxState()
        state.enterScope(scope)
        let item = HermesInboxItem(
            sessionID: "s1", jobID: "j1", jobName: "Brief",
            deliveredAt: Date(timeIntervalSince1970: 100),
            preview: "Summary", unread: false, running: false
        )
        state.applyList(HermesInboxListResponse(items: [item], unreadCount: .max), inScope: scope)
        _ = try XCTUnwrap(state.beginOptimisticRead(sessionID: "s1", read: false, inScope: scope))
        // a list that still has s1 read steps the merged count through the shared helper
        state.applyList(HermesInboxListResponse(items: [item], unreadCount: .max), inScope: scope)
        XCTAssertEqual(state.unreadCount, .max)
        XCTAssertTrue(try XCTUnwrap(state.items.first).unread)
    }

    func testOverlappingTogglesRestoreTheServersUnreadState() throws {
        let scope = HermesInboxState.scopeKey(dashboardID: UUID(), profile: "default")
        var state = HermesInboxState()
        state.enterScope(scope)
        let item = HermesInboxItem(
            sessionID: "s1", jobID: "j1", jobName: "Brief",
            deliveredAt: Date(timeIntervalSince1970: 100),
            preview: "Summary", unread: true, running: false
        )
        state.applyList(HermesInboxListResponse(items: [item], unreadCount: 1), inScope: scope)

        // Read, then Unread again before the first answer: both are in flight.
        let readToken = try XCTUnwrap(
            state.beginOptimisticRead(sessionID: "s1", read: true, inScope: scope)
        )
        let unreadToken = try XCTUnwrap(
            state.beginOptimisticRead(sessionID: "s1", read: false, inScope: scope)
        )
        XCTAssertEqual(state.unreadCount, 1)

        // The superseded first answer settles nothing.
        state.rollbackOptimisticRead(sessionID: "s1", read: true, token: readToken, inScope: scope)
        XCTAssertEqual(state.unreadCount, 1)

        // The newest failure restores what Hermes still has: unread, and the
        // count stays one (it must not grow because the row was already so).
        state.rollbackOptimisticRead(sessionID: "s1", read: false, token: unreadToken, inScope: scope)
        XCTAssertEqual(state.unreadCount, 1)
        XCTAssertTrue(try XCTUnwrap(state.items.first(where: { $0.sessionID == "s1" })).unread)
        XCTAssertTrue(state.pendingWrites.isEmpty)
    }

    func testNewerFailureLeavesAnOlderSuccessAuthoritative() throws {
        let scope = HermesInboxState.scopeKey(dashboardID: UUID(), profile: "default")
        var state = HermesInboxState()
        state.enterScope(scope)
        let item = HermesInboxItem(
            sessionID: "s1", jobID: "j1", jobName: "Brief",
            deliveredAt: Date(timeIntervalSince1970: 100),
            preview: "Summary", unread: true, running: false
        )
        state.applyList(HermesInboxListResponse(items: [item], unreadCount: 1), inScope: scope)

        let readToken = try XCTUnwrap(
            state.beginOptimisticRead(sessionID: "s1", read: true, inScope: scope)
        )
        let unreadToken = try XCTUnwrap(
            state.beginOptimisticRead(sessionID: "s1", read: false, inScope: scope)
        )
        // The newer write fails first; the older one had landed on Hermes
        // (read), so its later answer is the truth the row and count take.
        state.rollbackOptimisticRead(sessionID: "s1", read: false, token: unreadToken, inScope: scope)
        XCTAssertEqual(state.unreadCount, 1)
        XCTAssertTrue(try XCTUnwrap(state.items.first(where: { $0.sessionID == "s1" })).unread)

        state.confirmOptimisticRead(sessionID: "s1", unread: false, token: readToken, inScope: scope)
        XCTAssertEqual(state.unreadCount, 0)
        XCTAssertFalse(try XCTUnwrap(state.items.first(where: { $0.sessionID == "s1" })).unread)
    }

    func testOlderConfirmationCannotSettleANewerToggle() throws {
        let scope = HermesInboxState.scopeKey(dashboardID: UUID(), profile: "default")
        var state = HermesInboxState()
        state.enterScope(scope)
        let item = HermesInboxItem(
            sessionID: "s1", jobID: "j1", jobName: "Brief",
            deliveredAt: Date(timeIntervalSince1970: 100),
            preview: "Summary", unread: true, running: false
        )
        state.applyList(HermesInboxListResponse(items: [item], unreadCount: 1), inScope: scope)

        let readToken = try XCTUnwrap(
            state.beginOptimisticRead(sessionID: "s1", read: true, inScope: scope)
        )
        let unreadToken = try XCTUnwrap(
            state.beginOptimisticRead(sessionID: "s1", read: false, inScope: scope)
        )
        // Hermes confirms the read that the newer toggle superseded: the
        // newer optimistic unread stays, and the confirmed value becomes
        // the baseline a later failure restores.
        state.confirmOptimisticRead(sessionID: "s1", unread: false, token: readToken, inScope: scope)
        XCTAssertEqual(state.pendingWrites["s1"], true)
        XCTAssertEqual(state.unreadCount, 1)

        state.rollbackOptimisticRead(sessionID: "s1", read: false, token: unreadToken, inScope: scope)
        XCTAssertEqual(state.unreadCount, 0)
        XCTAssertFalse(try XCTUnwrap(state.items.first(where: { $0.sessionID == "s1" })).unread)
    }

    func testScopeSwitchAndUnsupportedServerResetState() {
        let dashA = UUID()
        let dashB = UUID()
        let scopeA = HermesInboxState.scopeKey(dashboardID: dashA, profile: "default")
        let scopeA2 = HermesInboxState.scopeKey(dashboardID: dashA, profile: "ops")
        let scopeB = HermesInboxState.scopeKey(dashboardID: dashB, profile: "default")

        var state = HermesInboxState()
        state.enterScope(scopeA)
        let item = HermesInboxItem(
            sessionID: "s1", jobID: "j1", jobName: "Brief",
            deliveredAt: Date(timeIntervalSince1970: 100),
            preview: "Hi", unread: true, running: false
        )
        state.applyList(HermesInboxListResponse(items: [item], unreadCount: 1), inScope: scopeA)
        XCTAssertTrue(state.available)
        XCTAssertEqual(state.items.count, 1)

        // Switching profile on the same dashboard keeps availability but clears items.
        state.enterScope(scopeA2, resetAvailability: false)
        XCTAssertTrue(state.available)
        XCTAssertFalse(state.loaded)
        XCTAssertTrue(state.items.isEmpty)

        // Late response from old scope is ignored.
        state.applyList(HermesInboxListResponse(items: [item], unreadCount: 1), inScope: scopeA)
        XCTAssertTrue(state.items.isEmpty)

        // Switching dashboards resets availability.
        state.enterScope(scopeB, resetAvailability: true)
        XCTAssertFalse(state.available)

        // Error before first load sets loadError; after a landed list, transient error keeps items.
        state.applyError("Network error", inScope: scopeB)
        XCTAssertEqual(state.loadError, "Network error")

        state.applyList(HermesInboxListResponse(items: [item], unreadCount: 1), inScope: scopeB)
        XCTAssertNil(state.loadError)
        state.applyError("Transient", inScope: scopeB)
        XCTAssertNil(state.loadError)
        XCTAssertEqual(state.items.count, 1)

        // Unsupported server (-32601) hides Inbox.
        state.applyUnsupported(inScope: scopeB)
        XCTAssertFalse(state.available)
        XCTAssertTrue(state.items.isEmpty)
        XCTAssertEqual(state.unreadCount, 0)
    }

    /// A dashboard switch while a read is in flight drops the optimistic count
    /// and the pending write with the old scope: the new dashboard's count is
    /// the server's, and the old write's late answers never touch it (#4765).
    func testADashboardSwitchDuringAnInFlightReadDropsItsOptimisticCount() throws {
        let scopeA = HermesInboxState.scopeKey(dashboardID: UUID(), profile: "default")
        let scopeB = HermesInboxState.scopeKey(dashboardID: UUID(), profile: "default")
        func item(_ id: String) -> HermesInboxItem {
            HermesInboxItem(
                sessionID: id, jobID: "j-\(id)", jobName: "Brief",
                deliveredAt: Date(timeIntervalSince1970: 100),
                preview: "Hi", unread: true, running: false
            )
        }
        var state = HermesInboxState()
        state.enterScope(scopeA)
        state.applyList(HermesInboxListResponse(items: [item("s1"), item("s2")], unreadCount: 2), inScope: scopeA)
        let token = try XCTUnwrap(state.beginOptimisticRead(sessionID: "s1", read: true, inScope: scopeA))
        XCTAssertEqual(state.unreadCount, 1, "optimistically one read")
        XCTAssertEqual(state.pendingWrites["s1"], false)

        // The switch drops the old scope's optimistic count and its in-flight write.
        state.enterScope(scopeB, resetAvailability: true)
        XCTAssertEqual(state.unreadCount, 0)
        XCTAssertTrue(state.items.isEmpty)
        XCTAssertTrue(state.pendingWrites.isEmpty)
        XCTAssertTrue(state.pendingBaselines.isEmpty)
        XCTAssertTrue(state.pendingWriteTokens.isEmpty)

        // The old write's late answers are ignored here, a confirm or a rollback alike.
        state.confirmOptimisticRead(sessionID: "s1", unread: false, token: token, inScope: scopeA)
        state.rollbackOptimisticRead(sessionID: "s1", read: true, token: token, inScope: scopeA)
        XCTAssertEqual(state.unreadCount, 0)

        // The new dashboard's list is its own count, adjusted by none of the old write.
        state.applyList(HermesInboxListResponse(items: [item("t1"), item("t2")], unreadCount: 2), inScope: scopeB)
        XCTAssertEqual(state.unreadCount, 2)
        XCTAssertEqual(state.items.map(\.sessionID), ["t1", "t2"])
        XCTAssertTrue(state.pendingWrites.isEmpty)
    }

    /// Sign-out clears everything the session showed, a toggle still in
    /// flight too, and asks the next sign-in whether Inbox is there (issue 4167).
    func testSignOutClearsRowsPendingWritesAndAvailability() throws {
        let scope = HermesInboxState.scopeKey(dashboardID: UUID(), profile: "default")
        var state = HermesInboxState()
        state.enterScope(scope)
        let item = HermesInboxItem(
            sessionID: "s1", jobID: "j1", jobName: "Brief",
            deliveredAt: Date(timeIntervalSince1970: 100),
            preview: "Hi", unread: true, running: false
        )
        state.applyList(HermesInboxListResponse(items: [item], unreadCount: 1), inScope: scope)
        state.applyError("Transient", inScope: scope)
        _ = try XCTUnwrap(state.beginOptimisticRead(sessionID: "s1", read: true, inScope: scope))
        XCTAssertEqual(state.pendingWrites.count, 1)
        XCTAssertNotNil(state.refreshError)

        state.resetForSignOut()

        XCTAssertTrue(state.items.isEmpty)
        XCTAssertEqual(state.unreadCount, 0)
        XCTAssertTrue(state.pendingWrites.isEmpty)
        XCTAssertTrue(state.pendingBaselines.isEmpty)
        XCTAssertTrue(state.pendingWriteTokens.isEmpty)
        XCTAssertFalse(state.loaded)
        XCTAssertNil(state.loadError)
        XCTAssertNil(state.refreshError)
        XCTAssertEqual(state.availability, .unknown)
        XCTAssertFalse(state.available)
    }

    func testAListReadStartedBeforeASettledWriteIsDropped() throws {
        let scope = HermesInboxState.scopeKey(dashboardID: UUID(), profile: "default")
        var state = HermesInboxState()
        state.enterScope(scope)
        let item = HermesInboxItem(
            sessionID: "s1", jobID: "j1", jobName: "Brief",
            deliveredAt: Date(timeIntervalSince1970: 100),
            preview: "Summary", unread: true, running: false
        )
        state.applyList(HermesInboxListResponse(items: [item], unreadCount: 1), inScope: scope)
        let fetchedAtEpoch = state.readStateEpoch

        // The user marks it read and Hermes confirms before the list returns.
        let token = try XCTUnwrap(
            state.beginOptimisticRead(sessionID: "s1", read: true, inScope: scope)
        )
        state.confirmOptimisticRead(sessionID: "s1", unread: false, token: token, inScope: scope)

        // The snapshot still says unread: it predates the write, so it's
        // dropped and read again rather than repainting the old flag.
        let stale = HermesInboxListResponse(items: [item], unreadCount: 1)
        XCTAssertFalse(state.applyList(stale, inScope: scope, fetchedAtEpoch: fetchedAtEpoch))
        XCTAssertFalse(try XCTUnwrap(state.items.first(where: { $0.sessionID == "s1" })).unread)

        // A snapshot with nothing settled after it is accepted.
        XCTAssertTrue(state.applyList(stale, inScope: scope, fetchedAtEpoch: state.readStateEpoch))
    }

    func testAFailedRefreshKeepsRowsAndSaysSoUntilOneSucceeds() {
        let scope = HermesInboxState.scopeKey(dashboardID: UUID(), profile: "default")
        var state = HermesInboxState()
        state.enterScope(scope)
        let item = HermesInboxItem(
            sessionID: "s1", jobID: "j1", jobName: "Brief",
            deliveredAt: Date(timeIntervalSince1970: 100),
            preview: "Summary", unread: true, running: false
        )
        state.applyList(HermesInboxListResponse(items: [item], unreadCount: 1), inScope: scope)

        state.applyError("Network error", inScope: scope)
        XCTAssertEqual(state.refreshError, "Network error")
        XCTAssertNil(state.loadError)
        XCTAssertEqual(state.items.count, 1)

        state.applyList(HermesInboxListResponse(items: [item], unreadCount: 1), inScope: scope)
        XCTAssertNil(state.refreshError)
    }

    func testAnEmptyInboxReportsAndClearsAFailedRefresh() {
        let scope = HermesInboxState.scopeKey(dashboardID: UUID(), profile: "default")
        var state = HermesInboxState()
        state.enterScope(scope)
        state.applyList(HermesInboxListResponse(items: [], unreadCount: 0), inScope: scope)
        XCTAssertTrue(state.loaded)
        XCTAssertTrue(state.items.isEmpty)

        // The empty state says the refresh failed too, not only the list.
        state.applyError("Network error", inScope: scope)
        XCTAssertEqual(state.refreshError, "Network error")

        state.applyList(HermesInboxListResponse(items: [], unreadCount: 0), inScope: scope)
        XCTAssertNil(state.refreshError)
    }

    func testAKeptDashboardTakesTheServerStateForAnUnsettledToggle() throws {
        let scope = HermesInboxState.scopeKey(dashboardID: UUID(), profile: "default")
        var state = HermesInboxState()
        state.enterScope(scope)
        let item = HermesInboxItem(
            sessionID: "s1", jobID: "j1", jobName: "Brief",
            deliveredAt: Date(timeIntervalSince1970: 100),
            preview: "Summary", unread: true, running: false
        )
        state.applyList(HermesInboxListResponse(items: [item], unreadCount: 1), inScope: scope)

        _ = try XCTUnwrap(state.beginOptimisticRead(sessionID: "s1", read: true, inScope: scope))
        XCTAssertEqual(state.unreadCount, 0)

        // The dashboard is left while the write is still out: its copy shows
        // what Hermes had, not the toggle whose answer can't reach it.
        let kept = state.settledSnapshot()
        XCTAssertEqual(kept.unreadCount, 1)
        XCTAssertTrue(try XCTUnwrap(kept.items.first(where: { $0.sessionID == "s1" })).unread)
        XCTAssertTrue(kept.pendingWrites.isEmpty)

        // The live state keeps its optimistic value meanwhile.
        XCTAssertEqual(state.unreadCount, 0)
    }

    func testInboxTabAndReopenedConversationFollowAvailability() {
        XCTAssertTrue(V2Tab.inbox.isPage)
        XCTAssertTrue(V2Tab.chatTabs.contains(.inbox))
        XCTAssertEqual(V2Tab.conversationTab(selected: .inbox, isBotsChat: false), .inbox)
        XCTAssertEqual(V2Tab.conversationTab(selected: .inbox, isBotsChat: false, fromPageTab: false), .chats)

        let layout = V2TabLayout(stored: ["inbox", "chats", "bots", "tasks", "settings"])
        XCTAssertEqual(layout.first, .inbox)
        XCTAssertEqual(layout.first(without: [.inbox]), .chats)
        // Places, which this list from before it leaves out, takes Tasks' place.
        XCTAssertEqual(layout.bar(selected: .chats, without: [.inbox]), [.chats, .bots, .places, .settings])

        let stored = V2ReopenedConversation.record(showing: .inbox, path: [.conversation], roomID: nil)
        XCTAssertEqual(
            V2ReopenedConversation.launch(stored: stored, lastChat: .dashboard, hasSavedCopy: false, projects: [], showsPulse: false, showsInbox: true),
            V2ReopenedConversation.Launch(tab: .inbox, path: [.conversation])
        )
        // Gone on this server: the chat comes back on Chats instead.
        XCTAssertEqual(
            V2ReopenedConversation.launch(stored: stored, lastChat: .dashboard, hasSavedCopy: false, projects: [], showsPulse: false, showsInbox: false),
            V2ReopenedConversation.Launch(tab: .chats, path: [.conversation])
        )

        // A room saved on Inbox keeps its room and path on Chats. `record`
        // keeps only a path ending in the conversation route.
        let room = V2ReopenedConversation.record(showing: .inbox, path: [.conversation], roomID: "room-1")
        XCTAssertEqual(
            V2ReopenedConversation.launch(stored: room, lastChat: .dashboard, hasSavedCopy: false, projects: [], showsPulse: false, showsInbox: true),
            V2ReopenedConversation.Launch(tab: .inbox, path: [], roomID: "room-1")
        )
        XCTAssertEqual(
            V2ReopenedConversation.launch(stored: room, lastChat: .dashboard, hasSavedCopy: false, projects: [], showsPulse: false, showsInbox: false),
            V2ReopenedConversation.Launch(tab: .chats, path: [], roomID: "room-1")
        )
    }

    // MARK: - All profiles (issue 4615)

    func testAllProfilesReadsOneScopeWhateverTheOrder() {
        let id = UUID()
        XCTAssertEqual(HermesInboxState.scopeKey(dashboardID: id, profiles: ["default", "rei"]),
                       HermesInboxState.scopeKey(dashboardID: id, profiles: ["Rei", "default"]),
                       "A switch between two profiles All lists keeps the rows")
        XCTAssertNotEqual(HermesInboxState.scopeKey(dashboardID: id, profiles: ["default", "rei"]),
                          HermesInboxState.scopeKey(dashboardID: id, profiles: ["default"]))
        XCTAssertEqual(HermesInboxState.scopeKey(dashboardID: id, profile: "  "),
                       HermesInboxState.scopeKey(dashboardID: id, profile: "default"))
    }

    func testSeveralProfilesListsMergeNewestFirstWithTheirProfiles() {
        let brief = HermesInboxItem(sessionID: "s1", jobID: "j1", jobName: "Brief",
                                    deliveredAt: Date(timeIntervalSince1970: 100), preview: "", unread: true, running: false)
        let build = HermesInboxItem(sessionID: "s2", jobID: "j2", jobName: "Build",
                                    deliveredAt: Date(timeIntervalSince1970: 300), preview: "", unread: false, running: false)
        let mail = HermesInboxItem(sessionID: "s3", jobID: "j3", jobName: "Mail",
                                   deliveredAt: Date(timeIntervalSince1970: 200), preview: "", unread: true, running: false)
        let merged = HermesInboxListResponse.merging([
            (profile: "default", response: HermesInboxListResponse(items: [brief], unreadCount: 1)),
            (profile: "rei", response: HermesInboxListResponse(items: [build, mail], unreadCount: 4)),
        ])
        XCTAssertEqual(merged.items.map(\.sessionID), ["s2", "s3", "s1"])
        XCTAssertEqual(merged.items.map(\.profile), ["rei", "rei", "default"])
        XCTAssertEqual(merged.unreadCount, 5)
    }

    func testSameSecondRunsKeepOneOrderWhicheverProfileAnsweredFirst() {
        let at = Date(timeIntervalSince1970: 100)
        let a = HermesInboxItem(sessionID: "a", jobID: "j1", jobName: "A", deliveredAt: at, preview: "", unread: false, running: false)
        let b = HermesInboxItem(sessionID: "b", jobID: "j2", jobName: "B", deliveredAt: at, preview: "", unread: false, running: false)
        let one = HermesInboxListResponse.merging([
            (profile: "rei", response: HermesInboxListResponse(items: [b], unreadCount: 0)),
            (profile: "default", response: HermesInboxListResponse(items: [a], unreadCount: 0)),
        ])
        let other = HermesInboxListResponse.merging([
            (profile: "default", response: HermesInboxListResponse(items: [a], unreadCount: 0)),
            (profile: "rei", response: HermesInboxListResponse(items: [b], unreadCount: 0)),
        ])
        XCTAssertEqual(one.items.map(\.sessionID), ["a", "b"])
        XCTAssertEqual(other.items.map(\.sessionID), ["a", "b"])
    }

    @MainActor
    func testAnotherProfilesRunIsReadInItsOwnProfile() {
        XCTAssertNil(AppState.hermesInboxRPCProfile(nil, client: "rei"))
        XCTAssertNil(AppState.hermesInboxRPCProfile("Rei", client: "rei"))
        XCTAssertNil(AppState.hermesInboxRPCProfile("default", client: nil))
        XCTAssertEqual(AppState.hermesInboxRPCProfile("rei", client: nil), "rei")
        XCTAssertEqual(AppState.hermesInboxRPCProfile("default", client: "rei"), "default")
    }

    /// Only the profile in use answering -32601 hides the Inbox: another
    /// profile's wrapped answer reads as a failed refresh (#4738's reviews).
    @MainActor
    func testAnotherProfilesMissingMethodIsAFailedRefreshNotUnsupported() {
        let missing = RpcError(code: -32601, message: "Method not found: inbox.list")
        XCTAssertTrue(HermesClient.isMissingRPCMethod(missing))
        XCTAssertFalse(HermesClient.isMissingRPCMethod(AppState.HermesInboxOtherProfileFailure(underlying: missing)))
    }

    /// Another combined dashboard's runs list beside the screen's, tagged
    /// with their dashboard and profile, newest first, their unread added;
    /// a dashboard that couldn't be read keeps the runs it showed last; a
    /// run already listed (one Hermes read through two addresses) is listed
    /// once, its unread counted once, so a read or open reaches one dashboard.
    func testOtherCombinedDashboardsRunsListBesideTheScreens() {
        let far = UUID(), down = UUID()
        func run(_ id: String, at: TimeInterval, unread: Bool) -> HermesInboxItem {
            HermesInboxItem(sessionID: id, jobID: "j", jobName: id, deliveredAt: Date(timeIntervalSince1970: at),
                            preview: "", unread: unread, running: false)
        }
        let own = HermesInboxListResponse(items: [run("s1", at: 100, unread: true)], unreadCount: 1)
        var shownBefore = run("s9", at: 50, unread: true)
        shownBefore.dashboardID = down
        shownBefore.profile = "default"
        let merged = own.addingFar(
            [(dashboard: far, profile: "atlas", response: HermesInboxListResponse(
                items: [run("s1", at: 300, unread: true), run("s2", at: 200, unread: true)], unreadCount: 3))],
            kept: [shownBefore]
        )
        XCTAssertEqual(merged.items.map(\.sessionID), ["s2", "s1", "s9"], "s1 is the screen's, listed once")
        XCTAssertEqual(merged.items.map(\.dashboardID), [far, nil, down])
        XCTAssertEqual(merged.items.map(\.profile), ["atlas", nil, "default"])
        XCTAssertEqual(merged.unreadCount, 4, "1 here, 3 there less its copy of s1, the kept one's 1")
        XCTAssertEqual(own.addingFar([]), own, "none beside it: the screen's list as it was")
        var keptTwin = run("s1", at: 300, unread: true)
        keptTwin.dashboardID = down
        let twinKept = own.addingFar([], kept: [keptTwin])
        XCTAssertEqual(twinKept.items.map(\.dashboardID), [nil], "a twin's kept copy of a run listed here goes")
        XCTAssertEqual(twinKept.unreadCount, 1)
    }

    /// Unread counts that add past Int.max saturate instead of trapping.
    func testMergedUnreadCountsSaturate() {
        let big = HermesInboxListResponse(items: [], unreadCount: Int.max)
        let one = HermesInboxListResponse(items: [], unreadCount: 1)
        XCTAssertEqual(HermesInboxListResponse.merging([(profile: "a", response: big), (profile: "b", response: one)]).unreadCount, Int.max)
        XCTAssertEqual(HermesInboxListResponse.merging([(profile: "a", response: one), (profile: "b", response: one)]).unreadCount, 2)
    }

    // MARK: - By day, and a report deleted (issues 5309, 5336)

    private func dated(_ id: String, _ date: Date, unread: Bool = false, running: Bool = false) -> HermesInboxItem {
        HermesInboxItem(sessionID: id, jobID: "j", jobName: "Brief", deliveredAt: date, preview: "", unread: unread, running: running)
    }

    func testRunsGroupByTheDayTheyArrivedInTheListsOrder() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        func at(_ day: Int, _ hour: Int) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour)) ?? .distantPast
        }
        let days = HermesInboxDay.grouping([
            dated("a", at(28, 8)), dated("b", at(28, 0)), dated("c", at(27, 23)), dated("d", Date(timeIntervalSince1970: 0))
        ], calendar: calendar)

        XCTAssertEqual(days.map { $0.items.map(\.sessionID) }, [["a", "b"], ["c"], ["d"]])
        XCTAssertEqual(days.map(\.day), [at(28, 0), at(27, 0), nil])
        // A day keeps its identity when its first run goes, and one the list
        // comes back to is told apart.
        let again = HermesInboxDay.grouping([
            dated("b", at(28, 0)), dated("c", at(27, 23)), dated("e", at(28, 2))
        ], calendar: calendar)
        XCTAssertEqual(again.prefix(2).map(\.id), days.prefix(2).map(\.id))
        XCTAssertEqual(Set(again.map(\.id)).count, 3)
    }

    func testAForgottenRunTakesItsUnreadAndDropsAListAskedForBefore() {
        var state = HermesInboxState()
        let scope = HermesInboxState.scopeKey(dashboardID: nil, profile: "default")
        state.enterScope(scope)
        let gone = dated("a", Date(), unread: true)
        let list = HermesInboxListResponse(items: [gone, dated("b", Date())], unreadCount: 3)
        state.applyList(list, inScope: scope)
        let asked = state.readStateEpoch

        state.forget(gone, inScope: "another")
        XCTAssertEqual(state.items.count, 2)
        state.forget(gone, inScope: scope)

        XCTAssertEqual(state.items.map(\.sessionID), ["b"])
        XCTAssertEqual(state.unreadCount, 2)
        XCTAssertFalse(state.applyList(list, inScope: scope, fetchedAtEpoch: asked))
        XCTAssertEqual(state.items.map(\.sessionID), ["b"])
    }
}
