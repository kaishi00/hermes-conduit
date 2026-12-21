//
//  GradiumLiveSession.swift
//  Conduit and the Conduit Watch app
//
//  One Interpreter conversation through the Hermes host: the phone's
//  relay socket on the dashboard. The host's relay sends Gradium's
//  setup frame (its voice and target language are host config) and
//  adds the host's Gradium key; this session streams microphone audio
//  upsampled to Gradium's 24 kHz and reads translated text and 48 kHz
//  audio back as the shared controller's events. A dropped connection
//  reconnects as a fresh Gradium session, like Grok Live's.
//
//  It speaks the same seam as Gemini Live's session, so the Gemini Live
//  conversation controller (phases, transcript, the speaker echo guard,
//  hands-free end) drives Interpreter unchanged. There are no tools,
//  no instructions and no turns to manage: Gradium is an interpreter,
//  not an agent.
//

import Foundation
import OSLog

private let gradiumLiveLogger = Logger(subsystem: "com.milim.relay", category: "GradiumLive")

@MainActor
final class GradiumLiveSession: GeminiLiveSessionControlling {
    typealias State = GeminiLiveSession.State

    /// Retries after a connection attempt fails, for the first connect and
    /// every reconnect alike (so at most 1 + 3 attempts in a row).
    static let maximumReconnectAttempts = 3

    private(set) var state: State = .idle {
        didSet { if state != oldValue { onStateChange?(state) } }
    }

    var onEvent: (@MainActor (GeminiLiveProtocol.ServerEvent) -> Void)?
    var onStateChange: (@MainActor (State) -> Void)?
    var onConnectionReplaced: (@MainActor () -> Void)?
    /// Privacy-safe steps for the call's trace: event kinds, never what
    /// was said or translated.
    var onTrace: (@MainActor (String) -> Void)?
    private(set) var connectionGeneration = 0
    var stateDescription: String { "\(state)" }
    /// Gradium answers with translated segments as it hears them; each
    /// `text` frame is a finished piece, so it needn't end like a
    /// sentence to count as finished.
    var transcribesWholeUtterances: Bool { true }

    private let client: GradiumLiveConnecting
    private let openSocket: @MainActor (URLRequest) -> GeminiLiveSocket
    /// MainActor like the session: a nonisolated delay would hop to the
    /// cooperative pool and back on every retry, which tests' fixed
    /// `Task.yield` settles cannot always cover on a loaded runner.
    private let reconnectDelay: @MainActor @Sendable (Int) async throws -> Void

    /// Sends the current socket's frames in order, with bounded audio.
    private var writer: LiveVoiceSocketWriter?
    /// Identity of the current connection; frames from any other are ignored.
    private var connectionID = UUID()
    /// The connection's capture, upsampled 16 kHz → Gradium's 24 kHz as
    /// one stream, the same interpolation Grok Live uses.
    private var inputUpsampler = GrokInputUpsampler()
    /// Microphone audio reframed to Gradium's 80 ms input frames.
    private var inputBuffer = Data()
    private var receiveTask: Task<Void, Never>?
    private var connectTask: Task<Void, Never>?
    private var hasConnectedOnce = false
    /// The connection still waiting for Gradium's `ready`, and which
    /// attempt it is: a socket that closes before then is a failed attempt.
    private var awaitingSetup: (id: UUID, attempt: Int)?
    private var lastSetupClose: GeminiLiveServerClose?
    /// How long a connection may wait for `ready` before it counts as a
    /// failed attempt.
    private let setupTimeout: Duration
    private var setupTimeoutTask: Task<Void, Never>?

    init(
        client: GradiumLiveConnecting,
        openSocket: @escaping @MainActor (URLRequest) -> GeminiLiveSocket = { URLSessionGeminiLiveSocket(request: $0) },
        setupTimeout: Duration = .seconds(15),
        reconnectDelay: @escaping @MainActor @Sendable (Int) async throws -> Void = { attempt in
            try await Task.sleep(for: .seconds(min(8, 1 << attempt)))
        }
    ) {
        self.client = client
        self.openSocket = openSocket
        self.setupTimeout = setupTimeout
        self.reconnectDelay = reconnectDelay
    }

