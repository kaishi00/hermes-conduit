import XCTest
@testable import Conduit

final class ChatReadStateTests: XCTestCase {
    private let profile = "default"
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func row(
        _ id: String,
        count: Int?,
        unread: Bool? = nil,
        lastActivityAt: TimeInterval? = nil,
        watermark: Double? = nil,
        lineageRoot: String? = nil
    ) -> SessionSummary {
        SessionSummary(
            id: id,
            alternateIds: [],
            title: id,
            model: "Hermes",
            updatedLabel: "",
            lastActivityAt: lastActivityAt,
            profile: profile,
            source: .chat,
            isActive: false,
            isArchived: false,
            messageCount: count,
            isUnread: unread,
            readWatermark: watermark,
            lineageRootId: lineageRoot
        )
    }

    func testFirstSightSeedsAsRead() {
        var state = ChatReadState()
        let session = row("a", count: 7)
        state.observe([session], profile: profile, now: t0)
        XCTAssertFalse(state.isUnread(session, profile: profile, now: t0))
    }

    func testNewMessagesAfterSeedAreUnreadUntilSeen() {
        var state = ChatReadState()
        state.observe([row("a", count: 7)], profile: profile, now: t0)
        let grown = row("a", count: 9)
        state.observe([grown], profile: profile, now: t0)
        XCTAssertTrue(state.isUnread(grown, profile: profile, now: t0))

        state.markSeen(grown, profile: profile, at: t0)
        XCTAssertFalse(state.isUnread(grown, profile: profile, now: t0))
    }

    func testHermesFlagAloneMakesARowUnread() {
        var state = ChatReadState()
        let flagged = row("a", count: 3, unread: true)
        state.observe([flagged], profile: profile, now: t0)
        XCTAssertTrue(state.isUnread(flagged, profile: profile, now: t0))
        XCTAssertTrue(state.serverUnread(flagged, profile: profile, now: t0))
    }

    func testOwnWriteOutranksAStaleListingUntilConfirmedOrLapsed() {
        var state = ChatReadState()
        let flagged = row("a", count: 3, unread: true)
        state.observe([flagged], profile: profile, now: t0)
        state.markSeen(flagged, profile: profile, at: t0)
        state.recordServerWrite(flagged, profile: profile, unread: false, at: t0)

        // A listing fetched before the PATCH landed still says unread.
        state.observe([flagged], profile: profile, now: t0.addingTimeInterval(1))
        XCTAssertFalse(state.isUnread(flagged, profile: profile, now: t0.addingTimeInterval(1)))

        // A confirming listing retires the pending value.
        let confirmed = row("a", count: 3, unread: false)
        state.observe([confirmed], profile: profile, now: t0.addingTimeInterval(2))
        XCTAssertTrue(state.pendingServerValues.isEmpty)
        XCTAssertFalse(state.isUnread(confirmed, profile: profile, now: t0.addingTimeInterval(2)))
    }

    func testLapsedWriteYieldsToTheListing() {
        var state = ChatReadState()
        let flagged = row("a", count: 3, unread: true)
        state.recordServerWrite(flagged, profile: profile, unread: false, at: t0)
        let later = t0.addingTimeInterval(ChatReadState.pendingServerValueLifetime + 1)
        XCTAssertTrue(state.isUnread(flagged, profile: profile, now: later))
    }

    func testMarkUnreadSticksUntilSeen() {
        var state = ChatReadState()
        let session = row("a", count: 4)
        state.observe([session], profile: profile, now: t0)
        state.markUnread(session, profile: profile)
        XCTAssertTrue(state.isUnread(session, profile: profile, now: t0))
        XCTAssertTrue(state.isMarkedUnread(session, profile: profile))

        state.markSeen(session, profile: profile, at: t0)
        XCTAssertFalse(state.isUnread(session, profile: profile, now: t0))
        XCTAssertNil(state.ledger.markedUnread[profile])
    }

    func testLeavingAChatAdoptsItsLaggingCountButNotLaterActivity() {
        var state = ChatReadState()
        state.observe([row("a", count: 4)], profile: profile, now: t0)
        // The user watched their own turn finish, then switched away.
        state.markSeen(row("a", count: 4), profile: profile, at: t0)
        let ownTurn = row("a", count: 6, lastActivityAt: t0.timeIntervalSince1970 - 2)
        state.observe([ownTurn], profile: profile, now: t0.addingTimeInterval(10))
        XCTAssertFalse(state.isUnread(ownTurn, profile: profile, now: t0))

        // A reply that lands after they left stays unread.
        state.markSeen(ownTurn, profile: profile, at: t0)
        let laterReply = row("a", count: 8, lastActivityAt: t0.timeIntervalSince1970 + 60)
        state.observe([laterReply], profile: profile, now: t0.addingTimeInterval(70))
        XCTAssertTrue(state.isUnread(laterReply, profile: profile, now: t0.addingTimeInterval(70)))
    }

    /// Leaving a chat moments after opening it still counts the turn that
    /// ran in between: the leave restamps the seen moment.
    func testLeavingRightAfterOpeningCountsTheTurnInBetween() {
        let opened = row("a", count: 4)
        let turn = row("a", count: 6, lastActivityAt: t0.timeIntervalSince1970 + 40)
        let leftAt = t0.addingTimeInterval(50)

        var restamped = ChatReadState()
        restamped.observe([opened], profile: profile, now: t0)
        restamped.markSeen(opened, profile: profile, at: t0)
        restamped.markSeen(opened, profile: profile, at: leftAt, restamp: true)
        restamped.observe([turn], profile: profile, now: leftAt.addingTimeInterval(1))
        XCTAssertFalse(restamped.isUnread(turn, profile: profile, now: leftAt.addingTimeInterval(1)))

        // An ordinary re-look inside a minute keeps the first moment.
        var kept = ChatReadState()
        kept.observe([opened], profile: profile, now: t0)
        kept.markSeen(opened, profile: profile, at: t0)
        kept.markSeen(opened, profile: profile, at: leftAt)
        kept.observe([turn], profile: profile, now: leftAt.addingTimeInterval(1))
        XCTAssertTrue(kept.isUnread(turn, profile: profile, now: leftAt.addingTimeInterval(1)))
    }

    /// A listing that predates the turn (or a local edit of the catalog)
    /// doesn't use up the seen moment before the real count arrives.
    func testAStaleListingDoesNotSpendTheSeenMoment() {
        var state = ChatReadState()
        state.observe([row("a", count: 4)], profile: profile, now: t0)
        state.markSeen(row("a", count: 4), profile: profile, at: t0)
        state.observe([row("a", count: 4, lastActivityAt: t0.timeIntervalSince1970 - 30)], profile: profile, now: t0.addingTimeInterval(1))
        let current = row("a", count: 6, lastActivityAt: t0.timeIntervalSince1970 - 1)
        state.observe([current], profile: profile, now: t0.addingTimeInterval(2))
        XCTAssertFalse(state.isUnread(current, profile: profile, now: t0.addingTimeInterval(2)))
    }

