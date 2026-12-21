//
//  GeminiLiveSession.swift
//  Conduit
//
//  One logical Gemini Live conversation over one or more WebSockets. Every
//  connection gets a fresh single-use token from Hermes. A GoAway or a lost
//  socket reconnects with the latest session-resumption handle, so the
//  conversation (and its context-window compression) carries over. On a
//  GoAway the old connection keeps carrying the conversation, both ways,
//  until the new one is set up: the handoff is not heard as a dropout.
//

import Foundation
import OSLog

private let geminiLiveLogger = Logger(subsystem: "com.milim.relay", category: "GeminiLive")

// MARK: - Transport

/// How the server ended a WebSocket: its close code and reason text, or
/// the HTTP status when it refused the WebSocket upgrade itself.
struct GeminiLiveServerClose: Equatable {
    let code: Int
    let reason: String
    var isHTTPStatus = false

    /// Codes that mean Google rejected what was sent (the setup, token or
    /// model), which a retry won't change: unsupported or invalid data,
    /// a policy violation, and the application-defined 4xxx range, or an
    /// upgrade refused as bad, unauthorized, forbidden or not found. An
    /// exhausted quota is final too: every retry would only spend more of
    /// it. Going away, abnormal, internal-error, a bare rate limit (429)
    /// and 5xx stay retryable, and so does Qwen's idle close.
    var isRefusal: Bool {
        if isQuotaExhausted { return true }
        if isIdleTimeout { return false }
        if isHTTPStatus { return [400, 401, 403, 404].contains(code) }
        return [1003, 1007, 1008].contains(code) || (4000...4999).contains(code)
    }

    /// Google's wording for a spent quota ("You exceeded your current
    /// quota…", RESOURCE_EXHAUSTED), not any reason that mentions a quota.
    var isQuotaExhausted: Bool {
        let text = reason.lowercased().replacingOccurrences(of: "_", with: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return text.contains("exceeded your current quota") || text.contains("resource exhausted")
            // gRPC's RESOURCE_EXHAUSTED text.
            || text.contains("resource has been exhausted")
    }

    /// Qwen's close of a session that went 300 s without activity (1007
    /// with `response_idle_timeout`, issue 4307): a new session fixes it.
    /// Only with 1007, so another close that happens to use those words
    /// keeps its own meaning.
    var isIdleTimeout: Bool {
        guard code == 1007, !isHTTPStatus else { return false }
        let text = reason.lowercased()
        return text.contains("response_idle_timeout") || text.contains("no response was generated")
    }

    /// Google no longer has the session a resumption handle named.
    var isResumptionLost: Bool {
        let text = reason.lowercased()
        return ["session not found", "session expired", "session has expired", "expired session"].contains { text.contains($0) }
    }

    /// What the user is shown: the first line of Google's reason (capped),
    /// or the code when there is none.
    var summary: String {
        var text = reason.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        // Google appends "For more information on this error, head to: <url>";
        // a link can't be followed from the sheet and would be cut mid-URL.
        if let pointer = text.range(of: "For more information on this error", options: .caseInsensitive) {
            text = String(text[..<pointer.lowerBound])
        }
        text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else {
            if isHTTPStatus { return "HTTP \(code)" }
            return AppLocalization.string("close code \(String(code))")
        }
        guard text.count > 300 else { return text }
        let capped = text.prefix(300)
        // A space too early would drop most of the reason: cut hard instead.
        var cut = capped.lastIndex(of: " ") ?? capped.endIndex
        if capped.distance(from: capped.startIndex, to: cut) < 200 { cut = capped.endIndex }
        return String(capped[..<cut]) + "…"
    }
}

@MainActor
protocol GeminiLiveSocket: AnyObject {
    func send(_ text: String) async throws
    /// The next frame's payload (text frames as UTF-8). Throws when the
    /// socket closes.
    func receive() async throws -> Data
    func close()
    /// How the server closed the socket, waiting up to `timeout` for the
    /// close frame to be reported (it can land after `receive()` throws).
    /// Nil when the connection simply dropped.
    func serverClose(within timeout: Duration) async -> GeminiLiveServerClose?
    /// Sends one microphone chunk, `encode` turning it into the frame's
    /// text. A network socket encodes off the main actor (issue 1959);
    /// by default it is encoded here and sent as any text.
    func sendAudio(_ pcm16: Data, encode: @escaping @Sendable (Data) throws -> String) async throws
    /// The next frame, as `decode` reads it. A network socket decodes off
    /// the main actor (issue 1959); by default `receive()`'s payload is
    /// decoded here.
    func receive<T: Sendable>(decoding decode: @escaping @Sendable (Data) -> T) async throws -> T
}

extension GeminiLiveSocket {
    func serverClose(within timeout: Duration) async -> GeminiLiveServerClose? { nil }

