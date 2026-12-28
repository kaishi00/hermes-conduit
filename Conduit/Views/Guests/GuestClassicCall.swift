import AVFAudio
import Combine
import Speech
import SwiftUI

/// Classic is a conversation in the guest chat, not an owner VoiceGateway.
/// Only a final transcription leaves the device; only a reconciled reply is spoken.
@MainActor
final class GuestClassicCall: ObservableObject {
    private enum CallError: Error { case speechPermissionDenied, interrupted }
    enum Phase { case ready, connecting, listening, muted, waiting, speaking, failed }
    @Published private(set) var phase: Phase = .ready
    /// Why the call isn't on, when nobody here hung up: `overText` says it.
    @Published private(set) var reason: String?
    /// Why the call failed is in the chat: the host refused the turn, or its reply failed.
    var failedInChat: Bool { reason == "in_chat" }
    /// The last reply's voice stopped before its end.
    @Published private(set) var readbackCut = false
    private var marker: String?
    private var work: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var capture: AudioCaptureService?
    private let makeCapture: @MainActor () -> AudioCaptureService
    private let recognition: DeviceSpeechTranscriptionService
    private let readout: GuestReadout
    private let allowed: @MainActor () -> Bool
    private let audio: VoiceAudioSessionCoordinator
    /// This device's one guest call: held from the start to the end.
    private var claim: VoiceAudioLease?
    private var watching: AnyCancellable?
    /// Whether another app (Siri, a phone call) has the sound: a reply that comes meanwhile stays in the chat, unread.
    var isSoundTaken: @MainActor () -> Bool = { false }
    /// The reply landed while it was taken, also when the sound is back by the time the call gets to it.
    private var unread = false
    /// Mute came while the microphone was closed: a reply is still read, and the next turn begins muted without
    /// opening it, also when Stop cuts the reply short. `listen` takes it, so the work under way goes on.
    private(set) var mutesNext = false

    init(makeCapture: @escaping @MainActor () -> AudioCaptureService = { AVAudioCaptureService() },
         recognition: DeviceSpeechTranscriptionService? = nil,
         makeSynthesizer: @escaping @MainActor () -> OnDeviceSpeechSynthesizing = { SystemSpeechSynthesizer() },
         playback: SpeechPlaybackService? = nil,
         allowed: @escaping @MainActor () -> Bool = {
             AVAudioApplication.shared.recordPermission == .granted && SFSpeechRecognizer.authorizationStatus() == .authorized
         },
         audio: VoiceAudioSessionCoordinator? = nil) {
        self.makeCapture = makeCapture
        self.recognition = recognition ?? AppleOnDeviceSpeechTranscriber(usePersonalVocabulary: false)
        self.readout = GuestReadout(makeSynthesizer: makeSynthesizer, playback: playback)
        self.allowed = allowed
        self.audio = audio ?? .shared
    }

    /// `asksPermission`: false where nobody can answer the system's question (the phone is away while driving).
    func start(_ model: GuestChatModel, asksPermission: Bool = true) {
        guard phase == .ready || phase == .failed else { return }
        reason = nil
        mutesNext = false
        // A chat opened before the bot was shared anew belongs to the old sharing.
        guard !model.sharingEnded else { return fail("access_changed") }
        guard asksPermission || allowed() else { return fail("no_permission") }
        claim = audio.claimGuestCall { [weak self] in self?.fail("replaced") }
        guard claim != nil else { return fail("other_call") }
        phase = .connecting
        watching = model.session.callMustEnd(bot: model.bot.id).sink { [weak self] in self?.fail($0) }
        guard phase == .connecting else { return }
        work = Task {
            do {
                let binding = try await model.session.classicGrant(bot: model.bot.id)
                try Task.checkCancellation()
                marker = binding
                guard await recognition.requestPermission() else { throw CallError.speechPermissionDenied }
                try Task.checkCancellation()
                monitor = Task {
                    do {
                        while true {
                            try await Task.sleep(for: .seconds(10))
                            // A missing receipt already retries in GuestSession. Never
                            // extend capture beyond that on an unverified grant.
                            try await check(model)
                        }
                    } catch { if !Task.isCancelled { fail(error) } }
                }
                listen(model)
            } catch { if !Task.isCancelled { fail(error) } }
        }
    }

