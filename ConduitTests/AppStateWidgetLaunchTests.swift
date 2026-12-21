import XCTest
@testable import Conduit

@MainActor
final class AppStateWidgetLaunchTests: XCTestCase {
    func testLivePagesWidgetRoutesPinAndListAndConsumesMalformedLinks() throws {
        let suite = "AppStateWidgetLaunchTests.live-pages.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000a0")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])
        let workspace = WidgetWorkspaceID(dashboardID: current.id, profile: "default")
        let page = LivePagesWidgetSnapshot.Page(workspace: workspace, slug: "test-page", title: "Page",
                                                summary: "", version: 1, updated: nil)
        let pin = LivePagesWidgetLink(page: page)

        XCTAssertTrue(appState.routeWidgetLaunchURL(try XCTUnwrap(pin.url)))
        XCTAssertEqual(appState.livePagesWidgetLink, pin)
        XCTAssertTrue(appState.routeWidgetLaunchURL(try XCTUnwrap(LivePagesWidgetLink.list.url)))
        XCTAssertEqual(appState.livePagesWidgetLink, .list)

        appState.livePagesWidgetLink = nil
        let malformed = try XCTUnwrap(URL(string: "conduit://widget/live-pages/open?profile=another"))
        XCTAssertTrue(appState.routeWidgetLaunchURL(malformed))
        XCTAssertNil(appState.livePagesWidgetLink)
        XCTAssertFalse(appState.hasPendingExplicitNavigation)
        XCTAssertEqual(appState.activeDashboardID, current.id)
    }

    func testLocalPageDeletionFencesItsSourceProfileBeforeTheFirstSnapshot() throws {
        let suite = "AppStateWidgetLaunchTests.live-pages-removal.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = SavedDashboard(id: UUID(), label: "Current", normalizedURL: "https://current.example")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])
        let page = try XCTUnwrap(PageSummary(["id": "test-page"]))
        let removed = PageRow(source: PageSource(profile: "research"), page: page)
        let removedWorkspace = WidgetWorkspaceID(dashboardID: current.id, profile: "research")
        let otherWorkspace = WidgetWorkspaceID(dashboardID: current.id, profile: "default")
        let beforeDeletion = appState.livePagesReads.begin()

        appState.removeLivePageFromWidget(removed)

        XCTAssertFalse(appState.livePagesReads.accept(beforeDeletion, for: removedWorkspace))
        XCTAssertTrue(appState.livePagesReads.accept(beforeDeletion, for: otherWorkspace))
        let afterDeletion = appState.livePagesReads.begin()
        XCTAssertTrue(appState.livePagesReads.accept(afterDeletion, for: removedWorkspace))
    }

    func testAdmittedWidgetLaunchTakesPriorityOverAutomaticReturnSurface() throws {
        let suite = "AppStateWidgetLaunchTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // "Open to" is the drawer shell's.
        defaults.set(false, forKey: V2ShellPreference.key)
        let dashboard = SavedDashboard(
            id: UUID(uuidString: "00000000-0000-0000-0000-0000000000a1")!,
            label: "Primary",
            normalizedURL: "https://primary.example"
        )
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: dashboard.id, dashboards: [dashboard]),
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        appState.setChatReturnSurface(.sessions)
        appState.requestPreferredReturnSurface()
        let workspace = WidgetWorkspaceID(dashboardID: dashboard.id, profile: "default")
        let link = try XCTUnwrap(WidgetLaunchLink(action: .newChat, workspace: workspace, reference: nil))

        let coordinator = appState.widgetLaunchCoordinator
        coordinator.receive(link)

        XCTAssertTrue(appState.hasPendingExplicitNavigation)
        XCTAssertFalse(appState.claimPreferredReturnSurfacePresentation())
        coordinator.supersede()
        XCTAssertFalse(appState.hasPendingExplicitNavigation)
        XCTAssertFalse(appState.claimPreferredReturnSurfacePresentation(), "the explicit launch consumes the deferred return request")
    }

    func testActiveCallRefusesBeforeWorkspaceSwitch() async throws {
        let suite = "AppStateWidgetLaunchTests.call.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000a2")
        let requested = dashboard("Requested", id: "00000000-0000-0000-0000-0000000000a3")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current, requested])
        _ = appState.handleScenePhase(.active)
        appState.showVoiceSheet = true
        let link = try XCTUnwrap(WidgetLaunchLink(
            action: .newChat,
            workspace: WidgetWorkspaceID(dashboardID: requested.id, profile: "default"),
            reference: nil
        ))
        let lease = WidgetLaunchLease(isCurrent: { true })

        let outcome = await appState.prepareWidgetLaunch(link, lease: lease)

        guard case .failed = outcome else { return XCTFail("a current call must reject another dashboard before switching") }
        XCTAssertEqual(appState.activeDashboardID, current.id)
    }

    func testActiveCallRefusesScopedOpenToAnotherDashboardBeforeChangingOwner() async throws {
        let suite = "AppStateWidgetLaunchTests.open-other-dashboard.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000b2")
        let requested = dashboard("Requested", id: "00000000-0000-0000-0000-0000000000b3")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current, requested])
        _ = appState.handleScenePhase(.active)
        appState.showVoiceSheet = true
        let link = try XCTUnwrap(WidgetLaunchLink(
            action: .open,
            workspace: WidgetWorkspaceID(dashboardID: requested.id, profile: "default"),
            reference: nil
        ))

        let outcome = await appState.prepareWidgetLaunch(link, lease: WidgetLaunchLease(isCurrent: { true }))

        XCTAssertEqual(outcome, .failed(AppLocalization.string("End the call to open a chat in another workspace.")))
        XCTAssertEqual(appState.activeDashboardID, current.id)
        XCTAssertEqual(appState.activeProfile, "default")
        XCTAssertTrue(appState.showVoiceSheet)
        XCTAssertTrue(appState.isVoiceCallInProgress)
    }

    func testActiveCallRefusesScopedOpenToAnotherProfileBeforeSwitchAttempt() async throws {
        struct TicketBlocked: Error {}
        let suite = "AppStateWidgetLaunchTests.open-other-profile.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000b4")
        var ticketRequests = 0
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: current.id, dashboards: [current]),
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: ChatResumeLifecycleOperations(mintTicket: { _ in
                ticketRequests += 1
                throw TicketBlocked()
            }),
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        _ = appState.handleScenePhase(.active)
        appState.connection = HermesConnection(baseUrl: current.normalizedURL, ticket: "test")
        appState.isConnected = true
        appState.profiles = ["default", "work"]
        appState.showVoiceSheet = true
        let link = try XCTUnwrap(WidgetLaunchLink(
            action: .open,
            workspace: WidgetWorkspaceID(dashboardID: current.id, profile: "work"),
            reference: nil
        ))

        let outcome = await appState.prepareWidgetLaunch(link, lease: WidgetLaunchLease(isCurrent: { true }))

        XCTAssertEqual(outcome, .failed(AppLocalization.string("End the call to open a chat in another workspace.")))
        XCTAssertEqual(ticketRequests, 0, "a call must be refused before profile ticket mint or teardown")
        XCTAssertEqual(appState.activeDashboardID, current.id)
        XCTAssertEqual(appState.activeProfile, "default")
        XCTAssertTrue(appState.showVoiceSheet)
        XCTAssertTrue(appState.isVoiceCallInProgress)
    }

    func testActiveCallAllowsOpenWithoutWorkspaceChange() async throws {
        let suite = "AppStateWidgetLaunchTests.open-same-owner.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000b5")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])
        _ = appState.handleScenePhase(.active)
        appState.isConnected = true
        appState.showVoiceSheet = true
        let sameWorkspace = try XCTUnwrap(WidgetLaunchLink(
            action: .open,
            workspace: WidgetWorkspaceID(dashboardID: current.id, profile: "default"),
            reference: nil
        ))
        let unscoped = try XCTUnwrap(WidgetLaunchLink(action: .open, workspace: nil, reference: nil))

        let sameOutcome = await appState.prepareWidgetLaunch(sameWorkspace, lease: WidgetLaunchLease(isCurrent: { true }))
        let unscopedOutcome = await appState.prepareWidgetLaunch(unscoped, lease: WidgetLaunchLease(isCurrent: { true }))

        XCTAssertEqual(sameOutcome, .handled)
        XCTAssertEqual(unscopedOutcome, .handled)
        XCTAssertEqual(appState.activeDashboardID, current.id)
        XCTAssertEqual(appState.activeProfile, "default")
        XCTAssertTrue(appState.isVoiceCallInProgress)
    }

    func testUnsettledCatalogIsReadInsteadOfWaitedFor() async throws {
        let suite = "AppStateWidgetLaunchTests.unsettled-catalog.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000a7")
        var catalogLoads = 0
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: current.id, dashboards: [current]),
            clearSessionPresentationCache: {},
            sessionCatalogLoader: { _ in
                catalogLoads += 1
                return []
            },
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        _ = appState.handleScenePhase(.active)
        appState.isConnected = true
        // The link cancelled the sync that would have settled the catalog.
        XCTAssertNil(appState.widgetSettledCatalogOwner)
        let workspace = WidgetWorkspaceID(dashboardID: current.id, profile: "default")
        let link = try XCTUnwrap(WidgetLaunchLink(action: .newChat, workspace: workspace, reference: nil))

        let outcome = await appState.prepareWidgetLaunch(link, lease: WidgetLaunchLease(isCurrent: { true }))

        XCTAssertEqual(outcome, .handled, "New Chat must not wait for a catalog load nothing else starts")
        XCTAssertEqual(catalogLoads, 1)
        XCTAssertEqual(appState.widgetSettledCatalogOwner, workspace)
    }

    func testMissingConversationStaysInRequestedWorkspace() async throws {
        let suite = "AppStateWidgetLaunchTests.missing.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000a4")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])
        _ = appState.handleScenePhase(.active)
        appState.isConnected = true
        let workspace = WidgetWorkspaceID(dashboardID: current.id, profile: "default")
        appState.widgetSettledCatalogOwner = workspace
        let reference = WidgetConversationReference(
            kind: .dashboard,
            scopeProfile: "default",
            botName: nil,
            botLabel: nil,
            sessionID: "removed-session",
            isUnverified: false
        )
        let link = try XCTUnwrap(WidgetLaunchLink(action: .resume, workspace: workspace, reference: reference))

        let outcome = await appState.prepareWidgetLaunch(link, lease: WidgetLaunchLease(isCurrent: { true }))

        guard case .failed = outcome else { return XCTFail("a settled missing target must be terminal") }
        XCTAssertEqual(appState.activeDashboardID, current.id)
        XCTAssertEqual(appState.activeProfile, "default")
        XCTAssertNil(appState.activeSessionId)
    }

    func testWidgetWaitsForInteractiveAuthentication() async throws {
        let suite = "AppStateWidgetLaunchTests.authentication.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000a5")
        let requested = dashboard("Requested", id: "00000000-0000-0000-0000-0000000000a6")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current, requested])
        _ = appState.handleScenePhase(.active)
        let link = try XCTUnwrap(WidgetLaunchLink(
            action: .newChat,
            workspace: WidgetWorkspaceID(dashboardID: requested.id, profile: "default"),
            reference: nil
        ))

        let outcome = await appState.prepareWidgetLaunch(link, lease: WidgetLaunchLease(isCurrent: { true }))

        XCTAssertEqual(outcome, .deferred)
        XCTAssertTrue(appState.showLogin)
        XCTAssertEqual(appState.widgetAwaitingInteractiveAuthenticationDashboardID, requested.id)
    }

    func testWorkspaceFreeOpenWaitsForForegroundReadiness() async throws {
        let suite = "AppStateWidgetLaunchTests.open-readiness.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let appState = makeAppState(defaults: defaults, active: dashboard("Current", id: "00000000-0000-0000-0000-0000000000a7"), dashboards: [])
        let link = try XCTUnwrap(WidgetLaunchLink(action: .open, workspace: nil, reference: nil))
        let outcome = await appState.prepareWidgetLaunch(link, lease: WidgetLaunchLease(isCurrent: { true }))
        XCTAssertEqual(outcome, .deferred)
    }

    func testWidgetCreateCannotAdoptSessionAfterLeaseRevocationDuringCreate() async throws {
        let suite = "AppStateWidgetLaunchTests.create-suspension.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000a8")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])
        let connection = HermesConnection(baseUrl: current.normalizedURL, ticket: "test")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.isConnected = true
        appState.activeSessionId = "existing-session"
        let createEntered = WidgetLaunchTestGate()
        let createRelease = WidgetLaunchTestGate()
        appState.widgetSessionCreatorOverride = { _, _ in
            await createEntered.signal()
            await createRelease.wait()
            return ("widget-created-runtime", "widget-created-stored", "default")
        }
        var currentLease = true
        let lease = WidgetLaunchLease(isCurrent: { currentLease })

        let creating = Task { await appState.createNewSession(widgetLease: lease) }
        guard await waitForGate(createEntered, "widget create never reached session creation") else { return }
        currentLease = false
        await createRelease.signal()
        await creating.value

        XCTAssertEqual(appState.activeSessionId, "existing-session")
        XCTAssertEqual(appState.turnState, .idle, "the chat still open must not stay synchronizing")
    }

    /// #916: a new chat runs on the profile's default model, so it must not
    /// show the model the chat open before it was switched to.
    func testANewChatDoesNotShowThePreviousChatsModel() async throws {
        let suite = "AppStateWidgetLaunchTests.new-chat-model.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000b6")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])
        let connection = HermesConnection(baseUrl: current.normalizedURL, ticket: "test")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.isConnected = true
        appState.activeSessionId = "existing-session"
        appState.runtime.model = "minimax-m3"
        appState.runtime.provider = "minimax"
        appState.widgetSessionCreatorOverride = { _, _ in ("new-runtime", "new-stored", "default") }

        await appState.createNewSession()

        XCTAssertEqual(appState.activeSessionId, "new-runtime")
        XCTAssertEqual(appState.runtime.model, "", "the old chat's model is not this chat's")
        XCTAssertEqual(appState.runtime.provider, "")
        XCTAssertNotEqual(appState.sessions.first?.model, "minimax-m3")
    }

    /// Notifier issue 1432: a project's new chat opened the Folder at the
    /// chat it left's folder until Hermes reported its own, after the first
    /// turn. It starts with the folder it was made in, and a plain chat
    /// with none.
    func testANewChatStartsWithItsOwnFolder() async throws {
        let suite = "AppStateWidgetLaunchTests.new-chat-folder.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000b7")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])
        let connection = HermesConnection(baseUrl: current.normalizedURL, ticket: "test")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.isConnected = true
        appState.activeSessionId = "existing-session"
        appState.runtime.cwd = "/home/hermes"
        appState.widgetSessionCreatorOverride = { _, _ in ("project-runtime", "project-stored", "default") }

        await appState.createNewSession(cwd: "/srv/projects/atlas")

        XCTAssertEqual(appState.activeSessionId, "project-runtime")
        XCTAssertEqual(appState.chatWorkspaceFolder, "/srv/projects/atlas")
        XCTAssertEqual(appState.workspaceRoots(includingChat: true).first?.path, "/srv/projects/atlas")

        appState.widgetSessionCreatorOverride = { _, _ in ("plain-runtime", "plain-stored", "default") }
        await appState.createNewSession()
        XCTAssertEqual(appState.activeSessionId, "plain-runtime")
        XCTAssertNil(appState.chatWorkspaceFolder, "a plain chat shows no folder until Hermes reports one")
    }

    /// Issue 4225: a tapped reply push opens its chat at the reply, as an
    /// unread chat does, by any id the push or the chat's row gives, even
    /// before the list has read the reply. Other pushes and chat links land
    /// as any open does.
    func testATappedReplyPushOpensItsChatAtTheReply() throws {
        let suite = "AppStateWidgetLaunchTests.reply-push-landing.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000b8")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])
        let reply = ConduitNotificationTarget(profile: "default", sessionId: "runtime-1", durableSessionID: "stored-1",
                                              type: "response.ready")
        XCTAssertEqual(AppState.replyLandingIDs(for: reply), ["runtime-1", "stored-1"])
        XCTAssertEqual(AppState.replyLandingIDs(for: ConduitNotificationTarget(profile: nil, sessionId: "s", type: "approval.needed")), [])
        XCTAssertEqual(AppState.replyLandingIDs(for: ConduitNotificationTarget(profile: nil, sessionId: "s", type: "response.ready",
                                                                               roomID: "room-1")), [])
        XCTAssertEqual(AppState.replyLandingIDs(for: ConduitNotificationTarget(profile: nil, sessionId: "s", type: "response.ready",
                                                                               isChatLink: true)), [])

        var row = SessionSummary(id: "tip-2", alternateIds: [], title: "Plans", model: "Hermes", updatedLabel: "now",
                                 profile: "default", source: .chat, isActive: false, isArchived: false, lineageRootId: "stored-1")
        XCTAssertFalse(appState.opensAtPushedReply("tip-2", row: row), "only while a push's open runs")
        let attempt = appState.beginNotificationOpenAttempt(for: reply)
        XCTAssertTrue(appState.opensAtPushedReply("runtime-1", row: nil))
        // A compressed chat's push names its first session; its row lists the tip.
        XCTAssertTrue(appState.opensAtPushedReply("tip-2", row: row))
        row.lineageRootId = nil
        XCTAssertFalse(appState.opensAtPushedReply("tip-2", row: row), "another chat")
        appState.endNotificationOpenAttempt(id: attempt.id, transitionGeneration: attempt.transition)
        XCTAssertFalse(appState.opensAtPushedReply("runtime-1", row: nil))
        // A far dashboard's chat opened in place for the push begins no attempt here.
        appState.farNotificationReplyLandingIDs = AppState.replyLandingIDs(for: reply)
        XCTAssertTrue(appState.opensAtPushedReply("runtime-1", row: nil))
        appState.farNotificationReplyLandingIDs = []
        XCTAssertFalse(appState.opensAtPushedReply("runtime-1", row: nil))
    }

    /// Issue 4299: a compressed Bot Chat's reply push names a runtime/root
    /// while its canonical lookup opens the tip with no catalog row. The
    /// confirmed ids noteBotChatOpen registers extend this tap's landing set,
    /// so the tip still lands at the reply; another push's open stays alone.
    func testACompressedBotChatReplyPushLandsAtTheConfirmedTip() throws {
        let suite = "AppStateWidgetLaunchTests.bot-reply-landing.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000b9")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])
        let reply = ConduitNotificationTarget(
            profile: "atlas", sessionId: "old-runtime", durableSessionID: "root", type: "response.ready"
        )
        let bot = BotProfile(
            name: "atlas", botTitle: nil, displayName: "Atlas", profileDescription: "",
            model: nil, provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false,
            appearanceColor: nil, canonicalSession: nil, lastActive: nil
        )
        appState.noteBotChatOpen(["tip", "root"], bot: bot)
        XCTAssertFalse(appState.opensAtPushedReply("tip", row: nil), "only while a push's open runs")
        appState.farNotificationReplyLandingIDs = ["root"]
        let attempt = appState.beginNotificationOpenAttempt(for: reply)
        appState.noteBotChatOpen(["tip", "root"], bot: bot)
        XCTAssertTrue(appState.opensAtPushedReply("tip", row: nil))
        XCTAssertTrue(appState.opensAtPushedReply("root", row: nil))
        appState.endNotificationOpenAttempt(id: attempt.id, transitionGeneration: attempt.transition)
        XCTAssertFalse(appState.opensAtPushedReply("tip", row: nil))
        XCTAssertEqual(appState.farNotificationReplyLandingIDs, ["root"])
        appState.farNotificationReplyLandingIDs = []

        let other = ConduitNotificationTarget(profile: "atlas", sessionId: "other-runtime", type: "response.ready")
        let otherAttempt = appState.beginNotificationOpenAttempt(for: other)
        appState.noteBotChatOpen(["tip", "root"], bot: bot)
        XCTAssertFalse(appState.opensAtPushedReply("tip", row: nil), "another chat's push doesn't take these ids")
        appState.endNotificationOpenAttempt(id: otherAttempt.id, transitionGeneration: otherAttempt.transition)
    }

    /// A tapped notification's chat shows as the tap comes in, over the
    /// chat that was open and with the list out of the way, before the
    /// route can reach Hermes; once the tap is done with and that chat
    /// didn't open, the chat under it shows again.
    func testATappedNotificationShowsItsChatAtOnce() throws {
        let suite = "AppStateWidgetLaunchTests.notification-chat-early.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000c1")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])
        var tapped = session("runtime-b")
        tapped.storedSessionId = "stored-b"
        tapped.title = "Trip plans"
        appState.sessions = [session("chat-a"), tapped]
        appState.activeSessionId = "chat-a"
        appState.showSidebar = true
        let target = ConduitNotificationTarget(profile: "default", sessionId: "runtime-b", durableSessionID: "stored-b",
                                               dashboardID: current.id, type: "response.ready")

        appState.showNotificationChatWhileItOpens(target)
        let picked = try XCTUnwrap(appState.offlineChatPresentation?.picked, "its chat shows at once")
        XCTAssertEqual(picked.title, "Trip plans")
        XCTAssertEqual(picked.durableSessionID, "stored-b")
        XCTAssertTrue(picked.sessionIDs.isSuperset(of: ["runtime-b", "stored-b"]))
        XCTAssertFalse(appState.showSidebar, "the chat screen comes up over the list")
        XCTAssertEqual(appState.composerChatOnScreen, .savedCopy(picked.sessionIDs), "words typed meanwhile go to the tapped chat")

        // Chat A still answering under it: its rows keep coming, and the
        // tapped chat's copy stays up.
        appState.messages = [ChatMessage(id: "a-1", role: .assistant, content: "Still on A", timestamp: "1")]
        XCTAssertEqual(appState.offlineChatPresentation?.picked, picked, "A's rows don't take B's copy down")

        // The route's attempt notes the chat on its way: chat A is the live
        // one still, but what's drawn is the tapped chat's copy, so nothing
        // hides it under the opening status.
        let attempt = appState.beginNotificationOpenAttempt(for: target)
        XCTAssertTrue(appState.chatScreenAwaitsAnotherChat)
        XCTAssertTrue(appState.chatOnItsWayShowsItsCopy)
        XCTAssertFalse(appState.chatScreenHoldsSends, "words sent now wait for the tapped chat")
        appState.endNotificationOpenAttempt(id: attempt.id, transitionGeneration: attempt.transition)

        // The same tap again (a retry) leaves it as it is; the tap done with,
        // its chat not opened, takes it down.
        appState.showNotificationChatWhileItOpens(target)
        XCTAssertEqual(appState.offlineChatPresentation?.picked, picked)
        appState.releaseNotificationChatShownEarly(keeping: target)
        XCTAssertEqual(appState.offlineChatPresentation?.picked, picked, "still the tap waiting")
        appState.releaseNotificationChatShownEarly(keeping: nil)
        XCTAssertNil(appState.offlineChatPresentation, "chat A shows again")
        XCTAssertNil(appState.notificationChatShownEarly)

        // Opened: the open takes the copy down itself, once the rows land.
        appState.showNotificationChatWhileItOpens(target)
        appState.activeSessionId = "runtime-b"
        appState.releaseNotificationChatShownEarly(keeping: nil)
        XCTAssertNotNil(appState.offlineChatPresentation, "the open's to take down")
    }

    /// Back from a tapped notification's chat shown early, its route not
    /// done yet: the tap ends there, and the chat under it shows again.
    func testBackFromATappedNotificationsChatShownEarlyEndsTheTap() throws {
        let suite = "AppStateWidgetLaunchTests.notification-chat-early-back.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000c4")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])
        var tapped = session("runtime-b")
        tapped.storedSessionId = "stored-b"
        appState.sessions = [session("chat-a"), tapped]
        appState.activeSessionId = "chat-a"
        let target = ConduitNotificationTarget(profile: "default", sessionId: "runtime-b", durableSessionID: "stored-b",
                                               dashboardID: current.id, type: "response.ready")
        appState.showNotificationChatWhileItOpens(target)
        XCTAssertNotNil(appState.offlineChatPresentation?.picked)
        appState.standDownNotificationChatShownEarly()
        XCTAssertNil(appState.notificationChatShownEarly)
        XCTAssertNil(appState.offlineChatPresentation, "chat A shows again")
        // Nothing shown early: Back leaves things as they are.
        appState.standDownNotificationChatShownEarly()
        XCTAssertNil(appState.offlineChatPresentation)
    }

    /// Only a push for this dashboard and profile whose chat the list shows
    /// as one ordinary chat shows early: the rest go the route's way alone.
    func testOnlyAnOrdinaryListedChatOfThisProfileShowsEarly() throws {
        let suite = "AppStateWidgetLaunchTests.notification-chat-early-not.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000c2")
        let other = dashboard("Other", id: "00000000-0000-0000-0000-0000000000c3")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current, other])
        var botChat = session("bot-chat")
        botChat.title = BotMode.canonicalChatTitle
        appState.sessions = [session("chat-a"), session("chat-b"), botChat, session("chat-c", profile: "analyst")]
        appState.activeSessionId = "chat-a"
        let cases: [(String, ConduitNotificationTarget)] = [
            ("another dashboard's", ConduitNotificationTarget(profile: "default", sessionId: "chat-b", dashboardID: other.id, type: "response.ready")),
            ("another profile's", ConduitNotificationTarget(profile: "analyst", sessionId: "chat-c", dashboardID: current.id, type: "response.ready")),
            ("a Bot Chat", ConduitNotificationTarget(profile: "default", sessionId: "bot-chat", dashboardID: current.id, type: "response.ready")),
            ("a chat the list doesn't show", ConduitNotificationTarget(profile: "default", sessionId: "chat-z", dashboardID: current.id, type: "response.ready")),
            ("a reused runtime id listing another chat", ConduitNotificationTarget(profile: "default", sessionId: "chat-b", durableSessionID: "stored-z", dashboardID: current.id, type: "response.ready")),
            ("a runtime id alone, not the row's stored id", ConduitNotificationTarget(profile: "default", sessionId: "chat-b", dashboardID: current.id, type: "response.ready")),
            ("a room's", ConduitNotificationTarget(profile: "default", sessionId: "chat-b", dashboardID: current.id, type: "response.ready", roomID: "room-1")),
            ("the open chat", ConduitNotificationTarget(profile: "default", sessionId: "chat-a", dashboardID: current.id, type: "response.ready"))
        ]
        for (what, target) in cases {
            appState.showNotificationChatWhileItOpens(target)
            XCTAssertNil(appState.offlineChatPresentation, what)
            XCTAssertNil(appState.notificationChatShownEarly, what)
        }
    }

    func testWidgetResumeDoesNotAdoptResponseAfterLeaseRevocation() async throws {
        let suite = "AppStateWidgetLaunchTests.resume-suspension.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000a9")
        let entered = WidgetLaunchTestGate()
        let release = WidgetLaunchTestGate()
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: current.id, dashboards: [current]),
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: ChatResumeLifecycleOperations(
                openSession: { _, sessionID, _ in
                    await entered.signal()
                    await release.wait()
                    return SessionResumeResult(
                        sessionId: sessionID,
                        storedSessionId: sessionID,
                        messages: [ChatMessage(id: "resume-response", role: .assistant, content: "Accepted response", timestamp: "1")],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in }
            ),
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        _ = appState.handleScenePhase(.active)
        let connection = HermesConnection(baseUrl: current.normalizedURL, ticket: "test")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.isConnected = true
        let workspace = WidgetWorkspaceID(dashboardID: current.id, profile: "default")
        appState.widgetSettledCatalogOwner = workspace
        appState.sessions = [session("requested-session")]
        let reference = WidgetConversationReference(
            kind: .dashboard,
            scopeProfile: "default",
            botName: nil,
            botLabel: nil,
            sessionID: "requested-session",
            isUnverified: false
        )
        var leaseIsCurrent = true
        let lease = WidgetLaunchLease(isCurrent: { leaseIsCurrent })
        let opening = Task { await appState.openWidgetConversation(reference, workspace: workspace, lease: lease) }
        guard await waitForGate(entered, "widget resume never reached the suspended RPC") else { return }
        leaseIsCurrent = false
        await release.signal()
        _ = await opening.value

        XCTAssertFalse(appState.messages.contains(where: { $0.id == "resume-response" }), "a revoked response with matching durable identity must not publish its transcript")
        XCTAssertNotEqual(appState.turnState, .synchronizing, "an expired open settles like a failed one")
    }

    func testCurrentWidgetResumeAdoptsIdentityConsistentResponse() async throws {
        let suite = "AppStateWidgetLaunchTests.resume-positive-control.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000af")
        let entered = WidgetLaunchTestGate()
        let release = WidgetLaunchTestGate()
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: current.id, dashboards: [current]),
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: ChatResumeLifecycleOperations(
                openSession: { _, sessionID, _ in
                    await entered.signal()
                    await release.wait()
                    return SessionResumeResult(
                        sessionId: sessionID,
                        storedSessionId: sessionID,
                        messages: [ChatMessage(id: "resume-response", role: .assistant, content: "Accepted response", timestamp: "1")],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in }
            ),
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        _ = appState.handleScenePhase(.active)
        let connection = HermesConnection(baseUrl: current.normalizedURL, ticket: "test")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.isConnected = true
        let workspace = WidgetWorkspaceID(dashboardID: current.id, profile: "default")
        appState.widgetSettledCatalogOwner = workspace
        appState.sessions = [session("requested-session")]
        let reference = WidgetConversationReference(
            kind: .dashboard,
            scopeProfile: "default",
            botName: nil,
            botLabel: nil,
            sessionID: "requested-session",
            isUnverified: false
        )

        let opening = Task {
            await appState.openWidgetConversation(
                reference,
                workspace: workspace,
                lease: WidgetLaunchLease(isCurrent: { true })
            )
        }
        guard await waitForGate(entered, "current widget resume never reached the suspended RPC") else { return }
        await release.signal()
        let outcome = await opening.value

        XCTAssertEqual(outcome, .handled)
        XCTAssertTrue(appState.messages.contains(where: { $0.id == "resume-response" }), "the matching positive control must actually admit the response")
    }

    func testWidgetProfileSwitchStopsAfterTicketMintWhenLeaseIsRevoked() async throws {
        let suite = "AppStateWidgetLaunchTests.profile-suspension.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000ac")
        let ticketEntered = WidgetLaunchTestGate()
        let ticketRelease = WidgetLaunchTestGate()
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: current.id, dashboards: [current]),
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: ChatResumeLifecycleOperations(mintTicket: { _ in
                await ticketEntered.signal()
                await ticketRelease.wait()
                return "next-ticket"
            }),
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        let connection = HermesConnection(baseUrl: current.normalizedURL, ticket: "test")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.isConnected = true
        var leaseIsCurrent = true
        let lease = WidgetLaunchLease(isCurrent: { leaseIsCurrent })

        let switching = Task { await appState.switchProfileForWidget(to: "work", lease: lease) }
        guard await waitForGate(ticketEntered, "widget profile switch never reached ticket mint") else { return }
        leaseIsCurrent = false
        await ticketRelease.signal()

        let switched = await switching.value
        XCTAssertFalse(switched)
        XCTAssertEqual(appState.activeProfile, "default", "a canceled profile ticket must not commit the new profile")
        XCTAssertNotEqual(appState.turnState, .synchronizing, "the previous profile gets its turn state back")
    }

    func testWidgetVoiceCapabilityWaitStopsBeforeSessionCreationAfterRevocation() async throws {
        let suite = "AppStateWidgetLaunchTests.voice-capability-suspension.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000ad")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])
        let connection = HermesConnection(baseUrl: current.normalizedURL, ticket: "test")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.isConnected = true
        appState.installVoiceCapabilityStateForTesting(
            bridge: DashboardTicketBridge(baseURL: current.normalizedURL),
            snapshot: VoiceCapabilitySnapshot(isGatewayConnected: true, supportsTranscription: true, supportsSpeech: true, unavailableReason: nil),
            isVoiceEnabled: true
        )
        let requester = SuspendedWidgetVoiceConfigurationRequester()
        appState.voiceCapabilityRequesterForTesting = requester
        var leaseIsCurrent = true
        let lease = WidgetLaunchLease(isCurrent: { leaseIsCurrent })

        let preparing = Task {
            await appState.prepareVoiceConversation(profile: "default", startsFreshConversation: true, widgetLease: lease)
        }
        guard await waitForGate(requester.entered, "widget voice preparation never reached capability refresh") else { return }
        leaseIsCurrent = false
        await requester.release.signal()

        let outcome = await preparing.value
        XCTAssertEqual(outcome, .deferred)
        XCTAssertNil(appState.activeSessionId, "revocation during capability refresh must precede fresh-session creation")
        XCTAssertFalse(appState.showVoiceSheet)
    }

    func testWidgetResumeSupersedesSuspendedAutomaticRestoration() async throws {
        let suite = "AppStateWidgetLaunchTests.automatic-restore-suspension.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000ae")
        let store = ChatResumeStore(defaults: defaults, storageKey: "resume.\(suite)")
        store.setLastSession(.dashboard(profile: "default", sessionID: "automatic-target"), for: "default")
        let automaticEntered = WidgetLaunchTestGate()
        let automaticRelease = WidgetLaunchTestGate()
        var openCount = 0
        let appState = AppState(
            defaults: defaults,
            chatResumeCoordinator: ChatResumeCoordinator(store: store),
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: current.id, dashboards: [current]),
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [self.session("automatic-target"), self.session("widget-target")] },
                openSession: { _, sessionID, _ in
                    openCount += 1
                    if openCount == 1 {
                        await automaticEntered.signal()
                        await automaticRelease.wait()
                    }
                    return SessionResumeResult(
                        sessionId: sessionID,
                        storedSessionId: sessionID,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in },
                botRoster: { _ in BotRosterSnapshot(bots: [], supportsBotProtocol: false) }
            ),
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        _ = appState.handleScenePhase(.active)
        let connection = HermesConnection(baseUrl: current.normalizedURL, ticket: "test")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.isConnected = true
        let automatic = Task {
            await appState.syncSession(purpose: .automaticReturn, using: nil, automaticWorkToken: nil)
        }
        guard await waitForGate(automaticEntered, "automatic restoration never reached its suspended resume") else { return }

        let workspace = WidgetWorkspaceID(dashboardID: current.id, profile: "default")
        appState.widgetSettledCatalogOwner = workspace
        appState.sessions = [session("automatic-target"), session("widget-target")]
        let reference = WidgetConversationReference(
            kind: .dashboard,
            scopeProfile: "default",
            botName: nil,
            botLabel: nil,
            sessionID: "widget-target",
            isUnverified: false
        )
        let widgetOutcome = await appState.openWidgetConversation(
            reference,
            workspace: workspace,
            lease: WidgetLaunchLease(isCurrent: { true })
        )
        XCTAssertEqual(widgetOutcome, .handled)
        XCTAssertEqual(appState.activeSessionId, "widget-target")

        await automaticRelease.signal()
        await automatic.value
        XCTAssertEqual(appState.activeSessionId, "widget-target", "the suspended automatic restore must not replace explicit widget selection")
    }

    func testBotOwnerCollisionUsesTypedReference() async throws {
        let suite = "AppStateWidgetLaunchTests.bot-collision.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000aa")
        let bot = BotProfile(
            name: "bot-a",
            botTitle: nil,
            displayName: "Bot A",
            profileDescription: "",
            model: nil,
            provider: nil,
            hasAvatar: false,
            isPinned: false,
            isHiddenByMeta: false,
            appearanceColor: nil,
            canonicalSession: BotCanonicalSession(id: "stored-bot-chat", resolvedID: "shared-runtime-id", lastActive: nil, preview: nil),
            lastActive: nil
        )
        var opened: [(String, String?)] = []
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: current.id, dashboards: [current]),
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: ChatResumeLifecycleOperations(
                openSessionWithProfile: { _, sessionID, _, profile in
                    opened.append((sessionID, profile))
                    return SessionResumeResult(
                        sessionId: sessionID,
                        storedSessionId: "stored-bot-chat",
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in },
                botRoster: { _ in BotRosterSnapshot(bots: [bot], supportsBotProtocol: true) },
                findBotChat: { _, name in
                    XCTAssertEqual(name, "bot-a")
                    return [BotChatLookupRow(id: "stored-bot-chat", resolvedID: "shared-runtime-id", title: "Bot Chat")]
                }
            ),
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        _ = appState.handleScenePhase(.active)
        let connection = HermesConnection(baseUrl: current.normalizedURL, ticket: "test")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.isConnected = true
        await appState.refreshBotRoster()
        let workspace = WidgetWorkspaceID(dashboardID: current.id, profile: "default")
        appState.widgetSettledCatalogOwner = workspace
        appState.sessions = [session("shared-runtime-id", profile: "default")]
        let reference = WidgetConversationReference(
            kind: .bot,
            scopeProfile: "bot-a",
            botName: "bot-a",
            botLabel: nil,
            sessionID: "shared-runtime-id",
            isUnverified: false
        )

        let outcome = await appState.openWidgetConversation(
            reference,
            workspace: workspace,
            lease: WidgetLaunchLease(isCurrent: { true })
        )

        XCTAssertEqual(outcome, .handled)
        XCTAssertEqual(opened.map { $0.0 }, ["shared-runtime-id"])
        XCTAssertEqual(opened.map { $0.1 }, ["bot-a"], "same-ID dashboard ownership must not override the typed Bot reference")
    }

    func testUnavailableBotLookupLeavesViewportUnfrozen() async throws {
        let suite = "AppStateWidgetLaunchTests.bot-unavailable.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000b0")
        let store = ChatResumeStore(defaults: defaults, storageKey: "resume.\(suite)")
        let bot = BotProfile(
            name: "bot-a",
            botTitle: nil,
            displayName: "Bot A",
            profileDescription: "",
            model: nil,
            provider: nil,
            hasAvatar: false,
            isPinned: false,
            isHiddenByMeta: false,
            appearanceColor: nil,
            canonicalSession: BotCanonicalSession(id: "stored-bot-chat", resolvedID: nil, lastActive: nil, preview: nil),
            lastActive: nil
        )
        let appState = AppState(
            defaults: defaults,
            chatResumeCoordinator: ChatResumeCoordinator(store: store),
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: current.id, dashboards: [current]),
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: ChatResumeLifecycleOperations(
                refreshContext: { _, _ in },
                botRoster: { _ in BotRosterSnapshot(bots: [bot], supportsBotProtocol: true) },
                findBotChat: { _, _ in [] }
            ),
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        _ = appState.handleScenePhase(.active)
        let connection = HermesConnection(baseUrl: current.normalizedURL, ticket: "test")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.isConnected = true
        await appState.refreshBotRoster()
        appState.activeSessionId = "visible-session"
        let workspace = WidgetWorkspaceID(dashboardID: current.id, profile: "default")
        appState.widgetSettledCatalogOwner = workspace
        let reference = WidgetConversationReference(
            kind: .bot,
            scopeProfile: "bot-a",
            botName: "bot-a",
            botLabel: nil,
            sessionID: "stored-bot-chat",
            isUnverified: false
        )

        let outcome = await appState.openWidgetConversation(
            reference,
            workspace: workspace,
            lease: WidgetLaunchLease(isCurrent: { true })
        )

        guard case .failed = outcome else { return XCTFail("a Bot whose exact chat cannot be resolved should fail") }
        let visibleKey = ChatScrollSessionKey(profile: "default", sessionID: "visible-session")
        appState.recordChatViewport(.latest, for: visibleKey)
        appState.flushChatResumeViewport()
        XCTAssertEqual(store.snapshot(for: visibleKey), .latest, "a failed Bot lookup must not leave the existing viewport frozen")
    }

    func testColdNewChatAndWarmTalkStartFreshOnce() async throws {
        let suite = "AppStateWidgetLaunchTests.warm-cold.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000ab")
        let createEntered = WidgetLaunchTestGate()
        let createRelease = WidgetLaunchTestGate()
        let talkCreateEntered = WidgetLaunchTestGate()
        let talkCreateRelease = WidgetLaunchTestGate()
        var createdIDs: [String] = []
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])
        let connection = HermesConnection(baseUrl: current.normalizedURL, ticket: "test")
        appState.widgetSessionCreatorOverride = { _, _ in
            let id = "widget-create-\(createdIDs.count + 1)"
            createdIDs.append(id)
            switch createdIDs.count {
            case 1:
                await createEntered.signal()
                await createRelease.wait()
            case 3:
                await talkCreateEntered.signal()
                await talkCreateRelease.wait()
            default:
                break
            }
            return (id, id, "default")
        }
        let workspace = WidgetWorkspaceID(dashboardID: current.id, profile: "default")
        appState.widgetSettledCatalogOwner = workspace
        let coldNewChat = try XCTUnwrap(WidgetLaunchLink(action: .newChat, workspace: workspace, reference: nil))

        appState.widgetLaunchCoordinator.receive(coldNewChat)
        XCTAssertEqual(appState.widgetLaunchCoordinator.hasPendingRequest, true)
        _ = appState.handleScenePhase(.active)
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.isConnected = true
        guard await waitForGate(createEntered, "cold New Chat never reached session creation", retryReadinessIn: appState) else { return }
        appState.widgetLaunchCoordinator.receive(coldNewChat)
        await createRelease.signal()
        guard await waitForLaunchCompletion(appState) else { return }
        XCTAssertEqual(createdIDs, ["widget-create-1"], "a cold-start duplicate during one create is coalesced")
        appState.widgetLaunchCoordinator.receive(coldNewChat)
        guard await waitForLaunchCompletion(appState) else { return }
        XCTAssertEqual(createdIDs, ["widget-create-1", "widget-create-2"], "a deliberate New Chat retap after completion starts a new fresh session")

        appState.voiceCapabilityRequesterForTesting = ImmediateVoiceConfigRequester(mode: .fullSupport)
        appState.installVoiceCapabilityStateForTesting(
            bridge: DashboardTicketBridge(baseURL: current.normalizedURL),
            snapshot: VoiceCapabilitySnapshot(isGatewayConnected: true, supportsTranscription: true, supportsSpeech: true, unavailableReason: nil),
            isVoiceEnabled: true
        )
        defaults.set(true, forKey: "conduit.voice.enabled.v1.\(current.normalizedURL).default")
        let talk = try XCTUnwrap(WidgetLaunchLink(action: .talk, workspace: workspace, reference: nil))

        appState.widgetLaunchCoordinator.receive(talk)
        guard await waitForGate(talkCreateEntered, "warm Talk never reached session creation") else { return }
        appState.widgetLaunchCoordinator.receive(talk)
        await talkCreateRelease.signal()
        guard await waitForLaunchCompletion(appState) else { return }

        XCTAssertEqual(createdIDs, ["widget-create-1", "widget-create-2", "widget-create-3"], "an in-flight Talk duplicate shares one fresh call session")
        XCTAssertTrue(appState.showVoiceSheet)
        XCTAssertEqual(appState.activeSessionId, "widget-create-3")
    }

    func testColdTalkAndWarmNewChatStartFreshOnce() async throws {
        let suite = "AppStateWidgetLaunchTests.cold-talk-warm-new-chat.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000b1")
        let talkCreateEntered = WidgetLaunchTestGate()
        let talkCreateRelease = WidgetLaunchTestGate()
        var createdIDs: [String] = []
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])
        let connection = HermesConnection(baseUrl: current.normalizedURL, ticket: "test")
        appState.widgetSessionCreatorOverride = { _, _ in
            let id = "cold-talk-create-\(createdIDs.count + 1)"
            createdIDs.append(id)
            if createdIDs.count == 1 {
                await talkCreateEntered.signal()
                await talkCreateRelease.wait()
            }
            return (id, id, "default")
        }
        let workspace = WidgetWorkspaceID(dashboardID: current.id, profile: "default")
        appState.widgetSettledCatalogOwner = workspace
        let talk = try XCTUnwrap(WidgetLaunchLink(action: .talk, workspace: workspace, reference: nil))

        appState.widgetLaunchCoordinator.receive(talk)
        XCTAssertTrue(appState.widgetLaunchCoordinator.hasPendingRequest, "a cold Talk waits for scene foreground readiness")
        _ = appState.handleScenePhase(.active)
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.isConnected = true
        appState.voiceCapabilityRequesterForTesting = ImmediateVoiceConfigRequester(mode: .fullSupport)
        appState.installVoiceCapabilityStateForTesting(
            bridge: DashboardTicketBridge(baseURL: current.normalizedURL),
            snapshot: VoiceCapabilitySnapshot(isGatewayConnected: true, supportsTranscription: true, supportsSpeech: true, unavailableReason: nil),
            isVoiceEnabled: true
        )
        defaults.set(true, forKey: "conduit.voice.enabled.v1.\(current.normalizedURL).default")
        guard await waitForGate(talkCreateEntered, "cold Talk never reached session creation", retryReadinessIn: appState) else { return }
        appState.widgetLaunchCoordinator.receive(talk)
        await talkCreateRelease.signal()
        guard await waitForLaunchCompletion(appState) else { return }

        XCTAssertEqual(createdIDs, ["cold-talk-create-1"], "duplicate cold Talk delivery during creation is coalesced")
        XCTAssertTrue(appState.showVoiceSheet)
        XCTAssertEqual(appState.activeSessionId, "cold-talk-create-1")

        appState.closeVoiceConversation()
        XCTAssertFalse(appState.isVoiceCallInProgress)
        let newChat = try XCTUnwrap(WidgetLaunchLink(action: .newChat, workspace: workspace, reference: nil))
        appState.widgetLaunchCoordinator.receive(newChat)
        guard await waitForLaunchCompletion(appState) else { return }
        XCTAssertEqual(createdIDs, ["cold-talk-create-1", "cold-talk-create-2"], "warm New Chat creates one separate fresh session")
        XCTAssertEqual(appState.activeSessionId, "cold-talk-create-2")
    }

    func testWidgetNewChatClosesTheSessionsDrawerAndSheetsOverTheChat() async throws {
        let suite = "AppStateWidgetLaunchTests.reveal-chat.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000c1")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])
        appState.widgetSessionCreatorOverride = { _, _ in ("widget-reveal", "widget-reveal", "default") }
        let workspace = WidgetWorkspaceID(dashboardID: current.id, profile: "default")
        appState.widgetSettledCatalogOwner = workspace
        _ = appState.handleScenePhase(.active)
        let connection = HermesConnection(baseUrl: current.normalizedURL, ticket: "test")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.isConnected = true
        // Left open when the app went away, or put up as the Sessions
        // return surface before the widget's link arrived.
        appState.showSidebar = true
        appState.showModelPicker = true
        appState.isSettingsSheetPresented = true
        let settingsDismissals = appState.settingsDismissRequest
        let newChat = try XCTUnwrap(WidgetLaunchLink(action: .newChat, workspace: workspace, reference: nil))

        appState.widgetLaunchCoordinator.receive(newChat)
        guard await waitForLaunchCompletion(appState) else { return }

        XCTAssertEqual(appState.activeSessionId, "widget-reveal")
        XCTAssertFalse(appState.showSidebar, "the new chat must not open behind the Sessions drawer")
        XCTAssertFalse(appState.showModelPicker)
        XCTAssertNotEqual(appState.settingsDismissRequest, settingsDismissals, "Settings is asked to close too")
    }

    /// New Chat tapped while Conduit connects shows its chat at once, as the
    /// empty chat it will be, and Hermes creates it once connected.
    func testNewChatWhileConnectingShowsItsChatAtOnce() async throws {
        let suite = "AppStateWidgetLaunchTests.new-chat-connecting.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000c2")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])
        appState.widgetSessionCreatorOverride = { _, _ in ("in-app-new", "in-app-new", "default") }
        let workspace = WidgetWorkspaceID(dashboardID: current.id, profile: "default")
        _ = appState.handleScenePhase(.active)
        appState.showLogin = false
        let connection = HermesConnection(baseUrl: current.normalizedURL, ticket: "test")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        XCTAssertFalse(appState.canTapNewChat, "with no connection on its way there is nothing to wait for")
        appState.isConnecting = true
        appState.showSidebar = true
        XCTAssertTrue(appState.canTapNewChat, "New Chat works while Conduit connects")

        appState.startNewChat()

        XCTAssertEqual(appState.pendingNewChat, workspace)
        XCTAssertFalse(appState.showSidebar, "the new chat shows straight away")
        XCTAssertEqual(appState.displayedChatTitle, AppLocalization.string("New conversation"))
        XCTAssertNil(appState.activeChatSessionSummary)
        XCTAssertFalse(appState.composerIsEnabled, "remote controls wait for the chat's creation")
        XCTAssertTrue(appState.composerTakesText, "text can wait for the new chat")
        XCTAssertEqual(appState.composerAction(hasText: true, hasAttachments: false), .send)
        XCTAssertEqual(
            appState.composerPlaceholder,
            AppLocalization.string("Message \(appState.profileDisplayName(appState.activeProfile))…")
        )
        // A field too narrow for the whole hint at a large Text Size.
        XCTAssertEqual(appState.composerShortPlaceholder, AppLocalization.string("Message…"))
        appState.startNewChat()
        XCTAssertEqual(appState.pendingNewChat, workspace, "another tap shows the same new chat")

        appState.widgetSettledCatalogOwner = workspace
        appState.isConnecting = false
        appState.isConnected = true
        guard await waitForLaunchCompletion(appState) else { return }

        XCTAssertEqual(appState.activeSessionId, "in-app-new")
        XCTAssertFalse(appState.showsPendingNewChat)
    }

    /// A New Chat from the app that can't start says so in the app's words,
    /// in a notice over the screen too; a widget's keeps the widget's, and
    /// shows its chat as its link arrives.
    func testNewChatThatCantStartSaysSo() async throws {
        struct CreateRefused: Error {}
        let suite = "AppStateWidgetLaunchTests.new-chat-failed.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000c3")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])
        appState.widgetSessionCreatorOverride = { _, _ in throw CreateRefused() }
        let workspace = WidgetWorkspaceID(dashboardID: current.id, profile: "default")
        _ = appState.handleScenePhase(.active)
        appState.showLogin = false
        let connection = HermesConnection(baseUrl: current.normalizedURL, ticket: "test")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.widgetSettledCatalogOwner = workspace
        let openChat = appState.activeSessionId
        appState.isConnecting = true

        appState.startNewChat()
        appState.isConnecting = false
        appState.isConnected = true
        guard await waitForLaunchCompletion(appState) else { return }

        XCTAssertFalse(appState.showsPendingNewChat)
        XCTAssertEqual(appState.activeSessionId, openChat)
        XCTAssertEqual(appState.errorMessage, AppLocalization.string("Couldn't start a new chat. Check your connection and try again."))
        XCTAssertEqual(
            appState.pinSyncNotice?.message,
            AppLocalization.string("Couldn't start a new chat. Check your connection and try again."),
            "a notice says it over the chat too: the composer shows its error only while it's locked"
        )

        appState.isConnected = false
        appState.isConnecting = true
        appState.showSidebar = true
        let newChat = try XCTUnwrap(WidgetLaunchLink(action: .newChat, workspace: workspace, reference: nil))
        XCTAssertTrue(appState.routeWidgetLaunchURL(newChat.url))
        XCTAssertEqual(appState.pendingNewChat, workspace)
        XCTAssertFalse(appState.showSidebar, "the widget's new chat shows as its link arrives")
        appState.isConnecting = false
        appState.isConnected = true
        guard await waitForLaunchCompletion(appState) else { return }

        XCTAssertFalse(appState.showsPendingNewChat)
        XCTAssertEqual(appState.errorMessage, AppLocalization.string("WidgetLaunch.ConversationUnavailable"))
    }

    /// Talk tapped while Conduit connects shows its call screen at once,
    /// connecting, and the call starts on that screen once Hermes answers.
    func testTalkWhileConnectingShowsItsCallScreenAtOnce() async throws {
        let suite = "AppStateWidgetLaunchTests.talk-connecting.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000c4")
        let (appState, connection, session) = makeConnectingGPTLiveAppState(defaults: defaults, dashboard: current)
        let workspace = WidgetWorkspaceID(dashboardID: current.id, profile: "default")
        appState.showSidebar = true
        let talk = try XCTUnwrap(WidgetLaunchLink(action: .talk, workspace: workspace, reference: nil))

        XCTAssertTrue(appState.routeWidgetLaunchURL(talk.url))

        XCTAssertTrue(appState.showGPTLiveSheet, "the call screen shows as the link arrives")
        XCTAssertEqual(appState.waitingCall?.engine, .gptLive)
        XCTAssertFalse(appState.showSidebar)
        XCTAssertFalse(appState.isVoiceCallInProgress, "a screen waiting for its call is no call yet")
        XCTAssertEqual(session.started, 0, "the call waits for Hermes")

        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.isConnecting = false
        appState.isConnected = true
        guard await waitForLaunchCompletion(appState) else { return }
        guard await waitUntil("the call never started", { session.started == 1 }) else { return }

        XCTAssertTrue(appState.gptLiveController.isActive, "the call starts on the screen that waited for it")
        XCTAssertNil(appState.waitingCall)
        XCTAssertTrue(appState.showGPTLiveSheet)
        appState.closeGPTLiveConversation()
    }

    /// End or Close on a Talk's waiting screen calls the Talk off. The app's
    /// screen giving way under it doesn't, and a newer destination takes the
    /// screen with the Talk.
    func testHangingUpATalkStillConnectingCallsItOff() async throws {
        let suite = "AppStateWidgetLaunchTests.talk-hang-up.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000c5")
        let (appState, connection, session) = makeConnectingGPTLiveAppState(defaults: defaults, dashboard: current)
        let workspace = WidgetWorkspaceID(dashboardID: current.id, profile: "default")
        let talk = try XCTUnwrap(WidgetLaunchLink(action: .talk, workspace: workspace, reference: nil))
        XCTAssertTrue(appState.routeWidgetLaunchURL(talk.url))
        XCTAssertTrue(appState.showGPTLiveSheet)

        // What SwiftUI reports when the screen presenting the sheet goes.
        appState.liveVoiceSheetDismissed(.gptLive)
        XCTAssertTrue(appState.widgetLaunchCoordinator.hasPendingRequest, "the Talk still opens its call once it can")
        XCTAssertEqual(appState.waitingCall?.engine, .gptLive)

        appState.closeGPTLiveConversation()

        XCTAssertFalse(appState.showGPTLiveSheet)
        XCTAssertNil(appState.waitingCall)
        XCTAssertFalse(appState.widgetLaunchCoordinator.hasPendingRequest, "hanging up calls the Talk off")

        XCTAssertTrue(appState.routeWidgetLaunchURL(talk.url))
        XCTAssertTrue(appState.showGPTLiveSheet)
        appState.widgetLaunchCoordinator.supersede()
        XCTAssertFalse(appState.showGPTLiveSheet, "a newer destination takes the waiting screen with it")
        XCTAssertNil(appState.waitingCall)

        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.isConnecting = false
        appState.isConnected = true
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(session.started, 0, "nothing starts once Hermes answers")
    }

    /// Conduit on its way to `dashboard`, connecting with no connection yet
    /// (a cold launch signing in), and GPT-Live chosen there over a fake call.
    private func makeConnectingGPTLiveAppState(
        defaults: UserDefaults,
        dashboard: SavedDashboard
    ) -> (AppState, HermesConnection, FakeGPTLiveSessionControl) {
        let appState = makeAppState(defaults: defaults, active: dashboard, dashboards: [dashboard])
        appState.widgetSettledCatalogOwner = WidgetWorkspaceID(dashboardID: dashboard.id, profile: "default")
        _ = appState.handleScenePhase(.active)
        appState.showLogin = false
        let connection = HermesConnection(baseUrl: dashboard.normalizedURL, ticket: "test")
        // The setting is kept for the dashboard's server.
        appState.connection = connection
        appState.setGPTLiveEnabled(true)
        appState.connection = nil
        appState.isConnecting = true
        let session = FakeGPTLiveSessionControl()
        let client = FakeGPTLiveClient()
        _ = appState.gptLiveController
        appState.gptLiveController = GPTLiveConversationController(
            makeSession: { _ in session },
            availability: { try await client.availability() },
            briefing: { "[rules]" },
            supervisor: appState.voiceBackgroundJobSupervisor,
            requestPermission: { true }
        )
        return (appState, connection, session)
    }

    /// Yields until `condition` holds, for up to 10 s: a fixed number of
    /// yields can run out on a busy hosted runner.
    private func waitUntil(_ failure: String, _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail(failure)
                return false
            }
            await Task.yield()
        }
        return true
    }

    private func session(_ id: String, profile: String? = "default") -> SessionSummary {
        SessionSummary(
            id: id,
            storedSessionId: nil,
            alternateIds: [],
            title: id,
            model: "Hermes",
            updatedLabel: "",
            profile: profile,
            source: .chat,
            isActive: false,
            isArchived: false,
            lineageRootId: nil
        )
    }

    private func waitForGate(
        _ gate: WidgetLaunchTestGate,
        _ failure: String,
        retryReadinessIn appState: AppState? = nil
    ) async -> Bool {
        for _ in 0..<10_000 {
            if gate.isSignaled { return true }
            appState?.widgetLaunchCoordinator.readinessChanged()
            await Task.yield()
        }
        XCTFail(failure)
        return false
    }

    /// On a Mac the app's own New Chat opens ready to type, connected or
    /// waiting for the connection; elsewhere the keyboard stays down.
    func testInAppNewChatFocusesItsComposerOnlyOnAMac() async throws {
        for focuses in [true, false] {
            let suite = "AppStateWidgetLaunchTests.new-chat-focus.\(focuses).\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000c4")
            let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])
            appState.newChatFocusesComposer = focuses
            appState.widgetSessionCreatorOverride = { _, _ in ("queued-new", "queued-new", "default") }
            _ = appState.handleScenePhase(.active)
            appState.showLogin = false
            let connection = HermesConnection(baseUrl: current.normalizedURL, ticket: "test")
            appState.connection = connection
            appState.client = HermesClient(connection: connection, profile: "default")
            appState.widgetSettledCatalogOwner = WidgetWorkspaceID(dashboardID: current.id, profile: "default")
            appState.isConnecting = true

            XCTAssertTrue(appState.stageNewChatModel("queued-pick", provider: "custom"))
            let pick = try XCTUnwrap(appState.newChatModelDraft)
            appState.startNewChat()
            XCTAssertTrue(appState.showsPendingNewChat)
            XCTAssertNil(appState.newChatModelDraft)
            XCTAssertEqual(appState.currentModelDraft(id: pick.id), pick)
            XCTAssertEqual(ComposerInputs(appState, chat: appState).composerModel, "queued-pick")
            appState.isConnecting = false
            appState.isConnected = true
            guard await waitForLaunchCompletion(appState) else { return }

            XCTAssertEqual(appState.activeSessionId, "queued-new")
            XCTAssertNil(appState.currentModelDraft(id: pick.id), "The queued in-app launch consumed its own pick")
            XCTAssertEqual(appState.shownChat.newChatModelChoice, pick)
            XCTAssertEqual(ComposerInputs(appState, chat: appState).composerModel, "queued-pick")
            XCTAssertEqual(appState.composerFocusRequest?.sessionID, focuses ? "queued-new" : nil)

            appState.composerFocusRequest = nil
            appState.widgetSessionCreatorOverride = { _, _ in ("direct-new", "direct-new", "default") }
            appState.startNewChat()
            guard await waitForNewChatStart(appState) else { return }

            XCTAssertEqual(appState.activeSessionId, "direct-new")
            XCTAssertEqual(appState.composerFocusRequest?.sessionID, focuses ? "direct-new" : nil)
        }
    }

    /// The New Chat shortcut (Siri, Shortcuts, the Action Button; issue
    /// 2860) opens with the keyboard up on a phone too, waiting for the
    /// connection as a widget's New Chat does; a widget's keeps it down.
    func testNewChatShortcutFocusesItsComposerOnEveryDevice() async throws {
        let suite = "AppStateWidgetLaunchTests.shortcut-new-chat.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000c6")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])
        appState.newChatFocusesComposer = false
        appState.widgetSessionCreatorOverride = { _, _ in ("shortcut-new", "shortcut-new", "default") }
        _ = appState.handleScenePhase(.active)
        appState.showLogin = false
        let connection = HermesConnection(baseUrl: current.normalizedURL, ticket: "test")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.widgetSettledCatalogOwner = WidgetWorkspaceID(dashboardID: current.id, profile: "default")
        appState.isConnecting = true

        XCTAssertTrue(appState.startNewChatFromShortcut(profile: nil))
        appState.isConnecting = false
        appState.isConnected = true
        guard await waitForLaunchCompletion(appState) else { return }

        XCTAssertEqual(appState.activeSessionId, "shortcut-new")
        XCTAssertEqual(appState.composerFocusRequest?.sessionID, "shortcut-new")
        XCTAssertEqual(appState.newChatLaunchOrigin, .widget, "the next launch starts as a widget's")

        appState.composerFocusRequest = nil
        appState.widgetSessionCreatorOverride = { _, _ in ("widget-new", "widget-new", "default") }
        let link = try XCTUnwrap(WidgetLaunchLink(action: .newChat, workspace: WidgetWorkspaceID(dashboardID: current.id, profile: "default"), reference: nil))
        XCTAssertTrue(appState.routeWidgetLaunchURL(link.url))
        guard await waitForLaunchCompletion(appState) else { return }

        XCTAssertEqual(appState.activeSessionId, "widget-new")
        XCTAssertNil(appState.composerFocusRequest, "a widget's New Chat keeps the keyboard down")
    }

    /// A `conduit://new` link (issue 3389) is the New Chat shortcut's
    /// launch: the chat opens with the keyboard up, takes the link's title,
    /// and its text waits in the composer, unsent.
    func testNewChatLinkPutsItsTextInTheNewChatsComposer() async throws {
        let suite = "AppStateWidgetLaunchTests.new-chat-link.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000d1")
        let appState = try connectedLinkAppState(defaults: defaults, current: current, created: "link-new")
        var titles: [String] = []
        appState.newChatLinkTitleOverride = { titles.append($0) }
        appState.newChatLinkSendOverride = { _ in
            XCTFail("a link without send=1 sends nothing")
            return true
        }

        appState.openAppLink(.newChat(NewChatLink(text: "Plan the Lisbon trip", title: "Lisbon")))
        guard await waitForLaunchCompletion(appState) else { return }
        for _ in 0..<1_000 where titles.isEmpty { await Task.yield() }

        XCTAssertEqual(appState.activeSessionId, "link-new")
        XCTAssertEqual(appState.composerFocusRequest?.sessionID, "link-new", "the keyboard comes up, as for the shortcut")
        let restore = try XCTUnwrap(appState.composerRestoreRequests.last)
        XCTAssertEqual(restore.draft.text, "Plan the Lisbon trip")
        XCTAssertTrue(restore.focuses)
        XCTAssertNil(appState.newChatLinkConfirmation)
        XCTAssertEqual(titles, ["Lisbon"])
        XCTAssertNil(appState.newChatLinkLaunch)
    }

    /// `send=1` never sends unseen: the chat opens with its text in a
    /// Send / Edit alert, and only Send sends it (Eric 2026-11-27).
    func testNewChatLinkThatSendsAsksFirst() async throws {
        let suite = "AppStateWidgetLaunchTests.new-chat-link-send.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000d2")
        let appState = try connectedLinkAppState(defaults: defaults, current: current, created: "link-send")
        var sent: [String] = []
        appState.newChatLinkSendOverride = { sent.append($0); return true }

        appState.openAppLink(.newChat(NewChatLink(text: "Summarize my day", sends: true)))
        guard await waitForLaunchCompletion(appState) else { return }

        XCTAssertEqual(appState.activeSessionId, "link-send")
        XCTAssertTrue(sent.isEmpty, "nothing is sent before the user says so")
        XCTAssertTrue(appState.composerRestoreRequests.isEmpty)
        let confirmation = try XCTUnwrap(appState.newChatLinkConfirmation)
        XCTAssertEqual(confirmation.text, "Summarize my day")

        appState.sendNewChatLinkText(confirmation)
        for _ in 0..<1_000 where sent.isEmpty { await Task.yield() }
        XCTAssertEqual(sent, ["Summarize my day"])
        XCTAssertNil(appState.newChatLinkConfirmation)
    }

    /// A send Hermes refuses puts the text back in the chat's composer and
    /// says so there.
    func testNewChatLinkSendThatFailsLandsInTheComposer() async throws {
        let suite = "AppStateWidgetLaunchTests.new-chat-link-refused.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000d5")
        let appState = try connectedLinkAppState(defaults: defaults, current: current, created: "link-refused")
        var tries = 0
        appState.newChatLinkSendOverride = { _ in tries += 1; return false }

        appState.openAppLink(.newChat(NewChatLink(text: "Book a table", sends: true)))
        guard await waitForLaunchCompletion(appState) else { return }
        let confirmation = try XCTUnwrap(appState.newChatLinkConfirmation)
        appState.sendNewChatLinkText(confirmation)
        for _ in 0..<1_000 where appState.composerRestoreRequests.isEmpty { await Task.yield() }

        XCTAssertEqual(tries, 1)
        XCTAssertEqual(appState.composerRestoreRequests.last?.draft.text, "Book a table")
        XCTAssertEqual(appState.composerNotice, AppLocalization.string("Conduit couldn't send this, so it's in the composer. Send it when you're ready.", table: .chat))
    }

    /// Text too long for the sheet to show whole is never sent from it: it
    /// waits in the composer, where it can all be read.
    func testNewChatLinkTooLongToShowWaitsInTheComposer() async throws {
        let suite = "AppStateWidgetLaunchTests.new-chat-link-long.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000d6")
        let appState = try connectedLinkAppState(defaults: defaults, current: current, created: "link-long")
        appState.newChatLinkSendOverride = { _ in
            XCTFail("text the sheet can't show whole is never sent")
            return true
        }
        let long = String(repeating: "a", count: NewChatLinkConfirmation.maximumCharacters + 1)

        appState.openAppLink(.newChat(NewChatLink(text: long, sends: true)))
        guard await waitForLaunchCompletion(appState) else { return }

        XCTAssertNil(appState.newChatLinkConfirmation)
        XCTAssertEqual(appState.composerRestoreRequests.last?.draft.text, long)
    }

    /// Edit puts the text in the composer instead; Cancel drops it.
    func testNewChatLinkEditAndCancel() async throws {
        let suite = "AppStateWidgetLaunchTests.new-chat-link-edit.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000d3")
        let appState = try connectedLinkAppState(defaults: defaults, current: current, created: "link-edit")
        appState.newChatLinkSendOverride = { _ in
            XCTFail("Edit and Cancel send nothing")
            return true
        }

        appState.openAppLink(.newChat(NewChatLink(text: "Draft this", sends: true)))
        guard await waitForLaunchCompletion(appState) else { return }
        let confirmation = try XCTUnwrap(appState.newChatLinkConfirmation)
        appState.editNewChatLinkText(confirmation)
        XCTAssertNil(appState.newChatLinkConfirmation)
        XCTAssertEqual(appState.composerRestoreRequests.last?.draft.text, "Draft this")
        XCTAssertEqual(appState.composerRestoreRequests.last?.focuses, true)

        appState.composerRestoreRequests.removeAll()
        appState.newChatLinkConfirmation = confirmation
        appState.discardNewChatLinkText(confirmation)
        XCTAssertNil(appState.newChatLinkConfirmation)
        XCTAssertTrue(appState.composerRestoreRequests.isEmpty)
    }

    /// A link with no dashboard signed in starts nothing, as the shortcut.
    func testNewChatLinkWithNoDashboardStartsNothing() throws {
        let suite = "AppStateWidgetLaunchTests.new-chat-link-none.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000d4")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])
        appState.savedDashboardRegistry.activeDashboardID = nil

        appState.startNewChatFromLink(NewChatLink(text: "Hello"))
        XCTAssertFalse(appState.widgetLaunchCoordinator.hasPendingRequest)
        XCTAssertNil(appState.newChatLinkLaunch)
    }

    /// A link repeating the New Chat launch already on its way rides it,
    /// as the shortcut does: that launch goes on (one chat created, not a
    /// cancelled one and another), and the link's text lands in its chat.
    func testNewChatLinkRidesTheSameLaunchInFlight() async throws {
        let suite = "AppStateWidgetLaunchTests.new-chat-link-ride.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000d7")
        let appState = try connectedLinkAppState(defaults: defaults, current: current, created: "link-ride")
        let createEntered = WidgetLaunchTestGate()
        let createRelease = WidgetLaunchTestGate()
        var creations = 0
        appState.widgetSessionCreatorOverride = { _, _ in
            creations += 1
            await createEntered.signal()
            await createRelease.wait()
            return ("link-ride", "link-ride", "default")
        }

        XCTAssertTrue(appState.startNewChatFromShortcut(profile: nil))
        guard await waitForGate(createEntered, "the shortcut's launch never reached session creation", retryReadinessIn: appState) else { return }
        appState.openAppLink(.newChat(NewChatLink(text: "Hello")))
        await createRelease.signal()
        guard await waitForLaunchCompletion(appState) else { return }
        for _ in 0..<1_000 where appState.composerRestoreRequests.isEmpty { await Task.yield() }

        XCTAssertEqual(creations, 1, "the launch in flight goes on, never cancelled and started again")
        XCTAssertEqual(appState.activeSessionId, "link-ride")
        XCTAssertEqual(appState.composerRestoreRequests.last?.draft.text, "Hello")
        XCTAssertNil(appState.newChatLinkLaunch)
    }

    /// Send tapped after moving to another chat: the text goes back in the
    /// link's chat's draft, and the notice names that chat by the link's
    /// title, or "New chat" when it gave none.
    func testNewChatLinkSendFromAnotherChatNamesTheLinksChat() async throws {
        for title in ["Lisbon", nil] as [String?] {
            let suite = "AppStateWidgetLaunchTests.new-chat-link-moved.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000d9")
            let appState = try connectedLinkAppState(defaults: defaults, current: current, created: "link-moved")
            appState.newChatLinkTitleOverride = { _ in }
            appState.newChatLinkSendOverride = { _ in
                XCTFail("nothing is sent into another chat")
                return true
            }

            appState.openAppLink(.newChat(NewChatLink(text: "Book a table", title: title, sends: true)))
            guard await waitForLaunchCompletion(appState) else { return }
            let confirmation = try XCTUnwrap(appState.newChatLinkConfirmation)
            appState.activeSessionId = "another-chat"
            appState.sendNewChatLinkText(confirmation)

            XCTAssertEqual(appState.composerRestoreRequests.last?.draft.text, "Book a table")
            XCTAssertEqual(appState.composerRestoreRequests.last?.key, confirmation.key)
            let named = title ?? AppLocalization.string("New chat")
            XCTAssertEqual(appState.composerNotice, AppLocalization.string("Your message to “\(named)” wasn't sent. It's back in that chat's draft.", table: .chat))
        }
    }

    /// A shared draft's launch isn't ridden: its text would land over the
    /// link's, so the link starts nothing and the draft's launch goes on.
    func testNewChatLinkLeavesASharedDraftsLaunchAlone() throws {
        let suite = "AppStateWidgetLaunchTests.new-chat-link-draft.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000d8")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])

        XCTAssertTrue(appState.startNewChatFromShortcut(profile: nil))
        let inFlight = try XCTUnwrap(appState.widgetLaunchCoordinator.pendingLink)
        let draft = SharedDraftLaunch(envelopeID: UUID(), link: inFlight)
        appState.sharedDraftLaunch = draft
        appState.openAppLink(.newChat(NewChatLink(text: "Hello")))

        XCTAssertEqual(appState.widgetLaunchCoordinator.pendingLink, inFlight)
        XCTAssertEqual(appState.sharedDraftLaunch, draft)
        XCTAssertNil(appState.newChatLinkLaunch)
    }

    private func connectedLinkAppState(defaults: UserDefaults, current: SavedDashboard, created: String) throws -> AppState {
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])
        appState.newChatFocusesComposer = false
        appState.widgetSessionCreatorOverride = { _, _ in (created, created, "default") }
        _ = appState.handleScenePhase(.active)
        appState.showLogin = false
        let connection = HermesConnection(baseUrl: current.normalizedURL, ticket: "test")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.widgetSettledCatalogOwner = WidgetWorkspaceID(dashboardID: current.id, profile: "default")
        appState.isConnected = true
        return appState
    }

    /// With no dashboard signed in there's nothing to start it on; Conduit
    /// opens on its sign-in.
    func testNewChatShortcutWithNoDashboardStartsNothing() throws {
        let suite = "AppStateWidgetLaunchTests.shortcut-no-dashboard.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000c7")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])
        appState.savedDashboardRegistry.activeDashboardID = nil

        XCTAssertFalse(appState.startNewChatFromShortcut(profile: "work"))
        XCTAssertFalse(appState.widgetLaunchCoordinator.hasPendingRequest)
    }

    /// The Profile parameter names the profile its New Chat starts in, on
    /// the dashboard in use (the launch's own switch takes it there); left
    /// empty, it's the profile on screen.
    func testNewChatShortcutStartsInTheProfileItNames() throws {
        let suite = "AppStateWidgetLaunchTests.shortcut-profile.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000c8")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])

        XCTAssertTrue(appState.startNewChatFromShortcut(profile: " work "))
        XCTAssertEqual(appState.widgetLaunchCoordinator.pendingLink?.action, .newChat)
        XCTAssertEqual(appState.widgetLaunchCoordinator.pendingLink?.workspace,
                       WidgetWorkspaceID(dashboardID: current.id, profile: "work"))
        XCTAssertEqual(appState.newChatLaunchOrigin, .shortcut)

        XCTAssertTrue(appState.startNewChatFromShortcut(profile: ""))
        XCTAssertEqual(appState.widgetLaunchCoordinator.pendingLink?.workspace,
                       WidgetWorkspaceID(dashboardID: current.id, profile: appState.activeProfile))
    }

    /// A shortcut run while a widget's New Chat for the same workspace is
    /// being created adds nothing to it: that launch keeps its own origin,
    /// so its keyboard stays down (#2863's review).
    func testNewChatShortcutRepeatingAWidgetsLaunchKeepsTheWidgetsOrigin() async throws {
        let suite = "AppStateWidgetLaunchTests.shortcut-coalesce.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000ca")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])
        appState.newChatFocusesComposer = false
        let createEntered = WidgetLaunchTestGate()
        let createRelease = WidgetLaunchTestGate()
        appState.widgetSessionCreatorOverride = { _, _ in
            await createEntered.signal()
            await createRelease.wait()
            return ("widget-new", "widget-new", "default")
        }
        _ = appState.handleScenePhase(.active)
        appState.showLogin = false
        let connection = HermesConnection(baseUrl: current.normalizedURL, ticket: "test")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.widgetSettledCatalogOwner = WidgetWorkspaceID(dashboardID: current.id, profile: "default")
        appState.isConnected = true

        let link = try XCTUnwrap(WidgetLaunchLink(action: .newChat, workspace: WidgetWorkspaceID(dashboardID: current.id, profile: "default"), reference: nil))
        XCTAssertTrue(appState.routeWidgetLaunchURL(link.url))
        guard await waitForGate(createEntered, "the widget's New Chat never reached session creation", retryReadinessIn: appState) else { return }

        XCTAssertTrue(appState.startNewChatFromShortcut(profile: nil))
        XCTAssertEqual(appState.newChatLaunchOrigin, .widget)
        await createRelease.signal()
        guard await waitForLaunchCompletion(appState) else { return }

        XCTAssertEqual(appState.activeSessionId, "widget-new")
        XCTAssertNil(appState.composerFocusRequest, "the widget's launch keeps the keyboard down")
    }

    /// The mirror (issue 2870): a widget's New Chat tapped while the
    /// shortcut's is being created goes on as the shortcut's, keyboard up.
    func testAWidgetRepeatingAShortcutsNewChatKeepsTheShortcutsOrigin() async throws {
        let suite = "AppStateWidgetLaunchTests.widget-coalesce.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000cb")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])
        appState.newChatFocusesComposer = false
        let createEntered = WidgetLaunchTestGate()
        let createRelease = WidgetLaunchTestGate()
        appState.widgetSessionCreatorOverride = { _, _ in
            await createEntered.signal()
            await createRelease.wait()
            return ("shortcut-new", "shortcut-new", "default")
        }
        _ = appState.handleScenePhase(.active)
        appState.showLogin = false
        let connection = HermesConnection(baseUrl: current.normalizedURL, ticket: "test")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.widgetSettledCatalogOwner = WidgetWorkspaceID(dashboardID: current.id, profile: "default")
        appState.isConnected = true

        XCTAssertTrue(appState.startNewChatFromShortcut(profile: nil))
        guard await waitForGate(createEntered, "the shortcut's New Chat never reached session creation", retryReadinessIn: appState) else { return }

        let link = try XCTUnwrap(WidgetLaunchLink(action: .newChat, workspace: WidgetWorkspaceID(dashboardID: current.id, profile: "default"), reference: nil))
        XCTAssertTrue(appState.routeWidgetLaunchURL(link.url))
        XCTAssertEqual(appState.newChatLaunchOrigin, .shortcut)
        await createRelease.signal()
        guard await waitForLaunchCompletion(appState) else { return }

        XCTAssertEqual(appState.activeSessionId, "shortcut-new")
        XCTAssertEqual(appState.composerFocusRequest?.sessionID, "shortcut-new", "the shortcut's launch brings the keyboard up")
    }

    /// A Voice Message tapped while the shortcut's New Chat is being made
    /// (issue 3826, #4353): one chat, and it records rather than bringing
    /// the keyboard up, where any other repeat keeps the first launch's
    /// origin.
    func testAVoiceMessageRepeatingANewChatInFlightRecordsInIt() async throws {
        let suite = "AppStateWidgetLaunchTests.voice-coalesce.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000cc")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])
        appState.newChatFocusesComposer = false
        // The microphone is refused, so nothing records; the chat it was
        // asked for is read as it asks.
        var recorder: VoiceMessageRecorder?
        var askedFor: String?
        recorder = VoiceMessageRecorder(authorize: {
            askedFor = recorder?.sessionID
            return false
        })
        appState.voiceMessageLaunchRecorder = recorder
        let createEntered = WidgetLaunchTestGate()
        let createRelease = WidgetLaunchTestGate()
        var creations = 0
        appState.widgetSessionCreatorOverride = { _, _ in
            creations += 1
            await createEntered.signal()
            await createRelease.wait()
            return ("voice-new", "voice-new", "default")
        }
        _ = appState.handleScenePhase(.active)
        appState.showLogin = false
        let connection = HermesConnection(baseUrl: current.normalizedURL, ticket: "test")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.widgetSettledCatalogOwner = WidgetWorkspaceID(dashboardID: current.id, profile: "default")
        appState.isConnected = true

        XCTAssertTrue(appState.startNewChatFromShortcut(profile: nil))
        guard await waitForGate(createEntered, "the shortcut's New Chat never reached session creation", retryReadinessIn: appState) else { return }

        XCTAssertTrue(appState.startVoiceMessageFromShortcut(profile: nil))
        XCTAssertEqual(appState.newChatLaunchOrigin, .voiceMessage)
        await createRelease.signal()
        guard await waitForLaunchCompletion(appState) else { return }
        for _ in 0..<1_000 where askedFor == nil { await Task.yield() }

        XCTAssertEqual(creations, 1, "one chat")
        XCTAssertEqual(appState.activeSessionId, "voice-new")
        XCTAssertNil(appState.composerFocusRequest, "it records instead of bringing the keyboard up")
        XCTAssertEqual(askedFor, "voice-new", "the recording is asked for the chat the launch made")
    }

    /// A Voice Message tapped while a `conduit://new` link's New Chat is
    /// being made (issue 4356): the chat opens with the link's text and the
    /// keyboard up, as the link asked, and records nothing on top of it.
    func testAVoiceMessageRepeatingALinksNewChatInFlightKeepsTheLinksText() async throws {
        let suite = "AppStateWidgetLaunchTests.voice-link-coalesce.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000cd")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])
        var recorder: VoiceMessageRecorder?
        var askedFor: String?
        recorder = VoiceMessageRecorder(authorize: {
            askedFor = recorder?.sessionID
            return false
        })
        appState.voiceMessageLaunchRecorder = recorder
        appState.newChatLinkTitleOverride = { _ in }
        appState.newChatLinkSendOverride = { _ in
            XCTFail("a link without send=1 sends nothing")
            return true
        }
        let createEntered = WidgetLaunchTestGate()
        let createRelease = WidgetLaunchTestGate()
        var creations = 0
        appState.widgetSessionCreatorOverride = { _, _ in
            creations += 1
            await createEntered.signal()
            await createRelease.wait()
            return ("link-new", "link-new", "default")
        }
        _ = appState.handleScenePhase(.active)
        appState.showLogin = false
        let connection = HermesConnection(baseUrl: current.normalizedURL, ticket: "test")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.widgetSettledCatalogOwner = WidgetWorkspaceID(dashboardID: current.id, profile: "default")
        appState.isConnected = true

        appState.openAppLink(.newChat(NewChatLink(text: "Plan the Lisbon trip", title: "Lisbon")))
        guard await waitForGate(createEntered, "the link's New Chat never reached session creation", retryReadinessIn: appState) else { return }

        XCTAssertTrue(appState.startVoiceMessageFromShortcut(profile: nil))
        XCTAssertEqual(appState.newChatLaunchOrigin, .shortcut, "the link's launch keeps its origin")
        await createRelease.signal()
        guard await waitForLaunchCompletion(appState) else { return }
        for _ in 0..<1_000 where appState.newChatLinkLaunch != nil { await Task.yield() }
        for _ in 0..<200 { await Task.yield() }

        XCTAssertEqual(creations, 1, "one chat")
        XCTAssertEqual(appState.activeSessionId, "link-new")
        XCTAssertEqual(appState.composerRestoreRequests.last?.draft.text, "Plan the Lisbon trip")
        XCTAssertEqual(appState.composerFocusRequest?.sessionID, "link-new", "the keyboard comes up, as the link asks")
        XCTAssertNil(askedFor, "nothing records on top of the link's text")
    }

    /// A `conduit://new` link with text riding a Voice Message's New Chat
    /// (issue 4356, #4369's review): the text is what was asked for last, so
    /// the chat opens with it and the keyboard up, and records nothing.
    func testALinkRidingAVoiceMessagesNewChatOpensWithItsText() async throws {
        let suite = "AppStateWidgetLaunchTests.link-voice-coalesce.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000ce")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])
        var recorder: VoiceMessageRecorder?
        var askedFor: String?
        recorder = VoiceMessageRecorder(authorize: {
            askedFor = recorder?.sessionID
            return false
        })
        appState.voiceMessageLaunchRecorder = recorder
        appState.newChatLinkTitleOverride = { _ in }
        appState.newChatLinkSendOverride = { _ in
            XCTFail("a link without send=1 sends nothing")
            return true
        }
        let createEntered = WidgetLaunchTestGate()
        let createRelease = WidgetLaunchTestGate()
        var creations = 0
        appState.widgetSessionCreatorOverride = { _, _ in
            creations += 1
            await createEntered.signal()
            await createRelease.wait()
            return ("link-new", "link-new", "default")
        }
        _ = appState.handleScenePhase(.active)
        appState.showLogin = false
        let connection = HermesConnection(baseUrl: current.normalizedURL, ticket: "test")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.widgetSettledCatalogOwner = WidgetWorkspaceID(dashboardID: current.id, profile: "default")
        appState.isConnected = true

        XCTAssertTrue(appState.startVoiceMessageFromShortcut(profile: nil))
        guard await waitForGate(createEntered, "the Voice Message's New Chat never reached session creation", retryReadinessIn: appState) else { return }

        appState.openAppLink(.newChat(NewChatLink(text: "Plan the Lisbon trip", title: "Lisbon")))
        XCTAssertEqual(appState.newChatLaunchOrigin, .shortcut, "the link's text makes the launch the link's")
        await createRelease.signal()
        guard await waitForLaunchCompletion(appState) else { return }
        for _ in 0..<1_000 where appState.newChatLinkLaunch != nil { await Task.yield() }
        for _ in 0..<200 { await Task.yield() }

        XCTAssertEqual(creations, 1, "one chat")
        XCTAssertEqual(appState.activeSessionId, "link-new")
        XCTAssertEqual(appState.composerRestoreRequests.last?.draft.text, "Plan the Lisbon trip")
        XCTAssertEqual(appState.composerFocusRequest?.sessionID, "link-new", "the keyboard comes up, as the link asks")
        XCTAssertNil(askedFor, "nothing records on top of the link's text")
        XCTAssertNil(appState.newChatLinkLaunch)
    }

    /// During a call the shortcut's New Chat is refused, as a widget's is,
    /// in words about the call rather than another workspace or a widget.
    func testNewChatShortcutDuringACallSaysToEndTheCall() async throws {
        let suite = "AppStateWidgetLaunchTests.shortcut-call.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000c9")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])
        _ = appState.handleScenePhase(.active)
        appState.showLogin = false
        appState.connection = HermesConnection(baseUrl: current.normalizedURL, ticket: "test")
        appState.isConnected = true
        appState.showVoiceSheet = true
        XCTAssertTrue(appState.isVoiceCallInProgress)

        XCTAssertTrue(appState.startNewChatFromShortcut(profile: nil))
        guard await waitForLaunchCompletion(appState) else { return }

        XCTAssertEqual(appState.errorMessage, AppLocalization.string("End the call to start a new chat."))
        XCTAssertEqual(appState.pinSyncNotice?.message, AppLocalization.string("End the call to start a new chat."),
                       "a notice says it over the call's screen too")
        XCTAssertNil(appState.composerFocusRequest)
    }

    /// A chat that came on screen while New Chat was being created (a
    /// notification, a list tap) isn't the new chat, and keeps its keyboard
    /// down even though the open chat changed.
    func testNewChatDoesNotFocusAChatOpenedWhileItWasCreated() async throws {
        struct CreateRefused: Error {}
        let suite = "AppStateWidgetLaunchTests.new-chat-focus-race.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = dashboard("Current", id: "00000000-0000-0000-0000-0000000000c5")
        let appState = makeAppState(defaults: defaults, active: current, dashboards: [current])
        appState.newChatFocusesComposer = true
        _ = appState.handleScenePhase(.active)
        appState.showLogin = false
        let connection = HermesConnection(baseUrl: current.normalizedURL, ticket: "test")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.isConnected = true
        appState.activeSessionId = "earlier-new"
        appState.shownChat.newChatOpenedSessionID = "earlier-new"
        appState.widgetSessionCreatorOverride = { [weak appState] _, _ in
            appState?.activeSessionId = "opened-meanwhile"
            throw CreateRefused()
        }

        appState.startNewChat()
        guard await waitForNewChatStart(appState) else { return }

        XCTAssertEqual(appState.activeSessionId, "opened-meanwhile")
        XCTAssertNil(appState.composerFocusRequest)
    }

    private func waitForNewChatStart(_ appState: AppState) async -> Bool {
        for _ in 0..<10_000 {
            if !appState.isStartingNewChat { return true }
            await Task.yield()
        }
        XCTFail("New Chat did not finish before the deterministic wait budget ended")
        return false
    }

    private func waitForLaunchCompletion(_ appState: AppState) async -> Bool {
        for _ in 0..<10_000 {
            if !appState.widgetLaunchCoordinator.hasPendingRequest { return true }
            await Task.yield()
        }
        XCTFail("widget launch did not complete before the deterministic wait budget ended")
        return false
    }

    private func dashboard(_ label: String, id: String) -> SavedDashboard {
        SavedDashboard(
            id: UUID(uuidString: id)!,
            label: label,
            normalizedURL: "https://\(label.lowercased()).example"
        )
    }

    private func makeAppState(defaults: UserDefaults, active: SavedDashboard, dashboards: [SavedDashboard]) -> AppState {
        AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: active.id, dashboards: dashboards),
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
    }
}

@MainActor
private final class SuspendedWidgetVoiceConfigurationRequester: VoiceConfigurationRequesting {
    let entered = WidgetLaunchTestGate()
    let release = WidgetLaunchTestGate()
    private var hasSuspendedFirstRequest = false

    func requestJSON(path: String, method: String, body: [String: Any]?) async throws -> [String: Any] {
        if !hasSuspendedFirstRequest {
            hasSuspendedFirstRequest = true
            await entered.signal()
            await release.wait()
        }
        return [:]
    }
}

@MainActor
/// Holds a test step until signaled; shared with the shared-draft tests.
final class WidgetLaunchTestGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    var isSignaled: Bool { isOpen }

    func signal() async {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}
