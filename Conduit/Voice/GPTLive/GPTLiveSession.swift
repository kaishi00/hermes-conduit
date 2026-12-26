//
//  GPTLiveSession.swift
//  Conduit
//
//  One GPT-Live call: the WebRTC offer goes to the Hermes host, which
//  starts the call on the path the profile chose (the ChatGPT subscription
//  or the host's API key) and returns GPT-Live's answer; the session is
//  ready once GPT-Live reports `session.started` on the data channel.
//  GPT-Live can't take a new offer on a call it already answered, so a
//  ready call whose connection is lost ends `.dropped`, and the controller
//  opens a new session for the same call with the conversation so far as
//  its history (issue 3874), as Grok Live reconnects as a new xAI session.
//

import Foundation
import OSLog

private let gptLiveLogger = Logger(subsystem: "com.milim.relay", category: "GPTLive")

@MainActor
final class GPTLiveSession {
    /// Only raised by the bridge's pre-dispatch gate, never for an HTTP
    /// error. An offer that may have left the device must not be repeated.
    struct UnsentBriefingChanged: Error {}
    typealias Briefing = (text: String, closing: String, revision: UUID)

    enum State: Equatable {
        case idle
        case connecting
        case ready
        /// A ready call's connection was lost (WebRTC failed, or stayed
        /// interrupted past `reconnectGrace`): the peer is closed, and the
        /// call is the controller's to reconnect.
        case dropped
        case failed(String)
        case stopped
    }

    /// How long GPT-Live has, after the answer, to start the session. A
    /// WebRTC connection still negotiating then gets this long again, once:
    /// on cellular through a VPN, ICE alone can take 12 s (issue 4487).
    nonisolated static let startTimeout: Duration = .seconds(15)
    /// The least time session.started has once WebRTC connects: the
    /// session can only start over a connected peer, so a connection that
    /// came up late isn't failed a moment later (issue 4487, connected at
    /// 11.6 s and failed at 15 s).
    nonisolated static let startAfterConnect: Duration = .seconds(10)
    /// How long a call may stay in WebRTC's temporary `.disconnected`
    /// state before it counts as lost and is reconnected as a new session.
    /// A network handoff that changed the phone's address (a cell handoff
    /// in a car) never comes back on its own, since GPT-Live takes no ICE
    /// restart, so a longer wait only lengthens the gap (issue 3874).
    nonisolated static let reconnectGrace: Duration = .seconds(6)

    private(set) var state: State = .idle {
        didSet { if state != oldValue { onStateChange?(state) } }
    }
    private(set) var sessionID: String?
    /// Set when the host did not start the call with the voice asked for.
    private(set) var voiceNote: String?
    /// True when the host already gave the model the briefing (see
    /// `GPTLiveSessionAnswer.briefingApplied`).
    private(set) var briefingApplied = false
    /// What of the briefing the host couldn't fit, sent after the start (see
    /// `GPTLiveSessionAnswer.briefingRest`).
    private var pendingBriefingRest: String?
    private var postedMemoryRevision: UUID?
    /// The rules after memory, as the posted briefing carried them.
    private var postedClosing: String?
    var briefingRest: String? { remainingBriefing?.text }
    /// True when `briefingRest` is the closing rules written again after
    /// consent changed, not what the host left over: its size isn't the
    /// size the host reported.
    var briefingRestRebuilt: Bool { remainingBriefing?.rebuilt == true }