    private func check(_ model: GuestChatModel) async throws {
        let fresh = try await model.session.classicGrant(bot: model.bot.id)
        try Task.checkCancellation()
        guard marker == fresh else { throw GuestRequestError(code: "access_changed") }
        guard model.session.isLive, !model.closed else { throw CancellationError() }
    }

    func mute() {
        switch phase {
        case .listening: break
        case .connecting, .waiting, .speaking: return mutesNext = true
        case .ready, .muted, .failed: return
        }
        work?.cancel()
        capture?.stop()
        capture = nil
        phase = .muted
    }

    func resume(_ model: GuestChatModel) {
        guard phase == .muted || phase == .speaking else { return }
        work?.cancel()
        readout.stop()
        listen(model)
    }

    func end() { stop(.ready) }

    private func fail(_ error: Error) {
        if error is GuestChatModel.ClassicTurnFailed { return fail("in_chat") }
        // Siri or a phone call took the microphone: nothing is wrong, and the same chat can be called again.
        if case CallError.interrupted = error { return fail("interrupted") }
        let code = (error as? GuestRequestError)?.code ?? ""
        fail(["not_yours", "revoked", "stale_bot", "access_changed"].contains(code) ? code : "failed")
    }

    private func fail(_ why: String) {
        stop(.failed)
        reason = why
    }

    /// Why the call isn't on, in the guest's words.
    static func overText(_ reason: String?) -> String {
        switch reason {
        case "in_chat":
            return AppLocalization.string("Call stopped. The reason is in the chat.", table: .rooms)
        case nil, "failed", "no_permission":
            return AppLocalization.string("Call stopped. Check bot access, host version, microphone and offline speech.", table: .rooms)
        case let reason?:
            return GuestLiveCall.overText(reason, sent: false)
        }
    }

    private func stop(_ phase: Phase) {
        watching = nil
        monitor?.cancel()
        monitor = nil
        work?.cancel()
        work = nil
        marker = nil
        capture?.stop()
        capture = nil
        recognition.cancel()
        readout.stop()
        readbackCut = false
        if let claim { audio.releaseGuestCall(claim) }
        claim = nil
        reason = nil
        self.phase = phase
    }

    private func listen(_ model: GuestChatModel) {
        phase = .connecting
        work = Task {
            do {
                try Task.checkCancellation()
                let mic = makeCapture()
                guard await mic.requestPermission() else { throw VoiceAudioError.microphonePermissionDenied }
                try Task.checkCancellation()
                try await check(model)
                guard let marker, !model.sending, model.runningTurn == nil else { throw CancellationError() }
                if mutesNext {
                    mutesNext = false
                    phase = .muted
                    return
                }
                capture = mic
                try audio.keepingGuestCall { try mic.startListening(includePreRoll: false) }
                phase = .listening
                let words: String
                do {
                    let audio = try await utterance(mic)
                    try Task.checkCancellation()
                    mic.stop()
                    capture = nil
                    phase = .waiting
                    words = try await recognition.transcribe(audio)
                    try Task.checkCancellation()
                    guard !words.isEmpty else { throw VoiceAudioError.noAudioCaptured }
                } catch VoiceAudioError.noAudioCaptured {
                    // A cough or a door: no turn, so listen again.
                    try Task.checkCancellation()
                    mic.stop()
                    capture = nil
                    listen(model)
                    return
                }
                // Asking to hang up ends the call: never a message to the bot.
                if ClassicEndCommand.matches(words, endPhrases: VoiceSpokenCommandDefaults.endConversationPhrases) { return end() }
                readbackCut = false
                // Hanging up releases audio, not a typed-equivalent turn already in flight.
                unread = false
                let reply = try await model.classicReply(words, marker: marker) { [weak self] in
                    guard let self else { return }
                    self.unread = self.isSoundTaken()
                }
                try Task.checkCancellation()
                if !reply.isEmpty { try await check(model) }
                guard !isSoundTaken() else { throw CallError.interrupted }
                if !reply.isEmpty, !unread {
                    phase = .speaking
                    readbackCut = try await readout.say(reply)
                }
                try Task.checkCancellation()
                listen(model)
            } catch { if !Task.isCancelled { fail(error) } }
        }
    }

