//
//  AuthorityQueueAppStateTests.swift
//  ConduitTests
//
//  The user's own message while it waits in a chat's queue on the
//  gateway's own listener: in the dock, never in the transcript too, and
//  back in the transcript when its turn starts.
//

import UIKit
import XCTest
@testable import Conduit

@MainActor
final class AuthorityQueueAppStateTests: XCTestCase {
    func testAnOwnSendTheQueueListsAsWaitingMovesToTheDockAndBackAtItsTurn() {
        let appState = makeAppState()
        appState.activeSessionId = "sess-q"
        let mine = ChatMessage(id: "local-1", role: .user, content: "later", timestamp: "1")
        appState.messages = [ChatMessage(id: "r1", role: .assistant, content: "Earlier", timestamp: "0"), mine]
        appState.noteOwnSend(admissionID: "adm-2", rowID: "local-1")

        // Held behind a turn a restart cut off, or behind another client's turn.
        appState.adoptOwnQueuedSends([
            QueuedPrompt(admissionID: "adm-1", text: "cut off", status: .unknown, executionGeneration: 1, sequence: 1),
            QueuedPrompt(admissionID: "adm-2", text: "later", status: .queued, sequence: 2)
        ])
        XCTAssertEqual(appState.messages.map(\.id), ["r1"], "Shown once: in the dock while it waits")

        appState.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-2")
        XCTAssertEqual(appState.messages.map(\.id), ["r1", "local-1"], "Back above its reply when its turn starts")
        XCTAssertNil(appState.takeQueuedSendRow(admissionID: "adm-2"))
    }

    func testAMessageAlreadyRunningOrAnotherClientsStaysWhereItIs() {
        let appState = makeAppState()
        appState.activeSessionId = "sess-q"
        appState.messages = [ChatMessage(id: "local-1", role: .user, content: "now", timestamp: "1")]
        appState.noteOwnSend(admissionID: "adm-1", rowID: "local-1")
        appState.adoptOwnQueuedSends([
            QueuedPrompt(admissionID: "adm-1", text: "now", status: .started, sequence: 1),
            QueuedPrompt(admissionID: "adm-9", text: "someone else", status: .queued, sequence: 2)
        ])
        XCTAssertEqual(appState.messages.map(\.id), ["local-1"])
        // Another client's queued turn starting adds nothing of ours.
        appState.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-9")
        XCTAssertEqual(appState.messages.map(\.id), ["local-1"])
    }

    func testATurnThatStartedBeforeItsReplyKeepsItsBubbleInTheTranscript() {
        let appState = makeAppState()
        appState.activeSessionId = "sess-q"
        appState.messages = [ChatMessage(id: "local-1", role: .user, content: "quick", timestamp: "1")]
        appState.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-1")
        appState.noteOwnSend(admissionID: "adm-1", rowID: "local-1")
        appState.adoptOwnQueuedSends([QueuedPrompt(admissionID: "adm-1", text: "quick", status: .queued, sequence: 1)])
        XCTAssertEqual(appState.messages.map(\.id), ["local-1"], "Its turn already runs: it never goes back to the dock")
    }

    func testALateRestoreGoesAboveTheRowsItsTurnStreamed() {
        let appState = makeAppState()
        appState.activeSessionId = "sess-q"
        appState.messages = [
            ChatMessage(id: "u-1", role: .user, content: "before", timestamp: "1"),
            ChatMessage(id: "a-1", role: .assistant, content: "its answer", timestamp: "2")
        ]
        appState.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-1")
        // The started turn streams before the edit's reply comes back.
        appState.messages.append(ChatMessage(id: "a-2", role: .assistant, content: "streaming", timestamp: "4"))
        appState.holdQueuedSendRow(ChatMessage(id: "local-1", role: .user, content: "edited", timestamp: "3"), admissionID: "adm-1")
        XCTAssertEqual(appState.messages.map(\.id), ["u-1", "a-1", "local-1", "a-2"])
    }

    func testAnotherConnectionCarriesNoQueueOrHeldBubble() {
        let appState = makeAppState()
        appState.authorityQueue.apply([QueuedPrompt(admissionID: "adm-1", text: "mine", status: .queued)], for: "sess-q")
        appState.holdQueuedSendRow(ChatMessage(id: "local-1", role: .user, content: "mine", timestamp: "1"), admissionID: "adm-1")
        appState.clearAuthorityQueueState()
        XCTAssertTrue(appState.authorityQueue.rows.isEmpty)
        XCTAssertNil(appState.authorityQueue.sessionID)
        XCTAssertNil(appState.takeQueuedSendRow(admissionID: "adm-1"))
    }

    /// Hermes admits every send as queued and publishes the queue before it
    /// starts the turn: the bubble stays in the chat, the dock stays empty
    /// and the chat keeps running, so nothing above the composer moves.
    func testASendIntoAnIdleChatStaysInTheChatWhileItsTurnStarts() {
        let appState = makeAppState()
        appState.activeSessionId = "sess-q"
        appState.messages = [ChatMessage(id: "local-1", role: .user, content: "hi", timestamp: "1")]
        appState.turnState = .running

        appState.handleStreamEvent(.sessionInfo(sessionId: "sess-q", snapshot: Self.snapshot(running: false, rows: [("adm-1", "queued")])))
        // The receipt comes after that push, as Hermes sends them.
        appState.noteOwnSend(admissionID: "adm-1", rowID: "local-1")
        appState.adoptOwnQueuedSends(appState.authorityQueue.rows)
        XCTAssertEqual(appState.messages.map(\.id), ["local-1"], "its bubble doesn't go to the dock")
        XCTAssertTrue(appState.authorityQueue.queued.isEmpty, "the dock doesn't show it")
        XCTAssertTrue(appState.turnState.isRunning, "the moment before its start isn't a turn that ended")

        appState.handleStreamEvent(.sessionInfo(sessionId: "sess-q", snapshot: Self.snapshot(running: true, rows: [("adm-1", "started")])))
        appState.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-1")
        XCTAssertEqual(appState.messages.map(\.id), ["local-1"], "shown once")
        XCTAssertTrue(appState.authorityQueue.starting.isEmpty)
    }

    /// A start that came before the next push takes the row off the dock's
    /// list at once, so it can't show waiting once the grace lapses.
    func testAStartBeforeTheNextPushTakesTheRowOffTheQueue() {
        let appState = makeAppState()
        appState.activeSessionId = "sess-q"
        appState.messages = [ChatMessage(id: "local-1", role: .user, content: "hi", timestamp: "1")]
        appState.handleStreamEvent(.sessionInfo(sessionId: "sess-q", snapshot: Self.snapshot(running: false, rows: [("adm-1", "queued")])))
        appState.noteOwnSend(admissionID: "adm-1", rowID: "local-1")
        appState.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-1")
        XCTAssertTrue(appState.authorityQueue.rows.isEmpty)
        XCTAssertEqual(appState.messages.map(\.id), ["local-1"])
    }

    /// A queue a Stop holds, or one waiting behind a turn, is waiting: the
    /// user's message goes to the dock at once, as before.
    func testAHeldQueueOrOneBehindATurnDocksAtOnce() {
        for snapshot in [
            Self.snapshot(running: false, rows: [("adm-1", "queued")], held: true),
            Self.snapshot(running: true, rows: [("adm-0", "started"), ("adm-1", "queued")]),
            Self.snapshot(running: false, rows: [("adm-0", "unknown"), ("adm-1", "queued")])
        ] {
            let appState = makeAppState()
            appState.activeSessionId = "sess-q"
            appState.messages = [ChatMessage(id: "local-1", role: .user, content: "later", timestamp: "1")]
            appState.noteOwnSend(admissionID: "adm-1", rowID: "local-1")
            appState.handleStreamEvent(.sessionInfo(sessionId: "sess-q", snapshot: snapshot))
            XCTAssertTrue(appState.messages.isEmpty, "in the dock while it waits")
            XCTAssertEqual(appState.authorityQueue.queued.map(\.admissionID), ["adm-1"])
        }
    }

    /// Rows still waiting a second after a push that would start them show
    /// as waiting after all, and the user's message goes to the dock.
    func testAStartingRowStillWaitingAfterTheGraceShowsWaiting() async throws {
        let appState = makeAppState()
        appState.activeSessionId = "sess-q"
        appState.messages = [ChatMessage(id: "local-1", role: .user, content: "hi", timestamp: "1")]
        appState.turnState = .running
        appState.noteOwnSend(admissionID: "adm-1", rowID: "local-1")
        appState.handleStreamEvent(.sessionInfo(sessionId: "sess-q", snapshot: Self.snapshot(running: false, rows: [("adm-1", "queued")])))
        XCTAssertEqual(appState.messages.map(\.id), ["local-1"])

        try await Task.sleep(for: AuthorityQueueStore.startingGrace + .milliseconds(400))
        XCTAssertTrue(appState.messages.isEmpty, "in the dock once it has waited")
        XCTAssertEqual(appState.authorityQueue.queued.map(\.admissionID), ["adm-1"])
        XCTAssertFalse(appState.turnState.isRunning, "as that push said, nothing runs")
    }

    /// A resume that finds the queue about to start reads running, and its
    /// grace still lapses: the row shows waiting and the chat goes idle,
    /// and the next resume neither hides the row again nor runs the chat.
    func testAResumedStartingQueueStillLapsesToWaiting() async throws {
        let appState = makeAppState()
        appState.activeSessionId = "sess-q"
        let resume = SessionResumeResult(
            sessionId: "sess-q",
            messages: [],
            snapshot: Self.snapshot(running: false, rows: [("adm-1", "queued")])
        )
        XCTAssertTrue(appState.applyChatResume(resume))
        XCTAssertTrue(appState.turnState.isRunning, "about to start its queue's turn")
        XCTAssertTrue(appState.authorityQueue.queued.isEmpty)

        try await Task.sleep(for: AuthorityQueueStore.startingGrace + .milliseconds(400))
        XCTAssertEqual(appState.authorityQueue.queued.map(\.admissionID), ["adm-1"], "it waited past its grace")
        XCTAssertFalse(appState.turnState.isRunning)

        XCTAssertTrue(appState.applyChatResume(resume))
        XCTAssertEqual(appState.authorityQueue.queued.map(\.admissionID), ["adm-1"], "not hidden again")
        XCTAssertFalse(appState.turnState.isRunning, "a waiting queue doesn't run the chat")
    }

    /// A lapse that idles the chat ends it as a turn's end does: thinking
    /// streamed meanwhile lands in the transcript, with no live card left.
    func testAGraceLapsingWhileRunningSettlesItsThinking() async throws {
        let appState = makeAppState()
        appState.activeSessionId = "sess-q"
        appState.turnState = .running
        appState.handleStreamEvent(.sessionInfo(sessionId: "sess-q", snapshot: Self.snapshot(running: false, rows: [("adm-1", "queued")])))
        appState.handleStreamEvent(.reasoningDelta(sessionId: "sess-q", text: "thinking it over"))

        try await Task.sleep(for: AuthorityQueueStore.startingGrace + .milliseconds(400))
        XCTAssertFalse(appState.turnState.isRunning)
        XCTAssertNil(appState.liveReasoningSegment, "no live thinking card left")
        XCTAssertEqual(appState.messages.filter { $0.role == .reasoning }.map(\.content), ["thinking it over"])
    }

    /// A start of one of two starting sends docks the other at once: it
    /// waits behind that turn, shown once, without waiting for the next push.
    func testAStartOfOneStartingSendDocksTheOtherAtOnce() {
        let appState = makeAppState()
        appState.activeSessionId = "sess-q"
        appState.messages = [
            ChatMessage(id: "local-1", role: .user, content: "hi", timestamp: "1"),
            ChatMessage(id: "local-2", role: .user, content: "more", timestamp: "2")
        ]
        appState.noteOwnSend(admissionID: "adm-1", rowID: "local-1")
        appState.noteOwnSend(admissionID: "adm-2", rowID: "local-2")
        appState.handleStreamEvent(.sessionInfo(sessionId: "sess-q", snapshot: Self.snapshot(running: false, rows: [("adm-1", "queued"), ("adm-2", "queued")])))
        XCTAssertEqual(appState.messages.map(\.id), ["local-1", "local-2"])

        appState.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-1")
        XCTAssertEqual(appState.messages.map(\.id), ["local-1"], "the other waits in the dock, shown once")
        XCTAssertEqual(appState.authorityQueue.queued.map(\.admissionID), ["adm-2"])
    }