    private var remainingBriefing: (text: String, rebuilt: Bool)? {
        guard let pendingBriefingRest else { return nil }
        // A partial response may contain text from before opt-out. Never
        // append that tail after consent changed; rebuild the safe rules.
        if let current = currentBriefing?(), current.revision != postedMemoryRevision {
            let closing = current.closing
            // Rules that changed since (a question newly waiting) go whole,
            // even when their end still matches: the change may be in the
            // part the host already seeded (issue 5161).
            guard closing == postedClosing else { return (closing, true) }
            // The notifier normally seeds the language rule with the prefix
            // and trims the remaining body. Older hosts can include it last.
            // Compare bytes, not canonically equivalent Unicode strings.
            if closing.utf8.suffix(pendingBriefingRest.utf8.count).elementsEqual(pendingBriefingRest.utf8) {
                return (pendingBriefingRest, false)
            }
            if let language = closing.range(of: "\nLanguage: ", options: .backwards) {
                let body = closing[..<language.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                if body.utf8.suffix(pendingBriefingRest.utf8.count).elementsEqual(pendingBriefingRest.utf8) {
                    return (pendingBriefingRest, false)
                }
            }
            return (closing, true)
        }
        return (pendingBriefingRest, false)
    }
    /// The profile's voice instructions, sent with the briefing after the
    /// start (see `GPTLiveSessionAnswer.voiceInstructions`).
    private(set) var voiceInstructions: String?
    /// True when the host made the model speak first: a greeting, or a call
    /// Hermes placed (#544).
    private(set) var greetingApplied = false
    /// The path the host confirmed it billed this call on.
    private(set) var billing: GPTLiveBilling = .subscription
    /// Ends this session's billing on the host, once, as it's torn down.
    private var release: GPTLiveRelease?
    /// Whether the host answered this call's session request, so `billing`
    /// is the path it confirmed rather than the default.
    private var answered = false
    /// When the host answered, so a call ended while it connects says how
    /// long it waited for GPT-Live (a trace that stopped at "Host answered"
    /// read like a stall when the user had hung up a moment later).
    private var answeredAt: Date?
    /// WebRTC's connection came up for this call (traced once).
    private var peerConnected = false
    /// When the start watchdog fails the call, unless session.started
    /// comes first.
    private var startDeadline: ContinuousClock.Instant?
    /// The start window was already lengthened once for a WebRTC
    /// connection still negotiating.
    private var startWaitExtended = false
    /// The event set the call speaks: the GA events on the API key or on
    /// Codex's GA endpoint, else the frameless ones (issue 2236).
    private(set) var dialect: GPTLiveProtocol.Dialect = .frameless
    /// True when the latest `.failed` state came from a terminal host refusal
    /// (HTTP 429 daily cap, 401/403, billing mismatch, mode unavailable) that
    /// should not be retried by reconnect.
    private(set) var isLastFailureTerminal = false
    /// Builds the GA events' missing `turn.done`s.
    private var turns = GPTLiveProtocol.TurnAssembler(keepsUserTurnAcrossAssistantSpeech: true)
    private var assistantQuietTask: Task<Void, Never>?
    private var userQuietTask: Task<Void, Never>?
    private let waitForUserQuiet: @MainActor () async throws -> Void

    /// The call's end phrases, set before `start()`.
    var endPhrases: [String] = []

    var onEvent: (@MainActor (GPTLiveProtocol.ServerEvent) -> Void)?
    /// A step for the call trace (#1611): kinds, sizes and flags only,
    /// never what the briefing, the user or the model said.
    var onTrace: (@MainActor (String) -> Void)?
    var onStateChange: (@MainActor (State) -> Void)?
    /// The call's audio paused for another sound or came back.
    var onAudioPaused: (@MainActor (Bool) -> Void)?

    private let client: GPTLiveSessionProviding
    private let history: [[String: Any]]
    /// The voice for this call; nil keeps the host's configured voice.
    private let voice: String?
    /// Conduit's rules for this call, offered to the host with the offer.
    private let briefing: String?
    private let currentBriefing: (@MainActor () -> Briefing)?
    /// The greeting the user asked for when the call connects (#290).
    private let greeting: String?
    /// A call Hermes placed: the host makes the model open it (#544).
    private let callOpening: Bool
    private let makePeer: @MainActor () -> GPTLivePeer
    /// A reconnect's session: its audio waits for `resumeAudio()`, while
    /// the controller keeps what the user says until it's ready.
    private let holdsAudio: Bool
    private let startTimeout: Duration
    private let startAfterConnect: Duration
    private let reconnectGrace: Duration
    private var peer: GPTLivePeer?
    /// Kept across peers so a mute set before the call connects (a muted
    /// call from Hermes) reaches the microphone before it captures.
    private var isMicrophoneEnabled = true
    private var connectTask: Task<Void, Never>?
    private var startWatchdog: Task<Void, Never>?
    /// Runs while the connection is interrupted; fails the call if it
    /// doesn't come back in time.
    private var reconnectWatchdog: Task<Void, Never>?
    private var initialCaptureAuthorization: WidgetInitialCaptureAuthorization?

    init(
        client: GPTLiveSessionProviding,
        history: [[String: Any]] = [],
        voice: String? = nil,
        briefing: String? = nil,
        currentBriefing: (@MainActor () -> Briefing)? = nil,
        greeting: String? = nil,
        callOpening: Bool = false,
        makePeer: @escaping @MainActor () -> GPTLivePeer = { WebRTCGPTLivePeer() },
        holdsAudio: Bool = false,
        startTimeout: Duration = GPTLiveSession.startTimeout,
        startAfterConnect: Duration = GPTLiveSession.startAfterConnect,
        reconnectGrace: Duration = GPTLiveSession.reconnectGrace,
        waitForUserQuiet: @escaping @MainActor () async throws -> Void = {
            try await Task.sleep(for: GPTLiveProtocol.TurnAssembler.userQuietInterval)
        }
    ) {
        self.client = client
        self.history = history
        self.voice = voice
        self.briefing = briefing
        self.currentBriefing = currentBriefing
        self.greeting = greeting
        self.callOpening = callOpening
        self.makePeer = makePeer
        self.holdsAudio = holdsAudio
        self.startTimeout = startTimeout
        self.startAfterConnect = startAfterConnect
        self.reconnectGrace = reconnectGrace
        self.waitForUserQuiet = waitForUserQuiet
    }

    var isReady: Bool { state == .ready }

    func start() {
        start(initialCaptureAuthorization: nil)
    }

    func start(initialCaptureAuthorization: WidgetInitialCaptureAuthorization?) {
        guard state == .idle || state == .stopped || state == .dropped || isFailed else { return }
        self.initialCaptureAuthorization = initialCaptureAuthorization
        sessionID = nil
        billing = .subscription
        answered = false
        answeredAt = nil
        peerConnected = false
        startDeadline = nil
        startWaitExtended = false
        dialect = .frameless
        isLastFailureTerminal = false
        turns = GPTLiveProtocol.TurnAssembler(keepsUserTurnAcrossAssistantSpeech: true, endPhrases: endPhrases)
        state = .connecting
        let peer = makePeer()
        self.peer = peer
        if !isMicrophoneEnabled { peer.setMicrophoneEnabled(false) }
        if holdsAudio { peer.holdAudio() }
        peer.onMessage = { [weak self, weak peer] text in
            guard let self, let peer, self.peer === peer else { return }
            self.received(text)
        }
        peer.onDisconnected = { [weak self, weak peer] in
            guard let self, let peer, self.peer === peer else { return }
            self.connectionLost()
        }
        peer.onConnectionInterrupted = { [weak self, weak peer] interrupted in
            guard let self, let peer, self.peer === peer else { return }
            self.connectionInterrupted(interrupted, peer: peer)
        }
        peer.onConnected = { [weak self, weak peer] in
            // Not gated on `.connecting`: session.started can land first,
            // as both cross to the main actor in their own tasks.
            guard let self, let peer, self.peer === peer, !self.peerConnected else { return }
            self.peerConnected = true
            self.onTrace?("WebRTC connected")
            // A connection that came up late still gets its time to start.
            if self.state == .connecting, let deadline = self.startDeadline {
                let floor = ContinuousClock.now + self.startAfterConnect
                if floor > deadline { self.armStartWatchdog(peer, until: floor) }
            }
        }
        peer.onAudioPaused = { [weak self, weak peer] paused in
            guard let self, let peer, self.peer === peer, self.state == .ready || self.state == .connecting else { return }
            self.onAudioPaused?(paused)
        }
        connectTask = Task { [weak self] in await self?.connect(peer) }
    }

    /// Ends the call now: GPT-Live is told (`session.close`, best effort)
    /// and the peer closes without waiting for its answer. The controller
    /// only ends a call once the goodbye has played, so nothing is left to
    /// wait for.
    func stop() {
        guard state != .stopped else { return }
        if state == .connecting { onTrace?(Self.endedWhileConnectingStep(answeredAt: answeredAt)) }
        if let peer, state == .ready {
            // Best effort: lets GPT-Live end its side cleanly.
            peer.send((try? GPTLiveProtocol.encode(GPTLiveProtocol.sessionCloseMessage())) ?? "")
        }
        tearDown()
        state = .stopped
    }

    /// Sends `text` as context appends (chunked). True once any of it went
    /// out, so a caller never sends it twice; false only when none did.
    /// Empty text has nothing to deliver and counts as delivered.
    @discardableResult
    func appendContext(_ text: String, channel: GPTLiveProtocol.Channel, delegationID: String?) -> Bool {
        appendContextReceipt(text, channel: channel, delegationID: delegationID).delivered
    }

    /// `appendContext`, saying how many pieces the data channel took: a send cut
    /// short mid-loop reports only those before the one it refused.
    func appendContextReceipt(_ text: String, channel: GPTLiveProtocol.Channel, delegationID: String?) -> (delivered: Bool, pieces: Int) {
        guard state == .ready, let peer else { return (false, 0) }
        let messages = GPTLiveProtocol.contextAppendMessages(text, channel: channel, delegationID: delegationID, dialect: dialect)
        guard !messages.isEmpty else { return (true, 0) }
        for (index, message) in messages.enumerated() {
            guard let encoded = try? GPTLiveProtocol.encode(message), peer.send(encoded) else {
                if index > 0 {
                    gptLiveLogger.error("GPT-Live context append cut short after \(index, privacy: .public) of \(messages.count, privacy: .public) chunks")
                    // So a "sent" step after it reads as partly sent.
                    onTrace?("Context cut short: \(index) of \(messages.count) pieces sent")
                }
                return (index > 0, index)
            }
        }
        return (true, messages.count)
    }

    func setMicrophoneEnabled(_ enabled: Bool) {
        isMicrophoneEnabled = enabled
        peer?.setMicrophoneEnabled(enabled)
    }

    func setSpeakerEnabled(_ enabled: Bool) {
        peer?.setSpeakerEnabled(enabled)
    }

    /// Lets a held peer's audio start (see `holdsAudio`).
    func resumeAudio() {
        peer?.resumeAudio()
    }

    // MARK: Connection

    private var isFailed: Bool {
        if case .failed = state { return true }
        return false
    }

    private func connect(_ peer: GPTLivePeer) async {
        var requestFailed = false
        do {
            guard isCurrent(peer), !Task.isCancelled else { return }
            guard initialCaptureAuthorization?.mayStartCapture != false else {
                initialCaptureAuthorization = nil
                fail(AppLocalization.string("WidgetLaunch.Expired"))
                return
            }
            // `makeOffer` starts the WebRTC audio session and microphone in
            // its synchronous prefix, before its first suspension. This is
            // the real capture boundary, not `start()`'s task scheduling.
            initialCaptureAuthorization?.captureDidStart()
            initialCaptureAuthorization = nil
            let offer = try await peer.makeOffer()
            guard isCurrent(peer) else { return }
            // Both startup and reconnect can suspend while making an offer.
            let current = currentBriefing?()
            postedMemoryRevision = current?.revision
            postedClosing = current?.closing
            let briefing = current?.text ?? self.briefing
            onTrace?(Self.requestStep(briefing: briefing, greeting: greeting, callOpening: callOpening, historyItems: history.count))
            let answer: GPTLiveSessionAnswer
            do {
                do {
                    answer = try await client.createSession(offer: offer, history: history, voice: voice, briefing: briefing, greeting: greeting, callOpening: callOpening)
                } catch is UnsentBriefingChanged {
                    // Cookies, page readiness or token renewal waited across
                    // revocation. Rebuild the unsent body, keeping the rules.
                    guard isCurrent(peer), let fresh = currentBriefing?(), fresh.revision != postedMemoryRevision else {
                        throw CancellationError()
                    }
                    postedMemoryRevision = fresh.revision
                    postedClosing = fresh.closing
                    onTrace?("Session request not sent: the briefing changed while it waited")
                    onTrace?(Self.requestStep(briefing: fresh.text, greeting: greeting, callOpening: callOpening, historyItems: history.count))
                    answer = try await client.createSession(offer: offer, history: history, voice: voice, briefing: fresh.text, greeting: greeting, callOpening: callOpening)
                }
            } catch {
                requestFailed = true
                if isCurrent(peer) { onTrace?("Session request failed") }
                throw error
            }
            guard isCurrent(peer) else {
                // Ended while the host was starting it.
                if let late = answer.release { client.release(late) }
                return
            }
            release = answer.release
            onTrace?(Self.answerStep(answer))
            sessionID = answer.sessionID
            billing = answer.billing
            answered = true
            answeredAt = Date()
            dialect = GPTLiveProtocol.Dialect(answer.billing, gaEvents: answer.gaEvents)
            // Codex's GA endpoint drops the instructions the request
            // carried (its session.started brings its own), so whatever the
            // host says, the briefing goes as an append once the call
            // starts (issue 2236).
            briefingApplied = answer.briefingApplied && !Self.dropsRequestBriefing(answer)
            pendingBriefingRest = briefingApplied ? answer.briefingRest : nil
            voiceInstructions = briefingApplied ? nil : answer.voiceInstructions
            greetingApplied = answer.greetingApplied
            voiceNote = Self.voiceNote(requested: voice, applied: answer.voice)
            try await peer.acceptAnswer(answer.sdp)
            guard isCurrent(peer) else { return }
            onTrace?("Answer applied: waiting for session.started")
        } catch {
            guard isCurrent(peer) else { return }
            // The request's own failure is already traced; this is the
            // WebRTC side (the offer or the answer), named by kind only.
            if !requestFailed { onTrace?("WebRTC setup failed") }
            isLastFailureTerminal = Self.isTerminalReconnectError(error)
            fail(UserFacingError.message(for: error))
            return
        }
        var deadline = ContinuousClock.now + startTimeout
        // Connected before the answer was applied: still its full time after.
        if peerConnected { deadline = max(deadline, ContinuousClock.now + startAfterConnect) }
        armStartWatchdog(peer, until: deadline)
    }

    /// Fails the call at `deadline` unless session.started comes first.
    private func armStartWatchdog(_ peer: GPTLivePeer, until deadline: ContinuousClock.Instant) {
        startDeadline = deadline
        startWatchdog?.cancel()
        startWatchdog = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            self?.startDeadlinePassed(peer)
        }
    }