    func sendAudio(_ pcm16: Data, encode: @escaping @Sendable (Data) throws -> String) async throws {
        try await send(try encode(pcm16))
    }

    func receive<T: Sendable>(decoding decode: @escaping @Sendable (Data) -> T) async throws -> T {
        decode(try await receive())
    }
}

/// URLSession reports a server's close frame through its delegate, and
/// not necessarily before a pending `receive()` fails, so it is recorded
/// here rather than read from the task.
private final class GeminiLiveSocketDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: GeminiLiveServerClose?
    private var refusedRedirect: Int?

    var serverClose: GeminiLiveServerClose? {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    /// The 3xx of a redirect this socket refused to follow.
    var redirectStatus: Int? {
        lock.lock()
        defer { lock.unlock() }
        return refusedRedirect
    }

    /// Never followed: a redirect would carry the upgrade's headers (the
    /// relay's dashboard credentials) to wherever it points.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        lock.lock()
        refusedRedirect = response.statusCode
        lock.unlock()
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        let text = reason.flatMap { String(data: $0, encoding: .utf8) }?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        lock.lock()
        recorded = GeminiLiveServerClose(code: closeCode.rawValue, reason: text)
        lock.unlock()
    }
}

@MainActor
final class URLSessionGeminiLiveSocket: GeminiLiveSocket {
    private let task: URLSessionWebSocketTask
    private let session: URLSession
    private let delegate = GeminiLiveSocketDelegate()

    convenience init(url: URL) {
        self.init(request: URLRequest(url: url))
    }

    /// `request` carries any headers the upgrade needs (Cloudflare Access
    /// in front of the Hermes dashboard and, for a native sign-in, its
    /// bearer, for Grok Live's relay). Nothing else is added: the session
    /// keeps no cookies and follows no redirect, whether the socket goes to
    /// the relay or to Google.
    init(request: URLRequest) {
        // A session of its own, so its delegate hears this socket's close.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        task = session.webSocketTask(with: request)
        // Model audio frames are larger than URLSession's 1 MB default.
        task.maximumMessageSize = 16 * 1024 * 1024
        task.resume()
    }

    deinit {
        // A socket dropped without close() must not keep its session.
        session.invalidateAndCancel()
    }

    func send(_ text: String) async throws {
        try await task.send(.string(text))
    }

    func receive() async throws -> Data {
        Self.payload(try await task.receive())
    }

    func sendAudio(_ pcm16: Data, encode: @escaping @Sendable (Data) throws -> String) async throws {
        let text = try await LiveVoiceWireCoding.throwingOffMainActor { try encode(pcm16) }
        try await task.send(.string(text))
    }

    func receive<T: Sendable>(decoding decode: @escaping @Sendable (Data) -> T) async throws -> T {
        let message = try await task.receive()
        return await LiveVoiceWireCoding.offMainActor { decode(Self.payload(message)) }
    }

    /// Text frames as UTF-8.
    private nonisolated static func payload(_ message: URLSessionWebSocketTask.Message) -> Data {
        switch message {
        case .string(let text): return Data(text.utf8)
        case .data(let data): return data
        @unknown default: return Data()
        }
    }

    func close() {
        task.cancel(with: .normalClosure, reason: nil)
        // The session retains its delegate until invalidated; finishing
        // (rather than cancelling) lets the normal-closure frame go out.
        session.finishTasksAndInvalidate()
    }

    func serverClose(within timeout: Duration) async -> GeminiLiveServerClose? {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !Task.isCancelled {
            if let recorded = delegate.serverClose { return recorded }
            if task.closeCode != .invalid {
                let text = task.closeReason.flatMap { String(data: $0, encoding: .utf8) }?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return GeminiLiveServerClose(code: task.closeCode.rawValue, reason: text)
            }
            // No close frame, but the upgrade itself was refused.
            if let redirect = delegate.redirectStatus {
                return GeminiLiveServerClose(code: redirect, reason: "", isHTTPStatus: true)
            }
            if let http = task.response as? HTTPURLResponse, http.statusCode != 101 {
                return GeminiLiveServerClose(code: http.statusCode, reason: "", isHTTPStatus: true)
            }
            guard ContinuousClock.now < deadline else { return nil }
            do {
                try await Task.sleep(for: .milliseconds(50))
            } catch {
                return nil
            }
        }
        return nil
    }
}

// MARK: - Session