    func testObserveReportsRowsSeenThroughTheirLatestActivity() {
        var state = ChatReadState()
        state.observe([row("seen", count: 2), row("later", count: 2), row("other", count: 2)], profile: profile, now: t0)
        state.markSeen(row("seen", count: 2), profile: profile, at: t0)
        state.markSeen(row("later", count: 2), profile: profile, at: t0)

        let reported = state.observe([
            row("seen", count: 4, unread: true, lastActivityAt: t0.timeIntervalSince1970 - 1, watermark: 1_799_999_000),
            row("later", count: 4, unread: true, lastActivityAt: t0.timeIntervalSince1970 + 60, watermark: 1_799_999_000),
            row("other", count: 4, unread: true, lastActivityAt: t0.timeIntervalSince1970 - 1, watermark: 1_799_999_000),
        ], profile: profile, now: t0.addingTimeInterval(70))

        XCTAssertEqual(reported, ["seen"])
    }

    func testOnlyAZeroWatermarkIsAnExplicitHermesMark() {
        let state = ChatReadState()
        let marked = row("a", count: 3, unread: true, watermark: 0)
        let organic = row("b", count: 3, unread: true, watermark: 1_799_999_000)
        XCTAssertTrue(state.isExplicitlyUnread(marked, profile: profile, now: t0))
        XCTAssertFalse(state.isExplicitlyUnread(organic, profile: profile, now: t0))
        XCTAssertTrue(state.isUnread(organic, profile: profile, now: t0))
    }

    func testLocalMarkSurvivesUntilAListingConfirmsHermesHoldsIt() {
        var state = ChatReadState()
        let session = row("a", count: 3)
        state.observe([session], profile: profile, now: t0)
        state.markUnread(session, profile: profile)
        state.recordServerWrite(session, profile: profile, unread: true, at: t0)

        // A gateway that accepts the write but never reports the flag.
        let later = t0.addingTimeInterval(ChatReadState.pendingServerValueLifetime + 5)
        state.observe([row("a", count: 3, unread: false)], profile: profile, now: later)
        XCTAssertTrue(state.isUnread(session, profile: profile, now: later))

        // A listing that confirms it retires the local stand-in.
        state.recordServerWrite(session, profile: profile, unread: true, at: later)
        let confirmed = row("a", count: 3, unread: true, watermark: 0)
        state.observe([confirmed], profile: profile, now: later.addingTimeInterval(1))
        XCTAssertFalse(state.isMarkedUnread(session, profile: profile))
        XCTAssertTrue(state.isUnread(confirmed, profile: profile, now: later.addingTimeInterval(1)))
    }

    func testAFailedOlderWriteDoesNotDiscardANewerOne() {
        var state = ChatReadState()
        let session = row("a", count: 3, unread: true)
        let first = state.recordServerWrite(session, profile: profile, unread: true, at: t0)
        state.recordServerWrite(session, profile: profile, unread: false, at: t0)
        state.discardServerWrite(session, profile: profile, generation: first)
        XCTAssertFalse(state.serverUnread(session, profile: profile, now: t0))
    }

    func testPassiveCatchUpWaitsBeforeRewritingAnUnconfirmedFlag() {
        var state = ChatReadState()
        let session = row("a", count: 3, unread: true, watermark: 1_799_999_000)
        XCTAssertTrue(state.mayRewritePassively(session, profile: profile, now: t0))
        state.recordServerWrite(session, profile: profile, unread: false, at: t0)
        XCTAssertFalse(state.mayRewritePassively(session, profile: profile, now: t0.addingTimeInterval(60)))
        XCTAssertTrue(state.mayRewritePassively(
            session,
            profile: profile,
            now: t0.addingTimeInterval(ChatReadState.passiveRewriteInterval)
        ))
    }

    func testAConfirmedWriteAllowsTheNextPassiveRewrite() {
        var state = ChatReadState()
        let session = row("a", count: 3, unread: true, watermark: 1_799_999_000)
        state.recordServerWrite(session, profile: profile, unread: false, at: t0)
        state.observe([row("a", count: 3, unread: false, watermark: 1_800_000_000)], profile: profile, now: t0.addingTimeInterval(2))
        XCTAssertTrue(state.mayRewritePassively(session, profile: profile, now: t0.addingTimeInterval(60)))
    }

    func testALocalReadHidesAStaleFlagWithoutAWrite() {
        var state = ChatReadState()
        let session = row("a", count: 3, unread: true, watermark: 1_799_999_000)
        state.recordLocalRead(session, profile: profile, at: t0)
        XCTAssertFalse(state.isUnread(session, profile: profile, now: t0.addingTimeInterval(1)))
        XCTAssertTrue(state.mayRewritePassively(session, profile: profile, now: t0))
    }

    func testALeftChatWithoutATimestampKeepsNewMessagesUnread() {
        var state = ChatReadState()
        state.observe([row("a", count: 4)], profile: profile, now: t0)
        state.markSeen(row("a", count: 4), profile: profile, at: t0)
        let grown = row("a", count: 6)
        state.observe([grown], profile: profile, now: t0.addingTimeInterval(10))
        XCTAssertTrue(state.isUnread(grown, profile: profile, now: t0.addingTimeInterval(10)))
    }

    func testStalePendingEntriesArePruned() {
        var state = ChatReadState()
        let gone = row("gone", count: 3)
        state.markSeen(gone, profile: profile, at: t0)
        state.recordServerWrite(gone, profile: profile, unread: true, at: t0)
        state.observe([], profile: profile, now: t0.addingTimeInterval(ChatReadState.seenPendingRefreshLifetime + 1))
        XCTAssertTrue(state.pendingServerValues.isEmpty)
        XCTAssertTrue(state.seenPendingRefresh.isEmpty)
    }

    func testCompressionKeepsReadStateThroughTheLineageRoot() {
        var state = ChatReadState()
        state.observe([row("root", count: 10)], profile: profile, now: t0)
        let tip = row("tip", count: 10, lineageRoot: "root")
        state.observe([tip], profile: profile, now: t0)
        XCTAssertFalse(state.isUnread(tip, profile: profile, now: t0))
        XCTAssertEqual(ChatReadState.durableID(for: tip), "root")
    }

    func testProfilesDoNotShareState() {
        var state = ChatReadState()
        let session = row("a", count: 2)
        state.observe([session], profile: "work", now: t0)
        state.markUnread(session, profile: "work")
        XCTAssertTrue(state.isUnread(session, profile: "work", now: t0))
        XCTAssertFalse(state.isUnread(session, profile: profile, now: t0))
    }

    func testForgetDropsEverything() {
        var state = ChatReadState()
        let session = row("a", count: 2)
        state.observe([session], profile: profile, now: t0)
        state.markUnread(session, profile: profile)
        state.recordServerWrite(session, profile: profile, unread: true, at: t0)
        state.recordServerWrite(session, profile: profile, unread: false, at: t0)
        state.recordDesktopViews(["a": 100, "other": 100], profile: profile)
        state.forget(session, profile: profile)
        XCTAssertTrue(state.sharedReads.isEmpty)
        XCTAssertNil(state.ledger.seenCounts[profile]?["a"])
        XCTAssertFalse(state.isMarkedUnread(session, profile: profile))
        XCTAssertTrue(state.pendingServerValues.isEmpty)
        XCTAssertTrue(state.lastWriteAttempts.isEmpty)
        XCTAssertEqual(state.desktopSeenThrough[profile], ["other": 100])
    }

