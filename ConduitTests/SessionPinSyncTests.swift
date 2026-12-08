import XCTest
@testable import Conduit

/// Pins shared with Hermes (#555). An extension of an existing class so the
/// CI planner gets no new class to place.
extension ChatReadStateTests {
    private static let pinHost = "https://hermes.example"
    private static let pinT0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func pinRow(_ id: String, pinned: Bool?, lineageRoot: String? = nil) -> SessionSummary {
        SessionSummary(
            id: id,
            alternateIds: [],
            title: id,
            model: "Hermes",
            updatedLabel: "",
            profile: "default",
            source: .chat,
            isActive: false,
            isArchived: false,
            isPinned: pinned,
            lineageRootId: lineageRoot
        )
    }

    private func pinSync(adopted: Bool = false) -> SessionPinSync {
        var sync = SessionPinSync(adopted: adopted ? ["\(Self.pinHost)\u{1F}default"] : [])
        sync.setHost(Self.pinHost)
        return sync
    }

    /// A host flag on a row the phone hasn't reconciled can show a pin, but
    /// once we have written the pin ourselves only reconciliation decides it:
    /// a row fetched before that write could outlive the pending entry and
    /// repaint the old value. A chat Hermes refused keeps only the phone's
    /// pin (issue 4081).
    func testHostPinnedFlagIsTrustedOnlyWhenThePhoneNeverWroteIt() {
        var sync = pinSync()
        let row = pinRow("a", pinned: true)

        XCTAssertFalse(sync.canTrustHostPinnedFlag(for: row, profile: "default", host: nil))
        XCTAssertFalse(sync.canTrustHostPinnedFlag(for: row, profile: "default", host: Self.pinHost))
        XCTAssertFalse(sync.canTrustHostPinnedFlag(for: pinRow("a", pinned: nil), profile: "default", host: Self.pinHost))

        // A listing that carries the flag makes the profile one Hermes
        // reports pins for; the row's own flag can now decide a pin.
        _ = sync.reconcile(pins: [], listed: [pinRow("b", pinned: false)], profile: "default", now: Self.pinT0)
        XCTAssertTrue(sync.canTrustHostPinnedFlag(for: row, profile: "default", host: Self.pinHost))

        // A local unpin outranks the old flag, in flight and after the
        // pending entry lapses: a retained row can't put the pin back.
        sync.recordWrite(pinID: "a", profile: "default", pinned: false, at: Self.pinT0)
        XCTAssertFalse(sync.canTrustHostPinnedFlag(for: row, profile: "default", host: Self.pinHost))

        // A refusal leaves the pin on the phone alone.
        let generation = sync.recordWrite(pinID: "a", profile: "default", pinned: true, at: Self.pinT0)
        XCTAssertTrue(sync.keepOnPhone(pinID: "a", profile: "default", generation: generation))
        XCTAssertFalse(sync.canTrustHostPinnedFlag(for: row, profile: "default", host: Self.pinHost))
    }

    /// The write ledger outlives the launch, so a row fetched before a
    /// confirmed unpin can't repaint it after a relaunch. Reconciliation
    /// still decides the chat (issue 4110).
    func testPinsAConfirmedUnpinSurvivesARelaunch() {
        var sync = pinSync()
        _ = sync.reconcile(pins: [], listed: [pinRow("other", pinned: false)], profile: "default", now: Self.pinT0)
        sync.recordWrite(pinID: "a", profile: "default", pinned: false, at: Self.pinT0)

        var restored = SessionPinSync(writeLedger: sync.writeLedger)
        restored.setHost(Self.pinHost)
        _ = restored.reconcile(pins: [], listed: [pinRow("other", pinned: false)], profile: "default", now: Self.pinT0)
        XCTAssertFalse(
            restored.canTrustHostPinnedFlag(for: pinRow("a", pinned: true), profile: "default", host: Self.pinHost),
            "An old flag still can't decide a chat this phone unpinned"
        )

        // A fresh listing that shows the unpin confirms it.
        let later = Self.pinT0.addingTimeInterval(SessionPinSync.pendingWriteLifetime + 1)
        let stillUnpinned = restored.reconcile(pins: [], listed: [pinRow("a", pinned: false)], profile: "default", now: later)
        XCTAssertEqual(stillUnpinned.pins, [])
        XCTAssertFalse(restored.canTrustHostPinnedFlag(for: pinRow("a", pinned: true), profile: "default", host: Self.pinHost))

        // A fresh listing that shows a new host pin adds it back.
        let repinned = restored.reconcile(pins: [], listed: [pinRow("a", pinned: true)], profile: "default", now: later)
        XCTAssertEqual(repinned.pins, ["a"])
        XCTAssertFalse(
            restored.canTrustHostPinnedFlag(for: pinRow("a", pinned: true), profile: "default", host: Self.pinHost),
            "The ledger stays; reconciliation remains the only decider"
        )
    }

    /// A write on one host never speaks for another, and a deleted profile's
    /// writes go with it (issue 4110).
    func testPinsTheWriteLedgerIsPerHostAndForgottenWithItsProfile() {
        var sync = pinSync()
        _ = sync.reconcile(pins: [], listed: [pinRow("other", pinned: false)], profile: "default", now: Self.pinT0)
        sync.recordWrite(pinID: "a", profile: "default", pinned: false, at: Self.pinT0)
        sync.recordWrite(pinID: "b", profile: "work", pinned: false, at: Self.pinT0)
        XCTAssertEqual(sync.writeLedger.count, 2)

        var restored = SessionPinSync(writeLedger: sync.writeLedger)
        restored.setHost("https://other.example")
        _ = restored.reconcile(pins: [], listed: [pinRow("other", pinned: false)], profile: "default", now: Self.pinT0)
        XCTAssertTrue(
            restored.canTrustHostPinnedFlag(for: pinRow("a", pinned: true), profile: "default", host: "https://other.example"),
            "A write on one host never speaks for another"
        )

        restored.setHost(Self.pinHost)
        _ = restored.reconcile(pins: [], listed: [pinRow("other", pinned: false)], profile: "default", now: Self.pinT0)
        XCTAssertFalse(restored.canTrustHostPinnedFlag(for: pinRow("a", pinned: true), profile: "default", host: Self.pinHost))
        restored.forget(profile: "default")
        XCTAssertEqual(restored.writeLedger.count, 1, "Only the other profile's write stays")
        _ = restored.reconcile(pins: [], listed: [pinRow("b", pinned: false)], profile: "work", now: Self.pinT0)
        XCTAssertFalse(restored.canTrustHostPinnedFlag(for: pinRow("b", pinned: true), profile: "work", host: Self.pinHost))

        // A dashboard switch clears the session but keeps the ledger.
        restored.reset(keepingWriteLedger: true)
        XCTAssertEqual(restored.writeLedger, ["\(Self.pinHost)\u{1F}work\u{1F}b"])
        restored.setHost(Self.pinHost)
        _ = restored.reconcile(pins: [], listed: [pinRow("b", pinned: false)], profile: "work", now: Self.pinT0)
        XCTAssertFalse(restored.canTrustHostPinnedFlag(for: pinRow("b", pinned: true), profile: "work", host: Self.pinHost))

        restored.reset()
        XCTAssertTrue(restored.writeLedger.isEmpty)
    }

    /// A row carrying Hermes' flag shows as pinned for the profile in use
    /// even when the read that listed it never reconciled the pin into the
    /// phone's ledger (issue 4081).
    @MainActor
    func testAnUnreconciledHostPinShowsForTheProfileInUse() {
        let suite = "SessionPinSyncTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defer { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.installDashboardTicketBridgeForTesting(DashboardTicketBridge(baseURL: Self.pinHost))

        // Hermes reports flags for this profile, but the catalog row below
        // arrived on a read that skipped `applyHostPins`.
        appState.sessionPinSync.setHost(Self.pinHost)
        _ = appState.sessionPinSync.reconcile(
            pins: [], listed: [pinRow("other", pinned: false)], profile: "default"
        )
        let row = pinRow("a", pinned: true)
        XCTAssertFalse(appState.pinnedSessionIDs.contains("a"))
        XCTAssertTrue(appState.isSessionPinned(row))
    }