@MainActor
final class GeminiLiveSession {
    enum State: Equatable {
        case idle
        case connecting
        case ready
        /// Switching to a new connection after the old one dropped. A GoAway
        /// handoff stays `ready`: the old connection serves until the new
        /// one takes over.
        case reconnecting
        case failed(String)
        case stopped
    }

    /// Retries after a connection attempt fails, for the first connect and
    /// every reconnect alike (so at most 1 + 3 attempts in a row, plus the
    /// one fresh start a lost session gets).
    static let maximumReconnectAttempts = 3

    private(set) var state: State = .idle {
        didSet { if state != oldValue { onStateChange?(state) } }
    }
    /// Latest resumable handle from the server; nil until the first update.
    private(set) var resumptionHandle: String?

    var onEvent: (@MainActor (GeminiLiveProtocol.ServerEvent) -> Void)?
    var onStateChange: (@MainActor (State) -> Void)?
    /// A new connection took over. Function calls opened on the previous
    /// connection can no longer be answered on this one.
    var onConnectionReplaced: (@MainActor () -> Void)?
    /// Privacy-safe steps for the call's trace. Only Qwen's socket reports
    /// them (its server's turn detection, #1418); Gemini sends no such events.
    var onTrace: (@MainActor (String) -> Void)?
    /// The connection that already traced dropping microphone audio.
    private var tracedAudioDrop: UUID?
    /// Counts connections that took over: a function call made under one
    /// value can't be answered once it changes.
    private(set) var connectionGeneration = 0
    /// Google refused to resume the conversation ("session not found or
    /// expired") and a fresh session took over: it knows nothing said so
    /// far. The cause is `.froze` when the old connection kept serving
    /// (a GoAway handoff), so the user heard no break, and `.broke` when
    /// they heard it drop. Only when this is set does a refused resumption
    /// start fresh; otherwise it fails the session as before. A stalled
    /// thinking session (`.thinkingStalled`) also starts fresh only then.
    /// Called just before `.ready` is (re-)announced.
    var onFreshSession: (@MainActor (_ cause: WatchRejoin.Cause) -> Void)?
    /// The connection being set up replaces a session Google wouldn't
    /// resume, or one whose thinking stalled; reported through
    /// `onFreshSession` once it is ready. nil: no fresh start pending.
    private var startingFresh: WatchRejoin.Cause?

    private let tokens: GeminiLiveTokenProviding
    private let openSocket: @MainActor (URLRequest) -> GeminiLiveSocket
    private let systemInstruction: String
    private let functions: [GeminiLiveProtocol.FunctionDeclaration]
    /// Whether this session's lookups use Google Search at all (the user may
    /// have chosen the Hermes host's search, or none).
    private let usesGoogleSearch: Bool
    /// The prebuilt voice Gemini speaks with; nil is Gemini's default.
    private let voice: String?
    /// Gemini 4 Live's thinking level; nil is its fast mode. Qwen has none.
    private let thinking: GeminiLiveProtocol.ThinkingLevel?
    /// Whether the current connection runs with a thinking level: its tool
    /// answers go without scheduling, and its turn ends on IDLE.
    private(set) var thinkingConnection = false
    /// Thinking: the model is still working (IN_PROGRESS), and a
    /// turnComplete that came meanwhile was reported as `.replyPaused`.
    private var modelWorking = false
    private var pausedReply = false
    /// Whether the connection being set up asked for thinking.
    private var setupThinks = false
    /// Thinking stalled on this call (or on its model within the last
    /// day): every connection from now on runs in fast mode.
    private var thinkingStalled = false
    /// Thinking: fillers in the current IN_PROGRESS stretch, and whether
    /// the stretch called a function. Fillers without one mean it stalled.
    private var stretchFillers = 0
    private var stretchCalledFunction = false
    /// The model the current connection runs, for the stall memory.
    private var connectedModel = GeminiLiveProtocol.model
    private let thinkingStalls: GeminiLiveThinkingStall.Memory
    /// MainActor like the session: a nonisolated delay would hop to the
    /// cooperative pool and back on every retry, which tests' fixed
    /// `Task.yield` settles cannot always cover on a loaded runner.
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
    /// Sends the current socket's frames in order, with bounded audio.
    private var writer: LiveVoiceSocketWriter?
    /// Identity of the connection whose frames are current. Frames from any
    /// other connection are ignored.
    private var connectionID = UUID()
    private var receiveTask: Task<Void, Never>?
    /// A GoAway handoff is under way: the current connection keeps serving
    /// while the next one fetches its token and sets up.
    private var isHandingOff = false
    /// The connection taking over in a GoAway handoff, until its
    /// setupComplete makes it the current one.
    private var handoffSocket: GeminiLiveSocket?
    private var handoffID: UUID?
    private var handoffReceiveTask: Task<Void, Never>?
    private var connectTask: Task<Void, Never>?
    private var hasConnectedOnce = false
    private(set) var transcribesWholeUtterances = false
    /// Whether the connected model takes a still photo: every one but the
    /// Bailian Token Plan's voice-only qwen-audio.
    private(set) var takesPhotos = true
    /// The connection still waiting for setupComplete, and which attempt it
    /// is. A socket that closes before setup is a failed attempt, not a
    /// lost connection, so it counts toward the retry limit.
    private var awaitingSetup: (id: UUID, attempt: Int)?
    /// The last close Google sent before setup, named if retries run out.
    private var lastSetupClose: GeminiLiveServerClose?
    /// Whether setup asks for Google Search. Search is metered on its own,
    /// so once Google refuses a setup for quota the session carries on
    /// without it rather than failing.
    private var googleSearch = true