    func testLedgerRoundTripsThroughJSON() throws {
        var state = ChatReadState()
        let session = row("a", count: 2)
        state.observe([session], profile: profile, now: t0)
        state.markUnread(session, profile: profile)
        let data = try JSONEncoder().encode(state.ledger)
        XCTAssertEqual(try JSONDecoder().decode(ChatReadLedger.self, from: data), state.ledger)
    }

    func testActivityWhileDesktopHadTheChatIsSeen() {
        var state = ChatReadState()
        state.observe([row("a", count: 4, lastActivityAt: 100)], profile: profile, now: t0)
        state.recordDesktopViews(["a": 200], profile: profile)

        let replyWhileOpen = row("a", count: 6, lastActivityAt: 150)
        state.observe([replyWhileOpen], profile: profile, now: t0)
        XCTAssertFalse(state.isUnread(replyWhileOpen, profile: profile, now: t0))

        // A reply after Desktop moved on stays unread.
        let replyAfter = row("a", count: 8, lastActivityAt: 250)
        state.observe([replyAfter], profile: profile, now: t0)
        XCTAssertTrue(state.isUnread(replyAfter, profile: profile, now: t0))
    }

    func testDesktopViewCoversHermesActivityFlagButNotItsMark() {
        var state = ChatReadState()
        // Conduit stamped both chats read at 100; replies landed at 150.
        let flagged = row("a", count: 4, unread: true, lastActivityAt: 150, watermark: 100)
        let marked = row("b", count: 4, unread: true, lastActivityAt: 150, watermark: 0)
        state.observe([flagged, marked], profile: profile, now: t0)
        XCTAssertTrue(state.isUnread(flagged, profile: profile, now: t0))

        state.recordDesktopViews(["a": 200, "b": 200], profile: profile)
        XCTAssertFalse(state.isUnread(flagged, profile: profile, now: t0), "Desktop had it when the reply landed")
        XCTAssertTrue(state.serverUnread(flagged, profile: profile, now: t0), "Opening it here still clears Hermes' flag")
        XCTAssertTrue(state.isUnread(marked, profile: profile, now: t0), "Mark as unread outranks Desktop")

        let later = row("a", count: 4, unread: true, lastActivityAt: 250, watermark: 100)
        XCTAssertTrue(state.isUnread(later, profile: profile, now: t0))
    }

    func testDesktopViewsMatchAStoredIdAliasAndKeepTheLatestTime() {
        var state = ChatReadState()
        state.observe([row("rt-1", count: 2, lastActivityAt: 100)], profile: profile, now: t0)
        state.recordDesktopViews(["stored-1": 300], profile: profile)
        state.recordDesktopViews(["stored-1": 200], profile: profile)
        var grown = row("rt-1", count: 5, lastActivityAt: 290)
        grown.storedSessionId = "stored-1"
        state.observe([grown], profile: profile, now: t0)
        XCTAssertFalse(state.isUnread(grown, profile: profile, now: t0))
        XCTAssertEqual(state.desktopSeenTime(for: grown, profile: profile), 300)
    }

    func testADesktopViewNeedsAnActivityTimeAndLeavesMarksAlone() {
        var state = ChatReadState()
        state.observe([row("a", count: 2), row("b", count: 2, lastActivityAt: 100)], profile: profile, now: t0)
        state.recordDesktopViews(["a": 500, "b": 500], profile: profile)
        let undated = row("a", count: 4)
        let marked = row("b", count: 2, lastActivityAt: 100)
        state.markUnread(marked, profile: profile)
        state.observe([undated, marked], profile: profile, now: t0)
        XCTAssertTrue(state.isUnread(undated, profile: profile, now: t0))
        XCTAssertTrue(state.isUnread(marked, profile: profile, now: t0))
    }

    func testForgettingDesktopViewsDropsThemForEveryProfile() {
        var state = ChatReadState()
        state.recordDesktopViews(["a": 100], profile: profile)
        state.recordDesktopViews(["b": 100], profile: "work")
        state.forgetDesktopViews()
        XCTAssertTrue(state.desktopSeenThrough.isEmpty)
    }

    func testDesktopViewsReplyParsesSeenTimesAndAdvancesTheCursorOnSettledChatsOnly() {
        let response: [String: Any] = [
            "ok": true,
            "observing": true,
            "views": [
                "settled": ["seen_through": 300, "opened_at": 200, "open": false] as [String: Any],
                "selected": ["seen_through": 900, "opened_at": 800, "open": true] as [String: Any],
                "infinite": ["seen_through": Double.infinity, "open": false] as [String: Any],
                "garbled": "not an entry",
            ] as [String: Any],
        ]
        let update = AppState.desktopViewsUpdate(from: response, cursor: 100)
        XCTAssertEqual(update?.seen, ["settled": 300, "selected": 900])
        XCTAssertEqual(update?.cursor, 300, "A chat still selected doesn't move the cursor")

        XCTAssertEqual(AppState.desktopViewsUpdate(from: response, cursor: 400)?.cursor, 400)
        XCTAssertEqual(AppState.desktopViewsUpdate(from: ["ok": true, "views": [:] as [String: Any]], cursor: nil)?.cursor, 0)
        XCTAssertNil(AppState.desktopViewsUpdate(from: ["ok": false, "reason": "not observing"], cursor: 100))
        XCTAssertNil(AppState.desktopViewsUpdate(from: ["ok": true], cursor: 100))
    }

    func testDashboardRowsCarryHermesUnreadFlag() {
        let rows: [[String: Any]] = [
            ["id": "a", "title": "A", "message_count": 3, "unread": true, "profile": "default"],
            ["id": "b", "title": "B", "message_count": 3, "profile": "default"],
        ]
        let sessions = MessageNormalizer.normalizeSessions(
            AnyCodable.from(["sessions": rows] as [String: Any]),
            profile: nil
        )
        XCTAssertEqual(sessions.first { $0.id == "a" }?.isUnread, true)
        XCTAssertNil(sessions.first { $0.id == "b" }?.isUnread)
    }

    @MainActor
    func testProfileStripDotsMarkEachProfileWithAnUnreadChat() {
        let defaults = makeScratchDefaults("ChatReadStateTests")
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        func chat(_ id: String, owner: String?) -> SessionSummary {
            SessionSummary(
                id: id,
                alternateIds: [],
                title: id,
                model: "Hermes",
                updatedLabel: "",
                profile: owner,
                source: .chat,
                isActive: false,
                isArchived: false
            )
        }
        let workUnread = chat("work-unread", owner: " Work ")
        let homeRead = chat("home-read", owner: "home")
        let defaultUnread = chat("default-unread", owner: "default")
        appState.sessions = [chat("work-read", owner: "work"), workUnread, homeRead, defaultUnread, chat("ownerless", owner: nil)]
        appState.setActiveProfileForTesting("work")
        appState.markSessionUnread(workUnread)
        appState.setActiveProfileForTesting("default")
        appState.markSessionUnread(defaultUnread)

        // An owner spelled differently still counts for its profile.
        XCTAssertEqual(appState.profilesWithUnread(among: ["work", "home"]), ["work"])
        XCTAssertEqual(appState.profilesWithUnread(among: ["default", "work", "home"]), ["default", "work"])
        XCTAssertEqual(appState.profilesWithUnread(among: ["home"]), [])
        XCTAssertEqual(appState.profilesWithUnread(among: []), [])
    }