    /// An unpin this phone made keeps a stale listed flag from repainting it
    /// after a relaunch; a fresh listing still reconciles the chat (issue
    /// 4110).
    @MainActor
    func testAPreviouslyUnpinnedChatStaysUnpinnedAcrossARelaunch() {
        let suite = "SessionPinSync.relaunch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defer { defaults.removePersistentDomain(forName: suite) }
        let bridge = DashboardTicketBridge(baseURL: Self.pinHost)

        do {
            let appState = AppState(defaults: defaults, loadSavedConnection: false)
            appState.installDashboardTicketBridgeForTesting(bridge)
            appState.sessionPinSync.setHost(Self.pinHost)
            _ = appState.sessionPinSync.reconcile(
                pins: [], listed: [pinRow("other", pinned: false)], profile: "default"
            )
            appState.recordHostPinWrite(pinID: "a", profile: "default", pinned: false)
            // A dashboard switch resets the host session but keeps the ledger.
            appState.resetHostPins(keepingWriteLedger: true)
        }

        let relaunched = AppState(defaults: defaults, loadSavedConnection: false)
        relaunched.installDashboardTicketBridgeForTesting(bridge)
        relaunched.sessionPinSync.setHost(Self.pinHost)
        _ = relaunched.sessionPinSync.reconcile(
            pins: [], listed: [pinRow("other", pinned: false)], profile: "default"
        )
        let staleRow = pinRow("a", pinned: true)
        XCTAssertFalse(relaunched.isSessionPinned(staleRow))
        XCTAssertFalse(relaunched.pinnedSessionIDs.contains("a"))

        // The old flag doesn't win, but a fresh listing still does.
        relaunched.applyHostPins(
            [pinRow("other", pinned: false), pinRow("a", pinned: false)],
            profile: "default",
            using: bridge
        )
        XCTAssertFalse(relaunched.isSessionPinned(staleRow))
        relaunched.applyHostPins(
            [pinRow("other", pinned: false), pinRow("a", pinned: true)],
            profile: "default",
            using: bridge
        )
        XCTAssertTrue(relaunched.isSessionPinned(pinRow("a", pinned: true)))
    }

    /// Unpinning a chat whose pin came only from Hermes' flag also loses its
    /// saved place, so pinning it again puts it on top (issue 4081).
    @MainActor
    func testUnpinningAHostOnlyPinDropsItsSavedOrder() {
        let suite = "SessionPinSyncTests.order.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defer { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.installDashboardTicketBridgeForTesting(DashboardTicketBridge(baseURL: Self.pinHost))
        appState.sessionPinSync.setHost(Self.pinHost)
        _ = appState.sessionPinSync.reconcile(
            pins: [], listed: [pinRow("other", pinned: false)], profile: "default"
        )

        let row = pinRow("a", pinned: true)
        appState.setPinnedChatOrder(["a"], profile: "default")
        XCTAssertTrue(appState.isSessionPinned(row))
        XCTAssertTrue(appState.pinnedChatOrder.ids(profile: "default").contains("a"))

        appState.toggleSessionPinned(row)
        XCTAssertFalse(appState.pinnedChatOrder.ids(profile: "default").contains("a"))
    }

    func testPinsHostWithoutTheFlagKeepsPhonePins() {
        var sync = pinSync()
        let outcome = sync.reconcile(pins: ["a"], listed: [pinRow("a", pinned: nil), pinRow("b", pinned: nil)], profile: "default")
        XCTAssertEqual(outcome, SessionPinSync.Reconciliation(pins: ["a"], uploads: []))
        XCTAssertFalse(sync.supportsPins(profile: "default", host: Self.pinHost))
        XCTAssertFalse(sync.isAdopted(profile: "default"))
    }

    func testPinsFirstSyncUploadsPhonePinsAndTakesHostPins() {
        var sync = pinSync()
        let listed = [pinRow("a", pinned: false), pinRow("b", pinned: true), pinRow("c", pinned: false)]
        let outcome = sync.reconcile(pins: ["a", "gone-from-listing"], listed: listed, profile: "default", now: Self.pinT0)
        XCTAssertEqual(outcome.pins, ["a", "gone-from-listing", "b"], "Host pins join after the phone's, in order")
        XCTAssertEqual(outcome.uploads, [
            SessionPinSync.Upload(pinID: "a", hostID: "a"),
            SessionPinSync.Upload(pinID: "gone-from-listing", hostID: "gone-from-listing"),
        ], "Pins on unlisted chats go up too")
        XCTAssertTrue(sync.supportsPins(profile: "default", host: Self.pinHost))
        XCTAssertFalse(sync.isAdopted(profile: "default"), "Not adopted until the uploads land")
    }

    func testPinsAdoptedOnceUploadsLand() {
        var sync = pinSync()
        _ = sync.reconcile(pins: ["a", "old"], listed: [pinRow("a", pinned: false)], profile: "default", now: Self.pinT0)
        sync.recordWrite(pinID: "a", profile: "default", pinned: true, at: Self.pinT0)
        sync.recordWrite(pinID: "old", profile: "default", pinned: true, at: Self.pinT0)
        sync.uploadSucceeded(pinID: "a", profile: "default")
        sync.uploadSucceeded(pinID: "old", profile: "default")

        // A listing fetched before the upload landed still says unpinned.
        let stale = sync.reconcile(pins: ["a", "old"], listed: [pinRow("a", pinned: false)], profile: "default", now: Self.pinT0)
        XCTAssertEqual(stale, SessionPinSync.Reconciliation(pins: ["a", "old"], uploads: []))
        XCTAssertFalse(sync.isAdopted(profile: "default"))

        let later = Self.pinT0.addingTimeInterval(SessionPinSync.pendingWriteLifetime + 1)
        let confirmed = sync.reconcile(pins: ["a", "old"], listed: [pinRow("a", pinned: true)], profile: "default", now: later)
        XCTAssertEqual(confirmed, SessionPinSync.Reconciliation(pins: ["a", "old"], uploads: []))
        XCTAssertTrue(sync.isAdopted(profile: "default"))
    }

    func testPinsUploadTheHostDidntKeepGoesAgain() {
        var sync = pinSync()
        _ = sync.reconcile(pins: ["a"], listed: [pinRow("a", pinned: false)], profile: "default", now: Self.pinT0)
        sync.recordWrite(pinID: "a", profile: "default", pinned: true, at: Self.pinT0)
        sync.uploadSucceeded(pinID: "a", profile: "default")
        let later = Self.pinT0.addingTimeInterval(SessionPinSync.pendingWriteLifetime + 1)
        let outcome = sync.reconcile(pins: ["a"], listed: [pinRow("a", pinned: false)], profile: "default", now: later)
        XCTAssertEqual(outcome.uploads, [SessionPinSync.Upload(pinID: "a", hostID: "a")])
        XCTAssertFalse(sync.isAdopted(profile: "default"), "Never adopted while the host disagrees")
    }

    func testPinsAdoptedHostDecides() {
        var sync = pinSync(adopted: true)
        let outcome = sync.reconcile(
            pins: ["a", "unlisted"],
            listed: [pinRow("a", pinned: false), pinRow("b", pinned: true)],
            profile: "default"
        )
        XCTAssertEqual(outcome.pins, ["unlisted", "b"], "Unpinned on Desktop leaves; an unlisted pin stays")
        XCTAssertEqual(outcome.uploads, [])
    }

    func testPinsOwnWriteOutranksAStaleListing() {
        var sync = pinSync(adopted: true)
        sync.recordWrite(pinID: "a", profile: "default", pinned: true, at: Self.pinT0)
        let stale = sync.reconcile(pins: ["a"], listed: [pinRow("a", pinned: false)], profile: "default", now: Self.pinT0)
        XCTAssertEqual(stale.pins, ["a"])

        let confirmed = sync.reconcile(pins: ["a"], listed: [pinRow("a", pinned: true)], profile: "default", now: Self.pinT0)
        XCTAssertEqual(confirmed.pins, ["a"])
        XCTAssertTrue(sync.pendingWrites.isEmpty, "A listing that shows the write retires it")

        let unpinnedElsewhere = sync.reconcile(pins: ["a"], listed: [pinRow("a", pinned: false)], profile: "default", now: Self.pinT0)
        XCTAssertEqual(unpinnedElsewhere.pins, [])
    }

    func testPinsFailedWriteOnlyDiscardsTheLatest() {
        var sync = pinSync()
        let first = sync.recordWrite(pinID: "a", profile: "default", pinned: true)
        let second = sync.recordWrite(pinID: "a", profile: "default", pinned: false)
        XCTAssertFalse(sync.discardWrite(pinID: "a", profile: "default", generation: first))
        XCTAssertTrue(sync.discardWrite(pinID: "a", profile: "default", generation: second))
        XCTAssertTrue(sync.pendingWrites.isEmpty)
    }

