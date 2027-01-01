//
//  LocalLiveSession.swift
//  Conduit and the Conduit Watch app
//
//  One Local Live call through the Hermes host's relay to the user's speech
//  server. The first frame is the session.update, after agent mode's
//  conduit.agent (so the plugin can put its instructions and tools on a
//  server whose own model answers). Once the server confirms
//  it, a readiness check has the server ask for a reply the way every turn
//  does; the call is ready when that ask reaches this socket as a turn, so
//  it shows connecting until the whole path works (the server warmed up, its
//  model address pointed at this profile). The server listens, decides when
//  the user finished, and speaks the answer; the answer itself comes from
//  Hermes, as the `conduit.turn` frames the plugin sends on this socket
//  (`onTurn`), which the call answers with `sendTurnDelta` and
//  `sendTurnDone`.
//
//  It speaks the same seam as Gemini Live's session, so the shared
//  conversation controller (phases, transcript, the speaker echo guard,
//  hands-free end) drives Local Live unchanged. The Watch runs it too,
//  over the call grant's audio bridge (WatchGrokBridgeSocket).
//

import Foundation
import OSLog

private let localLiveLogger = Logger(subsystem: "com.milim.relay", category: "LocalLive")

@MainActor
protocol LocalLiveConnecting: AnyObject {
    /// The upgrade request for one relay connection, with a fresh
    /// single-use ticket: call once per WebSocket.
    func socketRequest() async throws -> URLRequest
}

@MainActor
final class LocalLiveSession: GeminiLiveSessionControlling {
    typealias State = GeminiLiveSession.State

    /// Retries after a connection attempt fails, for the first connect and
    /// every reconnect alike.
    static let maximumReconnectAttempts = 3

    private(set) var state: State = .idle {
        didSet {
            guard state != oldValue else { return }
            refreshVideoPermission()
            onStateChange?(state)
        }
    }

    var onEvent: (@MainActor (GeminiLiveProtocol.ServerEvent) -> Void)?
    var onStateChange: (@MainActor (State) -> Void)?
    var onConnectionReplaced: (@MainActor () -> Void)?
    /// Privacy-safe steps for the call's trace: the turn detection the
    /// server applied and when it heard the user start and stop, with
    /// microphone levels (#1418), never what anyone said.
    var onTrace: (@MainActor (String) -> Void)?
    /// The speech server wants Hermes' reply to `text`.
    var onTurn: (@MainActor (_ turnID: String, _ text: String) -> Void)?
    /// The server moved on from a turn; its reply is no longer wanted.
    var onTurnCancel: (@MainActor (_ turnID: String) -> Void)?
    /// The connection the open turns came on ended: none of them can be
    /// answered any more.
    var onTurnsDropped: (@MainActor () -> Void)?
    /// What the server says once the call is ready, already resolved from
    /// the user's greeting setting; nil or blank says nothing. Spoken as the readiness check's
    /// answer, so it doubles as the cue to start talking. Once per call.
    var greeting: (@MainActor () -> String?)?
    private var hasGreeted = false
    /// Agent mode (Live > Local): the fast model's instructions and tools,
    /// sent on each connection. Nil runs one Hermes turn per utterance.
    var agentSetup: (@MainActor () -> LocalLiveProtocol.AgentSetup?)?
    /// Whether this profile's Local Live backend accepts live video and
    /// still photo frames (`conduit.video.frame`).
    var supportsVideo: (@MainActor () -> Bool) = { false }
    var takesPhotos: Bool { supportsVideo() }
    var prepareVideoConnection: (@MainActor () async -> Void)?
    var readVideoPermission: (@MainActor () async -> Bool)?
    var onVideoPermission: (@MainActor (Bool) -> Void)?
    private var videoCheck: Task<Void, Never>?
    private(set) var videoEpoch = UUID()

    /// Runs even when the sheet is minimised. Never use a previous socket's
    /// answer, or an answer from before a local settings save.
    func refreshVideoPermission() {
        guard let readVideoPermission else { return }
        videoCheck?.cancel()
        videoCheck = nil
        setVideoPermission(false)
        guard isReady else { return }
        videoCheck = Task { @MainActor [weak self] in
            while !Task.isCancelled, self?.isReady == true {
                let allowed = await readVideoPermission()
                guard !Task.isCancelled, self?.isReady == true else { return }
                self?.setVideoPermission(allowed)
                try? await Task.sleep(for: .seconds(allowed ? 1 : 5))
            }
        }
    }

    private func setVideoPermission(_ allowed: Bool) {
        guard supportsVideo() != allowed else { return }
        if !allowed { videoEpoch = UUID() }
        onVideoPermission?(allowed)
        if !allowed, isReady {
            var frame = LocalLiveProtocol.videoState(active: false)
            frame["revoked"] = true
            if let text = try? LocalLiveProtocol.encode(frame) {
                enqueue([text], onSent: nil, onFailure: nil)
            }
        }
    }