    /// A start of a send held in the dock ends the grace too: the other
    /// starting send docks at once (issue 4632).
    func testAHeldSendsStartDocksTheOtherStartingSendAtOnce() {
        let appState = makeAppState()
        appState.activeSessionId = "sess-q"
        appState.messages = [
            ChatMessage(id: "local-1", role: .user, content: "hi", timestamp: "1"),
            ChatMessage(id: "local-2", role: .user, content: "more", timestamp: "2")
        ]
        appState.noteOwnSend(admissionID: "adm-1", rowID: "local-1")
        appState.noteOwnSend(admissionID: "adm-2", rowID: "local-2")
        appState.handleStreamEvent(.sessionInfo(sessionId: "sess-q", snapshot: Self.snapshot(running: false, rows: [("adm-1", "queued"), ("adm-2", "queued")])))
        // The first is held in the dock as its turn starts.
        appState.holdQueuedSendRow(appState.messages.removeFirst(), admissionID: "adm-1")
        XCTAssertEqual(appState.messages.map(\.id), ["local-2"])

        appState.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-1")
        XCTAssertEqual(appState.messages.map(\.id), ["local-1"], "back for its turn; the other waits in the dock")
        XCTAssertEqual(appState.authorityQueue.queued.map(\.admissionID), ["adm-2"])
    }

    /// The chat's queue about to start, asked about under another of the
    /// chat's ids, is still that chat's (issue 4632); another chat's isn't.
    func testAStartingQueueAnswersForItsChatUnderAnAlias() {
        let appState = makeAppState()
        appState.sessions = [SessionSummary(
            id: "sess-q", alternateIds: ["rt-q"], title: "Q", model: "Hermes", updatedLabel: "",
            profile: "default", source: .chat, isActive: true, isArchived: false
        )]
        appState.activeSessionId = "sess-q"
        appState.authorityQueue.apply([QueuedPrompt(admissionID: "adm-1", text: "hi", status: .queued)], for: "sess-q", starting: true)
        XCTAssertTrue(appState.queueIsStartingATurn(in: "sess-q"))
        XCTAssertTrue(appState.queueIsStartingATurn(in: "rt-q"), "the same chat under its runtime id")
        XCTAssertFalse(appState.queueIsStartingATurn(in: "sess-other"))
    }

    /// Another chat's starting rows, left in the store, don't keep a
    /// resumed chat running when its own snapshot lists no queue.
    func testAnotherChatsStartingRowsDontRunAResumedChat() {
        let appState = makeAppState()
        appState.activeSessionId = "sess-a"
        appState.authorityQueue.apply([QueuedPrompt(admissionID: "adm-1", text: "hi", status: .queued)], for: "sess-a", starting: true)
        XCTAssertFalse(appState.authorityQueue.starting.isEmpty)

        appState.activeSessionId = "sess-b"
        XCTAssertTrue(appState.applyChatResume(SessionResumeResult(
            sessionId: "sess-b",
            messages: [],
            snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
        )))
        XCTAssertFalse(appState.turnState.isRunning, "as its own snapshot says, nothing runs")
    }

    /// A newer push before the grace lapses decides instead.
    func testANewerPushBeforeTheGraceLeavesItsRowsAlone() async throws {
        let store = AuthorityQueueStore()
        store.apply([QueuedPrompt(admissionID: "adm-1", text: "hi", status: .queued)], for: "sess-q", starting: true)
        let generation = store.applyGeneration
        XCTAssertTrue(store.queued.isEmpty)
        store.apply([QueuedPrompt(admissionID: "adm-1", text: "hi", status: .started)], for: "sess-q")
        XCTAssertFalse(store.startingGraceLapsed(generation: generation))
        XCTAssertTrue(store.starting.isEmpty)
    }

    /// A row whose grace lapsed waits: a later push that would start it
    /// doesn't hide it from the dock again, while a new row gets its grace.
    func testARowThatWaitedPastItsGraceIsntHiddenAgain() {
        let store = AuthorityQueueStore()
        let waiting = QueuedPrompt(admissionID: "adm-1", text: "hi", status: .queued, sequence: 1)
        store.apply([waiting], for: "sess-q", starting: true)
        XCTAssertTrue(store.startingGraceLapsed(generation: store.applyGeneration))
        store.apply([waiting], for: "sess-q", starting: true)
        XCTAssertEqual(store.queued.map(\.admissionID), ["adm-1"])
        let next = QueuedPrompt(admissionID: "adm-2", text: "more", status: .queued, sequence: 2)
        store.apply([waiting, next], for: "sess-q", starting: true)
        XCTAssertEqual(store.queued.map(\.admissionID), ["adm-1"])
        XCTAssertEqual(store.starting, ["adm-2"])
    }

    /// A start that takes the row ends its grace: nothing lapses after it.
    func testAStartTakingTheRowEndsItsGrace() {
        let store = AuthorityQueueStore()
        store.apply([QueuedPrompt(admissionID: "adm-1", text: "hi", status: .queued)], for: "sess-q", starting: true)
        let generation = store.applyGeneration
        store.drop("adm-1")
        XCTAssertTrue(store.starting.isEmpty)
        XCTAssertFalse(store.startingGraceLapsed(generation: generation))
    }

    /// A row's grace runs from the push that first listed it starting: the
    /// pushes after it don't put it off, and a later row keeps its own.
    func testLaterPushesDontPutOffAStartingRowsGrace() {
        let store = AuthorityQueueStore()
        let first = QueuedPrompt(admissionID: "adm-1", text: "hi", status: .queued, sequence: 1)
        let second = QueuedPrompt(admissionID: "adm-2", text: "more", status: .queued, sequence: 2)
        store.apply([first], for: "sess-q", starting: true)
        let generation = store.applyGeneration
        store.apply([first], for: "sess-q", starting: true)
        store.apply([first, second], for: "sess-q", starting: true)
        XCTAssertTrue(store.startingGraceLapsed(generation: generation))
        XCTAssertEqual(store.queued.map(\.admissionID), ["adm-1"])
        XCTAssertEqual(store.starting, ["adm-2"])
        XCTAssertTrue(store.startingGraceLapsed(generation: store.applyGeneration))
        XCTAssertEqual(store.queued.map(\.admissionID), ["adm-1", "adm-2"])
        // Another chat's rows never lapse by this one's clock.
        store.apply([first], for: "sess-other", starting: true)
        XCTAssertFalse(store.startingGraceLapsed(generation: generation))
    }

    /// A turn that starts from a row past its own grace, or from one never
    /// listed, ends the grace of the rows still starting: they wait behind
    /// it. The turn being stopped for them, named again, ends nothing.
    func testAnyWaitingRowsStartEndsTheOthersGrace() {
        let first = QueuedPrompt(admissionID: "adm-1", text: "hi", status: .queued, sequence: 1)
        let second = QueuedPrompt(admissionID: "adm-2", text: "more", status: .queued, sequence: 2)
        for started in ["adm-1", "adm-other"] {
            let store = AuthorityQueueStore()
            store.apply([first], for: "sess-q", starting: true)
            XCTAssertTrue(store.startingGraceLapsed(generation: store.applyGeneration))
            store.apply([first, second], for: "sess-q", starting: true)
            XCTAssertEqual(store.starting, ["adm-2"])
            XCTAssertTrue(store.started(started))
            XCTAssertFalse(store.startingGraceLapsed(generation: store.applyGeneration), "nothing lapses to idle that turn")
            XCTAssertEqual(store.queued.last?.admissionID, "adm-2")
        }
    }

    /// The turn being stopped for a photo, named again, isn't the photo's
    /// start: the photo keeps its second. A start in a chat this device
    /// doesn't follow ends nothing here either.
    func testNeitherTheStoppedTurnNorAnotherChatsStartEndsTheGrace() async throws {
        let (app, client, socket, submit, send) = try await sendPhotoMidTurn(
            setting: .interrupt, resume: Self.running([Self.runningRow]))
        defer { client.disconnect() }
        let params = try XCTUnwrap(submit["params"] as? [String: Any])
        let photo = QueuedPrompt(admissionID: "adm-2", inputID: try XCTUnwrap(params["submission_id"] as? String),
                                 text: "see this", status: .queued, sequence: 2)
        app.applyAuthorityQueue(SessionRuntimeSnapshot(object: ["running": .bool(true)]), rows: [Self.stoppedTurn, photo], for: "sess-q")
        XCTAssertTrue(app.authorityQueue.startsBehindTurn)
        XCTAssertFalse(app.authorityQueue.started("adm-run"))
        XCTAssertEqual(app.authorityQueue.starting, ["adm-2"])
        try deliverResult(on: socket, to: submit, result: ["admission_id": "adm-2", "status": "queued"])
        _ = await send.value

        let other = makeAppState()
        other.activeSessionId = "sess-q"
        let waiting = Self.snapshot(running: false, rows: [("adm-3", "queued")])
        other.applyAuthorityQueue(waiting, rows: try XCTUnwrap(waiting.queuedPrompts), for: "sess-q")
        other.noteQueuedTurnStarted(sessionID: "sess-elsewhere", admissionID: "adm-9")
        XCTAssertEqual(other.authorityQueue.starting, ["adm-3"], "a turn elsewhere")
        other.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-9")
        XCTAssertEqual(other.authorityQueue.starting, [], "a turn here")
    }