    /// A listing can confirm the latest write and retire its pending value
    /// before the answer arrives. A 404/410 for that write still decides
    /// the row, so its ledger key can go (issue 4133's review).
    func testPinsTheLatestWritesAnswerCountsAfterAListingRetiredIt() {
        var sync = pinSync(adopted: true)
        let generation = sync.recordWrite(pinID: "a", profile: "default", pinned: true, at: Self.pinT0)
        _ = sync.reconcile(pins: ["a"], listed: [pinRow("a", pinned: true)], profile: "default", now: Self.pinT0)
        XCTAssertTrue(sync.pendingWrites.isEmpty, "the listing confirmed the write")

        XCTAssertTrue(sync.discardWrite(pinID: "a", profile: "default", generation: generation),
                      "a later refusal for that write still counts")
        XCTAssertTrue(sync.forgetWrite(pinID: "a", profile: "default"))
    }

    /// Forgetting a deleted chat's write retires it: a late refusal that
    /// arrives for its in-flight write can't put the pin and its phone-only
    /// mark back, and a gone unpin's mark goes with it (issue 4133's review,
    /// issue 4161).
    func testPinsAForgottenWriteCannotComeBackOnALateRefusal() {
        var sync = pinSync()
        let generation = sync.recordWrite(pinID: "a", profile: "default", pinned: true, at: Self.pinT0)
        XCTAssertTrue(sync.noteGoneUnpin(pinID: "a", profile: "default"))
        XCTAssertTrue(sync.forgetWrite(pinID: "a", profile: "default"))

        XCTAssertFalse(sync.keepOnPhone(pinID: "a", profile: "default", generation: generation),
                       "the superseded write no longer decides")
        XCTAssertFalse(sync.isPhoneOnly(pinID: "a", profile: "default"))
        XCTAssertTrue(sync.goneUnpins.isEmpty, "a deleted chat's gone-unpin mark goes with its write")
    }

    func testPinsFollowTheLineageRoot() {
        var sync = pinSync(adopted: true)
        let tip = pinRow("tip", pinned: true, lineageRoot: "root")
        let outcome = sync.reconcile(pins: [], listed: [tip], profile: "default")
        XCTAssertEqual(outcome.pins, ["root"])
        let unpinned = sync.reconcile(pins: ["tip"], listed: [pinRow("tip", pinned: false, lineageRoot: "root")], profile: "default")
        XCTAssertEqual(unpinned.pins, [], "A pin stored under the tip's own id clears too")
    }

    func testPinsUploadWritesTheListedRowsOwnID() {
        var sync = pinSync()
        let outcome = sync.reconcile(
            pins: ["root"],
            listed: [pinRow("tip", pinned: false, lineageRoot: "root")],
            profile: "default"
        )
        XCTAssertEqual(outcome.uploads, [SessionPinSync.Upload(pinID: "root", hostID: "tip")])
    }

    func testPinsForgetADeletedProfile() {
        var sync = pinSync(adopted: true)
        _ = sync.reconcile(pins: [], listed: [pinRow("a", pinned: true)], profile: "default")
        sync.recordWrite(pinID: "a", profile: "default", pinned: false)
        sync.forget(profile: "default")
        XCTAssertFalse(sync.isAdopted(profile: "default"))
        XCTAssertFalse(sync.supportsPins(profile: "default", host: Self.pinHost))
        XCTAssertTrue(sync.pendingWrites.isEmpty)
    }

    func testPinsAnotherHostStartsOver() {
        var sync = pinSync(adopted: true)
        _ = sync.reconcile(pins: [], listed: [pinRow("a", pinned: true)], profile: "default")
        sync.recordWrite(pinID: "a", profile: "default", pinned: false)
        sync.setHost("https://other.example")
        XCTAssertFalse(sync.supportsPins(profile: "default", host: "https://other.example"))
        XCTAssertFalse(sync.isAdopted(profile: "default"))
        XCTAssertTrue(sync.pendingWrites.isEmpty)
    }

    func testDashboardRowsCarryHermesPinnedFlag() {
        let rows: [[String: Any]] = [
            ["id": "a", "title": "A", "message_count": 3, "pinned": true, "profile": "default"],
            ["id": "b", "title": "B", "message_count": 3, "pinned": false, "profile": "default"],
            ["id": "c", "title": "C", "message_count": 3, "profile": "default"],
        ]
        let sessions = MessageNormalizer.normalizeSessions(
            AnyCodable.from(["sessions": rows] as [String: Any]),
            profile: nil
        )
        XCTAssertEqual(sessions.first { $0.id == "a" }?.isPinned, true)
        XCTAssertEqual(sessions.first { $0.id == "b" }?.isPinned, false)
        XCTAssertNil(sessions.first { $0.id == "c" }?.isPinned)
    }

    /// A chat Hermes says is gone, or that was deleted here, leaves no write
    /// ledger key behind: a reused session id starts trusted (issue 4133).
    func testPinsForgetWriteDropsOnlyThatHostsEntry() {
        var sync = pinSync()
        sync.recordWrite(pinID: "a", profile: "default", pinned: true, at: Self.pinT0)
        let key = "\(Self.pinHost)\u{1F}default\u{1F}a"
        XCTAssertEqual(sync.writeLedger, [key])

        sync.setHost("https://other.example")
        XCTAssertFalse(sync.forgetWrite(pinID: "a", profile: "default"), "Another host's entry isn't this host's")
        XCTAssertEqual(sync.writeLedger, [key])

        sync.setHost(Self.pinHost)
        XCTAssertTrue(sync.forgetWrite(pinID: "a", profile: "default"))
        XCTAssertTrue(sync.writeLedger.isEmpty)
        XCTAssertFalse(sync.forgetWrite(pinID: "a", profile: "default"), "Already gone")
    }

    /// The 404/410 handler drops the pending write and its ledger key, and
    /// the removal is persisted for the next launch.
    @MainActor
    func testAPinWriteForAGoneChatPrunesTheLedger() {
        let suite = "SessionPinSync.gone.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defer { defaults.removePersistentDomain(forName: suite) }
        let bridge = DashboardTicketBridge(baseURL: Self.pinHost)

        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.installDashboardTicketBridgeForTesting(bridge)
        appState.sessionPinSync.setHost(Self.pinHost)
        let generation = appState.recordHostPinWrite(pinID: "a", profile: "default", pinned: true)
        XCTAssertEqual(appState.sessionPinSync.writeLedger, ["\(Self.pinHost)\u{1F}default\u{1F}a"])

        XCTAssertTrue(appState.dropGoneChatPin(pinID: "a", profile: "default", generation: generation))
        XCTAssertTrue(appState.sessionPinSync.writeLedger.isEmpty)
        XCTAssertTrue(appState.sessionPinSync.pendingWrites.isEmpty)

        let relaunched = AppState(defaults: defaults, loadSavedConnection: false)
        XCTAssertTrue(relaunched.sessionPinSync.writeLedger.isEmpty, "The pruned ledger is what is saved")
    }

    /// Deleting another profile's chat forgets that profile's ledger key too
    /// (issue 4133's review).
    @MainActor
    func testDeletingAnotherProfilesChatForgetsItsLedgerKey() async throws {
        let suite = "SessionPinSync.otherProfile.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defer { defaults.removePersistentDomain(forName: suite) }

        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.installDashboardTicketBridgeForTesting(DashboardTicketBridge(baseURL: Self.pinHost))
        appState.sessionPinSync.setHost(Self.pinHost)
        appState.recordHostPinWrite(pinID: "a", profile: "work", pinned: true)
        XCTAssertEqual(appState.sessionPinSync.writeLedger, ["\(Self.pinHost)\u{1F}work\u{1F}a"])

        appState.forgetDeletedChatPin(pinRow("a", pinned: true), profile: "work")
        XCTAssertTrue(appState.sessionPinSync.writeLedger.isEmpty)

        let relaunched = AppState(defaults: defaults, loadSavedConnection: false)
        XCTAssertTrue(relaunched.sessionPinSync.writeLedger.isEmpty)

        // The All-profiles delete path really calls it, not just the helper.
        let held = HeldDashboardRequests(baseURL: Self.pinHost)
        addTeardownBlock { @MainActor in held.shutdown() }
        let deleting = AppState(defaults: defaults, loadSavedConnection: false)
        deleting.installDashboardTicketBridgeForTesting(held.bridge)
        deleting.profiles = ["default", "work"]
        deleting.sessionPinSync.setHost(Self.pinHost)
        deleting.recordHostPinWrite(pinID: "a", profile: "work", pinned: true)
        XCTAssertEqual(deleting.sessionPinSync.writeLedger, ["\(Self.pinHost)\u{1F}work\u{1F}a"])
        var row = pinRow("a", pinned: true)
        row.profile = "work"
        let delete = Task { await deleting.deleteOtherProfileSession(row) }
        try await held.answer()             // the mutation snapshot read
        try await held.waitForRequests(2)   // the delete
        try await held.answer()
        let deleted = await delete.value
        XCTAssertTrue(deleted)
        XCTAssertTrue(deleting.sessionPinSync.writeLedger.isEmpty)
    }