    private func startDeadlinePassed(_ peer: GPTLivePeer) {
        guard isCurrent(peer), state == .connecting else { return }
        // WebRTC still negotiating, as on cellular through a VPN: one more
        // window for it to connect (issue 4487).
        if !peerConnected, !startWaitExtended {
            startWaitExtended = true
            onTrace?("WebRTC still connecting, waiting longer")
            armStartWatchdog(peer, until: ContinuousClock.now + startTimeout)
            return
        }
        gptLiveLogger.error("GPT-Live never reported session.started")
        onTrace?(peerConnected ? "No session.started in time" : "No WebRTC connection in time")
        fail(Self.notStartedMessage(voice: voice, billing: billing))
    }

    /// Whether an error from session creation is a terminal host/account
    /// refusal that reconnect should fail fast on instead of retrying.
    nonisolated static func isTerminalReconnectError(_ error: any Error) -> Bool {
        if let clientError = error as? GPTLiveClientError {
            return clientError.isTerminalReconnectFailure
        }
        if case DashboardTicketBridgeError.http(let status, let detail) = error {
            return status == 401 || status == 403 || GPTLiveClientError.isTerminalHostDetail(detail)
        }
        return false
    }

    /// Why a call never started. On the ChatGPT plan a voice the account
    /// doesn't offer gets its offer answered and then never connects, so a
    /// chosen voice is named as a likely cause (issue 2388).
    nonisolated static func notStartedMessage(voice: String?, billing: GPTLiveBilling) -> String {
        guard billing == .subscription, let voice, !voice.isEmpty else {
            return AppLocalization.string("GPT-Live didn't start the conversation. Try again.", table: .voice)
        }
        let name = GPTLiveVoice.displayName(voice)
        return AppLocalization.string("GPT-Live didn't start the conversation. If your ChatGPT plan doesn't offer the voice \(name), pick another in GPT-Live's settings.", table: .voice)
    }