    /// The same in the chat, on screen or beside it: a reply that starts
    /// while another message is about to start keeps the chat running. With
    /// no start at all, the chat goes idle once that message waits.
    func testAChatStaysRunningWhenALateRowStartsWhileAnotherIsAboutTo() async throws {
        func push(_ admissions: [String], to app: AppState, for sessionID: String) throws {
            let snapshot = Self.snapshot(running: false, rows: admissions.map { ($0, "queued") })
            app.applyAuthorityQueue(snapshot, rows: try XCTUnwrap(snapshot.queuedPrompts), for: sessionID)
        }
        for started in ["adm-1", "adm-other", nil] {
            let app = makeAppState()
            app.activeSessionId = "sess-q"
            if started == "adm-1" {
                // Past its own second: it shows as waiting before it starts.
                try push(["adm-1"], to: app, for: "sess-q")
                try await Task.sleep(for: AuthorityQueueStore.startingGrace + .milliseconds(400))
                XCTAssertEqual(app.authorityQueue.queued.map(\.admissionID), ["adm-1"])
            }
            try push(started == "adm-1" ? ["adm-1", "adm-2"] : ["adm-2"], to: app, for: "sess-q")
            XCTAssertEqual(app.authorityQueue.starting, ["adm-2"])
            app.turnState = .running
            if let started { app.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: started) }
            try await Task.sleep(for: AuthorityQueueStore.startingGrace + .milliseconds(400))
            XCTAssertEqual(app.turnState.isRunning, started != nil, started ?? "none")
            XCTAssertEqual(app.authorityQueue.queued.map(\.admissionID), ["adm-2"])
        }
        // Beside the open chat, another client's message starts there.
        let app = makeQueueAppState().appState
        let client = try await installAuthorityClient(app, socket: ClarifyFakeSocket(), transport: ClarifyFakeTransport())
        defer { client.disconnect() }
        let kept = try makeKeptChat(app, client: client)
        app.act(on: kept) {
            app.setRunning(true)
            do { try push(["adm-2"], to: app, for: "a") } catch { XCTFail("\(error)") }
        }
        XCTAssertEqual(kept.state.authorityQueue.starting, ["adm-2"])
        app.noteQueuedTurnStarted(sessionID: "a", admissionID: "adm-other")
        try await Task.sleep(for: AuthorityQueueStore.startingGrace + .milliseconds(400))
        XCTAssertTrue(kept.isRunning)
        XCTAssertEqual(kept.state.authorityQueue.queued.map(\.admissionID), ["adm-2"])
    }

    /// One of several starting rows starting ends the grace for them all:
    /// the rest wait behind its turn, and show as waiting at once.
    func testAStartOfOneStartingRowLeavesTheRestWaiting() {
        let store = AuthorityQueueStore()
        store.apply([
            QueuedPrompt(admissionID: "adm-1", text: "hi", status: .queued, sequence: 1),
            QueuedPrompt(admissionID: "adm-2", text: "more", status: .queued, sequence: 2)
        ], for: "sess-q", starting: true)
        let generation = store.applyGeneration
        XCTAssertTrue(store.started("adm-1"))
        XCTAssertTrue(store.starting.isEmpty)
        XCTAssertEqual(store.queued.map(\.admissionID), ["adm-2"])
        XCTAssertFalse(store.startingGraceLapsed(generation: generation), "nothing lapses to idle the running turn")
    }

    /// A withdrawn starting row leaves the rest their grace: they may
    /// still start, so nothing shows them waiting yet.
    func testAWithdrawnStartingRowLeavesTheRestTheirGrace() {
        let store = AuthorityQueueStore()
        store.apply([
            QueuedPrompt(admissionID: "adm-1", text: "hi", status: .queued, sequence: 1),
            QueuedPrompt(admissionID: "adm-2", text: "more", status: .queued, sequence: 2)
        ], for: "sess-q", starting: true)
        store.drop("adm-1")
        XCTAssertEqual(store.starting, ["adm-2"])
        XCTAssertTrue(store.queued.isEmpty)
    }

    /// A chat leaving the screen takes its queue as it stands: what is
    /// about to start, and what already waited past its grace.
    func testALeavingChatsQueueKeepsItsGraces() {
        let screen = AuthorityQueueStore()
        let first = QueuedPrompt(admissionID: "adm-1", text: "hi", status: .queued, sequence: 1)
        let second = QueuedPrompt(admissionID: "adm-2", text: "more", status: .queued, sequence: 2)
        screen.apply([first], for: "sess-q", starting: true)
        XCTAssertTrue(screen.startingGraceLapsed(generation: screen.applyGeneration))
        screen.apply([first, second], for: "sess-q", starting: true)
        screen.notice = "Couldn't cancel"
        let left = AuthorityQueueStore()
        left.take(from: screen)
        XCTAssertEqual(left.notice, "Couldn't cancel")
        XCTAssertEqual(left.queued.map(\.admissionID), ["adm-1"])
        XCTAssertEqual(left.starting, ["adm-2"])
        left.apply([first, second], for: "sess-q", starting: true)
        XCTAssertEqual(left.queued.map(\.admissionID), ["adm-1"], "its lapsed row stays shown")
    }

    func testOnlyAQueueWithNothingStartedOrCutOffIsStarting() {
        XCTAssertEqual(QueuedPrompt.startingRows(in: [
            QueuedPrompt(admissionID: "a", text: "1", status: .queued, sequence: 1),
            QueuedPrompt(admissionID: "b", text: "2", status: .queued, sequence: 2, steering: true)
        ]).map(\.admissionID), ["a"])
        XCTAssertTrue(QueuedPrompt.startingRows(in: [
            QueuedPrompt(admissionID: "a", text: "1", status: .started, sequence: 1),
            QueuedPrompt(admissionID: "b", text: "2", status: .queued, sequence: 2)
        ]).isEmpty)
        XCTAssertFalse(Self.snapshot(running: false, rows: [("a", "queued")], held: true).startsQueuedPrompts)
        XCTAssertFalse(Self.snapshot(running: true, rows: [("a", "queued")]).startsQueuedPrompts)
        XCTAssertTrue(Self.snapshot(running: false, rows: [("a", "queued")]).startsQueuedPrompts)
    }

    /// A `session.info` as Hermes' session authority publishes it (`_publish_pending`).
    // MARK: A batched turn (Hermes 1.0.7, gateway/session_queue_batch.py)

    /// Two messages of the user's held in the dock behind a running reply.
    private func twoHeld() -> AppState {
        let appState = makeAppState()
        appState.activeSessionId = "sess-q"
        appState.messages = [ChatMessage(id: "r0", role: .assistant, content: "Working on it.", timestamp: "0")]
        appState.holdQueuedSendRow(ChatMessage(id: "local-1", role: .user, content: "First", timestamp: "1"), admissionID: "adm-1")
        appState.holdQueuedSendRow(ChatMessage(id: "local-2", role: .user, content: "Second", timestamp: "2"), admissionID: "adm-2")
        return appState
    }

    /// Hermes runs both waiting messages as one turn: its `message.start`
    /// names the first, and the push after it lists both started in that
    /// turn's generation. The second joins the first's bubble, as Hermes
    /// stores the turn's one message, instead of staying held.
    func testABatchedTurnsLaterMessageJoinsTheFirstsBubble() {
        let appState = twoHeld()
        appState.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-1")
        XCTAssertEqual(appState.messages.map(\.id), ["r0", "local-1"])
        appState.handleStreamEvent(.sessionInfo(sessionId: "sess-q", snapshot: Self.batchSnapshot([
            ("adm-1", "started", 7), ("adm-2", "started", 7)
        ])))
        XCTAssertEqual(appState.messages.map(\.id), ["r0", "local-1"])
        XCTAssertEqual(appState.messages.last?.content, "First\n\nSecond")
        XCTAssertNil(appState.takeQueuedSendRow(admissionID: "adm-2"), "no longer held for a start that won't come")
        XCTAssertTrue(appState.authorityQueue.queued.isEmpty)
    }

    /// Hermes 1.0.6 runs one message a turn: the second waits for its own.
    func testAnUnbatchedQueueStillStartsEachMessageAtItsOwnTurn() {
        let appState = twoHeld()
        appState.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-1")
        appState.handleStreamEvent(.sessionInfo(sessionId: "sess-q", snapshot: Self.batchSnapshot([
            ("adm-1", "started", 7), ("adm-2", "queued", nil)
        ])))
        XCTAssertEqual(appState.messages.map(\.content), ["Working on it.", "First"])
        XCTAssertEqual(appState.authorityQueue.queued.map(\.admissionID), ["adm-2"])
        appState.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-2")
        XCTAssertEqual(appState.messages.map(\.content), ["Working on it.", "First", "Second"])
    }

    /// A batch whose start this chat didn't see (read back by a resume)
    /// brings back nothing, as it brings back no first message.
    func testABatchWhoseStartWasntSeenBringsNothingBack() {
        let appState = twoHeld()
        appState.handleStreamEvent(.sessionInfo(sessionId: "sess-q", snapshot: Self.batchSnapshot([
            ("adm-1", "started", 7), ("adm-2", "started", 7)
        ])))
        XCTAssertEqual(appState.messages.map(\.id), ["r0"])
    }

    /// A turn that began with a background result Hermes queued: the
    /// user's message comes back on its own, above the turn's reply.
    func testABatchLedByAnAutomatedRowBringsOursBackOnItsOwn() {
        let appState = twoHeld()
        appState.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-auto")
        appState.messages.append(ChatMessage(id: "r1", role: .assistant, content: "Both done.", timestamp: "3"))
        appState.handleStreamEvent(.sessionInfo(sessionId: "sess-q", snapshot: Self.batchSnapshot([
            ("adm-auto", "started", 7), ("adm-1", "started", 7), ("adm-2", "started", 7)
        ], automated: ["adm-auto"])))
        XCTAssertEqual(appState.messages.map(\.id), ["r0", "local-1", "local-2", "r1"])
    }

    /// A later message Hermes ran in the batch before its bubble was held
    /// (an Edit whose receipt was still on its way) joins the first's
    /// bubble when it comes, above the turn's replies.
    func testABatchedMessageWhoseBubbleComesLateJoinsTheFirst() {
        let appState = twoHeld()
        _ = appState.takeQueuedSendRow(admissionID: "adm-2")
        appState.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-1")
        appState.handleStreamEvent(.sessionInfo(sessionId: "sess-q", snapshot: Self.batchSnapshot([
            ("adm-1", "started", 7), ("adm-2", "started", 7)
        ])))
        appState.messages.append(ChatMessage(id: "r1", role: .assistant, content: "Both done.", timestamp: "3"))
        appState.holdQueuedSendRow(ChatMessage(id: "local-2", role: .user, content: "Second, edited", timestamp: "2"), admissionID: "adm-2")
        XCTAssertEqual(appState.messages.map(\.id), ["r0", "local-1", "r1"])
        XCTAssertEqual(appState.messages[1].content, "First\n\nSecond, edited")
    }

    /// Two late ones in a turn begun by an automated row come back on
    /// their own, in the order Hermes ran them, above the replies.
    func testTwoLateBatchedMessagesKeepTheirOrder() {
        let appState = twoHeld()
        _ = appState.takeQueuedSendRow(admissionID: "adm-1")
        _ = appState.takeQueuedSendRow(admissionID: "adm-2")
        appState.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-auto")
        appState.handleStreamEvent(.sessionInfo(sessionId: "sess-q", snapshot: Self.batchSnapshot([
            ("adm-auto", "started", 7), ("adm-1", "started", 7), ("adm-2", "started", 7)
        ], automated: ["adm-auto"])))
        appState.messages.append(ChatMessage(id: "r1", role: .assistant, content: "Both done.", timestamp: "3"))
        appState.holdQueuedSendRow(ChatMessage(id: "local-1", role: .user, content: "First", timestamp: "1"), admissionID: "adm-1")
        appState.holdQueuedSendRow(ChatMessage(id: "local-2", role: .user, content: "Second", timestamp: "2"), admissionID: "adm-2")
        XCTAssertEqual(appState.messages.map(\.id), ["r0", "local-1", "local-2", "r1"])
    }

    /// Two late ones whose bubbles come in the other order still go in the
    /// order Hermes ran them (issue 4884).
    func testTwoLateBatchedMessagesComingBackwardsGoInTheOrderHermesRanThem() {
        let appState = twoHeld()
        _ = appState.takeQueuedSendRow(admissionID: "adm-1")
        _ = appState.takeQueuedSendRow(admissionID: "adm-2")
        appState.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-auto")
        appState.handleStreamEvent(.sessionInfo(sessionId: "sess-q", snapshot: Self.batchSnapshot([
            ("adm-auto", "started", 7), ("adm-1", "started", 7), ("adm-2", "started", 7)
        ], automated: ["adm-auto"])))
        appState.messages.append(ChatMessage(id: "r1", role: .assistant, content: "Both done.", timestamp: "3"))
        appState.holdQueuedSendRow(ChatMessage(id: "local-2", role: .user, content: "Second", timestamp: "2"), admissionID: "adm-2")
        appState.holdQueuedSendRow(ChatMessage(id: "local-1", role: .user, content: "First", timestamp: "1"), admissionID: "adm-1")
        XCTAssertEqual(appState.messages.map(\.id), ["r0", "local-1", "local-2", "r1"])
    }

    /// Two later messages whose receipts come back in the other order join
    /// the first's bubble in the order Hermes ran them, as it joined them.
    func testLateMessagesJoinTheFirstBubbleInTheOrderHermesRanThem() {
        let appState = twoHeld()
        appState.holdQueuedSendRow(ChatMessage(id: "local-3", role: .user, content: "Third", timestamp: "3"), admissionID: "adm-3")
        _ = appState.takeQueuedSendRow(admissionID: "adm-2")
        _ = appState.takeQueuedSendRow(admissionID: "adm-3")
        appState.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-1")
        appState.handleStreamEvent(.sessionInfo(sessionId: "sess-q", snapshot: Self.batchSnapshot([
            ("adm-1", "started", 7), ("adm-2", "started", 7), ("adm-3", "started", 7)
        ])))
        appState.holdQueuedSendRow(ChatMessage(id: "local-3", role: .user, content: "Third", timestamp: "3"), admissionID: "adm-3")
        appState.holdQueuedSendRow(ChatMessage(id: "local-2", role: .user, content: "Second", timestamp: "2"), admissionID: "adm-2")
        XCTAssertEqual(appState.messages.map(\.id), ["r0", "local-1"])
        XCTAssertEqual(appState.messages.last?.content, "First\n\nSecond\n\nThird")

        // A receipt that comes again adds its words no second time.
        appState.holdQueuedSendRow(ChatMessage(id: "local-2b", role: .user, content: "Second", timestamp: "2"), admissionID: "adm-2")
        XCTAssertEqual(appState.messages.map(\.id), ["r0", "local-1"])
        XCTAssertEqual(appState.messages.last?.content, "First\n\nSecond\n\nThird")
    }

    /// The batch's first bubble comes after its later message went back on
    /// its own (the first's Edit receipt was still on its way): the later
    /// one joins it then, as it would have (issue 4884).
    func testABatchsLaterMessageJoinsAFirstBubbleThatComesLate() {
        let appState = twoHeld()
        _ = appState.takeQueuedSendRow(admissionID: "adm-1")
        appState.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-1")
        appState.handleStreamEvent(.sessionInfo(sessionId: "sess-q", snapshot: Self.batchSnapshot([
            ("adm-1", "started", 7), ("adm-2", "started", 7)
        ])))
        XCTAssertEqual(appState.messages.map(\.id), ["r0", "local-2"], "back on its own while the first is away")
        appState.messages.append(ChatMessage(id: "r1", role: .assistant, content: "Both done.", timestamp: "3"))
        appState.holdQueuedSendRow(ChatMessage(id: "local-1", role: .user, content: "First, edited", timestamp: "1"), admissionID: "adm-1")
        XCTAssertEqual(appState.messages.map(\.id), ["r0", "local-1", "r1"])
        XCTAssertEqual(appState.messages[1].content, "First, edited\n\nSecond")
        XCTAssertTrue(appState.messages[1].queuedTurnStarted)
    }

    /// A batch whose later message was being edited when Hermes ran it: its
    /// bubble is away (the Edit's receipt still on its way), and a stored
    /// queued row is read back, so the push's start takes that row by
    /// position for the later admission and joins its words into the
    /// first's bubble.
    private func editedFollower() -> AppState {
        let appState = twoHeld()
        _ = appState.takeQueuedSendRow(admissionID: "adm-2")
        var stored = ChatMessage(id: "s2", role: .user, content: "Second", timestamp: "2")
        stored.isQueuedPrompt = true
        appState.messages.append(stored)
        appState.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-1")
        appState.handleStreamEvent(.sessionInfo(sessionId: "sess-q", snapshot: Self.batchSnapshot([
            ("adm-1", "started", 7), ("adm-2", "started", 7)
        ])))
        return appState
    }

    /// The edited message's receipt comes after its admission was matched
    /// to the stored row: its words aren't the ones joined for it, so it
    /// isn't taken for a receipt come again, and the replacement still
    /// goes in (#4912, issue 4884). Its receipt delivered again adds nothing.
    func testAnEditedLaterMessagesLateReceiptStillGoesInAfterAPositionalMatch() {
        let appState = editedFollower()
        XCTAssertEqual(appState.messages.map(\.id), ["r0", "local-1"], "the stored row joined the first's bubble")
        XCTAssertEqual(appState.messages.last?.content, "First\n\nSecond")

        appState.holdQueuedSendRow(ChatMessage(id: "local-2", role: .user, content: "Second, edited", timestamp: "2"), admissionID: "adm-2")
        XCTAssertEqual(appState.messages.map(\.id), ["r0", "local-1", "local-2"])
        XCTAssertEqual(appState.messages.last?.content, "Second, edited")
        XCTAssertEqual(appState.messages.last?.queuedTurnStarted, true)
        XCTAssertNil(appState.takeQueuedSendRow(admissionID: "adm-2"), "its turn started, so it isn't held")

        appState.holdQueuedSendRow(ChatMessage(id: "local-2", role: .user, content: "Second, edited", timestamp: "2"), admissionID: "adm-2")
        XCTAssertEqual(appState.messages.map(\.id), ["r0", "local-1", "local-2"])
    }

    /// A stored queued row (read back while it waited) that Hermes ran in
    /// the batch joins the first's stored row, instead of staying behind
    /// looking queued for a later turn to take.
    func testAStoredQueuedRowInABatchJoinsTheFirst() {
        let appState = makeAppState()
        appState.activeSessionId = "sess-q"
        var first = ChatMessage(id: "s1", role: .user, content: "First", timestamp: "1")
        first.isQueuedPrompt = true
        var second = ChatMessage(id: "s2", role: .user, content: "Second", timestamp: "2")
        second.isQueuedPrompt = true
        appState.messages = [ChatMessage(id: "r0", role: .assistant, content: "Working on it.", timestamp: "0"), first, second]
        appState.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-1")
        appState.handleStreamEvent(.sessionInfo(sessionId: "sess-q", snapshot: Self.batchSnapshot([
            ("adm-1", "started", 7), ("adm-2", "started", 7)
        ])))
        XCTAssertEqual(appState.messages.map(\.id), ["r0", "s1"])
        XCTAssertEqual(appState.messages.last?.content, "First\n\nSecond")
    }

    /// #4829: a withdrawal whose reply never came may have gone on Hermes,
    /// so the row's words go back to the open chat's draft and nothing else
    /// goes out (not even a steer or interrupt send).
    func testAWithdrawalWithNoAnswerReturnsTheWordsToTheOpenChatsDraftAndSendsNothing() async throws {
        let row = QueuedPrompt(admissionID: "adm-1", inputID: "in-1",
                               text: "@file:/tmp/a.png\n\nLook at this", status: .queued, sequence: 1)
        for mode in [BusyInputMode.steer, .interrupt] {
            let appState = makeQueueAppState().appState
            appState.activeSessionId = "sess-q"
            appState.sessions = [Self.session("sess-q")]
            let socket = ClarifyFakeSocket()
            let transport = ClarifyFakeTransport()
            let client = try await installAuthorityClient(appState, socket: socket, transport: transport)
            appState.authorityQueue.apply([row], for: "sess-q")
            let sent = ClarifyGate()
            socket.onSend = { sent.signal() }
            let task = Task { @MainActor in await appState.sendQueuedPrompt(row, as: mode) }
            try await sent.wait("the withdrawal to be sent")
            let request = try requestFrame(socket, at: 0)
            XCTAssertEqual(request["method"] as? String, "prompt.cancel")
            client.disconnect()
            await task.value
            XCTAssertEqual(socket.sentTexts.count, 1, "nothing is sent after the withdrawal (\(mode))")
            XCTAssertTrue(appState.messages.isEmpty, "no optimistic send was started")
            XCTAssertEqual(appState.composerRestoreRequests.map(\.draft.text), ["Look at this"])
            XCTAssertTrue(appState.composerRestoreRequests.allSatisfy { $0.key.sessionID == "sess-q" })
        }
    }

    /// #4829: the same withdrawal with no answer in a kept chat puts its
    /// words back in that chat's composer and sends nothing else.
    func testAKeptChatsWithdrawalWithNoAnswerReturnsTheWordsToItsDraftAndSendsNothing() async throws {
        let appState = makeQueueAppState().appState
        let socket = ClarifyFakeSocket()
        let transport = ClarifyFakeTransport()
        let client = try await installAuthorityClient(appState, socket: socket, transport: transport)
        let kept = try makeKeptChat(appState, client: client)
        let row = QueuedPrompt(admissionID: "adm-1", inputID: "in-1",
                               text: "@file:/tmp/a.png\n\nLook at this", status: .queued, sequence: 1)
        kept.state.authorityQueue.apply([row], for: "a")
        kept.state.queuedSendRows["adm-1"] = ChatMessage(id: "q1", role: .user, content: "Look at this", timestamp: "2")
        kept.state.queuedSendOrder = ["adm-1"]
        let sent = ClarifyGate()
        socket.onSend = { sent.signal() }
        let task = Task { @MainActor in await appState.sendKeptChatQueuedPrompt(kept, row, as: .interrupt) }
        try await sent.wait("the kept chat's withdrawal to be sent")
        let request = try requestFrame(socket, at: 0)
        XCTAssertEqual(request["method"] as? String, "prompt.cancel")
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["session_id"] as? String, "a")
        XCTAssertEqual(params["admission_id"] as? String, "adm-1")
        client.disconnect()
        await task.value
        XCTAssertEqual(socket.sentTexts.count, 1, "nothing is sent after the withdrawal")
        XCTAssertEqual(kept.state.composerPrefillText, "Look at this")
        XCTAssertNil(kept.state.queuedSendRows["adm-1"])
        XCTAssertEqual(kept.state.messages.map(\.id), ["u1"], "no send was started")
    }

    /// #4829: a withdrawal Hermes took, then a refused steer or interrupt
    /// send, puts the words back in the open chat's draft.
    func testARefusedSteerOrInterruptSendAfterWithdrawalReturnsTheWordsToTheDraft() async throws {
        let row = QueuedPrompt(admissionID: "adm-1", inputID: "in-1",
                               text: "@file:/tmp/a.png\n\nLook at this", status: .queued, sequence: 1)
        for mode in [BusyInputMode.steer, .interrupt] {
            let recorder = QueueActionRecorder()
            var operations = ChatResumeLifecycleOperations()
            let refuse: @MainActor (HermesClient, String, String) async throws -> Void = { _, _, text in
                recorder.words.append(text)
                // The refused send's post-error resync needs a whole catalog
                // fixture; dropping the client ends that send at once.
                recorder.appState?.client = nil
                throw RpcError(code: 4001, message: "The send was refused.")
            }
            operations.steer = refuse
            operations.redirect = { client, sessionID, text in
                try await refuse(client, sessionID, text)
                return .redirected
            }
            let appState = makeQueueAppState(operations: operations).appState
            recorder.appState = appState
            appState.activeSessionId = "sess-q"
            appState.sessions = [Self.session("sess-q")]
            appState.turnState = .running
            let socket = ClarifyFakeSocket()
            let transport = ClarifyFakeTransport()
            let client = try await installAuthorityClient(appState, socket: socket, transport: transport)
            appState.authorityQueue.apply([row], for: "sess-q")
            let sent = ClarifyGate()
            socket.onSend = { sent.signal() }
            let task = Task { @MainActor in await appState.sendQueuedPrompt(row, as: mode) }
            try await sent.wait("the withdrawal to be sent")
            let request = try requestFrame(socket, at: 0)
            XCTAssertEqual(request["method"] as? String, "prompt.cancel")
            socket.onSend = nil
            try deliverResult(on: socket, to: request, result: [
                "admission_id": "adm-1", "status": "terminal", "outcome": "cancelled", "sequence": 1
            ])
            await task.value
            XCTAssertEqual(recorder.words, ["Look at this"], "the refused \(mode) send tried the words only")
            XCTAssertEqual(appState.composerRestoreRequests.map(\.draft.text), ["Look at this"])
            XCTAssertTrue(appState.authorityQueue.isEmpty, "the row left the queue with its withdrawal")
            XCTAssertEqual(socket.sentTexts.count, 1, "the cancellation was the only RPC that went")
            client.disconnect()
        }
    }

    /// #4829: a successful steer or interrupt fallback sends the row's words
    /// without the row's file lines and leaves no draft behind.
    func testASuccessfulFallbackSendsTheWordsWithoutTheRowsFileLines() async throws {
        let row = QueuedPrompt(admissionID: "adm-1", inputID: "in-1",
                               text: "@file:/tmp/a.png\n\nLook at this", status: .queued, sequence: 1)
        for mode in [BusyInputMode.steer, .interrupt] {
            let recorder = QueueActionRecorder()
            var operations = ChatResumeLifecycleOperations()
            operations.steer = { _, _, text in recorder.words.append(text) }
            operations.redirect = { _, _, text in
                recorder.words.append(text)
                return .redirected
            }
            let appState = makeQueueAppState(operations: operations).appState
            recorder.appState = appState
            appState.activeSessionId = "sess-q"
            appState.sessions = [Self.session("sess-q")]
            appState.turnState = .running
            let socket = ClarifyFakeSocket()
            let transport = ClarifyFakeTransport()
            let client = try await installAuthorityClient(appState, socket: socket, transport: transport)
            appState.authorityQueue.apply([row], for: "sess-q")
            let sent = ClarifyGate()
            socket.onSend = { sent.signal() }
            let task = Task { @MainActor in await appState.sendQueuedPrompt(row, as: mode) }
            try await sent.wait("the withdrawal to be sent")
            let request = try requestFrame(socket, at: 0)
            XCTAssertEqual(request["method"] as? String, "prompt.cancel")
            socket.onSend = nil
            try deliverResult(on: socket, to: request, result: [
                "admission_id": "adm-1", "status": "terminal", "outcome": "cancelled", "sequence": 1
            ])
            await task.value
            XCTAssertEqual(recorder.words, ["Look at this"], "the \(mode) fallback sent the words without the files")
            XCTAssertFalse(recorder.words.joined().contains("@file:"))
            XCTAssertTrue(appState.composerRestoreRequests.isEmpty, "the send went, so no draft came back")
            XCTAssertEqual(socket.sentTexts.count, 1, "the cancellation was the only RPC that went")
            client.disconnect()
        }
    }

    func testLateReceiptsDoNotEvictTheNextPendingQueueMapping() {
        let app = makeAppState()
        app.activeSessionId = "sess-q"
        for index in 0..<31 {
            let id = "old-\(index)"
            app.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: id)
            app.noteOwnSend(admissionID: id, rowID: id)
        }
        XCTAssertTrue(app.shownChat.ownSendRowIDs.isEmpty)
        app.messages = ["a", "b"].map { ChatMessage(id: $0, role: .user, content: $0, timestamp: "1") }
        app.noteOwnSend(admissionID: "a", rowID: "a")
        app.noteOwnSend(admissionID: "b", rowID: "b")
        app.adoptOwnQueuedSends([QueuedPrompt(admissionID: "a", text: "a", status: .queued)])
        XCTAssertEqual(app.messages.map(\.id), ["b"])
        XCTAssertEqual(app.shownChat.queuedSendRows["a"]?.content, "a")
    }

    func testCompactionOutlastingTheRunningFlagDoesNotConfirmALostSend() async throws {
        var operations = ChatResumeLifecycleOperations()
        var attempts = 0
        var reads = 0
        operations.sendPrompt = { _, _, _ in
            attempts += 1
            throw HermesError.timeout("prompt.submit")
        }
        operations.probeActiveSessions = { _ in
            [LiveSessionStatus(runtimeSessionId: "sess-q", storedSessionId: "sess-q", status: "working")]
        }
        operations.persistedTranscript = { _, _, _ in
            reads += 1
            return .payload(["messages": [["id": "old", "role": "user", "content": "before"]],
                             "pagination": ["limit": 120, "offset": 0, "order": "latest", "returned": 1]])
        }
        operations.loadCatalog = { _, _ in throw URLError(.networkConnectionLost) }
        let app = makeQueueAppState(operations: operations).appState
        let socket = ClarifyFakeSocket()
        socket.refusesEveryRequest = true
        let client = try await installAuthorityClient(app, socket: socket, transport: ClarifyFakeTransport())
        defer { client.disconnect() }
        app.activeSessionId = "sess-q"
        app.sessions = [Self.session("sess-q")]
        app.messages = [ChatMessage(id: "old", role: .user, content: "before", timestamp: "1")]
        app.shownChat.durablePersistedRowIDs = ["old"]
        app.turnState = .idle
        app.compressingSessionIDs.insert("sess-q")
        let sent = await app.sendMessage("middle")
        XCTAssertFalse(sent, "the composer must restore the unconfirmed words")
        XCTAssertGreaterThanOrEqual(reads, 1)
        XCTAssertEqual(attempts, 1)
    }


    /// The chat was idle on return. A different sender's turn starts between
    /// that check and recovery of a send whose acknowledgement never came.
    func testAnotherStartedInputDoesNotAnswerTheComposersSend() async throws {
        for scenario in ["other", "same words", "persisted", "exact", "batch", "unavailable", "empty"] {
            var operations = ChatResumeLifecycleOperations()
            var probes = 0
            var reads = 0
            let text = "Question \(scenario)"
            operations.probeActiveSessions = { _ in
                probes += 1
                let status = probes == 1 ? "idle" : "working"
                return [LiveSessionStatus(runtimeSessionId: "sess-q", storedSessionId: "sess-q", status: status)]
            }
            operations.persistedTranscript = { _, _, _ in
                reads += 1
                if scenario == "unavailable" { return .unavailable }
                var messages = [["id": "old", "role": "user", "content": "before"]]
                if scenario == "persisted" || scenario == "same words" {
                    messages.append(["id": "new", "role": "user", "content": text])
                }
                return .payload(["messages": messages,
                                 "pagination": ["limit": 120, "offset": 0, "order": "latest", "returned": messages.count]])
            }
            operations.loadCatalog = { _, _ in throw URLError(.networkConnectionLost) }
            let app = makeQueueAppState(operations: operations).appState
            let socket = ClarifyFakeSocket()
            let client = try await installAuthorityClient(app, socket: socket, transport: ClarifyFakeTransport())
            defer { client.disconnect() }
            app.activeSessionId = "sess-q"
            app.sessions = [Self.session("sess-q")]
            app.messages = [ChatMessage(id: "old", role: .user, content: "before", timestamp: "1")]
            app.shownChat.durablePersistedRowIDs = ["old"]
            app.turnState = .idle
            app.turnStateIsStale = true
            let sent = ClarifyGate()
            socket.onSend = { sent.signal() }
            socket.holdSendCompletion = true
            let send = Task { @MainActor in await app.submitComposer(text: text) }
            try await sent.wait("first typed send")
            let frame = try requestFrame(socket, at: 0)
            XCTAssertEqual(frame["method"] as? String, "prompt.submit")
            let params = try XCTUnwrap(frame["params"] as? [String: Any])
            let ownID = try XCTUnwrap(params["submission_id"] as? String)
            XCTAssertEqual(params["text"] as? String, text)
            let probe = ClarifyGate()
            socket.onSend = { probe.signal() }
            socket.holdSendCompletion = false
            socket.releaseSends(error: URLError(.networkConnectionLost))
            try await probe.wait("queue read")
            let read = try requestFrame(socket, at: 1)
            XCTAssertEqual(read["method"] as? String, "session.resume")
            var other = Self.runningRow
            if scenario == "same words" { other["text"] = text }
            var rows = scenario == "exact" || scenario == "empty" ? [] : [other]
            if scenario == "exact" || scenario == "batch" {
                rows.append(["input_id": ownID, "admission_id": "adm-ours", "text": text, "status": "started", "sequence": 2])
            }
            socket.refusesEveryRequest = true
            try deliverResult(on: socket, to: read, result: Self.running(rows))
            let accepted = await send.value
            let unconfirmed = ["other", "same words", "unavailable"].contains(scenario)
            XCTAssertEqual(accepted, !unconfirmed, scenario)
            XCTAssertEqual(app.sendFailureMark != nil, unconfirmed, scenario)
            XCTAssertEqual(app.activeSessionId, "sess-q")
            XCTAssertEqual((socket.sentTexts + socket.refusedTexts).filter { $0.contains("prompt.submit") }.count, 1)
            if unconfirmed || scenario == "persisted" {
                XCTAssertGreaterThanOrEqual(reads, 1, scenario)
                XCTAssertNil(app.shownChat.locallyOwnedInFlightTurn, scenario)
            } else {
                XCTAssertEqual(reads, 0, scenario)
            }
            if scenario == "persisted" { XCTAssertEqual(app.turnState, .running) }
        }
    }

    func testThreeFollowUpsStayVisibleUntilTheirOwnQueuePush() async throws {
        let app = makeQueueAppState().appState
        let socket = ClarifyFakeSocket()
        let transport = ClarifyFakeTransport()
        let client = try await installAuthorityClient(app, socket: socket, transport: transport)
        defer { client.disconnect() }
        app.activeSessionId = "sess-q"
        app.sessions = [Self.session("sess-q")]
        app.turnState = .running
        app.compressingSessionIDs.insert("sess-q")
        let started = ClarifyGate()
        client.onEvent = { event in
            if case .messageStart = event { started.signal() }
        }
        socket.deliver(#"{"jsonrpc":"2.0","method":"event","params":{"type":"message.start","session_id":"sess-q","execution_generation":2,"admission_id":"old"}}"#)
        try await started.wait("the earlier turn")
        let words = ["first", "middle", "last"]
        var rows: [QueuedPrompt] = []
        for (index, text) in words.enumerated() {
            let sent = ClarifyGate()
            socket.onSend = { sent.signal() }
            let send = Task { @MainActor in await app.sendMessage(text, queued: true) }
            try await sent.wait("the queued send")
            let frame = try requestFrame(socket, at: index)
            XCTAssertEqual(frame["method"] as? String, "prompt.submit")
            let params = try XCTUnwrap(frame["params"] as? [String: Any])
            XCTAssertEqual(params["text"] as? String, text)
            XCTAssertEqual(params["queued"] as? Bool, true)
            let admission = "a-\(index)"
            let input = try XCTUnwrap(params["submission_id"] as? String)
            rows.append(QueuedPrompt(admissionID: admission, inputID: input, text: text, status: .queued, sequence: index + 1))
            try deliverResult(on: socket, to: frame, result: ["admission_id": admission, "status": "queued"])
            let accepted = await send.value
            XCTAssertTrue(accepted)
        }
        XCTAssertEqual(app.messages.map(\.content), words, "receipts alone must not hide any bubble")
        let running = SessionRuntimeSnapshot(object: ["running": .bool(true)])
        app.applyAuthorityQueue(running, rows: Array(rows.prefix(1)), for: "sess-q")
        XCTAssertEqual(app.messages.map(\.content), ["middle", "last"])
        app.applyAuthorityQueue(running, rows: rows, for: "sess-q")
        XCTAssertTrue(app.messages.isEmpty)
        XCTAssertEqual(app.authorityQueue.queued.map(\.text), words)
        for row in rows { app.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: row.admissionID) }
        XCTAssertEqual(app.messages.map(\.content), words)
        XCTAssertEqual(socket.sentTexts.count, 3)
    }

    // MARK: - A message with files into a running turn

    private static let photo = Attachment(
        id: "photo", name: "photo.jpg", uri: "file:///tmp/photo.jpg", mimeType: "image/jpeg", kind: .image)
    private static let runningRow: [String: Any] = [
        "admission_id": "adm-run", "input_id": "in-run", "text": "first", "status": "started", "sequence": 1
    ]

    /// Sends a photo into a running turn: `resume` answers the read of the
    /// turn (nil when none may be made), and the first `prompt.submit` comes back.
    private func sendPhotoMidTurn(
        setting: BusyInputMode, choice: BusyInputMode? = nil, resume: [String: Any]?, holdsSends: Bool = false, upload: Attachment? = nil
    ) async throws -> (app: AppState, client: HermesClient, socket: ClarifyFakeSocket, submit: [String: Any], send: Task<Bool, Never>) {
        var operations = ChatResumeLifecycleOperations()
        if upload == nil { operations.uploadAttachment = { _, _, _ in nil } }
        let app = makeQueueAppState(operations: operations).appState
        let socket = ClarifyFakeSocket()
        let client = try await installAuthorityClient(app, socket: socket, transport: ClarifyFakeTransport())
        app.activeSessionId = "sess-q"
        app.sessions = [Self.session("sess-q")]
        app.turnState = .running
        app.busyInputMode = setting
        var sent = ClarifyGate()
        socket.onSend = { sent.signal() }
        socket.holdSendCompletion = holdsSends
        let send = Task { @MainActor in
            await app.submitComposer(text: "see this", attachments: [upload ?? Self.photo], busyMode: choice)
        }
        try await sent.wait("the send's first request")
        var frame = try requestFrame(socket, at: 0)
        if let resume {
            XCTAssertEqual(frame["method"] as? String, "session.resume", "the turn is named before anything goes up")
            sent = ClarifyGate()
            try deliverResult(on: socket, to: frame, result: resume)
            try await sent.wait("the request after resume")
            frame = try requestFrame(socket, at: 1)
        }
        if upload != nil {
            XCTAssertEqual(frame["method"] as? String, "image.attach_bytes")
            sent = ClarifyGate()
            try deliverResult(on: socket, to: frame, result: [
                "attached": true, "path": "/synthetic/photo.jpg", "mime": "image/jpeg"
            ])
            try await sent.wait("the photo's prompt.submit")
            frame = try requestFrame(socket, at: 2)
        }
        XCTAssertEqual(frame["method"] as? String, "prompt.submit")
        return (app, client, socket, frame, send)
    }

    private static func running(
        _ rows: [[String: Any]], prompts: [[String: Any]] = [], asked: [[String: Any]] = []
    ) -> [String: Any] {
        ["session_id": "sess-q", "running": true, "pending": rows, "prompts": prompts, "open_requests": asked]
    }
    private static let stoppedTurn = QueuedPrompt(admissionID: "adm-run", inputID: "in-run", text: "first", status: .started, sequence: 1)

    /// Interrupt, by the setting or for this one message: Hermes is told
    /// which turn to stop. The message stays in the chat while that turn
    /// ends, then sits below what it had said.
    func testAPhotoWithInterruptStopsTheRunningTurnAndGoesNext() async throws {
        for (setting, choice) in [(BusyInputMode.interrupt, BusyInputMode?.none), (.queue, .interrupt)] {
            let (app, client, socket, submit, send) = try await sendPhotoMidTurn(
                setting: setting, choice: choice, resume: Self.running([Self.runningRow]))
            defer { client.disconnect() }
            let params = try XCTUnwrap(submit["params"] as? [String: Any])
            XCTAssertEqual(params["interrupt_admission_id"] as? String, "adm-run")
            XCTAssertNil(params["queued"], "Hermes takes one or the other")

            // The queue push beats the receipt, as Hermes sends them.
            let next = QueuedPrompt(admissionID: "adm-2", inputID: try XCTUnwrap(params["submission_id"] as? String),
                                    text: "see this", status: .queued, sequence: 3)
            let older = QueuedPrompt(admissionID: "adm-1", inputID: "in-1", text: "older", status: .queued, sequence: 2)
            app.applyAuthorityQueue(SessionRuntimeSnapshot(object: ["running": .bool(true)]), rows: [Self.stoppedTurn, older, next], for: "sess-q")
            try deliverResult(on: socket, to: submit, result: ["admission_id": "adm-2", "status": "queued"])
            let went = await send.value
            XCTAssertTrue(went)
            XCTAssertEqual(app.messages.map(\.content), ["see this"], "not in the dock")
            XCTAssertEqual(app.authorityQueue.queued.map(\.admissionID), ["adm-1"], "one that really waits still shows")
            XCTAssertEqual(socket.sentTexts.count, 2, "one read and one send: no separate stop")

            app.messages.append(ChatMessage(id: "cut", role: .assistant, content: "Partial", timestamp: "2"))
            // The stopped turn has ended and the next hasn't started yet.
            app.applyAuthorityQueue(SessionRuntimeSnapshot(object: ["running": .bool(false)]), rows: [older, next], for: "sess-q")
            app.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-2")
            XCTAssertEqual(app.messages.map(\.content), ["Partial", "see this"])
            app.messages.append(ChatMessage(id: "answer", role: .assistant, content: "Answer", timestamp: "3"))
            app.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-2")
            XCTAssertEqual(app.messages.map(\.content), ["Partial", "see this", "Answer"], "a repeated start moves nothing")
        }
    }

    /// A stop that takes longer than the grace shows the message waiting,
    /// and never makes the turn still running read as ended.
    func testAStopThatTakesLongKeepsTheRunningTurnRunning() async throws {
        let (app, client, socket, submit, send) = try await sendPhotoMidTurn(
            setting: .interrupt, resume: Self.running([Self.runningRow]))
        defer { client.disconnect() }
        let params = try XCTUnwrap(submit["params"] as? [String: Any])
        let next = QueuedPrompt(admissionID: "adm-2", inputID: try XCTUnwrap(params["submission_id"] as? String),
                                text: "see this", status: .queued, sequence: 2)
        try deliverResult(on: socket, to: submit, result: ["admission_id": "adm-2", "status": "queued"])
        _ = await send.value
        app.applyAuthorityQueue(SessionRuntimeSnapshot(object: ["running": .bool(true)]), rows: [Self.stoppedTurn, next], for: "sess-q")
        XCTAssertTrue(app.authorityQueue.queued.isEmpty)
        for _ in 0..<60 where app.authorityQueue.queued.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(app.authorityQueue.queued.map(\.admissionID), ["adm-2"])
        XCTAssertTrue(app.messages.isEmpty, "shown once: in the dock")
        XCTAssertTrue(app.turnState.isRunning)
    }

    /// Queue and Steer, or Queue chosen for one message, wait as before,
    /// with nothing read first.
    func testAPhotoWithQueueOrSteerWaitsItsTurn() async throws {
        for (setting, choice) in [(BusyInputMode.queue, BusyInputMode?.none), (.steer, nil), (.interrupt, .queue)] {
            let (app, client, socket, submit, send) = try await sendPhotoMidTurn(setting: setting, choice: choice, resume: nil)
            defer { client.disconnect() }
            let params = try XCTUnwrap(submit["params"] as? [String: Any])
            XCTAssertEqual(params["queued"] as? Bool, true)
            XCTAssertNil(params["interrupt_admission_id"])
            try deliverResult(on: socket, to: submit, result: ["admission_id": "adm-2", "status": "queued"])
            _ = await send.value
            app.applyAuthorityQueue(
                SessionRuntimeSnapshot(object: ["running": .bool(true)]),
                rows: [QueuedPrompt(admissionID: "adm-2", inputID: "x", text: "see this", status: .queued, sequence: 2)], for: "sess-q")
            XCTAssertEqual(app.authorityQueue.queued.map(\.admissionID), ["adm-2"])
        }
    }

    /// Nothing to stop, or nothing that should be: the photo is queued. The
    /// send comes right after the read, so an open password request the read
    /// lists is left for the user, never answered.
    func testAPhotoWithInterruptWaitsWhereNoTurnMayBeStopped() async throws {
        var steering = Self.runningRow
        steering["steering"] = true
        for resume in [
            Self.running([Self.runningRow], prompts: [["kind": "approval", "prompt_id": "p"]]),
            Self.running([Self.runningRow], asked: [
                ["id": "srq-1", "method": "sudo", "params": ["session_id": "sess-q", "command": "true"]]
            ]),
            Self.running([steering]),
            Self.running([]),
            ["session_id": "sess-q", "running": false, "pending": [[String: Any]]()]
        ] {
            let (_, client, socket, submit, send) = try await sendPhotoMidTurn(setting: .interrupt, resume: resume)
            defer { client.disconnect() }
            let params = try XCTUnwrap(submit["params"] as? [String: Any])
            XCTAssertEqual(params["queued"] as? Bool, true)
            XCTAssertNil(params["interrupt_admission_id"])
            try deliverResult(on: socket, to: submit, result: ["admission_id": "adm-2", "status": "queued"])
            _ = await send.value
        }
    }

    /// A Hermes from before the key admitted nothing: the same send goes
    /// once more, under the same id, as Queue.
    func testAHermesThatCantStopATurnForAPhotoQueuesTheSameSend() async throws {
        let (app, client, socket, submit, send) = try await sendPhotoMidTurn(
            setting: .interrupt, resume: Self.running([Self.runningRow]))
        defer { client.disconnect() }
        let again = ClarifyGate()
        socket.onSend = { again.signal() }
        let refusal: [String: Any] = [
            "jsonrpc": "2.0", "id": try XCTUnwrap(submit["id"] as? Int),
            "error": ["code": 4001, "message": "invalid_params",
                      "data": ["reason": "invalid_params", "fields": ["interrupt_admission_id"]]]
        ]
        socket.deliver(String(decoding: try JSONSerialization.data(withJSONObject: refusal), as: UTF8.self))
        try await again.wait("the same send as Queue")
        let second = try requestFrame(socket, at: 2)
        let first = try XCTUnwrap(submit["params"] as? [String: Any])
        let params = try XCTUnwrap(second["params"] as? [String: Any])
        XCTAssertEqual(params["submission_id"] as? String, first["submission_id"] as? String)
        XCTAssertEqual(params["queued"] as? Bool, true)
        XCTAssertNil(params["interrupt_admission_id"])
        try deliverResult(on: socket, to: second, result: ["admission_id": "adm-2", "status": "queued"])
        let went = await send.value
        XCTAssertTrue(went)
        XCTAssertEqual(socket.sentTexts.count, 3)
        app.applyAuthorityQueue(
            SessionRuntimeSnapshot(object: ["running": .bool(true)]),
            rows: [QueuedPrompt(admissionID: "adm-2", inputID: try XCTUnwrap(params["submission_id"] as? String),
                                text: "see this", status: .queued, sequence: 2)], for: "sess-q")
        XCTAssertEqual(app.authorityQueue.queued.map(\.admissionID), ["adm-2"], "it waits, so the dock says so")
    }

    /// Its turn can start before its receipt comes: the message still goes
    /// below what the stopped turn had said, once.
    func testAPhotoWhoseTurnStartsBeforeItsReceiptGoesBelowTheStoppedReply() async throws {
        let (app, client, socket, submit, send) = try await sendPhotoMidTurn(
            setting: .interrupt, resume: Self.running([Self.runningRow]))
        defer { client.disconnect() }
        let params = try XCTUnwrap(submit["params"] as? [String: Any])
        let next = QueuedPrompt(admissionID: "adm-2", inputID: try XCTUnwrap(params["submission_id"] as? String),
                                text: "see this", status: .queued, sequence: 2)
        app.applyAuthorityQueue(SessionRuntimeSnapshot(object: ["running": .bool(true)]), rows: [Self.stoppedTurn, next], for: "sess-q")
        app.messages.append(ChatMessage(id: "cut", role: .assistant, content: "Partial", timestamp: "2"))
        app.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-2")
        XCTAssertEqual(app.messages.map(\.content), ["Partial", "see this"])
        try deliverResult(on: socket, to: submit, result: ["admission_id": "adm-2", "status": "queued"])
        _ = await send.value
        XCTAssertEqual(app.messages.map(\.content), ["Partial", "see this"])
    }

    /// Its turn can start before its receipt and before any push lists it
    /// (Hermes puts off a push other events overtake): the same, and an
    /// older message waiting there isn't taken for it. A start the queue
    /// lists as another message's moves nothing of the photo's.
    func testAPhotoWhoseTurnStartsBeforeAnythingNamesItGoesBelowTheStoppedReply() async throws {
        for listsOlder in [false, true] {
            let (app, client, socket, submit, send) = try await sendPhotoMidTurn(
                setting: .interrupt, resume: Self.running([Self.runningRow]))
            defer { client.disconnect() }
            var older = ChatMessage(id: "older", role: .user, content: "older", timestamp: "1")
            older.isQueuedPrompt = true
            app.messages.insert(older, at: 0)
            app.messages.append(ChatMessage(id: "cut", role: .assistant, content: "Partial", timestamp: "2"))
            if listsOlder {
                let row = QueuedPrompt(admissionID: "adm-1", inputID: "in-1", text: "older", status: .queued, sequence: 2)
                app.applyAuthorityQueue(SessionRuntimeSnapshot(object: ["running": .bool(true)]), rows: [Self.stoppedTurn, row], for: "sess-q")
                app.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-1")
                XCTAssertEqual(app.messages.map(\.content), ["see this", "Partial", "older"])
            }
            app.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-2")
            let after = listsOlder ? ["Partial", "older", "see this"] : ["older", "Partial", "see this"]
            XCTAssertEqual(app.messages.map(\.content), after)
            try deliverResult(on: socket, to: submit, result: ["admission_id": "adm-2", "status": "queued"])
            _ = await send.value
            app.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-2")
            XCTAssertEqual(app.messages.map(\.content), after, "a late receipt or a repeated start moves nothing")
        }
    }

    /// A start nothing names yet is taken for the photo's, but was another
    /// client's: the receipt then names the photo's own, whose start still
    /// moves it below that other reply.
    func testAPhotoTakenForAnothersStartStillMovesAtItsOwn() async throws {
        for lists in [false, true] {
            let (app, client, socket, submit, send) = try await sendPhotoMidTurn(
                setting: .interrupt, resume: Self.running([Self.runningRow]))
            defer { client.disconnect() }
            app.messages.append(ChatMessage(id: "cut", role: .assistant, content: "Partial", timestamp: "2"))
            app.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-other")
            app.messages.append(ChatMessage(id: "other", role: .assistant, content: "Another's answer", timestamp: "3"))
            try deliverResult(on: socket, to: submit, result: ["admission_id": "adm-2", "status": "queued"])
            _ = await send.value
            if lists {
                let params = try XCTUnwrap(submit["params"] as? [String: Any])
                let running = QueuedPrompt(admissionID: "adm-other", inputID: "in-o", text: "theirs", status: .started, sequence: 2)
                let photo = QueuedPrompt(admissionID: "adm-2", inputID: try XCTUnwrap(params["submission_id"] as? String),
                                         text: "see this", status: .queued, sequence: 3)
                app.applyAuthorityQueue(SessionRuntimeSnapshot(object: ["running": .bool(true)]), rows: [running, photo], for: "sess-q")
            }
            app.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-2")
            XCTAssertEqual(app.messages.map(\.content), ["Partial", "Another's answer", "see this"])
            app.messages.append(ChatMessage(id: "answer", role: .assistant, content: "Answer", timestamp: "4"))
            app.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-9")
            XCTAssertEqual(app.messages.map(\.content), ["Partial", "Another's answer", "see this", "Answer"], "a later start isn't the photo's")
        }
    }

    /// A photo whose words went back to the composer has no bubble left: a
    /// later start is another message's, and moves the one waiting there.
    func testAPhotoGoneFromTheChatTakesNoOtherMessagesStart() async throws {
        let (app, client, socket, submit, send) = try await sendPhotoMidTurn(
            setting: .interrupt, resume: Self.running([Self.runningRow]))
        defer { client.disconnect() }
        var older = ChatMessage(id: "older", role: .user, content: "older", timestamp: "1")
        older.isQueuedPrompt = true
        app.messages = [older, ChatMessage(id: "cut", role: .assistant, content: "Partial", timestamp: "2")]
        app.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-1")
        XCTAssertEqual(app.messages.map(\.content), ["Partial", "older"])
        try deliverResult(on: socket, to: submit, result: ["admission_id": "adm-2", "status": "queued"])
        _ = await send.value
    }

    /// The answer to a kept chat's photo was lost and its words went back:
    /// it stops nothing any more.
    func testAKeptChatsPhotoWhoseAnswerWasLostTakesNoStart() async throws {
        var operations = ChatResumeLifecycleOperations()
        operations.uploadAttachment = { _, _, _ in nil }
        let app = makeQueueAppState(operations: operations).appState
        let socket = ClarifyFakeSocket()
        let client = try await installAuthorityClient(app, socket: socket, transport: ClarifyFakeTransport())
        let kept = try makeKeptChat(app, client: client)
        let before = socket.sentTexts.count
        var sent = ClarifyGate()
        socket.onSend = { sent.signal() }
        let send = Task { @MainActor in
            await app.sendInKeptChat(kept, text: "see this", attachments: [Self.photo], busyMode: .interrupt)
        }
        try await sent.wait("the kept chat's read")
        sent = ClarifyGate()
        try deliverResult(on: socket, to: try requestFrame(socket, at: before),
                          result: ["session_id": "a", "running": true, "pending": [Self.runningRow]])
        try await sent.wait("the kept chat's prompt.submit")
        XCTAssertNotNil(kept.state.authorityQueue.stoppingSend(starting: "adm-9"))
        app.client = nil
        client.disconnect()
        let went = await send.value
        XCTAssertFalse(went)
        XCTAssertNil(kept.state.authorityQueue.stoppingSend(starting: "adm-9"))

        // Hermes had it after all: its queue lists it waiting (#5516).
        let submit = try requestFrame(socket, at: before + 1)
        let params = try XCTUnwrap(submit["params"] as? [String: Any])
        let photo = QueuedPrompt(admissionID: "adm-2", inputID: try XCTUnwrap(params["submission_id"] as? String),
                                 text: "see this", status: .queued, sequence: 2)
        kept.state.authorityQueue.apply([Self.stoppedTurn, photo], for: "a")
        XCTAssertNil(kept.state.authorityQueue.stoppingSend(starting: "adm-2"))
        XCTAssertEqual(kept.state.authorityQueue.queued.map(\.admissionID), ["adm-2"])
        let rows = kept.state.messages.map(\.id)
        app.noteQueuedTurnStarted(sessionID: "a", admissionID: "adm-9")
        XCTAssertEqual(kept.state.messages.map(\.id), rows, "a later start moves nothing")
    }

    /// The photo's receipt is lost, and the queue read then finds it
    /// waiting: it shows once, in the dock, and no later start is taken for
    /// it but its own (#5516).
    func testAPhotoFoundWaitingAfterALostReceiptWaitsInTheDock() async throws {
        let (app, client, socket, submit, send) = try await sendPhotoMidTurn(
            setting: .interrupt, resume: Self.running([Self.runningRow]), holdsSends: true)
        defer { client.disconnect() }
        XCTAssertNotNil(app.authorityQueue.stoppingSend(starting: "adm-9"))
        let params = try XCTUnwrap(submit["params"] as? [String: Any])
        let reads = ClarifyGate()
        socket.onSend = { reads.signal() }
        socket.holdSendCompletion = false
        socket.releaseSends(error: URLError(.networkConnectionLost))
        try await reads.wait("the queue read")
        let read = try requestFrame(socket, at: 2)
        XCTAssertEqual(read["method"] as? String, "session.resume")
        try deliverResult(on: socket, to: read, result: Self.running([Self.runningRow, [
            "admission_id": "adm-2", "input_id": try XCTUnwrap(params["submission_id"] as? String),
            "text": "see this", "status": "queued", "sequence": 2
        ]]))
        let went = await send.value
        XCTAssertTrue(went, "Hermes has it")
        XCTAssertNil(app.authorityQueue.stoppingSend(starting: "adm-2"))
        XCTAssertNil(app.authorityQueue.stoppingSend(starting: "adm-9"))
        XCTAssertEqual(app.authorityQueue.queued.map(\.admissionID), ["adm-2"])
        XCTAssertTrue(app.messages.isEmpty, "shown once: in the dock")

        app.messages.append(ChatMessage(id: "cut", role: .assistant, content: "Partial", timestamp: "2"))
        app.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-9")
        XCTAssertEqual(app.messages.map(\.content), ["Partial"], "another's start")
        app.messages.append(ChatMessage(id: "other", role: .assistant, content: "Another's answer", timestamp: "3"))
        app.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-2")
        XCTAssertEqual(app.messages.map(\.content), ["Partial", "Another's answer", "see this"])
    }

    /// A photo Hermes refused stops nothing, and one refused for another
    /// field isn't tried again as Queue.
    func testARefusedPhotoIsntTakenForALaterTurn() async throws {
        // Bypassing upload leaves attachments null, which deliberately retries
        // for older gateways. Stage a real synthetic image on the fake socket.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).jpegData(withCompressionQuality: 1) {
            $0.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        try image.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        var photo = Self.photo
        photo.uri = url.absoluteString
        let (app, client, socket, submit, send) = try await sendPhotoMidTurn(
            setting: .interrupt, resume: Self.running([Self.runningRow]), upload: photo)
        defer { client.disconnect() }
        let params = try XCTUnwrap(submit["params"] as? [String: Any])
        XCTAssertNotNil(params["submission_id"] as? String)
        XCTAssertEqual(params["interrupt_admission_id"] as? String, "adm-run")
        XCTAssertEqual(params["attachments"] as? [[String: String]], [["path": "/synthetic/photo.jpg", "mime": "image/jpeg"]])
        XCTAssertNotNil(app.authorityQueue.stoppingSend(starting: "adm-9"))
        let refusal: [String: Any] = [
            "jsonrpc": "2.0", "id": try XCTUnwrap(submit["id"] as? Int),
            "error": ["code": 4001, "message": "invalid_params",
                      "data": ["reason": "invalid_params", "fields": ["attachments"]]]
        ]
        // The chat's sync after the refusal is refused at once, not waited out.
        socket.refusesEveryRequest = true
        socket.deliver(String(decoding: try JSONSerialization.data(withJSONObject: refusal), as: UTF8.self))
        let went = await send.value
        XCTAssertFalse(went)
        let submits = (socket.sentTexts + socket.refusedTexts).filter { $0.contains("prompt.submit") }
        let frames = try submits.map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
        let payloads = try frames.map { try XCTUnwrap($0["params"] as? [String: Any]) }
        let identities = try payloads.map { try XCTUnwrap($0["submission_id"] as? String) }
        let requests = try frames.map { try XCTUnwrap($0["id"] as? Int) }
        let shapes = payloads.map { p in p["attachments"] is NSNull ? "null" : (p["attachments"] == nil ? "omitted" : "list") }
        let interrupts = payloads.map { $0["interrupt_admission_id"] as? String ?? "none" }
        print("W320PHOTO count \(frames.count) RPCs \(Set(requests).count) submissions \(Set(identities).count) shapes \(shapes) interrupt \(interrupts) went \(went) stopping \(app.authorityQueue.stoppingSend(starting: "adm-9") != nil) queued \(app.authorityQueue.queued.count)")
        XCTAssertEqual(Set(identities).count, 1)
        XCTAssertTrue(app.authorityQueue.queued.isEmpty)
        XCTAssertTrue(payloads.allSatisfy { $0["interrupt_admission_id"] as? String == "adm-run" && $0["queued"] == nil })
        XCTAssertEqual(submits.count, 1)
        XCTAssertNil(app.authorityQueue.stoppingSend(starting: "adm-9"))
    }

    /// Two photos sent quickly: neither goes to the dock while Hermes ends
    /// the reply. The first runs, and the second then waits behind it.
    func testTwoPhotosWithInterruptBothStayInTheChatWhileTheReplyEnds() async throws {
        let (app, client, socket, submit, send) = try await sendPhotoMidTurn(
            setting: .interrupt, resume: Self.running([Self.runningRow]))
        defer { client.disconnect() }
        try deliverResult(on: socket, to: submit, result: ["admission_id": "adm-2", "status": "queued"])
        _ = await send.value
        var sent = ClarifyGate()
        socket.onSend = { sent.signal() }
        let before = socket.sentTexts.count
        let secondSend = Task { @MainActor in
            await app.submitComposer(text: "and this", attachments: [Self.photo], busyMode: nil)
        }
        try await sent.wait("the second photo's read")
        sent = ClarifyGate()
        try deliverResult(on: socket, to: try requestFrame(socket, at: before), result: Self.running([Self.runningRow]))
        try await sent.wait("the second photo's prompt.submit")
        let secondSubmit = try requestFrame(socket, at: before + 1)
        let firstID = try XCTUnwrap((submit["params"] as? [String: Any])?["submission_id"] as? String)
        let secondID = try XCTUnwrap((secondSubmit["params"] as? [String: Any])?["submission_id"] as? String)
        let first = QueuedPrompt(admissionID: "adm-2", inputID: firstID, text: "see this", status: .queued, sequence: 2)
        let second = QueuedPrompt(admissionID: "adm-3", inputID: secondID, text: "and this", status: .queued, sequence: 3)
        app.applyAuthorityQueue(SessionRuntimeSnapshot(object: ["running": .bool(true)]), rows: [Self.stoppedTurn, first, second], for: "sess-q")
        try deliverResult(on: socket, to: secondSubmit, result: ["admission_id": "adm-3", "status": "queued"])
        _ = await secondSend.value
        XCTAssertEqual(app.messages.map(\.content), ["see this", "and this"])
        XCTAssertTrue(app.authorityQueue.queued.isEmpty)
        app.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-2")
        XCTAssertEqual(app.messages.map(\.content), ["see this"])
        XCTAssertEqual(app.authorityQueue.queued.map(\.admissionID), ["adm-3"], "the reply it named has ended, so it waits")
        app.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-3")
        XCTAssertEqual(app.messages.map(\.content), ["see this", "and this"])
    }

    /// A message read back while it waited stays waiting when the photo
    /// goes ahead of it: only its own start moves it.
    func testAPhotoGoingAheadLeavesAnOlderStoredMessageWaiting() async throws {
        let (app, client, socket, submit, send) = try await sendPhotoMidTurn(
            setting: .interrupt, resume: Self.running([Self.runningRow]))
        defer { client.disconnect() }
        var older = ChatMessage(id: "older", role: .user, content: "older", timestamp: "1")
        older.isQueuedPrompt = true
        app.messages.insert(older, at: 0)
        try deliverResult(on: socket, to: submit, result: ["admission_id": "adm-2", "status": "queued"])
        _ = await send.value
        app.messages.append(ChatMessage(id: "cut", role: .assistant, content: "Partial", timestamp: "2"))
        app.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-2")
        XCTAssertEqual(app.messages.map(\.content), ["older", "Partial", "see this"])
        XCTAssertEqual(app.messages.first?.queuedTurnStarted, false)
        app.noteQueuedTurnStarted(sessionID: "sess-q", admissionID: "adm-1")
        XCTAssertEqual(app.messages.map(\.content), ["Partial", "see this", "older"])
    }

    /// A Stop that holds the queue ends the turn with the photo waiting:
    /// the dock shows it and the chat reads as idle.
    func testAPhotoHeldByAStopShowsWaitingAndTheChatReadsIdle() async throws {
        let (app, client, socket, submit, send) = try await sendPhotoMidTurn(
            setting: .interrupt, resume: Self.running([Self.runningRow]))
        defer { client.disconnect() }
        let params = try XCTUnwrap(submit["params"] as? [String: Any])
        try deliverResult(on: socket, to: submit, result: ["admission_id": "adm-2", "status": "queued"])
        _ = await send.value
        app.handleStreamEvent(.sessionInfo(sessionId: "sess-q", snapshot: SessionRuntimeSnapshot(object: [
            "running": .bool(false), "queue_held": .bool(true),
            "pending": .array([.object([
                "admission_id": .string("adm-2"), "input_id": .string(try XCTUnwrap(params["submission_id"] as? String)),
                "text": .string("see this"), "status": .string("queued"), "sequence": .number(2)
            ])])
        ])))
        XCTAssertEqual(app.authorityQueue.queued.map(\.admissionID), ["adm-2"])
        XCTAssertFalse(app.turnState.isRunning)
    }

    /// A chat beside the open one follows Interrupt too, by its own turn,
    /// and waits while Hermes compresses that chat.
    func testAKeptChatsPhotoStopsItsOwnTurnUnlessHermesCompressesIt() async throws {
        for compresses in [false, true] {
            var operations = ChatResumeLifecycleOperations()
            operations.uploadAttachment = { _, _, _ in nil }
            let app = makeQueueAppState(operations: operations).appState
            let socket = ClarifyFakeSocket()
            let client = try await installAuthorityClient(app, socket: socket, transport: ClarifyFakeTransport())
            defer { client.disconnect() }
            let kept = try makeKeptChat(app, client: client)
            if compresses { app.serverCompactingSessionIDs.insert("a") }
            let before = socket.sentTexts.count
            var sent = ClarifyGate()
            socket.onSend = { sent.signal() }
            let send = Task { @MainActor in
                await app.sendInKeptChat(kept, text: "see this", attachments: [Self.photo], busyMode: .interrupt)
            }
            try await sent.wait("the kept chat's first request")
            var frame = try requestFrame(socket, at: before)
            if !compresses {
                XCTAssertEqual(frame["method"] as? String, "session.resume")
                sent = ClarifyGate()
                try deliverResult(on: socket, to: frame, result: ["session_id": "a", "running": true, "pending": [Self.runningRow]])
                try await sent.wait("the kept chat's prompt.submit")
                frame = try requestFrame(socket, at: before + 1)
            }
            XCTAssertEqual(frame["method"] as? String, "prompt.submit")
            let params = try XCTUnwrap(frame["params"] as? [String: Any])
            XCTAssertEqual(params["interrupt_admission_id"] as? String, compresses ? nil : "adm-run")
            XCTAssertEqual(params["queued"] as? Bool, compresses ? true : nil)
            app.client = nil
            client.disconnect()
            _ = await send.value
        }
    }

    private static func batchSnapshot(_ rows: [(String, String, Int?)], automated: Set<String> = []) -> SessionRuntimeSnapshot {
        SessionRuntimeSnapshot(object: [
            "running": .bool(true),
            "queue_held": .bool(false),
            "pending": .array(rows.enumerated().map { index, row in
                var object: [String: AnyCodable] = [
                    "admission_id": .string(row.0), "input_id": .string("in-\(row.0)"),
                    "text": .string(row.0), "status": .string(row.1), "sequence": .number(Double(index + 1)),
                    "automation": .bool(automated.contains(row.0))
                ]
                if let generation = row.2 { object["execution_generation"] = .number(Double(generation)) }
                return .object(object)
            })
        ])
    }

    private static func snapshot(running: Bool, rows: [(String, String)], held: Bool = false) -> SessionRuntimeSnapshot {
        SessionRuntimeSnapshot(object: [
            "running": .bool(running),
            "queue_held": .bool(held),
            "pending": .array(rows.enumerated().map { index, row in
                .object([
                    "admission_id": .string(row.0), "input_id": .string("in-\(row.0)"),
                    "text": .string("words"), "status": .string(row.1), "sequence": .number(Double(index + 1))
                ])
            })
        ])
    }

    private func makeQueueAppState(
        operations: ChatResumeLifecycleOperations = .live
    ) -> (appState: AppState, dashboard: UUID) {
        let suite = "AuthorityQueueAppStateTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { fatalError("Failed to create test UserDefaults suite") }
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let store = ChatResumeStore(defaults: defaults)
        let dashboard = SavedDashboard(id: UUID(), label: "One", normalizedURL: "https://one.example")
        let registry = SavedDashboardRegistry(activeDashboardID: dashboard.id, dashboards: [dashboard])
        let appState = AppState(
            defaults: defaults,
            chatResumeCoordinator: ChatResumeCoordinator(store: store),
            recoverySequence: ChatResumeRecoverySequence(),
            loadSavedConnection: false,
            dashboardRegistry: registry,
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: operations,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults),
            conversationIdentityIndex: nil
        )
        return (appState, dashboard.id)
    }

    private func installAuthorityClient(
        _ appState: AppState,
        socket: ClarifyFakeSocket,
        transport: ClarifyFakeTransport
    ) async throws -> HermesClient {
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        let client = HermesClient(connection: connection, profile: "default", transportFactory: { transport })
        transport.nextSocket = { socket }
        appState.connection = connection
        appState.client = client
        let connectTask = Task { try await client.connect() }
        transport.open(socket)
        _ = try await connectTask.value
        client.setSessionAuthorityForTesting(true)
        appState.isConnected = true
        return client
    }

    private func makeKeptChat(_ appState: AppState, client: HermesClient) throws -> BackgroundChat {
        appState.client = client
        appState.isConnected = true
        appState.sessions = [Self.session("a"), Self.session("b")]
        appState.setActiveSessionState(id: "a")
        appState.messages = [ChatMessage(id: "u1", role: .user, content: "Hi", timestamp: "1")]
        appState.turnState = .running
        appState.besideChatIDs = ["a"]
        appState.setActiveSessionState(id: "b")
        return try XCTUnwrap(appState.besideChat)
    }

    private static func session(_ id: String) -> SessionSummary {
        SessionSummary(id: id, alternateIds: [], title: id, model: "Hermes", updatedLabel: "",
                       profile: "default", source: .chat, isActive: true, isArchived: false)
    }

    /// Sends whose start never came, all still in the chat: only the newest
    /// stay mapped, with any the queue lists as waiting (issue 5162).
    func testSendsThatNeverStartedStayBoundedWithoutLosingAListedOne() {
        let app = makeAppState()
        app.activeSessionId = "sess-q"
        app.messages = (0..<40).map { ChatMessage(id: "row-\($0)", role: .user, content: "\($0)", timestamp: "1") }
        app.authorityQueue.apply([QueuedPrompt(admissionID: "adm-0", text: "0", status: .queued)], for: "sess-q")
        for index in 0..<40 { app.noteOwnSend(admissionID: "adm-\(index)", rowID: "row-\(index)") }
        let kept = Set(app.shownChat.ownSendRowIDs.keys)
        XCTAssertEqual(kept, Set(["adm-0"] + (8..<40).map { "adm-\($0)" }))
        app.adoptOwnQueuedSends(app.authorityQueue.rows)
        XCTAssertEqual(app.shownChat.queuedSendRows["adm-0"]?.id, "row-0")
        XCTAssertFalse(app.messages.contains { $0.id == "row-0" })
    }

    /// Two follow-ups into a kept chat: each push docks or brings back its
    /// own bubble only, also once the first one's start was missed.
    func testAKeptChatsTwoFollowUpsEachMatchTheirOwnBubble() async throws {
        for firstStartIsSeen in [true, false] {
            let appState = makeQueueAppState().appState
            let socket = ClarifyFakeSocket()
            let client = try await installAuthorityClient(appState, socket: socket, transport: ClarifyFakeTransport())
            defer { client.disconnect() }
            let kept = try makeKeptChat(appState, client: client)
            kept.state.messages += [
                ChatMessage(id: "q1", role: .user, content: "Next", timestamp: "2"),
                ChatMessage(id: "q2", role: .user, content: "Next", timestamp: "3"),
            ]
            kept.state.ownSendRowIDs = ["adm-1": "q1", "adm-2": "q2"]
            let push = { (running: Bool, rows: [(String, String)]) in
                appState.handleStreamEvent(.sessionInfo(sessionId: "a", snapshot: Self.snapshot(running: running, rows: rows)))
            }

            push(true, [("adm-0", "started"), ("adm-1", "queued"), ("adm-2", "queued")])
            XCTAssertEqual(kept.state.messages.map(\.id), ["u1"], "both wait in the pane's dock")
            XCTAssertEqual(kept.state.queuedSendRows.mapValues(\.id), ["adm-1": "q1", "adm-2": "q2"])

            if firstStartIsSeen {
                appState.noteQueuedTurnStarted(sessionID: "a", admissionID: "adm-1")
                XCTAssertEqual(kept.state.messages.map(\.id), ["u1", "q1"])
                XCTAssertEqual(Array(kept.state.queuedSendRows.keys), ["adm-2"], "the second still waits")
            }
            push(true, [("adm-1", "started"), ("adm-2", "queued")])
            XCTAssertEqual(kept.state.queuedSendRows["adm-2"]?.id, "q2")
            appState.noteQueuedTurnStarted(sessionID: "a", admissionID: "adm-2")
            XCTAssertEqual(kept.state.messages.last?.id, "q2", "never the first one's bubble, though its words are the same")
            XCTAssertEqual(kept.state.messages.filter { $0.id == "q2" }.count, 1)
            XCTAssertEqual(kept.state.messages.contains { $0.id == "q1" }, firstStartIsSeen)
        }
    }

    /// A quick second send Hermes answers as a new turn, since no start had
    /// come yet, while its queue already lists it: shown once, in the dock.
    func testAKeptChatsSecondSendListedBeforeTheFirstStartIsShownOnce() async throws {
        let appState = makeQueueAppState().appState
        let socket = ClarifyFakeSocket()
        let client = try await installAuthorityClient(appState, socket: socket, transport: ClarifyFakeTransport())
        defer { client.disconnect() }
        let kept = try makeKeptChat(appState, client: client)
        let sent = ClarifyGate()
        socket.onSend = { sent.signal() }
        let send = Task { @MainActor in await appState.sendInKeptChat(kept, text: "Second", busyMode: .queue) }
        try await sent.wait("the second send")
        socket.onSend = nil
        let request = try requestFrame(socket, at: socket.sentTexts.count - 1)
        XCTAssertEqual(request["method"] as? String, "prompt.submit")

        // Its queue push beats its receipt; the client never saw a start.
        appState.handleStreamEvent(.sessionInfo(sessionId: "a", snapshot: Self.snapshot(
            running: true, rows: [("adm-1", "started"), ("adm-2", "queued")])))
        try deliverResult(on: socket, to: request, result: ["admission_id": "adm-2", "status": "queued", "sequence": 2])
        let went = await send.value
        XCTAssertTrue(went)
        XCTAssertEqual(kept.state.messages.filter { $0.content == "Second" }.count, 0, "not in the rows too")
        XCTAssertEqual(kept.state.queuedSendRows["adm-2"]?.content, "Second")

        appState.noteQueuedTurnStarted(sessionID: "a", admissionID: "adm-2")
        XCTAssertEqual(kept.state.messages.filter { $0.content == "Second" }.count, 1)
        XCTAssertNil(kept.state.queuedSendRows["adm-2"])
    }

    /// A kept chat of another profile than the one in use (a Bot Chat, a
    /// voice job's) has its queue read there, and its next requests still
    /// name that profile.
    func testAKeptChatsQueueIsReadInTheProfileItRunsIn() async throws {
        let appState = makeQueueAppState().appState
        let socket = ClarifyFakeSocket()
        let client = try await installAuthorityClient(appState, socket: socket, transport: ClarifyFakeTransport())
        defer { client.disconnect() }
        client.noteSessionProfile("atlas", for: ["a"])
        let kept = try makeKeptChat(appState, client: client)
        XCTAssertEqual(kept.runsIn, "atlas")
        let sent = ClarifyGate()
        socket.onSend = { sent.signal() }
        let read = Task { @MainActor in await appState.readKeptChatQueue(kept, client: client, target: "a") }
        try await sent.wait("the queue's read")
        socket.onSend = nil
        let request = try requestFrame(socket, at: socket.sentTexts.count - 1)
        XCTAssertEqual(request["method"] as? String, "session.resume")
        XCTAssertEqual((request["params"] as? [String: Any])?["profile"] as? String, "atlas")
        try deliverResult(on: socket, to: request, result: ["session_id": "a", "running": true, "pending": [[String: Any]]()])
        await read.value
        XCTAssertEqual(client.sessionProfile(for: "a"), "atlas")
    }

    private func requestFrame(_ socket: ClarifyFakeSocket, at index: Int) throws -> [String: Any] {
        let text = try XCTUnwrap(socket.sentTexts.indices.contains(index) ? socket.sentTexts[index] : nil)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    private func deliverResult(on socket: ClarifyFakeSocket, to request: [String: Any], result: [String: Any]) throws {
        let id = try XCTUnwrap(request["id"] as? Int)
        let response: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": result]
        let data = try JSONSerialization.data(withJSONObject: response)
        socket.deliver(String(decoding: data, as: UTF8.self))
    }

    private func makeAppState() -> AppState {
        let suite = "AuthorityQueueAppStateTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { fatalError("Failed to create test UserDefaults suite") }
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let store = ChatResumeStore(defaults: defaults)
        return AppState(
            defaults: defaults,
            chatResumeCoordinator: ChatResumeCoordinator(store: store),
            recoverySequence: ChatResumeRecoverySequence(),
            loadSavedConnection: false,
            dashboardRegistry: nil,
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: .live,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults),
            conversationIdentityIndex: nil
        )
    }
}

@MainActor
private final class QueueActionRecorder {
    weak var appState: AppState?
    var words: [String] = []
}