    @MainActor
    func testProjectDotsMarkEachProjectWithAnUnreadChat() {
        let defaults = makeScratchDefaults("ChatReadStateTests")
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        func chat(_ id: String, unread: Bool? = nil) -> SessionSummary {
            var session = SessionSummary(
                id: id,
                alternateIds: [],
                title: id,
                model: "Hermes",
                updatedLabel: "",
                profile: "default",
                source: .chat,
                isActive: false,
                isArchived: false
            )
            session.isUnread = unread
            return session
        }
        func project(_ id: String, _ previews: [SessionSummary], isHome: Bool = false) -> ProjectSummary {
            ProjectSummary(id: id, title: id, isHome: isHome, sessionCount: previews.count, previewSessions: previews)
        }
        appState.setActiveProfileForTesting("default")
        let first = chat("first")
        let second = chat("second")
        // The tree's copy says unread; the catalog's, newer, says read.
        let readSince = chat("read-since", unread: true)
        // Compressed since the tree loaded: the catalog lists it under a new id.
        var compressed = chat("compressed-new", unread: false)
        compressed.alternateIds = ["compressed-old"]
        // A newer branch answers to its parent's id as its lineage root, but
        // the parent reads its own row.
        var branch = chat("branch", unread: true)
        branch.lineageRootId = "parent"
        appState.sessions = [branch, first, second, chat("read-since", unread: false), compressed, chat("parent", unread: false)]
        appState.setProjectsForTesting([
            project("two-unread", [first, second]),
            project("read", [readSince]),
            project("compressed", [chat("compressed-old", unread: true)]),
            project("parent", [chat("parent", unread: true)]),
            project("tree-only", [chat("not-listed", unread: true)]),
            // Home's chats are in no project, and Home gets the dot for them.
            project("home", [chat("home-unread", unread: true)], isHome: true),
            project("empty", []),
        ])
        appState.markSessionUnread(first)
        appState.markSessionUnread(second)

        XCTAssertEqual(appState.projectsWithUnread(), ["two-unread", "tree-only", "home"])

        // Reading one chat leaves the dot while another is still unread.
        appState.markSessionRead(first)
        XCTAssertEqual(appState.projectsWithUnread(), ["two-unread", "tree-only", "home"])
        appState.markSessionRead(second)
        XCTAssertEqual(appState.projectsWithUnread(), ["tree-only", "home"])
    }

    /// Projects under All: each row dots by its own previews, keyed by its
    /// list id, and another profile's chat never borrows the read state of
    /// the profile in use's chat with the same id (#3887).
    @MainActor
    func testProjectDotsUnderAllKeepEachProfilesRowApart() {
        let defaults = makeScratchDefaults("ChatReadStateTests")
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        func chat(_ id: String, profile: String, unread: Bool?) -> SessionSummary {
            var session = SessionSummary(
                id: id,
                alternateIds: [],
                title: id,
                model: "Hermes",
                updatedLabel: "",
                profile: profile,
                source: .chat,
                isActive: false,
                isArchived: false
            )
            session.isUnread = unread
            return session
        }
        func row(_ id: String, listedIn profile: String, _ previews: [SessionSummary]) -> ProjectSummary {
            var project = ProjectSummary(id: id, title: id, isHome: false, sessionCount: previews.count, previewSessions: previews)
            project.listedProfile = profile
            project.listedProfiles = [profile]
            return project
        }
        appState.setActiveProfileForTesting("default")
        // The catalog, newer than the trees, has the profile in use's
        // "shared" read.
        appState.sessions = [chat("shared", profile: "default", unread: false)]
        let mine = row("notes", listedIn: "default", [chat("shared", profile: "default", unread: true)])
        let theirs = row("notes", listedIn: "atlas", [chat("shared", profile: "atlas", unread: true)])

        let unread = appState.projectsWithUnread(in: [mine, theirs])

        XCTAssertEqual(unread, [theirs.listID], "only atlas's row dots")
        XCTAssertNotEqual(mine.listID, theirs.listID)

        // With All on, atlas's row reads All's newer copy, also for a chat
        // compacted after the tree read: its copy has a new id and names
        // the old one as its lineage root (issue 3894).
        appState.profiles = ["default", "atlas"]
        appState.setAllProfilesChatsOn(true)
        XCTAssertTrue(appState.isAllProfilesChatsOn)
        var compacted = chat("shared-2", profile: "atlas", unread: false)
        compacted.lineageRootId = "shared"
        appState.allProfilesCatalog = AllProfilesCatalog(dashboardID: appState.activeDashboardID,
                                                         sessions: [compacted], isLoaded: true)
        XCTAssertTrue(appState.projectsWithUnread(in: [mine, theirs]).isEmpty, "read on All's copy")
        appState.allProfilesCatalog = AllProfilesCatalog(dashboardID: appState.activeDashboardID,
                                                         sessions: [chat("shared", profile: "atlas", unread: false)], isLoaded: true)
        XCTAssertTrue(appState.projectsWithUnread(in: [mine, theirs]).isEmpty, "read on All's copy by its own id")
        appState.setAllProfilesChatsOn(false)
    }

    // MARK: Read shared across devices (issue 3492)

    func testReadingAnUntrackedChatSharesItOncePerActivity() {
        var state = ChatReadState()
        let untracked = row("a", count: 4, unread: false, lastActivityAt: 100)
        XCTAssertTrue(state.readNeedsSharing(untracked, profile: profile, now: t0), "Never tracked: no device could follow it")

        state.recordServerWrite(untracked, profile: profile, unread: false, at: t0)
        XCTAssertFalse(state.readNeedsSharing(untracked, profile: profile, now: t0.addingTimeInterval(5)), "Written moments ago")
        XCTAssertFalse(
            state.readNeedsSharing(untracked, profile: profile, now: t0.addingTimeInterval(60)),
            "A listing that doesn't report the watermark yet asks nothing again for the same activity"
        )

        let reply = row("a", count: 6, unread: false, lastActivityAt: 150)
        XCTAssertFalse(state.readNeedsSharing(reply, profile: profile, now: t0.addingTimeInterval(10)), "Within the interval")
        XCTAssertTrue(state.readNeedsSharing(reply, profile: profile, now: t0.addingTimeInterval(60)))
    }

    func testTrackedOrFlaglessRowsShareOnlyWhatHermesFlags() {
        let state = ChatReadState()
        let covered = row("a", count: 4, unread: false, lastActivityAt: 100, watermark: 200)
        let flagged = row("b", count: 4, unread: true, lastActivityAt: 300, watermark: 200)
        let noFlag = row("c", count: 4, unread: nil, lastActivityAt: 100)
        XCTAssertFalse(state.readNeedsSharing(covered, profile: profile, now: t0))
        XCTAssertTrue(state.readNeedsSharing(flagged, profile: profile, now: t0))
        XCTAssertFalse(state.readNeedsSharing(noFlag, profile: profile, now: t0), "A gateway without the flag keeps the local ledger")
    }

