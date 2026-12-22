//
//  GeminiLiveSessionControlling.swift
//  Conduit and the Conduit Watch app
//
//  The seam a live voice conversation drives its session through: Gemini
//  Live's own, or Grok Live's (xAI's events read as Gemini Live's), on
//  the iPhone and on the Watch alike.
//

import Foundation

@MainActor
protocol GeminiLiveSessionControlling: AnyObject {
    var onEvent: (@MainActor (GeminiLiveProtocol.ServerEvent) -> Void)? { get set }
    var onStateChange: (@MainActor (GeminiLiveSession.State) -> Void)? { get set }
    var onConnectionReplaced: (@MainActor () -> Void)? { get set }
    /// A new server session replaced one Google wouldn't resume, so the
    /// model lost the conversation (see `GeminiLiveSession.onFreshSession`).
    var onFreshSession: (@MainActor (_ cause: WatchRejoin.Cause) -> Void)? { get set }
    var isReady: Bool { get }
    /// True when this connection runs a provider's own agent (Live > Local):
    /// the model on the front decides and Hermes works behind it, so what
    /// Hermes finds out later is news to the call. False when Hermes answers
    /// each utterance itself.
    var runsAgentTurns: Bool { get }
    /// Changes whenever a new connection takes over; calls made before
    /// the change can't be answered after it.
    var connectionGeneration: Int { get }
    /// The session's state, for logs.
    var stateDescription: String { get }
    /// True when each input transcription is a whole finished utterance
    /// (Grok Live's come once the user stopped), so it needn't end like a
    /// sentence to count as finished. Gemini's arrive in pieces.
    var transcribesWholeUtterances: Bool { get }
    /// Whether the ready connection's model thinks (a Thinking level that
    /// model takes). The tool bridge follows it: a thinking model is
    /// answered once a job runs, a fast one holds the call. nil for
    /// sessions that leave the bridge as it was set up (Grok, Local).
    var connectionThinks: Bool? { get }
    /// Whether the connected model takes a photo from the call screen's
    /// Camera: every one but the Bailian Token Plan's voice-only qwen-audio.
    var takesPhotos: Bool { get }
    func start()
    func stop()
    /// `onSent` runs once the socket took the message; `onFailure` when it
    /// never reached the socket.
    func send(_ message: LiveVoiceClientMessage, onSent: (@MainActor () -> Void)?, onFailure: (@MainActor () -> Void)?)
    func sendPrivate(_ message: LiveVoiceClientMessage, permitted: @escaping @MainActor () -> Bool, onFailure: (@MainActor () -> Void)?)
    /// The user stopped the reply (the Interrupt button): the server stops
    /// it too. A requirement, so the controller's call reaches Local Live's.
    func cancelResponse()
}

extension GeminiLiveSessionControlling {
    // Local Live has no private context lane.
    func sendPrivate(_ message: LiveVoiceClientMessage, permitted: @escaping @MainActor () -> Bool, onFailure: (@MainActor () -> Void)?) { onFailure?() }
    var connectionGeneration: Int { 0 }
    /// Sessions that never resume (Grok Live) never start one fresh, so
    /// setting this on them does nothing, on purpose.
    var onFreshSession: (@MainActor (_ cause: WatchRejoin.Cause) -> Void)? {
        get { nil }
        set {}
    }
    var stateDescription: String { "" }
    var transcribesWholeUtterances: Bool { false }
    var connectionThinks: Bool? { nil }
    var takesPhotos: Bool { true }
    /// Only Local Live has a mode of its own; every other session here is
    /// the live model itself.
    var runsAgentTurns: Bool { false }
    /// Only Local Live tells its server: the user's own speech server may
    /// keep its microphone shut until the reply it sent has played (#1325).
    /// Gemini's has no such message, and xAI and Qwen hear the user over
    /// their own reply, so what plays here is all that stops.
    func cancelResponse() {}
    func send(_ message: LiveVoiceClientMessage) { send(message, onSent: nil, onFailure: nil) }
    func send(_ message: LiveVoiceClientMessage, onFailure: (@MainActor () -> Void)?) {
        send(message, onSent: nil, onFailure: onFailure)
    }
}

extension GeminiLiveSession: GeminiLiveSessionControlling {
    var stateDescription: String { "\(state)" }
    var connectionThinks: Bool? { thinkingConnection }
}