    init(
        tokens: GeminiLiveTokenProviding,
        systemInstruction: String,
        functions: [GeminiLiveProtocol.FunctionDeclaration],
        googleSearch: Bool = true,
        voice: String? = nil,
        thinking: GeminiLiveProtocol.ThinkingLevel? = nil,
        thinkingStalls: GeminiLiveThinkingStall.Memory = .shared,
        openSocket: @escaping @MainActor (URLRequest) -> GeminiLiveSocket = { URLSessionGeminiLiveSocket(request: $0) },
        reconnectDelay: @escaping @MainActor @Sendable (Int) async throws -> Void = { attempt in
            try await Task.sleep(for: .seconds(min(8, 1 << attempt)))
        }
    ) {
        self.tokens = tokens
        self.systemInstruction = systemInstruction
        self.functions = functions
        self.usesGoogleSearch = googleSearch
        self.googleSearch = googleSearch
        self.voice = voice
        self.thinking = thinking
        self.thinkingStalls = thinkingStalls
        self.openSocket = openSocket
        self.reconnectDelay = reconnectDelay
    }

    var isReady: Bool { state == .ready }

    func start() {
        guard state == .idle || state == .stopped || isFailed else { return }
        resumptionHandle = nil
        startingFresh = nil
        lastSetupClose = nil
        googleSearch = usesGoogleSearch
        hasConnectedOnce = false
        state = .connecting
        connectTask = Task { [weak self] in await self?.connect(attempt: 0) }
    }

    func stop() {
        connectTask?.cancel()
        connectTask = nil
        closeAllConnections()
        state = .stopped
    }

    /// Ends the session with `message`: every connection (live, retiring
    /// or still in setup) is closed and nothing from them is heard again.
    private func fail(_ message: String) {
        closeAllConnections()
        state = .failed(message)
    }

    private func closeAllConnections() {
        connectTask?.cancel()
        awaitingSetup = nil
        receiveTask?.cancel()
        receiveTask = nil
        socket?.close()
        socket = nil
        dropHandoff()
        connectionID = UUID()
    }

    /// Abandons the connection a GoAway handoff was setting up.
    private func dropHandoff() {
        isHandingOff = false
        handoffReceiveTask?.cancel()
        handoffReceiveTask = nil
        handoffSocket?.close()
        handoffSocket = nil
        handoffID = nil
    }

    func send(_ message: LiveVoiceClientMessage, onSent: (@MainActor () -> Void)?, onFailure: (@MainActor () -> Void)?) {
        send(message, permitted: nil, onSent: onSent, onFailure: onFailure)
    }

    func sendPrivate(_ message: LiveVoiceClientMessage, permitted: @escaping @MainActor () -> Bool, onFailure: (@MainActor () -> Void)?) {
        send(message, permitted: permitted, onSent: nil, onFailure: onFailure)
    }

    private func send(_ message: LiveVoiceClientMessage, permitted: (@MainActor () -> Bool)?,
                      onSent: (@MainActor () -> Void)?, onFailure: (@MainActor () -> Void)?) {
        guard state == .ready, let socket else {
            onFailure?()
            return
        }
        // Microphone audio is encoded on its way out, off the main actor
        // on a network socket (issue 1959).
        let payload: LiveVoiceSocketWriter.Payload
        if case .audio(let pcm16) = message {
            payload = .audio(pcm16, encode: { try GeminiLiveProtocol.encode(GeminiLiveProtocol.audioMessage(pcm16: $0)) })
        } else if let text = try? GeminiLiveProtocol.encode(GeminiLiveProtocol.message(for: withoutSchedulingIfThinking(message))) {
            payload = .texts([text])
        } else {
            onFailure?()
            return
        }
        let id = connectionID
        let queued = socketWriter(for: socket).enqueue(payload, isAudio: message.isAudio, permitted: permitted) { [weak self] error in
            guard let error else {
                onSent?()
                return
            }
            onFailure?()
            // A closed writer's frames belong to a connection already gone.
            if !(error is CancellationError) { self?.connectionFailed(id, error: error) }
        }
        if !queued {
            if message.isAudio, let onTrace, tracedAudioDrop != id {
                tracedAudioDrop = id
                onTrace("Microphone audio dropped: the connection fell behind")
            }
            onFailure?()
        }
    }