    func testAFailedShareMayBeSentAgain() {
        var state = ChatReadState()
        let untracked = row("a", count: 4, unread: false, lastActivityAt: 100)
        let generation = state.recordServerWrite(untracked, profile: profile, unread: false, at: t0)
        state.discardServerWrite(untracked, profile: profile, generation: generation)
        XCTAssertTrue(state.readNeedsSharing(untracked, profile: profile, now: t0.addingTimeInterval(1)))

        // A listing that lands while the write is out retires its pending
        // value; the write failing afterwards still lets it go again.
        let again = state.recordServerWrite(untracked, profile: profile, unread: false, at: t0.addingTimeInterval(2))
        state.observe([untracked], profile: profile, now: t0.addingTimeInterval(3))
        state.discardServerWrite(untracked, profile: profile, generation: again)
        XCTAssertTrue(state.readNeedsSharing(untracked, profile: profile, now: t0.addingTimeInterval(4)))
    }

    func testOldSharedReadsArePrunedPastTheCap() {
        var state = ChatReadState()
        for index in 0...ChatReadState.maxSharedReads {
            state.recordServerWrite(row("old\(index)", count: 1, unread: false), profile: profile, unread: false, at: t0)
        }
        let recent = row("recent", count: 1, unread: false)
        let late = t0.addingTimeInterval(ChatReadState.sharedReadLifetime + 60)
        state.recordServerWrite(recent, profile: profile, unread: false, at: late.addingTimeInterval(-10))
        state.observe([], profile: profile, now: late)
        XCTAssertEqual(state.sharedReads.count, 1)
        XCTAssertFalse(state.readNeedsSharing(recent, profile: profile, now: late))
    }

    func testAReadOnlyHiddenHereStillGoesToHermes() {
        var state = ChatReadState()
        let flagged = row("a", count: 4, unread: true, lastActivityAt: 300, watermark: 200)
        state.recordLocalRead(flagged, profile: profile, at: t0)
        XCTAssertFalse(state.serverUnread(flagged, profile: profile, now: t0), "Hidden here")
        XCTAssertTrue(state.readNeedsSharing(flagged, profile: profile, now: t0), "Mark as read still clears Hermes' flag")

        state.recordServerWrite(flagged, profile: profile, unread: false, at: t0)
        XCTAssertFalse(state.readNeedsSharing(flagged, profile: profile, now: t0), "A real write on its way")
    }

    func testAWatermarkWrittenElsewhereReadsTheChatHere() {
        var state = ChatReadState()
        state.observe([row("a", count: 4, unread: false, lastActivityAt: 100)], profile: profile, now: t0)

        // Replies landed; nothing read them yet.
        let unseen = row("a", count: 6, unread: false, lastActivityAt: 150)
        state.observe([unseen], profile: profile, now: t0)
        XCTAssertTrue(state.isUnread(unseen, profile: profile, now: t0))

        // Another device read them: Hermes' watermark covers the activity.
        let readElsewhere = row("a", count: 6, unread: false, lastActivityAt: 150, watermark: 200)
        state.observe([readElsewhere], profile: profile, now: t0)
        XCTAssertFalse(state.isUnread(readElsewhere, profile: profile, now: t0))

        // A reply after that read is unread again, everywhere.
        let later = row("a", count: 8, unread: true, lastActivityAt: 250, watermark: 200)
        state.observe([later], profile: profile, now: t0)
        XCTAssertTrue(state.isUnread(later, profile: profile, now: t0))
    }

    func testAWatermarkLeavesThisDevicesMarkAndHermesMarkAlone() {
        var state = ChatReadState()
        let session = row("a", count: 4, unread: false, lastActivityAt: 100, watermark: 200)
        state.observe([session], profile: profile, now: t0)
        state.markUnread(session, profile: profile)
        state.observe([session], profile: profile, now: t0)
        XCTAssertTrue(state.isUnread(session, profile: profile, now: t0), "Marked here")

        var other = ChatReadState()
        other.observe([row("b", count: 4, unread: false, lastActivityAt: 100)], profile: profile, now: t0)
        let marked = row("b", count: 6, unread: true, lastActivityAt: 150, watermark: 0)
        other.observe([marked], profile: profile, now: t0)
        XCTAssertTrue(other.isUnread(marked, profile: profile, now: t0), "Mark as unread elsewhere")
    }

    // MARK: Hidden rows (#3594)

    func testRowsTheChatDoesNotShowKeepItRead() {
        var state = ChatReadState()
        let seen = row("bot", count: 41, lastActivityAt: t0.timeIntervalSince1970 - 300)
        state.observe([seen], profile: profile, now: t0)
        state.markSeen(seen, profile: profile, at: t0)

        // A workstream's wake, a [SILENT] reply and tool rows: the count grows.
        let wokeAt = t0.timeIntervalSince1970 + 10
        let woke = row("bot", count: 45, lastActivityAt: wokeAt)
        state.observe([woke], profile: profile, now: t0)
        XCTAssertTrue(state.isUnread(woke, profile: profile, now: t0), "Unread by count until the host answers")
        XCTAssertEqual(state.needsLastVisible([woke], profile: profile).map(\.id), ["bot"])

        // The host: the newest row the chat shows landed before it was seen.
        state.recordLastVisible(["bot": .init(count: 45, at: t0.timeIntervalSince1970 - 60, activity: wokeAt)], profile: profile)
        XCTAssertFalse(state.isUnread(woke, profile: profile, now: t0))
        XCTAssertTrue(state.needsLastVisible([woke], profile: profile).isEmpty, "Asked once per count")
        // The next listing takes the count as seen.
        state.observe([woke], profile: profile, now: t0)
        XCTAssertEqual(state.ledger.seenCounts[profile]?["bot"], 45)

        // A reply the chat shows: unread again, whatever the host said at the old count.
        let repliedAt = t0.timeIntervalSince1970 + 120
        let replied = row("bot", count: 47, lastActivityAt: repliedAt)
        state.observe([replied], profile: profile, now: t0)
        XCTAssertTrue(state.isUnread(replied, profile: profile, now: t0))
        state.recordLastVisible(["bot": .init(count: 47, at: repliedAt, activity: repliedAt)], profile: profile)
        XCTAssertTrue(state.isUnread(replied, profile: profile, now: t0))
    }

    func testARunningTurnDoesNotLightTheChatUntilItEnds() {
        var state = ChatReadState()
        let seen = row("a", count: 4, unread: false, lastActivityAt: t0.timeIntervalSince1970 - 300)
        state.observe([seen], profile: profile, now: t0)
        state.markSeen(seen, profile: profile, at: t0)

        let noted = row("a", count: 6, unread: true, lastActivityAt: t0.timeIntervalSince1970 + 30)
        state.observe([noted], profile: profile, now: t0)
        XCTAssertFalse(state.isUnread(noted, profile: profile, turnRunning: true, now: t0))
        XCTAssertTrue(state.isUnread(noted, profile: profile, now: t0), "The turn is over")
    }

