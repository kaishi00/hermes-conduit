//
//  HermesVoiceGateway.swift
//  Conduit
//

import Foundation
import OSLog

private let hermesSpeechFallbackLog = Logger(subsystem: "com.milim.relay", category: "OnDeviceSpeech")

@MainActor
final class HermesVoiceGateway: VoiceGatewayService {
    /// Mirrors Hermes Desktop's transcription request policy
    /// (apps/desktop/src/api/system.ts): remote providers and long recordings
    /// regularly exceed short request ceilings, so every request gets a
    /// generous floor that scales with the payload and clamps at a cap.
    static let transcriptionMinimumRequestTimeoutMilliseconds = 180_000
    static let transcriptionMaximumRequestTimeoutMilliseconds = 600_000
    /// The payload is the base64 audio data URL itself, so its length tracks
    /// clip size. Conduit records 16kHz mono 16-bit WAV (~42.7k base64
    /// characters per second of audio), so 0.1ms per character budgets ~4.3s
    /// of timeout per 1s of audio before the cap clamps it.
    static let transcriptionTimeoutMillisecondsPerDataURLCharacter = 0.1

    static func transcriptionRequestTimeoutMilliseconds(dataURLCharacterCount: Int) -> Int {
        let estimated = max(
            transcriptionMinimumRequestTimeoutMilliseconds,
            Int(ceil(Double(dataURLCharacterCount) * transcriptionTimeoutMillisecondsPerDataURLCharacter))
        )
        return min(transcriptionMaximumRequestTimeoutMilliseconds, estimated)
    }

    /// This Hermes writes a voice message's words when it arrives
    /// (VoiceMessageArrival): its recording isn't uploaded for them first.
    var writesVoiceMessagesOnArrival = false
    let profile: String
    /// The profile whose Hermes voice speaks replies: a Bot Chat's bot in a
    /// Classic call there (issue 2768), else `profile`. Transcription stays
    /// on `profile`, whose speech-to-text the capability checks read, and so
    /// does a speech server's speak socket: speech output is the profile in
    /// use's choice, and its server is the one set up there, as Local Live
    /// keeps the profile in use's server.
    let speechProfile: String
    /// The query parameter naming `profile` on the speech server's sockets
    /// (DashboardPath.conduitProfileParameter).
    let profileParameter: String
    let bridge: DashboardTicketBridge
    let baseURL: String
    /// Who speaks replies, read when each reply's stream opens so a change
    /// in Settings applies to the next reply.
    private let speechOutput: @MainActor () -> VoiceSpeechOutput
    /// This iPhone's voice; nil leaves every reply to Hermes.
    private let makeOnDeviceSpeech: FallbackSpeechStream.OpenOnDevice?
    /// Whether a Hermes reply that fails before any audio is spoken on this
    /// iPhone instead. Off for Settings' speech test, which checks Hermes.
    private let fallsBackToOnDeviceSpeech: Bool
    /// Set once Hermes speech failed and this iPhone spoke instead: later
    /// replies go straight to the iPhone rather than waiting on Hermes, until
    /// a new gateway or a reconnect (`refreshReadAloudGateway`).
    private(set) var hermesSpeechFailed = false
    /// Counts the reconnects Hermes got another try after, so a reading begun
    /// before one that fails after it doesn't take that try away.
    private(set) var hermesSpeechRound = 0

    init(
        bridge: DashboardTicketBridge,
        baseURL: String,
        profile: String,
        speechProfile: String? = nil,
        profileParameter: String = "profile",
        speechOutput: @escaping @MainActor () -> VoiceSpeechOutput = { .hermes },
        makeOnDeviceSpeech: FallbackSpeechStream.OpenOnDevice? = nil,
        fallsBackToOnDeviceSpeech: Bool = false
    ) {
        self.bridge = bridge
        self.baseURL = (try? ConnectionURLPolicy.normalizedBaseURL(baseURL))
            ?? baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.profile = profile
        self.speechProfile = speechProfile ?? profile
        self.profileParameter = profileParameter
        self.speechOutput = speechOutput
        self.makeOnDeviceSpeech = makeOnDeviceSpeech
        self.fallsBackToOnDeviceSpeech = fallsBackToOnDeviceSpeech
    }