    /// True for a ChatGPT-plan call on Codex's GA endpoint, which replaces
    /// whatever instructions the session request carried with its own.
    nonisolated static func dropsRequestBriefing(_ answer: GPTLiveSessionAnswer) -> Bool {
        answer.billing == .subscription && answer.gaEvents
    }

    /// Explains a chosen voice the host didn't use. Nil when none was asked
    /// for, or the host used it.
    nonisolated static func voiceNote(requested: String?, applied: String?) -> String? {
        guard let requested, !requested.isEmpty else { return nil }
        guard let applied else {
            return PluginUpdateAsk.text(AppLocalization.string("The Conduit plugin on your Hermes server didn't confirm the voice you chose. Update the plugin to pick a voice.", table: .voice),
                                        lead: AppLocalization.string("The Conduit plugin on your Hermes server didn't confirm the voice you chose.", table: .voice))
        }
        guard applied.lowercased() != requested.lowercased() else { return nil }
        return AppLocalization.string("Your Hermes server used the voice \(applied) instead of \(requested).", table: .voice)
    }

    // MARK: Call trace

    /// What the session request carried (#1611): the briefing's size and
    /// which of its parts were in it, never its text. The persona and
    /// memory are named by the blocks the briefing wraps them in.
    nonisolated static func requestStep(briefing: String?, greeting: String?, callOpening: Bool, historyItems: Int) -> String {
        let text = briefing ?? ""
        let briefingPart = text.isEmpty
            ? "no briefing"
            : "briefing \(text.unicodeScalars.count) characters"
                + " (persona \(text.contains("\n<hermes_persona>\n") ? "yes" : "no")"
                + ", memory \(text.contains("\n<hermes_memory>\n") ? "yes" : "no"))"
        let opening = callOpening ? "call from Hermes" : greeting == nil ? "waits for the user" : "greeting"
        return "Session request: \(briefingPart), \(opening), \(historyItems) history items"
    }