    // MARK: - GeminiLiveSessionControlling

    func start() {
        guard state == .idle || state == .stopped else { return }
        connect(attempt: 0)
    }

    func stop() {
        connectTask?.cancel()
        connectTask = nil
        setupTimeoutTask?.cancel()
        setupTimeoutTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        writer?.close()
        writer = nil
        awaitingSetup = nil
        hasConnectedOnce = false
        inputUpsampler.reset()
        inputBuffer.removeAll(keepingCapacity: true)
        if state != .idle { state = .stopped }
    }

    func send(_ message: LiveVoiceClientMessage, onSent: (@MainActor () -> Void)?, onFailure: (@MainActor () -> Void)?) {
        guard let writer else { onFailure?(); return }
        switch message {
        case .audio(let pcm16):
            let upsampled = inputUpsampler.upsample(pcm16)
            guard !upsampled.isEmpty else { onSent?(); return }
            inputBuffer.append(upsampled)
            // Gradium takes 80 ms frames; a capture chunk is smaller, so
            // buffer until a whole frame is ready, then send it whole.
            while inputBuffer.count >= GradiumLiveProtocol.inputFrameBytes {
                let frame = Data(inputBuffer.prefix(GradiumLiveProtocol.inputFrameBytes))
                inputBuffer.removeFirst(GradiumLiveProtocol.inputFrameBytes)
                let text = String(decoding: GradiumLiveProtocol.jsonData(
                    GradiumLiveProtocol.audioFrame(frame)), as: UTF8.self)
                writer.enqueue([text], isAudio: true) { error in
                    if error == nil { onSent?() } else { onFailure?() }
                }
            }
        case .audioStreamEnd:
            // The user stopped: flush Gradium's translation and start the
            // upsampler fresh for the next stretch of speech.
            inputUpsampler.reset()
            inputBuffer.removeAll(keepingCapacity: true)
            let text = String(decoding: GradiumLiveProtocol.jsonData(
                GradiumLiveProtocol.endOfStreamFrame()), as: UTF8.self)
            writer.enqueue([text], isAudio: false) { error in
                if error == nil { onSent?() } else { onFailure?() }
            }
        default:
            // Interpreter has no turns, tools or photos to send.
            onSent?()
        }
    }

    func cancelResponse() {
        // Nothing to cancel server-side: the translated audio already
        // sent plays out, and the controller's interrupt stops playback.
    }

    // MARK: - Connecting

    private func connect(attempt: Int) {
        connectTask?.cancel()
        let id = UUID()
        connectionID = id
        awaitingSetup = (id, attempt)
        if state != .connecting, state != .ready { state = .connecting }
        connectTask = Task { [weak self] in
            guard let self else { return }
            do {
                let request = try await client.socketRequest()
                guard !Task.isCancelled, id == connectionID else { return }
                let socket = openSocket(request)
                writer = LiveVoiceSocketWriter(socket: socket)
                inputUpsampler.reset()
                inputBuffer.removeAll(keepingCapacity: true)
                onTrace?("connecting attempt \(attempt + 1) of \(Self.maximumReconnectAttempts + 1)")
                receiveTask = Task { [weak self] in
                    await self?.receiveLoop(id: id, socket: socket)
                }
                scheduleSetupTimeout(id: id, attempt: attempt)
            } catch {
                guard !Task.isCancelled, id == connectionID else { return }
                connectionFailed(id, error: error, serverClose: nil)
            }
        }
    }