    private func socketWriter(for socket: GeminiLiveSocket) -> LiveVoiceSocketWriter {
        if let writer, writer.socket === socket { return writer }
        let writer = LiveVoiceSocketWriter(socket: socket)
        self.writer = writer
        return writer
    }

    // MARK: Connection

    private var isFailed: Bool {
        if case .failed = state { return true }
        return false
    }

    private func connect(attempt: Int) async {
        let token: GeminiLiveToken
        do {
            token = try await tokens.freshToken()
        } catch {
            guard !Task.isCancelled, state != .stopped else { return }
            // A missing plugin or key will not fix itself on retry.
            if error is GeminiLiveTokenError {
                fail(UserFacingError.message(for: error))
                return
            }
            await retry(after: attempt, error: error)
            return
        }
        guard !Task.isCancelled, state != .stopped else { return }
        let socket: GeminiLiveSocket
        transcribesWholeUtterances = token.isQwen
        // The Token Plan's qwen-audio model takes voice only.
        takesPhotos = !token.isQwenTokenPlan
        if token.isQwen {
            // Qwen has no Google resumption handle. A reconnect must tell
            // the controller to restore context instead of claiming resume.
            resumptionHandle = nil
            if hasConnectedOnce { startingFresh = .broke }
            do {
                let request = try QwenLiveSocket.request(token: token)
                socket = QwenLiveSocket(upstream: openSocket(request), voice: token.chosenQwenVoice(voice),
                                        tokenPlan: token.isQwenTokenPlan, onTrace: onTrace)
            } catch {
                fail(UserFacingError.message(for: error))
                return
            }
        } else {
            socket = openSocket(URLRequest(url: token.connectURL))
        }
        let id = UUID()
        if !token.isQwen, thinking != nil, thinkingStalls.stalledRecently(token.model) { thinkingStalled = true }
        let thinks = thinking != nil && !thinkingStalled && !token.isQwen && GeminiLiveProtocol.modelThinks(token.model)
        setupThinks = thinks
        connectedModel = token.model
        let setup = GeminiLiveProtocol.setupMessage(
            model: token.model,
            systemInstruction: systemInstruction,
            functions: functions,
            googleSearch: googleSearch,
            voice: voice,
            thinking: thinks ? thinking : nil,
            // A fresh start never resumes, whatever the old connection sent.
            resumptionHandle: startingFresh == nil ? resumptionHandle : nil
        )
        do {
            try await socket.send(try GeminiLiveProtocol.encode(setup))
        } catch {
            // A refused WebSocket upgrade surfaces here, on the first send.
            let close = await socket.serverClose(within: .milliseconds(400))
            socket.close()
            guard !Task.isCancelled, state != .stopped, !isFailed else { return }
            if let close, close.isRefusal {
                refused(close, attempt: attempt)
                return
            }
            if let close { lastSetupClose = close }
            await retry(after: attempt, error: error)
            return
        }
        guard !Task.isCancelled, state != .stopped else {
            socket.close()
            return
        }
        awaitingSetup = (id, attempt)
        if isHandingOff, self.socket != nil {
            // The current connection keeps carrying the conversation (a
            // GoAway still gives it `timeLeft`) until this one is set up.
            handoffSocket?.close()
            handoffReceiveTask?.cancel()
            handoffSocket = socket
            handoffID = id
            handoffReceiveTask = Task { [weak self] in await self?.receiveLoop(socket, id: id) }
            return
        }
        // No live connection left to hand off from.
        isHandingOff = false
        receiveTask?.cancel()
        self.socket?.close()
        self.socket = socket
        connectionID = id
        receiveTask = Task { [weak self] in await self?.receiveLoop(socket, id: id) }
    }