    func transcribe(_ audio: VoiceCapturedAudio) async throws -> String {
        // Base64 encoding is expensive for long recordings — build the data
        // URL once and reuse it for both the payload and the timeout budget.
        let dataURL = audio.dataURL
        let response = try await bridge.requestJSON(
            path: "/api/audio/transcribe" + profileQuery,
            method: "POST",
            body: ["data_url": dataURL, "mime_type": "audio/wav"],
            timeoutMilliseconds: Self.transcriptionRequestTimeoutMilliseconds(
                dataURLCharacterCount: dataURL.utf8.count
            ),
            // A POST that changes nothing: it goes natively with the page's
            // cookies, like a read, so it isn't held up by (or with) the
            // dashboard page, which iOS suspends soon after Conduit leaves
            // the screen (issue 4223).
            readsOnly: true
        )
        if let error = response["error"] as? String, !error.isEmpty {
            throw DashboardTicketBridgeError.requestFailed(HermesSpeechFailure.message(error))
        }
        guard let rawTranscript = response["transcript"] as? String ?? response["text"] as? String else {
            throw DashboardTicketBridgeError.requestFailed(AppLocalization.string("Hermes didn't send back what you said. Try again.", table: .voice))
        }
        // Hermes deliberately returns an empty transcript for quiet audio or
        // filtered hallucinations. The controller treats that as re-listen,
        // not a failed chat submission.
        return rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Which host and profile this gateway speaks to.
    var identity: String { baseURL + "|" + profile }

    private var profileQuery: String {
        DashboardPath.withProfile("", profile: profile)
    }

    func openSpeechStream(
        onStart: @escaping @MainActor (Double) throws -> Void,
        onPCM16: @escaping @MainActor (Data, Double) throws -> Void,
        onEncodedAudio: @escaping @MainActor (Data) async throws -> Void
    ) async throws -> VoiceSpeechStream {
        if speechOutput() == .speechServer {
            guard let makeOnDeviceSpeech, fallsBackToOnDeviceSpeech else {
                return try await openSpeechServerSpeech(onStart: onStart, onPCM16: onPCM16)
            }
            // A server that can't speak this reply leaves it to this iPhone,
            // reply by reply: the next one tries the server again.
            return try await FallbackSpeechStream.open(
                hermes: { [weak self] start, pcm, _ in
                    guard let self else { throw CancellationError() }
                    return try await self.openSpeechServerSpeech(onStart: start, onPCM16: pcm)
                },
                onDevice: makeOnDeviceSpeech,
                primaryName: "the speech server",
                onFallback: { error in
                    hermesSpeechFallbackLog.notice("Speech server speech failed, speaking on this iPhone: \(String(describing: error), privacy: .private)")
                },
                onStart: onStart,
                onPCM16: onPCM16,
                onEncodedAudio: onEncodedAudio
            )
        }
        guard let makeOnDeviceSpeech else {
            return try await openHermesSpeechStream(onStart: onStart, onPCM16: onPCM16, onEncodedAudio: onEncodedAudio)
        }
        if speechOutput() == .onDevice || (fallsBackToOnDeviceSpeech && hermesSpeechFailed) {
            return makeOnDeviceSpeech(onStart, onPCM16)
        }
        guard fallsBackToOnDeviceSpeech else {
            return try await openHermesSpeechStream(onStart: onStart, onPCM16: onPCM16, onEncodedAudio: onEncodedAudio)
        }
        let round = hermesSpeechRound
        return try await FallbackSpeechStream.open(
            hermes: { [weak self] start, pcm, encoded in
                guard let self else { throw CancellationError() }
                return try await self.openHermesSpeechStream(onStart: start, onPCM16: pcm, onEncodedAudio: encoded)
            },
            onDevice: makeOnDeviceSpeech,
            onFallback: { [weak self] error in
                self?.noteHermesSpeechFailed(in: round)
                hermesSpeechFallbackLog.notice("Hermes speech failed, speaking on this iPhone: \(String(describing: error), privacy: .private)")
            },
            onStart: onStart,
            onPCM16: onPCM16,
            onEncodedAudio: onEncodedAudio
        )
    }

    /// A reconnect: what failed before it may have been the connection.
    func letHermesSpeakAgain() {
        hermesSpeechRound += 1
        hermesSpeechFailed = false
    }

    func noteHermesSpeechFailed(in round: Int) {
        guard round == hermesSpeechRound else { return }
        hermesSpeechFailed = true
    }

    private func openHermesSpeechStream(
        onStart: @escaping @MainActor (Double) throws -> Void,
        onPCM16: @escaping @MainActor (Data, Double) throws -> Void,
        onEncodedAudio: @escaping @MainActor (Data) async throws -> Void
    ) async throws -> VoiceSpeechStream {
        // The reading that asked, before any await lets a newer one begin.
        let traceRun = LiveCallTrace.readAloud.run
        let ticket = try await bridge.mintTicket()
        let unauthorized: URLRequest
        do {
            unauthorized = try Self.speechStreamRequest(
                baseURL: baseURL,
                ticket: ticket,
                profile: speechProfile,
                cloudflareAccess: bridge.cloudflareAccess
            )
        } catch {
            throw VoiceAudioError.unavailable(AppLocalization.string("Could not open the speech stream.", table: .voice))
        }
        // The dashboard's own session cookies (cookie mode), on the
        // cookie-less, redirect-refusing dashboard socket session.
        let request = try await bridge.requestAuthorizer.authorizeUpgrade(unauthorized)
        let task = bridge.requestAuthorizer.webSocketTask(with: request)
        task.resume()
        return HermesSpeechStream(
            task: task,
            traceRun: traceRun,
            fallback: { [bridge, speechProfile] text in
                try await Self.loadFallbackAudio(bridge: bridge, profile: speechProfile, text: text)
            },
            onStart: onStart,
            onPCM16: onPCM16,
            onEncodedAudio: onEncodedAudio
        )
    }

    /// The speak-stream upgrade request. Behind Cloudflare Access the
    /// upgrade must carry the service-token headers like the dashboard's
    /// REST requests; without them Access refuses the handshake and only a
    /// still-valid CF_Authorization cookie lets the stream through.
    static func speechStreamRequest(
        baseURL: String,
        ticket: String,
        profile: String,
        cloudflareAccess: CloudflareAccessCredentials?
    ) throws -> URLRequest {
        let url = try ConnectionURLPolicy.webSocketURL(
            baseURL: baseURL,
            path: "/api/audio/speak-stream",
            queryItems: [URLQueryItem(name: "ticket", value: ticket), URLQueryItem(name: "profile", value: profile)]
        )
        let request = URLRequest(url: url)
        return request.applyingProxyHeaders(cloudflare: cloudflareAccess)
    }

    private static func loadFallbackAudio(bridge: DashboardTicketBridge, profile: String, text: String) async throws -> Data {
        let response = try await bridge.requestJSON(
            path: DashboardPath.withProfile("/api/audio/speak", profile: profile),
            method: "POST",
            body: ["text": text],
            timeoutMilliseconds: 90_000,
            maxResponseBytes: DataURLLimits.maxJSONResponseBytes
        )
        if let error = response["error"] as? String, !error.isEmpty {
            throw DashboardTicketBridgeError.requestFailed(HermesSpeechFailure.message(error))
        }
        guard let dataURL = response["data_url"] as? String ?? response["dataUrl"] as? String,
              let data = DataURLLimits.decodeBase64DataURL(dataURL) else {
            throw DashboardTicketBridgeError.requestFailed(AppLocalization.string("Hermes returned invalid fallback audio.", table: .voice))
        }
        return data
    }
}

/// A refusal suppresses new attempts for one minute, never the upload.
/// Only a new recording checks the deadline; no timer reopens a socket.
struct LiveTranscriptionCooldown {
    private var retryAt: [String: ContinuousClock.Instant] = [:]

