import Combine
import Observation
import XCTest
@testable import Conduit

/// Live reasoning must publish through the same display-cadence discipline as
/// assistant streaming: raw gateway deltas merge into an authoritative buffer
/// immediately, but the UI only republishes at a coalesced cadence so an
/// expanded ThinkingCard cannot saturate main-actor layout work (0x8BADF00D
/// scene-update watchdog during active reasoning streams).
///
/// The live card renders from the published PROJECTION
/// (`liveReasoningSegment`) and never mutates the settled `messages` array
/// while streaming — per-publish transcript mutation is O(message count) in a
/// deep agent session. Settled `.reasoning` rows appear exactly once per
/// segment, committed at semantic boundaries (tool cards, completion, error,
/// interruption, new turn).
@MainActor
final class AppStateReasoningStreamTests: XCTestCase {

    // MARK: - Harness

    private func makeAppState(
        lifecycleOperations: ChatResumeLifecycleOperations = .live
    ) -> AppState {
        let defaults = makeScratchDefaults("AppStateReasoningStreamTests")
        return AppState(
            defaults: defaults,
            loadSavedConnection: false,
            chatResumeLifecycleOperations: lifecycleOperations,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
    }

    private func installActiveSession(_ state: AppState, id: String) {
        let summary = SessionSummary(
            id: id,
            alternateIds: [],
            title: id,
            model: "Hermes",
            updatedLabel: "now",
            profile: "default",
            source: .chat,
            isActive: false,
            isArchived: false,
            lineageRootId: nil
        )
        state.sessions = [summary]
        state.activeSessionId = id
    }

    /// The sidebar drawer suppresses streaming publications while open and
    /// force-publishes the authoritative buffers when it closes. Toggling it
    /// gives tests a synchronous flush without sleeping on the publish cadence.
    /// The flush targets the live projection only — the segment keeps
    /// streaming; only boundaries commit it into the transcript.
    private func forceFlushPendingReasoning(on state: AppState) {
        state.showSidebar = true
        state.showSidebar = false
    }

    private func feedReasoning(
        _ chunks: [String],
        sessionId: String,
        state: AppState
    ) {
        chunks.forEach {
            state.handleStreamEvent(.reasoningDelta(sessionId: sessionId, text: $0))
        }
    }

    private func reasoningCards(in state: AppState) -> [ChatMessage] {
        state.messages.filter { $0.role == .reasoning }
    }

    /// Live reasoning content as the UI sees it (the projection), independent
    /// of the settled transcript.
    private func liveReasoningContent(on state: AppState) -> String? {
        state.liveReasoningSegment?.content
    }

    // MARK: - The chat on screen's state (all-live stage 1)

    /// The transcript lives on `shownChat`, which is observed on its own
    /// (issue 828): what reads the chat through AppState's forwarders
    /// redraws on its changes, and a change made to the chat doesn't publish
    /// as AppState's, so views that don't read it are left alone. Its derived
    /// values follow it as before.
    func testShownChatChangesReachWhatReadsThemOnly() {
        let state = makeAppState()
        var appStatePublications = 0
        let cancellable = state.objectWillChange.sink { appStatePublications += 1 }
        defer { cancellable.cancel() }

        final class Flag { var isSet = false }
        let transcriptRead = Flag()
        withObservationTracking { _ = state.messages } onChange: { transcriptRead.isSet = true }
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        XCTAssertTrue(transcriptRead.isSet, "a transcript write redraws what reads the transcript")
        XCTAssertEqual(state.shownChat.messages.map(\.id), ["u1"])
        XCTAssertEqual(state.chatTranscriptRevision, state.shownChat.transcriptRevision)

        appStatePublications = 0
        // A value that changes (Observation skips an equal one).
        let tokenRead = Flag()
        withObservationTracking { _ = state.composerPrefillToken } onChange: { tokenRead.isSet = true }
        state.shownChat.composerPrefillToken = UUID()
        XCTAssertTrue(tokenRead.isSet)
        XCTAssertEqual(appStatePublications, 0, "a write straight to the chat doesn't publish as AppState's")
        XCTAssertTrue(state.liveTurn === state.shownChat.liveTurn)

        // The turn's edges and the saved copy shown publish as AppState's,
        // once each change, where the held screens' hold covers them, and
        // aren't observed (Observation would reach past the hold).
        appStatePublications = 0
        let edgeRead = Flag()
        withObservationTracking {
            _ = state.turnState
            _ = state.turnStateIsStale
            _ = state.offlineChatPresentation
        } onChange: { edgeRead.isSet = true }
        state.shownChat.turnState = .running
        state.shownChat.turnState = .running
        state.shownChat.turnStateIsStale = true
        state.shownChat.turnStateIsStale = true
        XCTAssertEqual(appStatePublications, 2)
        XCTAssertFalse(edgeRead.isSet)

        // The bot on screen's changes publish as AppState's: the held
        // screens read its projects and jobs.
        appStatePublications = 0
        state.shownBot.cronRunsLoaded = true
        XCTAssertEqual(appStatePublications, 1)
    }

    // MARK: - Coalescing

    func testRapidReasoningDeltasCoalesceTranscriptPublications() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        let chunks = (0..<75).map { "reasoning-line-\($0) " }
        let expectedTotal = chunks.joined()

        var burstPublications = 0
        let cancellable = state.shownChat.messagesValues.dropFirst().sink { _ in burstPublications += 1 }
        feedReasoning(chunks, sessionId: "stored-a", state: state)
        cancellable.cancel()

        // Zero transcript publications: the live card mounts in the
        // projection, and every raw delta after that merges into the
        // authoritative buffer without touching `messages` at all.
        XCTAssertEqual(burstPublications, 0)
        XCTAssertEqual(reasoningCards(in: state).count, 0)
        XCTAssertEqual(liveReasoningContent(on: state), chunks.first)

        forceFlushPendingReasoning(on: state)
        XCTAssertEqual(liveReasoningContent(on: state), expectedTotal)
        XCTAssertEqual(reasoningCards(in: state).count, 0)
    }

    func testScheduledReasoningPublishFiresWithoutForcedFlush() async throws {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")

        feedReasoning(
            ["coalesced chunk one ", "coalesced chunk two"],
            sessionId: "stored-a",
            state: state
        )
        XCTAssertEqual(liveReasoningContent(on: state), "coalesced chunk one ")

        // The scheduled 50 ms publish must land on its own — no sidebar
        // force-flush, no boundary event. The wait only needs to clear the
        // cadence interval, so generous slack keeps it stable on CI runners.
        var scheduledTranscriptPublications = 0
        let cancellable = state.shownChat.messagesValues.dropFirst().sink { _ in
            scheduledTranscriptPublications += 1
        }
        try await Task.sleep(for: .milliseconds(500))
        cancellable.cancel()
        XCTAssertEqual(
            liveReasoningContent(on: state),
            "coalesced chunk one coalesced chunk two"
        )
        XCTAssertEqual(
            scheduledTranscriptPublications, 0,
            "the scheduled reasoning publish must not touch the settled transcript"
        )
    }

    // MARK: - In the background