    /// What the host says it did with the request. "Applied" means the
    /// text was in the session the host sent (its instructions, or the
    /// subscription's seeded items), not that the model followed it; "cut
    /// to fit" means the host shortened the memory or persona for Codex's
    /// budget.
    nonisolated static func answerStep(_ answer: GPTLiveSessionAnswer) -> String {
        let builder = answer.source.map { $0 == "hermes" ? "built by Hermes" : "built by the plugin" } ?? "builder not reported"
        let path = answer.billing == .api ? "API key" : answer.billing == .nous ? "Nous credits" : answer.gaEvents ? "ChatGPT plan, GA events" : "ChatGPT plan"
        let applied = !answer.briefingApplied ? "no"
            : answer.briefingRest != nil ? "in part\(answer.briefingClipped ? ", cut to fit" : ""), \(answer.briefingRest?.unicodeScalars.count ?? 0) characters left for after the start"
            : answer.briefingClipped ? "yes, cut to fit" : "yes"
        return "Host answered: \(builder), \(path), briefing applied \(applied)"
            + ", opening applied \(answer.greetingApplied ? "yes" : "no")"
            + (traceCode(answer.voice).map { ", voice \($0)" } ?? "")
    }

    /// The call ended (a hang-up, or the user closed it) before GPT-Live
    /// started the session: how long after the host answered, or that the
    /// host never had.
    nonisolated static func endedWhileConnectingStep(answeredAt: Date?, now: Date = Date()) -> String {
        guard let answeredAt else { return "Ended before the host answered" }
        let seconds = max(0, now.timeIntervalSince(answeredAt))
        return "Ended while connecting, \(String(format: "%.1f", seconds)) s after the host answered"
    }