    func testARunningTurnKeepsAnEarlierUnseenReplyAndAMark() {
        var state = ChatReadState()
        let seen = row("a", count: 4, lastActivityAt: t0.timeIntervalSince1970 - 300)
        state.observe([seen], profile: profile, now: t0)
        state.markSeen(seen, profile: profile, at: t0)

        let repliedAt = t0.timeIntervalSince1970 + 60
        let replied = row("a", count: 6, lastActivityAt: repliedAt)
        state.recordLastVisible(["a": .init(count: 6, at: repliedAt, activity: repliedAt)], profile: profile)
        // A new turn writes before the reply is read: the count moves past the answer.
        let again = row("a", count: 8, lastActivityAt: repliedAt + 60)
        state.observe([replied], profile: profile, now: t0)
        state.observe([again], profile: profile, now: t0)
        XCTAssertTrue(state.isUnread(again, profile: profile, turnRunning: true, now: t0))

        state.markSeen(again, profile: profile, at: t0.addingTimeInterval(200))
        XCTAssertFalse(state.isUnread(again, profile: profile, turnRunning: true, now: t0))
        state.markUnread(again, profile: profile)
        XCTAssertTrue(state.isUnread(again, profile: profile, turnRunning: true, now: t0), "Marked here")
    }

    func testAnAnswerForARunningChatIsNotKeptAsARead() {
        var state = ChatReadState()
        let seen = row("a", count: 4, lastActivityAt: t0.timeIntervalSince1970 - 300)
        state.observe([seen], profile: profile, now: t0)
        state.markSeen(seen, profile: profile, at: t0)

        let movedAt = t0.timeIntervalSince1970 + 30
        let moved = row("a", count: 6, lastActivityAt: movedAt)
        let before = t0.timeIntervalSince1970 - 60
        state.recordLastVisible(["a": .init(count: 6, at: before, activity: movedAt)], profile: profile, running: ["a"])
        state.observe([moved], profile: profile, now: t0)

        // The turn ends without another row: asked again, not already read.
        XCTAssertEqual(state.ledger.seenCounts[profile]?["a"], 4)
        XCTAssertEqual(state.needsLastVisible([moved], profile: profile).map(\.id), ["a"])
    }

    func testTheLastVisibleReplyNamesTheChatsStillRunning() {
        let asked = ["tip": AppState.LastVisibleAsk(durableID: "root", count: 3, activity: 10)]
        XCTAssertEqual(AppState.lastVisibleRunning(from: ["running": ["tip", "other"]], asked: asked), ["root"])
        XCTAssertEqual(AppState.lastVisibleRunning(from: ["running": [String]()], asked: asked), [])
        XCTAssertEqual(AppState.lastVisibleRunning(from: ["ok": true], asked: asked), [], "An older plugin")
    }

    func testARunningChatNeverOpenedHereIsReadByHermesWatermark() {
        var state = ChatReadState()
        let readElsewhere = t0.timeIntervalSince1970 - 300
        let flagged = row("a", count: 8, unread: true, lastActivityAt: readElsewhere + 400, watermark: readElsewhere)
        state.observe([flagged], profile: profile, now: t0)
        XCTAssertEqual(state.needsLastVisible([flagged], profile: profile, working: ["a"]).map(\.id), ["a"])
        XCTAssertTrue(state.needsLastVisible([flagged], profile: profile).isEmpty)

        state.recordLastVisible(["a": .init(count: 8, at: readElsewhere + 100, activity: readElsewhere + 400)],
                                profile: profile, running: ["a"])
        XCTAssertTrue(state.isUnread(flagged, profile: profile, turnRunning: true, now: t0))
    }

    func testAChatTheHostSaysIsRunningIsAskedAgainUntilItIsNot() {
        var state = ChatReadState()
        let chat = row("a", count: 4, lastActivityAt: 100)
        state.observe([chat], profile: profile, now: t0)

        state.recordLastVisible(["a": .init(count: 4, at: 50, activity: 100)], profile: profile, running: ["a"])
        XCTAssertTrue(state.isRunningAtHost(chat, profile: profile))
        XCTAssertEqual(state.needsLastVisible([chat], profile: profile).map(\.id), ["a"])

        state.recordLastVisible(["a": .init(count: 4, at: 50, activity: 100)], profile: profile)
        XCTAssertFalse(state.isRunningAtHost(chat, profile: profile))
        XCTAssertTrue(state.needsLastVisible([chat], profile: profile).isEmpty)
    }

    func testChatsAskedOnlyBecauseTheyRunGoLast() {
        var state = ChatReadState()
        let running = row("a", count: 4, lastActivityAt: 100)
        let flagged = row("b", count: 4, unread: true, lastActivityAt: 100)
        state.observe([running, flagged], profile: profile, now: t0)
        state.recordLastVisible(["a": .init(count: 4, at: 50, activity: 100)], profile: profile, running: ["a"])

        XCTAssertEqual(state.needsLastVisible([running, flagged], profile: profile, working: ["b"]).map(\.id), ["b", "a"])
    }

    /// A chat this phone never opened, so nothing says when it was last seen.
    func testAReplyUnreadBeforeATurnStaysUnreadThroughIt() {
        var state = ChatReadState()
        let replyAt = t0.timeIntervalSince1970 - 100
        state.observe([row("a", count: 4, lastActivityAt: replyAt - 200)], profile: profile, turnsOpen: [], now: t0)
        let replied = row("a", count: 6, lastActivityAt: replyAt)
        state.observe([replied], profile: profile, turnsOpen: [], now: t0)
        XCTAssertTrue(state.isUnread(replied, profile: profile, turnRunning: true, now: t0), "The next turn starts")

        let noted = row("a", count: 8, lastActivityAt: replyAt + 130)
        state.observe([noted], profile: profile, turnsOpen: ["a"], now: t0)
        XCTAssertTrue(state.isUnread(noted, profile: profile, turnRunning: true, now: t0))
        XCTAssertEqual(state.needsLastVisible([noted], profile: profile, working: ["a"]).map(\.id), ["a"])
        state.recordLastVisible(["a": .init(count: 8, at: replyAt, activity: replyAt + 130)], profile: profile, running: ["a"])
        XCTAssertTrue(state.isUnread(noted, profile: profile, turnRunning: true, now: t0), "The host shows the reply")

        state.markSeen(noted, profile: profile, at: t0.addingTimeInterval(60))
        XCTAssertFalse(state.isUnread(noted, profile: profile, turnRunning: true, now: t0))
    }

    func testAHiddenRowAfterAnUnreadReplyDoesNotHideItDuringATurn() {
        var state = ChatReadState()
        let replyAt = t0.timeIntervalSince1970 - 200
        state.observe([row("a", count: 4, lastActivityAt: replyAt - 200)], profile: profile, turnsOpen: [], now: t0)
        state.observe([row("a", count: 6, lastActivityAt: replyAt)], profile: profile, turnsOpen: [], now: t0)
        state.observe([row("a", count: 7, lastActivityAt: replyAt + 60)], profile: profile, turnsOpen: [], now: t0)
        let noted = row("a", count: 9, lastActivityAt: replyAt + 230)
        state.observe([noted], profile: profile, turnsOpen: ["a"], now: t0)
        state.recordLastVisible(["a": .init(count: 9, at: replyAt, activity: noted.lastActivityAt)], profile: profile, running: ["a"])
        XCTAssertTrue(state.isUnread(noted, profile: profile, turnRunning: true, now: t0))
    }