    /// Deleting a chat drops its ledger key too; archiving keeps it, since
    /// the chat is still on the host (issue 4133).
    @MainActor
    func testDeletingAChatPrunesTheLedger() {
        let suite = "SessionPinSync.delete.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defer { defaults.removePersistentDomain(forName: suite) }

        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.installDashboardTicketBridgeForTesting(DashboardTicketBridge(baseURL: Self.pinHost))
        appState.sessionPinSync.setHost(Self.pinHost)
        appState.recordHostPinWrite(pinID: "a", profile: "default", pinned: true)
        let key = "\(Self.pinHost)\u{1F}default\u{1F}a"
        XCTAssertEqual(appState.sessionPinSync.writeLedger, [key])

        appState.removePinnedState(for: pinRow("a", pinned: true))
        XCTAssertTrue(appState.sessionPinSync.writeLedger.isEmpty)

        let relaunched = AppState(defaults: defaults, loadSavedConnection: false)
        XCTAssertTrue(relaunched.sessionPinSync.writeLedger.isEmpty)
    }

    /// A delete before the launch's first pin listing has no
    /// `sessionPinSync.host` yet; the deleting bridge's host still prunes
    /// the persisted key (issue 4133's review).
    @MainActor
    func testDeletingAChatBeforeTheFirstListingStillPrunesThePersistedKey() {
        let suite = "SessionPinSync.earlyDelete.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "\(Self.pinHost)\u{1F}default\u{1F}a"
        defaults.set([key], forKey: "conduit.hostPinWriteLedger.v1")

        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.installDashboardTicketBridgeForTesting(DashboardTicketBridge(baseURL: Self.pinHost))
        XCTAssertNil(appState.sessionPinSync.host, "no listing has set the sync host yet")

        appState.removePinnedState(for: pinRow("a", pinned: false))
        XCTAssertTrue(appState.sessionPinSync.writeLedger.isEmpty)
        XCTAssertNil(defaults.stringArray(forKey: "conduit.hostPinWriteLedger.v1"))
    }

    /// An unpin Hermes answers as a gone chat prunes the ledger key, so a
    /// reused id starts trusted, but the cached row's old flag can't put the
    /// pin back before a listing decides the id (issue 4161).
    func testPinsAGoneChatsUnpinStopsTrustingItsCachedFlag() {
        var sync = pinSync(adopted: true)
        _ = sync.reconcile(pins: [], listed: [pinRow("other", pinned: false)], profile: "default", now: Self.pinT0)
        let generation = sync.recordWrite(pinID: "a", profile: "default", pinned: false, at: Self.pinT0)
        XCTAssertTrue(sync.discardWrite(pinID: "a", profile: "default", generation: generation))
        XCTAssertTrue(sync.forgetWrite(pinID: "a", profile: "default"))
        XCTAssertTrue(sync.noteGoneUnpin(pinID: "a", profile: "default"))

        XCTAssertFalse(
            sync.canTrustHostPinnedFlag(for: pinRow("a", pinned: true), profile: "default", host: Self.pinHost),
            "the cached row's old flag can't repaint the unpin"
        )

        // A listing that says unpinned leaves the mark: a running turn's row
        // kept from before it can still carry the old flag.
        let stillUnpinned = sync.reconcile(pins: [], listed: [pinRow("a", pinned: false)], profile: "default", now: Self.pinT0)
        XCTAssertEqual(stillUnpinned.pins, [])
        XCTAssertFalse(
            sync.canTrustHostPinnedFlag(for: pinRow("a", pinned: true), profile: "default", host: Self.pinHost),
            "a retained row kept ahead of the listing can't repaint the unpin"
        )

        // A listing that shows the pin again decides it, and puts it back in
        // the phone's list, so the mark has nothing left to hold off.
        let listed = sync.reconcile(pins: [], listed: [pinRow("a", pinned: true)], profile: "default", now: Self.pinT0)
        XCTAssertEqual(listed.pins, ["a"])
        XCTAssertTrue(sync.canTrustHostPinnedFlag(for: pinRow("a", pinned: true), profile: "default", host: Self.pinHost))

        // The mark belongs to the host that answered; another host starts
        // with none of it.
        XCTAssertTrue(sync.noteGoneUnpin(pinID: "b", profile: "default"))
        sync.setHost("https://other.example")
        _ = sync.reconcile(pins: [], listed: [pinRow("other", pinned: false)], profile: "default", now: Self.pinT0)
        XCTAssertTrue(sync.goneUnpins.isEmpty)
    }

    /// A pin toggle whose PATCH answers 404/410 drops the pin and its ledger
    /// key, for either direction of the toggle (issue 4159).
    @MainActor
    func testAPinToggleAnsweredGonePrunesTheLedger() async throws {
        for (status, pinned) in [(404, false), (410, true)] {
            let suite = "SessionPinSync.toggleGone.\(status).\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite) ?? .standard
            defer { defaults.removePersistentDomain(forName: suite) }

            let held = HeldDashboardRequests(baseURL: Self.pinHost)
            addTeardownBlock { @MainActor in held.shutdown() }
            let appState = AppState(defaults: defaults, loadSavedConnection: false)
            appState.installDashboardTicketBridgeForTesting(held.bridge)
            appState.sessionPinSync.setHost(Self.pinHost)
            _ = appState.sessionPinSync.reconcile(
                pins: [], listed: [pinRow("other", pinned: false)], profile: "default"
            )
            let row = pinRow("a", pinned: !pinned)
            appState.setLocalPin(row, pinned: !pinned, profile: "default")
            XCTAssertEqual(appState.isSessionPinned(row), !pinned)

            appState.toggleSessionPinned(row)
            try await held.answer([:], toPathEnding: "/mutation-snapshot", status: 200)
            try await held.waitForRequests(2)
            try await held.answer(["detail": "not found"], toPathEnding: "/api/sessions/a", status: status)
            await appState.hostPinWriteChain?.value

            XCTAssertFalse(appState.pinnedSessionIDs.contains("a"), "the gone chat's pin is gone")
            XCTAssertTrue(
                appState.sessionPinSync.writeLedger.isEmpty,
                "a reused session id starts trusted (status \(status))"
            )
            XCTAssertNil(defaults.stringArray(forKey: "conduit.hostPinWriteLedger.v1"))
        }
    }

    /// An unpin-on-host whose PATCH answers 404/410 drops the pin and the
    /// ledger key, and the cached row's flag can't show it pinned again
    /// (issues 4159, 4161).
    @MainActor
    func testAnUnpinOnHostAnsweredGoneLeavesTheRowUnpinned() async throws {
        for status in [404, 410] {
            let suite = "SessionPinSync.unpinGone.\(status).\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite) ?? .standard
            defer { defaults.removePersistentDomain(forName: suite) }

            let held = HeldDashboardRequests(baseURL: Self.pinHost)
            addTeardownBlock { @MainActor in held.shutdown() }
            let appState = AppState(defaults: defaults, loadSavedConnection: false)
            appState.installDashboardTicketBridgeForTesting(held.bridge)
            appState.sessionPinSync.setHost(Self.pinHost)
            _ = appState.sessionPinSync.reconcile(
                pins: [], listed: [pinRow("other", pinned: false)], profile: "default"
            )
            let row = pinRow("a", pinned: true)
            appState.setLocalPin(row, pinned: true, profile: "default")
            XCTAssertTrue(appState.isSessionPinned(row))

            appState.removePinnedState(for: row, unpinOnHost: true)
            try await held.answer([:], toPathEnding: "/mutation-snapshot", status: 200)
            try await held.waitForRequests(2)
            try await held.answer(["detail": "not found"], toPathEnding: "/api/sessions/a", status: status)
            await appState.hostPinWriteChain?.value

            XCTAssertFalse(appState.pinnedSessionIDs.contains("a"))
            XCTAssertTrue(appState.sessionPinSync.writeLedger.isEmpty)
            XCTAssertFalse(
                appState.isSessionPinned(row),
                "the cached row's old flag can't put the unpin back (status \(status))"
            )

            // A listing that carries a current flag decides it again, so a
            // reused id's pin isn't lost.
            appState.applyHostPins(
                [pinRow("other", pinned: false), pinRow("a", pinned: true)],
                profile: "default",
                using: held.bridge
            )
            XCTAssertTrue(appState.isSessionPinned(pinRow("a", pinned: true)))
        }
    }