    /// In the background the live rows aren't drawn at stream cadence: a
    /// reply streaming in kept the main thread re-rendering it there until
    /// iOS's watchdog killed Conduit (8BADF00D). What streamed shows in one
    /// publish when Conduit is back.
    func testBackgroundHoldsLiveTextUntilActive() async throws {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        state.handleScenePhase(.background)

        var publications = 0
        let cancellable = state.liveTurn.$streamingText.dropFirst().sink { _ in publications += 1 }
        ["Two tables ", "and a ", "code block"].forEach {
            state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: $0))
        }
        // Well past the 33 ms publish cadence.
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(publications, 0)
        XCTAssertEqual(state.streamingText, "")

        state.handleScenePhase(.active)
        cancellable.cancel()
        XCTAssertEqual(state.streamingText, "Two tables and a code block")
        XCTAssertEqual(publications, 1)
    }

    /// The app switcher is inactive, not background: a swipe away from it
    /// asks Conduit to quit while the reply would still redraw. An iPad app
    /// on a Mac keeps streaming while inactive (another app in front).
    func testInactiveHoldsLiveTextUntilActiveOffAMac() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.isiOSAppOnMac, "a Mac keeps streaming while inactive")
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        state.handleScenePhase(.inactive)

        state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "In the switcher"))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(state.streamingText, "")

        state.handleScenePhase(.active)
        XCTAssertEqual(state.streamingText, "In the switcher")
    }

    func testInactiveHoldsLiveReasoningUntilActiveOffAMac() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.isiOSAppOnMac, "a Mac keeps streaming while inactive")
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        feedReasoning(["Step one."], sessionId: "stored-a", state: state)

        state.handleScenePhase(.inactive)
        feedReasoning([" Step two."], sessionId: "stored-a", state: state)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(liveReasoningContent(on: state), "Step one.")

        state.handleScenePhase(.active)
        XCTAssertEqual(liveReasoningContent(on: state), "Step one. Step two.")
    }

    func testBackgroundHoldsLiveReasoningUntilActive() async throws {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        feedReasoning(["Step one."], sessionId: "stored-a", state: state)
        XCTAssertEqual(liveReasoningContent(on: state), "Step one.")

        state.handleScenePhase(.background)
        feedReasoning([" Step two.", " Step three."], sessionId: "stored-a", state: state)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(liveReasoningContent(on: state), "Step one.")

        state.handleScenePhase(.active)
        XCTAssertEqual(liveReasoningContent(on: state), "Step one. Step two. Step three.")
    }

    // MARK: - App-wide publishes

    /// Every view that observes AppState, the root of each open sheet
    /// included, re-renders on any AppState publish. A streaming turn's
    /// deltas must therefore publish only the live projection: each delta
    /// used to re-affirm `turnState` (one AppState publish per gateway
    /// frame), and the live text and thinking card published on AppState
    /// 20 to 30 times a second, so a sheet opened during a turn lagged.
    func testStreamedDeltasPublishOnlyTheLiveProjection() async {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        state.handleStreamEvent(.messageStart(sessionId: "stored-a"))
        XCTAssertTrue(state.isBusy)

        var appStatePublishes = 0
        let appStateObserver = state.objectWillChange.sink { _ in appStatePublishes += 1 }
        defer { appStateObserver.cancel() }
        var liveTurnPublishes = 0
        let liveTurnObserver = state.liveTurn.objectWillChange.sink { _ in liveTurnPublishes += 1 }
        defer { liveTurnObserver.cancel() }
        // The transcript's rows (TranscriptModel) follow the live rows
        // coming and going, never a delta.
        var shapes: [LiveTurnShape] = []
        let shapeObserver = state.liveTurn.$shape.dropFirst().sink { shapes.append($0) }
        defer { shapeObserver.cancel() }

        let thoughts = (0..<30).map { "thought \($0) " }
        for thought in thoughts {
            state.handleStreamEvent(.reasoningDelta(sessionId: "stored-a", text: thought))
            state.flushReasoningPublish()
        }
        let words = (0..<60).map { "word\($0) " }
        for word in words {
            state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: word))
        }
        // The coalesced text publish lands on its own scheduled task. The
        // wait stays inside the counted window on purpose: that task's write
        // must reach only `liveTurn`, never AppState. It ends as soon as the
        // text lands; the 10 s cap is only a failsafe.
        let expectedText = words.joined()
        let deadline = Date().addingTimeInterval(10)
        while state.streamingText != expectedText, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertEqual(state.streamingText, expectedText)
        XCTAssertEqual(liveReasoningContent(on: state), thoughts.joined())
        XCTAssertTrue(state.isBusy)
        XCTAssertGreaterThan(liveTurnPublishes, 0, "the live rows still update")
        XCTAssertEqual(
            shapes.last, LiveTurnShape(thinkingID: state.liveReasoningSegment?.id, streams: true),
            "the thinking card and the streaming reply show"
        )
        XCTAssertLessThanOrEqual(shapes.count, 3, "the rows change as a live row comes or goes, not per delta")
        // The invariant: a streaming turn's deltas touch only `liveTurn`.
        // Anything a delta changes that other screens show is a real change
        // and belongs on a turn edge, not on every delta.
        XCTAssertEqual(
            appStatePublishes, 0,
            "a streaming turn's deltas must not re-render every view and sheet observing AppState"
        )
    }

    func testReasoningCardIdentityIsStableAcrossCoalescedPublications() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")

        feedReasoning(["first segment "], sessionId: "stored-a", state: state)
        forceFlushPendingReasoning(on: state)
        let firstCardID = state.liveReasoningSegment?.id

        feedReasoning(["continues to stream "], sessionId: "stored-a", state: state)
        forceFlushPendingReasoning(on: state)

        // One live card for the whole segment, stable identity, still outside
        // the settled transcript.
        XCTAssertEqual(reasoningCards(in: state).count, 0)
        XCTAssertEqual(state.liveReasoningSegment?.id, firstCardID)
        XCTAssertEqual(
            liveReasoningContent(on: state),
            "first segment continues to stream "
        )
    }

    // MARK: - Gateway delta shapes

    func testCumulativeReasoningSnapshotsDoNotDuplicate() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")

        feedReasoning(
            ["abc", "abcdef", "abcdefgh"],
            sessionId: "stored-a",
            state: state
        )
        forceFlushPendingReasoning(on: state)

        XCTAssertEqual(liveReasoningContent(on: state), "abcdefgh")
    }

    func testIncrementalReasoningDeltasConcatenateExactly() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")

        feedReasoning(["abc", "def", "ghi"], sessionId: "stored-a", state: state)
        forceFlushPendingReasoning(on: state)

        XCTAssertEqual(liveReasoningContent(on: state), "abcdefghi")
    }

    // MARK: - Boundary commits

    func testMessageCompleteFlushesPendingReasoningSynchronously() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")

        feedReasoning(
            ["partial thought ", "still buffering"],
            sessionId: "stored-a",
            state: state
        )
        state.handleStreamEvent(
            .messageComplete(
                sessionId: "stored-a",
                messageId: "assistant-1",
                content: "Final answer",
                reasoning: nil
            )
        )

        // The boundary commits the live segment into the settled transcript.
        XCTAssertEqual(
            reasoningCards(in: state).first?.content,
            "partial thought still buffering"
        )
        XCTAssertNil(state.liveReasoningSegment)

        // Force the drained completion so the final assistant message lands
        // synchronously; the reasoning card must stay complete and ordered
        // before it.
        state.handleStreamEvent(.messageStart(sessionId: "stored-a"))
        guard let reasoningIndex = state.messages.firstIndex(where: { $0.role == .reasoning }),
              let assistantIndex = state.messages.firstIndex(where: { $0.id == "assistant-1" })
        else {
            return XCTFail("Expected finalized reasoning card and assistant message")
        }
        XCTAssertEqual(state.messages[reasoningIndex].content, "partial thought still buffering")
        XCTAssertLessThan(reasoningIndex, assistantIndex)
    }

    // MARK: - Interim commentary

    func testInterimCommentaryReachesTheVoiceObserverWithItsStreamingFlag() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        var events: [VoiceAssistantEvent] = []
        let observer = state.addVoiceAssistantObserver { events.append($0) }
        defer { state.removeVoiceAssistantObserver(observer) }

        state.handleStreamEvent(.messageStart(sessionId: "stored-a"))
        state.handleStreamEvent(.messageInterim(sessionId: "stored-a", text: "Checking", alreadyStreamed: false))
        state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "Done."))
        state.handleStreamEvent(.messageInterim(sessionId: "stored-a", text: "Done.", alreadyStreamed: true))
        state.handleStreamEvent(.messageComplete(sessionId: "stored-a", messageId: nil, content: "Done.", reasoning: nil, alreadyShown: true))

        XCTAssertEqual(events, [
            .started(sessionID: "stored-a"),
            .interim(sessionID: "stored-a", text: "Checking", alreadyStreamed: false),
            .delta(sessionID: "stored-a", text: "Done."),
            .interim(sessionID: "stored-a", text: "Done.", alreadyStreamed: true),
            .completed(sessionID: "stored-a", content: "Done.", alreadyShown: true)
        ])
    }

    /// A call's chat seed leaves out the running turn's notes by the rows
    /// it sealed (#1991): each interim row is kept while the turn runs and
    /// forgotten when it settles, even when the reply takes over the row.
    func testTheRunningTurnKeepsTheNotesItSealedUntilItSettles() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        state.handleStreamEvent(.messageStart(sessionId: "stored-a"))
        state.handleStreamEvent(.messageInterim(sessionId: "stored-a", text: "Checking", alreadyStreamed: false))
        XCTAssertEqual(state.shownChat.runningTurnNoteIDs.count, 1)
        let note = state.shownChat.runningTurnNoteIDs.first
        XCTAssertEqual(state.messages.first { $0.id == note }?.content, "Checking")
        state.handleStreamEvent(.messageComplete(sessionId: "stored-a", messageId: nil, content: "Done.", reasoning: nil))
        XCTAssertTrue(state.shownChat.runningTurnNoteIDs.isEmpty)
    }

    /// A resume that finds the turn idle forgets its notes too, so a
    /// reply that took over a note's row isn't left off the next call's
    /// seed (#1991's CodeRabbit review).
    func testAResumeThatFindsTheTurnIdleForgetsItsNotes() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        state.handleStreamEvent(.messageStart(sessionId: "stored-a"))
        state.handleStreamEvent(.messageInterim(sessionId: "stored-a", text: "Checking", alreadyStreamed: false))
        XCTAssertEqual(state.shownChat.runningTurnNoteIDs.count, 1)
        _ = state.applyChatResume(SessionResumeResult(
            sessionId: "stored-a",
            messages: [],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(true)])
        ))
        XCTAssertEqual(state.shownChat.runningTurnNoteIDs.count, 1, "a resume that finds it running keeps them")
        _ = state.applyChatResume(SessionResumeResult(
            sessionId: "stored-a",
            messages: [],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
        ))
        XCTAssertEqual(state.turnState, .idle)
        XCTAssertTrue(state.shownChat.runningTurnNoteIDs.isEmpty)
    }

    /// A turn Voice cancelled can stream a few words after its cancel; once
    /// the next question owns the chat they'd read as its reply (#1696).
    /// They're held back by the turn they name, and the next turn's events
    /// still reach Voice.
    func testVoiceNeverHearsTheTurnItCancelled() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        var events: [VoiceAssistantEvent] = []
        let observer = state.addVoiceAssistantObserver { events.append($0) }
        defer { state.removeVoiceAssistantObserver(observer) }

        state.noteVoiceCancelledTurn(sessionId: "stored-a", generation: 4)
        state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "late words"), turnGeneration: 4)
        state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "older turn"), turnGeneration: 3)
        XCTAssertEqual(events, [], "The cancelled turn's words never reach Voice")

        // Its end does, with no words: a conversation still waiting on that
        // turn (stopped from the chat) finishes and listens again without
        // speaking the rest the user stopped; one waiting on the next
        // question ignores it until that reply starts.
        state.handleStreamEvent(.messageInterrupted(sessionId: "stored-a"), turnGeneration: 4)
        XCTAssertEqual(events, [.completed(sessionID: "stored-a", content: nil)])
        events.removeAll()
        state.handleStreamEvent(.messageComplete(
            sessionId: "stored-a", messageId: nil, content: "late words and the rest", reasoning: nil
        ), turnGeneration: 4)
        XCTAssertEqual(events, [.completed(sessionID: "stored-a", content: nil)], "An end with no words: the stopped reply is never spoken from it")
        events.removeAll()
        state.handleStreamEvent(.messageError(sessionId: "stored-a", message: "Provider error"), turnGeneration: 4)
        XCTAssertEqual(events, [.completed(sessionID: "stored-a", content: nil)], "Its failure never fails the next question's wait")

        events.removeAll()
        state.handleStreamEvent(.messageStart(sessionId: "stored-a"), turnGeneration: 5)
        state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "new answer"), turnGeneration: 5)
        state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "after the watch"), turnGeneration: 4)
        XCTAssertEqual(events, [
            .started(sessionID: "stored-a"),
            .delta(sessionID: "stored-a", text: "new answer"),
            .delta(sessionID: "stored-a", text: "after the watch")
        ], "The next turn ends the watch")

        // An event naming no turn (`hermes dashboard`) is never held back.
        events.removeAll()
        state.noteVoiceCancelledTurn(sessionId: "stored-a", generation: 6)
        state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "unnumbered"))
        XCTAssertEqual(events, [.delta(sessionID: "stored-a", text: "unnumbered")])

        // Another chat's note doesn't hold this chat's turns.
        events.removeAll()
        state.noteVoiceCancelledTurn(sessionId: "stored-b", generation: 9)
        state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "this chat"), turnGeneration: 7)
        XCTAssertEqual(events, [.delta(sessionID: "stored-a", text: "this chat")])
    }

    /// Issue 2801: a bot whose model can't start leaves Hermes' error on
    /// its chat, and it stayed over the next chat opened until a send. A
    /// chat's own error, Hermes' or a failed restore's, goes when another
    /// chat opens; a new id for the same chat keeps it, and an error that
    /// isn't a chat's own stays.
    func testAChatsOwnErrorGoesWhenAnotherChatOpens() {
        let state = makeAppState()
        let startFailure = "Hermes could not start the assistant for this session."
        installActiveSession(state, id: "bot-b")
        state.sessions = [SessionSummary(
            id: "bot-b", alternateIds: ["bot-b-runtime"], title: "bot-b", model: "Hermes",
            updatedLabel: "now", profile: "default", source: .chat, isActive: false,
            isArchived: false, lineageRootId: nil
        )]
        state.handleStreamEvent(.messageError(sessionId: "bot-b", message: startFailure))
        XCTAssertEqual(state.errorMessage, startFailure)
        state.activeSessionId = "bot-b-runtime"
        XCTAssertEqual(state.errorMessage, startFailure, "A new id for the same chat keeps it")
        XCTAssertEqual(state.shownChat.chatErrorShown, ChatErrorShown(message: startFailure, isRestoreFailure: false))

        installActiveSession(state, id: "bot-a")
        XCTAssertNil(state.errorMessage, "Another chat doesn't show the chat it left's error")
        XCTAssertNil(state.shownChat.chatErrorShown)

        state.errorMessage = "Update Hermes to use Bot Mode."
        installActiveSession(state, id: "bot-c")
        XCTAssertEqual(state.errorMessage, "Update Hermes to use Bot Mode.", "An error that isn't a chat's own stays")

        // A failed restore's error is the chat's own too.
        let restoreFailure = "Failed to restore this conversation: The network connection was lost."
        state.errorMessage = restoreFailure
        state.shownChat.chatErrorShown = ChatErrorShown(message: restoreFailure, isRestoreFailure: true)
        installActiveSession(state, id: "bot-d")
        XCTAssertNil(state.errorMessage, "A failed restore's error goes with its chat")
        XCTAssertNil(state.shownChat.chatErrorShown)
    }

    /// Issue 2858: a stale row still listing an id Hermes handed to another
    /// chat merged the two into the scroll identity, so the chat left's
    /// error stayed over the other chat. Each id's owning row decides.
    func testAChatsOwnErrorGoesEvenWhenTheNextChatCarriesItsAlias() {
        let state = makeAppState()
        let startFailure = "Hermes could not start the assistant for this session."
        installActiveSession(state, id: "bot-b")
        state.sessions = [
            SessionSummary(id: "bot-b", alternateIds: ["shared-runtime"], title: "bot-b", model: "Hermes",
                           updatedLabel: "now", profile: "default", source: .chat, isActive: false,
                           isArchived: false, lineageRootId: nil),
            SessionSummary(id: "shared-runtime", alternateIds: [], title: "bot-a", model: "Hermes",
                           updatedLabel: "now", profile: "default", source: .chat, isActive: false,
                           isArchived: false, lineageRootId: nil),
        ]
        state.handleStreamEvent(.messageError(sessionId: "bot-b", message: startFailure))
        XCTAssertEqual(state.errorMessage, startFailure)

        state.activeSessionId = "shared-runtime"
        XCTAssertNil(state.errorMessage, "A different chat carrying the left chat's alias doesn't show its error")
        XCTAssertNil(state.shownChat.chatErrorShown)

        // An id two rows claim directly is neither's: the open isn't taken
        // for the same chat (#2864 review).
        var claimedByA = SessionSummary(id: "dup", alternateIds: ["dup-next"], title: "a", model: "Hermes",
                                        updatedLabel: "now", profile: "default", source: .chat, isActive: false,
                                        isArchived: false, lineageRootId: nil)
        claimedByA.storedSessionId = "stored-a"
        var claimedByB = claimedByA
        claimedByB.storedSessionId = "stored-b"
        claimedByB.alternateIds = []
        state.sessions = [claimedByA, claimedByB]
        state.activeSessionId = "dup"
        state.handleStreamEvent(.messageError(sessionId: "dup", message: startFailure))
        state.activeSessionId = "dup-next"
        XCTAssertNil(state.shownChat.chatErrorShown, "an id two chats claim says nothing of sameness")
    }

    /// Voice's cancel notes the turn the chat runs, only when it runs one,
    /// under whichever of the chat's ids the socket knows it by, and only
    /// when the cancel goes through.
    func testVoiceCancelNotesTheRunningTurn() async {
        var interruptFails = false
        let operations = ChatResumeLifecycleOperations(interrupt: { _, _ in
            if interruptFails { throw URLError(.timedOut) }
        })
        let state = makeAppState(lifecycleOperations: operations)
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        state.connection = connection
        state.client = HermesClient(connection: connection, profile: "default")
        state.sessions = [SessionSummary(
            id: "stored-a", alternateIds: ["runtime-a"], title: "stored-a", model: "Hermes",
            updatedLabel: "now", profile: "default", source: .chat, isActive: false,
            isArchived: false, lineageRootId: nil
        )]
        state.activeSessionId = "stored-a"
        var events: [VoiceAssistantEvent] = []
        let observer = state.addVoiceAssistantObserver { events.append($0) }
        defer { state.removeVoiceAssistantObserver(observer) }
        var running: [String: Int] = ["runtime-a": 7]
        state.runningTurnGenerationLookup = { running[$0] }

        XCTAssertFalse(state.isBusy)
        _ = await state.interruptForVoice()
        state.handleStreamEvent(.messageDelta(sessionId: "runtime-a", text: "idle chat"), turnGeneration: 7)
        XCTAssertEqual(events, [.delta(sessionID: "runtime-a", text: "idle chat")], "Nothing was cancelled, so nothing is held")

        func makeBusy() { state.handleStreamEvent(.messageStart(sessionId: "runtime-a")) }

        events.removeAll()
        makeBusy()
        running = [:]
        _ = await state.interruptForVoice()
        state.handleStreamEvent(.messageDelta(sessionId: "runtime-a", text: "unknown turn"), turnGeneration: 7)
        XCTAssertEqual(events.last, .delta(sessionID: "runtime-a", text: "unknown turn"), "No running turn known, none noted")

        events.removeAll()
        makeBusy()
        running = ["runtime-a": 7]
        interruptFails = true
        _ = await state.interruptForVoice()
        state.handleStreamEvent(.messageDelta(sessionId: "runtime-a", text: "still running"), turnGeneration: 7)
        XCTAssertEqual(events.last, .delta(sessionID: "runtime-a", text: "still running"), "A failed cancel notes nothing")

        events.removeAll()
        makeBusy()
        interruptFails = false
        _ = await state.interruptForVoice()
        events.removeAll()
        state.handleStreamEvent(.messageDelta(sessionId: "runtime-a", text: "straggler"), turnGeneration: 7)
        state.handleStreamEvent(.messageDelta(sessionId: "runtime-a", text: "next"), turnGeneration: 8)
        XCTAssertEqual(events, [.delta(sessionID: "runtime-a", text: "next")])
    }

    /// A cron chat's runtime id is one of its ids too.
    func testVoiceCancelNotesACronChatsTurnUnderItsOtherId() async {
        let operations = ChatResumeLifecycleOperations(interrupt: { _, _ in })
        let state = makeAppState(lifecycleOperations: operations)
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        state.connection = connection
        state.client = HermesClient(connection: connection, profile: "default")
        state.cronSessions = [SessionSummary(
            id: "stored-c", alternateIds: ["runtime-c"], title: "stored-c", model: "Hermes",
            updatedLabel: "now", profile: "default", source: .chat, isActive: false,
            isArchived: false, lineageRootId: nil
        )]
        state.activeSessionId = "stored-c"
        var events: [VoiceAssistantEvent] = []
        let observer = state.addVoiceAssistantObserver { events.append($0) }
        defer { state.removeVoiceAssistantObserver(observer) }
        state.runningTurnGenerationLookup = { ["runtime-c": 3][$0] }

        state.handleStreamEvent(.messageStart(sessionId: "runtime-c"))
        _ = await state.interruptForVoice()
        events.removeAll()
        state.handleStreamEvent(.messageDelta(sessionId: "runtime-c", text: "straggler"), turnGeneration: 3)
        state.handleStreamEvent(.messageDelta(sessionId: "runtime-c", text: "next"), turnGeneration: 4)
        XCTAssertEqual(events, [.delta(sessionID: "runtime-c", text: "next")])
    }

    /// Each chat keeps its own note: a cancel in another chat doesn't end it.
    func testVoiceKeepsEachChatsCancelledTurn() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        var events: [VoiceAssistantEvent] = []
        let observer = state.addVoiceAssistantObserver { events.append($0) }
        defer { state.removeVoiceAssistantObserver(observer) }

        state.noteVoiceCancelledTurn(sessionId: "stored-a", generation: 4)
        state.noteVoiceCancelledTurn(sessionId: "stored-b", generation: 9)
        state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "straggler"), turnGeneration: 4)
        XCTAssertEqual(events, [])
    }

    /// The open chat's events may name it by another of its ids.
    func testVoiceHoldsTheCancelledTurnUnderTheChatsOtherId() {
        let state = makeAppState()
        state.sessions = [SessionSummary(
            id: "stored-a", alternateIds: ["runtime-a"], title: "stored-a", model: "Hermes",
            updatedLabel: "now", profile: "default", source: .chat, isActive: false,
            isArchived: false, lineageRootId: nil
        )]
        state.activeSessionId = "stored-a"
        var events: [VoiceAssistantEvent] = []
        let observer = state.addVoiceAssistantObserver { events.append($0) }
        defer { state.removeVoiceAssistantObserver(observer) }

        state.noteVoiceCancelledTurn(sessionId: "stored-a", generation: 2)
        state.handleStreamEvent(.messageDelta(sessionId: "runtime-a", text: "straggler"), turnGeneration: 2)
        state.handleStreamEvent(.messageDelta(sessionId: "runtime-a", text: "next"), turnGeneration: 3)
        XCTAssertEqual(events, [.delta(sessionID: "runtime-a", text: "next")])
    }

    /// The open chat can hold a note under each of its ids: the newest
    /// counts, and a later turn ends them all.
    func testVoiceHoldsByTheNewestNoteAmongTheChatsIds() {
        let state = makeAppState()
        state.sessions = [SessionSummary(
            id: "stored-a", alternateIds: ["runtime-a"], title: "stored-a", model: "Hermes",
            updatedLabel: "now", profile: "default", source: .chat, isActive: false,
            isArchived: false, lineageRootId: nil
        )]
        state.activeSessionId = "stored-a"
        var events: [VoiceAssistantEvent] = []
        let observer = state.addVoiceAssistantObserver { events.append($0) }
        defer { state.removeVoiceAssistantObserver(observer) }

        state.noteVoiceCancelledTurn(sessionId: "stored-a", generation: 2)
        state.noteVoiceCancelledTurn(sessionId: "runtime-a", generation: 5)
        state.handleStreamEvent(.messageDelta(sessionId: "runtime-a", text: "older"), turnGeneration: 2)
        state.handleStreamEvent(.messageDelta(sessionId: "runtime-a", text: "straggler"), turnGeneration: 5)
        XCTAssertEqual(events, [], "Held by the newest note, whichever id it is under")

        state.handleStreamEvent(.messageDelta(sessionId: "runtime-a", text: "next"), turnGeneration: 6)
        state.handleStreamEvent(.messageDelta(sessionId: "runtime-a", text: "older again"), turnGeneration: 2)
        XCTAssertEqual(events, [
            .delta(sessionID: "runtime-a", text: "next"),
            .delta(sessionID: "runtime-a", text: "older again")
        ], "The next turn ends every note the chat had")
    }

    /// A cancel that read the chat again (a stale generation) stopped the
    /// turn Hermes named there: the note follows it, even when the socket
    /// never saw that turn, and only for a chat that showed a turn running.
    func testVoiceNoteFollowsTheTurnTheCancelStopped() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        var events: [VoiceAssistantEvent] = []
        let observer = state.addVoiceAssistantObserver { events.append($0) }
        defer { state.removeVoiceAssistantObserver(observer) }

        state.noteVoiceCancelledTurn(sessionId: "stored-a", generation: 4)
        state.noteVoiceStoppedTurn(sessionId: "stored-a", generation: 9, wasRunning: true, ifStill: state.voiceCancelNote(in: "stored-a").write)
        state.noteVoiceStoppedTurn(sessionId: "stored-a", generation: nil, wasRunning: true, ifStill: state.voiceCancelNote(in: "stored-a").write)
        state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "stopped turn"), turnGeneration: 9)
        XCTAssertEqual(events, [], "The note follows the stopped turn")
        state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "next"), turnGeneration: 10)
        XCTAssertEqual(events, [.delta(sessionID: "stored-a", text: "next")])

        // This socket's number was too high: the stale retry stopped a lower
        // turn, so the note comes down to it and the next turn is heard.
        events.removeAll()
        state.noteVoiceCancelledTurn(sessionId: "stored-a", generation: 15)
        state.noteVoiceStoppedTurn(sessionId: "stored-a", generation: 11, wasRunning: true, ifStill: state.voiceCancelNote(in: "stored-a").write)
        state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "stopped turn"), turnGeneration: 11)
        state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "next"), turnGeneration: 12)
        XCTAssertEqual(events, [.delta(sessionID: "stored-a", text: "next")], "Never held past the stopped turn")

        // A turn this socket never saw start: nothing was noted before the
        // cancel, and the turn it stopped is noted after.
        events.removeAll()
        state.noteVoiceStoppedTurn(sessionId: "stored-a", generation: 13, wasRunning: true, ifStill: state.voiceCancelNote(in: "stored-a").write)
        state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "unseen turn"), turnGeneration: 13)
        XCTAssertEqual(events, [], "The stopped turn is noted though the socket never saw it")
        state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "next"), turnGeneration: 14)
        XCTAssertEqual(events, [.delta(sessionID: "stored-a", text: "next")])

        // A chat that showed nothing running notes nothing.
        events.removeAll()
        state.noteVoiceStoppedTurn(sessionId: "stored-a", generation: 20, wasRunning: false, ifStill: state.voiceCancelNote(in: "stored-a").write)
        state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "idle chat"), turnGeneration: 20)
        XCTAssertEqual(events, [.delta(sessionID: "stored-a", text: "idle chat")])
    }

    /// A failed cancel puts back the note an earlier cancel left, and a
    /// stopped turn's note waits for the cancel that wrote it.
    func testFailedCancelRestoresAnEarlierNote() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        var events: [VoiceAssistantEvent] = []
        let observer = state.addVoiceAssistantObserver { events.append($0) }
        defer { state.removeVoiceAssistantObserver(observer) }

        state.noteVoiceCancelledTurn(sessionId: "stored-a", generation: 7)
        let earlier = state.voiceCancelNote(in: "stored-a")
        state.noteVoiceCancelledTurn(sessionId: "stored-a", generation: 9)
        state.restoreVoiceCancelNote(in: "stored-a", to: earlier, ifStill: state.voiceCancelNote(in: "stored-a").write)
        XCTAssertEqual(state.voiceCancelNote(in: "stored-a"), earlier)
        state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "straggler"), turnGeneration: 7)
        XCTAssertEqual(events, [], "The earlier note still holds its turn")

        // A cancel whose note another cancel replaced doesn't move it.
        let stale = state.voiceCancelNote(in: "stored-a").write
        state.noteVoiceCancelledTurn(sessionId: "stored-a", generation: 12)
        state.noteVoiceStoppedTurn(sessionId: "stored-a", generation: 8, wasRunning: true, ifStill: stale)
        state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "newer straggler"), turnGeneration: 12)
        XCTAssertEqual(events, [], "The other cancel's note stands")
    }

    /// A failed cancel takes back only its own note: another cancel that
    /// noted the chat meanwhile keeps its note, even naming the same turn.
    func testFailedCancelTakesBackOnlyItsOwnNote() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        var events: [VoiceAssistantEvent] = []
        let observer = state.addVoiceAssistantObserver { events.append($0) }
        defer { state.removeVoiceAssistantObserver(observer) }

        // Alone, a failed cancel leaves no note.
        let found = state.voiceCancelNote(in: "stored-a")
        state.noteVoiceCancelledTurn(sessionId: "stored-a", generation: 7)
        state.restoreVoiceCancelNote(in: "stored-a", to: found, ifStill: state.voiceCancelNote(in: "stored-a").write)
        XCTAssertEqual(state.voiceCancelNote(in: "stored-a"), found)

        // Overlapping: the first cancel fails after a second one noted.
        let firstFound = state.voiceCancelNote(in: "stored-a")
        state.noteVoiceCancelledTurn(sessionId: "stored-a", generation: 7)
        let firstWrite = state.voiceCancelNote(in: "stored-a").write
        state.noteVoiceCancelledTurn(sessionId: "stored-a", generation: 7)
        state.restoreVoiceCancelNote(in: "stored-a", to: firstFound, ifStill: firstWrite)
        state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "straggler"), turnGeneration: 7)
        XCTAssertEqual(events, [], "The second cancel's note still holds the turn")
    }

    /// A gateway frame as HermesClient hands it to AppState.
    private func frame(_ json: String) throws -> StreamEvent {
        let data = try XCTUnwrap(json.data(using: .utf8))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(StreamEventParser.parse(params: AnyCodable.from(object)))
    }

    private func assistantRows(in state: AppState) -> [String] {
        state.messages.filter { $0.role == .assistant }.map(\.content)
    }

    /// Commentary Hermes delivers only as `message.interim` (Codex-runtime
    /// commentary, `already_streamed: false`) stays above the final answer.
    func testUnstreamedInterimCommentaryStaysAboveTheAnswer() throws {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")

        state.handleStreamEvent(.messageStart(sessionId: "stored-a"))
        state.handleStreamEvent(try frame(#"""
        {"type": "message.interim", "session_id": "stored-a", "payload": {"text": "Looking at the logs first.", "already_streamed": false}}
        """#))
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "read_file", toolInput: nil, toolID: "t1"))
        state.handleStreamEvent(.toolComplete(sessionId: "stored-a", toolName: "read_file", toolOutput: "ok", toolID: "t1"))
        state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "All clear."))
        state.handleStreamEvent(try frame(#"""
        {"type": "message.complete", "session_id": "stored-a", "payload": {"text": "All clear.", "status": "complete"}}
        """#))
        state.handleStreamEvent(.messageStart(sessionId: "stored-a"))

        XCTAssertEqual(assistantRows(in: state), ["Looking at the logs first.", "All clear."])
        let commentary = try XCTUnwrap(state.messages.firstIndex { $0.content == "Looking at the logs first." })
        let tool = try XCTUnwrap(state.messages.firstIndex { $0.role == .tool })
        XCTAssertLessThan(commentary, tool)
        XCTAssertEqual(state.messages[commentary].aside, .live)
        let answer = try XCTUnwrap(state.messages.lastIndex { $0.content == "All clear." })
        XCTAssertNil(state.messages[answer].aside)
    }

    /// A running call's own progress lands on its card, and ends with it.
    func testToolProgressLandsOnItsRunningCard() throws {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        let limit = ToolStepLimit(seconds: 60, isWait: true)

        state.handleStreamEvent(.messageStart(sessionId: "stored-a"))
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "upscale", toolInput: nil, toolID: "t1", limit: limit))
        XCTAssertEqual(state.messages.last?.tool?.limit, limit)

        // A card kept from before a resume takes its limit from the start said again.
        let card = try XCTUnwrap(state.messages.lastIndex { $0.tool?.id == "t1" })
        state.messages[card].tool?.limit = nil
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "upscale", toolInput: nil, toolID: "t1", limit: limit))
        XCTAssertEqual(state.messages.filter { $0.tool?.id == "t1" }.map(\.tool?.limit), [limit])
        state.handleStreamEvent(try frame(#"""
        {"type": "tool.progress", "session_id": "stored-a", "payload": {"tool_id": "t1", "percent": 40, "message": "Picture 2 of 5"}}
        """#))
        // Words alone keep the share it last gave.
        state.handleStreamEvent(try frame(#"""
        {"type": "tool.progress", "session_id": "stored-a", "payload": {"tool_id": "t1", "message": "Saving"}}
        """#))
        XCTAssertEqual(state.messages.last?.tool?.progress?.fraction, 0.4)
        XCTAssertEqual(state.messages.last?.tool?.progress?.message, "Saving")

        // With a second call beside it, each word goes to the call it names.
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "upscale", toolInput: nil, toolID: "t2"))
        state.handleStreamEvent(try frame(#"""
        {"type": "tool.progress", "session_id": "stored-a", "payload": {"tool_id": "t1", "percent": 60}}
        """#))
        XCTAssertEqual(state.messages.first { $0.tool?.id == "t1" }?.tool?.progress?.fraction, 0.6)
        XCTAssertNil(state.messages.first { $0.tool?.id == "t2" }?.tool?.progress)

        state.handleStreamEvent(.toolComplete(sessionId: "stored-a", toolName: "upscale", toolOutput: "ok", toolID: "t1"))
        let finished = state.messages
        XCTAssertNil(finished.first { $0.tool?.id == "t1" }?.tool?.progress)
        state.handleStreamEvent(try frame(#"""
        {"type": "tool.progress", "session_id": "stored-a", "payload": {"tool_id": "t1", "percent": 90}}
        """#))
        XCTAssertEqual(state.messages, finished, "one that lands late says nothing")
    }

    /// Stop leaves a call's card running; its bar must not come back with
    /// the next turn.
    func testAStoppedStepKeepsNoLimitForTheNextTurn() throws {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        state.handleStreamEvent(.messageStart(sessionId: "stored-a"))
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "wait", toolInput: nil, toolID: "t1",
                                           limit: ToolStepLimit(seconds: 60, isWait: true)))
        XCTAssertNotNil(state.messages.last?.tool?.limit)
        state.handleStreamEvent(.messageInterrupted(sessionId: "stored-a"))
        let card = try XCTUnwrap(state.messages.last { $0.tool?.id == "t1" }?.tool)
        XCTAssertNil(card.limit)
        XCTAssertNil(card.progress)

        // Its start replayed after a resync doesn't bring the bar back
        // (issue 5668), nor does a second replay once the first said the
        // chat runs.
        for _ in 0..<2 {
            state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "wait", toolInput: nil, toolID: "t1",
                                               limit: ToolStepLimit(seconds: 60, isWait: true)))
        }
        let replayed = state.messages.filter { $0.tool?.id == "t1" }
        XCTAssertEqual(replayed.count, 1)
        XCTAssertNil(replayed.first?.tool?.limit)
    }

    /// Streamed commentary beside a tool call (`already_streamed: true`) is
    /// sealed once and kept when the turn completes, instead of vanishing
    /// with the partials.
    func testStreamedInterimCommentaryIsKeptOnce() throws {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")

        state.handleStreamEvent(.messageStart(sessionId: "stored-a"))
        state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "Checking "))
        state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "the logs."))
        state.handleStreamEvent(try frame(#"""
        {"type": "message.interim", "session_id": "stored-a", "payload": {"text": "Checking the logs.", "already_streamed": true}}
        """#))
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "read_file", toolInput: nil, toolID: "t1"))
        state.handleStreamEvent(.toolComplete(sessionId: "stored-a", toolName: "read_file", toolOutput: "ok", toolID: "t1"))
        state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "Done."))
        state.handleStreamEvent(try frame(#"""
        {"type": "message.complete", "session_id": "stored-a", "payload": {"text": "Done.", "status": "complete"}}
        """#))
        state.handleStreamEvent(.messageStart(sessionId: "stored-a"))

        XCTAssertEqual(assistantRows(in: state), ["Checking the logs.", "Done."])
        XCTAssertFalse(state.messages.contains { $0.role == .partial })
    }

    /// The previewed answer's row keeps the interim's time, so the turn's
    /// length is counted to its end, the tools after it included.
    func testPreviewedFinalAnswerCountsTheWholeTurn() throws {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        let started = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-72))
        state.messages = [ChatMessage(id: "u", role: .user, content: "Check", timestamp: started)]
        state.handleStreamEvent(.messageStart(sessionId: "stored-a"))
        state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "Here it is."))
        state.handleStreamEvent(try frame(#"""
        {"type": "message.interim", "session_id": "stored-a", "payload": {"text": "Here it is.", "already_streamed": true}}
        """#))
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "todo", toolInput: nil, toolID: "t1"))
        state.handleStreamEvent(.toolComplete(sessionId: "stored-a", toolName: "todo", toolOutput: "ok", toolID: "t1"))
        state.handleStreamEvent(try frame(#"""
        {"type": "message.complete", "session_id": "stored-a", "payload": {"text": "Here it is.", "status": "complete", "response_previewed": true}}
        """#))
        state.handleStreamEvent(.messageStart(sessionId: "stored-a"))
        let reply = try XCTUnwrap(state.messages.first { $0.content == "Here it is." })
        XCTAssertEqual(try XCTUnwrap(reply.turnDuration), 72, accuracy: 10)
    }

    /// A final answer Hermes marks as already delivered (`response_previewed`
    /// / `response_reused`: the turn ended on the text it sealed as an
    /// interim) settles onto that row and is not painted a second time.
    func testPreviewedFinalAnswerIsNotPaintedTwice() throws {
        for flags in [#""response_previewed": true, "response_reused": true"#, #""response_previewed": true"#, #""response_reused": true"#] {
            let state = makeAppState()
            installActiveSession(state, id: "stored-a")

            state.handleStreamEvent(.messageStart(sessionId: "stored-a"))
            state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "Here it is."))
            state.handleStreamEvent(try frame(#"""
            {"type": "message.interim", "session_id": "stored-a", "payload": {"text": "Here it is.", "already_streamed": true}}
            """#))
            state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "todo", toolInput: nil, toolID: "t1"))
            state.handleStreamEvent(.toolComplete(sessionId: "stored-a", toolName: "todo", toolOutput: "ok", toolID: "t1"))
            state.handleStreamEvent(try frame(#"""
            {"type": "message.complete", "session_id": "stored-a", "payload": {"text": "Here it is.", "status": "complete", \#(flags)}}
            """#))
            XCTAssertEqual(state.streamingText, "", flags)
            state.handleStreamEvent(.messageStart(sessionId: "stored-a"))

            XCTAssertEqual(assistantRows(in: state), ["Here it is."], flags)
            XCTAssertNil(try XCTUnwrap(state.messages.first { $0.content == "Here it is." }).aside, "the previewed reply settles onto its interim row as the reply")
        }
    }

    /// A provider that numbers its calls per turn gives a later turn's call
    /// an earlier one's id: it draws a card of its own, and its result goes
    /// to that card, while a start replayed within the turn stays one card.
    func testToolStartWithAnEarlierTurnsIdDrawsItsOwnCard() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        let id = "functions.web_search:0"
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "web_search", toolInput: nil, toolID: id))
        state.handleStreamEvent(.toolComplete(sessionId: "stored-a", toolName: "web_search", toolOutput: "first", toolID: id))
        state.messages.append(ChatMessage(id: "u2", role: .user, content: "And now?", timestamp: "2"))
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "web_search", toolInput: nil, toolID: id))
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "web_search", toolInput: nil, toolID: id))
        state.handleStreamEvent(.toolComplete(sessionId: "stored-a", toolName: "web_search", toolOutput: "second", toolID: id))

        XCTAssertEqual(state.messages.filter { $0.role == .tool }.map { $0.tool?.output }, ["first", "second"])
    }

    func testToolStartReplayedAfterASteerStaysOneCard() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        let id = "call_1"
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "web_search", toolInput: nil, toolID: id))
        var steer = ChatMessage(id: "s1", role: .user, content: "Also check prices", timestamp: "2")
        steer.displayKind = ChatMessage.steerDisplayKind
        state.messages.append(steer)
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "web_search", toolInput: nil, toolID: id))

        XCTAssertEqual(state.messages.filter { $0.role == .tool }.count, 1)
    }

    func testToolStartReplayedAfterARedirectStaysOneCard() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "web_search", toolInput: nil, toolID: "call_1"))
        state.messages.append(ChatMessage(id: AppState.localCorrectionIDPrefix + "1", role: .user, content: "Make it Alex", timestamp: "2"))
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "web_search", toolInput: nil, toolID: "call_1"))

        XCTAssertEqual(state.messages.filter { $0.role == .tool }.count, 1)
    }

    func testQueuedPromptsTurnDrawsItsOwnCardForAnEarlierId() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        let id = "functions.web_search:0"
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "web_search", toolInput: nil, toolID: id))
        state.handleStreamEvent(.toolComplete(sessionId: "stored-a", toolName: "web_search", toolOutput: "first", toolID: id))
        var queued = ChatMessage(id: "q1", role: .user, content: "Then the weather", timestamp: "2")
        queued.isQueuedPrompt = true
        state.messages.append(queued)
        state.noteQueuedTurnStarted(sessionID: "stored-a", admissionID: "adm-q1")
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "web_search", toolInput: nil, toolID: id))
        state.handleStreamEvent(.toolComplete(sessionId: "stored-a", toolName: "web_search", toolOutput: "second", toolID: id))

        XCTAssertEqual(state.messages.filter { $0.role == .tool }.map { $0.tool?.output }, ["first", "second"])
    }

    /// A queued prompt that arrived before the running turn's steps moves
    /// below them once its turn starts, so those steps stay that turn's.
    func testAStartedQueuedPromptMovesBelowTheTurnItWaitedIn() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        let id = "functions.web_search:0"
        var queued = ChatMessage(id: "q1", role: .user, content: "Then the weather", timestamp: "2")
        queued.isQueuedPrompt = true
        state.messages.append(queued)
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "web_search", toolInput: nil, toolID: id))
        state.handleStreamEvent(.toolComplete(sessionId: "stored-a", toolName: "web_search", toolOutput: "first", toolID: id))
        state.noteQueuedTurnStarted(sessionID: "stored-a", admissionID: "adm-q1")
        XCTAssertEqual(state.messages.last?.id, "q1")
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "web_search", toolInput: nil, toolID: id))
        state.handleStreamEvent(.toolComplete(sessionId: "stored-a", toolName: "web_search", toolOutput: "second", toolID: id))

        XCTAssertEqual(state.messages.filter { $0.role == .tool }.map { $0.tool?.output }, ["first", "second"])
    }

    /// Two turns calling `conduit_maps` under one reused id each open their
    /// own Go confirmation; a replayed result of the finished card doesn't
    /// again (#3758's leftovers, issue 3769).
    func testMapsResultsUnderAReusedIdEachRegisterTheirPromptOnce() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        let id = "functions.conduit_maps:0"
        func sent(_ prompt: String) -> String {
            #"{"action":"navigate","status":"sent","prompt_id":"\#(prompt)"}"#
        }
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "conduit_maps", toolInput: nil, toolID: id))
        state.handleStreamEvent(.toolComplete(sessionId: "stored-a", toolName: "conduit_maps", toolOutput: sent("p1"), toolID: id))
        XCTAssertEqual(state.mapsNavigateExpected?.promptID, "p1")

        state.mapsNavigateExpected = nil
        state.handleStreamEvent(.toolComplete(sessionId: "stored-a", toolName: "conduit_maps", toolOutput: sent("p1"), toolID: id))
        XCTAssertNil(state.mapsNavigateExpected, "a replayed result of a complete card")

        state.messages.append(ChatMessage(id: "u2", role: .user, content: "Now the airport", timestamp: "2"))
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "conduit_maps", toolInput: nil, toolID: id))
        state.handleStreamEvent(.toolComplete(sessionId: "stored-a", toolName: "conduit_maps", toolOutput: sent("p2"), toolID: id))
        XCTAssertEqual(state.mapsNavigateExpected?.promptID, "p2")
    }

    /// A queued prompt still waiting (another client's Queue send, or one
    /// read back mid-wait) sits inside the running turn: a resume's replayed
    /// start stays one card, and the result lands on it (issue 3769).
    func testToolStartReplayedPastAWaitingQueuedPromptStaysOneCard() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        let id = "call_1"
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "web_search", toolInput: nil, toolID: id))
        var queued = ChatMessage(id: "q1", role: .user, content: "Then the weather", timestamp: "2")
        queued.isQueuedPrompt = true
        state.messages.append(queued)
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "web_search", toolInput: nil, toolID: id))
        state.handleStreamEvent(.toolComplete(sessionId: "stored-a", toolName: "web_search", toolOutput: "done", toolID: id))

        let tools = state.messages.filter { $0.role == .tool }
        XCTAssertEqual(tools.map { $0.tool?.output }, ["done"])
        XCTAssertFalse(state.messages.first { $0.id == "q1" }?.queuedTurnStarted ?? true)
    }

    func testToolStartFlushesPendingReasoningAndPreservesOrdering() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")

        feedReasoning(
            ["deciding which file to inspect ", "before the tool runs"],
            sessionId: "stored-a",
            state: state
        )
        state.handleStreamEvent(
            .toolStart(sessionId: "stored-a", toolName: "read_file", toolInput: nil)
        )

        XCTAssertEqual(
            reasoningCards(in: state).first?.content,
            "deciding which file to inspect before the tool runs"
        )
        XCTAssertEqual(state.messages.last?.role, .tool)
        guard let reasoningIndex = state.messages.firstIndex(where: { $0.role == .reasoning }),
              let toolIndex = state.messages.firstIndex(where: { $0.role == .tool })
        else {
            return XCTFail("Expected reasoning card followed by tool card")
        }
        XCTAssertLessThan(reasoningIndex, toolIndex)

        // Reasoning that resumes after a tool belongs to a fresh live card,
        // never the finalized one.
        feedReasoning(["post-tool thinking "], sessionId: "stored-a", state: state)
        forceFlushPendingReasoning(on: state)
        XCTAssertEqual(reasoningCards(in: state).count, 1)
        XCTAssertEqual(liveReasoningContent(on: state), "post-tool thinking ")
    }

    func testMessageErrorFlushesPendingReasoningWithoutStaleDelayedPublish() async throws {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")

        // Two chunks guarantee a coalesced publish is actually pending when
        // the boundary arrives; one chunk would mount the card fully and
        // make the flush assertion trivially pass.
        feedReasoning(
            ["mid-flight reasoning ", "still open"],
            sessionId: "stored-a",
            state: state
        )
        state.handleStreamEvent(
            .messageError(sessionId: "stored-a", message: "gateway exploded")
        )

        XCTAssertEqual(
            reasoningCards(in: state).first?.content,
            "mid-flight reasoning still open"
        )
        XCTAssertEqual(state.errorMessage, "gateway exploded")

        // No coalesced publish may fire after the boundary: not the
        // transcript equality, and not even a single republication.
        var postBoundaryPublications = 0
        let cancellable = state.shownChat.messagesValues.dropFirst().sink { _ in
            postBoundaryPublications += 1
        }
        try await Task.sleep(for: .milliseconds(250))
        cancellable.cancel()
        XCTAssertEqual(postBoundaryPublications, 0)
        XCTAssertEqual(
            reasoningCards(in: state).first?.content,
            "mid-flight reasoning still open"
        )
    }

    func testMessageInterruptedFlushesPendingReasoningWithoutStaleDelayedPublish() async throws {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")

        feedReasoning(
            ["about to be ", "interrupted"],
            sessionId: "stored-a",
            state: state
        )
        state.handleStreamEvent(.messageInterrupted(sessionId: "stored-a"))

        XCTAssertEqual(
            reasoningCards(in: state).first?.content,
            "about to be interrupted"
        )

        var postBoundaryPublications = 0
        let cancellable = state.shownChat.messagesValues.dropFirst().sink { _ in
            postBoundaryPublications += 1
        }
        try await Task.sleep(for: .milliseconds(250))
        cancellable.cancel()
        XCTAssertEqual(postBoundaryPublications, 0)
        XCTAssertEqual(
            reasoningCards(in: state).first?.content,
            "about to be interrupted"
        )
    }

    func testShowSidebarSuppressesReasoningPublishUntilClosed() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")

        feedReasoning(["visible "], sessionId: "stored-a", state: state)
        XCTAssertEqual(liveReasoningContent(on: state), "visible ")

        // The drawer suppresses coalesced reasoning publications while it is
        // animating; the buffer stays authoritative.
        state.showSidebar = true
        feedReasoning(["hidden ", "while draining"], sessionId: "stored-a", state: state)
        XCTAssertEqual(liveReasoningContent(on: state), "visible ")

        state.showSidebar = false
        XCTAssertEqual(
            liveReasoningContent(on: state),
            "visible hidden while draining"
        )
        // The suppression flush publishes the projection; it must not commit
        // the still-streaming segment into the transcript.
        XCTAssertEqual(reasoningCards(in: state).count, 0)
    }

    func testReasoningDeltaDuringCompletionDrainMountsFreshCardAfterAssistant() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")

        feedReasoning(["pre-complete "], sessionId: "stored-a", state: state)
        state.handleStreamEvent(
            .messageComplete(
                sessionId: "stored-a",
                messageId: "assistant-1",
                content: "Final answer",
                reasoning: nil
            )
        )
        // A delta racing the drain window finalizes the pending completion
        // first, then mounts a fresh live card — the pre-projection behavior,
        // with no buffered text lost. The fresh segment stays in the
        // projection until its own boundary.
        state.handleStreamEvent(
            .reasoningDelta(sessionId: "stored-a", text: "late thought")
        )

        XCTAssertEqual(state.messages.map(\.role), [.reasoning, .assistant])
        XCTAssertEqual(liveReasoningContent(on: state), "late thought")

        // The next turn boundary commits the late segment in order.
        state.handleStreamEvent(.messageStart(sessionId: "stored-a"))
        XCTAssertEqual(state.messages.map(\.role), [.reasoning, .assistant, .reasoning])
        XCTAssertEqual(state.messages.last?.content, "late thought")
    }

    func testCompletionReasoningTraceDoesNotDuplicateStreamedCard() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")

        feedReasoning(
            ["streamed so far ", "still streaming"],
            sessionId: "stored-a",
            state: state
        )
        state.handleStreamEvent(
            .messageComplete(
                sessionId: "stored-a",
                messageId: "assistant-1",
                content: "Final answer",
                reasoning: "full trace"
            )
        )
        state.handleStreamEvent(.messageStart(sessionId: "stored-a"))

        // Completion repeating the trace after streamed reasoning keeps the
        // streamed card; it must not append a duplicate thinking box.
        XCTAssertEqual(reasoningCards(in: state).count, 1)
        XCTAssertEqual(
            reasoningCards(in: state).first?.content,
            "streamed so far still streaming"
        )
    }

    func testCompletionOnlyReasoningSurvivesFullReasoningStateReset() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")

        // Turn one streamed reasoning: receivedReasoningForCurrentTurn == true.
        feedReasoning(["prior turn reasoning "], sessionId: "stored-a", state: state)
        state.handleStreamEvent(.messageStart(sessionId: "stored-a"))
        XCTAssertEqual(reasoningCards(in: state).count, 1)

        // A full state reset (disconnect) must restore the ENTIRE per-turn
        // reasoning state machine — a stale turn flag would make the next
        // session's completion-carried reasoning look already-streamed and
        // silently discard it.
        state.disconnect()
        installActiveSession(state, id: "stored-b")

        state.handleStreamEvent(
            .messageComplete(
                sessionId: "stored-b",
                messageId: "assistant-b",
                content: "Answer",
                reasoning: "completion-only reasoning"
            )
        )
        // Force the drained completion synchronously.
        state.handleStreamEvent(.messageStart(sessionId: "stored-b"))

        let cards = reasoningCards(in: state)
        XCTAssertEqual(cards.count, 1)
        XCTAssertEqual(cards.first?.content, "completion-only reasoning")
        XCTAssertFalse(
            state.messages.contains { $0.content.contains("prior turn") },
            "Session A reasoning must not leak into session B's transcript"
        )
    }

    func testToolBoundaryDoesNotEraseTurnReasoningFlagAtCompletion() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")

        feedReasoning(["pre-tool reasoning"], sessionId: "stored-a", state: state)
        state.handleStreamEvent(
            .toolStart(sessionId: "stored-a", toolName: "read_file", toolInput: nil)
        )
        state.handleStreamEvent(
            .toolComplete(sessionId: "stored-a", toolName: "read_file", toolOutput: "result")
        )
        state.handleStreamEvent(
            .messageComplete(
                sessionId: "stored-a",
                messageId: "assistant-1",
                content: "Final answer",
                reasoning: "full completion trace"
            )
        )
        // Force the drained completion synchronously.
        state.handleStreamEvent(.messageStart(sessionId: "stored-a"))

        // A tool boundary ends the reasoning SEGMENT, not the turn: reasoning
        // streamed before the tool still counts as this turn's reasoning, so
        // the completion-carried trace must not mount a duplicate card.
        let cards = reasoningCards(in: state)
        XCTAssertEqual(cards.count, 1)
        XCTAssertEqual(cards.first?.content, "pre-tool reasoning")

        guard let reasoningIndex = state.messages.firstIndex(where: { $0.role == .reasoning }),
              let toolIndex = state.messages.firstIndex(where: { $0.role == .tool }),
              let assistantIndex = state.messages.firstIndex(where: { $0.id == "assistant-1" })
        else {
            return XCTFail("Expected reasoning, tool, and assistant messages")
        }
        XCTAssertLessThan(reasoningIndex, toolIndex)
        XCTAssertLessThan(toolIndex, assistantIndex)
        XCTAssertEqual(state.messages[assistantIndex].content, "Final answer")
        XCTAssertEqual(state.messages[toolIndex].tool?.status, .complete)
    }

    /// A provider's stray newline between two tool calls opened a thinking
    /// card with a time and nothing in it (issue 5455, desktop#2583).
    func testWhitespaceReasoningOpensNoCardBetweenSteps() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        for (step, blank) in ["\n", " \n\n", "\t", "\u{00A0}"].enumerated() {
            feedReasoning([blank, blank], sessionId: "stored-a", state: state)
            XCTAssertNil(state.liveReasoningSegment, "nothing to show yet")
            XCTAssertTrue(state.turnState.isRunning, "the turn still runs")
            state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "read_file", toolInput: "\(step)"))
            state.handleStreamEvent(.toolComplete(sessionId: "stored-a", toolName: "read_file", toolOutput: "ok"))
        }
        feedReasoning(["\n"], sessionId: "stored-a", state: state)
        state.handleStreamEvent(.messageInterrupted(sessionId: "stored-a"))

        XCTAssertEqual(reasoningCards(in: state).count, 0)
        XCTAssertEqual(state.messages.filter { $0.role == .tool }.count, 4)

        // Words after a stray newline still show.
        state.handleStreamEvent(.messageStart(sessionId: "stored-a"))
        feedReasoning(["\n", "Now go"], sessionId: "stored-a", state: state)
        forceFlushPendingReasoning(on: state)
        XCTAssertEqual(liveReasoningContent(on: state)?.trimmingCharacters(in: .whitespacesAndNewlines), "Now go")
    }

    /// Spacing inside a thought is the thought's own.
    func testWhitespaceInsideAThoughtIsKept() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        feedReasoning(["Plan:", "\n\n", "  - look", "\n", "  - write"], sessionId: "stored-a", state: state)
        forceFlushPendingReasoning(on: state)
        XCTAssertEqual(liveReasoningContent(on: state), "Plan:\n\n  - look\n  - write")
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "read_file", toolInput: nil))
        XCTAssertEqual(reasoningCards(in: state).map(\.content), ["Plan:\n\n  - look\n  - write"])
        XCTAssertNotNil(reasoningCards(in: state).first?.stepDuration)

        // An indent that comes before its words is theirs too, but not once
        // something else came between them.
        state.handleStreamEvent(.messageStart(sessionId: "stored-a"))
        feedReasoning(["    ", "step"], sessionId: "stored-a", state: state)
        forceFlushPendingReasoning(on: state)
        XCTAssertEqual(liveReasoningContent(on: state), "    step")
        state.handleStreamEvent(.messageStart(sessionId: "stored-a"))
        feedReasoning(["    "], sessionId: "stored-a", state: state)
        state.settleReasoningSegmentIntoTranscript()
        feedReasoning(["next"], sessionId: "stored-a", state: state)
        XCTAssertEqual(liveReasoningContent(on: state), "next")
    }

    /// A read of the chat can bring in the finished reply with its thinking
    /// before the completion settles: the completion's copy isn't drawn again,
    /// after a stray newline or after no reasoning at all. The same thought on
    /// an earlier turn is another thought.
    func testCompletionsTraceIsNotDrawnTwiceOnceTheChatWasRead() {
        for streamed in [["\n"], []] {
            for readFirst in [true, false] {
                let state = makeAppState()
                installActiveSession(state, id: "stored-a")
                state.messages = [
                    ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1"),
                    ChatMessage(id: "41-reasoning", role: .reasoning, content: "the trace", timestamp: "2"),
                    ChatMessage(id: "41", role: .assistant, content: "First", timestamp: "2"),
                    ChatMessage(id: "u2", role: .user, content: "Again", timestamp: "3")
                ]
                feedReasoning(streamed, sessionId: "stored-a", state: state)
                state.handleStreamEvent(.messageComplete(
                    sessionId: "stored-a", messageId: "42", content: "Final answer", reasoning: "the trace"
                ))
                if readFirst {
                    state.messages += [
                        ChatMessage(id: "42-reasoning", role: .reasoning, content: "the trace\n", timestamp: "4"),
                        ChatMessage(id: "42", role: .assistant, content: "Final answer", timestamp: "4")
                    ]
                }
                state.finalizePendingStreamingCompletion()
                XCTAssertEqual(
                    state.messages.map(\.role),
                    [.user, .reasoning, .assistant, .user, .reasoning, .assistant],
                    "streamed \(streamed), read first \(readFirst)"
                )
            }
        }
    }

    /// Whitespace alone isn't the turn's reasoning: the trace a completion
    /// carries still shows, and one of only whitespace leaves no card.
    func testWhitespaceReasoningDoesNotHideTheCompletionsTrace() {
        let traces: [(String, [String])] = [("the real trace", ["the real trace"]), (" \n", [])]
        for (trace, shown) in traces {
            let state = makeAppState()
            installActiveSession(state, id: "stored-a")
            feedReasoning(["\n"], sessionId: "stored-a", state: state)
            state.handleStreamEvent(.messageComplete(
                sessionId: "stored-a", messageId: "assistant-1", content: "Final answer", reasoning: trace
            ))
            // Force the drained completion synchronously.
            state.handleStreamEvent(.messageStart(sessionId: "stored-a"))
            XCTAssertEqual(reasoningCards(in: state).map(\.content), shown)
            XCTAssertEqual(state.messages.last?.content, "Final answer")
        }
    }

    func testStableToolIDsKeepConcurrentIdenticalCallsDistinctOutOfOrder() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")

        for toolID in ["call-a", "call-b"] {
            state.handleStreamEvent(.toolStart(
                sessionId: "stored-a", toolName: "terminal", toolInput: "git status", toolID: toolID
            ))
        }
        state.handleStreamEvent(.toolComplete(
            sessionId: "stored-a", toolName: "terminal", toolOutput: "b-output", toolID: "call-b"
        ))
        state.handleStreamEvent(.toolComplete(
            sessionId: "stored-a", toolName: "terminal", toolOutput: "a-output", toolID: "call-a"
        ))

        let tools = state.messages.compactMap(\.tool)
        XCTAssertEqual(tools.count, 2)
        XCTAssertEqual(tools.first { $0.id == "call-a" }?.output, "a-output")
        XCTAssertEqual(tools.first { $0.id == "call-b" }?.output, "b-output")

        // Replayed completion updates the same terminal card in place.
        state.handleStreamEvent(.toolComplete(
            sessionId: "stored-a", toolName: "terminal", toolOutput: "b-replayed", toolID: "call-b"
        ))
        XCTAssertEqual(state.messages.compactMap(\.tool).count, 2)
        XCTAssertEqual(state.messages.compactMap(\.tool).first { $0.id == "call-b" }?.output, "b-replayed")

        // A replayed start cannot re-arm a completed card with the same id.
        state.handleStreamEvent(.toolStart(
            sessionId: "stored-a", toolName: "terminal", toolInput: "git status", toolID: "call-a"
        ))
        XCTAssertEqual(state.messages.compactMap(\.tool).count, 2)
        XCTAssertEqual(state.messages.compactMap(\.tool).first { $0.id == "call-a" }?.status, .complete)

        // A completion for another known id must append its own result, not
        // steal either of the two same-name calls.
        state.handleStreamEvent(.toolComplete(
            sessionId: "stored-a", toolName: "terminal", toolOutput: "c-output", toolID: "call-c"
        ))
        XCTAssertEqual(state.messages.compactMap(\.tool).first { $0.id == "call-a" }?.output, "a-output")
        XCTAssertEqual(state.messages.compactMap(\.tool).first { $0.id == "call-b" }?.output, "b-replayed")
        XCTAssertEqual(state.messages.compactMap(\.tool).first { $0.id == "call-c" }?.status, .complete)
    }

    func testAmbiguousIdlessCompletionDoesNotGuessOrDestroyRunningCards() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "terminal", toolInput: "first"))
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "terminal", toolInput: "second"))
        state.handleStreamEvent(.toolComplete(sessionId: "stored-a", toolName: "terminal", toolOutput: "done"))

        let tools = state.messages.compactMap(\.tool)
        XCTAssertEqual(tools.count, 3, "An ID-less completion must not guess when multiple ID-less running cards exist")
        XCTAssertEqual(tools[0].status, .running)
        XCTAssertEqual(tools[0].input, "first")
        XCTAssertEqual(tools[1].status, .running)
        XCTAssertEqual(tools[1].input, "second")
        XCTAssertEqual(tools[2].status, .complete)
        XCTAssertEqual(tools[2].output, "done")
    }

    func testUniqueIdlessCompletionAdoptsRunningCardInPlace() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "terminal", toolInput: "first"))
        state.handleStreamEvent(.toolComplete(sessionId: "stored-a", toolName: "terminal", toolOutput: "done"))

        let tools = state.messages.compactMap(\.tool)
        XCTAssertEqual(tools.count, 1, "An ID-less completion should adopt the unique running card")
        XCTAssertEqual(tools[0].status, .complete)
        XCTAssertEqual(tools[0].input, "first")
        XCTAssertEqual(tools[0].output, "done")
    }

    func testIdentifiedCompletionAdoptsUniqueIdlessRunningTool() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "terminal", toolInput: "git status", toolID: nil))
        state.handleStreamEvent(.toolComplete(sessionId: "stored-a", toolName: "terminal", toolOutput: "clean", toolID: "call-xyz"))

        let tools = state.messages.compactMap(\.tool)
        XCTAssertEqual(tools.count, 1, "An identified completion should adopt a unique ID-less running card")
        XCTAssertEqual(tools[0].id, "call-xyz")
        XCTAssertEqual(tools[0].status, .complete)
        XCTAssertEqual(tools[0].input, "git status")
        XCTAssertEqual(tools[0].output, "clean")
    }

    func testIdentifiedCompletionDoesNotAdoptAmbiguousIdlessRunningTools() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "terminal", toolInput: "first", toolID: nil))
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "terminal", toolInput: "second", toolID: nil))
        state.handleStreamEvent(.toolComplete(sessionId: "stored-a", toolName: "terminal", toolOutput: "done", toolID: "call-xyz"))

        let tools = state.messages.compactMap(\.tool)
        XCTAssertEqual(tools.count, 3, "An identified completion must not guess when multiple ID-less running cards exist")
        XCTAssertEqual(tools[0].status, .running)
        XCTAssertEqual(tools[1].status, .running)
        XCTAssertEqual(tools[2].status, .complete)
        XCTAssertEqual(tools[2].id, "call-xyz")
        XCTAssertEqual(tools[2].output, "done")
    }

    func testIdlessCompletionAdoptsUniqueIdentifiedRunningToolPreservingToolID() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "terminal", toolInput: "git pull", toolID: "call-start-123"))
        state.handleStreamEvent(.toolComplete(sessionId: "stored-a", toolName: "terminal", toolOutput: "up to date", toolID: nil))

        let tools = state.messages.compactMap(\.tool)
        XCTAssertEqual(tools.count, 1, "An ID-less completion should adopt a unique identified running card")
        XCTAssertEqual(tools[0].id, "call-start-123", "Preserves the existing tool ID from the start event")
        XCTAssertEqual(tools[0].status, .complete)
        XCTAssertEqual(tools[0].input, "git pull")
        XCTAssertEqual(tools[0].output, "up to date")
    }

    func testIdlessCompletionDoesNotAdoptAmbiguousIdentifiedRunningTools() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "terminal", toolInput: "cmd 1", toolID: "call-1"))
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "terminal", toolInput: "cmd 2", toolID: "call-2"))
        state.handleStreamEvent(.toolComplete(sessionId: "stored-a", toolName: "terminal", toolOutput: "done", toolID: nil))

        let tools = state.messages.compactMap(\.tool)
        XCTAssertEqual(tools.count, 3, "An ID-less completion must not guess when multiple identified running cards exist")
        XCTAssertEqual(tools[0].status, .running)
        XCTAssertEqual(tools[0].id, "call-1")
        XCTAssertEqual(tools[1].status, .running)
        XCTAssertEqual(tools[1].id, "call-2")
        XCTAssertEqual(tools[2].status, .complete)
        XCTAssertNil(tools[2].id)
        XCTAssertEqual(tools[2].output, "done")
    }

    func testMultiSegmentTurnKeepsBothSegmentsAndSkipsCompletionTrace() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")

        // Two reasoning segments separated by tools inside ONE turn. Both
        // segment cards must survive to completion, and the completion-carried
        // trace must not append a third.
        feedReasoning(["first segment "], sessionId: "stored-a", state: state)
        state.handleStreamEvent(
            .toolStart(sessionId: "stored-a", toolName: "read_file", toolInput: nil)
        )
        feedReasoning(["second segment"], sessionId: "stored-a", state: state)
        state.handleStreamEvent(
            .toolComplete(sessionId: "stored-a", toolName: "read_file", toolOutput: "result")
        )
        state.handleStreamEvent(
            .messageComplete(
                sessionId: "stored-a",
                messageId: "assistant-1",
                content: "Final answer",
                reasoning: "full completion trace"
            )
        )
        state.handleStreamEvent(.messageStart(sessionId: "stored-a"))

        let cards = reasoningCards(in: state)
        XCTAssertEqual(cards.count, 2)
        XCTAssertEqual(cards.first?.content, "first segment ")
        XCTAssertEqual(cards.last?.content, "second segment")
        XCTAssertEqual(state.messages.last?.id, "assistant-1")
    }

    /// Mid-turn transcript rows (review summaries, clarify/approval cards,
    /// slash output, steer corrections) must not land below the live
    /// reasoning card's eventual commit: each append settles the segment
    /// first, preserving the pre-projection chronology, and reasoning that
    /// resumes afterwards mounts a fresh segment (tool-boundary precedent).
    func testMidTurnTranscriptAppendsCommitReasoningSegmentFirst() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")

        feedReasoning(["thinking about the change "], sessionId: "stored-a", state: state)
        state.handleStreamEvent(.reviewSummary(
            sessionId: "stored-a",
            activity: ReviewActivity(summary: "mid-turn review", details: nil, fullSessionId: nil)
        ))

        // The live card committed above the review row; nothing stays live.
        XCTAssertEqual(state.messages.map(\.role), [.reasoning, .system])
        XCTAssertEqual(state.messages.first?.content, "thinking about the change ")
        XCTAssertNil(state.liveReasoningSegment)

        // Reasoning that resumes after the interjection mounts a FRESH
        // segment, which the next mid-turn append commits the same way.
        feedReasoning(["second segment "], sessionId: "stored-a", state: state)
        state.handleStreamEvent(.approval(
            sessionId: "stored-a",
            activity: ApprovalActivity(
                sessionId: "stored-a",
                command: "run tests",
                description: "wants to run tests",
                choices: nil,
                allowPermanent: false,
                smartDenied: false,
                status: .pending,
                choice: nil,
                error: nil
            )
        ))
        XCTAssertEqual(state.messages.map(\.role), [.reasoning, .system, .reasoning, .approval])
        XCTAssertEqual(state.messages[2].content, "second segment ")

        feedReasoning(["third segment"], sessionId: "stored-a", state: state)
        state.handleStreamEvent(.clarify(
            sessionId: "stored-a",
            activity: ClarifyActivity(
                requestId: "req-1",
                questions: [
                    ClarifyQuestion(id: "q0", question: "which scope?", choices: [
                        ClarifyChoice(label: "A", value: "a"),
                        ClarifyChoice(label: "B", value: "b")
                    ])
                ]
            )
        ))
        XCTAssertEqual(
            state.messages.map(\.role),
            [.reasoning, .system, .reasoning, .approval, .reasoning, .clarify]
        )
        XCTAssertEqual(state.messages[4].content, "third segment")
        XCTAssertNil(state.liveReasoningSegment)
    }

    /// #572: Hermes' clarify tool.start is skipped, so the clarify card is
    /// the first boundary after the explanation streamed ahead of it. The
    /// explanation must commit above the card instead of staying in the
    /// live tail below it.
    func testClarifyCardCommitsPrecedingAssistantTextAboveIt() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")

        feedReasoning(["weighing options "], sessionId: "stored-a", state: state)
        state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "Two ways to do this. "))
        state.handleStreamEvent(.toolStart(sessionId: "stored-a", toolName: "clarify", toolInput: "{}", toolID: "clarify-tool"))
        state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "A is faster, B is safer."))
        state.handleStreamEvent(.clarify(sessionId: "stored-a", activity: clarifyActivity("req-1")))

        XCTAssertEqual(state.messages.map(\.role), [.reasoning, .partial, .clarify])
        XCTAssertEqual(state.messages[1].content, "Two ways to do this. A is faster, B is safer.")
        XCTAssertEqual(state.streamingText, "")

        // A replayed request updates the existing card in place: text that
        // streamed after the card stays live below it, not above.
        state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "Waiting on you."))
        state.handleStreamEvent(.clarify(sessionId: "stored-a", activity: clarifyActivity("req-1")))
        XCTAssertEqual(state.messages.map(\.role), [.reasoning, .partial, .clarify])
        forceFlushPendingReasoning(on: state)
        XCTAssertEqual(state.streamingText, "Waiting on you.")

        // A clarify with nothing buffered adds no empty partial row.
        let quiet = makeAppState()
        installActiveSession(quiet, id: "stored-a")
        quiet.handleStreamEvent(.clarify(sessionId: "stored-a", activity: clarifyActivity("req-2")))
        XCTAssertEqual(quiet.messages.map(\.role), [.clarify])
    }

    /// Approval and masked-input cards are the same kind of boundary: text
    /// streamed ahead of a live one commits above it.
    func testApprovalAndInputPromptCardsCommitPrecedingAssistantTextAboveThem() {
        let state = makeAppState()
        installActiveSession(state, id: "stored-a")

        state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "I need to run the tests."))
        state.handleStreamEvent(.approval(
            sessionId: "stored-a",
            activity: ApprovalActivity(
                sessionId: "stored-a",
                command: "run tests",
                description: "wants to run tests",
                choices: nil,
                allowPermanent: false,
                smartDenied: false,
                status: .pending,
                choice: nil,
                error: nil
            )
        ))
        XCTAssertEqual(state.messages.map(\.role), [.partial, .approval])
        XCTAssertEqual(state.messages.first?.content, "I need to run the tests.")

        state.handleStreamEvent(.messageDelta(sessionId: "stored-a", text: "Now the token."))
        state.handleStreamEvent(.inputPrompt(sessionId: "stored-a", activity: inputPromptActivity()))
        XCTAssertEqual(state.messages.map(\.role), [.partial, .approval, .partial, .inputPrompt])
        XCTAssertEqual(state.messages[2].content, "Now the token.")
    }

    private func inputPromptActivity() -> InputPromptActivity {
        var activity = InputPromptActivity(requestId: "srq-1", sessionId: "stored-a", kind: .secret)
        activity.envVar = "API_TOKEN"
        activity.prompt = "Paste the token"
        return activity
    }

    private func clarifyActivity(_ requestId: String) -> ClarifyActivity {
        ClarifyActivity(
            requestId: requestId,
            questions: [
                ClarifyQuestion(id: "q0", question: "which one?", choices: [
                    ClarifyChoice(label: "A", value: "a"),
                    ClarifyChoice(label: "B", value: "b")
                ])
            ]
        )
    }

    func testSessionSwitchDiscardsPendingReasoningPublishForNewSession() async {
        let replacementMessages = [
            ChatMessage(id: "new-1", role: .assistant, content: "Other session", timestamp: "1")
        ]
        let state = makeAppState(lifecycleOperations: ChatResumeLifecycleOperations(
            openSession: { _, sessionID, _ in
                SessionResumeResult(
                    sessionId: sessionID,
                    messages: replacementMessages,
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in }
        ))
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        state.connection = connection
        state.client = HermesClient(connection: connection, profile: "default")
        let origin = SessionSummary(
            id: "stored-a",
            alternateIds: [],
            title: "stored-a",
            model: "Hermes",
            updatedLabel: "now",
            profile: "default",
            source: .chat,
            isActive: false,
            isArchived: false,
            lineageRootId: nil
        )
        let destination = SessionSummary(
            id: "stored-b",
            alternateIds: [],
            title: "stored-b",
            model: "Hermes",
            updatedLabel: "now",
            profile: "default",
            source: .chat,
            isActive: false,
            isArchived: false,
            lineageRootId: nil
        )
        state.sessions = [origin, destination]
        state.activeSessionId = origin.id

        feedReasoning(
            ["stale reasoning ", "that must not leak"],
            sessionId: origin.id,
            state: state
        )
        let opened = await state.openSession(destination.id)
        XCTAssertTrue(opened)

        XCTAssertEqual(state.activeSessionId, destination.id)
        XCTAssertTrue(reasoningCards(in: state).isEmpty)
        XCTAssertNil(state.liveReasoningSegment)
        XCTAssertEqual(state.messages, replacementMessages)

        // Even a forced flush of any surviving pending state must not
        // reproduce the old session's reasoning inside the new transcript.
        forceFlushPendingReasoning(on: state)
        XCTAssertTrue(reasoningCards(in: state).isEmpty)
        XCTAssertNil(state.liveReasoningSegment)
        XCTAssertEqual(state.messages, replacementMessages)

        // Five 50 ms cadence periods: proves that after the session switch no
        // stale publish (guarded or not) can mutate the replacement transcript.
        try? await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(reasoningCards(in: state).isEmpty)
        XCTAssertNil(state.liveReasoningSegment)
        XCTAssertEqual(state.messages, replacementMessages)
    }

    func testBotChatToolRecoveryAndCleanupUnderBotProfileNamespace() async {
        let suite = "testBotChatToolRecovery.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            XCTFail("Failed to initialize UserDefaults suite")
            return
        }
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let cache = SessionPresentationCache(defaults: defaults)
        let state = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            sessionPresentationCache: cache
        )

        let botSessionID = "bot-session-1"
        let botProfile = "my-bot-profile"
        let dashboardProfile = "dashboard-default"

        state.setActiveProfileForTesting(dashboardProfile)
        installActiveSession(state, id: botSessionID)
        state.noteBotChatSessionForTesting(botSessionID, profile: botProfile)

        // 1. Begin a tool call in the bot chat
        state.handleStreamEvent(.toolStart(
            sessionId: botSessionID,
            toolName: "calculator",
            toolInput: "40 + 2",
            toolID: "call-calc-1"
        ))

        let toolInFlight = state.messages.compactMap(\.tool)
        XCTAssertEqual(toolInFlight.count, 1)
        XCTAssertEqual(toolInFlight.first?.status, .running)

        // Verify pending tool is stored under botProfile, NOT dashboardProfile
        let botPending = cache.merge([], profile: botProfile, sessionIDs: [botSessionID], includePendingTools: true)
        let dashboardPending = cache.merge([], profile: dashboardProfile, sessionIDs: [botSessionID], includePendingTools: true)
        XCTAssertEqual(botPending.compactMap(\.tool).map(\.id), ["call-calc-1"], "Pending tool must be persisted under the bot profile namespace")
        XCTAssertTrue(dashboardPending.isEmpty, "No pending tool entry should exist under the dashboard profile")

        // 2. Simulate reopen/recovery with running == true
        let recoverState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            sessionPresentationCache: cache
        )
        recoverState.setActiveProfileForTesting(dashboardProfile)
        installActiveSession(recoverState, id: botSessionID)
        recoverState.noteBotChatSessionForTesting(botSessionID, profile: botProfile)

        let resumeResultRunning = SessionResumeResult(
            sessionId: botSessionID,
            messages: [],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(true)])
        )
        let restored = recoverState.applyChatResume(resumeResultRunning)
        XCTAssertTrue(restored)
        let restoredTools = recoverState.messages.compactMap(\.tool)
        XCTAssertEqual(restoredTools.count, 1, "The running tool card must be restored from the bot profile cache")
        XCTAssertEqual(restoredTools.first?.id, "call-calc-1")
        XCTAssertEqual(restoredTools.first?.status, .running)

        // 3. Simulate completion/clean it up with running == false
        let resumeResultIdle = SessionResumeResult(
            sessionId: botSessionID,
            messages: [
                ChatMessage(
                    id: "tool-complete-gw",
                    role: .tool,
                    content: "",
                    timestamp: "now",
                    tool: ToolActivity(id: "call-calc-1", name: "calculator", input: "40 + 2", output: "42", status: .complete)
                )
            ],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
        )
        _ = recoverState.applyChatResume(resumeResultIdle)

        // Verify no stale dashboard-profile entry remains and bot-profile entry is cleared
        let updatedDashboardPending = cache.merge([], profile: dashboardProfile, sessionIDs: [botSessionID], includePendingTools: true)
        let updatedBotPending = cache.merge([], profile: botProfile, sessionIDs: [botSessionID], includePendingTools: true)
        XCTAssertTrue(updatedDashboardPending.isEmpty)
        XCTAssertTrue(updatedBotPending.filter { $0.tool?.status == .running }.isEmpty, "Pending tool side store must be cleaned up when running == false")
    }
}