    /// Recheck at the socket, not just at enqueue. Even Off followed by
    /// On cannot restore an old JPEG waiting behind microphone audio.
    private func videoPermit() -> @MainActor () -> Bool {
        let epoch = videoEpoch
        let id = connectionID
        return { [weak self] in
            guard let self else { return false }
            return self.isReady && self.connectionID == id && self.videoEpoch == epoch && self.supportsVideo()
        }
    }

    /// Whether the current connection runs in agent mode.
    private var isAgent = false
    /// That mode, for the phone: what Hermes finds out mid-call (a finished
    /// job) is news to this call's model, and is said on the call.
    var runsAgentTurns: Bool { isAgent }
    /// Recent tool answers, by call id: one the plugin hands back as late
    /// is said as an update.
    private var toolAnswers: [String: (name: String, result: [String: String])] = [:]
    private var toolAnswerOrder: [String] = []
    private(set) var connectionGeneration = 0
    var stateDescription: String { "\(state)" }
    /// The server transcribes the user's speech once an utterance is done.
    var transcribesWholeUtterances: Bool { true }

    private let client: LocalLiveConnecting
    private let openSocket: @MainActor (URLRequest) -> GeminiLiveSocket
    private let setupTimeout: Duration
    private let readinessTimeout: Duration
    private let keepaliveInterval: Duration
    private let reconnectDelay: @MainActor @Sendable (Int) async throws -> Void

    private var socket: GeminiLiveSocket? {
        // Frames queued for a socket that's no longer the session's fail
        // instead of going out on it. The old writer is let go before it
        // fails them: a failure handler that sends again gets a writer for
        // the new socket, which must outlive this.
        didSet {
            guard let old = writer, old.socket !== socket else { return }
            writer = nil
            old.close()
        }
    }
    /// Identity of the current connection; frames from any other are ignored.
    private var connectionID = UUID()
    /// The connection's capture, upsampled as one stream.
    private var inputUpsampler = GrokInputUpsampler()
    /// The user's turns as the server's turn detector heard them, for the trace.
    private var turnTrace = LiveTurnTrace()
    /// Whether this connection already traced dropping microphone audio.
    private var tracedAudioDrop = false
    private var receiveTask: Task<Void, Never>?
    private var connectTask: Task<Void, Never>?
    private var setupTimeoutTask: Task<Void, Never>?
    private var keepaliveTask: Task<Void, Never>?
    private var hasConnectedOnce = false
    /// The connection still waiting for session.updated, and which attempt
    /// it is: a socket that closes before then is a failed attempt.
    private var awaitingSetup: (id: UUID, attempt: Int)?
    private var lastSetupClose: GeminiLiveServerClose?
    /// The connection's readiness check still waiting for its turn, and the
    /// words it asked with.
    private var readinessCheck: (id: UUID, marker: String)?
    /// The check's own response hasn't finished: its events aren't the call's.
    private var readinessResponseOpen = false
    /// A response started since the check was asked (the check's own, once
    /// its ask came): the next one to start is the call's.
    private var readinessResponseStarted = false
    /// A response ended with the check's ask not here yet: how long the ask
    /// may still take.
    private let readinessAskGrace: Duration
    private var readinessAskGraceTask: Task<Void, Never>?
    /// The frame that just ended the check's response: its turn end, decoded
    /// from the same response.done, isn't the call's either.
    private var readinessResponseEnding = false
    /// Words of this call's checks: an ask for one that comes after the call
    /// went ready (a retry, or late after an error) gets nothing, never a
    /// Hermes turn.
    private var answeredMarkers: Set<String> = []
    /// Turns the plugin opened on the current connection: only those can
    /// be answered there.
    private var openTurns: Set<String> = []
    /// Whether the current response's transcript came as deltas; if not,
    /// its final transcript is shown instead.
    private var responseHadTranscript = false
    /// Frames go out one after another, in order, with bounded audio.
    private var writer: LiveVoiceSocketWriter?
    /// Connection ID with a 1 fps live video frame currently queued on the
    /// writer, so slow uplinks drop intermediate 1 fps frames instead of
    /// filling `maxQueuedOther` and tripping `Backlogged` reconnect loops.
    private var videoFrameInFlightConnectionID: UUID?
    /// A turn Conduit asks the server to answer (an opening, a typed turn,
    /// a late tool answer): its item and response.create.
    private struct AskedTurn {
        let texts: [String]
        let onSent: (@MainActor () -> Void)?
        let onFailure: (@MainActor () -> Void)?
    }
    /// The server has a response going (the readiness check's included):
    /// it refuses another response.create until that one is done
    /// (`conversation_already_has_active_response`, issue 2524).
    private var serverResponseActive = false
    /// The turn whose response.create went out, until a response ends or
    /// the server refuses it: if refused for a response already going (one
    /// the server started on the user's speech, say), it waits again. Not
    /// cleared by a response.created, which can be that other response.
    private var unstartedTurn: AskedTurn?
    /// Turns waiting for the server's response to end, oldest first.
    private var heldTurns: [AskedTurn] = []
    /// A server that never says its response ended mustn't hold the
    /// call's turns for good: after this, the first one is tried anyway.
    private let heldTurnLimit: Duration
    private var heldTurnTask: Task<Void, Never>?

