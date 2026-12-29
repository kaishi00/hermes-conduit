import Combine
import SwiftUI
import UIKit
import XCTest
@testable import Conduit

private struct CrossProfileTestWaitTimedOut: Error {}

/// Regression coverage for the cross-profile presentation-cache corruption:
/// a coalesced stream flush scheduled under profile A was able to wake after
/// `switchProfile(to:)` changed the active profile and write profile A's
/// captured session ID through profile B's cache namespace. The debounce is
/// exercised through an injected suspension instead of wall-clock sleeps so
/// every interleaving below is deterministic.
@MainActor
final class CrossProfilePresentationCacheTests: XCTestCase {

    // MARK: - Fixtures

    private let outgoingTranscript = [
        ChatMessage(id: "a1", role: .assistant, content: "Outgoing answer", timestamp: "ts-a1")
    ]

    private func session(_ id: String, profile: String = "default") -> SessionSummary {
        SessionSummary(
            id: id,
            alternateIds: [],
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

    /// One-shot cancellation-aware suspension used as the injected debounce
    /// sleep. `onCancel` releases the parked task so the coalesced operation
    /// observes cancellation exactly like `Task.sleep` would. Test-only
    /// type, never shared across production concurrency domains;
    /// `@unchecked Sendable` is sound because every field is guarded by
    /// `lock`.
    private final class FlushDebounceGate: @unchecked Sendable {
        private let lock = NSLock()
        private var waiter: CheckedContinuation<Void, Never>?
        private var engagement: CheckedContinuation<Void, Never>?
        private var isReleased = false

        func suspend() async {
            await withCheckedContinuation { continuation in
                self.lock.lock()
                if self.isReleased {
                    self.lock.unlock()
                    continuation.resume()
                    return
                }
                self.waiter = continuation
                let pendingEngagement = self.engagement
                self.engagement = nil
                self.lock.unlock()
                pendingEngagement?.resume()
            }
        }

        func waitUntilEngaged() async {
            await withCheckedContinuation { continuation in
                self.lock.lock()
                if self.waiter != nil || self.isReleased {
                    self.lock.unlock()
                    continuation.resume()
                    return
                }
                self.engagement = continuation
                self.lock.unlock()
            }
        }

        func release() {
            lock.lock()
            isReleased = true
            let pendingWaiter = waiter
            waiter = nil
            let pendingEngagement = engagement
            engagement = nil
            lock.unlock()
            pendingWaiter?.resume()
            pendingEngagement?.resume()
        }
    }

    private func makeGatePark() -> (gate: FlushDebounceGate, park: @Sendable (Duration) async throws -> Void) {
        let gate = FlushDebounceGate()
        let park: @Sendable (Duration) async throws -> Void = { _ in
            try await withTaskCancellationHandler {
                await gate.suspend()
            } onCancel: {
                gate.release()
            }
        }
        return (gate, park)
    }

    private func makeHarness(
        lifecycleOperations: ChatResumeLifecycleOperations,
        groups: GroupChatLifecycleOperations = .live,
        offlineChatCache: OfflineChatCacheStore? = nil,
        park: @escaping @Sendable (Duration) async throws -> Void
    ) -> (
        appState: AppState,
        coordinator: ChatResumeCoordinator,
        cache: SessionPresentationCache,
        defaults: UserDefaults,
        suiteName: String
    ) {
        let suiteName = "CrossProfilePresentationCacheTests." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            fatalError("Failed to create test UserDefaults suite")
        }
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        let store = ChatResumeStore(defaults: defaults)
        store.setBehavior(.continueWhereLeftOff)
        let coordinator = ChatResumeCoordinator(store: store)
        let cache = SessionPresentationCache(defaults: defaults)
        let appState = AppState(
            defaults: defaults,
            chatResumeCoordinator: coordinator,
            recoverySequence: ChatResumeRecoverySequence(),
            loadSavedConnection: false,
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: lifecycleOperations,
            groupChatOperations: groups,
            sessionPresentationCache: cache,
            offlineChatCache: offlineChatCache,
            presentationCacheDebounceSuspension: park
        )
        return (appState, coordinator, cache, defaults, suiteName)
    }

    private func workSessionFixtures() -> (session: SessionSummary, messages: [ChatMessage]) {
        (
            session("work-session", profile: "work"),
            [ChatMessage(id: "work-message", role: .assistant, content: "Work", timestamp: "ts-w1")]
        )
    }

    private func switchLifecycleOperations(
        workCatalog: [SessionSummary],
        openMessages: @MainActor @escaping (HermesClient) -> [ChatMessage]
    ) -> ChatResumeLifecycleOperations {
        ChatResumeLifecycleOperations(
            connectClient: { _ in },
            loadCatalog: { client, _ in
                (client.profile ?? "default") == "work" ? workCatalog : []
            },
            mintTicket: { _ in "profile-ticket" },
            openSession: { client, sessionID, _ in
                SessionResumeResult(
                    sessionId: sessionID,
                    messages: openMessages(client),
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            loadProfiles: {},
            loadBusyInputMode: { _ in },
            loadProfileDisplayPreferences: {},
            loadSlashCommands: {}
        )
    }

    private func seedOutgoingTranscript(
        in appState: AppState,
        connection: HermesConnection,
        sessionID: String
    ) {
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.isConnected = true
        appState.showLogin = false
        appState.sessions = [session(sessionID)]
        appState.activeSessionId = sessionID
        appState.messages = outgoingTranscript
    }

    /// Timestamp restored by the cache for a matching probe row. Empty string
    /// means "no cached entry supplied metadata" (nothing persisted); a
    /// non-empty value proves a cache entry exists carrying that timestamp.
    private func cachedTimestamp(
        of cache: SessionPresentationCache,
        profile: String,
        sessionID: String
    ) -> String {
        let probe = [
            ChatMessage(id: "a1", role: .assistant, content: "Outgoing answer", timestamp: "")
        ]
        return cache.merge(probe, profile: profile, sessionIDs: [sessionID]).first?.timestamp ?? ""
    }

    /// Persisted namespace contents as [cache-key -> message IDs] for exact
    /// namespace-level assertions. The production record shape is
    /// intentionally private; the storage version key pins this decoding.
    private func persistedCache(from defaults: UserDefaults) -> [String: [String]] {
        struct Entry: Decodable {
            struct Row: Decodable { let id: String }
            let messages: [Row]
        }
        guard let data = defaults.data(forKey: "conduit.sessionPresentation.v1"),
              let map = try? JSONDecoder().decode([String: Entry].self, from: data) else {
            return [:]
        }
        return map.mapValues { $0.messages.map(\.id) }
    }

    // MARK: - Tests

    /// The reported bug: a stream event parks a presentation-cache flush under
    /// profile A/session A, the app switches to profile B before it fires, and
    /// when the parked operation finally runs it must neither populate
    /// profile B's namespace nor lose profile A's outgoing transcript.
    func testStreamFlushAcrossProfileSwitchCannotContaminateTargetProfile() async {
        let (gate, park) = makeGatePark()
        let defaultSession = session("session-a")
        let fixtures = workSessionFixtures()
        let harness = makeHarness(
            lifecycleOperations: switchLifecycleOperations(
                workCatalog: [fixtures.session]
            ) { client in
                (client.profile ?? "default") == "work" ? fixtures.messages : []
            },
            park: park
        )
        let connection = HermesConnection(baseUrl: "https://127.0.0.1:1", ticket: "saved-ticket")
        harness.coordinator.rememberSession(.dashboard(profile: "default", sessionID: defaultSession.id), for: "default")
        harness.coordinator.rememberSession(.dashboard(profile: "work", sessionID: fixtures.session.id), for: "work")
        seedOutgoingTranscript(in: harness.appState, connection: connection, sessionID: defaultSession.id)
        harness.appState.installChatViewportSnapshotProvider(id: UUID()) {
            ChatRenderedViewportSnapshot(
                sessionKey: ChatScrollSessionKey(profile: "default", sessionID: "session-a"),
                snapshot: ChatScrollSnapshot(anchorMessageID: "default-anchor", followsLatest: true)
            )
        }

        // Step 3: a stream event belonging to session A schedules the deferred
        // presentation-cache flush; the injected scheduler parks it mid-debounce
        // before anything is persisted.
        harness.appState.handleStreamEvent(.cwdUpdate(sessionId: defaultSession.id, cwd: "/tmp/a"))
        let parkedOperation = harness.appState.presentationCacheFlushOperationForTesting
        XCTAssertNotNil(parkedOperation, "The stream event must schedule the coalesced flush")
        await gate.waitUntilEngaged()
        XCTAssertEqual(
            cachedTimestamp(of: harness.cache, profile: "default", sessionID: defaultSession.id),
            "",
            "Nothing may be persisted while the debounced flush is still parked"
        )

        // Step 4: switch to profile B before the deferred flush fires.
        await harness.appState.switchProfile(to: "work")

        XCTAssertEqual(harness.appState.activeProfile, "work")
        XCTAssertEqual(harness.appState.messages, fixtures.messages)

        // Step 5: run the old flush now that profile B is active. The parked
        // operation had cancellation delivered synchronously during the
        // switch's pre-change flush; awaiting it deterministically settles
        // whichever defensive layer applies first (cancel or profile fence).
        gate.release()
        await parkedOperation?.value

        // Step 6: profile B's cache must not hold anything keyed to A's
        // session identity. Profile B's own session row may legitimately
        // exist (its resume flushes under its own namespace), but it may
        // only contain profile B's own transcript.
        XCTAssertEqual(
            cachedTimestamp(of: harness.cache, profile: "work", sessionID: defaultSession.id),
            "",
            "A stale flush must never write profile A's transcript into profile B's namespace"
        )

        // Step 7: profile A's latest transcript survived the switch because the
        // pre-change boundary flushed synchronously while A was active.
        XCTAssertEqual(
            cachedTimestamp(of: harness.cache, profile: "default", sessionID: defaultSession.id),
            "ts-a1",
            "The outgoing profile's transcript metadata must be preserved across the switch"
        )
        // Schema-proof persistence assertions: the parked flush's captured
        // identity may never appear under work, work's own row (written by
        // its post-switch resume) holds only its own transcript, and the
        // final store contains exactly these two namespaced entries.
        let store = persistedCache(from: harness.defaults)
        XCTAssertNil(store["work|session-a"])
        for (key, ids) in store where key.hasPrefix("work|") {
            XCTAssertEqual(
                Set(ids),
                Set(["work-message"]),
                "\(key) may only hold profile B's own transcript rows, got \(ids)"
            )
        }
        XCTAssertEqual(
            Set(store.keys),
            Set(["default|session-a", "work|" + fixtures.session.id.lowercased()]),
            "Unexpected cache namespaces after the switch: \(store.keys)"
        )
    }

    /// Guard against overcorrecting: when the profile does not change, the
    /// fenced deferred flush must still land normally (stream coalescing is
    /// preserved, just identity-checked).
    func testDeferredFlushStillLandsWhenProfileUnchanged() async {
        let (gate, park) = makeGatePark()
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(),
            park: park
        )
        let connection = HermesConnection(baseUrl: "https://127.0.0.1:1", ticket: "saved-ticket")
        seedOutgoingTranscript(in: harness.appState, connection: connection, sessionID: "session-a")

        harness.appState.handleStreamEvent(.cwdUpdate(sessionId: "session-a", cwd: "/tmp/a"))
        let parkedOperation = harness.appState.presentationCacheFlushOperationForTesting
        XCTAssertNotNil(parkedOperation)
        await gate.waitUntilEngaged()
        XCTAssertEqual(cachedTimestamp(of: harness.cache, profile: "default", sessionID: "session-a"), "")

        gate.release()
        await parkedOperation?.value

        XCTAssertEqual(
            cachedTimestamp(of: harness.cache, profile: "default", sessionID: "session-a"),
            "ts-a1",
            "Same-profile deferred flushes must land unchanged once the debounce elapses"
        )
    }

    /// connect(with:profile:) is a legitimate profile-switch entry point
    /// that upholds the same hard boundary as switchProfile: its forward
    /// transition flushes the outgoing transcript synchronously (cancelling
    /// the parked flush), fences anything scheduled under the old identity,
    /// and nothing from session A ever reaches work's namespace.
    func testConnectProfileChangePreservesOutgoingAndFencesStaleFlush() async {
        let (gate, park) = makeGatePark()
        let fixtures = workSessionFixtures()
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                connectClient: { _ in },
                loadCatalog: { _, _ in [self.session(fixtures.session.id, profile: "work")] },
                mintTicket: { _ in "connect-ticket" },
                openSession: { _, sessionID, _ in
                    SessionResumeResult(
                        sessionId: sessionID,
                        messages: fixtures.messages,
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                },
                refreshContext: { _, _ in }
            ),
            park: park
        )
        let connection = HermesConnection(baseUrl: "https://127.0.0.1:1", ticket: "saved-ticket")
        harness.coordinator.rememberSession(.dashboard(profile: "work", sessionID: fixtures.session.id), for: "work")
        seedOutgoingTranscript(in: harness.appState, connection: connection, sessionID: "session-a")

        harness.appState.handleStreamEvent(.cwdUpdate(sessionId: "session-a", cwd: "/tmp/a"))
        let parkedOperation = harness.appState.presentationCacheFlushOperationForTesting
        XCTAssertNotNil(parkedOperation)
        await gate.waitUntilEngaged()

        // Profile changes through connect; the boundary lives inside
        // setActiveProfile(_:), which no identity mutation can bypass.
        await harness.appState.connect(with: connection, profile: "work")
        XCTAssertEqual(harness.appState.activeProfile, "work")

        gate.release()
        await parkedOperation?.value

        let store = persistedCache(from: harness.defaults)
        XCTAssertNil(
            store["work|session-a"],
            "The stale task must not deposit session-A presentation data into the work namespace"
        )
        // The connect boundary must also preserve the outgoing transcript
        // synchronously while default was still active.
        XCTAssertEqual(store["default|session-a"], ["a1"])
        XCTAssertEqual(
            cachedTimestamp(of: harness.cache, profile: "default", sessionID: "session-a"),
            "ts-a1",
            "The outgoing profile's transcript metadata must survive a connect-driven switch"
        )
    }

    /// While the profile switched to connects, the outgoing profile's
    /// transcript is gone: it used to show under the new chat's title for the
    /// whole switch (#1442). The new chat's own transcript replaces it.
    func testTheOutgoingTranscriptLeavesWhenTheProfileChangesOver() async {
        let fixtures = workSessionFixtures()
        final class Observed {
            weak var appState: AppState?
            var whileConnecting: (profile: String, messages: [ChatMessage])?
        }
        let observed = Observed()
        var operations = switchLifecycleOperations(workCatalog: [fixtures.session]) { client in
            (client.profile ?? "default") == "work" ? fixtures.messages : []
        }
        operations.connectClient = { _ in
            guard let appState = observed.appState else { return }
            observed.whileConnecting = (appState.activeProfile, appState.messages)
        }
        let harness = makeHarness(lifecycleOperations: operations) { _ in }
        observed.appState = harness.appState
        let connection = HermesConnection(baseUrl: "https://127.0.0.1:1", ticket: "saved-ticket")
        harness.coordinator.rememberSession(.dashboard(profile: "default", sessionID: "session-a"), for: "default")
        harness.coordinator.rememberSession(.dashboard(profile: "work", sessionID: fixtures.session.id), for: "work")
        seedOutgoingTranscript(in: harness.appState, connection: connection, sessionID: "session-a")

        await harness.appState.switchProfile(to: "work")

        XCTAssertEqual(observed.whileConnecting?.profile, "work")
        XCTAssertEqual(observed.whileConnecting?.messages, [])
        XCTAssertEqual(harness.appState.messages, fixtures.messages)
    }

    /// The open socket isn't tied to a profile: a switch hands it to the new
    /// profile's client instead of minting a ticket and opening another,
    /// about two seconds on a slow path (#1442).
    func testAProfileSwitchKeepsTheOpenSocket() async throws {
        let fixtures = workSessionFixtures()
        final class Counts { var mints = 0; var sockets = 0 }
        let counts = Counts()
        var operations = switchLifecycleOperations(workCatalog: [fixtures.session]) { client in
            (client.profile ?? "default") == "work" ? fixtures.messages : []
        }
        operations.connectClient = nil
        operations.mintTicket = { _ in
            counts.mints += 1
            return "profile-ticket"
        }
        let transport = ClarifyFakeTransport()
        let socket = ClarifyFakeSocket()
        transport.nextSocket = {
            counts.sockets += 1
            return socket
        }
        let harness = makeHarness(lifecycleOperations: operations) { _ in }
        let connection = HermesConnection(baseUrl: "https://127.0.0.1:1", ticket: "saved-ticket")
        harness.coordinator.rememberSession(.dashboard(profile: "default", sessionID: "session-a"), for: "default")
        harness.coordinator.rememberSession(.dashboard(profile: "work", sessionID: fixtures.session.id), for: "work")
        seedOutgoingTranscript(in: harness.appState, connection: connection, sessionID: "session-a")
        let outgoing = HermesClient(connection: connection, profile: "default", transportFactory: { transport })
        transport.open(socket)
        try await outgoing.connect()
        harness.appState.client = outgoing
        addTeardownBlock { harness.appState.client?.disconnect() }

        await harness.appState.switchProfile(to: "work")

        XCTAssertEqual(harness.appState.activeProfile, "work")
        let incoming = try XCTUnwrap(harness.appState.client)
        XCTAssertFalse(incoming === outgoing)
        XCTAssertEqual(incoming.profile, "work")
        XCTAssertTrue(incoming.isConnected)
        XCTAssertFalse(outgoing.isConnected)
        XCTAssertEqual(socket.closeCode, .invalid, "The socket stays open for the new profile")
        XCTAssertEqual(counts.sockets, 1, "No second socket is opened")
        XCTAssertEqual(counts.mints, 0, "No ticket is minted")
        XCTAssertEqual(harness.appState.messages, fixtures.messages)
    }

    /// A room's private chat with an agent of another profile, refused there
    /// as the authority's `not_found`, is left for the opener to ask about:
    /// neither gone nor said to have failed.
    func testARoomChatInAnotherProfileNotFoundForAMomentIsAskedAbout() async {
        let delay = AppState.resumeAskAgainDelay
        AppState.resumeAskAgainDelay = .zero
        defer { AppState.resumeAskAgainDelay = delay }
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.openSession = { _, _, _ in
            throw RpcError(code: 4001, message: "not_found", reason: "not_found", method: "session.resume")
        }
        operations.botRoster = { _ in BotRosterSnapshot(bots: [], supportsBotProtocol: false) }
        operations.findBotChat = { _, _ in [] }
        let harness = makeHarness(lifecycleOperations: operations) { _ in }
        let connection = HermesConnection(baseUrl: "https://127.0.0.1:1", ticket: "saved-ticket")
        seedOutgoingTranscript(in: harness.appState, connection: connection, sessionID: "session-a")

        let outcome = await harness.appState.openRoomChatSession("room-chat", profile: "work", title: "About Zoo trip")

        XCTAssertEqual(harness.appState.activeProfile, "work")
        XCTAssertEqual(outcome, .notFound)
        XCTAssertNil(harness.appState.notificationRouteFailure)
        XCTAssertNil(harness.appState.errorMessage)
    }

    /// A failed switch rolls the outgoing profile's projects back with
    /// whether they are Hermes' newest read: rows a failed refresh kept
    /// stay marked so, and Projects' only project doesn't open from them
    /// (FEATURE_MAP "The only project opening by itself"). A saved-list
    /// seed leaves with the saved list (`dismissSavedChatList`).
    func testFailedSwitchRollbackRestoresTheProjectsReadState() async {
        let fixtures = workSessionFixtures()
        struct ForcedSwitchFailure: Error {}
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                // Fails after the list was cleared for the target profile.
                connectClient: { _ in throw ForcedSwitchFailure() },
                loadCatalog: { _, _ in [self.session(fixtures.session.id, profile: "work")] },
                mintTicket: { _ in "profile-ticket" },
                openSession: { _, sessionID, _ in
                    SessionResumeResult(
                        sessionId: sessionID,
                        messages: fixtures.messages,
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                },
                refreshContext: { _, _ in },
                loadBusyInputMode: { _ in }
            ),
            park: { _ in }
        )
        let connection = HermesConnection(baseUrl: "https://127.0.0.1:1", ticket: "saved-ticket")
        harness.coordinator.rememberSession(.dashboard(profile: "default", sessionID: "session-a"), for: "default")
        seedOutgoingTranscript(in: harness.appState, connection: connection, sessionID: "session-a")
        let home = ProjectSummary(id: "home", title: "Home", isHome: true, sessionCount: 0, previewSessions: [])
        let appState = harness.appState

        // A failed refresh's kept rows.
        appState.projects = [home]
        appState.supportsProjects = true
        appState.projectsLastReadFailed = true
        appState.projectsLoadFailed = false
        XCTAssertFalse(appState.shownProjectsReadFromHermes)

        await appState.switchProfile(to: "work")

        XCTAssertEqual(appState.activeProfile, "default", "the switch rolled back")
        XCTAssertEqual(appState.projects, [home])
        XCTAssertTrue(appState.supportsProjects)
        XCTAssertTrue(appState.projectsLastReadFailed, "the failed read stays failed")
        XCTAssertFalse(appState.projectsLoadFailed)
        XCTAssertFalse(appState.shownProjectsReadFromHermes, "the only project doesn't open from them")
    }

    /// A read of the outgoing list that lands while the switch runs (during
    /// its ticket mint) comes back on rollback with its own flags: a
    /// success's rows count as Hermes' newest read, a failure's kept rows
    /// don't. The rows and their flags are taken at the same moment.
    func testFailedSwitchRollbackRestoresAReadThatLandedMidSwitch() async {
        for readSucceeded in [true, false] {
            let fixtures = workSessionFixtures()
            struct ForcedSwitchFailure: Error {}
            final class Holder { weak var appState: AppState? }
            let holder = Holder()
            let home = ProjectSummary(id: "home", title: "Home", isHome: true, sessionCount: 0, previewSessions: [])
            let fresh = ProjectSummary(id: "fresh", title: "Fresh", isHome: false, sessionCount: 0, previewSessions: [])
            let harness = makeHarness(
                lifecycleOperations: ChatResumeLifecycleOperations(
                    connectClient: { _ in throw ForcedSwitchFailure() },
                    loadCatalog: { _, _ in [self.session(fixtures.session.id, profile: "work")] },
                    mintTicket: { _ in
                        // The outgoing profile's projects read lands now.
                        if let appState = holder.appState {
                            if readSucceeded {
                                appState.projects = [fresh]
                                appState.projectsLastReadFailed = false
                            } else {
                                appState.projectsLastReadFailed = true
                            }
                        }
                        return "profile-ticket"
                    },
                    openSession: { _, sessionID, _ in
                        SessionResumeResult(
                            sessionId: sessionID,
                            messages: fixtures.messages,
                            snapshot: SessionRuntimeSnapshot(object: [:])
                        )
                    },
                    refreshContext: { _, _ in },
                    loadBusyInputMode: { _ in }
                ),
                park: { _ in }
            )
            holder.appState = harness.appState
            let connection = HermesConnection(baseUrl: "https://127.0.0.1:1", ticket: "saved-ticket")
            harness.coordinator.rememberSession(.dashboard(profile: "default", sessionID: "session-a"), for: "default")
            seedOutgoingTranscript(in: harness.appState, connection: connection, sessionID: "session-a")
            let appState = harness.appState
            appState.projects = [home]
            appState.supportsProjects = true
            appState.projectsLastReadFailed = false

            await appState.switchProfile(to: "work")

            XCTAssertEqual(appState.activeProfile, "default", "the switch rolled back")
            if readSucceeded {
                XCTAssertEqual(appState.projects, [fresh], "the read that landed, not the rows from before it")
                XCTAssertFalse(appState.projectsLastReadFailed)
            } else {
                XCTAssertEqual(appState.projects, [home])
                XCTAssertTrue(appState.projectsLastReadFailed, "the failure that landed mid-switch stays")
            }
        }
    }

    /// A failed switch that already flipped the identity must fence anything
    /// scheduled mid-attempt, and rollback flushes the RESTORED previous
    /// profile's transcript under its own namespace only — never leaving
    /// partially-loaded target rows behind.
    func testFailedSwitchRollbackLeavesOnlyRestoredProfileNamespace() async {
        let (gate, park) = makeGatePark()
        let fixtures = workSessionFixtures()
        struct ForcedSwitchFailure: Error {}
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                // Fail AFTER the identity has already flipped so the
                // rollback path exercises the mid-attempt fence + restore.
                connectClient: { _ in throw ForcedSwitchFailure() },
                loadCatalog: { _, _ in [self.session(fixtures.session.id, profile: "work")] },
                mintTicket: { _ in "profile-ticket" },
                openSession: { _, sessionID, _ in
                    SessionResumeResult(
                        sessionId: sessionID,
                        messages: fixtures.messages,
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                },
                refreshContext: { _, _ in },
                loadBusyInputMode: { _ in }
            ),
            park: park
        )
        let connection = HermesConnection(baseUrl: "https://127.0.0.1:1", ticket: "saved-ticket")
        harness.coordinator.rememberSession(.dashboard(profile: "default", sessionID: "session-a"), for: "default")
        harness.coordinator.rememberSession(.dashboard(profile: "work", sessionID: fixtures.session.id), for: "work")
        seedOutgoingTranscript(in: harness.appState, connection: connection, sessionID: "session-a")
        harness.appState.installChatViewportSnapshotProvider(id: UUID()) {
            ChatRenderedViewportSnapshot(
                sessionKey: ChatScrollSessionKey(profile: "default", sessionID: "session-a"),
                snapshot: ChatScrollSnapshot(anchorMessageID: "default-anchor", followsLatest: true)
            )
        }

        // Parked flush under default/session-a before attempting the switch.
        harness.appState.handleStreamEvent(.cwdUpdate(sessionId: "session-a", cwd: "/tmp/a"))
        await gate.waitUntilEngaged()

        await harness.appState.switchProfile(to: "work")

        XCTAssertEqual(harness.appState.activeProfile, "default")
        XCTAssertEqual(harness.appState.messages, self.outgoingTranscript)

        gate.release()
        await Task.yield()

        // With no rollback flush and openSession never reached, nothing may
        // be persisted during or after the aborted attempt beyond the
        // pre-flip boundary write: exactly the restored profile's own
        // namespace survives.
        let store = persistedCache(from: harness.defaults)
        XCTAssertEqual(
            Set(store.keys),
            Set(["default|session-a"]),
            "A failed switch must leave only the restored profile's namespace, got \(store.keys)"
        )
        XCTAssertEqual(store["default|session-a"], ["a1"])
        for (key, ids) in store where key.hasPrefix("work|") {
            XCTAssertEqual(
                Set(ids),
                Set(["work-message"]),
                "\(key) may only hold work's own transcript rows, got \(ids)"
            )
        }
    }

    /// The epoch fence's distinguishing case: default → work → back to
    /// default while the original flush is still parked. The profile-string
    /// guard alone would green-light the write after the round trip; only
    /// the epoch check drops it. The two forward boundary flushes along the
    /// way must have landed exactly each profile's own transcript.
    func testStaleFlushIsFencedAcrossRoundTripBackToOriginProfile() async {
        let (gate, park) = makeGatePark()
        let defaultSession = session("session-a")
        let fixtures = workSessionFixtures()
        let harness = makeHarness(
            lifecycleOperations: switchLifecycleOperations(
                workCatalog: [fixtures.session]
            ) { client in
                (client.profile ?? "default") == "work" ? fixtures.messages : []
            },
            park: park
        )
        let connection = HermesConnection(baseUrl: "https://127.0.0.1:1", ticket: "saved-ticket")
        harness.coordinator.rememberSession(.dashboard(profile: "default", sessionID: defaultSession.id), for: "default")
        harness.coordinator.rememberSession(.dashboard(profile: "work", sessionID: fixtures.session.id), for: "work")
        seedOutgoingTranscript(in: harness.appState, connection: connection, sessionID: defaultSession.id)
        harness.appState.installChatViewportSnapshotProvider(id: UUID()) {
            ChatRenderedViewportSnapshot(
                sessionKey: ChatScrollSessionKey(profile: "default", sessionID: "session-a"),
                snapshot: ChatScrollSnapshot(anchorMessageID: "default-anchor", followsLatest: true)
            )
        }

        harness.appState.handleStreamEvent(.cwdUpdate(sessionId: defaultSession.id, cwd: "/tmp/a"))
        let parkedOperation = harness.appState.presentationCacheFlushOperationForTesting
        XCTAssertNotNil(parkedOperation)
        await gate.waitUntilEngaged()

        // Round trip inside the parked flush's lifetime.
        await harness.appState.switchProfile(to: "work")
        XCTAssertEqual(harness.appState.activeProfile, "work")
        await harness.appState.switchProfile(to: "default")
        XCTAssertEqual(harness.appState.activeProfile, "default")

        gate.release()
        await parkedOperation?.value

        XCTAssertNil(
            persistedCache(from: harness.defaults)["work|session-a"],
            "The round-tripped flush must stay fenced despite the matching profile string"
        )
        XCTAssertEqual(
            cachedTimestamp(of: harness.cache, profile: "default", sessionID: defaultSession.id),
            "ts-a1",
            "The original profile's transcript must survive the round trip"
        )
        let store = persistedCache(from: harness.defaults)
        for (key, ids) in store where key.hasPrefix("work|") {
            XCTAssertEqual(
                Set(ids),
                Set(["work-message"]),
                "\(key) may only hold work's own transcript rows, got \(ids)"
            )
        }
    }
}

// MARK: - Combined dashboards (multi-instance stage 3)

extension CrossProfilePresentationCacheTests {
    /// Two combined dashboards with the first one connected, over a socket
    /// that stays open until the test closes it.
    private func combinedDashboards(
        operations: ChatResumeLifecycleOperations,
        groups: GroupChatLifecycleOperations = .live,
        offlineChatCache: OfflineChatCacheStore? = nil,
        park: @escaping @Sendable (Duration) async throws -> Void = { _ in }
    ) async throws -> (appState: AppState, mac: SavedDashboard, vps: SavedDashboard, outgoing: HermesClient, socket: ClarifyFakeSocket) {
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        addTeardownBlock { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }
        let harness = makeHarness(
            lifecycleOperations: operations,
            groups: groups,
            offlineChatCache: offlineChatCache,
            park: park
        )
        let appState = harness.appState
        let mac = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://127.0.0.1:1", combined: true)
        let vps = SavedDashboard(id: UUID(), label: "VPS", normalizedURL: "https://127.0.0.2:1", combined: true)
        appState.savedDashboardRegistry = SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps])
        let connection = HermesConnection(baseUrl: mac.normalizedURL, ticket: "saved-ticket")
        seedOutgoingTranscript(in: appState, connection: connection, sessionID: "session-a")
        let transport = ClarifyFakeTransport()
        let socket = ClarifyFakeSocket()
        // The steps after a take up get an answer at once, rather than
        // waiting out their timeouts on a socket that never answers.
        socket.refusesEveryRequest = true
        transport.nextSocket = { socket }
        let outgoing = HermesClient(connection: connection, profile: "default", transportFactory: { transport })
        transport.open(socket)
        try await outgoing.connect()
        appState.client = outgoing
        appState.installDashboardTicketBridgeForTesting(DashboardTicketBridge(baseURL: mac.normalizedURL, dashboardID: mac.id))
        addTeardownBlock { @MainActor in
            appState.dropAllKeptDashboardRuntimes()
            appState.client?.disconnect()
        }
        return (appState, mac, vps, outgoing, socket)
    }

    /// A registry saved before Combine Dashboards loads with nothing
    /// combined, and one dashboard switched on alone is no group.
    func testCombinedDashboardsNeedTwoAndTodaysRegistryHasNone() throws {
        let id = UUID()
        let saved = #"{"schemaVersion":1,"activeDashboardID":"\#(id.uuidString)","dashboards":[{"id":"\#(id.uuidString)","label":"Mac","normalizedURL":"https://mac.example"}]}"#
        let registry = try JSONDecoder().decode(SavedDashboardRegistry.self, from: Data(saved.utf8))
        XCTAssertFalse(try XCTUnwrap(registry.dashboards.first).isCombined)
        XCTAssertTrue(registry.combinedGroupIDs.isEmpty)

        var two = registry
        two.dashboards.append(SavedDashboard(id: UUID(), label: "VPS", normalizedURL: "https://vps.example"))
        two.dashboards[0].combined = true
        XCTAssertTrue(two.combinedGroupIDs.isEmpty, "one alone is no group")
        two.dashboards[1].combined = true
        XCTAssertEqual(two.combinedGroupIDs, Set(two.dashboards.map(\.id)))
    }

    /// Leaving a combined dashboard keeps its socket open, and coming back
    /// takes it up again: no ticket minted, no socket opened.
    func testACombinedDashboardStaysConnectedWhileAnotherIsUsed() async throws {
        final class Counts { var connects = 0; var mints = 0 }
        let counts = Counts()
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.connectClient = { _ in counts.connects += 1 }
        operations.mintTicket = { _ in
            counts.mints += 1
            return "fresh-ticket"
        }
        let (appState, mac, vps, outgoing, socket) = try await combinedDashboards(operations: operations)

        await appState.switchDashboard(to: vps.id)

        XCTAssertEqual(appState.activeDashboardID, vps.id)
        XCTAssertNil(appState.client)
        XCTAssertTrue(appState.keptDashboardRuntimes[mac.id]?.client === outgoing)
        XCTAssertTrue(outgoing.isConnected)
        XCTAssertEqual(socket.closeCode, .invalid, "the kept socket stays open")

        await appState.switchDashboard(to: mac.id)

        XCTAssertEqual(appState.activeDashboardID, mac.id)
        XCTAssertTrue(appState.client === outgoing, "the kept client is taken up again")
        XCTAssertTrue(appState.isConnected)
        XCTAssertTrue(appState.keptDashboardRuntimes.isEmpty)
        XCTAssertEqual(counts.connects, 0, "no socket is opened")
        XCTAssertEqual(counts.mints, 0, "no ticket is minted")
    }

    /// Code's tabs, pins and saved commands belong to the account signed in.
    /// Coming back to a kept dashboard signs in nobody, so they are still there.
    func testCodeKeepsItsAccountAcrossAReturnToAKeptDashboard() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, mac, vps, outgoing, _) = try await combinedDashboards(operations: operations)
        appState.client = nil   // handed to connect, as a kept one is
        await appState.connect(with: HermesConnection(baseUrl: mac.normalizedURL, ticket: "saved-ticket"),
                               reusing: outgoing, codeSignIn: .password("alice"))
        let account = try XCTUnwrap(appState.codeResumeOwner?.account)

        await appState.switchDashboard(to: vps.id)
        XCTAssertTrue(appState.keptDashboardRuntimes[mac.id]?.client === outgoing)
        XCTAssertNotEqual(appState.codeResumeOwner?.account, account)
        await appState.switchDashboard(to: mac.id)

        XCTAssertTrue(appState.client === outgoing, "the kept client is taken up again")
        XCTAssertEqual(appState.codeResumeOwner?.account, account)
    }

    /// A switch to another dashboard and back signs in nobody, so an unnamed
    /// browser sign-in keeps its commands, and so does the other dashboard's.
    func testUnnamedSignInsKeepTheirCodeCommandsAcrossDashboardSwitches() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, mac, vps, outgoing, _) = try await combinedDashboards(operations: operations)
        appState.client = nil   // handed to connect, as a kept one is
        await appState.connect(with: HermesConnection(baseUrl: mac.normalizedURL, ticket: "saved-ticket"),
                               reusing: outgoing, codeSignIn: .browser)
        func save(_ dashboard: UUID, _ account: String) throws -> SavedCodeFixture {
            let saved = try SavedCodeFixture(dashboard, account: account, defaults: appState.defaults)
            let files = saved.store.file.deletingLastPathComponent()
            addTeardownBlock { try? FileManager.default.removeItem(at: files) }
            return saved
        }
        let account = try XCTUnwrap(appState.codeResumeOwner?.account)
        CodeAccounts(defaults: appState.defaults).connected(vps.id)
        let here = try save(mac.id, account)
        let there = try save(vps.id, try XCTUnwrap(CodeAccounts(defaults: appState.defaults)[vps.id]))

        await appState.switchDashboard(to: vps.id)
        await appState.switchDashboard(to: mac.id)

        XCTAssertTrue(appState.isConnected)
        XCTAssertEqual(appState.codeResumeOwner?.account, account)
        XCTAssertTrue(here.kept)
        XCTAssertTrue(there.kept)
    }

    /// Desktop#1427 review: a far row's VoiceOver hint asks whether the chat
    /// opens in place without handing its kept socket to another profile while
    /// the row draws; the mutating handoff still runs only on a tap.
    func testFarRowOpenInPlaceCheckDoesNotHandOffTheKeptSocket() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, mac, vps, outgoing, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        kept.runtime.sessions = [session("mira-chat", profile: "mira")]
        await waitUntil { outgoing.canHandOffSocket }
        XCTAssertTrue(outgoing.canHandOffSocket, "its socket could be handed on")

        var row = session("mira-chat", profile: "mira")
        row.combinedDashboardID = mac.id
        XCTAssertTrue(appState.opensCombinedChatInPlace(row, in: mac.id))

        XCTAssertTrue(appState.keptDashboardRuntimes[mac.id]?.client === outgoing, "the same client stays")
        XCTAssertEqual(outgoing.profile ?? "default", "default", "its socket isn't handed to the row's profile")
        XCTAssertEqual(
            appState.keptDashboardRuntimes[mac.id]?.runtime.sessions.map(\.id),
            ["mira-chat"],
            "its kept list isn't cleared"
        )
    }

    /// Issue 4137 (from #4132's review): a real switch to a quietly
    /// signed-in dashboard loads its saved ledger and then takes up its kept
    /// read state, so a pending read write outranks the stale flag its list
    /// still shows. If the order flipped, the pending value would be dropped
    /// and the chat would show unread until Hermes took the flag.
    func testASwitchTakesUpAQuietDashboardsPendingReadBeforeItsList() async throws {
        var chat = session("chat-1")
        chat.messageCount = 4
        chat.isUnread = true
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.loadCatalog = { _, _ in [chat] }
        let (appState, _, vps, _, _) = try await combinedDashboards(operations: operations)
        let vpsClient = try await openClient(vps.normalizedURL, refusesRequests: true)
        // The write may wait on Hermes, but this test is about the switch's
        // order. One fixed clock, read by the list's observation too, keeps
        // its pending value from lapsing while a hosted simulator takes its
        // time to get through the switch.
        let writtenAt = Date()
        appState.chatReadStateNow = { writtenAt }
        addTeardownBlock { @MainActor in appState.chatReadStateNow = { Date() } }
        var state = ChatReadState()
        state.markSeen(chat, profile: "default")
        _ = state.recordServerWrite(chat, profile: "default", unread: false, at: writtenAt)
        let runtime = DashboardRuntime()
        runtime.chatReadState = state
        appState.keep(KeptDashboardRuntime(
            client: vpsClient,
            bridge: backgroundBridge(for: vps.normalizedURL, dashboardID: vps.id),
            connection: vpsClient.connection,
            keptAt: Date(),
            runtime: runtime
        ), for: vps.id)
        XCTAssertNil(appState.keptDashboardRuntimes[vps.id]?.lists, "signed in quietly, it showed no lists")

        await appState.switchDashboard(to: vps.id)

        XCTAssertEqual(appState.activeDashboardID, vps.id)
        XCTAssertEqual(appState.sessions.map(\.id), ["chat-1"])
        XCTAssertTrue(appState.sessions.first?.isUnread == true, "its list still says unread")
        XCTAssertFalse(appState.chatReadState.serverUnread(chat, profile: "default", now: writtenAt.addingTimeInterval(1)),
                       "the kept pending read outranks the stale flag")
    }

    /// Issue 4137 (from #4132's review): a read refused after its dashboard
    /// was taken up clears the pending value on the runtime now on screen,
    /// so the chat reads unread again as Hermes still has it.
    func testARefusedFarReadAfterItsDashboardIsTakenUpClearsTheScreensPendingWrite() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, _, vps, _, _) = try await combinedDashboards(operations: operations)
        let farHeld = HeldDashboardRequests(baseURL: vps.normalizedURL)
        addTeardownBlock { @MainActor in farHeld.shutdown() }
        let vpsClient = try await openClient(vps.normalizedURL, refusesRequests: true)
        let runtime = DashboardRuntime()
        appState.keep(KeptDashboardRuntime(
            client: vpsClient,
            bridge: farHeld.bridge,
            connection: vpsClient.connection,
            keptAt: Date(),
            runtime: runtime
        ), for: vps.id)
        var chat = session("chat-1")
        chat.messageCount = 3
        chat.isUnread = true
        var farRow = chat
        farRow.combinedDashboardID = vps.id
        appState.combinedDashboardChats[vps.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(farHeld.bridge), profiles: ["default"], sessions: [farRow], at: Date()
        )
        XCTAssertTrue(appState.isSessionUnread(farRow))

        // Read from its far row, and the write is still on its way out.
        appState.markSessionRead(farRow)
        try await farHeld.waitForRequests(1)
        XCTAssertFalse(appState.act(onRuntime: runtime) {
            appState.chatReadState.serverUnread(farRow, profile: "default")
        })

        // The switch takes its runtime up while the write is still out, then
        // Hermes refuses it. A mutation snapshot read first is refused too,
        // so the write itself reaches its refusal after the switch.
        await appState.switchDashboard(to: vps.id)
        XCTAssertEqual(appState.activeDashboardID, vps.id)
        for _ in 0..<1_000 {
            if appState.farReadFlagWriteTail[vps.id] == nil, farHeld.waitingQueries.isEmpty { break }
            if farHeld.waitingQueries.isEmpty {
                try await Task.sleep(for: .milliseconds(10))
            } else {
                try await farHeld.answer(["detail": "no"], status: 500)
            }
        }

        XCTAssertTrue(farHeld.sent.contains { $0.method == "PATCH" })
        XCTAssertNil(appState.farReadFlagWriteTail[vps.id])
        XCTAssertTrue(appState.chatReadState.serverUnread(chat, profile: "default"),
                      "the refused write no longer speaks for the chat on the runtime now on screen")
    }

    /// A kept dashboard keeps what it showed, and a switch back shows it
    /// at once (no-switch plan, slice 5): its bots, chats, group rooms and
    /// Pulse badge, before its sync reads them anew. Lists read on another
    /// profile than the one it resumes stay unused.
    func testAKeptDashboardsListsShowAtOnceOnTheSwitchBack() async throws {
        // What the switch back's sync finds on screen when it reads the list.
        final class AtSync { weak var appState: AppState?; var roster: [String]?; var rooms: [String]?; var pulse: Int? }
        let atSync = AtSync()
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.loadCatalog = { _, _ in
            if let appState = atSync.appState, atSync.roster == nil {
                atSync.roster = appState.botRoster.map(\.name)
                atSync.rooms = appState.groupRooms.map(\.roomID)
                atSync.pulse = appState.pulseUnseen
            }
            return []
        }
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations)
        let raiden = BotProfile(name: "raiden", botTitle: nil, displayName: "Raiden", profileDescription: "", model: nil,
                                provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false,
                                appearanceColor: nil, canonicalSession: nil, lastActive: nil)
        let chat = SessionSummary(id: "session-a", alternateIds: [], title: "Plans", model: "Hermes",
                                  updatedLabel: "now", profile: "default", source: .chat, isActive: false,
                                  isArchived: false, lineageRootId: nil)
        appState.botModePhase = .available
        appState.botRoster = [raiden]
        appState.sessions = [chat]
        let trip = GroupRoom(roomID: "trip", name: "Trip", members: [], authorityGatewayID: "gw", authorityEpoch: 1,
                             revision: 1, createdAt: 0, updatedAt: 1, disbandedAt: nil, latestSeq: nil)
        appState.groupChatPhase = .available
        appState.groupRooms = [trip]
        appState.groupRoomsListed = true
        appState.pulseUnseen = 3

        await appState.switchDashboard(to: vps.id)
        let tile = CombinedRoomTile(dashboardID: mac.id, kind: .hosted(trip))
        XCTAssertFalse(appState.listsCombinedRoomTile(tile), "another dashboard's room waits for the switch")

        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id]?.lists, "what it showed is kept with it")
        XCTAssertEqual(kept.keptListsProfile, "default")
        XCTAssertEqual(kept.botRoster.map(\.name), ["raiden"])
        // It's the dashboard's own runtime while kept, its connection in it.
        let keptConnection = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        XCTAssertTrue(appState.runtime(for: mac.id) === kept)
        XCTAssertTrue(kept.client === keptConnection.client)
        XCTAssertTrue(kept.dashboardTicketBridge === keptConnection.bridge)
        XCTAssertTrue(kept.isConnected)
        XCTAssertTrue(appState.runtime(for: vps.id) === appState.runtimeOnScreen, "the one on screen's own")
        XCTAssertFalse(appState.runtime(for: mac.id) === appState.runtimeOnScreen)
        XCTAssertNil(appState.runtime(for: UUID()), "none for a dashboard not kept")
        XCTAssertNil(appState.runtime(for: nil), "nor for no dashboard")
        // Acting on it reads and writes its own, and leaves the screen's.
        XCTAssertEqual(kept.activeProfile, keptConnection.client.profile ?? "default", "its profile is its kept client's")
        let onWork = KeptDashboardRuntime(
            client: HermesClient(connection: keptConnection.connection, profile: "work"),
            bridge: keptConnection.bridge, connection: keptConnection.connection, keptAt: Date()
        )
        XCTAssertEqual(onWork.runtime.activeProfile, "work", "a kept client on another profile gives its runtime that one")
        XCTAssertNotEqual(appState.activeProfile, "work", "and the screen keeps its own")
        let profileOnScreen = appState.activeProfile
        var syncTask: Task<Int, Never>?
        appState.act(onRuntime: kept) {
            XCTAssertEqual(appState.botRoster.map(\.name), ["raiden"])
            XCTAssertFalse(appState.actingOnRuntimeOnScreen)
            XCTAssertEqual(appState.activeDashboardID, mac.id, "the dashboard in scope")
            XCTAssertEqual(appState.dashboardIDOnScreen, vps.id)
            appState.pulseUnseen = 5
            appState.activeProfile = "kept-profile"
            syncTask = Task { @MainActor in appState.pulseUnseen }
        }
        let fromSyncScope = await syncTask?.value
        XCTAssertEqual(fromSyncScope, 5, "a Task made in a synchronous scope carries it on")
        XCTAssertEqual(kept.activeProfile, "kept-profile", "a profile set in its scope is its own")
        XCTAssertEqual(appState.activeProfile, profileOnScreen, "and the screen's stays")
        kept.activeProfile = keptConnection.client.profile ?? "default"
        XCTAssertEqual(kept.pulseUnseen, 5)
        XCTAssertEqual(appState.pulseUnseen, 0)
        XCTAssertTrue(appState.actingOnRuntimeOnScreen)
        XCTAssertEqual(appState.activeDashboardID, vps.id)
        // Across awaits too: the scope is the task's, so main-actor work in
        // between keeps the screen's, and a Task made inside carries it on.
        final class Seen { var between: Int?; var inner: Int?; var innerDashboard: UUID? }
        let seen = Seen()
        await appState.actAcrossAwaits(onRuntime: kept) {
            let between = Task { @MainActor in seen.between = appState.pulseUnseen }
            await between.value
            XCTAssertEqual(appState.pulseUnseen, 5, "still the kept one's after the await")
            XCTAssertEqual(appState.activeDashboardID, mac.id)
            XCTAssertTrue(appState.runtime(for: vps.id) === appState.runtimeOnScreen)
            await Task { @MainActor in
                seen.inner = appState.pulseUnseen
                seen.innerDashboard = appState.activeDashboardID
            }.value
        }
        XCTAssertEqual(seen.between, 5, "a Task made inside carries the scope")
        XCTAssertEqual(seen.inner, 5)
        XCTAssertEqual(seen.innerDashboard, mac.id)
        let outside = await Task { @MainActor in appState.pulseUnseen }.value
        XCTAssertEqual(outside, 0, "work outside the scope acts on the screen's")
        XCTAssertEqual(appState.activeDashboardID, vps.id)
        // The one on screen's runs unscoped.
        await appState.actAcrossAwaits(onRuntime: appState.runtimeOnScreen) {
            XCTAssertTrue(appState.actingOnRuntimeOnScreen)
            XCTAssertEqual(appState.activeDashboardID, vps.id)
        }
        kept.pulseUnseen = 3
        XCTAssertEqual(appState.pulseUnseen, 0, "the dashboard switched to shows none of it")
        // As the other dashboard's roster would be (a first switch with no
        // stored server identity crosses no boundary, so nothing clears it).
        appState.botRoster = []

        // The switch back takes the connection up and shows them before its
        // sync reads anew; its reads, refused here, leave the roster standing.
        atSync.appState = appState
        await appState.switchDashboard(to: mac.id)
        XCTAssertEqual(atSync.roster, ["raiden"], "shown before the sync reads")
        XCTAssertEqual(atSync.rooms, ["trip"])
        XCTAssertEqual(atSync.pulse, 3)
        XCTAssertEqual(appState.activeDashboardID, mac.id)
        XCTAssertEqual(appState.botRoster.map(\.name), ["raiden"], "shown on the switch back")

        appState.botRoster = []
        appState.sessions = []
        appState.groupChatPhase = .idle
        appState.groupRooms = []
        appState.groupRoomsListed = false
        appState.pulseUnseen = 0
        XCTAssertFalse(appState.listsCombinedRoomTile(tile))
        appState.showKeptLists(of: kept)
        XCTAssertTrue(appState.listsCombinedRoomTile(tile), "its room opens without waiting for the sync")

        XCTAssertEqual(appState.botRoster.map(\.name), ["raiden"])
        XCTAssertEqual(appState.botModePhase, .available)
        XCTAssertEqual(appState.sessions.map(\.id), ["session-a"])
        XCTAssertEqual(appState.groupChatPhase, .available)
        XCTAssertTrue(appState.groupRoomsListed)
        XCTAssertEqual(appState.pulseUnseen, 3)

        appState.botRoster = []
        kept.keptListsProfile = "coder"
        appState.showKeptLists(of: kept)
        XCTAssertTrue(appState.botRoster.isEmpty, "read on another profile: unused")
    }

    /// A kept socket that dropped is let go, and the switch back signs in
    /// as before. Leaving the group lets a kept one go too.
    func testAKeptDashboardThatDroppedOrLeftTheGroupIsLetGo() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, mac, vps, outgoing, _) = try await combinedDashboards(operations: operations)

        await appState.switchDashboard(to: vps.id)
        outgoing.disconnect()
        await appState.switchDashboard(to: mac.id)

        XCTAssertNil(appState.client, "nothing saved to sign in with, so no connection")
        XCTAssertTrue(appState.showLogin)
        XCTAssertTrue(appState.keptDashboardRuntimes.isEmpty)

        // Kept again from a fresh connection, then the group falls to one.
        let socket = ClarifyFakeSocket()
        let transport = ClarifyFakeTransport()
        transport.nextSocket = { socket }
        let again = HermesClient(connection: HermesConnection(baseUrl: mac.normalizedURL, ticket: "t"), profile: "default", transportFactory: { transport })
        transport.open(socket)
        try await again.connect()
        appState.client = again
        appState.connection = again.connection
        appState.installDashboardTicketBridgeForTesting(DashboardTicketBridge(baseURL: mac.normalizedURL, dashboardID: mac.id))
        let chat = session("mac-chat", profile: "atlas")
        // A list read on an earlier visit gives way to the one on screen.
        appState.combinedDashboardChats[mac.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(again), profiles: ["old"], sessions: [session("old-chat", profile: "old")], at: Date()
        )
        // So does its bots' work seeded before the visit, with none read on
        // it: no pill from before the visit stands (a wait answered on it).
        let earlier = try XCTUnwrap(BotWorkSnapshot(response: [
            "ok": true, "policy": "strict", "bot": "Atlas", "bot_chat": "botchat",
            "counts": ["working": 0, "needs_you": 1, "ready": 0, "waiting": 1], "work": [[String: Any]](),
        ], profile: "atlas"))
        appState.combinedDashboardBotWork[mac.id] = ["atlas": earlier]
        appState.keepOutgoingDashboardRuntimeIfCombined(
            mac.id, switchingTo: vps.id, roster: [], profiles: ["default", "atlas"], chats: [chat]
        )
        XCTAssertNotNil(appState.keptDashboardRuntimes[mac.id])
        // Its profiles stay on Chats' strip and its chats in All from the
        // switch on, read anew on the next pass (Eric, 2026-11-16).
        XCTAssertEqual(appState.otherCombinedDashboardProfiles(mac.id), ["default", "atlas"])
        XCTAssertEqual(appState.combinedDashboardChats[mac.id]?.sessions.map(\.id), ["mac-chat"])
        XCTAssertEqual(appState.combinedDashboardChats[mac.id]?.sessions.first?.combinedDashboardID, mac.id)
        XCTAssertEqual(appState.combinedDashboardChats[mac.id]?.at, Date.distantPast)
        XCTAssertNotNil(appState.combinedDashboardChats[mac.id]?.seededAt, "a read started before it can't overwrite it")
        // The seed holds no rows for default: not read as empty, so a failed
        // read keeps what the widgets stored for it (#3117 review).
        XCTAssertEqual(appState.combinedDashboardChats[mac.id]?.unreadProfiles, ["default"])
        XCTAssertEqual(appState.keptDashboardProfiles[mac.id]?.at, Date.distantPast, "its profiles are read anew on the next pass")
        XCTAssertNil(appState.combinedDashboardBotWork[mac.id], "work from before the visit goes")
        // Its socket dropping keeps the strip's profiles with its list.
        appState.dropKeptDashboardRuntime(mac.id, keepingLists: true)
        XCTAssertEqual(appState.otherCombinedDashboardProfiles(mac.id), ["default", "atlas"])

        appState.setDashboardCombined(vps.id, false)

        XCTAssertTrue(appState.keptDashboardRuntimes.isEmpty)
        XCTAssertFalse(again.isConnected)
        XCTAssertFalse(appState.savedDashboardRegistry.dashboard(with: vps.id)?.isCombined ?? true)
    }

    /// A kept dashboard's slow requests are listed in Last connection only
    /// while its chat is the one open in place, and another kept
    /// dashboard's never are (issue 3937).
    func testAKeptDashboardListsItsSlowRequestsOnlyWhileItsChatIsOpenInPlace() async throws {
        let appState = makeHarness(lifecycleOperations: switchLifecycleOperations(workCatalog: []) { _ in [] }) { _ in }.appState
        let dashboards = (1...2).map {
            SavedDashboard(id: UUID(), label: "D\($0)", normalizedURL: "https://127.0.0.\($0):1", combined: true)
        }
        appState.savedDashboardRegistry = SavedDashboardRegistry(activeDashboardID: nil, dashboards: dashboards)
        addTeardownBlock { @MainActor in appState.dropAllKeptDashboardRuntimes() }
        var kept: [HermesClient] = []
        for (index, dashboard) in dashboards.enumerated() {
            let client = try await openClient(dashboard.normalizedURL)
            kept.append(client)
            appState.keep(KeptDashboardRuntime(
                client: client,
                bridge: DashboardTicketBridge(baseURL: dashboard.normalizedURL, dashboardID: dashboard.id),
                connection: client.connection,
                keptAt: Date(timeIntervalSince1970: TimeInterval(index))
            ), for: dashboard.id)
        }
        appState.beginConnectionTimeline("reconnect")
        let slow = { Date().addingTimeInterval(-1.4) }
        func steps() -> Int { appState.connectionTimeline?.events.filter { $0.label.hasPrefix("Request ") }.count ?? 0 }

        appState.farChat = FarChatOwner(dashboardID: dashboards[0].id, profile: "default")
        kept[0].onRequestAnswered?("session.context_breakdown", slow(), nil)
        XCTAssertEqual(steps(), 1)
        kept[1].onRequestAnswered?("session.context_breakdown", slow(), nil)
        XCTAssertEqual(steps(), 1, "another kept dashboard's request isn't the chat on screen's")

        appState.farChat = nil
        kept[0].onRequestAnswered?("session.context_breakdown", slow(), nil)
        XCTAssertEqual(steps(), 1, "once its chat left the screen, it lists none")
    }

    /// A client connected over a socket that stays open. `refusesRequests`
    /// answers every request at once (-32601) instead of leaving it to the
    /// socket's timeout, for a test about what a switch does after it rather
    /// than what the host answers.
    private func openClient(_ baseURL: String, refusesRequests: Bool = false) async throws -> HermesClient {
        let transport = ClarifyFakeTransport()
        let socket = ClarifyFakeSocket()
        socket.refusesEveryRequest = refusesRequests
        transport.nextSocket = { socket }
        let client = HermesClient(connection: HermesConnection(baseUrl: baseURL, ticket: "t"), profile: "default", transportFactory: { transport })
        transport.open(socket)
        try await client.connect()
        // Also once it has left the kept set (a take-up hands it back).
        addTeardownBlock { @MainActor in client.disconnect() }
        return client
    }

    /// A dashboard bridge whose requests go out without the page (#378):
    /// no wait on WebKit's page callbacks, and no page launch to sit
    /// through, for a switch the test drives itself.
    private func backgroundBridge(for baseURL: String, dashboardID: UUID) -> DashboardTicketBridge {
        let bridge = DashboardTicketBridge(baseURL: baseURL, dashboardID: dashboardID)
        bridge.webViewCanRun = { false }
        bridge.webKitCookiesForTesting = { _ in nil }
        if let host = URL(string: baseURL)?.host,
           let cookie = HTTPCookie(properties: [.name: "session", .value: "background", .domain: host, .path: "/"]) {
            bridge.backgroundIssuedCookies = [cookie]
        }
        return bridge
    }

    /// A dashboard whose edited address isn't taken up yet keeps no
    /// connection (it is to the old address), and removing a member that
    /// leaves the group at one lets the other's kept connection go.
    func testAnEditedAddressKeepsNothingAndARemovalThatEndsTheGroupLetsGo() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, mac, vps, outgoing, _) = try await combinedDashboards(operations: operations)
        appState.connection = outgoing.connection
        var registry = appState.savedDashboardRegistry
        registry.dashboards[0].pendingURL = "https://127.0.0.9:1"
        appState.savedDashboardRegistry = registry

        appState.keepOutgoingDashboardRuntimeIfCombined(mac.id, switchingTo: vps.id, roster: [])
        XCTAssertNil(appState.keptDashboardRuntimes[mac.id], "the old address's connection isn't kept")

        registry.dashboards[0].pendingURL = nil
        appState.savedDashboardRegistry = registry
        appState.keepOutgoingDashboardRuntimeIfCombined(mac.id, switchingTo: vps.id, roster: [])
        XCTAssertNotNil(appState.keptDashboardRuntimes[mac.id])

        // Kept, then the address moves on: the switch back lets it go.
        registry.dashboards[0].normalizedURL = "https://127.0.0.9:1"
        appState.savedDashboardRegistry = registry
        let letGo = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id]).runtime
        XCTAssertTrue(letGo.isConnected)
        XCTAssertNil(appState.takeKeptDashboardRuntime(mac.id, profile: "default"))
        XCTAssertFalse(outgoing.isConnected)
        XCTAssertFalse(letGo.isConnected, "a scope still holding its runtime reads it as dropped")

        let again = try await openClient("https://127.0.0.9:1")
        appState.client = again
        appState.connection = again.connection
        appState.installDashboardTicketBridgeForTesting(DashboardTicketBridge(baseURL: "https://127.0.0.9:1", dashboardID: mac.id))
        appState.keepOutgoingDashboardRuntimeIfCombined(mac.id, switchingTo: vps.id, roster: [])
        XCTAssertNotNil(appState.keptDashboardRuntimes[mac.id])

        appState.removeDashboard(vps.id)

        XCTAssertTrue(appState.keptDashboardRuntimes.isEmpty, "a group of one keeps nothing")
        XCTAssertFalse(again.isConnected)
    }

    /// Four combined dashboards all stay live: a switch back to the one
    /// kept longest takes it up rather than letting it go to make room.
    /// Signing out of a kept one lets it go.
    func testAtTheCapTheSwitchTargetIsTakenUpAndSignOutLetsGo() async throws {
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        addTeardownBlock { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let appState = makeHarness(lifecycleOperations: operations) { _ in }.appState
        let dashboards = (1...4).map {
            SavedDashboard(id: UUID(), label: "D\($0)", normalizedURL: "https://127.0.0.\($0):1", combined: true)
        }
        appState.savedDashboardRegistry = SavedDashboardRegistry(activeDashboardID: dashboards[3].id, dashboards: dashboards)
        addTeardownBlock { @MainActor in appState.dropAllKeptDashboardRuntimes() }
        var kept: [HermesClient] = []
        for (index, dashboard) in dashboards.prefix(3).enumerated() {
            let client = try await openClient(dashboard.normalizedURL)
            kept.append(client)
            appState.keep(KeptDashboardRuntime(
                client: client,
                bridge: DashboardTicketBridge(baseURL: dashboard.normalizedURL, dashboardID: dashboard.id),
                connection: client.connection,
                keptAt: Date(timeIntervalSince1970: TimeInterval(index))
            ), for: dashboard.id)
        }
        let onScreen = try await openClient(dashboards[3].normalizedURL)
        appState.client = onScreen
        appState.connection = onScreen.connection
        appState.installDashboardTicketBridgeForTesting(DashboardTicketBridge(baseURL: dashboards[3].normalizedURL, dashboardID: dashboards[3].id))

        appState.keepOutgoingDashboardRuntimeIfCombined(dashboards[3].id, switchingTo: dashboards[0].id, roster: [])

        XCTAssertEqual(appState.keptDashboardRuntimes.count, 4)
        // One kept without showing has a runtime of its own, and no lists.
        XCTAssertNil(appState.keptDashboardRuntimes[dashboards[1].id]?.lists)
        XCTAssertTrue(appState.runtime(for: dashboards[1].id)?.client === kept[1])
        XCTAssertTrue(appState.takeKeptDashboardRuntime(dashboards[0].id, profile: "default")?.client === kept[0], "the oldest kept is the target, and is taken up")

        appState.signOutDashboard(dashboards[1].id)

        XCTAssertNil(appState.keptDashboardRuntimes[dashboards[1].id])
        XCTAssertFalse(kept[1].isConnected)
    }

    /// A live call keeps its dashboard (no-switch stage 2): while another
    /// combined dashboard shows, its requests, host routes, chat link and
    /// job ledger are its own dashboard's, a switch inside the group
    /// neither asks nor refuses, its connection is never let go to make
    /// room, and signing out of its dashboard ends it.
    func testALiveCallGoesOnThroughItsDashboardWhileAnotherCombinedOneShows() async throws {
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        addTeardownBlock { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let appState = makeHarness(lifecycleOperations: operations) { _ in }.appState
        let mac = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://127.0.0.1:1", combined: true)
        let vps = SavedDashboard(id: UUID(), label: "VPS", normalizedURL: "https://127.0.0.2:1", combined: true)
        let solo = SavedDashboard(id: UUID(), label: "Solo", normalizedURL: "https://127.0.0.3:1")
        let spare = SavedDashboard(id: UUID(), label: "Spare", normalizedURL: "https://127.0.0.4:1", combined: true)
        let extra = SavedDashboard(id: UUID(), label: "Extra", normalizedURL: "https://127.0.0.5:1", combined: true)
        appState.savedDashboardRegistry = SavedDashboardRegistry(
            activeDashboardID: vps.id, dashboards: [mac, vps, solo, spare, extra]
        )
        addTeardownBlock { @MainActor in appState.dropAllKeptDashboardRuntimes() }
        let callClient = try await openClient(mac.normalizedURL)
        let macBridge = DashboardTicketBridge(baseURL: mac.normalizedURL, dashboardID: mac.id)
        // Kept longest, so the cap would let it go first.
        appState.keep(KeptDashboardRuntime(
            client: callClient, bridge: macBridge, connection: callClient.connection, keptAt: .distantPast
        ), for: mac.id)
        for (index, dashboard) in [spare, extra].enumerated() {
            let client = try await openClient(dashboard.normalizedURL)
            appState.keep(KeptDashboardRuntime(
                client: client,
                bridge: DashboardTicketBridge(baseURL: dashboard.normalizedURL, dashboardID: dashboard.id),
                connection: client.connection,
                keptAt: Date(timeIntervalSince1970: TimeInterval(index + 1))
            ), for: dashboard.id)
        }
        let onScreen = try await openClient(vps.normalizedURL)
        let vpsBridge = DashboardTicketBridge(baseURL: vps.normalizedURL, dashboardID: vps.id)
        appState.client = onScreen
        appState.connection = onScreen.connection
        appState.installDashboardTicketBridgeForTesting(vpsBridge)
        appState.isConnected = true

        // A GPT-Live call started on Mac, minimised, with VPS on screen.
        appState.liveCallProfile = "default"
        appState.liveCallDashboardID = mac.id
        appState.minimisedLiveVoice = .gptLive

        XCTAssertEqual(appState.callDashboardOffScreen, mac.id)
        XCTAssertTrue(appState.callBridge === macBridge, "its host routes go to Mac")
        XCTAssertEqual(appState.callConnection?.baseUrl, mac.normalizedURL)
        let requests = try await appState.clientForVoiceRequest()
        XCTAssertTrue(requests === callClient, "its requests go through Mac's own connection")
        XCTAssertEqual(appState.callProfileOffScreen, "default", "it names its profile: Mac's client may be on another")
        XCTAssertTrue(appState.voiceJobLedgerKey.contains(mac.id.uuidString), "its jobs' ledger is Mac's")
        XCTAssertEqual(
            appState.callChatLink(.session(id: "chat-1")),
            .session(id: "chat-1", profile: "default", dashboard: mac.id.uuidString),
            "its chat's link opens on Mac"
        )
        XCTAssertEqual(appState.liveCallBarSubject(thread: "Trip"), "\(appState.defaultProfileName) · Mac · Trip")
        // The names are Mac's own, not the screen's: its main profile's
        // rename, and a device name while its gateway keeps no bot looks.
        appState.profileAppearanceStore.saveDefaultName("Atlas", dashboardID: mac.id)
        XCTAssertEqual(appState.liveCallBarSubject(thread: "Trip"), "Atlas · Mac · Trip")
        XCTAssertNotEqual(appState.defaultProfileName, "Atlas", "VPS's main profile keeps its own name")
        appState.profileAppearanceStore.saveDeviceName("Scout", for: "work", dashboardID: mac.id)
        appState.liveCallProfile = "work"
        XCTAssertEqual(appState.liveCallBarSubject(thread: "Trip"), "Scout · Mac · Trip")
        appState.liveCallProfile = "default"

        // A switch inside the group goes on; one outside it asks first.
        XCTAssertTrue(appState.callSurvivesDashboardSwitch(to: mac.id))
        XCTAssertTrue(appState.callSurvivesDashboardSwitch(to: spare.id))
        XCTAssertFalse(appState.refusesCombinedSwitchDuringCall(to: spare.id))
        XCTAssertTrue(appState.isCallEndingDashboardSwitch(to: solo.id))
        XCTAssertTrue(appState.callSurvivesProfileSwitch, "a profile switch on VPS touches nothing of Mac's call")
        XCTAssertFalse(appState.isCallEndingProfileSwitch)
        var asked: CallEndingSwitch?
        var switched = false
        appState.switchEndingCall(to: "Mac", dashboard: mac.id, pending: &asked) { switched = true }
        XCTAssertTrue(switched)
        XCTAssertNil(asked)
        appState.switchEndingCall(to: "Solo", dashboard: solo.id, pending: &asked) { XCTFail("Solo isn't combined: the call would end") }
        XCTAssertNotNil(asked)
        // Classic voice can't go on: it covers the screen it talks through.
        appState.showVoiceSheet = true
        XCTAssertTrue(appState.isCallEndingDashboardSwitch(to: mac.id))
        appState.showVoiceSheet = false

        // Past the cap, VPS kept lets the oldest go: Spare, never the
        // call's Mac, kept longer still.
        appState.keepOutgoingDashboardRuntimeIfCombined(vps.id, switchingTo: solo.id, roster: [])
        XCTAssertNotNil(appState.keptDashboardRuntimes[mac.id], "the call's dashboard stays")
        XCTAssertNil(appState.keptDashboardRuntimes[spare.id])
        XCTAssertNotNil(appState.keptDashboardRuntimes[extra.id])
        XCTAssertTrue(callClient.isConnected)

        // The switch's speech boundary keeps a call that goes on across it.
        appState.retireSpeechOperationsForServerReplacement(
            previousIdentity: vps.id.uuidString, identity: solo.id.uuidString, keepingLiveCall: true
        )
        XCTAssertEqual(appState.minimisedLiveVoice, .gptLive)
        XCTAssertEqual(appState.liveCallDashboardID, mac.id)

        // Mac's socket drops: the call goes on, and switching back to Mac
        // still keeps it (the switch signs in again); away from it, nothing
        // would carry it.
        var macPreferences = VoiceProfilePreferences()
        macPreferences.outputMuted = true
        let macRuntime = try XCTUnwrap(appState.runtime(for: mac.id))
        appState.act(onRuntime: macRuntime) { appState.saveVoiceProfilePreferences(macPreferences, profile: "default") }
        appState.notifierPlugin.state = .reported(version: "9.0.0", capabilities: ["voice-tools"])
        appState.dropKeptDashboardRuntime(mac.id, keepingLists: true)
        // Meanwhile it reads Mac's settings by its address, and no plugin
        // report: never VPS's.
        XCTAssertEqual(appState.loadCallVoicePreferences(profile: "default"), macPreferences)
        XCTAssertEqual(appState.onCallRuntime { appState.notifierPlugin.state }, .unknown)
        XCTAssertNil(appState.callBridge)
        XCTAssertTrue(appState.callSurvivesDashboardSwitch(to: mac.id))
        XCTAssertFalse(appState.callSurvivesDashboardSwitch(to: extra.id))

        // Signing out of Mac ends the call: nothing carries it now.
        appState.signOutDashboard(mac.id)
        XCTAssertFalse(appState.isLiveCallUp)
        XCTAssertNil(appState.liveCallDashboardID)
        XCTAssertFalse(callClient.isConnected)
        XCTAssertNil(appState.callDashboardOffScreen)
    }
}

// MARK: - A call started on another combined dashboard

extension CrossProfilePresentationCacheTests {
    /// A call starts on another combined dashboard's bot with no switch:
    /// its start runs on that dashboard's runtime, and the call holds that
    /// dashboard from then on (no-switch stage 2, calls and voice).
    func testACallStartsOnAnotherCombinedDashboardWithoutASwitch() async throws {
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        addTeardownBlock { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let appState = makeHarness(lifecycleOperations: operations) { _ in }.appState
        let mac = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://127.0.0.1:1", combined: true)
        let vps = SavedDashboard(id: UUID(), label: "VPS", normalizedURL: "https://127.0.0.2:1", combined: true)
        let solo = SavedDashboard(id: UUID(), label: "Solo", normalizedURL: "https://127.0.0.3:1")
        appState.savedDashboardRegistry = SavedDashboardRegistry(activeDashboardID: vps.id, dashboards: [mac, vps, solo])
        addTeardownBlock { @MainActor in appState.dropAllKeptDashboardRuntimes() }
        let macClient = try await openClient(mac.normalizedURL)
        let macBridge = DashboardTicketBridge(baseURL: mac.normalizedURL, dashboardID: mac.id)
        appState.keep(KeptDashboardRuntime(
            client: macClient, bridge: macBridge, connection: macClient.connection, keptAt: Date()
        ), for: mac.id)
        let onScreen = try await openClient(vps.normalizedURL)
        appState.client = onScreen
        appState.connection = onScreen.connection
        appState.installDashboardTicketBridgeForTesting(DashboardTicketBridge(baseURL: vps.normalizedURL, dashboardID: vps.id))
        appState.isConnected = true

        // The dashboard on screen starts as usual; one outside the group
        // isn't kept, so its start switches first.
        let onVPS: Bool? = await appState.onFarCallDashboard(vps.id, profile: "default") { true }
        XCTAssertNil(onVPS)
        let onSolo: Bool? = await appState.onFarCallDashboard(solo.id, profile: "default") { true }
        XCTAssertNil(onSolo)
        // Mac's main profile talks in Classic voice there, which needs the
        // chat on screen: the phone's start leaves it to a switch.
        XCTAssertFalse(appState.openLiveCallOnFarDashboard(mac.id, profile: "default"))
        XCTAssertNil(appState.liveCallDashboardID)
        // So does another profile there: the refusal leaves Mac's kept
        // socket on its own profile, its kept chats untouched.
        XCTAssertFalse(appState.openLiveCallOnFarDashboard(mac.id, profile: "work"))
        XCTAssertTrue(appState.keptDashboardRuntimes[mac.id]?.client === macClient, "nothing handed over")

        // A call from Hermes pushed by Mac is answered there in place only
        // in a live mode that says its news itself; Classic voice switches.
        let macRuntimeBefore = try XCTUnwrap(appState.runtime(for: mac.id))
        XCTAssertFalse(appState.hermesCallAnswersOnFarDashboard(mac.id, profile: "work"), "classic voice there")
        var workLive = VoiceProfilePreferences()
        workLive.gptLiveEnabled = true
        appState.act(onRuntime: macRuntimeBefore) { appState.saveVoiceProfilePreferences(workLive, profile: "work") }
        XCTAssertTrue(appState.hermesCallAnswersOnFarDashboard(mac.id, profile: "work"), "GPT-Live there")
        XCTAssertFalse(appState.hermesCallAnswersOnFarDashboard(mac.id, profile: "default"), "read by profile")
        XCTAssertFalse(appState.hermesCallAnswersOnFarDashboard(vps.id, profile: "work"), "the dashboard on screen's answers as usual")
        XCTAssertFalse(appState.hermesCallAnswersOnFarDashboard(solo.id, profile: "work"), "one not kept switches")
        var workLocal = VoiceProfilePreferences()
        workLocal.localLiveEnabled = true
        appState.act(onRuntime: macRuntimeBefore) { appState.saveVoiceProfilePreferences(workLocal, profile: "work") }
        XCTAssertFalse(appState.hermesCallAnswersOnFarDashboard(mac.id, profile: "work"), "Local Live hands the news to classic voice")
        workLocal.localLiveAgent = true
        appState.act(onRuntime: macRuntimeBefore) { appState.saveVoiceProfilePreferences(workLocal, profile: "work") }
        XCTAssertTrue(appState.hermesCallAnswersOnFarDashboard(mac.id, profile: "work"), "its agent mode says it")
        XCTAssertTrue(appState.keptDashboardRuntimes[mac.id]?.client === macClient, "asking hands nothing over")

        // A start on Mac reads Mac's settings and begins a call holding Mac.
        var macPreferences = VoiceProfilePreferences()
        macPreferences.outputMuted = true
        let macRuntime = try XCTUnwrap(appState.runtime(for: mac.id))
        appState.act(onRuntime: macRuntime) { appState.saveVoiceProfilePreferences(macPreferences, profile: "default") }
        let started: Bool? = await appState.onFarCallDashboard(mac.id, profile: "default") {
            XCTAssertEqual(appState.activeDashboardID, mac.id)
            XCTAssertEqual(appState.activeProfile, "default")
            XCTAssertEqual(appState.loadVoiceProfilePreferences(profile: "default"), macPreferences)
            appState.beginVoiceCallRecordingForTesting(engine: .gptLive, turns: [])
            return true
        }
        XCTAssertEqual(started, true)
        appState.minimisedLiveVoice = .gptLive
        XCTAssertEqual(appState.dashboardIDOnScreen, vps.id, "nothing switched")
        XCTAssertEqual(appState.liveCallDashboardID, mac.id)
        XCTAssertEqual(appState.liveCallProfile, "default")
        XCTAssertEqual(appState.callDashboardOffScreen, mac.id)
        XCTAssertTrue(appState.callBridge === macBridge, "its host routes go to Mac")
        XCTAssertEqual(appState.loadCallVoicePreferences(profile: "default"), macPreferences)
        XCTAssertTrue(appState.callSurvivesDashboardSwitch(to: mac.id))

        // Kept anew while the call holds it (a quiet sign-in after a drop):
        // the call's dashboard has its plugin read on its own runtime, for
        // the call's host tools, and the screen's plugin is left alone
        // (#3044 review, issue 3045).
        let screensPlugin = appState.notifierPlugin
        appState.keptDashboardJSONReader = { bridge, path in
            XCTAssertTrue(bridge === macBridge, "read through the call's dashboard")
            guard path == NotifierPluginStatus.path else { throw URLError(.badURL) }
            return ["ok": true, "version": "0.191.1", "loaded_version": "0.191.1", "capabilities": ["voice-tools"]]
        }
        appState.keep(KeptDashboardRuntime(
            client: macClient, bridge: macBridge, connection: macClient.connection, keptAt: Date()
        ), for: mac.id)
        let rekept = try XCTUnwrap(appState.runtime(for: mac.id))
        await waitUntil { if case .reported = rekept.notifierPlugin.state { return true } else { return false } }
        guard case .reported = rekept.notifierPlugin.state else { return XCTFail("the call's dashboard's plugin was read") }
        XCTAssertTrue(appState.onCallRuntime { appState.notifierPlugin.servesLocationVoice })
        XCTAssertEqual(appState.notifierPlugin, screensPlugin, "the screen's plugin untouched")
        appState.minimisedLiveVoice = nil
    }

    /// Which plugin versions to install, chosen while a combined dashboard
    /// was out of reach: its plugin is read as it comes back, which tells it
    /// (issue 5289). With nothing chosen since, nothing more is read.
    func testACombinedDashboardThatComesBackIsReadForTheChannelChosenMeanwhile() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let appState = makeHarness(lifecycleOperations: operations) { _ in }.appState
        let mac = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://127.0.0.1:1", combined: true)
        let vps = SavedDashboard(id: UUID(), label: "VPS", normalizedURL: "https://127.0.0.2:1", combined: true)
        appState.savedDashboardRegistry = SavedDashboardRegistry(activeDashboardID: vps.id, dashboards: [mac, vps])
        addTeardownBlock { @MainActor in appState.dropAllKeptDashboardRuntimes() }
        var reads = 0
        appState.keptDashboardJSONReader = { _, path in
            if path == NotifierPluginStatus.path { reads += 1 }
            return [:]
        }
        let client = try await openClient(mac.normalizedURL)
        let bridge = DashboardTicketBridge(baseURL: mac.normalizedURL, dashboardID: mac.id)
        let kept = KeptDashboardRuntime(client: client, bridge: bridge, connection: client.connection, keptAt: Date())

        appState.keep(kept, for: mac.id)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(reads, 0)

        appState.keptDashboardRuntimes[mac.id] = nil
        appState.setNotifierPluginNoticeChannel(.everyVersion)
        appState.keep(kept, for: mac.id)
        await waitUntil { reads > 0 }
        XCTAssertEqual(reads, 1)
        XCTAssertTrue(appState.dashboardsUntoldPluginChannel.contains(mac.id), "not told until its plugin answers")
    }

    /// CarPlay's Chats read keeps a far dashboard connected (off screen,
    /// and past the cap) without a start's hold: a call or chat on another
    /// profile of it takes the socket in place meanwhile. A dashboard that
    /// signs in with a browser grant alone, no saved connection, is reached
    /// by its saved address; a read that can't sign in holds nothing after.
    func testCarPlaysChatsReadKeepsAFarDashboardWithoutHoldingItsSocket() async throws {
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        addTeardownBlock { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let appState = makeHarness(lifecycleOperations: operations) { _ in }.appState
        let mac = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://127.0.0.1:1", combined: true)
        let vps = SavedDashboard(id: UUID(), label: "VPS", normalizedURL: "https://127.0.0.2:1", combined: true)
        appState.savedDashboardRegistry = SavedDashboardRegistry(activeDashboardID: vps.id, dashboards: [mac, vps])
        addTeardownBlock { @MainActor in appState.dropAllKeptDashboardRuntimes() }
        let macClient = try await openClient(mac.normalizedURL)
        let macBridge = DashboardTicketBridge(baseURL: mac.normalizedURL, dashboardID: mac.id)
        appState.keep(KeptDashboardRuntime(client: macClient, bridge: macBridge, connection: macClient.connection, keptAt: Date()), for: mac.id)

        appState.farChatReadsInFlight[mac.id] = 1
        XCTAssertTrue(appState.farChatReadHolds(dashboard: mac.id))
        XCTAssertFalse(appState.farCallStartHolds(dashboard: mac.id), "no start's hold")
        XCTAssertNotNil(appState.keptRuntime(mac.id, on: "work"), "another profile takes the socket in place")
        appState.isSceneActive = false
        appState.dropUnheldKeptDashboardRuntimesForBackground()
        XCTAssertNotNil(appState.keptDashboardRuntimes[mac.id], "kept through the read off screen")
        appState.farChatReadsInFlight[mac.id] = nil
        appState.dropUnheldKeptDashboardRuntimesForBackground()
        XCTAssertNil(appState.keptDashboardRuntimes[mac.id], "let go once the read ends")
        appState.isSceneActive = true

        // A browser grant and no saved connection: reached by its address.
        var workLive = VoiceProfilePreferences()
        workLive.gptLiveEnabled = true
        appState.keep(KeptDashboardRuntime(client: macClient, bridge: macBridge, connection: macClient.connection, keptAt: Date()), for: mac.id)
        let macRuntime = try XCTUnwrap(appState.runtime(for: mac.id))
        appState.act(onRuntime: macRuntime) { appState.saveVoiceProfilePreferences(workLive, profile: "work") }
        appState.keptDashboardRuntimes[mac.id] = nil
        XCTAssertFalse(appState.canStartLiveCallOnFarDashboard(mac.id, profile: "work", reaching: true), "nothing to sign in with")
        KeychainHelper.saveNativeOAuthTokens(
            NativeOAuthTokenSet(accessToken: "access", refreshToken: "refresh", expiresAt: 4_000_000_000, provider: "self-hosted", userID: "user"),
            dashboardID: mac.id
        )
        XCTAssertNil(KeychainHelper.loadConnection(dashboardID: mac.id))
        XCTAssertTrue(appState.canStartLiveCallOnFarDashboard(mac.id, profile: "work", reaching: true), "its grant signs it in")

        // Refused: the read signs nothing in and holds nothing after.
        appState.combinedSignInsRefused.insert(mac.id)
        await appState.readFarCallDashboardChats(mac.id, timeout: .milliseconds(200))
        XCTAssertEqual(appState.farChatReadsInFlight[mac.id] ?? 0, 0)
        XCTAssertEqual(appState.farCallStartsInFlight[mac.id] ?? 0, 0)
    }

    /// CarPlay and Siri call another combined dashboard's bot that isn't
    /// kept now (Conduit in the pocket let it go) in place too: it can sign
    /// in quietly and its profile is in a live mode there, read by its
    /// saved address. One that can't sign in with nobody there, or whose
    /// sign-in was refused, still switches (calls never switch, 2026-12-17).
    func testACallReachesAnotherCombinedDashboardThatIsntKeptNow() async throws {
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        addTeardownBlock { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let appState = makeHarness(lifecycleOperations: operations) { _ in }.appState
        let mac = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://127.0.0.1:1", combined: true)
        let vps = SavedDashboard(id: UUID(), label: "VPS", normalizedURL: "https://127.0.0.2:1", combined: true)
        appState.savedDashboardRegistry = SavedDashboardRegistry(activeDashboardID: vps.id, dashboards: [mac, vps])
        addTeardownBlock { @MainActor in appState.dropAllKeptDashboardRuntimes() }
        let macClient = try await openClient(mac.normalizedURL)
        let macBridge = DashboardTicketBridge(baseURL: mac.normalizedURL, dashboardID: mac.id)
        let macKept = KeptDashboardRuntime(client: macClient, bridge: macBridge, connection: macClient.connection, keptAt: Date())
        appState.keep(macKept, for: mac.id)
        let onScreen = try await openClient(vps.normalizedURL)
        appState.client = onScreen
        appState.connection = onScreen.connection
        appState.installDashboardTicketBridgeForTesting(DashboardTicketBridge(baseURL: vps.normalizedURL, dashboardID: vps.id))
        appState.isConnected = true
        var workLive = VoiceProfilePreferences()
        workLive.gptLiveEnabled = true
        let macRuntime = try XCTUnwrap(appState.runtime(for: mac.id))
        appState.act(onRuntime: macRuntime) { appState.saveVoiceProfilePreferences(workLive, profile: "work") }

        // Let go: only a start that signs it in can reach it, and only with
        // a saved connection to sign in with.
        appState.keptDashboardRuntimes[mac.id] = nil
        XCTAssertFalse(appState.canStartLiveCallOnFarDashboard(mac.id, profile: "work"))
        XCTAssertFalse(appState.canStartLiveCallOnFarDashboard(mac.id, profile: "work", reaching: true), "nothing to sign in with")
        KeychainHelper.saveConnection(HermesConnection(baseUrl: mac.normalizedURL, ticket: "spent"), dashboardID: mac.id)
        XCTAssertTrue(appState.canStartLiveCallOnFarDashboard(mac.id, profile: "work", reaching: true), "GPT-Live there, read by its saved address")
        XCTAssertNotNil(appState.voiceModeOnFarDashboard(mac.id, profile: "work", reaching: true))
        XCTAssertNil(appState.voiceModeOnFarDashboard(mac.id, profile: "work"), "not kept: no far start without reaching")
        XCTAssertFalse(appState.canStartLiveCallOnFarDashboard(mac.id, profile: "default", reaching: true), "Classic voice there switches")
        XCTAssertFalse(appState.canStartLiveCallOnFarDashboard(vps.id, profile: "work", reaching: true), "the dashboard on screen's starts as usual")

        // A refused sign-in can't be reached: the start leaves it to the
        // switch, running nothing and holding nothing.
        appState.combinedSignInsRefused.insert(mac.id)
        XCTAssertFalse(appState.canStartLiveCallOnFarDashboard(mac.id, profile: "work", reaching: true))
        var ran = false
        let refused: Bool? = await appState.onFarCallDashboardReaching(mac.id, profile: "work", timeout: .milliseconds(200)) {
            ran = true
            return true
        }
        XCTAssertNil(refused)
        XCTAssertFalse(ran)
        XCTAssertEqual(appState.farCallStartsInFlight[mac.id] ?? 0, 0)
        appState.combinedSignInsRefused.remove(mac.id)

        // Kept again (the quiet sign-in landed): the start runs there, in
        // that dashboard's scope, with no switch.
        appState.keep(macKept, for: mac.id)
        let started: Bool? = await appState.onFarCallDashboardReaching(mac.id, profile: "default") {
            XCTAssertEqual(appState.activeDashboardID, mac.id)
            XCTAssertEqual(appState.activeProfile, "default")
            return true
        }
        XCTAssertEqual(started, true)
        XCTAssertEqual(appState.dashboardIDOnScreen, vps.id, "nothing switched")
        XCTAssertEqual(appState.farCallStartsInFlight[mac.id] ?? 0, 0, "the start's hold ends with it")
    }
}

// MARK: - A kept socket that drops

extension CrossProfilePresentationCacheTests {
    /// Polls `condition` on the main actor, thirty seconds at most: it
    /// returns as soon as the condition holds, and a hosted runner can hold
    /// the main thread for ten (the scheduled Smoke of 2026-12-24, issue
    /// 5334), past the five this had.
    func waitUntil(_ condition: @escaping @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(30)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Polls `condition` on the main actor and fails the test loudly if it
    /// never holds, so an open that silently does nothing can't pass on the
    /// assertions that follow it.
    func waitUntilOrFail(
        _ description: String,
        timeout: TimeInterval = 30,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline {
                XCTFail("Timed out waiting for \(description)", file: file, line: line)
                throw CrossProfileTestWaitTimedOut()
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// A kept dashboard whose socket drops on its own (the server went
    /// away, not a release of ours) is let go at once, with no switch; its
    /// chats, bots and Pulse chip stay listed until it's back (#2634).
    func testAKeptSocketThatDropsOnItsOwnIsLetGoAtOnce() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, mac, vps, outgoing, socket) = try await combinedDashboards(operations: operations)
        appState.connection = outgoing.connection
        appState.keepOutgoingDashboardRuntimeIfCombined(mac.id, switchingTo: vps.id, roster: [])
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        let id = ObjectIdentifier(outgoing)
        appState.combinedDashboardChats[mac.id] = CombinedDashboardChats(bridge: id, profiles: ["default"], sessions: [], at: Date())
        appState.combinedDashboardBots[mac.id] = CombinedDashboardBots(client: id, bots: [], avatars: [:], at: Date())
        appState.combinedDashboardPulse[mac.id] = CombinedDashboardPulse(bridge: id, unseen: 2, at: Date())

        await waitUntil { socket.hasWaitingReceive }
        socket.cancel(with: .abnormalClosure, reason: nil)
        await waitUntil { appState.keptDashboardRuntimes[mac.id] == nil }

        XCTAssertNil(appState.keptDashboardRuntimes[mac.id], "a dead kept connection doesn't hold its place")
        XCTAssertFalse(kept.client.isConnected)
        XCTAssertNotNil(appState.combinedDashboardChats[mac.id], "its chats stay listed")
        XCTAssertNotNil(appState.combinedDashboardBots[mac.id], "its bots stay listed")
        XCTAssertEqual(appState.combinedDashboardPulse[mac.id]?.unseen, 2, "its chip stays")
    }

    /// A read sent on an earlier visit to a combined dashboard isn't this
    /// visit's, though the kept bridge is the same one.
    func testAnAnswerToAnEarlierVisitIsNotThisVisits() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations)
        let earlier = try XCTUnwrap(appState.currentDashboardRuntimeOwner())
        XCTAssertTrue(appState.ownsDashboardRuntime(earlier))

        await appState.switchDashboard(to: vps.id)
        await appState.switchDashboard(to: mac.id)

        let now = try XCTUnwrap(appState.currentDashboardRuntimeOwner())
        XCTAssertTrue(now.bridge === earlier.bridge, "the kept bridge came back")
        XCTAssertFalse(appState.ownsDashboardRuntime(earlier), "but the earlier visit's reads don't land")
        XCTAssertTrue(appState.ownsDashboardRuntime(now))
    }
}

// MARK: - Every combined dashboard live (multi-instance stage 3b)

extension CrossProfilePresentationCacheTests {
    /// Waits, thirty seconds at most, for a quiet sign-in: its ticket
    /// bridge reads cookies off the main actor, so turns alone aren't enough.
    private func waitForKept(_ id: UUID, in appState: AppState) async {
        await waitUntil { appState.keptDashboardRuntimes[id] != nil && appState.combinedSignInsUnderWay.isEmpty }
    }

    /// Once the dashboard on screen is connected, another combined one with
    /// a saved session signs in beside it, on its own ticket and socket and
    /// on its own last profile; a switch to it then takes that up.
    func testTheOtherCombinedDashboardsConnectOnceTheOneOnScreenHas() async throws {
        final class Counts { var mints: [String] = [] }
        let counts = Counts()
        let socket = ClarifyFakeSocket()
        // Every request answered at once (refused), so the switch's reads
        // don't wait out their timeouts on a socket that never answers, nor
        // its keepalive close the kept socket meanwhile.
        socket.refusesEveryRequest = true
        let transport = ClarifyFakeTransport()
        transport.nextSocket = { socket }
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.mintTicket = { baseURL in
            counts.mints.append(baseURL)
            return "vps-ticket"
        }
        operations.makeTransport = { transport }
        let (appState, mac, vps, outgoing, _) = try await combinedDashboards(operations: operations)
        appState.isConnected = true
        KeychainHelper.saveConnection(HermesConnection(baseUrl: vps.normalizedURL, ticket: "spent"), dashboardID: vps.id)
        appState.rememberActiveProfile("coder", for: vps.id)
        transport.open(socket)

        appState.connectOtherCombinedDashboards()
        await waitForKept(vps.id, in: appState)

        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[vps.id])
        XCTAssertEqual(counts.mints, [vps.normalizedURL], "a fresh ticket for that dashboard alone")
        XCTAssertEqual(kept.connection.ticket, "vps-ticket")
        XCTAssertEqual(kept.client.profile, "coder")
        XCTAssertTrue(kept.client.isConnected)
        XCTAssertTrue(appState.client === outgoing, "nothing on screen changes")
        XCTAssertEqual(appState.activeDashboardID, mac.id)

        appState.connectOtherCombinedDashboards()
        XCTAssertTrue(appState.combinedSignInsUnderWay.isEmpty, "one already kept doesn't sign in again")

        await appState.switchDashboard(to: vps.id)

        XCTAssertTrue(appState.client === kept.client, "the switch takes the background connection up")
        XCTAssertEqual(counts.mints.count, 1, "no second ticket")

        // A pick of another of its profiles from Mac's strip lands on that
        // profile at once, its socket handed to a client on it, never first
        // on the one it last used (Eric, 2026-11-16).
        await appState.switchDashboard(to: mac.id)
        let keptAgain = try XCTUnwrap(appState.keptDashboardRuntimes[vps.id])
        XCTAssertEqual(keptAgain.client.profile, "coder")
        let picked = await appState.switchForCombinedProfile(in: vps.id, profile: "default")
        XCTAssertTrue(picked)
        XCTAssertEqual(appState.activeProfile, "default")
        XCTAssertEqual(appState.client?.profile, "default")
        XCTAssertFalse(appState.client === keptAgain.client, "a client on the picked profile")
        XCTAssertTrue(appState.client?.isConnected ?? false, "on the kept socket")
        XCTAssertEqual(counts.mints.count, 1, "no new ticket")
    }

    /// A combined dashboard on screen that can't be reached doesn't lock
    /// the group out: the others sign in beside it anyway, the first that
    /// connects opens in its place, and the one down is tried again beside
    /// it, saying so (issue 3898). The phone being offline moves nothing.
    func testACombinedDashboardOnScreenThatCantBeReachedOpensOneThatCan() async throws {
        try await checkCombinedFailover(afterPassword: false)
    }

    func testSavedPasswordTicket503OpensAnotherCombinedDashboard() async throws {
        try await checkCombinedFailover(afterPassword: true)
    }

    private func checkCombinedFailover(afterPassword: Bool) async throws {
        final class Counts { var mints: [String] = [] }
        let counts = Counts()
        let socket = ClarifyFakeSocket()
        socket.refusesEveryRequest = true
        let transport = ClarifyFakeTransport()
        transport.nextSocket = { socket }
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.mintTicket = { baseURL in
            counts.mints.append(baseURL)
            // The one on screen (Mac, combinedDashboards' first) is down; the other answers.
            if baseURL == "https://127.0.0.1:1" { throw DashboardTicketBridgeError.http(status: 503, detail: "") }
            return "vps-ticket"
        }
        operations.makeTransport = { transport }
        let (appState, mac, vps, outgoing, _) = try await combinedDashboards(operations: operations)
        XCTAssertEqual(mac.normalizedURL, "https://127.0.0.1:1")
        appState.combinedDashboardRetryBaseDelay = 60
        outgoing.disconnect()
        appState.isConnected = false
        KeychainHelper.saveConnection(HermesConnection(baseUrl: mac.normalizedURL, ticket: "spent"), dashboardID: mac.id)
        KeychainHelper.saveConnection(HermesConnection(baseUrl: vps.normalizedURL, ticket: "spent"), dashboardID: vps.id)
        transport.open(socket)

        // The phone itself offline: no other dashboard would answer either.
        appState.lastConnectionFailure = .offline
        XCTAssertTrue(appState.combinedSignInsUnderWay.isEmpty, "nothing tried while the phone is offline")
        XCTAssertNil(appState.combinedScreenUnreachable)

        if afterPassword {
            let error = AuthClientError.ticketFailed(status: 503, detail: "maintenance")
            XCTAssertTrue(appState.presentCredentialRestoreFailure(ConnectionFailureClassifier.classify(error), switchGeneration: nil))
        } else {
            appState.lastConnectionFailure = .unreachable
        }
        XCTAssertEqual(appState.combinedScreenUnreachable, mac.id)
        await waitUntil { appState.activeDashboardID == vps.id && appState.isConnected }

        XCTAssertEqual(appState.activeDashboardID, vps.id, "the one that connected opens in its place")
        XCTAssertTrue(appState.client?.isConnected ?? false, "on the socket it signed in with")
        XCTAssertEqual(counts.mints.filter { $0 == vps.normalizedURL }.count, 1, "the switch took the kept connection up, no second ticket")
        await waitUntil { appState.combinedDashboardStatus(mac.id) == .down }
        XCTAssertEqual(appState.combinedDashboardStatus(mac.id), .down, "the one down says it can't connect and is tried again")
        XCTAssertNotNil(appState.combinedDashboardRetries[mac.id]?.task)
        XCTAssertNil(appState.combinedScreenUnreachable, "the group no longer signs in around one down")
    }

    /// Turning combine on signs the other dashboard in at once, not first
    /// on the next connect or a switch to it (Eric, 2026-11-16).
    func testTurningCombineOnSignsTheOtherDashboardInAtOnce() async throws {
        let socket = ClarifyFakeSocket()
        let transport = ClarifyFakeTransport()
        transport.nextSocket = { socket }
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.mintTicket = { _ in "vps-ticket" }
        operations.makeTransport = { transport }
        let (appState, _, vps, _, _) = try await combinedDashboards(operations: operations)
        appState.isConnected = true
        KeychainHelper.saveConnection(HermesConnection(baseUrl: vps.normalizedURL, ticket: "spent"), dashboardID: vps.id)
        transport.open(socket)
        appState.setDashboardCombined(vps.id, false)
        XCTAssertTrue(appState.keptDashboardRuntimes.isEmpty)

        appState.setDashboardCombined(vps.id, true)
        await waitForKept(vps.id, in: appState)
        XCTAssertNotNil(appState.keptDashboardRuntimes[vps.id], "signed in beside the one on screen")
    }

    /// A password behind a Face ID unlock this launch hasn't had (Conduit
    /// launched off screen) stays unread: the dashboard's saved session
    /// signs it in beside the one on screen.
    func testACombinedDashboardBehindFaceIDSignsInFromItsSavedSessionWithoutAnUnlock() async throws {
        let socket = ClarifyFakeSocket()
        let transport = ClarifyFakeTransport()
        transport.nextSocket = { socket }
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        final class Minted { var count = 0 }
        let minted = Minted()
        operations.mintTicket = { _ in
            minted.count += 1
            return "session-ticket"
        }
        operations.makeTransport = { transport }
        let (appState, _, vps, _, _) = try await combinedDashboards(operations: operations)
        appState.isConnected = true
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: vps.normalizedURL, username: "eric", password: "pw", requiresFaceID: true),
            dashboardID: vps.id
        )
        appState.faceIDUnlockedThisLaunch = false
        XCTAssertFalse(appState.combinedDashboardSignsInQuietly(vps.id), "no session saved: a tap signs in")

        KeychainHelper.saveConnection(HermesConnection(baseUrl: vps.normalizedURL, ticket: "spent"), dashboardID: vps.id)
        XCTAssertTrue(appState.combinedDashboardSignsInQuietly(vps.id), "its saved session signs it in")
        transport.open(socket)
        appState.connectOtherCombinedDashboards()
        await waitForKept(vps.id, in: appState)

        XCTAssertNotNil(appState.keptDashboardRuntimes[vps.id], "signed in beside the one on screen")
        XCTAssertEqual(minted.count, 1, "on a ticket its session minted, the password unread")
        XCTAssertTrue(appState.combinedDashboardStatus(vps.id) == .live)
    }

    /// Turning combine on still asks Face ID for a dashboard whose
    /// password waits on it, saved session or not: the person is there.
    /// Face ID turned down, its saved session signs it in.
    func testTurningCombineOnAsksFaceIDThoughASavedSessionCouldSignIn() async throws {
        let socket = ClarifyFakeSocket()
        let transport = ClarifyFakeTransport()
        transport.nextSocket = { socket }
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.mintTicket = { _ in "session-ticket" }
        operations.makeTransport = { transport }
        let (appState, _, vps, _, _) = try await combinedDashboards(operations: operations)
        appState.isConnected = true
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: vps.normalizedURL, username: "eric", password: "pw", requiresFaceID: true),
            dashboardID: vps.id
        )
        KeychainHelper.saveConnection(HermesConnection(baseUrl: vps.normalizedURL, ticket: "spent"), dashboardID: vps.id)
        appState.faceIDUnlockedThisLaunch = false
        final class Asked { var count = 0 }
        let asked = Asked()
        appState.unlockWithFaceID = {
            asked.count += 1
            return false
        }
        transport.open(socket)

        await appState.signInCombinedGroupNow()
        await waitForKept(vps.id, in: appState)

        XCTAssertEqual(asked.count, 1, "asked once, as the person is there")
        XCTAssertNotNil(appState.keptDashboardRuntimes[vps.id], "turned down: its saved session signs it in")
    }

    /// A dashboard that needs typing, or Face ID this launch hasn't had,
    /// is left for a tap; and a sign-in that finishes after Conduit left
    /// the screen keeps nothing.
    func testACombinedDashboardThatNeedsSomeoneOrFinishesOffScreenIsNotKept() async throws {
        let socket = ClarifyFakeSocket()
        let transport = ClarifyFakeTransport()
        transport.nextSocket = { socket }
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.makeTransport = { transport }
        final class Box { weak var appState: AppState? }
        let box = Box()
        operations.mintTicket = { _ in
            // Conduit leaves the screen while the ticket is out.
            box.appState?.isSceneActive = false
            box.appState?.dropKeptDashboardRuntimesAfterGrace()
            return "late-ticket"
        }
        let (appState, _, vps, _, _) = try await combinedDashboards(operations: operations)
        box.appState = appState
        appState.isConnected = true

        XCTAssertFalse(appState.combinedDashboardSignsInQuietly(vps.id), "nothing saved: a tap signs in")
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: vps.normalizedURL, username: "eric", password: "pw", requiresFaceID: true),
            dashboardID: vps.id
        )
        appState.faceIDUnlockedThisLaunch = false
        XCTAssertFalse(appState.combinedDashboardSignsInQuietly(vps.id), "behind a Face ID unlock this launch hasn't had")
        appState.connectOtherCombinedDashboards()
        XCTAssertTrue(appState.combinedSignInsUnderWay.isEmpty)

        KeychainHelper.clearCredentials(dashboardID: vps.id)
        KeychainHelper.saveConnection(HermesConnection(baseUrl: vps.normalizedURL, ticket: "spent"), dashboardID: vps.id)
        transport.open(socket)
        appState.connectOtherCombinedDashboards()
        XCTAssertEqual(appState.combinedSignInsUnderWay, [vps.id])
        await waitUntil { appState.combinedSignInsUnderWay.isEmpty }

        XCTAssertTrue(appState.combinedSignInsUnderWay.isEmpty)
        XCTAssertNil(appState.keptDashboardRuntimes[vps.id], "finished after Conduit left the screen: let go")
    }

    /// The group connects beside a dashboard left out of it too; one with
    /// an edited address waits for its switch; and one signed out of while
    /// its ticket was out keeps and saves nothing.
    func testTheGroupConnectsBesideALeftOutDashboardButNotOneSignedOutOrMoving() async throws {
        let sockets = [ClarifyFakeSocket(), ClarifyFakeSocket()]
        final class HandedOut { var count = 0 }
        let handedOut = HandedOut()
        let transport = ClarifyFakeTransport()
        transport.nextSocket = {
            defer { handedOut.count += 1 }
            return sockets[min(handedOut.count, sockets.count - 1)]
        }
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.makeTransport = { transport }
        final class Box { weak var appState: AppState?; var signOut: UUID? }
        let box = Box()
        operations.mintTicket = { baseURL in
            if let id = box.signOut, let appState = box.appState,
               appState.savedDashboardRegistry.dashboard(with: id)?.normalizedURL == baseURL {
                appState.signOutDashboard(id)
            }
            return "ticket"
        }
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations)
        box.appState = appState
        appState.isConnected = true
        // The one on screen leaves the group; VPS and Pi make it up.
        let pi = SavedDashboard(id: UUID(), label: "Pi", normalizedURL: "https://127.0.0.3:1", combined: true)
        appState.savedDashboardRegistry.dashboards[0].combined = false
        appState.savedDashboardRegistry.dashboards.append(pi)
        XCTAssertFalse(appState.isInCombinedGroup(mac.id))
        for id in [vps.id, pi.id] {
            KeychainHelper.saveConnection(HermesConnection(baseUrl: "https://127.0.0.9:1", ticket: "spent"), dashboardID: id)
        }

        // Pi's address is being edited: it waits. VPS signs in beside Mac.
        appState.savedDashboardRegistry.dashboards[2].pendingURL = "https://127.0.0.4:1"
        sockets.forEach { transport.open($0) }
        appState.connectOtherCombinedDashboards()
        XCTAssertEqual(appState.combinedSignInsUnderWay, [vps.id], "beside a dashboard left out of the group")
        await waitForKept(vps.id, in: appState)
        XCTAssertNotNil(appState.keptDashboardRuntimes[vps.id])
        XCTAssertNil(appState.keptDashboardRuntimes[pi.id])

        // Pi's move is done; it's signed out of while its ticket is out.
        appState.savedDashboardRegistry.dashboards[2].pendingURL = nil
        box.signOut = pi.id
        appState.connectOtherCombinedDashboards()
        XCTAssertEqual(appState.combinedSignInsUnderWay, [pi.id])
        await waitUntil { appState.combinedSignInsUnderWay.isEmpty }

        XCTAssertNil(appState.keptDashboardRuntimes[pi.id], "signed out meanwhile: nothing kept")
        XCTAssertNil(KeychainHelper.loadConnection(dashboardID: pi.id), "nor saved again")

        // The call-off drops it whatever it signs in with: the re-saved
        // session stands for one present again by the time it finishes.
        box.signOut = nil
        KeychainHelper.saveConnection(HermesConnection(baseUrl: "https://127.0.0.9:1", ticket: "spent"), dashboardID: pi.id)
        appState.connectOtherCombinedDashboards()
        XCTAssertEqual(appState.combinedSignInsUnderWay, [pi.id])
        XCTAssertTrue(appState.combinedSignInsCalledOff.isEmpty)
        appState.letGoCombinedDashboard(pi.id)
        XCTAssertEqual(appState.combinedSignInsCalledOff, [pi.id])
        KeychainHelper.saveConnection(HermesConnection(baseUrl: "https://127.0.0.9:1", ticket: "spent"), dashboardID: pi.id)
        await waitUntil { appState.combinedSignInsUnderWay.isEmpty }
        XCTAssertNil(appState.keptDashboardRuntimes[pi.id], "called off: nothing kept")
        XCTAssertTrue(appState.combinedSignInsCalledOff.isEmpty)
        XCTAssertTrue(appState.combinedSignInBridges.isEmpty, "no sign-in's bridge outlives it")

        // A browser sign-in's grant goes with Sign Out too, so no later
        // pass signs it in again.
        KeychainHelper.saveNativeOAuthTokens(
            NativeOAuthTokenSet(accessToken: "access", refreshToken: "refresh", expiresAt: 4_000_000_000, provider: "self-hosted", userID: "user"),
            dashboardID: pi.id
        )
        XCTAssertTrue(appState.combinedDashboardSignsInQuietly(pi.id))
        appState.signOutDashboard(pi.id)
        XCTAssertFalse(appState.combinedDashboardSignsInQuietly(pi.id), "nothing left to sign in with")
        appState.connectOtherCombinedDashboards()
        XCTAssertTrue(appState.combinedSignInsUnderWay.isEmpty)
    }

    // MARK: Status, retries and pushes (stage 3c)

    /// The row and the menu say why a combined dashboard beside the one on
    /// screen isn't connected: one with nothing to sign in with waits for a
    /// tap; one whose server didn't answer is down and tried again until
    /// it connects; a kept one whose socket drops is down again.
    /// A connect's second pass, after its sync, leaves a dashboard the
    /// first pass left waiting on a retry: no second try at once, no
    /// doubled backoff. A pass of its own (a return, a switch) still tries it.
    func testTheSecondPassOfAConnectLeavesADashboardWaitingOnItsRetry() async throws {
        final class Mints { var count = 0 }
        let mints = Mints()
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.mintTicket = { _ in
            mints.count += 1
            throw DashboardTicketBridgeError.http(status: 503, detail: "")
        }
        let (appState, _, vps, _, _) = try await combinedDashboards(operations: operations)
        appState.isConnected = true
        appState.combinedDashboardRetryBaseDelay = 60
        KeychainHelper.saveConnection(HermesConnection(baseUrl: vps.normalizedURL, ticket: "spent"), dashboardID: vps.id)

        appState.connectOtherCombinedDashboards()
        await waitUntil { appState.combinedDashboardRetries[vps.id]?.task != nil }
        XCTAssertEqual(mints.count, 1)
        XCTAssertEqual(appState.combinedDashboardRetries[vps.id]?.attempt, 1)

        appState.connectOtherCombinedDashboards(leavingWaitingRetries: true)
        XCTAssertFalse(appState.combinedSignInsUnderWay.contains(vps.id), "its retry waits on")
        XCTAssertNotNil(appState.combinedDashboardRetries[vps.id]?.task)
        XCTAssertEqual(mints.count, 1)

        appState.connectOtherCombinedDashboards()
        XCTAssertTrue(appState.combinedSignInsUnderWay.contains(vps.id), "a pass of its own tries it at once")
        await waitUntil { !appState.combinedSignInsUnderWay.contains(vps.id) }
        XCTAssertEqual(mints.count, 2)
    }

    func testACombinedDashboardSaysWhyItIsntConnectedAndOneDownIsTriedAgain() async throws {
        final class Mints {
            var failures = 1; var count = 0; var status = 503
            /// The next mint waits for `hold` to be resumed.
            var holds = false
            var hold: CheckedContinuation<Void, Never>?
        }
        let mints = Mints()
        let socket = ClarifyFakeSocket()
        let transport = ClarifyFakeTransport()
        transport.nextSocket = { socket }
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.mintTicket = { _ in
            mints.count += 1
            if mints.holds {
                mints.holds = false
                await withCheckedContinuation { mints.hold = $0 }
            }
            if mints.failures > 0 {
                mints.failures -= 1
                throw DashboardTicketBridgeError.http(status: mints.status, detail: "")
            }
            return "vps-ticket"
        }
        operations.makeTransport = { transport }
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations)
        appState.isConnected = true
        appState.combinedDashboardRetryBaseDelay = 0.05
        XCTAssertNil(appState.combinedDashboardStatus(mac.id), "the one on screen says nothing here")

        appState.connectOtherCombinedDashboards()
        XCTAssertEqual(appState.combinedDashboardStatus(vps.id), .signInNeeded, "nothing to sign in with")
        XCTAssertTrue(appState.combinedSignInsUnderWay.isEmpty)
        XCTAssertNil(appState.combinedDashboardRetries[vps.id], "a tap, not a retry")

        KeychainHelper.saveConnection(HermesConnection(baseUrl: vps.normalizedURL, ticket: "spent"), dashboardID: vps.id)
        transport.open(socket)
        appState.connectOtherCombinedDashboards()
        XCTAssertEqual(appState.combinedDashboardStatus(vps.id), .connecting)
        await waitForKept(vps.id, in: appState)
        XCTAssertEqual(mints.count, 2, "down once, then the retry signed it in")
        XCTAssertEqual(appState.combinedDashboardStatus(vps.id), .live)
        XCTAssertNil(appState.combinedDashboardTrouble[vps.id])
        XCTAssertNil(appState.combinedDashboardRetries[vps.id])

        appState.combinedDashboardRetryBaseDelay = 60
        await waitUntil { socket.hasWaitingReceive }
        socket.cancel(with: .abnormalClosure, reason: nil)
        await waitUntil { appState.combinedDashboardStatus(vps.id) == .down }
        XCTAssertEqual(appState.combinedDashboardStatus(vps.id), .down)
        XCTAssertEqual(appState.combinedDashboardRetries[vps.id]?.attempt, 1, "counted from one again")
        XCTAssertNotNil(appState.combinedDashboardRetries[vps.id]?.task)

        // Down past the cap: it says nothing until its turn, and its
        // backoff stands for then.
        let others: Set<UUID> = [UUID(), UUID(), UUID()]
        appState.dropKeptDashboardRuntime(vps.id)
        appState.combinedDashboardTrouble[vps.id] = .down
        appState.combinedSignInsUnderWay.formUnion(others)
        appState.connectOtherCombinedDashboards()
        XCTAssertNil(appState.combinedDashboardTrouble[vps.id], "no \"trying again\" with no retry waiting")
        XCTAssertNil(appState.combinedDashboardRetries[vps.id]?.task)
        XCTAssertEqual(appState.combinedDashboardRetries[vps.id]?.attempt, 1, "its backoff stands")
        appState.combinedSignInsUnderWay.subtract(others)

        // Its retry wakes when no pass can try it (the one on screen not
        // connected): it stops saying "trying again" with nothing waiting,
        // and its backoff stands (issue 2615).
        appState.combinedDashboardRetryBaseDelay = 0.05
        appState.isConnected = false
        appState.noteCombinedDashboardFailed(vps.id, .down)
        XCTAssertEqual(appState.combinedDashboardStatus(vps.id), .down)
        await waitUntil { appState.combinedDashboardTrouble[vps.id] == nil }
        XCTAssertNil(appState.combinedDashboardTrouble[vps.id], "no \"trying again\" with no retry waiting")
        XCTAssertNil(appState.combinedDashboardRetries[vps.id]?.task)
        XCTAssertEqual(appState.combinedDashboardRetries[vps.id]?.attempt, 2, "its backoff stands")
        appState.isConnected = true
        appState.combinedDashboardRetryBaseDelay = 60

        // A quiet sign-in dropped while it runs (past the cap meanwhile, or
        // no longer wanted) with no retry waiting stops saying "trying
        // again", its backoff kept (#2641's review, issue 2655).
        mints.holds = true
        appState.connectOtherCombinedDashboards(only: vps.id)
        await waitUntil { mints.hold != nil }
        _ = try XCTUnwrap(mints.hold, "the sign-in reached its mint")
        XCTAssertTrue(appState.combinedSignInsUnderWay.contains(vps.id))
        appState.combinedDashboardTrouble[vps.id] = .down
        // Called off (as Sign Out does), not a new generation: that one
        // passes again once the sign-in ends.
        appState.combinedSignInsCalledOff.insert(vps.id)
        mints.hold?.resume()
        mints.hold = nil
        await waitUntil { appState.combinedSignInsUnderWay.isEmpty }
        XCTAssertNil(appState.combinedDashboardTrouble[vps.id], "no \"trying again\" with no retry waiting")
        XCTAssertNil(appState.combinedDashboardRetries[vps.id]?.task)
        XCTAssertEqual(appState.combinedDashboardRetries[vps.id]?.attempt, 2, "its backoff stands")
        XCTAssertNil(appState.keptDashboardRuntimes[vps.id], "what it finished isn't kept")

        // A refused sign-in waits for a tap: no pass, retry or return asks again.
        mints.failures = 1
        mints.status = 401
        let before = mints.count
        appState.connectOtherCombinedDashboards(only: vps.id)
        await waitUntil { appState.combinedSignInsRefused.contains(vps.id) }
        XCTAssertEqual(appState.combinedDashboardStatus(vps.id), .signInNeeded)
        XCTAssertTrue(appState.combinedSignInsUnderWay.isEmpty)
        appState.connectOtherCombinedDashboards()
        appState.connectOtherCombinedDashboards(only: vps.id)
        XCTAssertTrue(appState.combinedSignInsUnderWay.isEmpty, "refused: not asked again")
        XCTAssertEqual(mints.count, before + 1, "asked once")
        // Opening it is the tap it waited for: the refusal goes at once.
        // The open runs to its end on a socket of its own, before the
        // assertions after it.
        let opened = ClarifyFakeSocket()
        opened.refusesEveryRequest = true
        transport.nextSocket = { opened }
        transport.open(opened)
        let open = Task { @MainActor in await appState.switchDashboard(to: vps.id) }
        await waitUntil { !appState.combinedSignInsRefused.contains(vps.id) }
        XCTAssertFalse(appState.combinedSignInsRefused.contains(vps.id), "opening lifts the refusal")
        await open.value

        appState.setDashboardCombined(vps.id, false)
        XCTAssertNil(appState.combinedDashboardStatus(vps.id))
        XCTAssertTrue(appState.combinedSignInsRefused.isEmpty, "out of the group: forgotten")
        XCTAssertNil(appState.combinedDashboardTrouble[vps.id])
        XCTAssertNil(appState.combinedDashboardRetries[vps.id], "out of the group: no retry")

        XCTAssertEqual(AppState.troubleAfterCombinedSignIn(DashboardTicketBridgeError.signInRequired), .signInNeeded)
        XCTAssertEqual(AppState.troubleAfterCombinedSignIn(AuthClientError.loginFailed(status: 401, detail: "")), .signInNeeded)
        XCTAssertEqual(AppState.troubleAfterCombinedSignIn(AuthClientError.loginFailed(status: 502, detail: "")), .down)
        XCTAssertEqual([1, 2, 3, 4, 5, 9].map { AppState.combinedDashboardRetryDelay(attempt: $0, base: 30) },
                       [30, 60, 120, 240, 300, 300], "30 s, doubling, 5 min at most")
        XCTAssertEqual(AppState.troubleAfterCombinedSignIn(DashboardTicketBridgeError.http(status: 403, detail: "")), .signInNeeded)
        XCTAssertEqual(AppState.troubleAfterCombinedSignIn(DashboardTicketBridgeError.http(status: 503, detail: "")), .down)
        XCTAssertEqual(AppState.troubleAfterCombinedSignIn(URLError(.timedOut)), .down)
    }

    /// Issue 4939: a kept dashboard whose waits read fails with waits still
    /// listed holds the widget's failure for that pass; a pass left early
    /// (the scene went inactive) keeps it held, and one that runs to its end
    /// reading clean lets it go.
    func testAFarWaitsReadThatFailsHoldsTheWidgetsFailureUntilAPassRunsClean() async throws {
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: switchLifecycleOperations(workCatalog: []) { _ in [] })
        await appState.switchDashboard(to: vps.id)
        _ = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        var waitsFail = false
        appState.keptDashboardJSONReader = { _, path in
            if path == "/api/profiles" { return ["profiles": [["name": "default"]]] }
            if path == NotifierPluginStatus.path { return ["ok": true, "capabilities": [String]()] }
            if path.hasPrefix(NeedsYouStore.path) {
                if waitsFail { throw URLError(.timedOut) }
                return ["waiting": [["id": "far", "kind": "approval", "session_ids": ["far-chat"]]]]
            }
            return [:]
        }
        appState.isSceneActive = true
        await appState.readOtherCombinedDashboardsNeedsYou()
        XCTAssertEqual(appState.needsYou.otherDashboards[mac.id]?.map(\.waitID), ["far"])
        XCTAssertFalse(appState.needsYouWidgetFarReadFailed)

        // Its waits still listed and the read fails: the count is stale.
        waitsFail = true
        await appState.readOtherCombinedDashboardsNeedsYou()
        XCTAssertTrue(appState.needsYouWidgetFarReadFailed, "a failed read with waits listed holds the failure")

        // A pass left early, off screen, keeps it held.
        waitsFail = false
        appState.isSceneActive = false
        await appState.readOtherCombinedDashboardsNeedsYou()
        XCTAssertTrue(appState.needsYouWidgetFarReadFailed, "a pass left early says nothing of the far waits")

        // One that runs to its end and reads clean lets it go.
        appState.isSceneActive = true
        await appState.readOtherCombinedDashboardsNeedsYou()
        XCTAssertFalse(appState.needsYouWidgetFarReadFailed)
    }

    /// Issue 3282: the poll reads another combined dashboard's waits at most
    /// once a minute per profile and kept connection; a push, the open list
    /// or a new connection reads at once.
    func testThePollReadsAKeptDashboardsWaitsAtMostOnceAMinute() async throws {
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: switchLifecycleOperations(workCatalog: []) { _ in [] })
        await appState.switchDashboard(to: vps.id)
        _ = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        var waitReads = 0
        var waitsFail = false
        appState.keptDashboardJSONReader = { _, path in
            if path == "/api/profiles" { return ["profiles": [["name": "default"], ["name": "atlas"]]] }
            if path == NotifierPluginStatus.path { return ["ok": true, "capabilities": [String]()] }
            if path.hasPrefix(NeedsYouStore.path) {
                waitReads += 1
                if waitsFail { throw URLError(.timedOut) }
            }
            return ["waiting": []]
        }
        let start = Date()
        await appState.readOtherCombinedDashboardsNeedsYou(force: false, now: start)
        XCTAssertEqual(waitReads, 2, "a first pass reads every profile")
        await appState.readOtherCombinedDashboardsNeedsYou(force: false, now: start.addingTimeInterval(20))
        XCTAssertEqual(waitReads, 2, "the next poll pass inside a minute reads none")
        await appState.readOtherCombinedDashboardsNeedsYou(force: true, now: start.addingTimeInterval(25))
        XCTAssertEqual(waitReads, 4, "a forced read (a push, the open list) reads at once")
        await appState.readOtherCombinedDashboardsNeedsYou(force: false, now: start.addingTimeInterval(25 + AppState.combinedDashboardWaitsMaxAge + 1))
        XCTAssertEqual(waitReads, 6, "past a minute the poll reads again")
        // A new kept connection reads at once.
        appState.combinedDashboardWaitsReadAt = appState.combinedDashboardWaitsReadAt.mapValues { (bridge: ObjectIdentifier(NSObject()), at: $0.at) }
        await appState.readOtherCombinedDashboardsNeedsYou(force: false, now: start.addingTimeInterval(90))
        XCTAssertEqual(waitReads, 8, "a read through another connection doesn't count")
        // A read that fails doesn't hold the gate: the next pass asks again.
        waitsFail = true
        await appState.readOtherCombinedDashboardsNeedsYou(force: true, now: start.addingTimeInterval(100))
        XCTAssertEqual(waitReads, 10)
        waitsFail = false
        await appState.readOtherCombinedDashboardsNeedsYou(force: false, now: start.addingTimeInterval(120))
        XCTAssertEqual(waitReads, 12, "a failed read is asked again on the next pass")
        await appState.readOtherCombinedDashboardsNeedsYou(force: false, now: start.addingTimeInterval(140))
        XCTAssertEqual(waitReads, 12, "a read that landed holds the gate again")
        // A forced ask (a push) while a pass runs reads in full on the pass
        // after it: the flag the running pass already took is set again and
        // kept for the follow-up (#3322's review, issue 3324).
        final class Gate { var hold = false; var held: CheckedContinuation<Void, Never>? }
        let gate = Gate()
        appState.keptDashboardBotRosterReader = { _ in BotRosterSnapshot(bots: [], supportsBotProtocol: true) }
        appState.keptDashboardRoomsReader = { _ in [] }
        appState.keptDashboardJSONReader = { _, path in
            if path == "/api/profiles" { return ["profiles": [["name": "default"], ["name": "atlas"]]] }
            if path == NotifierPluginStatus.path { return ["ok": true, "capabilities": [String]()] }
            if path.hasPrefix(NeedsYouStore.path) {
                waitReads += 1
                if gate.hold {
                    gate.hold = false
                    await withCheckedContinuation { gate.held = $0 }
                }
            }
            return ["waiting": []]
        }
        await appState.refreshOtherCombinedDashboards()
        let unforced = waitReads
        XCTAssertEqual(unforced, 12, "an unforced pass inside the minute reads no waits")
        gate.hold = true
        appState.combinedDashboardWaitsForced = true
        let pass = Task { @MainActor in await appState.refreshOtherCombinedDashboards() }
        await waitUntil { gate.held != nil }
        XCTAssertFalse(appState.combinedDashboardWaitsForced, "the running pass took the flag")
        let push = Task { @MainActor in await appState.refreshNeedsYou(force: true) }
        await waitUntil { appState.combinedDashboardWaitsForced }
        // Its pass of the other dashboards joins the running one.
        for _ in 0..<20 { await Task.yield() }
        gate.held?.resume()
        await pass.value
        await push.value
        XCTAssertEqual(waitReads, unforced + 4, "the pass running read both profiles, and the follow-up both again")
        XCTAssertFalse(appState.combinedDashboardWaitsForced, "the follow-up took it")
        await appState.refreshOtherCombinedDashboards()
        XCTAssertEqual(waitReads, unforced + 4, "a pass after that is the poll's again")

        // Taken up, its stamps go, so kept again it reads at once.
        XCTAssertFalse(appState.combinedDashboardWaitsReadAt.keys.filter { $0.hasPrefix("\(mac.id.uuidString)|") }.isEmpty)
        _ = appState.takeKeptDashboardRuntime(mac.id, profile: "default")
        XCTAssertTrue(appState.combinedDashboardWaitsReadAt.keys.filter { $0.hasPrefix("\(mac.id.uuidString)|") }.isEmpty,
                      "a dashboard taken up keeps no far waits stamps")
        XCTAssertGreaterThan(AppState.farChatMarksReadInterval, NeedsYouStore.pollInterval,
                             "a far dashboard's marks skip a pass inside their interval")
    }

    /// Needs you lists the other combined dashboards' waits, read through
    /// their kept connections for every profile there, badged; a row opens
    /// by switching through the kept connection (all-live stage 4a).
    func testNeedsYouListsAKeptDashboardsWaitsAndOpensThroughIt() async throws {
        final class Counts { var connects = 0; var mints = 0; var reads: [String] = [] }
        let counts = Counts()
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.connectClient = { _ in counts.connects += 1 }
        operations.mintTicket = { _ in
            counts.mints += 1
            return "fresh-ticket"
        }
        let (appState, mac, vps, outgoing, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        XCTAssertTrue(kept.client === outgoing)
        appState.keptDashboardJSONReader = { bridge, path in
            XCTAssertTrue(bridge === kept.bridge, "read through the kept connection")
            counts.reads.append(path)
            if path == "/api/profiles" { return ["profiles": [["name": "default"], ["name": "atlas"]]] }
            if path == NotifierPluginStatus.path {
                return ["ok": true, "capabilities": [BotWorkstreamsClient.capability], "name": "Studio"]
            }
            guard path.contains("profile=atlas") else { return ["waiting": []] }
            return ["waiting": [[
                "id": "w1", "kind": "approval", "session_ids": ["session-a"],
                "title": "Release prep", "summary": "rm -rf build", "at": 1_000,
            ]]]
        }

        // Named by the person, so its plugin's name doesn't relabel it.
        appState.renameDashboard(mac.id, to: "Mac")
        await appState.readOtherCombinedDashboardsNeedsYou()
        let item = try XCTUnwrap(appState.needsYou.otherDashboards[mac.id]?.first)
        // The pass reads its plugin's capabilities, so its Hermes' name lands
        // with no bots shown (Dashboard names).
        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: mac.id)?.hermesName, "Studio")
        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: mac.id)?.label, "Mac")
        XCTAssertEqual(item.dashboardID, mac.id)
        XCTAssertEqual(item.profile, "atlas")
        // Its bot's pill on Bots Home's mixed grid says so, and opens it
        // (Eric, 2026-11-16: the far bots showed no status).
        func bot(_ name: String) -> BotProfile {
            BotProfile(name: name, botTitle: nil, displayName: name.capitalized, profileDescription: "", model: nil,
                       provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false,
                       appearanceColor: nil, canonicalSession: nil, lastActive: nil)
        }
        XCTAssertEqual(appState.combinedBotStatus(bot("atlas"), in: mac.id), .needsYou(1))
        XCTAssertEqual(appState.combinedBotChatWaits(bot("atlas"), in: mac.id).map(\.id), [item.id])
        XCTAssertEqual(appState.combinedBotChatWaitThePillOpens(bot("atlas"), in: mac.id)?.id, item.id, "no workstream waits, so the pill opens the chat")
        XCTAssertEqual(appState.combinedBotStatus(bot("default"), in: mac.id), .idle)
        // Its work, read through the kept connection: a workstream waiting
        // adds to the pill, and the pill then opens the overview, not the
        // chat (as this dashboard's portraits).
        let needsYouReader = try XCTUnwrap(appState.keptDashboardJSONReader)
        appState.keptDashboardJSONReader = { bridge, path in
            XCTAssertTrue(bridge === kept.bridge, "read through the kept connection")
            if path == NotifierPluginStatus.path { return ["ok": true, "capabilities": [BotWorkstreamsClient.capability]] }
            return ["ok": true, "policy": "strict", "bot": "Atlas", "bot_chat": "botchat",
                    "counts": ["working": 0, "needs_you": 1, "ready": 0, "waiting": 1],
                    "workstream_sessions": ["ws-1"], "work": [[String: Any]]()]
        }
        await appState.refreshCombinedDashboardBotWork(mac.id, profile: "atlas")
        XCTAssertEqual(appState.combinedDashboardBotWork[mac.id]?["atlas"]?.needsYouCount, 1)
        XCTAssertEqual(appState.combinedBotStatus(bot("atlas"), in: mac.id), .needsYou(2), "its work's wait and its chat's")
        XCTAssertNil(appState.combinedBotChatWaitThePillOpens(bot("atlas"), in: mac.id), "a workstream waits: the overview")
        appState.combinedDashboardBotWork[mac.id] = nil
        appState.keptDashboardJSONReader = needsYouReader
        XCTAssertEqual(appState.needsYou.everyItem.map(\.id), [item.id], "the list shows it")
        XCTAssertTrue(appState.needsYou.items.isEmpty, "this dashboard's profile chips don't count it")
        XCTAssertNil(appState.needsYou.banner, "a first read shows no banner")
        XCTAssertTrue(appState.offersNeedsYouList)
        XCTAssertEqual(appState.combinedDashboardBadge(mac.id)?.letter, "M")
        XCTAssertEqual(appState.combinedDashboardBadge(mac.id)?.colorIndex, 0)
        XCTAssertEqual(appState.combinedDashboardBadge(vps.id)?.colorIndex, 1, "no two share a color")
        XCTAssertEqual(NeedsYouRow.whose(item, appState), "Mac · Atlas")

        // The profiles are read once per kept connection.
        await appState.readOtherCombinedDashboardsNeedsYou()
        XCTAssertEqual(counts.reads.filter { $0 == "/api/profiles" }.count, 1)
        XCTAssertEqual(counts.reads.filter { $0 == NotifierPluginStatus.path }.count, 1,
                       "its capabilities are asked once per kept connection")
        // One whose plugin didn't answer is asked again after a while, not
        // only when its kept connection is replaced (issue 2948).
        let named = try XCTUnwrap(appState.keptDashboardJSONReader)
        appState.combinedDashboardNameReads[mac.id] = nil
        appState.combinedDashboardPluginCapabilities[mac.id] = nil
        appState.keptDashboardJSONReader = { bridge, path in
            guard path == NotifierPluginStatus.path else { return try await named(bridge, path) }
            counts.reads.append(path)
            throw URLError(.timedOut)
        }
        func capabilityAsks() -> Int { counts.reads.filter { $0 == NotifierPluginStatus.path }.count }
        let asksBefore = capabilityAsks()
        let retry = AppState.combinedDashboardNameRetryInterval
        let firstPass = Date()
        await appState.readOtherCombinedDashboardsNeedsYou()
        XCTAssertEqual(capabilityAsks(), asksBefore + 1)
        // Its wait runs from when the attempt was made.
        let firstRetryAt = try XCTUnwrap(appState.combinedDashboardNameReads[mac.id]?.retryAt)
        XCTAssertGreaterThanOrEqual(firstRetryAt, firstPass.addingTimeInterval(retry))
        XCTAssertLessThanOrEqual(firstRetryAt, Date().addingTimeInterval(retry))
        await appState.readOtherCombinedDashboardsNeedsYou()
        XCTAssertEqual(capabilityAsks(), asksBefore + 1, "not asked again on the next poll")
        XCTAssertEqual(appState.combinedDashboardNameReads[mac.id]?.retryAt, firstRetryAt, "a poll that doesn't ask leaves the wait")
        // A second attempt that fails too waits from its own time, not the first's.
        let secondPass = Date().addingTimeInterval(retry + 1)
        await appState.readOtherCombinedDashboardsNeedsYou(now: secondPass)
        XCTAssertEqual(capabilityAsks(), asksBefore + 2, "asked again once the wait passed")
        let secondRetryAt = try XCTUnwrap(appState.combinedDashboardNameReads[mac.id]?.retryAt)
        XCTAssertGreaterThanOrEqual(secondRetryAt, secondPass.addingTimeInterval(retry), "each attempt sets its own wait")
        await appState.readOtherCombinedDashboardsNeedsYou(now: secondPass.addingTimeInterval(retry / 2))
        XCTAssertEqual(capabilityAsks(), asksBefore + 2, "the second wait hasn't passed")
        appState.keptDashboardJSONReader = named
        await appState.readOtherCombinedDashboardsNeedsYou(now: secondPass.addingTimeInterval(retry + 60))
        XCTAssertEqual(capabilityAsks(), asksBefore + 3, "asked again once the second wait passed")
        XCTAssertNotNil(appState.combinedDashboardNameReads[mac.id])
        XCTAssertNil(appState.combinedDashboardNameReads[mac.id]?.retryAt, "answered: asked no more on this connection")
        await appState.readOtherCombinedDashboardsNeedsYou(now: secondPass.addingTimeInterval(4 * retry))
        XCTAssertEqual(capabilityAsks(), asksBefore + 3)
        // Every few minutes they're read again: a profile deleted there
        // takes its rows with it.
        let read = try XCTUnwrap(appState.keptDashboardProfiles[mac.id])
        appState.keptDashboardProfiles[mac.id] = (read.bridge, read.profiles, .distantPast)
        let reader = try XCTUnwrap(appState.keptDashboardJSONReader)
        appState.keptDashboardJSONReader = { bridge, path in
            if path == "/api/profiles" { return ["profiles": ["default"]] }
            return try await reader(bridge, path)
        }
        await appState.readOtherCombinedDashboardsNeedsYou()
        XCTAssertNil(appState.needsYou.otherDashboards[mac.id], "atlas is gone there, and its wait with it")
        XCTAssertEqual(appState.keptDashboardProfiles[mac.id]?.profiles, ["default"])
        // A read again that fails keeps the last list, and its rows.
        appState.keptDashboardJSONReader = { bridge, path in
            if path == "/api/profiles" { throw URLError(.timedOut) }
            return try await reader(bridge, path)
        }
        appState.keptDashboardProfiles[mac.id] = (read.bridge, ["default"], .distantPast)
        await appState.readOtherCombinedDashboardsNeedsYou()
        XCTAssertEqual(appState.keptDashboardProfiles[mac.id]?.profiles, ["default"], "a failed read again keeps the last list")
        appState.keptDashboardJSONReader = reader
        appState.keptDashboardProfiles[mac.id] = (read.bridge, read.profiles, Date())
        await appState.readOtherCombinedDashboardsNeedsYou()
        XCTAssertEqual(appState.needsYou.otherDashboards[mac.id]?.first?.id, item.id)
        // A read again that fails while atlas still has its wait: atlas is
        // read on the last list, and its row stays.
        appState.keptDashboardProfiles[mac.id] = (read.bridge, read.profiles, .distantPast)
        appState.keptDashboardJSONReader = { bridge, path in
            if path == "/api/profiles" { throw URLError(.timedOut) }
            return try await reader(bridge, path)
        }
        let readsBefore = counts.reads.count
        await appState.readOtherCombinedDashboardsNeedsYou()
        XCTAssertTrue(counts.reads[readsBefore...].contains { $0.contains("profile=atlas") }, "atlas read on the last list")
        XCTAssertEqual(appState.needsYou.otherDashboards[mac.id]?.first?.id, item.id, "its row stays")
        // Kept anew while a read that then fails was out: the list that
        // switch seeded wins over the one the read started from (#3143).
        let keptBefore = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        appState.keptDashboardJSONReader = { bridge, path in
            guard path == "/api/profiles" else { return try await reader(bridge, path) }
            await MainActor.run {
                appState.keptDashboardRuntimes[mac.id] = KeptDashboardRuntime(
                    client: keptBefore.client, bridge: keptBefore.bridge, connection: keptBefore.connection,
                    keptAt: keptBefore.keptAt.addingTimeInterval(1), runtime: keptBefore.runtime
                )
                appState.keptDashboardProfiles[mac.id] = (read.bridge, ["default", "atlas", "seeded"], Date())
            }
            throw URLError(.timedOut)
        }
        let afterKeptAnew = await appState.keptDashboardProfileNames(mac.id, keptBefore, fresh: true)
        XCTAssertEqual(afterKeptAnew, ["default", "atlas", "seeded"], "the seeded list, not the last one")
        appState.keptDashboardRuntimes[mac.id] = keptBefore
        appState.keptDashboardProfiles[mac.id] = (read.bridge, read.profiles, Date())
        appState.keptDashboardJSONReader = reader

        // A room wait whose read was out while the two dashboards turned
        // out one Hermes, or two: whether it's the open room's is asked once
        // the read is back (issue 2764, DeepSeek on #2756).
        final class Paused {
            var holds = false
            var waiting: CheckedContinuation<Void, Never>?
            var roomWaits: [[String: Any]] = []
        }
        let paused = Paused()
        appState.keptDashboardJSONReader = { bridge, path in
            guard path.contains(NeedsYouStore.path), path.contains("profile=atlas") else { return try await reader(bridge, path) }
            if paused.holds {
                paused.holds = false
                await withCheckedContinuation { paused.waiting = $0 }
            }
            let listed = try await reader(bridge, path)["waiting"] as? [[String: Any]] ?? []
            return ["waiting": listed + paused.roomWaits]
        }
        let room = GroupRoom(
            roomID: "room-1", name: "Planning", members: [],
            authorityGatewayID: "gw-a", authorityEpoch: 1, revision: 1,
            createdAt: 0, updatedAt: 0, disbandedAt: nil, latestSeq: 0
        )
        appState.setActiveRoomSurfaceForTesting(AppState.GroupRoomSurface(dashboardID: vps.id, room: room))
        let ownSessions = appState.sessions
        let shared = session("shared-1")
        func readPaused(_ waitID: String, meanwhile: @escaping @MainActor () -> Void) async {
            paused.roomWaits = [["id": waitID, "kind": "approval", "session_ids": ["room-s"], "room": "room-1", "at": 2_000]]
            paused.holds = true
            let pass = Task { @MainActor in await appState.readOtherCombinedDashboardsNeedsYou() }
            await waitUntil { paused.waiting != nil }
            guard let waiting = paused.waiting else {
                // Never reached the pause: nothing would resume it.
                paused.holds = false
                XCTFail("atlas's read never reached the pause")
                await pass.value
                return
            }
            meanwhile()
            waiting.resume()
            paused.waiting = nil
            await pass.value
        }
        // One Hermes by the time it's back: the open room's, no banner.
        await readPaused("wr1") {
            appState.sessions = ownSessions + [shared]
            appState.combinedDashboardChats[mac.id] = CombinedDashboardChats(
                bridge: ObjectIdentifier(kept.bridge), profiles: ["default", "atlas"], sessions: [shared], at: Date()
            )
        }
        XCTAssertNotNil(appState.combinedHermesGroups[vps.id])
        // One reading for both: each reading numbers the Hermes anew.
        do {
            let groups = appState.combinedHermesGroups
            XCTAssertEqual(groups[mac.id], groups[vps.id])
        }
        XCTAssertTrue(appState.needsYou.otherDashboards[mac.id]?.contains { $0.waitID == "wr1" } == true)
        XCTAssertNil(appState.needsYou.banner, "the same Hermes' room on screen")
        // Two by the time it's back: another Hermes' room with the same id
        // banners.
        await readPaused("wr2") {
            appState.sessions = ownSessions
            appState.combinedDashboardChats[mac.id] = nil
        }
        XCTAssertEqual(appState.needsYou.banner?.waitID, "wr2", "another Hermes' room under the same id")
        if let banner = appState.needsYou.banner { appState.needsYou.dismissBanner(banner) }
        appState.setActiveRoomSurfaceForTesting(nil)
        appState.keptDashboardJSONReader = reader

        appState.openNeedsYou(item)
        await waitUntil { appState.activeDashboardID == mac.id && appState.client === outgoing }
        XCTAssertEqual(appState.activeDashboardID, mac.id)
        XCTAssertTrue(appState.client === outgoing, "opened through the kept connection")
        XCTAssertEqual(counts.mints, 0, "no sign-in")
        XCTAssertNil(appState.needsYou.otherDashboards[mac.id], "on screen, its waits are read as this dashboard's")
    }

    /// The Chats list shows a kept combined dashboard's newest chats, read
    /// through its kept connection, badged, with no actions of their own;
    /// a tap opens through that dashboard (all-live stage 4b).
    /// A combined dashboard just switched to: its bots keep the color they
    /// wore on the grid as another dashboard's until this one's profiles
    /// and pictures give it again, never the name's stand-in for a moment
    /// (Eric, 2026-11-16). A seed keeps a color it gave before and can't
    /// give yet.
    func testABotKeepsItsColorThroughASwitch() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, mac, _, outgoing, _) = try await combinedDashboards(operations: operations)
        let raiden = BotProfile(name: "raiden", botTitle: nil, displayName: "Raiden", profileDescription: "", model: nil,
                                provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false,
                                appearanceColor: nil, canonicalSession: nil, lastActive: nil)
        let violet = ProfileGlowRGB(red: 0.5, green: 0.2, blue: 0.9)
        let standIn = AppState.botColor(raiden, glow: nil)
        XCTAssertNil(appState.profileGlowColors()["raiden"], "this dashboard's pictures aren't in yet")
        XCTAssertEqual(appState.botColor(raiden), standIn)
        appState.combinedDashboardBots[mac.id] = CombinedDashboardBots(
            client: ObjectIdentifier(outgoing), bots: [raiden], avatars: [:], at: Date(), glows: ["raiden": violet]
        )
        XCTAssertEqual(appState.botColor(raiden), violet.color, "the color it wore as another dashboard's")
        // Once this dashboard's profiles are in, its own colors stand.
        appState.profiles = ["default", "raiden"]
        XCTAssertEqual(appState.botColor(raiden), AppState.botColor(raiden, glow: appState.profileGlowColors()["raiden"]))

        appState.seedCombinedDashboardBots(mac.id, from: [raiden], client: outgoing, glows: [:])
        XCTAssertEqual(appState.combinedDashboardBots[mac.id]?.glows["raiden"], violet, "kept, not the stand-in")
    }

    /// A bot's work shown from the phone's copy while Hermes is asked
    /// again is marked so (its counts may be old): Bots Home's finish
    /// ripple doesn't play for the read that follows (Eric, 2026-11-16: a
    /// far bot's open flashed another bot's ring). A read's own isn't.
    func testABotsWorkShownFromThePhonesCopyIsMarkedKept() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, _, _, _, _) = try await combinedDashboards(operations: operations)
        appState.notifierPlugin = NotifierPluginStatus(state: .reported(
            version: NotifierPluginStatus.recommendedVersion, capabilities: [BotWorkstreamsClient.capability]))
        let answer: [String: Any] = [
            "ok": true, "policy": "strict", "bot": "Atlas", "bot_chat": "botchat",
            "counts": ["working": 0, "needs_you": 0, "ready": 2, "waiting": 0], "work": [[String: Any]](),
        ]
        let read = try XCTUnwrap(BotWorkSnapshot(response: answer, profile: "atlas"))
        XCTAssertFalse(read.isKept)
        _ = try await appState.screenAnswers(profile: "atlas").keep(BotWorkstreamsClient.keptRoute, false) { answer }

        // Hermes can't be asked here: the strip keeps the phone's copy.
        await appState.refreshBotWork(profile: "atlas")
        let shown = try XCTUnwrap(appState.botWork.snapshot("atlas"))
        XCTAssertEqual(shown.readyCount, 2)
        XCTAssertTrue(shown.isKept, "from the phone's copy")
    }

    /// Artifacts lists every combined dashboard's, All on or off (Eric,
    /// 2026-11-16): each profile of a kept dashboard, read through its kept
    /// connection, its rows named by that dashboard and apart from this
    /// one's of the same path, its files read there too.
    func testArtifactsListAKeptDashboardsArtifactsThroughIt() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        appState.combinedDashboardChats[mac.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(kept.bridge), profiles: ["default", "atlas"], sessions: [], at: Date()
        )
        // All off, the other dashboard is listed all the same.
        XCTAssertFalse(appState.isAllProfilesChatsOn)
        let far = appState.artifactSources(for: .profile).filter { $0.dashboardID == mac.id }
        XCTAssertEqual(far.map(\.profile), ["default", "atlas"])
        XCTAssertEqual(far.map(\.label), ["Mac", "Mac · atlas"])
        // New Bot on that dashboard checks the name against its profiles.
        XCTAssertTrue(appState.newBotSlug(for: "Atlas", on: mac.id).isTaken)
        XCTAssertFalse(appState.newBotSlug(for: "Zephyr", on: mac.id).isTaken)
        // One Hermes saved twice (a chat both list): the copy keeps only
        // the profile this dashboard doesn't read (#2754 review).
        appState.sessions = [session("shared-1")]
        appState.combinedDashboardChats[mac.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(kept.bridge), profiles: ["default", "atlas"], sessions: [session("shared-1")], at: Date()
        )
        XCTAssertEqual(appState.artifactSources(for: .profile).filter { $0.dashboardID == mac.id }.map(\.profile), ["atlas"])
        appState.sessions = []
        appState.combinedDashboardChats[mac.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(kept.bridge), profiles: ["default", "atlas"], sessions: [], at: Date()
        )

        final class Paths { var read: [String] = [] }
        let paths = Paths()
        appState.keptDashboardJSONReader = { bridge, path in
            XCTAssertTrue(bridge === kept.bridge, "read through the kept connection")
            paths.read.append(path)
            return ["ok": true, "items": [[
                "kind": "image", "source": "written", "name": "chart.png", "path": "/tmp/chart.png",
                "session_id": "atlas-1", "message_id": 4, "timestamp": 1_000,
            ]]]
        }
        let source = try XCTUnwrap(far.last)
        let page = try await appState.artifactsClient(for: source).page(source)
        XCTAssertTrue(paths.read.first?.contains("profile=atlas") == true)
        let row = try XCTUnwrap(ArtifactFeed(sources: [source], pages: [page]).items.first)
        XCTAssertEqual(row.dashboardID, mac.id)
        XCTAssertEqual(row.otherProfile, "atlas")
        XCTAssertEqual(row.otherProfileLabel, "Mac · atlas")
        XCTAssertNotEqual(row.id, "/tmp/chart.png", "apart from this dashboard's file of the same path")
        // Its files are read through the kept connection, as that profile.
        let resolver = appState.keptGatewayMediaResolver(dashboardID: mac.id, profile: "atlas")
        XCTAssertTrue(resolver.connectedDashboardBridge === kept.bridge)
        XCTAssertEqual(resolver.profile, "atlas")

        // Let go, it lists and reads nothing more.
        appState.dropKeptDashboardRuntime(mac.id)
        XCTAssertTrue(appState.artifactSources(for: .profile).allSatisfy { $0.dashboardID == nil })
        XCTAssertNil(resolver.connectedDashboardBridge)
        do {
            _ = try await appState.artifactsClient(for: source).page(source)
            XCTFail("no kept connection to read through")
        } catch {}
    }

    /// Guest access stage 2 (#5002 review): another combined dashboard's
    /// Private guest chats stay out of the merged list, as the screen's own do.
    func testAnotherDashboardsPrivateGuestChatsStayOutOfTheMergedList() async throws {
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: switchLifecycleOperations(workCatalog: []) { _ in [] })
        await appState.switchDashboard(to: vps.id)
        XCTAssertNotNil(appState.keptDashboardRuntimes[mac.id])
        appState.keptDashboardJSONReader = { _, path in
            if path == "/api/profiles" { return ["profiles": ["default"]] }
            if path == GuestsClient.path { return ["guests": [], "private_sessions": ["mac-mei"]] }
            guard path.contains("/api/profiles/sessions"), !path.contains("source=cron") else { return ["sessions": []] }
            return ["sessions": [
                ["id": "mac-mei", "title": "Mei's", "message_count": 1, "profile": "default", "last_active": 2_000],
                ["id": "mac-new", "title": "Made there", "message_count": 1, "profile": "default", "last_active": 1_000],
            ]]
        }
        await appState.readOtherCombinedDashboardsChats()
        XCTAssertEqual(appState.otherCombinedDashboardsChats(excluding: []).map(\.id), ["mac-new"])
        XCTAssertEqual(appState.guestPrivateSessions[mac.id], ["mac-mei"])
        // Kept without it, so the widgets, Spotlight, Siri and the inbox never see it either.
        XCTAssertEqual(appState.combinedDashboardChats[mac.id]?.sessions.map(\.id), ["mac-new"])
    }

    /// A guest renamed on another combined dashboard shows the new name at
    /// the guests' own 10 s, not once its chats' minute is over (issue 5555).
    func testAnotherDashboardsGuestNamesDontWaitForItsChats() async throws {
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: switchLifecycleOperations(workCatalog: []) { _ in [] })
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        final class Host { var name = "Mei"; var hidden: [String] = []; var guestReads = 0; var chatReads = 0 }
        let host = Host()
        appState.keptDashboardJSONReader = { _, path in
            if path == "/api/profiles" { return ["profiles": ["default"]] }
            if path == GuestsClient.path {
                host.guestReads += 1
                return ["guests": [], "private_sessions": host.hidden,
                        "shared_sessions": [["id": "mac-shared", "bot": "default", "guest": "g_mei", "name": host.name]]]
            }
            guard path.contains("/api/profiles/sessions"), !path.contains("source=cron") else { return ["sessions": []] }
            host.chatReads += 1
            return ["sessions": [["id": "mac-shared", "title": "Shared", "message_count": 1, "profile": "default", "last_active": 1_000]]]
        }
        let start = Date()
        await appState.readOtherCombinedDashboardsChats(now: start)
        XCTAssertEqual(appState.guestChatStarters[mac.id]?["mac-shared"]?.name, "Mei")
        appState.combinedDashboardPluginCapabilities[mac.id] = try XCTUnwrap(KeptPluginReport(
            bridge: ObjectIdentifier(kept.bridge),
            response: ["ok": true, "version": "0.340.0", "loaded_version": "0.340.0", "capabilities": [GuestsClient.capability]]
        ))
        host.name = "Mei Lin"
        let chats = host.chatReads, guests = host.guestReads
        await appState.readOtherCombinedDashboardsChats(now: start.addingTimeInterval(5))
        XCTAssertEqual(host.guestReads, guests)
        await appState.readOtherCombinedDashboardsChats(now: start.addingTimeInterval(12))
        XCTAssertEqual(appState.guestChatStarters[mac.id]?["mac-shared"]?.name, "Mei Lin")
        XCTAssertEqual(host.guestReads, guests + 1)
        XCTAssertEqual(host.chatReads, chats, "its chats stand for their minute")
        // Its plugin's report lost: its guests were read before, so they're read again. One that's Private leaves
        // the kept list too, which the widgets and CarPlay read.
        appState.combinedDashboardPluginCapabilities[mac.id] = nil
        host.hidden = ["mac-shared"]
        XCTAssertEqual(appState.combinedDashboardChats[mac.id]?.sessions.count, 1)
        await appState.readOtherCombinedDashboardsChats(now: start.addingTimeInterval(24))
        XCTAssertEqual(appState.combinedDashboardChats[mac.id]?.sessions.count, 0)
        XCTAssertEqual(host.chatReads, chats)
    }

    /// Another combined dashboard's workstreams stay out of the merged list
    /// too, as the screen's own do: Hermes hides an open one and lists a
    /// finished one put away.
    func testAnotherDashboardsWorkstreamsStayOutOfTheMergedList() async throws {
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: switchLifecycleOperations(workCatalog: []) { _ in [] })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FarWorkWidgets.\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let widgets = WidgetSnapshotStore(directory: root)
        appState.widgetSnapshotStoreOverride = widgets
        appState.widgetSnapshotReloadOverride = {}
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        final class Counts { var workReads = 0 }
        let counts = Counts()
        func work(_ chats: [String]) -> [String: Any] {
            ["ok": true, "policy": "strict", "bot": "Atlas", "bot_chat": "botchat",
             "counts": ["working": 0, "needs_you": 0, "ready": 0, "waiting": 0],
             "workstream_sessions": chats, "work": [[String: Any]]()]
        }
        appState.keptDashboardJSONReader = { _, path in
            if path == "/api/profiles" { return ["profiles": ["atlas"]] }
            if path == NotifierPluginStatus.path { return ["ok": true, "capabilities": [BotWorkstreamsClient.capability]] }
            if path.contains(BotWorkstreamsClient.path) {
                counts.workReads += 1
                return work(["mac-w1"])
            }
            guard path.contains("/api/profiles/sessions"), !path.contains("source=cron") else { return ["sessions": []] }
            return ["sessions": [
                ["id": "mac-w1", "title": "Login bug · 6e69f0b9322f", "message_count": 3, "profile": "atlas", "last_active": 3_000],
                ["id": "mac-w2", "title": "Old job · 91065264efe7", "message_count": 3, "profile": "atlas", "last_active": 2_000],
                ["id": "mac-new", "title": "Made there", "message_count": 1, "profile": "atlas", "last_active": 1_000],
            ]]
        }
        appState.keptDashboardBotRosterReader = { _ in
            BotRosterSnapshot(bots: [
                BotProfile(name: "Atlas", botTitle: nil, displayName: "Atlas", profileDescription: "", model: nil,
                           provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false,
                           appearanceColor: nil, canonicalSession: nil, lastActive: nil),
            ], supportsBotProtocol: true)
        }
        appState.combinedDashboardPluginCapabilities[mac.id] = nil
        appState.combinedDashboardBotWork[mac.id] = nil
        await appState.readOtherCombinedDashboardsChats(force: true)
        XCTAssertEqual(appState.otherCombinedDashboardsChats(excluding: []).map(\.id), ["mac-w1", "mac-w2", "mac-new"],
                       "its bot's work isn't read yet")
        func offered() -> Set<String>? {
            widgets.read()?.workspaces.first { $0.id.dashboardID == mac.id && $0.id.profile == "atlas" }
                .map { Set($0.choices.map(\.reference.sessionID)) }
        }
        XCTAssertEqual(offered(), ["mac-w1", "mac-w2", "mac-new"])

        // Its bots' work is read as their roster lands, Bots Home shown or
        // not, and once.
        await appState.readOtherCombinedDashboardsBots(force: true)
        try await waitUntilOrFail("its bot's work") { appState.combinedDashboardBotWork[mac.id]?["atlas"] != nil }
        XCTAssertEqual(appState.otherCombinedDashboardsChats(excluding: []).map(\.id), ["mac-w2", "mac-new"])
        XCTAssertEqual(appState.combinedDashboardChats[mac.id]?.sessions.count, 3, "kept, so a link to it still opens it")
        // The widgets were published with the roster, before that read ended.
        try await waitUntilOrFail("the widgets without it") { offered() == ["mac-w2", "mac-new"] }
        await appState.readOtherCombinedDashboardsBots(force: true)
        XCTAssertEqual(counts.workReads, 1)

        // What a search or an open chat read on its own runtime counts too.
        kept.runtime.botWork.set(try XCTUnwrap(BotWorkSnapshot(response: work(["mac-w1", "mac-w2"]), profile: "atlas")))
        XCTAssertEqual(appState.otherCombinedDashboardsChats(excluding: []).map(\.id), ["mac-new"])
    }

    func testKeptDashboardPrivacyLoadOnlyYieldsToANewerSuccess() async throws {
        for newerSucceeds in [true, false] {
            let (state, mac, vps, _, _) = try await combinedDashboards(operations: switchLifecycleOperations(workCatalog: []) { _ in [] })
            await state.switchDashboard(to: vps.id)
            state.keptDashboardJSONReader = { [weak state] _, path in
                if path == "/api/profiles" { return ["profiles": ["default"]] }
                if path == GuestsClient.path, let state {
                    let next = (state.guestPrivateReadGeneration[mac.id] ?? 0) + 1
                    state.guestPrivateReadGeneration[mac.id] = next
                    if newerSucceeds {
                        state.applyGuestPrivateSessions(["new"], dashboard: mac.id, generation: next)
                    }
                    return ["guests": [], "private_sessions": ["old"]]
                }
                return ["sessions": []]
            }
            await state.readOtherCombinedDashboardsChats()
            XCTAssertEqual(state.guestPrivateSessions[mac.id], [newerSucceeds ? "new" : "old"])
        }
    }

    func testAKeptDashboardsChatsChangeReadsItsChatsAtOnce() async throws {
        final class Reads { var paths: [String] = [] }
        let reads = Reads()
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: switchLifecycleOperations(workCatalog: []) { _ in [] })
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        appState.keptDashboardChatsChangeWait = .zero
        appState.keptDashboardJSONReader = { _, path in
            if path == "/api/profiles" { return ["profiles": ["default"]] }
            guard path.contains("/api/profiles/sessions"), !path.contains("source=cron") else { return ["sessions": []] }
            reads.paths.append(path)
            return ["sessions": [
                ["id": "mac-new", "title": "Made there", "message_count": 1, "profile": "default", "last_active": 2_000],
            ]]
        }
        await appState.readOtherCombinedDashboardsChats()
        XCTAssertEqual(reads.paths.count, 1)

        // A chat made on its Hermes: its own sessions.changed reads its
        // chats now, inside the minute the poll would wait.
        kept.client.onEvent?(.sessionsChanged)
        kept.client.onEvent?(.sessionsChanged)
        let read = try XCTUnwrap(appState.keptDashboardChatsChangeReads[mac.id], "a read on its way")
        await read.value
        XCTAssertEqual(reads.paths.count, 2, "a burst is one read")
        XCTAssertNil(appState.keptDashboardChatsChangeReads[mac.id])
        XCTAssertEqual(appState.otherCombinedDashboardsChats(excluding: []).map(\.id), ["mac-new"])
        // Never the screen's: its list and its catalog stay as they were.
        XCTAssertFalse(appState.sessions.contains { $0.id == "mac-new" })

        // Taken up, the switch back's sync reads it; a change noted before
        // goes with the kept connection.
        appState.keptDashboardChatsChangeWait = .seconds(60)
        kept.client.onEvent?(.sessionsChanged)
        let waiting = try XCTUnwrap(appState.keptDashboardChatsChangeReads[mac.id])
        await appState.switchDashboard(to: mac.id)
        XCTAssertNil(appState.keptDashboardChatsChangeReads[mac.id])
        XCTAssertTrue(waiting.isCancelled)

        // Kept again and let go, nothing waits on it either.
        await appState.switchDashboard(to: vps.id)
        let keptAgain = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        keptAgain.client.onEvent?(.sessionsChanged)
        let dropped = try XCTUnwrap(appState.keptDashboardChatsChangeReads[mac.id])
        appState.dropKeptDashboardRuntime(mac.id, keepingLists: true)
        XCTAssertNil(appState.keptDashboardChatsChangeReads[mac.id])
        XCTAssertTrue(dropped.isCancelled)
    }

    /// The other dashboards' kept chat reads reach the widgets' snapshot
    /// (#3027, issue 3034): a far profile's workspace appears after a read,
    /// leaves once its Hermes no longer lists the profile, and stays while
    /// the profile list can't be read; a profile whose chats couldn't be
    /// read, with none read before, keeps what the widgets stored.
    func testKeptChatReadsPublishAndPruneAFarProfilesWidgetWorkspace() async throws {
        final class Hermes { var profiles: [String]? = ["default", "atlas"]; var atlasFails = false; var allFail = false }
        let hermes = Hermes()
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: switchLifecycleOperations(workCatalog: []) { _ in [] })
        await appState.switchDashboard(to: vps.id)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("KeptWidgets.\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let store = WidgetSnapshotStore(directory: root)
        appState.widgetSnapshotStoreOverride = store
        appState.widgetSnapshotReloadOverride = {}
        appState.keptDashboardJSONReader = { _, path in
            if path == "/api/profiles" {
                guard let profiles = hermes.profiles else { throw URLError(.timedOut) }
                return ["profiles": profiles]
            }
            guard path.contains("/api/profiles/sessions"), !path.contains("source=cron") else { return ["sessions": []] }
            let profile = path.contains("profile=atlas") ? "atlas" : "default"
            if hermes.allFail || (profile == "atlas" && hermes.atlasFails) { throw URLError(.timedOut) }
            return ["sessions": [
                ["id": "\(profile)-1", "title": "Chat", "message_count": 1, "profile": profile, "last_active": 2_000],
            ]]
        }
        func farWorkspaces() -> [String: WidgetWorkspaceSnapshot] {
            Dictionary((store.read()?.workspaces ?? []).filter { $0.id.dashboardID == mac.id }.map { ($0.id.profile, $0) },
                       uniquingKeysWith: { first, _ in first })
        }

        await appState.readOtherCombinedDashboardsChats()
        XCTAssertEqual(Set(farWorkspaces().keys), ["default", "atlas"], "both profiles' chats reach the widgets")
        let atlas = try XCTUnwrap(farWorkspaces()["atlas"])
        XCTAssertEqual(atlas.choices.map(\.reference.sessionID), ["atlas-1"])

        // The profile list can't be read: the last one stands, nothing goes.
        hermes.profiles = nil
        appState.keptDashboardProfiles[mac.id]?.at = .distantPast
        await appState.readOtherCombinedDashboardsChats(force: true)
        XCTAssertEqual(Set(farWorkspaces().keys), ["default", "atlas"], "a failed profile list prunes nothing")

        // Atlas deleted there: its workspace leaves with it.
        hermes.profiles = ["default"]
        appState.keptDashboardProfiles[mac.id]?.at = .distantPast
        await appState.readOtherCombinedDashboardsChats(force: true)
        XCTAssertEqual(Set(farWorkspaces().keys), ["default"], "a profile its Hermes no longer lists leaves")

        // The kept list dropped it too, so a later publish doesn't bring it
        // back (#3117 review).
        XCTAssertEqual(appState.combinedDashboardChats[mac.id]?.profiles, ["default"])
        XCTAssertFalse(appState.combinedDashboardChats[mac.id]?.sessions.contains { $0.profile == "atlas" } ?? true)

        // Back again, but its chats can't be read and none were read since
        // it was listed again: what the widgets stored for it stands.
        let stored = try XCTUnwrap(store.read())
        try WidgetSnapshotPublisher(store: store, reload: {}).publish(others: [atlas], over: stored, language: stored.appLanguage)
        hermes.profiles = ["default", "atlas"]
        hermes.atlasFails = true
        appState.keptDashboardProfiles[mac.id]?.at = .distantPast
        await appState.readOtherCombinedDashboardsChats(force: true)
        XCTAssertEqual(farWorkspaces()["atlas"], atlas, "an unread profile keeps what was stored, not an empty list")
        XCTAssertEqual(appState.combinedDashboardChats[mac.id]?.unreadProfiles, ["atlas"])

        // Atlas deleted again while no chat read answers at all: the pass
        // narrows the kept list and publishes, so its workspace leaves now
        // rather than at a later successful read (#3133 review).
        hermes.profiles = ["default"]
        hermes.allFail = true
        appState.keptDashboardProfiles[mac.id]?.at = .distantPast
        await appState.readOtherCombinedDashboardsChats(force: true)
        XCTAssertEqual(appState.combinedDashboardChats[mac.id]?.profiles, ["default"])
        XCTAssertEqual(Set(farWorkspaces().keys), ["default"], "a narrowed pass with no answers still publishes")
    }

    /// A pass whose chat reads all fail still narrows the kept list to the
    /// profiles its Hermes lists now, so a later publish can't bring a
    /// deleted profile back into the widgets, and reads anew (#3117 review).
    func testKeptChatsNarrowToTheListedProfilesWhenNoReadAnswers() {
        let last = CombinedDashboardChats(
            bridge: ObjectIdentifier(NSObject()), profiles: ["default", "atlas"],
            sessions: [session("d-1"), session("a-1", profile: "atlas")], at: Date(),
            unreadProfiles: ["atlas"]
        )
        let narrowedAt = Date()
        let kept = AppState.combinedChats(last, keepingProfiles: ["default", "coder"], unread: ["coder"], at: narrowedAt)
        XCTAssertEqual(kept.profiles, ["default", "coder"])
        XCTAssertEqual(kept.sessions.map(\.id), ["d-1"], "the deleted profile's rows go")
        XCTAssertEqual(kept.unreadProfiles, ["coder"], "its unread mark goes, the new one's comes")
        XCTAssertEqual(kept.at, .distantPast, "read anew on the next pass")
        XCTAssertEqual(kept.bridge, last.bridge)
        // A pass started before it is stale against it, as against a switch's seed.
        XCTAssertEqual(kept.seededAt, narrowedAt, "an older pass can't bring the old list back")
    }

    /// Another combined dashboard's Chats row opens in place (no-switch
    /// stage 2): no switch, the chat read and sent through that dashboard's
    /// kept connection on its own runtime, the dashboard on screen's
    /// events and selection left alone.
    /// A far chat's title menu reads its row from its own dashboard's
    /// list, not the screen's row under the same id, and names that
    /// dashboard so its Rename and Delete run there.
    func testAFarChatsTitleMenuReadsItsOwnDashboardsRow() async throws {
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.openSession = { _, sessionID, _ in
            SessionResumeResult(
                sessionId: sessionID,
                messages: [ChatMessage(id: "far-1", role: .assistant, content: "From the Mac", timestamp: "ts-f1")],
                snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
            )
        }
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        var row = SessionSummary(id: "mac-1", alternateIds: [], title: "Release prep", model: "Hermes", updatedLabel: "now",
                                 profile: "default", source: .chat, isActive: false, isArchived: false, lineageRootId: nil)
        row.combinedDashboardID = mac.id
        appState.combinedDashboardChats[mac.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(kept.bridge), profiles: ["default"], sessions: [row], at: Date()
        )
        appState.openCombinedChat(row, in: mac.id)
        await waitUntil { appState.activeSessionId == "mac-1" && appState.messages.contains { $0.id == "far-1" } }
        // The screen's own chat under the same id.
        appState.sessions = [SessionSummary(id: "mac-1", alternateIds: [], title: "VPS notes", model: "Hermes", updatedLabel: "now",
                                            profile: "default", source: .chat, isActive: false, isArchived: false, lineageRootId: nil)]

        let menuRow = try XCTUnwrap(appState.chatOnScreenSessionSummary)
        XCTAssertEqual(menuRow.title, "Release prep")
        XCTAssertEqual(menuRow.combinedDashboardID, mac.id)
        XCTAssertEqual(appState.activeChatSessionSummary?.title, "VPS notes", "the screen's row stays the screen's")
        // The screen's cron run under the same id doesn't join the far
        // row's lookup, which would leave it ambiguous (#3141).
        appState.cronSessions = [SessionSummary(id: "mac-1", alternateIds: [], title: "Nightly run", model: "Hermes", updatedLabel: "now",
                                                profile: "default", source: .cron, isActive: false, isArchived: false, lineageRootId: nil)]
        XCTAssertEqual(appState.chatOnScreenSessionSummary?.title, "Release prep", "a cron run on the screen's dashboard isn't the far chat's")
        appState.act(onRuntime: kept.runtime) {
            let titles = appState.activeProfileSessions.map(\.title)
            XCTAssertTrue(titles.contains("Release prep"), "its scope reads its own rows")
            XCTAssertFalse(titles.contains("VPS notes"), "not the screen's cache")
        }
        // Nor do its ids grow through the screen's cron run: a run whose
        // stored id names another chat would make that chat the far row's.
        var run = SessionSummary(id: "mac-1", alternateIds: [], title: "Nightly run", model: "Hermes", updatedLabel: "now",
                                 profile: "default", source: .cron, isActive: false, isArchived: false, lineageRootId: nil)
        run.storedSessionId = "vps-stored"
        appState.cronSessions = [run]
        appState.act(onRuntime: kept.runtime) {
            XCTAssertFalse(appState.chatOwnSessionIDs(for: "mac-1", includingCronRuns: false).contains("vps-stored"))
        }
        XCTAssertTrue(appState.chatOwnSessionIDs(for: "mac-1").contains("vps-stored"), "the screen's own lookup keeps its cron runs")
    }

    /// A far chat's Artifacts, checklists and cards are its own
    /// dashboard's: its ids read on its runtime (not the screen's row under
    /// the same id), its artifacts read through that dashboard's kept
    /// connection, its ticks and taps sent there.
    func testAFarChatsArtifactsChecklistsAndCardsAreItsOwnDashboards() async throws {
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.openSession = { _, sessionID, _ in
            SessionResumeResult(
                sessionId: sessionID,
                messages: [ChatMessage(id: "far-1", role: .assistant, content: "From the Mac", timestamp: "ts-f1")],
                snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
            )
        }
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        var row = SessionSummary(id: "mac-1", alternateIds: [], title: "Release prep", model: "Hermes", updatedLabel: "now",
                                 profile: "default", source: .chat, isActive: false, isArchived: false, lineageRootId: nil)
        row.combinedDashboardID = mac.id
        appState.combinedDashboardChats[mac.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(kept.bridge), profiles: ["default"], sessions: [row], at: Date()
        )
        appState.openCombinedChat(row, in: mac.id)
        await waitUntil { appState.activeSessionId == "mac-1" && appState.messages.contains { $0.id == "far-1" } }
        // The screen's own chat under the same id, known by another id too.
        appState.sessions = [SessionSummary(id: "mac-1", alternateIds: ["vps-alias"], title: "VPS notes", model: "Hermes",
                                            updatedLabel: "now", profile: "default", source: .chat, isActive: false,
                                            isArchived: false, lineageRootId: nil)]

        let ids = appState.activeChatArtifactSessionIDs
        XCTAssertTrue(ids.contains("mac-1"))
        XCTAssertFalse(ids.contains("vps-alias"), "its ids are its own dashboard's, not the screen's row's")
        // A Cron run of the screen's under the same id, stored under another.
        var cronRun = SessionSummary(id: "mac-1", alternateIds: [], title: "Nightly", model: "Hermes", updatedLabel: "now",
                                     profile: "default", source: .chat, isActive: false, isArchived: false, lineageRootId: nil)
        cronRun.storedSessionId = "vps-cron-stored"
        appState.cronSessions = [cronRun]
        XCTAssertFalse(appState.activeChatArtifactSessionIDs.contains("vps-cron-stored"),
                       "the Cron rows are the screen's, never a far chat's ids")
        appState.cronSessions = []
        let far = try XCTUnwrap(appState.farChat)
        XCTAssertEqual(appState.artifactSources(for: .chat(ids, far: far)),
                       [ArtifactSource(profile: "default", sessionIDs: ids, dashboardID: mac.id)],
                       "its artifacts are read through its own dashboard's kept connection")
        XCTAssertEqual(appState.artifactSources(for: .chat(ids)).first?.dashboardID, nil, "a chat of the screen's reads here")
        let host = appState.artifactsHost(for: .chat(ids, far: far))
        XCTAssertEqual(host.isConnected, kept.runtime.isConnected, "its feed waits on its own dashboard's connection")
        XCTAssertEqual(host.plugin, kept.runtime.notifierPlugin, "and asks its own dashboard's plugin")
        XCTAssertFalse(appState.artifactsHostIsOnScreen(.chat(ids, far: far)), "so it offers no Saved: pins are the screen's dashboard's")
        XCTAssertTrue(appState.artifactsHostIsOnScreen(.chat(ids)))
        // Its Bot's Screen is its own dashboard's bot's, asked and driven
        // through that dashboard's kept connection.
        XCTAssertTrue(appState.botScreenIsFar(mac.id))
        XCTAssertFalse(appState.botScreenIsFar(nil))
        XCTAssertTrue(appState.botScreenClient(for: mac.id) === kept.runtime.client, "its screen is read on its own Hermes")
        XCTAssertTrue(appState.botScreenClient(for: nil) === appState.client)
        if kept.runtime.client != nil, appState.client != nil {
            XCTAssertFalse(appState.botScreenClient(for: mac.id) === appState.client, "not the screen's Hermes")
        }
        XCTAssertTrue(appState.botScreenSupport(for: mac.id) === appState.botScreenSupport(for: mac.id))
        XCTAssertFalse(appState.botScreenSupport(for: mac.id) === appState.botScreens, "what the screen's hosts said doesn't stand for its host")
        XCTAssertTrue(appState.botScreenSupport(for: nil) === appState.botScreens)
        XCTAssertNotEqual(BotScreenModel(profile: "default", client: nil, dashboardID: mac.id).stateKey,
                          BotScreenModel(profile: "default", client: nil).stateKey,
                          "its owed hand back is kept apart from the screen's same-named bot's")
        // Its bots are named as its own roster names them, read for Bots
        // Home or, before that, on its kept connection.
        let nahida = BotProfile(name: "nahida", botTitle: nil, displayName: "nahida", profileDescription: "", model: nil,
                                provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false,
                                appearanceColor: nil, canonicalSession: nil, lastActive: nil)
        let titled = BotProfile(name: "nahida", botTitle: "Lesser Lord", displayName: "nahida", profileDescription: "", model: nil,
                                provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false,
                                appearanceColor: nil, canonicalSession: nil, lastActive: nil)
        XCTAssertEqual(appState.farBotName("nahida", on: mac.id), "Nahida", "with no roster yet, its profile")
        kept.runtime.botRoster = [titled]
        XCTAssertEqual(appState.farBotName("nahida", on: mac.id), "Lesser Lord", "its kept connection's roster names it")
        appState.combinedDashboardBots[mac.id] = CombinedDashboardBots(client: ObjectIdentifier(kept.bridge), bots: [nahida],
                                                                      avatars: [:], at: Date())
        XCTAssertEqual(appState.farBotName("nahida", on: mac.id), "Nahida", "as its portrait in Bots Home names it")
        appState.combinedDashboardBots[mac.id] = nil
        // A far bot's display title differs from its profile key (key
        // "planner", title "Riri"): Sessions rows, sections and chips name it
        // Riri from that dashboard's own roster, while this dashboard's
        // profile of the same key stays named here.
        let riri = BotProfile(name: "planner", botTitle: "Riri", displayName: "planner", profileDescription: "",
                              model: nil, provider: nil, hasAvatar: false, isPinned: false,
                              isHiddenByMeta: false, appearanceColor: nil, canonicalSession: nil,
                              lastActive: nil)
        kept.runtime.botRoster = [riri]
        XCTAssertEqual(appState.sessionsBotName("planner", on: mac.id), "Riri",
                       "the Sessions list names a far bot by its title, not its profile key")
        XCTAssertEqual(appState.sessionsBotName("PLANNER", on: mac.id), "Riri",
                       "a chat row spelling the profile in another case finds the same roster bot")
        XCTAssertNotEqual(appState.sessionsBotName("planner", on: vps.id), "Riri",
                          "this dashboard's profile of the same key is not named by the far dashboard's roster")
        XCTAssertNotEqual(appState.sessionsBotName("planner", on: nil), "Riri")
        var farWait = NeedsYouItem(waitID: "w-riri", profile: "PLANNER", kind: .approval, sessionIDs: ["planner-1"])
        farWait.dashboardID = mac.id
        let count = appState.combinedDashboardBadge(mac.id)?.name ?? ""
        XCTAssertEqual(NeedsYouRow.whose(farWait, appState), "\(count) · Riri",
                       "a Needs you row on the far dashboard names its bot by the roster too")
        // A profile key renamed by Hermes (planner → riri): old session rows
        // still stamped with the previous key resolve to the renamed bot too.
        var renamed = BotProfile(name: "riri", botTitle: "Riri", displayName: "riri", profileDescription: "",
                                 model: nil, provider: nil, hasAvatar: false, isPinned: false,
                                 isHiddenByMeta: false, appearanceColor: nil, canonicalSession: nil,
                                 lastActive: nil)
        renamed.previousNames = ["planner"]
        kept.runtime.botRoster = [renamed]
        XCTAssertEqual(appState.sessionsBotName("planner", on: mac.id), "Riri",
                       "an old profile key in a far session row maps through previous_names")
        XCTAssertEqual(appState.sessionsBotName("PLANNER", on: mac.id), "Riri",
                       "including another case of the previous key")
        // The same renamed bot in both the Bots Home roster and the kept
        // runtime's roster counts once, not as two renamed bots.
        appState.combinedDashboardBots[mac.id] = CombinedDashboardBots(
            client: ObjectIdentifier(kept.bridge), bots: [renamed], avatars: [:], at: Date()
        )
        XCTAssertEqual(appState.sessionsBotName("planner", on: mac.id), "Riri",
                       "the same bot listed by both rosters is one renamed match")
        appState.combinedDashboardBots[mac.id] = nil
        kept.runtime.botRoster = [renamed]
        // An exact profile name beats a case-folded one, and a previous name
        // two bots share names neither.
        let lowerAtlas = BotProfile(name: "atlas", botTitle: "Atlas", displayName: "atlas", profileDescription: "",
                                    model: nil, provider: nil, hasAvatar: false, isPinned: false,
                                    isHiddenByMeta: false, appearanceColor: nil, canonicalSession: nil,
                                    lastActive: nil)
        let upperAtlas = BotProfile(name: "Atlas", botTitle: "Atlas Two", displayName: "Atlas", profileDescription: "",
                                    model: nil, provider: nil, hasAvatar: false, isPinned: false,
                                    isHiddenByMeta: false, appearanceColor: nil, canonicalSession: nil,
                                    lastActive: nil)
        kept.runtime.botRoster = [lowerAtlas, renamed, upperAtlas]
        XCTAssertEqual(appState.sessionsBotName("Atlas", on: mac.id), "Atlas Two",
                       "the exact name wins over another bot whose name differs only in case")
        kept.runtime.botRoster = [lowerAtlas, upperAtlas]
        XCTAssertEqual(appState.sessionsBotName("planner", on: mac.id), "Planner",
                       "a previous key no roster bot claims falls back to the capitalized key")
        var sharedA = renamed
        var sharedB = upperAtlas
        sharedA.previousNames = ["both"]
        sharedB.previousNames = ["both"]
        kept.runtime.botRoster = [sharedA, sharedB]
        XCTAssertEqual(appState.sessionsBotName("both", on: mac.id), "Both",
                       "a previous key two bots share names neither")
        kept.runtime.botRoster = []
        _ = appState.profileAppearanceStore.saveDefaultName("Mac main", dashboardID: mac.id)
        XCTAssertEqual(appState.farBotName("default", on: mac.id), "Mac main", "its main bot by its dashboard's saved name")
        // Its Folder tab is its own dashboard's folders, read through that
        // dashboard's kept connection as its profile there.
        XCTAssertEqual(appState.workspaceFarDashboardID(far), mac.id)
        XCTAssertNil(appState.workspaceFarDashboardID(nil))
        XCTAssertTrue(appState.workspaceBridge(farDashboard: mac.id) === kept.bridge, "its files are read on its own Hermes")
        XCTAssertEqual(appState.workspacePlugin(far), kept.runtime.notifierPlugin, "and its own dashboard's plugin is asked")
        XCTAssertEqual(appState.workspaceIsConnected(far), kept.runtime.isConnected)
        XCTAssertEqual(appState.workspaceProfile(far: far), "default")
        kept.runtime.runtime.cwd = "/mac/app"
        appState.runtime.cwd = "/vps/app"
        XCTAssertEqual(appState.chatWorkspaceFolder(far: far), "/mac/app", "its folder as its own dashboard has it")
        XCTAssertEqual(appState.workspaceRoots(includingChat: true, far: far).first?.path, "/mac/app")
        XCTAssertFalse(appState.workspaceRoots(includingChat: true, far: far).contains { $0.kind == .project },
                       "the projects are the bot on screen's")
        XCTAssertEqual(appState.absoluteWorkspacePath("docs/a.md", far: far), "/mac/app/docs/a.md", "a path its reply named is in its folder")
        XCTAssertEqual(appState.absoluteWorkspacePath("docs/a.md"), "/vps/app/docs/a.md")
        XCTAssertEqual(appState.projectFolderPickerRoot(far: far), "/mac/app")
        kept.runtime.runtime.cwd = ""
        XCTAssertEqual(appState.projectFolderPickerRoot(far: far), "~",
                       "a far chat with no folder opens at its host's home, never the screen's folder (desktop issue 763)")
        kept.runtime.runtime.cwd = "/mac/app"
        appState.rememberOpenedWorkspaceFolder("/mac/notes", profile: "default", far: far)
        XCTAssertEqual(appState.openedWorkspaceFolders(profile: "default", far: far), ["/mac/notes"], "a folder opened for it is kept for its dashboard")
        XCTAssertFalse(appState.openedWorkspaceFolders(profile: "default").contains("/mac/notes"), "not the screen's")
        appState.forgetOpenedWorkspaceFolder("/mac/notes", profile: "default", far: far)
        XCTAssertEqual(appState.openedWorkspaceFolders(profile: "default", far: far), [])
        let folderOwner = try XCTUnwrap(appState.workspaceRuntimeOwner(far))
        XCTAssertEqual(folderOwner.dashboardID, mac.id)
        XCTAssertTrue(folderOwner.bridge === kept.bridge)
        XCTAssertTrue(appState.ownsWorkspaceRuntime(folderOwner), "its answers stand while its connection is kept")
        XCTAssertEqual(appState.activeChatStoreProfile, "default")
        XCTAssertTrue(try appState.richChecklistBridge(for: mac.id) === kept.bridge, "its ticks go to its own Hermes")
        XCTAssertTrue(appState.richCardChat?.contains(mac.id.uuidString) == true, "its cards name its own dashboard")
        kept.runtime.notifierPlugin.state = .reported(version: "9.0.0", capabilities: [RichChecklistContext.capability])
        let farScope = try XCTUnwrap(appState.richChecklistContext?.scope, "its checklists are kept on its own Hermes")
        XCTAssertEqual(farScope, RichChecklistContext.scope(profile: RichChecklistContext.keyProfile("default", dashboard: mac.id), sessionIDs: ids),
                       "its ticks on the phone are keyed by its own dashboard, the same key it has opened there")
        let farOwner = try XCTUnwrap(RichChecklistContext.parts(of: farScope)?.profile)
        XCTAssertFalse(RichChecklistContext.sameOwner(farOwner, RichChecklistContext.keyProfile("default", dashboard: vps.id)),
                       "and never merge with the screen's chat under the same profile and id")
        XCTAssertTrue(RichChecklistContext.sameOwner(farOwner, "default"), "a key from before dashboards were named is still taken up")
        XCTAssertFalse(appState.richCardChat?.contains(vps.id.uuidString) == true)
        // Its diff cards' long diffs and review cards' rounds are read on
        // its own Hermes, while its plugin keeps them.
        XCTAssertEqual(appState.richCardHostDashboard, mac.id)
        XCTAssertNil(appState.richCardReadBridge(capability: RichDiffLoader.capability, on: mac.id),
                     "a plugin that keeps no diffs isn't asked")
        // A plugin that hasn't said yet is asked first, then gated.
        kept.runtime.notifierPlugin.state = .unknown
        XCTAssertNil(appState.richCardReadBridge(capability: RichDiffLoader.capability, on: mac.id))
        appState.keptDashboardJSONReader = { bridge, path in
            guard bridge === kept.bridge, path == NotifierPluginStatus.path else { throw URLError(.badURL) }
            return ["ok": true, "version": "9.0.0", "capabilities": [RichDiffLoader.capability, RichReviewLoader.capability]]
        }
        let afterStatus = await appState.richCardReadBridgeAfterStatus(capability: RichDiffLoader.capability, on: mac.id)
        appState.keptDashboardJSONReader = nil
        XCTAssertTrue(afterStatus === kept.bridge, "the readers' path asks its status, then reads on its own Hermes")
        XCTAssertTrue(kept.runtime.notifierPlugin.reports(RichDiffLoader.capability), "its status was read on its own Hermes")
        XCTAssertTrue(appState.richCardReadBridge(capability: RichDiffLoader.capability, on: mac.id) === kept.bridge,
                      "its diffs are read on its own Hermes")
        XCTAssertTrue(appState.richCardReadBridge(capability: RichReviewLoader.capability, on: mac.id) === kept.bridge)
        appState.notifierPlugin.state = .reported(version: "9.0.0", capabilities: [RichDiffLoader.capability])
        if appState.dashboardTicketBridge != nil {
            XCTAssertFalse(appState.richCardReadBridge(capability: RichDiffLoader.capability, on: mac.id) === appState.dashboardTicketBridge,
                           "not the screen's")
        }
        XCTAssertTrue(appState.richCardReadBridge(capability: RichDiffLoader.capability, on: nil) === appState.dashboardTicketBridge,
                      "a card outside a chat reads the screen's")
        XCTAssertNil(appState.richCardReadBridge(capability: RichDiffLoader.capability, on: UUID()), "nor a dashboard not open here")
        // With its chat closed, only a surface showing its dashboard reads
        // there: the Pulse page on its chip.
        let farChatOwner = appState.farChat
        appState.farChat = nil
        XCTAssertNil(appState.richCardReadBridge(capability: RichDiffLoader.capability, on: mac.id), "nothing of it is open")
        appState.pulseShownDashboardID = mac.id
        XCTAssertTrue(appState.richCardReadBridge(capability: RichDiffLoader.capability, on: mac.id) === kept.bridge,
                      "its Pulse shown in place reads its cards on its own Hermes")
        appState.pulseShownDashboardID = nil
        appState.farChat = farChatOwner

        // Its connection dropped: nothing reads or sends for it.
        appState.keptDashboardRuntimes[mac.id] = nil
        XCTAssertEqual(appState.activeChatArtifactSessionIDs, [])
        XCTAssertNil(appState.richCardChat)
        XCTAssertThrowsError(try appState.richChecklistBridge(for: mac.id))
        XCTAssertNil(appState.botScreenClient(for: mac.id), "nor drives its screen")
        XCTAssertNil(appState.workspaceBridge(farDashboard: mac.id), "nor reads its folder")
        XCTAssertFalse(appState.ownsWorkspaceRuntime(folderOwner), "and a folder answer still out is dropped")
        XCTAssertFalse(appState.workspaceIsConnected(far))
        XCTAssertEqual(appState.richCardHostDashboard, mac.id, "its cards still name its own dashboard")
        XCTAssertNil(appState.richCardReadBridge(capability: RichDiffLoader.capability, on: mac.id),
                     "so a diff isn't read on the screen's Hermes")
    }

    func testAKeptDashboardsChatOpensInPlaceAndSendsThroughIt() async throws {
        final class Seen { var opened: [(ObjectIdentifier, String)] = []; var sent: [(ObjectIdentifier, String, String)] = [] }
        let seen = Seen()
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        // No history page here (the kept dashboard's page isn't loaded in
        // tests): the resume carries the rows (#3143).
        operations.persistedTranscript = { _, _, _ in .unavailable }
        operations.openSession = { client, sessionID, _ in
            seen.opened.append((ObjectIdentifier(client), sessionID))
            return SessionResumeResult(
                sessionId: sessionID,
                messages: [ChatMessage(id: "far-1", role: .assistant, content: "From the Mac", timestamp: "ts-f1")],
                snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
            )
        }
        operations.sendPrompt = { client, sessionID, text in
            seen.sent.append((ObjectIdentifier(client), sessionID, text))
            return .accepted
        }
        let (appState, mac, vps, outgoing, socket) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        XCTAssertTrue(kept.client === outgoing)
        var row = SessionSummary(id: "mac-1", alternateIds: [], title: "Release prep", model: "Hermes", updatedLabel: "now",
                                 profile: "default", source: .chat, isActive: false, isArchived: false, lineageRootId: nil)
        row.combinedDashboardID = mac.id
        appState.combinedDashboardChats[mac.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(kept.bridge), profiles: ["default"], sessions: [row], at: Date()
        )

        var botChat = row
        botChat.title = BotMode.canonicalChatTitle
        XCTAssertFalse(appState.openFarChatInPlace(botChat, in: mac.id), "a far Bot Chat still opens through a switch")
        XCTAssertNil(appState.farChatDashboardID)
        // Named by that dashboard's bots: by its id, or by the lineage root
        // a compacted Bot Chat keeps.
        let atlas = BotProfile(name: "atlas", botTitle: nil, displayName: "Atlas", profileDescription: "", model: nil,
                               provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false, appearanceColor: nil,
                               canonicalSession: BotCanonicalSession(id: "atlas-chat", resolvedID: nil, lastActive: nil, preview: nil),
                               lastActive: nil)
        appState.combinedDashboardBots[mac.id] = CombinedDashboardBots(
            client: ObjectIdentifier(outgoing), bots: [atlas], avatars: [:], at: Date()
        )
        func farRow(_ id: String, lineageRoot: String?) -> SessionSummary {
            SessionSummary(id: id, alternateIds: [], title: "Atlas notes", model: "Hermes", updatedLabel: "now",
                           profile: "atlas", source: .chat, isActive: false, isArchived: false, lineageRootId: lineageRoot)
        }
        XCTAssertTrue(appState.isFarBotChat(farRow("atlas-chat", lineageRoot: nil), in: mac.id))
        let compacted = farRow("atlas-chat-2", lineageRoot: "atlas-chat")
        XCTAssertTrue(appState.isFarBotChat(compacted, in: mac.id))
        XCTAssertFalse(appState.isFarBotChat(row, in: mac.id), "an ordinary chat opens in place")
        appState.combinedDashboardBots[mac.id] = nil

        appState.openCombinedChat(row, in: mac.id)
        await waitUntil { appState.activeSessionId == "mac-1" && appState.messages.contains { $0.id == "far-1" } }
        XCTAssertEqual(appState.messages.map(\.id), ["far-1"], "its rows are up")
        XCTAssertNil(appState.errorMessage)
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch")
        XCTAssertEqual(appState.farChatDashboardID, mac.id, "the chat is the Mac's")
        XCTAssertEqual(seen.opened.last?.0, ObjectIdentifier(outgoing), "read through the kept connection")
        XCTAssertEqual(seen.opened.last?.1, "mac-1")
        XCTAssertTrue(appState.runtime(for: mac.id) === kept.runtime)
        XCTAssertTrue(appState.chatIsConnected, "its own connection's")
        XCTAssertEqual(kept.runtime.sessions.first?.id, "mac-1", "its runtime holds its row as the Chats list read it")
        XCTAssertNil(kept.runtime.sessions.first?.combinedDashboardID, "as a row of its own")
        XCTAssertNotEqual(appState.chatResumeLastSessionReference(for: "default")?.sessionID, "mac-1",
                          "not this dashboard's selection")
        // Only its own dashboard's events reach it.
        XCTAssertFalse(appState.eventBelongsToActiveSession("mac-1"), "the dashboard on screen's events don't")
        appState.act(onRuntime: kept.runtime) {
            XCTAssertTrue(appState.eventBelongsToActiveSession("mac-1"), "its own do")
        }
        XCTAssertTrue(appState.keptDashboardFollowsChats(mac.id))
        XCTAssertFalse(appState.keptDashboardFollowsChats(vps.id))

        // A message goes through the kept connection, to the chat.
        _ = await appState.sendMessage("Ship it")
        XCTAssertEqual(seen.sent.last?.0, ObjectIdentifier(outgoing))
        XCTAssertEqual(seen.sent.last?.1, "mac-1")
        XCTAssertEqual(seen.sent.last?.2, "Ship it")
        XCTAssertTrue(appState.messages.contains { $0.role == .user && $0.content == "Ship it" })
        // The composer's context, captured on screen, is the far chat's, so
        // its send is checked there and goes.
        let composerContext = appState.composerSubmissionContext()
        XCTAssertEqual(composerContext.clientIdentity, kept.runtime.client.map(ObjectIdentifier.init))
        XCTAssertTrue(appState.act(onRuntime: kept.runtime) { appState.isCurrentComposerSubmission(composerContext) },
                      "a context captured on screen is the far chat's")

        // The composer shows and writes the far chat's own model, reasoning
        // and YOLO, and keeps its draft under its own dashboard and profile.
        kept.runtime.runtime.model = "mac-model"
        appState.runtimeOnScreen.runtime.model = "vps-model"
        XCTAssertEqual(appState.chatRuntimeState.model, "mac-model", "the far chat's")
        XCTAssertEqual(appState.runtime.model, "vps-model", "the dashboard on screen's stays its own")
        appState.updateChatRuntimeState { $0.provider = "mac-provider" }
        XCTAssertEqual(kept.runtime.runtime.provider, "mac-provider")
        XCTAssertNotEqual(appState.runtimeOnScreen.runtime.provider, "mac-provider")
        XCTAssertTrue(appState.chatClient === outgoing, "its own connection's client")
        XCTAssertEqual(appState.composerDraftKeyOnScreen.dashboard, mac.id, "its draft is the Mac's")
        XCTAssertEqual(appState.composerDraftKeyOnScreen.profile, "default")
        let framesBefore = socket.refusedTexts.count
        _ = await appState.setReasoningEffort("high")
        XCTAssertTrue(socket.refusedTexts.dropFirst(framesBefore).contains { $0.contains("reasoning") && $0.contains("mac-1") },
                      "its reasoning goes through the kept connection, for its chat")
        let yoloFrames = socket.refusedTexts.count
        _ = await appState.setYoloModeReportingFailure(true)
        XCTAssertTrue(socket.refusedTexts.dropFirst(yoloFrames).contains { $0.contains("mac-1") },
                      "its YOLO goes through the kept connection too")
        // The Model sheet's catalog is read through it, and its Edit
        // filters and Quick picks are the Mac's own.
        let catalogFrames = socket.refusedTexts.count
        _ = await appState.loadChatModelProviders(sessionId: "mac-1", refresh: false)
        XCTAssertTrue(socket.refusedTexts.dropFirst(catalogFrames).contains { $0.contains("model.options") },
                      "the catalog is the Mac's, read through its kept connection")
        let screenVisibility = appState.modelVisibility
        let screenPicks = appState.modelQuickPicks
        appState.saveChatModelVisibility(ModelVisibility(hiddenProviders: ["mac-hidden"], hiddenModels: []))
        XCTAssertEqual(appState.chatModelVisibility.hiddenProviders, ["mac-hidden"])
        XCTAssertEqual(appState.modelVisibility, screenVisibility, "the dashboard on screen's filters are untouched")
        appState.updateChatModelQuickPicks { $0.recordSwitch(to: ModelQuickPick(provider: "mac-provider", model: "mac-model"), from: nil) }
        XCTAssertEqual(appState.chatModelQuickPicks.recent.first?.model, "mac-model")
        XCTAssertEqual(appState.modelQuickPicks, screenPicks, "the dashboard on screen's Quick picks are untouched")
        XCTAssertEqual(appState.storedModelQuickPicks()[AppState.dashboardPreferenceBucket(mac.id)]?.recent.first?.model, "mac-model",
                       "kept under the Mac")
        // Its draft's owner comes from the Mac's own list.
        XCTAssertEqual(appState.composerDraftOwner(for: appState.composerDraftKeyOnScreen), "mac-1")
        // And whether its id is another chat's now is read from that list too.
        XCTAssertTrue(appState.composerDraftKey(appState.composerDraftKeyOnScreen, isNotChatOf: "older-chat"),
                      "the Mac's list gives mac-1 to its own row")
        XCTAssertFalse(appState.composerDraftKey(appState.composerDraftKeyOnScreen, isNotChatOf: "mac-1"))
        // Once the chat is left, its stored draft is still told from the
        // Mac's list while the Mac is kept: words that came back after it
        // was left keep their owner and stay its chat's.
        let farKey = appState.composerDraftKeyOnScreen
        let farChatOwner = appState.farChat
        appState.farChat = nil
        XCTAssertEqual(appState.composerDraftOwner(for: farKey), "mac-1", "read from the Mac's list, not the screen's")
        XCTAssertTrue(appState.composerDraftKey(farKey, isNotChatOf: "older-chat"),
                      "and whether its id is another chat's is the Mac's list's call too")
        // Two ids of one Mac row are one chat's, by the Mac's list alone.
        kept.runtime.sessions[0].alternateIds = ["mac-alias"]
        var aliasKey = farKey
        aliasKey.sessionID = "mac-alias"
        var strangerKey = farKey
        strangerKey.sessionID = "nobody"
        XCTAssertTrue(appState.composerDraftKeysAreSameChat(farKey, aliasKey), "its alias is its chat")
        XCTAssertFalse(appState.composerDraftKeysAreSameChat(farKey, strangerKey), "an id the Mac doesn't list isn't")
        kept.runtime.sessions[0].alternateIds = []
        appState.farChat = farChatOwner

        // Its kept connection gone, nothing reaches another dashboard's.
        let sentBefore = seen.sent.count
        appState.dropKeptDashboardRuntime(mac.id, keepingLists: true)
        XCTAssertFalse(appState.chatIsConnected)
        let wentAnyway = await appState.sendMessage("Again")
        XCTAssertFalse(wentAnyway)
        XCTAssertEqual(seen.sent.count, sentBefore, "never sent to the dashboard on screen")
        let unreachableCatalog = await appState.loadChatModelProviders(sessionId: "mac-1", refresh: false)
        XCTAssertNil(unreachableCatalog, "no catalog while its connection is down, never the screen's")
        // Its filters and Quick picks still keep under the Mac, never the screen.
        appState.saveChatModelVisibility(ModelVisibility(hiddenProviders: ["mac-gone"], hiddenModels: []))
        XCTAssertEqual(appState.chatModelVisibility.hiddenProviders, ["mac-gone"])
        XCTAssertEqual(appState.modelVisibility, screenVisibility, "the dashboard on screen's filters are untouched")
        appState.updateChatModelQuickPicks { $0.recordSwitch(to: ModelQuickPick(provider: "mac-provider", model: "mac-later"), from: nil) }
        XCTAssertEqual(appState.storedModelQuickPicks()[AppState.dashboardPreferenceBucket(mac.id)]?.recent.first?.model, "mac-later")
        XCTAssertEqual(appState.modelQuickPicks, screenPicks, "the dashboard on screen's Quick picks are untouched")
        // Unreachable, its rows still stay on screen and save under its own profile.
        appState.farChat = FarChatOwner(dashboardID: mac.id, profile: "work")
        XCTAssertEqual(appState.activeSessionId, "mac-1")
        await Task.yield()
        XCTAssertTrue(appState.messages.contains { $0.id == "far-1" },
                      "its rows stay on screen after send and runtime drop")
        XCTAssertTrue(appState.messages.contains { $0.role == .user && $0.content == "Ship it" },
                      "its sent message stays on screen after runtime drop")
        guard case .unreachable = appState.chatRuntimeRoute else { return XCTFail("its dashboard is gone") }
        appState.flushPendingPresentationCache()
        appState.sessionPresentationCache.waitForPendingWrites()
        let probe = [ChatMessage(id: "far-1", role: .assistant, content: "From the Mac", timestamp: "")]
        let savedAs = appState.presentationCacheSessionIDs(for: "mac-1")
        XCTAssertEqual(appState.sessionPresentationCache.merge(probe, profile: "work", sessionIDs: savedAs).first?.timestamp, "ts-f1",
                       "saved under the far chat's profile (as \(savedAs))")
        // So do a deferred flush's, its connection having dropped while it
        // was parked.
        appState.messages = [ChatMessage(id: "far-1", role: .assistant, content: "From the Mac", timestamp: "ts-f2")]
        appState.schedulePresentationCacheFlush(for: "mac-1")
        await appState.presentationCacheFlushOperationForTesting?.value
        appState.sessionPresentationCache.waitForPendingWrites()
        XCTAssertEqual(appState.sessionPresentationCache.merge(probe, profile: "work", sessionIDs: savedAs).first?.timestamp, "ts-f2",
                       "a deferred flush saves under the far chat's profile too")
        // A switch makes the chat on screen that dashboard's, as before.
        appState.farChat = FarChatOwner(dashboardID: mac.id, profile: "default")
        var registry = appState.savedDashboardRegistry
        registry.activeDashboardID = mac.id
        appState.savedDashboardRegistry = registry
        XCTAssertNil(appState.farChatDashboardID)
    }

    /// A far Bot Chat its dashboard's bots name opens in place, as a Bot
    /// Chat opens on screen: its bot's lookup and its chat in the bot's
    /// profile, through the kept connection, with no switch. It presents
    /// its own bot, read on its runtime.
    func testAKeptDashboardsBotChatOpensInPlace() async throws {
        final class Seen { var looked: [(ObjectIdentifier, String)] = []; var opened: [(ObjectIdentifier, String, String?)] = [] }
        let seen = Seen()
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.persistedTranscript = { _, _, _ in .unavailable }
        operations.findBotChat = { client, name in
            seen.looked.append((ObjectIdentifier(client), name))
            return [BotChatLookupRow(id: "atlas-chat", title: BotMode.canonicalChatTitle)]
        }
        operations.openSessionWithProfile = { client, sessionID, _, profile in
            seen.opened.append((ObjectIdentifier(client), sessionID, profile))
            return SessionResumeResult(
                sessionId: sessionID,
                messages: [ChatMessage(id: "atlas-1", role: .assistant, content: "Atlas here", timestamp: "ts-a1")],
                snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
            )
        }
        let (appState, mac, vps, outgoing, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        let atlas = BotProfile(name: "atlas", botTitle: nil, displayName: "Atlas", profileDescription: "", model: nil,
                               provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false, appearanceColor: nil,
                               canonicalSession: BotCanonicalSession(id: "atlas-chat", resolvedID: nil, lastActive: nil, preview: nil),
                               lastActive: nil)
        // Named by Bots Home's read of that dashboard only: its runtime has
        // no roster yet (never visited).
        let nova = BotProfile(name: "nova", botTitle: nil, displayName: "Nova", profileDescription: "", model: nil,
                              provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false, appearanceColor: nil,
                              canonicalSession: BotCanonicalSession(id: "nova-stored", resolvedID: "nova-live", lastActive: nil, preview: nil),
                              lastActive: nil)
        appState.combinedDashboardBots[mac.id] = CombinedDashboardBots(
            client: ObjectIdentifier(outgoing), bots: [atlas, nova], avatars: [:], at: Date()
        )
        XCTAssertTrue(kept.runtime.botRoster.isEmpty, "no roster of its own")
        // Its open is kept apart from a same-named bot's on screen.
        XCTAssertNotEqual(appState.act(onRuntime: kept.runtime) { appState.botChatFlightKey("Atlas") },
                          appState.botChatFlightKey("Atlas"))
        var row = SessionSummary(id: "atlas-chat", alternateIds: [], title: BotMode.canonicalChatTitle, model: "Hermes",
                                 updatedLabel: "now", profile: "atlas", source: .chat, isActive: false, isArchived: false,
                                 lineageRootId: nil)
        row.combinedDashboardID = mac.id
        XCTAssertTrue(appState.isFarBotChat(row, in: mac.id))
        XCTAssertEqual(appState.farBot(for: row, in: mac.id)?.name, "atlas")
        // So does a row known only by the id Hermes resolved its Bot Chat to.
        XCTAssertEqual(appState.farBot(named: ["nova-live"], in: mac.id)?.name, "nova")

        XCTAssertTrue(appState.openFarChatInPlace(row, in: mac.id), "it opens in place")
        await waitUntil { appState.activeSessionId == "atlas-chat" && appState.messages.contains { $0.id == "atlas-1" } }
        XCTAssertNil(appState.errorMessage)
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch")
        XCTAssertEqual(appState.farChatDashboardID, mac.id, "the chat is the Mac's")
        XCTAssertTrue(appState.placesConversationAsBotChat, "pushed in Bots, so Back returns to Bots Home")
        // Its row is the one marked open on the Chats list; a row of this
        // dashboard's under the same id isn't.
        XCTAssertTrue(appState.isOpenChatRow(row), "its row is marked open")
        var screensRow = row
        screensRow.combinedDashboardID = nil
        XCTAssertFalse(appState.isOpenChatRow(screensRow), "no row of the dashboard on screen is")
        XCTAssertEqual(seen.looked.last?.0, ObjectIdentifier(outgoing), "its bot looked up through the kept connection")
        XCTAssertEqual(seen.looked.last?.1, "atlas")
        XCTAssertEqual(seen.opened.last?.0, ObjectIdentifier(outgoing))
        XCTAssertEqual(seen.opened.last?.1, "atlas-chat")
        XCTAssertEqual(seen.opened.last?.2, "atlas", "in its bot's profile")
        XCTAssertEqual(appState.conversationAgentIdentity.name, "Atlas", "it presents its own bot")
        XCTAssertEqual(appState.conversationAgentIdentity.botFace?.name, "atlas", "with its face, from Bots Home's read")

        // One no bot of its names (a title is all it has) still switches.
        var unnamed = SessionSummary(id: "other-chat", alternateIds: [], title: BotMode.canonicalChatTitle, model: "Hermes",
                                     updatedLabel: "now", profile: "default", source: .chat, isActive: false,
                                     isArchived: false, lineageRootId: nil)
        unnamed.combinedDashboardID = mac.id
        XCTAssertNil(appState.openFarBotChatInPlace(unnamed, in: mac.id))
        // A far tap's key is the same for the same bot on that dashboard,
        // so a second tap joins the first's open.
        XCTAssertEqual(appState.act(onRuntime: kept.runtime) { appState.botChatFlightKey("Atlas") },
                       appState.act(onRuntime: kept.runtime) { appState.botChatFlightKey("atlas ") })

        // Its socket handed to a client on another profile (a far call, a
        // far chat on another profile), its requests still name its bot's.
        _ = try XCTUnwrap(appState.keptRuntime(mac.id, on: "work"))
        let handed = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        XCTAssertEqual(handed.client.profile, "work")
        XCTAssertEqual(handed.client.sessionProfile(for: "atlas-chat"), "atlas", "its bot's profile, not the workspace's")

        // Its connection dropped (its runtime let go, Bots Home's read kept),
        // it still presents its own bot and face, and tints as it.
        appState.dropKeptDashboardRuntime(mac.id, keepingLists: true)
        XCTAssertEqual(appState.farChatDashboardID, mac.id, "still the Mac's chat")
        XCTAssertEqual(appState.conversationAgentIdentity.name, "Atlas")
        XCTAssertEqual(appState.conversationAgentIdentity.botFace?.name, "atlas")
        XCTAssertEqual(appState.conversationIdentityProfile, "atlas")
    }

    /// A far chat's bot profile comes from its own dashboard's state alone:
    /// its Bot Chat registry, else its bots naming its own open id (never
    /// an id the dashboard on screen holds), kept or let go.
    func testAFarChatsBotProfileReadsOnlyItsOwnDashboard() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, mac, vps, outgoing, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        let atlas = BotProfile(name: "atlas", botTitle: nil, displayName: "Atlas", profileDescription: "", model: nil,
                               provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false, appearanceColor: nil,
                               canonicalSession: BotCanonicalSession(id: "atlas-chat", resolvedID: nil, lastActive: nil, preview: nil),
                               lastActive: nil)
        appState.combinedDashboardBots[mac.id] = CombinedDashboardBots(
            client: ObjectIdentifier(outgoing), bots: [atlas], avatars: [:], at: Date()
        )

        // Kept: its registry names it, or (a reconnect's fresh registry)
        // its own dashboard's bots name its open id; an ordinary one is nil.
        appState.activeSessionId = "atlas-chat"
        appState.farChat = FarChatOwner(dashboardID: mac.id, profile: "default")
        XCTAssertEqual(appState.farBotChatProfile(in: mac.id), "atlas", "its dashboard's bots name its open id")
        XCTAssertEqual(appState.act(onRuntime: kept.runtime) { appState.voiceMessageProfile(forSession: "atlas-chat") }, "atlas",
                       "a send there has its words written out on its bot's profile")
        XCTAssertTrue(appState.placesConversationAsBotChat, "a far Bot Chat is pushed in Bots, so Back returns to Bots Home")
        // Its reply rows and composer wear its bot, though its kept runtime
        // never read a roster and its registry hasn't heard of the id
        // (build 283: they showed the screen's main bot).
        XCTAssertEqual(appState.conversationAgentIdentity.name, "Atlas")
        XCTAssertEqual(appState.conversationAgentIdentity.botFace?.name, "atlas")
        // Its main bot's Hermes picture, mirrored in its scope, is kept for
        // its own dashboard, never as this dashboard's main bot's (build 283).
        let screensMain = appState.profileAvatarURLs["default"]
        let picture = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }.pngData())
        appState.act(onRuntime: kept.runtime) {
            appState.mirrorHermesPicture(picture, for: "default", dashboardID: mac.id)
        }
        XCTAssertEqual(appState.profileAvatarURLs["default"], screensMain, "this dashboard's main picture stays its own")
        XCTAssertNotNil(appState.profileAppearanceStore.loadAvatarURLs(dashboardID: mac.id)["default"], "kept for the Mac")
        // Acting for it, its pictures and its main bot's name are its own.
        XCTAssertEqual(appState.act(onRuntime: kept.runtime) { appState.profileAvatarURL(for: "default") },
                       appState.profileAppearanceStore.loadAvatarURLs(dashboardID: mac.id)["default"])
        _ = appState.profileAppearanceStore.saveDefaultName("Mac main", dashboardID: mac.id)
        XCTAssertEqual(appState.act(onRuntime: kept.runtime) { appState.profileDisplayName("default") }, "Mac main")
        XCTAssertNotEqual(appState.profileDisplayName("default"), "Mac main", "this dashboard's main name stays its own")
        kept.runtime.botChatSessionProfiles["atlas-chat"] = "atlas"
        XCTAssertEqual(appState.farBotChatProfile(in: mac.id), "atlas", "its registry names it")
        appState.activeSessionId = "plain-far-chat"
        appState.farChat = FarChatOwner(dashboardID: mac.id, profile: "default")
        XCTAssertNil(appState.farBotChatProfile(in: mac.id), "an ordinary far chat")
        XCTAssertFalse(appState.placesConversationAsBotChat, "an ordinary far chat goes to Sessions")
        appState.activeSessionId = "atlas-chat"
        appState.farChat = FarChatOwner(dashboardID: mac.id, profile: "default")

        // Its mic is its bot's on its own dashboard, never the screen's
        // Hermes (issue 5623).
        var far = VoiceProfilePreferences()
        far.chatVoiceButton = ChatVoiceButtonAction.voiceMessage.rawValue
        appState.persistVoiceProfilePreferences(far, profile: "atlas", gateway: mac.normalizedURL)
        XCTAssertEqual(appState.openChatVoiceButtonOverride, "voice_message")
        XCTAssertEqual(appState.makeOpenChatMicGateway()?.identity, "\(mac.normalizedURL)|atlas")

        // Let go, its own open id only: an id the screen holds that a far
        // bot names doesn't make an ordinary far chat that bot's.
        appState.dropKeptDashboardRuntime(mac.id, keepingLists: true)
        XCTAssertEqual(appState.farBotChatProfile(in: mac.id), "atlas", "its open id, by Bots Home's read")
        XCTAssertEqual(appState.openChatVoiceButtonOverride, "voice_message", "its mic doesn't change as its connection drops")
        XCTAssertNil(appState.makeOpenChatMicGateway(), "nor does the dashboard on screen hear it")
        // The screen's row carries the far chat's open id with the far bot's
        // canonical id as an alias, so a lookup through the screen's ids
        // would name the bot.
        var screenRow = SessionSummary(id: "plain-far-chat", alternateIds: ["atlas-chat"], title: "Screen chat", model: "Hermes",
                                       updatedLabel: "now", profile: "default", source: .chat, isActive: false,
                                       isArchived: false, lineageRootId: nil)
        screenRow.combinedDashboardID = nil
        appState.runtimeOnScreen.sessions = [screenRow]
        appState.activeSessionId = "plain-far-chat"
        appState.farChat = FarChatOwner(dashboardID: mac.id, profile: "default")
        XCTAssertNil(appState.farBotChatProfile(in: mac.id), "an id the screen holds never names it")
        appState.farChat = nil
    }

    /// A far chat wears its own dashboard's pictures and names (a bot whose
    /// profile name this dashboard also has included), and draws and sends
    /// by its own dashboard's display settings and busy mode, while this
    /// dashboard's stay as Settings shows them.
    func testAFarChatWearsAndDrawsByItsOwnDashboard() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, mac, vps, outgoing, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        func picture(_ side: CGFloat, _ color: UIColor) throws -> URL {
            let data = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { context in
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: side, height: side))
            }.pngData())
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("far-face-\(UUID().uuidString).png")
            try data.write(to: url)
            addTeardownBlock { try? FileManager.default.removeItem(at: url) }
            return url
        }
        let macAtlas = try picture(3, .systemRed)
        let macMain = try picture(5, .systemGreen)
        // This dashboard has its own picture under the same profile name.
        appState.profileAvatarURLs["atlas"] = try picture(2, .systemBlue)
        let atlas = BotProfile(name: "atlas", botTitle: nil, displayName: "Atlas", profileDescription: "", model: nil,
                               provider: nil, hasAvatar: true, isPinned: false, isHiddenByMeta: false, appearanceColor: nil,
                               canonicalSession: BotCanonicalSession(id: "atlas-chat", resolvedID: nil, lastActive: nil, preview: nil),
                               lastActive: nil)
        appState.combinedDashboardBots[mac.id] = CombinedDashboardBots(
            client: ObjectIdentifier(outgoing), bots: [atlas], avatars: ["atlas": macAtlas, "default": macMain], at: Date()
        )
        _ = appState.profileAppearanceStore.saveDefaultName("Mac main", dashboardID: mac.id)

        // Its Bot Chat's face is its own dashboard's picture.
        appState.activeSessionId = "atlas-chat"
        appState.farChat = FarChatOwner(dashboardID: mac.id, profile: "default")
        let face = try XCTUnwrap(appState.conversationAgentIdentity.botFace?.image)
        XCTAssertTrue(face === ProfileAvatarImageCache.image(at: macAtlas), "the Mac's picture, not this dashboard's")

        // Its ordinary chat is its own dashboard's main bot, by its name
        // and picture.
        appState.activeSessionId = "plain-far-chat"
        appState.farChat = FarChatOwner(dashboardID: mac.id, profile: kept.runtime.activeProfile)
        XCTAssertEqual(appState.conversationAgentIdentity.name, "Mac main")
        XCTAssertEqual(appState.conversationAgentIdentity.photoURL, macMain)

        // A profile spelled otherwise than its roster bot wears the bot's
        // picture, keyed by the roster's spelling, and one keyed only by the
        // profile's spelling is still found (#3306).
        let mainProfile = kept.runtime.activeProfile
        kept.runtime.activeProfile = "ATLAS"
        XCTAssertEqual(appState.conversationAgentIdentity.photoURL, macAtlas, "the roster bot's picture")
        let macNova = try picture(4, .systemOrange)
        let nova = BotProfile(name: "Nova", botTitle: nil, displayName: "Nova", profileDescription: "", model: nil,
                              provider: nil, hasAvatar: true, isPinned: false, isHiddenByMeta: false, appearanceColor: nil,
                              canonicalSession: BotCanonicalSession(id: "nova-chat", resolvedID: nil, lastActive: nil, preview: nil),
                              lastActive: nil)
        appState.combinedDashboardBots[mac.id] = CombinedDashboardBots(
            client: ObjectIdentifier(outgoing), bots: [atlas, nova],
            avatars: ["atlas": macAtlas, "default": macMain, "nova": macNova], at: Date()
        )
        kept.runtime.activeProfile = "nova"
        XCTAssertEqual(appState.conversationAgentIdentity.photoURL, macNova, "the profile-spelled picture")
        kept.runtime.activeProfile = mainProfile
        // Chat rows, Needs you rows and the strip's chips look it up the same way.
        XCTAssertEqual(AppState.avatar(in: ["nova": macNova], for: "Nova"), macNova)
        XCTAssertEqual(AppState.avatar(in: ["Nova": macNova, "nova": macAtlas], for: "nova"), macAtlas, "its own spelling first")
        XCTAssertNil(AppState.avatar(in: ["nova": macNova], for: "atlas"))
        XCTAssertEqual(AppState.avatar(in: ["nova": macAtlas], saved: ["Nova": macNova], for: "Nova"), macNova,
                       "an exact saved spelling before another case in the roster")
        XCTAssertEqual(AppState.avatar(in: [:], saved: ["nova": macNova], for: "Nova"), macNova, "a saved picture the roster lacks")
        // Two other cases of it, in a merged map or side by side in one
        // dashboard's saved folder: always the first by key (issue 3311).
        XCTAssertEqual(AppState.avatar(in: ["Nova": macNova, "nova": macAtlas], for: "NOVA"), macNova)
        XCTAssertEqual(AppState.avatar(in: ["nova": macAtlas, "Nova": macNova], for: "NOVA"), macNova)
        XCTAssertEqual(AppState.avatar(in: [:], saved: ["nova": macAtlas, "Nova": macNova], for: "NOVA"), macNova,
                       "a saved folder holding two other cases")

        // Its display settings and busy mode are its own dashboard's kept
        // ones; this dashboard's stay its own.
        appState.farChat = nil
        appState.displayPreferences = ProfileDisplayPreferences()
        appState.busyInputMode = .steer
        let owner = FarChatOwner(dashboardID: mac.id, profile: "default")
        var macDisplay = ProfileDisplayPreferences()
        macDisplay.showReasoning = false
        macDisplay.thinkingOnRequest = false
        macDisplay.showToolProgress = false
        appState.rememberDisplayPreferences(macDisplay, dashboardID: mac.id, profile: "default")
        appState.defaults.set(BusyInputMode.queue.rawValue, forKey: AppState.farBusyInputModeKey(owner))
        XCTAssertEqual(appState.chatDisplayPreferences, ProfileDisplayPreferences(), "no far chat: this dashboard's")
        XCTAssertEqual(appState.chatBusyInputMode, .steer)
        appState.farChat = owner
        XCTAssertEqual(appState.chatDisplayPreferences, macDisplay, "the Mac's")
        XCTAssertEqual(appState.chatBusyInputMode, .queue, "the Mac's")
        XCTAssertEqual(appState.displayPreferences, ProfileDisplayPreferences(), "this dashboard's stays its own")
        XCTAssertEqual(appState.busyInputMode, .steer, "this dashboard's stays its own")
        XCTAssertEqual(appState.storedDisplayPreferences(dashboardID: vps.id, profile: "default") ?? ProfileDisplayPreferences(),
                       ProfileDisplayPreferences(), "nothing of the Mac's kept as this dashboard's")
        appState.farChat = nil
        XCTAssertNil(appState.farChatSettings)
        XCTAssertEqual(appState.chatBusyInputMode, .steer)
    }

    /// A Bot Chat's push, chat link or widget tap of a kept dashboard opens
    /// it in place, as its Chats row does: its bot's lookup and open through
    /// the kept connection, in its bot's profile, with no switch. A call's
    /// or a room's push, its Pulse chat's, and one for a dashboard no
    /// longer kept connected still switch.
    func testAKeptDashboardsBotChatPushLinkAndWidgetOpenInPlace() async throws {
        final class Seen { var looked: [(ObjectIdentifier, String)] = []; var opened: [(ObjectIdentifier, String, String?)] = [] }
        let seen = Seen()
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.persistedTranscript = { _, _, _ in .unavailable }
        operations.findBotChat = { client, name in
            seen.looked.append((ObjectIdentifier(client), name))
            return [BotChatLookupRow(id: "atlas-chat", title: BotMode.canonicalChatTitle)]
        }
        operations.openSessionWithProfile = { client, sessionID, _, profile in
            seen.opened.append((ObjectIdentifier(client), sessionID, profile))
            return SessionResumeResult(
                sessionId: sessionID,
                messages: [ChatMessage(id: "atlas-p1", role: .assistant, content: "Atlas here", timestamp: "ts-p1")],
                snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
            )
        }
        let (appState, mac, vps, outgoing, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        let atlas = BotProfile(name: "atlas", botTitle: nil, displayName: "Atlas", profileDescription: "", model: nil,
                               provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false, appearanceColor: nil,
                               canonicalSession: BotCanonicalSession(id: "atlas-chat", resolvedID: nil, lastActive: nil, preview: nil),
                               lastActive: nil)
        appState.combinedDashboardBots[mac.id] = CombinedDashboardBots(
            client: ObjectIdentifier(outgoing), bots: [atlas], avatars: [:], at: Date()
        )
        let push = ConduitNotificationTarget(profile: "atlas", sessionId: "atlas-chat", dashboardID: mac.id, type: "reply")

        // Which pushes are a far Bot Chat's.
        XCTAssertEqual(appState.farBotChatPushed(push, in: mac.id)?.name, "atlas", "its bots name it")
        let room = ConduitNotificationTarget(profile: "atlas", sessionId: "atlas-chat", dashboardID: mac.id,
                                             type: "reply", roomID: "room-1")
        XCTAssertNil(appState.farBotChatPushed(room, in: mac.id), "a room's push opens the room")
        let call = ConduitNotificationTarget(profile: "atlas", sessionId: "atlas-chat", dashboardID: mac.id,
                                             type: HermesCallRequest.type,
                                             call: HermesCallRequest(id: "", kind: .done, title: nil, sessionIDs: ["atlas-chat"]))
        XCTAssertNil(appState.farBotChatPushed(call, in: mac.id), "a call's push switches, as a call does")
        XCTAssertEqual(appState.farBotChatPushed(call, in: mac.id, callsInPlace: true)?.name, "atlas",
                       "unless its voice can start there, which the caller checks")
        let tip = ConduitNotificationTarget(profile: "atlas", sessionId: "atlas-tip", dashboardID: mac.id, type: "reply")
        XCTAssertNil(appState.farBotChatPushed(tip, in: mac.id), "an id nothing of that dashboard's names")
        kept.runtime.botChatSessionProfiles["atlas-tip"] = "atlas"
        XCTAssertEqual(appState.farBotChatPushed(tip, in: mac.id)?.name, "atlas", "its registry names a newer id")
        kept.runtime.botChatSessionProfiles["atlas-tip"] = nil
        appState.pulseRememberedHomes[mac.id.uuidString] = "atlas-chat"
        XCTAssertNil(appState.farBotChatPushed(push, in: mac.id), "its Pulse chat's push opens on Pulse")
        appState.pulseRememberedHomes[mac.id.uuidString] = nil

        // A push opens it in place, waited on.
        let outcome = await appState.openFarNotificationInPlace(push, in: mac.id)
        XCTAssertEqual(outcome, .opened)
        XCTAssertEqual(appState.activeSessionId, "atlas-chat")
        XCTAssertTrue(appState.messages.contains { $0.id == "atlas-p1" }, "its rows are up")
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch")
        XCTAssertEqual(appState.farChatDashboardID, mac.id, "the chat is the Mac's")
        XCTAssertEqual(seen.looked.last?.0, ObjectIdentifier(outgoing), "its bot looked up through the kept connection")
        XCTAssertEqual(seen.looked.last?.1, "atlas")
        XCTAssertEqual(seen.opened.last?.2, "atlas", "in its bot's profile")
        XCTAssertEqual(appState.conversationAgentIdentity.name, "Atlas", "it presents its own bot")
        XCTAssertNil(appState.activeNotificationOpenAttemptID, "its attempt ended")

        // A chat link takes the same route.
        let looksBeforeLink = seen.looked.count
        let link = ConduitNotificationTarget(profile: "atlas", sessionId: "atlas-chat", dashboardID: mac.id,
                                             type: nil, isChatLink: true)
        let linked = await appState.openFarNotificationInPlace(link, in: mac.id)
        XCTAssertEqual(linked, .opened)
        XCTAssertGreaterThan(seen.looked.count, looksBeforeLink, "its bot's lookup ran again")
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch")

        // So does a widget's or Siri's tap on it: a bot's link, as the
        // widget snapshot makes it, through its URL as a tap brings it.
        let made = try XCTUnwrap(WidgetLaunchLink(
            action: .resume,
            workspace: WidgetWorkspaceID(dashboardID: mac.id, profile: "default"),
            reference: WidgetConversationReference(kind: .bot, scopeProfile: "atlas", botName: "atlas",
                                                   botLabel: "Atlas", sessionID: "atlas-chat", isUnverified: false)
        ))
        let widget = try XCTUnwrap(WidgetLaunchLink(url: made.url), "a real widget link")
        // One whose chat id no bot names still opens by its link's bot.
        let byName = try XCTUnwrap(WidgetLaunchLink(
            action: .resume,
            workspace: WidgetWorkspaceID(dashboardID: mac.id, profile: "default"),
            reference: WidgetConversationReference(kind: .bot, scopeProfile: "atlas", botName: "atlas",
                                                   botLabel: "Atlas", sessionID: "atlas-older", isUnverified: false)
        ))
        let looksBeforeWidget = seen.looked.count
        XCTAssertTrue(appState.openWidgetChatInPlace(widget), "it opens in place")
        await waitUntil { seen.looked.count > looksBeforeWidget }
        XCTAssertEqual(seen.looked.last?.0, ObjectIdentifier(outgoing))
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch")
        let looksBeforeName = seen.looked.count
        XCTAssertTrue(appState.openWidgetChatInPlace(byName), "by its link's bot")
        await waitUntil { seen.looked.count > looksBeforeName }
        XCTAssertEqual(seen.looked.last?.1, "atlas")
        // A chat's link to its Pulse chat isn't opened in place as a Bot
        // Chat (it goes on to the switch's launch); a bot's link still
        // opens its Bot Chat, as that launch would.
        appState.pulseRememberedHomes[mac.id.uuidString] = "atlas-chat"
        let chatLink = try XCTUnwrap(WidgetLaunchLink(
            action: .resume,
            workspace: WidgetWorkspaceID(dashboardID: mac.id, profile: "default"),
            reference: WidgetConversationReference(kind: .dashboard, scopeProfile: "default", botName: nil,
                                                   botLabel: nil, sessionID: "atlas-chat", isUnverified: false)
        ))
        XCTAssertFalse(appState.openWidgetChatInPlace(chatLink), "a chat's link to its Pulse chat isn't a Bot Chat's")
        let looksBeforePulse = seen.looked.count
        XCTAssertTrue(appState.openWidgetChatInPlace(widget), "a bot's link opens its Bot Chat")
        await waitUntil { seen.looked.count > looksBeforePulse }
        appState.pulseRememberedHomes[mac.id.uuidString] = nil

        // A registry naming a bot by another case picks the exact name.
        let upper = BotProfile(name: "Atlas", botTitle: nil, displayName: "Atlas Two", profileDescription: "", model: nil,
                               provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false, appearanceColor: nil,
                               canonicalSession: nil, lastActive: nil)
        appState.combinedDashboardBots[mac.id] = CombinedDashboardBots(
            client: ObjectIdentifier(outgoing), bots: [atlas, upper], avatars: [:], at: Date()
        )
        kept.runtime.botChatSessionProfiles["atlas-tip"] = "Atlas"
        XCTAssertEqual(appState.farBotChatPushed(tip, in: mac.id)?.displayName, "Atlas Two", "the exact name first")
        kept.runtime.botChatSessionProfiles["atlas-tip"] = nil

        // Its connection let go, a push switches as before.
        appState.dropKeptDashboardRuntime(mac.id, keepingLists: true)
        let dropped = await appState.openFarNotificationInPlace(push, in: mac.id)
        XCTAssertNil(dropped, "not kept connected: it switches")
        XCTAssertFalse(appState.openWidgetChatInPlace(widget), "not kept connected: it switches")
    }

    /// Each bot's work is its own dashboard's: with a kept dashboard's
    /// runtime in scope (its roster read, a far Bot Chat's Work panel) it's
    /// that runtime's store, never the one on screen's. Its reads leave the
    /// open chat's title and Tasks line alone unless that chat is its own.
    func testAKeptDashboardsBotWorkIsItsOwn() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        XCTAssertTrue(appState.botWork === appState.screenBotWork, "the one on screen's")
        let far = appState.act(onRuntime: kept.runtime) { appState.botWork }
        XCTAssertTrue(far === kept.runtime.botWork, "the kept dashboard's own")
        XCTAssertFalse(far === appState.screenBotWork)
        let scoped = await appState.actAcrossAwaits(onRuntime: kept.runtime) { appState.botWork }
        XCTAssertTrue(scoped === far, "across awaits too")
        XCTAssertTrue(appState.act(onRuntime: appState.runtimeOnScreen) { appState.botWork } === appState.screenBotWork)

        // Only the open chat's dashboard's work touches its Tasks line.
        XCTAssertTrue(appState.botWorkIsTheChatOnScreens, "the one on screen's chat")
        XCTAssertFalse(appState.act(onRuntime: kept.runtime) { appState.botWorkIsTheChatOnScreens },
                       "a kept dashboard's read isn't the open chat's")
        appState.farChat = FarChatOwner(dashboardID: mac.id, profile: "default")
        XCTAssertTrue(appState.act(onRuntime: kept.runtime) { appState.botWorkIsTheChatOnScreens },
                      "a far chat open there is its own")
        XCTAssertFalse(appState.botWorkIsTheChatOnScreens, "and isn't the one on screen's")
        appState.farChat = nil

        // A far chat that's a workstream's finds it in its own dashboard's
        // store, from any scope; the one on screen's never has it.
        let work = try XCTUnwrap(BotWorkSnapshot(response: [
            "ok": true, "policy": "strict", "bot": "Atlas", "bot_chat": "botchat",
            "counts": ["working": 1, "needs_you": 0, "ready": 0, "waiting": 0],
            "work": [["ref": "W1", "kind": "workstream", "status": "running", "title": "Login bug",
                      "session_id": "far-w1", "closed": false, "actions": ["send", "stop"]]],
        ], profile: "atlas"))
        kept.runtime.botWork.set(work)
        appState.activeSessionId = "far-w1"
        appState.farChat = FarChatOwner(dashboardID: mac.id, profile: "default")
        XCTAssertEqual(appState.activeWorkstream?.item.ref, "W1", "read on its own dashboard")
        XCTAssertEqual(appState.act(onRuntime: kept.runtime) { appState.activeWorkstream?.item.ref }, "W1")
        XCTAssertNotNil(appState.workstreamStoppedByComposer, "its Stop reaches it")
        XCTAssertNil(appState.screenBotWork.workstream(forSession: ["far-w1"]))
        XCTAssertEqual(appState.shownBotChat(byOpenChatToo: true).workstreamOf, "atlas", "the bar over its composer stands there too")
        XCTAssertEqual(appState.shownBotChat(byOpenChatToo: true).workstream, "far-w1")
        XCTAssertTrue(appState.isOnScreen(workstream: "far-w1", profile: "atlas", in: mac.id))
        XCTAssertFalse(appState.isOnScreen(workstream: "far-w1", profile: "atlas", in: nil), "not one of that id here")
        // One put away there, known only by its chat, goes by the profile
        // that chat is open on, not the screen's.
        appState.activeSessionId = "far-old"
        appState.farChat = FarChatOwner(dashboardID: mac.id, profile: "atlas")
        XCTAssertTrue(appState.isOnScreen(workstream: "far-old", profile: "atlas", in: mac.id))
        XCTAssertFalse(appState.isOnScreen(workstream: "far-old", profile: "default", in: mac.id))
        appState.activeSessionId = "far-w1"
        appState.farChat = nil
        XCTAssertNil(appState.activeWorkstream, "the one on screen's chat of that id isn't it")
        appState.activeSessionId = nil

        // The Chats search finds it there only, and says where: both
        // dashboards can have a bot of that name.
        func found(in dashboard: UUID?) -> BotWorkMatch? {
            var hit = SessionContentSearchHit(sessionID: "far-w1", lineageRootID: nil, title: "Login bug",
                                              snippet: SessionSearchSnippet(runs: []), lastActive: nil, isArchived: false)
            hit.profile = "atlas"
            hit.dashboardID = dashboard
            return appState.workstream(of: SessionContentSearchRow(hit: hit, session: nil))
        }
        XCTAssertEqual(found(in: mac.id)?.place, "Mac · Atlas · W1")
        XCTAssertNil(found(in: nil))
    }

    /// A far chat on another profile takes the kept socket on a client of
    /// its profile, as a profile switch does: its runtime is on that
    /// profile and the screen's isn't touched. Its followed chats settle
    /// when that connection goes, and only theirs.
    func testAKeptDashboardsChatOnAnotherProfileTakesItsSocket() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, mac, vps, outgoing, socket) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        XCTAssertTrue(kept.client === outgoing)
        let screenClient = appState.client

        // A chat left mid-reply there on its old profile keeps naming it.
        appState.backgroundChats = [BackgroundChat(
            sessionIDs: ["left-1"], durableSessionID: nil, title: "Left", dashboardID: mac.id,
            profile: "default", isBotChat: false, rows: [], streamingText: "Half"
        )]
        // So does the far chat open there now, as it hands the socket on.
        appState.activeSessionId = "far-open"
        appState.farChat = FarChatOwner(dashboardID: mac.id, profile: "default")
        let runtime = try XCTUnwrap(appState.keptRuntime(mac.id, on: "work"))
        let handed = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        XCTAssertEqual(handed.client.sessionProfile(for: "left-1"), "default", "its chats on the old profile keep it")
        XCTAssertEqual(handed.client.sessionProfile(for: "far-open"), "default", "the far chat on its old profile keeps it")
        appState.farChat = nil
        appState.backgroundChats = []
        XCTAssertTrue(runtime === kept.runtime, "the same runtime")
        XCTAssertFalse(handed.client === outgoing)
        XCTAssertEqual(handed.client.profile, "work")
        XCTAssertTrue(handed.client.isConnected)
        XCTAssertFalse(outgoing.isConnected)
        XCTAssertEqual(socket.closeCode, .invalid, "the socket stays open for the new profile")
        XCTAssertEqual(runtime.activeProfile, "work")
        XCTAssertTrue(runtime.client === handed.client)
        XCTAssertTrue(appState.client === screenClient, "the screen's client isn't touched")
        XCTAssertNotEqual(appState.activeProfile, "work")
        XCTAssertTrue(appState.keptRuntime(mac.id, on: "work") === runtime, "on its profile already, kept as it is")
        XCTAssertTrue(appState.keptDashboardRuntimes[mac.id]?.client === handed.client)

        // A far chat's deferred flush writes under its own profile, and
        // skips once its runtime has moved to another.
        appState.activeSessionId = "far-s"
        appState.messages = outgoingTranscript
        appState.farChat = FarChatOwner(dashboardID: mac.id, profile: "default")
        appState.schedulePresentationCacheFlush(for: "far-s")
        await appState.presentationCacheFlushOperationForTesting?.value
        appState.sessionPresentationCache.waitForPendingWrites()
        let farProbe = [ChatMessage(id: "a1", role: .assistant, content: "Outgoing answer", timestamp: "")]
        let farIDs = appState.presentationCacheSessionIDs(for: "far-s")
        XCTAssertEqual(appState.sessionPresentationCache.merge(farProbe, profile: "work", sessionIDs: farIDs).first?.timestamp, "",
                       "its runtime is on another profile now: nothing saved under it")
        appState.farChat = FarChatOwner(dashboardID: mac.id, profile: "work")
        appState.schedulePresentationCacheFlush(for: "far-s")
        await appState.presentationCacheFlushOperationForTesting?.value
        appState.sessionPresentationCache.waitForPendingWrites()
        XCTAssertEqual(appState.sessionPresentationCache.merge(farProbe, profile: "work", sessionIDs: farIDs).first?.timestamp, "ts-a1",
                       "saved under the far chat's profile, though scheduled on screen")
        // Scheduled for a chat on the runtime's profile, and run once the
        // chat open there is on another: skipped, though the runtime's
        // profile is still the one it was scheduled on.
        appState.activeSessionId = "far-p"
        appState.messages = outgoingTranscript
        appState.farChat = FarChatOwner(dashboardID: mac.id, profile: "work")
        appState.schedulePresentationCacheFlush(for: "far-p")
        appState.farChat = FarChatOwner(dashboardID: mac.id, profile: "default")
        await appState.presentationCacheFlushOperationForTesting?.value
        appState.sessionPresentationCache.waitForPendingWrites()
        let movedIDs = appState.presentationCacheSessionIDs(for: "far-p")
        XCTAssertEqual(appState.sessionPresentationCache.merge(farProbe, profile: "work", sessionIDs: movedIDs).first?.timestamp, "",
                       "the chat open there is on another profile: nothing saved under the runtime's")
        appState.farChat = nil

        // The same ids on two dashboards are two chats, each followed.
        func left(_ dashboardID: UUID) -> BackgroundChat {
            BackgroundChat(sessionIDs: ["shared"], durableSessionID: nil, title: "Shared", dashboardID: dashboardID,
                           profile: appState.activeProfile, isBotChat: false, rows: [], streamingText: "Half a reply")
        }
        let onMac = left(mac.id), onVPS = left(vps.id)
        let both = BackgroundChat.adding(onMac, to: BackgroundChat.adding(onVPS, to: []))
        XCTAssertEqual(both.count, 2)
        XCTAssertEqual(BackgroundChat.adding(left(mac.id), to: both).count, 2, "one copy per chat")
        XCTAssertTrue(onMac.isRunning && onVPS.isRunning)
        appState.backgroundChats = both
        // The pane's chat is this dashboard's, though the Mac's comes first.
        appState.besideChatIDs = ["shared"]
        XCTAssertEqual(appState.keptChat(answering: "shared")?.dashboardID, vps.id)
        appState.besideChatIDs = nil
        // Letting go of an idle chat lets go of this dashboard's only.
        let idleMac = left(mac.id), idleVPS = left(vps.id)
        idleMac.state.turnState = .idle
        idleVPS.state.turnState = .idle
        appState.backgroundChats = [idleMac, idleVPS]
        appState.letGoOfIdleFollowedChat(answering: ["shared"])
        XCTAssertEqual(appState.backgroundChats.map(\.dashboardID), [mac.id], "the Mac's, under the same ids, stays")
        appState.act(onRuntime: kept.runtime) { appState.letGoOfIdleFollowedChat(answering: ["shared"]) }
        XCTAssertTrue(appState.backgroundChats.isEmpty, "let go in its own dashboard's scope")
        appState.backgroundChats = both
        appState.dropKeptDashboardRuntime(mac.id, keepingLists: true)
        XCTAssertFalse(onMac.isRunning, "its connection gone, its reply is followed no more")
        XCTAssertTrue(onVPS.isRunning, "the screen's dashboard's goes on")
        appState.backgroundChats = []
    }

    func testTheChatsListShowsAKeptDashboardsChatsAndOpensThroughIt() async throws {
        final class Counts {
            var connects = 0; var mints = 0; var reads: [String] = []; var cronReads: [String] = []
            var farClient: ObjectIdentifier?; var statusReads: [String] = []
        }
        let counts = Counts()
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.connectClient = { _ in counts.connects += 1 }
        // The kept dashboard's registries, read by profile through its kept
        // connection; any other connection's read finds nothing running.
        operations.probeProfileActiveSessions = { client, profile in
            guard ObjectIdentifier(client) == counts.farClient else { return [] }
            counts.statusReads.append(profile)
            return profile == "atlas"
                ? [LiveSessionStatus(runtimeSessionId: "rt-atlas", storedSessionId: "atlas-1", status: "working")]
                : [LiveSessionStatus(runtimeSessionId: "rt-mac", storedSessionId: "mac-1", status: "waiting")]
        }
        operations.mintTicket = { _ in
            counts.mints += 1
            return "fresh-ticket"
        }
        let (appState, mac, vps, outgoing, _) = try await combinedDashboards(operations: operations)
        // The kept dashboard's roster is set by hand below: a read through
        // its connection that lands late finds no bots, so it can't link
        // the two Hermes by a Bot Chat (issue 3072).
        appState.keptDashboardBotRosterReader = { _ in BotRosterSnapshot(bots: [], supportsBotProtocol: true) }
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        XCTAssertEqual(appState.rememberedActiveProfile(for: mac.id) ?? "default", "default")
        appState.keptDashboardJSONReader = { bridge, path in
            XCTAssertTrue(bridge === kept.bridge, "read through the kept connection")
            if path == "/api/profiles" { return ["profiles": ["default", "atlas"]] }
            guard path.contains("/api/profiles/sessions") else { return [:] }
            if path.contains("source=cron") {
                // Its cron runs, read for twin evidence only (issue 2761).
                counts.cronReads.append(path)
                return ["sessions": path.contains("profile=atlas") ? [] : [
                    ["id": "cron-mac-1", "title": "Daily brief", "message_count": 2, "profile": "default", "last_active": 900],
                ]]
            }
            counts.reads.append(path)
            if path.contains("profile=atlas") {
                return ["sessions": [
                    ["id": "atlas-1", "title": "Garden", "message_count": 3, "profile": "atlas", "last_active": 1_500],
                ]]
            }
            return ["sessions": [
                ["id": "mac-1", "title": "Release prep", "message_count": 4, "profile": "default", "last_active": 2_000],
                ["id": "mac-2", "title": "Old", "message_count": 2, "profile": "default", "last_active": 1_000],
                ["id": "mac-3", "title": "Empty", "message_count": 0, "profile": "default", "last_active": 3_000],
            ]]
        }

        // Every one of its profiles, not only the one it last used (Eric,
        // 2026-11-16: All combines all of it).
        await appState.readOtherCombinedDashboardsChats()
        XCTAssertEqual(counts.reads.count, 2)
        XCTAssertTrue(counts.reads[0].contains("profile=default"), counts.reads[0])
        // Its cron runs' ids, every profile's few newest, for twin evidence
        // only: never listed (issue 2761).
        XCTAssertEqual(counts.cronReads.count, 2)
        XCTAssertTrue(counts.cronReads.allSatisfy { $0.contains("limit=\(AppState.combinedDashboardCronLimit)") })
        XCTAssertEqual(appState.combinedDashboardChats[mac.id]?.cronIDs, ["cron-mac-1"])
        XCTAssertFalse(appState.otherCombinedDashboardsChats(excluding: []).contains { $0.id == "cron-mac-1" })
        XCTAssertTrue(counts.reads[1].contains("profile=atlas"), counts.reads[1])
        XCTAssertEqual(appState.combinedDashboardChats[mac.id]?.profiles, ["default", "atlas"])
        XCTAssertEqual(appState.otherCombinedDashboardsChats(excluding: ["mac-2"]).map(\.id), ["mac-1", "atlas-1"],
                       "newest first across its profiles")
        // Its rows' Running and approval status (no-switch stage 4b): each
        // listed profile's registry, read through its kept connection.
        let farRows = appState.otherCombinedDashboardsChats(excluding: [])
        let macRow = try XCTUnwrap(farRows.first { $0.id == "mac-1" })
        let atlasRow = try XCTUnwrap(farRows.first { $0.id == "atlas-1" })
        let oldRow = try XCTUnwrap(farRows.first { $0.id == "mac-2" })
        XCTAssertNil(appState.sessionLiveStatus(atlasRow), "not read yet")
        counts.farClient = ObjectIdentifier(kept.client)
        kept.runtime.isConnected = true
        // Each read settles that dashboard's Lock Screen cards too.
        final class Snapshots { var taken: [String] = [] }
        let snapshots = Snapshots()
        appState.farLiveTurnActivitiesRegistrySnapshot = { _, profile, dashboard in
            snapshots.taken.append("\(dashboard)|\(profile)")
            return false
        }
        await appState.refreshFarLiveSessionStatusesIfDue()
        XCTAssertEqual(Set(counts.statusReads), ["default", "atlas"], "each listed profile, by name")
        XCTAssertEqual(Set(snapshots.taken), ["\(mac.id.uuidString)|default", "\(mac.id.uuidString)|atlas"])
        XCTAssertEqual(appState.sessionLiveStatus(atlasRow), .working)
        XCTAssertEqual(appState.v2RowStatus(for: atlasRow), .running)
        XCTAssertEqual(appState.sessionLiveStatus(macRow), .needsInput)
        XCTAssertNil(appState.sessionLiveStatus(oldRow))
        // Read again only after its interval.
        await appState.refreshFarLiveSessionStatusesIfDue()
        XCTAssertEqual(counts.statusReads.count, 2)
        // A chat at work there: read again at the list's own pace.
        await appState.refreshFarLiveSessionStatusesIfDue(now: Date().addingTimeInterval(AppState.farLiveStatusWorkingInterval))
        XCTAssertEqual(counts.statusReads.count, 4, "a working dashboard's read at the screen's pace")
        await appState.refreshFarLiveSessionStatusesIfDue(now: Date().addingTimeInterval(AppState.farLiveStatusInterval + 1))
        XCTAssertEqual(counts.statusReads.count, 6)
        // Its connection down: nothing it read last stands.
        kept.runtime.isConnected = false
        XCTAssertNil(appState.sessionLiveStatus(atlasRow))
        kept.runtime.isConnected = true
        counts.farClient = nil
        XCTAssertEqual(appState.combinedChatTarget(
            try XCTUnwrap(appState.otherCombinedDashboardsChats(excluding: []).first { $0.id == "atlas-1" }), in: mac.id
        ).profile, "atlas", "a row opens in its own profile")
        // Chats' strip: every dashboard's profiles in one row, each
        // dashboard's in Saved Dashboards order until arranged on Bots
        // Home, then in that order.
        appState.combinedBotsHomeOrder = []
        let strip = appState.combinedProfileStrip(own: ["default"])
        XCTAssertEqual(strip.map(\.id), [
            CombinedBotsHomeOrder.key(mac.id, "default"), CombinedBotsHomeOrder.key(mac.id, "atlas"),
            CombinedBotsHomeOrder.key(vps.id, "default"),
        ])
        XCTAssertEqual(strip.map(\.isOther), [true, true, false])
        appState.combinedBotsHomeOrder = [CombinedBotsHomeOrder.key(vps.id, "default"), CombinedBotsHomeOrder.key(mac.id, "atlas")]
        XCTAssertEqual(appState.combinedProfileStrip(own: ["default"]).map(\.profile), ["default", "atlas", "default"])
        XCTAssertEqual(appState.combinedProfileStrip(own: ["default"]).map(\.isOther), [false, true, true])
        // CarPlay's Voice list offers the same agents (no-switch stage 2):
        // another dashboard's carries it, and is named with it.
        let agents = CarPlayVoiceCoordinator.agents(in: appState)
        XCTAssertEqual(agents.map(\.profile), appState.combinedProfileStrip(own: appState.profiles).map(\.profile))
        XCTAssertEqual(agents.filter { $0.dashboardID == mac.id }.map(\.profile), ["atlas", "default"])
        XCTAssertFalse(agents.contains { $0.dashboardID == vps.id }, "the dashboard on screen's carry none")
        XCTAssertTrue(CarPlayVoiceCoordinator.agentTitle(CarPlayAgent(dashboardID: mac.id, profile: "atlas"), in: appState).hasPrefix("atlas"))
        // Its chats in the car are that agent's, from the kept read; with
        // no live mode set there, the car switches rather than calling it
        // in place (Classic voice talks through the chat on screen).
        XCTAssertEqual(CarPlayVoiceCoordinator.farChatList("atlas", in: mac.id, appState: appState).recent.map(\.sessionID), ["atlas-1"])
        XCTAssertFalse(appState.canStartLiveCallOnFarDashboard(mac.id, profile: "atlas"))
        XCTAssertNil(appState.voiceModeOnFarDashboard(mac.id, profile: "atlas"), "no mode to mark where it can't start")
        // Siri's profile phrases and the Shortcuts pickers: the other
        // dashboard's profiles, each id carrying its dashboard, named with
        // it; the one on screen's stay bare (no-switch stage 2).
        appState.persistSiriCombinedProfiles()
        let siri = ConduitProfileEntityQuery.combinedProfiles(appState.defaults)
        XCTAssertEqual(Set(siri.map(\.id)), [
            ConduitProfileEntity.farID(profile: "default", dashboardID: mac.id),
            ConduitProfileEntity.farID(profile: "atlas", dashboardID: mac.id),
        ])
        let atlas = try XCTUnwrap(siri.first { ConduitProfileEntity.parts(of: $0.id).profile == "atlas" })
        XCTAssertEqual(ConduitProfileEntity.parts(of: atlas.id).dashboardID, mac.id)
        XCTAssertTrue(atlas.displayName.hasPrefix("atlas"), atlas.displayName)
        XCTAssertEqual(ConduitProfileEntity.parts(of: "default").profile, "default")
        XCTAssertNil(ConduitProfileEntity.parts(of: "default").dashboardID, "a bare id is the dashboard in use's")
        XCTAssertNil(ConduitProfileEntity.parts(of: "me@example").dashboardID, "an @ not followed by a dashboard id is the name's")
        XCTAssertNil(ConduitProfileEntity.parts(of: "@\(mac.id.uuidString)").dashboardID)
        // A launch naming the dashboard on screen goes on as usual; one
        // naming a dashboard that can't take the call in place (not kept
        // live here) is left to the switch.
        let onScreen = PendingVoiceLaunchPolicy.makeSiriPendingIntent(profile: "default", dashboardID: vps.id)
        let handled = await appState.handledVoiceLaunchOnFarDashboard(onScreen)
        XCTAssertFalse(handled)
        let unnamed = PendingVoiceLaunchPolicy.makeSiriPendingIntent(profile: "default")
        let handledUnnamed = await appState.handledVoiceLaunchOnFarDashboard(unnamed)
        XCTAssertFalse(handledUnnamed)
        // One Hermes saved twice (a bot of each has the same Bot Chat): its
        // profile shows once, as this dashboard's, at the place its copy
        // was saved at, with no Bots Home drawn (issue 2640).
        func chatBot(_ name: String, _ chat: String) -> BotProfile {
            BotProfile(name: name, botTitle: nil, displayName: name.capitalized, profileDescription: "", model: nil,
                       provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false, appearanceColor: nil,
                       canonicalSession: BotCanonicalSession(id: chat, resolvedID: nil, lastActive: nil, preview: nil),
                       lastActive: nil)
        }
        let roster = appState.botRoster
        appState.botRoster = [chatBot("default", "c1")]
        appState.combinedDashboardBots[mac.id] = CombinedDashboardBots(
            client: ObjectIdentifier(outgoing), bots: [chatBot("default", "c1"), chatBot("atlas", "c2")], avatars: [:], at: Date()
        )
        appState.combinedBotsHomeOrder = [CombinedBotsHomeOrder.key(mac.id, "atlas"), CombinedBotsHomeOrder.key(mac.id, "default")]
        XCTAssertEqual(appState.combinedProfileStrip(own: ["default"]).map(\.id),
                       [CombinedBotsHomeOrder.key(mac.id, "atlas"), CombinedBotsHomeOrder.key(vps.id, "default")])
        appState.combinedDashboardBots[mac.id] = nil
        appState.botRoster = roster
        appState.combinedBotsHomeOrder = []
        // No bots anywhere: a chat both lists give is the same evidence,
        // so the profile still shows once (issue 2741).
        XCTAssertEqual(appState.combinedProfileStrip(own: ["default"]).count, 3, "two Hermes until something says otherwise")
        // A Hermes sharing only cron runs: the kept dashboard's cron ids
        // count as this one's cron rows do, so it's still one Hermes
        // (issue 2761); a cron id only one side lists says nothing.
        let ownCron = appState.cronSessions
        appState.cronSessions = [SessionSummary(id: "cron-run-7f3a", alternateIds: [], title: "Daily brief", model: "Hermes",
                                                updatedLabel: "now", profile: "default", source: .cron, isActive: false,
                                                isArchived: false, lineageRootId: nil)]
        XCTAssertFalse(appState.combinedHermesEvidence[mac.id]?.contains("cron-run-7f3a") ?? false)
        // Nothing yet links them: no list ids, waits or Bot Chats in common.
        // Said whole, so a failure names what did (issue 3072).
        let before = appState.combinedHermesEvidence
        let botChats = appState.shownBotRoster.compactMap(\.canonicalSession?.id)
            + appState.otherCombinedDashboardsBots.flatMap { $0.bots.compactMap(\.canonicalSession?.id) }
        XCTAssertTrue((before[mac.id] ?? []).isDisjoint(with: before[vps.id] ?? []),
                      "evidence: \(before), Bot Chats: \(botChats), waits: \(appState.needsYou.items.map(\.hostKey))")
        XCTAssertTrue(appState.otherCombinedDashboardsBots.isEmpty, "a late roster read: \(botChats)")
        do {
            let groups = appState.combinedHermesGroups
            XCTAssertNotEqual(groups[mac.id], groups[vps.id])
        }
        appState.combinedDashboardChats[mac.id]?.cronIDs = ["cron-run-7f3a", "42"]
        let evidence = appState.combinedHermesEvidence
        XCTAssertTrue(evidence[mac.id]?.contains("cron-run-7f3a") ?? false, "its cron runs are its evidence")
        XCTAssertTrue(evidence[vps.id]?.contains("cron-run-7f3a") ?? false, "as this one's cron rows are")
        XCTAssertFalse(evidence[mac.id]?.contains("42") ?? true, "never a placeholder number")
        do {
            let groups = appState.combinedHermesGroups
            XCTAssertEqual(groups[mac.id], groups[vps.id])
        }
        XCTAssertEqual(appState.combinedProfileStrip(own: ["default"]).count, 2, "its profile shows once")
        appState.combinedDashboardChats[mac.id]?.cronIDs = ["42"]
        appState.cronSessions = [SessionSummary(id: "42", alternateIds: [], title: "Daily brief", model: "Hermes",
                                                updatedLabel: "now", profile: "default", source: .cron, isActive: false,
                                                isArchived: false, lineageRootId: nil)]
        XCTAssertFalse(appState.combinedHermesEvidence[mac.id]?.contains("42") ?? false,
                       "a placeholder number any Hermes could give isn't evidence")
        XCTAssertFalse(appState.combinedHermesEvidence[vps.id]?.contains("42") ?? false)
        appState.cronSessions = ownCron
        appState.combinedDashboardChats[mac.id]?.cronIDs = []
        let ownSessions = appState.sessions
        appState.sessions = [SessionSummary(id: "mac-2", alternateIds: [], title: "Old", model: "Hermes", updatedLabel: "now",
                                            profile: "default", source: .chat, isActive: false, isArchived: false, lineageRootId: nil)]
        XCTAssertEqual(appState.combinedProfileStrip(own: ["default"]).map(\.id),
                       [CombinedBotsHomeOrder.key(mac.id, "atlas"), CombinedBotsHomeOrder.key(vps.id, "default")])
        do {
            let groups = appState.combinedHermesGroups
            XCTAssertEqual(groups[mac.id], groups[vps.id])
        }
        appState.sessions = ownSessions
        let rows = appState.otherCombinedDashboardsChats(excluding: ["mac-2", "atlas-1"])
        XCTAssertEqual(rows.map(\.id), ["mac-1"], "an empty chat and one this list holds stay out")
        // The Chats list shows them only in All: one profile's list is that
        // profile's own (Eric, 2026-11-16).
        XCTAssertTrue(appState.chatListCombinedChats(excluding: []).isEmpty, "not in one profile's list")
        let profiles = appState.profiles
        appState.profiles = ["default", "work"]
        appState.allProfilesChatsSettings[dashboard: vps.id].isOn = true
        XCTAssertEqual(appState.chatListCombinedChats(excluding: ["mac-2"]).map(\.id), ["mac-1", "atlas-1"], "in All")
        // A dashboard with one profile still offers All in a group, whose
        // other dashboards' profiles it lists (#2637 review).
        appState.profiles = ["default"]
        XCTAssertTrue(appState.allProfilesChatsAvailable)
        XCTAssertEqual(appState.chatListCombinedChats(excluding: ["mac-2"]).map(\.id), ["mac-1", "atlas-1"], "in All with one profile")
        appState.allProfilesChatsSettings[dashboard: vps.id] = AllProfilesChatsSettings.Dashboard()
        appState.profiles = profiles
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(appState.combinedChatDashboard(row), mac.id)
        XCTAssertEqual(appState.combinedChatBadge(row), V2DashboardBadge(letter: "M", colorIndex: 0, name: "Mac"))
        XCTAssertEqual(appState.rowProfile(row), appState.activeProfile, "not one of this dashboard's profiles")
        XCTAssertFalse(appState.isSessionPinned(row))
        XCTAssertFalse(appState.isSavedChatRow(row))
        XCTAssertFalse(appState.isOpenChatRow(row))
        var own = row
        own.combinedDashboardID = nil
        XCTAssertNil(appState.combinedChatDashboard(own), "this dashboard's own rows carry none")

        // Read again only past a minute, or on a pull.
        await appState.readOtherCombinedDashboardsChats()
        XCTAssertEqual(counts.reads.count, 2)
        await appState.readOtherCombinedDashboardsChats(force: true)
        XCTAssertEqual(counts.reads.count, 4)
        XCTAssertEqual(counts.cronReads.count, 2, "cron ids stand for half an hour on one connection")
        // With the phone's scene in the background no read runs, except
        // the one CarPlay's list of a far agent's chats asks for while the
        // car's voice screen is up.
        appState.isSceneActive = false
        let readsBefore = counts.reads.count
        await appState.readOtherCombinedDashboardsChats(force: true, only: mac.id)
        XCTAssertEqual(counts.reads.count, readsBefore)
        appState.isCarPlayVoiceSurfaceActive = true
        await appState.readOtherCombinedDashboardsChats(force: true, only: mac.id, forCar: true)
        XCTAssertGreaterThan(counts.reads.count, readsBefore, "the car's read runs")
        appState.isCarPlayVoiceSurfaceActive = false
        appState.isSceneActive = true
        // A failed read keeps what the list showed.
        let reader = try XCTUnwrap(appState.keptDashboardJSONReader)
        appState.keptDashboardJSONReader = { _, _ in throw URLError(.timedOut) }
        await appState.readOtherCombinedDashboardsChats(force: true)
        XCTAssertEqual(appState.otherCombinedDashboardsChats(excluding: []).map(\.id), ["mac-1", "atlas-1", "mac-2"])
        // One profile failing keeps that profile's rows, the other's fresh.
        appState.keptDashboardJSONReader = { bridge, path in
            if path.contains("profile=atlas") { throw URLError(.timedOut) }
            return try await reader(bridge, path)
        }
        await appState.readOtherCombinedDashboardsChats(force: true)
        XCTAssertEqual(appState.otherCombinedDashboardsChats(excluding: []).map(\.id), ["mac-1", "atlas-1", "mac-2"])
        appState.keptDashboardJSONReader = reader
        // Cron evidence past its half hour: one profile's cron read failing
        // keeps what the last full read gave, to read again next time;
        // every profile answering with none clears it (#2800 review).
        // The evidence comes from a full read that every profile answered
        // (issue 2810), not seeded by hand.
        appState.combinedDashboardChats[mac.id]?.cronIDs = []
        appState.combinedDashboardChats[mac.id]?.cronAt = .distantPast
        await appState.readOtherCombinedDashboardsChats(force: true)
        XCTAssertEqual(appState.combinedDashboardChats[mac.id]?.cronIDs, ["cron-mac-1"], "a full read records it")
        appState.combinedDashboardChats[mac.id]?.cronAt = .distantPast
        appState.keptDashboardJSONReader = { bridge, path in
            if path.contains("source=cron"), path.contains("profile=atlas") { throw URLError(.timedOut) }
            return try await reader(bridge, path)
        }
        await appState.readOtherCombinedDashboardsChats(force: true)
        XCTAssertEqual(appState.combinedDashboardChats[mac.id]?.cronIDs, ["cron-mac-1"])
        XCTAssertEqual(appState.combinedDashboardChats[mac.id]?.cronAt, .distantPast)
        appState.keptDashboardJSONReader = { bridge, path in
            if path.contains("source=cron") { return ["sessions": [Any]()] }
            return try await reader(bridge, path)
        }
        await appState.readOtherCombinedDashboardsChats(force: true)
        XCTAssertEqual(appState.combinedDashboardChats[mac.id]?.cronIDs, [])
        XCTAssertNotEqual(appState.combinedDashboardChats[mac.id]?.cronAt, .distantPast)
        appState.keptDashboardJSONReader = reader
        // A switch's seed stands against a read started before it (#2644
        // review), and gives way to one started after.
        let listed = try XCTUnwrap(appState.combinedDashboardChats[mac.id])
        appState.combinedDashboardChats[mac.id] = CombinedDashboardChats(
            bridge: listed.bridge, profiles: listed.profiles, sessions: [], at: .distantPast, seededAt: Date()
        )
        await appState.readOtherCombinedDashboardsChats(force: true, now: Date(timeIntervalSinceNow: -5))
        XCTAssertEqual(appState.combinedDashboardChats[mac.id]?.sessions.isEmpty, true, "the older read is stale")
        await appState.readOtherCombinedDashboardsChats()
        XCTAssertEqual(appState.otherCombinedDashboardsChats(excluding: []).map(\.id), ["mac-1", "atlas-1", "mac-2"])

        let target = appState.combinedChatTarget(row, in: mac.id)
        XCTAssertEqual(target.dashboardID, mac.id)
        XCTAssertEqual(target.profile, "default")
        XCTAssertEqual(target.sessionId, "mac-1")
        // Its push opens in place now (testANotificationFromAKeptDashboardOpensInPlaceThroughItsKeptConnection);
        // a switch there takes up its kept connection.
        await appState.switchDashboard(to: mac.id)
        await waitUntil { appState.activeDashboardID == mac.id && appState.client === outgoing }
        XCTAssertTrue(appState.client === outgoing, "switched to through the kept connection")
        XCTAssertEqual(counts.mints, 0, "no sign-in")
        XCTAssertTrue(appState.otherCombinedDashboardsChats(excluding: []).isEmpty, "on screen, its chats are this list's own")

        // A kept VPS (the fixture's VPS never signed in, so it's kept by
        // hand) lists its chats here; let go, they go.
        let vpsClient = try await openClient(vps.normalizedURL)
        appState.keep(KeptDashboardRuntime(
            client: vpsClient,
            bridge: DashboardTicketBridge(baseURL: vps.normalizedURL, dashboardID: vps.id),
            connection: vpsClient.connection,
            keptAt: Date()
        ), for: vps.id)
        appState.keptDashboardJSONReader = { _, _ in
            ["sessions": [["id": "vps-1", "title": "Deploy", "message_count": 3, "profile": "default", "last_active": 500]]]
        }
        await appState.readOtherCombinedDashboardsChats()
        XCTAssertEqual(appState.otherCombinedDashboardsChats(excluding: []).map(\.combinedDashboardID), [vps.id])
        // Its Pulse chat, as its feed names it, stays behind its Pulse.
        appState.combinedDashboardPulse[vps.id] = CombinedDashboardPulse(
            bridge: ObjectIdentifier(vpsClient), unseen: 0, homeChatID: "vps-1", profile: "default", at: Date()
        )
        XCTAssertTrue(appState.otherCombinedDashboardsChats(excluding: []).isEmpty)
        appState.combinedDashboardPulse[vps.id] = nil
        // Else as it last named it here.
        appState.pulseRememberedHomes[vps.id.uuidString] = "vps-1"
        XCTAssertTrue(appState.otherCombinedDashboardsChats(excluding: []).isEmpty, "the remembered home stays out too")
        appState.pulseRememberedHomes[vps.id.uuidString] = nil
        // One Hermes saved twice gives an id once: the first in Saved
        // Dashboards order keeps its row.
        let lab = SavedDashboard(id: UUID(), label: "Lab", normalizedURL: "https://127.0.0.3:1", combined: true)
        appState.savedDashboardRegistry.dashboards.append(lab)
        var twin = try XCTUnwrap(appState.combinedDashboardChats[vps.id]?.sessions.first)
        twin.combinedDashboardID = lab.id
        appState.combinedDashboardChats[lab.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(vpsClient), profiles: ["default"], sessions: [twin], at: Date()
        )
        XCTAssertEqual(appState.otherCombinedDashboardsChats(excluding: []).map(\.combinedDashboardID), [vps.id])
        appState.combinedDashboardChats[lab.id] = nil
        appState.letGoCombinedDashboard(vps.id)
        XCTAssertNil(appState.combinedDashboardChats[vps.id])
        XCTAssertTrue(appState.otherCombinedDashboardsChats(excluding: []).isEmpty)
    }

    /// Another combined dashboard's face on Chats' strip narrows All to
    /// that profile's chats there, in place: no switch, All on, only its
    /// rows listed. Leaving All, a switch, or that dashboard let go ends it;
    /// one not kept connected leaves the tap to switch as before.
    func testAFarFaceOnTheChatsStripNarrowsAllInPlace() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations)
        // Mac's Hermes lists the far profile: the switch carries its list.
        appState.profiles = ["default", "atlas"]
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.runtime(for: mac.id), "Mac is kept")
        kept.isConnected = true
        appState.allProfilesChatsSettings[dashboard: vps.id].isOn = false

        XCTAssertTrue(appState.focusChatsOnFarProfile("atlas", in: mac.id))
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch")
        XCTAssertTrue(appState.isAllProfilesChatsOn, "All carries the far rows")
        let focus = try XCTUnwrap(appState.chatsFarProfileInEffect)
        XCTAssertEqual(focus, ChatsFarProfileFocus(dashboardID: mac.id, profile: "atlas"))
        // A search under way keeps up with that profile's workstreams from
        // then on, the same words still in the field.
        let narrowed = appState.searchedWorkKey
        appState.followSearchedWork(true)
        XCTAssertEqual(appState.searchedWorkFollowed, ["\(mac.id.uuidString)\u{1F}atlas"])

        func row(_ id: String, _ profile: String, on dashboard: UUID?) -> SessionSummary {
            var row = SessionSummary(id: id, alternateIds: [], title: id, model: "Hermes", updatedLabel: "now",
                                     profile: profile, source: .chat, isActive: false, isArchived: false, lineageRootId: nil)
            row.combinedDashboardID = dashboard
            return row
        }
        let rows = [
            row("here", "atlas", on: nil),
            row("mac-atlas", "Atlas", on: mac.id),
            row("mac-default", "default", on: mac.id),
        ]
        XCTAssertEqual(V2ChatsView.rows(rows, onFarProfile: focus).map(\.id), ["mac-atlas"],
                       "its profile's chats there, under any spelling, and none of this dashboard's")
        XCTAssertEqual(V2ChatsView.rows(rows, onFarProfile: nil).map(\.id), rows.map(\.id))
        // A message match goes by where it was found: the list leaves a
        // workstream's chat to its bot, and holds only the chats it loaded.
        func match(_ profile: String?, on dashboard: UUID?) -> Bool {
            var hit = SessionContentSearchHit(sessionID: "said-there", lineageRootID: nil, title: "",
                                              snippet: SessionSearchSnippet(runs: []), lastActive: nil, isArchived: false)
            hit.profile = profile
            hit.dashboardID = dashboard
            return focus.lists(hit)
        }
        XCTAssertTrue(match("Atlas", on: mac.id))
        XCTAssertFalse(match("default", on: mac.id), "another profile there")
        XCTAssertFalse(match("atlas", on: nil), "that name on this dashboard")
        XCTAssertFalse(match(nil, on: nil), "the profile in use here")

        // All left: the far profile goes with it, and doesn't come back
        // with All.
        appState.setAllProfilesChatsOn(false)
        XCTAssertNil(appState.chatsFarProfile)
        appState.setAllProfilesChatsOn(true)
        XCTAssertNil(appState.chatsFarProfileInEffect)
        XCTAssertNotEqual(appState.searchedWorkKey, narrowed, "the list has the search follow All's again")
        appState.followSearchedWork(false)

        // A profile its Hermes no longer lists narrows nothing.
        XCTAssertTrue(appState.focusChatsOnFarProfile("atlas", in: mac.id))
        let listed = appState.combinedDashboardChats[mac.id]
        appState.combinedDashboardChats[mac.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(appState), profiles: ["default"], sessions: [], at: Date())
        XCTAssertNil(appState.chatsFarProfileInEffect, "a deleted far profile doesn't hide every chat")
        appState.combinedDashboardChats[mac.id] = listed

        // Its dashboard let go: gone, and it doesn't come back with it.
        XCTAssertTrue(appState.focusChatsOnFarProfile("atlas", in: mac.id))
        appState.letGoCombinedDashboard(mac.id)
        XCTAssertNil(appState.chatsFarProfile, "a dashboard no longer kept narrows nothing")
        XCTAssertFalse(appState.focusChatsOnFarProfile("atlas", in: mac.id), "not kept: the tap switches")
        XCTAssertFalse(appState.focusChatsOnFarProfile("default", in: vps.id), "the one on screen is a profile pick")
    }

    /// Projects lists the dashboard on screen's projects only: Chats
    /// narrowed to another dashboard's profile switches there as Projects
    /// shows, so the list is the selected face's (it showed the dashboard
    /// under it, Michel 2026-12-21). With no narrowing nothing switches.
    func testProjectsShownOverAFarProfileSwitchesToItsDashboard() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations)
        // Mac's Hermes lists the far profile: the switch carries its list.
        appState.profiles = ["default", "atlas"]
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.runtime(for: mac.id), "Mac is kept")
        kept.isConnected = true
        appState.allProfilesChatsSettings[dashboard: vps.id].isOn = false

        let none = await appState.switchToFarProfileForProjects()
        XCTAssertFalse(none, "no far profile: Projects stays on the dashboard on screen")
        XCTAssertEqual(appState.activeDashboardID, vps.id)

        XCTAssertTrue(appState.focusChatsOnFarProfile("atlas", in: mac.id))
        XCTAssertEqual(appState.activeDashboardID, vps.id, "Chats narrows in place")
        // A switch that stops leaves the far dashboard's remembered profile
        // as it was: it is written only as a quiet switch commits.
        let rememberedBefore = appState.rememberedActiveProfile(for: mac.id)
        // Back to Sessions before it commits: nothing switches, and Chats
        // keeps its narrowing.
        let left = await appState.switchToFarProfileForProjects(stillShowsProjects: { false })
        XCTAssertFalse(left, "Projects left: no switch")
        XCTAssertEqual(appState.activeDashboardID, vps.id)
        XCTAssertNotNil(appState.chatsFarProfileInEffect, "Sessions keeps its narrowing")
        XCTAssertEqual(appState.rememberedActiveProfile(for: mac.id), rememberedBefore, "Projects left")
        // A face tapped on any strip while it was pending is the newer
        // pick: nothing switches either (the view's own check).
        let barDefaults = makeScratchDefaults("ProjectsSwitchStillWanted")
        barDefaults.set("projects", forKey: V2ChatsView.presentationKey)
        barDefaults.set(true, forKey: V2SessionsBarPreferences.showsProjectsKey)
        let stillWanted = V2ChatsView.projectsSwitchStillWanted(defaults: barDefaults)
        XCTAssertTrue(stillWanted(), "Projects shown, no newer pick")
        V2ProfileStrip.farPickGeneration += 1
        XCTAssertFalse(stillWanted(), "a newer far pick")
        let superseded = await appState.switchToFarProfileForProjects(stillShowsProjects: stillWanted)
        XCTAssertFalse(superseded, "a newer pick: no switch")
        XCTAssertEqual(appState.activeDashboardID, vps.id)
        XCTAssertNotNil(appState.chatsFarProfileInEffect)
        XCTAssertEqual(appState.rememberedActiveProfile(for: mac.id), rememberedBefore, "a newer pick")
        // Chats left for another tab (Tasks, Settings) while it was
        // pending: nothing switches, as on going back to Sessions.
        let beforeTabLeft = V2ChatsView.projectsSwitchStillWanted(defaults: barDefaults)
        XCTAssertTrue(beforeTabLeft(), "Projects shown on Chats")
        V2ChatsView.projectsLeftGeneration += 1
        XCTAssertFalse(beforeTabLeft(), "Chats left for another tab")
        let tabLeft = await appState.switchToFarProfileForProjects(stillShowsProjects: beforeTabLeft)
        XCTAssertFalse(tabLeft, "another tab: no switch")
        XCTAssertEqual(appState.activeDashboardID, vps.id)
        XCTAssertNotNil(appState.chatsFarProfileInEffect)
        XCTAssertEqual(appState.rememberedActiveProfile(for: mac.id), rememberedBefore, "another tab")
        let sessionsAgain = V2ChatsView.projectsSwitchStillWanted(defaults: barDefaults)
        barDefaults.set("sessions", forKey: V2ChatsView.presentationKey)
        XCTAssertFalse(sessionsAgain(), "Projects left")
        // Under any call (a Watch call here) nothing switches, and the
        // far dashboard's remembered profile stays as it was.
        appState.isWatchVoiceCallActive = true
        let underCall = await appState.switchToFarProfileForProjects()
        XCTAssertFalse(underCall, "a call: no switch")
        XCTAssertEqual(appState.activeDashboardID, vps.id)
        XCTAssertNotNil(appState.chatsFarProfileInEffect)
        XCTAssertEqual(appState.rememberedActiveProfile(for: mac.id), rememberedBefore)
        appState.isWatchVoiceCallActive = false
        // A call that opens as the switch commits (after the profile read
        // and the checks before the hop) stops it there, and nothing is
        // remembered for the far dashboard.
        var asked = 0
        let callAtCommit = await appState.switchToFarProfileForProjects(stillShowsProjects: { [weak appState] in
            asked += 1
            // The first ask is before the hop; the next is the commit's.
            if asked == 2 { appState?.isWatchVoiceCallActive = true }
            return true
        })
        XCTAssertEqual(asked, 2, "asked before the hop and as it commits")
        XCTAssertFalse(callAtCommit, "a call opened as it commits: no switch")
        XCTAssertEqual(appState.activeDashboardID, vps.id)
        XCTAssertNotNil(appState.chatsFarProfileInEffect)
        XCTAssertEqual(appState.rememberedActiveProfile(for: mac.id), rememberedBefore, "a call at the commit")
        appState.isWatchVoiceCallActive = false
        // A New Project form opened on the dashboard on screen, before the
        // switch lands.
        let formScope = appState.projectCreateScope
        let switched = await appState.switchToFarProfileForProjects()
        XCTAssertTrue(switched)
        // Its Create after the switch makes nothing on the far dashboard.
        XCTAssertTrue(appState.projectCreateScopeMoved(formScope))
        let made = await appState.createProject(name: "Atlas", folders: ["/work/atlas"], idea: "an idea", openedOn: formScope)
        XCTAssertEqual(made, .failed(AppState.projectCreateScopeMovedMessage),
                       "a form opened on another dashboard sends nothing to this one")
        XCTAssertFalse(appState.projectCreateScopeMoved(appState.projectCreateScope))
        XCTAssertEqual(appState.activeDashboardID, mac.id, "Projects lists the far dashboard's projects")
        XCTAssertTrue(appState.profilesMatch(appState.activeProfile, "atlas"), "on the face's profile")
        XCTAssertNil(appState.chatsFarProfileInEffect, "the narrowing ends with the switch")
        XCTAssertFalse(appState.isAllProfilesChatsOn, "its All off, as a far pick leaves it")
        appState.allProfilesChatsSettings[dashboard: vps.id] = AllProfilesChatsSettings.Dashboard()
        appState.allProfilesChatsSettings[dashboard: mac.id] = AllProfilesChatsSettings.Dashboard()
    }

    /// A far face on Tasks' strip shows that dashboard's profile in place:
    /// what Tasks reads and does runs on its kept runtime, its profile and
    /// a bot state of its own, so its jobs never land on the screen's bot,
    /// and a Task made inside carries the scope on. The dashboard let go
    /// ends it.
    func testAFarFaceOnTheTasksStripShowsItsTasksInPlace() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations)
        // Mac's Hermes lists the far profile: the switch carries its list.
        appState.profiles = ["default", "atlas"]
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.runtime(for: mac.id), "Mac is kept")
        kept.isConnected = true
        let screenProfile = appState.activeProfile
        appState.cronJobs = [CronJob(enabled: true, id: "here", scheduleDisplay: "every 1h")]

        XCTAssertNil(appState.tasksScope)
        XCTAssertTrue(appState.focusTasksOnFarProfile("atlas", in: mac.id))
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch")
        XCTAssertEqual(appState.tasksFarProfileInEffect, ChatsFarProfileFocus(dashboardID: mac.id, profile: "atlas"))
        XCTAssertEqual(appState.tasksDashboardID, mac.id)

        // Read on its runtime, its profile and its own jobs.
        let (dashboard, profile, jobs) = appState.readingTasksRuntime {
            (appState.activeDashboardID, appState.activeProfile, appState.cronJobs.map(\.id))
        }
        XCTAssertEqual(dashboard, mac.id)
        XCTAssertEqual(profile, "atlas")
        XCTAssertEqual(jobs, [], "the screen's jobs aren't the far profile's")
        appState.readingTasksRuntime {
            appState.cronJobs = [CronJob(enabled: true, id: "there", scheduleDisplay: "every 2h")]
        }
        XCTAssertEqual(appState.cronJobs.map(\.id), ["here"], "the far profile's jobs never land on the screen's bot")
        XCTAssertEqual(appState.activeProfile, screenProfile)
        XCTAssertEqual(appState.readingTasksRuntime { appState.cronJobs.map(\.id) }, ["there"])

        // Across awaits, and in a Task made inside.
        let (farProfile, spawned) = await appState.actingOnTasksRuntime {
            let profile = appState.activeProfile
            let spawned = await Task { @MainActor in appState.cronJobs.map(\.id) }.value
            return (profile, spawned)
        }
        XCTAssertEqual(farProfile, "atlas")
        XCTAssertEqual(spawned, ["there"])
        // Off Tasks (the drawer's sheets), the one on screen's.
        XCTAssertEqual(appState.readingTasksRuntime(if: false) { appState.cronJobs.map(\.id) }, ["here"])

        // A task opened for the one on screen (a Pulse card) shows its board.
        appState.kanbanTaskOpenRequest = KanbanTaskOpenRequest(taskID: "t1", dashboardID: vps.id)
        XCTAssertNil(appState.tasksFarProfile, "the request's dashboard's board shows")
        appState.kanbanTaskOpenRequest = nil

        // A sheet opened on the far profile saves there or nowhere.
        XCTAssertTrue(appState.focusTasksOnFarProfile("atlas", in: mac.id))
        let openedOn = appState.tasksFocus(ifReads: true)
        XCTAssertEqual(openedOn, ChatsFarProfileFocus(dashboardID: mac.id, profile: "atlas"))
        XCTAssertNil(appState.tasksFocus(ifReads: false), "a sheet from elsewhere is the one on screen's")
        appState.clearTasksFarProfile()
        XCTAssertFalse(appState.onTasksRuntime(openedOn: openedOn) { XCTFail("never runs on the one on screen") },
                       "its far profile gone, nothing saved to the one on screen")
        XCTAssertTrue(appState.onTasksRuntime(openedOn: nil) {})

        // A switch to another dashboard ends it.
        XCTAssertTrue(appState.focusTasksOnFarProfile("atlas", in: mac.id))
        await appState.switchDashboard(to: mac.id)
        XCTAssertNil(appState.tasksFarProfile, "the one switched to shows its own Tasks")
        await appState.switchDashboard(to: vps.id)
        try XCTUnwrap(appState.runtime(for: mac.id), "Mac is kept again").isConnected = true
        // A switch retires the screen's jobs (retireCronJobsForDashboardSwitch); VPS's read lands again.
        appState.cronJobs = [CronJob(enabled: true, id: "here", scheduleDisplay: "every 1h")]

        // The dashboard let go ends it.
        XCTAssertTrue(appState.focusTasksOnFarProfile("atlas", in: mac.id))
        appState.letGoCombinedDashboard(mac.id)
        XCTAssertNil(appState.tasksFarProfile)
        XCTAssertNil(appState.tasksScope)
        XCTAssertEqual(appState.readingTasksRuntime { appState.cronJobs.map(\.id) }, ["here"])
        XCTAssertFalse(appState.focusTasksOnFarProfile("atlas", in: mac.id), "not kept: the tap switches")
        XCTAssertFalse(appState.focusTasksOnFarProfile("default", in: vps.id), "the one on screen is a profile pick")
    }

    /// A read whose profile list no longer has the far profile Chats or
    /// Tasks shows ends both for good, so the profile made again later
    /// under the same name doesn't bring them back untapped.
    func testAFarProfileItsHermesNoLongerListsEndsBothFocuses() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.runtime(for: mac.id), "Mac is kept")
        kept.isConnected = true
        XCTAssertTrue(appState.focusChatsOnFarProfile("atlas", in: mac.id))
        XCTAssertTrue(appState.focusTasksOnFarProfile("atlas", in: mac.id))

        // Still listed (any spelling): both stand.
        appState.combinedDashboardChats[mac.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(appState), profiles: ["default", "Atlas"], sessions: [], at: Date())
        appState.endFarFocusesNoLongerListed(on: mac.id)
        XCTAssertNotNil(appState.chatsFarProfile)
        XCTAssertNotNil(appState.tasksFarProfile)

        // Another dashboard's read leaves them alone.
        appState.endFarFocusesNoLongerListed(on: vps.id)
        XCTAssertNotNil(appState.chatsFarProfile)

        // Gone from its Hermes: both end, and stay ended once it's back.
        appState.combinedDashboardChats[mac.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(appState), profiles: ["default"], sessions: [], at: Date())
        appState.endFarFocusesNoLongerListed(on: mac.id)
        XCTAssertNil(appState.chatsFarProfile)
        XCTAssertNil(appState.tasksFarProfile)
        appState.combinedDashboardChats[mac.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(appState), profiles: ["default", "atlas"], sessions: [], at: Date())
        XCTAssertNil(appState.chatsFarProfileInEffect)
        XCTAssertNil(appState.tasksFarProfileInEffect)
    }

    /// What the phone shares goes to the dashboard it was turned on for
    /// through that one's kept connection while another combined one is on
    /// screen, and through none once it's let go (the pass then pauses).
    func testSharedPhoneDataGoesThroughAKeptDashboardsConnection() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        XCTAssertTrue(appState.contextUploadBridge(for: vps.id) === appState.dashboardTicketBridge, "the one on screen's")
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id], "Mac is kept")
        let runtime = try XCTUnwrap(appState.runtime(for: mac.id))
        runtime.isConnected = false
        XCTAssertNil(appState.contextUploadBridge(for: mac.id), "a kept connection that's down takes nothing")
        runtime.isConnected = true
        XCTAssertTrue(appState.contextUploadBridge(for: mac.id) === kept.bridge, "its kept connection, no switch")
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch")
        appState.letGoCombinedDashboard(mac.id)
        XCTAssertNil(appState.contextUploadBridge(for: mac.id), "let go: nothing to send through")
    }

    /// A strip chip whose profile its Hermes deleted since the last read
    /// switches nothing, leaves the strip and its chats and waits go;
    /// neither dashboard's All changes, and a switch whose own list
    /// doesn't name the profile leaves its All as it was (issue 2646).
    func testAStaleProfileChipOfAKeptDashboardSwitchesNothingAndLeavesTheStrip() async throws {
        final class Lists {
            var profiles: [String] = ["default", "atlas"]
            var fails = false
            var reads = 0
            var duringAtlasWaits: (@MainActor () -> Void)?
        }
        final class Loaded { weak var app: AppState?; var profiles: [String]? }
        let lists = Lists()
        let loaded = Loaded()
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.mintTicket = { _ in "fresh-ticket" }
        // The switch's own profile list, as its Hermes gives it.
        operations.loadProfiles = { if let profiles = loaded.profiles { loaded.app?.profiles = profiles } }
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations)
        loaded.app = appState
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        appState.keptDashboardJSONReader = { bridge, path in
            XCTAssertTrue(bridge === kept.bridge, "read through the kept connection")
            if path.contains(NeedsYouStore.path) {
                guard path.contains("profile=atlas") else { return ["waiting": []] }
                if let during = lists.duringAtlasWaits { await MainActor.run { during() } }
                return ["waiting": [[
                    "id": "w2", "kind": "approval", "session_ids": ["atlas-1"],
                    "title": "Garden", "summary": "water", "at": 1_000,
                ]]]
            }
            if path == "/api/profiles" {
                lists.reads += 1
                if lists.fails { throw URLError(.timedOut) }
                return ["profiles": lists.profiles]
            }
            guard path.contains("/api/profiles/sessions") else { return [:] }
            let profile = path.contains("profile=atlas") ? "atlas" : "default"
            return ["sessions": [
                ["id": "\(profile)-1", "title": "T", "message_count": 3, "profile": profile, "last_active": 1_500],
            ]]
        }
        await appState.readOtherCombinedDashboardsChats()
        appState.combinedBotsHomeOrder = []
        XCTAssertEqual(appState.combinedProfileStrip(own: ["default"]).map(\.id), [
            CombinedBotsHomeOrder.key(mac.id, "default"), CombinedBotsHomeOrder.key(mac.id, "atlas"),
            CombinedBotsHomeOrder.key(vps.id, "default"),
        ])
        appState.needsYou.applyOther(
            [NeedsYouItem(waitID: "w-atlas", profile: "atlas", kind: .approval, sessionIDs: ["atlas-1"])],
            profile: "atlas", dashboardID: mac.id, isOpenChat: { _ in false }
        )
        XCTAssertEqual(appState.needsYou.otherDashboards[mac.id]?.count, 1)
        appState.allProfilesChatsSettings[dashboard: vps.id].isOn = true
        appState.allProfilesChatsSettings[dashboard: mac.id].isOn = true

        // Still listed, read anew at the tap though the last list is fresh.
        let readsBefore = lists.reads
        let listed = await appState.combinedProfileStillListed("Atlas", in: mac.id)
        XCTAssertTrue(listed)
        XCTAssertEqual(lists.reads, readsBefore + 1, "asked anew at the tap")
        // No list to be had says nothing against the chip.
        lists.fails = true
        let unread = await appState.combinedProfileStillListed("atlas", in: mac.id)
        XCTAssertTrue(unread)
        lists.fails = false

        // Still listed, but a newer far pick replaced this one while the
        // list was read (a strip's generation moved on, #3301): nothing
        // switches, and the profile isn't remembered for a later visit.
        let rememberedBefore = appState.rememberedActiveProfile(for: mac.id)
        let stale = await appState.switchForCombinedProfile(in: mac.id, profile: "atlas", stillWanted: { false })
        XCTAssertFalse(stale)
        XCTAssertEqual(appState.activeDashboardID, vps.id, "a replaced pick switches nothing")
        XCTAssertEqual(appState.rememberedActiveProfile(for: mac.id), rememberedBefore, "nor is it remembered there")

        // Deleted on Mac's Hermes since, after a visit there left it
        // remembered.
        appState.rememberActiveProfile("atlas", for: mac.id)
        lists.profiles = ["default"]
        let switched = await appState.switchForCombinedProfile(in: mac.id, profile: "atlas")
        XCTAssertFalse(switched)
        XCTAssertEqual(appState.activeDashboardID, vps.id, "nothing switches")
        XCTAssertNil(appState.rememberedActiveProfile(for: mac.id), "nor resumes there on it later")
        XCTAssertTrue(appState.allProfilesChatsSettings[dashboard: mac.id].isOn, "its All stays on")
        XCTAssertTrue(appState.allProfilesChatsSettings[dashboard: vps.id].isOn, "this one's too")
        XCTAssertEqual(appState.combinedProfileStrip(own: ["default"]).map(\.id), [
            CombinedBotsHomeOrder.key(mac.id, "default"), CombinedBotsHomeOrder.key(vps.id, "default"),
        ], "the chip leaves the strip")
        XCTAssertEqual(appState.combinedDashboardChats[mac.id]?.sessions.map(\.id), ["default-1"], "its chats leave All")
        XCTAssertNil(appState.needsYou.otherDashboards[mac.id], "its waits leave Needs you")

        // A waits pass that read the old list before the tap brings none
        // of its waits back.
        lists.profiles = ["default", "atlas"]
        appState.keptDashboardProfiles[mac.id]?.at = .distantPast
        lists.duringAtlasWaits = { appState.keptDashboardProfiles[mac.id]?.profiles = ["default"] }
        await appState.readOtherCombinedDashboardsNeedsYou()
        XCTAssertNil(appState.needsYou.otherDashboards[mac.id], "the deleted profile's wait stays out")
        lists.duringAtlasWaits = nil

        // Listed when tapped, but not by the switch's own list: its All
        // stays as it was and nothing is picked.
        loaded.profiles = ["default"]
        let landed = await appState.switchForCombinedProfile(in: mac.id, profile: "atlas")
        XCTAssertFalse(landed)
        XCTAssertEqual(appState.activeDashboardID, mac.id)
        XCTAssertTrue(appState.allProfilesChatsSettings[dashboard: mac.id].isOn, "its All stays on")
        appState.allProfilesChatsSettings[dashboard: vps.id] = AllProfilesChatsSettings.Dashboard()
        appState.allProfilesChatsSettings[dashboard: mac.id] = AllProfilesChatsSettings.Dashboard()
    }

    /// Group Chats in a combined group: another dashboard's rooms, read
    /// through its kept connection, show beside this dashboard's, and a
    /// room shows once, under the dashboard you talk in it from: the one
    /// whose Hermes hosts it, else the first with a copy (Eric, 2026-11-20:
    /// who you were in a room went with the dashboard on screen).
    func testGroupChatsShowEveryCombinedDashboardsRoomsOnceEach() async throws {
        final class Counts { var rooms = 0 }
        let counts = Counts()
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.mintTicket = { _ in "fresh-ticket" }
        let (appState, mac, vps, outgoing, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        func room(_ id: String, _ members: [String], updated: Double = 1) -> GroupRoom {
            GroupRoom(roomID: id, name: id.capitalized,
                      members: members.map { GroupMember(memberID: $0, profile: $0, handle: $0, displayName: nil, target: [:], extra: [:]) },
                      authorityGatewayID: "gw", authorityEpoch: 1, revision: 1, createdAt: 0, updatedAt: updated,
                      disbandedAt: nil, latestSeq: nil)
        }
        func copy(_ id: String, _ members: [String]) -> [String: Any] {
            ["room_id": id, "name": id.capitalized, "link": "lk-\(id)", "from": "Sam", "status": "started",
             "members": members.map { ["member_id": $0, "handle": $0] }, "yours": [[String: Any]](),
             "state": ["working": false] as [String: Any], "last_seq": 1, "updated_at": 1.0]
        }
        // Mac hosts "trip" (its bot and one of VPS' over the own Link) and
        // "plans", and has a copy of Sam's "zoo"; VPS has copies of "trip"
        // and "zoo".
        appState.keptDashboardRoomsReader = { client in
            XCTAssertTrue(client === outgoing, "read through the kept client")
            counts.rooms += 1
            return [room("trip", ["raiden", "furina"], updated: 2), room("plans", ["raiden"], updated: 3)]
        }
        appState.keptDashboardJSONReader = { _, path in
            if path == NotifierPluginStatus.path { return ["ok": true, "capabilities": [RoomCopiesClient.capability]] }
            if path == RoomCopiesClient.path { return ["ok": true, "copies": [copy("zoo", ["sam-bot", "nahida"])]] }
            throw URLError(.badURL)
        }
        await appState.readOtherCombinedDashboardsRooms()
        XCTAssertEqual(counts.rooms, 1)
        XCTAssertEqual(appState.combinedDashboardRooms[mac.id]?.rooms.map(\.roomID), ["trip", "plans"])
        XCTAssertEqual(appState.combinedDashboardRooms[mac.id]?.copies.map(\.roomID), ["zoo"])
        // Read again only past a minute; a failed read keeps what it showed.
        await appState.readOtherCombinedDashboardsRooms()
        XCTAssertEqual(counts.rooms, 1)
        appState.keptDashboardRoomsReader = { _ in throw URLError(.timedOut) }
        await appState.readOtherCombinedDashboardsRooms(force: true)
        XCTAssertEqual(appState.combinedDashboardRooms[mac.id]?.rooms.map(\.roomID), ["trip", "plans"])
        // A read out while Mac is opened and left again (kept anew, on the
        // same client) doesn't replace the lists that visit showed (#3049).
        appState.keptDashboardRoomsReader = { _ in
            if let kept = appState.keptDashboardRuntimes[mac.id] {
                appState.keptDashboardRuntimes[mac.id] = KeptDashboardRuntime(
                    client: kept.client, bridge: kept.bridge, connection: kept.connection,
                    keptAt: kept.keptAt.addingTimeInterval(1), runtime: kept.runtime)
            }
            return [room("stale", ["raiden"])]
        }
        await appState.readOtherCombinedDashboardsRooms(force: true)
        XCTAssertEqual(appState.combinedDashboardRooms[mac.id]?.rooms.map(\.roomID), ["trip", "plans"],
                       "a read started before the dashboard was kept again is dropped")
        XCTAssertTrue(appState.keptDashboardRuntimes[mac.id]?.client === outgoing, "still kept on the same client")
        appState.keptDashboardRoomsReader = { _ in throw URLError(.timedOut) }

        appState.notifierPlugin = NotifierPluginStatus(state: .reported(
            version: NotifierPluginStatus.recommendedVersion, capabilities: [RoomCopiesClient.capability]))
        appState.groupChatPhase = .available
        appState.groupRoomsListed = true
        appState.groupRooms = [room("standup", ["furina"])]
        let vpsCopies = [copy("trip", ["raiden", "furina"]), copy("zoo", ["sam-bot", "nahida"]), copy("solo", ["sam-bot"])]
        appState.linkedRoomCopies = LinkedRoomCopies(dashboardID: vps.id, copies: vpsCopies.compactMap(RoomCopiesClient.copy))
        // The one on screen's rooms are kept as it shows them, so leaving it
        // shows them at once, and stand as unread, so they're read anew there.
        await appState.readOtherCombinedDashboardsRooms()
        XCTAssertEqual(appState.combinedDashboardRooms[vps.id]?.rooms.map(\.roomID), ["standup"])
        XCTAssertEqual(appState.combinedDashboardRooms[vps.id]?.copies.map(\.roomID), ["trip", "zoo", "solo"])
        XCTAssertEqual(appState.combinedDashboardRooms[vps.id]?.at, .distantPast)
        // VPS' copy of Mac's "trip" leaves for Mac's own room, and its copy
        // of Sam's "zoo" for Mac's, which comes first in Saved Dashboards.
        XCTAssertEqual(appState.shownLinkedRoomCopyRows.map(\.roomID), ["solo"])
        let tiles = appState.otherCombinedDashboardsRoomTiles
        XCTAssertEqual(tiles.map(\.roomID), ["trip", "plans", "zoo"], "Mac's as Mac shows them: its rooms, then its copies")
        XCTAssertEqual(Set(tiles.map(\.dashboardID)), [mac.id])
        if case .hosted = tiles[0].kind {} else { XCTFail("Mac's own room opens as Mac's") }
        if case .copy = tiles[2].kind {} else { XCTFail("Sam's room opens from Mac's copy") }
        // Mac comes before VPS in Saved Dashboards, so its group chats show
        // before VPS' own, in Mac's own room order: opening one, in place
        // or through a switch, moves nothing (Eric, 2026-11-21).
        let macOrderKey = BotOrder.roomStorageKey(scope: AppState.dashboardPreferenceBucket(mac.id))
        BotOrder(names: ["plans", "trip"], kind: .rooms).save(to: appState.defaults, key: macOrderKey)
        let around = appState.combinedRoomTilesAroundThisDashboard
        XCTAssertEqual(around.before.map(\.roomID), ["plans", "trip", "zoo"])
        XCTAssertTrue(around.after.isEmpty)
        // Saved after VPS, Mac's go after VPS' own instead; Sam's "zoo"
        // now shows from VPS' copy, VPS being the first with one.
        let savedOrder = appState.savedDashboardRegistry
        appState.savedDashboardRegistry = SavedDashboardRegistry(activeDashboardID: vps.id, dashboards: Array(savedOrder.dashboards.reversed()))
        let aroundAfter = appState.combinedRoomTilesAroundThisDashboard
        XCTAssertTrue(aroundAfter.before.isEmpty)
        XCTAssertEqual(aroundAfter.after.map(\.roomID), ["plans", "trip"])
        XCTAssertEqual(appState.shownLinkedRoomCopyRows.map(\.roomID), ["zoo", "solo"])
        appState.savedDashboardRegistry = savedOrder
        appState.defaults.removeObject(forKey: macOrderKey)
        // A room id another Hermes uses for another room (no member shared)
        // is not the same room.
        appState.linkedRoomCopies = LinkedRoomCopies(dashboardID: vps.id,
                                                     copies: [copy("plans", ["sam-bot"])].compactMap(RoomCopiesClient.copy))
        XCTAssertEqual(appState.shownLinkedRoomCopyRows.map(\.roomID), ["plans"])
        // One Hermes saved at two addresses: a room both list shows once,
        // as this dashboard's.
        appState.groupRooms = [room("plans", ["raiden"])]
        XCTAssertFalse(appState.otherCombinedDashboardsRoomTiles.contains { $0.roomID == "plans" })
        // Out of the group, its rooms go.
        appState.forgetCombinedDashboardLists(mac.id)
        XCTAssertTrue(appState.otherCombinedDashboardsRoomTiles.isEmpty)
        appState.linkedRoomCopies = nil
        appState.groupRooms = []
        appState.groupRoomsListed = false
        appState.groupChatPhase = .idle
    }

    /// A dropped dashboard keeps its last copies on Bots Home, but one last
    /// read working no longer says Talking now, as its hosted rooms don't
    /// (issue 3873).
    func testADroppedDashboardsWorkingCopyStopsTalking() async throws {
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.mintTicket = { _ in "fresh-ticket" }
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        appState.keptDashboardRoomsReader = { _ in [] }
        let zoo: [String: Any] = [
            "room_id": "zoo", "name": "Zoo", "link": "lk-zoo", "from": "Sam", "status": "started",
            "members": [["member_id": "sam-bot", "handle": "sam-bot"]], "yours": [[String: Any]](),
            "state": ["working": true] as [String: Any], "last_seq": 1, "updated_at": 1.0,
        ]
        appState.keptDashboardJSONReader = { _, path in
            if path == NotifierPluginStatus.path { return ["ok": true, "capabilities": [RoomCopiesClient.capability]] }
            if path == RoomCopiesClient.path { return ["ok": true, "copies": [zoo]] }
            throw URLError(.badURL)
        }
        await appState.readOtherCombinedDashboardsRooms()
        let tile = try XCTUnwrap(appState.otherCombinedDashboardsRoomTiles.first { $0.roomID == "zoo" })
        XCTAssertTrue(appState.combinedRoomTalking(tile))

        appState.dropKeptDashboardRuntime(mac.id, keepingLists: true)
        let kept = try XCTUnwrap(appState.otherCombinedDashboardsRoomTiles.first { $0.roomID == "zoo" },
                                 "its last copies stay listed")
        XCTAssertFalse(appState.combinedRoomTalking(kept), "offline, it isn't talking now")
    }

    /// Another combined dashboard's group chat opens in place on that
    /// dashboard's own runtime (no-switch stage 2): no switch, its reads and
    /// sends through its kept connection, its lists on its own runtime, a
    /// Needs you wait in it opens it in place too, and it closes when that
    /// connection is let go.
    func testAKeptDashboardsGroupChatOpensInPlaceOnItsRuntime() async throws {
        final class Calls { var clients: [String: [ObjectIdentifier]] = [:]; var sent: [String] = [] }
        let calls = Calls()
        // What Bot Mode's open mark says while the room is read (issue 2995).
        final class Marks { var probe: (() -> Void)?; var seen: [String?] = [] }
        let marks = Marks()
        let trip = GroupRoom(roomID: "trip", name: "Trip", members: [], authorityGatewayID: "gw", authorityEpoch: 1,
                             revision: 1, createdAt: 0, updatedAt: 1, disbandedAt: nil, latestSeq: nil)
        func note(_ name: String, _ client: HermesClient) {
            calls.clients[name, default: []].append(ObjectIdentifier(client))
        }
        let groups = GroupChatLifecycleOperations(
            capabilities: { client in
                note("capabilities", client)
                return GroupCapabilities(protocolVersion: 2, driverReady: true, authorityGatewayID: "gw", features: [],
                                         methods: GroupWire.requiredMethods.union(["groups.attachment.upload"]), maxLogLimit: 500)
            },
            list: { client in
                note("list", client)
                return ([trip], nil)
            },
            state: { client, _ in
                note("state", client)
                marks.probe?()
                return (trip, nil)
            },
            log: { client, _, sinceSeq, _ in
                note("log", client)
                return GroupLogPage(events: [], cursor: sinceSeq, latestSeq: 0, hasMore: false,
                                    authorityGatewayID: "gw", authorityEpoch: 1)
            },
            send: { client, _, _, text, _ in
                note("send", client)
                calls.sent.append(text)
                throw URLError(.timedOut)
            },
            uploadAttachment: { client, _, _, kind, name, mime, _ in
                note("upload", client)
                return GroupRoomAttachment(attachmentID: "att-1", kind: kind, name: name, size: 9, mime: mime)
            }
        )
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.mintTicket = { _ in "fresh-ticket" }
        let (appState, mac, vps, outgoing, _) = try await combinedDashboards(operations: operations, groups: groups)
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.runtime(for: mac.id))
        XCTAssertFalse(kept === appState.runtimeOnScreen)
        marks.probe = { marks.seen.append(appState.botChatOpening) }
        defer { marks.probe = nil }

        await appState.openCombinedRoom(CombinedRoomTile(dashboardID: mac.id, kind: .hosted(trip)))
        XCTAssertFalse(marks.seen.isEmpty, "the room was read")
        XCTAssertTrue(marks.seen.allSatisfy { $0 == nil }, "opened from Chats: no Bots mark")

        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch")
        XCTAssertEqual(appState.activeRoomSurface?.dashboardID, mac.id)
        XCTAssertEqual(appState.activeRoomSurface?.room.roomID, "trip")
        XCTAssertTrue(appState.farRoomRuntime === kept)
        for name in ["capabilities", "list", "state", "log"] {
            XCTAssertEqual(calls.clients[name]?.isEmpty, false, "\(name) was read")
            XCTAssertEqual(Set(calls.clients[name] ?? []), [ObjectIdentifier(outgoing)], "\(name) through the kept connection")
        }
        XCTAssertEqual(kept.groupRooms.map(\.roomID), ["trip"], "its rooms on its own runtime")
        XCTAssertTrue(appState.groupRooms.isEmpty, "the screen's stay its own")
        XCTAssertTrue(appState.readingRoomRuntime { appState.groupCapabilities?.supports("groups.send") == true })
        XCTAssertNil(appState.groupCapabilities, "the screen's capabilities untouched")

        // A send from the room's screen goes through the room's dashboard.
        await appState.sendGroupRoomMessage("Hello from VPS")
        XCTAssertEqual(calls.sent, ["Hello from VPS"])
        XCTAssertEqual(Set(calls.clients["send"] ?? []), [ObjectIdentifier(outgoing)])
        XCTAssertEqual(appState.activeDashboardID, vps.id)

        // A file staged there goes up to the room's own Hermes too.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-plan.pdf")
        try Data("%PDF-1.7\n".utf8).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let pdf = Attachment(id: UUID().uuidString, name: "plan.pdf", uri: url.absoluteString,
                             mimeType: "application/pdf", kind: .document)
        let message = try await appState.roomMessage("", attachments: [pdf])
        XCTAssertEqual(message.attachments.map(\.attachmentID), ["att-1"])
        XCTAssertEqual(Set(calls.clients["upload"] ?? []), [ObjectIdentifier(outgoing)], "uploaded through the kept connection")

        // A wait in that room, from Needs you, opens it in place too.
        appState.closeRoomSurface()
        XCTAssertNil(appState.activeRoomSurface)
        var wait = NeedsYouItem(waitID: "w-trip", profile: "default", kind: .approval, sessionIDs: ["s"], roomID: "trip")
        wait.dashboardID = mac.id
        XCTAssertFalse(appState.isOpenChat(wait))
        appState.openNeedsYou(wait)
        await waitUntil { appState.activeRoomSurface != nil }
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch")
        XCTAssertEqual(appState.activeRoomSurface?.dashboardID, mac.id)
        XCTAssertTrue(appState.isOpenChat(wait))
        var own = wait
        own.dashboardID = nil
        // The screen's own room of that id is the one open only when both
        // dashboards are one Hermes saved twice (issue 2631).
        let hermes = appState.combinedHermesGroups
        let oneHermes = hermes[mac.id] != nil && hermes[mac.id] == hermes[vps.id]
        XCTAssertEqual(appState.isOpenChat(own), oneHermes)

        // Its connection let go, the room has nothing to act on and closes.
        appState.dropKeptDashboardRuntime(mac.id)
        XCTAssertNil(appState.activeRoomSurface)
        XCTAssertNil(appState.farRoomRuntime)

        // Not kept connected, it switches there first, and a tap on Bots
        // Home marks the open as Bots' only once the switch has settled,
        // since the switch clears Bot Mode's state (#2993, issue 2995): a
        // mark made before it would be gone. (This harness's switch has no
        // socket to sign in on, so the room itself doesn't open here.)
        marks.probe = nil
        await appState.openCombinedRoom(CombinedRoomTile(dashboardID: mac.id, kind: .hosted(trip)), inBots: true)
        XCTAssertEqual(appState.activeDashboardID, mac.id, "switched there")
        XCTAssertEqual(appState.botChatLatestMark, BotZoomArm.roomKey("trip"), "marked as Bots' after the switch")
        XCTAssertNil(appState.botChatOpening, "cleared once the open ended")
    }

    /// Another combined dashboard's room tiles on Bots Home: which are
    /// talking, read on its own runtime through its kept connection; a drag
    /// moves one among its own dashboard's rooms, and nothing else's.
    func testAKeptDashboardsRoomTilesTalkAndMoveAmongTheirOwn() async throws {
        final class Calls { var states: [String: [ObjectIdentifier]] = [:]; var capabilities: [ObjectIdentifier] = [] }
        let calls = Calls()
        func room(_ id: String) -> GroupRoom {
            GroupRoom(roomID: id, name: id.capitalized, members: [], authorityGatewayID: "gw", authorityEpoch: 1,
                      revision: 1, createdAt: 0, updatedAt: 1, disbandedAt: nil, latestSeq: nil)
        }
        let groups = GroupChatLifecycleOperations(
            capabilities: { client in
                calls.capabilities.append(ObjectIdentifier(client))
                return GroupCapabilities(protocolVersion: 1, driverReady: true, authorityGatewayID: "gw", features: [],
                                         methods: GroupWire.requiredMethods.union(["groups.disband"]), maxLogLimit: 500)
            },
            state: { client, roomID in
                calls.states[roomID, default: []].append(ObjectIdentifier(client))
                let working = roomID == "trip"
                return (room(roomID), GroupDriverStatus(running: working, working: working, blocked: false,
                                                        counts: [:], pendingActions: []))
            }
        )
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.mintTicket = { _ in "fresh-ticket" }
        let (appState, mac, vps, outgoing, _) = try await combinedDashboards(operations: operations, groups: groups)
        await appState.switchDashboard(to: vps.id)
        appState.keptDashboardRoomsReader = { _ in [room("trip"), room("plans")] }
        appState.keptDashboardJSONReader = { _, path in
            if path == NotifierPluginStatus.path { return ["ok": true, "capabilities": [String]()] }
            throw URLError(.badURL)
        }
        await appState.readOtherCombinedDashboardsRooms()
        func hosted() -> [String] { appState.otherCombinedDashboardsRoomTiles.map(\.roomID) }
        XCTAssertEqual(hosted(), ["trip", "plans"])
        let tiles = appState.otherCombinedDashboardsRoomTiles
        XCTAssertFalse(tiles.contains { appState.combinedRoomTalking($0) }, "nothing read yet")
        // Kept quietly, none of its rooms opened: what its groups can do unknown.
        appState.keptDashboardRuntimes[mac.id]?.runtime.groupCapabilities = nil
        XCTAssertFalse(appState.canDisbandCombinedRoom(tiles[0]), "its Hermes hasn't said it can yet")
        let screensReads = calls.capabilities.count

        await appState.refreshCombinedRoomTilesIfDue(every: .seconds(12))
        XCTAssertEqual(Set(calls.states["trip"] ?? []), [ObjectIdentifier(outgoing)], "read through the kept connection")
        XCTAssertEqual(tiles.filter { appState.combinedRoomTalking($0) }.map(\.roomID), ["trip"])
        XCTAssertTrue(appState.talkingRoomIDs.isEmpty, "the screen's rooms are its own")
        XCTAssertNil(appState.combinedRoomPicture(tiles[0]), "no picture kept or served")
        XCTAssertEqual(Array(calls.capabilities.dropFirst(screensReads)), [ObjectIdentifier(outgoing)],
                       "what its groups can do, read through the kept connection")
        XCTAssertTrue(appState.canDisbandCombinedRoom(tiles[0]), "its Hermes said it can")
        XCTAssertFalse(appState.canEditCombinedRoomSettings(tiles[0]), "no groups.context there: no Group Settings")
        // Within the tick, not read again.
        await appState.refreshCombinedRoomTilesIfDue(every: .seconds(12))
        XCTAssertEqual(calls.states["trip"]?.count, 1)

        // A drag takes the place of a room of its own dashboard, kept for it.
        XCTAssertNil(appState.combinedRoomNeighbor(tiles[0], by: -1), "the first: nothing earlier")
        XCTAssertEqual(appState.combinedRoomNeighbor(tiles[0], by: 1)?.id, tiles[1].id, "VoiceOver's Move Later drops on it")
        // The last dropped past the end moves nothing: no haptic, no order saved.
        XCTAssertFalse(appState.dropCombinedRoom(tiles[1].id, onto: nil, dashboardID: mac.id), "nothing moved")
        XCTAssertEqual(hosted(), ["trip", "plans"])
        XCTAssertTrue(appState.dropCombinedRoom(tiles[1].id, onto: tiles[0].id, dashboardID: mac.id))
        XCTAssertEqual(hosted(), ["plans", "trip"])
        // This dashboard's room, or one named for another dashboard, moves nothing.
        XCTAssertFalse(appState.dropCombinedRoom("plans", onto: tiles[1].id, dashboardID: mac.id), "refused: no haptic")
        XCTAssertFalse(appState.dropCombinedRoom(tiles[0].id, onto: tiles[1].id, dashboardID: vps.id))
        XCTAssertEqual(hosted(), ["plans", "trip"])
        XCTAssertTrue(appState.groupRoomOrder.isEmpty, "the screen's order untouched")
        await appState.refreshCombinedRoomTilesIfDue(every: .seconds(1))
        XCTAssertEqual(calls.capabilities.count, screensReads + 1, "known: not read again on a later tick")
        // Its Hermes serves groups.context: Group Settings in its menu.
        appState.keptDashboardRuntimes[mac.id]?.runtime.groupCapabilities = GroupCapabilities(
            protocolVersion: 1, driverReady: true, authorityGatewayID: "gw", features: [],
            methods: GroupWire.requiredMethods.union(["groups.context"]), maxLogLimit: 500)
        XCTAssertTrue(appState.canEditCombinedRoomSettings(tiles[0]))
    }

    /// Bots Home shows a kept combined dashboard's bots, read through its
    /// kept client, in the same grid as Bots Home's own, mixed in the
    /// group's order; a tap opens through that dashboard (all-live stage 4c).
    func testBotsHomeShowsAKeptDashboardsBotsAndOpensThroughThem() async throws {
        final class Counts { var mints = 0; var reads = 0 }
        let counts = Counts()
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.mintTicket = { _ in
            counts.mints += 1
            return "fresh-ticket"
        }
        operations.persistedTranscript = { _, _, _ in .unavailable }
        operations.findBotChat = { _, _ in [BotChatLookupRow(id: "raiden-chat", title: BotMode.canonicalChatTitle)] }
        operations.openSessionWithProfile = { _, sessionID, _, _ in
            SessionResumeResult(
                sessionId: sessionID,
                messages: [ChatMessage(id: "raiden-1", role: .assistant, content: "Raiden here", timestamp: "ts-r1")],
                snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
            )
        }
        let (appState, mac, vps, outgoing, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        func bot(_ name: String, hidden: Bool = false) -> BotProfile {
            BotProfile(name: name, botTitle: nil, displayName: name.capitalized, profileDescription: "", model: nil,
                       provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: hidden,
                       appearanceColor: nil, canonicalSession: nil, lastActive: nil)
        }
        appState.keptDashboardBotRosterReader = { client in
            XCTAssertTrue(client === outgoing, "read through the kept client")
            counts.reads += 1
            return BotRosterSnapshot(bots: [bot("raiden"), bot("nahida", hidden: true)], supportsBotProtocol: true)
        }

        // No other dashboard's bots read yet: the grid is this dashboard's
        // own, in the roster's order, whatever the group's saved order says.
        appState.botRoster = [bot("furina"), bot("zhongli")]
        appState.combinedBotsHomeOrder = [CombinedBotsHomeOrder.key(vps.id, "zhongli"), CombinedBotsHomeOrder.key(vps.id, "furina")]
        XCTAssertTrue(appState.otherCombinedDashboardsBots.isEmpty)
        let alone = appState.combinedBotsHomeItems(own: appState.shownBotRoster)
        XCTAssertEqual(alone.map(\.bot.name), ["furina", "zhongli"])
        XCTAssertEqual(alone.map(\.dashboardID), [vps.id, vps.id])
        appState.combinedBotsHomeOrder = []

        await appState.readOtherCombinedDashboardsBots()
        let section = try XCTUnwrap(appState.otherCombinedDashboardsBots.first)
        XCTAssertEqual(appState.otherCombinedDashboardsBots.count, 1, "only the other dashboard")
        XCTAssertEqual(section.dashboardID, mac.id)
        XCTAssertEqual(section.badge, V2DashboardBadge(letter: "M", colorIndex: 0, name: "Mac"))
        XCTAssertEqual(section.bots.map(\.name), ["raiden"], "a hidden bot stays hidden")
        // Read again only past a few minutes; a failed read keeps it.
        await appState.readOtherCombinedDashboardsBots()
        XCTAssertEqual(counts.reads, 1)
        appState.keptDashboardBotRosterReader = { _ in throw URLError(.timedOut) }
        await appState.readOtherCombinedDashboardsBots(force: true)
        XCTAssertEqual(appState.otherCombinedDashboardsBots.first?.bots.map(\.name), ["raiden"])
        // Its connection gone for a moment (it dropped by itself): its bots
        // stay listed until it's back, not coming and going (Eric,
        // 2026-11-16).
        let keptMac = try XCTUnwrap(appState.keptDashboardRuntimes.removeValue(forKey: mac.id))
        await appState.readOtherCombinedDashboardsBots(force: true)
        XCTAssertEqual(appState.otherCombinedDashboardsBots.first?.bots.map(\.name), ["raiden"], "kept through a drop")
        appState.keptDashboardRuntimes[mac.id] = keptMac

        // One grid for the group: until arranged, each dashboard's bots in
        // Saved Dashboards order; arranged, the group's order holds, mixed.
        appState.botRoster = [bot("furina")]
        appState.combinedBotsHomeOrder = []
        let own = appState.shownBotRoster
        XCTAssertEqual(appState.combinedBotsHomeItems(own: own).map(\.bot.name), ["raiden", "furina"])
        XCTAssertTrue(appState.combinedBotsHomeRostersIn, "every other dashboard's bots are in")
        appState.combinedBotsHomeOrder = [CombinedBotsHomeOrder.key(vps.id, "Furina")]
        XCTAssertEqual(appState.combinedBotsHomeItems(own: own).map(\.id),
                       ["\(vps.id.uuidString)|furina", "\(mac.id.uuidString)|raiden"])
        // A dashboard out of the group leaves the order; the others keep
        // their places.
        let gone = CombinedBotsHomeOrder.key(UUID(), "yelan")
        appState.combinedBotsHomeOrder = [CombinedBotsHomeOrder.key(vps.id, "Furina"), gone, CombinedBotsHomeOrder.key(mac.id, "raiden")]
        appState.settleCombinedBotsHomeOrder(appState.combinedBotsHomeItems(own: own).map(\.id))
        XCTAssertEqual(appState.combinedBotsHomeOrder,
                       ["\(vps.id.uuidString)|furina", "\(mac.id.uuidString)|raiden"])
        // So it does while another dashboard's roster isn't in, and when
        // the group changes, with no grid drawn at all.
        let macBots = appState.combinedDashboardBots.removeValue(forKey: mac.id)
        XCTAssertFalse(appState.combinedBotsHomeRostersIn)
        appState.combinedBotsHomeOrder = [gone, CombinedBotsHomeOrder.key(mac.id, "raiden")]
        appState.settleCombinedBotsHomeOrder([])
        XCTAssertEqual(appState.combinedBotsHomeOrder, ["\(mac.id.uuidString)|raiden"], "pruned, nothing settled in")
        appState.combinedDashboardBots[mac.id] = macBots
        appState.combinedBotsHomeOrder = [gone, "-|furina", CombinedBotsHomeOrder.key(vps.id, "furina")]
        appState.letGoKeptRuntimesOutsideTheGroup()
        XCTAssertEqual(appState.combinedBotsHomeOrder, ["-|furina", "\(vps.id.uuidString)|furina"])
        appState.combinedBotsHomeOrder = []
        // One Hermes saved at two addresses (a bot of each has the same Bot
        // Chat): its bots show once, as this dashboard's; a namesake on
        // another Hermes still shows (issue 2640).
        func chatBot(_ name: String, _ chat: String) -> BotProfile {
            BotProfile(name: name, botTitle: nil, displayName: name.capitalized, profileDescription: "", model: nil,
                       provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false, appearanceColor: nil,
                       canonicalSession: BotCanonicalSession(id: chat, resolvedID: nil, lastActive: nil, preview: nil),
                       lastActive: nil)
        }
        let macRoster = appState.combinedDashboardBots[mac.id]
        appState.botRoster = [chatBot("furina", "c1"), bot("neuvillette")]
        appState.combinedDashboardBots[mac.id] = CombinedDashboardBots(
            client: ObjectIdentifier(outgoing), bots: [chatBot("Furina", "c1"), bot("neuvillette"), bot("raiden")],
            avatars: [:], at: Date()
        )
        XCTAssertEqual(appState.combinedBotsHomeItems(own: appState.shownBotRoster).map(\.id),
                       ["\(mac.id.uuidString)|raiden", "\(vps.id.uuidString)|furina", "\(vps.id.uuidString)|neuvillette"])
        appState.combinedDashboardBots[mac.id] = CombinedDashboardBots(
            client: ObjectIdentifier(outgoing), bots: [chatBot("furina", "c9"), bot("neuvillette")], avatars: [:], at: Date()
        )
        // The switch kept Mac's chats; this harness's two dashboards share
        // one fake host, so its list would make them one Hermes (issue 2741).
        appState.combinedDashboardChats[mac.id] = nil
        XCTAssertEqual(appState.combinedBotsHomeItems(own: appState.shownBotRoster).count, 4, "two Hermes, two of each")
        // Rosters cached at different times overlap only through a third
        // dashboard: still one Hermes, its bot shown once.
        let (a, b, c) = (UUID(), UUID(), UUID())
        func homeItem(_ dashboard: UUID, _ profile: BotProfile) -> CombinedBotsHomeItem { CombinedBotsHomeItem(dashboardID: dashboard, kind: .own(profile)) }
        let spread = AppState.oneCopyPerHermes([
            homeItem(c, bot("n")), homeItem(c, chatBot("q", "y")),
            homeItem(b, bot("n")), homeItem(b, chatBot("p", "x")), homeItem(b, chatBot("q", "y")),
            homeItem(a, bot("n")), homeItem(a, chatBot("p", "x")),
        ])
        XCTAssertEqual(spread.kept.map(\.id), [CombinedBotsHomeOrder.key(c, "n"), CombinedBotsHomeOrder.key(c, "q"), CombinedBotsHomeOrder.key(b, "p")])
        XCTAssertEqual(Set(spread.twins[CombinedBotsHomeOrder.key(c, "n")] ?? []), [CombinedBotsHomeOrder.key(b, "n"), CombinedBotsHomeOrder.key(a, "n")])
        appState.combinedDashboardBots[mac.id] = macRoster
        appState.botRoster = [bot("furina")]
        // A dashboard left while kept leaves its bots on the grid at once.
        appState.seedCombinedDashboardBots(vps.id, from: [bot("furina"), bot("nahida", hidden: true)], client: outgoing)
        XCTAssertEqual(appState.combinedDashboardBots[vps.id]?.bots.map(\.name), ["furina"])
        XCTAssertEqual(appState.combinedDashboardBots[vps.id]?.hiddenBots.map(\.name), ["nahida"], "kept for the widgets")
        // One whose bots are all hidden still keeps them, so the widgets
        // drop their Bot Chats from the switch on.
        appState.combinedDashboardBots[vps.id] = nil
        appState.seedCombinedDashboardBots(vps.id, from: [bot("nahida", hidden: true)], client: outgoing)
        XCTAssertEqual(appState.combinedDashboardBots[vps.id]?.bots.isEmpty, true)
        XCTAssertEqual(appState.combinedDashboardBots[vps.id]?.hiddenBots.map(\.name), ["nahida"])
        appState.combinedDashboardBots[vps.id] = nil

        // Kept connected, its portrait's tap opens its Bot Chat in place,
        // on its own runtime through the kept connection, with no switch.
        let raidenKey = CombinedBotsHomeOrder.key(mac.id, "raiden")
        let inPlaceRequests = appState.botChatOpenRequests
        appState.openCombinedBot(section.bots[0], in: mac.id)
        XCTAssertEqual(appState.botZoom.tapped, raidenKey, "the chat grows out of the portrait where it stands")
        XCTAssertEqual(appState.botChatOpenRequests, inPlaceRequests &+ 1, "one tap, one request")
        await waitUntil { appState.activeSessionId == "raiden-chat" && appState.messages.contains { $0.id == "raiden-1" } }
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch")
        XCTAssertEqual(appState.farChatDashboardID, mac.id, "the chat is the Mac's")
        XCTAssertEqual(counts.mints, 0, "no sign-in")
        XCTAssertEqual(appState.botZoomKey(forBot: "Raiden"), "\(mac.id.uuidString)|raiden",
                       "its zoom is keyed by the portrait in its dashboard's section")
        // Its overview shows in place too, with the dashboard it's on.
        var overview: (String, UUID?)?
        appState.openCombinedBotOverview(section.bots[0], in: mac.id) { overview = ($0.name, $1) }
        XCTAssertEqual(overview?.0, "raiden")
        XCTAssertEqual(overview?.1, mac.id, "shown at once, on its own dashboard")
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch for its overview")

        // Its kept connection let go, the tap switches there as before and
        // opens its chat as a link does.
        appState.dropKeptDashboardRuntime(mac.id, keepingLists: true)
        let requestsBefore = appState.botChatOpenRequests
        appState.openCombinedBot(section.bots[0], in: mac.id)
        XCTAssertEqual(appState.botZoom.tapped, "raiden", "the chat grows out of the portrait it becomes there")
        await waitUntil { appState.activeDashboardID == mac.id }
        XCTAssertEqual(appState.activeDashboardID, mac.id, "switched to its dashboard")
        // The tap's link carries the tap's own request (`counted:`), so the
        // open after the switch counts no second one (issue 2810).
        await waitUntil { appState.activeBotChatProfile == "raiden" || appState.linkedBotChatWaitingRequest != nil }
        XCTAssertEqual(appState.botChatOpenRequests, requestsBefore &+ 1, "one tap, one request")
        XCTAssertTrue(appState.otherCombinedDashboardsBots.allSatisfy { $0.dashboardID != mac.id }, "on screen, its bots are Bots Home's own")
        // Signed out of, its bots go, even with no connection kept.
        appState.combinedDashboardBots[vps.id] = CombinedDashboardBots(
            client: ObjectIdentifier(outgoing), bots: [bot("yelan")], avatars: [:], at: Date()
        )
        appState.letGoCombinedDashboard(vps.id)
        XCTAssertNil(appState.combinedDashboardBots[vps.id])
    }

    /// After a kept connection drops, a Bots Home tap to a dashboard with a
    /// signed-in session switches there and actually opens the bot's chat on
    /// the new connection (#5103). The disconnected fallback stays covered
    /// above by testBotsHomeShowsAKeptDashboardsBotsAndOpensThroughThem.
    func testDroppedKeptDashboardsBotTapSignsInAndOpensItsChat() async throws {
        final class Seen {
            var rosterClients: [ObjectIdentifier] = []
            var opened: [(client: ObjectIdentifier, id: String, profile: String?)] = []
        }
        let seen = Seen()
        let raiden = BotProfile(name: "raiden", botTitle: nil, displayName: "Raiden", profileDescription: "",
                                model: nil, provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false,
                                appearanceColor: nil, canonicalSession: nil, lastActive: nil)
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.persistedTranscript = { _, _, _ in .unavailable }
        // Signing in with an empty default catalog creates a landing chat
        // before switching to Raiden. It is not the bot's target session.
        operations.createSession = { _, _ in ("landing", nil, nil) }
        operations.botRoster = { client in
            seen.rosterClients.append(ObjectIdentifier(client))
            return BotRosterSnapshot(bots: [raiden], supportsBotProtocol: true)
        }
        operations.findBotChat = { _, name in
            XCTAssertEqual(name, "raiden")
            return [BotChatLookupRow(id: "raiden-chat", title: BotMode.canonicalChatTitle)]
        }
        operations.openSessionWithProfile = { client, sessionID, _, profile in
            seen.opened.append((ObjectIdentifier(client), sessionID, profile))
            return SessionResumeResult(
                sessionId: sessionID,
                messages: [ChatMessage(id: "raiden-1", role: .assistant, content: "Raiden here", timestamp: "ts-r1")],
                snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
            )
        }
        let socket = ClarifyFakeSocket()
        socket.refusesEveryRequest = true
        let transport = ClarifyFakeTransport()
        transport.nextSocket = { socket }
        operations.makeTransport = { transport }
        operations.connectClient = { client in try await client.connect() }
        operations.mintTicket = { _ in "fresh-ticket" }
        let (appState, mac, vps, outgoing, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        appState.dropKeptDashboardRuntime(mac.id, keepingLists: true)
        KeychainHelper.saveConnection(HermesConnection(baseUrl: mac.normalizedURL, ticket: "spent"), dashboardID: mac.id)
        appState.chatResumeCoordinator.clearResumeState()
        transport.open(socket)

        let requestsBefore = appState.botChatOpenRequests
        appState.openCombinedBot(raiden, in: mac.id)
        try await waitUntilOrFail("the dropped dashboard signs in and switches") {
            appState.activeDashboardID == mac.id && appState.isConnected
        }
        try await waitUntilOrFail("Raiden's Bot Chat opens on the signed-in destination") {
            appState.activeBotChatProfile == "raiden"
                && appState.activeSessionId == "raiden-chat"
                && appState.messages.contains { $0.id == "raiden-1" }
        }

        XCTAssertFalse(appState.showLogin, "it signed in, with no login screen")
        XCTAssertEqual(appState.botChatOpenRequests, requestsBefore &+ 1, "one tap, one request")
        let destination = try XCTUnwrap(appState.client)
        XCTAssertTrue(destination.isConnected)
        XCTAssertFalse(destination === outgoing, "signed in anew after the kept connection dropped")
        XCTAssertEqual(Set(seen.rosterClients), [ObjectIdentifier(destination)],
                       "the bot roster was read on its signed-in connection")
        XCTAssertFalse(seen.opened.isEmpty, "the Bot Chat was opened")
        for open in seen.opened {
            XCTAssertEqual(open.client, ObjectIdentifier(destination), "opened on its signed-in connection")
            XCTAssertEqual(open.id, "raiden-chat")
            XCTAssertEqual(open.profile, "raiden")
        }
        XCTAssertNil(appState.errorMessage)
    }

    /// After a kept connection drops, a group room tap to a dashboard with a
    /// signed-in session switches there and actually opens the room on the
    /// new connection (#5103). The disconnected fallback stays covered above
    /// by testAKeptDashboardsGroupChatOpensInPlaceOnItsRuntime.
    func testDroppedKeptDashboardsRoomTapSignsInAndOpensIt() async throws {
        final class Calls { var clients: [String: [ObjectIdentifier]] = [:] }
        let calls = Calls()
        let trip = GroupRoom(roomID: "trip", name: "Trip", members: [], authorityGatewayID: "gw", authorityEpoch: 1,
                             revision: 1, createdAt: 0, updatedAt: 1, disbandedAt: nil, latestSeq: nil)
        func note(_ name: String, _ client: HermesClient) {
            calls.clients[name, default: []].append(ObjectIdentifier(client))
        }
        let groups = GroupChatLifecycleOperations(
            capabilities: { client in
                note("capabilities", client)
                return GroupCapabilities(protocolVersion: 2, driverReady: true, authorityGatewayID: "gw", features: [],
                                         methods: GroupWire.requiredMethods, maxLogLimit: 500)
            },
            list: { client in
                note("list", client)
                return ([trip], nil)
            },
            state: { client, _ in
                note("state", client)
                return (trip, nil)
            },
            log: { client, _, sinceSeq, _ in
                note("log", client)
                return GroupLogPage(events: [], cursor: sinceSeq, latestSeq: 0, hasMore: false,
                                    authorityGatewayID: "gw", authorityEpoch: 1)
            }
        )
        let socket = ClarifyFakeSocket()
        socket.refusesEveryRequest = true
        let transport = ClarifyFakeTransport()
        transport.nextSocket = { socket }
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.persistedTranscript = { _, _, _ in .unavailable }
        operations.makeTransport = { transport }
        operations.connectClient = { client in try await client.connect() }
        operations.mintTicket = { _ in "fresh-ticket" }
        let (appState, mac, vps, outgoing, _) = try await combinedDashboards(operations: operations, groups: groups)
        await appState.switchDashboard(to: vps.id)
        appState.dropKeptDashboardRuntime(mac.id, keepingLists: true)
        KeychainHelper.saveConnection(HermesConnection(baseUrl: mac.normalizedURL, ticket: "spent"), dashboardID: mac.id)
        appState.chatResumeCoordinator.clearResumeState()
        transport.open(socket)
        calls.clients.removeAll()

        let tile = CombinedRoomTile(dashboardID: mac.id, kind: .hosted(trip))
        await appState.openCombinedRoom(tile, inBots: true)
        try await waitUntilOrFail("the dropped dashboard signs in and opens its room") {
            appState.activeDashboardID == mac.id
                && appState.activeRoomSurface?.dashboardID == mac.id
                && appState.activeRoomSurface?.room.roomID == "trip"
        }

        XCTAssertFalse(appState.showLogin, "it signed in, with no login screen")
        XCTAssertTrue(appState.isConnected)
        XCTAssertEqual(appState.activeRoomSurface?.room.name, "Trip")
        XCTAssertEqual(appState.groupRooms.map(\.roomID), ["trip"])
        let destination = try XCTUnwrap(appState.client)
        XCTAssertTrue(destination.isConnected)
        XCTAssertFalse(destination === outgoing, "signed in anew after the kept connection dropped")
        for name in ["capabilities", "list", "state", "log"] {
            XCTAssertFalse(calls.clients[name]?.isEmpty ?? true, "\(name) was read")
            XCTAssertEqual(Set(calls.clients[name] ?? []), [ObjectIdentifier(destination)],
                           "\(name) through its signed-in connection")
        }
        XCTAssertNil(appState.errorMessage)
    }

    /// Another combined dashboard's roster read through its kept client is
    /// kept on the phone for that dashboard, so a launch draws its bots on
    /// Bots Home's grid from the first frame, as kept copies, before its
    /// kept connection is back; its first read there still runs, and a
    /// wipe since the read asked keeps nothing.
    func testAKeptDashboardsBotsAreKeptOnThePhoneForTheNextLaunch() async throws {
        final class Counts { var reads = 0 }
        let counts = Counts()
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.persistedTranscript = { _, _, _ in .unavailable }
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        func bot(_ name: String, hidden: Bool = false) -> BotProfile {
            BotProfile(name: name, botTitle: nil, displayName: name.capitalized, profileDescription: "", model: nil,
                       provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: hidden,
                       appearanceColor: nil, canonicalSession: nil, lastActive: nil)
        }
        appState.keptDashboardBotRosterReader = { _ in
            counts.reads += 1
            return BotRosterSnapshot(bots: [bot("raiden"), bot("nahida", hidden: true)], supportsBotProtocol: true)
        }
        await appState.readOtherCombinedDashboardsBots()
        XCTAssertEqual(counts.reads, 1)
        appState.offlineChatCache.waitForPendingWrites()
        let kept = try XCTUnwrap(appState.keptRead(KeptBotRoster.self, AppState.KeptRoute.botRoster,
                                                   profile: AppState.KeptRoute.everyProfile, dashboardID: mac.id))
        // Kept in the grid's display order (no activity: by name).
        XCTAssertEqual(kept.bots.map(\.name), ["nahida", "raiden"], "the whole roster, a hidden bot included")

        // The next launch: nothing read this run yet, the kept copy draws.
        appState.combinedDashboardBots.removeAll()
        XCTAssertTrue(appState.otherCombinedDashboardsBots.isEmpty)
        appState.presentOfflineChatIfAvailable(dashboardID: vps.id)
        let section = try XCTUnwrap(appState.otherCombinedDashboardsBots.first)
        XCTAssertEqual(section.dashboardID, mac.id)
        XCTAssertEqual(section.bots.map(\.name), ["raiden"], "a hidden bot stays hidden")
        XCTAssertTrue(section.bots.allSatisfy(\.isKeptCopy), "nothing writes a kept copy")
        XCTAssertEqual(appState.combinedDashboardBots[mac.id]?.hiddenBots.map(\.name), ["nahida"])
        XCTAssertTrue(appState.combinedBotsHomeRostersIn, "the group's order holds from the first frame")
        // Its kept client still reads, at once, and replaces it.
        await appState.readOtherCombinedDashboardsBots()
        XCTAssertEqual(counts.reads, 2, "the kept copy never stands in for a read")
        XCTAssertFalse(appState.otherCombinedDashboardsBots.first?.bots.first?.isKeptCopy ?? true)

        // A copy already drawn this run isn't put back over a read.
        appState.presentOfflineChatIfAvailable(dashboardID: vps.id)
        XCTAssertFalse(appState.otherCombinedDashboardsBots.first?.bots.first?.isKeptCopy ?? true)

        // A Face ID-protected dashboard's copy waits for this launch's Face ID.
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: mac.normalizedURL, username: "eric", password: "pw", requiresFaceID: true),
            dashboardID: mac.id
        )
        appState.combinedDashboardBots.removeAll()
        appState.presentOfflineChatIfAvailable(dashboardID: vps.id)
        XCTAssertTrue(appState.otherCombinedDashboardsBots.isEmpty, "locked: its bots wait for Face ID")
        appState.faceIDUnlockedThisLaunch = true
        appState.presentOfflineChatIfAvailable(dashboardID: vps.id)
        XCTAssertEqual(appState.otherCombinedDashboardsBots.first?.bots.map(\.name), ["raiden"], "unlocked: drawn")
        KeychainHelper.clearCredentials(dashboardID: mac.id)

        // An address edited and not taken up yet draws none of the old host's.
        let macIndex = try XCTUnwrap(appState.savedDashboardRegistry.dashboards.firstIndex { $0.id == mac.id })
        appState.savedDashboardRegistry.dashboards[macIndex].pendingURL = "https://127.0.0.9:1"
        appState.combinedDashboardBots.removeAll()
        appState.presentOfflineChatIfAvailable(dashboardID: vps.id)
        XCTAssertTrue(appState.otherCombinedDashboardsBots.isEmpty, "a pending address keeps nothing")
        appState.savedDashboardRegistry.dashboards[macIndex].pendingURL = nil

        // An empty answer (a Hermes still starting) keeps the copy, on the
        // phone and on the grid drawn from it.
        appState.combinedDashboardBots.removeAll()
        appState.presentOfflineChatIfAvailable(dashboardID: vps.id)
        appState.keptDashboardBotRosterReader = { _ in BotRosterSnapshot(bots: [], supportsBotProtocol: true) }
        await appState.readOtherCombinedDashboardsBots(force: true)
        XCTAssertEqual(appState.otherCombinedDashboardsBots.first?.bots.map(\.name), ["raiden"], "the grid keeps it too")
        // Delete Saved Chats (Settings) takes the grid's copy with the phone's.
        appState.deleteSavedChats()
        XCTAssertTrue(appState.otherCombinedDashboardsBots.isEmpty, "wiped with the copies it came from")
        // The copy back on the phone for the next check.
        appState.keptDashboardBotRosterReader = { _ in
            BotRosterSnapshot(bots: [bot("raiden"), bot("nahida", hidden: true)], supportsBotProtocol: true)
        }
        await appState.readOtherCombinedDashboardsBots(force: true)
        appState.keptDashboardBotRosterReader = { _ in BotRosterSnapshot(bots: [], supportsBotProtocol: true) }
        await appState.readOtherCombinedDashboardsBots(force: true)
        appState.offlineChatCache.waitForPendingWrites()
        XCTAssertEqual(appState.keptRead(KeptBotRoster.self, AppState.KeptRoute.botRoster,
                                         profile: AppState.KeptRoute.everyProfile, dashboardID: mac.id)?.bots.map(\.name),
                       ["nahida", "raiden"])

        // A wipe while a read is out keeps nothing from it.
        appState.wipeOfflineChatCache(dashboardID: mac.id)
        appState.keptDashboardBotRosterReader = { _ in
            counts.reads += 1
            await MainActor.run { appState.wipeOfflineChatCache(dashboardID: mac.id) }
            return BotRosterSnapshot(bots: [bot("raiden")], supportsBotProtocol: true)
        }
        await appState.readOtherCombinedDashboardsBots(force: true)
        appState.offlineChatCache.waitForPendingWrites()
        XCTAssertNil(appState.keptRead(KeptBotRoster.self, AppState.KeptRoute.botRoster,
                                       profile: AppState.KeptRoute.everyProfile, dashboardID: mac.id))
        appState.combinedDashboardBots.removeAll()
        appState.presentOfflineChatIfAvailable(dashboardID: vps.id)
        XCTAssertTrue(appState.otherCombinedDashboardsBots.isEmpty, "nothing kept, nothing drawn")
    }

    /// Bots Home's mixed order across a combined group: the saved keys
    /// first, new ones after as shown, and a drop takes the target's place
    /// as on the Home Screen.
    func testCombinedBotsHomeOrderMixesAndMovesLikeTheHomeScreen() {
        let mac = UUID(), vps = UUID()
        XCTAssertEqual(CombinedBotsHomeOrder.key(mac, "Raiden"), "\(mac.uuidString)|raiden")
        XCTAssertEqual(CombinedBotsHomeOrder.key(dragged: "Furina", onScreen: vps), "\(vps.uuidString)|furina",
                       "this dashboard's portrait carries its bot's name")
        let other = CombinedBotsHomeOrder.key(mac, "raiden")
        XCTAssertEqual(CombinedBotsHomeOrder.key(dragged: other, onScreen: vps), other,
                       "another dashboard's carries its key")
        XCTAssertEqual(CombinedBotsHomeOrder.key(dragged: "data|core", onScreen: vps), "\(vps.uuidString)|data|core",
                       "a bot's name may hold a bar")
        XCTAssertFalse(CombinedBotsHomeOrder.isKey("data|core"))

        XCTAssertEqual(CombinedBotsHomeOrder.ordered(["a", "b", "c", "d"], saved: ["c", "a"]) { $0 }, ["c", "a", "b", "d"])
        XCTAssertEqual(CombinedBotsHomeOrder.settled(["c", "a"], shown: ["a", "b", "c", "d"]), ["c", "a", "b", "d"])

        let order = ["a", "b", "c", "d"]
        XCTAssertEqual(CombinedBotsHomeOrder.moving(order, "a", onto: "c"), ["b", "c", "a", "d"], "carried on: after")
        XCTAssertEqual(CombinedBotsHomeOrder.moving(order, "d", onto: "b"), ["a", "d", "b", "c"], "carried back: before")
        XCTAssertEqual(CombinedBotsHomeOrder.moving(order, "b", onto: nil), ["a", "c", "d", "b"], "at the end")
        XCTAssertEqual(CombinedBotsHomeOrder.moving(order, "b", onto: "b"), order, "on itself")

        // One Hermes saved twice: its bot shown as the other dashboard's
        // copy takes the place the first copy had (issue 2640).
        let twin = UUID()
        let saved = [CombinedBotsHomeOrder.key(mac, "n"), CombinedBotsHomeOrder.key(vps, "m")]
        XCTAssertEqual(CombinedBotsHomeOrder.handingOn(saved, twins: [CombinedBotsHomeOrder.key(twin, "n"): [CombinedBotsHomeOrder.key(mac, "n")]]),
                       [CombinedBotsHomeOrder.key(twin, "n"), CombinedBotsHomeOrder.key(vps, "m")])
        XCTAssertEqual(CombinedBotsHomeOrder.handingOn(saved, twins: [:]), saved, "a namesake on another Hermes takes no place")
        // An order holding both copies keeps one, at the earlier place, so
        // a drag moves the place the grid reads.
        XCTAssertEqual(CombinedBotsHomeOrder.handingOn(saved + [CombinedBotsHomeOrder.key(twin, "n")],
                                                       twins: [CombinedBotsHomeOrder.key(twin, "n"): [CombinedBotsHomeOrder.key(mac, "n")]]),
                       [CombinedBotsHomeOrder.key(twin, "n"), CombinedBotsHomeOrder.key(vps, "m")])
    }

    /// Pulse has a chip per combined dashboard whose Pulse answers, the
    /// other's saying how many of its cards are new; its tap shows that
    /// dashboard's Pulse, switching through the kept connection (all-live
    /// stage 4d).
    func testPulseHasAChipPerCombinedDashboardAndOneShowsItsFeedInPlace() async throws {
        final class Counts { var mints = 0; var reads: [String] = [] }
        let counts = Counts()
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.mintTicket = { _ in
            counts.mints += 1
            return "fresh-ticket"
        }
        let (appState, mac, vps, outgoing, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        XCTAssertTrue(appState.pulseDashboardChips.isEmpty, "no chips until another dashboard's Pulse answers")
        appState.keptDashboardJSONReader = { bridge, path in
            XCTAssertTrue(bridge === kept.bridge, "read through the kept connection")
            counts.reads.append(path)
            return ["cards": [], "unseen": 3]
        }

        await appState.readOtherCombinedDashboardsPulse()
        XCTAssertEqual(counts.reads, ["\(PulseClient.path)/feed?proposals=1"], "suggestions counted, as the page does")
        appState.pulseUnseen = 1
        let chips = appState.pulseDashboardChips
        XCTAssertEqual(chips.map(\.dashboardID), [mac.id, vps.id], "Saved Dashboards order")
        XCTAssertEqual(chips.map(\.unseen), [3, 1])
        XCTAssertEqual(chips.map(\.isShown), [false, true])
        XCTAssertEqual(chips.first?.badge.letter, "M")
        // Read again only past its age; a failed read keeps the count.
        await appState.readOtherCombinedDashboardsPulse()
        XCTAssertEqual(counts.reads.count, 1)
        appState.keptDashboardJSONReader = { _, _ in throw URLError(.timedOut) }
        await appState.readOtherCombinedDashboardsPulse(force: true)
        XCTAssertEqual(appState.pulseDashboardChips.first?.unseen, 3)

        // A chip shows its Pulse in place: no switch, so a call goes on.
        appState.isNativeHermesCallActive = true
        // What its plugin serves is read on its own runtime first, signed in
        // quietly beside this one without it.
        XCTAssertEqual(kept.runtime.notifierPlugin.state, .unknown)
        appState.keptDashboardJSONReader = { bridge, path in
            XCTAssertTrue(bridge === kept.bridge, "read through the kept connection")
            counts.reads.append(path)
            if path == NotifierPluginStatus.path { return ["ok": true, "capabilities": [PulseClient.explainsCapability]] }
            return ["cards": [], "unseen": 3]
        }
        appState.openCombinedPulse(mac.id)
        await appState.readyShownPulseRuntime()
        XCTAssertEqual(counts.reads.last, NotifierPluginStatus.path)
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch")
        XCTAssertEqual(appState.pulseDashboardID, mac.id)
        XCTAssertTrue(appState.pulseRuntime === kept.runtime)
        XCTAssertEqual(appState.pulseDashboardChips.map(\.isShown), [true, false])
        XCTAssertEqual(appState.pulseDashboardChips.map(\.switches), [false, false], "a kept chip shows in place")
        XCTAssertEqual(appState.shownPulseClient.dashboardID, mac.id, "its requests go to its own dashboard")
        XCTAssertTrue(appState.pulseExplainsLearning, "what its plugin serves")
        appState.readingPulseRuntime { appState.pulseUnseen = 0 }
        XCTAssertEqual(kept.runtime.pulseUnseen, 0)
        XCTAssertEqual(appState.pulseUnseen, 1, "the one on screen's count stays")
        kept.runtime.pulseFeedAppliedAt = (mac.id, Date())
        XCTAssertEqual(appState.pulseDashboardChips.map(\.unseen), [0, 1], "shown, its chip counts its own runtime's")
        XCTAssertEqual(counts.mints, 0, "no sign-in")
        // The one on screen's chip goes back to it.
        appState.openCombinedPulse(vps.id)
        XCTAssertEqual(appState.pulseDashboardID, vps.id)
        XCTAssertEqual(appState.pulseDashboardChips.map(\.unseen), [0, 1], "left, the page's read there is the newer")
        await appState.readOtherCombinedDashboardsPulse(force: true)
        XCTAssertEqual(appState.pulseDashboardChips.map(\.unseen), [3, 1], "then a newer background read's")
        XCTAssertFalse(appState.pulseExplainsLearning, "the one on screen's plugin")
        appState.isNativeHermesCallActive = false

        // A step tapped on Mac's Pulse, after the screen's chip was picked:
        // no switch for a page that left it.
        let leftStep = await appState.switchForFarPulseStep(for: mac.id)
        XCTAssertFalse(leftStep, "the page left Mac's Pulse")
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch")
        XCTAssertFalse(appState.pulseStepStands(on: mac.id), "nor a calendar change for it")
        XCTAssertTrue(appState.pulseStepStands(on: vps.id))

        // A step that opens a task or starts Do it's chat there switches
        // first, through the kept connection.
        appState.openCombinedPulse(mac.id)
        // A calendar change on Mac's Pulse goes ahead with no switch: this
        // phone fetches it through Mac's kept connection when it shares
        // with Mac, and never gets it when it shares with another Hermes
        // or with none.
        XCTAssertTrue(appState.pulseStepStands(on: mac.id))
        XCTAssertFalse(appState.pulseStepStands(on: vps.id), "the page shows Mac's now")
        XCTAssertFalse(appState.pulseStepStands(on: nil))
        XCTAssertTrue(appState.pulseApprovalRuntime(for: mac.id, sharingWith: mac.id) === kept.runtime)
        XCTAssertNil(appState.pulseApprovalRuntime(for: mac.id, sharingWith: nil))
        XCTAssertNil(appState.pulseApprovalRuntime(for: mac.id, sharingWith: UUID()), "shared with another Hermes")
        XCTAssertTrue(appState.pulseApprovalRuntime(for: vps.id, sharingWith: vps.id) === appState.runtimeOnScreen)
        XCTAssertNil(appState.phoneSync.preferences.destination, "sharing is off here")
        let unshared = await appState.applyPulseApproval("change-1", kind: .addEvent, sharing: appState.phoneSync.sharingSession,
                                                         from: mac.id)
        XCTAssertEqual(unshared, .off, "sharing is off")
        // A card's task on Mac's Pulse opens on Mac's own board, through
        // its kept connection, while it's connected; the one on screen's
        // opens in Tasks, and a dropped connection switches there.
        XCTAssertNil(appState.farPulseTaskStore(for: vps.id), "the one on screen's opens in Tasks")
        XCTAssertNil(appState.farPulseTaskStore(for: nil))
        let wasConnected = kept.runtime.isConnected
        kept.runtime.isConnected = false
        XCTAssertNil(appState.farPulseTaskStore(for: mac.id), "a dropped connection switches there")
        kept.runtime.isConnected = true
        XCTAssertTrue(kept.runtime.dashboardTicketBridge === kept.bridge)
        XCTAssertNotNil(appState.farPulseTaskStore(for: mac.id), "on Mac's own board")
        kept.runtime.isConnected = wasConnected
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch")
        // A step from the one on screen's Pulse doesn't go on another's.
        let screensStep = await appState.switchForFarPulseStep(for: vps.id)
        XCTAssertFalse(screensStep, "the page shows Mac's now")
        XCTAssertEqual(appState.activeDashboardID, vps.id)
        // A card's chat on Mac's Pulse opens as a chat link naming Mac is
        // routed (in place through its kept connection), at the message it
        // came from, with no switch here; Pulse's own chat opens nothing;
        // the screen's own cards open as before.
        let farCards: [[String: Any]] = [
            ["id": 1, "kind": "followup", "level": "push", "news": "Deck", "chat_id": "far-work",
             "profile": "work", "message_id": 42],
            ["id": 3, "kind": "brief", "level": "push", "news": "Morning", "chat_id": "pulse_chat", "message_id": 7],
        ]
        let farJSON: [String: Any] = ["home_chat_id": "pulse_chat", "cards": farCards]
        let farPage = try XCTUnwrap(PulseFeedPage(json: farJSON))
        XCTAssertEqual(farPage.cards.count, 2)
        kept.runtime.pulseHomeChatID = "pulse_chat"
        let service = PushNotificationService.shared
        if let target = service.pendingTarget { service.clearPendingTarget(target) }
        XCTAssertFalse(appState.openFarPulseCardChat(farPage.cards[0], for: vps.id), "not the Pulse the page shows")
        XCTAssertNil(service.pendingTarget)
        XCTAssertTrue(appState.openFarPulseCardChat(farPage.cards[1], for: mac.id), "Pulse's own chat: nothing to open")
        XCTAssertNil(service.pendingTarget)
        XCTAssertNil(appState.pendingArtifactReveal)
        XCTAssertTrue(appState.openFarPulseCardChat(farPage.cards[0], for: mac.id))
        XCTAssertEqual(service.pendingTarget?.sessionId, "far-work")
        XCTAssertEqual(service.pendingTarget?.dashboardID, mac.id, "routed to its own dashboard")
        XCTAssertEqual(service.pendingTarget?.profile, "work")
        XCTAssertEqual(service.pendingTarget?.isChatLink, true)
        XCTAssertEqual(appState.pendingArtifactReveal?.messageID, 42)
        XCTAssertEqual(appState.pendingArtifactReveal?.opening, "far-work")
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch")
        if let target = service.pendingTarget { service.clearPendingTarget(target) }
        appState.pendingArtifactReveal = nil
        // The card's profile is spelled by Mac's own default name, never
        // the screen's: "work" stays Mac's work profile though the screen
        // calls its default that, and Mac's own name for its default is
        // its default.
        let screensDefault = appState.defaultProfileName
        appState.defaultProfileName = "work"
        appState.profileAppearanceStore.saveDefaultName("Home", dashboardID: mac.id)
        XCTAssertTrue(appState.openFarPulseCardChat(farPage.cards[0], for: mac.id))
        XCTAssertEqual(service.pendingTarget?.profile, "work", "Mac's work profile, not the screen's default")
        if let target = service.pendingTarget { service.clearPendingTarget(target) }
        let homeJSON: [String: Any] = ["home_chat_id": "pulse_chat", "cards": [
            ["id": 4, "kind": "followup", "level": "push", "news": "Deck", "chat_id": "far-home", "profile": "home"] as [String: Any],
        ]]
        let homeCard = try XCTUnwrap(PulseFeedPage(json: homeJSON)?.cards.first)
        XCTAssertTrue(appState.openFarPulseCardChat(homeCard, for: mac.id))
        XCTAssertEqual(service.pendingTarget?.profile, "default", "Mac's own name for its default")
        if let target = service.pendingTarget { service.clearPendingTarget(target) }
        appState.defaultProfileName = screensDefault
        appState.profileAppearanceStore.saveDefaultName("", dashboardID: mac.id)
        appState.pendingArtifactReveal = nil
        let stepGoes = await appState.switchForFarPulseStep(for: mac.id)
        XCTAssertTrue(stepGoes)
        XCTAssertEqual(appState.activeDashboardID, mac.id)
        XCTAssertTrue(appState.client === outgoing, "switched through the kept connection")
        XCTAssertEqual(counts.mints, 0, "no sign-in")
        XCTAssertNil(appState.pulseShownDashboardID)
        XCTAssertTrue(appState.pulseDashboardChips.allSatisfy { $0.dashboardID != mac.id || $0.isShown },
                      "on screen, its chip is the page's own")
    }

    /// A dashboard let go while its Pulse shows in place: the page goes back
    /// to the one on screen's, so a runtime kept for it anew doesn't take
    /// the page over.
    func testAPulseShownInPlaceGoesBackToTheScreensWhenItsDashboardIsLetGo() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        XCTAssertNotNil(appState.keptDashboardRuntimes[mac.id])
        appState.keptDashboardJSONReader = { _, _ in ["cards": [], "unseen": 2] }
        await appState.readOtherCombinedDashboardsPulse()
        appState.openCombinedPulse(mac.id)
        XCTAssertEqual(appState.pulseDashboardID, mac.id)
        appState.dropKeptDashboardRuntime(mac.id, keepingLists: true)
        XCTAssertNil(appState.pulseShownDashboardID)
        XCTAssertEqual(appState.pulseDashboardID, vps.id)
        let dropped = appState.pulseDashboardChips.first { $0.dashboardID == mac.id }
        XCTAssertEqual(dropped?.switches, true, "its chip stays, as its last read, and switches")
        XCTAssertEqual(dropped?.isShown, false)

        appState.isNativeHermesCallActive = true
        appState.openCombinedPulse(mac.id)
        XCTAssertNil(appState.pulseShownDashboardID, "not shown in place: nothing to show it on")
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch during a call")
        appState.isNativeHermesCallActive = false
    }

    /// A notification from a combined dashboard kept beside the one on
    /// screen opens its chat in place, on that dashboard's runtime through
    /// its kept connection (no-switch stage 2): no switch, no ticket, no new
    /// socket.
    func testANotificationFromAKeptDashboardOpensInPlaceThroughItsKeptConnection() async throws {
        final class Counts { var connects = 0; var mints = 0; var opened: [(ObjectIdentifier, String)] = [] }
        let counts = Counts()
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.connectClient = { _ in counts.connects += 1 }
        operations.mintTicket = { _ in
            counts.mints += 1
            return "fresh-ticket"
        }
        // No history page here (the kept dashboard's page isn't loaded in
        // tests): the resume carries the rows.
        operations.persistedTranscript = { _, _, _ in .unavailable }
        operations.openSession = { client, sessionID, _ in
            counts.opened.append((ObjectIdentifier(client), sessionID))
            return SessionResumeResult(
                sessionId: sessionID,
                messages: [ChatMessage(id: "far-1", role: .assistant, content: "From the Mac", timestamp: "ts-f1")],
                snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
            )
        }
        let (appState, mac, vps, outgoing, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        XCTAssertTrue(kept.client === outgoing)
        var row = SessionSummary(id: "session-a", alternateIds: [], title: "Release prep", model: "Hermes", updatedLabel: "now",
                                 profile: "default", source: .chat, isActive: false, isArchived: false, lineageRootId: nil)
        row.combinedDashboardID = mac.id
        appState.combinedDashboardChats[mac.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(kept.bridge), profiles: ["default"], sessions: [row], at: Date()
        )
        // Its bots are read (none), so a Bot Chat's push could be told apart,
        // and its Pulse's feed is read, so its Pulse chat's could.
        appState.combinedDashboardBots[mac.id] = CombinedDashboardBots(
            client: ObjectIdentifier(kept.client), bots: [], avatars: [:], at: Date()
        )
        appState.combinedDashboardPulse[mac.id] = CombinedDashboardPulse(bridge: ObjectIdentifier(kept.bridge), unseen: 0, at: Date())

        let open = Task { @MainActor in
            await appState.openNotificationTargetOutcome(ConduitNotificationTarget(
                profile: "default", sessionId: "session-a", dashboardID: mac.id, type: "response.ready"
            ))
        }
        await waitUntil { appState.activeSessionId == "session-a" && appState.messages.contains { $0.id == "far-1" } }
        let outcome = await open.value
        XCTAssertEqual(outcome, .opened, "the route waits on the far open")
        XCTAssertNil(appState.errorMessage, "the far open's error")
        XCTAssertEqual(appState.messages.map(\.id), ["far-1"], "its rows are up")

        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch")
        XCTAssertEqual(appState.farChatDashboardID, mac.id, "the chat is the Mac's")
        XCTAssertEqual(counts.opened.last?.0, ObjectIdentifier(outgoing), "read through the kept connection")
        XCTAssertTrue(appState.keptDashboardRuntimes[mac.id]?.client === outgoing, "still kept")
        XCTAssertEqual(counts.connects, 0, "no socket is opened")
        XCTAssertEqual(counts.mints, 0, "no ticket is minted")
    }

    /// Issue 3057: a far push whose open fails is tried again, its words
    /// held for the retries' end; one Hermes refused isn't, and says so at
    /// once. It goes through the switch while its bots are unread or nothing
    /// knows where its Pulse lives, and a wait's card lands in the far chat.
    func testAFarPushThatFailsIsTriedAgainUnlessRefusedAndItsCardLandsInPlace() async throws {
        let delay = AppState.resumeAskAgainDelay
        AppState.resumeAskAgainDelay = .zero
        defer { AppState.resumeAskAgainDelay = delay }
        final class Script { var error: Error? }
        let script = Script()
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.persistedTranscript = { _, _, _ in .unavailable }
        operations.openSession = { _, sessionID, _ in
            if let error = script.error { throw error }
            return SessionResumeResult(
                sessionId: sessionID,
                messages: [ChatMessage(id: "far-2", role: .assistant, content: "From the Mac", timestamp: "ts-f2")],
                snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
            )
        }
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        var row = SessionSummary(id: "session-a", alternateIds: [], title: "Release prep", model: "Hermes", updatedLabel: "now",
                                 profile: "default", source: .chat, isActive: false, isArchived: false, lineageRootId: nil)
        row.combinedDashboardID = mac.id
        appState.combinedDashboardChats[mac.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(kept.bridge), profiles: ["default"], sessions: [row], at: Date()
        )
        let target = ConduitNotificationTarget(
            profile: "default", sessionId: "session-a", dashboardID: mac.id, type: "approval.needed",
            decision: .approval(sessionKey: "session-a", description: "Run the deploy", choices: ["once", "deny"])
        )

        let unreadBots = await appState.openFarNotificationInPlace(target, in: mac.id)
        XCTAssertNil(unreadBots, "its bots unread, it switches")
        appState.combinedDashboardBots[mac.id] = CombinedDashboardBots(
            client: ObjectIdentifier(kept.client), bots: [], avatars: [:], at: Date()
        )
        let unknownPulse = await appState.openFarNotificationInPlace(target, in: mac.id)
        XCTAssertNil(unknownPulse, "nothing knows where its Pulse lives: it switches, as its Pulse chat's push must")
        appState.pulseRememberedHomes[mac.id.uuidString] = "pulse-home"

        script.error = URLError(.timedOut)
        let passing = await appState.openFarNotificationInPlace(target, in: mac.id)
        XCTAssertEqual(passing, .retry, "a failure that may pass is tried again")
        XCTAssertEqual(appState.notificationRouteFailure?.target, target, "its words wait for the retries' end")

        // The authority's `not_found` may pass too.
        script.error = RpcError(code: 4001, message: "not_found", reason: "not_found", method: "session.resume")
        let notFound = await appState.openFarNotificationInPlace(target, in: mac.id)
        XCTAssertEqual(notFound, .retry)
        XCTAssertEqual(appState.notificationRouteFailure?.target, target)

        script.error = RpcError(code: 4007, message: "Session not found")
        let refused = await appState.openFarNotificationInPlace(target, in: mac.id)
        XCTAssertEqual(refused, .failed, "Hermes refused it: the same open would hear the same")
        XCTAssertNil(appState.notificationRouteFailure)
        // The card the push recorded left with the failed open (#3143).
        let storedCards = appState.act(onRuntime: kept.runtime) {
            appState.sessionPresentationCache.storedPendingDecisionKeys(
                profile: appState.presentationProfile(for: "session-a"), sessionIDs: ["session-a"]
            )
        }
        XCTAssertTrue(storedCards.isEmpty, "its card was evicted from the saved chat")
        XCTAssertEqual(appState.errorMessage, AppLocalization.string("WidgetLaunch.ConversationUnavailable"))

        script.error = nil
        // Listed again (a refusal may drop the row, as the switch's does).
        appState.combinedDashboardChats[mac.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(kept.bridge), profiles: ["default"], sessions: [row], at: Date()
        )
        let opened = await appState.openFarNotificationInPlace(target, in: mac.id)
        XCTAssertEqual(opened, .opened)
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch")
        XCTAssertEqual(appState.farChatDashboardID, mac.id)
        let card = appState.messages.first { $0.role == .approval }
        XCTAssertEqual(card?.approval?.status, .pending, "the push's card is in the far chat, answerable")
        XCTAssertEqual(appState.pendingNeedsYouReveal?.opening, "session-a")
    }

    func testAWidgetOrSiriChatOfAKeptDashboardOpensInPlaceThroughItsKeptConnection() async throws {
        final class Counts { var connects = 0; var opened: [(ObjectIdentifier, String)] = [] }
        let counts = Counts()
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.connectClient = { _ in counts.connects += 1 }
        // No history page here (the kept dashboard's page isn't loaded in
        // tests): the resume carries the rows (#3143).
        operations.persistedTranscript = { _, _, _ in .unavailable }
        operations.openSession = { client, sessionID, _ in
            counts.opened.append((ObjectIdentifier(client), sessionID))
            return SessionResumeResult(
                sessionId: sessionID,
                messages: [ChatMessage(id: "far-w1", role: .assistant, content: "From the Mac", timestamp: "ts-w1")],
                snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
            )
        }
        let (appState, mac, vps, outgoing, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        var row = SessionSummary(id: "session-a", alternateIds: [], title: "Release prep", model: "Hermes", updatedLabel: "now",
                                 profile: "default", source: .chat, isActive: false, isArchived: false, lineageRootId: nil)
        row.combinedDashboardID = mac.id
        appState.combinedDashboardChats[mac.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(kept.bridge), profiles: ["default"], sessions: [row], at: Date()
        )
        func link(_ sessionID: String) throws -> WidgetLaunchLink {
            try XCTUnwrap(WidgetLaunchLink(
                action: .resume,
                workspace: WidgetWorkspaceID(dashboardID: mac.id, profile: "default"),
                reference: WidgetConversationReference(kind: .dashboard, scopeProfile: "default", botName: nil,
                                                       botLabel: nil, sessionID: sessionID, isUnverified: false)
            ))
        }

        XCTAssertFalse(appState.openWidgetChatInPlace(try link("session-a")), "its bots unread, it switches")
        appState.combinedDashboardBots[mac.id] = CombinedDashboardBots(
            client: ObjectIdentifier(outgoing), bots: [], avatars: [:], at: Date()
        )
        XCTAssertFalse(appState.openWidgetChatInPlace(try link("session-unlisted")), "a chat its list doesn't hold switches")
        appState.pulseRememberedHomes[mac.id.uuidString] = "session-a"
        XCTAssertFalse(appState.openWidgetChatInPlace(try link("session-a")), "its Pulse chat switches")
        appState.pulseRememberedHomes[mac.id.uuidString] = nil
        appState.showVoiceSheet = true
        XCTAssertTrue(appState.isVoiceCallInProgress)
        XCTAssertFalse(appState.openWidgetChatInPlace(try link("session-a")), "during a call it refuses, as the switch's launch does")
        appState.showVoiceSheet = false
        XCTAssertTrue(appState.routeWidgetLaunchURL(try link("session-a").url))
        await waitUntil { appState.activeSessionId == "session-a" && appState.messages.contains { $0.id == "far-w1" } }
        XCTAssertEqual(appState.messages.map(\.id), ["far-w1"], "its rows are up")
        XCTAssertNil(appState.errorMessage)

        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch")
        XCTAssertEqual(appState.farChatDashboardID, mac.id, "the chat is the Mac's")
        XCTAssertEqual(counts.opened.last?.0, ObjectIdentifier(outgoing), "read through the kept connection")
        XCTAssertEqual(counts.connects, 0, "no socket is opened")
    }

    /// A far Bot Chat's Work panel reads its own dashboard's store
    /// (`chatBotWork`, `emptyBotWork` once let go), republishes when its
    /// workstreams change while open, routes `openCoordinator` to its far
    /// roster (refreshing when absent and surfacing unavailable rather than
    /// staying silent), and opens workstreams in place without switching.
    func testFarWorkPanelStoreWorkstreamsChangedOpenCoordinatorAndOpenWorkstream() async throws {
        final class Seen {
            var looked: [(ObjectIdentifier, String)] = []
            var opened: [(ObjectIdentifier, String, String?)] = []
            var refreshedClients: [ObjectIdentifier] = []
            var nextRoster: [BotProfile] = []
        }
        let seen = Seen()
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.persistedTranscript = { _, _, _ in .unavailable }
        operations.botRoster = { client in
            seen.refreshedClients.append(ObjectIdentifier(client))
            return BotRosterSnapshot(bots: seen.nextRoster, supportsBotProtocol: true)
        }
        operations.findBotChat = { client, name in
            seen.looked.append((ObjectIdentifier(client), name))
            let id = name == "delayed" ? "delayed-chat" : "far-atlas"
            return [BotChatLookupRow(id: id, title: BotMode.canonicalChatTitle)]
        }
        operations.openSessionWithProfile = { client, sessionID, _, profile in
            seen.opened.append((ObjectIdentifier(client), sessionID, profile))
            return SessionResumeResult(
                sessionId: sessionID,
                messages: [ChatMessage(id: "msg-\(sessionID)", role: .assistant, content: "Reply", timestamp: "ts-1")],
                snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
            )
        }
        let (appState, mac, vps, outgoing, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])

        // 1. `chatBotWork` picks screenBotWork vs kept runtime's store, and
        // `onWorkstreamsChanged` publishes when the far chat is on screen.
        XCTAssertTrue(appState.chatBotWork === appState.screenBotWork)
        var publishes = 0
        let cancellable = appState.objectWillChange.sink { _ in publishes += 1 }
        _ = cancellable
        let work1 = try XCTUnwrap(BotWorkSnapshot(response: [
            "ok": true, "policy": "strict", "bot": "Atlas", "bot_chat": "far-atlas",
            "counts": ["working": 1, "needs_you": 0, "ready": 0, "waiting": 0],
            "work": [["ref": "W1", "kind": "workstream", "status": "running", "title": "Fix bug",
                      "session_id": "far-w1", "closed": false, "actions": ["send", "stop"]]],
        ], profile: "atlas"))
        let beforeQuiet = publishes
        kept.runtime.botWork.set(work1)
        XCTAssertEqual(publishes, beforeQuiet, "off screen: kept store change does not publish AppState")

        appState.farChat = FarChatOwner(dashboardID: mac.id, profile: "atlas")
        XCTAssertTrue(appState.chatBotWork === kept.runtime.botWork)
        XCTAssertFalse(appState.chatBotWork === appState.screenBotWork)

        let work2 = try XCTUnwrap(BotWorkSnapshot(response: [
            "ok": true, "policy": "strict", "bot": "Atlas", "bot_chat": "far-atlas",
            "counts": ["working": 2, "needs_you": 0, "ready": 0, "waiting": 0],
            "work": [
                ["ref": "W1", "kind": "workstream", "status": "running", "title": "Fix bug",
                 "session_id": "far-w1", "closed": false, "actions": ["send", "stop"]],
                ["ref": "W2", "kind": "workstream", "status": "running", "title": "Add tests",
                 "session_id": "far-w2", "closed": false, "actions": ["send", "stop"]],
            ],
        ], profile: "atlas"))
        let beforeShown = publishes
        kept.runtime.botWork.set(work2)
        XCTAssertGreaterThan(publishes, beforeShown, "open far chat publishes on workstreamsChanged")

        // 2. `openWorkstream` and far workstream `openAppLink` hand off the
        // kept socket and open in place without switching dashboards.
        let w1 = try XCTUnwrap(work2.items.first { $0.ref == "W1" })
        appState.openWorkstream(w1, profile: "atlas", in: mac.id)
        await waitUntil { appState.activeSessionId == "far-w1" && appState.messages.contains { $0.id == "msg-far-w1" } }
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch")
        XCTAssertEqual(appState.farChat, FarChatOwner(dashboardID: mac.id, profile: "atlas"))
        let handedAtlas = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id]?.client)
        XCTAssertEqual(handedAtlas.profile, "atlas")
        XCTAssertEqual(seen.opened.last?.0, ObjectIdentifier(handedAtlas))
        XCTAssertEqual(seen.opened.last?.1, "far-w1")
        // A Cron run of the screen's under the workstream chat's id never
        // adds its stored id to the far chat's Artifacts, checklist and
        // card ids (#3218's review).
        var screenCron = session("far-w1", profile: "atlas")
        screenCron.storedSessionId = "vps-cron-stored"
        appState.cronSessions = [screenCron]
        XCTAssertFalse(appState.activeChatArtifactSessionIDs.contains("vps-cron-stored"))
        appState.cronSessions = []

        appState.openAppLink(.session(id: "far-w2", profile: "atlas", dashboard: mac.id.uuidString))
        await waitUntil { appState.activeSessionId == "far-w2" && appState.messages.contains { $0.id == "msg-far-w2" } }
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch on far workstream link")
        XCTAssertEqual(appState.farChat, FarChatOwner(dashboardID: mac.id, profile: "atlas"))

        // 3. `openCoordinator` picks the far roster's bot over a namesake
        // on screen (#3198).
        let screenAtlas = BotProfile(name: "atlas", botTitle: nil, displayName: "Screen Atlas", profileDescription: "",
                                     model: nil, provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false,
                                     appearanceColor: nil,
                                     canonicalSession: BotCanonicalSession(id: "screen-atlas", resolvedID: nil, lastActive: nil, preview: nil),
                                     lastActive: nil)
        let farAtlas = BotProfile(name: "atlas", botTitle: nil, displayName: "Far Atlas", profileDescription: "",
                                  model: nil, provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false,
                                  appearanceColor: nil,
                                  canonicalSession: BotCanonicalSession(id: "far-atlas", resolvedID: nil, lastActive: nil, preview: nil),
                                  lastActive: nil)
        appState.runtimeOnScreen.botRoster = [screenAtlas]
        kept.runtime.botRoster = [farAtlas]
        appState.activeSessionId = "far-w1"
        appState.farChat = FarChatOwner(dashboardID: mac.id, profile: "atlas")
        appState.openCoordinator(profile: "atlas")
        await waitUntil { appState.activeSessionId == "far-atlas" && appState.messages.contains { $0.id == "msg-far-atlas" } }
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch")
        XCTAssertEqual(appState.farChatDashboardID, mac.id)
        XCTAssertEqual(seen.opened.last?.1, "far-atlas", "opened the far roster's bot, not screen-atlas")

        // Missing from far roster: refreshes the far roster and surfaces
        // unavailable when still gone (#3198).
        kept.runtime.botRoster = []
        appState.combinedDashboardBots[mac.id] = nil
        appState.activeSessionId = "far-w1"
        appState.farChat = FarChatOwner(dashboardID: mac.id, profile: "atlas")
        appState.errorMessage = nil
        seen.nextRoster = []
        appState.openCoordinator(profile: "missing")
        await waitUntil { appState.errorMessage != nil }
        let handedClient = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id]?.client)
        XCTAssertTrue(seen.refreshedClients.contains(ObjectIdentifier(handedClient)))
        XCTAssertEqual(appState.errorMessage, AppState.missingLinkedBotMessage(for: .available))

        // Refresh finds a newly added bot and opens its Bot Chat in place.
        let delayed = BotProfile(name: "delayed", botTitle: nil, displayName: "Delayed", profileDescription: "",
                                 model: nil, provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false,
                                 appearanceColor: nil,
                                 canonicalSession: BotCanonicalSession(id: "delayed-chat", resolvedID: nil, lastActive: nil, preview: nil),
                                 lastActive: nil)
        kept.runtime.botRoster = []
        appState.errorMessage = nil
        seen.nextRoster = [delayed]
        appState.openCoordinator(profile: "delayed")
        await waitUntil { appState.activeSessionId == "delayed-chat" && appState.messages.contains { $0.id == "msg-delayed-chat" } }
        XCTAssertEqual(appState.activeDashboardID, vps.id)
        XCTAssertEqual(appState.farChatDashboardID, mac.id)

        // Clear the shared seed session so mac and vps are distinct Hermes hosts, not twins.
        appState.combinedDashboardChats[mac.id] = nil
        appState.runtimeOnScreen.sessions = []

        // ChatAskedQuestionBar reads the far chat's own dashboard waits and
        // ignores a same-session wait on the dashboard on screen (#3199).
        var farAsked = NeedsYouItem(waitID: "asked-P11", profile: "delayed", kind: .question, sessionIDs: ["delayed-chat"],
                                    since: Date(timeIntervalSince1970: 10))
        farAsked.asked = BotWorkCoordination.Item(row: ["id": "P11", "kind": "proposal", "at": 10.0,
                                                        "text": "Continue?", "status": "open", "actions": ["approve", "decline"]])
        var screenCollision = NeedsYouItem(waitID: "asked-P12", profile: "delayed", kind: .question, sessionIDs: ["delayed-chat"],
                                           since: Date(timeIntervalSince1970: 20))
        screenCollision.asked = BotWorkCoordination.Item(row: ["id": "P12", "kind": "proposal", "at": 20.0,
                                                               "text": "Wrong host?", "status": "open", "actions": ["approve", "decline"]])
        XCTAssertFalse(appState.isOpenChat(screenCollision))
        appState.needsYou.apply([screenCollision], profile: "delayed", dashboardID: vps.id) { _ in false }
        appState.needsYou.applyOther([farAsked], profile: "delayed", dashboardID: mac.id) { _ in false }
        XCTAssertEqual(ChatAskedQuestionBar.questions(in: appState.needsYou, for: appState).map(\.waitID), ["asked-P11"])
        appState.needsYou.dropAnsweredQuestion("P11", profile: "delayed", dashboardID: mac.id)
        XCTAssertTrue(ChatAskedQuestionBar.questions(in: appState.needsYou, for: appState).isEmpty)

        // 4. Dropped far runtime falls back to `emptyBotWork`, never `screenBotWork`.
        appState.dropKeptDashboardRuntime(mac.id, keepingLists: true)
        XCTAssertTrue(appState.chatBotWork === appState.emptyBotWork)
        XCTAssertFalse(appState.chatBotWork === appState.screenBotWork)
        _ = outgoing
    }

    /// Back while another combined dashboard's workstream opens in place
    /// stays on the list, as for this dashboard's
    /// (`testBackWhileAWorkstreamOpensStaysOnTheList`).
    func testBackWhileAFarWorkstreamOpensStaysOnTheList() async throws {
        let resume = ControlledSuspension()
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.persistedTranscript = { _, _, _ in .unavailable }
        operations.openSessionWithProfile = { _, sessionID, compact, _ in
            // With no history to read, the open resumes again in full: only
            // its first resume waits.
            if compact, sessionID.hasPrefix("far-w") { await resume.suspend() }
            return SessionResumeResult(
                sessionId: sessionID,
                messages: [ChatMessage(id: "msg-\(sessionID)", role: .assistant, content: "Reply", timestamp: "ts-1")],
                snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
            )
        }
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)

        appState.showSidebar = false
        func landed(_ id: String) async throws {
            try await waitUntilOrFail("\(id) landed") {
                appState.explicitSessionOpenRequestID == nil && appState.messages.first?.id == "msg-\(id)"
            }
        }
        XCTAssertNotNil(appState.openFarWorkstreamInPlace("far-w1", profile: "atlas", in: mac.id))
        await resume.waitUntilSuspended()
        XCTAssertEqual(appState.activeSessionId, "far-w1")
        appState.showSidebar = true
        appState.noteChatScreenLeft()
        resume.resume()
        try await landed("far-w1")
        // The open's own last step, after its task's value.
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(appState.showSidebar, "Back stands")

        XCTAssertNotNil(appState.openFarWorkstreamInPlace("far-w2", profile: "atlas", in: mac.id))
        await resume.waitUntilSuspended()
        resume.resume()
        try await landed("far-w2")
        try await waitUntilOrFail("a later open comes forward over the list") { !appState.showSidebar }
    }

    /// A question answered on another combined dashboard that is the same
    /// Hermes as the one on screen, through `answerBotQuestion` itself:
    /// both dashboards' copies leave Needs you (issue 3147, #3223's review).
    func testAnAnswerOnAFarTwinDropsBothCopiesOfItsQuestion() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        // Its answer goes out through a bridge this test answers.
        let farHeld = HeldDashboardRequests(baseURL: mac.normalizedURL)
        addTeardownBlock { @MainActor in farHeld.shutdown() }
        kept.runtime.dashboardTicketBridge = farHeld.bridge

        // One Hermes saved twice: both list the same chat and the question.
        appState.runtimeOnScreen.sessions = [session("shared-1", profile: "default")]
        var farRow = session("shared-1", profile: "default")
        farRow.combinedDashboardID = mac.id
        appState.combinedDashboardChats[mac.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(kept.bridge), profiles: ["default"], sessions: [farRow], at: Date()
        )
        let asked = NeedsYouItem(waitID: "asked-P7", profile: "default", kind: .question, sessionIDs: ["shared-1"],
                                 since: Date(timeIntervalSince1970: 10))
        appState.needsYou.apply([asked], profile: "default", dashboardID: vps.id) { _ in false }
        appState.needsYou.applyOther([asked], profile: "default", dashboardID: mac.id) { _ in false }
        XCTAssertTrue(appState.needsYou.items.contains { $0.waitID == "asked-P7" })
        XCTAssertNotNil(appState.needsYou.otherDashboards[mac.id])

        let question = try XCTUnwrap(BotWorkCoordination.Item(row: [
            "id": "P7", "kind": "proposal", "at": 10.0, "text": "Continue?", "status": "open", "actions": ["approve", "decline"],
        ]))
        let answer = Task {
            await appState.actAcrossAwaits(onRuntime: kept.runtime) {
                await appState.answerBotQuestion(question, profile: "default", approved: true)
            }
        }
        try await farHeld.answer(["ok": true])
        let took = await answer.value

        XCTAssertTrue(took)
        XCTAssertEqual(farHeld.sent.first?.method, "POST", "answered on its own dashboard")
        XCTAssertFalse(appState.needsYou.items.contains { $0.waitID == "asked-P7" }, "the screen's copy goes with it")
        XCTAssertNil(appState.needsYou.otherDashboards[mac.id], "and its own")
    }

    /// Issue 3147: one Hermes saved twice lists the same chat on both
    /// addresses, so a delete on the address the call isn't on lets go of
    /// the call's chat too. Before the two are known as one Hermes, a
    /// delete there is another chat's.
    func testADeleteOnAHermesTwinsAddressLetsGoOfTheCallsChat() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        let callChat = VoiceThreadTarget(runtimeSessionID: "shared-1", storedSessionID: nil, title: "Shared")
        appState.voiceBackgroundJobSupervisor.attachLiveThread(callChat)
        XCTAssertEqual(appState.callChatsDashboardID, vps.id, "the call's chats are the dashboard on screen's")

        // The stand-in Hermes opens any chat asked of it, so the switch may
        // resume the Mac's open chat here and list it as this dashboard's
        // own: the two share nothing before the chat below.
        appState.runtimeOnScreen.sessions = []
        XCTAssertTrue(
            appState.combinedHermesTwins(of: mac.id).isEmpty,
            "the two share \(appState.combinedHermesEvidence)"
        )
        appState.noteCallChatDeleted(["shared-1"], dashboardID: mac.id)
        XCTAssertFalse(appState.voiceBackgroundJobSupervisor.isDeletedChat(callChat), "another Hermes' chat under the same id")
        XCTAssertEqual(appState.voiceBackgroundJobSupervisor.liveThread, callChat)

        // One Hermes saved twice: both list the same chat.
        appState.runtimeOnScreen.sessions = [session("shared-1", profile: "default")]
        var farRow = session("shared-1", profile: "default")
        farRow.combinedDashboardID = mac.id
        appState.combinedDashboardChats[mac.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(kept.bridge), profiles: ["default"], sessions: [farRow], at: Date()
        )
        XCTAssertEqual(appState.combinedHermesTwins(of: mac.id), [vps.id])
        // Noted from the far chat's own scope, as its delete does.
        appState.act(onRuntime: kept.runtime) { appState.noteCallChatDeleted(["shared-1"], dashboardID: mac.id) }
        XCTAssertTrue(appState.voiceBackgroundJobSupervisor.isDeletedChat(callChat), "the same chat, deleted on its other address")
    }

    /// Issue 3147: a far chat's resume still owed is asked again at its
    /// dashboard's next chat read, once no call start holds its socket,
    /// and another chat opened meanwhile is owed nothing.
    func testAnOwedFarChatResumeIsAskedAgainAtItsDashboardsNextChatRead() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        let farProfile = kept.runtime.activeProfile
        appState.keptDashboardJSONReader = { _, path in
            if path == "/api/profiles" { return ["profiles": [farProfile]] }
            return ["sessions": [[String: Any]]()]
        }
        appState.farChat = FarChatOwner(dashboardID: mac.id, profile: farProfile)
        appState.farChatResumeOwedAfterCallStart = mac.id
        appState.farCallStartsInFlight[mac.id] = 1
        await appState.readOtherCombinedDashboardsChats(force: true, only: mac.id)
        XCTAssertEqual(appState.farChatResumeOwedAfterCallStart, mac.id, "a start still holds the socket: not asked yet")
        appState.farCallStartsInFlight[mac.id] = nil
        await appState.readOtherCombinedDashboardsChats(force: true, only: mac.id)
        XCTAssertNil(appState.farChatResumeOwedAfterCallStart, "asked again at its next chat read")

        appState.farChatResumeOwedAfterCallStart = mac.id
        appState.activeSessionId = "another-chat"
        XCTAssertNil(appState.farChatResumeOwedAfterCallStart, "another chat opened: the resume was the one before's")
    }

    /// What another combined dashboard's scope reads of the group and of
    /// its own connection (Yelan audits 3165, 3166, 3209 and 3210): one
    /// Hermes saved twice is found from there too, an answer asked there
    /// outlives a switch on screen, its plugin's version comes with the
    /// cached report, and once it's let go it stops saying it's connected.
    func testAFarScopeReadsItsTwinsItsOwnFenceAndItsPluginsVersion() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])

        // One Hermes saved twice: both dashboards list the same chat and
        // the same question.
        appState.runtimeOnScreen.sessions = [session("shared-1", profile: "default")]
        var farRow = session("shared-1", profile: "default")
        farRow.combinedDashboardID = mac.id
        appState.combinedDashboardChats[mac.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(kept.bridge), profiles: ["default"], sessions: [farRow], at: Date()
        )
        let asked = NeedsYouItem(waitID: "asked-P7", profile: "default", kind: .question, sessionIDs: ["shared-1"],
                                 since: Date(timeIntervalSince1970: 10))
        appState.needsYou.apply([asked], profile: "default", dashboardID: vps.id) { _ in false }
        appState.needsYou.applyOther([asked], profile: "default", dashboardID: mac.id) { _ in false }
        let onScreen = appState.combinedHermesGroups
        XCTAssertNotNil(onScreen[vps.id])
        XCTAssertEqual(onScreen[mac.id], onScreen[vps.id])
        let inFarScope = appState.act(onRuntime: kept.runtime) { appState.combinedHermesGroups }
        XCTAssertNotNil(inFarScope[vps.id], "the dashboard on screen has its evidence when read in the far scope")
        XCTAssertEqual(inFarScope[mac.id], inFarScope[vps.id], "so an answer given on the far twin finds the screen's copy")
        // Answered on the far twin, with the screen as its twin: both go.
        let twins = appState.act(onRuntime: kept.runtime) { appState.combinedHermesTwins(of: appState.activeDashboardID) }
        XCTAssertEqual(twins, [vps.id], "the twins an answer in the far scope drops with its own copy")
        XCTAssertEqual(appState.combinedHermesTwins(of: vps.id), [mac.id])
        appState.needsYou.dropAnsweredQuestion("P7", profile: "default", dashboardID: mac.id, alsoOn: twins)
        XCTAssertFalse(appState.needsYou.items.contains { $0.waitID == "asked-P7" }, "the screen's copy goes too")
        XCTAssertNil(appState.needsYou.otherDashboards[mac.id])

        // A far answer's fence follows its own kept connection, not the
        // screen's switches; the screen's own still follows the visit.
        let farOwner = try XCTUnwrap(appState.act(onRuntime: kept.runtime) { appState.currentDashboardRuntimeOwner() })
        XCTAssertTrue(farOwner.isFar)
        let screenOwner = appState.currentDashboardRuntimeOwner()
        XCTAssertNotEqual(screenOwner?.isFar, true)
        appState.dashboardSwitchGeneration &+= 1
        XCTAssertTrue(appState.act(onRuntime: kept.runtime) { appState.ownsDashboardRuntime(farOwner) },
                      "a switch between two other dashboards doesn't discard its answer")
        if let screenOwner {
            XCTAssertFalse(appState.ownsDashboardRuntime(screenOwner), "an answer to an earlier visit of the screen's is dropped")
        }

        // The cached report carries the plugin's version and running state.
        kept.runtime.notifierPlugin.state = .unknown
        kept.runtime.notifierPlugin.runtime = nil
        appState.combinedDashboardPluginCapabilities[mac.id] = try XCTUnwrap(KeptPluginReport(
            bridge: ObjectIdentifier(kept.bridge),
            response: ["ok": true, "version": "0.200.0", "loaded_version": "0.200.0", "capabilities": ["voice-tools"]]
        ))
        appState.ensureKeptPluginReport(for: mac.id)
        XCTAssertEqual(kept.runtime.notifierPlugin.state, .reported(version: "0.200.0", capabilities: ["voice-tools"]))
        XCTAssertEqual(kept.runtime.notifierPlugin.runtime?.loadedVersion, "0.200.0")
        XCTAssertTrue(kept.runtime.notifierPlugin.servesLocationVoice, "version-gated voice tools aren't read as too old")
        XCTAssertTrue(kept.runtime.notifierPlugin.recordsSpokenQuestionAnswers)

        // Kept again after a visit, the bridge is the same and the runtime
        // is new: an answer still holding the earlier one is dropped.
        appState.keptDashboardRuntimes[mac.id] = KeptDashboardRuntime(
            client: kept.client, bridge: kept.bridge, connection: kept.connection, keptAt: Date()
        )
        XCTAssertFalse(appState.act(onRuntime: kept.runtime) { appState.ownsDashboardRuntime(farOwner) },
                       "an answer to an earlier keep doesn't land in a retired runtime")
        appState.keptDashboardRuntimes[mac.id] = kept
        XCTAssertTrue(appState.act(onRuntime: kept.runtime) { appState.ownsDashboardRuntime(farOwner) })

        // A call still starting there with no switch holds its connection
        // as a running call does: not let go by the cap or the grace, and
        // its socket not handed to another profile under the start (issue 3164).
        XCTAssertFalse(appState.liveCallHolds(dashboard: mac.id))
        appState.farCallStartsInFlight[mac.id] = 1
        XCTAssertTrue(appState.farCallStartHolds(dashboard: mac.id))
        XCTAssertTrue(appState.liveCallHolds(dashboard: mac.id))
        XCTAssertNil(appState.keptRuntime(mac.id, on: "another-profile"), "its socket stays on the start's profile")
        XCTAssertTrue(appState.keptRuntime(mac.id, on: kept.runtime.activeProfile) === kept.runtime)
        XCTAssertFalse(appState.liveCallHolds(dashboard: vps.id), "only the dashboard the call starts on")
        // Its dashboard dropping ends what the start began: only a start's,
        // and only on the dashboard the call began on.
        XCTAssertFalse(appState.endLiveCallStartLosingItsDashboard(mac.id), "no call has begun there yet")
        appState.liveCallDashboardID = mac.id
        XCTAssertFalse(appState.endLiveCallStartLosingItsDashboard(vps.id))
        XCTAssertTrue(appState.endLiveCallStartLosingItsDashboard(mac.id))
        appState.liveCallDashboardID = nil
        // Its chat on screen, on another profile than the start's: the
        // resume its connection's return asks for is refused and owed, and
        // is nobody's once the chat leaves the screen (issue 3147).
        appState.farCallStartsInFlight[mac.id] = 1
        appState.farChat = FarChatOwner(dashboardID: mac.id, profile: "another-profile")
        appState.resumeFarChatAfterReconnect(mac.id)
        XCTAssertEqual(appState.farChatResumeOwedAfterCallStart, mac.id, "refused under the start, it is owed")
        appState.farChat = nil
        appState.resumeFarChatAfterReconnect(mac.id)
        XCTAssertNil(appState.farChatResumeOwedAfterCallStart, "its chat left the screen")
        appState.farCallStartsInFlight[mac.id] = nil
        // A far chat's resume the start held off goes ahead when the last
        // start there ends, and is owed to nobody after.
        appState.farCallStartsInFlight[mac.id] = 2
        appState.farChatResumeOwedAfterCallStart = mac.id
        appState.farCallStartEnded(mac.id)
        XCTAssertEqual(appState.farCallStartsInFlight[mac.id], 1)
        XCTAssertEqual(appState.farChatResumeOwedAfterCallStart, mac.id, "another start still holds the socket")
        appState.farCallStartEnded(mac.id)
        XCTAssertNil(appState.farCallStartsInFlight[mac.id])
        XCTAssertNil(appState.farChatResumeOwedAfterCallStart)
        XCTAssertFalse(appState.liveCallHolds(dashboard: mac.id))
        appState.farCallStartEnded(mac.id)
        XCTAssertNil(appState.farCallStartsInFlight[mac.id], "an end with no start counts nothing")

        // Let go, its runtime stops saying it's connected to a scope that
        // still holds it, and its answers no longer stand.
        XCTAssertTrue(appState.act(onRuntime: kept.runtime) { appState.isConnected })
        appState.dropKeptDashboardRuntime(mac.id, keepingLists: true)
        XCTAssertFalse(kept.runtime.isConnected)
        XCTAssertFalse(appState.act(onRuntime: kept.runtime) { appState.isConnected })
        XCTAssertFalse(appState.act(onRuntime: kept.runtime) { appState.ownsDashboardRuntime(farOwner) })

        // With the screen on a dashboard outside the group, the group's own
        // twins are still found, from the screen and from a far scope, and
        // the one on screen is nobody's twin.
        let third = SavedDashboard(id: UUID(), label: "Third", normalizedURL: "https://127.0.0.3:1", combined: true)
        var alone = vps
        alone.combined = false
        appState.savedDashboardRegistry = SavedDashboardRegistry(activeDashboardID: vps.id, dashboards: [mac, alone, third])
        var thirdRow = session("shared-1", profile: "default")
        thirdRow.combinedDashboardID = third.id
        appState.combinedDashboardChats[mac.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(kept.bridge), profiles: ["default"], sessions: [farRow], at: Date()
        )
        appState.combinedDashboardChats[third.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(kept.bridge), profiles: ["default"], sessions: [thirdRow], at: Date()
        )
        for groups in [appState.combinedHermesGroups, appState.act(onRuntime: kept.runtime) { appState.combinedHermesGroups }] {
            XCTAssertNotNil(groups[mac.id])
            XCTAssertEqual(groups[mac.id], groups[third.id], "two kept dashboards of the group are still found to be one Hermes")
            XCTAssertNil(groups[vps.id], "the dashboard on screen, outside the group, has no evidence")
        }
        // Sharing only a Bot Chat, they are still one Hermes: their bots as
        // last read count, with no grid on screen to show them.
        appState.combinedDashboardChats[mac.id] = nil
        appState.combinedDashboardChats[third.id] = nil
        XCTAssertNil(appState.combinedHermesGroups[mac.id])
        let raiden = BotProfile(
            name: "raiden", botTitle: nil, displayName: "raiden", profileDescription: "", model: nil,
            provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false, appearanceColor: nil,
            canonicalSession: BotCanonicalSession(id: "stored-raiden", resolvedID: nil, lastActive: nil, preview: nil),
            lastActive: nil
        )
        for id in [mac.id, third.id] {
            appState.combinedDashboardBots[id] = CombinedDashboardBots(
                client: ObjectIdentifier(kept.bridge), bots: [raiden], avatars: [:], at: Date()
            )
        }
        XCTAssertEqual(appState.combinedHermesTwins(of: mac.id), [third.id])
        XCTAssertEqual(appState.combinedHermesTwins(of: vps.id), [])
    }

    /// A far chat left mid-reply by New Chat or by a profile switch on the
    /// screen's dashboard is followed under its own dashboard and profile,
    /// where its events come, not under the screen's (issue 3217).
    func testAFarChatLeftByNewChatOrAProfileSwitchIsFollowedOnItsOwnDashboard() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        appState.backgroundChats = []
        appState.activeSessionId = "far-s"
        appState.farChat = FarChatOwner(dashboardID: mac.id, profile: kept.runtime.activeProfile)
        appState.messages = [ChatMessage(id: "u1", role: .user, content: "Go", timestamp: "ts-u1")]

        // What both a profile switch and New Chat call before they change anything.
        let followed = appState.followChatBeingLeft(turnWasRunning: true)
        XCTAssertEqual(followed?.contains("far-s"), true)
        XCTAssertEqual(appState.backgroundChats.map(\.dashboardID), [mac.id], "its own dashboard's copy, not the screen's")
        XCTAssertNotEqual(appState.backgroundChats.first?.dashboardID, vps.id)
        XCTAssertEqual(appState.backgroundChats.first?.profile, kept.runtime.activeProfile)
        XCTAssertEqual(appState.backgroundChats.first?.isRunning, true)

        // A New Chat that started nothing lets go of it on its own runtime too.
        appState.onChatRuntimeNow { appState.releaseFollowedChat(answering: ["far-s"]) }
        XCTAssertTrue(appState.backgroundChats.isEmpty)

        // Its dashboard gone, nothing is followed under the screen's.
        appState.dropKeptDashboardRuntime(mac.id, keepingLists: true)
        XCTAssertNil(appState.followChatBeingLeft(turnWasRunning: true))
        XCTAssertTrue(appState.backgroundChats.isEmpty)
    }

    /// `botWorkClient` and `botWorkSettingsClient` send to the kept
    /// runtime's bridge (never the screen's) and follow a bridge replacement
    /// on that runtime between sends (#3198).
    func testAKeptDashboardsBotWorkClientUsesAndFollowsItsRuntimesBridge() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])

        let firstHeld = HeldDashboardRequests(baseURL: mac.normalizedURL, dashboardID: mac.id)
        let secondHeld = HeldDashboardRequests(baseURL: mac.normalizedURL, dashboardID: mac.id)
        let screenHeld = HeldDashboardRequests(baseURL: vps.normalizedURL, dashboardID: vps.id)
        addTeardownBlock { @MainActor in
            firstHeld.shutdown()
            secondHeld.shutdown()
            screenHeld.shutdown()
        }
        appState.installDashboardTicketBridgeForTesting(screenHeld.bridge)
        kept.runtime.dashboardTicketBridge = firstHeld.bridge
        kept.runtime.notifierPlugin.state = .reported(
            version: "0.200.0",
            capabilities: [
                BotWorkstreamsClient.capability,
                BotWorkSettingsClient.capability,
                DashboardPath.dashboardProfilesCapability,
            ]
        )

        let client = appState.act(onRuntime: kept.runtime) { appState.botWorkClient(profile: "atlas") }
        let settingsClient = appState.act(onRuntime: kept.runtime) { appState.botWorkSettingsClient(profile: "atlas") }

        let listTask = Task { try await client.list() }
        try await firstHeld.waitForRequests(1)
        XCTAssertTrue(screenHeld.sent.isEmpty)
        XCTAssertEqual(firstHeld.sent.first?.path, BotWorkstreamsClient.path)
        XCTAssertEqual(firstHeld.sent.first?.query, "\(DashboardPath.conduitProfileParameter)=atlas")
        try await firstHeld.answer([
            "ok": true, "policy": "strict", "bot": "Atlas", "bot_chat": "far-atlas",
            "counts": ["working": 1, "needs_you": 0, "ready": 0, "waiting": 0],
            "work": [["ref": "W1", "kind": "workstream", "status": "running", "title": "Bug",
                      "session_id": "far-w1", "closed": false, "actions": ["send"]]],
        ])
        let snapshot = try await listTask.value
        XCTAssertEqual(snapshot.items.map(\.ref), ["W1"])

        // Replace the bridge on the kept runtime between sends: the same
        // clients send their next requests to the replacement bridge.
        kept.runtime.dashboardTicketBridge = secondHeld.bridge

        let actTask = Task { try await client.act(ref: "W1", action: .pin) }
        try await secondHeld.waitForRequests(1)
        XCTAssertEqual(firstHeld.sent.count, 1, "the old bridge received nothing more")
        XCTAssertTrue(screenHeld.sent.isEmpty)
        XCTAssertEqual(secondHeld.sent.first?.method, "POST")
        XCTAssertEqual(secondHeld.sent.first?.path, "\(BotWorkstreamsClient.path)/W1/pin")
        try await secondHeld.answer([
            "ok": true,
            "work": ["ref": "W1", "kind": "workstream", "status": "running", "title": "Bug",
                     "session_id": "far-w1", "closed": false, "pinned": true, "actions": ["send"]],
        ])
        let updated = try await actTask.value
        XCTAssertEqual(updated?.isPinned, true)

        let settingsTask = Task { try await settingsClient.load() }
        try await secondHeld.waitForRequests(2)
        XCTAssertEqual(secondHeld.sent.last?.path, BotWorkSettingsClient.path)
        try await secondHeld.answer(["ok": true, "policy": "strict", "max_running": 4])
        let loadedSettings = try await settingsTask.value
        XCTAssertEqual(loadedSettings.policy, .strict)
    }

    /// Needs you opens another combined dashboard's chat, Bot Chat and
    /// workstream waits in place on its kept runtime, draws and retracts
    /// row-carried question cards on that runtime, and falls back to a switch
    /// (with its call refusal) only once the kept connection drops.
    func testFarNeedsYouChatAndBotChatWaitsOpenInPlaceAndFallbackWhenDropped() async throws {
        final class Seen {
            var looked: [(ObjectIdentifier, String)] = []
            var opened: [(ObjectIdentifier, String, String?)] = []
        }
        let seen = Seen()
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.persistedTranscript = { _, _, _ in .unavailable }
        operations.findBotChat = { client, name in
            seen.looked.append((ObjectIdentifier(client), name))
            return [BotChatLookupRow(id: "far-atlas", title: BotMode.canonicalChatTitle)]
        }
        operations.openSessionWithProfile = { client, sessionID, _, profile in
            seen.opened.append((ObjectIdentifier(client), sessionID, profile))
            let resolvedID = sessionID == "far-stored" ? "far-runtime" : sessionID
            return SessionResumeResult(
                sessionId: resolvedID,
                messages: [ChatMessage(id: "msg-\(sessionID)", role: .assistant, content: "Reply", timestamp: "ts-1")],
                snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
            )
        }
        let (appState, mac, vps, outgoing, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        _ = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        // Clear the shared seed session so mac and vps stay distinct Hermes hosts.
        appState.combinedDashboardChats[mac.id] = nil
        appState.runtimeOnScreen.sessions = []

        let atlas = BotProfile(name: "atlas", botTitle: nil, displayName: "Atlas", profileDescription: "", model: nil,
                               provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false, appearanceColor: nil,
                               canonicalSession: BotCanonicalSession(id: "far-atlas", resolvedID: nil, lastActive: nil, preview: nil),
                               lastActive: nil)
        appState.combinedDashboardBots[mac.id] = CombinedDashboardBots(
            client: ObjectIdentifier(outgoing), bots: [atlas], avatars: [:], at: Date()
        )
        let listedChat = session("far-stored", profile: "default")
        appState.combinedDashboardChats[mac.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(try XCTUnwrap(appState.keptDashboardRuntimes[mac.id]?.bridge)),
            profiles: ["default", "atlas"],
            sessions: [listedChat],
            at: Date()
        )

        // 1. Listed plain far chat wait opens in place (during a call too),
        // resolves reveal against its far runtime, draws its relay card and
        // ignores screen-dashboard refreshes.
        let pushReqID = "conduit-push-\(UUID().uuidString)"
        var plainWait = NeedsYouItem(
            waitID: "w-plain", profile: "default", kind: .question, sessionIDs: ["far-stored"],
            since: Date(timeIntervalSince1970: 10),
            card: .clarify(requestId: pushReqID, question: "Deploy now?", choices: ["Yes", "No"])
        )
        plainWait.dashboardID = mac.id
        plainWait.relayGatewayID = "gw-far"
        appState.needsYou.apply([], profile: "default", dashboardID: vps.id) { _ in false }
        appState.needsYou.applyOther([plainWait], profile: "default", dashboardID: mac.id) { _ in false }
        XCTAssertTrue(appState.needsYouOpensViaSwitch(plainWait), "unread Pulse keeps plain far waits on switch")
        appState.combinedDashboardPulse[mac.id] = CombinedDashboardPulse(
            bridge: ObjectIdentifier(try XCTUnwrap(appState.keptDashboardRuntimes[mac.id]?.bridge)),
            unseen: 0,
            at: Date()
        )
        XCTAssertFalse(appState.needsYouOpensViaSwitch(plainWait))

        appState.isNativeHermesCallActive = true
        appState.openNeedsYou(plainWait)
        XCTAssertNil(appState.errorMessage, "in-place far Needs you does not refuse during a call")
        XCTAssertNil(appState.pinSyncNotice)
        XCTAssertEqual(appState.pendingNeedsYouReveal?.opening, "far-stored")
        await waitUntil { appState.activeSessionId == "far-runtime" && appState.messages.contains { $0.id == "msg-far-stored" } }
        appState.isNativeHermesCallActive = false
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch")
        XCTAssertEqual(appState.farChat, FarChatOwner(dashboardID: mac.id, profile: "default"))
        let reveal = try XCTUnwrap(appState.pendingNeedsYouReveal)
        XCTAssertTrue(appState.isShowingChat(for: reveal), "matches stored ID via far runtime")
        appState.showWaitingQuestionCards()
        XCTAssertTrue(appState.messages.contains { $0.clarify?.requestId == pushReqID })
        XCTAssertEqual(PushNotificationService.shared.relayGatewayID(forRequestID: pushReqID), "gw-far")

        // A screen-dashboard take-back must not drop the far chat's card, while
        // a far-dashboard update without the wait removes it.
        appState.takeBackQuestionCardsNoLongerListed(profile: "default")
        XCTAssertTrue(appState.messages.contains { $0.clarify?.requestId == pushReqID })
        appState.needsYou.applyOther([], profile: "default", dashboardID: mac.id) { _ in false }
        appState.takeBackQuestionCardsNoLongerListed(profile: "default", dashboardID: mac.id)
        XCTAssertFalse(appState.messages.contains { $0.clarify?.requestId == pushReqID })

        // Re-tapping when already open closes an overlaying room and reveals without reopening.
        let opensBeforeRetap = seen.opened.count
        let room = GroupRoom(roomID: "r1", name: "Room", members: [], authorityGatewayID: "gw", authorityEpoch: 1,
                             revision: 1, createdAt: 0, updatedAt: 0, disbandedAt: nil, latestSeq: 0)
        appState.setActiveRoomSurfaceForTesting(AppState.GroupRoomSurface(dashboardID: mac.id, room: room))
        appState.openNeedsYou(plainWait)
        XCTAssertNil(appState.activeRoomSurface)
        XCTAssertEqual(appState.pendingNeedsYouReveal?.opening, "far-runtime")
        XCTAssertEqual(seen.opened.count, opensBeforeRetap)

        // 2. Far Bot Chat wait opens in place via `openFarBotChatNotification`.
        var botWait = NeedsYouItem(
            waitID: "w-bot", profile: "Atlas", kind: .approval, sessionIDs: ["far-atlas"],
            since: Date(timeIntervalSince1970: 20)
        )
        botWait.dashboardID = mac.id
        XCTAssertFalse(appState.needsYouOpensViaSwitch(botWait))
        appState.openNeedsYou(botWait)
        await waitUntil { appState.activeSessionId == "far-atlas" && appState.messages.contains { $0.id == "msg-far-atlas" } }
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch for far Bot Chat wait")
        XCTAssertEqual(appState.farChat, FarChatOwner(dashboardID: mac.id, profile: "default"))
        XCTAssertEqual(appState.farBotChatProfile(in: mac.id), "atlas")
        XCTAssertEqual(appState.pendingNeedsYouReveal?.opening, "far-atlas")
        XCTAssertEqual(seen.looked.last?.1, "atlas")

        var askedBotWait = NeedsYouItem(
            waitID: "asked-P21", profile: "atlas", kind: .question, sessionIDs: ["far-atlas"],
            since: Date(timeIntervalSince1970: 25)
        )
        askedBotWait.asked = BotWorkCoordination.Item(row: ["id": "P21", "kind": "proposal", "at": 25.0,
                                                            "text": "Proceed?", "status": "open", "actions": ["approve", "decline"]])
        askedBotWait.dashboardID = mac.id
        appState.openNeedsYou(askedBotWait)
        XCTAssertNil(appState.pendingNeedsYouReveal, "re-tapping asked wait clears card reveal")

        // 3. Unlisted far workstream wait opens in place by handing the kept client.
        var wsWait = NeedsYouItem(
            waitID: "w-ws", profile: "atlas", kind: .question, sessionIDs: ["far-ws"],
            since: Date(timeIntervalSince1970: 30)
        )
        wsWait.dashboardID = mac.id
        XCTAssertFalse(appState.needsYouOpensViaSwitch(wsWait))
        appState.openNeedsYou(wsWait)
        await waitUntil { appState.activeSessionId == "far-ws" && appState.messages.contains { $0.id == "msg-far-ws" } }
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch for unlisted workstream wait")
        XCTAssertEqual(appState.farChat, FarChatOwner(dashboardID: mac.id, profile: "atlas"))
        XCTAssertEqual(appState.keptDashboardRuntimes[mac.id]?.client.profile, "atlas")
        XCTAssertEqual(appState.pendingNeedsYouReveal?.opening, "far-ws")

        // 4. Dropped kept runtime falls back to switching (refusing during a call).
        appState.dropKeptDashboardRuntime(mac.id, keepingLists: true)
        XCTAssertTrue(appState.needsYouOpensViaSwitch(plainWait))
        appState.isNativeHermesCallActive = true
        appState.errorMessage = nil
        appState.pinSyncNotice = nil
        appState.openNeedsYou(plainWait)
        XCTAssertEqual(appState.activeDashboardID, vps.id, "call refuses fallback switch")
        XCTAssertNotNil(appState.pinSyncNotice?.message ?? appState.errorMessage)
        appState.isNativeHermesCallActive = false
        appState.openNeedsYou(plainWait)
        await waitUntil { appState.activeDashboardID == mac.id }
        XCTAssertEqual(appState.activeDashboardID, mac.id)
    }

    /// A far dashboard's never-spoken bot whose exact-title lookup answers
    /// not_found creates its one Bot Chat on that dashboard's kept runtime,
    /// with no switch, exactly as this dashboard's would.
    func testFarBotChatNotFoundLookupCreatesItsChatInPlace() async throws {
        final class Calls {
            var looked: [(ObjectIdentifier, String)] = []
            var created = 0
            var titled = 0
            var opened: [(client: ObjectIdentifier, id: String, compact: Bool, profile: String?)] = []
        }
        let calls = Calls()
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.persistedTranscript = { _, _, _ in .unavailable }
        operations.findBotChat = { client, name in
            calls.looked.append((ObjectIdentifier(client), name))
            throw RpcError(code: 4001, message: "not_found", reason: "not_found")
        }
        operations.createBotChat = { _, profile in
            XCTAssertEqual(profile, "planner")
            calls.created += 1
            return ("runtime-riri", "stored-riri")
        }
        operations.titleBotChat = { _, id, title, profile in
            XCTAssertEqual(id, "runtime-riri")
            XCTAssertEqual(title, BotMode.canonicalChatTitle)
            XCTAssertEqual(profile, "planner")
            calls.titled += 1
        }
        operations.openSessionWithProfile = { client, id, compact, profile in
            calls.opened.append((ObjectIdentifier(client), id, compact, profile))
            return SessionResumeResult(
                sessionId: "runtime-riri",
                storedSessionId: "stored-riri",
                messages: [],
                snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
            )
        }
        let (appState, mac, vps, outgoing, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        _ = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        appState.combinedDashboardChats[mac.id] = nil
        appState.runtimeOnScreen.sessions = []

        let riri = BotProfile(name: "planner", botTitle: "Riri", displayName: "Planner", profileDescription: "",
                              model: nil, provider: nil, hasAvatar: false, isPinned: false,
                              isHiddenByMeta: false, appearanceColor: nil, canonicalSession: nil,
                              lastActive: nil)
        appState.combinedDashboardBots[mac.id] = CombinedDashboardBots(
            client: ObjectIdentifier(outgoing), bots: [riri], avatars: [:], at: Date()
        )

        appState.openCombinedBot(riri, in: mac.id)
        await waitUntil { appState.activeSessionId == "runtime-riri" }

        XCTAssertEqual(calls.looked.map(\.1), ["planner"], "the lookup runs on its own dashboard's runtime")
        XCTAssertEqual(calls.looked.first?.0, ObjectIdentifier(outgoing))
        XCTAssertEqual(calls.created, 1, "not_found creates the one Bot Chat")
        XCTAssertEqual(calls.titled, 1)
        // With history unavailable, the compact resume must be followed by exactly
        // one transcript-carrying resume of the same chat on the same far client.
        XCTAssertEqual(calls.opened.map(\.compact), [true, false])
        for resume in calls.opened {
            XCTAssertEqual(resume.client, ObjectIdentifier(outgoing))
            XCTAssertEqual(resume.id, "stored-riri")
            XCTAssertEqual(resume.profile, "planner")
        }
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch")
        XCTAssertEqual(appState.farChatDashboardID, mac.id)
        XCTAssertEqual(appState.farBotChatProfile(in: mac.id), "planner")
        XCTAssertNil(appState.errorMessage)
    }

    /// Far room pushes, far Pulse `response.ready` pushes (opening that
    /// dashboard's Pulse feed per the per-instance ruling), and unlisted far
    /// chat pushes open in place on their kept runtime; peer-hosted room
    /// approvals, call pushes, and dropped kept runtimes still switch.
    func testFarRoomPulseAndUnlistedChatPushesOpenInPlaceWhileCallSwitches() async throws {
        final class Script {
            var error: Error?
            var botLookupRows: [BotChatLookupRow] = []
            var botLookupError: Error?
            var opened: [(ObjectIdentifier, String, String?)] = []
            var roomClients: [String: [ObjectIdentifier]] = [:]
            var created: [ObjectIdentifier] = []
            var sent: [(ObjectIdentifier, String, String)] = []
            var roomCreated: [ObjectIdentifier] = []
            var titled: [String] = []
            var duringTitle: (@MainActor () -> Void)?
        }
        let script = Script()
        let trip = GroupRoom(roomID: "trip", name: "Trip", members: [], authorityGatewayID: "gw", authorityEpoch: 1,
                             revision: 1, createdAt: 0, updatedAt: 1, disbandedAt: nil, latestSeq: nil)
        let groups = GroupChatLifecycleOperations(
            capabilities: { client in
                script.roomClients["capabilities", default: []].append(ObjectIdentifier(client))
                return GroupCapabilities(protocolVersion: 2, driverReady: true, authorityGatewayID: "gw", features: [],
                                         methods: GroupWire.requiredMethods, maxLogLimit: 500)
            },
            list: { client in
                script.roomClients["list", default: []].append(ObjectIdentifier(client))
                return ([trip], nil)
            },
            state: { client, _ in
                script.roomClients["state", default: []].append(ObjectIdentifier(client))
                return (trip, nil)
            },
            log: { client, _, sinceSeq, _ in
                script.roomClients["log", default: []].append(ObjectIdentifier(client))
                return GroupLogPage(events: [], cursor: sinceSeq, latestSeq: 0, hasMore: false,
                                    authorityGatewayID: "gw", authorityEpoch: 1)
            }
        )
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.persistedTranscript = { _, _, _ in .unavailable }
        operations.findBotChat = { _, _ in
            if let error = script.botLookupError { throw error }
            return script.botLookupRows
        }
        operations.sendPrompt = { client, sessionID, text in
            script.sent.append((ObjectIdentifier(client), sessionID, text))
            return .accepted
        }
        operations.createRoomChat = { client, _ in
            script.roomCreated.append(ObjectIdentifier(client))
            let id = "room-new-\(script.roomCreated.count)"
            return (id, id, nil)
        }
        operations.titleRoomChat = { _, runtimeID, _, _ in
            script.titled.append(runtimeID)
            script.duringTitle?()
        }
        operations.createSession = { client, _ in
            script.created.append(ObjectIdentifier(client))
            return ("new-doit-\(script.created.count)", nil, nil)
        }
        operations.openSessionWithProfile = { client, sessionID, _, profile in
            if let error = script.error { throw error }
            script.opened.append((ObjectIdentifier(client), sessionID, profile))
            return SessionResumeResult(
                sessionId: sessionID,
                messages: [ChatMessage(id: "msg-\(sessionID)", role: .assistant, content: "Unlisted reply", timestamp: "ts-u1")],
                snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
            )
        }
        let (appState, mac, vps, outgoing, _) = try await combinedDashboards(operations: operations, groups: groups)
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        let held = HeldDashboardRequests(baseURL: mac.normalizedURL, dashboardID: mac.id)
        addTeardownBlock { @MainActor in held.shutdown() }
        kept.runtime.dashboardTicketBridge = held.bridge
        kept.runtime.notifierPlugin.state = .reported(version: "0.200.0", capabilities: [])
        kept.runtime.botRoster = []
        appState.combinedDashboardBots[mac.id] = nil
        appState.combinedDashboardChats[mac.id] = nil
        appState.runtimeOnScreen.sessions = []

        // A read report must not consume the held bridge's scripted approvals
        // response. NotificationClearTests exercises the real bridge routing.
        appState.notificationClearReportSender = { path, _ in
            XCTAssertEqual(URLComponents(string: path)?.path, NotificationClear.reportPath)
        }

        // 1. Far room push opens in place on the kept room runtime even before bots/Pulse load.
        let roomPush = ConduitNotificationTarget(
            profile: nil, sessionId: "room-hidden-1", dashboardID: mac.id, type: "response.ready", roomID: "trip"
        )
        let roomOutcome = await appState.openFarNotificationInPlace(roomPush, in: mac.id)
        XCTAssertEqual(roomOutcome, .opened)
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch for far room push")
        XCTAssertEqual(appState.activeRoomSurface?.dashboardID, mac.id)
        XCTAssertEqual(appState.activeRoomSurface?.room.roomID, "trip")
        XCTAssertEqual(Set(script.roomClients["state"] ?? []), [ObjectIdentifier(outgoing)])
        appState.closeGroupRoom()

        // 2. Far Pulse response.ready push opens that dashboard's Pulse feed in place.
        appState.combinedDashboardPulse[mac.id] = CombinedDashboardPulse(
            bridge: ObjectIdentifier(kept.bridge), unseen: 2, homeChatID: "pulse-mac", profile: "default", at: Date()
        )
        let pulsePush = ConduitNotificationTarget(
            profile: "default", sessionId: "pulse-mac", dashboardID: mac.id, type: "response.ready"
        )
        appState.showModelPicker = true
        let blockedPulse = await appState.openFarNotificationInPlace(pulsePush, in: mac.id)
        XCTAssertNil(blockedPulse, "modal sheet keeps Pulse push off in-place open")
        appState.showModelPicker = false
        let pulseOutcome = await appState.openFarNotificationInPlace(pulsePush, in: mac.id)
        XCTAssertEqual(pulseOutcome, .opened)
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch for far Pulse push")
        XCTAssertEqual(appState.pulseShownDashboardID, mac.id)
        XCTAssertNotNil(appState.pulseOpenRequest)
        appState.pulseOpenRequest = nil
        appState.pulseShownDashboardID = nil

        // 3. Peer-hosted room approval still returns nil so the switch can present RoomApproval.
        appState.combinedDashboardBots[mac.id] = CombinedDashboardBots(
            client: ObjectIdentifier(outgoing), bots: [], avatars: [:], at: Date()
        )
        appState.combinedDashboardChats[mac.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(kept.bridge), profiles: ["default", "atlas"], sessions: [], at: Date()
        )
        kept.runtime.notifierPlugin.state = .reported(version: "0.200.0", capabilities: [RoomApprovalsClient.capability])
        let peerApprovalPush = ConduitNotificationTarget(
            profile: "atlas",
            sessionId: "peer-room-1",
            dashboardID: mac.id,
            type: "approval.needed",
            decision: .approval(sessionKey: "peer-room-1", description: "Run cmd", choices: ["once", "deny"])
        )
        let peerTask = Task { @MainActor in await appState.openFarNotificationInPlace(peerApprovalPush, in: mac.id) }
        try await held.waitForRequests(1)
        XCTAssertEqual(held.sent.first?.path, RoomApprovalsClient.path)
        try await held.answer([
            "ok": true,
            "approvals": [[
                "run_id": "run-1",
                "request_id": "req-1",
                "session_key": "peer-room-1",
                "description": "Run cmd",
                "command": "rm",
                "choices": ["once", "deny"],
            ]],
        ])
        let peerOutcome = await peerTask.value
        XCTAssertNil(peerOutcome, "peer-hosted room approval keeps switching to present RoomApproval")

        // Navigation during async approval check supersedes the tap cleanly.
        let openedBeforeSuperseded = script.opened.count
        appState.errorMessage = nil
        let nonMatchingApprovalPush = ConduitNotificationTarget(
            profile: "atlas",
            sessionId: "unlisted-superseded",
            dashboardID: mac.id,
            type: "approval.needed",
            decision: .approval(sessionKey: "unlisted-superseded", description: "Run cmd", choices: ["once", "deny"])
        )
        let supersededTask = Task { @MainActor in
            await appState.openFarNotificationInPlace(nonMatchingApprovalPush, in: mac.id)
        }
        try await held.waitForRequests(2)
        appState.groupRoomEpoch &+= 1
        try await held.answer(["ok": true, "approvals": []])
        let supersededOutcome = await supersededTask.value
        XCTAssertEqual(supersededOutcome, .superseded, "navigation during async wait drops old tap silently (issue 3610)")
        XCTAssertNil(appState.errorMessage)
        XCTAssertEqual(script.opened.count, openedBeforeSuperseded)

        // Pulse approval push still switches too.
        let pulseApproval = ConduitNotificationTarget(
            profile: "default",
            sessionId: "pulse-mac",
            dashboardID: mac.id,
            type: "approval.needed",
            decision: .approval(sessionKey: "pulse-mac", description: "Run", choices: ["once", "deny"])
        )
        let pulseApprovalOutcome = await appState.openFarNotificationInPlace(pulseApproval, in: mac.id)
        XCTAssertNil(pulseApprovalOutcome, "Pulse approval keeps switching")

        // 4. Compacted Bot Chat & fail-closed canonical lookup before unlisted open.
        kept.runtime.notifierPlugin.state = .reported(version: "0.200.0", capabilities: [])
        let atlas = BotProfile(
            name: "atlas", botTitle: nil, displayName: "Atlas", profileDescription: "", model: nil,
            provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false, appearanceColor: nil,
            canonicalSession: BotCanonicalSession(id: "old-atlas", resolvedID: nil, lastActive: nil, preview: nil),
            lastActive: nil
        )
        appState.combinedDashboardBots[mac.id] = CombinedDashboardBots(
            client: ObjectIdentifier(outgoing), bots: [atlas], avatars: [:], at: Date()
        )
        script.botLookupRows = [BotChatLookupRow(id: "compacted-atlas", title: BotMode.canonicalChatTitle)]
        let compactedBotPush = ConduitNotificationTarget(
            profile: "atlas", sessionId: "compacted-atlas", dashboardID: mac.id, type: "response.ready"
        )
        let compactedBotOutcome = await appState.openFarNotificationInPlace(compactedBotPush, in: mac.id)
        XCTAssertEqual(compactedBotOutcome, .opened)
        XCTAssertEqual(appState.activeDashboardID, vps.id)
        XCTAssertEqual(appState.activeSessionId, "compacted-atlas")
        XCTAssertEqual(appState.farBotChatProfile(in: mac.id), "atlas", "compacted Bot Chat keeps Bot Chat ownership")

        script.botLookupError = URLError(.timedOut)
        let failClosedPush = ConduitNotificationTarget(
            profile: "atlas", sessionId: "unknown-ownership", dashboardID: mac.id, type: "response.ready"
        )
        let failClosedOutcome = await appState.openFarNotificationInPlace(failClosedPush, in: mac.id)
        XCTAssertNil(failClosedOutcome, "failed canonical lookup fails closed to switch")

        // Unlisted far chat push evicts recorded decision card on refusal, and opens in place on success.
        script.botLookupError = nil
        script.botLookupRows = []
        appState.combinedDashboardBots[mac.id] = CombinedDashboardBots(
            client: ObjectIdentifier(outgoing), bots: [], avatars: [:], at: Date()
        )
        let unlistedPush = ConduitNotificationTarget(
            profile: "atlas",
            sessionId: "unlisted-1",
            dashboardID: mac.id,
            type: "input.needed",
            decision: .clarify(requestId: "req-unlisted", question: "Continue?", choices: ["Yes", "No"])
        )
        script.error = RpcError(code: 4007, message: "Session not found")
        let refusedOutcome = await appState.openFarNotificationInPlace(unlistedPush, in: mac.id)
        XCTAssertEqual(refusedOutcome, .failed)
        XCTAssertEqual(appState.errorMessage, AppLocalization.string("WidgetLaunch.ConversationUnavailable"))
        let storedAfterRefusal = appState.act(onRuntime: kept.runtime) {
            appState.sessionPresentationCache.storedPendingDecisionKeys(
                profile: appState.presentationProfile(for: "unlisted-1"),
                sessionIDs: ["unlisted-1"]
            )
        }
        XCTAssertTrue(storedAfterRefusal.isEmpty, "refused unlisted push evicts its pre-recorded card")

        script.error = nil
        appState.errorMessage = nil
        let unlistedOutcome = await appState.openFarNotificationInPlace(unlistedPush, in: mac.id)
        XCTAssertEqual(unlistedOutcome, .opened)
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch for unlisted far chat push")
        XCTAssertEqual(appState.farChat, FarChatOwner(dashboardID: mac.id, profile: "atlas"))
        XCTAssertEqual(appState.activeSessionId, "unlisted-1")
        XCTAssertTrue(appState.messages.contains { $0.role == .clarify })
        XCTAssertEqual(appState.pendingNeedsYouReveal?.opening, "unlisted-1")
        XCTAssertEqual(script.opened.last?.1, "unlisted-1")
        XCTAssertEqual(appState.keptDashboardRuntimes[mac.id]?.client.profile, "atlas")

        let unlistedLink = ConduitNotificationTarget(
            profile: "atlas", sessionId: "unlisted-link-1", dashboardID: mac.id, type: nil, isChatLink: true
        )
        let unlistedLinkOutcome = await appState.openFarNotificationInPlace(unlistedLink, in: mac.id)
        XCTAssertEqual(unlistedLinkOutcome, .opened)
        XCTAssertEqual(appState.activeSessionId, "unlisted-link-1")
        XCTAssertEqual(appState.activeDashboardID, vps.id)

        // Do it on a card of Mac's Pulse shown in place opens the card's
        // chat in place too, with the reminder in its composer under Mac's
        // own dashboard and profile, and no switch; a tap from another
        // Pulse than the one shown leaves it to the switch.
        appState.openCombinedPulse(mac.id)
        XCTAssertEqual(appState.pulseDashboardID, mac.id)
        kept.runtime.pulseHomeChatID = "pulse-mac"
        let doItJSON: [String: Any] = ["home_chat_id": "pulse-mac", "cards": [
            ["id": 11, "kind": "followup", "level": "push", "news": "Send the deck", "chat_id": "unlisted-doit-1",
             "profile": "atlas"] as [String: Any],
            ["id": 12, "kind": "followup", "level": "push", "news": "Renew the pass", "topic": "deadline"] as [String: Any],
        ]]
        let doItCards = try XCTUnwrap(PulseFeedPage(json: doItJSON)?.cards)
        XCTAssertEqual(doItCards.count, 2)
        if case .notInPlace = await appState.doFarPulseCard(doItCards[0], for: vps.id) {} else {
            XCTFail("not the Pulse the page shows")
        }
        XCTAssertEqual(appState.activeSessionId, "unlisted-link-1", "it opened nothing")
        guard case .opened(let didIt) = await appState.doFarPulseCard(doItCards[0], for: mac.id) else {
            return XCTFail("the card's chat opens in place")
        }
        XCTAssertNil(didIt.chat, "the card's own chat: acted names none")
        XCTAssertEqual(appState.activeSessionId, "unlisted-doit-1")
        XCTAssertEqual(appState.farChat, FarChatOwner(dashboardID: mac.id, profile: "atlas"))
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch for Do it on a far card")
        XCTAssertEqual(appState.composerPrefillText, doItCards[0].actionMessage)
        XCTAssertEqual(
            appState.composerPrefillDraftKey,
            ComposerBar.composerDraftKey(for: "unlisted-doit-1", profile: "atlas", dashboard: mac.id),
            "left in the far chat's own composer"
        )
        appState.composerPrefillDraftKey = nil
        // A card from no chat: a new chat made on Mac's Hermes through its
        // kept connection, in Mac's Pulse profile, and opened there in
        // place with the reminder in its composer, with no switch.
        XCTAssertTrue(script.created.isEmpty)
        guard case .opened(let newChat) = await appState.doFarPulseCard(doItCards[1], for: mac.id) else {
            return XCTFail("a card from no chat starts its new chat in place")
        }
        XCTAssertNil(newChat.chat, "a new chat: acted names none")
        XCTAssertEqual(script.created.count, 1)
        XCTAssertEqual(script.created.first, appState.keptDashboardRuntimes[mac.id].map { ObjectIdentifier($0.client) },
                       "made through Mac's kept connection")
        XCTAssertEqual(appState.activeSessionId, "new-doit-1")
        XCTAssertEqual(appState.farChat?.dashboardID, mac.id)
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch for Do it's new chat")
        XCTAssertEqual(appState.composerPrefillText, doItCards[1].actionMessage)
        appState.composerPrefillDraftKey = nil
        // A marked card (its chat a messaging platform's, issue 3827) on a
        // far Pulse whose plugin goes past chats: Do it starts a new chat
        // there in its place, says where the card came from, and acted
        // reports the new chat (issue 3918).
        let farPluginBefore = kept.runtime.notifierPlugin.state
        kept.runtime.notifierPlugin.state = .reported(version: "0.235.0", capabilities: [
            PulseClient.feedCapability, PulseClient.doneCapability, PulseClient.actedCapability,
            PulseClient.actedChatCapability, PulseClient.doItElsewhereCapability])
        let markedJSON: [String: Any] = ["home_chat_id": "pulse-mac", "cards": [
            ["id": 13, "kind": "followup", "level": "push", "news": "Renew the passport",
             "chat_id": "imsg-far", "chat_title": "iMessage with Sam", "do_it_elsewhere": "gateway",
             "profile": "atlas"] as [String: Any],
        ]]
        let marked = try XCTUnwrap(PulseFeedPage(json: markedJSON)?.cards.first)
        let createdBefore = script.created.count
        guard case .opened(let markedOpen) = await appState.doFarPulseCard(marked, for: mac.id) else {
            return XCTFail("a marked card starts its new chat in place")
        }
        XCTAssertTrue(markedOpen.newChat, "acted reports the new chat in the card's own chat's place")
        XCTAssertNil(markedOpen.chat)
        XCTAssertEqual(script.created.count, createdBefore + 1, "made through Mac's kept connection")
        XCTAssertEqual(appState.activeSessionId, "new-doit-\(createdBefore + 1)")
        XCTAssertEqual(appState.farChat?.dashboardID, mac.id)
        XCTAssertEqual(appState.composerPrefillText, marked.actionMessage + "\n\n" + marked.cameFromLine,
                       "the reminder with where the card came from")
        kept.runtime.notifierPlugin.state = farPluginBefore
        appState.composerPrefillDraftKey = nil
        appState.pulseShownDashboardID = nil

        // A far room's Ask Your Agent chat opens the same way, in place:
        // one its Hermes refused reads gone with the error from before it
        // left as it was, for the opener to replace the chat.
        script.error = RpcError(code: 4007, message: "Session not found")
        appState.errorMessage = "before"
        let goneRoomChat = await appState.openFarRoomChat("room-chat-0", profile: "atlas", in: mac.id)
        XCTAssertEqual(goneRoomChat, .gone)
        XCTAssertEqual(appState.errorMessage, "before")
        // The authority's `not_found` leaves it to be asked for.
        script.error = RpcError(code: 4001, message: "not_found", reason: "not_found", method: "session.resume")
        let notFoundRoomChat = await appState.openFarRoomChat("room-chat-0", profile: "atlas", in: mac.id)
        XCTAssertEqual(notFoundRoomChat, .notFound)
        script.error = nil
        appState.errorMessage = nil
        // From its room's Group Info: the room's chats are read from its
        // own dashboard's plugin, and the chat opens there with no switch.
        // The chat links above handed its connection to the agent's profile,
        // which keeps it again on its own bridge: the stand-in goes back on.
        let keptAgain = try XCTUnwrap(appState.runtime(for: mac.id))
        // On the kept record too: a far answer counts only while the record
        // is kept on the bridge it was asked through.
        let keptRecord = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        appState.keptDashboardRuntimes[mac.id] = KeptDashboardRuntime(
            client: keptRecord.client, bridge: held.bridge, connection: keptRecord.connection,
            keptAt: keptRecord.keptAt, runtime: keptAgain
        )
        keptAgain.notifierPlugin.state = .reported(version: "0.200.0", capabilities: [RoomChatsClient.capability])
        let roomAgain = await appState.openFarNotificationInPlace(roomPush, in: mac.id)
        XCTAssertEqual(roomAgain, .opened)
        XCTAssertEqual(appState.activeRoomSurface?.dashboardID, mac.id)
        // Its Group Settings' router model row reads and saves on the
        // room's own dashboard, through its kept connection (#3251, issue
        // 3252).
        let router = appState.roomHelperModelSettings(task: HelperModelSlot.groupRouter, inProfile: GroupRouterModelRow.profile)
        let routerRead = Task { @MainActor in try await router.load() }
        try await held.answer(
            ["tasks": [["task": "group_router", "provider": "openrouter", "model": "fast/router"]]],
            toPathEnding: "/api/model/auxiliary"
        )
        let routerLoaded = try await routerRead.value
        var routerSetting = try XCTUnwrap(routerLoaded, "read on the room's dashboard")
        XCTAssertEqual(routerSetting.model, "fast/router")
        routerSetting.model = "fast/router-2"
        let routerSave = Task { @MainActor in await router.save(routerSetting, false) }
        try await held.answer(["ok": true], toPathEnding: "/api/model/set")
        let routerSaved = await routerSave.value
        XCTAssertEqual(routerSaved, .saved, "saved on the room's dashboard")
        XCTAssertEqual(held.sent.last { $0.path.hasSuffix("/api/model/set") }?.method, "POST")
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch for the router row")
        let roomChatTask = Task { @MainActor in
            await appState.openRoomChat(with: RoomChatAgent(profile: "atlas", name: "Atlas"), wrapUp: false)
        }
        try await held.answer(
            ["ok": true, "chats": [["room_id": "trip", "chat_id": "room-chat-1", "notes_seq": 0]]],
            toPathEnding: "/rooms/chats"
        )
        let roomChatFailure = await roomChatTask.value
        XCTAssertNil(roomChatFailure)
        XCTAssertEqual(appState.activeSessionId, "room-chat-1")
        XCTAssertEqual(appState.farChat, FarChatOwner(dashboardID: mac.id, profile: "atlas"))
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch for a far room's chat")
        XCTAssertNil(appState.activeRoomSurface, "the chat took the room's place")
        // Wrap Up from the far room's Group Info: the room's chat opens in
        // place and its wrap-up goes in through the room's own kept
        // connection, never the screen's (#3251's review, issue 3252).
        let roomForWrapUp = await appState.openFarNotificationInPlace(roomPush, in: mac.id)
        XCTAssertEqual(roomForWrapUp, .opened)
        let sentBeforeWrapUp = script.sent.count
        let wrapUpTask = Task { @MainActor in
            await appState.openRoomChat(with: RoomChatAgent(profile: "atlas", name: "Atlas"), wrapUp: true)
        }
        try await held.answer(
            ["ok": true, "chats": [["room_id": "trip", "chat_id": "room-chat-1", "notes_seq": 0]]],
            toPathEnding: "/rooms/chats"
        )
        let wrapUpFailure = await wrapUpTask.value
        XCTAssertNil(wrapUpFailure)
        XCTAssertEqual(appState.activeSessionId, "room-chat-1")
        XCTAssertEqual(script.sent.count, sentBeforeWrapUp + 1, "the wrap-up went in once")
        XCTAssertEqual(script.sent.last?.1, "room-chat-1")
        XCTAssertEqual(script.sent.last?.0, appState.keptDashboardRuntimes[mac.id].map { ObjectIdentifier($0.client) },
                       "through the room's own kept connection")
        XCTAssertEqual(script.sent.last?.2, RoomChatText.wrapUpPrompt)
        XCTAssertEqual(appState.activeDashboardID, vps.id, "no switch for a far Wrap Up")

        // A far Ask's fences (#3251's reviews, #3323, issue 3252). The room
        // left while its chats are read: superseded, it opens nothing.
        let roomForAsk = await appState.openFarNotificationInPlace(roomPush, in: mac.id)
        XCTAssertEqual(roomForAsk, .opened)
        let openedBeforeAsk = script.opened.count
        let sentBeforeAsk = held.sent.count
        appState.errorMessage = nil
        let leftAsk = Task { @MainActor in
            await appState.openRoomChat(with: RoomChatAgent(profile: "atlas", name: "Atlas"), wrapUp: false)
        }
        try await held.waitForRequests(sentBeforeAsk + 1)
        appState.groupRoomEpoch &+= 1
        try await held.answer(
            ["ok": true, "chats": [["room_id": "trip", "chat_id": "room-chat-1", "notes_seq": 0]]],
            toPathEnding: "/rooms/chats"
        )
        let leftAskFailure = await leftAsk.value
        XCTAssertNil(leftAskFailure, "another navigation took over: nothing to say")
        XCTAssertEqual(script.opened.count, openedBeforeAsk, "a room left since opens no chat over what's there")
        XCTAssertNil(appState.errorMessage)

        // Its kept chat gone: a replacement is made, registered and titled
        // there. A chat or the list opened meanwhile (the viewport moved
        // since the gone open closed the room) keeps it from opening.
        func askReplacingAGoneChat(movingWhileTitled: Bool) async throws -> String? {
            let room = await appState.openFarNotificationInPlace(roomPush, in: mac.id)
            XCTAssertEqual(room, .opened)
            script.error = RpcError(code: 4007, message: "Session not found")
            script.duringTitle = {
                script.error = nil
                if movingWhileTitled { appState.chatViewportTransitionGeneration &+= 1 }
            }
            let ask = Task { @MainActor in
                await appState.openRoomChat(with: RoomChatAgent(profile: "atlas", name: "Atlas"), wrapUp: false)
            }
            try await held.answer(
                ["ok": true, "chats": [["room_id": "trip", "chat_id": "room-chat-1", "notes_seq": 0]]],
                toPathEnding: "/rooms/chats"
            )
            let replacement = "room-new-\(script.roomCreated.count + 1)"
            try await held.answer(
                ["ok": true, "chat": ["room_id": "trip", "chat_id": replacement, "notes_seq": 0]],
                toPathEnding: "/rooms/chats"
            )
            let failure = await ask.value
            script.duringTitle = nil
            XCTAssertNil(failure)
            XCTAssertEqual(script.titled.last, replacement, "made and titled on the room's dashboard")
            return replacement
        }
        let moved = try await askReplacingAGoneChat(movingWhileTitled: true)
        XCTAssertFalse(script.opened.contains { $0.1 == moved }, "the replacement doesn't open over what was opened meanwhile")
        let stayed = try await askReplacingAGoneChat(movingWhileTitled: false)
        XCTAssertEqual(script.opened.last?.1, stayed, "nothing moved: the replacement opens")
        XCTAssertEqual(appState.activeSessionId, stayed)
        XCTAssertEqual(appState.farChat, FarChatOwner(dashboardID: mac.id, profile: "atlas"))
        XCTAssertEqual(appState.activeDashboardID, vps.id)

        // 5. Call pushes keep switching by ruling (even when targeting a room or listed chat).
        let callPush = ConduitNotificationTarget(
            profile: "atlas",
            sessionId: "unlisted-1",
            dashboardID: mac.id,
            type: HermesCallRequest.type,
            call: HermesCallRequest(id: "call-1", kind: .done, title: nil, sessionIDs: ["unlisted-1"])
        )
        let roomCallPush = ConduitNotificationTarget(
            profile: nil,
            sessionId: "room-hidden-1",
            dashboardID: mac.id,
            type: HermesCallRequest.type,
            call: HermesCallRequest(id: "call-2", kind: .done, title: nil, sessionIDs: ["room-hidden-1"]),
            roomID: "trip"
        )
        let callOutcome = await appState.openFarNotificationInPlace(callPush, in: mac.id)
        let roomCallOutcome = await appState.openFarNotificationInPlace(roomCallPush, in: mac.id)
        XCTAssertNil(callOutcome, "call push keeps switching")
        XCTAssertNil(roomCallOutcome, "call push keeps switching even with roomID")

        // Do it on a far card whose kept connection can't carry the open
        // (its socket dropped): the card's chat, the Bot Chat it goes to and
        // its new chat each fall to the switch, opening nothing (#3265's
        // review, issue 3252).
        appState.openCombinedPulse(mac.id)
        XCTAssertEqual(appState.pulseDashboardID, mac.id)
        let keptNow = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        keptNow.runtime.botRoster = [atlas]
        keptNow.runtime.notifierPlugin.state = .reported(version: "0.200.0", capabilities: [PulseClient.actedChatCapability])
        keptNow.client.disconnect()
        XCTAssertFalse(keptNow.client.isConnected)
        let shownBeforeFalls = appState.activeSessionId
        let createdBeforeFalls = script.created.count
        let openedBeforeFalls = script.opened.count
        let falls: [(PulseCard, PulseDoItTarget?, String)] = [
            (doItCards[0], nil, "the card's chat"),
            (doItCards[1], .bot("atlas"), "its Bot Chat"),
            (doItCards[1], .newChat, "its new chat"),
        ]
        for (card, picked, what) in falls {
            if case .notInPlace = await appState.doFarPulseCard(card, in: picked, for: mac.id) {} else {
                XCTFail("\(what) falls to the switch")
            }
        }
        XCTAssertEqual(appState.activeSessionId, shownBeforeFalls, "nothing opened")
        XCTAssertEqual(script.created.count, createdBeforeFalls, "no chat made")
        XCTAssertEqual(script.opened.count, openedBeforeFalls)

        // 6. Dropped kept runtime falls back to switching for room, Pulse, and unlisted pushes.
        appState.dropKeptDashboardRuntime(mac.id, keepingLists: true)
        let droppedRoom = await appState.openFarNotificationInPlace(roomPush, in: mac.id)
        let droppedPulse = await appState.openFarNotificationInPlace(pulsePush, in: mac.id)
        let droppedUnlisted = await appState.openFarNotificationInPlace(unlistedPush, in: mac.id)
        XCTAssertNil(droppedRoom)
        XCTAssertNil(droppedPulse)
        XCTAssertNil(droppedUnlisted)
    }

    /// Open Beside, Swap, kept-chat send & live stream updates, chat windows,
    /// Open in Main Window, and kept-runtime drop stay scoped to each
    /// dashboard without switching the screen away from its active dashboard.
    func testFarOpenBesideSwapChatWindowSendAndDropAcrossDashboards() async throws {
        final class Seen {
            var opened: [(ObjectIdentifier, String, String?)] = []
            var sent: [(ObjectIdentifier, String, String)] = []
        }
        let seen = Seen()
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.persistedTranscript = { _, _, _ in .unavailable }
        operations.openSessionWithProfile = { client, sessionID, _, profile in
            seen.opened.append((ObjectIdentifier(client), sessionID, profile))
            let host = client.connection.ticket == "vps-ticket" ? "vps" : "mac"
            return SessionResumeResult(
                sessionId: sessionID,
                messages: [ChatMessage(id: "msg-\(sessionID)-\(host)", role: .assistant, content: "Reply from \(host) \(sessionID)", timestamp: "ts-1")],
                snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
            )
        }
        operations.sendPrompt = { client, sessionID, text in
            seen.sent.append((ObjectIdentifier(client), sessionID, text))
            return .accepted
        }
        let (appState, mac, vps, outgoing, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])

        // Connect the screen dashboard so local chats can stay beside and move to windows.
        let vpsConnection = HermesConnection(baseUrl: vps.normalizedURL, ticket: "vps-ticket")
        let vpsTransport = ClarifyFakeTransport()
        let vpsSocket = ClarifyFakeSocket()
        vpsSocket.refusesEveryRequest = true
        vpsTransport.nextSocket = { vpsSocket }
        let vpsClient = HermesClient(connection: vpsConnection, profile: "default", transportFactory: { vpsTransport })
        vpsTransport.open(vpsSocket)
        try await vpsClient.connect()
        addTeardownBlock { @MainActor in vpsClient.disconnect() }
        appState.client = vpsClient
        appState.isConnected = true

        let localRow = SessionSummary(
            id: "vps-1", alternateIds: [], title: "Local work", model: "Hermes", updatedLabel: "now",
            profile: "default", source: .chat, isActive: false, isArchived: false, lineageRootId: nil
        )
        let localSharedRow = SessionSummary(
            id: "shared-1", alternateIds: [], title: "Shared on VPS", model: "Hermes", updatedLabel: "now",
            profile: "default", source: .chat, isActive: false, isArchived: false, lineageRootId: nil
        )
        appState.runtimeOnScreen.sessions = [localRow, localSharedRow]
        appState.setActiveSessionState(id: "vps-1", title: "Local work")
        appState.messages = [ChatMessage(id: "vps-m1", role: .user, content: "Local words", timestamp: "ts-0")]
        appState.turnState = .idle

        var macRow = SessionSummary(
            id: "mac-1", alternateIds: [], title: "Mac chat", model: "Hermes", updatedLabel: "now",
            profile: "default", source: .chat, isActive: false, isArchived: false, lineageRootId: nil
        )
        macRow.combinedDashboardID = mac.id
        var sharedMacRow = SessionSummary(
            id: "shared-1", alternateIds: [], title: "Shared on Mac", model: "Hermes", updatedLabel: "now",
            profile: "default", source: .chat, isActive: false, isArchived: false, lineageRootId: nil
        )
        sharedMacRow.combinedDashboardID = mac.id
        appState.combinedDashboardChats[mac.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(kept.bridge), profiles: ["default"], sessions: [macRow, sharedMacRow], at: Date()
        )

        // 1. Open Beside on a far row keeps local chat beside and opens far chat in place.
        XCTAssertTrue(appState.canOpenBeside(macRow))
        appState.openBeside(macRow)
        await waitUntil { appState.activeSessionId == "mac-1" && appState.messages.contains { $0.id == "msg-mac-1-mac" } }
        XCTAssertTrue(appState.messages.contains { $0.id == "msg-mac-1-mac" })
        XCTAssertEqual(appState.activeDashboardID, vps.id, "openBeside keeps screen dashboard active")
        XCTAssertEqual(appState.farChat, FarChatOwner(dashboardID: mac.id, profile: "default"))
        XCTAssertNil(appState.besideChatOwner, "previous local chat stays beside under screen owner")
        XCTAssertEqual(appState.besideChat?.dashboardID, vps.id)
        XCTAssertTrue(appState.besideChat?.answers(to: "vps-1") == true)
        XCTAssertEqual(seen.opened.last?.0, ObjectIdentifier(outgoing))

        // 2. Swap opens local chat in main column and keeps far chat in the beside pane.
        appState.swapBesideChat()
        await waitUntil {
            appState.activeSessionId == "vps-1" && appState.farChat == nil
                && appState.messages.contains { $0.id == "msg-vps-1-vps" }
        }
        XCTAssertTrue(appState.messages.contains { $0.id == "msg-vps-1-vps" })
        XCTAssertEqual(appState.activeDashboardID, vps.id)
        XCTAssertEqual(appState.besideChatOwner, FarChatOwner(dashboardID: mac.id, profile: "default"))
        let farBeside = try XCTUnwrap(appState.besideChat)
        XCTAssertEqual(farBeside.dashboardID, mac.id)
        XCTAssertTrue(farBeside.answers(to: "mac-1"))

        // 3. Sending in the far beside chat uses the kept client, and kept stream events update it.
        XCTAssertTrue(appState.keptChatTakesMessages(farBeside))
        let sentFar = await appState.sendInKeptChat(farBeside, text: "Ping Mac")
        XCTAssertTrue(sentFar)
        XCTAssertEqual(seen.sent.last?.0, ObjectIdentifier(outgoing))
        XCTAssertEqual(seen.sent.last?.1, "mac-1")
        XCTAssertEqual(seen.sent.last?.2, "Ping Mac")
        XCTAssertTrue(farBeside.state.messages.contains { $0.role == .user && $0.content == "Ping Mac" })

        let notice = appState.besideChatLive.notice(for: farBeside)
        let revisionBefore = notice.revision
        appState.act(onRuntime: kept.runtime) {
            appState.handleStreamEvent(.userMessage(sessionId: "mac-1", rowId: 42, text: "Mac reply", origin: nil))
        }
        XCTAssertTrue(farBeside.state.messages.contains { $0.rowId == 42 && $0.content == "Mac reply" })
        XCTAssertGreaterThan(notice.revision, revisionBefore)
        appState.act(on: farBeside) { appState.setRunning(false) }

        // 4. Move far beside chat to a window and Open in Main Window back in place.
        let macWindowKey = try XCTUnwrap(appState.moveBesideChatToWindow())
        XCTAssertEqual(macWindowKey, "\(mac.id.uuidString)/default/mac-1")
        XCTAssertNil(appState.besideChatIDs)
        XCTAssertNil(appState.besideChatOwner)
        XCTAssertEqual(appState.windowChatOwners[macWindowKey], FarChatOwner(dashboardID: mac.id, profile: "default"))
        XCTAssertEqual(appState.windowChat(macWindowKey)?.dashboardID, mac.id)

        appState.windowScenePhases[AppState.mainWindowScene] = .active
        XCTAssertFalse(appState.openWindowChatInMainWindow(macWindowKey))
        await waitUntil {
            appState.activeSessionId == "mac-1"
                && appState.farChat == FarChatOwner(dashboardID: mac.id, profile: "default")
                && appState.messages.contains { $0.id == "msg-mac-1-mac" }
                && appState.windowChat(macWindowKey) == nil
        }
        XCTAssertTrue(appState.messages.contains { $0.id == "msg-mac-1-mac" })
        XCTAssertEqual(appState.activeDashboardID, vps.id, "openWindowChatInMainWindow does not switch")
        XCTAssertNil(appState.windowChatOwners[macWindowKey])

        // 5. Same-ID windows (far opened first, then local) stay isolated, and drop closes only Mac's.
        XCTAssertTrue(appState.canOpenBeside(localRow))
        appState.openBeside(localRow)
        await waitUntil {
            appState.activeSessionId == "vps-1" && appState.farChat == nil
                && appState.messages.contains { $0.id == "msg-vps-1-vps" }
                && appState.besideChatOwner == FarChatOwner(dashboardID: mac.id, profile: "default")
        }
        XCTAssertTrue(appState.messages.contains { $0.id == "msg-vps-1-vps" })
        // Put vps-1 into a local window first, then open far shared-1 window before local shared-1.
        appState.openBeside(sharedMacRow)
        await waitUntil {
            appState.activeSessionId == "shared-1"
                && appState.farChat == FarChatOwner(dashboardID: mac.id, profile: "default")
                && appState.messages.contains { $0.id == "msg-shared-1-mac" }
        }
        XCTAssertTrue(appState.messages.contains { $0.id == "msg-shared-1-mac" })
        XCTAssertNil(appState.besideChatOwner, "local vps-1 is beside")
        let localWindowKey = try XCTUnwrap(appState.moveBesideChatToWindow())
        XCTAssertEqual(localWindowKey, "vps-1")
        XCTAssertNil(appState.windowChatOwners[localWindowKey])

        appState.openBeside(localSharedRow)
        await waitUntil {
            appState.activeSessionId == "shared-1" && appState.farChat == nil
                && appState.messages.contains { $0.id == "msg-shared-1-vps" }
                && appState.besideChatOwner == FarChatOwner(dashboardID: mac.id, profile: "default")
        }
        XCTAssertTrue(appState.messages.contains { $0.id == "msg-shared-1-vps" })
        let farSharedWindowKey = try XCTUnwrap(appState.moveBesideChatToWindow())
        XCTAssertEqual(farSharedWindowKey, "\(mac.id.uuidString)/default/shared-1")

        appState.openBeside(macRow)
        await waitUntil {
            appState.activeSessionId == "mac-1" && appState.besideChatOwner == nil
                && appState.messages.contains { $0.id == "msg-mac-1-mac" }
                && appState.besideChat?.answers(to: "shared-1") == true
        }
        XCTAssertTrue(appState.messages.contains { $0.id == "msg-mac-1-mac" })
        let localSharedWindowKey = try XCTUnwrap(appState.moveBesideChatToWindow())
        XCTAssertEqual(localSharedWindowKey, "shared-1")
        XCTAssertEqual(appState.windowChat(localSharedWindowKey)?.dashboardID, vps.id, "local window is not shadowed by far window")
        XCTAssertEqual(appState.windowChat(farSharedWindowKey)?.dashboardID, mac.id)

        // Closing the local shared-1 window leaves the far shared-1 window untouched.
        appState.closeChatWindow(localSharedWindowKey)
        XCTAssertNil(appState.windowChat(localSharedWindowKey))
        XCTAssertEqual(appState.windowChat(farSharedWindowKey)?.dashboardID, mac.id)

        // Keep far mac-1 beside while opening local shared-1, then drop Mac's kept runtime.
        appState.openBeside(localSharedRow)
        await waitUntil {
            appState.activeSessionId == "shared-1" && appState.farChat == nil
                && appState.messages.contains { $0.id == "msg-shared-1-vps" }
                && appState.besideChatOwner == FarChatOwner(dashboardID: mac.id, profile: "default")
        }
        XCTAssertTrue(appState.messages.contains { $0.id == "msg-shared-1-vps" })
        XCTAssertEqual(try XCTUnwrap(appState.besideChat).answers(to: "mac-1"), true)
        XCTAssertEqual(appState.windowChat(farSharedWindowKey)?.dashboardID, mac.id)

        appState.dropKeptDashboardRuntime(mac.id, keepingLists: true)
        XCTAssertNil(appState.besideChatIDs, "dropping Mac closes its far beside pane")
        XCTAssertNil(appState.besideChatOwner)
        XCTAssertNil(appState.windowChat(farSharedWindowKey), "dropping Mac closes its kept window")
        XCTAssertTrue(appState.windowChatOwners.isEmpty)
        XCTAssertNotNil(appState.windowChat(localWindowKey), "local window stays open")
        XCTAssertEqual(appState.windowChatIDs.count, 1)
    }

    // MARK: - No-switch owed items (5.1 – 5.6)

    /// Switching dashboards while a far chat or a far Bot Chat is open saves its
    /// offline transcript copy and Bot Chat copy under the far dashboard and
    /// profile, never the outgoing screen dashboard's.
    func testSwitchingDashboardsWhileAFarChatOrBotChatIsOpenSavesCopyUnderFarDashboard() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations)
        let third = SavedDashboard(id: UUID(), label: "Lab", normalizedURL: "https://127.0.0.3:1", combined: true)
        appState.savedDashboardRegistry = SavedDashboardRegistry(
            activeDashboardID: mac.id,
            dashboards: [mac, vps, third]
        )

        // Move screen to VPS while Mac stays kept.
        await appState.switchDashboard(to: vps.id)
        let keptMac = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])

        // 1. Ordinary far chat on Mac ("work") open in place while screen is VPS ("default").
        appState.act(onRuntime: keptMac.runtime) {
            appState.activeProfile = "work"
            appState.sessions = [session("mac-chat-1", profile: "work")]
        }
        appState.setActiveSessionState(id: "mac-chat-1", title: "Mac work chat")
        appState.farChat = FarChatOwner(dashboardID: mac.id, profile: "work")
        appState.turnState = .idle
        appState.offlineChatPresentation = nil
        appState.messages = [ChatMessage(id: "far-copy-1", role: .assistant, content: "Far saved row", timestamp: "ts-fc1")]

        await appState.switchDashboard(to: third.id)

        XCTAssertEqual(appState.offlineChatCache.loadTranscript("mac-chat-1", dashboardID: mac.id, profile: "work")?.messages.map(\.id),
                       ["far-copy-1"],
                       "far chat copy saves under the far dashboard and profile")
        XCTAssertNil(appState.offlineChatCache.loadTranscript("mac-chat-1", dashboardID: vps.id, profile: "default"),
                     "nothing saves under the outgoing screen dashboard")

        // 2. Far Bot Chat on Mac ("atlas") open in place while screen is on another dashboard.
        let fourth = SavedDashboard(id: UUID(), label: "Mini", normalizedURL: "https://127.0.0.4:1", combined: true)
        appState.savedDashboardRegistry = SavedDashboardRegistry(
            activeDashboardID: appState.activeDashboardID,
            dashboards: [mac, vps, third, fourth]
        )
        let atlas = BotProfile(
            name: "atlas", botTitle: nil, displayName: "Atlas", profileDescription: "",
            model: nil, provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false,
            appearanceColor: nil,
            canonicalSession: BotCanonicalSession(id: "atlas-chat", resolvedID: nil, lastActive: nil, preview: nil),
            lastActive: nil
        )
        let keptMacForBot = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        appState.act(onRuntime: keptMacForBot.runtime) {
            appState.activeProfile = "default"
            appState.botModePhase = .available
            appState.botRoster = [atlas]
            appState.noteBotChatSession("atlas-chat", profile: "atlas", label: "Atlas")
        }
        appState.setActiveSessionState(id: "atlas-chat", title: "Atlas")
        appState.farChat = FarChatOwner(dashboardID: mac.id, profile: "default")
        appState.turnState = .idle
        appState.offlineChatPresentation = nil
        appState.messages = [ChatMessage(id: "far-bot-1", role: .assistant, content: "Atlas kept row", timestamp: "ts-fb1")]

        let outgoingDashboardID = try XCTUnwrap(appState.activeDashboardID)
        await appState.switchDashboard(to: fourth.id)

        XCTAssertEqual(appState.offlineChatCache.loadBotChatCopy(dashboardID: mac.id, bot: "atlas")?.transcript.messages.map(\.id),
                       ["far-bot-1"],
                       "far Bot Chat copy saves under the far dashboard and bot")
        XCTAssertNil(appState.offlineChatCache.loadBotChatCopy(dashboardID: outgoingDashboardID, bot: "atlas"),
                     "nothing saves under the outgoing screen dashboard for the Bot Chat")
    }

    /// An async disk read of a far chat's saved copy (`readTranscript` over
    /// `ioQueue`) returns onto the main queue outside `RuntimeScope`, yet still
    /// evaluates against the far chat's runtime and shows on screen while opening.
    func testAFarChatReadsSavedOfflineCopyIntoScopeWhileOpeningAsync() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FarAsyncOfflineCopy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        final class OpenGate: @unchecked Sendable {
            private let lock = NSLock()
            private var cont: CheckedContinuation<Void, Never>?
            private var released = false
            func wait() async {
                await withCheckedContinuation { c in
                    lock.lock()
                    if released {
                        lock.unlock()
                        c.resume()
                        return
                    }
                    cont = c
                    lock.unlock()
                }
            }
            func release() {
                lock.lock()
                released = true
                let pending = cont
                cont = nil
                lock.unlock()
                pending?.resume()
            }
        }
        let openGate = OpenGate()
        addTeardownBlock { openGate.release() }

        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.persistedTranscript = { _, _, _ in .unavailable }
        operations.openSession = { _, sessionID, _ in
            await openGate.wait()
            return SessionResumeResult(
                sessionId: sessionID,
                messages: [ChatMessage(id: "live-1", role: .assistant, content: "Live from Mac", timestamp: "ts-live")],
                snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
            )
        }

        // Write with one synchronous store so the async reader's in-memory map
        // is empty and `readTranscript` must hop through `ioQueue` + `DispatchQueue.main.async`.
        let writer = OfflineChatCacheStore(directory: dir, writesAsynchronously: false)
        let reader = OfflineChatCacheStore(directory: dir, writesAsynchronously: true)
        let (appState, mac, vps, outgoing, _) = try await combinedDashboards(
            operations: operations,
            offlineChatCache: reader
        )
        writer.record(
            dashboardID: mac.id,
            profile: "default",
            sessionID: "mac-1",
            identities: ["mac-1"],
            title: "Saved far chat",
            messages: [ChatMessage(id: "saved-far-1", role: .assistant, content: "Cached on Mac", timestamp: "ts-s1")],
            sessions: [session("mac-1", profile: "default")]
        )

        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        var row = session("mac-1", profile: "default")
        row.combinedDashboardID = mac.id
        appState.combinedDashboardChats[mac.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(kept.bridge), profiles: ["default"], sessions: [row], at: Date()
        )
        XCTAssertTrue(kept.client === outgoing)

        appState.openCombinedChat(row, in: mac.id)
        await waitUntil {
            appState.activeSessionId == "mac-1"
                && appState.farChatDashboardID == mac.id
                && appState.offlineChatPresentation != nil
        }
        XCTAssertEqual(appState.offlineChatPresentation?.dashboardID, mac.id)
        XCTAssertEqual(appState.offlineChatPresentation?.profile, "default")
        XCTAssertEqual(appState.offlineChatPresentation?.displayedMessages.map(\.id), ["saved-far-1"],
                       "async disk read runs inside the far runtime scope and shows the saved copy while opening")

        openGate.release()
        await waitUntil { appState.messages.contains { $0.id == "live-1" } }
        XCTAssertEqual(appState.messages.map(\.id), ["live-1"], "the live transcript replaces the saved copy once loaded")
    }

    /// The pill's Retry over a far chat's saved copy opens it again on its
    /// own dashboard's Hermes, not the one on screen.
    func testRetryOverAFarChatsSavedCopyAsksItsOwnHermes() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FarRetryOfflineCopy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        var askedOf: [HermesClient] = []
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.persistedTranscript = { _, _, _ in .unavailable }
        operations.openSession = { client, _, _ in
            askedOf.append(client)
            throw RpcError(code: 5000, message: "history restore failed")
        }
        let store = OfflineChatCacheStore(directory: dir, writesAsynchronously: false)
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations, offlineChatCache: store)
        store.record(
            dashboardID: mac.id,
            profile: "default",
            sessionID: "mac-1",
            identities: ["mac-1"],
            title: "Saved far chat",
            messages: [ChatMessage(id: "saved-far-1", role: .assistant, content: "Cached on Mac", timestamp: "ts-s1")],
            sessions: [session("mac-1", profile: "default")]
        )

        await appState.switchDashboard(to: vps.id)
        // The screen's own Hermes, which a Retry must not ask.
        let home = HermesClient(
            connection: HermesConnection(baseUrl: vps.normalizedURL, ticket: "ticket"), profile: "default"
        )
        appState.client = home
        appState.isConnected = true
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        var row = session("mac-1", profile: "default")
        row.combinedDashboardID = mac.id
        appState.combinedDashboardChats[mac.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(kept.bridge), profiles: ["default"], sessions: [row], at: Date()
        )
        appState.openCombinedChat(row, in: mac.id)
        try await waitUntilOrFail("the far open's pill") {
            appState.openChatOpenFailureCanBeRetried && appState.explicitSessionOpenTask == nil
        }
        XCTAssertTrue(appState.showsOfflineChatCopy)
        let asked = askedOf.count

        appState.retryOpenChatRead()
        try await waitUntilOrFail("the Retry's resume") { askedOf.count > asked }

        XCTAssertTrue(askedOf.last === kept.client)
        XCTAssertEqual(appState.farChatDashboardID, mac.id)
    }

    /// A far chat whose dashboard drops after its saved copy's read began
    /// and before it answered still shows that copy, under its own
    /// dashboard and profile, never the screen's (#3208's review, issue 3211).
    func testAFarChatWhoseDashboardDropsMidReadStillShowsItsSavedCopy() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FarDroppedOfflineCopy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        // The open answers long after the test: the saved copy is all there is to show.
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.persistedTranscript = { _, _, _ in .unavailable }
        operations.openSession = { _, sessionID, _ in
            try? await Task.sleep(for: .seconds(30))
            return SessionResumeResult(sessionId: sessionID, messages: [],
                                       snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)]))
        }

        let writer = OfflineChatCacheStore(directory: dir, writesAsynchronously: false)
        let reader = OfflineChatCacheStore(directory: dir, writesAsynchronously: true)
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations, offlineChatCache: reader)
        writer.record(
            dashboardID: mac.id,
            profile: "default",
            sessionID: "mac-1",
            identities: ["mac-1"],
            title: "Saved far chat",
            messages: [ChatMessage(id: "saved-far-1", role: .assistant, content: "Cached on Mac", timestamp: "ts-s1")],
            sessions: [session("mac-1", profile: "default")]
        )

        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        var row = session("mac-1", profile: "default")
        row.combinedDashboardID = mac.id
        appState.combinedDashboardChats[mac.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(kept.bridge), profiles: ["default"], sessions: [row], at: Date()
        )

        // The read's answer is held until the dashboard has dropped.
        reader.readAnswersHeldForTesting = []
        appState.openCombinedChat(row, in: mac.id)
        await waitUntil { reader.readAnswersHeldForTesting?.isEmpty == false }
        XCTAssertEqual(appState.activeSessionId, "mac-1")
        XCTAssertNil(appState.offlineChatPresentation, "nothing shows before the read answers")

        appState.dropKeptDashboardRuntime(mac.id, keepingLists: true)
        guard case .unreachable = appState.chatRuntimeRoute else { return XCTFail("its dashboard is gone") }
        let held = reader.readAnswersHeldForTesting ?? []
        reader.readAnswersHeldForTesting = nil
        held.forEach { $0() }

        XCTAssertEqual(appState.offlineChatPresentation?.dashboardID, mac.id)
        XCTAssertEqual(appState.offlineChatPresentation?.profile, "default")
        XCTAssertEqual(appState.offlineChatPresentation?.displayedMessages.map(\.id), ["saved-far-1"],
                       "the saved copy shows under the far dashboard though its connection went mid-read")
    }

    /// A far chat's header recovery state follows its own dashboard's quiet
    /// reconnect rather than the screen dashboard's connection state.
    func testFarChatConnectionRecoveryStateFollowsItsOwnDashboard() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        appState.isConnected = true
        appState.isConnecting = false
        appState.networkPathUsable = true
        appState.isReturningQuietly = false

        appState.activeSessionId = "mac-1"
        appState.farChat = FarChatOwner(dashboardID: mac.id, profile: "default")
        XCTAssertTrue(appState.chatIsConnected)
        XCTAssertFalse(appState.chatIsRecoveringConnection)
        XCTAssertFalse(appState.chatHidesBriefReconnect)

        // Mac drops while screen VPS stays connected.
        appState.dropKeptDashboardRuntime(mac.id, keepingLists: true)
        XCTAssertFalse(appState.chatIsConnected)
        XCTAssertFalse(appState.chatIsRecoveringConnection)
        XCTAssertFalse(appState.isRecoveringConnection)

        // Mac begins quiet sign-in: the far chat shows recovering even while screen VPS is idle.
        appState.combinedSignInsUnderWay.insert(mac.id)
        XCTAssertTrue(appState.chatIsRecoveringConnection)
        XCTAssertFalse(appState.isRecoveringConnection, "screen dashboard state is untouched")
        XCTAssertFalse(appState.chatHidesBriefReconnect)

        // Returning quietly hides the brief reconnect until isReturningQuietly clears.
        appState.isReturningQuietly = true
        XCTAssertTrue(appState.chatHidesBriefReconnect)
        appState.isReturningQuietly = false
        XCTAssertFalse(appState.chatHidesBriefReconnect)

        // Between the first quiet retries, it stays recovering; once stood down,
        // past quiet attempts, or waiting for sign-in, it stops claiming recovery.
        appState.combinedSignInsUnderWay.remove(mac.id)
        appState.combinedDashboardRetryBaseDelay = 60
        appState.noteCombinedDashboardFailed(mac.id, .down)
        XCTAssertTrue(appState.chatIsRecoveringConnection, "early waiting retry still shows Reconnecting")
        appState.isReturningQuietly = true
        XCTAssertTrue(appState.chatHidesBriefReconnect)
        appState.isReturningQuietly = false
        appState.standDownCombinedDashboardRetry(mac.id)
        XCTAssertFalse(appState.chatIsRecoveringConnection, "standing down stops claiming recovery")

        for _ in 0..<AppState.quietReconnectAttempts {
            appState.noteCombinedDashboardFailed(mac.id, .down)
        }
        XCTAssertFalse(appState.chatIsRecoveringConnection, "after quiet retries are spent it reads Disconnected")
        XCTAssertFalse(appState.chatNeedsSignIn)
        XCTAssertEqual(appState.chatDisconnectedWord, AppLocalization.string("Disconnected"))
        appState.noteCombinedDashboardFailed(mac.id, .signInNeeded)
        XCTAssertFalse(appState.chatIsRecoveringConnection)
        XCTAssertTrue(appState.chatNeedsSignIn, "a refused or missing sign-in is said, as on Saved Dashboards (issue 3211)")
        XCTAssertEqual(appState.chatDisconnectedWord, AppLocalization.string("Sign In required", table: .connection))
        appState.clearCombinedDashboardTrouble(mac.id)
        XCTAssertFalse(appState.chatNeedsSignIn)
        appState.combinedSignInsUnderWay.insert(mac.id)

        // Without network, the far chat does not claim to be reconnecting,
        // and says what's wrong.
        appState.networkPathUsable = false
        XCTAssertFalse(appState.chatIsRecoveringConnection)
        XCTAssertFalse(appState.chatHidesBriefReconnect)
        XCTAssertEqual(appState.chatDisconnectedWord, AppLocalization.string("No network connection"))
        appState.combinedSignInsUnderWay.remove(mac.id)

        // Nor does the screen dashboard, even while an attempt made anyway
        // runs: the words stay put instead of flipping to Reconnecting… and back.
        appState.farChat = nil
        appState.isConnected = false
        appState.isConnecting = true
        XCTAssertTrue(appState.isRecoveringConnection, "the attempt itself still counts for what waits on it")
        XCTAssertFalse(appState.showsRecoveringConnection)
        XCTAssertFalse(appState.chatIsRecoveringConnection, "so the saved copy's banner stays up")
        XCTAssertEqual(appState.chatDisconnectedWord, AppLocalization.string("No network connection"))
        appState.isConnecting = false
        XCTAssertEqual(appState.chatDisconnectedWord, AppLocalization.string("No network connection"))
        // The composer redraws on the path alone, so its notice follows it.
        let offline = ComposerInputs(appState, chat: appState)
        appState.networkPathUsable = true
        XCTAssertNotEqual(ComposerInputs(appState, chat: appState), offline, "a path-only change redraws the composer")
        appState.networkPathUsable = false
        appState.isConnected = true
        appState.farChat = FarChatOwner(dashboardID: mac.id, profile: "default")

        // Leaving the far chat falls back to the screen dashboard's recovery state.
        appState.networkPathUsable = true
        appState.farChat = nil
        XCTAssertFalse(appState.chatIsRecoveringConnection)
        appState.isConnecting = true
        XCTAssertTrue(appState.chatIsRecoveringConnection)
        appState.isReturningQuietly = true
        XCTAssertTrue(appState.chatHidesBriefReconnect)
    }

    /// A parked deferred flush whose kept runtime drops before it wakes skips
    /// writing when either `farChat.profile` or `presentationCacheProfileEpoch`
    /// changed in between, and writes under `farChat.profile` when unchanged.
    func testParkedUnreachableFarFlushSkipsWhenProfileOrEpochChanges() async throws {
        // Case A: `farChat.profile` changes while parked and unreachable -> skip.
        do {
            let (gate, park) = makeGatePark()
            let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
            let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations, park: park)
            await appState.switchDashboard(to: vps.id)

            appState.activeSessionId = "far-u1"
            appState.farChat = FarChatOwner(dashboardID: mac.id, profile: "work")
            appState.messages = [ChatMessage(id: "u1", role: .assistant, content: "Far u1", timestamp: "ts-u1")]
            appState.schedulePresentationCacheFlush(for: "far-u1")
            await gate.waitUntilEngaged()

            appState.dropKeptDashboardRuntime(mac.id, keepingLists: true)
            appState.farChat = FarChatOwner(dashboardID: mac.id, profile: "other")
            gate.release()
            await appState.presentationCacheFlushOperationForTesting?.value
            appState.sessionPresentationCache.waitForPendingWrites()

            let probe = [ChatMessage(id: "u1", role: .assistant, content: "Far u1", timestamp: "")]
            let ids = appState.presentationCacheSessionIDs(for: "far-u1")
            XCTAssertEqual(appState.sessionPresentationCache.merge(probe, profile: "work", sessionIDs: ids).first?.timestamp, "",
                           "must not write under old profile once farChat moved")
            XCTAssertEqual(appState.sessionPresentationCache.merge(probe, profile: "other", sessionIDs: ids).first?.timestamp, "",
                           "must not write under new profile either")
        }

        // Case B: `presentationCacheProfileEpoch` bumps while parked and unreachable -> skip.
        do {
            let (gate, park) = makeGatePark()
            let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
            let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations, park: park)
            await appState.switchDashboard(to: vps.id)

            appState.activeSessionId = "far-u2"
            appState.farChat = FarChatOwner(dashboardID: mac.id, profile: "work")
            appState.messages = [ChatMessage(id: "u2", role: .assistant, content: "Far u2", timestamp: "ts-u2")]
            appState.schedulePresentationCacheFlush(for: "far-u2")
            await gate.waitUntilEngaged()

            appState.dropKeptDashboardRuntime(mac.id, keepingLists: true)
            appState.presentationCacheProfileEpoch &+= 1
            gate.release()
            await appState.presentationCacheFlushOperationForTesting?.value
            appState.sessionPresentationCache.waitForPendingWrites()

            let probe = [ChatMessage(id: "u2", role: .assistant, content: "Far u2", timestamp: "")]
            let ids = appState.presentationCacheSessionIDs(for: "far-u2")
            XCTAssertEqual(appState.sessionPresentationCache.merge(probe, profile: "work", sessionIDs: ids).first?.timestamp, "",
                           "must not write after epoch fence bumped while unreachable")
        }

        // Control: dropped while parked with unchanged farChat.profile and epoch -> writes under farChat.profile.
        do {
            let (gate, park) = makeGatePark()
            let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
            let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations, park: park)
            await appState.switchDashboard(to: vps.id)

            appState.activeSessionId = "far-u3"
            appState.farChat = FarChatOwner(dashboardID: mac.id, profile: "work")
            appState.messages = [ChatMessage(id: "u3", role: .assistant, content: "Far u3", timestamp: "ts-u3")]
            appState.schedulePresentationCacheFlush(for: "far-u3")
            await gate.waitUntilEngaged()

            appState.dropKeptDashboardRuntime(mac.id, keepingLists: true)
            gate.release()
            await appState.presentationCacheFlushOperationForTesting?.value
            appState.sessionPresentationCache.waitForPendingWrites()

            let probe = [ChatMessage(id: "u3", role: .assistant, content: "Far u3", timestamp: "")]
            let ids = appState.presentationCacheSessionIDs(for: "far-u3")
            XCTAssertEqual(appState.sessionPresentationCache.merge(probe, profile: "work", sessionIDs: ids).first?.timestamp, "ts-u3",
                           "writes under farChat.profile when dropped mid-debounce with matching profile and epoch")
        }
    }

    /// Each dashboard keeps its own `conversationIdentityIndex`, so a far chat's
    /// pinned replies match across runtime-id rebinds on its own dashboard (even
    /// on another profile), and a same-profile rebind or reset on the screen
    /// dashboard never leaks into or clears the far dashboard's pin lookups.
    func testFarChatPinRuntimeIDRebindFollowsOwnDashboardAndNeverLeaksFromScreen() async throws {
        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations)
        _ = appState.prepareChatResumeForConnection(to: mac.normalizedURL, dashboardID: mac.id)
        // Record a screen-dashboard mapping on Mac before switching away to VPS,
        // so we can verify switch-away isolation AND switch-back restoration.
        appState.conversationIdentityIndex.recordAuthoritative(
            runtimeID: "mac-keep-rt",
            durableID: "mac-keep-dur",
            profile: "default",
            source: .resume
        )
        await appState.switchDashboard(to: vps.id)
        XCTAssertNil(appState.conversationIdentityIndex.durableID(forRuntime: "mac-keep-rt", profile: "default"),
                     "VPS's screen index was cleared at the switch boundary")
        let keptMac = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])

        // 1. Rebind both an old runtime ID and the open runtime ID to "mac-dur-1"
        // on Mac's kept runtime under profile "work".
        appState.act(onRuntime: keptMac.runtime) {
            appState.activeProfile = "work"
            appState.conversationIdentityIndex.recordAuthoritative(
                runtimeID: "mac-rt-1",
                durableID: "mac-dur-1",
                profile: "work",
                source: .resume
            )
            appState.conversationIdentityIndex.recordAuthoritative(
                runtimeID: "mac-rt-2",
                durableID: "mac-dur-1",
                profile: "work",
                source: .resume
            )
        }
        // Conflicting/unrelated mapping on the screen dashboard (VPS) under the
        // SAME profile name and SAME runtime ID must not interfere.
        appState.setActiveProfileForTesting("work")
        appState.conversationIdentityIndex.recordAuthoritative(
            runtimeID: "mac-rt-2",
            durableID: "vps-intruder",
            profile: "work",
            source: .resume
        )
        appState.conversationIdentityIndex.recordAuthoritative(
            runtimeID: "vps-rt-only",
            durableID: "vps-rt-dur",
            profile: "work",
            source: .resume
        )

        let m1 = ChatMessage(id: "m1", role: .assistant, content: "Pinned on Mac durable", timestamp: "ts-1")
        let m2 = ChatMessage(id: "m2", role: .assistant, content: "Pinned under old runtime", timestamp: "ts-2")
        let m3 = ChatMessage(id: "m3", role: .assistant, content: "Screen decoy", timestamp: "ts-3")
        let farDurablePin = PinnedReply(sessionID: "mac-dur-1", message: m1, chatTitle: "Mac work")
        let farReboundPin = PinnedReply(sessionID: "mac-rt-1", message: m2, chatTitle: "Mac work")
        let screenIntruderPin = PinnedReply(sessionID: "vps-intruder", message: m3, chatTitle: "VPS decoy")
        // A screen cron run sharing the far chat's runtime id must not merge
        // its own stored id into the far chat's pin ownership set.
        var screenCronRow = session("mac-rt-2", profile: "work")
        screenCronRow.storedSessionId = "screen-cron-dur"
        appState.cronSessions = [screenCronRow]
        let screenCronPin = PinnedReply(sessionID: "screen-cron-dur", message: m3, chatTitle: "Screen cron decoy")
        appState.setPinnedReplies(
            [farDurablePin, farReboundPin, screenIntruderPin, screenCronPin],
            of: PinnedReplyOwner(dashboard: mac.id.uuidString, profile: "work")
        )

        appState.activeSessionId = "mac-rt-2"
        appState.farChat = FarChatOwner(dashboardID: mac.id, profile: "work")
        appState.messages = [m1, m2, m3]

        let pinIDs = appState.openChatPinIDs()
        XCTAssertTrue(pinIDs.own.contains("mac-dur-1"), "far chat resolves durable id from its own dashboard's index")
        XCTAssertFalse(pinIDs.own.contains("vps-intruder"), "screen dashboard's same-profile index never leaks into far chat")
        XCTAssertFalse(pinIDs.own.contains("screen-cron-dur"), "screen cron runs never leak into far chat pin IDs")
        XCTAssertEqual(Set(appState.openChatPinnedReplies.map(\.id)), Set([farDurablePin.id, farReboundPin.id]),
                       "matches pins saved under both the durable id and the prior rebound runtime id")
        XCTAssertFalse(appState.pinBelongs(screenIntruderPin, toOwnIDs: pinIDs.own))
        XCTAssertFalse(appState.pinBelongs(screenCronPin, toOwnIDs: pinIDs.own))
        appState.cronSessions = []

        // 2. Clearing the screen dashboard's index never wipes Mac's kept index.
        appState.conversationIdentityIndex.removeAll()
        XCTAssertNil(appState.conversationIdentityIndex.durableID(forRuntime: "vps-rt-only", profile: "work"))
        XCTAssertEqual(Set(appState.openChatPinnedReplies.map(\.id)), Set([farDurablePin.id, farReboundPin.id]),
                       "Mac's kept index remains intact after screen index clears")

        // 3. Switching back to Mac restores Mac's kept identity index across resetForDashboard.
        appState.farChat = nil
        appState.setActiveProfileForTesting("default")
        await appState.switchDashboard(to: mac.id)
        XCTAssertEqual(appState.conversationIdentityIndex.durableID(forRuntime: "mac-keep-rt", profile: "default"),
                       "mac-keep-dur",
                       "switching back restores Mac's kept identity index")
    }

    private final class MountedBesideChatModel: ObservableObject {
        @Published var chat: BackgroundChat
        init(chat: BackgroundChat) { self.chat = chat }
    }

    private struct MountedBesideChatHost: View {
        @ObservedObject var model: MountedBesideChatModel
        var body: some View {
            V2BesideChatPane(chat: model.chat, windowKey: nil)
        }
    }

    /// The composer's own text view: the pane's composer is ComposerBar since
    /// #3994, and its field takes no typing in a chat with no connection, as
    /// on screen, so it is found whether or not it's editable.
    private func findComposerTextView(in root: UIView) -> ImagePasteTextView? {
        if let textView = root as? ImagePasteTextView { return textView }
        for subview in root.subviews {
            if let match = findComposerTextView(in: subview) { return match }
        }
        return nil
    }

    /// Beside/window composer identity keys, VoiceOver header labels, mounted
    /// `V2BesideChatPane` draft reset across owner changes, and list seeding when
    /// `openKeptChatInMainColumn` hands the kept client across profiles (#3207).
    func testFarBesideComposerIdentityAccessibilityAndListReseedAcrossProfiles() async throws {
        let dashA = UUID()
        let dashB = UUID()
        let base = KeptChatComposerIdentity(dashboardID: dashA, profile: "default", sessionIDs: ["s1"])
        XCTAssertEqual(base, KeptChatComposerIdentity(dashboardID: dashA, profile: "default", sessionIDs: ["s1"]))
        XCTAssertNotEqual(
            base,
            KeptChatComposerIdentity(dashboardID: dashB, profile: "default", sessionIDs: ["s1"]),
            "composer identity differs across dashboards even with identical session IDs"
        )
        XCTAssertNotEqual(
            base,
            KeptChatComposerIdentity(dashboardID: dashA, profile: "work", sessionIDs: ["s1"]),
            "composer identity differs across profiles even with identical session IDs"
        )
        XCTAssertNotEqual(base, KeptChatComposerIdentity(dashboardID: dashA, profile: "default", sessionIDs: ["s2"]))

        let badge = V2DashboardBadge(letter: "M", colorIndex: 0, name: "Mac")
        XCTAssertEqual(V2BesideChatPane.headerAccessibilityLabel(title: "Deploy", dashboardBadge: badge), "Deploy, Mac")
        XCTAssertEqual(V2BesideChatPane.headerAccessibilityLabel(title: "Deploy", dashboardBadge: nil), "Deploy")

        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.persistedTranscript = { _, _, _ in .unavailable }
        operations.openSessionWithProfile = { _, sessionID, _, _ in
            SessionResumeResult(
                sessionId: sessionID,
                messages: [ChatMessage(id: "msg-\(sessionID)", role: .assistant, content: "Reply", timestamp: "ts-1")],
                snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
            )
        }
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])

        var defaultRow = SessionSummary(
            id: "mac-default-1", alternateIds: [], title: "Mac Default", model: "Hermes", updatedLabel: "now",
            profile: "default", source: .chat, isActive: false, isArchived: false, lineageRootId: nil
        )
        defaultRow.combinedDashboardID = mac.id
        var workRow = SessionSummary(
            id: "mac-work-1", alternateIds: [], title: "Mac Work", model: "Hermes", updatedLabel: "now",
            profile: "work", source: .chat, isActive: false, isArchived: false, lineageRootId: nil
        )
        workRow.combinedDashboardID = mac.id
        appState.combinedDashboardChats[mac.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(kept.bridge), profiles: ["default", "work"], sessions: [defaultRow, workRow], at: Date()
        )

        // Hand Mac's kept client to "work" (which clears runtime.sessions), then
        // open a "default" kept chat in the main column.
        let handedWorkRuntime = try XCTUnwrap(appState.keptRuntime(mac.id, on: "work"))
        XCTAssertTrue(handedWorkRuntime.sessions.isEmpty)

        XCTAssertTrue(
            appState.openKeptChatInMainColumn(
                target: "mac-default-1",
                owner: FarChatOwner(dashboardID: mac.id, profile: "default"),
                onFailure: nil
            )
        )
        await waitUntil {
            appState.activeSessionId == "mac-default-1" && appState.messages.contains { $0.id == "msg-mac-default-1" }
        }
        XCTAssertTrue(appState.messages.contains { $0.id == "msg-mac-default-1" })
        XCTAssertEqual(appState.activeDashboardID, vps.id)
        XCTAssertEqual(appState.farChat, FarChatOwner(dashboardID: mac.id, profile: "default"))
        XCTAssertEqual(appState.keptDashboardRuntimes[mac.id]?.client.profile, "default")
        XCTAssertEqual(handedWorkRuntime.sessions.map(\.id), ["mac-default-1"])
        XCTAssertNil(handedWorkRuntime.sessions.first?.combinedDashboardID)
        XCTAssertEqual(appState.act(onRuntime: handedWorkRuntime) { appState.sessions.map(\.id) }, ["mac-default-1"])

        // Mounted V2BesideChatPane shows each chat's own draft when dashboardID or
        // profile changes even while sessionIDs remains identical (#3207): the
        // composer's identity and its draft key both carry them.
        let chatMacDefault = BackgroundChat(
            sessionIDs: ["shared-1"], durableSessionID: "shared-1", title: "Shared",
            dashboardID: mac.id, profile: "default", isBotChat: false, state: ChatState()
        )
        let chatVpsDefault = BackgroundChat(
            sessionIDs: ["shared-1"], durableSessionID: "shared-1", title: "Shared",
            dashboardID: vps.id, profile: "default", isBotChat: false, state: ChatState()
        )
        let chatVpsWork = BackgroundChat(
            sessionIDs: ["shared-1"], durableSessionID: "shared-1", title: "Shared",
            dashboardID: vps.id, profile: "work", isBotChat: false, state: ChatState()
        )
        let macKey = KeptComposerChat(chatMacDefault, appState: appState).composerDraftKeyOnScreen
        let vpsKey = KeptComposerChat(chatVpsDefault, appState: appState).composerDraftKeyOnScreen
        let vpsWorkKey = KeptComposerChat(chatVpsWork, appState: appState).composerDraftKeyOnScreen
        XCTAssertEqual(Set([macKey, vpsKey, vpsWorkKey]).count, 3, "each owner keeps its own draft for the same session ids")
        appState.composerDraftStore.save(ComposerDraft(text: "Draft on Mac", attachments: []), for: macKey)
        appState.composerDraftStore.save(ComposerDraft(text: "Draft on VPS", attachments: []), for: vpsKey)

        let mountedModel = MountedBesideChatModel(chat: chatMacDefault)
        let host = UIHostingController(rootView: MountedBesideChatHost(model: mountedModel).environmentObject(appState))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 420, height: 600))
        window.rootViewController = host
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor in
            window.isHidden = true
            window.rootViewController = nil
        }

        func shownDraft() -> String? {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            return findComposerTextView(in: window)?.text
        }
        await waitUntil { shownDraft() == "Draft on Mac" }
        XCTAssertEqual(shownDraft(), "Draft on Mac")

        mountedModel.chat = chatVpsDefault
        await waitUntil { shownDraft() == "Draft on VPS" }
        XCTAssertEqual(shownDraft(), "Draft on VPS", "changing dashboardID shows that chat's own draft")

        mountedModel.chat = chatVpsWork
        await waitUntil { shownDraft() == "" }
        XCTAssertEqual(shownDraft(), "", "changing profile shows that chat's own (empty) draft")
        XCTAssertEqual(appState.composerDraftStore.draft(for: vpsKey).text, "Draft on VPS", "nothing carried across owners")
        XCTAssertEqual(appState.composerDraftStore.draft(for: macKey).text, "Draft on Mac")
    }

    /// Issue 4768: the kept chat's predictive watcher lives on the pane,
    /// outside the identity-keyed ComposerBar. Changing its session ids
    /// rebuilds the composer, which must not fire the watcher's onDisappear
    /// and clear its screen or cancel/clear a paused draft ask.
    func testKeptChatPredictiveWatcherSurvivesAComposerRebuild() async throws {
        let defaults = UserDefaults.standard
        let keys = [Predictive.repliesKey, Predictive.pauseKey, Predictive.pauseDelayKey]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in saved { defaults.set(value, forKey: key) } }
        defaults.set(true, forKey: Predictive.repliesKey)
        defaults.set(true, forKey: Predictive.pauseKey)
        defaults.set(5.0, forKey: Predictive.pauseDelayKey)

        let operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        let (appState, mac, _, outgoing, _) = try await combinedDashboards(operations: operations)
        appState.isSceneActive = true
        appState.predictiveSender = { _ in [:] }
        appState.sessions = [session("a"), session("b")]
        appState.setActiveSessionState(id: "a")
        appState.messages = [
            ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "ts-u1"),
            ChatMessage(id: "a1", role: .assistant, content: "Done.", timestamp: "ts-a1")
        ]
        appState.turnState = .idle
        appState.besideChatIDs = ["a"]
        appState.setActiveSessionState(id: "b")
        let kept = try XCTUnwrap(appState.besideChat)
        kept.state.turnState = .idle
        kept.state.messages = [
            ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "ts-u1"),
            ChatMessage(id: "a1", role: .assistant, content: "Done.", timestamp: "ts-a1")
        ]
        XCTAssertTrue(appState.isKeptChat(kept))
        XCTAssertTrue(appState.keptChatTakesMessages(kept))

        let model = MountedBesideChatModel(chat: kept)
        let host = UIHostingController(rootView: MountedBesideChatHost(model: model).environmentObject(appState))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 420, height: 600))
        window.rootViewController = host
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor in
            window.isHidden = true
            window.rootViewController = nil
        }

        try await waitUntilOrFail("the kept chat's predictive screen is set") {
            kept.state.predictive.screen != nil
        }
        let screen = try XCTUnwrap(kept.state.predictive.screen)
        XCTAssertEqual(screen.sessionID, "a")
        // Keep the last event's send target stable: learning another alias
        // should rebuild the editor, not start asking about a different route.
        appState.noteKeptChatEvent(kept, sessionID: screen.sessionID)
        appState.keptChatPredictiveDraftChanged(kept, text: "Let us ship")
        let pause = try XCTUnwrap(kept.state.predictivePauseTask, "a paused draft ask is scheduled")
        defer { pause.cancel() }

        try await waitUntilOrFail("the pane's composer is mounted") {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            return findComposerTextView(in: window) != nil
        }
        let composerBefore = try XCTUnwrap(findComposerTextView(in: window))

        // Hermes binds a new runtime id to the same chat: its ids change,
        // so the identity-keyed composer is rebuilt with the same ChatState.
        let rebuilt = BackgroundChat(
            sessionIDs: kept.sessionIDs.union(["runtime-a"]),
            durableSessionID: kept.durableSessionID,
            title: kept.title,
            dashboardID: kept.dashboardID,
            profile: kept.profile,
            isBotChat: kept.isBotChat,
            botChatCopyOwner: kept.botChatCopyOwner,
            state: kept.state,
            leftAt: kept.leftAt
        )
        XCTAssertNotEqual(
            KeptChatComposerIdentity(dashboardID: kept.dashboardID, profile: kept.profile, sessionIDs: kept.sessionIDs),
            KeptChatComposerIdentity(dashboardID: rebuilt.dashboardID, profile: rebuilt.profile, sessionIDs: rebuilt.sessionIDs),
            "the composer's identity changes with its session ids"
        )
        XCTAssertEqual(appState.keptChatPredictiveSessionID(rebuilt), screen.sessionID)
        model.chat = rebuilt
        try await waitUntilOrFail("the composer rebuilds for the changed session ids") {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            guard let current = findComposerTextView(in: window) else { return false }
            return current !== composerBefore
        }

        XCTAssertEqual(kept.state.predictive.screen, screen,
                       "the kept store's screen stays set across the composer rebuild")
        XCTAssertFalse(pause.isCancelled, "the paused draft ask is not cancelled")
        let pauseAfter = try XCTUnwrap(kept.state.predictivePauseTask,
                                       "the paused draft ask is not cleared")
        XCTAssertEqual(pauseAfter, pause)
        XCTAssertFalse(pauseAfter.isCancelled)
        XCTAssertEqual(kept.state.predictive.draft, "Let us ship")
        XCTAssertTrue(kept.dashboardID == mac.id)
        XCTAssertTrue(outgoing.isConnected)
    }

    /// Far room notifications handle kept-runtime replacement, navigation
    /// supersession, and mid-open runtime loss (`closeFarRoomIfLetGo`), while far
    /// Pulse pushes fall back to `showsPulseScreen` when the Pulse badge cache
    /// is empty (#3205).
    func testFarRoomAndPulseNotificationReplacementSupersessionDropAndUnlistedPulseFallback() async throws {
        final class Script {
            var onLog: (() -> Void)?
        }
        let script = Script()
        let trip = GroupRoom(
            roomID: "trip", name: "Trip", members: [], authorityGatewayID: "gw", authorityEpoch: 1,
            revision: 1, createdAt: 0, updatedAt: 1, disbandedAt: nil, latestSeq: nil
        )
        let groups = GroupChatLifecycleOperations(
            capabilities: { _ in
                GroupCapabilities(
                    protocolVersion: 2, driverReady: true, authorityGatewayID: "gw", features: [],
                    methods: GroupWire.requiredMethods, maxLogLimit: 500
                )
            },
            list: { _ in ([trip], nil) },
            state: { _, _ in (trip, nil) },
            log: { _, _, sinceSeq, _ in
                script.onLog?()
                return GroupLogPage(
                    events: [], cursor: sinceSeq, latestSeq: 0, hasMore: false,
                    authorityGatewayID: "gw", authorityEpoch: 1
                )
            }
        )
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.persistedTranscript = { _, _, _ in .unavailable }
        let (appState, mac, vps, _, _) = try await combinedDashboards(operations: operations, groups: groups)
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        let held = HeldDashboardRequests(baseURL: mac.normalizedURL, dashboardID: mac.id)
        addTeardownBlock { @MainActor in held.shutdown() }
        appState.keep(
            KeptDashboardRuntime(
                client: kept.client, bridge: held.bridge, connection: kept.connection,
                keptAt: kept.keptAt, runtime: kept.runtime
            ),
            for: mac.id
        )
        kept.runtime.notifierPlugin.state = .unknown
        appState.combinedDashboardBots[mac.id] = nil
        appState.combinedDashboardChats[mac.id] = nil
        appState.combinedDashboardPulse[mac.id] = nil

        let roomPush = ConduitNotificationTarget(
            profile: nil, sessionId: "room-hidden-1", dashboardID: mac.id, type: "response.ready", roomID: "trip"
        )

        // 1. Replacement of kept runtime during `readyKeptRuntimeForRooms` returns nil.
        let replacedTask = Task { @MainActor in await appState.openFarNotificationInPlace(roomPush, in: mac.id) }
        try await held.waitForRequests(1)
        let replacementTransport = ClarifyFakeTransport()
        let replacementSocket = ClarifyFakeSocket()
        replacementSocket.refusesEveryRequest = true
        replacementTransport.nextSocket = { replacementSocket }
        let replacementConnection = HermesConnection(baseUrl: mac.normalizedURL, ticket: "replacement-ticket")
        let replacementClient = HermesClient(
            connection: replacementConnection, profile: "default", transportFactory: { replacementTransport }
        )
        replacementTransport.open(replacementSocket)
        try await replacementClient.connect()
        addTeardownBlock { @MainActor in replacementClient.disconnect() }
        appState.keep(
            KeptDashboardRuntime(
                client: replacementClient, bridge: held.bridge, connection: replacementConnection, keptAt: Date()
            ),
            for: mac.id
        )
        try await held.answer(["ok": true])
        let replacedOutcome = await replacedTask.value
        XCTAssertNil(replacedOutcome, "replaced kept runtime returns nil so switch fallback can handle it")
        XCTAssertNil(appState.activeRoomSurface)

        // 2. Navigation supersession during `readyKeptRuntimeForRooms` returns `.superseded` silently (issue 3610).
        let replacedKept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])
        replacedKept.runtime.dashboardTicketBridge = held.bridge
        replacedKept.runtime.notifierPlugin.state = .unknown
        appState.errorMessage = nil
        let supersededTask = Task { @MainActor in await appState.openFarNotificationInPlace(roomPush, in: mac.id) }
        try await held.waitForRequests(2)
        appState.groupRoomEpoch &+= 1
        try await held.answer(["ok": true])
        let supersededOutcome = await supersededTask.value
        XCTAssertEqual(supersededOutcome, .superseded)
        XCTAssertNil(appState.activeRoomSurface)
        XCTAssertNil(appState.errorMessage)

        // 2b. A refresh Conduit began (`navigates: false`) during the same
        // wait isn't the user's move: the far room still opens (issue 3621).
        replacedKept.runtime.notifierPlugin.state = .unknown
        appState.errorMessage = nil
        let refreshedTask = Task { @MainActor in await appState.openFarNotificationInPlace(roomPush, in: mac.id) }
        try await held.waitForRequests(3)
        appState.beginExplicitChatViewportTransition(navigates: false)
        try await held.answer(["ok": true])
        let refreshedOutcome = await refreshedTask.value
        XCTAssertNotEqual(refreshedOutcome, .superseded, "a refresh doesn't stand a far room's tap down")
        XCTAssertNil(appState.errorMessage)
        if appState.activeRoomSurface != nil { appState.closeGroupRoom() }

        // 3. Losing kept room reachability mid-open triggers `closeFarRoomIfLetGo` and `.failed`.
        replacedKept.runtime.notifierPlugin.state = .reported(version: "0.200.0", capabilities: [])
        appState.errorMessage = nil
        script.onLog = {
            replacedKept.runtime.isConnected = false
        }
        let letGoOutcome = await appState.openFarNotificationInPlace(roomPush, in: mac.id)
        script.onLog = nil
        XCTAssertEqual(letGoOutcome, .failed)
        XCTAssertNil(appState.activeRoomSurface)
        XCTAssertEqual(appState.errorMessage, AppLocalization.string("Couldn't open that chat. Try again."))

        // 4. Far Pulse push with empty `combinedDashboardPulse` falls back to `showsPulseScreen`.
        replacedKept.runtime.isConnected = true
        replacedKept.runtime.pulseHomeChatID = "pulse-mac"
        appState.combinedDashboardPulse[mac.id] = nil
        appState.pulseOpenRequest = nil
        appState.pulseShownDashboardID = nil
        let pulsePush = ConduitNotificationTarget(
            profile: "default", sessionId: "pulse-mac", dashboardID: mac.id, type: "response.ready"
        )

        replacedKept.runtime.notifierPlugin.state = .reported(version: "0.200.0", capabilities: [])
        let hiddenPulseOutcome = await appState.openFarNotificationInPlace(pulsePush, in: mac.id)
        XCTAssertNil(hiddenPulseOutcome)
        XCTAssertNil(appState.pulseShownDashboardID)

        replacedKept.runtime.notifierPlugin.state = .reported(
            version: "0.200.0", capabilities: [PulseClient.capability, PulseClient.feedCapability]
        )
        let reportedOutcome = await appState.openFarNotificationInPlace(pulsePush, in: mac.id)
        XCTAssertEqual(reportedOutcome, .opened)
        XCTAssertEqual(appState.pulseShownDashboardID, mac.id)
        XCTAssertNotNil(appState.pulseOpenRequest)

        appState.pulseOpenRequest = nil
        appState.pulseShownDashboardID = nil
        replacedKept.runtime.notifierPlugin.state = .unknown
        let unansweredOutcome = await appState.openFarNotificationInPlace(pulsePush, in: mac.id)
        XCTAssertEqual(unansweredOutcome, .opened)
        XCTAssertEqual(appState.pulseShownDashboardID, mac.id)
        XCTAssertNotNil(appState.pulseOpenRequest)
    }

    /// Needs you `.botChat` taps clear their pending reveal silently when
    /// superseded before running, and clear it with an unavailable error when
    /// `openFarBotChatNotification` returns `nil` mid-open (#3203).
    func testFarNeedsYouBotChatSupersessionAndMidOpenNilOutcome() async throws {
        var lookupCount = 0
        var openCount = 0
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.persistedTranscript = { _, _, _ in .unavailable }
        operations.findBotChat = { _, _ in
            lookupCount += 1
            return [BotChatLookupRow(id: "far-atlas", title: BotMode.canonicalChatTitle)]
        }
        operations.openSessionWithProfile = { _, sessionID, _, _ in
            openCount += 1
            return SessionResumeResult(
                sessionId: sessionID,
                messages: [ChatMessage(id: "msg-\(sessionID)", role: .assistant, content: "Reply", timestamp: "ts-1")],
                snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
            )
        }
        let (appState, mac, vps, outgoing, _) = try await combinedDashboards(operations: operations)
        await appState.switchDashboard(to: vps.id)

        let atlas = BotProfile(
            name: "atlas", botTitle: nil, displayName: "Atlas", profileDescription: "", model: nil,
            provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false, appearanceColor: nil,
            canonicalSession: BotCanonicalSession(id: "far-atlas", resolvedID: nil, lastActive: nil, preview: nil),
            lastActive: nil
        )
        appState.combinedDashboardBots[mac.id] = CombinedDashboardBots(
            client: ObjectIdentifier(outgoing), bots: [atlas], avatars: [:], at: Date()
        )
        var botWait = NeedsYouItem(
            waitID: "w-bot", profile: "Atlas", kind: .approval, sessionIDs: ["far-atlas"],
            since: Date(timeIntervalSince1970: 20)
        )
        botWait.dashboardID = mac.id

        // 1. Superseded before async Task body runs: clears matching reveal without error.
        appState.errorMessage = nil
        appState.openNeedsYou(botWait)
        XCTAssertEqual(appState.pendingNeedsYouReveal?.opening, "far-atlas")
        appState.groupRoomEpoch &+= 1
        await waitUntil { appState.pendingNeedsYouReveal == nil }
        XCTAssertNil(appState.pendingNeedsYouReveal)
        XCTAssertNil(appState.errorMessage)
        XCTAssertEqual(lookupCount, 0)
        XCTAssertEqual(openCount, 0)

        // 2. Kept runtime dropped before `openFarBotChatNotification`: returns nil,
        // clears reveal, and sets unavailable error.
        appState.openNeedsYou(botWait)
        XCTAssertEqual(appState.pendingNeedsYouReveal?.opening, "far-atlas")
        appState.dropKeptDashboardRuntime(mac.id, keepingLists: true)
        await waitUntil { appState.pendingNeedsYouReveal == nil && appState.errorMessage != nil }
        XCTAssertNil(appState.pendingNeedsYouReveal)
        XCTAssertEqual(appState.errorMessage, AppLocalization.string("Couldn't open that chat. Try again."))
    }

    /// A far chat's waiting `PendingComposerSend` is held while its own dashboard
    /// is disconnected even if the screen dashboard is connected, then delivers
    /// through the far kept client once `isConnected` flips in its runtime scope
    /// or after `resumeFarChatAfterReconnect` (#3104).
    func testFarChatPendingComposerSendDeliversThroughKeptClientWhenConnected() async throws {
        let storeDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CrossProfilePendingSend-\(UUID().uuidString)", isDirectory: true)
        let store = OfflineChatCacheStore(directory: storeDirectory, writesAsynchronously: false)
        addTeardownBlock {
            store.waitForPendingWrites()
            try? FileManager.default.removeItem(at: storeDirectory)
        }

        final class Seen {
            var sent: [(ObjectIdentifier, String, String)] = []
        }
        let seen = Seen()
        var operations = switchLifecycleOperations(workCatalog: []) { _ in [] }
        operations.persistedTranscript = { _, _, _ in .unavailable }
        operations.openSessionWithProfile = { _, sessionID, _, _ in
            SessionResumeResult(
                sessionId: sessionID,
                messages: [ChatMessage(id: "msg-\(sessionID)", role: .assistant, content: "Reply", timestamp: "ts-1")],
                snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
            )
        }
        operations.sendPrompt = { client, sessionID, text in
            seen.sent.append((ObjectIdentifier(client), sessionID, text))
            return .accepted
        }

        let (appState, mac, vps, outgoing, _) = try await combinedDashboards(
            operations: operations, offlineChatCache: store
        )
        await appState.switchDashboard(to: vps.id)
        let kept = try XCTUnwrap(appState.keptDashboardRuntimes[mac.id])

        // Connect screen dashboard (VPS) so `appState.isConnected` is true while Mac is down.
        let vpsConnection = HermesConnection(baseUrl: vps.normalizedURL, ticket: "vps-ticket")
        let vpsTransport = ClarifyFakeTransport()
        let vpsSocket = ClarifyFakeSocket()
        vpsSocket.refusesEveryRequest = true
        vpsTransport.nextSocket = { vpsSocket }
        let vpsClient = HermesClient(connection: vpsConnection, profile: "default", transportFactory: { vpsTransport })
        vpsTransport.open(vpsSocket)
        try await vpsClient.connect()
        addTeardownBlock { @MainActor in vpsClient.disconnect() }
        appState.client = vpsClient
        appState.isConnected = true

        var macRow = SessionSummary(
            id: "mac-wait", alternateIds: [], title: "Mac Wait", model: "Hermes", updatedLabel: "now",
            profile: "default", source: .chat, isActive: false, isArchived: false, lineageRootId: nil
        )
        macRow.combinedDashboardID = mac.id
        appState.combinedDashboardChats[mac.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(kept.bridge), profiles: ["default"], sessions: [macRow], at: Date()
        )
        XCTAssertNotNil(appState.startFarChatOpen(macRow, in: mac.id))
        await waitUntil {
            appState.activeSessionId == "mac-wait"
                && appState.farChat == FarChatOwner(dashboardID: mac.id, profile: "default")
                && appState.messages.contains { $0.id == "msg-mac-wait" }
        }
        appState.act(onRuntime: kept.runtime) {
            appState.isConnected = false
        }
        appState.turnState = .reconnecting

        XCTAssertTrue(appState.sendWhenConnected("Send when Mac connects", replyReference: nil))
        XCTAssertEqual(appState.pendingComposerSend?.dashboardID, mac.id)
        XCTAssertEqual(store.loadPendingSends(dashboardID: mac.id).count, 1)

        // Even with idle turn state on screen, settling waits until Mac's kept runtime connects.
        // Drain the check scheduled by `sendWhenConnected` while Mac is still down so delivery
        // below proves `AppState.isConnected`'s forwarder schedules its own check.
        appState.turnState = .idle
        await waitUntil { !appState.shownChat.pendingComposerSendCheckScheduled }
        appState.settlePendingComposerSend()
        XCTAssertNotNil(appState.pendingComposerSend)
        XCTAssertTrue(seen.sent.isEmpty)

        // 1. Flipping `isConnected` inside Mac's runtime scope schedules and delivers via `outgoing`.
        appState.act(onRuntime: kept.runtime) {
            appState.isConnected = true
        }
        await waitUntil {
            seen.sent.count == 1 && appState.pendingComposerSend == nil
                && store.loadPendingSends(dashboardID: mac.id).isEmpty
        }
        XCTAssertEqual(seen.sent.first?.0, ObjectIdentifier(outgoing))
        XCTAssertEqual(seen.sent.first?.1, "mac-wait")
        XCTAssertEqual(seen.sent.first?.2, "Send when Mac connects")
        XCTAssertNil(appState.pendingComposerSend)
        XCTAssertTrue(store.loadPendingSends(dashboardID: mac.id).isEmpty)

        // 2. Queued while disconnected then resumed via `resumeFarChatAfterReconnect` also delivers through `outgoing`.
        appState.act(onRuntime: kept.runtime) {
            appState.isConnected = false
        }
        appState.turnState = .reconnecting
        XCTAssertTrue(appState.sendWhenConnected("Send after quiet reconnect", replyReference: nil))
        XCTAssertEqual(store.loadPendingSends(dashboardID: mac.id).count, 1)
        await waitUntil { !appState.shownChat.pendingComposerSendCheckScheduled }
        XCTAssertNotNil(appState.pendingComposerSend)

        kept.runtime.isConnected = true
        appState.resumeFarChatAfterReconnect(mac.id)
        await waitUntil {
            seen.sent.count == 2 && appState.pendingComposerSend == nil
                && store.loadPendingSends(dashboardID: mac.id).isEmpty
        }
        XCTAssertEqual(seen.sent.last?.0, ObjectIdentifier(outgoing))
        XCTAssertEqual(seen.sent.last?.1, "mac-wait")
        XCTAssertEqual(seen.sent.last?.2, "Send after quiet reconnect")
        XCTAssertNil(appState.pendingComposerSend)
        XCTAssertTrue(store.loadPendingSends(dashboardID: mac.id).isEmpty)
    }
}