    /// The listing that first brings the reply already has the next turn open.
    func testAReplyListedAsTheNextTurnStartsShowsOnceTheHostAnswers() {
        var state = ChatReadState()
        let replyAt = t0.timeIntervalSince1970 - 100
        state.observe([row("a", count: 4, lastActivityAt: replyAt - 200)], profile: profile, turnsOpen: [], now: t0)
        let moved = row("a", count: 7, lastActivityAt: replyAt + 110)
        state.observe([moved], profile: profile, turnsOpen: ["a"], now: t0)
        XCTAssertEqual(state.needsLastVisible([moved], profile: profile, working: ["a"]).map(\.id), ["a"])
        state.recordLastVisible(["a": .init(count: 7, at: replyAt, activity: moved.lastActivityAt)], profile: profile, running: ["a"])
        XCTAssertTrue(state.isUnread(moved, profile: profile, turnRunning: true, now: t0))
    }

    func testAFlaggedChatThatOnlyHasThisTurnsNotesWaitsForItsEnd() {
        var state = ChatReadState()
        let start = t0.timeIntervalSince1970
        let noted = row("a", count: 3, unread: true, lastActivityAt: start + 30)
        state.observe([noted], profile: profile, turnsOpen: ["a"], now: t0)
        state.recordLastVisible(["a": .init(count: 3, at: nil, activity: start + 30)], profile: profile, running: ["a"])
        XCTAssertFalse(state.isUnread(noted, profile: profile, turnRunning: true, now: t0))
        XCTAssertTrue(state.isUnread(noted, profile: profile, now: t0), "Its turn is over")
    }

    func testAFlaggedReplyStaysUnreadAsATurnStartsUntilReadElsewhere() {
        var state = ChatReadState()
        let replyAt = t0.timeIntervalSince1970 - 100
        state.observe([row("a", count: 6, unread: true, lastActivityAt: replyAt, watermark: replyAt - 100)],
                      profile: profile, turnsOpen: [], now: t0)
        let noted = row("a", count: 8, unread: true, lastActivityAt: replyAt + 130, watermark: replyAt - 100)
        state.observe([noted], profile: profile, turnsOpen: ["a"], now: t0)
        XCTAssertTrue(state.isUnread(noted, profile: profile, turnRunning: true, now: t0))
        let readElsewhere = row("a", count: 8, unread: true, lastActivityAt: replyAt + 130, watermark: replyAt + 110)
        XCTAssertFalse(state.isUnread(readElsewhere, profile: profile, turnRunning: true, now: t0))
    }

    func testANoteListedBeforeItsTurnIsKnownWaitsOnceTheHostAnswers() {
        for opened in [true, false] {
            var state = ChatReadState()
            let before = t0.timeIntervalSince1970 - 300
            let seen = row("a", count: 4, lastActivityAt: before)
            state.observe([seen], profile: profile, turnsOpen: [], now: t0)
            if opened { state.markSeen(seen, profile: profile, at: t0) }
            let noted = row("a", count: 6, lastActivityAt: t0.timeIntervalSince1970 + 30)
            state.observe([noted], profile: profile, turnsOpen: [], now: t0)
            state.recordLastVisible(["a": .init(count: 6, at: before, activity: noted.lastActivityAt)],
                                    profile: profile, running: ["a"])
            XCTAssertFalse(state.isUnread(noted, profile: profile, turnRunning: true, now: t0), "opened: \(opened)")
        }
    }

    /// The host said a chat was running and then can't be asked: the dot
    /// comes back by the count rather than waiting for good.
    @MainActor
    func testAChatIsNotHeldOnceTheHostCannotBeAskedAboutIt() async throws {
        let defaults = makeScratchDefaults("ChatReadStateTests")
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        appState.notifierPlugin = NotifierPluginStatus(state: .reported(
            version: NotifierPluginStatus.recommendedVersion, capabilities: ["last-visible", "last-visible-running"]))
        let held = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        addTeardownBlock { @MainActor in held.shutdown() }
        appState.dashboardTicketBridge = held.bridge
        appState.setActiveProfileForTesting(profile)
        let now = Date()
        let seen = row("a", count: 4, lastActivityAt: now.timeIntervalSince1970 - 300)
        appState.sessions = [seen]
        appState.updateChatReadState { $0.markSeen(seen, profile: self.profile, at: now.addingTimeInterval(-120)) }
        let noted = row("a", count: 6, lastActivityAt: now.timeIntervalSince1970 - 20)
        appState.sessions = [noted]
        XCTAssertTrue(appState.isSessionUnread(noted))

        let first = Task { await appState.refreshLastVisibleIfNeeded() }
        try await held.waitForRequests(1, method: "POST")
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(held.requests(method: "POST").first?.body)) as? NSDictionary
        XCTAssertEqual(body, ["ids": ["a"], "hold_running": true] as NSDictionary)
        try await held.answer(["ok": true, "sessions": ["a": now.timeIntervalSince1970 - 300], "running": ["a"]],
                              status: 200, toMethod: "POST")
        await first.value
        XCTAssertFalse(appState.isSessionUnread(noted), "Its turn is running")
        XCTAssertTrue(appState.hasUnseenActivity(noted), "Which isn't a read")
        XCTAssertNotNil(appState.lastVisibleRecheck, "Asked again without the list's poll")