    mutating func refused(_ identity: String, at now: ContinuousClock.Instant = .now) {
        retryAt[identity] = now + .seconds(60)
    }

    mutating func allows(_ identity: String, at now: ContinuousClock.Instant = .now) -> Bool {
        guard let deadline = retryAt[identity] else { return true }
        guard now >= deadline else { return false }
        retryAt.removeValue(forKey: identity)
        return true
    }
}

extension HermesVoiceGateway: VoiceLiveTranscriptionGateway {
    // Replacing a gateway should not bypass the host/profile deadline.
    private static var liveCooldown = LiveTranscriptionCooldown()

    func openLiveTranscription(
        sampleRate: Double,
        onPartial: @escaping @MainActor (String) -> Void
    ) async -> VoiceLiveTranscription? {
        let scope = identity
        guard Self.liveCooldown.allows(scope) else { return nil }
        // A ticket or URL failure is not a verdict on the profile: this
        // utterance just uses the upload, and the next one tries again.
        guard let ticket = try? await bridge.mintTicket(),
              let unauthorized = try? Self.liveTranscriptionRequest(
                baseURL: baseURL,
                ticket: ticket,
                profile: profile,
                cloudflareAccess: bridge.cloudflareAccess
              ),
              let request = try? await bridge.requestAuthorizer.authorizeUpgrade(unauthorized) else { return nil }
        let task = bridge.requestAuthorizer.webSocketTask(with: request)
        task.resume()
        return HermesLiveTranscription(
            socket: task,
            sampleRate: sampleRate,
            onPartial: onPartial,
            onUnavailable: { Self.liveCooldown.refused(scope) }
        )
    }