    /// An error code or voice name fit for the trace: a short identifier,
    /// or nothing.
    nonisolated static func traceCode(_ code: String?) -> String? {
        guard let code, !code.isEmpty, code.count <= 64,
              code.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-" || $0 == "." }) else { return nil }
        return code
    }

    private func isCurrent(_ peer: GPTLivePeer) -> Bool {
        !Task.isCancelled && self.peer === peer && state == .connecting
    }

    private func received(_ text: String) {
        guard let event = GPTLiveProtocol.decode(text) else { return }
        guard dialect == .ga else {
            process(event)
            return
        }
        let current = peer
        for assembled in turns.receive(event) {
            process(assembled)
            // A close or failure tore the call down: nothing after it is heard.
            guard peer != nil, peer === current else { return }
        }
        scheduleAssistantQuietFlush()
        if case .inputTranscript = event {
            scheduleUserQuietFlush()
        } else if !turns.hasOpenUserTurn {
            userQuietTask?.cancel()
            userQuietTask = nil
        }
    }

    private func scheduleAssistantQuietFlush() {
        assistantQuietTask?.cancel()
        assistantQuietTask = nil
        guard turns.hasOpenAssistantTurn, let current = peer else { return }
        assistantQuietTask = Task { [weak self, weak current] in
            do { try await Task.sleep(for: GPTLiveProtocol.TurnAssembler.quietInterval) } catch { return }
            // Replaced by a newer timer after the sleep ended: that one decides.
            guard !Task.isCancelled, let self, let current, self.peer === current else { return }
            self.assistantQuietTask = nil
            if let done = self.turns.flushAssistantTurn() { self.process(done) }
        }
    }