    /// A successful delete of another profile's chat prunes its ledger key
    /// even when another dashboard took the screen while it was in flight;
    /// the screen-local pin and read cleanup still wait for ownership
    /// (issue 4160).
    @MainActor
    func testDeletingAnotherProfilesChatPrunesItsLedgerAfterADashboardSwitch() async throws {
        let suite = "SessionPinSync.deleteSwitch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defer { defaults.removePersistentDomain(forName: suite) }

        let held = HeldDashboardRequests(baseURL: Self.pinHost)
        addTeardownBlock { @MainActor in held.shutdown() }
        let deleting = AppState(defaults: defaults, loadSavedConnection: false)
        deleting.installDashboardTicketBridgeForTesting(held.bridge)
        deleting.profiles = ["default", "work"]
        deleting.sessionPinSync.setHost(Self.pinHost)
        deleting.recordHostPinWrite(pinID: "a", profile: "work", pinned: true)
        XCTAssertEqual(deleting.sessionPinSync.writeLedger, ["\(Self.pinHost)\u{1F}work\u{1F}a"])
        var row = pinRow("a", pinned: true)
        row.profile = "work"

        let delete = Task { await deleting.deleteOtherProfileSession(row) }
        try await held.answer()             // the mutation snapshot read
        try await held.waitForRequests(2)   // the delete
        deleting.dashboardSwitchGeneration &+= 1  // the screen moves on
        try await held.answer()
        let deleted = await delete.value

        XCTAssertFalse(deleted, "the answer belongs to the dashboard the screen left")
        XCTAssertTrue(deleting.sessionPinSync.writeLedger.isEmpty, "its ledger key goes with the chat anyway")
        let relaunched = AppState(defaults: defaults, loadSavedConnection: false)
        XCTAssertTrue(relaunched.sessionPinSync.writeLedger.isEmpty)
    }

    /// A delete whose old bridge answers after the screen left it prunes the
    /// ledger key too (issue 4160).
    @MainActor
    func testDeletingAnotherProfilesChatPrunesItsLedgerWhenTheOldBridgeAnswers() async throws {
        let suite = "SessionPinSync.deleteAfterSwitch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defer { defaults.removePersistentDomain(forName: suite) }

        let held = HeldDashboardRequests(baseURL: Self.pinHost)
        addTeardownBlock { @MainActor in held.shutdown() }
        let deleting = AppState(defaults: defaults, loadSavedConnection: false)
        deleting.installDashboardTicketBridgeForTesting(held.bridge)
        deleting.profiles = ["default", "work"]
        deleting.sessionPinSync.setHost(Self.pinHost)
        deleting.recordHostPinWrite(pinID: "a", profile: "work", pinned: true)
        var row = pinRow("a", pinned: true)
        row.profile = "work"

        let delete = Task { await deleting.deleteOtherProfileSession(row) }
        try await held.answer()             // the mutation snapshot read
        try await held.waitForRequests(2)   // the delete
        held.bridge.invalidate()            // the screen moved to another dashboard
        try await held.answer()             // the old bridge answers anyway
        let deleted = await delete.value

        XCTAssertFalse(deleted)
        XCTAssertTrue(deleting.sessionPinSync.writeLedger.isEmpty)
        XCTAssertNil(defaults.stringArray(forKey: "conduit.hostPinWriteLedger.v1"))
    }

    /// All's combined read notes which profiles carry Hermes' `pinned` flag
    /// without reconciling or adopting them, retires matching pending writes,
    /// and clears gone-unpin marks only when a listing shows the pin again
    /// (issue 4186).
    func testNoteSupportedSeedsProfilesRetiresMatchingPendingWritesAndClearsGoneUnpinsOnPin() {
        var sync = pinSync()
        sync.noteSupported(profile: "work", listed: [pinRow("a", pinned: nil)], now: Self.pinT0)
        XCTAssertFalse(sync.supportsPins(profile: "work", host: Self.pinHost))

        let unpinGen = sync.recordWrite(pinID: "a", profile: "work", pinned: false, at: Self.pinT0)
        XCTAssertEqual(sync.pendingPinValue(pinID: "a", profile: "work", host: Self.pinHost, now: Self.pinT0), false)
        XCTAssertNil(sync.pendingPinValue(pinID: "a", profile: "work", host: "https://other.example", now: Self.pinT0))
        let expired = Self.pinT0.addingTimeInterval(SessionPinSync.pendingWriteLifetime + 1)
        XCTAssertNil(sync.pendingPinValue(pinID: "a", profile: "work", host: Self.pinHost, now: expired))

        // A stale listing still carrying pinned: true seeds support but holds
        // the pending unpin in place.
        sync.noteSupported(profile: "work", listed: [pinRow("a", pinned: true)], now: Self.pinT0)
        XCTAssertTrue(sync.supportsPins(profile: "work", host: Self.pinHost))
        XCTAssertFalse(sync.isAdopted(profile: "work"), "noteSupported never adopts a profile")
        XCTAssertEqual(sync.pendingPinValue(pinID: "a", profile: "work", host: Self.pinHost, now: Self.pinT0), false)

        // A fresh listing showing pinned: false retires the matching pending write.
        sync.noteSupported(profile: "work", listed: [pinRow("a", pinned: false)], now: Self.pinT0)
        XCTAssertNil(sync.pendingPinValue(pinID: "a", profile: "work", host: Self.pinHost, now: Self.pinT0))

        // A gone-chat unpin survives a pinned: false listing and clears only on pinned: true.
        XCTAssertTrue(sync.discardWrite(pinID: "a", profile: "work", generation: unpinGen))
        XCTAssertTrue(sync.noteGoneUnpin(pinID: "a", profile: "work"))
        XCTAssertTrue(sync.isGoneUnpin(pinID: "a", profile: "work", host: Self.pinHost))
        sync.noteSupported(profile: "work", listed: [pinRow("a", pinned: false)], now: Self.pinT0)
        XCTAssertTrue(sync.isGoneUnpin(pinID: "a", profile: "work", host: Self.pinHost))
        sync.noteSupported(profile: "work", listed: [pinRow("a", pinned: true)], now: Self.pinT0)
        XCTAssertFalse(sync.isGoneUnpin(pinID: "a", profile: "work", host: Self.pinHost))
    }