    private func scheduleSetupTimeout(id: UUID, attempt: Int) {
        setupTimeoutTask?.cancel()
        setupTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: setupTimeout)
            guard let self, !Task.isCancelled, awaitingSetup?.id == id else { return }
            gradiumLiveLogger.notice("Interpreter setup timed out on attempt \(attempt + 1, privacy: .public)")
            onTrace?("setup timed out attempt \(attempt + 1)")
            reconnect(after: id, attempt: attempt)
        }
    }

    private func receiveLoop(id: UUID, socket: GeminiLiveSocket) async {
        while !Task.isCancelled {
            do {
                let data = try await socket.receive()
                guard id == connectionID else { return }
                for event in GradiumLiveProtocol.decode(data) {
                    handle(event, connection: id)
                    guard id == connectionID else { return }
                }
            } catch {
                guard id == connectionID || awaitingSetup?.id == id else { return }
                let beforeSetup = awaitingSetup?.id == id
                let close = await socket.serverClose(within: beforeSetup ? .milliseconds(400) : .milliseconds(100))
                connectionFailed(id, error: error, serverClose: close)
                return
            }
        }
    }

    private func handle(_ event: GeminiLiveProtocol.ServerEvent, connection id: UUID) {
        switch event {
        case .setupComplete:
            let replaced = hasConnectedOnce
            hasConnectedOnce = true
            awaitingSetup = nil
            lastSetupClose = nil
            setupTimeoutTask?.cancel()
            setupTimeoutTask = nil
            // Calls opened on the previous connection are gone before
            // anyone sees `.ready` again (there are none here, but the
            // controller's accounting still expects the signal).
            if replaced {
                connectionGeneration += 1
                onConnectionReplaced?()
            }
            state = .ready
            onTrace?("ready")
        case .failed(let message):
            // Gradium named the failure: the session is over, and a
            // reconnect would only meet it again.
            awaitingSetup = nil
            setupTimeoutTask?.cancel()
            setupTimeoutTask = nil
            state = .failed(message)
            onEvent?(event)
        default:
            onEvent?(event)
        }
    }

    /// A connection died, before or after `ready`: retry a fresh Gradium
    /// session, up to the attempt cap, then fail with the refusal's words
    /// when the server gave them.
    private func connectionFailed(_ id: UUID, error: Error, serverClose: GeminiLiveServerClose?) {
        guard id == connectionID || awaitingSetup?.id == id else { return }
        let attempt = awaitingSetup?.attempt ?? 0
        lastSetupClose = clientErrorClose(error) ?? serverClose
        if id == connectionID {
            writer?.close()
            writer = nil
            receiveTask = nil
        }
        awaitingSetup = nil
        setupTimeoutTask?.cancel()
        setupTimeoutTask = nil
        onTrace?("connection failed attempt \(attempt + 1): \(error.localizedDescription)")
        reconnect(after: id, attempt: attempt)
    }

    private func reconnect(after id: UUID, attempt: Int) {
        guard id == connectionID else { return }
        writer?.close()
        writer = nil
        receiveTask?.cancel()
        receiveTask = nil
        if attempt < Self.maximumReconnectAttempts {
            state = .connecting
            let next = attempt + 1
            connectTask = Task { [weak self] in
                guard let self else { return }
                try? await reconnectDelay(next)
                guard !Task.isCancelled, id == connectionID else { return }
                connect(attempt: next)
            }
        } else {
            let close = lastSetupClose
            let message: String
            if let close, close.isRefusal || close.isQuotaExhausted {
                message = close.summary
            } else if let close, !close.reason.isEmpty, close.code != 1005, close.code != 1006 {
                message = close.summary
            } else {
                message = AppLocalization.string("Could not open the Interpreter connection.", table: .voice)
            }
            state = .failed(message)
            onEvent?(.failed(message))
        }
    }

    /// The close a client-side refusal carries (the relay's 4xxx codes),
    /// read the way Grok's session reads them.
    private func clientErrorClose(_ error: Error) -> GeminiLiveServerClose? {
        guard let error = error as? GradiumLiveClientError else { return nil }
        switch error {
        case .socketUnavailable:
            return GeminiLiveServerClose(code: 4502, reason: "unreachable")
        case .unavailable:
            return GeminiLiveServerClose(code: 4503, reason: "unavailable")
        }
    }
}