    private func receiveLoop(_ socket: GeminiLiveSocket, id: UUID) async {
        while !Task.isCancelled {
            let events: [GeminiLiveProtocol.ServerEvent]
            do {
                // Decoded off the main actor on a network socket (issue 1959).
                events = try await socket.receive(decoding: { GeminiLiveProtocol.decode($0) })
            } catch {
                // A close before setup decides between failing and retrying,
                // so give its close frame a moment to be reported. For a
                // live connection the reason is only logged (best effort).
                let beforeSetup = awaitingSetup?.id == id
                let close = await socket.serverClose(within: beforeSetup ? .milliseconds(400) : .milliseconds(100))
                connectionFailed(id, error: error, serverClose: close)
                return
            }
            guard id == connectionID || id == handoffID else { return }
            for event in events {
                // An event can retire this connection mid-frame.
                guard id == connectionID || id == handoffID else { return }
                handle(event, connection: id)
            }
        }
    }

    /// Thinking refuses function response scheduling.
    private func withoutSchedulingIfThinking(_ message: LiveVoiceClientMessage) -> LiveVoiceClientMessage {
        guard thinkingConnection, case .toolResponse(let id, let name, let result, .some(_)) = message else { return message }
        return .toolResponse(id: id, name: name, result: result, scheduling: nil)
    }

    private func handle(_ event: GeminiLiveProtocol.ServerEvent, connection id: UUID) {
        if case .toolCall = event, id == connectionID {
            stretchCalledFunction = true
            if startingFresh == .thinkingStalled { stallWasNotOne() }
        }
        switch event {
        case .interactionIdle(let idle):
            guard thinkingConnection, id == connectionID else { return }
            if !idle, !modelWorking {
                // A new stretch of background work.
                stretchFillers = 0
                stretchCalledFunction = false
            }
            modelWorking = !idle
            // Consumers hold stall prompts and queued updates while it works,
            // including a silent thinking start before any output.
            onEvent?(.interactionIdle(idle))
            // The work a paused reply was waiting on is done: its turn ends.
            if idle, pausedReply {
                pausedReply = false
                onEvent?(.turnComplete)
            }
            return
        case .turnComplete where thinkingConnection && modelWorking && id == connectionID:
            pausedReply = true
            onEvent?(.replyPaused)
            stretchFillers += 1
            if stretchFillers >= GeminiLiveThinkingStall.fillers, !stretchCalledFunction { thinkingStalledOnConnection() }
            return
        case .turnComplete:
            // A barge-in leaves a paused reply waiting: the work goes on
            // until IDLE, and that ends the turn.
            pausedReply = false
        case .setupComplete:
            if id == handoffID, let next = handoffSocket {
                // The handoff connection takes over; the old one closes.
                receiveTask?.cancel()
                socket?.close()
                socket = next
                receiveTask = handoffReceiveTask
                connectionID = id
                handoffSocket = nil
                handoffReceiveTask = nil
                handoffID = nil
            }
            isHandingOff = false
            // A new connection starts idle; one that resumed a session hears
            // its status again.
            thinkingConnection = setupThinks
            modelWorking = false
            pausedReply = false
            stretchFillers = 0
            stretchCalledFunction = false
            let replaced = hasConnectedOnce
            hasConnectedOnce = true
            awaitingSetup = nil
            lastSetupClose = nil
            // Calls opened on the previous connection are gone before anyone
            // sees `.ready` and starts answering on this one.
            if replaced {
                connectionGeneration += 1
                onConnectionReplaced?()
            }
            if let cause = startingFresh {
                startingFresh = nil
                onFreshSession?(cause)
            }
            if state == .ready {
                // A handoff never left `ready`; say it again so listeners
                // treat the new connection as freshly ready.
                onStateChange?(.ready)
            } else {
                state = .ready
            }
        case .resumptionUpdate(let handle, let resumable):
            // While a fresh session sets up, the retiring connection's
            // handle must not come back: the new setup would resume it.
            if startingFresh != nil, id != handoffID { break }
            if resumable, let handle { resumptionHandle = handle }
        case .goAway(let timeLeft):
            // Only the current connection's GoAway starts a handoff.
            guard id == connectionID else { return }
            geminiLiveLogger.notice("GoAway received (timeLeft=\(timeLeft ?? -1, privacy: .public)s); reconnecting with resumption")
            beginHandoff()
            return
        default:
            break
        }
        onEvent?(event)
    }