    /// The transcribe-stream upgrade request, authenticated like the
    /// speak-stream one (ticket query, Cloudflare Access headers).
    static func liveTranscriptionRequest(
        baseURL: String,
        ticket: String,
        profile: String,
        cloudflareAccess: CloudflareAccessCredentials?
    ) throws -> URLRequest {
        let url = try ConnectionURLPolicy.webSocketURL(
            baseURL: baseURL,
            path: "/api/audio/transcribe-stream",
            queryItems: [URLQueryItem(name: "ticket", value: ticket), URLQueryItem(name: "profile", value: profile)]
        )
        return URLRequest(url: url).applyingProxyHeaders(cloudflare: cloudflareAccess)
    }
}

/// The slice of `URLSessionWebSocketTask` the speech stream uses, so tests
/// can inject a socket whose handshake is refused (or whose path died
/// without a close, answering no ping).
protocol HermesSpeechSocket: AnyObject {
    func send(_ message: URLSessionWebSocketTask.Message) async throws
    func receive() async throws -> URLSessionWebSocketTask.Message
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
    func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void)
}

extension URLSessionWebSocketTask: HermesSpeechSocket {}

@MainActor
final class HermesSpeechStream: VoiceSpeechStream {
    private let task: any HermesSpeechSocket
    private let fallback: @MainActor (String) async throws -> Data
    private let onStart: @MainActor (Double) throws -> Void
    private let onPCM16: @MainActor (Data, Double) throws -> Void
    private let onEncodedAudio: @MainActor (Data) async throws -> Void
    private var receiveTask: Task<Void, Never>?
    private var completed: CheckedContinuation<Bool, Error>?
    private var allText = ""
    private var receivedPCM = false
    /// Audio received, for Read Aloud's trace (issue 1641), and the
    /// reading it belongs to (LiveCallTrace.run).
    private var receivedSeconds: TimeInterval = 0
    private let traceRun: Int
    private var sampleRate = 24_000.0
    private var started = false
    private var terminalError: Error?
    private var terminal = false
    private var fallbackMode = false
    private var fallbackAttempted = false
    private var finishRequested = false
    private var cancelledByClient = false
    private var finishTimeoutTask: Task<Void, Never>?
    /// When the server last sent a frame (or finish began). The idle timer
    /// measures silence from here, so a frame extends the window without
    /// replacing the timer.
    private var lastActivity = ContinuousClock.now
    private var finishSendTask: Task<Void, Never>?
    private var keepalive: VoiceSocketKeepalive?
    private let keepaliveInterval: Duration
    /// The keepalive found the socket dead after audio arrived, before
    /// finish(): the audio already received keeps playing, and finish()
    /// fails at once instead of waiting out the idle window.
    private var pathLost = false
    /// How long the stream may stay silent after `finish()` before it is
    /// judged dead. An idle window, not a total deadline: a long reply is
    /// still being synthesized well past any fixed budget (Read Aloud sends
    /// the whole message at once, so its synthesis runs entirely after
    /// finish), and a total deadline cut it off mid-sentence (#303).
    /// This window holds until the first audio: a stream that stays quiet
    /// that long goes to the one-shot fallback.
    private let finishIdleTimeout: Duration
    /// The idle window once audio has arrived. Longer, because a slow
    /// speech backend (Kokoro on a CPU) can pause well past 20 s between
    /// sentences and then carry on (issue 4815), and a dead path no longer
    /// rests on it: the keepalive reports that as a lost connection.
    private let afterAudioIdleTimeout: Duration

