import XCTest
@testable import Conduit

/// A restore that fails for now over rows on screen: the chat stays under
/// its "Couldn't restore this conversation" pill, and only a tap treats that
/// as staying on the chat.
@MainActor
final class ChatRestorePillTests: XCTestCase {
    /// What the next resume does, and what reached Hermes.
    private final class Host {
        var failure: RpcError?
        /// Rows that reach the screen while a full open's resume is out, as
        /// a saved copy's or a stream's do.
        var rowsDuringResume: [ChatMessage] = []
        /// An error line something else puts up while the resume is out.
        var lineDuringResume: String?
        /// Bot Chats resume through the profile seam.
        var botChats = false
        /// The history read answers with this HTTP status.
        var historyStatus: Int?
        /// What Hermes' registry says of the chat, asked `probes` times.
        var registryStatus: String?
        var probes = 0
        var resumes = 0
        var sends: [String] = []
        weak var app: AppState?
    }

    private let kept = ChatMessage(id: "m1", role: .assistant, content: "Which branch?", timestamp: "1")
    private let fresh = ChatMessage(id: "m2", role: .assistant, content: "Main it is.", timestamp: "2")
    private let transient = RpcError(code: 5000, message: "history restore failed")

    private func chat() -> SessionSummary {
        SessionSummary(
            id: "chat-a", alternateIds: [], title: "chat-a", model: "Hermes", updatedLabel: "now",
            profile: "default", source: .chat, isActive: false, isArchived: false, lineageRootId: nil
        )
    }

    /// The rows of the copy `seedCopy` leaves on the phone.
    private func seedCopy(_ app: AppState) throws {
        app.offlineChatCache.record(
            dashboardID: try XCTUnwrap(app.activeDashboardID),
            profile: "default",
            sessionID: "chat-a",
            title: "chat-a",
            messages: [kept],
            sessions: [chat()]
        )
    }