    init(
        client: LocalLiveConnecting,
        openSocket: @escaping @MainActor (URLRequest) -> GeminiLiveSocket = { URLSessionGeminiLiveSocket(request: $0) },
        setupTimeout: Duration = .seconds(15),
        readinessTimeout: Duration = LocalLiveProtocol.readinessTimeout,
        readinessAskGrace: Duration = LocalLiveProtocol.readinessAskGrace,
        keepaliveInterval: Duration = LocalLiveProtocol.keepaliveInterval,
        heldTurnLimit: Duration = .seconds(10),
        reconnectDelay: @escaping @MainActor @Sendable (Int) async throws -> Void = { attempt in
            try await Task.sleep(for: .seconds(min(8, 1 << attempt)))
        }
    ) {
        self.client = client
        self.openSocket = openSocket
        self.setupTimeout = setupTimeout
        self.readinessTimeout = readinessTimeout
        self.readinessAskGrace = readinessAskGrace
        self.keepaliveInterval = keepaliveInterval
        self.heldTurnLimit = heldTurnLimit
        self.reconnectDelay = reconnectDelay
    }

    var isReady: Bool { state == .ready }

    func start() {
        guard state == .idle || state == .stopped || isFailed else { return }
        lastSetupClose = nil
        hasConnectedOnce = false
        hasGreeted = false
        answeredMarkers = []
        state = .connecting
        connectTask = Task { [weak self] in await self?.connect(attempt: 0) }
    }

    func stop() {
        closeConnection()
        state = .stopped
    }

    func send(_ message: LiveVoiceClientMessage, onSent: (@MainActor () -> Void)?, onFailure: (@MainActor () -> Void)?) {
        switch message {
        case .toolResponse(let id, let name, let result, let scheduling) where isAgent:
            // The fast model waits for it on the plugin; never the speech server's.
            rememberToolAnswer(id: id, name: name, result: result)
            let frame = LocalLiveProtocol.toolResult(callID: id, result: result, speak: scheduling != .silent)
            guard state == .ready, let text = try? LocalLiveProtocol.encode(frame) else {
                onFailure?()
                return
            }
            enqueue([text], onSent: onSent, onFailure: onFailure)
            return
        case .contextNote(let note) where isAgent:
            guard state == .ready, let text = try? LocalLiveProtocol.encode(LocalLiveProtocol.agentNote(note)) else {
                onFailure?()
                return
            }
            enqueue([text], onSent: onSent, onFailure: onFailure)
            return
        case .contextNote, .toolResponse:
            // Hermes has the chat itself, and the call declares no tools:
            // the speech server's model is only a pipe to Hermes.
            onSent?()
            return
        case .image(let jpeg):
            guard supportsVideo() else {
                // A speech server without vision takes no pictures: questions
                // about the photo go to Hermes with the chat's next turn.
                onSent?()
                return
            }
            guard state == .ready, socket != nil,
                  let text = try? LocalLiveProtocol.encode(LocalLiveProtocol.videoFrame(jpeg: jpeg, pinned: true, source: "photo")) else {
                onFailure?()
                return
            }
            enqueue([text], permitted: videoPermit(), onSent: onSent, onFailure: onFailure)
            return
        case .audio, .audioStreamEnd, .textTurn:
            break
        }
        guard state == .ready, socket != nil else {
            onFailure?()
            return
        }
        if case .audio(let pcm16) = message {
            // Interpolated and encoded on its way out, off the main actor on
            // a network socket; the stream's place moves on here (issue 1959).
            let queued = enqueue(GrokLiveProtocol.audioAppend(inputUpsampler.plan(pcm16)), isAudio: true, onSent: onSent, onFailure: onFailure)
            // Only audio the server gets counts toward the turn's levels.
            if queued, let onTrace, let step = turnTrace.add(pcm16) { onTrace(step) }
            return
        }
        let (frames, wantsResponse) = GrokLiveProtocol.frames(for: message, upsampler: &inputUpsampler)
        var texts = frames.compactMap { try? LocalLiveProtocol.encode($0) }
        guard texts.count == frames.count else {
            onFailure?()
            return
        }
        // A typed turn is answered like a spoken one: the server asks the
        // plugin, which sends it here as the call's next turn.
        if wantsResponse, let create = try? LocalLiveProtocol.encode(GrokLiveProtocol.responseCreate) {
            texts.append(create)
            ask(AskedTurn(texts: texts, onSent: onSent, onFailure: onFailure))
            return
        }
        enqueue(texts, isAudio: message.isAudio, onSent: onSent, onFailure: onFailure)
    }

    // MARK: Asked turns