    /// Path A (issue 4186): unpinning another profile's chat in All reaches
    /// Hermes even when that profile was never activated or reconciled this
    /// session — both after an All poll and directly from a row whose own
    /// `isPinned` is non-nil — and an in-flight stale poll cannot re-pin it.
    @MainActor
    func testCrossProfileUnpinInAllReachesHostWithoutActivatingThatProfile() async throws {
        let suite = "SessionPinSync.allPathA.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defer { defaults.removePersistentDomain(forName: suite) }

        let held = HeldDashboardRequests(baseURL: Self.pinHost)
        addTeardownBlock { @MainActor in held.shutdown() }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.installDashboardTicketBridgeForTesting(held.bridge)
        appState.profiles = ["default", "work"]
        appState.setAllProfilesChatsOn(true)

        // All's initial read returns a pinned `work` chat without `work` ever
        // having been opened or reconciled.
        try await held.answer(
            ["sessions": [
                ["id": "b", "title": "Work chat", "message_count": 3, "pinned": true, "profile": "work"],
            ]],
            toPathEnding: "/api/profiles/sessions",
            status: 200
        )
        await appState.allProfilesCatalogTask?.value

        XCTAssertTrue(appState.sessionPinSync.supportsPins(profile: "work", host: Self.pinHost))
        let row = try XCTUnwrap(appState.allProfilesCatalog.sessions.first { $0.id == "b" })
        XCTAssertTrue(appState.isSessionPinned(row))

        appState.toggleSessionPinned(row)
        XCTAssertFalse(appState.isSessionPinned(row), "in-flight unpin overrides the stale row copy")

        // A stale All poll carrying pinned: true while the PATCH is in flight
        // cannot re-pin the row.
        appState.noteHostPinSupport([row], using: held.bridge)
        XCTAssertFalse(appState.isSessionPinned(row))

        try await held.answer([:], toPathEnding: "/mutation-snapshot", status: 200)
        try await held.waitForRequests(1, method: "PATCH")
        let patch = try XCTUnwrap(held.requests(method: "PATCH").last)
        XCTAssertTrue(patch.path.hasSuffix("/api/sessions/b"))
        let patchBody = try XCTUnwrap(patch.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        XCTAssertEqual(patchBody["pinned"] as? Bool, false)
        XCTAssertEqual(patchBody["profile"] as? String, "work")
        try await held.answer(["ok": true], toPathEnding: "/api/sessions/b", status: 200)
        await appState.hostPinWriteChain?.value

        // A fresh listing showing pinned: false retires the pending write.
        var unpinnedRow = row
        unpinnedRow.isPinned = false
        appState.noteHostPinSupport([unpinnedRow], using: held.bridge)
        XCTAssertNil(appState.sessionPinSync.pendingPinValue(pinID: "b", profile: "work", host: Self.pinHost))
        XCTAssertFalse(appState.isSessionPinned(unpinnedRow))

        // Direct toggle variant: without any prior All poll or reconcile, a row
        // carrying its own non-nil `isPinned` still sends the PATCH.
        let directHeld = HeldDashboardRequests(baseURL: Self.pinHost)
        addTeardownBlock { @MainActor in directHeld.shutdown() }
        let directState = AppState(defaults: defaults, loadSavedConnection: false)
        directState.installDashboardTicketBridgeForTesting(directHeld.bridge)
        directState.profiles = ["default", "work"]
        var directRow = pinRow("c", pinned: true)
        directRow.profile = "work"

        directState.toggleSessionPinned(directRow)
        try await directHeld.answer([:], toPathEnding: "/mutation-snapshot", status: 200)
        try await directHeld.waitForRequests(1, method: "PATCH")
        XCTAssertTrue(try XCTUnwrap(directHeld.requests(method: "PATCH").last).path.hasSuffix("/api/sessions/c"))
        try await directHeld.answer(["ok": true], toPathEnding: "/api/sessions/c", status: 200)
        await directState.hostPinWriteChain?.value
    }

    /// Path B (issue 4186): when unpinning another profile's chat in All fails
    /// (transient error or Hermes 403 refusal), Conduit surfaces the pin-sync
    /// notice, marks the chat phone-only, keeps it unpinned in All across
    /// fresh polls (matching its own profile's view and surviving relaunch),
    /// and clears the mark when re-pinned.
    @MainActor
    func testCrossProfileFailedUnpinInAllShowsNoticeStaysUnpinnedAndRetriesOnRepin() async throws {
        for (status, detail) in [(500, "server error"), (403, "permission_denied")] {
            let suite = "SessionPinSync.allPathB.\(status).\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite) ?? .standard
            defer { defaults.removePersistentDomain(forName: suite) }

            let held = HeldDashboardRequests(baseURL: Self.pinHost)
            addTeardownBlock { @MainActor in held.shutdown() }
            let appState = AppState(defaults: defaults, loadSavedConnection: false)
            appState.installDashboardTicketBridgeForTesting(held.bridge)
            appState.profiles = ["default", "work"]

            var workRow = pinRow("b", pinned: true)
            workRow.profile = "work"
            appState.activeProfile = "work"
            appState.applyHostPins([workRow], profile: "work", using: held.bridge)
            appState.activeProfile = "default"
            appState.restorePinnedSessions(for: "default")
            XCTAssertTrue(appState.isSessionPinned(workRow))

            // Toggle 1 (Unpin) fails on the host.
            appState.toggleSessionPinned(workRow)
            try await held.answer([:], toPathEnding: "/mutation-snapshot", status: 200)
            try await held.waitForRequests(1, method: "PATCH")
            try await held.answer(["detail": detail], toPathEnding: "/api/sessions/b", status: status)
            await appState.hostPinWriteChain?.value

            XCTAssertTrue(appState.sessionPinSync.isPhoneOnly(pinID: "b", profile: "work"))
            let notice = try XCTUnwrap(appState.pinSyncNotice?.message, "cross-profile failure must show a notice (status \(status))")
            XCTAssertTrue(notice.contains(AppLocalization.string("Unpinned on this iPhone only.", table: .chat).prefix(20)))

            // A fresh All listing still carrying pinned: true cannot re-pin the chat.
            appState.noteHostPinSupport([workRow], using: held.bridge)
            XCTAssertFalse(appState.isSessionPinned(workRow), "phone-only unpin stands over the listing in All")

            // The chat's own profile view agrees: unpinned there too.
            appState.activeProfile = "work"
            appState.restorePinnedSessions(for: "work")
            XCTAssertFalse(appState.isSessionPinned(workRow), "own profile view agrees with All")
            appState.activeProfile = "default"
            appState.restorePinnedSessions(for: "default")

            // Survives a relaunch even before any listing sets `sessionPinSync.host`.
            let relaunched = AppState(defaults: defaults, loadSavedConnection: false)
            relaunched.installDashboardTicketBridgeForTesting(held.bridge)
            relaunched.profiles = ["default", "work"]
            XCTAssertFalse(relaunched.isSessionPinned(workRow), "persisted phone-only unpin survives relaunch")

            // Re-pinning clears the phone-only mark and asks Hermes again.
            appState.toggleSessionPinned(workRow)
            XCTAssertFalse(appState.sessionPinSync.isPhoneOnly(pinID: "b", profile: "work"))
            try await held.answer([:], toPathEnding: "/mutation-snapshot", status: 200)
            try await held.waitForRequests(2, method: "PATCH")
            let repinBody = try XCTUnwrap(held.requests(method: "PATCH").last?.body.flatMap {
                try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
            })
            XCTAssertEqual(repinBody["pinned"] as? Bool, true)
            try await held.answer(["ok": true], toPathEnding: "/api/sessions/b", status: 200)
            await appState.hostPinWriteChain?.value
        }
    }

    /// Unpinning a phone-only chat clears the mark and retries the host PATCH
    /// when Hermes' flag still shows it pinned, while unpinning a phone-only
    /// pin Hermes already considers unpinned stays local with no request or
    /// notice (issue 4186).
    @MainActor
    func testPhoneOnlyUnpinRetriesOnlyWhenHostFlagStillShowsPinned() async throws {
        let suite = "SessionPinSync.phoneOnlyUnpinRetry.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defer { defaults.removePersistentDomain(forName: suite) }

        let held = HeldDashboardRequests(baseURL: Self.pinHost)
        addTeardownBlock { @MainActor in held.shutdown() }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.installDashboardTicketBridgeForTesting(held.bridge)
        appState.profiles = ["default", "work"]
        appState.sessionPinSync.setHost(Self.pinHost)
        appState.sessionPinSync.markSupported(profile: "work")

        // Case 1: phone-only pin where Hermes already says unpinned -> unpin
        // stays local (zero requests, zero notices).
        var localOnlyRow = pinRow("local", pinned: false)
        localOnlyRow.profile = "work"
        appState.setLocalPin(localOnlyRow, pinned: true, profile: "work")
        let localGen = appState.recordHostPinWrite(pinID: "local", profile: "work", pinned: true)
        XCTAssertTrue(appState.keepPinOnPhone("local", profile: "work", generation: localGen, pinned: true))
        XCTAssertTrue(appState.isSessionPinned(localOnlyRow))

        appState.toggleSessionPinned(localOnlyRow)
        await appState.hostPinWriteChain?.value
        XCTAssertTrue(held.sent.isEmpty, "no PATCH when Hermes already has the chat unpinned")
        XCTAssertNil(appState.pinSyncNotice)
        XCTAssertTrue(appState.sessionPinSync.isPhoneOnly(pinID: "local", profile: "work"))
        XCTAssertFalse(appState.isSessionPinned(localOnlyRow))

        // Case 2: phone-only pin whose host flag says pinned: true -> unpin
        // clears the phone-only mark and sends the unpin PATCH to Hermes.
        var hostPinnedRow = pinRow("both", pinned: true)
        hostPinnedRow.profile = "work"
        appState.setLocalPin(hostPinnedRow, pinned: true, profile: "work")
        let bothGen = appState.recordHostPinWrite(pinID: "both", profile: "work", pinned: true)
        XCTAssertTrue(appState.keepPinOnPhone("both", profile: "work", generation: bothGen, pinned: true))
        XCTAssertTrue(appState.isSessionPinned(hostPinnedRow))

        appState.toggleSessionPinned(hostPinnedRow)
        XCTAssertFalse(appState.sessionPinSync.isPhoneOnly(pinID: "both", profile: "work"))
        try await held.answer([:], toPathEnding: "/mutation-snapshot", status: 200)
        try await held.waitForRequests(1, method: "PATCH")
        let patchBody = try XCTUnwrap(held.requests(method: "PATCH").last?.body.flatMap {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        })
        XCTAssertEqual(patchBody["pinned"] as? Bool, false)
        XCTAssertEqual(patchBody["profile"] as? String, "work")
        try await held.answer(["ok": true], toPathEnding: "/api/sessions/both", status: 200)
        await appState.hostPinWriteChain?.value
        XCTAssertFalse(appState.sessionPinSync.isPhoneOnly(pinID: "both", profile: "work"))
    }

    /// A cross-profile unpin in All that Hermes answers 404/410 prunes the
    /// ledger key and keeps a stale `pinned: true` row unpinned (issue 4186).
    @MainActor
    func testCrossProfileUnpinAnsweredGoneKeepsRowUnpinned() async throws {
        let suite = "SessionPinSync.allGoneUnpin.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defer { defaults.removePersistentDomain(forName: suite) }

        let held = HeldDashboardRequests(baseURL: Self.pinHost)
        addTeardownBlock { @MainActor in held.shutdown() }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.installDashboardTicketBridgeForTesting(held.bridge)
        appState.profiles = ["default", "work"]

        var row = pinRow("gone", pinned: true)
        row.profile = "work"
        appState.toggleSessionPinned(row)
        try await held.answer([:], toPathEnding: "/mutation-snapshot", status: 200)
        try await held.waitForRequests(1, method: "PATCH")
        try await held.answer(["detail": "not found"], toPathEnding: "/api/sessions/gone", status: 404)
        await appState.hostPinWriteChain?.value

        XCTAssertTrue(appState.sessionPinSync.writeLedger.isEmpty)
        XCTAssertNil(appState.pinSyncNotice)
        XCTAssertFalse(appState.isSessionPinned(row), "a stale pinned: true row cannot re-pin a gone chat")
    }
}

// MARK: - Session mutation identity

/// Hermes main refuses a session PATCH or DELETE without a request id and
/// the row's revision (409 mutation_identity_required).
extension ChatReadStateTests {
    func testSessionMutationIdentityReadsTheSnapshotRevision() throws {
        let snapshot: [String: Any] = [
            "session_id": "abc", "exists": true,
            "runtime_revision": NSNumber(value: 7), "runtime_generation": NSNumber(value: 2)
        ]
        let fields = try XCTUnwrap(SessionMutationIdentity.fields(snapshot: snapshot, requestID: "req-1"))
        XCTAssertEqual(fields["request_id"] as? String, "req-1")
        XCTAssertEqual(fields["expected_revision"] as? Int, 7)
        XCTAssertEqual(fields["expected_generation"] as? Int, 2)
    }