        appState.lastVisibleAskedAt = [:]
        let second = Task { await appState.refreshLastVisibleIfNeeded() }
        try await held.waitForRequests(2, method: "POST")
        try await held.answer([:], status: 500, toMethod: "POST")
        await second.value
        XCTAssertTrue(appState.isSessionUnread(noted))
        appState.lastVisibleRecheck?.cancel()
    }

    func testAChatThatShowsNothingYetStaysReadAndAnUnknownSeenTimeKeepsTheCount() {
        var state = ChatReadState()
        let seen = row("bot", count: 2, lastActivityAt: t0.timeIntervalSince1970 - 300)
        state.observe([seen], profile: profile, now: t0)
        state.markSeen(seen, profile: profile, at: t0)
        let hidden = row("bot", count: 5, lastActivityAt: t0.timeIntervalSince1970 + 10)
        state.recordLastVisible(["bot": .init(count: 5, at: nil, activity: t0.timeIntervalSince1970 + 10)], profile: profile)
        XCTAssertFalse(state.isUnread(hidden, profile: profile, now: t0))
        // Listed without an activity time, no answer holds and none is asked for.
        let timeless = row("bot", count: 5)
        XCTAssertTrue(state.isUnread(timeless, profile: profile, now: t0))
        XCTAssertTrue(state.needsLastVisible([timeless], profile: profile).isEmpty)

        // Seeded from a listing, never seen here: no time to compare with.
        var fresh = ChatReadState()
        fresh.observe([row("other", count: 3)], profile: profile, now: t0)
        let grown = row("other", count: 6, lastActivityAt: t0.timeIntervalSince1970)
        XCTAssertTrue(fresh.needsLastVisible([grown], profile: profile).isEmpty)
        fresh.recordLastVisible(["other": .init(count: 6, at: nil, activity: t0.timeIntervalSince1970)], profile: profile)
        XCTAssertTrue(fresh.isUnread(grown, profile: profile, now: t0))
    }

    func testAnAnswerIsSpentOnceTheChatMovesEvenBackToTheSameCount() {
        var state = ChatReadState()
        let seen = row("bot", count: 41, lastActivityAt: t0.timeIntervalSince1970 - 300)
        state.observe([seen], profile: profile, now: t0)
        state.markSeen(seen, profile: profile, at: t0)
        let woke = row("bot", count: 45, lastActivityAt: t0.timeIntervalSince1970 + 10)
        state.recordLastVisible(["bot": .init(count: 45, at: t0.timeIntervalSince1970 - 300, activity: t0.timeIntervalSince1970 + 10)], profile: profile)
        XCTAssertFalse(state.isUnread(woke, profile: profile, now: t0))
        // Same count, later activity (rows set aside, then a reply the chat shows).
        let replied = row("bot", count: 45, lastActivityAt: t0.timeIntervalSince1970 + 90)
        XCTAssertFalse(state.onlyHiddenRowsSinceSeen(replied, profile: profile))
        XCTAssertEqual(state.needsLastVisible([replied], profile: profile).map(\.id), ["bot"], "Asked again")
        state.observe([replied], profile: profile, now: t0)
        XCTAssertNil(state.lastVisible[profile]?["bot"], "The old answer is dropped")
    }

    func testARewoundChatThatRegrowsToTheSeenCountShowsItsReply() {
        // Issue 3629: seen at 45, an undo lists 42, a reply the chat shows
        // brings it back to 45.
        var state = ChatReadState()
        let seen = row("bot", count: 45, lastActivityAt: t0.timeIntervalSince1970 - 300)
        state.observe([seen], profile: profile, now: t0)
        state.markSeen(seen, profile: profile, at: t0)
        let rewound = row("bot", count: 42, lastActivityAt: t0.timeIntervalSince1970 + 10)
        state.observe([rewound], profile: profile, followsRewinds: true, now: t0)
        XCTAssertEqual(state.ledger.seenCounts[profile]?["bot"], 42, "the seen count follows the rewind down")
        XCTAssertFalse(state.isUnread(rewound, profile: profile, now: t0))
        let repliedAt = t0.timeIntervalSince1970 + 60
        let replied = row("bot", count: 45, lastActivityAt: repliedAt)
        state.observe([replied], profile: profile, followsRewinds: true, now: t0)
        XCTAssertTrue(state.isUnread(replied, profile: profile, now: t0), "the reply after the rewind is unread")
        state.recordLastVisible(["bot": .init(count: 45, at: repliedAt, activity: repliedAt)], profile: profile)
        XCTAssertTrue(state.isUnread(replied, profile: profile, now: t0))

        // A listing that under-reported and recovers with nothing new shown
        // stays read once the host answers.
        var other = ChatReadState()
        other.observe([seen], profile: profile, now: t0)
        other.markSeen(seen, profile: profile, at: t0)
        let acknowledged = other.observe([row("bot", count: 42, lastActivityAt: t0.timeIntervalSince1970 - 300)],
                                         profile: profile, followsRewinds: true, now: t0)
        XCTAssertEqual(acknowledged, ["bot"], "a rewind still hands back the pending seen acknowledgement")
        let recovered = row("bot", count: 45, lastActivityAt: t0.timeIntervalSince1970 - 300)
        other.recordLastVisible(["bot": .init(count: 45, at: t0.timeIntervalSince1970 - 300,
                                              activity: t0.timeIntervalSince1970 - 300)], profile: profile)
        XCTAssertFalse(other.isUnread(recovered, profile: profile, now: t0))

        // A host that can't say what the chat last showed (or another
        // profile's list) keeps the seen count: a recovered listing stays read.
        // Left out, followsRewinds is off.
        var unanswered = ChatReadState()
        unanswered.observe([seen], profile: profile, now: t0)
        unanswered.markSeen(seen, profile: profile, at: t0)
        unanswered.observe([row("bot", count: 42, lastActivityAt: t0.timeIntervalSince1970 - 300)],
                           profile: profile, now: t0)
        XCTAssertEqual(unanswered.ledger.seenCounts[profile]?["bot"], 45, "the default keeps the seen count")
        XCTAssertFalse(unanswered.isUnread(recovered, profile: profile, now: t0))

        // Never seen here (no seen time): the count isn't lowered.
        var seeded = ChatReadState()
        seeded.observe([row("x", count: 45, lastActivityAt: 100)], profile: profile, now: t0)
        seeded.observe([row("x", count: 42, lastActivityAt: 200)], profile: profile, followsRewinds: true, now: t0)
        XCTAssertEqual(seeded.ledger.seenCounts[profile]?["x"], 45)
    }

    func testHermesFlagOnHiddenRowsIsClearedWithTheCount() {
        var state = ChatReadState()
        let seen = row("bot", count: 41, unread: false, lastActivityAt: t0.timeIntervalSince1970 - 300, watermark: t0.timeIntervalSince1970 - 300)
        state.observe([seen], profile: profile, now: t0)
        state.markSeen(seen, profile: profile, at: t0)
        // The background turn moved Hermes' flag too.
        let wokeAt = t0.timeIntervalSince1970 + 10
        let woke = row("bot", count: 45, unread: true, lastActivityAt: wokeAt, watermark: t0.timeIntervalSince1970 - 300)
        state.recordLastVisible(["bot": .init(count: 45, at: t0.timeIntervalSince1970 - 300, activity: wokeAt)], profile: profile)
        XCTAssertEqual(state.observe([woke], profile: profile, now: t0), ["bot"], "Handed back so Hermes' flag is cleared")
        XCTAssertEqual(state.ledger.seenCounts[profile]?["bot"], 45)
    }

    func testALedgerSavedBeforeSeenTimesStillLoads() throws {
        let old = #"{"seenCounts":{"default":{"a":3}},"markedUnread":{"default":["b"]}}"#
        let ledger = try JSONDecoder().decode(ChatReadLedger.self, from: Data(old.utf8))
        XCTAssertEqual(ledger.seenCounts, ["default": ["a": 3]])
        XCTAssertEqual(ledger.markedUnread, ["default": ["b"]])
        XCTAssertEqual(ledger.seenTimes, [:])
        let roundTrip = try JSONDecoder().decode(ChatReadLedger.self, from: JSONEncoder().encode(ledger))
        XCTAssertEqual(roundTrip, ledger)
    }

    func testTheLastVisibleReplyIsReadPerAskedChat() {
        let asked: [String: AppState.LastVisibleAsk] = [
            "tip": .init(durableID: "root", count: 9, activity: 30), "plain": .init(durableID: "plain", count: 4, activity: nil)]
        let values = AppState.lastVisibleValues(
            from: ["ok": true, "sessions": ["tip": NSNumber(value: 12.5), "plain": NSNull(), "stranger": NSNumber(value: 1)]],
            asked: asked)
        XCTAssertEqual(values, ["root": .init(count: 9, at: 12.5, activity: 30), "plain": .init(count: 4, at: nil)])
        XCTAssertNil(AppState.lastVisibleValues(from: ["ok": false], asked: asked))
    }
}