    init(
        task: any HermesSpeechSocket,
        traceRun: Int? = nil,
        finishIdleTimeout: Duration = .seconds(20),
        afterAudioIdleTimeout: Duration = .seconds(60),
        keepaliveInterval: Duration = VoiceSocketKeepalive.interval,
        fallback: @escaping @MainActor (String) async throws -> Data,
        onStart: @escaping @MainActor (Double) throws -> Void,
        onPCM16: @escaping @MainActor (Data, Double) throws -> Void,
        onEncodedAudio: @escaping @MainActor (Data) async throws -> Void
    ) {
        self.task = task
        self.traceRun = traceRun ?? LiveCallTrace.readAloud.run
        self.finishIdleTimeout = finishIdleTimeout
        self.afterAudioIdleTimeout = afterAudioIdleTimeout
        self.keepaliveInterval = keepaliveInterval
        self.fallback = fallback
        self.onStart = onStart
        self.onPCM16 = onPCM16
        self.onEncodedAudio = onEncodedAudio
        receiveTask = Task { [weak self] in await self?.receiveLoop() }
        startKeepalive()
    }

    deinit {
        finishTimeoutTask?.cancel()
        finishSendTask?.cancel()
        receiveTask?.cancel()
        task.cancel(with: .goingAway, reason: nil)
    }

    func append(_ text: String) async throws {
        guard !terminal else { throw terminalError ?? CancellationError() }
        guard !text.isEmpty else { return }
        allText += text
        if fallbackMode { return }
        do {
            try await sendJSON(["text": text])
        } catch {
            if cancelledByClient { throw CancellationError() }
            if terminal { throw terminalError ?? error }
            if receivedPCM { throw error }
            // The socket never carried speech (a refused handshake or an
            // early drop). The text is already in allText, so finish() plays
            // the one-shot /api/audio/speak fallback instead of failing the
            // turn. The receive loop races this same failure, so whichever
            // side sees it first, the result is fallback mode.
            fallbackMode = true
            keepalive?.stop()
            task.cancel(with: .goingAway, reason: nil)
        }
    }