    func testSessionMutationIdentityKeepsARevisionOfZeroOrOne() throws {
        let zero = try XCTUnwrap(SessionMutationIdentity.fields(snapshot: ["runtime_revision": NSNumber(value: 0), "runtime_generation": NSNull()], requestID: "r"))
        XCTAssertEqual(zero["expected_revision"] as? Int, 0)
        XCTAssertNil(zero["expected_generation"])
        let one = try XCTUnwrap(SessionMutationIdentity.fields(snapshot: ["runtime_revision": NSNumber(value: 1)], requestID: "r"))
        XCTAssertEqual(one["expected_revision"] as? Int, 1)
    }

    func testSessionMutationIdentityIsAbsentForAnOlderHost() {
        XCTAssertNil(SessionMutationIdentity.fields(snapshot: [:]))
        XCTAssertNil(SessionMutationIdentity.fields(snapshot: ["runtime_revision": NSNumber(value: true)]))
    }

    func testSessionMutationIdentityGoesInADeleteQuery() {
        let path = SessionMutationIdentity.path(
            "/api/sessions/abc?profile=work",
            adding: ["request_id": "r-1", "expected_revision": 3]
        )
        XCTAssertEqual(path, "/api/sessions/abc?profile=work&expected_revision=3&request_id=r-1")
        XCTAssertEqual(SessionMutationIdentity.path("/api/sessions/abc", adding: ["expected_revision": 3]), "/api/sessions/abc?expected_revision=3")
    }