    /// Thinking kept the model "checking" without calling a function:
    /// it goes no further on this connection. Every connection from now on
    /// runs without thinking, and calls on this model start without it for
    /// a day. A session that can start fresh hands off to a new server
    /// session at once (a resumed one would keep the stalled setup), and
    /// the controller tells it what was asked; the Watch rejoins itself on
    /// `.thinkingStalled`.
    private func thinkingStalledOnConnection() {
        guard !thinkingStalled else { return }
        geminiLiveLogger.notice("Gemini Live thinking stalled (\(self.stretchFillers, privacy: .public) fillers, no function call); going on without thinking")
        thinkingStalled = true
        thinkingStalls.noteStall(connectedModel)
        onEvent?(.thinkingStalled)
        guard onFreshSession != nil, state == .ready else { return }
        // A GoAway handoff already under way would resume the stalled
        // session with thinking: a fresh fast-mode one replaces it.
        if isHandingOff { dropHandoff() }
        resumptionHandle = nil
        startingFresh = .thinkingStalled
        isHandingOff = true
        connectTask?.cancel()
        connectTask = Task { [weak self] in await self?.connect(attempt: 0) }
    }

    /// The stalled connection called a function before the fresh session
    /// took over: it was only slow, so the call stays on it, thinking on.
    private func stallWasNotOne() {
        geminiLiveLogger.notice("Gemini Live called a function after all; staying on the thinking session")
        connectTask?.cancel()
        dropHandoff()
        awaitingSetup = nil
        startingFresh = nil
        thinkingStalled = false
        thinkingStalls.clear(connectedModel)
    }

    /// Sets up the next connection while the current one keeps serving.
    private func beginHandoff() {
        guard state == .ready, !isHandingOff else { return }
        isHandingOff = true
        connectTask?.cancel()
        connectTask = Task { [weak self] in await self?.connect(attempt: 0) }
    }

    private func connectionFailed(_ id: UUID, error: Error, serverClose: GeminiLiveServerClose? = nil) {
        guard state != .stopped, !isFailed else { return }
        if error is QwenLiveError {
            fail(UserFacingError.message(for: error))
            return
        }
        if id == handoffID {
            handoffFailed(error: error, serverClose: serverClose)
            return
        }
        guard id == connectionID else { return }
        // Never the error's description: it can carry the connection URL,
        // whose access_token is a live credential. Google's close reason
        // names the problem (a rejected model or token), not the token.
        let nsError = error as NSError
        geminiLiveLogger.error("Gemini Live connection lost: domain=\(nsError.domain, privacy: .public) code=\(nsError.code, privacy: .public) closeCode=\(serverClose?.code ?? 0, privacy: .public) closeReason=\(serverClose?.reason ?? "", privacy: .private)")
        socket?.close()
        socket = nil
        receiveTask = nil
        connectionID = UUID()
        let pendingSetup = awaitingSetup?.id == id ? awaitingSetup : nil
        if pendingSetup != nil { awaitingSetup = nil }
        // A refusal before setup won't change on retry. On a live
        // connection only a spent quota is handled that way; other closes
        // reconnect with resumption as before.
        if let serverClose, pendingSetup != nil ? serverClose.isRefusal : serverClose.isQuotaExhausted {
            dropHandoff()
            connectTask?.cancel()
            refused(serverClose, attempt: pendingSetup?.attempt ?? 0)
            return
        }
        guard let pendingSetup else {
            state = .reconnecting
            // The connection a GoAway handoff is already setting up carries
            // on and takes over once ready.
            guard !isHandingOff else { return }
            connectTask?.cancel()
            connectTask = Task { [weak self] in await self?.connect(attempt: 0) }
            return
        }
        connectTask?.cancel()
        // Closed before setupComplete: a failed attempt, not a lost
        // connection. The most recent explained close is the one worth naming.
        if let serverClose { lastSetupClose = serverClose }
        connectTask = Task { [weak self] in await self?.retry(after: pendingSetup.attempt, error: error) }
    }

    /// The connection a GoAway handoff was setting up closed before its
    /// setupComplete: a failed attempt. The current connection keeps
    /// serving while the next attempt runs.
    private func handoffFailed(error: Error, serverClose: GeminiLiveServerClose?) {
        let nsError = error as NSError
        geminiLiveLogger.error("Gemini Live handoff connection lost: domain=\(nsError.domain, privacy: .public) code=\(nsError.code, privacy: .public) closeCode=\(serverClose?.code ?? 0, privacy: .public) closeReason=\(serverClose?.reason ?? "", privacy: .private)")
        let attempt = awaitingSetup?.id == handoffID ? awaitingSetup?.attempt ?? 0 : 0
        awaitingSetup = nil
        handoffReceiveTask = nil
        handoffSocket?.close()
        handoffSocket = nil
        handoffID = nil
        connectTask?.cancel()
        if let serverClose, serverClose.isQuotaExhausted, googleSearch {
            // Search's own quota, as in `refused`: the next attempt goes
            // without it, still handing off from the current connection.
            geminiLiveLogger.notice("Gemini Live handoff refused for quota; retrying without Google Search")
            googleSearch = false
            let delay = reconnectDelay
            connectTask = Task { [weak self] in
                do { try await delay(attempt) } catch { return }
                guard let self, !Task.isCancelled, self.state != .stopped, !self.isFailed else { return }
                await self.connect(attempt: attempt)
            }
            return
        }
        if let serverClose, serverClose.isRefusal {
            // The current connection keeps serving while a fresh session
            // sets up to take over.
            if startFreshIfResumptionRefused(serverClose, attempt: attempt, cause: startingFresh ?? .froze) { return }
            fail(Self.refusalMessage(serverClose, provider: tokens.directProvider))
            return
        }
        if let serverClose { lastSetupClose = serverClose }
        connectTask = Task { [weak self] in await self?.retry(after: attempt, error: error) }
    }