    /// One response at a time: a turn asked while the server's response
    /// (the readiness check's, a reply, or the last asked turn's) is going
    /// waits for it to end, as the server would refuse it and nothing would
    /// say it again (issue 2524: a call from Hermes' opening, asked as the
    /// call went ready, was never spoken).
    private func ask(_ turn: AskedTurn) {
        guard serverResponseActive || unstartedTurn != nil || !heldTurns.isEmpty else {
            sendAsked(turn)
            return
        }
        heldTurns.append(turn)
        armHeldTurnLimit()
    }

    private func sendAsked(_ turn: AskedTurn) {
        unstartedTurn = turn
        serverResponseActive = true
        enqueue(turn.texts, onSent: turn.onSent, onFailure: { [weak self] in
            // Never reached the server: nothing is going on its account.
            if let self, self.unstartedTurn?.texts == turn.texts {
                self.unstartedTurn = nil
                self.serverResponseActive = false
            }
            turn.onFailure?()
        })
    }

    /// The server's response ended: the next held turn goes.
    private func serverResponseEnded() {
        serverResponseActive = false
        unstartedTurn = nil
        sendNextHeldTurn()
    }

    private func sendNextHeldTurn() {
        guard !serverResponseActive, unstartedTurn == nil, !heldTurns.isEmpty else {
            if heldTurns.isEmpty { cancelHeldTurnLimit() }
            return
        }
        let next = heldTurns.removeFirst()
        sendAsked(next)
        if heldTurns.isEmpty { cancelHeldTurnLimit() } else { armHeldTurnLimit(restart: true) }
    }