    func testSessionMutationRetriesOnlyHermesConflicts() {
        func retries(_ status: Int, _ detail: String) -> Bool {
            SessionMutationIdentity.warrantsRetry(DashboardTicketBridgeError.http(status: status, detail: detail))
        }
        XCTAssertTrue(retries(409, "revision_conflict"))
        XCTAssertTrue(retries(409, #"{"detail":"stale_generation"}"#))
        XCTAssertTrue(retries(409, "mutation_identity_required"))
        XCTAssertFalse(retries(409, "session_busy"))
        XCTAssertFalse(retries(409, "lock held by another gateway"))
        XCTAssertFalse(retries(404, "not_found"))
    }

    func testSessionWriteConflictReadsAsBusy() {
        let busy = AppLocalization.string("Hermes is busy right now. Wait a moment, then try again.")
        XCTAssertEqual(DashboardTicketBridgeError.describe(status: 409, detail: #"{"detail":"mutation_identity_required"}"#), busy)
        XCTAssertEqual(DashboardTicketBridgeError.describe(status: 409, detail: "session_busy"), busy)
    }

    @MainActor
    private func mutationAppState() -> AppState {
        let suite = "SessionMutation.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return AppState(defaults: defaults, loadSavedConnection: false)
    }

    @MainActor
    func testSessionPatchReadsTheSnapshotThenCarriesItsIdentity() async throws {
        let appState = mutationAppState()
        var calls: [(path: String, method: String, body: [String: Any]?)] = []
        _ = try await appState.sendSessionMutation("abc", body: ["pinned": true], profile: "work") { path, method, body in
            calls.append((path, method, body))
            return method == "GET" ? ["runtime_revision": 4, "runtime_generation": 2] : ["ok": true]
        }
        XCTAssertEqual(calls.map(\.method), ["GET", "PATCH"])
        XCTAssertTrue(calls[0].path.hasPrefix("/api/sessions/abc/mutation-snapshot"))
        let body = try XCTUnwrap(calls[1].body)
        XCTAssertEqual(body["pinned"] as? Bool, true)
        XCTAssertEqual(body["profile"] as? String, "work")
        XCTAssertEqual(body["expected_revision"] as? Int, 4)
        XCTAssertEqual(body["expected_generation"] as? Int, 2)
        XCTAssertNotNil(body["request_id"] as? String)
    }

    @MainActor
    func testSessionDeleteCarriesTheIdentityInItsQuery() async throws {
        let appState = mutationAppState()
        var paths: [String] = []
        _ = try await appState.sendSessionMutation("abc", body: nil, profile: "default") { path, method, _ in
            paths.append("\(method) \(path)")
            return method == "GET" ? ["runtime_revision": 7] : [:]
        }
        XCTAssertEqual(paths.count, 2)
        XCTAssertTrue(paths[1].hasPrefix("DELETE /api/sessions/abc?expected_revision=7&request_id="))
    }

    @MainActor
    func testSessionWriteRetriesOnceWithAFreshSnapshot() async throws {
        let appState = mutationAppState()
        var revisions: [Int] = []
        var requestIDs: [String] = []
        var snapshots = 0
        _ = try await appState.sendSessionMutation("abc", body: ["archived": true], profile: "default") { _, method, body in
            if method == "GET" {
                snapshots += 1
                // The first snapshot read fails, so the first write goes bare.
                if snapshots == 1 { throw DashboardTicketBridgeError.http(status: 0, detail: "Load failed") }
                return ["runtime_revision": 9]
            }
            if let id = body?["request_id"] as? String { requestIDs.append(id) }
            guard let revision = body?["expected_revision"] as? Int else {
                throw DashboardTicketBridgeError.http(status: 409, detail: "mutation_identity_required")
            }
            revisions.append(revision)
            return [:]
        }
        XCTAssertEqual(snapshots, 2)
        XCTAssertEqual(revisions, [9])
        XCTAssertEqual(requestIDs.count, 1)
    }

    @MainActor
    func testSessionWriteDoesNotRetryABusySession() async {
        let appState = mutationAppState()
        var writes = 0
        do {
            _ = try await appState.sendSessionMutation("abc", body: ["title": "x"], profile: "default") { _, method, _ in
                if method == "GET" { return ["runtime_revision": 1] }
                writes += 1
                throw DashboardTicketBridgeError.http(status: 409, detail: "session_busy")
            }
            XCTFail("A busy session should fail the write")
        } catch {
            XCTAssertEqual(writes, 1)
        }
    }

    @MainActor
    func testSessionWritesSkipTheSnapshotOnAnOlderHost() async throws {
        let appState = mutationAppState()
        var methods: [String] = []
        let olderHost: (String, String, [String: Any]?) async throws -> [String: Any] = { _, method, _ in
            methods.append(method)
            if method == "GET" { throw DashboardTicketBridgeError.http(status: 404, detail: "Not Found") }
            return [:]
        }
        _ = try await appState.sendSessionMutation("abc", body: ["pinned": true], profile: "default", using: olderHost)
        _ = try await appState.sendSessionMutation("abc", body: ["pinned": false], profile: "default", using: olderHost)
        XCTAssertEqual(methods, ["GET", "PATCH", "PATCH"])
    }

    func testOnlyAFrameworkNotFoundMeansNoSnapshotRoute() {
        XCTAssertTrue(SessionMutationIdentity.isMissingRoute(#"{"detail":"Not Found"}"#))
        XCTAssertFalse(SessionMutationIdentity.isMissingRoute("not_found"))
        XCTAssertFalse(SessionMutationIdentity.isMissingRoute("Session not found"))
    }

    func testPinsHermesRefusedStayOnThePhone() {
        var sync = pinSync(adopted: true)
        let write = sync.recordWrite(pinID: "old", profile: "default", pinned: true, at: Self.pinT0)
        XCTAssertTrue(sync.keepOnPhone(pinID: "old", profile: "default", generation: write))
        XCTAssertTrue(sync.isPhoneOnly(pinID: "old", profile: "default"))
        XCTAssertFalse(sync.isPhoneOnly(pinID: "old", profile: "work"))
        let outcome = sync.reconcile(
            pins: ["old"],
            listed: [pinRow("old", pinned: false), pinRow("b", pinned: true)],
            profile: "default",
            now: Self.pinT0
        )
        XCTAssertEqual(outcome.pins, ["old", "b"], "The host's unpinned flag can't drop a pin it refused")
        XCTAssertEqual(outcome.uploads, [])
    }

    func testPinsHermesRefusedNeverGoUpAndDontHoldOffAdoption() {
        var sync = pinSync()
        let oldDefaultWrite = sync.recordWrite(pinID: "old", profile: "default", pinned: true)
        sync.keepOnPhone(pinID: "old", profile: "default", generation: oldDefaultWrite)
        let unlistedDefaultWrite = sync.recordWrite(pinID: "unlisted", profile: "default", pinned: true)
        sync.keepOnPhone(pinID: "unlisted", profile: "default", generation: unlistedDefaultWrite)
        let outcome = sync.reconcile(
            pins: ["old", "unlisted"],
            listed: [pinRow("old", pinned: false)],
            profile: "default",
            now: Self.pinT0
        )
        XCTAssertEqual(outcome, SessionPinSync.Reconciliation(pins: ["old", "unlisted"], uploads: []))
        XCTAssertTrue(sync.isAdopted(profile: "default"))
    }

    func testPinsHermesRefusedAreKeptPerHostAndProfile() {
        var sync = pinSync()
        let oldDefaultWrite = sync.recordWrite(pinID: "old", profile: "default", pinned: true)
        sync.keepOnPhone(pinID: "old", profile: "default", generation: oldDefaultWrite)
        let oldWorkWrite = sync.recordWrite(pinID: "old", profile: "work", pinned: true)
        sync.keepOnPhone(pinID: "old", profile: "work", generation: oldWorkWrite)
        var restored = SessionPinSync(phoneOnly: sync.phoneOnly)
        restored.setHost(Self.pinHost)
        XCTAssertTrue(restored.isPhoneOnly(pinID: "old", profile: "default"), "Survives a relaunch")
        restored.forget(profile: "default")
        XCTAssertFalse(restored.isPhoneOnly(pinID: "old", profile: "default"))
        XCTAssertTrue(restored.isPhoneOnly(pinID: "old", profile: "work"))
        restored.setHost("https://other.example")
        XCTAssertFalse(restored.isPhoneOnly(pinID: "old", profile: "work"))
        restored.reset()
        XCTAssertTrue(restored.phoneOnly.isEmpty)
    }

    func testHermesRefusalIsNotAnExpiredSignIn() {
        XCTAssertTrue(SessionMutationIdentity.isRefusal(DashboardTicketBridgeError.http(status: 403, detail: "permission_denied")))
        XCTAssertTrue(SessionMutationIdentity.isRefusal(DashboardTicketBridgeError.http(status: 403, detail: " profile_mismatch\n")))
        XCTAssertTrue(SessionMutationIdentity.isRefusal(DashboardTicketBridgeError.http(status: 403, detail: "permission_denied: history claim required")))
        XCTAssertFalse(SessionMutationIdentity.isRefusal(DashboardTicketBridgeError.http(status: 403, detail: "Forbidden")))
        XCTAssertFalse(SessionMutationIdentity.isRefusal(DashboardTicketBridgeError.http(status: 409, detail: "permission_denied")))
        XCTAssertFalse(SessionMutationIdentity.isRefusal(DashboardTicketBridgeError.signInRequired))
        XCTAssertEqual(
            DashboardTicketBridgeError.describe(status: 403, detail: "permission_denied"),
            AppLocalization.string("Hermes only lets the computer it runs on change this older chat. Change it there instead.", table: .connection)
        )
        XCTAssertEqual(
            DashboardTicketBridgeError.describe(status: 403, detail: "profile_mismatch"),
            AppLocalization.string("Hermes says this chat belongs to another profile. Switch to that profile, then try again.", table: .connection)
        )
        XCTAssertEqual(
            DashboardTicketBridgeError.describe(status: 403, detail: "Forbidden"),
            AppLocalization.string("Hermes turned this down because the dashboard sign-in expired or doesn't allow it. Sign in again, then try once more.", table: .connection)
        )
    }

    func testPinsAStaleRefusalLeavesANewerWriteAlone() {
        var sync = pinSync(adopted: true)
        let pin = sync.recordWrite(pinID: "old", profile: "default", pinned: true, at: Self.pinT0)
        sync.recordWrite(pinID: "old", profile: "default", pinned: false, at: Self.pinT0)
        XCTAssertFalse(sync.keepOnPhone(pinID: "old", profile: "default", generation: pin))
        XCTAssertFalse(sync.isPhoneOnly(pinID: "old", profile: "default"))
        XCTAssertEqual(sync.pendingWrites["default\u{1F}old"]?.pinned, false, "The newer write still stands")
    }

    func testPinsClearingThePhoneOnlyMarkLetsListingsFollowHermes() {
        var sync = pinSync(adopted: true)
        let oldDefaultWrite = sync.recordWrite(pinID: "old", profile: "default", pinned: true)
        sync.keepOnPhone(pinID: "old", profile: "default", generation: oldDefaultWrite)
        XCTAssertTrue(sync.clearPhoneOnly(pinID: "old", profile: "default"))
        XCTAssertFalse(sync.isPhoneOnly(pinID: "old", profile: "default"))
        XCTAssertFalse(sync.clearPhoneOnly(pinID: "old", profile: "default"))
        let outcome = sync.reconcile(pins: [], listed: [pinRow("old", pinned: true)], profile: "default", now: Self.pinT0)
        XCTAssertEqual(outcome.pins, ["old"], "Listings follow Hermes for the chat again")
    }

    func testPinsARefusalAfterThePendingWriteLapsedStillMarks() {
        var sync = pinSync(adopted: true)
        let write = sync.recordWrite(pinID: "old", profile: "default", pinned: true, at: Self.pinT0)
        _ = sync.reconcile(
            pins: ["old"],
            listed: [pinRow("b", pinned: false)],
            profile: "default",
            now: Self.pinT0.addingTimeInterval(SessionPinSync.pendingWriteLifetime + 1)
        )
        XCTAssertNil(sync.pendingWrites["default\u{1F}old"], "The pending entry lapsed")
        XCTAssertTrue(sync.keepOnPhone(pinID: "old", profile: "default", generation: write))
        XCTAssertTrue(sync.isPhoneOnly(pinID: "old", profile: "default"))
    }

    func testPinKeptOnThePhoneSaysWhatHermesSaid() {
        let conflict = "admission_conflict"
        let pinned = PinSyncNotice(error: DashboardTicketBridgeError.http(status: 409, detail: conflict), pinned: true)
        XCTAssertEqual(pinned.message, AppLocalization.string("Pinned on this iPhone only. \(conflict)", table: .chat))
        let refusal = DashboardTicketBridgeError.describe(status: 403, detail: "permission_denied")
        let unpinned = PinSyncNotice(error: DashboardTicketBridgeError.http(status: 403, detail: "permission_denied"), pinned: false)
        XCTAssertEqual(unpinned.message, AppLocalization.string("Unpinned on this iPhone only. \(refusal)", table: .chat))
        let repeated = PinSyncNotice(error: DashboardTicketBridgeError.http(status: 409, detail: conflict), pinned: true)
        XCTAssertNotEqual(pinned, repeated, "A repeat failure shows again")
    }
}