    /// Only user fragments start this timer again. Assistant speech can
    /// overlap the question without finishing it or extending its quiet wait.
    private func scheduleUserQuietFlush() {
        userQuietTask?.cancel()
        guard let current = peer else { return }
        let wait = waitForUserQuiet
        userQuietTask = Task { [weak self, weak current] in
            do { try await wait() } catch { return }
            guard !Task.isCancelled, let self, let current, self.peer === current else { return }
            self.userQuietTask = nil
            guard let done = self.turns.flushUserTurn() else { return }
            for event in [done] + self.turns.takeHeld() {
                self.process(event)
                guard self.peer === current else { return }
            }
        }
    }

    private func process(_ event: GPTLiveProtocol.ServerEvent) {
        switch event {
        case .sessionStarted(let id):
            if let id { sessionID = id }
            if state == .connecting {
                onTrace?("session.started")
                startWatchdog?.cancel()
                startWatchdog = nil
                startDeadline = nil
                state = .ready
            }
        case .error(let code, let message):
            // A late append after a close is expected noise.
            if code == "context_injection_incomplete" { return }
            gptLiveLogger.error("GPT-Live error: code=\(code ?? "", privacy: .public) message=\(message, privacy: .private)")
            // The code only: the message is the provider's own text.
            onTrace?("GPT-Live error\(Self.traceCode(code).map { ": \($0)" } ?? "")")
            if state == .connecting {
                fail(message.isEmpty
                    ? AppLocalization.string("GPT-Live didn't start the conversation. Try again.", table: .voice)
                    : AppLocalization.string("GPT-Live refused the conversation: \(message)", table: .voice))
                return
            }
        case .sessionClosed:
            onTrace?("GPT-Live closed the session")
            onEvent?(event)
            if state != .stopped, !isFailed {
                tearDown()
                state = .stopped
            }
            return
        default:
            break
        }
        onEvent?(event)
    }

    /// WebRTC dropped to `.disconnected`, which usually recovers: the call
    /// is kept for `reconnectGrace` and only then counted as lost.
    private func connectionInterrupted(_ interrupted: Bool, peer: GPTLivePeer) {
        let wasInterrupted = reconnectWatchdog != nil
        reconnectWatchdog?.cancel()
        reconnectWatchdog = nil
        guard state == .ready || state == .connecting else { return }
        if interrupted != wasInterrupted { onTrace?(interrupted ? "Connection interrupted" : "Connection back") }
        guard interrupted else { return }
        let grace = reconnectGrace
        reconnectWatchdog = Task { [weak self, weak peer] in
            do { try await Task.sleep(for: grace) } catch { return }
            guard let self, let peer, self.peer === peer else { return }
            self.reconnectWatchdog = nil
            gptLiveLogger.notice("GPT-Live connection didn't come back")
            self.connectionLost()
        }
    }

    private func connectionLost() {
        guard state == .ready || state == .connecting else { return }
        gptLiveLogger.notice("GPT-Live connection lost")
        onTrace?("Connection lost")
        // A call that was running is reconnected by the controller.
        if state == .ready {
            tearDown()
            state = .dropped
            return
        }
        // A call that never started is the same failure as the start watchdog's.
        // Before the answer the billing is only the default: no voice is named.
        fail(state == .connecting && answered
            ? Self.notStartedMessage(voice: voice, billing: billing)
            : AppLocalization.string("The GPT-Live connection was lost.", table: .voice))
    }

    private func fail(_ message: String) {
        tearDown()
        state = .failed(message)
    }

    private func tearDown() {
        connectTask?.cancel()
        connectTask = nil
        startWatchdog?.cancel()
        startWatchdog = nil
        startDeadline = nil
        reconnectWatchdog?.cancel()
        reconnectWatchdog = nil
        assistantQuietTask?.cancel()
        assistantQuietTask = nil
        userQuietTask?.cancel()
        userQuietTask = nil
        peer?.onMessage = nil
        peer?.onDisconnected = nil
        peer?.onConnectionInterrupted = nil
        peer?.onConnected = nil
        peer?.onAudioPaused = nil
        peer?.close()
        peer = nil
        if let release { client.release(release) }
        release = nil
    }
}