    private func utterance(_ mic: AudioCaptureService) async throws -> VoiceCapturedAudio {
        var utterance = GuestUtterance(at: Date())
        for await event in mic.events {
            try Task.checkCancellation()
            // AVAudioCaptureService repairs an engine after a route change. Only
            // an actual interruption of the current generation stops capture.
            if case .routeChanged = event {
                utterance.routeChanged(at: Date())
                continue
            }
            if case .interrupted(let generation) = event, generation == mic.captureGeneration {
                throw CallError.interrupted
            }
            guard case let .level(level, date, generation) = event else { continue }
            guard generation == mic.captureGeneration else { continue }
            switch utterance.heard(level, at: date) {
            case .listening: continue
            case .finished: return try mic.finishUtterance()
            // Discard silent PCM instead of accumulating an unbounded recording.
            case .idle: try audio.keepingGuestCall { try mic.startListening(includePreRoll: false) }
            }
        }
        throw CancellationError()
    }
}

/// When what the microphone hears is a whole utterance.
struct GuestUtterance {
    enum Step { case listening, finished, idle }
    private let config = VoiceConversationController.Configuration()
    private var detector = VoiceSpeechDetector()
    private var lastSpeech: Date?
    private var began: Date

    init(at now: Date) { began = now }

    mutating func heard(_ level: Float, at date: Date) -> Step {
        if detector.observe(level, at: date) != .none { lastSpeech = date }
        if let lastSpeech {
            return date.timeIntervalSince(lastSpeech) >= config.trailingSilence
                || date.timeIntervalSince(began) >= config.maximumUtterance ? .finished : .listening
        }
        guard date.timeIntervalSince(began) >= config.idleSilence else { return .listening }
        detector.reset()
        began = date
        return .idle
    }

    /// Another microphone has another noise floor. Words already heard stay,
    /// so the silence after them still ends the utterance.
    mutating func routeChanged(at date: Date) {
        detector.reset()
        if lastSpeech == nil { began = date }
    }
}

struct GuestClassicBar: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var call = GuestClassicCall()
    @ObservedObject var model: GuestChatModel
    let close: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            if call.phase == .ready {
                Text(verbatim: AppLocalization.string("Classic call: speech stays on this device. Text goes to the shared bot like a chat.", table: .rooms))
            } else if call.phase == .failed {
                Text(verbatim: GuestClassicCall.overText(call.reason))
            } else if call.readbackCut {
                Text(verbatim: AppLocalization.string("Some of that reply may not have been read aloud. It's all in the chat.", table: .rooms))
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { controls }
                VStack { controls }
            }
            .buttonStyle(.bordered)
        }
        .padding()
        .onDisappear { call.end() }
        .onChange(of: scenePhase) { _, phase in
            // The system permission sheet can temporarily make the scene inactive.
            if phase == .background { finish() }
        }
    }

    private func finish() { call.end(); close() }

    @ViewBuilder private var controls: some View {
        switch call.phase {
        case .ready:
            Button(AppLocalization.string("Call")) { call.start(model) }
                .disabled(model.sending || model.runningTurn != nil || scenePhase != .active)
        case .connecting: ProgressView(AppLocalization.string("Connecting…"))
        case .listening:
            Label(AppLocalization.string("Listening"), systemImage: "waveform")
            Button(AppLocalization.string("Mute")) { call.mute() }
        case .muted: Button(AppLocalization.string("Unmute")) { call.resume(model) }
        case .waiting:
            if model.runningTurn != nil {
                Button(AppLocalization.string("Stop")) { Task { await model.stop() } }
            } else { ProgressView() }
        case .speaking:
            Label(AppLocalization.string("Speaking"), systemImage: "speaker.wave.2")
            Button(AppLocalization.string("Interrupt")) { call.resume(model) }
        case .failed: EmptyView()
        }
        Button(role: .destructive, action: finish) {
            Text(verbatim: call.phase == .ready ? AppLocalization.string("Cancel") : AppLocalization.string("End call"))
        }
    }
}