    func finish() async throws -> Bool {
        guard !terminal else {
            if let terminalError { throw terminalError }
            return receivedPCM
        }
        finishRequested = true
        return try await withCheckedThrowingContinuation { continuation in
            completed = continuation
            if pathLost {
                complete(.failure(Self.pathLostError))
                task.cancel(with: .goingAway, reason: nil)
                return
            }
            armFinishIdleTimeout()
            finishSendTask = Task { [weak self] in
                guard let self else { return }
                do {
                    guard !self.cancelledByClient, !self.terminal else { return }
                    if self.fallbackMode {
                        _ = try await self.playFallback()
                    } else {
                        try await self.sendJSON(["done": true])
                        if !Task.isCancelled { self.finishSendTask = nil }
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    guard !self.cancelledByClient, !self.terminal else { return }
                    if self.receivedPCM { self.complete(.failure(error)) }
                    else {
                        self.fallbackMode = true
                        // A fallback that already ran (its clip stopped while
                        // it was being remuxed) won't run again, and the idle
                        // timer skips while one is attempted, so finish()
                        // must end here rather than wait for the user.
                        let fallbackAlreadyRan = self.fallbackAttempted
                        do { _ = try await self.playFallback() }
                        catch { self.complete(.failure(error)) }
                        if fallbackAlreadyRan, !self.terminal {
                            self.complete(.failure(error))
                        }
                    }
                }
            }
        }
    }

    /// Starts the post-finish idle timer: it fires only once the server has
    /// sent nothing for the whole window, measured from the latest frame.
    /// The window is the longer one once audio has arrived.
    private func armFinishIdleTimeout() {
        finishTimeoutTask?.cancel()
        lastActivity = .now
        finishTimeoutTask = Task { [weak self] in
            while true {
                guard let deadline = self.map({ $0.lastActivity + $0.idleWindow }) else { return }
                do { try await Task.sleep(until: deadline, clock: .continuous) }
                catch { return }
                guard let self, !self.terminal, !self.cancelledByClient else { return }
                if ContinuousClock.now - self.lastActivity >= self.idleWindow { break }
            }
            guard let self, !self.terminal, !self.cancelledByClient else { return }
            // A fallback already in flight owns the outcome (its request has
            // its own timeout); cancelling it here would leave finish()
            // waiting forever.
            if self.fallbackAttempted { return }
            if self.receivedPCM {
                self.complete(.failure(VoiceAudioError.unavailable(AppLocalization.string("Hermes speech streaming timed out.", table: .voice))))
            } else {
                self.fallbackMode = true
                // A send of {done:true} can remain suspended even after
                // the stream timeout. Retire it before scheduling the
                // fallback task, otherwise its occupied slot prevents
                // fallback audio from ever starting.
                self.finishSendTask?.cancel()
                self.finishSendTask = nil
                self.startFallbackIfNeeded()
            }
        }
    }

    private var idleWindow: Duration {
        receivedPCM ? afterAudioIdleTimeout : finishIdleTimeout
    }

    func cancel() {
        guard !cancelledByClient else { return }
        cancelledByClient = true
        keepalive?.stop()
        finishTimeoutTask?.cancel()
        finishTimeoutTask = nil
        finishSendTask?.cancel()
        finishSendTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        task.cancel(with: .goingAway, reason: nil)
        complete(.failure(CancellationError()))
    }

    /// The keepalive found the socket dead: its path dropped without a
    /// close, so neither a send nor the receive would have failed (#787).
    /// Before any audio the reply goes to the one-shot fallback, as for any
    /// early drop. After audio the rest of it is lost; the stream fails
    /// when finish() is asked for, not mid-playback.
    private func socketWentSilent() {
        guard !terminal, !cancelledByClient, !fallbackMode else { return }
        if receivedPCM {
            guard finishRequested else {
                pathLost = true
                return
            }
            complete(.failure(Self.pathLostError))
            task.cancel(with: .goingAway, reason: nil)
            return
        }
        fallbackMode = true
        // A {done:true} send on the dead socket may never return; retire
        // it so the fallback can take its slot (as the idle timeout does).
        finishSendTask?.cancel()
        finishSendTask = nil
        task.cancel(with: .goingAway, reason: nil)
        startFallbackIfNeeded()
    }

    private func startKeepalive() {
        keepalive = VoiceSocketKeepalive(socket: task, interval: keepaliveInterval) { [weak self] in
            self?.socketWentSilent()
        }
    }

    /// Not a timeout: the stream heard nothing back from a dead path.
    private static var pathLostError: Error {
        VoiceAudioError.unavailable(AppLocalization.string("Lost the connection to Hermes speech.", table: .voice))
    }

    private func sendJSON(_ object: [String: Any]) async throws {
        let data = try JSONSerialization.data(withJSONObject: object)
        guard let string = String(data: data, encoding: .utf8) else { throw VoiceAudioError.unavailable(AppLocalization.string("Could not encode speech request.", table: .voice)) }
        // Hermes uses receive_json(), so these must be WebSocket text frames.
        try await task.send(.string(string))
    }

    private func receiveLoop() async {
        do {
            while !Task.isCancelled {
                let message = try await task.receive()
                lastActivity = .now
                keepalive?.heard()
                if pathLost {
                    // A frame after the keepalive judged the path dead: it
                    // came back. The keepalive stopped itself when it fired,
                    // so watch the socket again, or a second death before
                    // finish() waits out the whole idle window.
                    // A stream already finished or cancelled has nothing
                    // left to watch: its keepalive would outlive it.
                    pathLost = false
                    if !terminal, !cancelledByClient { startKeepalive() }
                }
                switch message {
                case .data(let data):
                    if let control = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        try handleControl(control)
                    } else if !data.isEmpty {
                        try emitPCM(data)
                    }
                case .string(let string):
                    guard let data = string.data(using: .utf8),
                          let control = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                    try handleControl(control)
                @unknown default:
                    continue
                }
            }
        } catch is CancellationError {
            keepalive?.stop()
            guard !terminal, !cancelledByClient else { return }
            if !receivedPCM { fallbackMode = true; startFallbackIfNeeded() }
        } catch {
            keepalive?.stop()
            guard !terminal, !cancelledByClient else { return }
            if !receivedPCM { fallbackMode = true; startFallbackIfNeeded() }
            else { complete(.failure(error)) }
        }
    }

    private func handleControl(_ object: [String: Any]) throws {
        guard !terminal, !cancelledByClient else { return }
        switch object["type"] as? String {
        case "start":
            sampleRate = object["sample_rate"] as? Double ?? object["sampleRate"] as? Double ?? 24_000
            if !started { try onStart(sampleRate); started = true }
        case "end":
            complete(.success(receivedPCM))
        case "fallback":
            // After audio the part already played can't be spoken again:
            // the reply fails now rather than waiting out the idle window.
            if receivedPCM {
                complete(.failure(DashboardTicketBridgeError.requestFailed(AppLocalization.string("Hermes speech stream failed.", table: .voice))))
                task.cancel(with: .goingAway, reason: nil)
                return
            }
            fallbackMode = true
            keepalive?.stop()
            task.cancel(with: .goingAway, reason: nil)
            startFallbackIfNeeded()
        case "error":
            let message = (object["message"] as? String).map(HermesSpeechFailure.message)
            complete(.failure(DashboardTicketBridgeError.requestFailed(message ?? AppLocalization.string("Hermes speech stream failed.", table: .voice))))
        default:
            break
        }
    }