    private func makeApp(_ host: Host) -> AppState {
        let defaults = makeScratchDefaults("ChatRestorePillTests")
        let dashboard = SavedDashboard(id: UUID(), label: "One", normalizedURL: "https://one.example")
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChatRestorePillTests-\(UUID().uuidString)", isDirectory: true)
        let store = OfflineChatCacheStore(directory: directory, writesAsynchronously: false)
        addTeardownBlock {
            store.waitForPendingWrites()
            try? FileManager.default.removeItem(at: directory)
        }
        let row = chat()
        let fresh = self.fresh
        var operations = ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [row] },
                openSession: { _, sessionID, _ in
                    host.resumes += 1
                    if !host.rowsDuringResume.isEmpty { host.app?.messages = host.rowsDuringResume }
                    if let line = host.lineDuringResume { host.app?.errorMessage = line }
                    if let failure = host.failure { throw failure }
                    return SessionResumeResult(
                        sessionId: sessionID,
                        messages: [fresh],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in },
                sendPrompt: { _, _, text in
                    host.sends.append(text)
                    return .accepted
                }
        )
        if host.registryStatus != nil {
            operations.probeActiveSessions = { _ in
                host.probes += 1
                return [LiveSessionStatus(runtimeSessionId: "chat-a", storedSessionId: "chat-a", status: host.registryStatus ?? "idle")]
            }
        }
        operations.createSession = { _, _ in (sessionId: "new-chat", storedSessionId: nil, profile: "default") }
        if let status = host.historyStatus {
            operations.persistedTranscript = { _, _, _ in
                .failed(DashboardTicketBridgeError.http(status: status, detail: "history"))
            }
        }
        if host.botChats {
            operations.openSessionWithProfile = { _, _, _, profile in
                host.resumes += 1
                if let failure = host.failure { throw failure }
                let bot = profile ?? "default"
                return SessionResumeResult(
                    sessionId: "\(bot)-runtime-\(host.resumes)",
                    storedSessionId: "\(bot)-chat",
                    messages: [ChatMessage(id: "\(bot)-reply", role: .assistant, content: "Hi", timestamp: "1")],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            }
            operations.findBotChat = { _, profile in [BotChatLookupRow(id: "\(profile)-chat", title: "Bot Chat")] }
        }
        let app = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: dashboard.id, dashboards: [dashboard]),
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: operations,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults),
            offlineChatCache: store
        )
        host.app = app
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        app.connection = connection
        app.client = HermesClient(connection: connection, profile: "default")
        app.isConnecting = false
        app.isConnected = true
        app.sessions = [row]
        return app
    }

    /// The chat open with its rows, and a resume that fails from now on.
    private func openChat(_ host: Host, failingWith failure: RpcError?) -> AppState {
        let app = makeApp(host)
        app.activeSessionId = "chat-a"
        app.messages = [kept]
        host.failure = failure
        return app
    }

    private func waitUntil(
        _ condition: @MainActor () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for the condition", file: file, line: line)
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Retry on "Couldn't check for new messages" only reads: a turn another
    /// device began keeps its stream, which a resume would take.
    func testRetryingACheckNeverTakesATurnRunningElsewhere() async {
        let host = Host()
        host.registryStatus = "running"
        let app = openChat(host, failingWith: nil)
        app.turnState = .reconnecting
        for (status, resumes) in [("running", 0), ("idle", 1)] {
            host.registryStatus = status
            let asked = host.probes
            app.retryChatUpdateCheck()
            await waitUntil { host.probes > asked && host.resumes == resumes }
            try? await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(host.resumes, resumes, status)
        }
        XCTAssertEqual(host.sends, [])
    }

    func testARestoreThatFailsForNowKeepsTheRowsWithNoErrorLine() async {
        let host = Host()
        let app = openChat(host, failingWith: transient)

        await app.refreshActiveSession()

        XCTAssertEqual(app.messages, [kept])
        XCTAssertNil(app.errorMessage)
        XCTAssertTrue(app.showsChatRestorePill)
        app.turnState = .running
        XCTAssertFalse(app.showsChatRestorePill, "a running turn draws its own row there")
        app.turnState = .reconnecting
        XCTAssertTrue(app.showsChatRestorePill)
        app.isConnected = false
        XCTAssertFalse(app.showsChatRestorePill, "with no connection the reconnect reads the chat")
    }

    /// The socket is up and the history read answered with an error: that is
    /// Hermes answering. No answer at all is the offline copy's to say, and
    /// a refusal keeps its own line.
    func testAHistoryServerErrorOffersTheRetryAndNoAnswerDoesNot() async {
        for (status, offered) in [(500, true), (0, false), (403, false)] {
            let host = Host()
            host.historyStatus = status
            let app = openChat(host, failingWith: nil)

            await app.refreshActiveSession()

            XCTAssertEqual(app.messages, [kept], "\(status)")
            XCTAssertEqual(app.openChatOpenFailureCanBeRetried, offered, "\(status)")
            XCTAssertEqual(app.errorMessage == nil, offered, "\(status)")
        }
    }

    /// A line something else left up says nothing about this restore.
    func testAStaleErrorLineDoesNotTakeThePillAway() async {
        let host = Host()
        let app = makeApp(host)
        host.failure = transient
        host.rowsDuringResume = [kept]
        host.lineDuringResume = "Unable to refresh this conversation. Try again."

        let outcome = await app.openSessionOutcome("chat-a")

        XCTAssertEqual(outcome, .restoreFailed)
        XCTAssertEqual(app.messages, [kept])
        XCTAssertTrue(app.openChatOpenFailureCanBeRetried)
    }

    /// A tapped push shows its chat's saved copy while the chat before it
    /// is still the open one: that one's pill isn't this copy's.
    func testThePillStaysOffAnotherChatsSavedCopy() async throws {
        let host = Host()
        let app = makeApp(host)
        host.failure = transient
        try seedCopy(app)
        _ = await app.openSessionOutcome("chat-a")
        XCTAssertTrue(app.showsChatRestorePill)

        XCTAssertTrue(app.savedCopyIsTheOpenChats)

        app.offlineChatPresentation?.picked?.sessionIDs = ["chat-b"]

        XCTAssertFalse(app.showsChatRestorePill)
        XCTAssertFalse(app.savedCopyIsTheOpenChats, "a screenshot isn't staged on the chat under it")
    }

    /// Another chat on its way in hides this one: a Retry tapped then would
    /// take its open's place.
    func testThePillStaysOutWhileAnotherChatOpens() async {
        let host = Host()
        let app = openChat(host, failingWith: transient)
        await app.refreshActiveSession()
        XCTAssertTrue(app.showsChatRestorePill)

        let generation = app.beginExplicitChatViewportTransition()
        app.noteChatScreenOpening(.chat(["chat-b"]), generation: generation)
        XCTAssertFalse(app.showsChatRestorePill)

        app.chatScreenOpening = nil
        XCTAssertTrue(app.showsChatRestorePill)
    }

    /// Sent while the read that failed still loads the chat list: that read
    /// starts another as it ends, or the message would wait for good.
    func testAMessageSentWhileTheFailedReadFinishesGetsItsOwnRead() async {
        let host = Host()
        let app = openChat(host, failingWith: transient)
        await app.refreshActiveSession()
        app.isChatRefreshing = true
        XCTAssertFalse(app.showsChatRestorePill, "a Retry couldn't start")

        XCTAssertTrue(app.sendWhenConnected("Use main", replyReference: nil))

        XCTAssertTrue(app.shownChat.waitingSendOwedRead)
        XCTAssertEqual(host.resumes, 1)
    }

    func testAnOpenOverTheSavedCopyKeepsItWhenTheRestoreFailsForNow() async throws {
        let host = Host()
        let app = makeApp(host)
        host.failure = transient
        try seedCopy(app)

        let outcome = await app.openSessionOutcome("chat-a")

        XCTAssertEqual(outcome, .restoreFailed)
        XCTAssertEqual(app.chatRowsOnScreen.map(\.id), ["m1"])
        XCTAssertTrue(app.openChatOpenFailureCanBeRetried)
    }

    /// A note (the message taken back, say) is no row of Hermes': drawn
    /// over the saved copy it would take the copy's place.
    func testANoteOverTheSavedCopyWaitsForTheChatsRows() async throws {
        let host = Host()
        let app = makeApp(host)
        host.failure = transient
        try seedCopy(app)
        _ = await app.openSessionOutcome("chat-a")

        app.appendSlashOutput("Took the message back.")

        XCTAssertEqual(app.chatRowsOnScreen.map(\.id), ["m1"])
        XCTAssertTrue(app.showsChatRestorePill)
        XCTAssertEqual(app.cachedLocalNoteRowsForTesting("chat-a").map(\.content), ["Took the message back."])
    }

    func testABotChatTapWhoseRestoreFailsStaysOnTheBot() async {
        let host = Host()
        host.botChats = true
        let app = makeApp(host)
        app.showLogin = false
        func bot(_ name: String) -> BotProfile {
            BotProfile(
                name: name, botTitle: nil, displayName: name, profileDescription: "",
                model: nil, provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: false,
                appearanceColor: nil, canonicalSession: nil, lastActive: nil
            )
        }
        let openedAtlas = await app.openBotChat(for: bot("atlas"))
        let openedScout = await app.openBotChat(for: bot("scout"))
        XCTAssertTrue(openedAtlas)
        XCTAssertTrue(openedScout)
        host.failure = transient

        let outcome = await app.openBotChatFromListOutcome(bot("atlas"))

        XCTAssertEqual(outcome, .restoreFailed)
        XCTAssertEqual(app.activeBotChatProfile, "atlas")
        XCTAssertEqual(app.chatRowsOnScreen.map(\.id), ["atlas-reply"])
        XCTAssertTrue(app.openChatOpenFailureCanBeRetried)
        XCTAssertNil(app.botsListNotice)
    }

    func testRefusalsATryCannotChangeKeepTheirLineAndOfferNoRetry() async {
        for refusal in [
            RpcError(code: 4007, message: "session not found"),
            RpcError(code: 4001, message: "session not found"),
            RpcError(code: 4130, message: "session history too long to resume"),
            RpcError(code: 4000, message: "profile_mismatch"),
            RpcError(code: 4132, message: "Session is a Kanban worker transcript.")
        ] {
            let host = Host()
            let app = openChat(host, failingWith: refusal)

            await app.refreshActiveSession()

            XCTAssertFalse(app.openChatOpenFailureCanBeRetried, "\(refusal.code)")
            XCTAssertNotNil(app.errorMessage, "\(refusal.code)")
        }
    }

    func testAFailedRestoreIsNotAnOpenForAProgrammaticCaller() async {
        let host = Host()
        let app = makeApp(host)
        host.failure = transient
        host.rowsDuringResume = [kept]

        let outcome = await app.openSessionOutcome("chat-a")

        XCTAssertEqual(outcome, .restoreFailed)
        XCTAssertEqual(app.activeSessionId, "chat-a")
        XCTAssertTrue(app.openChatOpenFailureCanBeRetried)
    }

    func testATapOnAFailedRestoreTellsItsCallerItFailed() async {
        let host = Host()
        let app = makeApp(host)
        host.failure = transient
        host.rowsDuringResume = [kept]
        var refusals: [Bool] = []

        let opened = await app.requestOpenSession("chat-a", onFailed: { refusals.append($0) }).value

        XCTAssertFalse(opened)
        XCTAssertEqual(refusals, [false])
        XCTAssertEqual(app.activeSessionId, "chat-a", "the tapped chat stays")
    }

    /// A chat picked in the saved list while connecting opens once the list
    /// lands. Its restore failing for now leaves the copy under the pill.
    func testAPickedSavedChatKeepsItsCopyWhenItsRestoreFailsForNow() async throws {
        let host = Host()
        let app = makeApp(host)
        host.failure = transient
        try seedCopy(app)
        // The saved list, before any live one.
        app.offlineChatCache.recordChatList(
            SavedChatList.capture(
                sessions: [chat()], cronSessions: [], isPinned: { _ in false },
                voiceTags: [:], projects: [], supportsProjects: false
            ),
            dashboardID: try XCTUnwrap(app.activeDashboardID),
            profile: "default"
        )
        app.sessions = []
        app.isConnected = false
        app.presentOfflineChatIfAvailable(dashboardID: try XCTUnwrap(app.activeDashboardID))
        app.isConnecting = true
        app.openListedSession(chat())
        XCTAssertEqual(app.offlineChatPresentation?.isPickedChat, true)
        app.isConnecting = false
        app.isConnected = true
        app.sessions = [chat()]

        app.openChatPickedFromSavedList("chat-a")
        await waitUntil { host.resumes == 1 && app.explicitSessionOpenTask == nil }

        XCTAssertEqual(app.chatRowsOnScreen.map(\.id), ["m1"])
        XCTAssertTrue(app.openChatOpenFailureCanBeRetried)
    }

    /// Ask Hermes About Screen over a saved copy under the pill stays in
    /// that chat, as in any chat used in the last few minutes.
    func testAScreenshotStaysOnTheChatWhoseRestoreFailed() async throws {
        let host = Host()
        let app = makeApp(host)
        host.failure = transient
        try seedCopy(app)
        _ = await app.openSessionOutcome("chat-a")
        XCTAssertNotNil(app.offlineChatPresentation)
        app.lastLeftForegroundAt = Date().addingTimeInterval(-60)
        let shot = try makeScreenshot()

        let taken = await app.openScreenQuestion(screenQuestion(about: shot))

        XCTAssertTrue(taken)
        XCTAssertEqual(app.activeSessionId, "chat-a")
        XCTAssertEqual(app.pendingScreenshot(forSession: "chat-a"), shot)
    }

    /// While another chat's saved copy is up, the failed chat under it isn't
    /// the one on screen: the screenshot starts a chat of its own.
    func testAScreenshotStaysOffTheChatUnderAnotherChatsSavedCopy() async throws {
        let host = Host()
        let app = makeApp(host)
        host.failure = transient
        try seedCopy(app)
        _ = await app.openSessionOutcome("chat-a")
        app.offlineChatPresentation?.picked?.sessionIDs = ["chat-b"]
        XCTAssertTrue(app.openChatOpenFailureCanBeRetried)
        app.lastLeftForegroundAt = Date().addingTimeInterval(-60)
        let shot = try makeScreenshot()

        host.failure = nil

        let taken = await app.openScreenQuestion(screenQuestion(about: shot))

        XCTAssertTrue(taken)
        XCTAssertEqual(app.activeSessionId, "new-chat")
        XCTAssertEqual(app.pendingScreenshot(forSession: "new-chat"), shot)
        XCTAssertNil(app.pendingScreenshot(forSession: "chat-a"))
    }

    private func makeScreenshot() throws -> Attachment {
        let url = try AttachmentStaging.destination(for: "Screenshot.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return Attachment(
            id: UUID().uuidString, name: "Screenshot.png", uri: url.absoluteString,
            mimeType: "image/png", kind: .image
        )
    }

    private func screenQuestion(about shot: Attachment) -> PendingVoiceIntent {
        PendingVoiceLaunchPolicy.makeScreenQuestionPendingIntent(
            ScreenQuestionRequest(
                attachment: shot, question: nil, startWith: .keyboard,
                enqueuedAt: Date(), startsNewChat: false
            ),
            profile: nil
        )
    }

    func testANotificationRouteTriesAFailedRestoreAgain() async {
        let host = Host()
        let app = makeApp(host)
        host.failure = transient
        host.rowsDuringResume = [kept]

        let outcome = await app.openNotificationTargetOutcome(
            ConduitNotificationTarget(profile: "default", sessionId: "chat-a", type: "response.ready")
        )

        XCTAssertEqual(outcome, .retry)
    }

    func testRetryOverLiveRowsKeepsThemUntilHermesAnswers() async {
        let host = Host()
        let app = openChat(host, failingWith: transient)
        await app.refreshActiveSession()

        app.retryOpenChatRead()
        XCTAssertEqual(app.messages, [kept], "not cleared on the way")
        await waitUntil { host.resumes == 2 && app.openChatOpenFailureCanBeRetried }
        XCTAssertEqual(app.messages, [kept], "a repeat failure keeps the rows and the pill")

        host.failure = nil
        app.retryOpenChatRead()
        await waitUntil { app.messages.map(\.id) == ["m2"] }
        XCTAssertFalse(app.openChatOpenFailed)
        XCTAssertFalse(app.showsChatRestorePill)
    }

    /// A full open would empty the transcript, the rows Load earlier brought
    /// in with it; the pill's Retry reads a stale chat without one.
    func testTappingAStaleOpenChatKeepsItsRows() async {
        let host = Host()
        let app = openChat(host, failingWith: nil)
        app.turnState = .idle
        app.transcriptFreshnessIsStale = true

        let opened = await app.requestOpenSession("chat-a").value

        XCTAssertTrue(opened)
        XCTAssertEqual(host.resumes, 0)
        XCTAssertEqual(app.messages, [kept])
    }

    func testRetryOnAStaleChatReadsItAgain() async {
        let host = Host()
        let app = openChat(host, failingWith: nil)
        app.turnState = .idle
        app.transcriptFreshnessIsStale = true

        app.retryOpenChatRead()

        await waitUntil { !app.transcriptFreshnessIsStale }
        XCTAssertEqual(host.resumes, 1)
    }

    func testAMessageSentUnderThePillRestoresTheChatAndGoesOnce() async {
        let host = Host()
        let app = openChat(host, failingWith: transient)
        await app.refreshActiveSession()
        host.failure = nil

        XCTAssertTrue(app.sendWhenConnected("Use main", replyReference: nil))

        await waitUntil {
            !host.sends.isEmpty && app.pendingComposerSend == nil && !app.isChatRefreshing
                && !app.shownChat.pendingComposerSendCheckScheduled
        }
        // Whatever checks were queued behind it have run, and one more
        // finds nothing to send.
        for _ in 0..<20 { await Task.yield() }
        app.settlePendingComposerSend()
        XCTAssertEqual(host.sends, ["Use main"])
        XCTAssertEqual(host.resumes, 2, "one read for the waiting message")
    }
}
