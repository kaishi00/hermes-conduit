import Combine
import XCTest
@testable import Conduit

@MainActor
final class AppStateChatResumeTests: XCTestCase {
    /// Issue 4264: a New Chat whose socket went as the create was out goes
    /// again on the next one, whichever report of the drop lands first: the
    /// read loop's close or the failed frame write's own socket error.
    func testADroppedCreateIsToldFromARefusal() {
        XCTAssertTrue(AppState.connectionDropped(HermesError.connectionClosed))
        XCTAssertTrue(AppState.connectionDropped(HermesError.notConnected))
        XCTAssertTrue(AppState.connectionDropped(URLError(.networkConnectionLost)))
        XCTAssertTrue(AppState.connectionDropped(NSError(domain: NSPOSIXErrorDomain, code: 57)))
        XCTAssertFalse(AppState.connectionDropped(URLError(.cancelled)))
        XCTAssertFalse(AppState.connectionDropped(HermesError.timeout("session.create")))
        XCTAssertFalse(AppState.connectionDropped(CancellationError()))
        // A refusal came back over the socket: nothing to wait out a reconnect for.
        XCTAssertFalse(AppState.connectionDropped(RpcError(code: 4001, message: "permission_denied", reason: "permission_denied")))
        XCTAssertFalse(AppState.connectionDropped(NSError(domain: NSURLErrorDomain, code: URLError.cancelled.rawValue)))
    }

    /// Issue 4264: the dropped New Chat goes again only on a reconnect, with
    /// the user still on the chat they left and nothing else started since.
    func testADroppedNewChatGoesAgainOnlyWhereTheUserLeftIt() {
        func goes(
            now: String? = "stored-a", inFlight: Int = 1,
            activeProfile: String = "default", lease: Bool = true
        ) -> Bool {
            AppState.newChatGoesAgain(
                leftChat: "stored-a", chatNow: now,
                creationsInFlight: inFlight, profile: "default",
                activeProfile: activeProfile, leaseCurrent: lease
            )
        }
        XCTAssertTrue(goes())
        XCTAssertFalse(goes(now: "stored-b"), "another chat opened meanwhile")
        XCTAssertFalse(goes(now: nil), "the chat was closed meanwhile")
        XCTAssertFalse(goes(inFlight: 2), "another New Chat started meanwhile")
        XCTAssertFalse(goes(activeProfile: "furina"), "the profile changed")
        XCTAssertFalse(goes(lease: false), "the widget launch was superseded")
        XCTAssertTrue(AppState.newChatGoesAgain(
            leftChat: nil, chatNow: nil, creationsInFlight: 1,
            profile: "default", activeProfile: "default", leaseCurrent: true
        ), "New Chat from no chat, still on none")
    }

    /// #3443's review: a Bot Chat tail read behind an unconfirmed send
    /// settles only on a page proving the chat empty; a page of hidden rows
    /// only (raw rows that all normalize away) is asked again.
    func testAHiddenRowsOnlyTailPageBehindAnUnconfirmedSendDoesNotSettle() {
        func page(raw: Int) -> PersistedTranscriptPagination.PageInfo {
            PersistedTranscriptPagination.PageInfo(limit: 50, offset: 0, order: "latest", returned: raw, rawReturned: raw)
        }
        let empty = PersistedSessionTranscript(resolvedSessionId: "s1", messages: [], page: page(raw: 0))
        XCTAssertTrue(AppState.unconfirmedSendTailSettles(on: empty), "a page proving the chat empty settles")
        let hidden = PersistedSessionTranscript(resolvedSessionId: "s1", messages: [], page: page(raw: 3), durableRowIDs: ["r1", "r2", "r3"])
        XCTAssertFalse(AppState.unconfirmedSendTailSettles(on: hidden), "hidden rows only prove nothing: asked again after the retry wait")
        let legacy = PersistedSessionTranscript(resolvedSessionId: "s1", messages: [], page: nil)
        XCTAssertFalse(AppState.unconfirmedSendTailSettles(on: legacy), "a one-shot read proves no tail")
    }

    /// A route's failure said while a room is up waits behind it, still the
    /// open's failure: the room closing back to the chat shows it, and a chat
    /// opening fine afterwards takes it down (issue 3317).
    func testARouteFailureBehindARoomStaysAnOpensFailure() {
        let defaults = makeScratchDefaults("AppStateChatResumeTests.routeFailureBehindRoom")
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {}
        )
        let tap = ConduitNotificationTarget(profile: nil, sessionId: "chat-a", type: "response.ready")
        let room = GroupRoom(
            roomID: "room-1", name: "Planning", members: [],
            authorityGatewayID: "gw-a", authorityEpoch: 1, revision: 1,
            createdAt: 0, updatedAt: 0, disbandedAt: nil, latestSeq: 0
        )
        appState.setActiveRoomSurfaceForTesting(AppState.GroupRoomSurface(dashboardID: UUID(), room: room))
        let before = appState.notificationRouteErrorSnapshot()
        let failure = AppLocalization.string("Couldn't open that chat. Try again.")
        appState.chatSyncErrorMessage = failure
        appState.holdNotificationRouteFailure(for: tap, restoring: before, transition: appState.chatViewportTransitionGeneration)
        appState.publishNotificationRouteFailure(for: tap)
        XCTAssertEqual(appState.chatErrorBehindRoom, failure, "behind the room, not on its banner")
        XCTAssertEqual(appState.chatOpenFailureShown, failure)

        appState.closeGroupRoom()
        XCTAssertEqual(appState.errorMessage, failure, "the chat shows it once the room closes back to it")
        appState.clearChatOpenFailure()
        XCTAssertNil(appState.errorMessage, "a chat that opens fine takes it down")
        XCTAssertNil(appState.chatOpenFailureShown)
    }

    /// A push's open that failed while Conduit was still reconnecting, and
    /// the return's own reload then landing that same chat: the failure is
    /// old news, whether the route still holds it or already said it. A
    /// failure to open another chat stays (Eric 2026-12-03, Furina's Bot
    /// Chat said "Could not open" over the loaded chat).
    func testTheChatLandingTakesDownAFailureToOpenThatChat() {
        let defaults = makeScratchDefaults("AppStateChatResumeTests.chatLandedClearsFailure")
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {}
        )
        let failure = AppLocalization.string("Could not open \("Furina")'s Bot Chat.")
        let tap = ConduitNotificationTarget(profile: "furina", sessionId: "push-id", type: "approval.request")

        // Held for the route's end, with the ids the failed open named.
        let before = appState.notificationRouteErrorSnapshot()
        appState.showChatOpenFailure(failure, sessionIDs: ["bot-chat-runtime", "bot-chat-stored"])
        appState.holdNotificationRouteFailure(for: tap, restoring: before, transition: appState.chatViewportTransitionGeneration)
        XCTAssertNil(appState.errorMessage, "held for the route's end")
        appState.noteChatLanded(sessionIDs: ["bot-chat-stored"])
        appState.publishNotificationRouteFailure(for: tap)
        XCTAssertNil(appState.errorMessage, "the chat landed meanwhile: the route says nothing at its end")

        // Already said, then the chat lands.
        appState.showChatOpenFailure(failure, sessionIDs: ["bot-chat-runtime"])
        appState.noteChatLanded(sessionIDs: ["other-chat"])
        XCTAssertEqual(appState.errorMessage, failure, "another chat landing leaves it")
        appState.noteChatLanded(sessionIDs: ["bot-chat-runtime", "bot-chat-stored"])
        XCTAssertNil(appState.errorMessage)
        XCTAssertNil(appState.chatOpenFailureShown)

        // Ids compare as the scroll identity keeps them: a padded one still
        // names the chat.
        appState.showChatOpenFailure(failure, sessionIDs: [" bot-chat-runtime\n"])
        appState.noteChatLanded(sessionIDs: ["bot-chat-runtime"])
        XCTAssertNil(appState.errorMessage)
        XCTAssertEqual(
            AppState.notificationRouteChatIDs(ConduitNotificationTarget(profile: nil, sessionId: " push-id ", type: "approval.request")),
            ["push-id"]
        )

        // A failure that named no chat isn't taken down by a landing.
        appState.showChatOpenFailure(failure)
        appState.noteChatLanded(sessionIDs: ["bot-chat-runtime"])
        XCTAssertEqual(appState.errorMessage, failure)
    }

    /// A tap on the room that's already open settles the open while the
    /// failure still waits behind the room: it goes then, and closing the
    /// room shows nothing. Another error behind the room stays.
    func testAnOpensFailureBehindARoomGoesWhenTheRoomOpensFine() {
        let defaults = makeScratchDefaults("AppStateChatResumeTests.routeFailureBehindRoomCleared")
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {}
        )
        let tap = ConduitNotificationTarget(profile: nil, sessionId: "chat-a", type: "response.ready")
        let room = GroupRoom(
            roomID: "room-1", name: "Planning", members: [],
            authorityGatewayID: "gw-a", authorityEpoch: 1, revision: 1,
            createdAt: 0, updatedAt: 0, disbandedAt: nil, latestSeq: 0
        )
        appState.setActiveRoomSurfaceForTesting(AppState.GroupRoomSurface(dashboardID: UUID(), room: room))
        let before = appState.notificationRouteErrorSnapshot()
        let failure = AppLocalization.string("Couldn't open that chat. Try again.")
        appState.chatSyncErrorMessage = failure
        appState.holdNotificationRouteFailure(for: tap, restoring: before, transition: appState.chatViewportTransitionGeneration)
        appState.publishNotificationRouteFailure(for: tap)
        XCTAssertEqual(appState.chatErrorBehindRoom, failure)

        appState.clearChatOpenFailure()
        XCTAssertNil(appState.chatErrorBehindRoom, "the failure behind the room goes with the marker")
        XCTAssertNil(appState.chatOpenFailureShown)
        appState.closeGroupRoom()
        XCTAssertNil(appState.errorMessage, "closing the room brings nothing back")

        appState.setActiveRoomSurfaceForTesting(AppState.GroupRoomSurface(dashboardID: UUID(), room: room))
        appState.chatSyncErrorMessage = "Sign in again."
        appState.chatOpenFailureShown = failure
        appState.clearChatOpenFailure()
        XCTAssertEqual(appState.chatErrorBehindRoom, "Sign in again.", "a different error behind the room stays")
    }

    /// A notification route's failed attempt that will be retried holds its
    /// words instead of showing them, puts back what the chat said before,
    /// and says them only when the route ends with nothing opened; another
    /// tap's route never wears them (issue 1919, #1920, #2309).
    func testANotificationRouteHoldsARetriedFailureUntilTheWindowEnds() {
        let defaults = makeScratchDefaults("AppStateChatResumeTests.routeHeldFailure")
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {}
        )
        let tapA = ConduitNotificationTarget(profile: nil, sessionId: "chat-a", type: "response.ready")
        let tapB = ConduitNotificationTarget(profile: nil, sessionId: "chat-b", type: "response.ready")

        appState.errorMessage = "earlier"
        let before = appState.notificationRouteErrorSnapshot()
        appState.chatSyncErrorMessage = "Failed to restore this conversation: offline"
        appState.holdNotificationRouteFailure(for: tapA, restoring: before, transition: appState.chatViewportTransitionGeneration)
        XCTAssertEqual(appState.errorMessage, "earlier", "the retry is due: the chat keeps what it said")

        appState.publishNotificationRouteFailure(for: tapB)
        XCTAssertEqual(appState.errorMessage, "earlier", "another tap's route doesn't say tap A's words")

        appState.publishNotificationRouteFailure(for: tapA)
        XCTAssertEqual(appState.errorMessage, "Failed to restore this conversation: offline", "the window ended: said once")
        appState.errorMessage = nil
        appState.publishNotificationRouteFailure(for: tapA)
        XCTAssertNil(appState.errorMessage, "and only once")

        // An attempt with no words of its own leaves the earlier one held.
        appState.chatSyncErrorMessage = "first"
        appState.holdNotificationRouteFailure(for: tapA, restoring: AppState.NotificationRouteErrorSnapshot(chatError: nil, errorBehindRoom: nil), transition: appState.chatViewportTransitionGeneration)
        appState.holdNotificationRouteFailure(for: tapA, restoring: appState.notificationRouteErrorSnapshot(), transition: appState.chatViewportTransitionGeneration)
        appState.discardNotificationRouteFailure(for: tapB)
        appState.publishNotificationRouteFailure(for: tapA)
        XCTAssertEqual(appState.errorMessage, "first")

        // An open that landed drops them, and so does a new tap.
        appState.errorMessage = nil
        appState.chatSyncErrorMessage = "second"
        appState.holdNotificationRouteFailure(for: tapA, restoring: AppState.NotificationRouteErrorSnapshot(chatError: nil, errorBehindRoom: nil), transition: appState.chatViewportTransitionGeneration)
        appState.discardNotificationRouteFailure(for: tapA)
        appState.publishNotificationRouteFailure(for: tapA)
        XCTAssertNil(appState.errorMessage)
        appState.chatSyncErrorMessage = "third"
        appState.holdNotificationRouteFailure(for: tapA, restoring: AppState.NotificationRouteErrorSnapshot(chatError: nil, errorBehindRoom: nil), transition: appState.chatViewportTransitionGeneration)
        appState.forgetNotificationRouteFailure()
        appState.publishNotificationRouteFailure(for: tapA)
        XCTAssertNil(appState.errorMessage)

        // A chat the user opened after the route's latest attempt never
        // wears its words; one the route's own next attempt opened does.
        appState.chatSyncErrorMessage = "fourth"
        appState.holdNotificationRouteFailure(for: tapA, restoring: AppState.NotificationRouteErrorSnapshot(chatError: nil, errorBehindRoom: nil), transition: appState.chatViewportTransitionGeneration)
        appState.beginExplicitChatViewportTransition()
        appState.publishNotificationRouteFailure(for: tapA)
        XCTAssertNil(appState.errorMessage, "a chat opened since isn't the route's")
        appState.chatSyncErrorMessage = "fifth"
        appState.holdNotificationRouteFailure(for: tapA, restoring: AppState.NotificationRouteErrorSnapshot(chatError: nil, errorBehindRoom: nil), transition: appState.chatViewportTransitionGeneration)
        appState.noteNotificationRouteAttempt(for: tapA, transition: appState.beginExplicitChatViewportTransition(), heldWasCurrent: true)
        appState.publishNotificationRouteFailure(for: tapA)
        XCTAssertEqual(appState.errorMessage, "fifth", "the route's own next attempt keeps them")
        appState.errorMessage = nil
        // A chat the user opened between attempts: the next attempt doesn't
        // take the held words over, so a retry that fails too can't say them
        // there (issue 2324).
        appState.chatSyncErrorMessage = "sixth"
        appState.holdNotificationRouteFailure(for: tapA, restoring: AppState.NotificationRouteErrorSnapshot(chatError: nil, errorBehindRoom: nil), transition: appState.chatViewportTransitionGeneration)
        appState.beginExplicitChatViewportTransition()
        appState.noteNotificationRouteAttempt(for: tapA, transition: appState.beginExplicitChatViewportTransition(), heldWasCurrent: false)
        appState.publishNotificationRouteFailure(for: tapA)
        XCTAssertNil(appState.errorMessage, "the chat opened in between isn't the route's")
        // A room opened since the attempt: the words would sit behind it.
        appState.chatSyncErrorMessage = "seventh"
        appState.holdNotificationRouteFailure(for: tapA, restoring: AppState.NotificationRouteErrorSnapshot(chatError: nil, errorBehindRoom: nil), transition: appState.chatViewportTransitionGeneration)
        appState.groupRoomEpoch &+= 1
        appState.publishNotificationRouteFailure(for: tapA)
        XCTAssertNil(appState.errorMessage, "a room opened since isn't the route's")
        // A room opened between attempts, then a next attempt that holds
        // nothing of its own: the room still isn't the route's.
        appState.chatSyncErrorMessage = "eighth"
        appState.holdNotificationRouteFailure(for: tapA, restoring: AppState.NotificationRouteErrorSnapshot(chatError: nil, errorBehindRoom: nil), transition: appState.chatViewportTransitionGeneration)
        appState.groupRoomEpoch &+= 1
        appState.noteNotificationRouteAttempt(for: tapA, transition: appState.beginExplicitChatViewportTransition(), heldWasCurrent: true)
        appState.publishNotificationRouteFailure(for: tapA)
        XCTAssertNil(appState.errorMessage, "a room opened before the latest attempt isn't the route's either")

        // With a room on screen the chat's line is the one behind it: that
        // line is held and put back, and the room's banner is left alone.
        let room = GroupRoom(
            roomID: "room-1", name: "Planning", members: [],
            authorityGatewayID: "gw-a", authorityEpoch: 1, revision: 1,
            createdAt: 0, updatedAt: 0, disbandedAt: nil, latestSeq: 0
        )
        appState.setActiveRoomSurfaceForTesting(AppState.GroupRoomSurface(dashboardID: UUID(), room: room))
        appState.errorMessage = "room banner"
        appState.chatErrorBehindRoom = "chat line"
        let roomBefore = appState.notificationRouteErrorSnapshot()
        appState.chatSyncErrorMessage = "behind the room"
        appState.holdNotificationRouteFailure(for: tapA, restoring: roomBefore, transition: appState.chatViewportTransitionGeneration)
        XCTAssertEqual(appState.chatErrorBehindRoom, "chat line")
        XCTAssertEqual(appState.errorMessage, "room banner")
        appState.setActiveRoomSurfaceForTesting(nil)
        appState.publishNotificationRouteFailure(for: tapA)
        XCTAssertEqual(appState.errorMessage, "behind the room", "said on the chat once the room is gone")

        // An open that closed the room took both lines: the chat now showing
        // gets neither back, the room's banner least of all.
        appState.chatSyncErrorMessage = "after the room closed"
        appState.holdNotificationRouteFailure(for: tapA, restoring: roomBefore, transition: appState.chatViewportTransitionGeneration)
        XCTAssertNil(appState.errorMessage)
        appState.publishNotificationRouteFailure(for: tapA)
        XCTAssertEqual(appState.errorMessage, "after the room closed")
    }

    func testPendingClarifyMessageIDIsCachedWhenTranscriptChanges() {
        let suite = "AppStateChatResumeTests.pendingClarifyCache.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            return XCTFail("Failed to create test UserDefaults suite")
        }
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
        }
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {}
        )
        let pending = ClarifyActivity(
            requestId: "request-cache",
            question: "Continue?",
            choices: [],
            status: .pending
        )
        appState.messages = [ChatMessage(
            id: "clarify-cache",
            role: .clarify,
            content: "Continue?",
            timestamp: "2026-01-01T00:00:00Z",
            clarify: pending
        )]
        XCTAssertEqual(appState.pendingClarifyMessageID, "clarify-cache")

        let answered = ClarifyActivity(
            requestId: pending.requestId,
            question: "Continue?",
            choices: [],
            status: .answered,
            answer: "yes"
        )
        appState.messages = [ChatMessage(
            id: "clarify-cache",
            role: .clarify,
            content: "Continue?",
            timestamp: "2026-01-01T00:00:00Z",
            clarify: answered
        )]
        XCTAssertNil(appState.pendingClarifyMessageID)
    }

    func testResumeHydratesApprovalsQueuedBehindSnapshotHead() async {
        let pending: (String) -> ApprovalActivity = { requestID in
            ApprovalActivity(
                sessionId: "runtime-queue",
                requestId: requestID,
                command: "deploy \(requestID)",
                description: "Run \(requestID)?",
                choices: ["once", "deny"],
                allowPermanent: true,
                smartDenied: false,
                status: .pending,
                choice: nil,
                error: nil
            )
        }
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.session("stored-queue", alternateIDs: ["runtime-queue"])] },
            openSession: { _, _, _ in
                SessionResumeResult(
                    sessionId: "runtime-queue",
                    storedSessionId: "stored-queue",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: [
                        "running": .bool(true),
                        "pending_approval": .object([
                            "request_id": .string("approval-a"),
                            "description": .string("Run approval-a?")
                        ])
                    ])
                )
            },
            refreshContext: { _, _ in },
            pendingApprovals: { _, sessionID in
                XCTAssertEqual(sessionID, "runtime-queue")
                return [pending("approval-a"), pending("approval-b")]
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        harness.appState.sessions = [session("stored-queue", alternateIDs: ["runtime-queue"])]
        harness.appState.activeSessionId = "stored-queue"

        await harness.appState.syncSession()
        await waitUntil { harness.appState.messages.compactMap({ $0.approval }).count >= 2 }

        XCTAssertEqual(
            harness.appState.messages.compactMap { $0.approval?.requestId },
            ["approval-a", "approval-b"]
        )
    }

    func testColdRelaunchResumesDurableSavedSessionWhenCatalogTemporarilyOmitsIt() async {
        var initialRequests: [String] = []
        // The escape hatch this pins requires VERIFIED bot evidence: a selection
        // recorded while Bot Mode could not be probed is deliberately unverified
        // (it could be a bot chat this workspace cannot identify), so this fixture
        // models a connected client whose empty roster the server confirmed.
        let emptyRoster: @MainActor (HermesClient) async throws -> BotRosterSnapshot = { _ in
            BotRosterSnapshot(bots: [], supportsBotProtocol: false)
        }
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [] },
            openSession: { _, sessionID, _ in
                initialRequests.append(sessionID)
                return SessionResumeResult(
                    sessionId: "runtime-a",
                    storedSessionId: "stored-a",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(true)])
                )
            },
            refreshContext: { _, _ in },
            botRoster: emptyRoster
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        harness.appState.isConnected = true
        await harness.appState.refreshBotRoster()
        XCTAssertEqual(harness.appState.botModePhase, .available)
        // This is the pre-persistence state after session.create: only the
        // runtime ID is known locally. The next admitted resume establishes
        // Hermes's durable stored ID.
        harness.appState.activeSessionId = "runtime-a"

        await harness.appState.syncSession()

        XCTAssertEqual(initialRequests, ["runtime-a"])
        XCTAssertEqual(harness.store.lastSessionID(for: "default"), "stored-a")

        var relaunchedRequests: [String] = []
        let restoredStore = ChatResumeStore(defaults: harness.defaults)
        let restoredState = AppState(
            defaults: harness.defaults,
            chatResumeCoordinator: ChatResumeCoordinator(store: restoredStore),
            loadSavedConnection: false,
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [self.session("stored-older")] },
                openSession: { _, sessionID, _ in
                    relaunchedRequests.append(sessionID)
                    return SessionResumeResult(
                        sessionId: "runtime-a-relaunched",
                        storedSessionId: "stored-a",
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(true)])
                    )
                },
                refreshContext: { _, _ in },
                botRoster: emptyRoster
            ),
            sessionPresentationCache: SessionPresentationCache(defaults: harness.defaults)
        )
        restoredState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        restoredState.isConnected = true
        await restoredState.refreshBotRoster()

        XCTAssertEqual(restoredState.activeSessionId, "stored-a")
        await restoredState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(
            relaunchedRequests,
            ["stored-a"],
            "A partial cold-start catalog must not redirect restoration to an unrelated row"
        )
        XCTAssertEqual(restoredState.activeSessionId, "runtime-a-relaunched")
        XCTAssertEqual(restoredStore.lastSessionID(for: "default"), "stored-a")
    }

    func testPreserveCurrentUsesEstablishedStoredIdentityWhenCatalogLosesRuntimeAlias() async {
        var requests: [String] = []
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.session("unrelated"), self.session("stored-a")] },
            openSession: { _, id, _ in
                requests.append(id)
                return SessionResumeResult(sessionId: "runtime-a", messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)]))
            },
            refreshContext: { _, _ in }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"), profile: "default")
        harness.appState.sessions = [session("stored-a", alternateIDs: ["runtime-a"])]
        harness.appState.activeSessionId = "runtime-a"

        await harness.appState.syncSession()

        XCTAssertEqual(requests, ["stored-a"])
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-a")
        XCTAssertEqual(harness.appState.activeChatScrollSessionIdentity.canonicalSessionID, "stored-a")
        XCTAssertEqual(harness.store.lastSessionID(for: "default"), "stored-a")
    }

    func testPreserveCurrentResumesSelectedConversationWhenCatalogIsEmpty() async {
        var requests: [String] = []
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [] },
            openSession: { _, id, _ in
                requests.append(id)
                return SessionResumeResult(sessionId: id, messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)]))
            },
            refreshContext: { _, _ in }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"), profile: "default")
        harness.appState.activeSessionId = "selected"

        await harness.appState.syncSession()

        XCTAssertEqual(requests, ["selected"])
        XCTAssertEqual(harness.appState.activeSessionId, "selected")
    }

    func testPreserveCurrentWithoutCurrentIdentityResumesNewestChatInsteadOfCreating() async {
        // Review finding 1: with no established current conversation there is
        // nothing to preserve, so the historical newest-chat selection must
        // apply — preserve-current must not silently become session.create.
        var requests: [String] = []
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.session("stored-newest"), self.session("stored-older")] },
            openSession: { _, id, _ in
                requests.append(id)
                return SessionResumeResult(sessionId: id, messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)]))
            },
            refreshContext: { _, _ in }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"), profile: "default")
        harness.appState.activeSessionId = nil

        await harness.appState.syncSession()

        XCTAssertEqual(requests, ["stored-newest"], "Newest-chat fallback must survive, not fall through to create")
        XCTAssertEqual(harness.appState.activeSessionId, "stored-newest")
    }

    /// "Self-improvement updates" off hides the review rows a chat already
    /// has, not only new ones; anything else Hermes reads as showing them.
    func testReviewRowsFollowTheSelfImprovementSetting() {
        XCTAssertFalse(ProfileDisplayPreferences.showsReviews("off"))
        XCTAssertFalse(ProfileDisplayPreferences.showsReviews(" Off "))
        XCTAssertFalse(ProfileDisplayPreferences.showsReviews(false))
        for shown: Any? in [nil, "on", "default", "verbose", true] {
            XCTAssertTrue(ProfileDisplayPreferences.showsReviews(shown), "\(String(describing: shown))")
        }

        let activity = ReviewActivity(summary: "Memory updated", details: nil, fullSessionId: nil)
        var cache = ChatMessageScrollTargetCache()
        cache.update(for: [
            ChatMessage(id: "u1", role: .user, content: "hi", timestamp: "1"),
            ChatMessage(id: "r1", role: .system, content: "Memory updated", timestamp: "2", review: activity),
            // Saved before reviews were tagged: told by its text, as the row draws it.
            ChatMessage(id: "r2", role: .system, content: "💾 Self-improvement review: Memory updated", timestamp: "3"),
            ChatMessage(id: "u2", role: .user, content: "💾 Self-improvement review: quoted", timestamp: "4"),
        ])
        let disclosure = ChatRowDisclosure()
        var preferences = ProfileDisplayPreferences()
        func drawn() -> [String] {
            cache.targets.filter { $0.drawsRow(preferences: preferences, isBusy: false, disclosure: disclosure) }.map(\.id)
        }
        // Two in a row fold into the first one's line until opened (#1518).
        XCTAssertEqual(drawn(), ["u1", "r1", "u2"])
        disclosure.willToggleGroup("r1", to: true)
        XCTAssertEqual(drawn(), ["u1", "r1", "r2", "u2"])
        preferences.showReviews = false
        XCTAssertEqual(drawn(), ["u1", "u2"])
    }

    /// Saved reviews go among Hermes' rows by time (#1549). Hermes times its
    /// rows in epoch seconds and Conduit saves reviews as ISO dates; reading
    /// only ISO dates put every saved review after the newest message.
    func testSavedReviewsGoAmongHermesRowsByTime() {
        let activity = ReviewActivity(summary: "Skill created", details: nil, fullSessionId: nil)
        // 2025-10-29 07:47:00Z and 2025-10-30 22:08:00Z.
        let morning = 1_761_724_020.0
        let evening = 1_761_862_080.0
        let history = [
            ChatMessage(id: "u1", role: .user, content: "organize", timestamp: String(morning - 120)),
            ChatMessage(id: "t1", role: .tool, content: "", timestamp: ""),
            ChatMessage(id: "a1", role: .assistant, content: "done", timestamp: String(morning - 60)),
            ChatMessage(id: "u2", role: .user, content: "next", timestamp: String(evening)),
            ChatMessage(id: "a2", role: .assistant, content: "working", timestamp: String(evening + 30)),
        ]
        let formatter = ISO8601DateFormatter()
        let review = ChatMessage(
            id: "review-summary-1", role: .system, content: "Skill created",
            timestamp: formatter.string(from: Date(timeIntervalSince1970: morning)), review: activity
        )
        let late = ChatMessage(
            id: "review-summary-2", role: .system, content: "Skill created",
            timestamp: formatter.string(from: Date(timeIntervalSince1970: evening + 60)), review: activity
        )
        XCTAssertEqual(
            AppState.placingReviews([late, review], into: history).map(\.id),
            ["u1", "t1", "a1", "review-summary-1", "u2", "a2", "review-summary-2"]
        )
        // No saved reviews leaves Hermes' rows as they are.
        XCTAssertEqual(AppState.placingReviews([], into: history).map(\.id), history.map(\.id))

        // Load earlier puts older rows above a review at the page's start;
        // the review goes back among them, before the first row timed after it.
        let early = ChatMessage(
            id: "review-summary-3", role: .system, content: "Skill created",
            timestamp: formatter.string(from: Date(timeIntervalSince1970: morning - 90)), review: activity
        )
        let olderPage = Array(history.prefix(3))
        let newestPage = AppState.placingReviews([early], into: Array(history.suffix(2)))
        XCTAssertEqual(newestPage.map(\.id), ["review-summary-3", "u2", "a2"])
        XCTAssertEqual(
            AppState.replacingSavedReviews(in: olderPage + newestPage)?.map(\.id),
            ["u1", "t1", "review-summary-3", "a1", "u2", "a2"]
        )
        XCTAssertNil(AppState.replacingSavedReviews(in: history), "no saved review, nothing to place")
    }

    /// Consecutive reviews read as one line (#1518): the first row draws it,
    /// the rest only while it is open. A review arriving at the end joins the
    /// run, any other row ends it, and a lone review stays its own card.
    func testConsecutiveReviewsFoldIntoOneRun() {
        func review(_ id: String, _ time: String) -> ChatMessage {
            ChatMessage(
                id: id, role: .system, content: "Skill updated", timestamp: time,
                review: ReviewActivity(summary: "Skill updated", details: nil, fullSessionId: nil)
            )
        }
        var messages = [
            ChatMessage(id: "u1", role: .user, content: "hi", timestamp: "1"),
            review("r1", "2"),
            ChatMessage(id: "a1", role: .assistant, content: "ok", timestamp: "3"),
            review("r2", "4"),
            review("r3", "5"),
        ]
        var cache = ChatMessageScrollTargetCache()
        cache.update(for: messages)
        let disclosure = ChatRowDisclosure()
        let preferences = ProfileDisplayPreferences()
        func drawn() -> [String] {
            cache.targets.filter { $0.drawsRow(preferences: preferences, isBusy: false, disclosure: disclosure) }.map(\.id)
        }
        func run(_ id: String) -> ChatReviewPlacement? {
            cache.targets.first { $0.id == id }?.reviewRun
        }

        XCTAssertEqual(run("r1")?.run.count, 1)
        XCTAssertNil(run("a1"))
        XCTAssertEqual(run("r3")?.run, ChatReviewRun(memberIDs: ["r2", "r3"], lastTimestamp: "5"))
        XCTAssertEqual(drawn(), ["u1", "r1", "a1", "r2"])

        messages.append(review("r4", "6"))
        cache.update(for: messages)
        XCTAssertEqual(run("r2"), ChatReviewPlacement(run: ChatReviewRun(memberIDs: ["r2", "r3", "r4"], lastTimestamp: "6"), index: 0))
        XCTAssertEqual(drawn(), ["u1", "r1", "a1", "r2"])

        // A saved place on a folded review restores to its run's line.
        XCTAssertEqual(cache.targets.first { $0.id == "r4" }?.restorationAnchorID, "r2")
        XCTAssertEqual(cache.targets.first { $0.id == "r1" }?.restorationAnchorID, "r1")
        XCTAssertEqual(cache.targets.first { $0.id == "a1" }?.restorationAnchorID, "a1")

        disclosure.willToggleGroup("r2", to: true)
        XCTAssertEqual(drawn(), ["u1", "r1", "a1", "r2", "r3", "r4"])

        // An open run stays open as a review joins it live.
        messages.append(review("r4b", "6b"))
        cache.update(for: messages)
        XCTAssertEqual(run("r2")?.run.count, 4)
        XCTAssertEqual(drawn(), ["u1", "r1", "a1", "r2", "r3", "r4", "r4b"])

        messages.append(ChatMessage(id: "u2", role: .user, content: "next", timestamp: "7"))
        messages.append(review("r5", "8"))
        cache.update(for: messages)
        XCTAssertEqual(run("r5")?.run.count, 1)
        XCTAssertEqual(run("r4")?.run.count, 4)
    }

    /// Self-improvement reviews arrive only as `review.summary` stream events
    /// keyed by the RUNTIME session id, and with Hermes' default notification
    /// mode every one reads "Memory updated". Each review must keep its own
    /// row, and the rows must survive a resume that opens the conversation
    /// under its durable id.
    func testRepeatedReviewSummariesSurviveResumeUnderTheDurableID() {
        let suite = "AppStateChatResumeTests.reviewSummaries.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            return XCTFail("Failed to create test UserDefaults suite")
        }
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
        }
        let row = session("stored-a", alternateIDs: ["runtime-1"])
        let source = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        source.sessions = [row]
        source.activeSessionId = row.id
        let activity = ReviewActivity(summary: "Memory updated", details: nil, fullSessionId: nil)

        source.handleStreamEvent(.reviewSummary(sessionId: "runtime-1", activity: activity))
        source.messages.append(ChatMessage(id: "assistant-2", role: .assistant, content: "Next turn", timestamp: "2"))
        source.handleStreamEvent(.reviewSummary(sessionId: "runtime-1", activity: activity))
        XCTAssertEqual(source.messages.filter { $0.review == activity }.count, 2)

        let resumed = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        resumed.sessions = [row]
        XCTAssertTrue(resumed.applyChatResume(SessionResumeResult(
            sessionId: row.id,
            messages: [],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
        )))
        XCTAssertEqual(
            resumed.messages.filter { $0.review == activity }.count,
            2,
            "both reviews come back under the durable id"
        )

        // An older gateway that persisted one of them accounts for exactly
        // one cached record; the other identically worded review stays.
        let persisted = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        persisted.sessions = [row]
        XCTAssertTrue(persisted.applyChatResume(SessionResumeResult(
            sessionId: row.id,
            messages: [ChatMessage(id: "row-7", role: .system, content: "Memory updated", timestamp: "1", review: activity)],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
        )))
        XCTAssertEqual(persisted.messages.filter { $0.review == activity }.count, 2)
    }

    /// A new chat keeps the previous chat's ids in its scroll identity and
    /// reconciliation, and matching saved reviews through them pinned that
    /// chat's review cards to the top of every new chat.
    func testANewChatShowsNoReviewsFromTheChatOpenBeforeIt() throws {
        let defaults = makeScratchDefaults("AppStateChatResumeTests.reviewsNewChat")
        defaults.set("default", forKey: "conduit.activeProfile")
        let index = ConversationIdentityIndex()
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults),
            conversationIdentityIndex: index
        )
        index.recordAuthoritative(runtimeID: "rt-old", durableID: "st-old", profile: "default", source: .resume)
        appState.sessions = [session("rt-old", storedID: "st-old")]
        appState.activeSessionId = "rt-old"
        let activity = ReviewActivity(summary: "Memory updated", details: ["➖ Memory: old entry"], fullSessionId: nil)
        appState.handleStreamEvent(.reviewSummary(sessionId: "rt-old", activity: activity))
        XCTAssertEqual(appState.cachedReviewRowsForTesting("rt-old").map(\.review), [activity])

        // New chat: the reconciliation and scroll identity still name the old one.
        let reconciliation = appState.beginReconciliation()
        appState.activeSessionId = "rt-new"
        appState.messages = []
        index.recordAuthoritative(runtimeID: "rt-new", durableID: "st-new", profile: "default", source: .create)
        appState.sessions = [session("st-new", alternateIDs: ["rt-new"]), session("rt-old", storedID: "st-old")]
        XCTAssertTrue(appState.activeChatScrollSessionIdentity.contains("rt-old"))

        XCTAssertEqual(appState.cachedReviewRowsForTesting("rt-new"), [])
        // Stream events wait while the reconciliation is open; settle it so
        // the new chat's own review below is applied and saved.
        XCTAssertTrue(appState.settleReconciliationAndPublish(reconciliation))
        XCTAssertTrue(appState.applyChatResume(SessionResumeResult(
            sessionId: "rt-new",
            messages: [],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
        )))
        XCTAssertFalse(appState.messages.contains { $0.review != nil }, "the opened new chat shows no review card")
        // The old chat, reopened under another runtime id, still has its review.
        index.recordAuthoritative(runtimeID: "rt-old-2", durableID: "st-old", profile: "default", source: .resume)
        XCTAssertEqual(appState.cachedReviewRowsForTesting("rt-old-2").map(\.review), [activity])

        // A review in the new chat is saved under its durable id, not the old chat's.
        appState.handleStreamEvent(.reviewSummary(sessionId: "rt-new", activity: activity))
        index.recordAuthoritative(runtimeID: "rt-new-2", durableID: "st-new", profile: "default", source: .resume)
        XCTAssertEqual(appState.cachedReviewRowsForTesting("rt-new-2").count, 1)
        XCTAssertEqual(appState.cachedReviewRowsForTesting("rt-old-2").count, 1)

        // A chat whose row lists its runtime id only as an alternate, with no
        // confirmed mapping yet, saves under that runtime id; the mapping
        // Hermes confirms later brings the review back on a reopen.
        appState.activeSessionId = "rt-alt"
        appState.messages = []
        appState.sessions = [session("st-alt", alternateIDs: ["rt-alt"])]
        appState.handleStreamEvent(.reviewSummary(sessionId: "rt-alt", activity: activity))
        XCTAssertEqual(appState.cachedReviewRowsForTesting("rt-alt").count, 1)
        index.recordAuthoritative(runtimeID: "rt-alt", durableID: "st-alt", profile: "default", source: .create)
        index.recordAuthoritative(runtimeID: "rt-alt-2", durableID: "st-alt", profile: "default", source: .resume)
        XCTAssertEqual(appState.cachedReviewRowsForTesting("rt-alt-2").count, 1)
        XCTAssertEqual(appState.cachedReviewRowsForTesting("st-alt").count, 1)
    }

    /// Hermes never stores the chat's own notes (slash command output,
    /// /btw and /background answers), so a resume that rebuilds the chat
    /// from its rows must keep them: after the row each followed, or at the
    /// end when that row isn't among the rebuilt ones. Not doubled by a
    /// second refresh.
    func testLocalNotesSurviveAResumeOfTheSameChat() {
        let index = ConversationIdentityIndex()
        index.recordAuthoritative(runtimeID: "runtime-1", durableID: "stored-a", profile: "default", source: .resume)
        let harness = makeHarness(
            configureDefaults: { $0.set("default", forKey: "conduit.activeProfile") },
            conversationIdentityIndex: index
        )
        let appState = harness.appState
        appState.sessions = [session("stored-a")]
        appState.activeSessionId = "runtime-1"
        appState.messages = [
            ChatMessage(id: "row-1", role: .user, content: "Hi", timestamp: "2026-09-13T08:00:00Z"),
            ChatMessage(id: "row-2", role: .assistant, content: "Hello", timestamp: "2026-09-13T08:00:01Z")
        ]
        appState.handleStreamEvent(.sideAgentComplete(
            sessionId: "runtime-1", kind: .btw, taskId: "btw_1", text: "Ship on Friday.", question: "what did we decide?"))
        appState.messages.append(ChatMessage(id: "live-3", role: .assistant, content: "Later", timestamp: "2026-09-13T08:00:02Z"))
        appState.handleStreamEvent(.sideAgentComplete(
            sessionId: "runtime-1", kind: .background, taskId: "bg_1", text: "Logs are clean.", question: nil))

        // The resume rotates the runtime id; the live row comes back as row-3.
        let result = SessionResumeResult(
            sessionId: "runtime-2",
            storedSessionId: "stored-a",
            messages: [
                ChatMessage(id: "row-1", role: .user, content: "Hi", timestamp: "2026-09-13T08:00:00Z"),
                ChatMessage(id: "row-2", role: .assistant, content: "Hello", timestamp: "2026-09-13T08:00:01Z"),
                ChatMessage(id: "row-3", role: .assistant, content: "Later", timestamp: "2026-09-13T08:00:02Z")
            ],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
        )
        XCTAssertTrue(appState.applyChatResume(result))
        let expected = ["Hi", "Hello", "[btw \"what did we decide?\"]\nShip on Friday.", "Later", "[bg bg_1]\nLogs are clean."]
        XCTAssertEqual(appState.messages.map(\.content), expected)

        XCTAssertTrue(appState.applyChatResume(result))
        XCTAssertEqual(appState.messages.map(\.content), expected, "a second refresh doesn't double the notes")
    }

    /// Two notes with the same text (/help run twice) are two notes: a
    /// refresh keeps both, and a second refresh still doesn't double them.
    func testIdenticalLocalNotesBothSurviveARefresh() {
        func row(_ id: String, _ role: MessageRole, _ text: String) -> ChatMessage {
            ChatMessage(id: id, role: role, content: text, timestamp: "2026-09-13T08:00:00Z")
        }
        let rows = [row("row-1", .user, "Hi"), row("row-2", .assistant, "Hello")]
        let previous = [rows[0], row("slash-a", .system, "Commands: /help"), rows[1], row("slash-b", .system, "Commands: /help")]

        let once = AppState.keepingLocalNotes(from: previous, in: rows)
        XCTAssertEqual(once.map(\.id), ["row-1", "slash-a", "row-2", "slash-b"])
        XCTAssertEqual(AppState.keepingLocalNotes(from: once, in: rows).map(\.id), once.map(\.id))
    }

    /// A refresh that brings the same messages from the other source
    /// (Hermes' stored rows, or a resume numbering its rows by position)
    /// keeps the ids the transcript drew them under, so it doesn't draw and
    /// measure every row again or take the latest user message for a new
    /// turn (#1648). New rows keep their own ids.
    func testRowsFromTheOtherSourceKeepTheirIDs() {
        func row(_ id: String, _ role: MessageRole, _ text: String, tool: ToolActivity? = nil) -> ChatMessage {
            ChatMessage(id: id, role: role, content: text, timestamp: "2026-09-13T08:00:00Z", tool: tool)
        }
        let call = ToolActivity(id: "call_1", name: "terminal", input: nil, output: nil, status: .complete)
        let stored = [
            row("12308", .user, "Show me the table"),
            row("12309-reasoning", .reasoning, "Thinking"),
            row("12309", .assistant, "| a | b |"),
            row("12310", .tool, "", tool: call)
        ]
        let resumed = [
            row("0", .user, "Show me the table"),
            row("1-reasoning", .reasoning, "Thinking"),
            row("1", .assistant, "| a | b |"),
            row("2", .tool, "", tool: call),
            row("3", .user, "And a chart")
        ]

        XCTAssertEqual(
            AppState.keepingRowIDs(from: stored, in: resumed, durableIDs: []).map(\.id),
            ["12308", "12309-reasoning", "12309", "12310", "3"]
        )
        // A kept row keeps what only the shown one knew.
        var reacted = stored[0]
        reacted.rowId = 12308
        reacted.stepDuration = 2
        let kept = AppState.keepingRowIDs(from: [reacted], in: [resumed[0]], durableIDs: [])
        XCTAssertEqual(kept.map(\.id), ["12308"])
        XCTAssertEqual(kept[0].rowId, 12308)
        XCTAssertEqual(kept[0].stepDuration, 2)
        // An optimistic row's id isn't carried: Hermes hasn't stored it.
        XCTAssertEqual(
            AppState.keepingRowIDs(from: [row("local-1", .user, "Show me the table")], in: [resumed[0]], durableIDs: []).map(\.id),
            ["0"]
        )
        // Hermes' stored ids, which the delivery checks look up, win (the
        // map entry's open gap: on a gateway with no `row_id`, the rows a
        // live turn drew before Hermes stored them are re-keyed once).
        XCTAssertEqual(
            AppState.keepingRowIDs(from: resumed, in: stored, durableIDs: Set(stored.map(\.id))).map(\.id),
            stored.map(\.id)
        )
    }

    /// A message pairs when each list holds it once, in order: a repeated
    /// text keeps its own ids (which copy is which can't be told, above all
    /// against a stored page a few rows behind), older history added at the
    /// top is new rows, rows that differ between matching ones leave those
    /// matching, an id still used by a rebuilt row goes to no other, and
    /// another role or text is another message.
    func testKeptRowIDsLineUpTheRowsAndStayUnique() {
        func row(_ id: String, _ role: MessageRole, _ text: String) -> ChatMessage {
            ChatMessage(id: id, role: role, content: text, timestamp: "2026-09-13T08:00:00Z")
        }
        let previous = [row("a", .user, "yes"), row("b", .assistant, "Done"), row("c", .user, "yes"), row("d", .assistant, "Done")]
        let rebuilt = [row("0", .user, "yes"), row("1", .assistant, "Done"), row("2", .user, "yes"), row("3", .assistant, "Done"), row("4", .user, "yes")]
        XCTAssertEqual(
            AppState.keepingRowIDs(from: previous, in: rebuilt, durableIDs: []).map(\.id),
            ["0", "1", "2", "3", "4"]
        )
        // A tail shown, the whole chat rebuilt: "Done" pairs, the repeated
        // "continue" doesn't.
        let tail = [row("x", .assistant, "Done"), row("900", .user, "continue")]
        let whole = [row("0", .user, "continue"), row("1", .assistant, "Earlier"), row("2", .assistant, "Done"), row("3", .user, "continue")]
        XCTAssertEqual(
            AppState.keepingRowIDs(from: tail, in: whole, durableIDs: []).map(\.id),
            ["0", "1", "x", "3"]
        )
        // One copy shown, two rebuilt (a stored page behind the resume): the
        // shown id goes to neither, so the new copy never takes the old one's.
        XCTAssertEqual(
            AppState.keepingRowIDs(
                from: [row("900", .user, "continue")],
                in: [row("0", .user, "continue"), row("1", .assistant, "On it"), row("2", .user, "continue")],
                durableIDs: []
            ).map(\.id),
            ["0", "1", "2"]
        )
        // Rows that differ between matching ones leave those matching.
        XCTAssertEqual(
            AppState.keepingRowIDs(
                from: [row("a", .user, "A"), row("b", .assistant, "B'"), row("c", .user, "C"), row("d", .assistant, "D'"), row("e", .user, "E")],
                in: [row("0", .user, "A"), row("1", .assistant, "B"), row("2", .user, "C"), row("3", .assistant, "D"), row("4", .user, "E")],
                durableIDs: []
            ).map(\.id),
            ["a", "1", "c", "3", "e"]
        )
        // A live turn's whole resume against the stored page read with it:
        // the stored rows take their ids, the older history and the turn's
        // newest row, not stored yet, keep theirs.
        XCTAssertEqual(
            AppState.keepingRowIDs(
                from: [row("12308.0", .user, "Show me the table"), row("12309.0", .assistant, "| a | b |")],
                in: [row("0", .user, "Hi"), row("1", .assistant, "Hello"), row("2", .user, "Show me the table"), row("3", .assistant, "| a | b |"), row("4", .assistant, "Working")],
                durableIDs: []
            ).map(\.id),
            ["0", "1", "12308.0", "12309.0", "4"]
        )
        // The chat's own notes don't break the lining up.
        XCTAssertEqual(
            AppState.keepingRowIDs(
                from: [row("a", .user, "yes"), row("slash-1", .system, "Commands"), row("b", .assistant, "Done")],
                in: [row("0", .user, "yes"), row("1", .assistant, "Done")],
                durableIDs: []
            ).map(\.id),
            ["a", "b"]
        )
        // "a" is still a row of the rebuilt transcript: nothing else takes it.
        XCTAssertEqual(
            AppState.keepingRowIDs(from: [row("a", .user, "yes")], in: [row("0", .user, "yes"), row("a", .assistant, "Other")], durableIDs: []).map(\.id),
            ["0", "a"]
        )
        XCTAssertEqual(
            AppState.keepingRowIDs(from: previous, in: [row("0", .assistant, "yes")], durableIDs: []).map(\.id),
            ["0"]
        )
        // The same text at another time is another message ("thanks" sent
        // again an hour later); times spelled differently but agreeing, or
        // not said, still pair.
        let earlier = ChatMessage(id: "12308.0", role: .user, content: "thanks", timestamp: "2026-09-13T08:00:00Z")
        XCTAssertEqual(
            AppState.keepingRowIDs(
                from: [earlier],
                in: [ChatMessage(id: "0", role: .user, content: "thanks", timestamp: "2026-09-13T09:00:00Z")],
                durableIDs: []
            ).map(\.id),
            ["0"]
        )
        XCTAssertEqual(
            AppState.keepingRowIDs(
                from: [earlier],
                in: [ChatMessage(id: "0", role: .user, content: "thanks", timestamp: "1789286400.0")],
                durableIDs: []
            ).map(\.id),
            ["12308.0"]
        )
        XCTAssertEqual(
            AppState.keepingRowIDs(
                from: [earlier],
                in: [ChatMessage(id: "0", role: .user, content: "thanks", timestamp: "")],
                durableIDs: []
            ).map(\.id),
            ["12308.0"]
        )
        // Times neither can read match only when spelled the same.
        XCTAssertTrue(MessageTimestampFormatter.sameMoment("09:00", "09:00"))
        XCTAssertFalse(MessageTimestampFormatter.sameMoment("09:00", "10:00"))
        XCTAssertFalse(MessageTimestampFormatter.sameMoment("09:00", "2026-09-13T09:00:00Z"))
        XCTAssertTrue(MessageTimestampFormatter.sameMoment("", "09:00"))
        // Positional ids on both sides with the window moved by a row: an id
        // the shown transcript used for another row isn't swapped in (the
        // map entry's open gap).
        XCTAssertEqual(
            AppState.keepingRowIDs(
                from: [row("0", .user, "R0"), row("1", .assistant, "R1")],
                in: [row("0", .assistant, "R1"), row("1", .user, "R2")],
                durableIDs: []
            ).map(\.id),
            ["0", "1"]
        )
    }

    /// A live turn's resume rows read with Hermes' stored rows: the stored
    /// ones take the stored rows' ids, the turn's newest keeps its own, and
    /// no stored rows leaves the resume as it came (reconcile's live-turn
    /// branch).
    func testALiveTurnsResumeRowsTakeTheStoredRowsIDs() {
        func row(_ id: String, _ role: MessageRole, _ text: String) -> ChatMessage {
            ChatMessage(id: id, role: role, content: text, timestamp: "2026-09-13T08:00:00Z")
        }
        let resume = SessionResumeResult(
            sessionId: "chat-a",
            storedSessionId: "stored-a",
            messages: [row("0", .user, "Show me the table"), row("1", .assistant, "| a | b |"), row("2", .assistant, "Working")],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(true)])
        )
        let stored = [row("12308.0", .user, "Show me the table"), row("12309.0", .assistant, "| a | b |")]
        let kept = AppState.keepingStoredRowIDs(resume, from: stored)
        XCTAssertEqual(kept.messages.map(\.id), ["12308.0", "12309.0", "2"])
        XCTAssertEqual(kept.sessionId, "chat-a")
        XCTAssertEqual(kept.storedSessionId, "stored-a")
        XCTAssertEqual(AppState.keepingStoredRowIDs(resume, from: []).messages.map(\.id), ["0", "1", "2"])
    }

    /// Where a reconcile takes its rows from: a live turn's resume keeps the
    /// stored rows' ids, a settled one shows the stored rows, a resume with
    /// no rows shows the stored ones even mid-turn, and rows of another
    /// chat, or none stored, leave the resume as it came.
    func testAReconcileTakesALiveTurnsRowsFromTheResumeWithStoredIDs() {
        let row = ChatMessage(id: "0", role: .user, content: "Hi", timestamp: "2026-09-13T08:00:00Z")
        let stored = [row.withID("12308.0")]
        func resume(_ messages: [ChatMessage], live: Bool) -> SessionResumeResult {
            SessionResumeResult(
                sessionId: "chat-a",
                messages: messages,
                snapshot: SessionRuntimeSnapshot(object: [:], inflight: .bool(live))
            )
        }
        XCTAssertTrue(resume([row], live: true).snapshot.hasLiveProjection)
        XCTAssertEqual(
            AppState.reconcileRowsSource(transcriptMatches: true, storedMessages: stored, result: resume([row], live: true)),
            .resumeKeepingStoredIDs
        )
        XCTAssertEqual(
            AppState.reconcileRowsSource(transcriptMatches: true, storedMessages: stored, result: resume([row], live: false)),
            .stored
        )
        XCTAssertEqual(
            AppState.reconcileRowsSource(transcriptMatches: true, storedMessages: stored, result: resume([], live: true)),
            .stored
        )
        XCTAssertEqual(
            AppState.reconcileRowsSource(transcriptMatches: false, storedMessages: stored, result: resume([row], live: true)),
            .resume
        )
        XCTAssertEqual(
            AppState.reconcileRowsSource(transcriptMatches: true, storedMessages: [], result: resume([row], live: true)),
            .resume
        )
        XCTAssertEqual(
            AppState.reconcileRowsSource(transcriptMatches: true, storedMessages: nil, result: resume([row], live: false)),
            .resume
        )
    }

    /// Through a resume of the same chat: the rows keep their ids.
    func testAResumeOfTheSameChatKeepsTheRowsIDs() {
        let harness = makeHarness()
        let appState = harness.appState
        appState.sessions = [session("chat-a")]
        appState.activeSessionId = "chat-a"
        appState.messages = [
            ChatMessage(id: "12308", role: .user, content: "Hi", timestamp: "2026-09-13T08:00:00Z"),
            ChatMessage(id: "12309", role: .assistant, content: "```swift\nlet a = 1\n```", timestamp: "2026-09-13T08:00:01Z")
        ]
        XCTAssertTrue(appState.applyChatResume(SessionResumeResult(
            sessionId: "chat-a",
            messages: [
                ChatMessage(id: "0", role: .user, content: "Hi", timestamp: "2026-09-13T08:00:00Z"),
                ChatMessage(id: "1", role: .assistant, content: "```swift\nlet a = 1\n```", timestamp: "2026-09-13T08:00:01Z")
            ],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
        )))
        XCTAssertEqual(appState.messages.map(\.id), ["12308", "12309"])
    }

    /// Carried notes keep their order even when some of the rows they
    /// followed are gone: those go by the gone row's time (here every row
    /// has the same one, so after the last rebuilt row), and no later note
    /// lands above an earlier one.
    func testLocalNotesKeepTheirOrderWhenAnchorsAreMissing() {
        func row(_ id: String, _ role: MessageRole, _ text: String) -> ChatMessage {
            ChatMessage(id: id, role: role, content: text, timestamp: "2026-09-13T08:00:00Z")
        }
        let note1 = row("slash-1", .system, "first")
        let note2 = row("slash-2", .system, "second")
        let rowA = row("row-a", .user, "A")
        let rowB = row("row-b", .assistant, "B")
        let rowC = row("row-c", .user, "C")

        XCTAssertEqual(
            AppState.keepingLocalNotes(from: [rowA, note1, rowB, note2], in: [rowB]).map(\.id),
            ["row-b", "slash-1", "slash-2"]
        )
        XCTAssertEqual(
            AppState.keepingLocalNotes(from: [rowA, note1, rowB, note2], in: [rowB, rowC]).map(\.id),
            ["row-b", "row-c", "slash-1", "slash-2"]
        )
        // Anchors that are present still anchor.
        XCTAssertEqual(
            AppState.keepingLocalNotes(from: [rowA, note1, rowB, note2], in: [rowA, rowB, rowC]).map(\.id),
            ["row-a", "slash-1", "row-b", "slash-2", "row-c"]
        )
    }

    /// A compaction folds the rows old notes followed into its summary: the
    /// notes stay where their rows' times put them, above the later turns,
    /// rather than falling to the end of the chat (issue 4306). A gone row
    /// with no time places its note by the note's own time, and with
    /// neither the note still goes at the end.
    func testLocalNotesWhoseRowsWereCompactedStayAboveLaterTurns() {
        func row(_ id: String, _ role: MessageRole, _ text: String, _ time: String) -> ChatMessage {
            ChatMessage(id: id, role: role, content: text, timestamp: time)
        }
        let old1 = row("101", .user, "Old question", "1700000100")
        let note1 = row("slash-1", .system, "Compressed: 40 → 12 messages", "2023-11-14T22:15:10Z")
        let old2 = row("102", .assistant, "Old answer", "1700000200")
        let note2 = row("slash-2", .system, "Bot chats never reset", "2023-11-14T22:16:50Z")
        let kept = row("103", .user, "Newer question", "1700000300")
        let newer = row("104", .assistant, "Newer answer", "1700000400")
        let summary = row("201", .assistant, "[Summary of the earlier turns]", "1700000250")
        let previous = [old1, note1, old2, note2, kept, newer]

        XCTAssertEqual(
            AppState.keepingLocalNotes(from: previous, in: [summary, kept, newer]).map(\.id),
            ["slash-1", "slash-2", "201", "103", "104"]
        )
        // A later compaction folds the first summary too: the notes go by
        // its time, still above the newer turns.
        let resummary = row("301", .assistant, "[Summary]", "1700000350")
        XCTAssertEqual(
            AppState.keepingLocalNotes(from: [summary, note1, note2, kept, newer], in: [resummary, newer]).map(\.id),
            ["slash-1", "slash-2", "301", "104"]
        )
        // A gone row with no time: the note's own time decides.
        let untimed = row("live-1", .assistant, "Streaming", "")
        let note3 = row("slash-3", .system, "Model changed", "1700000350")
        XCTAssertEqual(
            AppState.keepingLocalNotes(from: [kept, untimed, note3, newer], in: [kept, newer]).map(\.id),
            ["103", "slash-3", "104"]
        )
        // Neither has a time: the end, as before.
        let untimedNote = row("slash-4", .system, "Done", "")
        XCTAssertEqual(
            AppState.keepingLocalNotes(from: [kept, untimed, untimedNote], in: [kept, newer]).map(\.id),
            ["103", "104", "slash-4"]
        )
        // Notes after one untimed gone row each go by their own time.
        let first = row("100", .user, "First", "1700000100")
        let middle = row("300", .user, "Middle", "1700000300")
        let last = row("400", .user, "Last", "1700000400")
        let early = row("slash-5", .system, "Early note", "1700000150")
        let late = row("slash-6", .system, "Late note", "1700000350")
        XCTAssertEqual(
            AppState.keepingLocalNotes(from: [first, untimed, early, late, middle, last], in: [first, middle, last]).map(\.id),
            ["100", "slash-5", "300", "slash-6", "400"]
        )
        // A compaction's kept rows can follow its newer ones: the note goes
        // after the last row timed at or before its row, wherever it stands.
        let newerFirst = row("350", .assistant, "Newer, listed first", "1700000350")
        let keptAfter = row("299", .user, "Kept, listed after", "1700000300")
        let gone = row("320", .assistant, "Folded away", "1700000320")
        let note7 = row("slash-7", .system, "Note", "1700000321")
        XCTAssertEqual(
            AppState.keepingLocalNotes(from: [keptAfter, gone, note7], in: [newerFirst, keptAfter]).map(\.id),
            ["350", "299", "slash-7"]
        )
    }

    /// The notes belong to their chat: a resume of another one doesn't
    /// carry them over.
    func testLocalNotesStayWithTheirChat() {
        let harness = makeHarness()
        let appState = harness.appState
        appState.sessions = [session("chat-a"), session("chat-b")]
        appState.activeSessionId = "chat-a"
        appState.handleStreamEvent(.sideAgentComplete(
            sessionId: "chat-a", kind: .background, taskId: "bg_1", text: "Logs are clean.", question: nil))
        XCTAssertEqual(appState.messages.count, 1)

        XCTAssertTrue(appState.applyChatResume(SessionResumeResult(
            sessionId: "chat-b",
            messages: [ChatMessage(id: "row-1", role: .user, content: "Hi", timestamp: "2026-09-13T08:00:00Z")],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
        )))
        XCTAssertEqual(appState.messages.map(\.content), ["Hi"])
    }

    /// A chat opened again (from the list, or after another chat) starts
    /// from no rows on screen, so `keepingLocalNotes` has nothing to carry:
    /// its notes come back from where they were saved, placed among Hermes'
    /// rows by time, and aren't doubled by a refresh (issue 3394).
    func testLocalNotesComeBackWhenTheChatOpensAgain() {
        let harness = makeHarness()
        let appState = harness.appState
        appState.sessions = [session("chat-a"), session("chat-b")]
        appState.activeSessionId = "chat-a"
        let earlier = ChatMessage(id: "row-1", role: .user, content: "Hi", timestamp: "1700000000")
        appState.messages = [earlier]
        appState.appendSlashOutput("Compressed: 20 → 12 messages")
        XCTAssertEqual(appState.messages.map(\.content), ["Hi", "Compressed: 20 → 12 messages"])

        // Another chat: the note stays behind.
        XCTAssertTrue(appState.applyChatResume(SessionResumeResult(
            sessionId: "chat-b",
            messages: [ChatMessage(id: "row-9", role: .user, content: "Other", timestamp: "1700000000")],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
        )))
        XCTAssertEqual(appState.messages.map(\.content), ["Other"])

        // Back to the first chat, opened again from no rows on screen; a row
        // Hermes timed after the note stays below it.
        appState.messages = []
        let later = ChatMessage(id: "row-2", role: .assistant, content: "Later", timestamp: "4102444800")
        let reopened = SessionResumeResult(
            sessionId: "chat-a",
            messages: [earlier, later],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
        )
        XCTAssertTrue(appState.applyChatResume(reopened))
        let expected = ["Hi", "Compressed: 20 → 12 messages", "Later"]
        XCTAssertEqual(appState.messages.map(\.content), expected)
        XCTAssertTrue(appState.applyChatResume(reopened))
        XCTAssertEqual(appState.messages.map(\.content), expected, "a refresh doesn't double the note")
    }

    /// Issue 4222: a notice Hermes shows (`notification.show`) is a muted
    /// row in the chat on screen, updated in place by its key, gone on
    /// `notification.clear`, and kept for the chat as its own notes are.
    /// Another chat's notice isn't shown here.
    func testHermesNoticesAreRowsUpdatedByKeyAndCleared() {
        let harness = makeHarness()
        let appState = harness.appState
        appState.sessions = [session("chat-a"), session("chat-b")]
        appState.activeSessionId = "chat-a"
        let earlier = ChatMessage(id: "row-1", role: .user, content: "Hi", timestamp: "1700000000")
        appState.messages = [earlier]

        let usage = HermesNotice(key: "credits.usage", id: nil, text: "• You've used $10.00 of your $20.00 cap",
                                 level: .info, detail: nil)
        appState.handleStreamEvent(.notice(sessionId: "chat-a", notice: usage))
        XCTAssertEqual(appState.messages.map(\.content), ["Hi", "• You've used $10.00 of your $20.00 cap"])
        let row = appState.messages.last
        XCTAssertEqual(row?.role, .system)
        XCTAssertEqual(HermesNotice.level(displayKind: row?.displayKind), .info)

        // The same key updates the row in place, not a second row.
        let warning = HermesNotice(key: "credits.usage", id: nil, text: "⚠ You've used $18.00 of your $20.00 cap",
                                   level: .warn, detail: "Resets Thursday")
        appState.handleStreamEvent(.notice(sessionId: "chat-a", notice: warning))
        XCTAssertEqual(appState.messages.count, 2)
        XCTAssertEqual(appState.messages.last?.id, row?.id)
        XCTAssertEqual(appState.messages.last?.content, "⚠ You've used $18.00 of your $20.00 cap")
        XCTAssertEqual(appState.messages.last?.rawContent, "Resets Thursday")
        XCTAssertEqual(HermesNotice.level(displayKind: appState.messages.last?.displayKind), .warn)

        // Another chat's notice stays out of this one.
        appState.handleStreamEvent(.notice(sessionId: "chat-b", notice: HermesNotice(
            key: nil, id: "n1", text: "Other chat", level: .info, detail: nil)))
        XCTAssertEqual(appState.messages.count, 2)

        // Kept when the chat opens again from no rows.
        appState.messages = []
        XCTAssertTrue(appState.applyChatResume(SessionResumeResult(
            sessionId: "chat-a",
            messages: [earlier],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
        )))
        XCTAssertEqual(appState.messages.map(\.content), ["Hi", "⚠ You've used $18.00 of your $20.00 cap"])
        XCTAssertEqual(HermesNotice.level(displayKind: appState.messages.last?.displayKind), .warn)

        // A clear takes it away, for good.
        appState.handleStreamEvent(.noticeClear(sessionId: "chat-a", key: "credits.usage", everyChat: false))
        XCTAssertEqual(appState.messages.map(\.content), ["Hi"])
        appState.messages = []
        XCTAssertTrue(appState.applyChatResume(SessionResumeResult(
            sessionId: "chat-a",
            messages: [earlier],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
        )))
        XCTAssertEqual(appState.messages.map(\.content), ["Hi"])

        // An account's recovery clears its notice from every chat, not only the one on screen.
        appState.handleStreamEvent(.notice(sessionId: "chat-a", notice: HermesNotice(
            key: "credits.depleted", id: nil, text: "✕ Credit access paused", level: .error, detail: nil)))
        XCTAssertEqual(appState.messages.count, 2)
        appState.handleStreamEvent(.noticeClear(sessionId: "", key: "credits.depleted", everyChat: true))
        XCTAssertEqual(appState.messages.map(\.content), ["Hi"])
    }

    /// Issue 4299: a notice first kept under a chat's runtime id moves to
    /// the durable id Hermes later confirms, so an update replaces that row
    /// instead of adding a second one, and the saved record moves with it.
    func testANoticeFollowsTheChatsDurableIDInsteadOfDuplicating() {
        let harness = makeHarness()
        let appState = harness.appState
        appState.sessions = []
        appState.activeSessionId = "runtime-a"
        let earlier = ChatMessage(id: "row-1", role: .user, content: "Hi", timestamp: "1700000000")
        appState.messages = [earlier]
        appState.handleStreamEvent(.notice(sessionId: "runtime-a", notice: HermesNotice(
            key: "credits.usage", id: nil, text: "• used $10", level: .info, detail: nil)))
        XCTAssertEqual(appState.messages.last?.id, "slash-notice-runtime-a-credits.usage")

        // Hermes later confirms the durable id without replacing the transcript.
        appState.conversationIdentityIndex.recordAuthoritative(
            runtimeID: "runtime-a", durableID: "stored-a", profile: appState.activeProfile, source: .activeList
        )
        appState.handleStreamEvent(.notice(sessionId: "runtime-a", notice: HermesNotice(
            key: "credits.usage", id: nil, text: "⚠ used $18", level: .warn, detail: "Resets Thursday")))
        XCTAssertEqual(appState.messages.map(\.content), ["Hi", "⚠ used $18"])
        XCTAssertEqual(appState.messages.last?.id, "slash-notice-stored-a-credits.usage")
        XCTAssertEqual(appState.messages.last?.rawContent, "Resets Thursday")
        XCTAssertEqual(
            appState.localNotes(where: { $0.id.hasSuffix("-credits.usage") }).map(\.sessionId),
            ["stored-a"]
        )

        appState.handleStreamEvent(.noticeClear(sessionId: "runtime-a", key: "credits.usage", everyChat: false))
        XCTAssertEqual(appState.messages.map(\.content), ["Hi"])
        XCTAssertTrue(appState.localNotes(where: { $0.id.hasSuffix("-credits.usage") }).isEmpty)
    }

    /// Issue 4299: saved notices belong to the dashboard that saved them, so
    /// the home dashboard's account clear doesn't remove a far chat's notice
    /// of the same key.
    func testAnAccountClearOnlyRemovesNoticesSavedByItsDashboard() {
        let harness = makeHarness()
        let appState = harness.appState
        let home = SavedDashboard(id: UUID(), label: "Home", normalizedURL: "https://home.example")
        let far = SavedDashboard(id: UUID(), label: "Far", normalizedURL: "https://far.example")
        appState.savedDashboardRegistry = SavedDashboardRegistry(activeDashboardID: far.id, dashboards: [home, far])
        appState.activeSessionId = "far-chat"
        appState.messages = [ChatMessage(id: "row-far", role: .user, content: "Far", timestamp: "1")]
        appState.handleStreamEvent(.notice(sessionId: "far-chat", notice: HermesNotice(
            key: "credits.depleted", id: nil, text: "✕ Far paused", level: .error, detail: nil)))

        appState.savedDashboardRegistry.activeDashboardID = home.id
        appState.activeSessionId = "home-chat"
        appState.messages = [ChatMessage(id: "row-home", role: .user, content: "Home", timestamp: "2")]
        appState.appendSlashOutput("Loading skill: hermes-agent")
        appState.handleStreamEvent(.notice(sessionId: "home-chat", notice: HermesNotice(
            key: "credits.depleted", id: nil, text: "✕ Home paused", level: .error, detail: nil)))
        appState.handleStreamEvent(.noticeClear(sessionId: "", key: "credits.depleted", everyChat: true))

        XCTAssertEqual(appState.messages.map(\.content), ["Home", "Loading skill: hermes-agent"],
                       "the home notice goes and its command note stays")
        let remaining = appState.localNotes(where: { $0.id.hasSuffix("-credits.depleted") })
        XCTAssertEqual(remaining.map(\.sessionId), ["far-chat"])
        XCTAssertEqual(remaining.first?.dashboardID, far.id)
        XCTAssertEqual(appState.localNotes(where: { $0.content == "Loading skill: hermes-agent" }).count, 1,
                       "an unrelated command note isn't cleared with the notice")
    }

    /// Issue 4299: two dashboards can save a notice under the same chat id
    /// and key; each dashboard keeps its own record and merge, and a home
    /// account clear doesn't touch the far chat shown in its place.
    func testNoticesWithTheSameSessionAndKeyStaySeparatePerDashboard() {
        let harness = makeHarness()
        let appState = harness.appState
        let home = SavedDashboard(id: UUID(), label: "Home", normalizedURL: "https://home.example")
        let far = SavedDashboard(id: UUID(), label: "Far", normalizedURL: "https://far.example")
        let noticeID = "slash-notice-shared-session-credits.depleted"
        appState.savedDashboardRegistry = SavedDashboardRegistry(activeDashboardID: far.id, dashboards: [home, far])
        appState.activeSessionId = "shared-session"
        appState.messages = [ChatMessage(id: "row-far", role: .user, content: "Far", timestamp: "1")]
        appState.handleStreamEvent(.notice(sessionId: "shared-session", notice: HermesNotice(
            key: "credits.depleted", id: nil, text: "✕ Far paused", level: .error, detail: nil)))

        appState.savedDashboardRegistry.activeDashboardID = home.id
        appState.activeSessionId = "shared-session"
        appState.messages = [ChatMessage(id: "row-home", role: .user, content: "Home", timestamp: "2")]
        appState.handleStreamEvent(.notice(sessionId: "shared-session", notice: HermesNotice(
            key: "credits.depleted", id: nil, text: "✕ Home paused", level: .error, detail: nil)))
        let both = appState.localNotes(where: { $0.id == noticeID })
        XCTAssertEqual(both.count, 2, "one saved record per dashboard under the same id")
        XCTAssertEqual(Set(both.compactMap(\.dashboardID)), [home.id, far.id])

        // Reopening under home merges only home's notice.
        let homeRow = ChatMessage(id: "row-home", role: .user, content: "Home", timestamp: "2")
        appState.messages = []
        XCTAssertTrue(appState.applyChatResume(SessionResumeResult(
            sessionId: "shared-session",
            messages: [homeRow],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
        )))
        XCTAssertEqual(appState.messages.last?.id, noticeID)
        XCTAssertEqual(appState.messages.last?.content, "✕ Home paused")

        // A far chat shown in place keeps its row and record through home's clear.
        appState.messages = [
            ChatMessage(id: "row-far", role: .user, content: "Far", timestamp: "1"),
            ChatMessage(id: noticeID, role: .system, content: "✕ Far paused", timestamp: "3",
                        author: nil, displayKind: HermesNotice(key: "credits.depleted", id: nil,
                                                               text: "✕ Far paused", level: .error, detail: nil).displayKind)
        ]
        appState.farChat = FarChatOwner(dashboardID: far.id, profile: appState.activeProfile)
        appState.handleStreamEvent(.noticeClear(sessionId: "", key: "credits.depleted", everyChat: true))
        XCTAssertEqual(appState.messages.map(\.content), ["Far", "✕ Far paused"])
        let remaining = appState.localNotes(where: { $0.id == noticeID })
        XCTAssertEqual(remaining.map(\.dashboardID), [far.id])
        XCTAssertEqual(remaining.first?.content, "✕ Far paused")
    }

    func testNoticeClearDoesNotRemoveAnotherSessionsHyphenatedKey() {
        let app = makeHarness().appState
        let both = HermesNotice.rowID(forKey: "c", chat: "a-b")
        XCTAssertEqual(both, HermesNotice.rowID(forKey: "b-c", chat: "a"))
        for chat in ["a", "a-b"] {
            app.persistLocalNote(LocalChatNoteRecord(id: both, profile: app.activeProfile, sessionId: chat,
                                                     timestamp: "1", content: chat, dashboardID: app.activeDashboardID))
        }
        app.clearHermesNotice(key: "c", sessionId: "a-b")
        XCTAssertEqual(app.localNotes(where: { $0.id == both }).map(\.sessionId), ["a"])
    }

    /// Issue 4299: notices saved before `dashboardID` existed still decode
    /// (nil ownership), so those stale records stay readable and clearable.
    func testALegacySavedNoticeRecordWithoutADashboardStillDecodes() throws {
        let json = """
        [{"id":"slash-notice-chat-a-credits.usage","profile":"default","sessionId":"chat-a",
          "timestamp":"2026-12-10T12:00:00.000Z","content":"• used $10",
          "displayKind":"conduit.notice.info","detail":"Resets Thursday"}]
        """
        let records = try JSONDecoder().decode([LocalChatNoteRecord].self, from: Data(json.utf8))
        XCTAssertEqual(records.count, 1)
        XCTAssertNil(records.first?.dashboardID)
        XCTAssertEqual(records.first?.detail, "Resets Thursday")
        XCTAssertEqual(HermesNotice.level(displayKind: records.first?.displayKind), .info)
        let app = makeHarness().appState
        app.activeSessionId = "chat-a"
        app.noteBotChatSessionForTesting("chat-a", profile: "atlas")
        let old = try XCTUnwrap(records.first)
        app.persistLocalNote(old)
        app.removeLocalNote(id: old.id)
        XCTAssertTrue(app.localNotes(where: { $0.id == old.id }).isEmpty)
        app.persistLocalNote(old)
        app.clearHermesNotice(key: "credits.usage", sessionId: "chat-a")
        XCTAssertTrue(app.localNotes(where: { $0.id == old.id }).isEmpty)
        app.persistLocalNote(old)
        var updated = old
        updated.noticeBot = "atlas"
        updated.dashboardID = UUID()
        app.persistLocalNote(updated)
        XCTAssertEqual(app.localNotes(where: { $0.id == old.id }), [updated])
    }

    /// A note removed from its long-press menu leaves the chat on screen and
    /// the device, so a refresh or a later open doesn't put it back; the
    /// chat's other notes and Hermes' rows stay (issue 3696). Delete Saved
    /// Chats clears every saved note.
    func testARemovedLocalNoteDoesNotComeBack() {
        let harness = makeHarness()
        let appState = harness.appState
        appState.sessions = [session("chat-a")]
        appState.activeSessionId = "chat-a"
        let row = ChatMessage(id: "row-1", role: .user, content: "Hi", timestamp: "1700000000")
        appState.messages = [row]
        appState.appendSlashOutput("Loading skill: hermes-agent")
        appState.appendSlashOutput("Compressed: 111 → 40 messages")
        let stale = appState.messages[1].id

        appState.removeLocalNote(id: row.id)
        XCTAssertEqual(appState.messages.count, 3, "only a note of Conduit's is removed")
        appState.removeLocalNote(id: stale)
        XCTAssertEqual(appState.messages.map(\.content), ["Hi", "Compressed: 111 → 40 messages"])
        XCTAssertEqual(appState.cachedLocalNoteRowsForTesting("chat-a").map(\.content), ["Compressed: 111 → 40 messages"])

        appState.messages = []
        let reopened = SessionResumeResult(
            sessionId: "chat-a",
            messages: [row],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
        )
        XCTAssertTrue(appState.applyChatResume(reopened))
        XCTAssertEqual(appState.messages.map(\.content), ["Hi", "Compressed: 111 → 40 messages"])

        appState.deleteSavedChats()
        XCTAssertEqual(appState.cachedLocalNoteRowsForTesting("chat-a"), [])
        XCTAssertEqual(appState.messages.map(\.content), ["Hi"], "the chat on screen drops its notes too, so leaving it saves none")
    }

    /// Delete Saved Chats stops following a chat left with its reply still
    /// coming, so the reply's end can't save its copy, and its notes, again
    /// (#3703's review).
    func testDeleteSavedChatsStopsFollowingLeftChats() {
        let harness = makeHarness()
        let appState = harness.appState
        let state = ChatState()
        state.messages = [
            ChatMessage(id: "row-1", role: .user, content: "Hi", timestamp: "1700000000"),
            ChatMessage(id: "slash-1", role: .system, content: "Loading skill: hermes-agent", timestamp: "1700000001")
        ]
        appState.backgroundChats = [BackgroundChat(
            sessionIDs: ["left"], durableSessionID: "left", title: "Left", dashboardID: UUID(),
            profile: appState.activeProfile, isBotChat: false, state: state
        )]

        appState.deleteSavedChats()
        XCTAssertTrue(appState.backgroundChats.isEmpty)
    }

    /// A note whose command ended after its chat left the screen (a
    /// `/compress` that returned while another chat was open) isn't drawn in
    /// the chat on screen: it's saved for its own chat, which shows it when
    /// it opens (issue 3394).
    func testALateNoteIsSavedForTheChatItWasTypedIn() {
        let harness = makeHarness()
        let appState = harness.appState
        appState.sessions = [session("chat-a"), session("chat-b")]
        appState.activeSessionId = "chat-a"
        let context = appState.composerSubmissionContext()
        appState.activeSessionId = "chat-b"
        appState.messages = []

        appState.appendSlashOutput("Compressed: 20 → 12 messages", context: context)
        XCTAssertEqual(appState.messages, [], "the chat on screen doesn't show another chat's note")
        XCTAssertEqual(appState.cachedLocalNoteRowsForTesting("chat-a").map(\.content), ["Compressed: 20 → 12 messages"])
        XCTAssertEqual(appState.cachedLocalNoteRowsForTesting("chat-b"), [])
    }

    /// A late slash result keeps only what it prints for its chat: one that
    /// would send, fill the composer or run another command isn't a note.
    func testOnlyAPrintedSlashResultIsKeptWhenItsChatHasLeft() {
        XCTAssertEqual(AppState.printedSlashOutput(.object(["type": .string("exec"), "output": .string("Done.")])), "Done.")
        XCTAssertEqual(AppState.printedSlashOutput(.object(["type": .string("plugin"), "message": .string("Hi")])), "Hi")
        XCTAssertEqual(AppState.printedSlashOutput(.object(["type": .string("other"), "notice": .string("Note")])), "Note")
        XCTAssertNil(AppState.printedSlashOutput(.object(["type": .string("exec"), "output": .string("")])))
        for type in ["send", "skill", "prefill"] {
            XCTAssertNil(AppState.printedSlashOutput(.object(["type": .string(type), "message": .string("words")])), type)
        }
        // What those print is kept: a prefill's notice, a targetless alias's output.
        XCTAssertEqual(AppState.printedSlashOutput(.object([
            "type": .string("prefill"), "message": .string("words"), "notice": .string("Filled in.")
        ])), "Filled in.")
        XCTAssertEqual(AppState.printedSlashOutput(.object(["type": .string("alias"), "output": .string("No target.")])), "No target.")
        XCTAssertNil(AppState.printedSlashOutput(.object([
            "type": .string("alias"), "target": .string("compress"), "output": .string("Running…")
        ])))
    }

    /// A /btw answer that comes after its chat left the screen is saved for
    /// that chat, not drawn in the one shown.
    func testALateSideAgentAnswerIsSavedForItsChat() {
        let harness = makeHarness()
        let appState = harness.appState
        appState.sessions = [session("chat-a"), session("chat-b")]
        appState.activeSessionId = "chat-b"
        appState.messages = []
        appState.sideAgentProfilesBySession["chat-a"] = appState.activeProfile

        appState.handleStreamEvent(.sideAgentComplete(
            sessionId: "chat-a", kind: .btw, taskId: "btw_1", text: "Ship on Friday.", question: "When do we ship?"
        ))
        XCTAssertEqual(appState.messages, [], "the chat on screen doesn't show another chat's answer")
        XCTAssertEqual(appState.cachedLocalNoteRowsForTesting("chat-a").count, 1)
        XCTAssertTrue(appState.cachedLocalNoteRowsForTesting("chat-a").first?.content.contains("Ship on Friday.") == true)
    }

    /// Another chat's open takes any session's events while it settles; a
    /// left chat's answer is still saved for that chat, not held for it.
    func testALateSideAgentAnswerDuringAnotherChatsOpenIsSavedForItsChat() {
        let harness = makeHarness()
        let appState = harness.appState
        appState.sessions = [session("chat-a"), session("chat-b")]
        appState.activeSessionId = "chat-b"
        appState.messages = []
        appState.sideAgentProfilesBySession["chat-a"] = appState.activeProfile
        _ = appState.beginReconciliation()

        appState.handleStreamEvent(.sideAgentComplete(
            sessionId: "chat-a", kind: .background, taskId: "bg_1", text: "Logs are clean.", question: nil
        ))
        XCTAssertEqual(appState.cachedLocalNoteRowsForTesting("chat-a").count, 1)
    }

    /// An answer under the opened chat's own other id is that open's: held
    /// for it, never saved as a left chat's note (#3405).
    func testASideAgentAnswerUnderTheOpenedChatsOtherIdIsHeldNotSaved() {
        let harness = makeHarness()
        let appState = harness.appState
        appState.sessions = [session("chat-a"), session("chat-b", alternateIDs: ["rt-b"])]
        appState.activeSessionId = "chat-b"
        appState.messages = []
        appState.sideAgentProfilesBySession["rt-b"] = appState.activeProfile
        _ = appState.beginReconciliation()

        let kept = appState.keepLeftChatSideAgentAnswer(.sideAgentComplete(
            sessionId: "rt-b", kind: .background, taskId: "bg_1", text: "Logs are clean.", question: nil
        ))
        XCTAssertFalse(kept)
        XCTAssertEqual(appState.cachedLocalNoteRowsForTesting("rt-b"), [])
        XCTAssertEqual(appState.cachedLocalNoteRowsForTesting("chat-b"), [])
    }

    /// A runtime id the opened chat's row still lists but another chat
    /// owns isn't proof the answer is this open's: it is saved for
    /// the chat it ran in (#3405).
    func testASideAgentAnswerUnderASharedAliasIsNotHeldForTheOpen() {
        let harness = makeHarness()
        let appState = harness.appState
        // chat-a stores under rt-x now; chat-b's stale row still lists it.
        appState.sessions = [session("chat-a", storedID: "rt-x"), session("chat-b", alternateIDs: ["rt-x"])]
        appState.activeSessionId = "chat-b"
        appState.messages = []
        appState.sideAgentProfilesBySession["rt-x"] = appState.activeProfile
        _ = appState.beginReconciliation()

        let kept = appState.keepLeftChatSideAgentAnswer(.sideAgentComplete(
            sessionId: "rt-x", kind: .background, taskId: "bg_1", text: "Logs are clean.", question: nil
        ))
        XCTAssertTrue(kept)
    }

    /// A note whose command ran on a connection since replaced (another
    /// server) isn't saved: its ids could name another chat there.
    func testALateNoteFromAnEarlierConnectionIsNotSaved() {
        let harness = makeHarness()
        let appState = harness.appState
        appState.sessions = [session("chat-a"), session("chat-b")]
        appState.activeSessionId = "chat-a"
        let context = appState.composerSubmissionContext()
        appState.activeSessionId = "chat-b"
        appState.activeClientEpoch = UUID()

        appState.appendSlashOutput("⚠️ Command failed: connection closed", context: context)
        XCTAssertEqual(appState.cachedLocalNoteRowsForTesting("chat-a"), [])
    }

    /// Saved notes are kept to the newest within a count and a size, and
    /// the newest one always stays.
    func testSavedLocalNotesKeepTheNewest() {
        func note(_ index: Int, bytes: Int = 1) -> LocalChatNoteRecord {
            LocalChatNoteRecord(
                id: "slash-\(index)", profile: "default", sessionId: "chat-a",
                timestamp: "2026-11-27T12:00:00.000Z", content: String(repeating: "x", count: bytes)
            )
        }
        let many = (0..<(AppState.maximumRememberedLocalNotes + 5)).map { note($0) }
        let kept = AppState.trimmedLocalNotes(many)
        XCTAssertEqual(kept.count, AppState.maximumRememberedLocalNotes)
        XCTAssertEqual(kept.last?.id, many.last?.id)

        let huge = AppState.maximumRememberedLocalNoteBytes
        XCTAssertEqual(AppState.trimmedLocalNotes([note(1, bytes: 10), note(2, bytes: huge)]).map(\.id), ["slash-2"])
        XCTAssertEqual(AppState.trimmedLocalNotes([note(3, bytes: huge + 1)]).map(\.id), ["slash-3"])

        // A notice's detail counts too (issue 4222): a detail-heavy older note goes, and once
        // it's gone the rest fit.
        var detailed = note(4)
        detailed.detail = String(repeating: "d", count: huge)
        XCTAssertEqual(AppState.trimmedLocalNotes([detailed, note(5, bytes: 10), note(6, bytes: 10)]).map(\.id), ["slash-5", "slash-6"])
        XCTAssertEqual(AppState.trimmedLocalNotes([note(7, bytes: 10), detailed]).map(\.id), ["slash-4"])
    }

    func testFreshResumeRestoresInFlightToolAndReconcilesItsCompletion() {
        let suite = "AppStateChatResumeTests.inFlightTool.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            return XCTFail("Failed to create test UserDefaults suite")
        }
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
        }
        let active = session("stored-a")
        let sourceCache = SessionPresentationCache(defaults: defaults)
        let source = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {},
            sessionPresentationCache: sourceCache
        )
        source.sessions = [active]
        source.activeSessionId = active.id

        source.handleStreamEvent(.toolStart(
            sessionId: active.id,
            toolName: "read_file",
            toolInput: "README.md",
            toolID: "call-reopen"
        ))

        // Simulate terminate/relaunch with a new AppState and cache object
        // backed by the same durable defaults store. Hermes has not committed
        // a transcript row yet, but it still reports an active turn.
        let resumed = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        XCTAssertTrue(resumed.applyChatResume(SessionResumeResult(
            sessionId: active.id,
            messages: [],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(true)])
        )))
        XCTAssertEqual(resumed.messages.count, 1)
        XCTAssertEqual(resumed.messages[0].tool?.name, "read_file")
        XCTAssertEqual(resumed.messages[0].tool?.input, "README.md")
        XCTAssertEqual(resumed.messages[0].tool?.id, "call-reopen")
        XCTAssertEqual(resumed.messages[0].tool?.status, .running)

        // The resumed gateway can replay its start event; it must not append
        // a second card for the persisted tool identity.
        resumed.handleStreamEvent(.toolStart(
            sessionId: active.id,
            toolName: "read_file",
            toolInput: "README.md",
            toolID: "call-reopen"
        ))
        XCTAssertEqual(resumed.messages.count, 1)

        // The result event must update that restored card in place rather
        // than append a second completed tool row.
        resumed.handleStreamEvent(.toolComplete(
            sessionId: active.id,
            toolName: "read_file",
            toolOutput: "contents",
            toolID: "call-reopen"
        ))
        XCTAssertEqual(resumed.messages.count, 1)
        XCTAssertEqual(resumed.messages[0].tool?.status, .complete)
        XCTAssertEqual(resumed.messages[0].tool?.output, "contents")

        // Once complete, the transient record is gone; a later authoritative
        // resume uses Hermes' committed row without reviving a running twin.
        let settled = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        let committed = ChatMessage(
            id: "server-tool",
            role: .tool,
            content: "",
            timestamp: "1",
            tool: ToolActivity(
                id: nil,
                name: "read_file",
                input: "README.md",
                output: "contents",
                status: .complete
            )
        )
        XCTAssertTrue(settled.applyChatResume(SessionResumeResult(
            sessionId: active.id,
            messages: [committed],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
        )))
        XCTAssertEqual(settled.messages.count, 1)
        XCTAssertEqual(settled.messages[0].tool?.status, .complete)
    }

    func testPristineCanvasWithEmptyCatalogStillAttemptsSessionCreate() async {
        // The other half of the no-current-identity boundary: an empty
        // catalog with no current identity keeps the preexisting
        // session.create behavior. The open seam must never fire.
        var requests: [String] = []
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [] },
            openSession: { _, id, _ in
                requests.append(id)
                return SessionResumeResult(sessionId: id, messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)]))
            },
            refreshContext: { _, _ in }
        ))
        installComposerClient(in: harness)
        harness.appState.activeSessionId = nil

        await harness.appState.syncSession()

        XCTAssertTrue(requests.isEmpty, "No conversation exists to resume; the create path is the historical behavior")
        XCTAssertNil(harness.appState.activeSessionId)
        XCTAssertEqual(harness.appState.turnState, .idle)
        // The create path itself ran (and failed on the unconnected test
        // client) — proving the empty-catalog/no-identity boundary really
        // reaches session.create rather than silently doing nothing.
        XCTAssertTrue(
            harness.appState.errorMessage?.hasPrefix("Failed to create session:") == true,
            "Expected the create path's failure, got: \(harness.appState.errorMessage ?? "nil")"
        )
    }

    func testPreserveCurrentRecoveryBuffersStreamEventsForForgottenRuntimeAlias() async {
        // Invariant: while preserve-current recovery awaits session.resume,
        // stream events addressed to any previously confirmed runtime alias
        // stay associated with this reconciliation. The refreshed catalog
        // omitted runtime-a, but the alias set was captured BEFORE the
        // replacement — so the delta is buffered, replayed after the
        // transcript replacement, and neither lost nor erased.
        let openGate = ControlledSuspension()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.session("unrelated"), self.session("stored-a")] },
            openSession: { _, _, _ in
                await openGate.suspend()
                return SessionResumeResult(sessionId: "runtime-a", messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)]))
            },
            refreshContext: { _, _ in }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"), profile: "default")
        harness.appState.sessions = [self.session("stored-a", alternateIDs: ["runtime-a"])]
        harness.appState.activeSessionId = "runtime-a"

        let sync = Task { @MainActor in
            await harness.appState.syncSession()
        }
        await openGate.waitUntilSuspended()
        harness.appState.handleStreamEvent(
            .messageDelta(sessionId: "runtime-a", text: "Live recovery text")
        )
        openGate.resume()
        await sync.value
        // Pump the main actor so the replayed delta's scheduled streaming
        // publish lands before the assertion.
        harness.appState.showSidebar = true
        harness.appState.showSidebar = false

        XCTAssertEqual(
            harness.appState.streamingText, "Live recovery text",
            "An event for a confirmed alias must survive the resume window, not be erased by transcript replacement"
        )
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-a")
        XCTAssertEqual(harness.appState.activeChatScrollSessionIdentity.canonicalSessionID, "stored-a")
    }

    /// Events a resume held keep the turn they named for the replay, so a
    /// turn Voice cancelled stays unheard and the next one is heard (#1696).
    func testResumeReplayKeepsEachHeldEventsTurnForVoice() async {
        let openGate = ControlledSuspension()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.session("unrelated"), self.session("stored-a")] },
            openSession: { _, _, _ in
                await openGate.suspend()
                return SessionResumeResult(sessionId: "runtime-a", messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)]))
            },
            refreshContext: { _, _ in }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"), profile: "default")
        harness.appState.sessions = [self.session("stored-a", alternateIDs: ["runtime-a"])]
        harness.appState.activeSessionId = "runtime-a"
        var events: [VoiceAssistantEvent] = []
        let observer = harness.appState.addVoiceAssistantObserver { events.append($0) }
        defer { harness.appState.removeVoiceAssistantObserver(observer) }
        harness.appState.noteVoiceCancelledTurn(sessionId: "runtime-a", generation: 4)

        let sync = Task { @MainActor in
            await harness.appState.syncSession()
        }
        await openGate.waitUntilSuspended()
        harness.appState.handleStreamEvent(.messageDelta(sessionId: "runtime-a", text: "straggler"), turnGeneration: 4)
        harness.appState.handleStreamEvent(.messageStart(sessionId: "runtime-a"), turnGeneration: 5)
        harness.appState.handleStreamEvent(.messageDelta(sessionId: "runtime-a", text: "answer"), turnGeneration: 5)
        XCTAssertEqual(events, [], "Held while the resume runs")
        openGate.resume()
        await sync.value

        XCTAssertEqual(events, [
            .started(sessionID: "runtime-a"),
            .delta(sessionID: "runtime-a", text: "answer")
        ])
    }

    func testDeduplicatedResumeEventsKeepTheirTurns() {
        let events: [StreamEvent] = [
            .messageDelta(sessionId: "a", text: "one"),
            .messageDelta(sessionId: "a", text: "two"),
            .messageStart(sessionId: "a"),
            .messageDelta(sessionId: "a", text: "three")
        ]
        let kept: [StreamEvent] = [
            .messageDelta(sessionId: "a", text: "o"),
            .messageStart(sessionId: "a"),
            .messageDelta(sessionId: "a", text: "three")
        ]
        XCTAssertEqual(AppState.generations([4, 4, 5, 5], of: events, keptIn: kept), [4, 5, 5])
        XCTAssertEqual(AppState.generations([4], of: events, keptIn: kept), [nil, nil, nil],
                       "Out of step: no turn is claimed")
    }

    func testFailedPreserveCurrentRecoveryKeepsApprovalAnnouncedDuringResume() async {
        // Hermes announces an approval once (`approval.request`) and never
        // re-sends it. When it lands while a preserve-current resume is in
        // flight it is buffered; a resume that then FAILS must not throw it
        // away with the rest of the buffer, or the chat never draws the
        // card while Hermes waits on it (seen on a new chat whose stored id
        // was not saved yet: the resume answered "session not found").
        let openGate = ControlledSuspension()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.session("unrelated"), self.session("stored-a")] },
            openSession: { _, _, _ in
                await openGate.suspend()
                throw URLError(.timedOut)
            },
            refreshContext: { _, _ in }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"), profile: "default")
        harness.appState.sessions = [self.session("stored-a", alternateIDs: ["runtime-a"])]
        harness.appState.activeSessionId = "runtime-a"

        let sync = Task { @MainActor in
            await harness.appState.syncSession()
        }
        await openGate.waitUntilSuspended()
        harness.appState.handleStreamEvent(.approval(sessionId: "runtime-a", activity: ApprovalActivity(
            sessionId: "runtime-a",
            requestId: "req-1",
            command: "chmod 777 /tmp/push-approval-test",
            description: "world/other-writable permissions",
            choices: nil,
            allowPermanent: true,
            smartDenied: false,
            status: .pending,
            choice: nil,
            error: nil
        )))
        openGate.resume()
        await sync.value

        let card = harness.appState.messages.first { $0.approval?.requestId == "req-1" }?.approval
        XCTAssertNotNil(card, "The approval announced during the failed resume must still be drawn")
        XCTAssertEqual(card?.status, .pending)
    }

    func testContradictoryResumeIsRejectedWithoutMutatingSelectedConversation() async {
        // Selected durable stored-a; the resume explicitly says stored-b.
        // The claim is rejected before transcript, identity, navigation, or
        // persistence state is touched.
        var requests: [String] = []
        let existingMessage = ChatMessage(id: "m1", role: .user, content: "Keep me", timestamp: "1")
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.session("unrelated"), self.session("stored-a")] },
            openSession: { _, id, _ in
                requests.append(id)
                return SessionResumeResult(
                    sessionId: "runtime-b",
                    storedSessionId: "stored-b",
                    messages: [ChatMessage(id: "foreign", role: .assistant, content: "Foreign", timestamp: "2")],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"), profile: "default")
        harness.appState.sessions = [self.session("stored-a", alternateIDs: ["runtime-a"])]
        harness.appState.activeSessionId = "runtime-a"
        harness.appState.messages = [existingMessage]
        harness.store.setLastSessionID("stored-a", for: "default")

        await harness.appState.syncSession()

        XCTAssertEqual(requests, ["stored-a"])
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-a", "A contradictory resume must not navigate")
        XCTAssertEqual(harness.appState.messages, [existingMessage], "The selected transcript stays intact")
        XCTAssertEqual(harness.appState.activeChatScrollSessionIdentity.canonicalSessionID, "stored-a")
        XCTAssertEqual(harness.store.lastSessionID(for: "default"), "stored-a", "The resume store keeps the selected durable id")
        XCTAssertEqual(harness.appState.turnState, .idle)
        XCTAssertNotNil(harness.appState.errorMessage, "The rejection is surfaced, not silent")
    }

    func testResumeRuntimeOwnedByAnotherCatalogConversationIsRejected() async {
        // The returned runtime id positively belongs to stored-b in the
        // refreshed catalog: reject the rebind even without an explicit
        // durable claim.
        var requests: [String] = []
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [
                self.session("unrelated"),
                self.session("stored-a"),
                self.session("stored-b", alternateIDs: ["runtime-b"])
            ] },
            openSession: { _, id, _ in
                requests.append(id)
                return SessionResumeResult(sessionId: "runtime-b", messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)]))
            },
            refreshContext: { _, _ in }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"), profile: "default")
        harness.appState.sessions = [self.session("stored-a", alternateIDs: ["runtime-a"])]
        harness.appState.activeSessionId = "runtime-a"
        harness.store.setLastSessionID("stored-a", for: "default")

        await harness.appState.syncSession()

        // Asked beside the list read; only the list can say whose runtime
        // id this is, so the answer waits for it and is refused with its
        // rows (#3849).
        XCTAssertEqual(requests, ["stored-a"])
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-a", "A foreign runtime id must not rebind the selection")
        XCTAssertEqual(harness.appState.messages, [])
        XCTAssertEqual(harness.appState.activeChatScrollSessionIdentity.canonicalSessionID, "stored-a")
        XCTAssertEqual(harness.store.lastSessionID(for: "default"), "stored-a")
    }

    func testLegitimateRuntimeRotationRebindsWithoutNavigation() async {
        // Hermes legitimately rotated stored-a: runtime-old → runtime-new.
        // The rebind updates routing identity; the selected conversation
        // stays stored-a and future addressing uses runtime-new.
        var requests: [String] = []
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.session("unrelated"), self.session("stored-a")] },
            openSession: { _, id, _ in
                requests.append(id)
                return SessionResumeResult(
                    sessionId: id == "stored-a" ? "runtime-new" : id,
                    storedSessionId: id == "stored-a" ? "stored-a" : nil,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"), profile: "default")
        harness.appState.sessions = [self.session("stored-a", alternateIDs: ["runtime-old"])]
        harness.appState.activeSessionId = "runtime-old"
        harness.store.setLastSessionID("stored-a", for: "default")

        await harness.appState.syncSession()

        XCTAssertEqual(requests, ["stored-a"])
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-new", "The runtime routing id follows the rotation")
        XCTAssertEqual(
            harness.appState.activeChatScrollSessionIdentity.canonicalSessionID, "stored-a",
            "Rotation must not look like navigation to another conversation"
        )
        XCTAssertTrue(
            harness.appState.activeChatScrollSessionIdentity.areEquivalent("runtime-old", "runtime-new"),
            "Old and new runtime ids are positively confirmed aliases of the same conversation"
        )
        XCTAssertEqual(harness.store.lastSessionID(for: "default"), "stored-a")
        XCTAssertEqual(harness.appState.turnState, .idle)
        XCTAssertNil(harness.appState.errorMessage)
    }

    func testSideAgentAnswerToTheRotatedRuntimeIDLandsAfterTheResume() async {
        // A /background answer addressed to the old runtime id lands while
        // the resume that rotates it is open. Hermes keeps no copy, so it
        // must show once the boundary closes, though the refreshed catalog
        // no longer lists the old id. One from another conversation doesn't.
        var duringResume: (() -> Void)?
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.session("unrelated"), self.session("stored-a")] },
            openSession: { _, id, _ in
                duringResume?()
                return SessionResumeResult(
                    sessionId: id == "stored-a" ? "runtime-new" : id,
                    storedSessionId: id == "stored-a" ? "stored-a" : nil,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"), profile: "default")
        harness.appState.sessions = [self.session("stored-a", alternateIDs: ["runtime-old"])]
        harness.appState.activeSessionId = "runtime-old"
        harness.store.setLastSessionID("stored-a", for: "default")
        duringResume = {
            duringResume = nil
            harness.appState.handleStreamEvent(.sideAgentComplete(
                sessionId: "runtime-old", kind: .background, taskId: "bg_1", text: "Logs are clean.", question: nil))
            harness.appState.handleStreamEvent(.sideAgentComplete(
                sessionId: "unrelated", kind: .background, taskId: "bg_2", text: "Not this chat.", question: nil))
        }

        await harness.appState.syncSession()

        XCTAssertEqual(harness.appState.activeSessionId, "runtime-new")
        XCTAssertEqual(harness.appState.messages.filter { $0.role == .system }.map(\.content),
                       ["[bg bg_1]\nLogs are clean."])
    }

    func testRuntimeOnlyConversationEstablishesDurableKeyFromResume() async {
        // A runtime-only conversation (no catalog row, no established
        // durable id) whose resume response names its stored key: the key is
        // established as the durable identity — routing adoption, not
        // navigation.
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.session("unrelated")] },
            openSession: { _, id, _ in
                SessionResumeResult(
                    sessionId: id,
                    storedSessionId: "stored-solo",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"), profile: "default")
        harness.appState.activeSessionId = "runtime-solo"

        await harness.appState.syncSession()

        XCTAssertEqual(harness.appState.activeSessionId, "runtime-solo")
        XCTAssertEqual(
            harness.appState.activeChatScrollSessionIdentity.canonicalSessionID, "stored-solo",
            "The response's stored key becomes the durable identity"
        )
        XCTAssertEqual(harness.store.lastSessionID(for: "default"), "stored-solo")
        XCTAssertTrue(
            harness.appState.activeChatScrollSessionIdentity.areEquivalent("runtime-solo", "stored-solo")
        )
        XCTAssertNil(harness.appState.errorMessage)
    }

    func testTargetResumeKeepsBufferedEventsForAliasDroppedFromRefreshedRow() async {
        // The refreshed catalog still contains the selected row (matched via
        // the durable id) but dropped its runtime alias: the target branch
        // must keep the pre-captured alias accepted so in-flight events for
        // it stay buffered and survive the transcript replacement.
        let openGate = ControlledSuspension()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.session("unrelated"), self.session("stored-a")] },
            openSession: { _, _, _ in
                await openGate.suspend()
                return SessionResumeResult(sessionId: "runtime-a", messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)]))
            },
            refreshContext: { _, _ in }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"), profile: "default")
        harness.appState.sessions = [self.session("stored-a", alternateIDs: ["runtime-a"])]
        harness.appState.activeSessionId = "stored-a"

        let sync = Task { @MainActor in
            await harness.appState.syncSession()
        }
        await openGate.waitUntilSuspended()
        harness.appState.handleStreamEvent(
            .messageDelta(sessionId: "runtime-a", text: "Alias survives")
        )
        openGate.resume()
        await sync.value
        harness.appState.showSidebar = true
        harness.appState.showSidebar = false

        XCTAssertEqual(harness.appState.streamingText, "Alias survives")
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-a")
        XCTAssertEqual(harness.appState.activeChatScrollSessionIdentity.canonicalSessionID, "stored-a")
    }

    func testAutomaticReturnRejectionDoesNotScheduleReconnect() async {
        // A rejected identity is deterministic; automatic-return recovery
        // must not treat it as a retryable failure and loop on the same
        // contradiction.
        let scheduler = ControlledReconnectScheduler()
        let harness = makeHarness(
            reconnectScheduler: scheduler.schedule(after:operation:),
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [self.session("stored-a")] },
                openSession: { _, _, _ in
                    SessionResumeResult(
                        sessionId: "runtime-b",
                        storedSessionId: "stored-b",
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"), profile: "default")
        harness.store.setLastSessionID("stored-a", for: "default")

        await harness.appState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(scheduler.scheduledCount, 0, "A contradictory resume is not a reconnect candidate")
        XCTAssertNotNil(harness.appState.errorMessage)
        XCTAssertNil(harness.appState.activeSessionId, "No navigation happened")
    }

    func testAutomaticReturnRetiresDeletedMissingSavedSessionAndOpensNewestFallback() async {
        let scheduler = ControlledReconnectScheduler()
        var requests: [String] = []
        let harness = makeHarness(
            reconnectScheduler: scheduler.schedule(after:operation:),
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in
                    [self.session("stored-newest"), self.session("stored-older")]
                },
                openSession: { _, sessionID, _ in
                    requests.append(sessionID)
                    if sessionID == "stored-deleted" {
                        throw RpcError(code: 4007, message: "Session not found")
                    }
                    return SessionResumeResult(
                        sessionId: sessionID,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        installComposerClient(in: harness)
        harness.store.setLastSessionID("stored-deleted", for: "default")

        await harness.appState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(requests, ["stored-deleted", "stored-newest"])
        XCTAssertEqual(harness.appState.activeSessionId, "stored-newest")
        XCTAssertEqual(harness.store.lastSessionID(for: "default"), "stored-newest")
        XCTAssertEqual(scheduler.scheduledCount, 0)
        XCTAssertNil(harness.appState.errorMessage)
        // A message waiting for the deleted chat goes into the composer on
        // screen instead of that chat's draft (#996).
        let dashboardID = harness.appState.activeDashboardID
        XCTAssertTrue(harness.appState.conversationIsGone(sessionIDs: ["stored-deleted"], dashboardID: dashboardID, profile: "default"))
        XCTAssertFalse(harness.appState.conversationIsGone(sessionIDs: ["stored-newest"], dashboardID: dashboardID, profile: "default"))
        XCTAssertFalse(harness.appState.conversationIsGone(sessionIDs: ["stored-deleted"], dashboardID: dashboardID, profile: "work"))
    }

    func testAutomaticReturnDeletedMissingSavedSessionDoesNotSelectCanonicalBotChat() async {
        let scheduler = ControlledReconnectScheduler()
        var requests: [String] = []
        let harness = makeHarness(
            reconnectScheduler: scheduler.schedule(after:operation:),
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in
                    [
                        self.session("bot-chat-canonical", title: "Bot Chat"),
                        self.session("stored-older-ordinary", title: "My Conversation")
                    ]
                },
                openSession: { _, sessionID, _ in
                    requests.append(sessionID)
                    if sessionID == "stored-deleted" {
                        throw RpcError(code: 4007, message: "Session not found")
                    }
                    return SessionResumeResult(
                        sessionId: sessionID,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        installComposerClient(in: harness)
        harness.store.setLastSessionID("stored-deleted", for: "default")

        await harness.appState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(requests, ["stored-deleted", "stored-older-ordinary"])
        XCTAssertEqual(harness.appState.activeSessionId, "stored-older-ordinary")
        XCTAssertEqual(harness.store.lastSessionID(for: "default"), "stored-older-ordinary")
        XCTAssertEqual(scheduler.scheduledCount, 0)
        XCTAssertNil(harness.appState.errorMessage)
    }

    func testAutomaticReturnKeepsMissingSavedSessionAndRetriesTransientResumeFailure() async {
        let scheduler = ControlledReconnectScheduler()
        var requests: [String] = []
        let harness = makeHarness(
            reconnectScheduler: scheduler.schedule(after:operation:),
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [self.session("stored-fallback")] },
                openSession: { _, sessionID, _ in
                    requests.append(sessionID)
                    throw ControlledLifecycleError.failed
                }
            )
        )
        installComposerClient(in: harness)
        harness.store.setLastSessionID("stored-temporarily-unavailable", for: "default")

        await harness.appState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(requests, ["stored-temporarily-unavailable"])
        XCTAssertEqual(
            harness.store.lastSessionID(for: "default"),
            "stored-temporarily-unavailable"
        )
        XCTAssertEqual(scheduler.scheduledCount, 1)
    }

    func testAutomaticReturnDeletedMissingSavedSessionWithEmptyCatalogFallsBackToCreate() async {
        let scheduler = ControlledReconnectScheduler()
        var requests: [String] = []
        let harness = makeHarness(
            reconnectScheduler: scheduler.schedule(after:operation:),
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [] },
                openSession: { _, sessionID, _ in
                    requests.append(sessionID)
                    throw RpcError(code: 4007, message: "Session not found")
                }
            )
        )
        installComposerClient(in: harness)
        harness.store.setLastSessionID("stored-deleted", for: "default")

        await harness.appState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(requests, ["stored-deleted"])
        XCTAssertNil(harness.store.lastSessionID(for: "default"))
        XCTAssertNil(harness.appState.activeSessionId)
        XCTAssertTrue(
            harness.appState.errorMessage?.hasPrefix("Failed to create session:") == true,
            "The definitive deletion should advance to the ordinary empty-catalog create path"
        )
        XCTAssertEqual(scheduler.scheduledCount, 1, "Only the failed create remains retryable")
    }

    func testAutomaticReturnRetiresASavedKanbanWorker() async {
        // Hermes refuses a Kanban worker for good (4132): the saved target is
        // retired like a deleted chat instead of being retried on every return.
        let scheduler = ControlledReconnectScheduler()
        var requests: [String] = []
        let harness = makeHarness(
            reconnectScheduler: scheduler.schedule(after:operation:),
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [] },
                openSession: { _, sessionID, _ in
                    requests.append(sessionID)
                    throw RpcError(code: 4132, message: "Session worker is a Kanban worker transcript.")
                }
            )
        )
        installComposerClient(in: harness)
        harness.store.setLastSessionID("worker", for: "default")

        await harness.appState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(requests, ["worker"])
        XCTAssertNil(harness.store.lastSessionID(for: "default"))
        XCTAssertEqual(scheduler.scheduledCount, 1, "Only the failed create remains retryable")
    }

    func testAutomaticReturnDoesNotRetryAKanbanWorkerByItsStoredID() async {
        // Hermes refuses a worker under any of its ids, so the stored-id
        // retry a missing runtime id gets would only be refused again.
        var requests: [String] = []
        let row = session("runtime-w", storedID: "stored-w")
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [row] },
                openSession: { _, sessionID, _ in
                    requests.append(sessionID)
                    throw RpcError(code: 4132, message: "Session is a Kanban worker transcript.")
                }
            )
        )
        installComposerClient(in: harness)
        harness.store.setLastSessionID("runtime-w", for: "default")

        await harness.appState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(requests.count, 1, "One refusal is final: \(requests)")
    }

    func testTranscriptRpc4007DoesNotRetireMissingSavedSession() async {
        let scheduler = ControlledReconnectScheduler()
        var requests: [String] = []
        let harness = makeHarness(
            reconnectScheduler: scheduler.schedule(after:operation:),
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [self.session("stored-fallback")] },
                openSession: { _, sessionID, _ in
                    requests.append(sessionID)
                    return SessionResumeResult(
                        sessionId: sessionID,
                        storedSessionId: sessionID,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                persistedTranscript: { _, _, _ in
                    .failed(RpcError(code: 4007, message: "Transcript route failure"))
                }
            )
        )
        installComposerClient(in: harness)
        harness.store.setLastSessionID("stored-still-present", for: "default")

        await harness.appState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(requests, ["stored-still-present"])
        XCTAssertEqual(harness.store.lastSessionID(for: "default"), "stored-still-present")
        XCTAssertNil(harness.appState.activeSessionId)
        XCTAssertEqual(scheduler.scheduledCount, 1)
    }

    func testStaleDeletedSessionFailureCannotRetireSavedSelectionOrOpenFallback() async {
        let gate = ControlledSuspension()
        var requests: [String] = []
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [self.session("stored-fallback")] },
                openSession: { _, sessionID, _ in
                    requests.append(sessionID)
                    await gate.suspend()
                    throw RpcError(code: 4007, message: "Session not found")
                }
            )
        )
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        harness.store.setLastSessionID("stored-deleted", for: "default")
        let automaticWork = harness.appState.beginAutomaticChatResumeWork()

        let synchronization = Task { @MainActor in
            await harness.appState.syncSession(
                purpose: .automaticReturn,
                using: nil,
                automaticWorkToken: automaticWork
            )
        }
        await gate.waitUntilSuspended()
        harness.appState.cancelChatResumeRestoration()
        gate.resume()
        await synchronization.value

        XCTAssertEqual(requests, ["stored-deleted"])
        XCTAssertEqual(harness.store.lastSessionID(for: "default"), "stored-deleted")
        XCTAssertNil(harness.appState.activeSessionId)
    }

    func testDeletedActiveSessionIsNotResurrectedByPreserveCurrentRecovery() async {
        // Explicit destructive navigation cleared the active identity
        // (clearActiveSessionIfNeeded semantics). Preserve-current recovery
        // has nothing to resurrect: it selects the newest remaining chat and
        // never revisits the deleted conversation.
        var requests: [String] = []
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.session("stored-remaining")] },
            openSession: { _, id, _ in
                requests.append(id)
                return SessionResumeResult(sessionId: id, messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)]))
            },
            refreshContext: { _, _ in }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"), profile: "default")
        harness.appState.sessions = [self.session("stored-remaining")]
        harness.appState.activeSessionId = nil
        harness.store.setLastSessionID("stored-deleted", for: "default")

        await harness.appState.syncSession()

        XCTAssertEqual(requests, ["stored-remaining"], "The deleted conversation is not resurrected")
        XCTAssertFalse(requests.contains("stored-deleted"))
        XCTAssertEqual(harness.appState.activeSessionId, "stored-remaining")
    }

    func testRuntimeToDurableEstablishmentMigratesScrollPersistence() async {
        // A runtime-only conversation's first durable-establishing resume
        // moves the canonical key from runtime-solo to stored-solo. The
        // stored-solo id has NO catalog row yet — the persistence migration
        // must still happen, because the admitted durable id is positive
        // identity evidence and the store's lookup is exact-keyed.
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.session("unrelated")] },
            openSession: { _, id, _ in
                SessionResumeResult(sessionId: id, storedSessionId: "stored-solo", messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)]))
            },
            refreshContext: { _, _ in }
        ))
        installComposerClient(in: harness)
        let soloKey = ChatScrollSessionKey(profile: "default", sessionID: "runtime-solo")
        let soloSnapshot = ChatScrollSnapshot(anchorMessageID: "anchor-solo", followsLatest: false)
        harness.coordinator.recordViewport(soloSnapshot, for: soloKey)
        let otherKey = ChatScrollSessionKey(profile: "default", sessionID: "stored-other")
        let otherSnapshot = ChatScrollSnapshot(anchorMessageID: "anchor-other", followsLatest: false)
        harness.coordinator.recordViewport(otherSnapshot, for: otherKey)
        harness.coordinator.flush()

        harness.appState.activeSessionId = "runtime-solo"
        await harness.appState.syncSession()

        XCTAssertEqual(harness.appState.activeChatScrollSessionIdentity.canonicalSessionID, "stored-solo")
        XCTAssertEqual(
            harness.store.snapshot(for: ChatScrollSessionKey(profile: "default", sessionID: "stored-solo")),
            soloSnapshot,
            "The runtime-keyed viewport snapshot follows the established durable key"
        )
        XCTAssertNil(harness.store.snapshot(for: soloKey), "The old runtime key entry is migrated, not copied")
        XCTAssertEqual(harness.store.lastSessionID(for: "default"), "stored-solo")
        XCTAssertEqual(harness.store.snapshot(for: otherKey), otherSnapshot, "Unrelated session persistence is untouched")
    }

    func testRuntimeToDurableEstablishmentMigratesScrollPersistenceThroughRotation() async {
        // Same establishment, with the runtime id rotating at the same time:
        // runtime-solo → runtime-new while stored-solo is established. The
        // previously selected runtime key is positive evidence (accepted
        // alias), so its persistence migrates to the new durable key.
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.session("unrelated")] },
            openSession: { _, id, _ in
                SessionResumeResult(
                    sessionId: id == "runtime-solo" ? "runtime-new" : id,
                    storedSessionId: id == "runtime-solo" ? "stored-solo" : nil,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in }
        ))
        installComposerClient(in: harness)
        let soloKey = ChatScrollSessionKey(profile: "default", sessionID: "runtime-solo")
        let soloSnapshot = ChatScrollSnapshot(anchorMessageID: "anchor-solo", followsLatest: false)
        harness.coordinator.recordViewport(soloSnapshot, for: soloKey)
        harness.coordinator.flush()

        harness.appState.activeSessionId = "runtime-solo"
        await harness.appState.syncSession()

        XCTAssertEqual(harness.appState.activeSessionId, "runtime-new", "The runtime id follows the rotation")
        XCTAssertEqual(harness.appState.activeChatScrollSessionIdentity.canonicalSessionID, "stored-solo")
        XCTAssertTrue(
            harness.appState.activeChatScrollSessionIdentity.areEquivalent("runtime-solo", "stored-solo")
        )
        XCTAssertEqual(
            harness.store.snapshot(for: ChatScrollSessionKey(profile: "default", sessionID: "stored-solo")),
            soloSnapshot,
            "The pre-rotation runtime-keyed snapshot is available under the durable key"
        )
        XCTAssertNil(harness.store.snapshot(for: soloKey))
        XCTAssertEqual(harness.store.lastSessionID(for: "default"), "stored-solo")
    }

    func testComposerExactSessionIDMatchStillRequiresDurableIdentity() async {
        // Exact routing-string equality cannot bypass the durable fence: the
        // catalog can re-attribute the same runtime string to a different
        // conversation (discovery state), and a context captured before that
        // must not keep sending rights into the re-attributed conversation.
        var sends: [String] = []
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.session("stored-b", alternateIDs: ["shared-runtime"])] },
            openSession: { _, _, _ in
                SessionResumeResult(sessionId: "shared-runtime", messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)]))
            },
            refreshContext: { _, _ in },
            sendPrompt: { _, id, _ in sends.append(id); return .accepted }
        ))
        installComposerClient(in: harness)
        harness.appState.sessions = [self.session("stored-a", alternateIDs: ["shared-runtime"])]
        harness.appState.activeSessionId = "shared-runtime"
        let staleContext = harness.appState.composerSubmissionContext()

        // Discovery re-attribution: the refreshed catalog resolves the
        // shared runtime id under stored-b. The resume identity gate admits
        // it (the runtime string is a confirmed alias), so only the durable
        // fence can tell the captured context apart.
        await harness.appState.syncSession()
        XCTAssertEqual(
            harness.appState.activeChatScrollSessionIdentity.canonicalSessionID, "stored-b",
            "Setup: the catalog re-attribution took effect"
        )

        let staleSubmitted = await harness.appState.submitComposer(text: "Stale", context: staleContext)

        XCTAssertFalse(
            staleSubmitted,
            "Exact-ID equality with a re-attributed durable identity must be rejected"
        )
        XCTAssertTrue(sends.isEmpty, "The stale context must not reach the gateway")

        let freshContext = harness.appState.composerSubmissionContext()
        let freshSubmitted = await harness.appState.submitComposer(text: "Fresh", context: freshContext)

        XCTAssertTrue(freshSubmitted, "A fresh context on the re-attributed conversation sends normally")
        XCTAssertEqual(sends, ["shared-runtime"])
    }

    func testComposerExactMatchSurvivesRowLessDurableEstablishment() async {
        // Catalog silence is not separation: a context captured on a
        // runtime-only conversation (durable falls back to the runtime
        // string) stays owned across the first durable-establishing resume —
        // the new durable key has no catalog row yet, so there is no
        // positive re-attribution evidence to fail the fence on.
        var sends: [String] = []
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.session("unrelated")] },
            openSession: { _, id, _ in
                SessionResumeResult(sessionId: id, storedSessionId: "stored-solo", messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)]))
            },
            refreshContext: { _, _ in },
            sendPrompt: { _, id, _ in sends.append(id); return .accepted }
        ))
        installComposerClient(in: harness)
        harness.appState.activeSessionId = "runtime-solo"
        let context = harness.appState.composerSubmissionContext()

        await harness.appState.syncSession()
        XCTAssertEqual(harness.appState.activeChatScrollSessionIdentity.canonicalSessionID, "stored-solo")

        let submitted = await harness.appState.submitComposer(text: "Established", context: context)

        XCTAssertTrue(submitted, "A row-less durable establishment must not orphan an owned submission")
        XCTAssertEqual(sends, ["runtime-solo"])
    }

    func testSupersededBranchWaitingForTitleCannotMutateNewerSession() async {
        let titleGate = ControlledSuspension()
        let newerMessages = [
            ChatMessage(id: "newer", role: .assistant, content: "Newer session", timestamp: "3")
        ]
        let staleCatalog = session("stale-catalog")
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [staleCatalog] },
                openSession: { _, sessionID, _ in
                    SessionResumeResult(
                        sessionId: sessionID,
                        messages: newerMessages,
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                },
                branchSession: { _, _, _, _, _ in
                    (sessionId: "branch-runtime", storedSessionId: "branch-stored", profile: "default")
                },
                setSessionTitle: { _, _, _ in
                    await titleGate.suspend()
                },
                refreshContext: { _, _ in }
            )
        )
        let parent = session("stored-a")
        let newer = session("stored-c")
        let newerKey = ChatScrollSessionKey(profile: "default", sessionID: newer.id)
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        harness.appState.sessions = [parent, newer]
        harness.appState.activeSessionId = parent.id
        harness.appState.messages = [
            ChatMessage(id: "user", role: .user, content: "Question", timestamp: "1"),
            ChatMessage(id: "assistant", role: .assistant, content: "Answer", timestamp: "2")
        ]

        let branch = Task { @MainActor in
            await harness.appState.branchFromAssistantMessage("assistant")
        }
        await titleGate.waitUntilSuspended()

        let openedNewer = await harness.appState.openSession(newer.id)
        XCTAssertTrue(openedNewer)
        harness.appState.chatViewportLayoutDidSettle(
            sessionKey: newerKey,
            transitionGeneration: harness.appState.chatViewportTransitionGeneration,
            transcriptRevision: harness.appState.chatTranscriptRevision,
            renderRevision: 1,
            receivedScopedPreference: true
        )

        titleGate.resume()
        await branch.value

        XCTAssertEqual(harness.appState.activeSessionId, newer.id)
        XCTAssertEqual(harness.appState.activeSessionTitle, newer.title)
        XCTAssertEqual(harness.appState.messages, newerMessages)
        XCTAssertEqual(harness.appState.sessions.map(\.id), [parent.id, newer.id])
        XCTAssertFalse(harness.appState.activeChatScrollSessionIdentity.isReconciling)

        harness.appState.recordChatViewport(.latest, for: newerKey)
        harness.appState.flushChatResumeViewport()
        XCTAssertEqual(harness.store.snapshot(for: newerKey), .latest)
    }

    func testOpeningAKanbanWorkerPointsAtTheBoard() async {
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                openSession: { _, _, _ in
                    throw RpcError(code: 4132, message: "Session worker is a Kanban worker transcript.")
                },
                refreshContext: { _, _ in }
            )
        )
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"), profile: "default")
        harness.appState.isConnected = true
        harness.appState.sessions = [session("worker")]

        _ = await harness.appState.openSession("worker")

        XCTAssertEqual(
            harness.appState.errorMessage,
            "This chat is a Kanban task's worker, so only the board can run it. Open the task on the Kanban board and check its Worker Log."
        )
    }

    /// A question's tap that lands on a chat Hermes didn't resume this time
    /// ("session not found") left it on "Opening conversation…" beside the
    /// error, and tapping the question again only took the error down: the
    /// chat counted as open. The line goes with the failure, and the tap
    /// opens the chat again.
    func testATapOnTheChatWhoseOpenFailedOpensItAgain() async {
        final class Resumes { var count = 0 }
        let resumes = Resumes()
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [] },
                openSession: { _, sessionID, _ in
                    resumes.count += 1
                    if resumes.count == 1 { throw RpcError(code: 4001, message: "session not found") }
                    return SessionResumeResult(
                        sessionId: sessionID,
                        messages: [ChatMessage(id: "m1", role: .assistant, content: "Which branch?", timestamp: "1")],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        let appState = harness.appState
        appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"), profile: "default")
        appState.isConnected = true
        appState.sessions = [session("chat-a")]

        _ = await appState.openSession("chat-a")
        XCTAssertEqual(appState.activeSessionId, "chat-a")
        XCTAssertTrue(appState.openChatOpenFailed, "its open failed")
        XCTAssertTrue(appState.isOpenChat(NeedsYouItem(waitID: "w1", profile: "default", kind: .question, sessionIDs: ["chat-a"])))
        let model = TranscriptModel.Input(chatIsOpening: appState.liveChatIsOnItsWay, chatOpenFailed: appState.openChatOpenFailed)
        var transcript = TranscriptModel()
        _ = transcript.update(model, targets: [], disclosure: ChatRowDisclosure())
        XCTAssertTrue(transcript.rows.isEmpty, "no Opening conversation… beside the error, nor the welcome")

        appState.openNeedsYou(NeedsYouItem(waitID: "w1", profile: "default", kind: .question, sessionIDs: ["chat-a"]))
        let deadline = Date().addingTimeInterval(5)
        while appState.messages.isEmpty, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(resumes.count, 2, "the tap opened it again")
        XCTAssertEqual(appState.messages.map(\.id), ["m1"])
        XCTAssertFalse(appState.openChatOpenFailed)
    }

    func testAChatSyncErrorWaitsBehindAnOpenRoom() async {
        // A room's banner shows the shared error: the chat under it failing
        // to sync (a return to the app) must not read as the room failing
        // (#1459). The error shows once the room closes back to the chat.
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [] },
            openSession: { _, _, _ in throw URLError(.badServerResponse) },
            refreshContext: { _, _ in }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"), profile: "default")
        harness.appState.activeSessionId = "selected"
        harness.appState.setActiveRoomSurfaceForTesting(AppState.GroupRoomSurface(
            dashboardID: UUID(),
            room: GroupRoom(roomID: "room-1", name: "Planning", members: [], authorityGatewayID: "gw-a",
                            authorityEpoch: 1, revision: 1, createdAt: 0, updatedAt: 0,
                            disbandedAt: nil, latestSeq: 0)
        ))

        await harness.appState.syncSession()

        XCTAssertNil(harness.appState.errorMessage, "The room shows only its own errors")
        harness.appState.closeGroupRoom()
        XCTAssertTrue(
            harness.appState.errorMessage?.hasPrefix("Failed to restore this conversation:") == true,
            "Back on the chat, its error shows: \(String(describing: harness.appState.errorMessage))"
        )
    }

    func testNewChatThatFailsKeepsTheOpenChatsTitle() async {
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                openSession: { _, sessionID, _ in
                    SessionResumeResult(
                        sessionId: sessionID,
                        messages: [ChatMessage(id: "m1", role: .assistant, content: "Earlier", timestamp: "1")],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        // A client whose socket never opened: creating a chat fails.
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.connection = connection
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.isConnected = true
        harness.appState.sessions = [session("open-chat", title: "Trip plans")]
        _ = await harness.appState.openSession("open-chat")
        XCTAssertEqual(harness.appState.activeSessionTitle, "Trip plans")

        await harness.appState.createNewSession()

        XCTAssertEqual(harness.appState.activeSessionId, "open-chat")
        XCTAssertEqual(harness.appState.activeSessionTitle, "Trip plans", "The chat still open keeps its own title")
        XCTAssertNotNil(harness.appState.errorMessage)
    }

    func testOpeningAListedChatNamesItBeforeTheOpenRuns() async {
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                openSession: { _, sessionID, _ in
                    SessionResumeResult(
                        sessionId: sessionID,
                        messages: [ChatMessage(id: "m1", role: .assistant, content: "Earlier", timestamp: "1")],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.connection = connection
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.isConnected = true
        harness.appState.sessions = [
            session("open-chat", title: "Trip plans"),
            session("next-chat", title: "Chesapeake Virginia restaurant recommendations"),
        ]
        _ = await harness.appState.openSession("open-chat")
        XCTAssertEqual(harness.appState.activeSessionTitle, "Trip plans")

        // The header sizes its title as the tap pushes the chat, before the
        // open's task runs: the title is the tapped chat's by then.
        let task = harness.appState.requestOpenSession("next-chat")
        XCTAssertEqual(harness.appState.activeSessionTitle, "Chesapeake Virginia restaurant recommendations")

        // A chat the list doesn't have keeps the open one's title until its
        // open names it.
        task.cancel()
        _ = harness.appState.requestOpenSession("unlisted-chat")
        XCTAssertEqual(harness.appState.activeSessionTitle, "Chesapeake Virginia restaurant recommendations")

        // A saved row opens by its stored id.
        harness.appState.sessions.append(session("runtime-3", title: "Garden plans", storedID: "stored-3"))
        _ = harness.appState.requestOpenSession("stored-3")
        XCTAssertEqual(harness.appState.activeSessionTitle, "Garden plans")

        // Without a client the open stops before it switches chats: the
        // chat on screen keeps its title.
        harness.appState.client = nil
        _ = harness.appState.requestOpenSession("open-chat")
        XCTAssertEqual(harness.appState.activeSessionTitle, "Garden plans")
    }

    func testRapidExplicitSessionSwitchingSettlesTheLatestSession() async {
        let sessionIDs = (1...8).map { "stored-\($0)" }
        let gates = SessionOpenGates(sessionIDs: sessionIDs)
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                openSession: { _, sessionID, _ in
                    await gates.suspend(sessionID)
                    return SessionResumeResult(
                        sessionId: sessionID,
                        messages: [ChatMessage(
                            id: "message-\(sessionID)",
                            role: .assistant,
                            content: sessionID,
                            timestamp: sessionID
                        )],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.connection = connection
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.sessions = sessionIDs.map { session($0) }
        harness.appState.activeSessionId = sessionIDs[0]

        let tasks = sessionIDs.dropFirst().map { sessionID in
            Task { @MainActor in
                await harness.appState.openSession(sessionID)
            }
        }
        for sessionID in sessionIDs.dropFirst() {
            await gates.waitUntilSuspended(sessionID)
        }

        for sessionID in sessionIDs.dropFirst().reversed() {
            gates.resume(sessionID)
        }
        for task in tasks {
            _ = await task.value
        }

        XCTAssertEqual(harness.appState.activeSessionId, sessionIDs.last)
        XCTAssertEqual(harness.appState.messages.map(\.content), [sessionIDs.last ?? ""])
        XCTAssertEqual(harness.appState.turnState, .idle)
        XCTAssertFalse(harness.appState.activeChatScrollSessionIdentity.isReconciling)
    }

    /// #446: the open id is a runtime id Hermes can reap. Refresh resumes
    /// the chat's stored id, which Hermes always accepts, instead of the
    /// runtime id it no longer knows ("session not found").
    func testRefreshResumesStoredIDInsteadOfOpenRuntimeID() async {
        var requests: [String] = []
        let row = session("runtime-old", storedID: "stored-a")
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [row] },
                openSession: { _, sessionID, _ in
                    requests.append(sessionID)
                    if sessionID == "runtime-old" {
                        throw RpcError(code: 4007, message: "session not found")
                    }
                    return SessionResumeResult(
                        sessionId: "runtime-new",
                        storedSessionId: sessionID,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        installComposerClient(in: harness)
        harness.appState.sessions = [row]
        harness.appState.activeSessionId = "runtime-old"

        await harness.appState.refreshActiveSession()

        XCTAssertEqual(requests, ["stored-a"])
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-new")
        XCTAssertEqual(harness.appState.turnState, .idle)
        XCTAssertNil(harness.appState.errorMessage)
    }

    /// A refresh asked while a reconnect is under way (the live work dock's
    /// HTTP read on a return, before the new socket is open) leaves the read
    /// to the reconnect's sync: sent now, it failed "not connected" on the
    /// socket that died while Conduit was away (notifier issue 1054).
    func testARefreshDuringAReconnectLeavesTheReadToTheReconnect() async {
        var requests: [String] = []
        let row = session("runtime-a", storedID: "stored-a")
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [row] },
                openSession: { _, sessionID, _ in
                    requests.append(sessionID)
                    return SessionResumeResult(
                        sessionId: "runtime-b",
                        storedSessionId: sessionID,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        installComposerClient(in: harness)
        harness.appState.sessions = [row]
        harness.appState.activeSessionId = "runtime-a"
        harness.appState.isConnecting = true

        await harness.appState.refreshActiveSession()

        XCTAssertEqual(requests, [], "the reconnect's sync reads the chat once its socket is open")
        XCTAssertNil(harness.appState.chatSyncErrorMessage, "no restore error over the chat")
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-a")

        // With no reconnect under way, a refresh still reads it.
        harness.appState.isConnecting = false
        await harness.appState.refreshActiveSession()
        XCTAssertEqual(requests, ["stored-a"])
    }

    /// A reopened chat's runtime id may be in neither the list nor the
    /// scroll identity; the stored id its resume recorded still routes the
    /// refresh.
    func testRefreshResumesRecordedStoredIDForUnlistedRuntime() async {
        var requests: [String] = []
        let index = ConversationIdentityIndex()
        _ = index.recordAuthoritative(
            runtimeID: "runtime-old",
            durableID: "stored-a",
            profile: "default",
            source: .resume
        )
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [] },
                openSession: { _, sessionID, _ in
                    requests.append(sessionID)
                    if sessionID == "runtime-old" {
                        throw RpcError(code: 4007, message: "session not found")
                    }
                    return SessionResumeResult(
                        sessionId: "runtime-new",
                        storedSessionId: sessionID,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in }
            ),
            conversationIdentityIndex: index
        )
        installComposerClient(in: harness)
        harness.appState.activeSessionId = "runtime-old"

        await harness.appState.refreshActiveSession()

        XCTAssertEqual(requests, ["stored-a"])
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-new")
        XCTAssertEqual(harness.appState.turnState, .idle)
        XCTAssertNil(harness.appState.errorMessage)
    }

    /// #446: the chat title's touch-and-hold menu acts on the open chat's
    /// row even after a reopen gave the chat a runtime id the row doesn't
    /// name, and carries that id so rename and delete reach the open chat.
    func testActiveChatSessionSummaryFindsRowForReopenedRuntime() {
        let index = ConversationIdentityIndex()
        _ = index.recordAuthoritative(
            runtimeID: "runtime-new",
            durableID: "stored-a",
            profile: "default",
            source: .resume
        )
        let harness = makeHarness(conversationIdentityIndex: index)
        harness.appState.sessions = [session("stored-a"), session("stored-b")]

        harness.appState.activeSessionId = "runtime-new"
        let summary = harness.appState.activeChatSessionSummary
        XCTAssertEqual(summary?.id, "stored-a")
        XCTAssertEqual(summary?.alternateIds, ["runtime-new"])

        harness.appState.activeSessionId = "stored-b"
        XCTAssertEqual(harness.appState.activeChatSessionSummary?.id, "stored-b")
        XCTAssertEqual(harness.appState.activeChatSessionSummary?.alternateIds, [])

        harness.appState.activeSessionId = "unsaved-new-chat"
        XCTAssertNil(harness.appState.activeChatSessionSummary)

        // An alternate id two rows share names neither chat: the menu's
        // rename, archive and delete must not guess.
        harness.appState.sessions = [
            session("stored-c", alternateIDs: ["runtime-shared"]),
            session("stored-d", alternateIDs: ["runtime-shared"])
        ]
        harness.appState.activeSessionId = "runtime-shared"
        XCTAssertNil(harness.appState.activeChatSessionSummary)

        harness.appState.sessions = [session("stored-c", alternateIDs: ["runtime-shared"])]
        XCTAssertEqual(harness.appState.activeChatSessionSummary?.id, "stored-c")

        // Two rows match the chat's own ids (one by the open id, one by its
        // recorded stored id): the recorded stored id decides, never order.
        harness.appState.sessions = [session("runtime-new"), session("stored-a")]
        harness.appState.activeSessionId = "runtime-new"
        XCTAssertEqual(harness.appState.activeChatSessionSummary?.id, "stored-a")

        // With no recorded stored id, two own-id matches name neither chat
        // (a row without a stored id must not win by nil matching nil).
        harness.appState.sessions = [
            session("runtime-r", storedID: "stored-s"),
            session("stored-s")
        ]
        harness.appState.activeSessionId = "runtime-r"
        XCTAssertNil(harness.appState.activeChatSessionSummary)
    }

    /// #512: an open cron run gets the title menu too. Its row lives in the
    /// Cron list, not the chats, and is found under a reopened runtime id.
    func testActiveChatSessionSummaryFindsCronRunRow() {
        let index = ConversationIdentityIndex()
        _ = index.recordAuthoritative(
            runtimeID: "runtime-cron",
            durableID: "cron-run-a",
            profile: "default",
            source: .resume
        )
        let harness = makeHarness(conversationIdentityIndex: index)
        harness.appState.sessions = [session("stored-a")]
        harness.appState.cronSessions = [
            session("cron-run-a", source: .cron),
            session("cron-run-other", profile: "work", source: .cron)
        ]

        harness.appState.activeSessionId = "cron-run-a"
        XCTAssertEqual(harness.appState.activeChatSessionSummary?.id, "cron-run-a")
        XCTAssertEqual(harness.appState.activeChatSessionSummary?.source, .cron)

        harness.appState.activeSessionId = "runtime-cron"
        XCTAssertEqual(harness.appState.activeChatSessionSummary?.id, "cron-run-a")
        XCTAssertEqual(harness.appState.activeChatSessionSummary?.alternateIds, ["runtime-cron"])

        // Another profile's run is not this chat's row.
        harness.appState.activeSessionId = "cron-run-other"
        XCTAssertNil(harness.appState.activeChatSessionSummary)

        // The row and the profile's runs are kept between reads, and still
        // follow every change to the runs.
        harness.appState.activeSessionId = "cron-run-a"
        XCTAssertEqual(harness.appState.activeProfileCronSessions.map(\.id), ["cron-run-a"])
        harness.appState.cronSessions[0].title = "Renamed run"
        XCTAssertEqual(harness.appState.activeChatSessionSummary?.title, "Renamed run")
        XCTAssertEqual(harness.appState.activeProfileCronSessions.map(\.title), ["Renamed run"])
        harness.appState.cronSessions.append(session("cron-run-b", source: .cron))
        XCTAssertEqual(harness.appState.activeProfileCronSessions.map(\.id), ["cron-run-a", "cron-run-b"])
        XCTAssertEqual(harness.appState.chatOwnSessionIDsForTesting("cron-run-b"), ["cron-run-b"])
        harness.appState.cronSessions = []
        XCTAssertNil(harness.appState.activeChatSessionSummary)
        XCTAssertEqual(harness.appState.activeProfileCronSessions, [])

        // A stored id recorded after the first read still counts: the chat
        // then names both rows, and the recorded id picks one.
        harness.appState.sessions = [session("runtime-late"), session("stored-late")]
        harness.appState.activeSessionId = "runtime-late"
        XCTAssertEqual(harness.appState.activeChatSessionSummary?.id, "runtime-late")
        _ = index.recordAuthoritative(
            runtimeID: "runtime-late",
            durableID: "stored-late",
            profile: "default",
            source: .resume
        )
        XCTAssertEqual(harness.appState.activeChatSessionSummary?.id, "stored-late")
    }

    func testResumeDedupNormalizesPersistedBoundaryBeforeReplayingBufferedDelta() async {
        let openGate = ControlledSuspension()
        let active = session("stored-a")
        let persistedText = "Let me find the transcript."
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [active] },
                openSession: { _, sessionID, _ in
                    await openGate.suspend()
                    return SessionResumeResult(
                        sessionId: sessionID,
                        messages: [
                            ChatMessage(
                                id: "persisted-assistant",
                                role: .assistant,
                                content: persistedText,
                                timestamp: "1"
                            )
                        ],
                        snapshot: SessionRuntimeSnapshot(
                            object: [:],
                            inflight: .object([
                                "assistant": .string("\(persistedText) I found it.")
                            ])
                        )
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        installComposerClient(in: harness)
        harness.appState.sessions = [active]
        harness.appState.activeSessionId = active.id
        harness.appState.messages = [
            ChatMessage(
                id: "persisted-assistant",
                role: .assistant,
                content: persistedText,
                timestamp: "1"
            )
        ]
        harness.appState.handleStreamEvent(
            .messageDelta(sessionId: active.id, text: persistedText)
        )

        let refresh = Task { @MainActor in
            await harness.appState.refreshActiveSession()
        }
        await openGate.waitUntilSuspended()
        harness.appState.handleStreamEvent(
            .messageDelta(sessionId: active.id, text: " I found it.")
        )
        openGate.resume()
        await refresh.value

        // Force the authoritative streaming buffer into the published test
        // projection so a wrongly replayed buffered delta is observable.
        harness.appState.showSidebar = true
        harness.appState.showSidebar = false
        XCTAssertEqual(harness.appState.streamingText, "I found it.")
    }

    func testResumeDedupPreservesNoMarkerCollisionWithoutBoundaryText() async {
        let openGate = ControlledSuspension()
        let active = session("stored-a")
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [active] },
                openSession: { _, sessionID, _ in
                    await openGate.suspend()
                    return SessionResumeResult(
                        sessionId: sessionID,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(
                            object: [:],
                            inflight: .object([
                                "assistant": .string("xyz")
                            ])
                        )
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        installComposerClient(in: harness)
        harness.appState.sessions = [active]
        harness.appState.activeSessionId = active.id

        let refresh = Task { @MainActor in
            await harness.appState.refreshActiveSession()
        }
        await openGate.waitUntilSuspended()
        harness.appState.handleStreamEvent(
            .messageDelta(sessionId: active.id, text: "xyz more")
        )
        openGate.resume()
        await refresh.value

        harness.appState.showSidebar = true
        harness.appState.showSidebar = false
        XCTAssertEqual(harness.appState.streamingText, "xyzxyz more")
    }

    func testResumeDedupHandlesBoundaryLagWithInterleavedToolEvent() async {
        let openGate = ControlledSuspension()
        let active = session("stored-a")
        let persistedText = "The quick brown"
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [active] },
                openSession: { _, sessionID, _ in
                    await openGate.suspend()
                    return SessionResumeResult(
                        sessionId: sessionID,
                        messages: [
                            ChatMessage(
                                id: "persisted-assistant",
                                role: .assistant,
                                content: persistedText,
                                timestamp: "1"
                            )
                        ],
                        snapshot: SessionRuntimeSnapshot(
                            object: [:],
                            inflight: .object([
                                "assistant": .string("The quick brown fox")
                            ])
                        )
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        installComposerClient(in: harness)
        harness.appState.sessions = [active]
        harness.appState.activeSessionId = active.id
        harness.appState.messages = [
            ChatMessage(
                id: "persisted-assistant",
                role: .assistant,
                content: persistedText,
                timestamp: "1"
            )
        ]
        harness.appState.handleStreamEvent(
            .messageDelta(sessionId: active.id, text: "The quick")
        )

        let refresh = Task { @MainActor in
            await harness.appState.refreshActiveSession()
        }
        await openGate.waitUntilSuspended()
        harness.appState.handleStreamEvent(
            .messageDelta(sessionId: active.id, text: " brown fox jumps")
        )
        harness.appState.handleStreamEvent(
            .toolStart(sessionId: active.id, toolName: "Bash", toolInput: "ls", toolID: "buffered-tool")
        )
        harness.appState.handleStreamEvent(
            .messageDelta(sessionId: active.id, text: " now")
        )
        openGate.resume()
        await refresh.value

        harness.appState.showSidebar = true
        harness.appState.showSidebar = false
        let partials = harness.appState.messages.filter { $0.role == .partial }
        let toolIndex = harness.appState.messages.firstIndex { $0.role == .tool }
        let partialIndex = harness.appState.messages.firstIndex { $0.role == .partial }
        XCTAssertEqual(partials.map(\.content), ["fox jumps"])
        XCTAssertEqual(toolIndex, partialIndex.map { $0 + 1 })
        XCTAssertEqual(harness.appState.streamingText, " now")
    }

    func testResumeDedupDropsSuffixAlignedGapAfterTranscriptAdvances() async {
        let openGate = ControlledSuspension()
        let active = session("stored-a")
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [active] },
                openSession: { _, sessionID, _ in
                    await openGate.suspend()
                    return SessionResumeResult(
                        sessionId: sessionID,
                        messages: [
                            ChatMessage(
                                id: "persisted-assistant",
                                role: .assistant,
                                content: "AB",
                                timestamp: "1"
                            )
                        ],
                        snapshot: SessionRuntimeSnapshot(
                            object: [:],
                            inflight: .object([
                                "assistant": .string("ABC")
                            ])
                        )
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        installComposerClient(in: harness)
        harness.appState.sessions = [active]
        harness.appState.activeSessionId = active.id
        harness.appState.handleStreamEvent(
            .messageDelta(sessionId: active.id, text: "A")
        )

        let refresh = Task { @MainActor in
            await harness.appState.refreshActiveSession()
        }
        await openGate.waitUntilSuspended()
        harness.appState.handleStreamEvent(
            .messageDelta(sessionId: active.id, text: "C")
        )
        openGate.resume()
        await refresh.value

        harness.appState.showSidebar = true
        harness.appState.showSidebar = false
        XCTAssertEqual(harness.appState.streamingText, "C")
    }

    func testResumeDedupKeepsOnlyNewTextWhenBufferedWindowStraddlesCoverage() async {
        let openGate = ControlledSuspension()
        let active = session("stored-a")
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [active] },
                openSession: { _, sessionID, _ in
                    await openGate.suspend()
                    return SessionResumeResult(
                        sessionId: sessionID,
                        messages: [
                            ChatMessage(
                                id: "persisted-assistant",
                                role: .assistant,
                                content: "AB",
                                timestamp: "1"
                            )
                        ],
                        snapshot: SessionRuntimeSnapshot(
                            object: [:],
                            inflight: .object([
                                "assistant": .string("ABCD")
                            ])
                        )
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        installComposerClient(in: harness)
        harness.appState.sessions = [active]
        harness.appState.activeSessionId = active.id
        harness.appState.handleStreamEvent(
            .toolStart(sessionId: active.id, toolName: "Bash", toolInput: "ls")
        )
        let olderToolID = harness.appState.messages.last?.id
        harness.appState.handleStreamEvent(
            .messageDelta(sessionId: active.id, text: "A")
        )

        let refresh = Task { @MainActor in
            await harness.appState.refreshActiveSession()
        }
        await openGate.waitUntilSuspended()
        harness.appState.handleStreamEvent(
            .messageDelta(sessionId: active.id, text: "CDE")
        )
        harness.appState.handleStreamEvent(
            .toolStart(sessionId: active.id, toolName: "Bash", toolInput: "ls", toolID: "buffered-tool")
        )
        openGate.resume()
        await refresh.value

        harness.appState.showSidebar = true
        harness.appState.showSidebar = false
        let partials = harness.appState.messages.filter { $0.role == .partial }
        let olderToolIndex = harness.appState.messages.firstIndex { $0.id == olderToolID }
        let replayedToolIndex = harness.appState.messages.firstIndex { $0.tool?.id == "buffered-tool" }
        guard let replayedToolIndex else {
            XCTFail("Expected the replayed tool card")
            return
        }
        let partialIndex = harness.appState.messages.firstIndex { $0.role == .partial }
        XCTAssertEqual(partials.map(\.content), ["CDE"])
        XCTAssertEqual(harness.appState.messages.filter { $0.role == .tool }.count, 2)
        XCTAssertEqual(harness.appState.messages[replayedToolIndex].tool?.id, "buffered-tool")
        XCTAssertTrue(
            olderToolIndex.map { index in partialIndex.map { index < $0 } ?? false } ?? false,
            "The older identical running call must be preserved ahead of the buffered text"
        )
        XCTAssertEqual(replayedToolIndex, partialIndex.map { $0 + 1 })
    }

    /// Issue 3216: commentary and its tool start arrive while a resync
    /// reads the chat, and the resync's rows already hold both (Hermes
    /// saves a step's words with its tool calls, and the resume has no
    /// live projection). Replayed, the words must not stay as the live
    /// reply under the row that already shows them.
    func testWordsHeldDuringAResyncThatItsRowsAlreadyHoldAreNotDrawnAgain() async {
        let openGate = ControlledSuspension()
        let active = session("stored-a")
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [active] },
                openSession: { _, sessionID, _ in
                    await openGate.suspend()
                    return SessionResumeResult(
                        sessionId: sessionID,
                        messages: [
                            ChatMessage(id: "prompt", role: .user, content: "Why is it failing?", timestamp: "1"),
                            ChatMessage(id: "step", role: .assistant, content: "Checking the logs.", timestamp: "2"),
                            ChatMessage(
                                id: "step-tool",
                                role: .tool,
                                content: "",
                                timestamp: "2",
                                tool: ToolActivity(id: "call-1", name: "terminal", input: "tail log", output: nil, status: .running)
                            ),
                        ],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(true)])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        installComposerClient(in: harness)
        harness.appState.sessions = [active]
        harness.appState.activeSessionId = active.id

        let refresh = Task { @MainActor in
            await harness.appState.refreshActiveSession()
        }
        await openGate.waitUntilSuspended()
        harness.appState.handleStreamEvent(.messageDelta(sessionId: active.id, text: "Checking the "))
        harness.appState.handleStreamEvent(.messageDelta(sessionId: active.id, text: "logs."))
        harness.appState.handleStreamEvent(
            .toolStart(sessionId: active.id, toolName: "terminal", toolInput: "tail log", toolID: "call-1")
        )
        openGate.resume()
        await refresh.value

        harness.appState.showSidebar = true
        harness.appState.showSidebar = false
        XCTAssertEqual(harness.appState.streamingText, "")
        XCTAssertEqual(harness.appState.shownChat.streamingBuffer, "")
        XCTAssertEqual(harness.appState.messages.filter { $0.role == .partial }.count, 0)
        XCTAssertEqual(harness.appState.messages.filter { $0.role == .tool }.count, 1)

        // Words after the tool are the reply going on: they stay live when
        // the same start comes again.
        harness.appState.handleStreamEvent(.messageDelta(sessionId: active.id, text: "The disk is full."))
        harness.appState.handleStreamEvent(
            .toolStart(sessionId: active.id, toolName: "terminal", toolInput: "tail log", toolID: "call-1")
        )
        XCTAssertEqual(harness.appState.shownChat.streamingBuffer, "The disk is full.")

        // A start with no id that names the running tool is a replay too.
        harness.appState.shownChat.streamingBuffer = "Checking the logs."
        harness.appState.handleStreamEvent(
            .toolStart(sessionId: active.id, toolName: "terminal", toolInput: "tail log", toolID: nil)
        )
        XCTAssertEqual(harness.appState.shownChat.streamingBuffer, "")
        XCTAssertEqual(harness.appState.messages.filter { $0.role == .tool }.count, 1)
    }

    func testStreamedWordsAreSavedOnlyAsTheTailOfTheRowBeforeTheTool() {
        let tool = ChatMessage(
            id: "t", role: .tool, content: "", timestamp: "2",
            tool: ToolActivity(id: "call-1", name: "terminal", input: nil, output: nil, status: .running)
        )
        let step = ChatMessage(id: "a", role: .assistant, content: "First.\n\nChecking the logs.", timestamp: "2")
        let prompt = ChatMessage(id: "u", role: .user, content: "Checking the logs.", timestamp: "1")
        XCTAssertTrue(AppState.streamedWordsAreSaved("Checking the logs.\n", beforeToolAt: 2, in: [prompt, step, tool]))
        // Another tool of the same step sits between.
        XCTAssertTrue(AppState.streamedWordsAreSaved(" Checking the logs.", beforeToolAt: 3, in: [prompt, step, tool, tool]))
        XCTAssertFalse(AppState.streamedWordsAreSaved("Something new.", beforeToolAt: 2, in: [prompt, step, tool]))
        XCTAssertFalse(AppState.streamedWordsAreSaved("  ", beforeToolAt: 2, in: [prompt, step, tool]))
        // The user's own words before the tool aren't the reply's.
        XCTAssertFalse(AppState.streamedWordsAreSaved("Checking the logs.", beforeToolAt: 1, in: [prompt, tool]))
        XCTAssertFalse(AppState.streamedWordsAreSaved("Checking the logs.", beforeToolAt: 5, in: [prompt, step, tool]))
    }

    func testResumeDedupAcceptsAlternateSessionIDForBufferedDelta() async {
        let openGate = ControlledSuspension()
        let active = session("stored-a", alternateIDs: ["runtime-a"])
        let persistedText = "Let me find the transcript."
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [active] },
                openSession: { _, _, _ in
                    await openGate.suspend()
                    return SessionResumeResult(
                        sessionId: "runtime-a",
                        messages: [
                            ChatMessage(
                                id: "persisted-assistant",
                                role: .assistant,
                                content: persistedText,
                                timestamp: "1"
                            )
                        ],
                        snapshot: SessionRuntimeSnapshot(
                            object: [:],
                            inflight: .object([
                                "assistant": .string("\(persistedText) I found it.")
                            ])
                        )
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        installComposerClient(in: harness)
        harness.appState.sessions = [active]
        harness.appState.activeSessionId = active.id
        harness.appState.messages = [
            ChatMessage(
                id: "persisted-assistant",
                role: .assistant,
                content: persistedText,
                timestamp: "1"
            )
        ]
        harness.appState.handleStreamEvent(
            .messageDelta(sessionId: active.id, text: persistedText)
        )

        let refresh = Task { @MainActor in
            await harness.appState.refreshActiveSession()
        }
        await openGate.waitUntilSuspended()
        harness.appState.handleStreamEvent(
            .messageDelta(sessionId: "runtime-a", text: " I found it.")
        )
        openGate.resume()
        await refresh.value

        harness.appState.showSidebar = true
        harness.appState.showSidebar = false
        XCTAssertEqual(harness.appState.streamingText, "I found it.")
    }

    func testResumeDoesNotUsePreviousSessionBoundaryForNewSessionDelta() async {
        let contextGate = ControlledSuspension()
        let previous = session("stored-old")
        let resumedSessionID = "runtime-new"
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [previous] },
                openSession: { _, _, _ in
                    return SessionResumeResult(
                        sessionId: resumedSessionID,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(
                            object: [:],
                            inflight: .object([
                                "assistant": .string("Okay next")
                            ])
                        )
                    )
                },
                afterResumeApplied: { _, _ in await contextGate.suspend() }
            )
        )
        installComposerClient(in: harness)
        harness.appState.sessions = [previous]
        harness.appState.activeSessionId = previous.id
        harness.appState.handleStreamEvent(
            .messageDelta(sessionId: previous.id, text: "Okay")
        )

        let refresh = Task { @MainActor in
            await harness.appState.refreshActiveSession()
        }
        await contextGate.waitUntilSuspended()
        harness.appState.handleStreamEvent(
            .messageDelta(sessionId: resumedSessionID, text: " next")
        )
        contextGate.resume()
        await refresh.value

        harness.appState.showSidebar = true
        harness.appState.showSidebar = false
        XCTAssertEqual(harness.appState.streamingText, "Okay next next")
    }

    func testCancelledExplicitSessionSwitchDoesNotLeaveSynchronizationStuck() async {
        let openGate = ControlledSuspension()
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                openSession: { _, sessionID, _ in
                    await openGate.suspend()
                    return SessionResumeResult(
                        sessionId: sessionID,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.connection = connection
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.sessions = [session("stored-a"), session("stored-b")]
        harness.appState.activeSessionId = "stored-a"

        let task = Task { @MainActor in
            await harness.appState.openSession("stored-b")
        }
        await openGate.waitUntilSuspended()
        task.cancel()
        openGate.resume()
        _ = await task.value

        XCTAssertEqual(harness.appState.turnState, .idle)
        XCTAssertFalse(harness.appState.activeChatScrollSessionIdentity.isReconciling)
    }

    func testRequestingAnotherSessionCancelsThePreviousOpen() async {
        let firstGate = ControlledSuspension()
        let secondGate = ControlledSuspension()
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                openSession: { _, sessionID, _ in
                    if sessionID == "stored-b" {
                        await firstGate.suspend()
                    } else {
                        await secondGate.suspend()
                    }
                    return SessionResumeResult(
                        sessionId: sessionID,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.connection = connection
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.sessions = [session("stored-a"), session("stored-b"), session("stored-c")]
        harness.appState.activeSessionId = "stored-a"

        let firstTask = harness.appState.requestOpenSession("stored-b")
        await firstGate.waitUntilSuspended()
        let secondTask = harness.appState.requestOpenSession("stored-c")
        await secondGate.waitUntilSuspended()

        XCTAssertTrue(firstTask.isCancelled)
        firstGate.resume()
        secondGate.resume()
        _ = await firstTask.value
        let secondOpened = await secondTask.value
        XCTAssertTrue(secondOpened)

        XCTAssertEqual(harness.appState.activeSessionId, "stored-c")
        XCTAssertEqual(harness.appState.turnState, .idle)
    }

    func testOlderNotificationCleanupCannotClearNewerNotificationBusyState() async {
        let firstCatalogGate = ControlledSuspension()
        let secondCatalogGate = ControlledSuspension()
        var catalogLoadCount = 0
        let firstMessages = [
            ChatMessage(id: "b", role: .assistant, content: "First", timestamp: "1")
        ]
        let secondMessages = [
            ChatMessage(id: "c", role: .assistant, content: "Second", timestamp: "2")
        ]
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in
                    catalogLoadCount += 1
                    if catalogLoadCount == 1 {
                        await firstCatalogGate.suspend()
                        return [self.session("stored-b")]
                    }
                    await secondCatalogGate.suspend()
                    return [self.session("stored-c")]
                },
                openSession: { _, sessionID, _ in
                    SessionResumeResult(
                        sessionId: sessionID,
                        messages: sessionID == "stored-c" ? secondMessages : firstMessages,
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.connection = connection
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.sessions = [session("stored-a")]
        harness.appState.activeSessionId = "stored-a"

        let firstNotification = Task { @MainActor in
            await harness.appState.openNotificationTarget(
                ConduitNotificationTarget(profile: nil, sessionId: "stored-b", type: nil)
            )
        }
        await firstCatalogGate.waitUntilSuspended()

        let secondNotification = Task { @MainActor in
            await harness.appState.openNotificationTarget(
                ConduitNotificationTarget(profile: nil, sessionId: "stored-c", type: nil)
            )
        }
        await secondCatalogGate.waitUntilSuspended()
        XCTAssertTrue(harness.appState.isOpeningNotificationSession)

        firstCatalogGate.resume()
        let openedFirstNotification = await firstNotification.value
        XCTAssertFalse(openedFirstNotification)
        XCTAssertTrue(harness.appState.isOpeningNotificationSession)

        secondCatalogGate.resume()
        let openedSecondNotification = await secondNotification.value
        XCTAssertTrue(openedSecondNotification)
        XCTAssertFalse(harness.appState.isOpeningNotificationSession)
        XCTAssertEqual(harness.appState.activeSessionId, "stored-c")
        XCTAssertEqual(harness.appState.messages, secondMessages)
    }

    func testFailedNotificationOpenReleasesNotificationBusyState() async {
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in throw ControlledLifecycleError.failed }
            )
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.connection = connection
        harness.appState.client = HermesClient(connection: connection, profile: "default")

        let opened = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(profile: nil, sessionId: "stored-a", type: "response_ready")
        )

        XCTAssertFalse(opened)
        XCTAssertFalse(harness.appState.isOpeningNotificationSession)
    }

    /// Issue 1705: an approval's or a question's notification opens on its
    /// waiting card; a reply's doesn't scroll anywhere.
    func testAWaitsNotificationOpensOnItsCard() async {
        for (type, reveals) in [("approval.needed", true), ("input.needed", true), ("response_ready", false)] {
            let harness = makeHarness(
                lifecycleOperations: ChatResumeLifecycleOperations(
                    loadCatalog: { _, _ in throw ControlledLifecycleError.failed }
                )
            )
            let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
            harness.appState.connection = connection
            harness.appState.client = HermesClient(connection: connection, profile: "default")
            _ = await harness.appState.openNotificationTarget(
                ConduitNotificationTarget(profile: nil, sessionId: "stored-a", type: type)
            )
            XCTAssertEqual(harness.appState.pendingNeedsYouReveal?.opening, reveals ? "stored-a" : nil, type)
        }
    }

    /// Issue 1705: Open on the list or the banner scrolls the open chat to
    /// its card, waits for another chat to open, and sets nothing when a
    /// call refuses another profile's chat.
    func testOpeningAWaitFromTheListRevealsItsCard() {
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in throw ControlledLifecycleError.failed }
            )
        )
        let appState = harness.appState
        appState.activeSessionId = "runtime-a"
        appState.showSidebar = true
        appState.openNeedsYou(NeedsYouItem(waitID: "w1", profile: "default", kind: .approval, sessionIDs: ["runtime-a"]))
        XCTAssertEqual(appState.pendingNeedsYouReveal?.opening, "runtime-a", "the open chat only scrolls, itself")
        XCTAssertFalse(appState.showSidebar, "the Chats list over it gives way")
        appState.pendingNeedsYouReveal = nil
        appState.isNativeHermesCallActive = true
        appState.openNeedsYou(NeedsYouItem(waitID: "w2", profile: "other", kind: .question, sessionIDs: ["stored-b"]))
        XCTAssertNil(appState.pendingNeedsYouReveal, "a call refuses another profile's chat")
        appState.isNativeHermesCallActive = false
        appState.openNeedsYou(NeedsYouItem(waitID: "w3", profile: "default", kind: .approval, sessionIDs: ["stored-c"]))
        XCTAssertEqual(appState.pendingNeedsYouReveal?.opening, "stored-c")
        // A question asked past its turn has no card in its transcript: the
        // chat opens, and an earlier reveal doesn't scroll it to another card
        // (#2969). Its card is over the transcript of the chat that asked.
        var asked = NeedsYouItem(waitID: "asked-P7", profile: "default", kind: .question, sessionIDs: ["stored-c"],
                                 since: Date(timeIntervalSince1970: 2))
        asked.asked = BotWorkCoordination.Item(row: ["id": "P7", "kind": "proposal", "at": 2.0, "text": "Roll back?",
                                                     "status": "open", "actions": ["approve", "decline"]])
        XCTAssertNotNil(asked.asked)
        appState.openNeedsYou(asked)
        XCTAssertNil(appState.pendingNeedsYouReveal, "no card to land at")
        // A workstream waiting on its own (cut off, or on its screen) shows
        // it on its chat's bar, not in a card: the chat opens and an earlier
        // reveal doesn't scroll it to another wait's card (notifier 0.230.0).
        appState.openNeedsYou(NeedsYouItem(waitID: "w5", profile: "default", kind: .approval, sessionIDs: ["stored-c"]))
        XCTAssertEqual(appState.pendingNeedsYouReveal?.opening, "stored-c")
        var cutOff = NeedsYouItem(waitID: "work-W2", profile: "default", kind: .workstream, sessionIDs: ["stored-w"])
        cutOff.work = "W2"
        cutOff.workWait = .interrupted
        XCTAssertFalse(cutOff.revealsCard)
        appState.openNeedsYou(cutOff)
        XCTAssertNil(appState.pendingNeedsYouReveal, "a workstream's wait has no card to land at")
        var older = NeedsYouItem(waitID: "asked-P6", profile: "default", kind: .question, sessionIDs: ["runtime-a"],
                                 since: Date(timeIntervalSince1970: 1))
        older.asked = BotWorkCoordination.Item(row: ["id": "P6", "kind": "proposal", "at": 1.0, "text": "Pause it?",
                                                     "status": "open", "actions": ["approve", "decline"]])
        var newer = NeedsYouItem(waitID: "asked-P8", profile: "default", kind: .question, sessionIDs: ["runtime-a"],
                                 since: Date(timeIntervalSince1970: 3))
        newer.asked = BotWorkCoordination.Item(row: ["id": "P8", "kind": "proposal", "at": 3.0, "text": "Ship it?",
                                                     "status": "open", "actions": ["approve", "decline"]])
        let waiting = NeedsYouItem(waitID: "w4", profile: "default", kind: .approval, sessionIDs: ["runtime-a"])
        appState.activeSessionId = "runtime-a"
        XCTAssertEqual(ChatAskedQuestionBar.questions([newer, asked, waiting, older], in: appState).map(\.waitID),
                       ["asked-P6", "asked-P8"], "the open chat's questions, oldest first; another chat's and a card's wait left out")
    }

    /// Issue 2556: a question Hermes drew no card for (the turn ran in
    /// another Hermes process) gets the card its Needs you row carries, in
    /// the chat on screen, once, and never beside Hermes' own.
    func testAListedQuestionDrawsItsCardInTheOpenChat() throws {
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in throw ControlledLifecycleError.failed }
            )
        )
        let appState = harness.appState
        appState.activeSessionId = "runtime-a"
        func wait(_ id: String, session: String, request: String, question: String, gateway: String? = nil) -> NeedsYouItem {
            var item = NeedsYouItem(
                waitID: id, profile: "default", kind: .question, sessionIDs: [session],
                card: .clarify(requestId: request, question: question, choices: ["staging", "production"])
            )
            item.relayGatewayID = gateway
            return item
        }
        let dashboard = appState.activeDashboardID
        appState.needsYou.apply(
            [wait("w1", session: "runtime-a", request: "conduit-push-abc2683", question: "Which environment?", gateway: "gw-2683"),
             wait("w2", session: "stored-b", request: "conduit-push-other", question: "Which branch?")],
            profile: "default", dashboardID: dashboard
        ) { _ in false }
        appState.showWaitingQuestionCards()
        XCTAssertEqual(appState.messages.compactMap(\.clarify?.requestId), ["conduit-push-abc2683"], "only the open chat's")
        // Issue 2683: its answer is sealed for the gateway the list named,
        // as a tapped notification's is; the other chat's card isn't drawn.
        XCTAssertEqual(PushNotificationService.shared.relayGatewayID(forRequestID: "conduit-push-abc2683"), "gw-2683")
        XCTAssertNil(PushNotificationService.shared.relayGatewayID(forRequestID: "conduit-push-other"))
        XCTAssertEqual(appState.messages.last?.clarify?.questions.first?.choices.map(\.value), ["staging", "production"])
        appState.showWaitingQuestionCards()
        XCTAssertEqual(appState.messages.compactMap(\.clarify?.requestId), ["conduit-push-abc2683"], "one question is one card")

        // Hermes' own card for the question keeps the copy out.
        appState.messages = [ChatMessage(
            id: "clarify-native-1", role: .clarify, content: "Which region?", timestamp: "1",
            clarify: ClarifyActivity(requestId: "native-1", question: "Which region?", choices: [])
        )]
        appState.needsYou.apply(
            [wait("w3", session: "runtime-a", request: "conduit-push-region", question: "Which region?")],
            profile: "default", dashboardID: dashboard
        ) { _ in false }
        appState.showWaitingQuestionCards()
        XCTAssertEqual(appState.messages.compactMap(\.clarify?.requestId), ["native-1"])
        // Answered while the list still names the wait: the copy stays out.
        var answered = try XCTUnwrap(appState.messages.first?.clarify)
        answered.questions[0].status = .answered
        appState.messages[0].clarify = answered
        appState.showWaitingQuestionCards()
        XCTAssertEqual(appState.messages.compactMap(\.clarify?.requestId), ["native-1"])

        // The same question asked again later, which Hermes draws no card
        // for: the old answered card doesn't hide the new one.
        appState.needsYou.apply(
            [wait("w4", session: "runtime-a", request: "conduit-push-again", question: "Which region?")],
            profile: "default", dashboardID: dashboard
        ) { _ in false }
        appState.showWaitingQuestionCards()
        // (The first copy, still saved with the chat, comes back with it:
        // only the new question's card matters here.)
        let ids = appState.messages.compactMap(\.clarify?.requestId)
        XCTAssertEqual(ids.filter { $0 == "conduit-push-again" }.count, 1, "the question asked again gets one card")
        XCTAssertTrue(ids.contains("native-1"))
    }

    /// Notifier #1472 (`redact on`): when a redacted push card (placeholder
    /// text, no choices, no multi_select) is already cached and displayed,
    /// `/waiting` arriving with the unredacted card for the same decision key
    /// upgrades both the in-memory message and the cached pending decision.
    func testShowWaitingQuestionCardsUpgradesRedactedPushCardInMemoryAndCache() throws {
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in throw ControlledLifecycleError.failed }
            )
        )
        let appState = harness.appState
        appState.activeSessionId = "runtime-redact"
        let requestID = "conduit-push-redact1472"

        // 1. Seed the redacted push card (as tapped from a redacted notification).
        let redactedCard = PendingDecisionPayload.clarifyBatch(
            requestId: requestID,
            questions: [
                ClarifyQuestion(id: "env", question: "Question 1", choices: []),
                ClarifyQuestion(id: "tests", question: "Question 2", choices: []),
            ]
        )
        appState.recordNotificationDecision(
            redactedCard,
            sessionIDs: ["runtime-redact"],
            cacheSessionIDs: ["runtime-redact"],
            profile: "default"
        )
        appState.messages = appState.sessionPresentationCache.merge(
            [],
            profile: "default",
            sessionIDs: ["runtime-redact"],
            includePendingClarifications: true
        )
        XCTAssertEqual(appState.messages.count, 1)
        XCTAssertEqual(appState.messages[0].clarify?.questions.map(\.question), ["Question 1", "Question 2"])
        XCTAssertTrue(appState.messages[0].clarify?.questions.allSatisfy(\.choices.isEmpty) == true)

        // 2. `/waiting` delivers the full unredacted card with choices and multi_select.
        let unredactedCard = PendingDecisionPayload.clarifyBatch(
            requestId: requestID,
            questions: [
                ClarifyQuestion(
                    id: "env",
                    question: "Which environment?",
                    choices: [ClarifyChoice(label: "staging", value: "staging"), ClarifyChoice(label: "prod", value: "prod")]
                ),
                ClarifyQuestion(
                    id: "tests",
                    question: "Which tests?",
                    choices: [ClarifyChoice(label: "unit", value: "unit"), ClarifyChoice(label: "ui", value: "ui")],
                    multiSelect: true
                ),
            ]
        )
        let waitingItem = NeedsYouItem(
            waitID: "w-redact",
            profile: "default",
            kind: .question,
            sessionIDs: ["runtime-redact"],
            card: unredactedCard
        )
        appState.needsYou.apply([waitingItem], profile: "default", dashboardID: appState.activeDashboardID) { _ in false }
        appState.showWaitingQuestionCards()

        XCTAssertEqual(appState.messages.count, 1, "upgraded in place, never duplicated")
        let upgraded = try XCTUnwrap(appState.messages.first?.clarify)
        XCTAssertEqual(upgraded.questions.map(\.question), ["Which environment?", "Which tests?"])
        XCTAssertEqual(upgraded.questions[0].choices.map(\.value), ["staging", "prod"])
        XCTAssertEqual(upgraded.questions[1].choices.map(\.value), ["unit", "ui"])
        XCTAssertTrue(upgraded.questions[1].multiSelect)

        // Cached copy was upgraded too, so a subsequent merge restores the unredacted card.
        let restored = appState.sessionPresentationCache.merge([], profile: "default", sessionIDs: ["runtime-redact"], includePendingClarifications: true)
        XCTAssertEqual(restored.count, 1)
        XCTAssertEqual(restored.first?.clarify?.questions.map(\.question), ["Which environment?", "Which tests?"])
        XCTAssertEqual(restored.first?.clarify?.questions[0].choices.map(\.value), ["staging", "prod"])

        // 3. An already-answered card is never overwritten by `/waiting`.
        var answered = upgraded
        answered.questions[0].status = .answered
        answered.questions[0].answer = "prod"
        appState.messages[0].clarify = answered
        appState.showWaitingQuestionCards()
        XCTAssertEqual(appState.messages[0].clarify?.questions[0].status, .answered)
        XCTAssertEqual(appState.messages[0].clarify?.questions[0].answer, "prod")
    }

    /// A batch question on Hermes' gateway listener: Hermes asks it one
    /// question per card, and the row's batch card stays out beside each,
    /// and goes when Hermes' card comes after it (duplicated question
    /// cards, 2026-11-20).
    func testAListedBatchStaysOutBesideHermesOneQuestionCards() {
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in throw ControlledLifecycleError.failed }
            )
        )
        let appState = harness.appState
        appState.activeSessionId = "runtime-a"
        let dashboard = appState.activeDashboardID
        let batch = NeedsYouItem(
            waitID: "w1", profile: "default", kind: .question, sessionIDs: ["runtime-a"],
            card: .clarifyBatch(requestId: "conduit-push-batch", questions: [
                ClarifyQuestion(id: "q0", question: "Which environment?", choices: []),
                ClarifyQuestion(id: "q1", question: "Which tests?", choices: [])
            ])
        )
        appState.needsYou.apply([batch], profile: "default", dashboardID: dashboard) { _ in false }
        // Hermes' first card is already there: the batch stays out.
        appState.messages = [ChatMessage(
            id: "clarify-a1", role: .clarify, content: "Which environment?", timestamp: "1",
            clarify: ClarifyActivity(requestId: "a1", question: "Which environment?", choices: [])
        )]
        appState.showWaitingQuestionCards()
        XCTAssertEqual(appState.messages.compactMap(\.clarify?.requestId), ["a1"])

        // The batch drawn first (Hermes' card was still on its way) goes
        // when Hermes' card arrives.
        let fresh = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in throw ControlledLifecycleError.failed }
            )
        ).appState
        fresh.activeSessionId = "runtime-a"
        fresh.needsYou.apply([batch], profile: "default", dashboardID: fresh.activeDashboardID) { _ in false }
        fresh.showWaitingQuestionCards()
        XCTAssertEqual(fresh.messages.compactMap(\.clarify?.requestId), ["conduit-push-batch"])
        fresh.removePushCardsSuperseded(by: ClarifyActivity(requestId: "a1", question: "Which environment?", choices: []))
        XCTAssertTrue(fresh.messages.compactMap(\.clarify?.requestId).isEmpty)
        fresh.showWaitingQuestionCards()
        XCTAssertTrue(fresh.messages.compactMap(\.clarify?.requestId).isEmpty, "nor does the row draw it again")
    }

    /// notifier#965: Hermes' card answered on this iPhone keeps the row's
    /// copy of its question out, though the list read just after the answer
    /// still names the wait and no read noted Hermes' card while it waited.
    func testAQuestionAnsweredOnHermesCardStaysOutOfTheChat() throws {
        func appState() -> AppState {
            let appState = makeHarness(
                lifecycleOperations: ChatResumeLifecycleOperations(
                    loadCatalog: { _, _ in throw ControlledLifecycleError.failed }
                )
            ).appState
            appState.activeSessionId = "runtime-a"
            var answered = ClarifyActivity(requestId: "a1", question: "Update these three notes?", choices: [])
            answered.questions[0].status = .answered
            answered.questions[0].answer = "Yes"
            appState.messages = [ChatMessage(
                id: "clarify-a1", role: .clarify, content: "Update these three notes?", timestamp: "1", clarify: answered
            )]
            let listed = NeedsYouItem(
                waitID: "w1", profile: "default", kind: .question, sessionIDs: ["runtime-a"],
                card: .clarifyBatch(requestId: "conduit-push-q", questions: [
                    ClarifyQuestion(id: "q0", question: "Update these three notes?", choices: [])
                ])
            )
            appState.needsYou.apply([listed], profile: "default", dashboardID: appState.activeDashboardID) { _ in false }
            return appState
        }

        // Without it, an answered card of Hermes' holds nothing: the copy
        // comes in as a second card.
        let unguarded = appState()
        unguarded.showWaitingQuestionCards()
        XCTAssertEqual(unguarded.messages.compactMap(\.clarify?.requestId), ["a1", "conduit-push-q"])

        let guarded = appState()
        guarded.keepQuestionCopiesOut(answeredOn: try XCTUnwrap(guarded.messages[0].clarify))
        guarded.showWaitingQuestionCards()
        XCTAssertEqual(guarded.messages.compactMap(\.clarify?.requestId), ["a1"])

        // One already drawn goes.
        unguarded.keepQuestionCopiesOut(answeredOn: try XCTUnwrap(unguarded.messages[0].clarify))
        XCTAssertEqual(unguarded.messages.compactMap(\.clarify?.requestId), ["a1"])
        unguarded.showWaitingQuestionCards()
        XCTAssertEqual(unguarded.messages.compactMap(\.clarify?.requestId), ["a1"])
    }

    /// Issue 2828: a card drawn from its row goes once the list no longer
    /// names the wait (the plugin gave the question up, and the relay would
    /// refuse an answer), from the chat and its saved copy. One this iPhone
    /// answered stays.
    func testAListedQuestionsCardGoesWhenThePluginLetsTheWaitGo() throws {
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in throw ControlledLifecycleError.failed }
            )
        )
        let appState = harness.appState
        appState.activeSessionId = "runtime-a"
        let dashboard = appState.activeDashboardID
        func wait(_ id: String, request: String) -> NeedsYouItem {
            NeedsYouItem(waitID: id, profile: "default", kind: .question, sessionIDs: ["runtime-a"],
                         card: .clarify(requestId: request, question: "Which \(id)?", choices: ["a", "b"]))
        }
        appState.needsYou.apply([wait("w1", request: "conduit-push-gone"), wait("w2", request: "conduit-push-kept")],
                                profile: "default", dashboardID: dashboard) { _ in false }
        appState.showWaitingQuestionCards()
        XCTAssertEqual(Set(appState.messages.compactMap(\.clarify?.requestId)), ["conduit-push-gone", "conduit-push-kept"])

        // Still listed: nothing goes, under any spelling of the profile.
        appState.takeBackQuestionCardsNoLongerListed(profile: "default")
        appState.takeBackQuestionCardsNoLongerListed(profile: "DEFAULT")
        XCTAssertEqual(appState.messages.compactMap(\.clarify?.requestId).count, 2)

        // A read under another spelling of the profile still takes it back.
        appState.needsYou.apply([wait("w2", request: "conduit-push-kept")],
                                profile: "default", dashboardID: dashboard) { _ in false }
        appState.takeBackQuestionCardsNoLongerListed(profile: "Default")
        XCTAssertEqual(appState.messages.compactMap(\.clarify?.requestId), ["conduit-push-kept"])
        let reopened = harness.appState.sessionPresentationCache.merge(
            [], profile: appState.presentationProfile(for: "runtime-a"),
            sessionIDs: appState.presentationCacheSessionIDs(for: "runtime-a"), includePendingClarifications: true
        )
        XCTAssertEqual(reopened.compactMap(\.clarify?.requestId), ["conduit-push-kept"], "its saved copy went too")

        // Answered here before the plugin let it go: the answer stays.
        let index = try XCTUnwrap(appState.messages.firstIndex { $0.clarify?.requestId == "conduit-push-kept" })
        var answered = try XCTUnwrap(appState.messages[index].clarify)
        answered.questions[0].status = .answered
        appState.messages[index].clarify = answered
        appState.needsYou.apply([], profile: "default", dashboardID: dashboard) { _ in false }
        appState.takeBackQuestionCardsNoLongerListed(profile: "default")
        XCTAssertEqual(appState.messages.compactMap(\.clarify?.requestId), ["conduit-push-kept"])
    }

    /// Hermes' card with a failed answer, or one being sent, still holds
    /// the question: the list's card stays out, so a second answer can't go
    /// through the relay beside it.
    func testAListedQuestionStaysOutBesideAnUnsettledHermesCard() {
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in throw ControlledLifecycleError.failed }
            )
        )
        let appState = harness.appState
        appState.activeSessionId = "runtime-a"
        let dashboard = appState.activeDashboardID
        for (index, status) in [ClarifyQuestion.Status.error, .submitting].enumerated() {
            appState.messages = [ChatMessage(
                id: "clarify-native-\(index)", role: .clarify, content: "Which region?", timestamp: "1",
                clarify: ClarifyActivity(requestId: "native-\(index)", question: "Which region?", choices: [], status: status)
            )]
            appState.needsYou.apply(
                [NeedsYouItem(
                    waitID: "w-\(index)", profile: "default", kind: .question, sessionIDs: ["runtime-a"],
                    card: .clarify(requestId: "conduit-push-\(index)", question: "Which region?", choices: ["staging", "production"])
                )],
                profile: "default", dashboardID: dashboard
            ) { _ in false }
            appState.showWaitingQuestionCards()
            XCTAssertEqual(appState.messages.compactMap(\.clarify?.requestId), ["native-\(index)"], "\(status)")
        }
    }

    /// #789: an open Hermes refuses for good is final, so the route doesn't
    /// retry it; one that failed on the way can pass on the next try.
    private func notificationOpenOutcome(
        catalog: [SessionSummary],
        target: String = "stored-a",
        type: String = "response_ready",
        open: @escaping (String) throws -> SessionResumeResult
    ) async -> (outcome: AppState.NotificationOpenOutcome, appState: AppState) {
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in catalog },
                openSession: { _, sessionID, _ in try open(sessionID) },
                refreshContext: { _, _ in }
            )
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.connection = connection
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        let outcome = await harness.appState.openNotificationTargetOutcome(
            ConduitNotificationTarget(profile: nil, sessionId: target, type: type)
        )
        return (outcome, harness.appState)
    }

    /// Issue 1705: a wait's notification that names the chat's runtime id
    /// (an older notifier) still lands on its card in the chat it opened.
    func testAWaitsNotificationByRuntimeIDRevealsTheChatItOpened() async {
        let result = await notificationOpenOutcome(
            catalog: [session("stored-a", alternateIDs: ["runtime-a"])],
            target: "runtime-a",
            type: "approval.needed"
        ) { _ in
            SessionResumeResult(
                sessionId: "stored-a",
                messages: [],
                snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
            )
        }
        XCTAssertEqual(result.outcome, .opened)
        guard let reveal = result.appState.pendingNeedsYouReveal else {
            return XCTFail("the wait's notification sets a reveal")
        }
        XCTAssertTrue(result.appState.isShowingChat(for: reveal), "it names the chat that opened")
    }

    func testNotificationOpenOfAMissingConversationIsFinal() async {
        let result = await notificationOpenOutcome(catalog: [session("stored-a")]) { _ in
            throw RpcError(code: 4007, message: "session not found")
        }
        XCTAssertEqual(result.outcome, .failed)
    }

    func testNotificationOpenThatResumesAnotherConversationIsFinal() async {
        let catalog = [session("stored-a"), session("stored-b", alternateIDs: ["runtime-b"])]
        let result = await notificationOpenOutcome(catalog: catalog) { _ in
            SessionResumeResult(
                sessionId: "runtime-b",
                messages: [],
                snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
            )
        }
        XCTAssertEqual(result.outcome, .failed)
    }

    func testNotificationOpenThatFailsOnTheWayIsRetried() async {
        let result = await notificationOpenOutcome(catalog: [session("stored-a")]) { _ in
            throw ControlledLifecycleError.failed
        }
        XCTAssertEqual(result.outcome, .retry)
    }

    /// Issue 3587: Back (or another chat) while a route's open is under way
    /// takes the screen; the route stands down instead of retrying, which
    /// took the screen back (a workstream's chat sliding back over its Bot
    /// Chat). A call's route goes on: its voice runs in that chat.
    /// A refresh Conduit begins by itself (a turn that ended) is no such
    /// move: the route still retries then.
    func testANotificationOpenTheUserNavigatedAwayFromStandsDown() async {
        for (call, navigates) in [(false, true), (true, true), (false, false)] {
            let appReference = WeakAppStateReference()
            let harness = makeHarness(
                lifecycleOperations: ChatResumeLifecycleOperations(
                    loadCatalog: { _, _ in [self.session("stored-a"), self.session("stored-b")] },
                    openSession: { _, _, _ in
                        // Back mid-open: the Bot Chat's open begins its own
                        // navigation (or, not navigating, a refresh). A tap
                        // of the user's runs outside the route's scope.
                        NotificationRouteScope.$running.withValue(false) {
                            _ = appReference.value?.beginExplicitChatViewportTransition(navigates: navigates)
                        }
                        throw ControlledLifecycleError.failed
                    },
                    refreshContext: { _, _ in }
                )
            )
            appReference.value = harness.appState
            let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
            harness.appState.connection = connection
            harness.appState.client = HermesClient(connection: connection, profile: "default")
            let target = ConduitNotificationTarget(
                profile: nil, sessionId: "stored-a", type: call ? HermesCallRequest.type : "response_ready",
                call: call ? HermesCallRequest(id: "call-1", kind: .done, title: nil, sessionIDs: ["stored-a"]) : nil
            )
            let outcome = await harness.appState.openNotificationTargetOutcome(target)
            XCTAssertEqual(outcome, call || !navigates ? .retry : .superseded, "call: \(call), navigates: \(navigates)")
            if navigates {
                XCTAssertNil(harness.appState.notificationRouteFailure, "nothing held to say: call: \(call)")
            }
        }
    }

    /// Issue 3587: a navigation between a failed attempt and its retry is
    /// newer than the route, so the retry stands down; a retry with nothing
    /// in between, a new tap, or a call's route goes on.
    func testARouteRetryAfterTheUserNavigatedAwayStandsDown() async {
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [self.session("stored-a")] },
                openSession: { _, _, _ in throw ControlledLifecycleError.failed },
                refreshContext: { _, _ in }
            )
        )
        let appState = harness.appState
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        let tap = ConduitNotificationTarget(profile: nil, sessionId: "stored-a", type: "response_ready")
        let other = ConduitNotificationTarget(profile: nil, sessionId: "stored-b", type: "response_ready")

        let first = await appState.openNotificationTargetOutcome(tap)
        XCTAssertEqual(first, .retry)
        XCTAssertFalse(appState.notificationRouteWasLeft(for: tap), "nothing since (its own open isn't the user's): the retry goes on")
        XCTAssertFalse(appState.notificationRouteWasLeft(for: other), "another tap's route isn't measured by it")

        appState.beginExplicitChatViewportTransition(navigates: false)
        XCTAssertFalse(appState.notificationRouteWasLeft(for: tap), "a refresh Conduit began isn't the user's: the retry goes on")
        appState.beginExplicitChatViewportTransition()
        XCTAssertTrue(appState.notificationRouteWasLeft(for: tap), "Back since: the retry stands down")
        appState.forgetNotificationOpenAttempt()
        XCTAssertFalse(appState.notificationRouteWasLeft(for: tap), "a new tap starts over")

        let call = ConduitNotificationTarget(
            profile: nil, sessionId: "stored-a", type: HermesCallRequest.type,
            call: HermesCallRequest(id: "call-1", kind: .done, title: nil, sessionIDs: ["stored-a"])
        )
        let callAttempt = await appState.openNotificationTargetOutcome(call)
        XCTAssertEqual(callAttempt, .retry)
        appState.beginExplicitChatViewportTransition()
        XCTAssertFalse(appState.notificationRouteWasLeft(for: call), "a call's chat still opens")
    }

    /// Issue 3610: the user's own pop back to the list, and a room's chat in
    /// another profile the user opened (through the route's open, not its
    /// run), are moves of theirs: a waiting retry stands down, and the
    /// user's open records no attempt over the route's.
    func testAPopOrARoomChatTheUserOpenedStandsARouteRetryDown() async {
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [self.session("stored-a"), self.session("stored-b")] },
                openSession: { _, _, _ in throw ControlledLifecycleError.failed },
                refreshContext: { _, _ in }
            )
        )
        let appState = harness.appState
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        let tap = ConduitNotificationTarget(profile: nil, sessionId: "stored-a", type: "response_ready")

        let first = await appState.openNotificationTargetOutcome(tap)
        XCTAssertEqual(first, .retry)
        XCTAssertFalse(appState.notificationRouteWasLeft(for: tap))
        appState.noteChatScreenLeft()
        XCTAssertTrue(appState.notificationRouteWasLeft(for: tap), "the user's pop: the retry stands down")

        appState.forgetNotificationOpenAttempt()
        let again = await appState.openNotificationTargetOutcome(tap)
        XCTAssertEqual(again, .retry)
        let roomChat = ConduitNotificationTarget(profile: nil, sessionId: "stored-b", type: nil, isChatLink: true)
        _ = await appState.openNotificationTargetOutcome(roomChat, asRoute: false)
        XCTAssertEqual(appState.lastNotificationOpenAttempt?.target, tap, "the user's open records no attempt")
        XCTAssertTrue(appState.notificationRouteWasLeft(for: tap), "the user's open stands the retry down")
    }

    /// Issue 3621: the user's pop while a route's attempt is opening is a
    /// move of theirs, so that attempt's retry stands down; the pop that
    /// follows a route closing a room's screen itself is the route's, and
    /// passes once uncounted. A mark no pop took goes when the shell sees
    /// none came.
    func testAUserPopDuringARouteAttemptStandsItDownButTheRoutesOwnCloseDoesNot() {
        let defaults = makeScratchDefaults("AppStateChatResumeTests.popDuringAttempt")
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {}
        )
        let tap = ConduitNotificationTarget(profile: nil, sessionId: "chat-a", type: "response.ready")
        let room = GroupRoom(
            roomID: "room-1", name: "Planning", members: [],
            authorityGatewayID: "gw-a", authorityEpoch: 1, revision: 1,
            createdAt: 0, updatedAt: 0, disbandedAt: nil, latestSeq: 0
        )
        let attempt = appState.beginNotificationOpenAttempt(for: tap)
        XCTAssertEqual(appState.notificationOpenOvertakenOutcome(for: tap, attempt: attempt.id), .retry)

        appState.setActiveRoomSurfaceForTesting(AppState.GroupRoomSurface(dashboardID: UUID(), room: room))
        NotificationRouteScope.$running.withValue(true) { appState.closeRoomSurface() }
        XCTAssertTrue(appState.routeClosesChatScreen)
        let beforeRoutesPop = appState.chatNavigationGeneration
        appState.noteChatScreenLeft()
        XCTAssertEqual(appState.chatNavigationGeneration, beforeRoutesPop, "the route's own pop isn't the user's")
        XCTAssertFalse(appState.routeClosesChatScreen)
        XCTAssertEqual(appState.notificationOpenOvertakenOutcome(for: tap, attempt: attempt.id), .retry)

        appState.setActiveRoomSurfaceForTesting(AppState.GroupRoomSurface(dashboardID: UUID(), room: room))
        NotificationRouteScope.$running.withValue(true) { appState.closeRoomSurface() }
        appState.settleRouteChatScreenClose(popped: false)
        XCTAssertFalse(appState.routeClosesChatScreen, "no pop came: the mark goes")

        appState.setActiveRoomSurfaceForTesting(AppState.GroupRoomSurface(dashboardID: UUID(), room: room))
        appState.closeRoomSurface()
        XCTAssertFalse(appState.routeClosesChatScreen, "a close outside a route marks nothing")

        appState.noteChatScreenLeft()
        XCTAssertEqual(appState.chatNavigationGeneration, beforeRoutesPop &+ 1, "the user's pop mid-attempt counts")
        XCTAssertEqual(appState.notificationOpenOvertakenOutcome(for: tap, attempt: attempt.id), .superseded)
        appState.endNotificationOpenAttempt(id: attempt.id, transitionGeneration: attempt.transition)
    }

    /// A refusal from an earlier resume doesn't carry over to this one.
    func testNotificationOpenRetryAfterAnEarlierRefusalStaysRetryable() async {
        var refuse = true
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [self.session("stored-a"), self.session("stored-c")] },
                openSession: { _, sessionID, _ in
                    if refuse { throw RpcError(code: 4007, message: "session not found") }
                    throw ControlledLifecycleError.failed
                },
                refreshContext: { _, _ in }
            )
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.connection = connection
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        let first = await harness.appState.openNotificationTargetOutcome(
            ConduitNotificationTarget(profile: nil, sessionId: "stored-c", type: "response_ready")
        )
        XCTAssertEqual(first, .failed)

        refuse = false
        let second = await harness.appState.openNotificationTargetOutcome(
            ConduitNotificationTarget(profile: nil, sessionId: "stored-a", type: "response_ready")
        )
        XCTAssertEqual(second, .retry)
    }

    func testOpeningAnotherChatTakesDownTheChatsModelAndContextSheets() async {
        let catalog = [session("stored-a"), session("stored-b", alternateIDs: ["runtime-b"])]
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in catalog },
                openSession: { _, sessionID, _ in
                    SessionResumeResult(
                        sessionId: sessionID,
                        messages: [ChatMessage(id: "b1", role: .assistant, content: "B", timestamp: "1")],
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.connection = connection
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.sessions = catalog
        harness.appState.activeSessionId = "stored-a"
        harness.appState.showModelPicker = true
        harness.appState.showContextSheet = true

        let opened = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(profile: nil, sessionId: "stored-b", type: "response_ready")
        )

        XCTAssertTrue(opened)
        XCTAssertEqual(harness.appState.activeSessionId, "stored-b")
        XCTAssertFalse(harness.appState.showModelPicker, "the Model sheet would apply chat A's picks to chat B")
        XCTAssertFalse(harness.appState.showContextSheet, "the Context sheet shows chat A's breakdown")

        // Another id of the same conversation is still the chat they came up over.
        harness.appState.showModelPicker = true
        harness.appState.showContextSheet = true
        harness.appState.activeSessionId = "runtime-b"
        XCTAssertTrue(harness.appState.showModelPicker)
        XCTAssertTrue(harness.appState.showContextSheet)
    }

    func testNotificationDecisionSurvivesOpenWhenNotifiedSessionIsActive() async {
        // The warm-resume case: the tapped notification targets the session
        // that is already active. The push-recorded card lives only in the
        // presentation cache, while the pre-resume flush inside openSession
        // rebuilds the cache entry from the in-memory transcript — which has
        // never seen the card. The flush must preserve store-only pending
        // decisions or the merge finds nothing and the card never appears.
        let cacheSuite = "conduit.tests.notification-decision-open-\(UUID().uuidString)"
        guard let cacheDefaults = UserDefaults(suiteName: cacheSuite) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        let cache = SessionPresentationCache(defaults: cacheDefaults)
        defer {
            cache.clear()
            cacheDefaults.removePersistentDomain(forName: cacheSuite)
        }
        let transcript = [
            ChatMessage(id: "a1", role: .assistant, content: "Prior turn text", timestamp: "1")
        ]
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [self.session("stored-a")] },
                openSession: { _, sessionID, _ in
                    SessionResumeResult(
                        sessionId: sessionID,
                        messages: transcript,
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                },
                refreshContext: { _, _ in }
            ),
            sessionPresentationCache: cache
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.connection = connection
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.sessions = [session("stored-a")]
        harness.appState.activeSessionId = "stored-a"
        harness.appState.messages = transcript

        let opened = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(
                profile: nil,
                sessionId: "stored-a",
                type: "approval.needed",
                decision: .approval(
                    sessionKey: "stored-a",
                    description: "Run a dangerous shell command",
                    choices: ["once", "deny"]
                )
            )
        )

        XCTAssertTrue(opened)
        let restoredCard = harness.appState.messages.first { $0.role == .approval }
        XCTAssertEqual(restoredCard?.approval?.sessionId, "stored-a")
        XCTAssertEqual(restoredCard?.approval?.status, .pending, "The push-delivered card must survive the open and render answerable")
    }

    func testNotificationClarifyDecisionSurvivesOpenAndRendersAnswerable() async {
        let cacheSuite = "conduit.tests.notification-clarify-open-\(UUID().uuidString)"
        guard let cacheDefaults = UserDefaults(suiteName: cacheSuite) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        let cache = SessionPresentationCache(defaults: cacheDefaults)
        defer {
            cache.clear()
            cacheDefaults.removePersistentDomain(forName: cacheSuite)
        }
        let transcript = [
            ChatMessage(id: "a1", role: .assistant, content: "Prior turn text", timestamp: "1")
        ]
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [self.session("stored-a")] },
                openSession: { _, sessionID, _ in
                    SessionResumeResult(
                        sessionId: sessionID,
                        messages: transcript,
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                },
                refreshContext: { _, _ in }
            ),
            sessionPresentationCache: cache
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.connection = connection
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.sessions = [session("stored-a")]
        harness.appState.activeSessionId = "stored-a"
        harness.appState.messages = transcript

        let opened = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(
                profile: nil,
                sessionId: "stored-a",
                type: "input.needed",
                decision: .clarify(
                    requestId: "conduit-push-abc123",
                    question: "Which color?",
                    choices: ["Red", "Blue"]
                )
            )
        )

        XCTAssertTrue(opened)
        let restoredCard = harness.appState.messages.first { $0.role == .clarify }
        XCTAssertEqual(restoredCard?.clarify?.requestId, "conduit-push-abc123")
        XCTAssertEqual(restoredCard?.clarify?.status, .pending, "A relay-delivered clarify must render as a normal answerable card")
        XCTAssertEqual(restoredCard?.clarify?.questions.first?.choices.map(\.label), ["Red", "Blue"])
    }

    func testPushedBatchClarifyDecisionRendersOneCardWithAllQuestions() async throws {
        // A pushed batch decision must produce the SAME batch card model as a
        // native clarify — one ClarifyCard, every question present, relay
        // routing by the conduit-push- id prefix.
        let cacheSuite = "conduit.tests.notification-clarify-batch-open-\(UUID().uuidString)"
        guard let cacheDefaults = UserDefaults(suiteName: cacheSuite) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        let cache = SessionPresentationCache(defaults: cacheDefaults)
        defer {
            cache.clear()
            cacheDefaults.removePersistentDomain(forName: cacheSuite)
        }
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [self.session("stored-a")] },
                openSession: { _, sessionID, _ in
                    SessionResumeResult(
                        sessionId: sessionID,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                },
                refreshContext: { _, _ in }
            ),
            sessionPresentationCache: cache
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.connection = connection
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.sessions = [session("stored-a")]
        harness.appState.activeSessionId = "stored-a"

        let opened = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(
                profile: nil,
                sessionId: "stored-a",
                type: "input.needed",
                decision: .clarifyBatch(
                    requestId: "conduit-push-batch9",
                    questions: [
                        ClarifyQuestion(id: "environment", question: "Which environment?", choices: [
                            ClarifyChoice(label: "staging", value: "staging"),
                            ClarifyChoice(label: "prod", value: "prod")
                        ]),
                        ClarifyQuestion(id: "tests", question: "Which tests?", choices: [
                            ClarifyChoice(label: "unit", value: "unit"),
                            ClarifyChoice(label: "ui", value: "ui")
                        ], multiSelect: true)
                    ]
                )
            )
        )

        XCTAssertTrue(opened)
        let cards = harness.appState.messages.filter { $0.role == .clarify }
        XCTAssertEqual(cards.count, 1, "One pushed batch decision renders exactly one card")
        let card = try XCTUnwrap(cards.first?.clarify)
        XCTAssertEqual(card.requestId, "conduit-push-batch9")
        XCTAssertEqual(card.questions.count, 2, "No reduction to the first question")
        XCTAssertEqual(card.questions.map(\.id), ["environment", "tests"])
        XCTAssertTrue(card.questions[1].multiSelect)
        XCTAssertTrue(card.requestId.hasPrefix(PendingDecisionPayload.relayRequestPrefix), "Answers must route through the relay transport")
        XCTAssertEqual(card.status, .pending)
    }

    func testLiveClarifyEventSupersedesPushDeliveredCardForSameQuestion() async {
        let harness = makeHarness()
        harness.appState.activeSessionId = "stored-a"
        harness.appState.messages = [
            ChatMessage(
                id: "clarify-conduit-push-abc123",
                role: .clarify,
                content: "Which color?",
                timestamp: "1",
                clarify: ClarifyActivity(
                    requestId: "conduit-push-abc123",
                    question: "Which color?",
                    choices: [ClarifyChoice(label: "Red", value: "Red")],
                    status: .pending,
                    answer: nil,
                    error: nil
                )
            )
        ]

        harness.appState.handleStreamEvent(
            .clarify(
                sessionId: "stored-a",
                activity: ClarifyActivity(
                    requestId: "gateway-rid-1",
                    questions: [
                        ClarifyQuestion(
                            id: "q0",
                            question: "Which color?",
                            choices: [ClarifyChoice(label: "Red", value: "Red")]
                        )
                    ]
                )
            )
        )

        let clarifyCards = harness.appState.messages.filter { $0.role == .clarify }
        XCTAssertEqual(clarifyCards.count, 1, "The still-pending push card must be superseded by the live event")
        XCTAssertEqual(clarifyCards.first?.clarify?.requestId, "gateway-rid-1")
    }

    /// The push copy landing after the live card (a resume's cached
    /// decisions) goes when the live card is seen again, so one question
    /// never shows as two answerable cards (Eric 2026-11-04).
    func testAPushCardAfterTheLiveCardIsSupersededToo() async {
        let harness = makeHarness()
        harness.appState.activeSessionId = "stored-a"
        let live = ClarifyActivity(
            requestId: "gateway-rid-1",
            questions: [ClarifyQuestion(id: "q0", question: "Which color?",
                                        choices: [ClarifyChoice(label: "Red", value: "Red")])]
        )
        harness.appState.messages = [
            ChatMessage(id: "clarify-gateway-rid-1", role: .clarify, content: "Which color?", timestamp: "1",
                        clarify: live),
            ChatMessage(
                id: "clarify-conduit-push-abc123",
                role: .clarify,
                content: "Which color?",
                timestamp: "2",
                clarify: ClarifyActivity(
                    requestId: "conduit-push-abc123",
                    question: "Which color?",
                    choices: [ClarifyChoice(label: "Red", value: "Red")],
                    status: .pending,
                    answer: nil,
                    error: nil
                )
            )
        ]

        harness.appState.handleStreamEvent(.clarify(sessionId: "stored-a", activity: live))

        let clarifyCards = harness.appState.messages.filter { $0.role == .clarify }
        XCTAssertEqual(clarifyCards.map { $0.clarify?.requestId }, ["gateway-rid-1"])

        // Its Needs you row doesn't draw the copy again once Hermes' card
        // is answered and the list still names the wait (issue 2556).
        let appState = harness.appState
        appState.needsYou.apply(
            [NeedsYouItem(
                waitID: "w1", profile: "default", kind: .question, sessionIDs: ["stored-a"],
                card: .clarify(requestId: "conduit-push-abc123", question: "Which color?", choices: ["Red"])
            )],
            profile: "default", dashboardID: appState.activeDashboardID
        ) { _ in false }
        XCTAssertTrue(appState.needsYou.cardsHermesDrew.contains("conduit-push-abc123"))
        if let index = appState.messages.firstIndex(where: { $0.clarify?.requestId == "gateway-rid-1" }),
           var answered = appState.messages[index].clarify {
            answered.questions[0].status = .answered
            appState.messages[index].clarify = answered
        }
        appState.showWaitingQuestionCards()
        XCTAssertEqual(appState.messages.compactMap(\.clarify?.requestId), ["gateway-rid-1"])
    }

    /// The plugin releases its parked copy as soon as Hermes' card wins, so
    /// the copy can read "answered elsewhere" before Hermes' card settles:
    /// it goes then too, and one question shows one card (issue 4683). A
    /// copy this device answered keeps its answer.
    func testAPushCopyReleasedAsAnsweredElsewhereGoesWhenHermesCardIsAnswered() async {
        let harness = makeHarness()
        let appState = harness.appState
        appState.activeSessionId = "stored-a"
        let question = ClarifyQuestion(id: "q0", question: "Which color?",
                                       choices: [ClarifyChoice(label: "Red", value: "Red")])
        var released = ClarifyActivity(requestId: "conduit-push-abc123", questions: [question])
        released.questions[0].status = .expired
        released.isExpired = true
        released.error = "This question was already answered elsewhere."
        var answeredHere = ClarifyActivity(requestId: "conduit-push-def456", questions: [question])
        answeredHere.questions[0].status = .answered
        answeredHere.questions[0].answer = "Red"
        appState.messages = [
            ChatMessage(id: "user-0", role: .user, content: "Paint it", timestamp: "0"),
            ChatMessage(id: "clarify-gateway-rid-1", role: .clarify, content: "Which color?", timestamp: "1",
                        clarify: ClarifyActivity(requestId: "gateway-rid-1", questions: [question])),
            ChatMessage(id: "clarify-conduit-push-abc123", role: .clarify, content: "Which color?",
                        timestamp: "2", clarify: released)
        ]
        var hermesCard = ClarifyActivity(requestId: "gateway-rid-1", questions: [question])
        hermesCard.questions[0].status = .answered
        hermesCard.questions[0].answer = "Red"

        appState.keepQuestionCopiesOut(answeredOn: hermesCard)
        XCTAssertEqual(appState.messages.compactMap(\.clarify?.requestId), ["gateway-rid-1"])

        XCTAssertTrue(AppState.pushCopyGivesWayToHermesCard(released))
        XCTAssertFalse(AppState.pushCopyGivesWayToHermesCard(answeredHere), "an answer given here stays")
    }

    func testAPushCopyGoesWhenHermesCardIsWithdrawnAsAnsweredElsewhere() async {
        // Answered on another device: the plugin releases its copy and
        // Hermes withdraws its card with clarify.expire "resolved".
        let harness = makeHarness()
        let appState = harness.appState
        appState.activeSessionId = "stored-a"
        let question = ClarifyQuestion(id: "q0", question: "Which color?",
                                       choices: [ClarifyChoice(label: "Red", value: "Red")])
        var released = ClarifyActivity(requestId: "conduit-push-abc123", questions: [question])
        released.questions[0].status = .expired
        released.isExpired = true
        released.error = "This question was already answered elsewhere."
        appState.messages = [
            ChatMessage(id: "user-0", role: .user, content: "Paint it", timestamp: "0"),
            ChatMessage(id: "clarify-conduit-push-abc123", role: .clarify, content: "Which color?",
                        timestamp: "1", clarify: released),
            ChatMessage(id: "clarify-gateway-rid-1", role: .clarify, content: "Which color?", timestamp: "2",
                        clarify: ClarifyActivity(requestId: "gateway-rid-1", questions: [question]))
        ]

        appState.expireClarifyRequest(requestId: "gateway-rid-1", reason: "resolved")
        XCTAssertEqual(appState.messages.compactMap(\.clarify?.requestId), ["gateway-rid-1"])
        XCTAssertEqual(appState.messages.last?.clarify?.isExpired, true)

        // A timeout leaves the copy to its Needs you row, which the plugin forgets.
        appState.messages = [
            ChatMessage(id: "user-0", role: .user, content: "Paint it", timestamp: "0"),
            ChatMessage(id: "clarify-conduit-push-abc123", role: .clarify, content: "Which color?",
                        timestamp: "1", clarify: released),
            ChatMessage(id: "clarify-gateway-rid-2", role: .clarify, content: "Which color?", timestamp: "2",
                        clarify: ClarifyActivity(requestId: "gateway-rid-2", questions: [question]))
        ]
        appState.expireClarifyRequest(requestId: "gateway-rid-2", reason: "timeout")
        XCTAssertEqual(appState.messages.compactMap(\.clarify?.requestId), ["conduit-push-abc123", "gateway-rid-2"])
    }

    func testASettledPushCopyFromAnEarlierAskOfTheSameWordsStays() async {
        // The same words asked again in a later turn are a question of their
        // own: Hermes' new card takes only the copies of this ask.
        let harness = makeHarness()
        let appState = harness.appState
        appState.activeSessionId = "stored-a"
        let question = ClarifyQuestion(id: "q0", question: "Which environment?",
                                       choices: [ClarifyChoice(label: "Staging", value: "Staging")])
        var earlier = ClarifyActivity(requestId: "conduit-push-old111", questions: [question])
        earlier.questions[0].status = .expired
        earlier.isExpired = true
        earlier.error = "This question ran out of time."
        var thisAsk = ClarifyActivity(requestId: "conduit-push-new222", questions: [question])
        thisAsk.questions[0].status = .expired
        thisAsk.isExpired = true
        thisAsk.error = "This question was already answered elsewhere."
        appState.messages = [
            ChatMessage(id: "clarify-conduit-push-old111", role: .clarify, content: "Which environment?",
                        timestamp: "1", clarify: earlier),
            ChatMessage(id: "user-2", role: .user, content: "Try again", timestamp: "2"),
            ChatMessage(id: "clarify-conduit-push-new222", role: .clarify, content: "Which environment?",
                        timestamp: "3", clarify: thisAsk)
        ]

        appState.removePushCardsSuperseded(by: ClarifyActivity(requestId: "gateway-rid-2", questions: [question]))
        XCTAssertEqual(appState.messages.compactMap(\.clarify?.requestId), ["conduit-push-old111"],
                       "the earlier ask keeps its card; this ask's settled copy gives way")

        // Nor does an earlier turn's Hermes card take a later turn's copy.
        appState.messages = [
            ChatMessage(id: "user-1", role: .user, content: "Deploy", timestamp: "1"),
            ChatMessage(id: "clarify-gateway-rid-1", role: .clarify, content: "Which environment?", timestamp: "2",
                        clarify: ClarifyActivity(requestId: "gateway-rid-1", questions: [question])),
            ChatMessage(id: "user-3", role: .user, content: "Again", timestamp: "3"),
            ChatMessage(id: "clarify-conduit-push-new222", role: .clarify, content: "Which environment?",
                        timestamp: "4", clarify: thisAsk)
        ]
        appState.removePushCardsSuperseded(by: ClarifyActivity(requestId: "gateway-rid-1", questions: [question]))
        XCTAssertEqual(appState.messages.compactMap(\.clarify?.requestId), ["gateway-rid-1", "conduit-push-new222"])

        // A scheduled turn leaves no message from the user, so nothing tells
        // an earlier ask's settled copy from this one's: it stays.
        appState.messages = [
            ChatMessage(id: "clarify-gateway-rid-0", role: .clarify, content: "Which environment?", timestamp: "1",
                        clarify: ClarifyActivity(requestId: "gateway-rid-0", questions: [question])),
            ChatMessage(id: "clarify-conduit-push-old111", role: .clarify, content: "Which environment?",
                        timestamp: "2", clarify: earlier)
        ]
        appState.removePushCardsSuperseded(by: ClarifyActivity(requestId: "gateway-rid-2", questions: [question]))
        XCTAssertEqual(appState.messages.compactMap(\.clarify?.requestId), ["gateway-rid-0", "conduit-push-old111"])
    }

    func testASettledPushCopyWithAnAnswerStillOnItsWayStays() async {
        // A sibling's release marked it expired while this device's answer
        // was in flight: the copy waits for that answer to settle it.
        let harness = makeHarness()
        let appState = harness.appState
        appState.activeSessionId = "stored-a"
        let question = ClarifyQuestion(id: "q0", question: "Which color?",
                                       choices: [ClarifyChoice(label: "Red", value: "Red")])
        var released = ClarifyActivity(requestId: "conduit-push-abc123", questions: [question])
        released.questions[0].status = .expired
        released.isExpired = true
        appState.messages = [
            ChatMessage(id: "user-0", role: .user, content: "Paint it", timestamp: "0"),
            ChatMessage(id: "clarify-conduit-push-abc123", role: .clarify, content: "Which color?",
                        timestamp: "1", clarify: released)
        ]
        appState.liveClarifySubmissions[appState.clarifySendKey("conduit-push-abc123")] = 1

        appState.removePushCardsSuperseded(by: ClarifyActivity(requestId: "gateway-rid-1", questions: [question]))
        XCTAssertEqual(appState.messages.compactMap(\.clarify?.requestId), ["conduit-push-abc123"])

        appState.liveClarifySubmissions.removeValue(forKey: appState.clarifySendKey("conduit-push-abc123"))
        appState.removePushCardsSuperseded(by: ClarifyActivity(requestId: "gateway-rid-1", questions: [question]))
        XCTAssertEqual(appState.messages.compactMap(\.clarify?.requestId), [], "once its answer settles, it gives way")
    }

    func testAResumeDropsACachedPushCopyOfHermesCard() async {
        // The reported case: the notification's copy is cached, and a resume
        // brings it back beside Hermes' own card for the same question.
        let cacheSuite = "conduit.tests.clarify-resume-supersede-\(UUID().uuidString)"
        guard let cacheDefaults = UserDefaults(suiteName: cacheSuite) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        let cache = SessionPresentationCache(defaults: cacheDefaults)
        defer {
            cache.clear()
            cacheDefaults.removePersistentDomain(forName: cacheSuite)
        }
        let harness = makeHarness(sessionPresentationCache: cache)
        cache.recordPendingDecision(
            ChatMessage(
                id: "clarify-conduit-push-abc123",
                role: .clarify,
                content: "Which color?",
                timestamp: "1",
                clarify: ClarifyActivity(
                    requestId: "conduit-push-abc123",
                    question: "Which color?",
                    choices: [ClarifyChoice(label: "Red", value: "Red")],
                    status: .pending,
                    answer: nil,
                    error: nil
                )
            ),
            profile: "default",
            sessionIDs: ["stored-a"]
        )
        let active = session("stored-a")
        _ = publishRestoration(in: harness, session: active)

        let resumeResult = SessionResumeResult(
            sessionId: "stored-a",
            messages: [
                ChatMessage(
                    id: "clarify-gateway-rid-1",
                    role: .clarify,
                    content: "Which color?",
                    timestamp: "2",
                    clarify: ClarifyActivity(
                        requestId: "gateway-rid-1",
                        questions: [ClarifyQuestion(id: "q0", question: "Which color?",
                                                    choices: [ClarifyChoice(label: "Red", value: "Red")])]
                    )
                )
            ],
            snapshot: SessionRuntimeSnapshot(object: [:])
        )

        XCTAssertTrue(harness.appState.applyChatResume(resumeResult))

        let clarifyCards = harness.appState.messages.filter { $0.role == .clarify }
        XCTAssertEqual(clarifyCards.map { $0.clarify?.requestId }, ["gateway-rid-1"])
        let restored = cache.merge(
            [],
            profile: "default",
            sessionIDs: ["stored-a"],
            includePendingClarifications: true
        )
        XCTAssertFalse(
            restored.contains { $0.clarify?.requestId == "conduit-push-abc123" },
            "The dropped copy must not come back on the next resume"
        )
    }

    func testAnErroredPushCopyGivesWayToHermesCard() async {
        // A copy whose relay answer failed is still answerable, so it would
        // be a second card for the same question.
        let harness = makeHarness()
        harness.appState.activeSessionId = "stored-a"
        harness.appState.messages = [
            ChatMessage(
                id: "clarify-conduit-push-abc123",
                role: .clarify,
                content: "Which color?",
                timestamp: "1",
                clarify: ClarifyActivity(
                    requestId: "conduit-push-abc123",
                    question: "Which color?",
                    choices: [ClarifyChoice(label: "Red", value: "Red")],
                    status: .error,
                    answer: nil,
                    error: "Couldn't send"
                )
            )
        ]

        harness.appState.handleStreamEvent(.clarify(
            sessionId: "stored-a",
            activity: ClarifyActivity(
                requestId: "gateway-rid-1",
                questions: [ClarifyQuestion(id: "q0", question: "Which color?",
                                            choices: [ClarifyChoice(label: "Red", value: "Red")])]
            )
        ))

        let clarifyCards = harness.appState.messages.filter { $0.role == .clarify }
        XCTAssertEqual(clarifyCards.map { $0.clarify?.requestId }, ["gateway-rid-1"])
    }

    func testLiveClarifyEventSupersedesMixedExpiredPendingPushCard() async {
        let harness = makeHarness()
        harness.appState.activeSessionId = "stored-a"
        let pushed = ClarifyActivity(
            requestId: "conduit-push-mixed",
            questions: [
                ClarifyQuestion(id: "old", question: "Which color?", choices: [], status: .expired),
                ClarifyQuestion(id: "active", question: "Which region?", choices: [], status: .pending)
            ]
        )
        XCTAssertEqual(pushed.status, .expired)
        XCTAssertEqual(pushed.presentationStatus, .pending)
        harness.appState.messages = [
            ChatMessage(
                id: "clarify-conduit-push-mixed",
                role: .clarify,
                content: pushed.displayQuestion,
                timestamp: "1",
                clarify: pushed
            )
        ]

        harness.appState.handleStreamEvent(
            .clarify(
                sessionId: "stored-a",
                activity: ClarifyActivity(
                    requestId: "gateway-rid-mixed",
                    questions: [
                        ClarifyQuestion(id: "color", question: "Which color?", choices: []),
                        ClarifyQuestion(id: "region", question: "Which region?", choices: [])
                    ]
                )
            )
        )

        let cards = harness.appState.messages.filter { $0.role == .clarify }
        XCTAssertEqual(cards.count, 1, "An answerable mixed push card must be superseded by the live batch")
        XCTAssertEqual(cards.first?.clarify?.requestId, "gateway-rid-mixed")
    }

    func testLiveClarifyEventSupersedeMatchesNormalizedQuestion() async {
        // The push question is flattened plugin-side while the live event
        // carries the gateway's text; formatting drift (whitespace, case)
        // must not defeat the supersede and render two answerable cards.
        let harness = makeHarness()
        harness.appState.activeSessionId = "stored-a"
        harness.appState.messages = [
            ChatMessage(
                id: "clarify-conduit-push-abc123",
                role: .clarify,
                content: "  Which Color?  ",
                timestamp: "1",
                clarify: ClarifyActivity(
                    requestId: "conduit-push-abc123",
                    question: "  Which Color?  ",
                    choices: [ClarifyChoice(label: "Red", value: "Red")],
                    status: .pending,
                    answer: nil,
                    error: nil
                )
            )
        ]

        harness.appState.handleStreamEvent(
            .clarify(
                sessionId: "stored-a",
                activity: ClarifyActivity(
                    requestId: "gateway-rid-1",
                    questions: [
                        ClarifyQuestion(id: "q0", question: "which color?", choices: [ClarifyChoice(label: "Red", value: "Red")])
                    ]
                )
            )
        )

        let clarifyCards = harness.appState.messages.filter { $0.role == .clarify }
        XCTAssertEqual(clarifyCards.count, 1, "Formatting drift must not defeat the supersede")
        XCTAssertEqual(clarifyCards.first?.clarify?.requestId, "gateway-rid-1")
    }

    func testLiveClarifyEventEvictsSupersededPushCardFromCache() async {
        // The supersede must evict the push card from the presentation cache,
        // not just the in-memory transcript: the flush re-appends still-pending
        // stored cards, and the ids can never dedupe (gateway vs plugin-minted),
        // so an in-memory-only removal would resurface as a duplicate
        // answerable card after the next cold-start resume.
        let cacheSuite = "conduit.tests.clarify-supersede-cache-\(UUID().uuidString)"
        guard let cacheDefaults = UserDefaults(suiteName: cacheSuite) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        let cache = SessionPresentationCache(defaults: cacheDefaults)
        defer {
            cache.clear()
            cacheDefaults.removePersistentDomain(forName: cacheSuite)
        }
        let harness = makeHarness(sessionPresentationCache: cache)
        harness.appState.activeSessionId = "stored-a"
        harness.appState.messages = [
            ChatMessage(
                id: "clarify-conduit-push-abc123",
                role: .clarify,
                content: "Which color?",
                timestamp: "1",
                clarify: ClarifyActivity(
                    requestId: "conduit-push-abc123",
                    question: "Which color?",
                    choices: [ClarifyChoice(label: "Red", value: "Red")],
                    status: .pending,
                    answer: nil,
                    error: nil
                )
            )
        ]
        cache.recordPendingDecision(
            harness.appState.messages[0],
            profile: harness.appState.activeProfile,
            sessionIDs: ["stored-a"]
        )

        harness.appState.handleStreamEvent(
            .clarify(
                sessionId: "stored-a",
                activity: ClarifyActivity(
                    requestId: "gateway-rid-1",
                    questions: [
                        ClarifyQuestion(id: "q0", question: "Which color?", choices: [ClarifyChoice(label: "Red", value: "Red")])
                    ]
                )
            )
        )

        XCTAssertEqual(harness.appState.messages.filter { $0.role == .clarify }.count, 1)
        let restored = cache.merge(
            [],
            profile: harness.appState.activeProfile,
            sessionIDs: ["stored-a"],
            includePendingClarifications: true
        )
        XCTAssertFalse(
            restored.contains { $0.clarify?.requestId == "conduit-push-abc123" },
            "The superseded push card must not resurface from the cache after a cold restart"
        )
    }

    func testLiveClarifyEventPreservesAnsweredPushCardHistory() async {
        let harness = makeHarness()
        harness.appState.activeSessionId = "stored-a"
        harness.appState.messages = [
            ChatMessage(
                id: "clarify-conduit-push-abc123",
                role: .clarify,
                content: "Which color?",
                timestamp: "1",
                clarify: ClarifyActivity(
                    requestId: "conduit-push-abc123",
                    question: "Which color?",
                    choices: [ClarifyChoice(label: "Red", value: "Red")],
                    status: .answered,
                    answer: "Red",
                    error: nil
                )
            )
        ]

        harness.appState.handleStreamEvent(
            .clarify(
                sessionId: "stored-a",
                activity: ClarifyActivity(
                    requestId: "gateway-rid-2",
                    questions: [
                        ClarifyQuestion(id: "q0", question: "Which color?", choices: [ClarifyChoice(label: "Red", value: "Red")])
                    ]
                )
            )
        )

        // Resolved history stays: an earlier answered card is not deleted by a
        // later clarify with identical text.
        let clarifyCards = harness.appState.messages.filter { $0.role == .clarify }
        XCTAssertEqual(clarifyCards.count, 2)
        XCTAssertTrue(clarifyCards.contains { $0.clarify?.status == .answered && $0.clarify?.questions.first?.answer == "Red" })
        XCTAssertTrue(clarifyCards.contains { $0.clarify?.requestId == "gateway-rid-2" })
    }

    func testRelayClarifyAnswerRoutedWithoutGatewayClient() async {
        // Answering a relay-delivered clarify must not require the gateway
        // client: the relay answer needs only the relay registration, and a
        // push just-resumed session is exactly when the gateway client may
        // still be nil. (Unpaired in tests, so the relay call surfaces its
        // own error rather than the gateway-unavailable one.)
        //
        // Isolated presentation cache: respondToClarify flushes the card, and
        // since errored clarifies count as unresolved decisions, a shared
        // cache would leak this card into later tests' resume merges.
        let cacheSuite = "conduit.tests.relay-clarify-no-client-\(UUID().uuidString)"
        guard let cacheDefaults = UserDefaults(suiteName: cacheSuite) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        let cache = SessionPresentationCache(defaults: cacheDefaults)
        defer {
            cache.clear()
            cacheDefaults.removePersistentDomain(forName: cacheSuite)
        }
        let harness = makeHarness(sessionPresentationCache: cache)
        harness.appState.activeSessionId = "stored-a"
        harness.appState.messages = [
            ChatMessage(
                id: "clarify-conduit-push-abc123",
                role: .clarify,
                content: "Which color?",
                timestamp: "1",
                clarify: ClarifyActivity(
                    requestId: "conduit-push-abc123",
                    question: "Which color?",
                    choices: [ClarifyChoice(label: "Red", value: "Red")],
                    status: .pending,
                    answer: nil,
                    error: nil
                )
            )
        ]
        harness.appState.client = nil

        await harness.appState.respondToClarify(requestId: "conduit-push-abc123", answer: "Red")

        let card = harness.appState.messages.first { $0.role == .clarify }
        XCTAssertEqual(card?.clarify?.status, .error)
        XCTAssertEqual(
            card?.clarify?.questions.first?.error,
            "This iPhone isn't set up to answer from notifications. Set it up again in Settings > Notifications.",
            "The relay path must run before the gateway-client guard and surface relay errors"
        )
    }

    func testNotificationDecisionWithMismatchedSessionKeyIsNotRecorded() async {
        let cacheSuite = "conduit.tests.notification-decision-mismatch-\(UUID().uuidString)"
        guard let cacheDefaults = UserDefaults(suiteName: cacheSuite) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        let cache = SessionPresentationCache(defaults: cacheDefaults)
        defer {
            cache.clear()
            cacheDefaults.removePersistentDomain(forName: cacheSuite)
        }
        let transcript = [
            ChatMessage(id: "a1", role: .assistant, content: "Prior turn text", timestamp: "1")
        ]
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [self.session("stored-a")] },
                openSession: { _, sessionID, _ in
                    SessionResumeResult(
                        sessionId: sessionID,
                        messages: transcript,
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                },
                refreshContext: { _, _ in }
            ),
            sessionPresentationCache: cache
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.connection = connection
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.sessions = [session("stored-a")]
        harness.appState.activeSessionId = "stored-a"
        harness.appState.messages = transcript

        let opened = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(
                profile: nil,
                sessionId: "stored-a",
                type: "approval.needed",
                decision: .approval(
                    sessionKey: "some-other-session",
                    description: "Not this session's approval",
                    choices: ["once", "deny"]
                )
            )
        )

        XCTAssertTrue(opened)
        XCTAssertFalse(
            harness.appState.messages.contains { $0.role == .approval },
            "A decision whose session key does not match the routed session must not be recorded"
        )
    }

    func testStaleSameTokenSyncCannotSettleNewerOpeningReconciliation() async {
        let staleCatalogGate = ControlledSuspension()
        let newerOpenGate = ControlledSuspension()
        var catalogLoadCount = 0
        let currentMessages = [
            ChatMessage(id: "current", role: .assistant, content: "Current", timestamp: "2")
        ]
        let harness = makeHarness(
            behavior: .latestActivity,
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in
                    catalogLoadCount += 1
                    if catalogLoadCount == 1 {
                        await staleCatalogGate.suspend()
                        return [self.session("stored-stale")]
                    }
                    return [self.session("stored-current")]
                },
                openSession: { _, sessionID, _ in
                    if sessionID == "stored-current" {
                        await newerOpenGate.suspend()
                    }
                    return SessionResumeResult(
                        sessionId: sessionID,
                        messages: currentMessages,
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.sessions = [session("stored-a")]
        harness.appState.activeSessionId = "stored-a"
        let automaticWork = harness.appState.beginAutomaticChatResumeWork()
        let reconciliation = harness.appState.beginReconciliation()

        let staleSync = Task { @MainActor in
            await harness.appState.syncSession(
                purpose: .automaticReturn,
                using: reconciliation,
                automaticWorkToken: automaticWork
            )
        }
        await staleCatalogGate.waitUntilSuspended()

        let newerSync = Task { @MainActor in
            await harness.appState.syncSession(
                purpose: .automaticReturn,
                using: reconciliation,
                automaticWorkToken: automaticWork
            )
        }
        await newerOpenGate.waitUntilSuspended()
        XCTAssertTrue(harness.appState.activeChatScrollSessionIdentity.isReconciling)
        harness.appState.handleStreamEvent(
            .contextUpdate(sessionId: "stored-current", percent: 42, used: 42, max: 100)
        )
        XCTAssertNotEqual(harness.appState.runtime.contextUsed, 42)

        staleCatalogGate.resume()
        await staleSync.value

        XCTAssertTrue(harness.appState.activeChatScrollSessionIdentity.isReconciling)
        XCTAssertEqual(harness.appState.activeSessionId, "stored-a")
        XCTAssertNotEqual(harness.appState.runtime.contextUsed, 42)

        newerOpenGate.resume()
        await newerSync.value

        XCTAssertFalse(harness.appState.activeChatScrollSessionIdentity.isReconciling)
        XCTAssertEqual(harness.appState.activeSessionId, "stored-current")
        XCTAssertEqual(harness.appState.messages, currentMessages)
        XCTAssertEqual(harness.appState.runtime.contextUsed, 42)
    }

    func testCancellingSceneReconnectTaskWhileMintingIgnoresLateSignInFailure() async {
        let mintGate = ControlledSuspension()
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                mintTicket: { _ in
                    await mintGate.suspend()
                    throw DashboardTicketBridgeError.signInRequired
                }
            )
        )
        let savedConnection = HermesConnection(
            baseUrl: "https://one.example",
            ticket: "saved-ticket"
        )
        let originalClient = HermesClient(connection: savedConnection, profile: "default")
        harness.appState.connection = savedConnection
        harness.appState.client = originalClient
        harness.appState.showLogin = false

        let sceneReconnect = harness.appState.handleScenePhase(.active)
        await mintGate.waitUntilSuspended()
        XCTAssertTrue(harness.appState.isConnecting)

        harness.appState.handleScenePhase(.background)
        mintGate.resume()
        await sceneReconnect?.value

        XCTAssertFalse(harness.appState.showLogin)
        XCTAssertEqual(harness.appState.connection, savedConnection)
        XCTAssertTrue(harness.appState.client === originalClient)
        XCTAssertFalse(harness.appState.isConnecting)
        XCTAssertEqual(harness.appState.turnState, .idle)
    }

    func testSameEpochAutomaticSyncAttemptCannotOverwriteNewerAttempt() async {
        let staleCatalogGate = ControlledSuspension()
        var catalogLoadCount = 0
        let staleMessages = [
            ChatMessage(id: "stale", role: .assistant, content: "Stale", timestamp: "1")
        ]
        let currentMessages = [
            ChatMessage(id: "current", role: .assistant, content: "Current", timestamp: "2")
        ]
        let harness = makeHarness(
            behavior: .latestActivity,
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in
                    catalogLoadCount += 1
                    if catalogLoadCount == 1 {
                        await staleCatalogGate.suspend()
                        return [self.session("stored-stale")]
                    }
                    return [self.session("stored-current")]
                },
                openSession: { _, sessionID, _ in
                    SessionResumeResult(
                        sessionId: sessionID,
                        messages: sessionID == "stored-current" ? currentMessages : staleMessages,
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.sessions = [session("stored-a")]
        harness.appState.activeSessionId = "stored-a"
        let automaticWork = harness.appState.beginAutomaticChatResumeWork()
        let reconciliation = harness.appState.beginReconciliation()

        let staleSync = Task { @MainActor in
            await harness.appState.syncSession(
                purpose: .automaticReturn,
                using: reconciliation,
                automaticWorkToken: automaticWork
            )
        }
        await staleCatalogGate.waitUntilSuspended()

        await harness.appState.syncSession(
            purpose: .automaticReturn,
            using: reconciliation,
            automaticWorkToken: automaticWork
        )
        XCTAssertEqual(harness.appState.activeSessionId, "stored-current")
        XCTAssertEqual(harness.appState.messages, currentMessages)

        staleCatalogGate.resume()
        await staleSync.value

        XCTAssertEqual(harness.appState.sessions.map(\.id), ["stored-current"])
        XCTAssertEqual(harness.appState.activeSessionId, "stored-current")
        XCTAssertEqual(harness.appState.messages, currentMessages)
    }

    func testAuthoritativeEmptyTranscriptSettlesFromScopedRevisionZeroLayout() async {
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                openSession: { _, sessionID, _ in
                    SessionResumeResult(
                        sessionId: sessionID,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        let sessionA = session("stored-a")
        let sessionB = session("stored-b")
        let keyA = ChatScrollSessionKey(profile: "default", sessionID: sessionA.id)
        let keyB = ChatScrollSessionKey(profile: "default", sessionID: sessionB.id)
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        harness.appState.sessions = [sessionA, sessionB]
        harness.appState.activeSessionId = sessionA.id
        harness.appState.installChatViewportSnapshotProvider(id: UUID()) {
            ChatRenderedViewportSnapshot(
                sessionKey: keyA,
                snapshot: ChatScrollSnapshot(anchorMessageID: "old-anchor", followsLatest: false)
            )
        }

        let openedEmptySession = await harness.appState.openSession(sessionB.id)
        XCTAssertTrue(openedEmptySession)
        harness.appState.chatViewportLayoutDidSettle(
            sessionKey: keyB,
            transitionGeneration: harness.appState.chatViewportTransitionGeneration,
            transcriptRevision: harness.appState.chatTranscriptRevision,
            renderRevision: 0,
            receivedScopedPreference: true
        )
        harness.appState.recordChatViewport(.latest, for: keyB)
        harness.appState.flushChatResumeViewport()

        XCTAssertEqual(harness.store.snapshot(for: keyB), .latest)
    }

    func testPostAuthoritativeTranscriptMutationAdvancesExpectedLayoutRevision() async {
        let appReference = WeakAppStateReference()
        let oldMessages = [
            ChatMessage(id: "old", role: .assistant, content: "Old", timestamp: "1")
        ]
        let authoritativeMessages = [
            ChatMessage(id: "new", role: .assistant, content: "New", timestamp: "2")
        ]
        let lateMessage = ChatMessage(
            id: "late",
            role: .assistant,
            content: "Late authoritative event",
            timestamp: "3"
        )
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                openSession: { _, sessionID, _ in
                    SessionResumeResult(
                        sessionId: sessionID,
                        messages: authoritativeMessages,
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                },
                afterResumeApplied: { _, _ in
                    appReference.value?.messages.append(lateMessage)
                }
            )
        )
        appReference.value = harness.appState
        let active = session("stored-a")
        let key = ChatScrollSessionKey(profile: "default", sessionID: active.id)
        let captured = ChatScrollSnapshot(anchorMessageID: "old-anchor", followsLatest: false)
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        harness.appState.sessions = [active]
        harness.appState.activeSessionId = active.id
        harness.appState.messages = oldMessages
        harness.appState.installChatViewportSnapshotProvider(id: UUID()) {
            ChatRenderedViewportSnapshot(sessionKey: key, snapshot: captured)
        }

        await harness.appState.refreshActiveSession()
        let generation = harness.appState.chatViewportTransitionGeneration
        let currentRevision = harness.appState.chatTranscriptRevision
        XCTAssertEqual(harness.appState.messages, authoritativeMessages + [lateMessage])

        harness.appState.chatViewportLayoutDidSettle(
            sessionKey: key,
            transitionGeneration: generation,
            transcriptRevision: currentRevision - 1,
            renderRevision: 8,
            receivedScopedPreference: true
        )
        harness.appState.recordChatViewport(.latest, for: key)
        harness.appState.flushChatResumeViewport()
        XCTAssertEqual(harness.store.snapshot(for: key), captured)

        harness.appState.chatViewportLayoutDidSettle(
            sessionKey: key,
            transitionGeneration: generation,
            transcriptRevision: currentRevision,
            renderRevision: 9,
            receivedScopedPreference: true
        )
        harness.appState.recordChatViewport(.latest, for: key)
        harness.appState.flushChatResumeViewport()
        XCTAssertEqual(harness.store.snapshot(for: key), .latest)
    }

    /// The context meter's read goes on beside an open: the open settles
    /// and says it opened while the read is still out (issue 1824).
    func testAnOpenDoesNotWaitForTheContextRead() async {
        let contextGate = ControlledSuspension()
        let messagesB = [
            ChatMessage(id: "b", role: .assistant, content: "B", timestamp: "1")
        ]
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [self.session("stored-b")] },
                openSession: { _, sessionID, _ in
                    SessionResumeResult(
                        sessionId: sessionID,
                        messages: messagesB,
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in await contextGate.suspend() }
            )
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.connection = connection
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.sessions = [session("stored-b")]

        let opened = await harness.appState.openSession("stored-b")

        XCTAssertTrue(opened)
        XCTAssertEqual(harness.appState.messages, messagesB)
        XCTAssertFalse(harness.appState.activeChatScrollSessionIdentity.isReconciling, "The open settled")
        await contextGate.waitUntilSuspended()
        contextGate.resume()
    }

    func testNotificationOpenLaidOutDuringItsContextRefreshStillOpened() async {
        // On screen, the chat lays out the resumed transcript while the open
        // still waits on its context refresh, which ends the viewport
        // transition. That is this open finishing, not a newer navigation:
        // a call from Hermes (#449) opens voice only after an open that says
        // it opened.
        let appReference = WeakAppStateReference()
        let messagesB = [
            ChatMessage(id: "b", role: .assistant, content: "B", timestamp: "1")
        ]
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [self.session("stored-b")] },
                openSession: { _, sessionID, _ in
                    SessionResumeResult(
                        sessionId: sessionID,
                        messages: messagesB,
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                },
                afterResumeApplied: { _, _ in
                    guard let app = appReference.value,
                          let key = app.activeChatScrollSessionIdentity.canonicalSessionKey
                            ?? app.activeSessionId.map({ ChatScrollSessionKey(profile: app.activeProfile, sessionID: $0) })
                    else { return }
                    app.chatViewportLayoutDidSettle(
                        sessionKey: key,
                        transitionGeneration: app.chatViewportTransitionGeneration,
                        transcriptRevision: app.chatTranscriptRevision,
                        renderRevision: 1,
                        receivedScopedPreference: true
                    )
                }
            )
        )
        appReference.value = harness.appState
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.connection = connection
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.sessions = [session("stored-a")]
        harness.appState.activeSessionId = "stored-a"

        let opened = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(profile: nil, sessionId: "stored-b", type: nil)
        )

        XCTAssertTrue(opened, "The chat laying out its own transcript is the open finishing")
        XCTAssertEqual(harness.appState.activeSessionId, "stored-b")
        XCTAssertEqual(harness.appState.messages, messagesB)
    }

    func testCrossProfileCallOpenKeepsItsTransitionUntilTheChatLaysOut() async {
        // A call can name a profile other than the one on screen (#449). The
        // open lends its viewport transition to the profile switch, and the
        // switch leaves it with the open: the chat opens, and its scroll
        // position is recorded only once it has laid out.
        let workSession = session("work-session", profile: "work")
        let workMessages = [
            ChatMessage(id: "work-message", role: .assistant, content: "Work", timestamp: "2")
        ]
        let fixture = makeCrossProfileCallFixture(
            workCatalog: { return [workSession] },
            workMessages: workMessages
        )
        defer { PushNotificationService.shared.clearPendingTarget(fixture.target) }

        let opened = await fixture.appState.openNotificationTarget(fixture.target)

        XCTAssertTrue(opened, "A call for another profile opens its chat")
        XCTAssertEqual(fixture.appState.activeProfile, "work")
        XCTAssertEqual(fixture.appState.activeSessionId, workSession.id)
        XCTAssertEqual(fixture.appState.messages, workMessages)
        fixture.appState.recordChatViewport(.latest, for: fixture.workKey)
        fixture.appState.flushChatResumeViewport()
        XCTAssertNil(
            fixture.store.snapshot(for: fixture.workKey),
            "The viewport stays frozen until the opened chat lays out"
        )

        fixture.appState.chatViewportLayoutDidSettle(
            sessionKey: fixture.workKey,
            transitionGeneration: fixture.appState.chatViewportTransitionGeneration,
            transcriptRevision: fixture.appState.chatTranscriptRevision,
            renderRevision: 1,
            receivedScopedPreference: true
        )
        fixture.appState.recordChatViewport(.latest, for: fixture.workKey)
        fixture.appState.flushChatResumeViewport()
        XCTAssertEqual(fixture.store.snapshot(for: fixture.workKey), .latest)
    }

    func testCrossProfileCallOpenThatGivesUpAfterTheSwitchReleasesTheViewport() async {
        // The switch marks the lent transition as replaced but replaces no
        // transcript, so an open that stops after it (here the work chat list
        // fails to load) releases the viewport itself.
        let fixture = makeCrossProfileCallFixture(
            workCatalog: { throw ControlledLifecycleError.failed },
            workMessages: []
        )
        defer { PushNotificationService.shared.clearPendingTarget(fixture.target) }

        let opened = await fixture.appState.openNotificationTarget(fixture.target)

        XCTAssertFalse(opened)
        XCTAssertEqual(fixture.appState.activeProfile, "work")
        fixture.appState.recordChatViewport(.latest, for: fixture.workKey)
        fixture.appState.flushChatResumeViewport()
        XCTAssertEqual(
            fixture.store.snapshot(for: fixture.workKey),
            .latest,
            "An open that gave up must not leave the viewport frozen"
        )
    }

    func testChatLinkStopsBeforeTheProfileSwitchWhenACallStartedMeanwhile() async {
        // A call from Hermes needs no tap, so one can ring while a chat
        // link's open waits on the gateway: on its bot checks, or on the
        // switch's own ticket. The link then stops short of the profile
        // switch, which would end the call.
        for duringTicket in [false, true] {
            let defaultSession = session("default-session")
            let appReference = WeakAppStateReference()
            let harness = makeHarness(
                lifecycleOperations: ChatResumeLifecycleOperations(
                    connectClient: { _ in },
                    loadCatalog: { _, _ in [defaultSession] },
                    mintTicket: { _ in
                        if duringTicket { appReference.value?.isNativeHermesCallActive = true }
                        return "profile-ticket"
                    },
                    refreshContext: { _, _ in },
                    loadProfiles: {},
                    loadBusyInputMode: { _ in },
                    loadProfileDisplayPreferences: {},
                    loadSlashCommands: {},
                    botRoster: { _ in
                        if !duringTicket { appReference.value?.isNativeHermesCallActive = true }
                        return BotRosterSnapshot(bots: [], supportsBotProtocol: false)
                    },
                    findBotChat: { _, _ in [] }
                )
            )
            appReference.value = harness.appState
            let connection = HermesConnection(baseUrl: "https://127.0.0.1:1", ticket: "saved-ticket")
            harness.appState.connection = connection
            harness.appState.client = HermesClient(connection: connection, profile: "default")
            harness.appState.isConnected = true
            harness.appState.showLogin = false
            harness.appState.sessions = [defaultSession]
            harness.appState.activeSessionId = defaultSession.id
            let target = ConduitNotificationTarget(
                profile: "work",
                sessionId: "work-session",
                type: nil,
                isChatLink: true
            )

            let opened = await harness.appState.openNotificationTarget(target)

            XCTAssertFalse(opened, "call started during the ticket: \(duringTicket)")
            XCTAssertEqual(harness.appState.activeProfile, "default")
            XCTAssertEqual(harness.appState.activeSessionId, defaultSession.id)
            XCTAssertEqual(harness.appState.connection, connection)
            XCTAssertEqual(
                harness.appState.pinSyncNotice?.message,
                AppLocalization.string("End the call to open a chat in another profile.")
            )
        }
    }

    func testCallFromHermesForAnotherProfileStillSwitchesDuringItsCall() async {
        // A call's own open (answered, or its Talk button) runs while its
        // CallKit call does, and switches, unlike a notification or a link.
        let workSession = session("work-session", profile: "work")
        let fixture = makeCrossProfileCallFixture(
            workCatalog: { return [workSession] },
            workMessages: []
        )
        defer { PushNotificationService.shared.clearPendingTarget(fixture.target) }
        fixture.appState.isNativeHermesCallActive = true

        let opened = await fixture.appState.openNotificationTarget(fixture.target)

        XCTAssertTrue(opened, "A call for another profile opens its chat during its call")
        XCTAssertEqual(fixture.appState.activeProfile, "work")
        XCTAssertEqual(fixture.appState.activeSessionId, workSession.id)
    }

    func testNotificationWaitsForTheCallBeforeTheProfileSwitch() async {
        // A notification from another profile, tapped during a call or with
        // one ringing in while its open waits on the gateway (its bot checks,
        // or the switch's own ticket, whether or not that ticket comes),
        // stops short of the profile switch, which would end the call, and
        // says over the screen that it opens when the call ends. So does one
        // whose bot checks fail during the call: retried now, it could run
        // out of time before the call ends. With no call, a ticket that
        // fails says so and leaves the connection as it is, and a failed
        // check is retried.
        enum CallStarts { case beforeTheTap, duringBotChecks, duringTicket, never }
        enum CheckFails { case none, roster, lookup }
        let cases: [(CallStarts, Bool, CheckFails)] = [
            (.beforeTheTap, false, .none), (.duringBotChecks, false, .none), (.duringTicket, false, .none),
            (.duringTicket, true, .none), (.never, true, .none),
            (.beforeTheTap, false, .roster), (.duringBotChecks, false, .lookup), (.never, false, .roster),
            (.never, false, .lookup),
        ]
        for (callStarts, ticketFails, checkFails) in cases {
            let defaultSession = session("default-session")
            let appReference = WeakAppStateReference()
            let harness = makeHarness(
                lifecycleOperations: ChatResumeLifecycleOperations(
                    connectClient: { _ in },
                    loadCatalog: { _, _ in [defaultSession] },
                    mintTicket: { _ in
                        if callStarts == .duringTicket { appReference.value?.isNativeHermesCallActive = true }
                        if ticketFails { throw URLError(.timedOut) }
                        return "profile-ticket"
                    },
                    refreshContext: { _, _ in },
                    loadProfiles: {},
                    loadBusyInputMode: { _ in },
                    loadProfileDisplayPreferences: {},
                    loadSlashCommands: {},
                    botRoster: { _ in
                        if callStarts == .duringBotChecks { appReference.value?.isNativeHermesCallActive = true }
                        if checkFails == .roster { throw URLError(.timedOut) }
                        return BotRosterSnapshot(bots: [], supportsBotProtocol: false)
                    },
                    findBotChat: { _, _ in
                        if checkFails == .lookup { throw URLError(.timedOut) }
                        return []
                    }
                )
            )
            appReference.value = harness.appState
            let connection = HermesConnection(baseUrl: "https://127.0.0.1:1", ticket: "saved-ticket")
            harness.appState.connection = connection
            harness.appState.client = HermesClient(connection: connection, profile: "default")
            harness.appState.isConnected = true
            harness.appState.showLogin = false
            harness.appState.sessions = [defaultSession]
            harness.appState.activeSessionId = defaultSession.id
            harness.appState.isNativeHermesCallActive = callStarts == .beforeTheTap
            let target = ConduitNotificationTarget(
                profile: "work",
                sessionId: "work-session",
                type: "response.ready"
            )

            let outcome = await harness.appState.openNotificationTargetOutcome(target)

            let label = "call starts: \(callStarts), ticket fails: \(ticketFails), check fails: \(checkFails)"
            let unverified = AppLocalization.string(
                "Could not verify that workspace for this notification. Reconnect and try again."
            )
            let expected: AppState.NotificationOpenOutcome = callStarts != .never
                ? .afterCall
                : (checkFails == .none ? .retry : .unverified(unverified))
            XCTAssertEqual(outcome, expected, label)
            XCTAssertEqual(harness.appState.activeProfile, "default", label)
            XCTAssertEqual(harness.appState.activeSessionId, defaultSession.id, label)
            XCTAssertEqual(harness.appState.connection, connection, label)
            if callStarts == .never, checkFails != .none {
                // The route says why once its retries run out.
                XCTAssertNil(harness.appState.errorMessage, label)
                XCTAssertNil(harness.appState.pinSyncNotice, label)
            } else if callStarts == .never {
                // Said over the screen too: the composer shows its error line
                // only while it's locked.
                let failed = AppLocalization.string(
                    "Could not switch workspace: \(UserFacingError.message(for: URLError(.timedOut)))"
                )
                XCTAssertEqual(harness.appState.errorMessage, failed, label)
                XCTAssertEqual(harness.appState.pinSyncNotice?.message, failed, label)
                // The route's retry fails the same way: said once while it's up.
                let notice = harness.appState.pinSyncNotice?.id
                let retried = await harness.appState.openNotificationTargetOutcome(target)
                XCTAssertEqual(retried, .retry, label)
                XCTAssertEqual(harness.appState.pinSyncNotice?.id, notice, label)
            } else {
                XCTAssertEqual(
                    harness.appState.pinSyncNotice?.message,
                    AppLocalization.string("This notification opens in the other profile when the call ends."),
                    label
                )
                XCTAssertNil(harness.appState.errorMessage, label)
            }
        }
    }

    /// Conduit on the default profile with a call answered for a chat on the
    /// work profile, routed the way an on-screen answer is: the pending
    /// target keeps the switch's own sync from resuming a chat.
    private func makeCrossProfileCallFixture(
        workCatalog: @escaping () throws -> [SessionSummary],
        workMessages: [ChatMessage]
    ) -> (
        appState: AppState,
        store: ChatResumeStore,
        target: ConduitNotificationTarget,
        workKey: ChatScrollSessionKey
    ) {
        let defaultSession = session("default-session")
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                connectClient: { _ in },
                loadCatalog: { client, _ in
                    if (client.profile ?? "default") == "work" {
                        return try workCatalog()
                    }
                    return [defaultSession]
                },
                mintTicket: { _ in "profile-ticket" },
                openSession: { client, sessionID, _ in
                    SessionResumeResult(
                        sessionId: sessionID,
                        messages: (client.profile ?? "default") == "work" ? workMessages : [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in },
                loadProfiles: {},
                loadBusyInputMode: { _ in },
                loadProfileDisplayPreferences: {},
                loadSlashCommands: {},
                botRoster: { _ in BotRosterSnapshot(bots: [], supportsBotProtocol: false) },
                findBotChat: { _, _ in [] }
            )
        )
        let connection = HermesConnection(baseUrl: "https://127.0.0.1:1", ticket: "saved-ticket")
        harness.appState.connection = connection
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.isConnected = true
        harness.appState.showLogin = false
        harness.appState.sessions = [defaultSession]
        harness.appState.activeSessionId = defaultSession.id
        let call = HermesCallRequest(id: "", kind: .done, title: "Deploy", sessionIDs: ["work-session"])
        let target = ConduitNotificationTarget(
            profile: "work",
            sessionId: "work-session",
            type: HermesCallRequest.type,
            call: call
        )
        PushNotificationService.shared.routeAnsweredHermesCall(target)
        return (
            harness.appState,
            harness.store,
            target,
            ChatScrollSessionKey(profile: "work", sessionID: "work-session")
        )
    }

    func testStaleNotificationContinuationCannotSupersedeNewerSessionTransition() async {
        let notificationCatalogGate = ControlledSuspension()
        let messagesB = [
            ChatMessage(id: "b", role: .assistant, content: "B", timestamp: "1")
        ]
        let messagesC = [
            ChatMessage(id: "c", role: .assistant, content: "C", timestamp: "2")
        ]
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in
                    await notificationCatalogGate.suspend()
                    return [self.session("stored-b")]
                },
                openSession: { _, sessionID, _ in
                    SessionResumeResult(
                        sessionId: sessionID,
                        messages: sessionID == "stored-c" ? messagesC : messagesB,
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        let sessionA = session("stored-a")
        let sessionC = session("stored-c")
        let keyC = ChatScrollSessionKey(profile: "default", sessionID: sessionC.id)
        let connection = HermesConnection(
            baseUrl: "https://one.example",
            ticket: "ticket"
        )
        harness.appState.connection = connection
        harness.appState.client = HermesClient(
            connection: connection,
            profile: "default"
        )
        harness.appState.sessions = [sessionA, sessionC]
        harness.appState.activeSessionId = sessionA.id

        let notification = Task { @MainActor in
            await harness.appState.openNotificationTarget(
                ConduitNotificationTarget(profile: nil, sessionId: "stored-b", type: nil)
            )
        }
        await notificationCatalogGate.waitUntilSuspended()

        let openedNewerSession = await harness.appState.openSession(sessionC.id)
        XCTAssertTrue(openedNewerSession)
        harness.appState.chatViewportLayoutDidSettle(
            sessionKey: keyC,
            transitionGeneration: harness.appState.chatViewportTransitionGeneration,
            transcriptRevision: harness.appState.chatTranscriptRevision,
            renderRevision: 4,
            receivedScopedPreference: true
        )
        notificationCatalogGate.resume()
        let openedNotification = await notification.value
        XCTAssertFalse(openedNotification)

        XCTAssertEqual(harness.appState.activeSessionId, sessionC.id)
        XCTAssertEqual(harness.appState.messages, messagesC)
        XCTAssertEqual(harness.appState.sessions.map(\.id), [sessionA.id, sessionC.id])
    }

    func testNotificationWithExplicitDurableIdentityOpensDurableConversationWithoutCatalog() async {
        // A payload that carries both identities must route by the durable
        // id without needing the catalog to rediscover it — a stale or empty
        // catalog may never block explicit identity.
        var requests: [String] = []
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [] },
                openSession: { _, sessionID, _ in
                    requests.append(sessionID)
                    return SessionResumeResult(
                        sessionId: "runtime-a",
                        storedSessionId: "stored-a",
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.connection = connection
        harness.appState.client = HermesClient(connection: connection, profile: "default")

        let opened = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(
                profile: nil,
                sessionId: "runtime-a",
                durableSessionID: "stored-a",
                type: nil
            )
        )

        XCTAssertTrue(opened)
        XCTAssertEqual(requests, ["stored-a"], "The explicit durable id is the resume target")
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-a")
        XCTAssertEqual(harness.appState.activeChatScrollSessionIdentity.canonicalSessionID, "stored-a")
    }

    func testRuntimeOnlyNotificationUsesConfirmedIndexAliasWhenCatalogOmitsRuntime() async {
        // Older payload (runtime id only), and the refreshed catalog does not
        // contain runtime-a. The confirmed runtime→durable mapping recorded
        // by an earlier admitted resume must still route to stored-a.
        var requests: [String] = []
        let index = ConversationIdentityIndex()
        index.record(
            runtimeID: "runtime-a",
            durableID: "stored-a",
            profile: "default",
            source: .resume
        )
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [] },
                openSession: { _, sessionID, _ in
                    requests.append(sessionID)
                    return SessionResumeResult(
                        sessionId: "runtime-a",
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                },
                refreshContext: { _, _ in }
            ),
            conversationIdentityIndex: index
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.connection = connection
        harness.appState.client = HermesClient(connection: connection, profile: "default")

        let opened = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(profile: nil, sessionId: "runtime-a", type: nil)
        )

        XCTAssertTrue(opened)
        XCTAssertEqual(requests, ["stored-a"], "The confirmed alias routes without the catalog")
    }

    func testUnknownRuntimeNotificationDoesNotReinterpretAsDurableConversation() async {
        // A runtime id with no positive durable evidence resumes ITSELF.
        // It must never fall through to another catalog row — there is no
        // newest-chat, ordering, or similarity fallback in notification
        // routing.
        var requests: [String] = []
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [self.session("stored-z")] },
                openSession: { _, sessionID, _ in
                    requests.append(sessionID)
                    return SessionResumeResult(
                        sessionId: sessionID,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.connection = connection
        harness.appState.client = HermesClient(connection: connection, profile: "default")

        let opened = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(profile: nil, sessionId: "runtime-unknown", type: nil)
        )

        XCTAssertTrue(opened)
        XCTAssertEqual(requests, ["runtime-unknown"], "Only the named id may be resumed")
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-unknown")
    }

    func testNotificationOpenCommitsAdmittedRuntimeDurableEvidenceToSharedIndex() async {
        // After a notification open establishes the runtime→durable mapping,
        // the shared index answers later lookups even when the catalog then
        // omits the runtime alias.
        let index = ConversationIdentityIndex()
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [self.session("stored-a")] },
                openSession: { _, sessionID, _ in
                    SessionResumeResult(
                        sessionId: "runtime-new",
                        storedSessionId: "stored-a",
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                },
                refreshContext: { _, _ in }
            ),
            conversationIdentityIndex: index
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.connection = connection
        harness.appState.client = HermesClient(connection: connection, profile: "default")

        let opened = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(profile: nil, sessionId: "runtime-new", type: nil)
        )
        XCTAssertTrue(opened)

        // Catalog row stored-a carries no runtime-new alias; only the
        // admitted resume result could have established the mapping.
        harness.appState.sessions = [self.session("stored-a")]
        XCTAssertEqual(
            index.durableID(forRuntime: "runtime-new", profile: "default"),
            "stored-a",
            "The admitted resume must commit its evidence to the shared index"
        )
        // A different profile must not see it.
        XCTAssertNil(index.durableID(forRuntime: "runtime-new", profile: "work"))
    }

    func testServerChangeClearsIdentityIndexAndSessionScopedOverrides() async {
        // Server A and server B both know profile "default" with the same
        // session strings. Nothing confirmed against A may answer lookups
        // after the connection moves to B.
        let index = ConversationIdentityIndex()
        index.record(
            runtimeID: "runtime-a",
            durableID: "stored-a",
            profile: "default",
            source: .resume
        )
        let yoloDefaultsSuite = "AppStateChatResumeTests.yolo.\(UUID().uuidString)"
        guard let yoloDefaults = UserDefaults(suiteName: yoloDefaultsSuite) else {
            XCTFail("Could not create yolo defaults suite")
            return
        }
        addTeardownBlock { yoloDefaults.removePersistentDomain(forName: yoloDefaultsSuite) }
        let yoloStore = SessionYoloStore(defaults: yoloDefaults)
        yoloStore.setOverride(true, for: "default", sessionID: "stored-a")

        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [self.session("stored-a", alternateIDs: ["runtime-a"])] },
                openSession: { _, sessionID, _ in
                    SessionResumeResult(
                        sessionId: "runtime-a",
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                },
                refreshContext: { _, _ in }
            ),
            conversationIdentityIndex: index,
            sessionYoloStore: yoloStore
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.connection = connection
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.sessions = [self.session("stored-a", alternateIDs: ["runtime-a"])]
        harness.appState.activeSessionId = "runtime-a"
        harness.store.setLastSessionID("stored-a", for: "default")
        harness.defaults.set("https://a.example", forKey: "conduit.chatResumeServerIdentity.v1")

        let changed = harness.appState.prepareChatResumeForConnection(to: "https://b.example")
        XCTAssertTrue(changed)

        XCTAssertNil(
            index.durableID(forRuntime: "runtime-a", profile: "default"),
            "Identity evidence from server A must not survive the server change"
        )
        XCTAssertNil(
            yoloStore.storedOverride(for: "default", sessionID: "stored-a"),
            "Session-scoped overrides must not leak between servers"
        )
        XCTAssertNil(harness.appState.activeSessionId)
        XCTAssertNil(harness.store.lastSessionID(for: "default"))
    }

    func testDeleteRevokesIdentityIndexMappingsAndPersistedConversationState() async {
        // Explicit deletion revokes identity: the index mapping, the scroll
        // snapshot, the last-selected pointer, and the cached presentation
        // (with any pending card) must all go.
        let index = ConversationIdentityIndex()
        index.record(
            runtimeID: "runtime-a",
            durableID: "stored-a",
            profile: "default",
            source: .resume
        )
        let cacheSuite = "conduit.tests.identity-delete-\(UUID().uuidString)"
        guard let cacheDefaults = UserDefaults(suiteName: cacheSuite) else {
            XCTFail("Could not create cache defaults suite")
            return
        }
        let cache = SessionPresentationCache(defaults: cacheDefaults)
        defer {
            cache.clear()
            cacheDefaults.removePersistentDomain(forName: cacheSuite)
        }
        cache.recordPendingDecision(
            ChatMessage(
                id: "approval-stored-a",
                role: .approval,
                content: "Approve?",
                timestamp: "1",
                approval: ApprovalActivity(
                    sessionId: "stored-a",
                    command: "",
                    description: "Approve?",
                    choices: ["once", "deny"],
                    allowPermanent: false,
                    smartDenied: false,
                    status: .pending,
                    choice: nil,
                    error: nil
                )
            ),
            profile: "default",
            sessionIDs: ["stored-a", "runtime-a"]
        )
        let harness = makeHarness(
            sessionPresentationCache: cache,
            conversationIdentityIndex: index
        )
        harness.coordinator.rememberSession(.dashboard(profile: "default", sessionID: "stored-a"), for: "default")
        harness.store.save(
            ChatScrollSnapshot(anchorMessageID: "anchor", followsLatest: false),
            for: ChatScrollSessionKey(profile: "default", sessionID: "stored-a"),
            at: Date()
        )

        harness.appState.revokeDeletedConversationIdentity(
            sessionIDs: ["stored-a", "runtime-a"],
            profile: "default"
        )

        XCTAssertNil(
            index.durableID(forRuntime: "runtime-a", profile: "default"),
            "A deleted conversation's aliases must not route anything afterward"
        )
        XCTAssertNil(
            harness.store.snapshot(for: ChatScrollSessionKey(profile: "default", sessionID: "stored-a")),
            "The deleted conversation's scroll snapshot is removed"
        )
        XCTAssertNil(
            harness.store.lastSessionID(for: "default"),
            "The deleted conversation cannot stay the last-selected conversation"
        )
        let remainingCards = cache.merge(
            [ChatMessage(id: "probe", role: .assistant, content: "Probe", timestamp: "")],
            profile: "default",
            sessionIDs: ["stored-a"],
            includePendingApprovals: true
        )
        XCTAssertNil(
            remainingCards.first?.approval,
            "The deleted conversation's cached pending card is removed"
        )
    }

    func testAdmittedResumeRebindsStaleIndexMappingToSelectedConversation() async {
        // The exact split-brain repro: the index holds a historical
        // runtime-x → stored-b mapping, the catalog temporarily omits
        // runtime-x, and resume(stored-a) is admitted returning runtime-x
        // with no stored id (legacy rebind). The app adopted runtime-x for
        // stored-a — the index must agree afterwards, never keep stored-b.
        var requests: [String] = []
        let index = ConversationIdentityIndex()
        index.record(
            runtimeID: "runtime-x",
            durableID: "stored-b",
            profile: "default",
            source: .resume
        )
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [] },
                openSession: { _, sessionID, _ in
                    requests.append(sessionID)
                    return SessionResumeResult(
                        sessionId: "runtime-x",
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in }
            ),
            conversationIdentityIndex: index
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.activeSessionId = "stored-a"

        await harness.appState.syncSession()

        XCTAssertEqual(requests, ["stored-a"])
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-x")
        XCTAssertEqual(
            index.durableID(forRuntime: "runtime-x", profile: "default"),
            "stored-a",
            "After an admitted resume the index and the selected conversation must agree"
        )
    }

    func testStaleDualIdentityNotificationIsRejectedWithoutPoisoningIndex() async {
        // Live truth: runtime-x belongs to stored-b (authoritative registry
        // + catalog). A stale push claims runtime-x + stored-a. The routing
        // attempt follows the payload, resume/admission rejects the
        // contradiction, the open fails — the index still says runtime-x
        // → stored-b, and NEITHER durable conversation's presentation cache
        // is touched by the rejected promotion attempt.
        var requests: [String] = []
        let index = ConversationIdentityIndex()
        index.recordAuthoritative(
            runtimeID: "runtime-x",
            durableID: "stored-b",
            profile: "default",
            source: .activeList
        )
        let cacheSuite = "conduit.tests.promotion-rejected-\(UUID().uuidString)"
        guard let cacheDefaults = UserDefaults(suiteName: cacheSuite) else {
            XCTFail("Could not create cache defaults suite")
            return
        }
        let cache = SessionPresentationCache(defaults: cacheDefaults)
        defer {
            cache.clear()
            cacheDefaults.removePersistentDomain(forName: cacheSuite)
        }
        let transcriptA = [
            ChatMessage(id: "a-row", role: .assistant, content: "A presentation", timestamp: "a-ts")
        ]
        let transcriptB = [
            ChatMessage(id: "b-row", role: .assistant, content: "B presentation", timestamp: "b-ts")
        ]
        cache.save(transcriptA, profile: "default", sessionIDs: ["stored-a"])
        cache.save(transcriptB, profile: "default", sessionIDs: ["stored-b"])
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [
                    self.session("stored-b", storedID: "stored-b", alternateIDs: ["runtime-x"])
                ] },
                openSession: { _, sessionID, _ in
                    requests.append(sessionID)
                    return SessionResumeResult(
                        sessionId: "runtime-x",
                        storedSessionId: "stored-b",
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                },
                refreshContext: { _, _ in }
            ),
            sessionPresentationCache: cache,
            conversationIdentityIndex: index
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.connection = connection
        harness.appState.client = HermesClient(connection: connection, profile: "default")

        let opened = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(
                profile: nil,
                sessionId: "runtime-x",
                durableSessionID: "stored-a",
                type: "approval.needed",
                decision: .approval(
                    sessionKey: "runtime-x",
                    description: "Stale push approval",
                    choices: ["once", "deny"]
                )
            )
        )

        XCTAssertFalse(opened, "The payload's stale durable claim contradicts live truth and must fail")
        XCTAssertEqual(requests, ["stored-a"], "The attempt followed the payload's explicit durable id")
        XCTAssertEqual(
            index.durableID(forRuntime: "runtime-x", profile: "default"),
            "stored-b",
            "The rejected navigation must not poison the authoritative mapping"
        )
        XCTAssertEqual(
            harness.appState.activeSessionId, "stored-a",
            "The rejected open does not navigate to stored-b (foreign durable ownership)"
        )
        XCTAssertNotEqual(
            harness.appState.activeChatScrollSessionIdentity.canonicalSessionID, "stored-b",
            "The rejected claim must not re-home the scroll canonical onto stored-b"
        )
        // Neither durable conversation inherited anything from the rejected
        // promotion attempt: stored-a's and stored-b's cached presentation
        // are exactly what they were, with no pending card injected.
        XCTAssertTrue(
            cache.merge(transcriptA, profile: "default", sessionIDs: ["stored-a"], includePendingApprovals: true)
                .filter { $0.role == .approval }.isEmpty,
            "The claimed durable (stored-a) must not gain the rejected card"
        )
        XCTAssertEqual(
            cache.merge(transcriptB, profile: "default", sessionIDs: ["stored-b"], includePendingApprovals: true)
                .first?.timestamp,
            "b-ts",
            "stored-b's durable presentation is unchanged"
        )
        XCTAssertTrue(
            cache.storedPendingDecisionKeys(profile: "default", sessionIDs: ["stored-a", "stored-b"]).isEmpty,
            "No pending decision from the rejected push lives under either durable key"
        )
    }

    func testRejectedPushResidueCannotPromoteIntoTrueOwnerOnLaterOpen() async {
        // The rejection-eviction invariant, extended: the rejected push's
        // card was pre-recorded under runtime-x. A LATER legitimate open of
        // stored-b (runtime-x's true owner) must not promote that stale card
        // into stored-b — the rejection evicted it.
        let index = ConversationIdentityIndex()
        index.recordAuthoritative(
            runtimeID: "runtime-x",
            durableID: "stored-b",
            profile: "default",
            source: .activeList
        )
        let cacheSuite = "conduit.tests.promotion-eviction-\(UUID().uuidString)"
        guard let cacheDefaults = UserDefaults(suiteName: cacheSuite) else {
            XCTFail("Could not create cache defaults suite")
            return
        }
        let cache = SessionPresentationCache(defaults: cacheDefaults)
        defer {
            cache.clear()
            cacheDefaults.removePersistentDomain(forName: cacheSuite)
        }
        cache.save(
            [ChatMessage(id: "b-row", role: .assistant, content: "B transcript", timestamp: "b-ts")],
            profile: "default",
            sessionIDs: ["stored-b"]
        )
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [
                    self.session("stored-b", storedID: "stored-b", alternateIDs: ["runtime-x"])
                ] },
                openSession: { _, sessionID, _ in
                    SessionResumeResult(
                        sessionId: "runtime-x",
                        storedSessionId: "stored-b",
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                },
                refreshContext: { _, _ in }
            ),
            sessionPresentationCache: cache,
            conversationIdentityIndex: index
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.connection = connection
        harness.appState.client = HermesClient(connection: connection, profile: "default")

        // 1. The stale push is rejected by identity admission.
        let opened = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(
                profile: nil,
                sessionId: "runtime-x",
                durableSessionID: "stored-a",
                type: "approval.needed",
                decision: .approval(
                    sessionKey: "runtime-x",
                    description: "Stale push approval",
                    choices: ["once", "deny"]
                )
            )
        )
        XCTAssertFalse(opened)

        // 2. A later legitimate open of the true owner (stored-b) must not
        // surface the rejected card.
        let openedOwner = await harness.appState.openSession("stored-b")
        XCTAssertTrue(openedOwner)
        XCTAssertTrue(
            harness.appState.messages.filter { $0.role == .approval }.isEmpty,
            "The rejected push's card must not surface in the true owner's transcript"
        )
        XCTAssertTrue(
            cache.storedPendingDecisionKeys(profile: "default", sessionIDs: ["stored-b"]).isEmpty,
            "And it must not have been promoted into stored-b's durable cache"
        )
    }

    func testActiveListEvidenceIsRecordedAndRemainsObservational() {
        // The live registry feeds the index (authoritative), and unrelated
        // rows never change the selected conversation: recording is
        // observational only.
        let index = ConversationIdentityIndex()
        let harness = makeHarness(conversationIdentityIndex: index)
        harness.appState.sessions = [self.session("kept-selected")]
        harness.appState.activeSessionId = "kept-selected"

        harness.appState.recordActiveListEvidence(
            [
                LiveSessionStatus(
                    runtimeSessionId: "runtime-x",
                    storedSessionId: "stored-a",
                    status: "working"
                ),
                LiveSessionStatus(
                    runtimeSessionId: "runtime-unrelated",
                    storedSessionId: "stored-unrelated",
                    status: "idle"
                ),
            ],
            profile: "default"
        )

        XCTAssertEqual(index.durableID(forRuntime: "runtime-x", profile: "default"), "stored-a")
        XCTAssertEqual(index.durableID(forRuntime: "runtime-unrelated", profile: "default"), "stored-unrelated")
        XCTAssertEqual(
            harness.appState.activeSessionId, "kept-selected",
            "Registry rows must never navigate or reselect"
        )
        // Foreign-profile isolation at the same boundary.
        index.recordAuthoritative(
            runtimeID: "runtime-x",
            durableID: "stored-work",
            profile: "work",
            source: .activeList
        )
        XCTAssertEqual(
            index.durableID(forRuntime: "runtime-x", profile: "default"),
            "stored-a",
            "Another profile's registry rows cannot reattribute this profile's runtime"
        )
    }

    func testOpenChatLiveStatusPrecedence() {
        // #454: the open chat's own turn state outranks a poll once it is
        // known, except that a question waiting on the user always shows.
        let harness = makeHarness()
        let appState = harness.appState
        let open = self.session("open")
        let other = self.session("other")
        appState.sessions = [open, other]
        appState.activeSessionId = "open"
        appState.isConnected = true
        let profile = appState.activeProfile

        appState.handleStreamEvent(.sessionBusy(sessionId: "open", busy: false))
        XCTAssertEqual(appState.turnState, .idle)
        appState.recordActiveListEvidence(
            [
                LiveSessionStatus(runtimeSessionId: "rt-open", storedSessionId: "open", status: "working"),
                LiveSessionStatus(runtimeSessionId: "rt-other", storedSessionId: "other", status: "working"),
            ],
            profile: profile
        )
        XCTAssertNil(appState.sessionLiveStatus(open), "A known idle open chat outranks a poll's working row")
        XCTAssertEqual(appState.sessionLiveStatus(other), .working)

        appState.handleStreamEvent(.sessionBusy(sessionId: "open", busy: true))
        XCTAssertEqual(appState.turnState, .running)
        appState.recordActiveListEvidence([], profile: profile)
        XCTAssertEqual(appState.sessionLiveStatus(open), .working, "A running open chat shows without a poll row")
        XCTAssertNil(appState.sessionLiveStatus(other))

        appState.recordActiveListEvidence(
            [LiveSessionStatus(runtimeSessionId: "rt-open", storedSessionId: "open", status: "waiting")],
            profile: profile
        )
        XCTAssertEqual(appState.sessionLiveStatus(open), .needsInput, "Needs input outranks the local running state")

        appState.isConnected = false
        XCTAssertEqual(
            appState.sessionLiveStatus(open), .working,
            "Disconnected, the poll is ignored and only the open chat's own state shows"
        )
        appState.recordActiveListEvidence(
            [LiveSessionStatus(runtimeSessionId: "rt-other", storedSessionId: "other", status: "waiting")],
            profile: profile
        )
        XCTAssertNil(appState.sessionLiveStatus(other), "A snapshot is not shown while disconnected")
    }

    func testOpenChatsRowFollowsItsWorkingLineWhileTheSceneIsInactive() {
        // Issue 1615: a Mac window behind another app goes inactive, which
        // marks the turn state stale while the reply's events keep coming.
        // The row kept to a registry snapshot from before the turn and
        // showed nothing beside a chat still saying it worked.
        let harness = makeHarness()
        let appState = harness.appState
        let open = self.session("open")
        appState.sessions = [open]
        appState.activeSessionId = "open"
        appState.isConnected = true
        let profile = appState.activeProfile
        appState.recordActiveListEvidence([], profile: profile)

        appState.handleStreamEvent(.sessionBusy(sessionId: "open", busy: true))
        appState.handleScenePhase(.inactive)
        XCTAssertTrue(appState.turnStateIsStale)
        XCTAssertTrue(appState.isBusy, "The chat still shows its working line")
        XCTAssertEqual(appState.sessionLiveStatus(open), .working, "Its row says Running too")

        // A stale idle still asks the registry: a turn may have started
        // on another device meanwhile.
        appState.handleStreamEvent(.sessionBusy(sessionId: "open", busy: false))
        XCTAssertFalse(appState.isBusy)
        appState.recordActiveListEvidence(
            [LiveSessionStatus(runtimeSessionId: "rt-open", storedSessionId: "open", status: "working")],
            profile: profile
        )
        XCTAssertEqual(appState.sessionLiveStatus(open), .working)
        appState.recordActiveListEvidence([], profile: profile)
        XCTAssertNil(appState.sessionLiveStatus(open))
    }

    func testAMacWindowBehindAnotherAppKeepsTheChatListsReadsGoing() {
        // Issue 1615: inactive on a Mac is another app in front, Conduit's
        // window still in view, so the list keeps reading the registry.
        let harness = makeHarness()
        let appState = harness.appState
        appState.inactiveSceneStaysInView = true
        appState.handleScenePhase(.active)
        appState.handleScenePhase(.inactive)
        XCTAssertTrue(appState.sceneIsInView)

        // An iPhone or iPad inactive (the switcher, Control Center) stops.
        appState.inactiveSceneStaysInView = false
        appState.handleScenePhase(.active)
        appState.handleScenePhase(.inactive)
        XCTAssertFalse(appState.sceneIsInView)

        // In the background nothing reads, on a Mac either.
        appState.inactiveSceneStaysInView = true
        appState.handleScenePhase(.active)
        appState.handleScenePhase(.background)
        XCTAssertFalse(appState.sceneIsInView)
    }

    func testAnotherProfilesActiveListLeavesTheChatListAlone() {
        let harness = makeHarness()
        let appState = harness.appState
        let other = self.session("other")
        appState.sessions = [other]
        appState.isConnected = true

        appState.recordActiveListEvidence(
            [LiveSessionStatus(runtimeSessionId: "rt-other", storedSessionId: "other", status: "working")],
            profile: appState.activeProfile + "-elsewhere"
        )
        XCTAssertNil(appState.sessionLiveStatus(other))
    }

    func testAnotherProfilesRowInAllFollowsTheRegistry() {
        // #1353: the dashboard's registry lists every profile's live chats,
        // so a chat left running for one in another profile keeps Running.
        let harness = makeHarness()
        let appState = harness.appState
        appState.profiles = ["default", "work"]
        let mine = self.session("mine")
        let theirs = self.session("theirs", profile: "work")
        appState.sessions = [mine]
        appState.isConnected = true
        XCTAssertTrue(appState.isOtherProfileRow(theirs))

        appState.recordActiveListEvidence(
            [
                LiveSessionStatus(runtimeSessionId: "rt-theirs", storedSessionId: "theirs", status: "working"),
                LiveSessionStatus(runtimeSessionId: "rt-mine", storedSessionId: "mine", status: "waiting"),
            ],
            profile: appState.activeProfile
        )
        XCTAssertEqual(appState.sessionLiveStatus(theirs), .working)
        XCTAssertEqual(appState.sessionLiveStatus(mine), .needsInput)

        appState.recordActiveListEvidence([], profile: appState.activeProfile)
        XCTAssertNil(appState.sessionLiveStatus(theirs), "Its turn ended: no Running")
    }

    func testAnotherProfilesRowAndBotReadTheirOwnProfilesRegistry() async {
        // Live status for every bot: Hermes' session authority lists only
        // the profile session.active_list names, so each other profile on
        // screen (All, a project's page, Bots Home) is read by name.
        let probe = LiveStatusProfileProbe()
        var operations = ChatResumeLifecycleOperations(probeActiveSessions: { _ in probe.own })
        operations.probeProfileActiveSessions = { _, profile in
            probe.asked.append(profile)
            return probe.byProfile[profile] ?? []
        }
        let harness = makeHarness(lifecycleOperations: operations)
        let appState = harness.appState
        appState.client = HermesClient(connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"), profile: "default")
        appState.isConnected = true
        appState.profiles = ["default", "work"]
        let mine = self.session("mine")
        let theirs = self.session("theirs", profile: "work")
        appState.sessions = [mine]

        await appState.refreshLiveSessionStatuses()
        XCTAssertEqual(probe.asked, [], "Nothing on screen shows another profile")

        let token = appState.askLiveStatus("project", profiles: ["default", "work"])
        probe.own = [LiveSessionStatus(runtimeSessionId: "rt-mine", storedSessionId: "mine", status: "waiting", isProfileScoped: true)]
        probe.byProfile["work"] = [LiveSessionStatus(runtimeSessionId: "rt-theirs", storedSessionId: "theirs", status: "working", isProfileScoped: true)]
        await appState.refreshLiveSessionStatuses()
        XCTAssertEqual(probe.asked, ["work"], "Only the other profile is read by name")
        XCTAssertEqual(appState.sessionLiveStatus(theirs), .working)
        XCTAssertEqual(appState.sessionLiveStatus(mine), .needsInput)
        XCTAssertEqual(appState.botLiveChats("work"), BotLiveChats(working: 1, waiting: 0))
        XCTAssertEqual(appState.botLiveChats("work", leavingOut: ["theirs"]), BotLiveChats(), "Its workstreams count themselves")
        XCTAssertEqual(appState.botLiveChats("default"), BotLiveChats(working: 0, waiting: 1))

        // A profile copied with its chats: the profile in use runs a chat of
        // the same id, and work's own read decides its row.
        probe.own = [LiveSessionStatus(runtimeSessionId: "rt-copy", storedSessionId: "theirs", status: "working", isProfileScoped: true)]
        probe.byProfile["work"] = []
        await appState.refreshLiveSessionStatuses()
        XCTAssertNil(appState.sessionLiveStatus(theirs))

        // A wait only work's registry knows (no plugin list yet): its pill
        // opens that chat by its stored id.
        probe.byProfile["work"] = [LiveSessionStatus(runtimeSessionId: "rt-asks", storedSessionId: "asks", status: "waiting", isProfileScoped: true)]
        await appState.refreshLiveSessionStatuses()
        XCTAssertEqual(appState.newestBotChatWait("work")?.sessionIDs, ["asks"])
        XCTAssertNil(appState.newestBotChatWait("work", leavingOut: ["asks"]), "A workstream's wait opens from its own list")
        probe.byProfile["work"] = []
        await appState.refreshLiveSessionStatuses()

        // A wait the plugin lists in work's chat: Needs approval on the row
        // and on its bot.
        appState.needsYou.apply(
            [NeedsYouItem(waitID: "w1", profile: "work", kind: .approval, sessionIDs: ["theirs"])],
            profile: "work",
            dashboardID: appState.activeDashboardID
        ) { _ in false }
        XCTAssertEqual(appState.sessionLiveStatus(theirs), .needsInput)
        XCTAssertEqual(appState.botLiveChats("work"), BotLiveChats(working: 0, waiting: 1))
        XCTAssertEqual(appState.newestBotChatWait("work")?.waitID, "w1")

        // A question the bot asked past its turn is its work's to count
        // (counts.questions), never a chat wait as well (#2969).
        var question = NeedsYouItem(waitID: "asked-P7", profile: "work", kind: .question, sessionIDs: ["asking"])
        question.asked = BotWorkCoordination.Item(row: ["id": "P7", "kind": "proposal", "at": 1.0, "text": "Roll back?",
                                                        "status": "open", "actions": ["approve", "decline"]])
        XCTAssertNotNil(question.asked)
        appState.needsYou.apply([question], profile: "work", dashboardID: appState.activeDashboardID) { _ in false }
        XCTAssertEqual(appState.botLiveChats("work") ?? BotLiveChats(), BotLiveChats(), "counted once, by its work")
        XCTAssertNil(appState.newestBotChatWait("work"), "its pill opens the overview, where its card is")

        // The page closed: its read goes at once, and work isn't read any more.
        appState.endLiveStatusAsk("project", token: token)
        XCTAssertNil(appState.otherProfilesLiveStatus.index(for: "work", client: appState.client.map { ObjectIdentifier($0) }))
        probe.asked = []
        await appState.refreshLiveSessionStatuses()
        XCTAssertEqual(probe.asked, [])

        // A legacy dashboard (rows without a source) is still read by name,
        // which settles another profile's Lock Screen card, but its rows
        // never count as one bot's nor open a wait.
        probe.own = [LiveSessionStatus(runtimeSessionId: "rt-mine", storedSessionId: "mine", status: "working")]
        probe.byProfile["work"] = [LiveSessionStatus(runtimeSessionId: "rt-asks", storedSessionId: "asks", status: "waiting")]
        appState.needsYou.apply([], profile: "work", dashboardID: appState.activeDashboardID) { _ in false }
        await appState.refreshLiveSessionStatuses()
        let again = appState.askLiveStatus("project", profiles: ["work"])
        await appState.refreshLiveSessionStatuses()
        XCTAssertEqual(probe.asked, ["work"])
        XCTAssertNil(appState.botLiveChats("work"))
        XCTAssertNil(appState.newestBotChatWait("work"))
        appState.endLiveStatusAsk("project", token: again)
    }

    func testLiveStatusChipsHideWhileTheGatewayLacksActiveList() async {
        // #454: a gateway without session.active_list can't fill the Working
        // and Needs input chips, so they hide rather than show a 0.
        let probe = LiveStatusProbeStub()
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            probeActiveSessions: { _ in
                probe.calls += 1
                if let error = probe.error { throw error }
                return []
            }
        ))
        let appState = harness.appState
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.isConnected = true
        XCTAssertTrue(appState.liveSessionStatusAvailable)

        probe.error = URLError(.timedOut)
        await appState.refreshLiveSessionStatuses()
        XCTAssertTrue(appState.liveSessionStatusAvailable, "A transient failure keeps the chips")

        probe.error = RpcError(code: -32601, message: "Method not found")
        await appState.refreshLiveSessionStatuses()
        XCTAssertFalse(appState.liveSessionStatusAvailable)
        await appState.refreshLiveSessionStatuses()
        XCTAssertEqual(probe.calls, 2, "The same connection isn't asked again")

        probe.error = nil
        appState.client = HermesClient(connection: connection, profile: "default")
        await appState.refreshLiveSessionStatuses()
        XCTAssertEqual(probe.calls, 3, "A new connection asks again")
        XCTAssertTrue(appState.liveSessionStatusAvailable)
    }

    func testConfirmedAliasNotificationDecisionSurvivesRotatedRuntimePromotion() async {
        // The promotion case: a confirmedAlias notification carries a pending
        // approval under runtime-old; the resume of stored-a is admitted and
        // returns a ROTATED runtime (runtime-new) that was never in the
        // accepted set. The pre-open card (cached under runtime-old) must be
        // promoted into the durable conversation and answer there, the
        // runtime keys must be retired, and the index must keep both runtimes
        // pointing at stored-a.
        let index = ConversationIdentityIndex()
        index.record(
            runtimeID: "runtime-old",
            durableID: "stored-a",
            profile: "default",
            source: .resume
        )
        let cacheSuite = "conduit.tests.promotion-rotated-\(UUID().uuidString)"
        guard let cacheDefaults = UserDefaults(suiteName: cacheSuite) else {
            XCTFail("Could not create cache defaults suite")
            return
        }
        let cache = SessionPresentationCache(defaults: cacheDefaults)
        defer {
            cache.clear()
            cacheDefaults.removePersistentDomain(forName: cacheSuite)
        }
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [] },
                openSession: { _, sessionID, _ in
                    SessionResumeResult(
                        sessionId: "runtime-new",
                        storedSessionId: "stored-a",
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                },
                refreshContext: { _, _ in }
            ),
            sessionPresentationCache: cache,
            conversationIdentityIndex: index
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.connection = connection
        harness.appState.client = HermesClient(connection: connection, profile: "default")

        let opened = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(
                profile: nil,
                sessionId: "runtime-old",
                type: "approval.needed",
                decision: .approval(
                    sessionKey: "runtime-old",
                    description: "Push approval",
                    choices: ["once", "deny"]
                )
            )
        )

        XCTAssertTrue(opened)
        let card = harness.appState.messages.first { $0.role == .approval }
        XCTAssertEqual(card?.approval?.description, "Push approval", "The push card is restored into the transcript")
        XCTAssertEqual(
            card?.approval?.sessionId, "stored-a",
            "The promoted card answers against the durable session"
        )
        XCTAssertEqual(
            harness.appState.activeSessionId, "runtime-new",
            "The admitted rotated runtime is the live selection"
        )
        // Durable cache: the card lives under stored-a; neither runtime key
        // remains an independent presentation owner.
        XCTAssertEqual(
            cache.storedPendingDecisionKeys(profile: "default", sessionIDs: ["stored-a"]),
            ["approval:stored-a"]
        )
        XCTAssertTrue(cache.storedPendingDecisionKeys(profile: "default", sessionIDs: ["runtime-old"]).isEmpty)
        XCTAssertTrue(cache.storedPendingDecisionKeys(profile: "default", sessionIDs: ["runtime-new"]).isEmpty)
        // Identity: both runtimes belong to stored-a.
        XCTAssertEqual(index.durableID(forRuntime: "runtime-old", profile: "default"), "stored-a")
        XCTAssertEqual(index.durableID(forRuntime: "runtime-new", profile: "default"), "stored-a")
    }

    func testExistingDurableCacheGainsNotificationApprovalUnderDurableKey() async {
        // The durable record already holds presentation when the
        // notification arrives. The open must keep the existing durable
        // presentation, promote the fresh pending approval into the durable
        // key, route it to stored-a, retire the runtime key, and never
        // duplicate the card.
        let cacheSuite = "conduit.tests.promotion-existing-\(UUID().uuidString)"
        guard let cacheDefaults = UserDefaults(suiteName: cacheSuite) else {
            XCTFail("Could not create cache defaults suite")
            return
        }
        let cache = SessionPresentationCache(defaults: cacheDefaults)
        defer {
            cache.clear()
            cacheDefaults.removePersistentDomain(forName: cacheSuite)
        }
        let durableTranscript = [
            ChatMessage(id: "d1", role: .assistant, content: "Existing durable row", timestamp: "durable-ts")
        ]
        cache.save(durableTranscript, profile: "default", sessionIDs: ["stored-a"])
        let index = ConversationIdentityIndex()
        index.record(
            runtimeID: "runtime-x",
            durableID: "stored-a",
            profile: "default",
            source: .resume
        )
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [] },
                openSession: { _, sessionID, _ in
                    // A real resume of stored-a returns the conversation's
                    // own rows (Hermes compact shape: no cached timestamps).
                    SessionResumeResult(
                        sessionId: "runtime-x",
                        storedSessionId: "stored-a",
                        messages: [
                            ChatMessage(id: "d1", role: .assistant, content: "Existing durable row", timestamp: "")
                        ],
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                },
                refreshContext: { _, _ in }
            ),
            sessionPresentationCache: cache,
            conversationIdentityIndex: index
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.connection = connection
        harness.appState.client = HermesClient(connection: connection, profile: "default")

        let opened = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(
                profile: nil,
                sessionId: "runtime-x",
                type: "approval.needed",
                decision: .approval(
                    sessionKey: "runtime-x",
                    description: "Newest approval",
                    choices: ["once", "deny"]
                )
            )
        )

        XCTAssertTrue(opened)
        // Existing durable presentation survives: the resumed row is
        // enriched from the durable key (had consolidation dropped or
        // replaced it, the timestamp would be lost).
        XCTAssertEqual(
            harness.appState.messages.first(where: { $0.id == "d1" })?.timestamp, "durable-ts",
            "Existing durable presentation survives the promotion"
        )
        let cards = harness.appState.messages.filter { $0.role == .approval }
        XCTAssertEqual(cards.count, 1, "Exactly one pending card")
        XCTAssertEqual(cards.first?.approval?.sessionId, "stored-a", "The card routes to the durable session")
        XCTAssertEqual(
            cache.storedPendingDecisionKeys(profile: "default", sessionIDs: ["stored-a"]),
            ["approval:stored-a"]
        )
        XCTAssertTrue(
            cache.storedPendingDecisionKeys(profile: "default", sessionIDs: ["runtime-x"]).isEmpty,
            "The runtime-x cache key is retired"
        )
    }

    func testCancelledAutomaticSyncRestoresComposerStateAfterCatalogReturns() async {
        let gate = ControlledSuspension()
        let catalog = [session("stored-b"), session("stored-a")]
        let harness = makeHarness(
            behavior: .latestActivity,
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in
                    await gate.suspend()
                    return catalog
                }
            )
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.sessions = catalog
        harness.appState.activeSessionId = "stored-a"
        let automaticWork = harness.appState.beginAutomaticChatResumeWork()

        let sync = Task { @MainActor in
            await harness.appState.syncSession(
                purpose: .automaticReturn,
                using: nil,
                automaticWorkToken: automaticWork
            )
        }
        await gate.waitUntilSuspended()
        XCTAssertEqual(harness.appState.turnState, .synchronizing)

        harness.appState.cancelChatResumeRestoration()
        XCTAssertEqual(harness.appState.turnState, .idle)
        gate.resume()
        await sync.value

        XCTAssertEqual(harness.appState.activeSessionId, "stored-a")
        XCTAssertEqual(harness.appState.turnState, .idle)
        XCTAssertTrue(harness.appState.composerIsEnabled)
        XCTAssertNil(harness.appState.chatResumeRestorationRequest)
    }

    func testStaleAutomaticSyncCleanupDoesNotOverwriteNewerSyncState() async {
        let firstGate = ControlledSuspension()
        let secondGate = ControlledSuspension()
        var loadCount = 0
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in
                    loadCount += 1
                    if loadCount == 1 {
                        await firstGate.suspend()
                    } else {
                        await secondGate.suspend()
                    }
                    return []
                }
            )
        )
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        let automaticWork = harness.appState.beginAutomaticChatResumeWork()

        let first = Task { @MainActor in
            await harness.appState.syncSession(
                purpose: .automaticReturn,
                using: nil,
                automaticWorkToken: automaticWork
            )
        }
        await firstGate.waitUntilSuspended()
        let second = Task { @MainActor in
            await harness.appState.syncSession(
                purpose: .automaticReturn,
                using: nil,
                automaticWorkToken: automaticWork
            )
        }
        await secondGate.waitUntilSuspended()

        firstGate.resume()
        await first.value
        XCTAssertEqual(harness.appState.turnState, .synchronizing)

        harness.appState.cancelChatResumeRestoration()
        XCTAssertEqual(harness.appState.turnState, .idle)
        secondGate.resume()
        await second.value
    }

    func testViewportCancellationLetsReconnectFinishWithAuthoritativeSignInFailure() async {
        let gate = ControlledSuspension()
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                mintTicket: { _ in
                    await gate.suspend()
                    throw DashboardTicketBridgeError.signInRequired
                }
            )
        )
        let savedConnection = HermesConnection(baseUrl: "https://one.example", ticket: "saved-ticket")
        let originalClient = HermesClient(connection: savedConnection, profile: "default")
        harness.appState.connection = savedConnection
        harness.appState.client = originalClient
        harness.appState.showLogin = false

        let reconnect = Task { @MainActor in
            await harness.appState.reconnectForRetry(purpose: .automaticReturn)
        }
        await gate.waitUntilSuspended()
        XCTAssertTrue(harness.appState.isConnecting)
        XCTAssertEqual(harness.appState.turnState, .reconnecting)

        harness.appState.cancelChatResumeRestoration()
        XCTAssertTrue(harness.appState.isConnecting)
        XCTAssertEqual(harness.appState.turnState, .reconnecting)
        gate.resume()
        await reconnect.value

        XCTAssertTrue(harness.appState.showLogin)
        XCTAssertNil(harness.appState.connection)
        XCTAssertNil(harness.appState.client)
        XCTAssertFalse(harness.appState.isConnecting)
        XCTAssertEqual(harness.appState.turnState, .idle)
        XCTAssertTrue(harness.appState.composerIsEnabled)
    }

    func testViewportCancellationDuringInitialConnectHandsOffToOnePreserveCurrentRetry() async {
        let connectGate = ControlledSuspension()
        let scheduler = ControlledReconnectScheduler()
        let reconnectSpy = ReconnectExecutionSpy()
        let harness = makeHarness(
            reconnectScheduler: scheduler.schedule(after:operation:),
            reconnectExecutor: { purpose in
                reconnectSpy.purposes.append(purpose)
            },
            lifecycleOperations: ChatResumeLifecycleOperations(
                connectClient: { _ in
                    await connectGate.suspend()
                    throw ControlledLifecycleError.failed
                }
            )
        )
        let connection = HermesConnection(
            baseUrl: "https://one.example",
            ticket: "initial-ticket"
        )

        let connect = Task { @MainActor in
            await harness.appState.connect(with: connection)
        }
        await connectGate.waitUntilSuspended()
        XCTAssertTrue(harness.appState.isConnecting)

        harness.appState.cancelChatResumeRestoration()
        XCTAssertTrue(harness.appState.isConnecting)

        connectGate.resume()
        await connect.value
        XCTAssertFalse(harness.appState.isConnecting)
        XCTAssertEqual(harness.appState.turnState, .reconnecting)

        await scheduler.runAll()
        XCTAssertEqual(scheduler.cancelledCount, 0)
        XCTAssertEqual(reconnectSpy.purposes, [.preserveCurrent])
    }

    func testBehaviorChangeDuringReconnectHandsOffToOnePreserveCurrentRetry() async {
        let connectGate = ControlledSuspension()
        let scheduler = ControlledReconnectScheduler()
        let reconnectSpy = ReconnectExecutionSpy()
        let harness = makeHarness(
            reconnectScheduler: scheduler.schedule(after:operation:),
            reconnectExecutor: { purpose in
                reconnectSpy.purposes.append(purpose)
            },
            lifecycleOperations: ChatResumeLifecycleOperations(
                connectClient: { _ in
                    await connectGate.suspend()
                    throw ControlledLifecycleError.failed
                },
                mintTicket: { _ in "refreshed-ticket" }
            )
        )
        harness.appState.connection = HermesConnection(
            baseUrl: "https://one.example",
            ticket: "saved-ticket"
        )
        harness.appState.activeSessionId = "stored-visible"

        let reconnect = Task { @MainActor in
            await harness.appState.reconnectForRetry(purpose: .automaticReturn)
        }
        await connectGate.waitUntilSuspended()
        XCTAssertTrue(harness.appState.isConnecting)
        XCTAssertEqual(harness.appState.turnState, .reconnecting)

        harness.appState.setChatResumeBehavior(.latestActivity)
        XCTAssertTrue(harness.appState.isConnecting)

        connectGate.resume()
        await reconnect.value
        XCTAssertFalse(harness.appState.isConnecting)
        XCTAssertEqual(harness.appState.turnState, .reconnecting)

        await scheduler.runAll()
        XCTAssertEqual(scheduler.cancelledCount, 0)
        XCTAssertEqual(reconnectSpy.purposes, [.preserveCurrent])
    }

    func testFailedAutomaticReconnectRetriesWithoutStickyAutomaticSelection() async {
        let scheduler = ControlledReconnectScheduler()
        let reconnectSpy = ReconnectExecutionSpy()
        let harness = makeHarness(
            reconnectScheduler: scheduler.schedule(after:operation:),
            reconnectExecutor: { purpose in reconnectSpy.purposes.append(purpose) },
            lifecycleOperations: ChatResumeLifecycleOperations(
                connectClient: { _ in throw ControlledLifecycleError.failed },
                mintTicket: { _ in "refreshed-ticket" }
            )
        )
        harness.appState.connection = HermesConnection(
            baseUrl: "https://one.example",
            ticket: "saved-ticket"
        )
        let visible = session("stored-visible")
        harness.appState.sessions = [visible]
        harness.appState.activeSessionId = visible.id

        await harness.appState.reconnectForRetry(purpose: .automaticReturn)
        await scheduler.runAll()

        XCTAssertEqual(reconnectSpy.purposes, [.preserveCurrent])
        XCTAssertEqual(harness.recoverySequence.currentPurpose, .preserveCurrent)
        XCTAssertEqual(harness.appState.activeSessionId, visible.id)
    }

    /// A failed sign-in refresh or ticket retries quietly, as a failed
    /// socket does: a resume's first request often fails before the
    /// network is back. The banner waits until the quiet retries have
    /// failed too (#1624).
    func testFailedTicketShowsItsBannerOnlyAfterTheQuietRetries() async {
        let scheduler = ControlledReconnectScheduler()
        let harness = makeHarness(
            reconnectScheduler: scheduler.schedule(after:operation:),
            lifecycleOperations: ChatResumeLifecycleOperations(
                mintTicket: { _ in throw URLError(.networkConnectionLost) }
            )
        )
        harness.appState.connection = HermesConnection(
            baseUrl: "https://one.example",
            ticket: "saved-ticket"
        )
        harness.appState.gatewayReadinessProbe = { _ in true }

        await harness.appState.reconnectForRetry(purpose: .automaticReturn)
        XCTAssertNil(harness.appState.errorMessage)
        XCTAssertFalse(harness.appState.showsConnectionRepair, "No Repair while it's quiet")
        XCTAssertEqual(scheduler.scheduledCount, 1, "It retries")

        for retry in 1..<AppState.quietReconnectAttempts {
            await scheduler.runNew()
            XCTAssertNil(harness.appState.errorMessage, "Retry \(retry) fails quietly")
            XCTAssertFalse(harness.appState.showsConnectionRepair, "Retry \(retry) offers no Repair")
        }
        await scheduler.runNew()
        XCTAssertTrue(harness.appState.errorMessage?.contains("Failed to refresh the dashboard session") == true)
        XCTAssertEqual(harness.appState.lastConnectionFailure, ConnectionFailureClassifier.classify(URLError(.networkConnectionLost)),
                       "Repair routes from what failed")
        XCTAssertTrue(harness.appState.showsConnectionRepair)
    }

    /// A gateway that stops answering the readiness probe after a quiet
    /// ticket failure still gets its banner and Repair once the quiet
    /// retries are spent, though no ticket is asked for again (#1624).
    func testQuietTicketFailureShowsWhenTheGatewayStopsAnswering() async {
        let scheduler = ControlledReconnectScheduler()
        let harness = makeHarness(
            reconnectScheduler: scheduler.schedule(after:operation:),
            lifecycleOperations: ChatResumeLifecycleOperations(
                mintTicket: { _ in throw URLError(.networkConnectionLost) }
            )
        )
        harness.appState.connection = HermesConnection(
            baseUrl: "https://one.example",
            ticket: "saved-ticket"
        )
        harness.appState.gatewayReadinessProbe = { _ in false }

        await harness.appState.reconnectForRetry(purpose: .automaticReturn)
        for retry in 1..<AppState.quietReconnectAttempts {
            await scheduler.runNew()
            XCTAssertNil(harness.appState.errorMessage, "Probe \(retry) stays quiet")
        }
        await scheduler.runNew()
        XCTAssertTrue(harness.appState.errorMessage?.contains("Failed to refresh the dashboard session") == true)
        XCTAssertTrue(harness.appState.showsConnectionRepair)
    }

    /// A failed send's line is about that send, not the connection: while
    /// the connection is down it alone offers no Repair, and any other
    /// message in its place does (issue 2095, #2110).
    func testAFailedSendsLineAloneOffersNoRepair() {
        let harness = makeHarness()
        harness.appState.connection = HermesConnection(
            baseUrl: "https://one.example",
            ticket: "saved-ticket"
        )
        harness.appState.isConnected = false
        harness.appState.errorMessage = "Failed to send"
        harness.appState.sendFailureShown = "Failed to send"

        XCTAssertFalse(harness.appState.showsConnectionRepair, "a failed send's reason isn't the connection's")

        harness.appState.errorMessage = "Hermes stopped answering"
        XCTAssertTrue(harness.appState.showsConnectionRepair, "another message while it's down still offers Repair")
    }

    /// A send that went through (a steer, a redirect) clears the failed
    /// send's line it set out under, and never a newer failure, even one in
    /// the same words (issue 2115).
    func testASendThatWentThroughClearsOnlyTheLineItSetOutUnder() {
        let harness = makeHarness()
        let appState = harness.appState
        appState.showSendFailure("Failed to send")
        appState.clearSendFailureAfterSend(appState.sendFailureMark)
        XCTAssertNil(appState.errorMessage)
        XCTAssertNil(appState.sendFailureShown)

        appState.showSendFailure("Failed to send")
        let setOutUnder = appState.sendFailureMark
        appState.showSendFailure("Failed to send")
        appState.clearSendFailureAfterSend(setOutUnder)
        XCTAssertEqual(appState.errorMessage, "Failed to send", "a newer failure in the same words stays")
        XCTAssertEqual(appState.sendFailureShown, "Failed to send")
        appState.clearSendFailureAfterSend(nil)
        XCTAssertEqual(appState.errorMessage, "Failed to send", "a send that set out under no line clears none")
    }

    /// A reconnect that succeeds keeps the failed send's line (its words
    /// are back in the composer), while an older banner goes (issue 2115).
    /// Read while the connected session's catalog read is held, before the
    /// harness's chat bootstrap says anything of its own.
    func testAReconnectKeepsTheFailedSendsLine() async {
        let gates = [ControlledSuspension(), ControlledSuspension()]
        var catalogReads = 0
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            connectClient: { _ in },
            loadCatalog: { _, _ in
                let gate = catalogReads < gates.count ? gates[catalogReads] : nil
                catalogReads += 1
                await gate?.suspend()
                return []
            },
            mintTicket: { _ in "fresh-ticket" },
            refreshContext: { _, _ in }
        ))
        let connection = HermesConnection(baseUrl: "https://127.0.0.1:1", ticket: "saved-ticket")
        harness.appState.connection = connection
        harness.appState.isConnected = false
        harness.appState.showSendFailure("Failed to send")

        let first = Task { @MainActor in await harness.appState.connect(with: connection, profile: "default") }
        await gates[0].waitUntilSuspended()
        XCTAssertTrue(harness.appState.isConnected)
        XCTAssertEqual(harness.appState.errorMessage, "Failed to send", "the failed send's line stays")
        gates[0].resume()
        await first.value

        harness.appState.errorMessage = "Hermes stopped answering"
        harness.appState.isConnected = false
        let second = Task { @MainActor in await harness.appState.connect(with: connection, profile: "default") }
        await gates[1].waitUntilSuspended()
        XCTAssertNil(harness.appState.errorMessage, "an older banner goes")
        gates[1].resume()
        await second.value
    }

    /// An older, unrelated message left on screen doesn't offer Repair while
    /// a failed ticket is kept quiet (#1624).
    func testAStaleMessageOffersNoRepairDuringTheQuietRetries() async {
        let scheduler = ControlledReconnectScheduler()
        let harness = makeHarness(
            reconnectScheduler: scheduler.schedule(after:operation:),
            lifecycleOperations: ChatResumeLifecycleOperations(
                mintTicket: { _ in throw URLError(.networkConnectionLost) }
            )
        )
        harness.appState.connection = HermesConnection(
            baseUrl: "https://one.example",
            ticket: "saved-ticket"
        )
        harness.appState.gatewayReadinessProbe = { _ in true }
        harness.appState.errorMessage = "Couldn't save the draft"

        await harness.appState.reconnectForRetry(purpose: .automaticReturn)
        XCTAssertFalse(harness.appState.showsConnectionRepair)
    }

    /// Only a re-auth the network cut off retries quietly; any answer from
    /// the server, a 5xx included, still asks to sign in (#1624).
    func testOnlyANetworkCutReauthRetriesQuietly() {
        XCTAssertTrue(AppState.reauthFailureRetriesQuietly(URLError(.networkConnectionLost)))
        XCTAssertTrue(AppState.reauthFailureRetriesQuietly(URLError(.timedOut)))
        XCTAssertFalse(AppState.reauthFailureRetriesQuietly(AuthClientError.loginFailed(status: 401, detail: "")))
        XCTAssertFalse(AppState.reauthFailureRetriesQuietly(AuthClientError.loginFailed(status: 503, detail: "")))
    }

    /// A link that keeps changing restarts the backoff's count each time;
    /// the failed renewals still surface after the quiet retries (#1624).
    func testQuietTicketFailureSurfacesWhenTheLinkKeepsChanging() async {
        let scheduler = ControlledReconnectScheduler()
        let harness = makeHarness(
            reconnectScheduler: scheduler.schedule(after:operation:),
            lifecycleOperations: ChatResumeLifecycleOperations(
                mintTicket: { _ in throw URLError(.networkConnectionLost) }
            )
        )
        harness.appState.connection = HermesConnection(
            baseUrl: "https://one.example",
            ticket: "saved-ticket"
        )
        harness.appState.gatewayReadinessProbe = { _ in true }

        // Each attempt starts fresh, as after a path change.
        for attempt in 0..<AppState.quietReconnectAttempts {
            await harness.appState.reconnectForRetry(purpose: .automaticReturn)
            XCTAssertNil(harness.appState.errorMessage, "Attempt \(attempt) stays quiet")
        }
        await harness.appState.reconnectForRetry(purpose: .automaticReturn)
        XCTAssertTrue(harness.appState.errorMessage?.contains("Failed to refresh the dashboard session") == true)
        XCTAssertTrue(harness.appState.showsConnectionRepair)
    }

    /// A tapped Reconnect is an answer someone is waiting for: its failed
    /// ticket shows at once, as before #1624. A waiting Siri launch fails
    /// at once on a quiet failure too.
    func testTappedReconnectAndSiriSeeAFailedTicketAtOnce() async {
        let scheduler = ControlledReconnectScheduler()
        let harness = makeHarness(
            reconnectScheduler: scheduler.schedule(after:operation:),
            lifecycleOperations: ChatResumeLifecycleOperations(
                mintTicket: { _ in throw URLError(.networkConnectionLost) }
            )
        )
        harness.appState.connection = HermesConnection(
            baseUrl: "https://one.example",
            ticket: "saved-ticket"
        )
        harness.appState.gatewayReadinessProbe = { _ in true }

        await harness.appState.reconnectForRetry(purpose: .automaticReturn)
        XCTAssertNil(harness.appState.errorMessage, "A resume stays quiet")
        let siri = harness.appState.voiceLaunchConnectionSnapshot()
        XCTAssertEqual(siri.phase, .stableFailure, "Siri doesn't wait out its budget")
        XCTAssertEqual(siri.classifiedFailure, ConnectionFailureClassifier.classify(URLError(.networkConnectionLost)))

        await harness.appState.reconnect()
        XCTAssertTrue(harness.appState.errorMessage?.contains("Failed to refresh the dashboard session") == true,
                      "A tapped Reconnect shows its failure at once")
        XCTAssertTrue(harness.appState.showsConnectionRepair)
    }

    func testFailedColdAutomaticReconnectRetainsSavedSessionPurpose() async {
        let scheduler = ControlledReconnectScheduler()
        let reconnectSpy = ReconnectExecutionSpy()
        let harness = makeHarness(
            reconnectScheduler: scheduler.schedule(after:operation:),
            reconnectExecutor: { purpose in reconnectSpy.purposes.append(purpose) },
            lifecycleOperations: ChatResumeLifecycleOperations(
                connectClient: { _ in throw ControlledLifecycleError.failed },
                mintTicket: { _ in "refreshed-ticket" }
            )
        )
        harness.coordinator.rememberSession(.dashboard(profile: "default", sessionID: "stored-saved"), for: "default")
        harness.appState.connection = HermesConnection(
            baseUrl: "https://one.example",
            ticket: "saved-ticket"
        )

        await harness.appState.reconnectForRetry(purpose: .automaticReturn)
        await scheduler.runAll()

        XCTAssertEqual(reconnectSpy.purposes, [.automaticReturn])
        XCTAssertEqual(harness.recoverySequence.currentPurpose, .automaticReturn)
    }

    func testViewportCancellationDuringInitialConnectHandsOffToPreserveCurrentSynchronization() async {
        let catalogGate = ControlledSuspension()
        let scheduler = ControlledReconnectScheduler()
        let active = session("stored-a")
        let restoredMessages = [
            ChatMessage(id: "restored", role: .assistant, content: "Restored", timestamp: "1")
        ]
        var catalogLoadCount = 0
        var openedSessionIDs: [String] = []
        let harness = makeHarness(
            reconnectScheduler: scheduler.schedule(after:operation:),
            lifecycleOperations: ChatResumeLifecycleOperations(
                connectClient: { _ in },
                loadCatalog: { _, _ in
                    catalogLoadCount += 1
                    if catalogLoadCount == 1 {
                        await catalogGate.suspend()
                    }
                    return [active]
                },
                openSession: { _, sessionID, _ in
                    openedSessionIDs.append(sessionID)
                    return SessionResumeResult(
                        sessionId: sessionID,
                        messages: restoredMessages,
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in },
                loadProfiles: {},
                loadBusyInputMode: { _ in },
                loadProfileDisplayPreferences: {},
                loadSlashCommands: {}
            )
        )
        harness.coordinator.rememberSession(.dashboard(profile: "default", sessionID: active.id), for: "default")
        harness.appState.sessions = [active]
        harness.appState.activeSessionId = active.id
        let connection = HermesConnection(
            baseUrl: "https://one.example",
            ticket: "initial-ticket"
        )

        let connecting = Task { @MainActor in
            await harness.appState.connect(with: connection)
        }
        await catalogGate.waitUntilSuspended()
        // The saved chat's resume goes out beside the list read; the drag
        // comes after it, so the order doesn't depend on scheduling.
        await waitUntil { !openedSessionIDs.isEmpty }
        XCTAssertEqual(openedSessionIDs, [active.id], "resumed beside the list read")
        XCTAssertTrue(harness.appState.isConnected)
        XCTAssertEqual(harness.appState.turnState, .synchronizing)

        harness.appState.cancelChatResumeRestoration()
        XCTAssertTrue(harness.appState.isConnected)
        XCTAssertFalse(harness.appState.isConnecting)
        XCTAssertEqual(harness.appState.turnState, .synchronizing)
        catalogGate.resume()
        await connecting.value

        XCTAssertEqual(catalogLoadCount, 2)
        // The dashboard bridge created by connect() is cold, so the resume
        // begins compact (omit_messages). A bridge that never becomes ready
        // inside its bounded readiness poll must NOT escalate to the legacy
        // full-transcript resume: the bounded history failure surfaces
        // (turnState .reconnecting) and the bounded request retries through
        // reconnect recovery instead — never a giant WebSocket transcript.
        // The viewport-cancellation handoff under test is unchanged by that
        // outcome. The saved chat's resume went out beside the list read
        // before the drag (#2421's early resume), so the handoff's own
        // resume is the second.
        XCTAssertEqual(openedSessionIDs, [active.id, active.id])
        XCTAssertEqual(harness.appState.activeSessionId, active.id)
        XCTAssertTrue(harness.appState.messages.isEmpty)
        XCTAssertTrue(harness.appState.isConnected)
        XCTAssertFalse(harness.appState.isConnecting)
        XCTAssertEqual(harness.appState.turnState, .reconnecting)
        XCTAssertFalse(harness.appState.composerIsEnabled)
        XCTAssertNil(harness.appState.chatResumeRestorationRequest)
        XCTAssertEqual(scheduler.scheduledCount, 0)
    }

    /// The chat the user left goes live while the chat list is still on its
    /// way (Furina's 619-chat list took 3 s on a dashboard switch), and only
    /// once: the list landing doesn't resume it again.
    func testSavedChatResumesBeforeTheChatListLands() async {
        let catalogGate = ControlledSuspension()
        let active = session("stored-a")
        var catalogLoadCount = 0
        var openedSessionIDs: [String] = []
        let harness = makeHarness(
            lifecycleOperations: savedChatFirstOperations(
                catalog: [active, session("newer")],
                gate: catalogGate,
                catalogLoads: { catalogLoadCount += 1 },
                opened: { openedSessionIDs.append($0) }
            )
        )
        harness.coordinator.rememberSession(.dashboard(profile: "default", sessionID: active.id), for: "default")
        harness.appState.sessions = [active]
        let connecting = Task { @MainActor in
            await harness.appState.connect(with: HermesConnection(baseUrl: "https://one.example", ticket: "t"))
        }
        await catalogGate.waitUntilSuspended()
        // Bounded, so a resume that waits for the list again fails here
        // instead of hanging with the gate still closed.
        await waitUntil { !openedSessionIDs.isEmpty }
        XCTAssertEqual(openedSessionIDs, [active.id], "resumed while the list is out")
        catalogGate.resume()
        await connecting.value

        XCTAssertEqual(catalogLoadCount, 1)
        XCTAssertEqual(openedSessionIDs, [active.id], "the list's pick isn't resumed again")
        XCTAssertEqual(harness.appState.activeSessionId, active.id)
        XCTAssertEqual(harness.appState.sessions.map(\.id), [active.id, "newer"], "the live list still lands")
        XCTAssertEqual(harness.appState.turnState, .idle)
    }

    /// The chat you left goes out on the bots on hand (kept from this
    /// dashboard's last read) while the connection's own bots are still on
    /// their way: a slow host answers the profile list in over a second.
    func testSavedChatResumesBeforeTheConnectionsBotsLand() async {
        let catalogGate = ControlledSuspension()
        let rosterGate = ControlledSuspension()
        let active = session("stored-a")
        var openedSessionIDs: [String] = []
        var operations = savedChatFirstOperations(
            catalog: [active, session("other")],
            gate: catalogGate,
            catalogLoads: {},
            opened: { openedSessionIDs.append($0) }
        )
        operations.loadBotRoster = { await rosterGate.suspend() }
        let harness = makeHarness(lifecycleOperations: operations)
        harness.appState.botRoster = [rosterBot("atlas", canonicalID: "stored-atlas")]
        harness.coordinator.rememberSession(.dashboard(profile: "default", sessionID: active.id), for: "default")
        harness.appState.sessions = [active]
        let connecting = Task { @MainActor in
            await harness.appState.connect(with: HermesConnection(baseUrl: "https://one.example", ticket: "t"))
        }
        await rosterGate.waitUntilSuspended()
        await catalogGate.waitUntilSuspended()
        await waitUntil { !openedSessionIDs.isEmpty }
        XCTAssertEqual(openedSessionIDs, [active.id], "resumed while the bots are still out")
        rosterGate.resume()
        catalogGate.resume()
        await connecting.value

        XCTAssertEqual(openedSessionIDs, [active.id], "the list's pick isn't resumed again")
        XCTAssertEqual(harness.appState.activeSessionId, active.id)
    }

    /// A return to the app after the socket went reads the chat list while
    /// the connection's bots are still on their way, as a connect does, and
    /// the chat on screen is resumed beside both: before, the reconnect
    /// waited for the bots, then the list, then resumed the chat.
    func testAReconnectResumesTheOpenChatWhileItsBotsAndListAreStillOut() async {
        let catalogGate = ControlledSuspension()
        let rosterGate = ControlledSuspension()
        let visible = session("stored-visible")
        var catalogLoadCount = 0
        var openedSessionIDs: [String] = []
        var operations = savedChatFirstOperations(
            catalog: [visible, session("other")],
            gate: catalogGate,
            catalogLoads: { catalogLoadCount += 1 },
            opened: { openedSessionIDs.append($0) }
        )
        operations.mintTicket = { _ in "refreshed-ticket" }
        operations.loadBotRoster = { await rosterGate.suspend() }
        let harness = makeHarness(lifecycleOperations: operations)
        harness.appState.connection = HermesConnection(baseUrl: "https://one.example", ticket: "saved-ticket")
        harness.appState.botRoster = [rosterBot("atlas", canonicalID: "stored-atlas")]
        harness.appState.sessions = [visible]
        harness.appState.activeSessionId = visible.id
        let reconnecting = Task { @MainActor in
            await harness.appState.reconnectForRetry(purpose: .preserveCurrent)
        }
        await rosterGate.waitUntilSuspended()
        await catalogGate.waitUntilSuspended()
        XCTAssertEqual(catalogLoadCount, 1, "the list is being read while the bots are still out")
        await waitUntil { !openedSessionIDs.isEmpty }
        XCTAssertEqual(openedSessionIDs, [visible.id], "the open chat is resumed while both are still out")
        await waitUntil { harness.appState.turnState == .idle }
        XCTAssertEqual(harness.appState.turnState, .idle, "and usable")
        catalogGate.resume()
        rosterGate.resume()
        await reconnecting.value

        XCTAssertEqual(openedSessionIDs, [visible.id], "the list landing doesn't resume it again")
        XCTAssertEqual(harness.appState.activeSessionId, visible.id)
        XCTAssertEqual(harness.appState.sessions.map(\.id), [visible.id, "other"], "the live list still lands")
        XCTAssertTrue(harness.appState.isConnected)
    }

    /// The connection's bots are asked for once the open chat has opened,
    /// not beside it: sent together, the chat's history came back behind
    /// the bots' reads. The chat list is still read at once.
    func testAReconnectAsksForItsBotsOnceTheOpenChatHasOpened() async {
        let catalogGate = ControlledSuspension()
        let visible = session("stored-visible")
        var order: [String] = []
        var operations = savedChatFirstOperations(
            catalog: [visible, session("other")],
            gate: catalogGate,
            catalogLoads: { order.append("list") },
            opened: { order.append("chat \($0)") }
        )
        operations.mintTicket = { _ in "refreshed-ticket" }
        operations.loadBotRoster = { order.append("bots") }
        let harness = makeHarness(lifecycleOperations: operations)
        harness.appState.connection = HermesConnection(baseUrl: "https://one.example", ticket: "saved-ticket")
        harness.appState.botRoster = [rosterBot("atlas", canonicalID: "stored-atlas")]
        harness.appState.sessions = [visible]
        harness.appState.activeSessionId = visible.id
        let reconnecting = Task { @MainActor in
            await harness.appState.reconnectForRetry(purpose: .preserveCurrent)
        }
        await catalogGate.waitUntilSuspended()
        await waitUntil { order.contains("bots") }
        XCTAssertEqual(order, ["list", "chat \(visible.id)", "bots"], "while the list is still out")
        catalogGate.resume()
        await reconnecting.value

        XCTAssertEqual(order, ["list", "chat \(visible.id)", "bots"], "each once")
    }

    /// With no chat to open ahead of the list, the bots are asked for at
    /// once, beside the list, as before.
    func testAReconnectWithNoChatOpenAsksForItsBotsBesideTheList() async {
        let catalogGate = ControlledSuspension()
        var order: [String] = []
        var operations = savedChatFirstOperations(
            catalog: [session("other")],
            gate: catalogGate,
            catalogLoads: { order.append("list") },
            opened: { _ in }
        )
        operations.mintTicket = { _ in "refreshed-ticket" }
        operations.loadBotRoster = { order.append("bots") }
        let harness = makeHarness(lifecycleOperations: operations)
        harness.appState.connection = HermesConnection(baseUrl: "https://one.example", ticket: "saved-ticket")
        harness.appState.botRoster = [rosterBot("atlas", canonicalID: "stored-atlas")]
        let reconnecting = Task { @MainActor in
            await harness.appState.reconnectForRetry(purpose: .preserveCurrent)
        }
        await catalogGate.waitUntilSuspended()
        await waitUntil { order.contains("bots") }
        XCTAssertEqual(Set(order), ["list", "bots"], "both out while the list is still gated")
        catalogGate.resume()
        await reconnecting.value
    }

    /// Under Jump to latest activity the bots wait for the newest chats'
    /// short read too: the chat it picks opens first, then the bots go out.
    func testAReconnectAsksForItsBotsOnceTheNewestChatHasOpened() async {
        let catalogGate = ControlledSuspension()
        let newer = session("newer")
        var order: [String] = []
        var operations = savedChatFirstOperations(
            catalog: [newer, session("older")],
            gate: catalogGate,
            catalogLoads: { order.append("list") },
            opened: { order.append("chat \($0)") },
            newest: [newer, session("older")]
        )
        operations.mintTicket = { _ in "refreshed-ticket" }
        operations.loadBotRoster = { order.append("bots") }
        let harness = makeHarness(lifecycleOperations: operations)
        harness.appState.setChatResumeBehavior(.latestActivity)
        harness.appState.connection = HermesConnection(baseUrl: "https://one.example", ticket: "saved-ticket")
        harness.appState.botRoster = [rosterBot("atlas", canonicalID: "stored-atlas")]
        let reconnecting = Task { @MainActor in
            await harness.appState.reconnectForRetry(purpose: .automaticReturn)
        }
        await catalogGate.waitUntilSuspended()
        await waitUntil { order.contains("bots") }
        XCTAssertEqual(order, ["list", "chat \(newer.id)", "bots"], "while the list is still out")
        catalogGate.resume()
        await reconnecting.value

        XCTAssertEqual(order, ["list", "chat \(newer.id)", "bots"], "each once")
    }

    /// A short read that fails picks no chat: the bots go out then, beside
    /// the list, rather than waiting for it.
    func testAReconnectAsksForItsBotsBesideTheListWhenTheNewestChatsPickNone() async {
        let catalogGate = ControlledSuspension()
        var order: [String] = []
        var operations = savedChatFirstOperations(
            catalog: [session("other")],
            gate: catalogGate,
            catalogLoads: { order.append("list") },
            opened: { _ in }
        )
        operations.mintTicket = { _ in "refreshed-ticket" }
        operations.loadBotRoster = { order.append("bots") }
        let harness = makeHarness(lifecycleOperations: operations)
        harness.appState.setChatResumeBehavior(.latestActivity)
        harness.appState.connection = HermesConnection(baseUrl: "https://one.example", ticket: "saved-ticket")
        harness.appState.botRoster = [rosterBot("atlas", canonicalID: "stored-atlas")]
        let reconnecting = Task { @MainActor in
            await harness.appState.reconnectForRetry(purpose: .automaticReturn)
        }
        await catalogGate.waitUntilSuspended()
        await waitUntil { order.contains("bots") }
        XCTAssertEqual(Set(order), ["list", "bots"], "both out while the list is still gated")
        catalogGate.resume()
        await reconnecting.value
    }

    /// The open chat's resume that fails beside the list isn't asked a
    /// second time once the list lands: one failure, as when the list's
    /// own resume failed, and the connection's retry asks next.
    func testAnOpenChatsFailedEarlyResumeIsNotAskedAgainByTheList() async {
        let catalogGate = ControlledSuspension()
        let visible = session("stored-visible")
        var attempts = 0
        var operations = savedChatFirstOperations(
            catalog: [visible],
            gate: catalogGate,
            catalogLoads: {},
            opened: { _ in }
        )
        operations.mintTicket = { _ in "refreshed-ticket" }
        operations.openSession = { _, _, compact in
            if compact { attempts += 1 }
            throw ControlledLifecycleError.failed
        }
        let harness = makeHarness(lifecycleOperations: operations)
        harness.appState.connection = HermesConnection(baseUrl: "https://one.example", ticket: "saved-ticket")
        harness.appState.sessions = [visible]
        harness.appState.activeSessionId = visible.id
        let reconnecting = Task { @MainActor in
            await harness.appState.reconnectForRetry(purpose: .preserveCurrent)
        }
        await catalogGate.waitUntilSuspended()
        await waitUntil { attempts > 0 }
        XCTAssertEqual(attempts, 1)
        catalogGate.resume()
        await reconnecting.value

        XCTAssertEqual(attempts, 1, "the list landing doesn't ask again")
        XCTAssertEqual(harness.appState.activeSessionId, visible.id, "the chat stays on screen")
    }

    /// Nor by the fallback for a chat the fresh list omits: that resume
    /// already failed beside the list in this sync.
    func testAnOpenChatsFailedEarlyResumeIsNotAskedAgainWhenTheListOmitsIt() async {
        let catalogGate = ControlledSuspension()
        let visible = session("stored-visible")
        var attempts = 0
        var operations = savedChatFirstOperations(
            catalog: [session("other")],
            gate: catalogGate,
            catalogLoads: {},
            opened: { _ in }
        )
        operations.mintTicket = { _ in "refreshed-ticket" }
        operations.openSession = { _, sessionID, compact in
            if compact, sessionID == visible.id { attempts += 1 }
            throw ControlledLifecycleError.failed
        }
        let harness = makeHarness(lifecycleOperations: operations)
        harness.appState.connection = HermesConnection(baseUrl: "https://one.example", ticket: "saved-ticket")
        harness.appState.sessions = [visible]
        harness.appState.activeSessionId = visible.id
        let reconnecting = Task { @MainActor in
            await harness.appState.reconnectForRetry(purpose: .preserveCurrent)
        }
        await catalogGate.waitUntilSuspended()
        await waitUntil { attempts > 0 }
        XCTAssertEqual(attempts, 1)
        catalogGate.resume()
        await reconnecting.value

        XCTAssertEqual(attempts, 1, "the list omitting it doesn't ask again")
    }

    /// An answer the fresh list has to judge (a runtime id the open chat
    /// didn't answer to, no stored id named) isn't taken beside the list:
    /// it waits for the list and is judged with its rows, asked once.
    func testAnOpenChatsUnprovenEarlyAnswerIsLeftToTheList() async {
        let catalogGate = ControlledSuspension()
        let visible = session("stored-visible")
        var asked = 0
        var operations = savedChatFirstOperations(
            catalog: [visible],
            gate: catalogGate,
            catalogLoads: {},
            opened: { _ in }
        )
        operations.mintTicket = { _ in "refreshed-ticket" }
        operations.openSession = { _, _, compact in
            if compact { asked += 1 }
            return SessionResumeResult(
                sessionId: "runtime-new",
                messages: [ChatMessage(id: "m1", role: .assistant, content: "Hi", timestamp: "1")],
                snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
            )
        }
        let harness = makeHarness(lifecycleOperations: operations)
        harness.appState.connection = HermesConnection(baseUrl: "https://one.example", ticket: "saved-ticket")
        harness.appState.sessions = [visible]
        harness.appState.activeSessionId = visible.id
        let reconnecting = Task { @MainActor in
            await harness.appState.reconnectForRetry(purpose: .preserveCurrent)
        }
        await catalogGate.waitUntilSuspended()
        await waitUntil { asked > 0 }
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(asked, 1, "asked once beside the list")
        XCTAssertEqual(harness.appState.activeSessionId, visible.id, "not rebound before the list lands")
        catalogGate.resume()
        await reconnecting.value

        XCTAssertEqual(asked, 1, "judged with the list in hand, not asked again")
        XCTAssertFalse(harness.appState.shownChat.reconciliationAwaitsTheList, "the list answered")
    }

    /// The list read failing while that answer waits takes nothing from
    /// it: the chat stays as it was, marked as still owed the list, and
    /// isn't asked again in this sync.
    func testAnOpenChatsUnprovenEarlyAnswerIsDroppedWhenTheListFails() async {
        let catalogGate = ControlledSuspension()
        let scheduler = ControlledReconnectScheduler()
        let visible = session("stored-visible")
        var asked = 0
        var operations = savedChatFirstOperations(
            catalog: [visible],
            gate: catalogGate,
            catalogLoads: {},
            opened: { _ in },
            failList: true
        )
        operations.mintTicket = { _ in "refreshed-ticket" }
        operations.openSession = { _, _, compact in
            if compact { asked += 1 }
            return SessionResumeResult(
                sessionId: "runtime-new",
                messages: [ChatMessage(id: "m1", role: .assistant, content: "Hi", timestamp: "1")],
                snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
            )
        }
        let harness = makeHarness(
            reconnectScheduler: scheduler.schedule(after:operation:),
            lifecycleOperations: operations
        )
        harness.appState.connection = HermesConnection(baseUrl: "https://one.example", ticket: "saved-ticket")
        harness.appState.sessions = [visible]
        harness.appState.activeSessionId = visible.id
        let reconnecting = Task { @MainActor in
            await harness.appState.reconnectForRetry(purpose: .preserveCurrent)
        }
        await catalogGate.waitUntilSuspended()
        await waitUntil { asked > 0 }
        catalogGate.resume()
        await reconnecting.value

        XCTAssertEqual(asked, 1, "not asked again once the list failed")
        XCTAssertEqual(harness.appState.activeSessionId, visible.id, "not rebound to the unjudged answer")
        XCTAssertTrue(harness.appState.shownChat.reconciliationAwaitsTheList)
    }

    /// Another chat opened while that answer waits keeps the screen: the
    /// waiting resume writes nothing to it once the list lands.
    func testAnOpenChatsUnprovenEarlyAnswerLeavesAChatOpenedMeanwhileAlone() async {
        let catalogGate = ControlledSuspension()
        let visible = session("stored-visible")
        let other = session("stored-other")
        var asked = 0
        var operations = savedChatFirstOperations(
            catalog: [visible, other],
            gate: catalogGate,
            catalogLoads: {},
            opened: { _ in }
        )
        operations.mintTicket = { _ in "refreshed-ticket" }
        operations.openSession = { _, sessionID, compact in
            if compact, sessionID == visible.id { asked += 1 }
            return SessionResumeResult(
                sessionId: sessionID == visible.id ? "runtime-new" : sessionID,
                messages: [ChatMessage(id: "m-\(sessionID)", role: .assistant, content: "Hi", timestamp: "1")],
                snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
            )
        }
        let harness = makeHarness(lifecycleOperations: operations)
        harness.appState.connection = HermesConnection(baseUrl: "https://one.example", ticket: "saved-ticket")
        harness.appState.sessions = [visible, other]
        harness.appState.activeSessionId = visible.id
        let reconnecting = Task { @MainActor in
            await harness.appState.reconnectForRetry(purpose: .preserveCurrent)
        }
        await catalogGate.waitUntilSuspended()
        await waitUntil { asked > 0 }
        for _ in 0..<200 { await Task.yield() }
        _ = await harness.appState.openSession(other.id)
        XCTAssertEqual(harness.appState.activeSessionId, other.id)
        catalogGate.resume()
        await reconnecting.value

        XCTAssertEqual(asked, 1, "the chat that lost the screen isn't asked again")
        XCTAssertEqual(harness.appState.activeSessionId, other.id, "the chat opened meanwhile keeps the screen")
        XCTAssertFalse(harness.appState.shownChat.reconciliationAwaitsTheList, "and none of the wait's state")
    }

    /// An open chat this run already found gone from Hermes isn't asked
    /// for beside the list: the list decides, as before.
    func testAnOpenChatFoundGoneWaitsForTheList() async {
        let catalogGate = ControlledSuspension()
        let visible = session("stored-visible")
        var openedSessionIDs: [String] = []
        var operations = savedChatFirstOperations(
            catalog: [visible, session("other")],
            gate: catalogGate,
            catalogLoads: {},
            opened: { openedSessionIDs.append($0) }
        )
        operations.mintTicket = { _ in "refreshed-ticket" }
        let harness = makeHarness(lifecycleOperations: operations)
        harness.appState.connection = HermesConnection(baseUrl: "https://one.example", ticket: "saved-ticket")
        harness.appState.sessions = [visible]
        harness.appState.activeSessionId = visible.id
        let key = "\(harness.appState.activeDashboardID?.uuidString ?? "-")|\(harness.appState.activeProfile)"
        harness.appState.deadResumeRowIDs[key] = [visible.id]
        let reconnecting = Task { @MainActor in
            await harness.appState.reconnectForRetry(purpose: .preserveCurrent)
        }
        await catalogGate.waitUntilSuspended()
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(openedSessionIDs, [], "nothing is resumed while the list is out")
        catalogGate.resume()
        // What the list then does with it is as before this resume went
        // out early (a row that resumes after all is alive again).
        await reconnecting.value
    }

    /// The connection's bots, landing after the chat went out on the kept
    /// ones, say a bot owns it: the list decides again, and opens it as
    /// that bot's chat, on the bot's profile, as it does with the bots in
    /// hand.
    func testABotOwningTheChatResumedBeforeItsBotsLandedHandsThePickToTheList() async {
        let catalogGate = ControlledSuspension()
        let rosterGate = ControlledSuspension()
        let active = session("stored-a")
        let other = session("other")
        var openedSessionIDs: [String] = []
        var opens: [String] = []
        var landRoster: @MainActor () -> Void = {}
        var operations = savedChatFirstOperations(
            catalog: [active, other],
            gate: catalogGate,
            catalogLoads: {},
            opened: { openedSessionIDs.append($0) }
        )
        operations.openSessionWithProfile = { _, sessionID, compact, profile in
            if compact {
                openedSessionIDs.append(sessionID)
                opens.append("\(sessionID)@\(profile ?? "-")")
            }
            return SessionResumeResult(
                sessionId: sessionID,
                messages: [ChatMessage(id: "m-\(sessionID)", role: .assistant, content: "Hi", timestamp: "1")],
                snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
            )
        }
        operations.loadBotRoster = {
            await rosterGate.suspend()
            landRoster()
        }
        let harness = makeHarness(lifecycleOperations: operations)
        let appState = harness.appState
        landRoster = { appState.botRoster = [self.rosterBot("atlas", canonicalID: active.id)] }
        appState.botRoster = [rosterBot("atlas", canonicalID: "stored-atlas")]
        harness.coordinator.rememberSession(.dashboard(profile: "default", sessionID: active.id), for: "default")
        appState.sessions = [active]
        let connecting = Task { @MainActor in
            await appState.connect(with: HermesConnection(baseUrl: "https://one.example", ticket: "t"))
        }
        await rosterGate.waitUntilSuspended()
        await catalogGate.waitUntilSuspended()
        await waitUntil { !openedSessionIDs.isEmpty }
        XCTAssertEqual(openedSessionIDs, [active.id], "went out on the kept bots")
        rosterGate.resume()
        catalogGate.resume()
        await connecting.value

        XCTAssertEqual(openedSessionIDs.first, active.id)
        XCTAssertEqual(opens.last, "\(active.id)@atlas", "opened again as the bot's chat: \(opens)")
        XCTAssertNotEqual(appState.activeSessionId, other.id, "not swapped for an ordinary chat")
    }

    /// An untyped (v1) reference can't be told from a bot chat without the
    /// list's evidence: it waits for the list, as before.
    func testUnverifiedSavedChatWaitsForTheChatList() async {
        let active = session("stored-a")
        let opened = await openedBeforeTheListLands(rows: [active]) { appState, coordinator in
            coordinator.rememberSession(
                .dashboard(profile: "default", sessionID: active.id, isUnverified: true),
                for: "default"
            )
        }
        XCTAssertTrue(opened.isEmpty, "nothing resumed before the list: \(opened)")
    }

    /// A chat the last list didn't show (an older one past its newest page,
    /// or one deleted since) is the live list's to find, as before.
    func testSavedChatTheListDidNotShowWaitsForTheChatList() async {
        let opened = await openedBeforeTheListLands(rows: [session("other")]) { appState, coordinator in
            coordinator.rememberSession(.dashboard(profile: "default", sessionID: "stored-a"), for: "default")
        }
        XCTAssertTrue(opened.isEmpty, "nothing resumed before the list: \(opened)")
    }

    /// A New Chat that comes in while the list read starts is the
    /// destination: the saved chat doesn't go out ahead of it.
    func testNewChatArrivingAsTheListGoesOutKeepsTheSavedChatBack() async {
        let row = session("stored-a")
        let opened = await openedBeforeTheListLands(
            rows: [row],
            whileListing: { appState in
                appState.pendingNewChat = WidgetWorkspaceID(dashboardID: UUID(), profile: "default")
            }
        ) { _, coordinator in
            coordinator.rememberSession(.dashboard(profile: "default", sessionID: row.id), for: "default")
        }
        XCTAssertTrue(opened.isEmpty, "nothing resumed before the list: \(opened)")
    }

    /// An open of its own (a link, Siri, CarPlay) that begins as the list
    /// read starts takes the reconciliation: the saved chat doesn't go out
    /// over it.
    func testAnOpenBegunAsTheListGoesOutKeepsTheSavedChatBack() async {
        let row = session("stored-a")
        let opened = await openedBeforeTheListLands(
            rows: [row],
            whileListing: { appState in _ = appState.beginReconciliation() }
        ) { _, coordinator in
            coordinator.rememberSession(.dashboard(profile: "default", sessionID: row.id), for: "default")
        }
        XCTAssertTrue(opened.isEmpty, "nothing resumed before the list: \(opened)")
    }

    /// A list read that has already failed leaves the chat to the
    /// connection's retry, as before.
    func testListFailingAtOnceKeepsTheSavedChatBack() async {
        let row = session("stored-a")
        let opened = await openedBeforeTheListLands(rows: [row], listFailsAtOnce: true) { _, coordinator in
            coordinator.rememberSession(.dashboard(profile: "default", sessionID: row.id), for: "default")
        }
        XCTAssertTrue(opened.isEmpty, "nothing resumed after a failed list: \(opened)")
    }

    /// A row with the reserved Bot Chat title is never an ordinary resume,
    /// even before the roster is read (a cold launch).
    func testSavedChatWithTheBotChatTitleWaitsForTheChatList() async {
        let row = session("stored-a", title: BotMode.canonicalChatTitle)
        let opened = await openedBeforeTheListLands(rows: [row]) { _, coordinator in
            coordinator.rememberSession(.dashboard(profile: "default", sessionID: row.id), for: "default")
        }
        XCTAssertTrue(opened.isEmpty, "nothing resumed before the list: \(opened)")
    }

    /// Another chat on screen: which one to show is the list's call (an edit
    /// there while the list is out keeps it).
    func testSavedChatWaitsWhileAnotherChatIsOnScreen() async {
        let saved = session("stored-b")
        // A connection puts the saved chat on screen as it starts, so the
        // other chat is opened while the socket connects.
        let opened = await openedBeforeTheListLands(
            rows: [saved, session("stored-a")],
            whileConnecting: { appState in appState.activeSessionId = "stored-a" }
        ) { _, coordinator in
            coordinator.rememberSession(.dashboard(profile: "default", sessionID: saved.id), for: "default")
        }
        XCTAssertTrue(opened.isEmpty, "nothing resumed before the list: \(opened)")
    }

    /// A saved row that owns the chat by its stored id (the runtime id is
    /// the row's own) is the chat's own row, as nesting reads it.
    func testSavedChatListedByItsStoredIDResumesBeforeTheChatList() async {
        let row = session("runtime-a", storedID: "stored-a")
        let opened = await openedBeforeTheListLands(rows: [row]) { appState, coordinator in
            coordinator.rememberSession(.dashboard(profile: "default", sessionID: "stored-a"), for: "default")
        }
        XCTAssertEqual(opened, ["stored-a"])
    }

    /// The chat went live before the list, then the list failed: the chat
    /// stays live and the list says it failed. No reconnect, which would take
    /// the live chat down over a list.
    func testListFailingAfterTheSavedChatResumedKeepsTheChatLive() async {
        let catalogGate = ControlledSuspension()
        let scheduler = ControlledReconnectScheduler()
        let active = session("stored-a")
        var openedSessionIDs: [String] = []
        let harness = makeHarness(
            reconnectScheduler: scheduler.schedule(after:operation:),
            lifecycleOperations: savedChatFirstOperations(
                catalog: [active],
                gate: catalogGate,
                catalogLoads: {},
                opened: { openedSessionIDs.append($0) },
                failList: true
            )
        )
        harness.coordinator.rememberSession(.dashboard(profile: "default", sessionID: active.id), for: "default")
        harness.appState.sessions = [active]
        let connecting = Task { @MainActor in
            await harness.appState.connect(with: HermesConnection(baseUrl: "https://one.example", ticket: "t"))
        }
        await catalogGate.waitUntilSuspended()
        // Bounded, so a resume that waits for the list again fails here
        // instead of hanging with the gate still closed.
        await waitUntil { !openedSessionIDs.isEmpty }
        catalogGate.resume()
        await connecting.value

        XCTAssertEqual(openedSessionIDs, [active.id])
        XCTAssertEqual(harness.appState.activeSessionId, active.id)
        XCTAssertNotEqual(harness.appState.turnState, .reconnecting)
        XCTAssertEqual(scheduler.scheduledCount, 0, "a failed list doesn't reconnect a live chat")
        guard case .failed = harness.appState.sessionCatalogLoadState.phase else {
            return XCTFail("the list says it failed: \(harness.appState.sessionCatalogLoadState.phase)")
        }
    }

    /// Hermes refused the saved chat for good before the list landed (it was
    /// deleted elsewhere): the list goes on from that answer, retiring it and
    /// opening the newest chat, without asking for the deleted one again.
    func testSavedChatRefusedBeforeTheListIsNotAskedForAgain() async {
        let deleted = session("stored-deleted")
        let newest = session("stored-newest")
        var requests: [String] = []
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [newest] },
                openSession: { _, sessionID, _ in
                    requests.append(sessionID)
                    if sessionID == deleted.id {
                        throw RpcError(code: 4007, message: "Session not found")
                    }
                    return SessionResumeResult(
                        sessionId: sessionID,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        installComposerClient(in: harness)
        harness.coordinator.rememberSession(.dashboard(profile: "default", sessionID: deleted.id), for: "default")
        harness.appState.sessions = [deleted, newest]

        await harness.appState.syncSession(purpose: .automaticReturn, using: nil, automaticWorkToken: nil)

        XCTAssertEqual(requests, [deleted.id, newest.id], "the deleted chat is asked for once")
        XCTAssertEqual(harness.appState.activeSessionId, newest.id)
    }

    private func openedBeforeTheListLands(
        rows: [SessionSummary],
        whileConnecting: ((AppState) -> Void)? = nil,
        whileListing: ((AppState) -> Void)? = nil,
        listFailsAtOnce: Bool = false,
        newest: [SessionSummary]? = nil,
        configure: (AppState, ChatResumeCoordinator) -> Void
    ) async -> [String] {
        let catalogGate = ControlledSuspension()
        var openedBeforeList: [String] = []
        var listLanded = false
        var connected: @MainActor () -> Void = {}
        var listing: @MainActor () -> Void = {}
        // A failed list's retry stays scheduled, never run, here.
        let scheduler = ControlledReconnectScheduler()
        let harness = makeHarness(
            reconnectScheduler: scheduler.schedule(after:operation:),
            lifecycleOperations: savedChatFirstOperations(
                catalog: rows,
                gate: catalogGate,
                catalogLoads: { listing() },
                opened: { if !listLanded { openedBeforeList.append($0) } },
                connected: { connected() },
                failAtOnce: listFailsAtOnce,
                newest: newest
            )
        )
        if let whileListing {
            let appState = harness.appState
            listing = { whileListing(appState) }
        }
        if let whileConnecting {
            let appState = harness.appState
            connected = { whileConnecting(appState) }
        }
        harness.appState.sessions = rows
        configure(harness.appState, harness.coordinator)
        let connecting = Task { @MainActor in
            await harness.appState.connect(with: HermesConnection(baseUrl: "https://one.example", ticket: "t"))
        }
        if !listFailsAtOnce { await catalogGate.waitUntilSuspended() }
        for _ in 0..<50 { await Task.yield() }
        // A failed list never lands: every open until the connect ends counts.
        listLanded = !listFailsAtOnce
        catalogGate.resume()
        await connecting.value
        return openedBeforeList
    }

    /// Shows `rows` as the list kept from the dashboard's last visit, as a
    /// switch does until the live list lands.
    private func keepChatList(_ rows: [SessionSummary], in appState: AppState) {
        guard let dashboardID = appState.activeDashboardID else {
            XCTFail("no dashboard to keep a list for")
            return
        }
        appState.savedChatList = SavedChatListPresentation(
            dashboardID: dashboardID,
            profile: appState.activeProfile,
            list: SavedChatList.capture(
                sessions: rows,
                cronSessions: [],
                isPinned: { _ in false },
                voiceTags: [:],
                projects: [],
                supportsProjects: false
            )
        )
    }

    private func rosterBot(_ name: String, canonicalID: String) -> BotProfile {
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
            canonicalSession: BotCanonicalSession(id: canonicalID, resolvedID: nil, lastActive: nil, preview: nil),
            lastActive: nil
        )
    }

    private func savedChatFirstOperations(
        catalog: [SessionSummary],
        gate: ControlledSuspension,
        catalogLoads: @escaping @MainActor () -> Void,
        opened: @escaping @MainActor (String) -> Void,
        failList: Bool = false,
        connected: @escaping @MainActor () -> Void = {},
        failAtOnce: Bool = false,
        newest: [SessionSummary]? = nil
    ) -> ChatResumeLifecycleOperations {
        var operations = ChatResumeLifecycleOperations(
            connectClient: { _ in connected() },
            loadCatalog: { _, _ in
                catalogLoads()
                if failAtOnce { throw ControlledLifecycleError.failed }
                await gate.suspend()
                if failList { throw ControlledLifecycleError.failed }
                return catalog
            },
            openSession: { _, sessionID, compact in
                // One resume is a compact one, then (no history source here)
                // the same chat with its transcript: counted once.
                if compact { opened(sessionID) }
                return SessionResumeResult(
                    sessionId: sessionID,
                    messages: [ChatMessage(id: "m-\(sessionID)", role: .assistant, content: "Hi", timestamp: "1")],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            persistedTranscript: { _, _, _ in .unavailable },
            refreshContext: { _, _ in },
            loadProfiles: {},
            loadBusyInputMode: { _ in },
            loadProfileDisplayPreferences: {},
            loadSlashCommands: {}
        )
        // Jump to latest activity's short read: nil stands for one that
        // fails, as it does with no dashboard.
        operations.loadNewestChats = { _ in
            guard let newest else { throw ControlledLifecycleError.failed }
            return newest
        }
        return operations
    }

    /// Jump to latest activity opens the newest chat from the short read
    /// while the whole list is still out, and the list doesn't open it again.
    func testLatestActivityOpensTheNewestChatBeforeTheListLands() async {
        let newer = session("newer")
        let older = session("older")
        var openedSessionIDs: [String] = []
        let catalogGate = ControlledSuspension()
        let harness = makeHarness(
            lifecycleOperations: savedChatFirstOperations(
                catalog: [newer, older],
                gate: catalogGate,
                catalogLoads: {},
                opened: { openedSessionIDs.append($0) },
                newest: [newer, older]
            )
        )
        harness.appState.setChatResumeBehavior(.latestActivity)
        let connecting = Task { @MainActor in
            await harness.appState.connect(with: HermesConnection(baseUrl: "https://one.example", ticket: "t"))
        }
        await catalogGate.waitUntilSuspended()
        await waitUntil { !openedSessionIDs.isEmpty }
        XCTAssertEqual(openedSessionIDs, [newer.id], "opened while the list is out")
        catalogGate.resume()
        await connecting.value
        XCTAssertEqual(openedSessionIDs, [newer.id], "the list's pick isn't opened again")
        XCTAssertEqual(harness.appState.activeSessionId, newer.id)
        XCTAssertEqual(harness.appState.turnState, .idle)
    }

    /// The whole list can name a newer chat than the short read did: that
    /// one opens once the list lands.
    func testLatestActivityOpensTheListsNewerChatWhenTheShortReadMissedIt() async {
        let listed = session("listed-newest")
        let older = session("older")
        var openedSessionIDs: [String] = []
        let catalogGate = ControlledSuspension()
        let harness = makeHarness(
            lifecycleOperations: savedChatFirstOperations(
                catalog: [listed, older],
                gate: catalogGate,
                catalogLoads: {},
                opened: { openedSessionIDs.append($0) },
                newest: [older]
            )
        )
        harness.appState.setChatResumeBehavior(.latestActivity)
        let connecting = Task { @MainActor in
            await harness.appState.connect(with: HermesConnection(baseUrl: "https://one.example", ticket: "t"))
        }
        await catalogGate.waitUntilSuspended()
        await waitUntil { !openedSessionIDs.isEmpty }
        XCTAssertEqual(openedSessionIDs, [older.id])
        catalogGate.resume()
        await connecting.value
        XCTAssertEqual(openedSessionIDs, [older.id, listed.id])
        XCTAssertEqual(harness.appState.activeSessionId, listed.id)
    }

    /// A short read that fails leaves the pick to the list, as before.
    func testLatestActivityWaitsForTheListWhenTheNewestChatsReadFails() async {
        let newer = session("newer")
        let opened = await openedBeforeTheListLands(rows: [newer], newest: nil) { appState, _ in
            appState.setChatResumeBehavior(.latestActivity)
        }
        XCTAssertTrue(opened.isEmpty, "nothing opened before the list: \(opened)")
    }

    /// A list that lands before the short read picks at once: the short
    /// read doesn't hold it (both through the page just after a browser
    /// sign-in, say).
    func testLatestActivityOpensTheListsPickWhenTheListLandsBeforeTheNewestChats() async {
        let newer = session("newer")
        let older = session("older")
        var openedSessionIDs: [String] = []
        let catalogGate = ControlledSuspension()
        let newestGate = ControlledSuspension()
        var operations = savedChatFirstOperations(
            catalog: [newer, older],
            gate: catalogGate,
            catalogLoads: {},
            opened: { openedSessionIDs.append($0) }
        )
        operations.loadNewestChats = { _ in
            await newestGate.suspend()
            return [older]
        }
        let harness = makeHarness(lifecycleOperations: operations)
        harness.appState.setChatResumeBehavior(.latestActivity)
        let connecting = Task { @MainActor in
            await harness.appState.connect(with: HermesConnection(baseUrl: "https://one.example", ticket: "t"))
        }
        await catalogGate.waitUntilSuspended()
        await newestGate.waitUntilSuspended()
        catalogGate.resume()
        await connecting.value

        XCTAssertEqual(openedSessionIDs, [newer.id], "the list's pick, with the short read still out")
        XCTAssertEqual(harness.appState.activeSessionId, newer.id)
        newestGate.resume()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(openedSessionIDs, [newer.id], "the short read's late answer opens nothing")
    }

    /// The list kept from last time names the newest chat: it opens at
    /// once, without waiting on the short read (which could take 2 s on a
    /// busy host).
    func testLatestActivityOpensTheKeptListsNewestChatWithoutTheShortRead() async {
        let kept = session("kept-newest")
        let older = session("older")
        var shortReads = 0
        var openedSessionIDs: [String] = []
        let catalogGate = ControlledSuspension()
        var keepList: @MainActor () -> Void = {}
        var operations = savedChatFirstOperations(
            catalog: [kept, older],
            gate: catalogGate,
            catalogLoads: {},
            opened: { openedSessionIDs.append($0) },
            connected: { keepList() }
        )
        operations.loadNewestChats = { _ in
            shortReads += 1
            return [older]
        }
        let harness = makeHarness(lifecycleOperations: operations)
        harness.appState.setChatResumeBehavior(.latestActivity)
        // Two quiet change reads before: the sync's changed list brings the
        // change signal's wait back to 5 s.
        harness.appState.catalogChangeSignal.noteSignalRead(listedTheSameRows: true)
        harness.appState.catalogChangeSignal.noteSignalRead(listedTheSameRows: true)
        XCTAssertEqual(harness.appState.catalogChangeSignal.interval, 20)
        let appState = harness.appState
        keepList = { [weak self, weak appState] in
            guard let self, let appState else { return }
            self.keepChatList([kept, older], in: appState)
        }
        let connecting = Task { @MainActor in
            await harness.appState.connect(with: HermesConnection(baseUrl: "https://one.example", ticket: "t"))
        }
        await catalogGate.waitUntilSuspended()
        await waitUntil { !openedSessionIDs.isEmpty }
        XCTAssertEqual(openedSessionIDs, [kept.id], "opened from the kept list while the list is out")
        catalogGate.resume()
        await connecting.value
        XCTAssertEqual(openedSessionIDs, [kept.id], "the list agrees: nothing opens again")
        XCTAssertEqual(shortReads, 0, "no short read")
        XCTAssertEqual(harness.appState.activeSessionId, kept.id)
        XCTAssertEqual(harness.appState.catalogChangeSignal.interval, 5, "the sync's changed list reset the wait")
        // Once the live list is in, a list kept only for its pinned rows
        // names no pick.
        keepChatList([kept, older], in: harness.appState)
        XCTAssertEqual(harness.appState.latestChatFromKeptList(profile: harness.appState.activeProfile, dashboardID: harness.appState.activeDashboardID)?.sessionID, kept.id)
        harness.appState.savedChatList?.keptPinnedRows = []
        XCTAssertNil(harness.appState.latestChatFromKeptList(profile: harness.appState.activeProfile, dashboardID: harness.appState.activeDashboardID))
    }

    /// A newer chat started elsewhere since the kept list: the kept pick
    /// opens first, then the live list's newer one.
    func testLatestActivityMovesFromTheKeptPickToTheListsNewerChat() async {
        let kept = session("kept-newest")
        let started = session("started-elsewhere")
        var openedSessionIDs: [String] = []
        let catalogGate = ControlledSuspension()
        var keepList: @MainActor () -> Void = {}
        let harness = makeHarness(
            lifecycleOperations: savedChatFirstOperations(
                catalog: [started, kept],
                gate: catalogGate,
                catalogLoads: {},
                opened: { openedSessionIDs.append($0) },
                connected: { keepList() },
                newest: [started, kept]
            )
        )
        harness.appState.setChatResumeBehavior(.latestActivity)
        let appState = harness.appState
        keepList = { [weak self, weak appState] in
            guard let self, let appState else { return }
            self.keepChatList([kept], in: appState)
        }
        let connecting = Task { @MainActor in
            await harness.appState.connect(with: HermesConnection(baseUrl: "https://one.example", ticket: "t"))
        }
        await catalogGate.waitUntilSuspended()
        await waitUntil { !openedSessionIDs.isEmpty }
        XCTAssertEqual(openedSessionIDs, [kept.id])
        catalogGate.resume()
        await connecting.value
        XCTAssertEqual(openedSessionIDs, [kept.id, started.id])
        XCTAssertEqual(harness.appState.activeSessionId, started.id)
    }

    /// A full catalog read asked for while one is under way (the older
    /// pages after a chat sync, a live chat not listed yet, the read after
    /// opening a chat) takes that read's answer instead of sending its own;
    /// a change's read, which needs rows from after the change, still sends
    /// its own.
    func testAFullReadAskedForWhileOneIsUnderWayTakesItsAnswer() async {
        let rows = [session("a"), session("b")]
        var loads = 0
        var holds = false
        let gate = ControlledSuspension()
        var operations = savedChatFirstOperations(catalog: rows, gate: gate, catalogLoads: {}, opened: { _ in })
        operations.loadCatalog = { _, _ in
            loads += 1
            if holds {
                holds = false
                await gate.suspend()
            }
            return rows
        }
        let harness = makeHarness(lifecycleOperations: operations)
        await harness.appState.connect(with: HermesConnection(baseUrl: "https://one.example", ticket: "t"))
        for _ in 0..<100 { await Task.yield() }
        let appState = harness.appState
        let before = loads

        holds = true
        let leading = Task { @MainActor in
            await appState.loadSessions(forceRefresh: false, requiredViewportTransitionGeneration: nil, joinsReadInFlight: true)
        }
        await gate.waitUntilSuspended()
        let joining = Task { @MainActor in
            await appState.loadSessions(forceRefresh: false, requiredViewportTransitionGeneration: nil, joinsReadInFlight: true)
        }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(loads, before + 1, "the second read joined the first")
        // A pull to refresh: forced, so it never joins nor is joined.
        let ownRead = await appState.loadSessions(forceRefresh: true, requiredViewportTransitionGeneration: nil)
        XCTAssertTrue(ownRead)
        XCTAssertEqual(loads, before + 2, "a read that doesn't join sends its own")
        let afterTheNewerRead = await appState.loadSessions(
            forceRefresh: false,
            requiredViewportTransitionGeneration: nil,
            joinsReadInFlight: true
        )
        XCTAssertTrue(afterTheNewerRead)
        XCTAssertEqual(loads, before + 3, "a read asked for after a newer one started doesn't take the older one's answer")

        gate.resume()
        let leadingListed = await leading.value
        let joiningListed = await joining.value
        XCTAssertTrue(leadingListed)
        XCTAssertTrue(joiningListed, "the joined read ends without failing (the forced read, newer, already listed)")
        XCTAssertEqual(loads, before + 3)
        XCTAssertNil(appState.catalogReadInFlight)
        XCTAssertEqual(Set(appState.sessions.map(\.id)), ["a", "b"])
    }

    /// Issue 2604: the chat list's newest page goes out once for every
    /// read of it asked for while it's out (a return's chat sync, the
    /// drawer's Cron list, the Tasks tab), live rows and archived calls
    /// alike; each read still sends the cron read it needs. A pull, which
    /// wants rows from after it, sends its own, and so does a read asked
    /// for after the list changed here.
    func testNewestPageReadsAskedForWhileOneIsOutShareItsRequests() async throws {
        let harness = makeHarness(configureDefaults: { $0.set("default", forKey: "conduit.activeProfile") })
        let appState = harness.appState
        let client = HermesClient(connection: HermesConnection(baseUrl: "https://one.example", ticket: "t"), profile: "default")
        let held = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        defer { held.releaseAll() }
        appState.client = client
        appState.dashboardTicketBridge = held.bridge
        func count(_ kind: String) -> Int {
            held.sent.filter { sent in
                let query = sent.query ?? ""
                switch kind {
                case "live": return query.contains("exclude_sources=") && query.contains("archived=exclude")
                case "archived": return query.contains("archived=only")
                default: return query.contains("source=cron") && !query.contains("exclude_sources=")
                }
            }.count
        }
        let rows: [String: Any] = ["sessions": [
            ["id": "chat-1", "title": "Release prep", "message_count": 4, "profile": "default", "last_active": 2_000],
        ], "total": 1]

        // A return's chat sync reads the newest page and the cron rows.
        let sync = Task { @MainActor in
            try await appState.profileCatalog(using: client, deferringOlderPages: true, joinsReadInFlight: true)
        }
        try await held.waitForRequests(3)
        XCTAssertNotNil(appState.newestCatalogPageRead)
        // The drawer's Cron list, shown meanwhile: its own cron read, the
        // sync's newest page.
        let cronList = Task { @MainActor in
            await appState.loadSessions(
                forceRefresh: true,
                requiredViewportTransitionGeneration: nil,
                deferringOlderPages: true,
                joinsReadInFlight: true
            )
        }
        try await held.waitForRequests(4)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(count("live"), 1, "the newest page went out once")
        XCTAssertEqual(count("archived"), 1, "and the archived calls beside it")
        XCTAssertEqual(count("cron"), 2, "each read's cron rows are its own")
        XCTAssertEqual(appState.newestCatalogPageRead?.waitingReads, 2)

        // A pull to refresh wants rows from after it: its own.
        let pull = Task { @MainActor in
            await appState.loadSessions(forceRefresh: true, requiredViewportTransitionGeneration: nil, deferringOlderPages: true)
        }
        try await held.waitForRequests(7)
        XCTAssertEqual(count("live"), 2)
        XCTAssertEqual(count("archived"), 2)
        // A write through the dashboard since the newest page went out (a
        // rename, a delete): the read after it doesn't take an answer from
        // before it.
        held.bridge.noteWriteStarted()
        held.bridge.noteWriteEnded()
        let afterWrite = Task { @MainActor in
            await appState.loadSessions(
                forceRefresh: true,
                requiredViewportTransitionGeneration: nil,
                deferringOlderPages: true,
                joinsReadInFlight: true
            )
        }
        try await held.waitForRequests(10)
        XCTAssertEqual(count("live"), 3, "a write went out since")

        for _ in 0..<10 { try await held.answer(rows) }
        let synced = try await sync.value
        let cronListed = await cronList.value
        let pulled = await pull.value
        _ = await afterWrite.value
        XCTAssertEqual(synced.sessions.map(\.id), ["chat-1"])
        XCTAssertTrue(cronListed, "the joined read lists")
        XCTAssertTrue(pulled)
        XCTAssertEqual(count("live"), 3, "and nothing more after the answers")
        XCTAssertNil(appState.newestCatalogPageRead, "nothing is left to join once they answered")
        XCTAssertTrue(appState.sessions.contains { $0.id == "chat-1" })
    }

    /// A notification or call from a chat the list on hand lacks (one just
    /// started) reads the newest page, and the whole list only when that
    /// page lacks it too: the whole list was 4303 rows in 42 to 75 s on a
    /// support reporter's host, and the call sat on "Opening conversation"
    /// past a minute (retest, 2026-12-05).
    func testANotificationsOpenReadsTheNewestPageBeforeTheWholeList() async throws {
        let harness = makeHarness(configureDefaults: { $0.set("default", forKey: "conduit.activeProfile") })
        let appState = harness.appState
        let client = HermesClient(connection: HermesConnection(baseUrl: "https://one.example", ticket: "t"), profile: "default")
        let held = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        defer { held.shutdown() }
        appState.client = client
        appState.dashboardTicketBridge = held.bridge
        func row(_ id: String) -> [String: Any] {
            ["id": id, "title": id, "message_count": 2, "profile": "default", "last_active": 2_000]
        }
        func offset(_ query: String) -> Int {
            query.components(separatedBy: "&").first { $0.hasPrefix("offset=") }
                .flatMap { Int($0.dropFirst("offset=".count)) } ?? 0
        }
        func isLivePage(_ query: String) -> Bool {
            query.contains("exclude_sources=") && query.contains("archived=exclude")
        }
        var livePagesSent: [Int] { held.sent.compactMap { $0.query }.filter(isLivePage).map(offset) }
        func isCronRead(_ query: String) -> Bool {
            query.contains("source=cron") && !query.contains("exclude_sources=")
        }
        var cronReadsSent: Int { held.sent.compactMap { $0.query }.filter(isCronRead).count }
        func target(_ id: String) -> ConduitNotificationTarget {
            let call = HermesCallRequest(id: "call-\(id)", kind: .done, title: nil, sessionIDs: [id])
            return ConduitNotificationTarget(profile: nil, sessionId: id, durableSessionID: id, type: HermesCallRequest.type, call: call)
        }
        /// Answers every request the read sends until it ends: a live page
        /// from `livePage` by its offset, archived calls and cron rows empty.
        func read(
            _ id: String,
            failingFirstLivePage: Bool = false,
            cronRows: [[String: Any]] = [],
            livePage: @escaping (Int) -> (rows: [[String: Any]], total: Int)
        ) async throws -> AppState.NotificationOpenListRead {
            let generation = appState.chatViewportTransitionGeneration
            let server = Task { @MainActor in
                var failsNext = failingFirstLivePage
                while !Task.isCancelled {
                    if let query = held.waitingQueries.first {
                        if isLivePage(query), failsNext {
                            failsNext = false
                            try await held.answer(["error": "busy"], status: 500)
                        } else if isLivePage(query) {
                            let page = livePage(offset(query))
                            try await held.answer(["sessions": page.rows, "total": page.total])
                        } else if isCronRead(query) {
                            try await held.answer(["sessions": cronRows, "total": cronRows.count])
                        } else {
                            try await held.answer(["sessions": [Any](), "total": 0])
                        }
                    } else {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                }
            }
            defer { server.cancel() }
            return await appState.notificationOpenListRead(target(id), transitionGeneration: generation)
        }
        let olderRows = (0..<200).map { row("old-\($0)") }

        // A chat just started tops the newest page: no other page is read.
        let newChat = try await read("new-chat") { _ in ([row("new-chat")] + olderRows.prefix(199), 4_303) }
        XCTAssertEqual(newChat, .newestPage)
        XCTAssertEqual(livePagesSent, [0], "the newest page alone, never the 4303 rows behind it")
        XCTAssertTrue(appState.sessions.contains { $0.id == "new-chat" })
        XCTAssertEqual(cronReadsSent, 0, "the tap never waits for the scheduled runs (issue 5173)")

        // Listed now: nothing is read.
        let listed = try await read("new-chat") { _ in ([], 0) }
        XCTAssertEqual(listed, .onHand)
        XCTAssertEqual(livePagesSent, [0])

        // A chat the newest page lacks too: the whole list after it.
        let pagesBefore = livePagesSent.count
        let oldChat = try await read("much-older") { offset in
            offset == 0 ? (olderRows, 201) : ([row("much-older")], 201)
        }
        XCTAssertEqual(oldChat, .fullList)
        XCTAssertEqual(Array(livePagesSent.dropFirst(pagesBefore)), [0, 0, 200], "the newest page, then the whole list")
        XCTAssertTrue(appState.sessions.contains { $0.id == "much-older" })
        XCTAssertEqual(cronReadsSent, 1, "read with the whole list, once the newest page lacks the chat")

        // The newest page's read fails: the whole list is read, and the
        // failure it recovered from says nothing in the composer.
        appState.errorMessage = nil
        let failedBefore = livePagesSent.count
        let afterFailure = try await read("oldest", failingFirstLivePage: true) { offset in
            offset == 0 ? (olderRows, 201) : ([row("oldest")], 201)
        }
        XCTAssertEqual(afterFailure, .fullList)
        XCTAssertEqual(livePagesSent.dropFirst(failedBefore).last, 200, "the whole list after the failed newest page")
        XCTAssertTrue(appState.sessions.contains { $0.id == "oldest" })
        XCTAssertNil(appState.errorMessage, "the open's list read recovered: no failure shows")

        // The whole list doesn't wait for a scheduled-run read that just
        // failed: on a slow host it would hold the tap for it again.
        appState.sessionCatalogCache.noteCronRead(forKey: "default:cron", failed: true)
        let cronBefore = cronReadsSent
        let afterCronFailure = try await read("ancient") { offset in
            offset == 0 ? (olderRows, 201) : ([row("ancient")], 201)
        }
        XCTAssertEqual(afterCronFailure, .fullList)
        XCTAssertTrue(appState.sessions.contains { $0.id == "ancient" })
        XCTAssertEqual(cronReadsSent, cronBefore, "a failed cron read waits its minute out")

        // A scheduled run's own notification needs the runs: they're read
        // beside the newest page, and the whole list isn't, even when their
        // last read just failed.
        let runBefore = livePagesSent.count
        let run = "cron_job1_20261222_080000"
        var runRow = row(run)
        runRow["source"] = "cron"
        let ownRun = try await read(run, cronRows: [runRow]) { _ in (olderRows, 4_303) }
        XCTAssertEqual(ownRun, .newestPage)
        XCTAssertEqual(Array(livePagesSent.dropFirst(runBefore)), [0])
        XCTAssertTrue(appState.cronSessions.contains { $0.id == run })
    }

    /// A tapped chat's sync sends no cron read before it, even with no cron
    /// rows on hand yet (a launch from the notification) or on a forced
    /// read, and says one is still owed (issue 5173).
    func testATappedChatsListReadLeavesTheCronRowsForAfterIt() async throws {
        let harness = makeHarness(configureDefaults: { $0.set("default", forKey: "conduit.activeProfile") })
        let appState = harness.appState
        let client = HermesClient(connection: HermesConnection(baseUrl: "https://one.example", ticket: "t"), profile: "default")
        let held = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        defer { held.shutdown() }
        appState.client = client
        appState.dashboardTicketBridge = held.bridge
        let rows: [String: Any] = ["sessions": [
            ["id": "chat-1", "title": "Release prep", "message_count": 4, "profile": "default", "last_active": 2_000],
        ], "total": 1]
        let server = Task { @MainActor in
            while !Task.isCancelled {
                if held.waitingQueries.isEmpty {
                    try await Task.sleep(for: .milliseconds(5))
                } else {
                    try await held.answer(rows)
                }
            }
        }
        defer { server.cancel() }
        for forced in [false, true] {
            let sentBefore = held.sent.count
            let load = try await appState.profileCatalog(
                using: client, forceRefresh: forced, deferringOlderPages: true, cronFollowsTheTap: true
            )
            XCTAssertTrue(load.cronDeferred, "forced: \(forced)")
            XCTAssertTrue(load.sessions.contains { $0.id == "chat-1" })
            XCTAssertFalse(held.sent.dropFirst(sentBefore).contains {
                ($0.query ?? "").contains("source=cron") && !($0.query ?? "").contains("exclude_sources=")
            }, "forced: \(forced)")
        }
        // The list read after the open waits out a failed cron read; a pull
        // to refresh asks again at once.
        appState.sessionCatalogCache.noteCronRead(forKey: "default:cron", failed: true)
        for waits in [true, false] {
            let sentBefore = held.sent.count
            _ = try await appState.profileCatalog(using: client, forceRefresh: true, cronWaitsAfterFailure: waits)
            XCTAssertEqual(held.sent.dropFirst(sentBefore).contains {
                ($0.query ?? "").contains("source=cron") && !($0.query ?? "").contains("exclude_sources=")
            }, !waits)
        }
    }

    /// A tap on another profile's chat in All: once the route has switched
    /// to that profile, the open takes the row All read from Hermes, and
    /// the profile's list is read after it. Reading that list first held
    /// the tap 1.3-2.8 s on Gridania (2026-12-17). A row of a profile other
    /// than the one in use isn't taken: its open reads the list as before.
    func testATapInAllOpensItsRowWithoutReadingItsProfilesListFirst() async throws {
        let harness = makeHarness(configureDefaults: { $0.set("work", forKey: "conduit.activeProfile") })
        let appState = harness.appState
        let held = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        defer { held.shutdown() }
        appState.client = HermesClient(connection: HermesConnection(baseUrl: "https://one.example", ticket: "t"), profile: "work")
        appState.dashboardTicketBridge = held.bridge
        XCTAssertEqual(appState.activeProfile, "work")
        func tap(_ row: SessionSummary) -> ConduitNotificationTarget {
            var link = ConduitNotificationTarget(
                profile: row.profile, sessionId: row.id, durableSessionID: row.storedSessionId, type: nil, isChatLink: true
            )
            link.listedRow = row
            return link
        }

        let tapped = session("work-runtime", storedID: "work-chat", profile: "work")
        let read = await appState.notificationOpenListRead(
            tap(tapped), transitionGeneration: appState.chatViewportTransitionGeneration
        )
        XCTAssertEqual(read, .listedByTap)
        XCTAssertTrue(held.sent.isEmpty, "nothing is read before the open")
        XCTAssertEqual(appState.sessions.map(\.id), ["work-runtime"], "the tapped row stands in until the list is read after")

        // A row Hermes listed with no stored id is taken too.
        appState.sessions = []
        let bare = session("work-bare", profile: "work")
        let bareRead = await appState.notificationOpenListRead(
            tap(bare), transitionGeneration: appState.chatViewportTransitionGeneration
        )
        XCTAssertEqual(bareRead, .listedByTap)
        XCTAssertTrue(held.sent.isEmpty)

        // An older row on hand under the same runtime id names another
        // stored chat (Hermes reused the id): All's row stands in for it.
        appState.sessions = [session("work-bare", storedID: "older-chat", profile: "work")]
        let reusedRead = await appState.notificationOpenListRead(
            tap(bare), transitionGeneration: appState.chatViewportTransitionGeneration
        )
        XCTAssertEqual(reusedRead, .listedByTap)
        XCTAssertEqual(appState.sessions.map(\.id), ["work-bare"])
        XCTAssertNil(appState.sessions.first?.storedSessionId, "the older chat's row gave way to the tapped one")
        XCTAssertTrue(held.sent.isEmpty)

        // The cron rows already hold the tapped chat: the older twin still
        // leaves the list, which the route reads first.
        appState.sessions = [session("work-bare", storedID: "older-chat", profile: "work")]
        appState.cronSessions = [bare]
        let cronRead = await appState.notificationOpenListRead(
            tap(bare), transitionGeneration: appState.chatViewportTransitionGeneration
        )
        XCTAssertEqual(cronRead, .listedByTap)
        XCTAssertTrue(appState.sessions.isEmpty, "the older chat's row is gone; the cron row stands")
        appState.cronSessions = []

        // Another profile's row: the list is read, and the row isn't taken.
        appState.sessions = []
        let server = Task { @MainActor in
            while !Task.isCancelled {
                if !held.waitingQueries.isEmpty {
                    try await held.answer(["sessions": [Any](), "total": 0])
                } else {
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
        }
        defer { server.cancel() }
        let elsewhere = session("research-runtime", storedID: "research-chat", profile: "research")
        let readElsewhere = await appState.notificationOpenListRead(
            tap(elsewhere), transitionGeneration: appState.chatViewportTransitionGeneration
        )
        XCTAssertNotEqual(readElsewhere, .listedByTap)
        XCTAssertFalse(held.sent.isEmpty, "the profile's list is read")
        XCTAssertFalse(appState.sessions.contains { $0.id == "research-runtime" })
    }

    /// A dashboard read that fails after the dashboard listed this profile
    /// keeps the rows it listed. The gateway's own list, which holds its
    /// newest chats alone, stood in for it before, so on a host whose reads
    /// time out now and then the list shrank to a few rows, its older
    /// pinned chats gone, until the next read that answered (issue 4081).
    /// A dashboard that has never listed the profile still falls back.
    func testAFailedDashboardReadKeepsTheListItGave() async throws {
        var operations = ChatResumeLifecycleOperations.live
        let gatewayReads = ConnectCount()
        operations.gatewayChatList = { _ in
            gatewayReads.value += 1
            // Its second answer is after every chat went.
            return gatewayReads.value > 1 ? [] : [self.session("newest")]
        }
        let harness = makeHarness(
            configureDefaults: { $0.set("default", forKey: "conduit.activeProfile") },
            lifecycleOperations: operations
        )
        let appState = harness.appState
        let client = HermesClient(connection: HermesConnection(baseUrl: "https://one.example", ticket: "t"), profile: "default")
        let held = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        defer { held.shutdown() }
        appState.client = client
        appState.dashboardTicketBridge = held.bridge
        func row(_ id: String, pinned: Bool, lastActive: Int) -> [String: Any] {
            ["id": id, "title": id, "message_count": 2, "profile": "default", "last_active": lastActive, "pinned": pinned]
        }
        func isLivePage(_ query: String) -> Bool {
            query.contains("exclude_sources=") && query.contains("archived=exclude")
        }
        /// Lists through the dashboard, answering every request the read
        /// sends until it ends: the live page fails or lists both chats,
        /// archived calls and cron rows are empty.
        func list(failing: Bool) async throws -> Bool {
            let server = Task { @MainActor in
                while !Task.isCancelled {
                    if let query = held.waitingQueries.first {
                        if isLivePage(query), failing {
                            try await held.answer(["error": "busy"], status: 500)
                        } else if isLivePage(query) {
                            try await held.answer([
                                "sessions": [
                                    row("newest", pinned: false, lastActive: 2_000),
                                    row("pinned-old", pinned: true, lastActive: 1_000),
                                ],
                                "total": 2,
                            ])
                        } else {
                            try await held.answer(["sessions": [Any](), "total": 0])
                        }
                    } else {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                }
            }
            defer { server.cancel() }
            return await appState.loadSessions(forceRefresh: true, requiredViewportTransitionGeneration: nil)
        }

        // The dashboard has listed nothing yet: the gateway's list stands in.
        let fellBack = try await list(failing: true)
        XCTAssertTrue(fellBack)
        XCTAssertEqual(gatewayReads.value, 1)
        XCTAssertEqual(appState.sessions.map(\.id), ["newest"])

        let listed = try await list(failing: false)
        XCTAssertTrue(listed)
        XCTAssertEqual(Set(appState.sessions.map(\.id)), ["newest", "pinned-old"])
        let pinned = try XCTUnwrap(appState.sessions.first { $0.id == "pinned-old" })
        XCTAssertTrue(appState.isSessionPinned(pinned))

        // Its next read fails: the rows stay, the gateway isn't asked, and
        // the failure is the read's answer.
        appState.errorMessage = nil
        let failed = try await list(failing: true)
        XCTAssertFalse(failed, "a failed read, so a change stays pending and is read again")
        XCTAssertNotNil(appState.errorMessage, "and a read that reports failures says so")
        XCTAssertEqual(gatewayReads.value, 1, "the gateway's shorter list doesn't replace the dashboard's")
        XCTAssertEqual(Set(appState.sessions.map(\.id)), ["newest", "pinned-old"])
        XCTAssertTrue(appState.sessions.contains { $0.id == "pinned-old" && appState.isSessionPinned($0) })

        // A pull to refresh empties the kept rows before it reads: its
        // failed read keeps the list on screen all the same.
        let listsNothing = ConnectCount()
        let server = Task { @MainActor in
            while !Task.isCancelled {
                if let query = held.waitingQueries.first {
                    if isLivePage(query), listsNothing.value == 0 {
                        try await held.answer(["error": "busy"], status: 500)
                    } else {
                        try await held.answer(["sessions": [Any](), "total": 0])
                    }
                } else {
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
        }
        defer { server.cancel() }
        await appState.refreshSessionCatalog()
        XCTAssertEqual(gatewayReads.value, 1, "nor after a pull emptied the kept rows")
        XCTAssertEqual(Set(appState.sessions.map(\.id)), ["newest", "pinned-old"])
        XCTAssertTrue(appState.sessions.contains { $0.id == "pinned-old" && appState.isSessionPinned($0) })

        // A listing that answers with no chats is no failure: a profile
        // whose chats all went still clears on a pull, by the gateway's
        // answer as before.
        listsNothing.value = 1
        await appState.refreshSessionCatalog()
        XCTAssertEqual(gatewayReads.value, 2)
        XCTAssertTrue(appState.sessions.isEmpty)
    }

    /// A chat sync with a chat opening ahead of the list lists the cron
    /// rows it has and leaves a due cron read for the read that follows
    /// it: sent beside the chat, the cron rows held its history back about
    /// a second (Gridania, 2026-12-04).
    func testAChatSyncWithAChatAheadLeavesADueCronReadForAfterIt() async throws {
        let harness = makeHarness(configureDefaults: { $0.set("default", forKey: "conduit.activeProfile") })
        let appState = harness.appState
        let client = HermesClient(connection: HermesConnection(baseUrl: "https://one.example", ticket: "t"), profile: "default")
        let held = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        defer { held.shutdown() }
        appState.client = client
        appState.dashboardTicketBridge = held.bridge
        func cronReads() -> Int {
            held.sent.filter { sent in
                let query = sent.query ?? ""
                return query.contains("source=cron") && !query.contains("exclude_sources=")
            }.count
        }
        // Cron rows read ten minutes ago: due again.
        XCTAssertTrue(appState.sessionCatalogCache.commit(
            liveSessions: [],
            liveKey: "default:exclude",
            cronSessions: [session("cron-1")],
            cronKey: "default:cron",
            historyMarkers: ["default:cron": Date(timeIntervalSinceNow: -600)],
            at: appState.sessionCatalogCache.mutationGeneration
        ))
        let rows: [String: Any] = ["sessions": [
            ["id": "chat-1", "title": "Release prep", "message_count": 4, "profile": "default", "last_active": 2_000],
        ], "total": 1]

        let sync = Task { @MainActor in
            try await appState.profileCatalog(
                using: client, deferringOlderPages: true, joinsReadInFlight: true, cronFollowsTheChat: true
            )
        }
        try await held.waitForRequests(2)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(cronReads(), 0, "the cron read waits for the chat")
        try await held.answer(rows)
        try await held.answer(rows)
        let synced = try await sync.value
        XCTAssertTrue(synced.cronDeferred)
        XCTAssertFalse(synced.fetchedCron)
        XCTAssertTrue(synced.sessions.contains { $0.id == "cron-1" }, "the cron rows on hand are listed meanwhile")
        XCTAssertEqual(cronReads(), 0)

        // The read that follows the sync sends it.
        let following = Task { @MainActor in
            try? await appState.profileCatalog(using: client, joinsReadInFlight: true)
        }
        for _ in 0..<500 where cronReads() == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(cronReads(), 1)
        // Fails what it sends after this too: a read it sends once the
        // cron read is cancelled would otherwise wait for an answer
        // forever (smoke, issue 4557).
        held.shutdown()
        _ = await following.value
    }

    /// A newest page nobody waits for any more is stopped, and a read
    /// asked for before it ends sends its own rather than take its
    /// cancellation (#2753 review).
    func testANewestPageNobodyWaitsForIsNotJoined() async throws {
        let harness = makeHarness(configureDefaults: { $0.set("default", forKey: "conduit.activeProfile") })
        let appState = harness.appState
        let client = HermesClient(connection: HermesConnection(baseUrl: "https://one.example", ticket: "t"), profile: "default")
        let held = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        defer { held.releaseAll() }
        appState.client = client
        appState.dashboardTicketBridge = held.bridge

        let sync = Task { @MainActor in
            try await appState.profileCatalog(using: client, deferringOlderPages: true, joinsReadInFlight: true)
        }
        try await held.waitForRequests(3)
        let sent = try XCTUnwrap(appState.newestCatalogPageRead)
        XCTAssertTrue(sent.serves(sent.key, fence: sent.fence), "out, and waited for")
        sync.cancel()
        // Well short of the 60 s after which a held request gives up by
        // itself, which would look the same as the cancel having worked.
        await waitUntil(timeout: .seconds(30)) { sent.waitingReads == 0 }
        XCTAssertEqual(sent.waitingReads, 0)
        XCTAssertEqual(held.waitingQueries.count, held.sent.count, "the cancel did it: every request is still held")
        XCTAssertFalse(sent.serves(sent.key, fence: sent.fence), "stopped: a read now sends its own")
    }

    /// #2753's review: the drawer's Cron list sends the newest page and
    /// fetches cron; a list read on the same page that reused cached cron
    /// commits and lists first, with the newer ticket. The Cron list's
    /// fresh run still reaches the cache and the list it shows.
    func testFreshCronRowsReachTheListAfterAReadOnTheSamePageReusedCachedOnes() async throws {
        let harness = makeHarness(configureDefaults: { $0.set("default", forKey: "conduit.activeProfile") })
        let appState = harness.appState
        let client = HermesClient(connection: HermesConnection(baseUrl: "https://one.example", ticket: "t"), profile: "default")
        let held = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        defer { held.releaseAll() }
        appState.client = client
        appState.dashboardTicketBridge = held.bridge
        func cronRow(_ id: String, active: Int) -> [String: Any] {
            ["id": id, "title": id, "source": "cron", "message_count": 2, "profile": "default", "last_active": active]
        }
        let live: [String: Any] = ["sessions": [
            ["id": "chat-1", "title": "Release prep", "message_count": 4, "profile": "default", "last_active": 2_000],
        ], "total": 1]
        let none: [String: Any] = ["sessions": [], "total": 0]
        let oldRun: [String: Any] = ["sessions": [cronRow("cron_old", active: 1_000)], "total": 1]
        let newRun: [String: Any] = ["sessions": [cronRow("cron_new", active: 3_000), cronRow("cron_old", active: 1_000)], "total": 2]

        // A first read lists the old run and caches it.
        let seed = Task { @MainActor in
            await appState.loadSessions(forceRefresh: true, requiredViewportTransitionGeneration: nil, deferringOlderPages: true)
        }
        try await held.waitForRequests(3)
        // The archived calls' query carries exclude_sources= too: answered
        // first, the live page is the only other one that does.
        try await held.answer(none, toQueryContaining: "archived=only")
        try await held.answer(live, toQueryContaining: "exclude_sources=")
        try await held.answer(oldRun, toQueryContaining: "source=cron")
        _ = await seed.value
        XCTAssertEqual(appState.cronSessions.map(\.id), ["cron_old"])
        // The archived calls just read would serve again; read them anew so
        // the requests below are the same three.
        appState.archivedCallsReads.removeAll()

        // The Cron list: the newest page and its own cron read.
        let cronList = Task { @MainActor in
            await appState.loadSessions(
                forceRefresh: true,
                requiredViewportTransitionGeneration: nil,
                deferringOlderPages: true,
                joinsReadInFlight: true
            )
        }
        try await held.waitForRequests(6)
        func sentCount(_ fragment: String) -> Int {
            held.sent.filter { ($0.query ?? "").contains(fragment) }.count
        }
        // Six requests can be out before the Cron list's own cron read is
        // (Nightly 2026-12-16): wait for it, so the count below is the joiner's.
        for _ in 0..<500 where sentCount("source=cron") < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(sentCount("source=cron"), 2, "the Cron list reads cron itself")
        // A list read meanwhile takes that page and reuses cached cron.
        let joiner = Task { @MainActor in
            await appState.loadSessions(
                forceRefresh: false,
                requiredViewportTransitionGeneration: nil,
                deferringOlderPages: true,
                joinsReadInFlight: true
            )
        }
        for _ in 0..<500 where appState.newestCatalogPageRead?.waitingReads != 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(appState.newestCatalogPageRead?.waitingReads, 2)
        // Not joined: release what's held, and refuse what comes after, so
        // the test fails rather than hangs.
        guard appState.newestCatalogPageRead?.waitingReads == 2 else {
            held.shutdown()
            _ = await joiner.value
            _ = await cronList.value
            return
        }
        XCTAssertEqual(sentCount("archived=only"), 2, "the later read sent no page of its own")
        XCTAssertEqual(sentCount("source=cron"), 2, "nor a cron read: it reused the cached one")

        // The page lands: the later read commits and lists first.
        try await held.answer(none, toQueryContaining: "archived=only")
        try await held.answer(live, toQueryContaining: "exclude_sources=")
        let joinedListed = await joiner.value
        XCTAssertTrue(joinedListed)
        XCTAssertEqual(appState.cronSessions.map(\.id), ["cron_old"])

        // Then the Cron list's cron rows: they win in the cache and in the
        // list, though a newer read already listed.
        try await held.answer(newRun, toQueryContaining: "source=cron")
        _ = await cronList.value
        XCTAssertEqual(
            appState.sessionCatalogCache.cachedSessions(forKey: "default:cron")?.map(\.id),
            ["cron_new", "cron_old"]
        )
        XCTAssertEqual(Set(appState.cronSessions.map(\.id)), ["cron_new", "cron_old"], "the fresh run is listed")
    }

    /// Issue 2763 (#2759 review): the cache's cron rows relist only over a
    /// listing that took its cron rows from the cache (a gateway listing
    /// fills none); a cron run restored or retitled here reaches the cached
    /// rows; the identity index records the cron rows listed, not those
    /// kept here whatever the host says.
    func testCachedCronRelistsOnlyOverACachedListingAndKeepsLocalChanges() {
        let harness = makeHarness(configureDefaults: { $0.set("default", forKey: "conduit.activeProfile") })
        let appState = harness.appState
        func row(_ id: String, _ source: SessionSource = .cron) -> SessionSummary {
            SessionSummary(id: id, alternateIds: [], title: id, model: "Hermes", updatedLabel: "now", profile: "default",
                           source: source, isActive: false, isArchived: false, lineageRootId: nil)
        }
        appState.sessionCatalogCache.commit(
            liveSessions: [], liveKey: "default", cronSessions: [row("cached")], cronKey: "default:cron",
            historyMarkers: [:], at: appState.sessionCatalogCache.mutationGeneration
        )
        appState.cronSessions = [row("gateway")]
        let load = AppState.ProfileCatalogLoad(sessions: [], olderPagesDeferred: false, cronFromCache: true, fetchedCron: true)
        appState.sessionListListedCronFromCache = false
        appState.relistCachedCron(after: load, profile: "default")
        XCTAssertEqual(appState.cronSessions.map(\.id), ["gateway"], "a gateway listing's cron rows stand")
        appState.sessionListListedCronFromCache = true
        appState.relistCachedCron(after: load, profile: "default")
        XCTAssertEqual(appState.cronSessions.map(\.id), ["cached"])

        var cache = appState.sessionCatalogCache
        let generation = cache.mutationGeneration
        cache.keepCronRow(row("restored"), forKey: "default:cron") { $0.id == "restored" }
        XCTAssertEqual(cache.cachedSessions(forKey: "default:cron")?.map(\.id), ["restored", "cached"])
        XCTAssertGreaterThan(cache.mutationGeneration, generation, "a read in flight from before doesn't commit over it")
        cache.updateRows(forKey: "default:cron") { cached in
            var cached = cached
            if cached.id == "cached" { cached.title = "Renamed" }
            return cached
        }
        XCTAssertEqual(cache.cachedSessions(forKey: "default:cron")?.last?.title, "Renamed")
        cache.keepCronRow(row("elsewhere"), forKey: "other:cron") { _ in false }
        XCTAssertNil(cache.cachedSessions(forKey: "other:cron"), "only rows already cached")

        let recorded = AppState.identityRows(
            listedSessions: [row("chat", .chat), row("read-cron")],
            listedCron: [row("cached"), row("running"), row("listed-running")],
            kept: [row("running"), row("listed-running")],
            read: [row("listed-running")]
        )
        XCTAssertEqual(recorded.map(\.id), ["chat", "cached", "listed-running"])
    }

    /// A chat already on screen is the list's to keep or replace.
    func testLatestActivityWaitsForTheListWithAnotherChatOnScreen() async {
        let newer = session("newer")
        let onScreen = session("on-screen")
        let opened = await openedBeforeTheListLands(
            rows: [newer, onScreen],
            whileConnecting: { $0.activeSessionId = onScreen.id },
            newest: [newer, onScreen]
        ) { appState, _ in
            appState.setChatResumeBehavior(.latestActivity)
        }
        XCTAssertTrue(opened.isEmpty, "nothing opened before the list: \(opened)")
    }

    func testBehaviorChangeDuringReconnectHandsOffToPreserveCurrentSynchronization() async {
        let openGate = ControlledSuspension()
        let scheduler = ControlledReconnectScheduler()
        let active = session("stored-a")
        let restoredMessages = [
            ChatMessage(id: "restored", role: .assistant, content: "Restored", timestamp: "1")
        ]
        var catalogLoadCount = 0
        var openCount = 0
        let harness = makeHarness(
            reconnectScheduler: scheduler.schedule(after:operation:),
            lifecycleOperations: ChatResumeLifecycleOperations(
                connectClient: { _ in },
                loadCatalog: { _, _ in
                    catalogLoadCount += 1
                    return [active]
                },
                mintTicket: { _ in "refreshed-ticket" },
                openSession: { _, sessionID, _ in
                    openCount += 1
                    if openCount == 1 {
                        await openGate.suspend()
                    }
                    return SessionResumeResult(
                        sessionId: sessionID,
                        messages: restoredMessages,
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in },
                loadProfiles: {},
                loadBusyInputMode: { _ in },
                loadProfileDisplayPreferences: {},
                loadSlashCommands: {}
            )
        )
        let savedConnection = HermesConnection(
            baseUrl: "https://one.example",
            ticket: "saved-ticket"
        )
        harness.appState.connection = savedConnection
        harness.appState.client = HermesClient(connection: savedConnection, profile: "default")
        harness.appState.sessions = [active]
        harness.appState.activeSessionId = active.id

        let reconnecting = Task { @MainActor in
            await harness.appState.reconnectForRetry(purpose: .automaticReturn)
        }
        await openGate.waitUntilSuspended()
        XCTAssertTrue(harness.appState.isConnected)
        XCTAssertEqual(harness.appState.turnState, .synchronizing)

        harness.appState.setChatResumeBehavior(.latestActivity)
        XCTAssertTrue(harness.appState.isConnected)
        XCTAssertFalse(harness.appState.isConnecting)
        XCTAssertEqual(harness.appState.turnState, .reconnecting)
        openGate.resume()
        await reconnecting.value

        XCTAssertEqual(catalogLoadCount, 2)
        XCTAssertEqual(openCount, 2)
        XCTAssertEqual(harness.appState.connection?.ticket, "refreshed-ticket")
        XCTAssertEqual(harness.appState.activeSessionId, active.id)
        XCTAssertEqual(harness.appState.messages, restoredMessages)
        XCTAssertTrue(harness.appState.isConnected)
        XCTAssertFalse(harness.appState.isConnecting)
        XCTAssertEqual(harness.appState.turnState, .idle)
        XCTAssertTrue(harness.appState.composerIsEnabled)
        XCTAssertNil(harness.appState.chatResumeRestorationRequest)
        XCTAssertEqual(scheduler.scheduledCount, 0)
    }

    func testProfileSwitchRejectsSuccessfulStaleAutomaticReconnectMint() async {
        await assertProfileSwitchCancelsStaleReconnectMint(outcome: .success)
    }

    func testProfileSwitchRejectsStaleAutomaticReconnectSignInFailure() async {
        await assertProfileSwitchCancelsStaleReconnectMint(outcome: .signInRequired)
    }

    // MARK: - Delegate agents belong to their conversation

    private func delegateAgent(_ id: String) -> DelegateAgentActivity {
        DelegateAgentActivity(
            id: id, goal: "Look into it", model: nil, status: .running,
            taskCount: 1, taskIndex: 0, currentTool: nil, summary: nil, stream: []
        )
    }

    func testDelegateAgentsAreOnlyTheOpenConversations() async {
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [] },
                openSession: { _, sessionID, _ in
                    SessionResumeResult(sessionId: sessionID, messages: [], snapshot: SessionRuntimeSnapshot(object: [:]))
                },
                branchSession: { _, _, _, _, _ in
                    (sessionId: "branch-runtime", storedSessionId: "branch-stored", profile: "default")
                },
                setSessionTitle: { _, _, _ in },
                refreshContext: { _, _ in }
            )
        )
        let first = session("stored-a")
        let second = session("stored-b")
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        harness.appState.sessions = [first, second]
        harness.appState.activeSessionId = first.id
        harness.appState.handleStreamEvent(.delegateAgent(sessionId: first.id, activity: delegateAgent("agent-a")))
        XCTAssertEqual(harness.appState.delegateAgents.map(\.id), ["agent-a"])
        XCTAssertEqual(harness.appState.activeAgents, 1)

        _ = await harness.appState.openSession(second.id)
        XCTAssertTrue(harness.appState.delegateAgents.isEmpty, "the first conversation's agents don't show in the second")
        XCTAssertEqual(harness.appState.activeAgents, 0)

        harness.appState.handleStreamEvent(.delegateAgent(sessionId: second.id, activity: delegateAgent("agent-b")))
        _ = await harness.appState.openSession(second.id)
        XCTAssertEqual(harness.appState.delegateAgents.map(\.id), ["agent-b"], "opening the same conversation again keeps its agents")

        harness.appState.messages = [
            ChatMessage(id: "user", role: .user, content: "Question", timestamp: "1"),
            ChatMessage(id: "assistant", role: .assistant, content: "Answer", timestamp: "2")
        ]
        await harness.appState.branchFromAssistantMessage("assistant")
        XCTAssertTrue(harness.appState.delegateAgents.isEmpty, "a branch is its own conversation: the parent's agents stay with the parent")
        XCTAssertEqual(harness.appState.activeAgents, 0)

        harness.appState.handleStreamEvent(.delegateAgent(sessionId: "branch-runtime", activity: delegateAgent("agent-c")))
        harness.appState.setActiveProfileForTesting("work")
        XCTAssertTrue(harness.appState.delegateAgents.isEmpty, "another profile never sees them")
        XCTAssertEqual(harness.appState.activeAgents, 0)
    }

    func testADeletedConversationsAgentsGoWithItOnAutomaticReturn() async {
        for fallbackOpens in [true, false] {
            let scheduler = ControlledReconnectScheduler()
            let harness = makeHarness(
                reconnectScheduler: scheduler.schedule(after:operation:),
                lifecycleOperations: ChatResumeLifecycleOperations(
                    loadCatalog: { _, _ in [self.session("stored-other")] },
                    openSession: { _, sessionID, _ in
                        if sessionID == "stored-deleted" {
                            throw RpcError(code: 4007, message: "Session not found")
                        }
                        guard fallbackOpens else { throw ControlledLifecycleError.failed }
                        return SessionResumeResult(
                            sessionId: sessionID,
                            messages: [],
                            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                        )
                    },
                    refreshContext: { _, _ in }
                )
            )
            installComposerClient(in: harness)
            harness.store.setLastSessionID("stored-deleted", for: "default")
            harness.appState.activeSessionId = "stored-deleted"
            harness.appState.handleStreamEvent(.delegateAgent(sessionId: "stored-deleted", activity: delegateAgent("agent-gone")))
            XCTAssertEqual(harness.appState.delegateAgents.map(\.id), ["agent-gone"])

            await harness.appState.syncSession(
                purpose: .automaticReturn,
                using: nil,
                automaticWorkToken: nil
            )

            XCTAssertEqual(harness.appState.activeSessionId, fallbackOpens ? "stored-other" : nil)
            XCTAssertTrue(
                harness.appState.delegateAgents.isEmpty,
                "the deleted conversation's agents don't stay (fallback opens: \(fallbackOpens))"
            )
            XCTAssertEqual(harness.appState.activeAgents, 0)
        }
    }

    func testARetiredRowLeavesTheAgentsOfTheLiveConversationItFallsBackTo() async {
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [self.session("stored-dead"), self.session("stored-live")] },
                openSession: { _, sessionID, _ in
                    if sessionID == "stored-dead" {
                        throw RpcError(code: 4007, message: "Session not found")
                    }
                    return SessionResumeResult(
                        sessionId: sessionID,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        installComposerClient(in: harness)
        // Latest activity picks the newest row, which isn't the saved one.
        harness.store.setBehavior(.latestActivity)
        harness.store.setLastSessionID("stored-live", for: "default")
        harness.appState.activeSessionId = "stored-live"
        harness.appState.handleStreamEvent(.delegateAgent(sessionId: "stored-live", activity: delegateAgent("agent-live")))
        XCTAssertEqual(harness.appState.delegateAgents.map(\.id), ["agent-live"])

        await harness.appState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(harness.appState.activeSessionId, "stored-live")
        XCTAssertEqual(
            harness.appState.delegateAgents.map(\.id),
            ["agent-live"],
            "the live conversation's agents stay when another row is the dead one"
        )
    }

    func testUnchangedRefreshReleasesViewportTransitionForLaterWrites() async {
        let messages = [
            ChatMessage(id: "message-a", role: .assistant, content: "Stable", timestamp: "now")
        ]
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [] },
                openSession: { _, sessionID, _ in
                    SessionResumeResult(
                        sessionId: sessionID,
                        messages: messages,
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        let active = session("stored-a")
        let key = ChatScrollSessionKey(profile: "default", sessionID: active.id)
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        harness.appState.sessions = [active]
        harness.appState.activeSessionId = active.id
        harness.appState.messages = messages
        harness.appState.installChatViewportSnapshotProvider(id: UUID()) {
            ChatRenderedViewportSnapshot(
                sessionKey: key,
                snapshot: ChatScrollSnapshot(
                    anchorMessageID: "anchor-before-refresh",
                    followsLatest: false
                )
            )
        }

        await harness.appState.refreshActiveSession()
        harness.appState.recordChatViewport(.latest, for: key)
        harness.appState.flushChatResumeViewport()

        XCTAssertEqual(harness.store.snapshot(for: key), .latest)
    }

    func testChangedRefreshReleasesOnlyForMatchingLayoutRevision() async {
        let oldMessages = [
            ChatMessage(id: "old", role: .assistant, content: "Old", timestamp: "1")
        ]
        let newMessages = [
            ChatMessage(id: "new", role: .assistant, content: "New", timestamp: "2")
        ]
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [] },
                openSession: { _, sessionID, _ in
                    SessionResumeResult(
                        sessionId: sessionID,
                        messages: newMessages,
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        let active = session("stored-a")
        let key = ChatScrollSessionKey(profile: "default", sessionID: active.id)
        let captured = ChatScrollSnapshot(anchorMessageID: "old-anchor", followsLatest: false)
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        harness.appState.sessions = [active]
        harness.appState.activeSessionId = active.id
        harness.appState.messages = oldMessages
        harness.appState.installChatViewportSnapshotProvider(id: UUID()) {
            ChatRenderedViewportSnapshot(sessionKey: key, snapshot: captured)
        }

        await harness.appState.refreshActiveSession()
        let generation = harness.appState.chatViewportTransitionGeneration
        let transcriptRevision = harness.appState.chatTranscriptRevision

        harness.appState.chatViewportLayoutDidSettle(
            sessionKey: key,
            transitionGeneration: generation,
            transcriptRevision: transcriptRevision - 1,
            renderRevision: 7,
            receivedScopedPreference: true
        )
        harness.appState.recordChatViewport(.latest, for: key)
        harness.appState.flushChatResumeViewport()
        XCTAssertEqual(harness.store.snapshot(for: key), captured)

        harness.appState.chatViewportLayoutDidSettle(
            sessionKey: key,
            transitionGeneration: generation,
            transcriptRevision: transcriptRevision,
            renderRevision: 7,
            receivedScopedPreference: true
        )
        harness.appState.recordChatViewport(.latest, for: key)
        harness.appState.flushChatResumeViewport()
        XCTAssertEqual(harness.store.snapshot(for: key), .latest)
    }

    func testOpenSessionTeardownLayoutCannotReleaseTransitionBeforeReconciliation() async {
        let gate = ControlledSuspension()
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                openSession: { _, sessionID, _ in
                    await gate.suspend()
                    return SessionResumeResult(
                        sessionId: sessionID,
                        messages: [
                            ChatMessage(id: "new", role: .assistant, content: "New", timestamp: "2")
                        ],
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        let sessionA = session("stored-a")
        let sessionB = session("stored-b")
        let keyA = ChatScrollSessionKey(profile: "default", sessionID: sessionA.id)
        let keyB = ChatScrollSessionKey(profile: "default", sessionID: sessionB.id)
        let captured = ChatScrollSnapshot(anchorMessageID: "exact-a-anchor", followsLatest: false)
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        harness.appState.sessions = [sessionA, sessionB]
        harness.appState.activeSessionId = sessionA.id
        harness.appState.messages = [
            ChatMessage(id: "old", role: .assistant, content: "Old", timestamp: "1")
        ]
        harness.appState.installChatViewportSnapshotProvider(id: UUID()) {
            ChatRenderedViewportSnapshot(sessionKey: keyA, snapshot: captured)
        }

        let opening = Task { @MainActor in
            await harness.appState.openSession(sessionB.id)
        }
        await gate.waitUntilSuspended()
        harness.appState.chatViewportLayoutDidSettle(
            sessionKey: keyB,
            transitionGeneration: harness.appState.chatViewportTransitionGeneration,
            transcriptRevision: harness.appState.chatTranscriptRevision,
            renderRevision: 2,
            receivedScopedPreference: true
        )
        harness.appState.recordChatViewport(.latest, for: keyA)
        harness.appState.flushChatResumeViewport()

        XCTAssertEqual(harness.store.snapshot(for: keyA), captured)
        XCTAssertNil(harness.store.snapshot(for: keyB))
        gate.resume()
        let opened = await opening.value
        XCTAssertTrue(opened)
    }

    func testBranchOpensByItsStoredIdLikeHermesResumes() async {
        // Hermes' session.resume finds a session by its stored id, never by
        // the runtime id session.create answers with (issue 1400).
        var resumed: [String] = []
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [] },
                openSession: { _, sessionID, _ in
                    resumed.append(sessionID)
                    guard sessionID == "branch-stored" else {
                        throw RpcError(code: 4007, message: "session not found")
                    }
                    return SessionResumeResult(
                        sessionId: "branch-runtime",
                        storedSessionId: "branch-stored",
                        messages: [
                            ChatMessage(id: "user", role: .user, content: "Question", timestamp: "1"),
                            ChatMessage(id: "assistant", role: .assistant, content: "Answer", timestamp: "2")
                        ],
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                },
                branchSession: { _, _, prefix, _, _ in
                    XCTAssertEqual(prefix.map(\.content), ["Question", "Answer"])
                    return (sessionId: "branch-runtime", storedSessionId: "branch-stored", profile: "default")
                },
                setSessionTitle: { _, _, _ in },
                refreshContext: { _, _ in }
            )
        )
        let parent = session("stored-a")
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        harness.appState.sessions = [parent]
        harness.appState.activeSessionId = parent.id
        var note = ChatMessage(id: "note", role: .assistant, content: "Checking", timestamp: "1")
        note.historyCommentary = .init(sourceRowId: 42)
        harness.appState.messages = [
            ChatMessage(id: "user", role: .user, content: "Question", timestamp: "1"),
            note,
            ChatMessage(id: "assistant", role: .assistant, content: "Answer", timestamp: "2")
        ]

        await harness.appState.branchFromAssistantMessage(note.id)
        XCTAssertTrue(resumed.isEmpty)
        await harness.appState.branchFromAssistantMessage("assistant")

        XCTAssertEqual(resumed, ["branch-stored"])
        // The fixture's client reports no run status, which sets its own
        // notice; only a failed restore matters here.
        XCTAssertFalse(
            harness.appState.errorMessage?.hasPrefix("Failed to restore") == true,
            "Got: \(harness.appState.errorMessage ?? "nil")"
        )
        XCTAssertEqual(harness.appState.activeSessionId, "branch-runtime")
    }

    func testFailedBranchReconciliationReleasesViewportTransitionForLaterWrites() async {
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [] },
                openSession: { _, _, _ in throw ControlledLifecycleError.failed },
                branchSession: { _, _, _, _, _ in
                    (sessionId: "branch-runtime", storedSessionId: "branch-stored", profile: "default")
                },
                setSessionTitle: { _, _, _ in }
            )
        )
        let parent = session("stored-a")
        let key = ChatScrollSessionKey(profile: "default", sessionID: parent.id)
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        harness.appState.sessions = [parent]
        harness.appState.activeSessionId = parent.id
        harness.appState.messages = [
            ChatMessage(id: "user", role: .user, content: "Question", timestamp: "1"),
            ChatMessage(id: "assistant", role: .assistant, content: "Answer", timestamp: "2")
        ]
        harness.appState.installChatViewportSnapshotProvider(id: UUID()) {
            ChatRenderedViewportSnapshot(
                sessionKey: key,
                snapshot: ChatScrollSnapshot(
                    anchorMessageID: "anchor-before-branch",
                    followsLatest: false
                )
            )
        }

        await harness.appState.branchFromAssistantMessage("assistant")
        harness.appState.recordChatViewport(.latest, for: key)
        harness.appState.flushChatResumeViewport()

        XCTAssertEqual(harness.store.snapshot(for: key), .latest)
    }

    func testSupersededBranchCannotKeepNewerRefreshTransitionFrozen() async {
        let branchGate = ControlledSuspension()
        let parentMessages = [
            ChatMessage(id: "user", role: .user, content: "Question", timestamp: "1"),
            ChatMessage(id: "assistant", role: .assistant, content: "Answer", timestamp: "2")
        ]
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [] },
                openSession: { _, sessionID, _ in
                    if sessionID == "branch-stored" {
                        await branchGate.suspend()
                    }
                    return SessionResumeResult(
                        sessionId: sessionID,
                        messages: parentMessages,
                        snapshot: SessionRuntimeSnapshot(object: [:])
                    )
                },
                branchSession: { _, _, _, _, _ in
                    (sessionId: "branch-runtime", storedSessionId: "branch-stored", profile: "default")
                },
                setSessionTitle: { _, _, _ in },
                refreshContext: { _, _ in }
            )
        )
        let parent = session("stored-a")
        let key = ChatScrollSessionKey(profile: "default", sessionID: parent.id)
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        harness.appState.sessions = [parent]
        harness.appState.activeSessionId = parent.id
        harness.appState.messages = parentMessages
        harness.appState.installChatViewportSnapshotProvider(id: UUID()) {
            ChatRenderedViewportSnapshot(
                sessionKey: key,
                snapshot: ChatScrollSnapshot(
                    anchorMessageID: "anchor-before-branch",
                    followsLatest: false
                )
            )
        }

        let branch = Task { @MainActor in
            await harness.appState.branchFromAssistantMessage("assistant")
        }
        await branchGate.waitUntilSuspended()
        // Both rows already exist while the new branch is opening.
        let rows = harness.appState.sessions
        let identities = V2ChatRowIdentities(rows, scope: { _ in "" })
        for id in [parent.id, "branch-stored"] {
            XCTAssertEqual(rows.first { $0.id == id }.map { identities.id($0, scope: "") }, id)
        }
        await harness.appState.refreshActiveSession()
        branchGate.resume()
        await branch.value

        harness.appState.recordChatViewport(.latest, for: key)
        harness.appState.flushChatResumeViewport()
        XCTAssertEqual(harness.store.snapshot(for: key), .latest)
        XCTAssertEqual(harness.appState.activeSessionId, parent.id)
        XCTAssertEqual(harness.appState.messages, parentMessages)
    }

    func testExplicitCancellationWhileAutomaticSyncWaitsBeforeSelectionPreventsRevival() async {
        let harness = makeHarness(behavior: .latestActivity)
        let gate = ControlledSuspension()
        let catalog = [session("stored-b"), session("stored-a")]
        harness.appState.sessions = catalog
        harness.appState.activeSessionId = "stored-a"
        let automaticWork = harness.appState.beginAutomaticChatResumeWork()

        let selection = Task { @MainActor in
            await gate.suspend()
            return harness.appState.selectChatResumeTarget(
                in: catalog,
                profile: "default",
                purpose: .automaticReturn,
                currentSessionID: "stored-a",
                automaticWorkToken: automaticWork
            )
        }
        await gate.waitUntilSuspended()

        harness.appState.cancelChatResumeRestoration()
        gate.resume()
        let selected = await selection.value

        XCTAssertNil(selected)
        XCTAssertEqual(harness.appState.activeSessionId, "stored-a")
        XCTAssertNil(harness.appState.chatResumeRestorationRequest)
    }

    func testExplicitCancellationDuringAutomaticReconciliationPreventsTranscriptReplacementAndPublication() async {
        let harness = makeHarness(behavior: .latestActivity)
        let gate = ControlledSuspension()
        let catalog = [session("stored-b"), session("stored-a")]
        let originalMessages = [
            ChatMessage(id: "a-message", role: .assistant, content: "Session A", timestamp: "now")
        ]
        harness.appState.sessions = catalog
        harness.appState.activeSessionId = "stored-a"
        harness.appState.messages = originalMessages
        let automaticWork = harness.appState.beginAutomaticChatResumeWork()
        let reconciliation = harness.appState.beginReconciliation()
        XCTAssertEqual(
            harness.appState.selectChatResumeTarget(
                in: catalog,
                profile: "default",
                purpose: .automaticReturn,
                currentSessionID: "stored-a",
                automaticWorkToken: automaticWork
            )?.id,
            "stored-b"
        )
        let replacement = SessionResumeResult(
            sessionId: "stored-b",
            messages: [
                ChatMessage(id: "b-message", role: .assistant, content: "Session B", timestamp: "later")
            ],
            snapshot: SessionRuntimeSnapshot(object: [:])
        )

        let result = Task { @MainActor in
            await gate.suspend()
            let replaced = harness.appState.applyChatResume(
                replacement,
                automaticWorkToken: automaticWork
            )
            let published = harness.appState.settleReconciliationAndPublish(
                reconciliation,
                automaticWorkToken: automaticWork
            )
            return (replaced, published)
        }
        await gate.waitUntilSuspended()

        harness.appState.cancelChatResumeRestoration()
        gate.resume()
        let outcome = await result.value

        XCTAssertFalse(outcome.0)
        XCTAssertFalse(outcome.1)
        XCTAssertEqual(harness.appState.activeSessionId, "stored-a")
        XCTAssertEqual(harness.appState.messages, originalMessages)
        XCTAssertNil(harness.appState.chatResumeRestorationRequest)
    }

    func testPreTransitionCapturePreservesOldAnchorAgainstLateTeardownGeometry() {
        let harness = makeHarness()
        let sessionA = session("stored-a")
        let sessionB = session("stored-b")
        let keyA = ChatScrollSessionKey(profile: "default", sessionID: sessionA.id)
        let exactAnchor = ChatScrollSnapshot(
            anchorMessageID: "chat-message-exact-anchor-0",
            followsLatest: false,
            anchorMetadata: ChatScrollAnchorMetadata(fingerprint: "exact-anchor", duplicateCount: 1),
            anchorSourceMessageID: "source-a"
        )
        harness.appState.sessions = [sessionA, sessionB]
        harness.appState.activeSessionId = sessionA.id
        harness.appState.installChatViewportSnapshotProvider(id: UUID()) {
            ChatRenderedViewportSnapshot(sessionKey: keyA, snapshot: exactAnchor)
        }

        harness.appState.beginExplicitChatViewportTransition()
        harness.appState.activeSessionId = sessionB.id
        harness.appState.messages = []
        harness.appState.recordChatViewport(.latest, for: keyA)
        harness.appState.flushChatResumeViewport()

        XCTAssertEqual(harness.store.snapshot(for: keyA), exactAnchor)
    }

    func testPreTransitionCaptureUsesRenderedKeyDuringModelOverlap() {
        let harness = makeHarness()
        let sessionA = session("stored-a")
        let sessionB = session("stored-b")
        let keyA = ChatScrollSessionKey(profile: "default", sessionID: sessionA.id)
        let keyB = ChatScrollSessionKey(profile: "default", sessionID: sessionB.id)
        let renderedSnapshot = ChatScrollSnapshot(
            anchorMessageID: "rendered-a-anchor",
            followsLatest: false
        )
        harness.appState.sessions = [sessionA, sessionB]
        harness.appState.activeSessionId = sessionA.id
        harness.appState.installChatViewportSnapshotProvider(id: UUID()) {
            ChatRenderedViewportSnapshot(sessionKey: keyA, snapshot: renderedSnapshot)
        }

        harness.appState.activeSessionId = sessionB.id
        harness.appState.beginExplicitChatViewportTransition()
        harness.appState.flushChatResumeViewport()

        XCTAssertEqual(harness.store.snapshot(for: keyA), renderedSnapshot)
        XCTAssertNil(harness.store.snapshot(for: keyB))
    }

    func testStaleReconciliationCannotPublishNewerAutomaticRestoration() {
        let harness = makeHarness(behavior: .latestActivity)
        let catalog = [session("stored-b"), session("stored-a")]
        harness.appState.sessions = catalog
        harness.appState.activeSessionId = "stored-a"

        let staleToken = harness.appState.beginReconciliation()
        let staleTarget = harness.appState.selectChatResumeTarget(
            in: catalog,
            profile: "default",
            purpose: .automaticReturn,
            currentSessionID: "stored-a"
        )
        harness.appState.activeSessionId = staleTarget?.id

        let currentToken = harness.appState.beginReconciliation()
        _ = harness.appState.selectChatResumeTarget(
            in: catalog,
            profile: "default",
            purpose: .automaticReturn,
            currentSessionID: staleTarget?.id
        )

        XCTAssertFalse(harness.appState.settleReconciliationAndPublish(staleToken))
        XCTAssertNil(harness.appState.chatResumeRestorationRequest)

        XCTAssertTrue(harness.appState.settleReconciliationAndPublish(currentToken))
        XCTAssertEqual(harness.appState.chatResumeRestorationRequest?.sessionKey.sessionID, "stored-b")
    }

    func testSecondAutomaticReturnImmediatelySupersedesPublishedGeneration() throws {
        let harness = makeHarness(behavior: .latestActivity)
        let catalog = [session("stored-b"), session("stored-a")]
        harness.appState.sessions = catalog
        harness.appState.activeSessionId = "stored-a"

        let firstToken = harness.appState.beginReconciliation()
        let firstTarget = harness.appState.selectChatResumeTarget(
            in: catalog,
            profile: "default",
            purpose: .automaticReturn,
            currentSessionID: "stored-a"
        )
        harness.appState.activeSessionId = firstTarget?.id
        XCTAssertTrue(harness.appState.settleReconciliationAndPublish(firstToken))
        let firstRequest = try XCTUnwrap(harness.appState.chatResumeRestorationRequest)

        let secondToken = harness.appState.beginReconciliation()
        _ = harness.appState.selectChatResumeTarget(
            in: catalog,
            profile: "default",
            purpose: .automaticReturn,
            currentSessionID: firstTarget?.id
        )

        XCTAssertNil(harness.appState.chatResumeRestorationRequest)
        XCTAssertFalse(harness.coordinator.isCurrent(generation: firstRequest.generation))

        XCTAssertTrue(harness.appState.settleReconciliationAndPublish(secondToken))
        XCTAssertGreaterThan(
            try XCTUnwrap(harness.appState.chatResumeRestorationRequest).generation,
            firstRequest.generation
        )
    }

    func testCatalogFailureRetainsAutomaticPurposeForRetry() {
        let harness = makeHarness(behavior: .latestActivity)
        let catalog = [session("stored-b"), session("stored-a")]

        XCTAssertEqual(
            harness.appState.beginChatResumeRecovery(purpose: .automaticReturn),
            .automaticReturn
        )
        XCTAssertEqual(
            harness.appState.planChatResumeReconnect(purpose: .preserveCurrent),
            .schedule(.automaticReturn)
        )

        let selected = harness.appState.selectChatResumeTarget(
            in: catalog,
            profile: "default",
            purpose: harness.recoverySequence.currentPurpose,
            currentSessionID: "stored-a"
        )
        XCTAssertEqual(selected?.id, "stored-b")
    }

    func testDisconnectDuringAutomaticReconnectKeepsLatestActivityPurpose() {
        let harness = makeHarness(behavior: .latestActivity)
        let catalog = [session("stored-b"), session("stored-a")]
        _ = harness.appState.beginChatResumeRecovery(purpose: .automaticReturn)

        let retryPurpose = harness.appState.chatResumePurposeForDisconnect()
        let selected = harness.appState.selectChatResumeTarget(
            in: catalog,
            profile: "default",
            purpose: retryPurpose,
            currentSessionID: "stored-a"
        )

        XCTAssertEqual(retryPurpose, .automaticReturn)
        XCTAssertEqual(selected?.id, "stored-b")
    }

    func testAutomaticRetryReplacesQueuedPreserveCurrentRetry() {
        let harness = makeHarness()

        XCTAssertEqual(
            harness.appState.planChatResumeReconnect(purpose: .preserveCurrent),
            .schedule(.preserveCurrent)
        )
        _ = harness.appState.beginChatResumeRecovery(purpose: .automaticReturn)

        XCTAssertEqual(
            harness.appState.planChatResumeReconnect(purpose: .automaticReturn),
            .replace(.automaticReturn)
        )
        XCTAssertEqual(harness.recoverySequence.queuedReconnectPurpose, .automaticReturn)
    }

    func testSuccessfulSettlementCancelsQueuedReconnectExecution() async {
        let scheduler = ControlledReconnectScheduler()
        let reconnectSpy = ReconnectExecutionSpy()
        let harness = makeHarness(
            reconnectScheduler: scheduler.schedule(after:operation:),
            reconnectExecutor: { purpose in
                reconnectSpy.purposes.append(purpose)
            }
        )
        harness.appState.connection = HermesConnection(
            baseUrl: "https://one.example",
            ticket: "ticket"
        )
        harness.appState.scheduleReconnect(purpose: .automaticReturn)
        let token = harness.appState.beginReconciliation()

        XCTAssertTrue(harness.appState.settleReconciliationAndPublish(token))
        await scheduler.runAll()

        XCTAssertEqual(scheduler.cancelledCount, 1)
        XCTAssertTrue(reconnectSpy.purposes.isEmpty)
    }

    func testViewportCancellationPreservesQueuedReconnectAsPreserveCurrent() async {
        let scheduler = ControlledReconnectScheduler()
        let reconnectSpy = ReconnectExecutionSpy()
        let harness = makeHarness(
            reconnectScheduler: scheduler.schedule(after:operation:),
            reconnectExecutor: { purpose in
                reconnectSpy.purposes.append(purpose)
            }
        )
        harness.appState.connection = HermesConnection(
            baseUrl: "https://one.example",
            ticket: "ticket"
        )
        harness.appState.scheduleReconnect(purpose: .automaticReturn)

        harness.appState.cancelChatResumeRestoration()
        await scheduler.runAll()

        XCTAssertEqual(scheduler.cancelledCount, 0)
        XCTAssertEqual(reconnectSpy.purposes, [.preserveCurrent])
    }

    func testPublicReconnectOverridesPendingAutomaticIntent() async {
        let reconnectSpy = ReconnectExecutionSpy()
        let harness = makeHarness(
            behavior: .latestActivity,
            reconnectExecutor: { purpose in
                reconnectSpy.purposes.append(purpose)
            }
        )
        _ = harness.appState.beginChatResumeRecovery(purpose: .automaticReturn)

        await harness.appState.reconnect()

        XCTAssertEqual(reconnectSpy.purposes, [.preserveCurrent])
    }

    func testBackgroundedSceneDropsScheduledReconnectExecution() async {
        let scheduler = ControlledReconnectScheduler()
        let reconnectSpy = ReconnectExecutionSpy()
        let harness = makeHarness(
            reconnectScheduler: scheduler.schedule(after:operation:),
            reconnectExecutor: { purpose in
                reconnectSpy.purposes.append(purpose)
            }
        )
        harness.appState.connection = HermesConnection(
            baseUrl: "https://one.example",
            ticket: "ticket"
        )

        // A socket drop while the scene is backgrounded must not run the
        // reconnect cycle: the churn it causes can starve the scene-update
        // watchdog (0x8BADF00D). No timer is armed at all, and
        // handleScenePhase(.active) re-establishes the transport on return.
        harness.appState.handleScenePhase(.background)
        harness.appState.scheduleReconnect(purpose: .automaticReturn)
        await scheduler.runAll()

        XCTAssertTrue(reconnectSpy.purposes.isEmpty)
        XCTAssertEqual(scheduler.scheduledCount, 0)
    }

    func testCanceledReconnectTimerDoesNotAdvanceBackoff() async {
        let scheduler = ControlledReconnectScheduler()
        let reconnectSpy = ReconnectExecutionSpy()
        let harness = makeHarness(
            reconnectScheduler: scheduler.schedule(after:operation:),
            reconnectExecutor: { purpose in
                reconnectSpy.purposes.append(purpose)
            },
            lifecycleOperations: ChatResumeLifecycleOperations(
                mintTicket: { _ in throw DashboardTicketBridgeError.notReady }
            )
        )
        harness.appState.connection = HermesConnection(
            baseUrl: "https://one.example",
            ticket: "ticket"
        )

        // Socket drops while active: a timer is armed at the first backoff
        // step (2^0 = 1s).
        harness.appState.scheduleReconnect()
        XCTAssertEqual(scheduler.delays, [1.0])

        // The user backgrounds before the timer fires; the armed timer is
        // canceled by the scene transition rather than executed.
        harness.appState.handleScenePhase(.background)

        // Reconnecting later must still start from the first backoff step:
        // a canceled cycle was not a gateway failure.
        harness.appState.handleScenePhase(.active)
        harness.appState.scheduleReconnect()
        XCTAssertEqual(scheduler.delays, [1.0, 1.0])
    }

    func testBackgroundingMidMintAbortsInFlightReconnect() async {
        let mintGate = ControlledSuspension()
        let connectCount = ConnectCount()
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                connectClient: { _ in
                    connectCount.value += 1
                },
                mintTicket: { _ in
                    await mintGate.suspend()
                    return "fresh-ticket"
                }
            )
        )
        let savedConnection = HermesConnection(
            baseUrl: "https://one.example",
            ticket: "saved-ticket"
        )
        let originalClient = HermesClient(connection: savedConnection, profile: "default")
        harness.appState.connection = savedConnection
        harness.appState.client = originalClient

        // The reconnect cycle is already past its starting gate and suspended
        // while minting a fresh ticket when the scene goes to the background.
        let reconnectTask = Task { @MainActor in
            await harness.appState.reconnectForRetry(purpose: .preserveCurrent)
        }
        await mintGate.waitUntilSuspended()
        harness.appState.handleScenePhase(.background)
        mintGate.resume()
        await reconnectTask.value

        // The cycle must abort at its post-mint continuation checkpoint
        // instead of connecting and publishing state while backgrounded.
        XCTAssertEqual(connectCount.value, 0)
        XCTAssertTrue(harness.appState.client === originalClient)
    }

    func testSceneActivationRestoresReconnectExecution() async {
        let scheduler = ControlledReconnectScheduler()
        let reconnectSpy = ReconnectExecutionSpy()
        let connectCount = ConnectCount()
        let harness = makeHarness(
            reconnectScheduler: scheduler.schedule(after:operation:),
            reconnectExecutor: { purpose in
                reconnectSpy.purposes.append(purpose)
            },
            lifecycleOperations: ChatResumeLifecycleOperations(
                connectClient: { _ in
                    // Isolation tripwire: if the scene task's recovery
                    // attempt ever reaches a connection path (e.g. a future
                    // harness change makes minting succeed), the
                    // connectCount assertion below fails rather than letting
                    // the test touch a live connection.
                    connectCount.value += 1
                },
                mintTicket: { _ in throw DashboardTicketBridgeError.notReady }
            )
        )
        harness.appState.connection = HermesConnection(
            baseUrl: "https://one.example",
            ticket: "ticket"
        )

        harness.appState.handleScenePhase(.background)
        harness.appState.scheduleReconnect(purpose: .automaticReturn)
        await scheduler.runAll()
        XCTAssertTrue(reconnectSpy.purposes.isEmpty)

        // Returning to the foreground re-enables reconnect execution; the
        // scene task's own recovery attempt stays on the controlled
        // scheduler and must not reach the executor unscheduled.
        harness.appState.handleScenePhase(.active)
        await harness.appState.reconnect()

        XCTAssertEqual(reconnectSpy.purposes, [.preserveCurrent])
        XCTAssertEqual(connectCount.value, 0)
    }

    func testCreatedFallbackRemainsFrozenAndPublishesAfterSettlement() {
        let harness = makeHarness()
        let oldKey = ChatScrollSessionKey(profile: "default", sessionID: "stored-a")
        let oldReading = ChatScrollSnapshot(anchorMessageID: "anchor-12", followsLatest: false)
        harness.coordinator.rememberSession(.dashboard(profile: "default", sessionID: "stored-a"), for: "default")
        harness.appState.recordChatViewport(oldReading, for: oldKey)
        harness.coordinator.freezeViewport()

        let token = harness.appState.beginReconciliation()
        XCTAssertNil(harness.appState.selectChatResumeTarget(
            in: [],
            profile: "default",
            purpose: .automaticReturn,
            currentSessionID: "stored-a"
        ))
        harness.appState.recordChatViewport(.latest, for: oldKey)

        let created = session("stored-created")
        harness.appState.sessions = [created]
        harness.appState.activeSessionId = created.id
        _ = harness.appState.selectChatResumeTarget(
            in: [created],
            profile: "default",
            purpose: .automaticReturn,
            currentSessionID: created.id
        )

        XCTAssertTrue(harness.appState.settleReconciliationAndPublish(token))
        harness.appState.flushChatResumeViewport()
        XCTAssertEqual(harness.store.snapshot(for: oldKey), oldReading)
        XCTAssertEqual(harness.appState.chatResumeRestorationRequest?.destination, .latest)
    }

    /// Issue 2798: a Bot Chat copy's owner names the outgoing server's chat,
    /// so a same-id chat on the next server mustn't be kept under its bot.
    func testServerChangeRetiresTheBotChatCopyOwner() {
        let harness = makeHarness()
        let appState = harness.appState
        XCTAssertFalse(appState.prepareChatResumeForConnection(to: "https://one.example"))
        appState.outgoingBotChatCopyOwner = (sessionID: "x", bot: "atlas")

        XCTAssertTrue(appState.prepareChatResumeForConnection(to: "https://two.example"))
        XCTAssertNil(appState.outgoingBotChatCopyOwner, "the next server's chat x isn't atlas's")
        XCTAssertNotEqual(appState.botChatCopyOwner(openAs: "x"), "atlas")
    }

    func testServerChangeClearsServerScopedResumeAndSessionCaches() {
        let harness = makeHarness()
        let key = ChatScrollSessionKey(profile: "default", sessionID: "same-session")

        XCTAssertFalse(harness.appState.prepareChatResumeForConnection(to: "https://one.example"))
        harness.coordinator.rememberSession(.dashboard(profile: "default", sessionID: "same-session"), for: "default")
        harness.coordinator.recordViewport(
            ChatScrollSnapshot(anchorMessageID: "server-one-anchor", followsLatest: false),
            for: key
        )
        harness.coordinator.flush()
        harness.appState.sessions = [session("same-session")]
        harness.appState.activeSessionId = "same-session"

        XCTAssertTrue(harness.appState.prepareChatResumeForConnection(to: "https://two.example"))
        XCTAssertNil(harness.store.lastSessionID(for: "default"))
        XCTAssertNil(harness.store.snapshot(for: key))
        XCTAssertNil(harness.appState.activeSessionId)
        XCTAssertTrue(harness.appState.sessions.isEmpty)
        XCTAssertEqual(harness.cacheClearSpy.count, 1)
    }

    func testReconnectStopsWaitingForAPredictiveFollowUp() {
        let harness = makeHarness()
        XCTAssertFalse(harness.appState.prepareChatResumeForConnection(to: "https://one.example"))
        harness.appState.activeSessionId = "s1"
        harness.appState.shownChat.predictiveFollowUpTurn = ("s1", "Worth a check.", nil)
        harness.appState.shownChat.predictiveFollowUpQueued = true
        harness.appState.shownChat.predictiveFollowUpTurnsAhead = 2
        harness.appState.shownChat.predictiveFollowUpQueuedAt = Date()
        harness.appState.shownChat.predictiveFollowUpSending = true
        harness.appState.shownChat.predictiveFollowUpAheadEnded = true
        harness.appState.shownChat.predictiveFollowUpUnreadMessages = [7]
        let send = harness.appState.shownChat.predictiveFollowUpSend

        XCTAssertFalse(harness.appState.prepareChatResumeForConnection(to: "https://one.example"))
        XCTAssertNotEqual(harness.appState.shownChat.predictiveFollowUpSend, send, "a send still on its way is not applied")
        XCTAssertFalse(harness.appState.shownChat.predictiveFollowUpSending)
        XCTAssertFalse(harness.appState.shownChat.predictiveFollowUpAheadEnded)
        XCTAssertTrue(harness.appState.shownChat.predictiveFollowUpUnreadMessages.isEmpty)
        XCTAssertNil(harness.appState.shownChat.predictiveFollowUpTurn)
        XCTAssertFalse(harness.appState.shownChat.predictiveFollowUpQueued)
        XCTAssertEqual(harness.appState.shownChat.predictiveFollowUpTurnsAhead, 0)
        XCTAssertNil(harness.appState.shownChat.predictiveFollowUpQueuedAt)

        harness.appState.messages = [ChatMessage(id: "a1", role: .assistant, content: "Done.", timestamp: "now")]
        harness.appState.predictiveTurnSettled(sessionId: "s1")
        XCTAssertTrue(harness.appState.predictive.followUpReasons.isEmpty, "no reply is tagged after the reconnect")
    }

    func testMissingSavedSessionDirectSyncRestoresSavedViewport() async throws {
        var requests: [String] = []
        let harness = makeHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [] },
            openSession: { _, sessionID, _ in
                requests.append(sessionID)
                return SessionResumeResult(
                    sessionId: sessionID,
                    storedSessionId: sessionID,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in }
        ))
        let key = ChatScrollSessionKey(profile: "default", sessionID: "stored-missing")
        let saved = ChatScrollSnapshot(anchorMessageID: "saved-anchor", followsLatest: false)
        harness.coordinator.rememberSession(.dashboard(profile: "default", sessionID: "stored-missing"), for: "default")
        harness.coordinator.recordViewport(saved, for: key)
        harness.coordinator.flush()
        installComposerClient(in: harness)

        await harness.appState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(requests, ["stored-missing"])
        XCTAssertEqual(
            try XCTUnwrap(harness.appState.chatResumeRestorationRequest).destination,
            .snapshot(saved)
        )
        XCTAssertEqual(harness.store.snapshot(for: key), saved)
    }

    func testLegacySameServerLoginOrderingPreservesServerScopedState() throws {
        let reviewData = try JSONEncoder().encode([serverScopedReviewSentinel()])
        let knownProfiles = ["default", "sentinel-profile"]
        let harness = makeHarness(
            behavior: .latestActivity,
            configureDefaults: { defaults in
                defaults.set("HTTPS://One.Example:443/", forKey: "conduit.dashboardURL")
                defaults.set(reviewData, forKey: "conduit.reviewSummaryCache.v1")
                defaults.set(knownProfiles, forKey: "conduit.knownProfiles.v1")
            }
        )
        let key = ChatScrollSessionKey(profile: "default", sessionID: "sentinel-session")
        let snapshot = ChatScrollSnapshot(
            anchorMessageID: "sentinel-anchor",
            followsLatest: false
        )
        harness.coordinator.rememberSession(.dashboard(profile: "default", sessionID: "sentinel-session"), for: "default")
        harness.coordinator.recordViewport(snapshot, for: key)
        harness.coordinator.flush()

        harness.appState.rememberDashboardURL("https://one.example")

        XCTAssertFalse(harness.appState.prepareChatResumeForConnection(to: "https://one.example"))
        XCTAssertEqual(harness.store.lastSessionID(for: "default"), "sentinel-session")
        XCTAssertEqual(harness.store.snapshot(for: key), snapshot)
        XCTAssertEqual(harness.defaults.data(forKey: "conduit.reviewSummaryCache.v1"), reviewData)
        XCTAssertEqual(harness.defaults.stringArray(forKey: "conduit.knownProfiles.v1"), knownProfiles)
        XCTAssertEqual(harness.cacheClearSpy.count, 0)
        XCTAssertEqual(harness.appState.chatResumeBehavior, .latestActivity)
    }

    func testFirstConnectionWithoutPersistedIdentityPreservesServerScopedState() throws {
        let reviewData = try JSONEncoder().encode([serverScopedReviewSentinel()])
        let knownProfiles = ["default", "sentinel-profile"]
        let harness = makeHarness(
            behavior: .latestActivity,
            configureDefaults: { defaults in
                defaults.set(reviewData, forKey: "conduit.reviewSummaryCache.v1")
                defaults.set(knownProfiles, forKey: "conduit.knownProfiles.v1")
            }
        )
        let key = ChatScrollSessionKey(profile: "default", sessionID: "sentinel-session")
        let snapshot = ChatScrollSnapshot(
            anchorMessageID: "sentinel-anchor",
            followsLatest: false
        )
        XCTAssertNil(harness.defaults.string(forKey: "conduit.chatResumeServerIdentity.v1"))
        XCTAssertNil(harness.defaults.string(forKey: "conduit.dashboardURL"))
        harness.coordinator.rememberSession(.dashboard(profile: "default", sessionID: "sentinel-session"), for: "default")
        harness.coordinator.recordViewport(snapshot, for: key)
        harness.coordinator.flush()

        harness.appState.rememberDashboardURL("https://first.example")

        XCTAssertFalse(harness.appState.prepareChatResumeForConnection(to: "https://first.example"))
        XCTAssertEqual(harness.store.lastSessionID(for: "default"), "sentinel-session")
        XCTAssertEqual(harness.store.snapshot(for: key), snapshot)
        XCTAssertEqual(harness.defaults.data(forKey: "conduit.reviewSummaryCache.v1"), reviewData)
        XCTAssertEqual(harness.defaults.stringArray(forKey: "conduit.knownProfiles.v1"), knownProfiles)
        XCTAssertEqual(harness.cacheClearSpy.count, 0)
        XCTAssertEqual(harness.appState.chatResumeBehavior, .latestActivity)
    }

    func testLegacyDashboardIdentityCapturedBeforeLoginOverwritesURL() {
        let harness = makeHarness(
            behavior: .latestActivity,
            configureDefaults: { defaults in
                defaults.set("https://one.example", forKey: "conduit.dashboardURL")
            }
        )
        let key = ChatScrollSessionKey(profile: "default", sessionID: "same-session")
        harness.coordinator.rememberSession(.dashboard(profile: "default", sessionID: "same-session"), for: "default")
        harness.coordinator.recordViewport(.latest, for: key)
        harness.coordinator.flush()
        harness.appState.rememberDashboardURL("https://two.example")

        XCTAssertTrue(harness.appState.prepareChatResumeForConnection(to: "https://two.example"))
        XCTAssertNil(harness.store.lastSessionID(for: "default"))
        XCTAssertNil(harness.store.snapshot(for: key))
        XCTAssertEqual(harness.appState.chatResumeBehavior, .latestActivity)
    }

    func testServerChangeClearsReviewAndKnownProfileCachesButPreservesBehavior() throws {
        let review = ReviewSummaryRecord(
            id: "old-review",
            profile: "default",
            sessionId: "same-session",
            timestamp: "2026-08-09T12:00:00Z",
            activity: ReviewActivity(
                summary: "Old server review",
                details: ["Old server detail"],
                fullSessionId: "same-child"
            )
        )
        let harness = makeHarness(
            behavior: .latestActivity,
            configureDefaults: { defaults in
                defaults.set("https://one.example", forKey: "conduit.chatResumeServerIdentity.v1")
                defaults.set(
                    (try? JSONEncoder().encode([review])) ?? Data(),
                    forKey: "conduit.reviewSummaryCache.v1"
                )
                defaults.set(
                    ["default", "old-profile"],
                    forKey: "conduit.knownProfiles.v1"
                )
            }
        )
        harness.appState.rememberDashboardURL("https://two.example")

        XCTAssertTrue(harness.appState.prepareChatResumeForConnection(to: "https://two.example"))
        XCTAssertNil(harness.defaults.data(forKey: "conduit.reviewSummaryCache.v1"))
        XCTAssertNil(harness.defaults.stringArray(forKey: "conduit.knownProfiles.v1"))
        XCTAssertEqual(harness.appState.chatResumeBehavior, .latestActivity)
    }

    func testManualRecoveryOverridesPendingAutomaticPurpose() async {
        let harness = makeHarness(behavior: .latestActivity)
        _ = harness.appState.beginChatResumeRecovery(purpose: .automaticReturn)

        await harness.appState.syncSession()

        XCTAssertEqual(harness.recoverySequence.currentPurpose, .preserveCurrent)
    }

    func testAppStateRestoresDeviceLocalSessionIDPerProfile() {
        let harness = makeHarness()
        harness.store.setLastSessionID("default-session", for: "default")
        harness.store.setLastSessionID("work-session", for: "work")
        harness.defaults.set("work", forKey: "conduit.activeProfile")

        let recreated = AppState(
            defaults: harness.defaults,
            loadSavedConnection: false,
            clearSessionPresentationCache: {}
        )
        XCTAssertEqual(recreated.activeSessionId, "work-session")

        recreated.restoreActiveSessionState(for: "default")
        XCTAssertEqual(recreated.activeSessionId, "default-session")
    }

    func testCanonicalIdentityRefreshMigratesRuntimePersistenceBeforeColdRestore() {
        let harness = makeHarness()
        let runtimeKey = ChatScrollSessionKey(profile: "default", sessionID: "runtime-a")
        let canonicalKey = ChatScrollSessionKey(profile: "default", sessionID: "stored-a")
        let snapshot = ChatScrollSnapshot(
            anchorMessageID: "runtime-anchor",
            followsLatest: false,
            anchorMetadata: .init(fingerprint: "runtime-fingerprint", duplicateCount: 2),
            anchorSourceMessageID: "runtime-source"
        )
        harness.store.setLastSessionID(runtimeKey.sessionID, for: runtimeKey.profile)
        harness.store.save(snapshot, for: runtimeKey, at: Date(timeIntervalSince1970: 100))
        harness.store.flush()

        let migrationStore = ChatResumeStore(defaults: harness.defaults)
        let migrationState = AppState(
            defaults: harness.defaults,
            chatResumeCoordinator: ChatResumeCoordinator(store: migrationStore),
            loadSavedConnection: false,
            clearSessionPresentationCache: {}
        )
        XCTAssertEqual(migrationState.activeSessionId, runtimeKey.sessionID)

        let canonicalSession = session(
            canonicalKey.sessionID,
            alternateIDs: [runtimeKey.sessionID]
        )
        migrationState.sessions = [canonicalSession]

        let restoredStore = ChatResumeStore(defaults: harness.defaults)
        let restoredCoordinator = ChatResumeCoordinator(store: restoredStore)
        let restoredState = AppState(
            defaults: harness.defaults,
            chatResumeCoordinator: restoredCoordinator,
            loadSavedConnection: false,
            clearSessionPresentationCache: {}
        )
        XCTAssertEqual(restoredState.activeSessionId, canonicalKey.sessionID)
        XCTAssertNil(restoredStore.snapshot(for: runtimeKey))
        XCTAssertEqual(restoredStore.snapshot(for: canonicalKey), snapshot)

        restoredState.sessions = [canonicalSession]
        let token = restoredState.beginReconciliation()
        let selected = restoredState.selectChatResumeTarget(
            in: [canonicalSession],
            profile: canonicalKey.profile,
            purpose: .automaticReturn,
            currentSessionID: restoredState.activeSessionId
        )
        XCTAssertEqual(selected?.id, canonicalKey.sessionID)
        XCTAssertTrue(restoredState.settleReconciliationAndPublish(token))
        XCTAssertEqual(restoredState.chatResumeRestorationRequest?.sessionKey, canonicalKey)
        XCTAssertEqual(restoredState.chatResumeRestorationRequest?.destination, .snapshot(snapshot))
    }

    func testAcceptedBranchCancelsPendingRestoration() {
        let harness = makeHarness()
        let request = publishRestoration(in: harness)

        harness.appState.acceptChatResumeConversationReplacement(.branch)

        assertRestorationCancelled(request, in: harness)
    }

    func testAcceptedArchiveOfActiveSessionCancelsPendingRestoration() {
        let harness = makeHarness()
        let active = session("stored-a")
        let request = publishRestoration(in: harness, session: active)

        harness.appState.clearActiveSessionIfNeeded(active, replacement: .archive)

        assertRestorationCancelled(request, in: harness)
        XCTAssertNil(harness.appState.activeSessionId)
    }

    func testAcceptedDeleteOfActiveSessionCancelsPendingRestoration() {
        let harness = makeHarness()
        let active = session("stored-a")
        let request = publishRestoration(in: harness, session: active)

        harness.appState.clearActiveSessionIfNeeded(active, replacement: .delete)

        assertRestorationCancelled(request, in: harness)
        XCTAssertNil(harness.appState.activeSessionId)
    }

    func testAcceptedSendInvalidatesRestorationBeforePromptRPCResumes() async {
        let rpcGate = ControlledSuspension()
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                sendPrompt: { _, _, _ in
                    await rpcGate.suspend()
                    return .accepted
                }
            )
        )
        let request = publishRestoration(in: harness)
        installComposerClient(in: harness)

        let submission = Task { @MainActor in
            await harness.appState.submitComposer(text: "Hello")
        }
        await rpcGate.waitUntilSuspended()

        assertRestorationCancelled(request, in: harness)
        rpcGate.resume()
        let submitted = await submission.value
        XCTAssertTrue(submitted)
    }

    func testStaleComposerSubmissionFailureDoesNotRecoverOrMutateNewSession() async {
        let rpcGate = ControlledSuspension()
        let origin = session("composer-origin")
        let destination = session("composer-destination")
        var loadCatalogCount = 0
        var openSessionCount = 0
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in
                    loadCatalogCount += 1
                    return [destination]
                },
                openSession: { _, sessionID, _ in
                    openSessionCount += 1
                    return SessionResumeResult(
                        sessionId: sessionID,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in },
                sendPrompt: { _, _, _ in
                    await rpcGate.suspend()
                    throw ControlledLifecycleError.failed
                }
            )
        )
        installComposerClient(in: harness)
        harness.appState.sessions = [origin, destination]
        harness.appState.activeSessionId = origin.id
        let originContext = harness.appState.composerSubmissionContext()

        let submission = Task { @MainActor in
            await harness.appState.submitComposer(
                text: "origin message",
                context: originContext
            )
        }
        await rpcGate.waitUntilSuspended()

        harness.appState.activeSessionId = destination.id
        harness.appState.errorMessage = "destination state"

        rpcGate.resume()
        let submitted = await submission.value

        XCTAssertFalse(submitted)
        XCTAssertEqual(harness.appState.errorMessage, "destination state")
        XCTAssertEqual(loadCatalogCount, 0)
        XCTAssertEqual(openSessionCount, 0)
    }

    func testStaleComposerSteerFailureDoesNotRecoverOrMutateNewSession() async {
        let rpcGate = ControlledSuspension()
        let origin = session("composer-origin")
        let destination = session("composer-destination")
        var loadCatalogCount = 0
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in
                    loadCatalogCount += 1
                    return [destination]
                },
                refreshContext: { _, _ in },
                steer: { _, _, _ in
                    await rpcGate.suspend()
                    throw ControlledLifecycleError.failed
                }
            )
        )
        installComposerClient(in: harness)
        harness.appState.sessions = [origin, destination]
        harness.appState.activeSessionId = origin.id
        harness.appState.handleStreamEvent(.sessionBusy(sessionId: origin.id, busy: true))
        let originContext = harness.appState.composerSubmissionContext()

        let submission = Task { @MainActor in
            await harness.appState.submitComposer(
                text: "origin steer",
                context: originContext
            )
        }
        await rpcGate.waitUntilSuspended()

        harness.appState.activeSessionId = destination.id
        harness.appState.errorMessage = "destination state"

        rpcGate.resume()
        let submitted = await submission.value

        XCTAssertFalse(submitted)
        XCTAssertEqual(harness.appState.errorMessage, "destination state")
        XCTAssertEqual(loadCatalogCount, 0)
    }

    func testStaleSlashOutputDoesNotAppendToNewSession() async {
        let rpcGate = ControlledSuspension()
        let origin = session("composer-origin")
        let destination = session("composer-destination")
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                executeSlash: { _, _, _ in
                    await rpcGate.suspend()
                    return .object([
                        "type": .string("exec"),
                        "output": .string("origin output")
                    ])
                }
            )
        )
        installComposerClient(in: harness)
        harness.appState.sessions = [origin, destination]
        harness.appState.activeSessionId = origin.id
        let originContext = harness.appState.composerSubmissionContext()

        let submission = Task { @MainActor in
            await harness.appState.submitComposer(
                text: "/status",
                context: originContext
            )
        }
        await rpcGate.waitUntilSuspended()

        harness.appState.activeSessionId = destination.id
        harness.appState.messages = []

        rpcGate.resume()
        let submitted = await submission.value

        XCTAssertTrue(submitted)
        XCTAssertTrue(harness.appState.messages.isEmpty)
    }

    func testAcceptedComposerSendRemainsSuccessfulAfterSessionHandoff() async {
        let rpcGate = ControlledSuspension()
        let origin = session("composer-origin")
        let destination = session("composer-destination")
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                sendPrompt: { _, _, _ in
                    await rpcGate.suspend()
                    return .accepted
                }
            )
        )
        installComposerClient(in: harness)
        harness.appState.sessions = [origin, destination]
        harness.appState.activeSessionId = origin.id
        let originContext = harness.appState.composerSubmissionContext()

        let submission = Task { @MainActor in
            await harness.appState.submitComposer(
                text: "accepted origin message",
                context: originContext
            )
        }
        await rpcGate.waitUntilSuspended()

        harness.appState.activeSessionId = destination.id
        harness.appState.messages = []
        harness.appState.errorMessage = "destination state"

        rpcGate.resume()
        let submitted = await submission.value

        XCTAssertTrue(submitted)
        XCTAssertEqual(harness.appState.errorMessage, "destination state")
        XCTAssertTrue(harness.appState.messages.isEmpty)
    }

    func testRedirectRecoveryRefreshesContextAfterRuntimeSessionRotation() async {
        let origin = session("stored-origin", alternateIDs: ["runtime-origin"])
        var redirectCalls = 0
        var openedSessionIDs: [String] = []
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [origin] },
                openSession: { _, sessionID, _ in
                    openedSessionIDs.append(sessionID)
                    return SessionResumeResult(
                        sessionId: "runtime-recovered",
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(true)])
                    )
                },
                refreshContext: { _, _ in },
                redirect: { _, sessionID, _ in
                    redirectCalls += 1
                    if redirectCalls == 1 {
                        throw RpcError(code: 404, message: "session not found")
                    }
                    XCTAssertEqual(sessionID, "runtime-recovered")
                    return .redirected
                },
                setBusyInputMode: { _, _ in }
            )
        )
        installComposerClient(in: harness)
        let changedMode = await harness.appState.setBusyInputMode(.interrupt)
        XCTAssertTrue(changedMode)
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = "runtime-origin"
        harness.appState.handleStreamEvent(
            .sessionBusy(sessionId: "runtime-origin", busy: true)
        )
        XCTAssertEqual(harness.appState.turnState, .running)

        let submitted = await harness.appState.submitComposer(text: "Retry this")

        XCTAssertTrue(submitted)
        XCTAssertEqual(redirectCalls, 2)
        XCTAssertEqual(openedSessionIDs, ["stored-origin"])
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-recovered")
    }

    func testRedirectResumesAfterRuntimeRotationCompletesWhileRPCIsSuspended() async {
        let redirectGate = ControlledSuspension()
        let contextGate = ControlledSuspension()
        let origin = session("stored-origin", alternateIDs: ["runtime-origin"])
        var redirectCalls = 0
        var contextRefreshes = 0
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [origin] },
                openSession: { _, _, _ in
                    SessionResumeResult(
                        sessionId: "runtime-recovered",
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(true)])
                    )
                },
                afterResumeApplied: { _, _ in
                    contextRefreshes += 1
                    if contextRefreshes == 1 {
                        await contextGate.suspend()
                    }
                },
                redirect: { _, sessionID, _ in
                    redirectCalls += 1
                    if redirectCalls == 1 {
                        await redirectGate.suspend()
                        throw RpcError(code: 404, message: "session not found")
                    }
                    XCTAssertEqual(sessionID, "runtime-recovered")
                    return .redirected
                },
                setBusyInputMode: { _, _ in }
            )
        )
        installComposerClient(in: harness)
        let changedMode = await harness.appState.setBusyInputMode(.interrupt)
        XCTAssertTrue(changedMode)
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = "runtime-origin"
        harness.appState.handleStreamEvent(
            .sessionBusy(sessionId: "runtime-origin", busy: true)
        )

        let submission = Task { @MainActor in
            await harness.appState.submitComposer(text: "Retry this")
        }
        await redirectGate.waitUntilSuspended()

        let synchronization = Task { @MainActor in
            await harness.appState.syncSession()
        }
        await contextGate.waitUntilSuspended()
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-recovered")
        contextGate.resume()
        await synchronization.value

        redirectGate.resume()
        let submitted = await submission.value
        XCTAssertTrue(submitted)
        XCTAssertEqual(redirectCalls, 2)
    }

    func testAcceptedSteerInvalidatesRestorationBeforeSteerRPCResumes() async {
        let rpcGate = ControlledSuspension()
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                steer: { _, _, _ in await rpcGate.suspend() }
            )
        )
        let active = session("stored-a")
        let request = publishRestoration(in: harness, session: active)
        installComposerClient(in: harness)
        harness.appState.handleStreamEvent(.sessionBusy(sessionId: active.id, busy: true))

        let submission = Task { @MainActor in
            await harness.appState.submitComposer(text: "Adjust course")
        }
        await rpcGate.waitUntilSuspended()

        assertRestorationCancelled(request, in: harness)
        rpcGate.resume()
        let submitted = await submission.value
        XCTAssertTrue(submitted)
    }

    func testAcceptedRedirectOutcomesInvalidateRestorationBeforeRedirectRPCResumes() async {
        for outcome in [SessionRedirectOutcome.redirected, .queued] {
            let rpcGate = ControlledSuspension()
            let harness = makeHarness(
                lifecycleOperations: ChatResumeLifecycleOperations(
                    redirect: { _, _, _ in
                        await rpcGate.suspend()
                        return outcome
                    },
                    setBusyInputMode: { _, _ in }
                )
            )
            let active = session("stored-a")
            installComposerClient(in: harness)
            let changedMode = await harness.appState.setBusyInputMode(.interrupt)
            XCTAssertTrue(changedMode)
            let request = publishRestoration(in: harness, session: active)
            harness.appState.handleStreamEvent(.sessionBusy(sessionId: active.id, busy: true))

            let submission = Task { @MainActor in
                await harness.appState.submitComposer(text: "Replace this")
            }
            await rpcGate.waitUntilSuspended()

            assertRestorationCancelled(request, in: harness)
            rpcGate.resume()
            let submitted = await submission.value
            XCTAssertTrue(submitted)
        }
    }

    func testAcceptedSlashCommandInvalidatesRestorationBeforeSlashRPCResumes() async {
        let rpcGate = ControlledSuspension()
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                executeSlash: { _, _, _ in
                    await rpcGate.suspend()
                    return .object(["type": .string("exec")])
                }
            )
        )
        let request = publishRestoration(in: harness)
        installComposerClient(in: harness)

        let submission = Task { @MainActor in
            await harness.appState.submitComposer(text: "/status")
        }
        await rpcGate.waitUntilSuspended()

        assertRestorationCancelled(request, in: harness)
        rpcGate.resume()
        let submitted = await submission.value
        XCTAssertTrue(submitted)
    }

    func testLegacyInterruptAndSendKeepsRestorationInvalidAcrossBothRPCs() async {
        let interruptGate = ControlledSuspension()
        let sendGate = ControlledSuspension()
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                sendPrompt: { _, _, _ in
                    await sendGate.suspend()
                    return .accepted
                },
                redirect: { _, _, _ in
                    throw RpcError(
                        code: 4010,
                        message: "Gateway does not support active-turn redirect"
                    )
                },
                interrupt: { _, _ in await interruptGate.suspend() },
                setBusyInputMode: { _, _ in }
            )
        )
        let active = session("stored-a")
        installComposerClient(in: harness)
        let changedMode = await harness.appState.setBusyInputMode(.interrupt)
        XCTAssertTrue(changedMode)
        let request = publishRestoration(in: harness, session: active)
        harness.appState.handleStreamEvent(.sessionBusy(sessionId: active.id, busy: true))

        let submission = Task { @MainActor in
            await harness.appState.submitComposer(text: "Use the legacy path")
        }
        await interruptGate.waitUntilSuspended()
        assertRestorationCancelled(request, in: harness)

        interruptGate.resume()
        await sendGate.waitUntilSuspended()
        assertRestorationCancelled(request, in: harness)

        sendGate.resume()
        let submitted = await submission.value
        XCTAssertTrue(submitted)
    }

    func testLegacyInterruptAndSendRefreshesRuntimeAliasDuringInterrupt() async {
        let interruptGate = ControlledSuspension()
        let contextGate = ControlledSuspension()
        let origin = session("stored-origin", alternateIDs: ["runtime-origin"])
        var interruptSessionIDs: [String] = []
        var sendSessionIDs: [String] = []
        var contextRefreshes = 0
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [origin] },
                openSession: { _, _, _ in
                    SessionResumeResult(
                        sessionId: "runtime-recovered",
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(true)])
                    )
                },
                afterResumeApplied: { _, _ in
                    contextRefreshes += 1
                    if contextRefreshes == 1 {
                        await contextGate.suspend()
                    }
                },
                sendPrompt: { _, sessionID, _ in
                    sendSessionIDs.append(sessionID)
                    return .accepted
                },
                redirect: { _, _, _ in
                    throw RpcError(
                        code: 4010,
                        message: "Gateway does not support active-turn redirect"
                    )
                },
                interrupt: { _, sessionID in
                    interruptSessionIDs.append(sessionID)
                    await interruptGate.suspend()
                },
                setBusyInputMode: { _, _ in }
            )
        )
        installComposerClient(in: harness)
        let changedMode = await harness.appState.setBusyInputMode(.interrupt)
        XCTAssertTrue(changedMode)
        harness.appState.sessions = [origin]
        harness.appState.activeSessionId = "runtime-origin"
        harness.appState.handleStreamEvent(
            .sessionBusy(sessionId: "runtime-origin", busy: true)
        )

        let submission = Task { @MainActor in
            await harness.appState.submitComposer(text: "Use legacy retry")
        }
        await interruptGate.waitUntilSuspended()

        let synchronization = Task { @MainActor in
            await harness.appState.syncSession()
        }
        await contextGate.waitUntilSuspended()
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-recovered")
        contextGate.resume()
        await synchronization.value

        interruptGate.resume()
        let submitted = await submission.value
        XCTAssertTrue(submitted)
        XCTAssertEqual(interruptSessionIDs, ["runtime-origin"])
        XCTAssertEqual(sendSessionIDs, ["runtime-recovered"])
    }

    func testInterruptFallsBackToInterruptAndSendOnAuthorityRedirectRefusals() async {
        for reason in ["execution_not_ready", "unsupported_control"] {
            var interruptIDs: [String] = []
            var sentPrompts: [(String, String)] = []
            let harness = makeHarness(
                lifecycleOperations: ChatResumeLifecycleOperations(
                    sendPrompt: { _, sessionID, text in
                        sentPrompts.append((sessionID, text))
                        return .accepted
                    },
                    redirect: { _, _, _ in
                        throw RpcError(code: 4001, message: reason, reason: reason)
                    },
                    interrupt: { _, sessionID in
                        interruptIDs.append(sessionID)
                    },
                    setBusyInputMode: { _, _ in }
                )
            )
            installComposerClient(in: harness)
            let changedMode = await harness.appState.setBusyInputMode(.interrupt)
            XCTAssertTrue(changedMode, reason)
            let active = session("stored-a")
            harness.appState.sessions = [active]
            harness.appState.activeSessionId = active.id
            harness.appState.handleStreamEvent(.sessionBusy(sessionId: active.id, busy: true))

            let submitted = await harness.appState.submitComposer(text: "Switch course")

            XCTAssertTrue(submitted, reason)
            XCTAssertNil(harness.appState.errorMessage, reason)
            XCTAssertEqual(interruptIDs, [active.id], reason)
            XCTAssertEqual(sentPrompts.map(\.0), [active.id], reason)
            XCTAssertEqual(sentPrompts.map(\.1), ["Switch course"], reason)
        }
    }

    func testInterruptFallsThroughToSendWhenSessionInterruptIsUnsupported() async {
        for interruptError in [
            RpcError(code: 4001, message: "unsupported_control", reason: "unsupported_control"),
            RpcError(code: -32601, message: "unknown method: session.interrupt")
        ] {
            var sentTexts: [String] = []
            let harness = makeHarness(
                lifecycleOperations: ChatResumeLifecycleOperations(
                    sendPrompt: { _, _, text in
                        sentTexts.append(text)
                        return .queued
                    },
                    redirect: { _, _, _ in
                        throw RpcError(code: 4001, message: "unsupported_control", reason: "unsupported_control")
                    },
                    interrupt: { _, _ in
                        throw interruptError
                    },
                    setBusyInputMode: { _, _ in }
                )
            )
            installComposerClient(in: harness)
            let changedMode = await harness.appState.setBusyInputMode(.interrupt)
            XCTAssertTrue(changedMode)
            let active = session("stored-a")
            harness.appState.sessions = [active]
            harness.appState.activeSessionId = active.id
            harness.appState.handleStreamEvent(.messageDelta(sessionId: active.id, text: "Still streaming"))
            XCTAssertEqual(harness.appState.turnState, .running)

            let submitted = await harness.appState.submitComposer(text: "Do this next")

            XCTAssertTrue(submitted)
            XCTAssertNil(harness.appState.errorMessage)
            XCTAssertEqual(sentTexts, ["Do this next"])
            XCTAssertEqual(harness.appState.shownChat.streamingBuffer, "Still streaming",
                           "uninterrupted turn keeps its live reply buffer")

            // Explicit Stop still surfaces the refusal rather than succeeding silently.
            let stopped = await harness.appState.cancelCurrent()
            XCTAssertFalse(stopped)
            XCTAssertNotNil(harness.appState.errorMessage)
        }
    }

    func testInterruptSecondSendBeforeMessageStartInterruptsAndSubmits() async {
        var redirects: [String] = []
        var interrupts: [String] = []
        var sentTexts: [String] = []
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                sendPrompt: { _, _, text in
                    sentTexts.append(text)
                    return .accepted
                },
                redirect: { _, _, text in
                    redirects.append(text)
                    throw RpcError(code: 4001, message: "execution_not_ready", reason: "execution_not_ready")
                },
                interrupt: { _, sessionID in
                    interrupts.append(sessionID)
                },
                setBusyInputMode: { _, _ in }
            )
        )
        installComposerClient(in: harness)
        let changedMode = await harness.appState.setBusyInputMode(.interrupt)
        XCTAssertTrue(changedMode)
        let active = session("stored-a")
        harness.appState.sessions = [active]
        harness.appState.activeSessionId = active.id
        harness.appState.turnState = .idle

        // First send submits, before any `message.start` arrives.
        let firstSent = await harness.appState.submitComposer(text: "First prompt")
        XCTAssertTrue(firstSent)
        XCTAssertEqual(harness.appState.turnState, .running)

        // Second send in Interrupt mode routes through redirect -> interrupt -> prompt.submit.
        let secondSent = await harness.appState.submitComposer(text: "Actually do this")
        XCTAssertTrue(secondSent)
        XCTAssertEqual(redirects, ["Actually do this"])
        XCTAssertEqual(interrupts, [active.id])
        XCTAssertEqual(sentTexts, ["First prompt", "Actually do this"])
    }

    func testToolStartAndReasoningDeltaMarkTurnRunningForInterruptRouting() async {
        var redirects: [String] = []
        var sentTexts: [String] = []
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                sendPrompt: { _, _, text in
                    sentTexts.append(text)
                    return .accepted
                },
                redirect: { _, _, text in
                    redirects.append(text)
                    return .redirected
                },
                setBusyInputMode: { _, _ in }
            )
        )
        installComposerClient(in: harness)
        let changedMode = await harness.appState.setBusyInputMode(.interrupt)
        XCTAssertTrue(changedMode)
        let active = session("stored-a")
        harness.appState.sessions = [active]
        harness.appState.activeSessionId = active.id
        harness.appState.turnState = .idle

        // `tool.start` without a prior `message.start` marks the turn running.
        harness.appState.handleStreamEvent(.toolStart(sessionId: active.id, toolName: "terminal", toolInput: "ls", toolID: "t1"))
        XCTAssertEqual(harness.appState.turnState, .running)
        let afterTool = await harness.appState.submitComposer(text: "Stop that tool")
        XCTAssertTrue(afterTool)
        XCTAssertEqual(redirects, ["Stop that tool"])
        XCTAssertTrue(sentTexts.isEmpty)

        // A replayed/duplicate `tool.start` on an idle state also marks the turn running.
        harness.appState.turnState = .idle
        harness.appState.handleStreamEvent(.toolStart(sessionId: active.id, toolName: "terminal", toolInput: "ls", toolID: "t1"))
        XCTAssertEqual(harness.appState.turnState, .running)

        // `reasoning.delta` without `message.start` marks the turn running too.
        harness.appState.turnState = .idle
        harness.appState.handleStreamEvent(.reasoningDelta(sessionId: active.id, text: "Thinking…"))
        XCTAssertEqual(harness.appState.turnState, .running)
        let afterReasoning = await harness.appState.submitComposer(text: "Change direction")
        XCTAssertTrue(afterReasoning)
        XCTAssertEqual(redirects, ["Stop that tool", "Change direction"])
        XCTAssertTrue(sentTexts.isEmpty)
    }

    func testUnsupportedRedirectIdleBranchCommitsPendingStreamingCompletionBeforeSending() async {
        let redirectGate = ControlledSuspension()
        var sentTexts: [String] = []
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                sendPrompt: { _, _, text in
                    sentTexts.append(text)
                    return .accepted
                },
                redirect: { _, _, _ in
                    await redirectGate.suspend()
                    throw RpcError(code: 4001, message: "execution_not_ready", reason: "execution_not_ready")
                },
                setBusyInputMode: { _, _ in }
            )
        )
        installComposerClient(in: harness)
        let changedMode = await harness.appState.setBusyInputMode(.interrupt)
        XCTAssertTrue(changedMode)
        let active = session("stored-a")
        harness.appState.sessions = [active]
        harness.appState.activeSessionId = active.id
        harness.appState.handleStreamEvent(.messageDelta(sessionId: active.id, text: "Finished answer."))
        XCTAssertEqual(harness.appState.turnState, .running)

        let submission = Task { @MainActor in
            await harness.appState.submitComposer(text: "Follow-up")
        }
        await redirectGate.waitUntilSuspended()

        // The running reply finishes while `redirect` is suspended, leaving its
        // final tail in `pendingStreamingCompletion` while `turnState` becomes `.idle`.
        harness.appState.handleStreamEvent(.messageComplete(
            sessionId: active.id,
            messageId: "m-done",
            content: "Finished answer.",
            reasoning: nil
        ))
        XCTAssertEqual(harness.appState.turnState, .idle)

        redirectGate.resume()
        let submitted = await submission.value
        XCTAssertTrue(submitted)
        XCTAssertEqual(sentTexts, ["Follow-up"])
        let assistantIdx = harness.appState.messages.firstIndex { $0.role == .assistant && $0.content == "Finished answer." }
        let userIdx = harness.appState.messages.firstIndex { $0.role == .user && $0.content == "Follow-up" }
        XCTAssertNotNil(assistantIdx, "completed answer must be committed instead of discarded")
        XCTAssertNotNil(userIdx)
        if let assistantIdx, let userIdx {
            XCTAssertLessThan(assistantIdx, userIdx)
        }
    }

    func testUnsupportedInterruptFallbackCommitsPendingStreamingCompletionWhenIdle() async {
        let interruptGate = ControlledSuspension()
        var sentTexts: [String] = []
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                sendPrompt: { _, _, text in
                    sentTexts.append(text)
                    return .accepted
                },
                redirect: { _, _, _ in
                    throw RpcError(code: 4001, message: "unsupported_control", reason: "unsupported_control")
                },
                interrupt: { _, _ in
                    await interruptGate.suspend()
                    throw RpcError(code: 4001, message: "unsupported_control", reason: "unsupported_control")
                },
                setBusyInputMode: { _, _ in }
            )
        )
        installComposerClient(in: harness)
        let changedMode = await harness.appState.setBusyInputMode(.interrupt)
        XCTAssertTrue(changedMode)
        let active = session("stored-a")
        harness.appState.sessions = [active]
        harness.appState.activeSessionId = active.id
        harness.appState.handleStreamEvent(.messageDelta(sessionId: active.id, text: "Done during interrupt."))
        XCTAssertEqual(harness.appState.turnState, .running)

        let submission = Task { @MainActor in
            await harness.appState.submitComposer(text: "Next question")
        }
        await interruptGate.waitUntilSuspended()

        harness.appState.handleStreamEvent(.messageComplete(
            sessionId: active.id,
            messageId: "m-done-2",
            content: "Done during interrupt.",
            reasoning: nil
        ))
        XCTAssertEqual(harness.appState.turnState, .idle)

        interruptGate.resume()
        let submitted = await submission.value
        XCTAssertTrue(submitted)
        XCTAssertEqual(sentTexts, ["Next question"])
        let assistantIdx = harness.appState.messages.firstIndex { $0.role == .assistant && $0.content == "Done during interrupt." }
        let userIdx = harness.appState.messages.firstIndex { $0.role == .user && $0.content == "Next question" }
        XCTAssertNotNil(assistantIdx, "completed answer arriving during interrupt must be committed")
        XCTAssertNotNil(userIdx)
        if let assistantIdx, let userIdx {
            XCTAssertLessThan(assistantIdx, userIdx)
        }
    }

    func testAmbiguousFallbackSubmissionDoesNotTreatEarlierRunningTurnAsAcceptance() async {
        XCTAssertEqual(
            AppState.classifyAmbiguousSubmission(registryLiveness: .committedBusy, transcript: .indeterminate, joinsRunningTurn: false),
            .acceptedRunning
        )
        XCTAssertEqual(
            AppState.classifyAmbiguousSubmission(registryLiveness: .committedBusy, transcript: .absent, joinsRunningTurn: true),
            .unresolved
        )
        XCTAssertEqual(
            AppState.classifyAmbiguousSubmission(registryLiveness: .committedBusy, transcript: .indeterminate, joinsRunningTurn: true),
            .unresolved
        )
        XCTAssertEqual(
            AppState.classifyAmbiguousSubmission(registryLiveness: .committedBusy, transcript: .present, joinsRunningTurn: true),
            .acceptedRunning
        )

        let active = session("stored-a")
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                openSession: { _, _, _ in
                    SessionResumeResult(
                        sessionId: active.id,
                        messages: [ChatMessage(id: "u-old", role: .user, content: "Earlier prompt", timestamp: "1")],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(true)])
                    )
                },
                persistedTranscript: { _, _, _ in
                    .payload([
                        "messages": [
                            [
                                "id": "u-old",
                                "role": "user",
                                "content": "Earlier prompt",
                                "timestamp": "1"
                            ]
                        ],
                        "pagination": [
                            "limit": 120,
                            "offset": 0,
                            "order": "latest",
                            "returned": 1
                        ]
                    ])
                },
                sendPrompt: { _, _, _ in
                    throw HermesError.timeout("prompt.submit")
                },
                probeActiveSessions: { _ in
                    [LiveSessionStatus(runtimeSessionId: active.id, storedSessionId: active.id, status: "working")]
                },
                redirect: { _, _, _ in
                    throw RpcError(code: 4001, message: "unsupported_control", reason: "unsupported_control")
                },
                interrupt: { _, _ in
                    throw RpcError(code: 4001, message: "unsupported_control", reason: "unsupported_control")
                },
                setBusyInputMode: { _, _ in }
            )
        )
        installComposerClient(in: harness)
        let changedMode = await harness.appState.setBusyInputMode(.interrupt)
        XCTAssertTrue(changedMode)
        harness.appState.sessions = [active]
        harness.appState.activeSessionId = active.id
        harness.appState.messages = [ChatMessage(id: "u-old", role: .user, content: "Earlier prompt", timestamp: "1")]
        harness.appState.shownChat.durablePersistedRowIDs = ["u-old"]
        harness.appState.handleStreamEvent(.sessionBusy(sessionId: active.id, busy: true))

        let submitted = await harness.appState.submitComposer(text: "Replacement prompt")

        XCTAssertFalse(submitted, "original running turn alone must not confirm an ambiguous replacement")
        XCTAssertNotNil(harness.appState.errorMessage)
    }

    /// Since #1154 a busy attachment goes as Queue; the one the app still
    /// refuses before sending anything is on a Hermes already known to
    /// refuse Queue. Nothing went, so the pending restoration stays.
    func testRejectedBusyAttachmentPreservesPendingRestoration() async throws {
        let harness = makeHarness()
        let active = session("stored-a")
        let request = publishRestoration(in: harness, session: active)
        let client = try await installQueueRefusingComposerClient(in: harness)
        XCTAssertTrue(client.refusesQueuedPrompts)
        XCTAssertEqual(harness.appState.chatResumeRestorationRequest, request)
        harness.appState.handleStreamEvent(.sessionBusy(sessionId: active.id, busy: true))
        let attachment = Attachment(
            id: "notes",
            name: "notes.txt",
            uri: "file:///tmp/notes.txt",
            mimeType: "text/plain",
            kind: .document
        )

        let submitted = await harness.appState.submitComposer(
            text: "Not accepted yet",
            attachments: [attachment]
        )

        XCTAssertFalse(submitted)
        XCTAssertEqual(harness.appState.errorMessage, HermesClient.QueueUnsupportedError.attachmentsMessage)
        XCTAssertEqual(harness.appState.chatResumeRestorationRequest, request)
        XCTAssertTrue(harness.coordinator.isCurrent(generation: request.generation))
        client.disconnect()
    }

    /// A busy attachment Hermes takes as Queue (#1154) is a send like any
    /// other: its bubble scrolls to the latest, so the restoration goes.
    func testAcceptedBusyAttachmentInvalidatesRestorationBeforeQueueRPCResumes() async {
        let rpcGate = ControlledSuspension()
        var operations = ChatResumeLifecycleOperations()
        operations.uploadAttachment = { _, _, _ in nil }
        operations.sendQueuedPrompt = { _, _, _ in
            await rpcGate.suspend()
            return .queued
        }
        let harness = makeHarness(lifecycleOperations: operations)
        let active = session("stored-a")
        let request = publishRestoration(in: harness, session: active)
        installComposerClient(in: harness)
        harness.appState.handleStreamEvent(.sessionBusy(sessionId: active.id, busy: true))
        let attachment = Attachment(
            id: "notes",
            name: "notes.txt",
            uri: "file:///tmp/notes.txt",
            mimeType: "text/plain",
            kind: .document
        )

        let submission = Task { @MainActor in
            await harness.appState.submitComposer(text: "With notes", attachments: [attachment])
        }
        await rpcGate.waitUntilSuspended()

        assertRestorationCancelled(request, in: harness)
        rpcGate.resume()
        let submitted = await submission.value
        XCTAssertTrue(submitted)
    }

    private func assertProfileSwitchCancelsStaleReconnectMint(
        outcome: StaleReconnectMintOutcome,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let staleMintGate = ControlledSuspension()
        let scheduler = ControlledReconnectScheduler()
        let defaultSession = session("default-session")
        let workSession = session("work-session", profile: "work")
        let defaultKey = ChatScrollSessionKey(
            profile: "default",
            sessionID: defaultSession.id
        )
        let workKey = ChatScrollSessionKey(profile: "work", sessionID: workSession.id)
        let capturedDefaultViewport = ChatScrollSnapshot(
            anchorMessageID: "default-anchor",
            followsLatest: false
        )
        let workMessages = [
            ChatMessage(id: "work-message", role: .assistant, content: "Work", timestamp: "2")
        ]
        var mintCount = 0
        var connectedProfiles: [String] = []
        var catalogProfiles: [String] = []
        var openedProfiles: [String] = []
        let harness = makeHarness(
            reconnectScheduler: scheduler.schedule(after:operation:),
            lifecycleOperations: ChatResumeLifecycleOperations(
                connectClient: { client in
                    connectedProfiles.append(client.profile ?? "default")
                },
                loadCatalog: { client, _ in
                    let profile = client.profile ?? "default"
                    catalogProfiles.append(profile)
                    return profile == "work" ? [workSession] : [defaultSession]
                },
                mintTicket: { _ in
                    mintCount += 1
                    if mintCount == 1 {
                        await staleMintGate.suspend()
                        switch outcome {
                        case .success:
                            return "stale-ticket"
                        case .signInRequired:
                            throw DashboardTicketBridgeError.signInRequired
                        }
                    }
                    return "profile-ticket"
                },
                openSession: { client, sessionID, _ in
                    let profile = client.profile ?? "default"
                    openedProfiles.append(profile)
                    return SessionResumeResult(
                        sessionId: sessionID,
                        messages: profile == "work" ? workMessages : [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in },
                loadProfiles: {},
                loadBusyInputMode: { _ in },
                loadProfileDisplayPreferences: {},
                loadSlashCommands: {}
            )
        )
        let savedConnection = HermesConnection(
            baseUrl: "https://127.0.0.1:1",
            ticket: "saved-ticket"
        )
        let originalClient = HermesClient(connection: savedConnection, profile: "default")
        harness.coordinator.rememberSession(.dashboard(profile: "default", sessionID: defaultSession.id), for: "default")
        harness.coordinator.rememberSession(.dashboard(profile: "work", sessionID: workSession.id), for: "work")
        harness.appState.connection = savedConnection
        harness.appState.client = originalClient
        harness.appState.isConnected = true
        harness.appState.showLogin = false
        harness.appState.errorMessage = nil
        harness.appState.sessions = [defaultSession]
        harness.appState.activeSessionId = defaultSession.id
        harness.appState.messages = [
            ChatMessage(
                id: "default-message",
                role: .assistant,
                content: "Default",
                timestamp: "1"
            )
        ]
        harness.appState.installChatViewportSnapshotProvider(id: UUID()) {
            ChatRenderedViewportSnapshot(
                sessionKey: defaultKey,
                snapshot: capturedDefaultViewport
            )
        }

        let staleReconnect = Task { @MainActor in
            await harness.appState.reconnectForRetry(purpose: .automaticReturn)
        }
        await staleMintGate.waitUntilSuspended()
        XCTAssertTrue(harness.appState.isConnecting, file: file, line: line)
        XCTAssertEqual(harness.appState.turnState, .reconnecting, file: file, line: line)

        await harness.appState.switchProfile(to: "work")

        let transitionGeneration = harness.appState.chatViewportTransitionGeneration
        let switchedConnection = harness.appState.connection
        let switchedClient = harness.appState.client
        XCTAssertEqual(harness.appState.activeProfile, "work", file: file, line: line)
        XCTAssertEqual(switchedConnection?.ticket, "profile-ticket", file: file, line: line)
        XCTAssertEqual(switchedClient?.profile, "work", file: file, line: line)
        XCTAssertEqual(harness.appState.activeSessionId, workSession.id, file: file, line: line)
        XCTAssertEqual(harness.appState.messages, workMessages, file: file, line: line)
        XCTAssertTrue(harness.appState.isConnected, file: file, line: line)
        XCTAssertFalse(harness.appState.isConnecting, file: file, line: line)
        XCTAssertEqual(harness.appState.turnState, .idle, file: file, line: line)
        XCTAssertTrue(harness.appState.composerIsEnabled, file: file, line: line)
        XCTAssertFalse(harness.appState.showLogin, file: file, line: line)
        XCTAssertNil(harness.appState.errorMessage, file: file, line: line)
        XCTAssertEqual(harness.store.snapshot(for: defaultKey), capturedDefaultViewport, file: file, line: line)

        harness.appState.recordChatViewport(.latest, for: workKey)
        harness.appState.flushChatResumeViewport()
        XCTAssertNil(harness.store.snapshot(for: workKey), file: file, line: line)

        staleMintGate.resume()
        await staleReconnect.value

        XCTAssertEqual(mintCount, 2, file: file, line: line)
        XCTAssertEqual(connectedProfiles, ["work"], file: file, line: line)
        XCTAssertEqual(catalogProfiles, ["work"], file: file, line: line)
        XCTAssertEqual(openedProfiles, ["work"], file: file, line: line)
        XCTAssertEqual(harness.appState.activeProfile, "work", file: file, line: line)
        XCTAssertEqual(harness.appState.connection, switchedConnection, file: file, line: line)
        XCTAssertTrue(harness.appState.client === switchedClient, file: file, line: line)
        XCTAssertEqual(harness.appState.activeSessionId, workSession.id, file: file, line: line)
        XCTAssertEqual(harness.appState.messages, workMessages, file: file, line: line)
        XCTAssertTrue(harness.appState.isConnected, file: file, line: line)
        XCTAssertFalse(harness.appState.isConnecting, file: file, line: line)
        XCTAssertEqual(harness.appState.turnState, .idle, file: file, line: line)
        XCTAssertTrue(harness.appState.composerIsEnabled, file: file, line: line)
        XCTAssertFalse(harness.appState.showLogin, file: file, line: line)
        XCTAssertNil(harness.appState.errorMessage, file: file, line: line)
        XCTAssertNil(harness.appState.chatResumeRestorationRequest, file: file, line: line)
        XCTAssertEqual(harness.appState.chatViewportTransitionGeneration, transitionGeneration, file: file, line: line)
        XCTAssertEqual(harness.store.snapshot(for: defaultKey), capturedDefaultViewport, file: file, line: line)
        XCTAssertNil(harness.store.snapshot(for: workKey), file: file, line: line)
        XCTAssertEqual(scheduler.scheduledCount, 0, file: file, line: line)

        harness.appState.chatViewportLayoutDidSettle(
            sessionKey: workKey,
            transitionGeneration: transitionGeneration,
            transcriptRevision: harness.appState.chatTranscriptRevision,
            renderRevision: 1,
            receivedScopedPreference: true
        )
        harness.appState.recordChatViewport(.latest, for: workKey)
        harness.appState.flushChatResumeViewport()
        XCTAssertEqual(harness.store.snapshot(for: workKey), .latest, file: file, line: line)
    }

    /// Integration coverage for the production merge call shape: the
    /// reconciliation path merges the resume result through
    /// [resolvedId, requestedId]. Both aliases resolving to one logical
    /// cached snapshot must enrich each gateway row exactly once with the
    /// freshest metadata - never stale duplicated candidates.
    func testReconciliationMergeDeduplicatesRequestedAndResolvedAliases() async {
        let cacheSuite = "conduit.tests.alias-dedup-reconciliation-" + UUID().uuidString
        guard let cacheDefaults = UserDefaults(suiteName: cacheSuite) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        let clock = DeterministicClock()
        let cache = SessionPresentationCache(defaults: cacheDefaults, now: { clock.currentValue() })
        defer {
            cache.clear()
            cacheDefaults.removePersistentDomain(forName: cacheSuite)
        }
        let harness = makeHarness(sessionPresentationCache: cache)

        // An older generation saved long ago under the REQUESTED id...
        let staleGeneration = (1...5).map { index in
            ChatMessage(
                id: "gen-row-" + String(index),
                role: .assistant,
                content: "Reconciled digest " + String(index),
                timestamp: "stale-" + String(index)
            )
        }
        cache.save(staleGeneration, profile: "default", sessionIDs: ["stored-a"])
        clock.advance()
        // ...and the live writes kept the RESOLVED id current.
        let freshGeneration = (1...5).map { index in
            ChatMessage(
                id: "gen-row-" + String(index),
                role: .assistant,
                content: "Reconciled digest " + String(index),
                timestamp: "fresh-" + String(index)
            )
        }
        cache.save(freshGeneration, profile: "default", sessionIDs: ["runtime-a"])

        // Publish a reconciliation whose requested session is stored-a; the
        // gateway then resumes it under the resolved runtime id.
        let active = session("stored-a")
        harness.appState.sessions = [active]
        harness.appState.activeSessionId = active.id
        _ = publishRestoration(in: harness, session: active)

        let resumeResult = SessionResumeResult(
            sessionId: "runtime-a",
            messages: (1...5).map { index in
                ChatMessage(id: "gw-" + String(index), role: .assistant, content: "Reconciled digest " + String(index), timestamp: "")
            },
            snapshot: SessionRuntimeSnapshot(object: [:])
        )

        XCTAssertTrue(harness.appState.applyChatResume(resumeResult))

        XCTAssertEqual(
            harness.appState.messages.map { $0.timestamp },
            ["fresh-1", "fresh-2", "fresh-3", "fresh-4", "fresh-5"]
        )
    }

    // MARK: - Composer user-edit ownership

    /// The reported race: while an automatic-return reconnect is suspended
    /// mid-flight, the user starts typing into the visible conversation. The
    /// composer edit must strip the reconnect's session-selection authority:
    /// the transport recovery continues, but as `.preserveCurrent`, resuming
    /// the visible session instead of the resume policy's saved (older) one.
    func testComposerUserEditDuringSuspendedReconnectPreservesVisibleSession() async {
        await assertComposerEditStopsAutomaticSessionSelection(
            behavior: .continueWhereLeftOff,
            userEditsDuringReconnect: true
        )
    }

    func testComposerUserEditDuringSuspendedLatestActivityReconnectPreservesVisibleSession() async {
        await assertComposerEditStopsAutomaticSessionSelection(
            behavior: .latestActivity,
            userEditsDuringReconnect: true
        )
    }

    /// Control for the race above: with no composer interaction, the same
    /// foreground fallback must still restore according to the configured
    /// resume behavior — Continue Where I Left Off restores the saved older
    /// session, and Jump to Latest Activity restores the newest catalog row.
    func testSuspendedReconnectWithoutComposerInteractionStillRestoresSavedSession() async {
        await assertComposerEditStopsAutomaticSessionSelection(
            behavior: .continueWhereLeftOff,
            userEditsDuringReconnect: false
        )
    }

    func testSuspendedLatestActivityReconnectWithoutComposerInteractionStillRestoresNewest() async {
        await assertComposerEditStopsAutomaticSessionSelection(
            behavior: .latestActivity,
            userEditsDuringReconnect: false
        )
    }

    /// A queued automatic-return retry must not survive a composer edit: the
    /// armed timer re-reads its purpose when it fires, and the cancellation
    /// demotes the queue to `.preserveCurrent`.
    func testComposerUserEditDemotesArmedAutomaticReturnReconnect() async {
        let scheduler = ControlledReconnectScheduler()
        let spy = ReconnectExecutionSpy()
        let harness = makeHarness(
            reconnectScheduler: scheduler.schedule(after:operation:),
            reconnectExecutor: { purpose in
                spy.purposes.append(purpose)
            }
        )
        installComposerClient(in: harness)

        harness.appState.scheduleReconnect(purpose: .automaticReturn)
        XCTAssertEqual(scheduler.scheduledCount, 1)

        harness.appState.noteComposerUserEdit()
        await scheduler.runAll()

        XCTAssertEqual(
            spy.purposes, [.preserveCurrent],
            "The armed automatic retry must fire as .preserveCurrent after a composer edit"
        )
    }

    /// Per-keystroke calls must be free in steady state: the composer fires
    /// this signal on every genuine edit, and with nothing automatic
    /// outstanding it may not publish any state (the restoration request and
    /// recovery sequence are @Published-adjacent view inputs).
    func testComposerUserEditWithoutOutstandingAutomaticWorkPublishesNothing() async {
        let harness = makeHarness()
        installComposerClient(in: harness)
        let visible = session("stored-a")
        harness.appState.sessions = [visible]
        harness.appState.activeSessionId = visible.id
        var publishedCount = 0
        let observer = harness.appState.objectWillChange.sink { _ in
            publishedCount += 1
        }
        defer { observer.cancel() }

        harness.appState.noteComposerUserEdit()
        harness.appState.noteComposerUserEdit()

        XCTAssertEqual(publishedCount, 0)
        XCTAssertEqual(harness.recoverySequence.currentPurpose, .preserveCurrent)
        XCTAssertNil(harness.appState.chatResumeRestorationRequest)
    }

    /// The first edit in an outstanding window cancels once; later edits in
    /// the same automatic-work generation are latched no-ops. Otherwise every
    /// keystroke of the reported scenario (typing while the foreground
    /// health check hangs) would re-write the @Published restoration request
    /// and re-render ChatView. The reconnect here is parked for the whole
    /// window, so the composer edit is the only state changer.
    func testComposerUserEditLatchesUntilNextAutomaticWorkGeneration() async {
        let mintGate = ControlledSuspension()
        let visible = session("stored-a")
        let savedOlder = session("stored-b")
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                connectClient: { _ in },
                loadCatalog: { _, _ in [savedOlder, visible] },
                mintTicket: { _ in
                    await mintGate.suspend()
                    return "fresh-ticket"
                },
                openSession: { _, sessionID, _ in
                    SessionResumeResult(
                        sessionId: sessionID,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in },
                loadProfiles: {},
                loadBusyInputMode: { _ in },
                loadProfileDisplayPreferences: {},
                loadSlashCommands: {}
            )
        )
        harness.coordinator.rememberSession(.dashboard(profile: "default", sessionID: savedOlder.id), for: "default")
        let savedConnection = HermesConnection(
            baseUrl: "https://127.0.0.1:1",
            ticket: "saved-ticket"
        )
        harness.appState.connection = savedConnection
        harness.appState.client = HermesClient(connection: savedConnection, profile: "default")
        harness.appState.sessions = [savedOlder, visible]
        harness.appState.activeSessionId = visible.id

        let reconnect = Task { @MainActor in
            await harness.appState.reconnectForRetry(purpose: .automaticReturn)
        }
        await mintGate.waitUntilSuspended()

        var publishedCount = 0
        let observer = harness.appState.objectWillChange.sink { _ in
            publishedCount += 1
        }
        defer { observer.cancel() }

        let cancellationsBefore = harness.appState.composerEditCancellationCount
        harness.appState.noteComposerUserEdit()
        // The first edit cancels the automatic return. Here that publishes
        // nothing (the restoration request is already nil, and cancelling a
        // nil request deliberately doesn't republish), so the latch is
        // checked by its own cancellation count, not by publishes.
        XCTAssertEqual(
            harness.appState.composerEditCancellationCount, cancellationsBefore + 1,
            "The first edit cancels this generation's automatic return"
        )
        XCTAssertEqual(harness.recoverySequence.currentPurpose, .preserveCurrent)
        XCTAssertEqual(publishedCount, 0, "Cancelling an already-nil restoration request must not republish")

        harness.appState.noteComposerUserEdit()
        harness.appState.noteComposerUserEdit()

        XCTAssertEqual(
            harness.appState.composerEditCancellationCount, cancellationsBefore + 1,
            "Exactly one cancellation may land per automatic-work generation"
        )
        XCTAssertEqual(publishedCount, 0, "Later edits in the window publish nothing")

        mintGate.resume()
        await reconnect.value
    }

    /// The published-restoration-request guard arm: an edit while a
    /// restoration request awaits consumption must cancel it.
    func testComposerUserEditCancelsPublishedRestorationRequest() async {
        let harness = makeHarness()
        installComposerClient(in: harness)
        let request = publishRestoration(in: harness)

        harness.appState.noteComposerUserEdit()

        assertRestorationCancelled(request, in: harness)
        XCTAssertEqual(harness.recoverySequence.currentPurpose, .preserveCurrent)
    }

    /// The in-flight sync leg: an edit while an `.automaticReturn` sync is
    /// suspended on its catalog fetch must stop it from selecting a session
    /// — every post-fetch checkpoint is token-guarded, so the sync settles
    /// without resuming anything.
    func testComposerUserEditDuringInFlightAutomaticReturnSyncDoesNotSelectSession() async {
        let catalogGate = ControlledSuspension()
        let visible = session("stored-a")
        let savedOlder = session("stored-b")
        var openedSessionIDs: [String] = []
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in
                    await catalogGate.suspend()
                    return [savedOlder, visible]
                },
                openSession: { _, sessionID, _ in
                    openedSessionIDs.append(sessionID)
                    return SessionResumeResult(
                        sessionId: sessionID,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        harness.coordinator.rememberSession(.dashboard(profile: "default", sessionID: savedOlder.id), for: "default")
        installComposerClient(in: harness)
        harness.appState.sessions = [savedOlder, visible]
        harness.appState.activeSessionId = visible.id
        let automaticWork = harness.appState.beginAutomaticChatResumeWork()

        let sync = Task { @MainActor in
            await harness.appState.syncSession(
                purpose: .automaticReturn,
                using: nil,
                automaticWorkToken: automaticWork
            )
        }
        await catalogGate.waitUntilSuspended()

        harness.appState.noteComposerUserEdit()

        catalogGate.resume()
        await sync.value

        XCTAssertEqual(
            harness.appState.activeSessionId, visible.id,
            "The invalidated sync must not select the saved session"
        )
        XCTAssertEqual(openedSessionIDs, [], "No session may be resumed after the edit")
        XCTAssertEqual(harness.appState.turnState, .idle)
        XCTAssertEqual(harness.recoverySequence.currentPurpose, .preserveCurrent)
    }

    func testChatResumeRecoverySequenceTransitionsAndResets() {
        let sequence = ChatResumeRecoverySequence()
        XCTAssertEqual(sequence.currentPurpose, ChatResumeSyncPurpose.preserveCurrent)

        sequence.register(.automaticReturn)
        XCTAssertEqual(sequence.currentPurpose, ChatResumeSyncPurpose.automaticReturn)

        // Mid-sequence preserveCurrent request retains automaticReturn for retry
        let registered = sequence.register(.preserveCurrent)
        XCTAssertEqual(registered, ChatResumeSyncPurpose.automaticReturn)
        XCTAssertEqual(sequence.currentPurpose, ChatResumeSyncPurpose.automaticReturn)

        let decision1 = sequence.planReconnect(requestedPurpose: .preserveCurrent)
        XCTAssertEqual(decision1, .schedule(.automaticReturn))
        XCTAssertEqual(sequence.queuedReconnectPurpose, ChatResumeSyncPurpose.automaticReturn)

        // preserveTransportAfterAutomaticIntentCancellation downgrades to preserveCurrent
        sequence.preserveTransportAfterAutomaticIntentCancellation()
        XCTAssertEqual(sequence.currentPurpose, ChatResumeSyncPurpose.preserveCurrent)
        XCTAssertEqual(sequence.queuedReconnectPurpose, ChatResumeSyncPurpose.preserveCurrent)

        // Re-register automaticReturn then complete resets both to preserveCurrent/nil
        sequence.register(.automaticReturn)
        sequence.complete()
        XCTAssertEqual(sequence.currentPurpose, ChatResumeSyncPurpose.preserveCurrent)
        XCTAssertNil(sequence.queuedReconnectPurpose)
    }

    func testFailedAutomaticReturnSessionCreationDoesNotStickyCorruptSubsequentPreserveCurrent() async {
        let scheduler = ControlledReconnectScheduler()
        let visible = session("visible-session")
        let newest = session("newest-session")
        var openedSessionIDs: [String] = []
        var catalogLoads = 0

        let harness = makeHarness(
            reconnectScheduler: scheduler.schedule(after:operation:),
            lifecycleOperations: ChatResumeLifecycleOperations(
                connectClient: { _ in },
                loadCatalog: { _, _ in
                    catalogLoads += 1
                    if catalogLoads == 1 {
                        return []
                    } else {
                        return [newest, visible]
                    }
                },
                openSession: { _, sessionID, _ in
                    openedSessionIDs.append(sessionID)
                    return SessionResumeResult(
                        sessionId: sessionID,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in }
            )
        )

        installComposerClient(in: harness)
        harness.appState.sessions = [visible]
        harness.appState.activeSessionId = visible.id

        // 1. Trigger an automatic return sync which fails during createSession
        let automaticWork = harness.appState.beginAutomaticChatResumeWork()
        await harness.appState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: automaticWork
        )

        XCTAssertTrue(
            harness.appState.errorMessage?.hasPrefix("Failed to create session:") == true,
            "The create path should run and fail on the unconnected test client"
        )
        XCTAssertEqual(harness.appState.activeSessionId, visible.id)
        XCTAssertEqual(harness.recoverySequence.currentPurpose, ChatResumeSyncPurpose.preserveCurrent)

        // 2. Subsequent sync triggers with .preserveCurrent (e.g. foreground recovery)
        await harness.appState.syncSession(
            purpose: .preserveCurrent,
            using: nil,
            automaticWorkToken: nil
        )

        // 3. Verify .preserveCurrent is strictly honored and visible session is preserved
        XCTAssertEqual(harness.appState.activeSessionId, visible.id)
        XCTAssertEqual(openedSessionIDs, [visible.id])
        XCTAssertEqual(harness.recoverySequence.currentPurpose, ChatResumeSyncPurpose.preserveCurrent)
    }

    private func assertComposerEditStopsAutomaticSessionSelection(
        behavior: ChatResumeBehavior,
        userEditsDuringReconnect: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let mintGate = ControlledSuspension()
        let visible = session("stored-a")
        // The session the resume policy would pick for an automatic return:
        // the saved Continue-Where-I-Left-Off pointer, or the newest catalog
        // chat row for Jump to Latest Activity. Either way it is NOT the
        // session the user is currently editing.
        let automaticReturnTarget = session("stored-b")
        var openedSessionIDs: [String] = []
        let harness = makeHarness(
            behavior: behavior,
            lifecycleOperations: ChatResumeLifecycleOperations(
                connectClient: { _ in },
                loadCatalog: { _, _ in [automaticReturnTarget, visible] },
                mintTicket: { _ in
                    await mintGate.suspend()
                    return "fresh-ticket"
                },
                openSession: { _, sessionID, _ in
                    openedSessionIDs.append(sessionID)
                    return SessionResumeResult(
                        sessionId: sessionID,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in },
                loadProfiles: {},
                loadBusyInputMode: { _ in },
                loadProfileDisplayPreferences: {},
                loadSlashCommands: {}
            )
        )
        harness.coordinator.rememberSession(.dashboard(profile: "default", sessionID: automaticReturnTarget.id), for: "default")
        let savedConnection = HermesConnection(
            baseUrl: "https://127.0.0.1:1",
            ticket: "saved-ticket"
        )
        harness.appState.connection = savedConnection
        harness.appState.client = HermesClient(connection: savedConnection, profile: "default")
        harness.appState.sessions = [automaticReturnTarget, visible]
        harness.appState.activeSessionId = visible.id

        // The foreground fallback path: transport was judged unhealthy and
        // the automatic-return reconnect is now suspended at its ticket
        // mint — the controllable async boundary.
        let reconnect = Task { @MainActor in
            await harness.appState.reconnectForRetry(purpose: .automaticReturn)
        }
        await mintGate.waitUntilSuspended()
        XCTAssertEqual(harness.appState.turnState, .reconnecting, file: file, line: line)

        if userEditsDuringReconnect {
            harness.appState.noteComposerUserEdit()
        }

        mintGate.resume()
        await reconnect.value

        let expectedSession = userEditsDuringReconnect ? visible : automaticReturnTarget
        XCTAssertEqual(
            harness.appState.activeSessionId, expectedSession.id,
            file: file, line: line
        )
        XCTAssertEqual(openedSessionIDs, [expectedSession.id], file: file, line: line)
        if userEditsDuringReconnect {
            XCTAssertEqual(
                harness.recoverySequence.currentPurpose, .preserveCurrent,
                "The in-flight reconnect must hand off to .preserveCurrent after a composer edit",
                file: file, line: line
            )
        }
        XCTAssertTrue(harness.appState.isConnected, file: file, line: line)
        XCTAssertFalse(harness.appState.isConnecting, file: file, line: line)
        XCTAssertEqual(harness.appState.turnState, .idle, file: file, line: line)
    }

    // MARK: - Cold-launch owed post-connect bootstrap

    /// Cold launch behind Face ID: `connect(with:)` completes the socket
    /// handshake while the scene is `.inactive`, so the first
    /// `transportContinuation` checkpoint after `connectChatResumeClient`
    /// returns nil and connect returns with its post-connect bootstrap owed —
    /// no catalog, no profiles, turnState stuck at `.synchronizing`.
    ///
    /// The owed marker pins the exact HermesClient instance `connect()` built
    /// through its private client factory, and `.active`'s retained branch
    /// gates on that same instance's `client.isConnected`, so a no-op
    /// `connectClient` seam can never satisfy it: the seam parks on the scene
    /// transition, then completes the handshake over a fake transport
    /// installed through the `makeTransport` seam, so the connect-path client
    /// `connect()` built is the one that reads as connected. Returns once the
    /// connect task has returned with the scene still inactive; the caller
    /// owns the activation and its assertions.
    private func startConnectInterruptedBySceneDeactivation(
        behavior: ChatResumeBehavior = .continueWhereLeftOff,
        deactivatingBeforeHandshake: Bool = true,
        configure: (OwedBootstrapCounters) -> Void = { _ in },
        onHarness: (AppState) -> Void = { _ in }
    ) async -> OwedBootstrapColdLaunchFixture {
        let scheduler = ControlledReconnectScheduler()
        let connectGate = ControlledSuspension()
        let saved = session("stored-saved")
        let counters = OwedBootstrapCounters()
        configure(counters)
        let transport = ClarifyFakeTransport()
        let socket = ClarifyFakeSocket()
        transport.nextSocket = { socket }
        let harness = makeHarness(
            behavior: behavior,
            reconnectScheduler: scheduler.schedule(after:operation:),
            lifecycleOperations: ChatResumeLifecycleOperations(
                connectClient: { client in
                    await connectGate.suspend()
                    // Opened before the client asks: the fake transport
                    // delivers the open as soon as the socket is made.
                    transport.open(socket)
                    try await client.connect()
                },
                loadCatalog: { _, _ in
                    counters.catalogLoads += 1
                    if !counters.catalogLoadHooks.isEmpty {
                        let hook = counters.catalogLoadHooks.removeFirst()
                        try hook()
                    }
                    return counters.leadingCatalogRows + [saved]
                },
                openSession: { _, sessionID, _ in
                    counters.openedSessionIDs.append(sessionID)
                    return SessionResumeResult(
                        sessionId: sessionID,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                persistedTranscript: { _, _, _ in
                    return .payload([
                        "messages": [
                            [
                                "id": "100",
                                "role": "user",
                                "content": "Earlier question",
                                "timestamp": "1"
                            ],
                            [
                                "id": "101",
                                "role": "assistant",
                                "content": "Earlier answer",
                                "timestamp": "2"
                            ]
                        ],
                        "pagination": [
                            "limit": 120,
                            "offset": 0,
                            "order": "latest",
                            "returned": 2
                        ]
                    ])
                },
                refreshContext: { _, _ in },
                pendingApprovals: { _, _ in [] },
                verifyTransportHealth: { _ in },
                probeActiveSessions: { _ in
                    counters.probes += 1
                    return (counters.leadingCatalogRows + [saved]).map {
                        LiveSessionStatus(
                            runtimeSessionId: $0.id,
                            storedSessionId: $0.id,
                            status: "idle"
                        )
                    }
                },
                loadProfiles: { counters.profileLoads += 1 },
                loadBusyInputMode: { _ in },
                loadProfileDisplayPreferences: {},
                loadSlashCommands: {},
                loadBotRoster: {
                    counters.rosterLoads += 1
                    await counters.rosterHook?()
                },
                botRoster: { _ in BotRosterSnapshot(bots: [], supportsBotProtocol: false) },
                makeTransport: { transport }
            )
        )
        harness.store.setLastSessionID(saved.id, for: "default")
        onHarness(harness.appState)
        let connection = HermesConnection(
            baseUrl: "https://one.example",
            ticket: "ticket"
        )

        let connect = Task { @MainActor in
            await harness.appState.connect(with: connection)
        }
        await connectGate.waitUntilSuspended()
        // The Face ID window: the handshake below completes while the scene is
        // deactivated, which is exactly where the cold-launch bootstrap was
        // abandoned before this fix.
        if deactivatingBeforeHandshake {
            harness.appState.handleScenePhase(.inactive)
        }
        connectGate.resume()
        await connect.value
        addTeardownBlock { harness.appState.client?.disconnect() }

        return OwedBootstrapColdLaunchFixture(
            harness: harness,
            saved: saved,
            counters: counters,
            scheduler: scheduler
        )
    }

    /// #2164: a shortcut run off screen publishes the socket an interrupted
    /// connect left open, as coming on screen does, and sends over it; the
    /// owed bootstrap still waits for the phone.
    func testShortcutSendOffScreenPublishesASocketAnInterruptedConnectLeftOpen() async {
        let fixture = await startConnectInterruptedBySceneDeactivation()
        let appState = fixture.harness.appState
        XCTAssertFalse(appState.isConnected, "the interrupted connect never published its socket")
        appState.quietTransportLiveness = { _ in true }

        let connected = await appState.makeShortcutSendBackend().connect(Date().addingTimeInterval(20))

        XCTAssertTrue(connected)
        XCTAssertTrue(appState.isConnected)
        XCTAssertFalse(appState.isConnecting)
        XCTAssertEqual(fixture.counters.catalogLoads, 0, "the owed bootstrap waits for the phone")
    }

    func testConnectInterruptedBySceneDeactivationRunsOwedBootstrapOnActivation() async {
        let fixture = await startConnectInterruptedBySceneDeactivation()
        let harness = fixture.harness
        let counters = fixture.counters

        // Precondition: connect completed its handshake while the scene was
        // inactive and returned at the continuation checkpoint with the
        // bootstrap owed — the catalog was never loaded and the turn is
        // left synchronizing.
        XCTAssertEqual(counters.catalogLoads, 0)
        XCTAssertTrue(harness.appState.sessions.isEmpty)
        XCTAssertEqual(harness.appState.turnState, .synchronizing)

        if let activation = harness.appState.handleScenePhase(.active) {
            await activation.value
        }

        // The owed branch replaced the observational foreground refresh: no
        // runtime probe, but the full post-connect bootstrap exactly once.
        XCTAssertEqual(counters.probes, 0, "An owed bootstrap must not fall through to the observational probe")
        XCTAssertEqual(counters.catalogLoads, 1, "The owed sync must load the catalog exactly once")
        XCTAssertGreaterThanOrEqual(counters.profileLoads, 1, "Profiles must load on the owed bootstrap")
        XCTAssertGreaterThanOrEqual(counters.rosterLoads, 1, "The Bot Mode roster reload must run on the owed bootstrap")
        XCTAssertEqual(harness.appState.sessions.map(\.id), [fixture.saved.id])
        XCTAssertEqual(
            counters.openedSessionIDs, [fixture.saved.id],
            "The stored session must be resumed exactly once"
        )
        XCTAssertEqual(harness.appState.activeSessionId, fixture.saved.id)
        XCTAssertEqual(harness.appState.turnState, .idle)
        XCTAssertTrue(harness.appState.isConnected)
        XCTAssertFalse(harness.appState.isConnecting)
        XCTAssertEqual(fixture.scheduler.scheduledCount, 0, "A completed owed sync must not schedule a reconnect")
        XCTAssertFalse(
            harness.appState.activeChatScrollSessionIdentity.isReconciling,
            "No reconciliation may remain open after the owed bootstrap"
        )
    }

    /// The owed bootstrap reads its bots beside its sync, as a connect does:
    /// with bots kept from last time, the saved chat goes out while the
    /// roster is still on its way.
    func testOwedBootstrapResumesTheSavedChatBeforeItsBotsLand() async {
        let rosterGate = ControlledSuspension()
        let fixture = await startConnectInterruptedBySceneDeactivation(
            onHarness: { appState in
                appState.botRoster = [self.rosterBot("atlas", canonicalID: "stored-atlas")]
                appState.sessions = [self.session("stored-saved")]
            }
        )
        let counters = fixture.counters
        XCTAssertEqual(counters.rosterLoads, 0, "the interrupted connect read no bots")
        counters.rosterHook = { await rosterGate.suspend() }

        let activation = fixture.harness.appState.handleScenePhase(.active)
        await rosterGate.waitUntilSuspended()
        await waitUntil { !counters.openedSessionIDs.isEmpty }
        XCTAssertEqual(counters.openedSessionIDs, [fixture.saved.id], "resumed while the bots are still out")
        rosterGate.resume()
        await activation?.value

        XCTAssertEqual(counters.openedSessionIDs, [fixture.saved.id], "and only once")
        XCTAssertEqual(fixture.harness.appState.activeSessionId, fixture.saved.id)
    }

    /// Jump to latest activity's short read goes only through the sync's own
    /// dashboard and client: one a switch has replaced since gets no bridge,
    /// and the read is refused without anything sent. The bridges hold a
    /// session cookie and record every send, so a refusal can only be the
    /// fence's: during the mismatches a send fails at once (a broken fence
    /// fails the test rather than stalling it), and the matching read goes
    /// out and is answered.
    func testTheNewestChatsReadIsNotSentThroughAnotherDashboard() async throws {
        let harness = makeHarness()
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "t")
        let client = HermesClient(connection: connection, profile: "default")
        let refusing = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        let sentThroughRefusing = ConnectCount()
        refusing.bridge.loadWithoutPageForTesting = { _ in
            sentThroughRefusing.value += 1
            throw URLError(.cancelled)
        }
        harness.appState.client = client
        harness.appState.dashboardTicketBridge = refusing.bridge
        let activeDashboard = harness.appState.activeDashboardID
        let otherClient = HermesClient(connection: connection, profile: "default")

        XCTAssertTrue(
            harness.appState.bridgeForSync(dashboardID: activeDashboard, client: client) === refusing.bridge,
            "the sync's own dashboard and client read through its bridge"
        )
        XCTAssertNil(harness.appState.bridgeForSync(dashboardID: UUID(), client: client), "another dashboard")
        XCTAssertNil(harness.appState.bridgeForSync(dashboardID: activeDashboard, client: otherClient), "another client")

        for (dashboardID, readClient) in [(UUID() as UUID?, client), (activeDashboard, otherClient)] {
            do {
                _ = try await harness.appState.newestChatsBeforeList(
                    profile: "default", dashboardID: dashboardID, using: readClient
                )
                XCTFail("a read for another dashboard or client goes nowhere")
            } catch {
                guard case .notReady? = error as? DashboardTicketBridgeError else {
                    return XCTFail("refused as not ready: \(error)")
                }
            }
        }
        XCTAssertEqual(sentThroughRefusing.value, 0, "neither refused read was sent")

        let held = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        defer { held.releaseAll() }
        harness.appState.dashboardTicketBridge = held.bridge
        let read = Task { @MainActor in
            try await harness.appState.newestChatsBeforeList(
                profile: "default", dashboardID: activeDashboard, using: client
            )
        }
        try await held.waitForRequests(1)
        XCTAssertEqual(held.sent.first?.path, "/api/profiles/sessions", "the sync's own read goes out")
        try await held.answer(["sessions": [Any]()])
        let chats = try await read.value
        XCTAssertTrue(chats.isEmpty)
        XCTAssertEqual(held.sent.count, 1)
    }

    /// #99 × #208/#209: a cold launch showing the read-only offline copy
    /// whose connect was interrupted by scene deactivation keeps the copy up
    /// while the bootstrap is owed, then the owed bootstrap selects the
    /// conversation from the resume store (never from the copy) and its
    /// transcript replaces the copy wholesale.
    func testOwedBootstrapReplacesOfflineCopyWithoutUsingItAsEvidence() async throws {
        let dashboard = UUID()
        var revisionAfterPresenting: UInt64 = 0
        let fixture = await startConnectInterruptedBySceneDeactivation(onHarness: { appState in
            appState.offlineChatCacheForTesting.record(
                dashboardID: dashboard,
                profile: "default",
                sessionID: "cached-other",
                title: "Cached",
                messages: [ChatMessage(id: "cached-1", role: .user, content: "Cached", timestamp: "1")],
                sessions: [self.session("cached-other")]
            )
            appState.presentOfflineChatIfAvailable(dashboardID: dashboard)
            revisionAfterPresenting = appState.chatTranscriptRevision
        })
        let harness = fixture.harness
        let counters = fixture.counters

        // Bootstrap owed: the catalog never loaded, so the copy is still the
        // only thing on screen and nothing live was derived from it.
        XCTAssertEqual(counters.catalogLoads, 0)
        XCTAssertNotNil(harness.appState.offlineChatPresentation)
        XCTAssertTrue(harness.appState.messages.isEmpty)
        XCTAssertTrue(harness.appState.sessions.isEmpty)
        XCTAssertEqual(harness.appState.chatTranscriptRevision, revisionAfterPresenting)

        if let activation = harness.appState.handleScenePhase(.active) {
            await activation.value
        }

        XCTAssertEqual(counters.catalogLoads, 1)
        XCTAssertEqual(counters.openedSessionIDs, [fixture.saved.id],
                       "The resume store picks the conversation; the offline copy's last session is not evidence")
        XCTAssertEqual(harness.appState.activeSessionId, fixture.saved.id)
        XCTAssertNil(harness.appState.offlineChatPresentation)
        XCTAssertEqual(harness.appState.messages.map(\.id), ["100", "101"])
        XCTAssertEqual(harness.appState.sessions.map(\.id), [fixture.saved.id])
        XCTAssertEqual(harness.appState.turnState, .idle)
    }

    func testOwedBootstrapIsConsumedOnceThenForegroundStaysObservational() async {
        let fixture = await startConnectInterruptedBySceneDeactivation()
        let harness = fixture.harness
        let counters = fixture.counters

        if let firstActivation = harness.appState.handleScenePhase(.active) {
            await firstActivation.value
        }
        XCTAssertEqual(counters.catalogLoads, 1)
        XCTAssertEqual(counters.openedSessionIDs, [fixture.saved.id])
        XCTAssertEqual(harness.appState.turnState, .idle)
        let profileLoadsAfterOwedBootstrap = counters.profileLoads

        // Second overlay dip: the first activation consumed the owed marker,
        // so this cycle must stay observational — no second catalog sync, no
        // second resume, and the idle turn state must stand.
        harness.appState.handleScenePhase(.inactive)
        if let secondActivation = harness.appState.handleScenePhase(.active) {
            await secondActivation.value
        }

        XCTAssertEqual(
            counters.probes, 1,
            "Without an owed marker the foreground falls back to the observational probe"
        )
        XCTAssertEqual(counters.catalogLoads, 1, "The consumed owed marker must not re-run the catalog sync")
        XCTAssertEqual(
            counters.openedSessionIDs, [fixture.saved.id],
            "An overlay cycle must not resume the session again"
        )
        XCTAssertEqual(
            counters.profileLoads, profileLoadsAfterOwedBootstrap,
            "The observational cycle loads no profiles"
        )
        XCTAssertEqual(harness.appState.turnState, .idle)
        XCTAssertFalse(harness.appState.activeChatScrollSessionIdentity.isReconciling)
    }

    func testOwedBootstrapInvalidatedByComposerEditIsNotReplayedOnNextForeground() async {
        let fixture = await startConnectInterruptedBySceneDeactivation()
        let harness = fixture.harness
        let counters = fixture.counters
        // The user starts typing while the owed catalog sync is in flight:
        // explicit ownership invalidates the automatic return mid-sync.
        counters.catalogLoadHooks = [{ [weak appState = harness.appState] in
            appState?.noteComposerUserEdit()
        }]

        if let firstActivation = harness.appState.handleScenePhase(.active) {
            await firstActivation.value
        }
        XCTAssertTrue(counters.catalogLoadHooks.isEmpty, "The owed sync must have loaded the catalog")
        XCTAssertGreaterThanOrEqual(
            counters.catalogLoads, 2,
            "An overridden automatic return falls back to a .preserveCurrent sync, like connect"
        )
        let openedAfterOwedBootstrap = counters.openedSessionIDs
        let profileLoadsAfterOwedBootstrap = counters.profileLoads

        // The owed sync ran, so the marker is retired even though the user
        // invalidated it: the next foreground must not replay the bootstrap
        // (and with it a fresh `.automaticReturn`).
        harness.appState.handleScenePhase(.inactive)
        if let secondActivation = harness.appState.handleScenePhase(.active) {
            await secondActivation.value
        }

        XCTAssertEqual(
            counters.profileLoads, profileLoadsAfterOwedBootstrap,
            "An invalidated owed bootstrap must not be replayed on the next foreground"
        )
        XCTAssertEqual(
            counters.openedSessionIDs, openedAfterOwedBootstrap,
            "The next foreground must not run a fresh automatic return"
        )
        XCTAssertFalse(harness.appState.activeChatScrollSessionIdentity.isReconciling)
    }

    func testOwedBootstrapSurvivesFailedCatalogLoadAndRetriesOnNextForeground() async {
        let fixture = await startConnectInterruptedBySceneDeactivation()
        let harness = fixture.harness
        let counters = fixture.counters
        counters.catalogLoadHooks = [{ throw ControlledLifecycleError.failed }]

        if let firstActivation = harness.appState.handleScenePhase(.active) {
            await firstActivation.value
        }
        XCTAssertEqual(counters.catalogLoads, 1)
        XCTAssertEqual(harness.appState.turnState, .reconnecting)
        XCTAssertTrue(counters.openedSessionIDs.isEmpty)
        let profileLoadsAfterFailedBootstrap = counters.profileLoads

        // The catalog never loaded, so the bootstrap is still owed: the next
        // healthy foreground runs it again instead of only probing.
        harness.appState.handleScenePhase(.inactive)
        if let secondActivation = harness.appState.handleScenePhase(.active) {
            await secondActivation.value
        }

        XCTAssertEqual(counters.probes, 0, "A still-owed bootstrap must not fall through to the observational probe")
        XCTAssertGreaterThan(
            counters.profileLoads, profileLoadsAfterFailedBootstrap,
            "The retried owed bootstrap must reload profiles"
        )
        XCTAssertEqual(counters.catalogLoads, 2, "The retried owed sync must load the catalog again")
        XCTAssertEqual(counters.openedSessionIDs, [fixture.saved.id])
        XCTAssertEqual(harness.appState.activeSessionId, fixture.saved.id)
        XCTAssertEqual(harness.appState.turnState, .idle)
    }

    func testConnectHandoffBeforeSceneInterruptionOwesPreserveCurrentNotAutomaticReturn() async {
        let newest = session("newest-other")
        let appStateBox = WeakAppStateReference()
        // The connect runs with the scene active until its catalog sync: the
        // user types (explicit ownership of the visible conversation) and
        // then the scene deactivates, so connect returns with the bootstrap
        // still owed.
        //
        // "Latest activity" makes the two purposes pick different rows:
        // `.automaticReturn` jumps to the newest row, while `.preserveCurrent`
        // keeps the conversation connect restored from the saved reference —
        // the one on screen, which the user typed into. Under "continue where
        // I left off" both purposes pick the saved session, so the test could
        // not tell a replayed automatic return from a preserved conversation.
        let fixture = await startConnectInterruptedBySceneDeactivation(
            behavior: .latestActivity,
            deactivatingBeforeHandshake: false
        ) { counters in
            counters.leadingCatalogRows = [newest]
            counters.catalogLoadHooks = [{
                appStateBox.value?.noteComposerUserEdit()
                appStateBox.value?.handleScenePhase(.inactive)
            }]
        } onHarness: { appState in
            appStateBox.value = appState
        }
        let harness = fixture.harness
        let counters = fixture.counters
        XCTAssertTrue(counters.catalogLoadHooks.isEmpty, "The connect's own sync must have reached the catalog")
        XCTAssertTrue(counters.openedSessionIDs.isEmpty)
        XCTAssertEqual(
            harness.appState.activeSessionId, fixture.saved.id,
            "Connect restores the saved conversation as the visible one"
        )

        if let activation = harness.appState.handleScenePhase(.active) {
            await activation.value
        }

        // The owed sync preserves the visible conversation the user typed
        // into instead of replaying the automatic return, which would jump
        // to the newest row.
        XCTAssertFalse(
            counters.openedSessionIDs.contains(newest.id),
            "An owed bootstrap must not replay .automaticReturn after the user took ownership"
        )
        XCTAssertEqual(counters.openedSessionIDs, [fixture.saved.id])
        XCTAssertEqual(harness.appState.activeSessionId, fixture.saved.id)
    }

    func testConnectSyncThatPublishedTheCatalogIsNotReplayedAfterDeactivation() async {
        let newest = session("newest-other")
        let appStateBox = WeakAppStateReference()
        // The user types during the connect's automatic sync, so connect
        // falls back to a .preserveCurrent sync; the scene deactivates while
        // that sync loads the catalog. The sync still completes (a
        // .preserveCurrent sync owns no automatic operation to cancel), but
        // the connect's post-sync checkpoint fails on the inactive scene.
        let fixture = await startConnectInterruptedBySceneDeactivation(
            deactivatingBeforeHandshake: false
        ) { counters in
            counters.leadingCatalogRows = [newest]
            counters.catalogLoadHooks = [
                { appStateBox.value?.noteComposerUserEdit() },
                { appStateBox.value?.handleScenePhase(.inactive) }
            ]
        } onHarness: { appState in
            appStateBox.value = appState
        }
        let harness = fixture.harness
        let counters = fixture.counters
        XCTAssertTrue(counters.catalogLoadHooks.isEmpty)
        XCTAssertEqual(counters.catalogLoads, 2, "The automatic sync and its .preserveCurrent fallback")
        let profileLoadsAfterConnect = counters.profileLoads
        let openedAfterConnect = counters.openedSessionIDs

        if let activation = harness.appState.handleScenePhase(.active) {
            await activation.value
        }

        // The fallback published the catalog, so the bootstrap is done: the
        // activation stays observational instead of repeating the catalog
        // load and session.resume.
        XCTAssertEqual(counters.catalogLoads, 2, "A sync that published the catalog must not be replayed")
        XCTAssertEqual(counters.profileLoads, profileLoadsAfterConnect, "No owed bootstrap may run")
        XCTAssertEqual(counters.openedSessionIDs, openedAfterConnect, "No second session.resume")
    }

    func testOwedPreserveCurrentFallbackRetriesAfterItsCatalogLoadFails() async {
        let fixture = await startConnectInterruptedBySceneDeactivation()
        let harness = fixture.harness
        let counters = fixture.counters
        // The owed automatic sync is overridden by a composer edit, and the
        // .preserveCurrent fallback that follows cannot load the catalog.
        counters.catalogLoadHooks = [
            { [weak appState = harness.appState] in appState?.noteComposerUserEdit() },
            { throw ControlledLifecycleError.failed }
        ]

        if let firstActivation = harness.appState.handleScenePhase(.active) {
            await firstActivation.value
        }
        XCTAssertTrue(counters.catalogLoadHooks.isEmpty)
        XCTAssertEqual(counters.catalogLoads, 2)
        XCTAssertTrue(counters.openedSessionIDs.isEmpty)
        let profileLoadsAfterFailedFallback = counters.profileLoads

        // The catalog never loaded, so the bootstrap is still owed and the
        // next healthy foreground retries it instead of only probing.
        harness.appState.handleScenePhase(.inactive)
        if let secondActivation = harness.appState.handleScenePhase(.active) {
            await secondActivation.value
        }

        XCTAssertEqual(counters.probes, 0, "A still-owed bootstrap must not fall through to the observational probe")
        XCTAssertGreaterThan(counters.profileLoads, profileLoadsAfterFailedFallback)
        XCTAssertEqual(counters.catalogLoads, 3, "The retried owed sync must load the catalog again")
        XCTAssertEqual(harness.appState.turnState, .idle)
    }

    /// Waits for `condition` by time, not by turns of the scheduler: one
    /// stall of the main thread (a web process that takes 10 s to start)
    /// uses up any number of `Task.yield()`s before the work gets its turn.
    private func waitUntil(
        timeout: Duration = .seconds(60),
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting", file: file, line: line)
                return
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func makeHarness(
        behavior: ChatResumeBehavior = .continueWhereLeftOff,
        configureDefaults: (UserDefaults) -> Void = { _ in },
        reconnectScheduler: ChatResumeReconnectScheduler? = nil,
        reconnectExecutor: ChatResumeReconnectExecutor? = nil,
        lifecycleOperations: ChatResumeLifecycleOperations = .live,
        sessionPresentationCache: SessionPresentationCache? = nil,
        conversationIdentityIndex: ConversationIdentityIndex? = nil,
        sessionYoloStore: SessionYoloStore? = nil
    ) -> (
        appState: AppState,
        coordinator: ChatResumeCoordinator,
        store: ChatResumeStore,
        recoverySequence: ChatResumeRecoverySequence,
        cacheClearSpy: CacheClearSpy,
        defaults: UserDefaults,
        suite: String
    ) {
        let suite = "AppStateChatResumeTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            fatalError("Failed to create test UserDefaults suite")
        }
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
        }
        configureDefaults(defaults)
        let store = ChatResumeStore(defaults: defaults)
        store.setBehavior(behavior)
        let coordinator = ChatResumeCoordinator(store: store)
        let recoverySequence = ChatResumeRecoverySequence()
        let cacheClearSpy = CacheClearSpy()
        let appState = AppState(
            defaults: defaults,
            chatResumeCoordinator: coordinator,
            recoverySequence: recoverySequence,
            loadSavedConnection: false,
            clearSessionPresentationCache: { cacheClearSpy.count += 1 },
            reconnectScheduler: reconnectScheduler,
            reconnectExecutor: reconnectExecutor,
            chatResumeLifecycleOperations: lifecycleOperations,
            sessionPresentationCache: sessionPresentationCache
                ?? SessionPresentationCache(defaults: defaults),
            sessionYoloStore: sessionYoloStore,
            conversationIdentityIndex: conversationIdentityIndex
        )
        // Each backoff step at its cap, on a usable path, whatever this Mac's.
        appState.reconnectJitter = { 1 }
        appState.deviceConditions = { DeviceConditions() }
        return (appState, coordinator, store, recoverySequence, cacheClearSpy, defaults, suite)
    }

    private func publishRestoration(
        in harness: (
            appState: AppState,
            coordinator: ChatResumeCoordinator,
            store: ChatResumeStore,
            recoverySequence: ChatResumeRecoverySequence,
            cacheClearSpy: CacheClearSpy,
            defaults: UserDefaults,
            suite: String
        ),
        session active: SessionSummary? = nil
    ) -> ChatResumeRestorationRequest {
        let active = active ?? session("stored-a")
        harness.appState.sessions = [active]
        harness.appState.activeSessionId = active.id
        let token = harness.appState.beginReconciliation()
        _ = harness.appState.selectChatResumeTarget(
            in: [active],
            profile: "default",
            purpose: .automaticReturn,
            currentSessionID: active.id
        )
        XCTAssertTrue(harness.appState.settleReconciliationAndPublish(token))
        guard let request = harness.appState.chatResumeRestorationRequest else {
            XCTFail("Expected restoration request to be published")
            return ChatResumeRestorationRequest(generation: 0, sessionKey: .init(profile: "", sessionID: ""), destination: .latest)
        }
        return request
    }

    private func installComposerClient(
        in harness: (
            appState: AppState,
            coordinator: ChatResumeCoordinator,
            store: ChatResumeStore,
            recoverySequence: ChatResumeRecoverySequence,
            cacheClearSpy: CacheClearSpy,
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

    /// A composer client whose Hermes has already refused `prompt.submit`'s
    /// `queued` key, so later Queue sends are refused before anything goes.
    private func installQueueRefusingComposerClient(
        in harness: (
            appState: AppState,
            coordinator: ChatResumeCoordinator,
            store: ChatResumeStore,
            recoverySequence: ChatResumeRecoverySequence,
            cacheClearSpy: CacheClearSpy,
            defaults: UserDefaults,
            suite: String
        )
    ) async throws -> HermesClient {
        let socket = ClarifyFakeSocket()
        let transport = ClarifyFakeTransport()
        transport.nextSocket = { socket }
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        let client = HermesClient(
            connection: connection,
            profile: "default",
            transportFactory: { transport }
        )
        let connectTask = Task { try await client.connect() }
        transport.open(socket)
        _ = try await connectTask.value

        let sent = ClarifyGate()
        socket.onSend = { sent.signal() }
        let probe = Task { try await client.sendPrompt("probe", text: "Probe", queued: true) }
        try await sent.wait("the queued prompt.submit")
        socket.onSend = nil
        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(socket.sentTexts.last).utf8)) as? [String: Any]
        )
        let refusal: [String: Any] = [
            "jsonrpc": "2.0",
            "id": try XCTUnwrap(request["id"] as? Int),
            "error": [
                "code": 4000,
                "message": "invalid params for prompt.submit: queued: Extra inputs are not permitted"
            ]
        ]
        socket.deliver(try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: refusal), encoding: .utf8)))
        do {
            _ = try await probe.value
            XCTFail("The probe's Queue must be refused")
        } catch is HermesClient.QueueUnsupportedError {}

        harness.appState.connection = connection
        harness.appState.client = client
        return client
    }

    private func assertRestorationCancelled(
        _ request: ChatResumeRestorationRequest,
        in harness: (
            appState: AppState,
            coordinator: ChatResumeCoordinator,
            store: ChatResumeStore,
            recoverySequence: ChatResumeRecoverySequence,
            cacheClearSpy: CacheClearSpy,
            defaults: UserDefaults,
            suite: String
        ),
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertNil(harness.appState.chatResumeRestorationRequest, file: file, line: line)
        XCTAssertFalse(
            harness.coordinator.isCurrent(generation: request.generation),
            file: file,
            line: line
        )
    }

    private func session(
        _ id: String,
        title: String? = nil,
        storedID: String? = nil,
        alternateIDs: [String] = [],
        profile: String = "default",
        source: SessionSource = .chat
    ) -> SessionSummary {
        SessionSummary(
            id: id,
            storedSessionId: storedID,
            alternateIds: alternateIDs,
            title: title ?? id,
            model: "Hermes",
            updatedLabel: "now",
            profile: profile,
            source: source,
            isActive: false,
            isArchived: false,
            lineageRootId: nil
        )
    }

    private func serverScopedReviewSentinel() -> ReviewSummaryRecord {
        ReviewSummaryRecord(
            id: "sentinel-review",
            profile: "default",
            sessionId: "sentinel-session",
            timestamp: "2026-08-09T12:00:00Z",
            activity: ReviewActivity(
                summary: "Sentinel review",
                details: ["Sentinel detail"],
                fullSessionId: "sentinel-child"
            )
        )
    }
}

/// Each profile's registry the live status poll reads, and which it asked
/// for by name.
private final class LiveStatusProfileProbe {
    var own: [LiveSessionStatus] = []
    var byProfile: [String: [LiveSessionStatus]] = [:]
    var asked: [String] = []
}

/// The live status poll's probe: what it throws next and how often it ran.
private final class LiveStatusProbeStub {
    var error: Error?
    var calls = 0
}

/// Seam call counters for the cold-launch owed-bootstrap fixture: one
/// instance per test, mutated only from the @MainActor lifecycle seams.
private final class OwedBootstrapCounters {
    var catalogLoads = 0
    var profileLoads = 0
    var rosterLoads = 0
    /// Run inside each roster load (a gate, say).
    var rosterHook: (@MainActor () async -> Void)?
    var openedSessionIDs: [String] = []
    var probes = 0
    /// Run in order, one inside each catalog load, until exhausted.
    var catalogLoadHooks: [@MainActor () throws -> Void] = []
    /// Catalog rows prepended ahead of the saved session.
    var leadingCatalogRows: [SessionSummary] = []
}

private struct OwedBootstrapColdLaunchFixture {
    let harness: (
        appState: AppState,
        coordinator: ChatResumeCoordinator,
        store: ChatResumeStore,
        recoverySequence: ChatResumeRecoverySequence,
        cacheClearSpy: CacheClearSpy,
        defaults: UserDefaults,
        suite: String
    )
    let saved: SessionSummary
    let counters: OwedBootstrapCounters
    let scheduler: ControlledReconnectScheduler
}

private enum ControlledLifecycleError: Error {
    case failed
}

private enum StaleReconnectMintOutcome {
    case success
    case signInRequired
}

@MainActor
private final class CacheClearSpy {
    var count = 0
}

@MainActor
private final class WeakAppStateReference {
    weak var value: AppState?
}

@MainActor
private final class ControlledReconnectScheduler {
    private final class Work {
        let operation: @MainActor () async -> Void
        var isCancelled = false

        init(operation: @escaping @MainActor () async -> Void) {
            self.operation = operation
        }
    }

    private var work: [Work] = []
    private(set) var delays: [TimeInterval] = []

    var cancelledCount: Int {
        work.filter(\.isCancelled).count
    }

    var scheduledCount: Int {
        work.count
    }

    func schedule(
        after delay: TimeInterval,
        operation: @escaping @MainActor () async -> Void
    ) -> ChatResumeReconnectCancellation {
        let item = Work(operation: operation)
        work.append(item)
        delays.append(delay)
        return {
            item.isCancelled = true
        }
    }

    func runAll() async {
        for item in work where !item.isCancelled {
            await item.operation()
        }
    }

    /// Runs only what was scheduled since the last call, so a retry that
    /// schedules the next one can be stepped through.
    func runNew() async {
        let start = ranThrough
        ranThrough = work.count
        for item in work[start...] where !item.isCancelled {
            await item.operation()
        }
    }

    private var ranThrough = 0
}

@MainActor
private final class ReconnectExecutionSpy {
    var purposes: [ChatResumeSyncPurpose] = []
}

private final class ConnectCount {
    var value = 0
}

@MainActor
private final class SessionOpenGates {
    private var gates: [String: ControlledSuspension]

    init(sessionIDs: [String]) {
        gates = Dictionary(uniqueKeysWithValues: sessionIDs.map { ($0, ControlledSuspension()) })
    }

    func suspend(_ sessionID: String) async {
        await gates[sessionID]?.suspend()
    }

    func waitUntilSuspended(_ sessionID: String) async {
        await gates[sessionID]?.waitUntilSuspended()
    }

    func resume(_ sessionID: String) {
        gates[sessionID]?.resume()
    }
}

// MARK: - A profile switch a newer navigation supersedes

extension AppStateChatResumeTests {
    private enum SupersededSwitchConnect {
        case connects
        case fails
    }

    /// Default connected; a switch to "work" whose mint or connect waits on
    /// `gate`. Each mint gets a fresh ticket.
    private func supersededSwitchHarness(
        gateMint: Bool,
        connect: SupersededSwitchConnect = .connects,
        gate: ControlledSuspension
    ) -> (appState: AppState, defaults: UserDefaults, mints: () -> Int) {
        var mintCount = 0
        var connectCount = 0
        let harness = makeHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                connectClient: { _ in
                    connectCount += 1
                    guard !gateMint, connectCount == 1 else { return }
                    await gate.suspend()
                    if connect == .fails { throw HermesError.connectionClosed }
                },
                loadCatalog: { _, _ in [] },
                mintTicket: { _ in
                    mintCount += 1
                    if gateMint, mintCount == 1 { await gate.suspend() }
                    return "ticket-\(mintCount)"
                },
                openSession: { _, sessionID, _ in
                    SessionResumeResult(sessionId: sessionID, messages: [], snapshot: SessionRuntimeSnapshot(object: [:]))
                },
                refreshContext: { _, _ in },
                loadProfiles: {},
                loadBusyInputMode: { _ in },
                loadProfileDisplayPreferences: {},
                loadSlashCommands: {}
            )
        )
        let saved = HermesConnection(baseUrl: "https://127.0.0.1:1", ticket: "saved-ticket")
        harness.appState.connection = saved
        harness.appState.client = HermesClient(connection: saved, profile: "default")
        harness.appState.isConnected = true
        harness.appState.showLogin = false
        harness.appState.runtime.approvalsMode = "off"
        harness.appState.runtime.yolo = true
        return (harness.appState, harness.defaults, { mintCount })
    }

    /// Issue 2566: a profile switch closes the pane and every chat window;
    /// an idle followed chat there is let go, a running one stays followed.
    func testAProfileSwitchClosesThePaneAndChatWindows() async {
        let gate = ControlledSuspension()
        let (appState, _, _) = supersededSwitchHarness(gateMint: false, gate: gate)
        // A followed chat is its dashboard's, and the pane and the windows
        // let go of theirs by dashboard and profile (#3206): the harness
        // has no dashboard of its own, so the one on screen is saved here.
        let home = SavedDashboard(id: UUID(), label: "Home", normalizedURL: "https://home.example.com")
        appState.savedDashboardRegistry = SavedDashboardRegistry(activeDashboardID: home.id, dashboards: [home])
        let dashboard = home.id
        func kept(_ id: String, running: Bool) -> BackgroundChat {
            let state = ChatState()
            state.messages = [ChatMessage(id: "r-\(id)", role: .assistant, content: "Hi", timestamp: "1")]
            state.turnState = running ? .running : .idle
            // On the profile being left, as the pane's and the windows'
            // chats are matched by their dashboard and profile (#3206).
            return BackgroundChat(sessionIDs: [id], durableSessionID: id, title: id, dashboardID: dashboard,
                                  profile: appState.activeProfile, isBotChat: false, state: state)
        }
        appState.backgroundChats = [kept("pane", running: false), kept("idle", running: false), kept("busy", running: true)]
        appState.besideChatIDs = ["pane"]
        appState.windowChatIDs = [["idle"], ["busy"]]

        let switching = Task { @MainActor in await appState.switchProfile(to: "work") }
        await gate.waitUntilSuspended()
        gate.resume()
        await switching.value

        XCTAssertNil(appState.besideChatIDs)
        XCTAssertTrue(appState.windowChatIDs.isEmpty)
        XCTAssertEqual(appState.backgroundChats.map(\.sessionIDs), [["busy"]], "Only the reply still coming stays followed")
    }

    func testASwitchSupersededWhileMintingLeavesThePreviousProfileAsItWas() async {
        let gate = ControlledSuspension()
        let (appState, _, _) = supersededSwitchHarness(gateMint: true, gate: gate)

        let switching = Task { @MainActor in await appState.switchProfile(to: "work") }
        await gate.waitUntilSuspended()
        _ = appState.beginExplicitChatViewportTransition()   // a notification opens meanwhile
        gate.resume()
        await switching.value

        XCTAssertEqual(appState.activeProfile, "default")
        XCTAssertFalse(appState.isProfileSwitching)
        XCTAssertEqual(appState.runtime.approvalsMode, "off", "the profile still active keeps its approval mode")
        XCTAssertEqual(appState.runtime.yolo, true)
    }

    func testASwitchSupersededWhileConnectingStillFinishesSwitching() async {
        let gate = ControlledSuspension()
        let (appState, defaults, _) = supersededSwitchHarness(gateMint: false, gate: gate)
        let previousClient = appState.client

        let switching = Task { @MainActor in await appState.switchProfile(to: "work") }
        await gate.waitUntilSuspended()
        _ = appState.beginExplicitChatViewportTransition()
        gate.resume()
        await switching.value

        XCTAssertEqual(appState.activeProfile, "work")
        XCTAssertFalse(appState.client === previousClient)
        XCTAssertTrue(appState.isConnected, "the work profile's client is connected")
        XCTAssertEqual(defaults.string(forKey: "conduit.activeProfile"), "work", "a cold launch opens the profile switched to")
    }

    func testASwitchSupersededWhoseConnectFailsGoesBackToThePreviousProfile() async {
        let gate = ControlledSuspension()
        let (appState, defaults, mints) = supersededSwitchHarness(gateMint: false, connect: .fails, gate: gate)

        let switching = Task { @MainActor in await appState.switchProfile(to: "work") }
        await gate.waitUntilSuspended()
        _ = appState.beginExplicitChatViewportTransition()
        gate.resume()
        await switching.value

        XCTAssertEqual(appState.activeProfile, "default", "a failed client is never left as the work profile's")
        XCTAssertEqual(appState.runtime.approvalsMode, "off")
        XCTAssertEqual(appState.runtime.yolo, true)
        XCTAssertNotEqual(defaults.string(forKey: "conduit.activeProfile"), "work")
        XCTAssertGreaterThanOrEqual(mints(), 2, "the previous profile reconnects")
    }

    func testRefreshLiveSessionStatusesSkipsBackgroundWorkWhenSceneIsNotInView() async throws {
        var probed = 0
        var operations = ChatResumeLifecycleOperations()
        operations.probeActiveSessions = { _ in
            probed += 1
            return []
        }
        let harness = makeHarness(lifecycleOperations: operations)
        let appState = harness.appState
        appState.client = HermesClient(connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"), profile: "default")
        appState.isConnected = true
        appState.isSceneActive = false

        let held = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        addTeardownBlock { @MainActor in held.shutdown() }
        appState.dashboardTicketBridge = held.bridge

        let refreshed = await appState.refreshLiveSessionStatuses()
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertFalse(refreshed)
        XCTAssertEqual(probed, 0)
        XCTAssertTrue(held.sent.isEmpty, "off-screen refreshLiveSessionStatuses must not spawn plugin/background reads")
    }
}