    private func armHeldTurnLimit(restart: Bool = false) {
        if heldTurnTask != nil, !restart { return }
        heldTurnTask?.cancel()
        let id = connectionID
        let limit = heldTurnLimit
        heldTurnTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled, let self, self.connectionID == id else { return }
            self.heldTurnTask = nil
            localLiveLogger.notice("The speech server's response didn't end: trying the next turn anyway")
            self.serverResponseEnded()
        }
    }

    private func cancelHeldTurnLimit() {
        heldTurnTask?.cancel()
        heldTurnTask = nil
    }

    /// The connection ended: held turns can't go on it, and fail so their
    /// sender can ask again (the opening, on the next connection).
    private func dropAskedTurns() {
        let held = heldTurns
        heldTurns = []
        unstartedTurn = nil
        serverResponseActive = false
        cancelHeldTurnLimit()
        for turn in held { turn.onFailure?() }
    }

    /// Sends live video on/off state (with optional camera label) to the plugin's Local Live relay.
    func sendLiveVideoState(active: Bool, source: String = "camera", label: String? = nil) {
        guard supportsVideo(), state == .ready, socket != nil,
              let text = try? LocalLiveProtocol.encode(LocalLiveProtocol.videoState(active: active, source: source, label: label)) else { return }
        enqueue([text], permitted: active ? videoPermit() : nil, onSent: nil, onFailure: nil)
    }

    /// Sends microphone mute/unmute state to the plugin's Local Live relay.
    func sendLiveAudioState(muted: Bool) {
        guard state == .ready, socket != nil,
              let text = try? LocalLiveProtocol.encode(LocalLiveProtocol.audioState(muted: muted)) else { return }
        enqueue([text], onSent: nil, onFailure: nil)
    }

    /// Sends a pinned high-resolution snapshot frame to the fast model immediately.
    /// False when the call can't take one now.
    @discardableResult
    func sendPinnedVideoFrame(_ jpeg: Data, source: String = "camera", completed: (@MainActor (Bool) -> Void)? = nil) -> Bool {
        guard supportsVideo(), state == .ready, socket != nil,
              let text = try? LocalLiveProtocol.encode(LocalLiveProtocol.videoFrame(jpeg: jpeg, pinned: true, source: source)) else {
            completed?(false)
            return false
        }
        let permitted = videoPermit()
        var refused = false
        let queued = enqueue([text], permitted: permitted, onSent: { completed?(permitted()) }, onFailure: {
            refused = true
            completed?(false)
        })
        return queued && !refused
    }

    /// The companion note for a pinned picture shares its permission guard.
    func sendAgentNote(_ note: String) {
        guard state == .ready, socket != nil,
              let text = try? LocalLiveProtocol.encode(LocalLiveProtocol.agentNote(note)) else { return }
        enqueue([text], permitted: videoPermit(), onSent: nil, onFailure: nil)
    }

    /// Sends one 1 fps live video JPEG frame to the plugin's Local Live relay.
    /// At most one live video frame is held on the socket writer at a time:
    /// if a slow uplink hasn't finished sending the previous 1 fps frame,
    /// newer frames drop cleanly rather than backlogging the non-audio queue.
    func sendLiveVideoFrame(_ jpeg: Data, source: String = "camera") {
        let id = connectionID
        guard supportsVideo(), state == .ready, socket != nil,
              videoFrameInFlightConnectionID != id,
              let text = try? LocalLiveProtocol.encode(LocalLiveProtocol.videoFrame(jpeg: jpeg, pinned: false, source: source)) else { return }
        videoFrameInFlightConnectionID = id
        enqueue(
            [text], permitted: videoPermit(),
            onSent: { [weak self] in
                if self?.videoFrameInFlightConnectionID == id {
                    self?.videoFrameInFlightConnectionID = nil
                }
            },
            onFailure: { [weak self] in
                if self?.videoFrameInFlightConnectionID == id {
                    self?.videoFrameInFlightConnectionID = nil
                }
            }
        )
    }

    /// The user stopped the reply: the server stops it, and one that shuts
    /// its microphone while its reply plays opens it again, which it can't
    /// tell from the audio that follows (#1325). It goes out on the
    /// connection's writer, ahead of the microphone audio after the tap.
    func cancelResponse() {
        guard state == .ready, let text = try? LocalLiveProtocol.encode(LocalLiveProtocol.responseCancel) else { return }
        enqueue([text], onSent: nil, onFailure: nil)
    }

    // MARK: Turns

    /// Part of the reply to the plugin's turn `turnID`.
    func sendTurnDelta(_ turnID: String, text: String) {
        guard openTurns.contains(turnID) else { return }
        let frames = LocalLiveProtocol.deltaChunks(text).compactMap {
            try? LocalLiveProtocol.encode(LocalLiveProtocol.turnDelta(turnID: turnID, text: $0))
        }
        enqueue(frames, onSent: nil, onFailure: nil)
    }

    /// The reply to `turnID` is complete.
    func sendTurnDone(_ turnID: String) {
        guard openTurns.remove(turnID) != nil,
              let frame = try? LocalLiveProtocol.encode(LocalLiveProtocol.turnDone(turnID: turnID)) else { return }
        enqueue([frame], onSent: nil, onFailure: nil)
    }

    private func rememberToolAnswer(id: String, name: String, result: [String: String]) {
        if toolAnswers[id] == nil { toolAnswerOrder.append(id) }
        toolAnswers[id] = (name, result)
        while toolAnswerOrder.count > 16 {
            let dropped = toolAnswerOrder.removeFirst()
            toolAnswers.removeValue(forKey: dropped)
            localLiveLogger.notice("Dropped the kept answer for tool call \(dropped, privacy: .public)")
        }
    }

    /// A tool answer the fast model stopped waiting for: said the way a
    /// typed turn is, so the model reports it.
    private func sayLateAnswer(_ callID: String) {
        guard let answer = toolAnswers.removeValue(forKey: callID) else {
            localLiveLogger.notice("No answer kept for late tool call \(callID, privacy: .public)")
            return
        }
        toolAnswerOrder.removeAll { $0 == callID }
        let text = LocalLiveProtocol.lateResultText(name: answer.name, result: answer.result)
        send(.textTurn(text), onSent: nil, onFailure: nil)
    }

    /// False when nothing went to the writer: no socket, or audio dropped
    /// behind a full queue.
    @discardableResult
    private func enqueue(_ texts: [String], isAudio: Bool = false, permitted: (@MainActor () -> Bool)? = nil, onSent: (@MainActor () -> Void)?, onFailure: (@MainActor () -> Void)?) -> Bool {
        guard !texts.isEmpty else {
            onSent?()
            return false
        }
        return enqueue(.texts(texts), isAudio: isAudio, permitted: permitted, onSent: onSent, onFailure: onFailure)
    }

    @discardableResult
    private func enqueue(_ payload: LiveVoiceSocketWriter.Payload, isAudio: Bool, permitted: (@MainActor () -> Bool)? = nil, onSent: (@MainActor () -> Void)?, onFailure: (@MainActor () -> Void)?) -> Bool {
        guard let socket else {
            onFailure?()
            return false
        }
        let id = connectionID
        let writer: LiveVoiceSocketWriter
        if let current = self.writer, current.socket === socket {
            writer = current
        } else {
            writer = LiveVoiceSocketWriter(socket: socket)
            self.writer = writer
        }
        let queued = writer.enqueue(payload, isAudio: isAudio, permitted: permitted) { [weak self] error in
            guard let error else {
                onSent?()
                return
            }
            onFailure?()
            // A closed writer's frames belong to a connection already gone.
            if !(error is CancellationError) { self?.connectionFailed(id, error: error) }
        }
        if !queued {
            if isAudio, !tracedAudioDrop {
                tracedAudioDrop = true
                onTrace?("Microphone audio dropped: the connection fell behind")
            }
            onFailure?()
        }
        return queued
    }

    // MARK: Connection

    private var isFailed: Bool {
        if case .failed = state { return true }
        return false
    }

    private func fail(_ message: String) {
        closeConnection()
        state = .failed(message)
    }

    private func closeConnection() {
        connectTask?.cancel()
        connectTask = nil
        awaitingSetup = nil
        readinessCheck = nil
        readinessResponseOpen = false
        readinessAskGraceTask?.cancel()
        readinessAskGraceTask = nil
        setupTimeoutTask?.cancel()
        setupTimeoutTask = nil
        keepaliveTask?.cancel()
        keepaliveTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        socket?.close()
        socket = nil
        connectionID = UUID()
        inputUpsampler.reset()
        dropTurns()
        dropAskedTurns()
    }

    private func dropTurns() {
        guard !openTurns.isEmpty else { return }
        openTurns = []
        onTurnsDropped?()
    }

    private func connect(attempt: Int) async {
        let request: URLRequest
        do {
            await prepareVideoConnection?()
            guard !Task.isCancelled, state != .stopped, !isFailed else { return }
            request = try await client.socketRequest()
        } catch {
            guard !Task.isCancelled, state != .stopped, !isFailed else { return }
            await retry(after: attempt, error: error)
            return
        }
        guard !Task.isCancelled, state != .stopped, !isFailed else { return }
        let socket = openSocket(request)
        let agent = agentSetup?()
        do {
            // Before the session.update: a speech server whose own model
            // answers (voice.speech_server.own_model) gets the instructions
            // and tools on it. And before the readiness check, so the
            // plugin answers every utterance after it with the fast model.
            if let agent { try await socket.send(try LocalLiveProtocol.encode(LocalLiveProtocol.agentConfigure(agent))) }
            try await socket.send(try LocalLiveProtocol.encode(LocalLiveProtocol.sessionUpdate))
        } catch {
            // A refused WebSocket upgrade surfaces here, on the first send.
            let close = await socket.serverClose(within: .milliseconds(400))
            socket.close()
            guard !Task.isCancelled, state != .stopped, !isFailed else { return }
            if let close, GrokLiveSession.isRefusal(close) {
                fail(Self.refusalMessage(close))
                return
            }
            if let close { lastSetupClose = close }
            await retry(after: attempt, error: error)
            return
        }
        guard !Task.isCancelled, state != .stopped, !isFailed else {
            socket.close()
            return
        }
        let id = UUID()
        receiveTask?.cancel()
        self.socket?.close()
        self.socket = socket
        connectionID = id
        isAgent = agent != nil
        awaitingSetup = (id, attempt)
        readinessCheck = nil
        readinessResponseOpen = false
        dropAskedTurns()
        responseHadTranscript = false
        turnTrace.reset()
        tracedAudioDrop = false
        receiveTask = Task { [weak self] in await self?.receiveLoop(socket, id: id) }
        // A server that neither confirms the session nor closes would leave
        // the call connecting forever.
        let timeout = setupTimeout
        setupTimeoutTask?.cancel()
        setupTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled, let self, self.awaitingSetup?.id == id else { return }
            localLiveLogger.error("Local Live session setup timed out")
            self.connectionFailed(id, error: URLError(.timedOut))
        }
        startKeepalive(on: id)
    }

    private func startKeepalive(on id: UUID) {
        keepaliveTask?.cancel()
        let interval = keepaliveInterval
        keepaliveTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self, id == self.connectionID,
                      let ping = try? LocalLiveProtocol.encode(LocalLiveProtocol.keepalive) else { return }
                self.enqueue([ping], onSent: nil, onFailure: nil)
            }
        }
    }

    private func receiveLoop(_ socket: GeminiLiveSocket, id: UUID) async {
        while !Task.isCancelled {
            let inbound: LocalLiveProtocol.Inbound
            do {
                // Read off the main actor on a network socket (issue 1959).
                inbound = try await socket.receive(decoding: { LocalLiveProtocol.Inbound($0) })
            } catch {
                let beforeSetup = awaitingSetup?.id == id
                let close = await socket.serverClose(within: beforeSetup ? .milliseconds(400) : .milliseconds(100))
                connectionFailed(id, error: error, serverClose: close)
                return
            }
            guard id == connectionID else { return }
            switch inbound {
            case .agent(let frame):
                switch frame {
                case .toolCall(let call):
                    onEvent?(.toolCall([call]))
                case .late(let callID):
                    sayLateAnswer(callID)
                }
            case .turn(let turn):
                handle(turn, connection: id)
            case .server(let stopsPlayback, let frames):
                readinessResponseEnding = false
                // Stopped first, so no audio already queued plays on; the
                // check's own response is said by no one.
                if !readinessResponseOpen, stopsPlayback {
                    onEvent?(.interrupted)
                }
                for frame in frames {
                    // A frame can end this connection.
                    guard id == connectionID else { return }
                    handle(frame, connection: id)
                }
            }
        }
    }

    private func handle(_ frame: LocalLiveProtocol.TurnFrame, connection id: UUID) {
        switch frame {
        case .turn(let turnID, let text):
            openTurns.insert(turnID)
            if let check = readinessCheck, check.id == id {
                // The check's ask (or, before it, nothing the call said):
                // answered with nothing, so the server says nothing, or
                // with the greeting, which the call then plays as a reply.
                let isCheck = text.trimmingCharacters(in: .whitespacesAndNewlines) == check.marker
                if isCheck, !hasGreeted, let greeting = greeting?()?.trimmingCharacters(in: .whitespacesAndNewlines), !greeting.isEmpty {
                    hasGreeted = true
                    readinessResponseOpen = false
                    sendTurnDelta(turnID, text: greeting)
                }
                sendTurnDone(turnID)
                if isCheck { becomeReady() }
                return
            }
            if answeredMarkers.contains(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                sendTurnDone(turnID)
                return
            }
            // The server asks for a new reply only once the check's response
            // is over: what follows is the call's own.
            readinessResponseOpen = false
            onTurn?(turnID, text)
        case .cancel(let turnID):
            guard openTurns.remove(turnID) != nil else { return }
            onTurnCancel?(turnID)
        }
    }

    private func handle(_ frame: GrokLiveProtocol.ServerFrame, connection id: UUID) {
        switch frame {
        case .sessionUpdated:
            guard awaitingSetup?.id == id else { return }
            awaitingSetup = nil
            setupTimeoutTask?.cancel()
            setupTimeoutTask = nil
            lastSetupClose = nil
            startReadinessCheck(on: id)
        case .error(let message):
            // Before the session is set up, the server refused it: a retry
            // would send the same.
            if awaitingSetup?.id == id {
                localLiveLogger.error("The speech server refused the session setup")
                fail(message.isEmpty
                    ? AppLocalization.string("Your speech server refused the call.")
                    : AppLocalization.string("Your speech server refused the call: \(GrokLiveSession.clipped(message))"))
                return
            }
            // A server that can't take the readiness check can't say it's
            // ready: the call goes ready as it did before the check.
            if readinessCheck?.id == id {
                localLiveLogger.notice("The speech server refused the readiness check")
                readinessResponseOpen = false
                serverResponseActive = false
                becomeReady()
                return
            }
            // A refused response.create or similar: the call goes on.
            localLiveLogger.notice("Local Live error event: \(message, privacy: .private)")
            guard let refused = unstartedTurn else { return }
            unstartedTurn = nil
            if Self.isActiveResponseRefusal(message), let create = refused.texts.last {
                // A response the session didn't know of is going: the turn
                // waits for it, first in line. The server took its item;
                // only the response.create goes again, so the conversation
                // never holds the words twice.
                heldTurns.insert(AskedTurn(texts: [create], onSent: nil, onFailure: refused.onFailure), at: 0)
                serverResponseActive = true
                armHeldTurnLimit()
            } else {
                // Refused for itself: nothing is going on its account.
                serverResponseEnded()
            }
        case .turnDetection(let summary):
            onTrace?("Turn detection: \(summary)")
        case .speechStarted:
            if let onTrace { onTrace(turnTrace.speechStarted()) }
        case .speechStopped:
            if let onTrace { onTrace(turnTrace.speechStopped()) }
        case .responseStarted:
            serverResponseActive = true
            if readinessResponseOpen {
                // Once the check is answered, a response after its own is the
                // call's: it plays though the server never ended the check's
                // (notifier issue 2085).
                guard readinessCheck == nil, readinessResponseStarted else {
                    // It may be the check's own, whose ask can take a cold
                    // server longer than the grace: the full timeout holds.
                    readinessAskGraceTask?.cancel()
                    readinessAskGraceTask = nil
                    readinessResponseStarted = true
                    return
                }
                readinessResponseOpen = false
            }
            onTrace?("Reply started")
            responseHadTranscript = false
        case .responseDone:
            if readinessResponseOpen, readinessCheck?.id == id {
                // Not the check's, if its ask is still coming: one the server
                // started by itself (a line of its own as the call connects).
                readinessResponseStarted = false
                awaitReadinessAsk(on: id)
                return
            }
            // Its end lets the next asked turn go, whoever's response it was.
            defer { if id == connectionID { serverResponseEnded() } }
            guard readinessResponseOpen else { return }
            readinessResponseOpen = false
            readinessResponseEnding = true
        case .acceptedFunctions:
            break
        case .outputTranscriptDone(let text):
            if readinessResponseOpen { return }
            if !responseHadTranscript { onEvent?(.outputTranscription(text)) }
        case .inputTranscriptSnapshot(_, let text, let stage):
            // The server sends each utterance's transcript once, when it is
            // done; a draft one marks in progress is replaced by it.
            guard stage != .draft else { return }
            onEvent?(.inputTranscription(text))
        case .event(let event):
            if readinessResponseEnding, case .turnComplete = event { return }
            if readinessResponseOpen {
                // The check's reply (said by no one) and its end aren't the call's.
                switch event {
                case .audio, .outputTranscription, .turnComplete: return
                default: break
                }
            }
            if case .outputTranscription = event { responseHadTranscript = true }
            onEvent?(event)
        }
    }

    // MARK: Readiness

    private func startReadinessCheck(on id: UUID) {
        let marker = LocalLiveProtocol.readinessMarker()
        guard let frame = try? LocalLiveProtocol.encode(LocalLiveProtocol.readinessCheck(marker)) else {
            becomeReady()
            return
        }
        readinessCheck = (id, marker)
        // The check is a response of its own: an asked turn waits for it.
        serverResponseActive = true
        // However late its ask comes, even after an error let the call go
        // ready, it never reaches Hermes.
        answeredMarkers.insert(marker)
        readinessResponseOpen = true
        readinessResponseStarted = false
        readinessAskGraceTask?.cancel()
        readinessAskGraceTask = nil
        enqueue([frame], onSent: nil, onFailure: nil)
        let timeout = readinessTimeout
        setupTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled, let self, self.readinessCheck?.id == id else { return }
            localLiveLogger.error("Local Live readiness check timed out")
            self.fail(LocalLiveProtocol.readinessTimedOutReason)
        }
    }

    /// A response ended before the check's ask reached this call. No ask
    /// soon after means the check itself was answered without Hermes: the
    /// server's model address isn't this profile's plugin.
    private func awaitReadinessAsk(on id: UUID) {
        guard readinessAskGraceTask == nil else { return }
        let grace = readinessAskGrace
        readinessAskGraceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: grace)
            guard !Task.isCancelled, let self, self.readinessCheck?.id == id else { return }
            localLiveLogger.error("The speech server answered the readiness check without asking Hermes")
            self.fail(LocalLiveProtocol.answeredWithoutHermesReason)
        }
    }

    private func becomeReady() {
        readinessCheck = nil
        readinessAskGraceTask?.cancel()
        readinessAskGraceTask = nil
        setupTimeoutTask?.cancel()
        setupTimeoutTask = nil
        if readinessResponseOpen {
            // The check's response ends right after its empty answer; a
            // server that never says so mustn't hide the call's own replies.
            let id = connectionID
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard let self, self.connectionID == id else { return }
                self.readinessResponseOpen = false
            }
        }
        let replaced = hasConnectedOnce
        hasConnectedOnce = true
        if replaced {
            connectionGeneration += 1
            onConnectionReplaced?()
        }
        state = .ready
    }

    private func connectionFailed(_ id: UUID, error: Error, serverClose: GeminiLiveServerClose? = nil) {
        guard id == connectionID, state != .stopped, !isFailed else { return }
        // Never the error's description: it can carry the connection URL,
        // whose ticket is a credential.
        let nsError = error as NSError
        localLiveLogger.error("Local Live connection lost: domain=\(nsError.domain, privacy: .public) code=\(nsError.code, privacy: .public) closeCode=\(serverClose?.code ?? 0, privacy: .public)")
        let pendingSetup = awaitingSetup?.id == id ? awaitingSetup : nil
        socket?.close()
        socket = nil
        receiveTask?.cancel()
        receiveTask = nil
        awaitingSetup = nil
        readinessCheck = nil
        readinessResponseOpen = false
        readinessAskGraceTask?.cancel()
        readinessAskGraceTask = nil
        setupTimeoutTask?.cancel()
        setupTimeoutTask = nil
        keepaliveTask?.cancel()
        keepaliveTask = nil
        connectionID = UUID()
        inputUpsampler.reset()
        dropTurns()
        dropAskedTurns()
        if let serverClose, GrokLiveSession.isRefusal(serverClose) {
            fail(Self.refusalMessage(serverClose))
            return
        }
        connectTask?.cancel()
        guard let pendingSetup else {
            // A running call dropped: connect again.
            state = .reconnecting
            connectTask = Task { [weak self] in await self?.connect(attempt: 0) }
            return
        }
        if let serverClose { lastSetupClose = serverClose }
        connectTask = Task { [weak self] in await self?.retry(after: pendingSetup.attempt, error: error) }
    }

    private func retry(after attempt: Int, error: Error) async {
        guard attempt < Self.maximumReconnectAttempts else {
            if let close = lastSetupClose {
                fail(AppLocalization.string("Couldn't connect to your speech server: \(close.summary)"))
            } else if let reason = (error as? LocalizedError)?.errorDescription, !(error is URLError) {
                // The dashboard's own reason (signed out, no ticket…).
                fail(reason)
            } else {
                fail(AppLocalization.string("Couldn't connect to your speech server."))
            }
            return
        }
        if state != .connecting { state = .reconnecting }
        do {
            try await reconnectDelay(attempt)
        } catch {
            return
        }
        guard !Task.isCancelled, state != .stopped, !isFailed else { return }
        await connect(attempt: attempt + 1)
    }

    /// The server refused a response.create because another response is
    /// going (speech-to-speech's `conversation_already_has_active_response`,
    /// OpenAI's "already has an active response").
    nonisolated static func isActiveResponseRefusal(_ message: String) -> Bool {
        let lowered = message.lowercased()
        return lowered.contains("active_response") || lowered.contains("active response")
    }

    nonisolated static func refusalMessage(_ close: GeminiLiveServerClose) -> String {
        if close.isHTTPStatus, close.code == 404 {
            return LocalLiveProtocol.pluginMissingReason
        }
        return AppLocalization.string("Your speech server refused the call: \(close.summary)")
    }
}