    /// Google refused the connection. A spent quota while Search is on is
    /// most likely Search's own, so the same attempt runs again without it
    /// after the usual backoff. A resumption Google lost starts fresh once
    /// (`startFreshIfResumptionRefused`); any other refusal (or a quota
    /// one without Search) is final.
    private func refused(_ close: GeminiLiveServerClose, attempt: Int) {
        if close.isQuotaExhausted, googleSearch {
            geminiLiveLogger.notice("Gemini Live refused for quota; retrying without Google Search")
            googleSearch = false
            if state == .ready { state = .reconnecting }
            connectTask?.cancel()
            let delay = reconnectDelay
            connectTask = Task { [weak self] in
                do { try await delay(attempt) } catch { return }
                guard let self, !Task.isCancelled, self.state != .stopped, !self.isFailed else { return }
                await self.connect(attempt: attempt)
            }
            return
        }
        // A GoAway handoff whose setup send was refused: the old connection
        // still serves, so the user heard no break.
        let heardDropout = !(isHandingOff && socket != nil)
        if startFreshIfResumptionRefused(close, attempt: attempt, cause: heardDropout ? .broke : (startingFresh ?? .froze)) { return }
        fail(Self.refusalMessage(close, provider: tokens.directProvider))
    }

    /// A setup that carried a resumption handle was refused because Google
    /// lost or expired that session (1008 "BidiGenerateContent session not
    /// found or expired"); any other refusal fails as before. No backoff:
    /// the server answered, it just has nothing to resume. The
    /// handle is dropped and the same attempt runs again as a new
    /// session, once: with no handle left, a second refusal fails as any
    /// other would.
    private func startFreshIfResumptionRefused(_ close: GeminiLiveServerClose, attempt: Int, cause: WatchRejoin.Cause) -> Bool {
        guard onFreshSession != nil, resumptionHandle != nil, close.isResumptionLost else { return false }
        geminiLiveLogger.notice("Gemini Live refused to resume (closeCode=\(close.code, privacy: .public)); starting a fresh session")
        resumptionHandle = nil
        // Only one fresh connection is ever pending: the handle is gone now.
        startingFresh = cause
        if cause == .broke, state == .ready { state = .reconnecting }
        connectTask?.cancel()
        connectTask = Task { [weak self] in await self?.connect(attempt: attempt) }
        return true
    }

    /// What a final refusal says: plain words for the cases people hit,
    /// Google's own reason for the rest.
    static func refusalMessage(_ close: GeminiLiveServerClose, provider: DirectLiveProvider = .gemini) -> String {
        if provider == .qwen {
            return AppLocalization.string("Qwen Live refused the connection: \(close.summary)")
        }
        if close.isResumptionLost {
            return AppLocalization.string("Gemini Live lost this conversation on its side. Tap Try again to start a new one.")
        }
        return AppLocalization.string("Gemini Live refused the connection: \(close.summary)")
    }

    private func retry(after attempt: Int, error: Error) async {
        guard attempt < Self.maximumReconnectAttempts else {
            if let close = lastSetupClose {
                fail(tokens.directProvider == .qwen ? AppLocalization.string("Couldn't connect to Qwen Live: \(close.summary)") : AppLocalization.string("Couldn't connect to Gemini Live: \(close.summary)"))
            } else {
                fail(tokens.directProvider == .qwen ? AppLocalization.string("Couldn't connect to Qwen Live.") : AppLocalization.string("Couldn't connect to Gemini Live."))
            }
            return
        }
        // A handoff's current connection is still serving: stay ready.
        if state != .connecting, !(isHandingOff && socket != nil) { state = .reconnecting }
        do {
            try await reconnectDelay(attempt)
        } catch {
            return
        }
        guard !Task.isCancelled, state != .stopped, !isFailed else { return }
        await connect(attempt: attempt + 1)
    }
}