    private func emitPCM(_ data: Data) throws {
        guard !terminal, !cancelledByClient else { return }
        if !started { try onStart(sampleRate); started = true }
        try onPCM16(data, sampleRate)
        receivedPCM = true
        if sampleRate > 0 { receivedSeconds += Double(data.count / 2) / sampleRate }
    }

    private func playFallback() async throws -> Bool {
        guard !cancelledByClient, !terminal else { throw CancellationError() }
        guard !receivedPCM else { return true }
        guard !fallbackAttempted else { return false }
        fallbackAttempted = true
        LiveCallTrace.readAloud.note("Hermes speech stream sent no audio: asking for the reply as one clip", run: traceRun)
        let data = try await fallback(allText)
        guard !cancelledByClient, !terminal else { throw CancellationError() }
        try await onEncodedAudio(data)
        guard !cancelledByClient, !terminal else { throw CancellationError() }
        complete(.success(false))
        return false
    }

    private func startFallbackIfNeeded() {
        guard !terminal, !cancelledByClient, finishRequested, !fallbackAttempted, finishSendTask == nil else { return }
        finishSendTask = Task { [weak self] in
            guard let self else { return }
            do { _ = try await self.playFallback() }
            catch {
                guard !self.cancelledByClient, !self.terminal else { return }
                self.complete(.failure(error))
            }
        }
    }

    private func complete(_ result: Result<Bool, Error>) {
        guard !terminal else { return }
        terminal = true
        keepalive?.stop()
        finishTimeoutTask?.cancel()
        finishTimeoutTask = nil
        finishSendTask?.cancel()
        finishSendTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        task.cancel(with: .goingAway, reason: nil)
        if case .failure(let error) = result { terminalError = error }
        let outcome = switch result {
        case .success: "ended"
        case .failure(let error): error is CancellationError ? "cancelled" : "failed (\(String(describing: type(of: error))))"
        }
        LiveCallTrace.readAloud.note("Hermes speech \(outcome) after \(String(format: "%.1f", receivedSeconds)) s of streamed audio", run: traceRun)
        let continuation = completed
        completed = nil
        continuation?.resume(with: result)
    }
}

/// Hermes passes its speech provider's error through as is, which can be
/// a whole library exception: for Edge TTS that includes the Microsoft URL
/// with its client token. People see what went wrong and what to do; links
/// and tokens never reach the screen.
enum HermesSpeechFailure {
    static func message(_ raw: String) -> String {
        let lowered = raw.lowercased()
        let isEdge = lowered.contains("(edge)") || lowered.contains("speech.platform.bing.com")
        // The handshake status as aiohttp words it ("403, message=…"), or
        // spelled out; not any 401/403 that happens to be in the text.
        let refusal = #"\b40[13],|\b(status|code|http)\W{0,3}40[13]\b|\b40[13] (forbidden|unauthorized)"#
        if isEdge, lowered.range(of: refusal, options: .regularExpression) != nil {
            // Microsoft changes Edge's read-aloud handshake from time to
            // time and refuses older edge-tts releases (7.2.x stopped working
            // in October 2026; 7.3.0 follows the new one).
            return AppLocalization.string("Microsoft turned away Edge TTS because the edge-tts package on your Hermes host is out of date. Update it there (pip install -U edge-tts) and restart Hermes, or choose another speech provider in Settings > Voice.", table: .voice)
        }
        return cleaned(raw)
    }

    /// The text without links (and whatever query they carry), Python's
    /// `url='…'` wrapper, or more than one short paragraph.
    static func cleaned(_ raw: String) -> String {
        var text = raw
        for pattern in [#",?\s*(?<![\w-])url=(['"]).*?\1"#, #"\b(?:wss?|https?)://\S+"#] {
            text = text.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        text = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard text.count > 240 else { return text.isEmpty ? AppLocalization.string("Hermes speech stream failed.", table: .voice) : text }
        return String(text.prefix(240)) + "…"
    }
}
