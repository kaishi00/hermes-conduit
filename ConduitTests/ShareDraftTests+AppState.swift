import XCTest
@testable import Conduit

/// Picking up a draft shared from another app (#812): which chat it opens,
/// what lands in the composer, and that nothing is sent. Part of
/// ShareDraftTests (one class keeps the planner's lanes within their
/// batch policy); `root` is that class's scratch folder.
extension ShareDraftTests {
    private var home: SavedDashboard {
        SavedDashboard(id: UUID(uuidString: "00000000-0000-0000-0000-0000000081a1")!, label: "Home", normalizedURL: "https://home.example")
    }
    private var work: SavedDashboard {
        SavedDashboard(id: UUID(uuidString: "00000000-0000-0000-0000-0000000081a2")!, label: "Work", normalizedURL: "https://work.example")
    }

    private var inbox: ShareDraftInbox { ShareDraftInbox(directory: root.appendingPathComponent("ShareInbox")) }

    /// Connected to `active`, its catalog settled, new chats created as
    /// `created`.
    @MainActor
    private func makeAppState(active: SavedDashboard, dashboards: [SavedDashboard], created: String? = "shared-new") throws -> AppState {
        let defaults = makeScratchDefaults("ShareDraftTests")
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: active.id, dashboards: dashboards),
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        appState.shareDraftInboxOverride = inbox
        appState.shareDraftSettingsDefaultsOverride = defaults
        if let created {
            appState.widgetSessionCreatorOverride = { _, _ in (created, created, "default") }
        } else {
            struct CreateRefused: Error {}
            appState.widgetSessionCreatorOverride = { _, _ in throw CreateRefused() }
        }
        appState.widgetSettledCatalogOwner = WidgetWorkspaceID(dashboardID: active.id, profile: "default")
        // On screen before it connects, as the widget launch tests do: the
        // inbox is empty, so this picks nothing up.
        _ = appState.handleScenePhase(.active)
        appState.showLogin = false
        let connection = HermesConnection(baseUrl: active.normalizedURL, ticket: "test")
        appState.connection = connection
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.isConnected = true
        return appState
    }

    @MainActor
    @discardableResult
    private func share(
        workspace: WidgetWorkspaceID?,
        target: ShareDraftTarget = .newChat,
        text: String = "Read this: https://example.com/a",
        file: Data? = Data("hello".utf8),
        createdAt: Date = Date(),
        action: ShareDraftAction = .chat
    ) throws -> ShareDraftEnvelope {
        let staging = try inbox.beginStaging()
        var attachments: [ShareDraftAttachment] = []
        if let file {
            try file.write(to: staging.url.appendingPathComponent("1.txt"))
            attachments = [ShareDraftAttachment(storedName: "1.txt", displayName: "notes.txt", typeIdentifier: "public.plain-text", byteCount: Int64(file.count))]
        }
        let envelope = ShareDraftEnvelope(createdAt: createdAt, workspace: workspace, target: target, text: text, attachments: attachments, action: action)
        try inbox.commit(envelope, from: staging)
        return envelope
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool, _ message: String) async -> Bool {
        for _ in 0..<20_000 {
            if condition() { return true }
            await Task.yield()
        }
        XCTFail(message)
        return false
    }

    @MainActor
    private func waitForDelivery(_ appState: AppState) async -> Bool {
        await waitUntil({
            appState.sharedDraftLaunch == nil && !appState.isDeliveringSharedDraft
                && !appState.widgetLaunchCoordinator.hasPendingRequest
        }, "the shared draft was not delivered")
    }

    // MARK: -

    @MainActor
    func testSharedDraftForANewChatOpensOneWithTheDraftInItsComposer() async throws {
        let appState = try makeAppState(active: home, dashboards: [home])
        let envelope = try share(workspace: WidgetWorkspaceID(dashboardID: home.id, profile: "default"))
        appState.pickUpSharedDrafts()
        XCTAssertEqual(appState.sharedDraftLaunch?.envelopeID, envelope.id)

        guard await waitForDelivery(appState) else { return }

        XCTAssertEqual(appState.activeSessionId, "shared-new")
        let request = try XCTUnwrap(appState.composerRestoreRequests.last)
        XCTAssertEqual(request.dashboardID, home.id)
        XCTAssertEqual(request.key, appState.composerDraftKeyOnScreen)
        XCTAssertEqual(request.draft.text, envelope.text)
        XCTAssertEqual(request.draft.attachments.map(\.name), ["notes.txt"])
        XCTAssertFalse(request.focuses)
        let staged = try XCTUnwrap(URL(string: try XCTUnwrap(request.draft.attachments.first).uri))
        XCTAssertEqual(try Data(contentsOf: staged), Data("hello".utf8), "the file moved into the composer's staging folder")
        XCTAssertFalse(staged.path.hasPrefix(root.path))
        XCTAssertEqual(appState.composerNotice, AppLocalization.string("Shared from another app. Review it, then send it."))
        XCTAssertNotEqual(appState.errorMessage, AppLocalization.string("Conduit couldn't open the chat you picked, so the shared draft is in this one."))
        XCTAssertTrue(appState.messages.isEmpty, "nothing is sent")
        XCTAssertNil(appState.pendingComposerSend, "nothing waits to be sent either")
        XCTAssertEqual(request.sharedDraftID, envelope.id)
        XCTAssertEqual(inbox.pending().map(\.envelope.id), [envelope.id], "kept until the composer has it")
        appState.pickUpSharedDrafts()
        XCTAssertNil(appState.sharedDraftLaunch, "a draft already on its way to the composer isn't opened again")
        XCTAssertNotNil(openingMark(appState), "marked as opening until the composer has it")
        appState.consumeComposerRestoreRequest(request.id)
        XCTAssertTrue(inbox.pending().isEmpty, "the draft left the inbox")
        XCTAssertNil(openingMark(appState), "the composer has it: the mark goes")
        try? FileManager.default.removeItem(at: staged)
    }

    @MainActor
    private func openingMark(_ appState: AppState) -> [String: String]? {
        appState.defaults.dictionary(forKey: AppState.sharedDraftOpeningKey) as? [String: String]
    }

    @MainActor
    func testADraftAnEarlierRunWasOpeningIsSetAsideNotOpenedAgain() async throws {
        let appState = try makeAppState(active: home, dashboards: [home])
        let stuck = try share(workspace: WidgetWorkspaceID(dashboardID: home.id, profile: "default"), createdAt: Date().addingTimeInterval(-60))
        let next = try share(workspace: WidgetWorkspaceID(dashboardID: home.id, profile: "default"))
        // An earlier run was opening it when iOS killed it (issue 4482).
        appState.defaults.set(["draft": stuck.id.uuidString, "run": UUID().uuidString], forKey: AppState.sharedDraftOpeningKey)

        appState.pickUpSharedDrafts()

        XCTAssertEqual(inbox.pending().map(\.envelope.id), [next.id], "the draft that stopped Conduit is let go")
        XCTAssertEqual(appState.sharedDraftLaunch?.envelopeID, next.id, "the next draft opens as usual")
        XCTAssertEqual(appState.errorMessage, AppLocalization.string("Conduit stopped while opening what you shared from another app, so it let that go. Share it again if you still need it."))
        XCTAssertEqual(openingMark(appState)?["draft"], next.id.uuidString)
        XCTAssertEqual(openingMark(appState)?["run"], appState.sharedDraftRunID.uuidString)
        guard await waitForDelivery(appState) else { return }
        XCTAssertEqual(appState.composerRestoreRequests.last?.sharedDraftID, next.id)
    }

    @MainActor
    func testGoingToTheBackgroundMidDeliveryClearsTheMarkAndOpensNothingMore() async throws {
        let appState = try makeAppState(active: home, dashboards: [home])
        let first = try share(workspace: WidgetWorkspaceID(dashboardID: home.id, profile: "default"), createdAt: Date().addingTimeInterval(-60))
        _ = try share(workspace: WidgetWorkspaceID(dashboardID: home.id, profile: "default"))
        appState.pickUpSharedDrafts()
        XCTAssertEqual(appState.sharedDraftLaunch?.envelopeID, first.id)
        guard await waitUntil({ appState.isDeliveringSharedDraft || appState.sharedDraftLaunch == nil }, "the launch did not end") else { return }

        _ = appState.handleScenePhase(.background)
        XCTAssertNil(openingMark(appState), "left cleanly, so iOS ending the suspended app sets nothing aside")

        guard await waitForDelivery(appState) else { return }
        XCTAssertNil(appState.sharedDraftLaunch, "the next draft waits until Conduit is on screen")
        XCTAssertNil(openingMark(appState))
    }

    @MainActor
    func testThisRunsOwnOpeningMarkDoesNotSetTheDraftAside() throws {
        let appState = try makeAppState(active: home, dashboards: [home])
        appState.isConnected = false
        appState.isConnecting = true
        let envelope = try share(workspace: WidgetWorkspaceID(dashboardID: home.id, profile: "default"))
        appState.pickUpSharedDrafts()
        XCTAssertEqual(appState.sharedDraftLaunch?.envelopeID, envelope.id)
        // The launch let go without ending, so the next pickup reaches the
        // set-aside check with this run's own mark in place.
        appState.sharedDraftLaunch = nil
        appState.widgetLaunchCoordinator.supersede()

        appState.pickUpSharedDrafts()

        XCTAssertEqual(inbox.pending().map(\.envelope.id), [envelope.id], "this run's own mark never sets its draft aside")
        XCTAssertEqual(appState.sharedDraftLaunch?.envelopeID, envelope.id, "and the same run opens it again")
        XCTAssertNil(appState.errorMessage)
    }

    /// A sign-out's `forgetDrafts` drops the dashboard's shared drafts on
    /// their way to a composer and clears their own opening mark, never
    /// another draft's (issue 4533).
    @MainActor
    func testForgettingADashboardsDraftsClearsOnlyTheirOwnOpeningMark() async throws {
        let appState = try makeAppState(active: home, dashboards: [home])
        let delivered = try share(workspace: WidgetWorkspaceID(dashboardID: home.id, profile: "default"))
        appState.pickUpSharedDrafts()
        guard await waitForDelivery(appState) else { return }
        let request = try XCTUnwrap(appState.composerRestoreRequests.last)
        XCTAssertEqual(request.sharedDraftID, delivered.id)
        XCTAssertEqual(openingMark(appState)?["draft"], delivered.id.uuidString)
        defer { request.draft.attachments.compactMap { URL(string: $0.uri) }.forEach { try? FileManager.default.removeItem(at: $0) } }

        // Another draft starts opening: the mark is now its.
        let next = UUID()
        appState.noteSharedDraftOpening(next)
        appState.forgetDrafts(ofDashboard: home.id)
        XCTAssertFalse(appState.composerRestoreRequests.contains { $0.dashboardID == home.id })
        XCTAssertEqual(openingMark(appState)?["draft"], next.uuidString, "the other draft's mark stays")

        // With only its own draft opening, the mark goes with it.
        appState.sharedDraftOpeningEnded(next)
        inbox.remove(id: delivered.id)
        let second = try share(workspace: WidgetWorkspaceID(dashboardID: home.id, profile: "default"))
        appState.pickUpSharedDrafts()
        guard await waitForDelivery(appState) else { return }
        let secondRequest = try XCTUnwrap(appState.composerRestoreRequests.last)
        defer { secondRequest.draft.attachments.compactMap { URL(string: $0.uri) }.forEach { try? FileManager.default.removeItem(at: $0) } }
        XCTAssertEqual(openingMark(appState)?["draft"], second.id.uuidString)
        appState.forgetDrafts(ofDashboard: home.id)
        XCTAssertNil(openingMark(appState), "its own mark goes with the dropped request")
    }

    @MainActor
    func testAMarkForADraftAlreadyGoneIsClearedQuietly() throws {
        let appState = try makeAppState(active: home, dashboards: [home])
        appState.defaults.set(["draft": UUID().uuidString, "run": UUID().uuidString], forKey: AppState.sharedDraftOpeningKey)
        let envelope = try share(workspace: WidgetWorkspaceID(dashboardID: home.id, profile: "default"))

        appState.pickUpSharedDrafts()

        XCTAssertEqual(appState.sharedDraftLaunch?.envelopeID, envelope.id)
        XCTAssertNil(appState.errorMessage)
        XCTAssertEqual(openingMark(appState)?["draft"], envelope.id.uuidString)
    }

    @MainActor
    func testSortItOutAndRememberItAreSentInANewChatWithTheirInstruction() async throws {
        for action in [ShareDraftAction.sortOut, .remember] {
            let appState = try makeAppState(active: home, dashboards: [home])
            var sent: [(String, [String])] = []
            appState.sharedDraftSendOverride = { text, attachments in
                sent.append((text, attachments.map(\.name)))
                attachments.compactMap { URL(string: $0.uri) }.forEach { try? FileManager.default.removeItem(at: $0) }
                return true
            }
            let envelope = try share(workspace: WidgetWorkspaceID(dashboardID: home.id, profile: "default"),
                                     text: "Dentist Tuesday 3pm", action: action)
            appState.pickUpSharedDrafts()

            guard await waitForDelivery(appState) else { return }

            XCTAssertEqual(appState.activeSessionId, "shared-new")
            XCTAssertEqual(sent.count, 1, "\(action)")
            XCTAssertEqual(sent.first?.0, AppState.sharedDraftPrompt(action, text: envelope.text))
            XCTAssertTrue(sent.first?.0.hasSuffix("\n\nDentist Tuesday 3pm") == true, "the instruction, then what was shared")
            XCTAssertEqual(sent.first?.1, ["notes.txt"])
            XCTAssertTrue(appState.composerRestoreRequests.isEmpty, "nothing left in the composer")
            XCTAssertTrue(inbox.pending().isEmpty, "the draft left the inbox once it was sent")
        }
        XCTAssertEqual(AppState.sharedDraftPrompt(.chat, text: "as is"), "as is")
        XCTAssertFalse(AppState.sharedDraftPrompt(.remember, text: "  ").hasSuffix("\n"), "nothing shared but files: the instruction alone")
    }

    @MainActor
    func testASortItOutThatCantBeSentLandsInTheComposerAndSaysSo() async throws {
        let appState = try makeAppState(active: home, dashboards: [home])
        appState.sharedDraftSendOverride = { _, _ in false }
        let envelope = try share(workspace: WidgetWorkspaceID(dashboardID: home.id, profile: "default"), action: .sortOut)
        appState.pickUpSharedDrafts()

        guard await waitForDelivery(appState) else { return }

        let request = try XCTUnwrap(appState.composerRestoreRequests.last)
        XCTAssertEqual(request.draft.text, AppState.sharedDraftPrompt(.sortOut, text: envelope.text), "ready to send as it was")
        XCTAssertEqual(request.draft.attachments.map(\.name), ["notes.txt"])
        XCTAssertEqual(appState.composerNotice, AppLocalization.string("Conduit couldn't send what you shared, so it's in the composer. Send it when you're ready.", table: .chat))
        appState.consumeComposerRestoreRequest(request.id)
        XCTAssertTrue(inbox.pending().isEmpty)
        request.draft.attachments.compactMap { URL(string: $0.uri) }.forEach { try? FileManager.default.removeItem(at: $0) }
    }

    @MainActor
    func testAFailedSendAfterTheUserMovedOnGoesBackToItsOwnChat() async throws {
        let appState = try makeAppState(active: home, dashboards: [home])
        var keyAtSend: ComposerDraftKey?
        var titleAtSend = ""
        appState.sharedDraftSendOverride = { _, _ in
            keyAtSend = appState.composerDraftKeyOnScreen
            titleAtSend = appState.displayedChatTitle
            // The user opens another chat while the share uploads.
            appState.activeSessionId = "elsewhere"
            return false
        }
        let envelope = try share(workspace: WidgetWorkspaceID(dashboardID: home.id, profile: "default"), action: .remember)
        // Its file is gone before pickup, so the share has a warning to give.
        let folder = try XCTUnwrap(inbox.pending(id: envelope.id)?.folder)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("1.txt"))
        appState.pickUpSharedDrafts()

        guard await waitForDelivery(appState) else { return }

        let request = try XCTUnwrap(appState.composerRestoreRequests.last)
        XCTAssertEqual(request.key, keyAtSend, "back in the new chat it was sent from")
        XCTAssertFalse(appState.composerDraftKeysAreSameChat(request.key, appState.composerDraftKeyOnScreen))
        XCTAssertNotEqual(appState.composerNotice, AppLocalization.string("Conduit couldn't send what you shared, so it's in the composer. Send it when you're ready.", table: .chat),
                          "the chat on screen isn't told about another chat's share")
        let named = titleAtSend.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? AppLocalization.string("New chat") : titleAtSend
        XCTAssertEqual(appState.composerNotice,
                       AppLocalization.string("Your message to “\(named)” wasn't sent. It's back in that chat's draft.", table: .chat),
                       "it says which chat holds the draft")
        // The test's own catalog read can fail (not connected): only the
        // share's warnings count here.
        let shareWarnings = [
            AppLocalization.string("Conduit couldn't open the chat you picked, so the shared draft is in this one."),
            AppLocalization.string("Could not prepare \("notes.txt") for upload."),
        ]
        XCTAssertFalse(shareWarnings.contains { appState.errorMessage?.contains($0) == true }, "no file warning on the other chat")
        appState.consumeComposerRestoreRequest(request.id)
        request.draft.attachments.compactMap { URL(string: $0.uri) }.forEach { try? FileManager.default.removeItem(at: $0) }
    }

    @MainActor
    func testARememberItWhoseChatCantOpenIsNotSentIntoTheChatOnScreen() async throws {
        let appState = try makeAppState(active: home, dashboards: [home], created: nil)
        appState.activeSessionId = "open-chat"
        var sends = 0
        appState.sharedDraftSendOverride = { _, _ in sends += 1; return true }
        let envelope = try share(workspace: WidgetWorkspaceID(dashboardID: home.id, profile: "default"), file: nil, action: .remember)
        appState.pickUpSharedDrafts()

        guard await waitForDelivery(appState) else { return }

        XCTAssertEqual(sends, 0)
        XCTAssertEqual(appState.activeSessionId, "open-chat")
        XCTAssertEqual(appState.composerRestoreRequests.last?.draft.text, AppState.sharedDraftPrompt(.remember, text: envelope.text))
        XCTAssertEqual(appState.errorMessage, AppLocalization.string("Conduit couldn't open the chat you picked, so the shared draft is in this one."))
        appState.consumeComposerRestoreRequest(try XCTUnwrap(appState.composerRestoreRequests.last).id)
    }

    @MainActor
    func testAChatThatCantOpenLeavesTheDraftInTheChatOnScreenAndSaysSo() async throws {
        let appState = try makeAppState(active: home, dashboards: [home], created: nil)
        appState.activeSessionId = "open-chat"
        try share(workspace: WidgetWorkspaceID(dashboardID: home.id, profile: "default"), file: nil)
        appState.pickUpSharedDrafts()

        guard await waitForDelivery(appState) else { return }

        XCTAssertEqual(appState.activeSessionId, "open-chat")
        XCTAssertEqual(appState.composerRestoreRequests.last?.draft.text, "Read this: https://example.com/a")
        XCTAssertEqual(appState.composerRestoreRequests.last?.key, appState.composerDraftKeyOnScreen)
        XCTAssertEqual(
            appState.errorMessage,
            AppLocalization.string("Conduit couldn't open the chat you picked, so the shared draft is in this one."),
            "the share's own words, not the widget's"
        )
        appState.consumeComposerRestoreRequest(try XCTUnwrap(appState.composerRestoreRequests.last).id)
        XCTAssertTrue(inbox.pending().isEmpty)
    }

    @MainActor
    func testADraftWithoutADashboardAsksWhenThereAreSeveral() async throws {
        let appState = try makeAppState(active: home, dashboards: [home, work])
        let envelope = try share(workspace: nil)

        appState.pickUpSharedDrafts()

        let choice = try XCTUnwrap(appState.sharedDraftChoice)
        XCTAssertEqual(choice.id, envelope.id)
        XCTAssertEqual(choice.dashboards.map(\.id), [home.id, work.id])
        XCTAssertNil(appState.sharedDraftLaunch, "nothing opens until the user picks")

        // Put off, it isn't asked about again until Conduit next comes up,
        // and it isn't lost.
        appState.postponeSharedDraftChoice(choice)
        appState.pickUpSharedDrafts()
        XCTAssertNil(appState.sharedDraftChoice)
        _ = appState.handleScenePhase(.active)
        XCTAssertEqual(appState.sharedDraftChoice?.id, envelope.id)

        appState.discardSharedDraft(try XCTUnwrap(appState.sharedDraftChoice))
        XCTAssertNil(appState.sharedDraftChoice)
        XCTAssertTrue(inbox.pending().isEmpty)
    }

    @MainActor
    func testAPostponedDraftDoesNotHoldUpTheNextOne() throws {
        let appState = try makeAppState(active: home, dashboards: [home, work])
        try share(workspace: nil, createdAt: Date().addingTimeInterval(-60))
        let next = try share(workspace: WidgetWorkspaceID(dashboardID: home.id, profile: "default"))
        appState.pickUpSharedDrafts()
        appState.postponeSharedDraftChoice(try XCTUnwrap(appState.sharedDraftChoice))
        appState.pickUpSharedDrafts()
        XCTAssertEqual(appState.sharedDraftLaunch?.envelopeID, next.id)
    }

    /// Issue 2870: a draft whose New Chat repeats the shortcut's, already
    /// being created, doesn't ride it and take over its finish: it waits in
    /// the inbox, and the shortcut's chat opens with the keyboard up.
    @MainActor
    func testADraftRepeatingAShortcutsNewChatLeavesItsFinishAlone() async throws {
        let appState = try makeAppState(active: home, dashboards: [home])
        let entered = WidgetLaunchTestGate()
        let release = WidgetLaunchTestGate()
        appState.widgetSessionCreatorOverride = { _, _ in
            await entered.signal()
            await release.wait()
            return ("shortcut-new", "shortcut-new", "default")
        }
        XCTAssertTrue(appState.startNewChatFromShortcut(profile: nil))
        guard await waitUntil({
            appState.widgetLaunchCoordinator.readinessChanged()
            return entered.isSignaled
        }, "the shortcut's New Chat never reached session creation") else { return }

        let envelope = try share(workspace: WidgetWorkspaceID(dashboardID: home.id, profile: "default"))
        appState.pickUpSharedDrafts()
        XCTAssertNil(appState.sharedDraftLaunch, "it went on as the shortcut's launch, not the draft's")
        XCTAssertEqual(appState.newChatLaunchOrigin, .shortcut)

        await release.signal()
        guard await waitUntil({ !appState.widgetLaunchCoordinator.hasPendingRequest }, "the shortcut's New Chat never finished") else { return }
        XCTAssertEqual(appState.activeSessionId, "shortcut-new")
        XCTAssertEqual(appState.composerFocusRequest?.sessionID, "shortcut-new", "the shortcut's finish keeps its keyboard")
        XCTAssertFalse(appState.sharedDraftLaunchOwnsFinish)
        XCTAssertEqual(inbox.pending().map(\.envelope.id), [envelope.id], "kept for the next pick-up")
    }

    /// A Voice Message repeating a shared draft's New Chat still being made
    /// (issue 4356, #4369's review): the draft brings text of its own, so
    /// the launch stays the draft's, with its origin, the draft lands in the
    /// chat it opens, and nothing records on top of it.
    @MainActor
    func testAVoiceMessageRepeatingADraftsNewChatLeavesItTheDrafts() async throws {
        let appState = try makeAppState(active: home, dashboards: [home])
        var recorder: VoiceMessageRecorder?
        var askedFor: String?
        recorder = VoiceMessageRecorder(authorize: {
            askedFor = recorder?.sessionID
            return false
        })
        appState.voiceMessageLaunchRecorder = recorder
        let entered = WidgetLaunchTestGate()
        let release = WidgetLaunchTestGate()
        appState.widgetSessionCreatorOverride = { _, _ in
            await entered.signal()
            await release.wait()
            return ("shared-new", "shared-new", "default")
        }
        let envelope = try share(workspace: WidgetWorkspaceID(dashboardID: home.id, profile: "default"), file: nil)
        appState.pickUpSharedDrafts()
        XCTAssertEqual(appState.sharedDraftLaunch?.envelopeID, envelope.id)
        guard await waitUntil({
            appState.widgetLaunchCoordinator.readinessChanged()
            return entered.isSignaled
        }, "the draft's New Chat never reached session creation") else { return }

        XCTAssertTrue(appState.startVoiceMessageFromShortcut(profile: nil))
        XCTAssertEqual(appState.sharedDraftLaunch?.envelopeID, envelope.id, "it went on as the draft's launch")
        XCTAssertEqual(appState.newChatLaunchOrigin, .widget, "the draft's launch keeps its origin")

        await release.signal()
        guard await waitForDelivery(appState) else { return }
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(appState.activeSessionId, "shared-new")
        XCTAssertEqual(appState.composerRestoreRequests.last?.draft.text, envelope.text, "the draft is delivered")
        XCTAssertNil(askedFor, "nothing records on top of the draft")
    }

    @MainActor
    func testANewerLaunchLeavesTheDraftForNextTime() throws {
        let appState = try makeAppState(active: home, dashboards: [home])
        appState.isConnected = false
        appState.isConnecting = true
        let envelope = try share(workspace: WidgetWorkspaceID(dashboardID: home.id, profile: "default"))
        appState.pickUpSharedDrafts()
        XCTAssertEqual(appState.sharedDraftLaunch?.envelopeID, envelope.id)

        // A widget tap while the chat was opening.
        let widget = try XCTUnwrap(WidgetLaunchLink(action: .open, workspace: nil, reference: nil))
        XCTAssertTrue(appState.routeWidgetLaunchURL(widget.url))

        XCTAssertNil(appState.sharedDraftLaunch)
        XCTAssertFalse(appState.isDeliveringSharedDraft)
        XCTAssertFalse(appState.sharedDraftLaunchOwnsFinish, "the widget's own finish keeps its words")
        XCTAssertTrue(appState.composerRestoreRequests.isEmpty, "not put in a chat it wasn't for")
        XCTAssertEqual(inbox.pending().map(\.envelope.id), [envelope.id])
        XCTAssertNil(openingMark(appState), "left for next time cleanly, so it isn't set aside")
    }

    @MainActor
    func testDraftsWaitOnTheSignInScreenAndOpenOnceSignedIn() async throws {
        let appState = try makeAppState(active: home, dashboards: [home])
        appState.showLogin = true
        let envelope = try share(workspace: WidgetWorkspaceID(dashboardID: home.id, profile: "default"))
        appState.pickUpSharedDrafts()
        XCTAssertNil(appState.sharedDraftLaunch)

        appState.showLogin = false

        guard await waitUntil({ appState.sharedDraftLaunch != nil || !appState.composerRestoreRequests.isEmpty }, "signing in didn't pick the draft up") else { return }
        XCTAssertEqual(appState.sharedDraftLaunch?.envelopeID ?? appState.composerRestoreRequests.last?.sharedDraftID, envelope.id)
    }

    @MainActor
    func testDraftsWaitWhileACallIsOn() throws {
        let appState = try makeAppState(active: home, dashboards: [home])
        appState.showVoiceSheet = true
        try share(workspace: WidgetWorkspaceID(dashboardID: home.id, profile: "default"))
        appState.pickUpSharedDrafts()
        XCTAssertNil(appState.sharedDraftLaunch)
        XCTAssertEqual(inbox.pending().count, 1)
    }

    @MainActor
    func testDisconnectingDiscardsTheDashboardsDrafts() throws {
        let appState = try makeAppState(active: home, dashboards: [home, work])
        appState.isConnected = false
        appState.isConnecting = true
        try share(workspace: WidgetWorkspaceID(dashboardID: home.id, profile: "default"))
        let other = try share(workspace: WidgetWorkspaceID(dashboardID: work.id, profile: "default"))
        appState.pickUpSharedDrafts()
        XCTAssertNotNil(appState.sharedDraftLaunch)

        appState.disconnect()

        XCTAssertNil(appState.sharedDraftLaunch)
        XCTAssertTrue(appState.composerRestoreRequests.isEmpty)
        XCTAssertEqual(inbox.pending().map(\.envelope.id), [other.id])
        XCTAssertNil(openingMark(appState), "left cleanly, so the draft kept for Work isn't set aside next run")
    }

    @MainActor
    func testPickingTheDashboardStartsANewChatThere() async throws {
        let appState = try makeAppState(active: home, dashboards: [home, work])
        let envelope = try share(workspace: nil)
        appState.pickUpSharedDrafts()
        let choice = try XCTUnwrap(appState.sharedDraftChoice)
        // The alert can clear the choice as it closes, before the action runs.
        appState.postponeSharedDraftChoice(choice)

        appState.chooseDashboardForSharedDraft(home.id, for: choice)

        XCTAssertEqual(appState.sharedDraftLaunch?.envelopeID, envelope.id)
        XCTAssertEqual(appState.sharedDraftLaunch?.link.action, .newChat)
        XCTAssertEqual(appState.sharedDraftLaunch?.link.workspace, WidgetWorkspaceID(dashboardID: home.id, profile: "default"))
    }

    @MainActor
    func testADraftWithoutADashboardGoesToTheOnlyOne() throws {
        let appState = try makeAppState(active: home, dashboards: [home])
        try share(workspace: nil)
        appState.pickUpSharedDrafts()
        XCTAssertNil(appState.sharedDraftChoice)
        XCTAssertEqual(appState.sharedDraftLaunch?.link.action, .newChat)
        XCTAssertEqual(appState.sharedDraftLaunch?.link.workspace?.dashboardID, home.id)
    }

    @MainActor
    func testADraftForAChatResumesThatChatInItsWorkspace() throws {
        let appState = try makeAppState(active: home, dashboards: [home, work])
        let workspace = WidgetWorkspaceID(dashboardID: work.id, profile: "research")
        let reference = WidgetConversationReference(kind: .dashboard, scopeProfile: "research", botName: nil, botLabel: nil, sessionID: "chat-9", isUnverified: false)
        try share(workspace: workspace, target: .conversation(reference))

        appState.pickUpSharedDrafts()

        let link = try XCTUnwrap(appState.sharedDraftLaunch?.link)
        XCTAssertEqual(link.action, .resume)
        XCTAssertEqual(link.workspace, workspace)
        XCTAssertEqual(link.reference?.sessionID, "chat-9")
    }

    @MainActor
    func testADraftForARemovedDashboardStartsANewChatWhereTheUserSays() throws {
        let appState = try makeAppState(active: home, dashboards: [home, work])
        let gone = WidgetWorkspaceID(dashboardID: UUID(), profile: "default")
        let reference = WidgetConversationReference(kind: .dashboard, scopeProfile: "default", botName: nil, botLabel: nil, sessionID: "chat-1", isUnverified: false)
        try share(workspace: gone, target: .conversation(reference))
        appState.pickUpSharedDrafts()
        let choice = try XCTUnwrap(appState.sharedDraftChoice)
        appState.chooseDashboardForSharedDraft(work.id, for: choice)
        XCTAssertEqual(appState.sharedDraftLaunch?.link.action, .newChat, "the chat belonged to the removed dashboard")
    }

    @MainActor
    func testExpiredDraftsAreDroppedUnopened() throws {
        let appState = try makeAppState(active: home, dashboards: [home])
        try share(workspace: nil, createdAt: Date().addingTimeInterval(-ShareDraftLimits.lifetime - 60))
        appState.pickUpSharedDrafts()
        XCTAssertNil(appState.sharedDraftLaunch)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: inbox.directory.path).isEmpty)
    }

    @MainActor
    func testSignedOutOfEveryDashboardDraftsWait() throws {
        let appState = try makeAppState(active: home, dashboards: [])
        try share(workspace: nil)
        appState.pickUpSharedDrafts()
        XCTAssertNil(appState.sharedDraftLaunch)
        XCTAssertNil(appState.sharedDraftChoice)
        XCTAssertEqual(inbox.pending().count, 1)
    }

    @MainActor
    func testSigningOutOfADashboardDiscardsItsDrafts() throws {
        let appState = try makeAppState(active: home, dashboards: [home, work])
        try share(workspace: WidgetWorkspaceID(dashboardID: work.id, profile: "default"))
        let kept = try share(workspace: WidgetWorkspaceID(dashboardID: home.id, profile: "default"))

        appState.signOutDashboard(work.id)

        XCTAssertEqual(inbox.pending().map(\.envelope.id), [kept.id])
    }

    @MainActor
    func testGoingToTheBackgroundKeepsADraftWhoseChatWasOpening() throws {
        let appState = try makeAppState(active: home, dashboards: [home])
        appState.isConnected = false
        appState.isConnecting = true
        let envelope = try share(workspace: WidgetWorkspaceID(dashboardID: home.id, profile: "default"))
        appState.pickUpSharedDrafts()
        XCTAssertEqual(appState.sharedDraftLaunch?.envelopeID, envelope.id)

        _ = appState.handleScenePhase(.background)

        XCTAssertNil(appState.sharedDraftLaunch)
        XCTAssertFalse(appState.isDeliveringSharedDraft)
        XCTAssertTrue(appState.composerRestoreRequests.isEmpty)
        XCTAssertEqual(inbox.pending().map(\.envelope.id), [envelope.id], "picked up next time")
        XCTAssertNil(openingMark(appState), "left cleanly, so it isn't set aside next time")
    }

    @MainActor
    func testTheComposerLimitIsPublishedWhenConduitComesUp() throws {
        let appState = try makeAppState(active: home, dashboards: [home])
        let defaults = try XCTUnwrap(appState.shareDraftSettingsDefaultsOverride)
        XCTAssertEqual(ShareDraftSettings.composerLimit(from: defaults), AttachmentSizeLimit.clampedMegabytes(
            UserDefaults.standard.integer(forKey: AttachmentSizeLimit.preferenceKey)
        ))
    }

    // MARK: - For a shared bot (guest access)

    /// A guest app with no owner left: whatever a draft names is gone.
    @MainActor
    private func emptyGuestApp() -> GuestApp {
        GuestApp(store: GuestAccessStore(read: { .empty }, write: { _ in true }, clear: { true }, defaults: makeScratchDefaults("ShareDraftTests")))
    }

    private func shareWithGuestBot(createdAt: Date = Date()) throws -> ShareDraftEnvelope {
        let envelope = ShareDraftEnvelope(createdAt: createdAt, workspace: nil, target: .newChat, text: "For Furina", attachments: [],
                                          guest: ShareDraftGuest(owner: "inbox-eric", bot: "furina"))
        try inbox.commit(envelope, from: try inbox.beginStaging())
        return envelope
    }

    /// Its bot is gone: the draft is dropped and said so, never opened on the only dashboard.
    @MainActor
    func testADraftForASharedBotNeverOpensOnADashboard() async throws {
        let appState = try makeAppState(active: home, dashboards: [home])
        _ = try shareWithGuestBot()
        let guests = emptyGuestApp()
        appState.pickUpGuestDrafts(guests: guests)
        guard await waitUntil({ self.inbox.pending().isEmpty && !appState.isOpeningGuestDraft }, "the draft was not dropped") else { return }
        XCTAssertNotNil(guests.shareNotice)
        XCTAssertNil(guests.sharedChat)
        XCTAssertNil(appState.sharedDraftLaunch)
        XCTAssertNil(appState.sharedDraftChoice)
        XCTAssertTrue(appState.composerRestoreRequests.isEmpty)
        XCTAssertNil(appState.pendingComposerSend)
        XCTAssertNil(appState.defaults.dictionary(forKey: AppState.guestDraftOpeningKey))
    }

    /// Behind a dashboard's sign-in or Face ID the draft waits, whole.
    @MainActor
    func testADraftForASharedBotWaitsBehindALockedDashboard() throws {
        let appState = try makeAppState(active: home, dashboards: [home])
        let envelope = try shareWithGuestBot()
        appState.showLogin = true
        let guests = emptyGuestApp()
        appState.pickUpGuestDrafts(guests: guests)
        XCTAssertFalse(appState.isOpeningGuestDraft)
        XCTAssertNil(guests.shareNotice)
        XCTAssertEqual(inbox.pending().map(\.envelope.id), [envelope.id])
    }

    /// One that stopped Conduit in an earlier run is let go with a notice, not opened at every launch.
    @MainActor
    func testAGuestDraftAnEarlierRunWasOpeningIsLetGo() throws {
        let appState = try makeAppState(active: home, dashboards: [home])
        let envelope = try shareWithGuestBot()
        appState.defaults.set(["draft": envelope.id.uuidString, "run": UUID().uuidString], forKey: AppState.guestDraftOpeningKey)
        let guests = emptyGuestApp()
        appState.pickUpGuestDrafts(guests: guests)
        XCTAssertTrue(inbox.pending().isEmpty)
        XCTAssertEqual(guests.shareNotice?.message, AppState.sharedDraftStoppedConduitMessage)
        XCTAssertFalse(appState.isOpeningGuestDraft)
    }

    /// A shared bot's draft names no dashboard, chat or action of one's own Hermes.
    @MainActor
    func testAGuestEnvelopeNamesOnlyItsBot() throws {
        let guest = ShareDraftGuest(owner: "inbox-eric", bot: "furina")
        let at = Date(timeIntervalSince1970: 1_792_000_000)
        func envelope(workspace: WidgetWorkspaceID? = nil, action: ShareDraftAction = .chat, guest: ShareDraftGuest) -> ShareDraftEnvelope {
            ShareDraftEnvelope(createdAt: at, workspace: workspace, target: .newChat, text: "Hi", attachments: [], action: action, guest: guest)
        }
        let good = envelope(guest: guest)
        XCTAssertEqual(try ShareDraftEnvelope.decoded(from: ShareDraftEnvelope.encoded(good)), good)
        XCTAssertFalse(envelope(workspace: WidgetWorkspaceID(dashboardID: home.id, profile: "default"), guest: guest).isValid)
        XCTAssertFalse(envelope(action: .remember, guest: guest).isValid)
        XCTAssertFalse(envelope(guest: ShareDraftGuest(owner: "", bot: "furina")).isValid)
        let shared = envelope(guest: ShareDraftGuest(owner: "inbox-eric", bot: "furina", share: "s1"))
        XCTAssertEqual(try ShareDraftEnvelope.decoded(from: ShareDraftEnvelope.encoded(shared)).guest?.share, "s1")
    }

    /// The last dashboard leaving, or a first one, reaches the sheet at once, not at the next return to Conduit.
    @MainActor
    func testTheShareSheetFollowsTheLastDashboardLeaving() throws {
        let appState = try makeAppState(active: home, dashboards: [home])
        let defaults = try XCTUnwrap(appState.shareDraftSettingsDefaultsOverride)
        let one = appState.savedDashboardRegistry
        var none = one
        none.dashboards = []
        none.activeDashboardID = nil
        appState.savedDashboardRegistry = none
        XCTAssertFalse(ShareDraftSettings.hasDashboard(from: defaults))
        appState.savedDashboardRegistry = one
        XCTAssertTrue(ShareDraftSettings.hasDashboard(from: defaults))
    }

    /// Changed with another app beside Conduit: the next share sheet is in it, without leaving Conduit first.
    @MainActor
    func testTheShareSheetFollowsTheAppLanguage() throws {
        let appState = try makeAppState(active: home, dashboards: [home])
        let defaults = try XCTUnwrap(appState.shareDraftSettingsDefaultsOverride)
        let chosen = UserDefaults.standard.string(forKey: AppLanguageStore.defaultsKey)
        defer { UserDefaults.standard.set(chosen, forKey: AppLanguageStore.defaultsKey) }
        for language in ["fr", "de"] {
            UserDefaults.standard.set(language, forKey: AppLanguageStore.defaultsKey)
            appState.appLanguageDidChange()
            XCTAssertEqual(ShareDraftSettings.appLanguage(from: defaults), language)
        }
    }

    @MainActor
    func testTheShareSheetIsToldWhetherThereIsADashboard() throws {
        let defaults = makeScratchDefaults("ShareDraftTests")
        XCTAssertTrue(ShareDraftSettings.hasDashboard(from: defaults), "until the app has said")
        ShareDraftSettings.publishApp(hasDashboard: false, language: "fr", to: defaults)
        XCTAssertFalse(ShareDraftSettings.hasDashboard(from: defaults))
        XCTAssertEqual(ShareDraftSettings.appLanguage(from: defaults), "fr")
    }
}
