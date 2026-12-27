import AVFAudio
import Combine
import SwiftUI

/// What the guest is asking for: the last thing they said. What the voice
/// answered itself doesn't go into the chat with the next request, unless the
/// voice asked something back: then "yes" goes with what it was about.
struct GuestHeardWords {
    /// The most a guest's message holds (guest_protocol.MAX_TEXT).
    static let maxLength = 32_000
    /// Words this soon after the last ones are the same thing being said, even when the voice cut in.
    static let sameWords: TimeInterval = 2
    private var lines: [String] = []
    /// The last thing said whole, handed over or not.
    private var said = ""
    private var at: TimeInterval = 0
    private var voice = ""

    var isEmpty: Bool { lines.allSatisfy(Self.isBlank) }

    private static func isBlank(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Whether these words finish a line the voice cut into: the line has no end yet, and the words
    /// don't start as new ones do (the transcript puts the space first in words that go on).
    private static func goesOn(_ line: String, with text: String) -> Bool {
        !ended(line) && !startsWithLetter(text)
    }

    private static func ended(_ line: String) -> Bool {
        line.last { !$0.isWhitespace }.map { ".!?\u{3002}\u{FF01}\u{FF1F}\u{061F}\u{2026}".contains($0) } ?? false
    }

    private static func startsWithLetter(_ text: String) -> Bool {
        text.first.map { $0.isUppercase || $0.isLowercase } ?? true
    }

    mutating func heard(_ text: String, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let near = !said.isEmpty && now - at <= Self.sameWords
        guard !Self.isBlank(text) else {
            if near { said += text }
            if near, !lines.isEmpty { lines[lines.count - 1] += text }
            return
        }
        // With the voice silent, words go on until a sentence has ended and another starts.
        // What was handed over is done with: only words that plainly go on belong to it.
        let silent = Self.isBlank(voice) && !lines.isEmpty
        let goesOn = near && (silent ? !(Self.ended(said) && Self.startsWithLetter(text)) : Self.goesOn(said, with: text))
        // However long the voice talked over them: "Don't… hang up" isn't a hang-up. In silence, words
        // this far apart are two things.
        let talkedOver = !said.isEmpty && !Self.isBlank(voice) && Self.goesOn(said, with: text)
        said = goesOn || talkedOver ? said + text : text
        if goesOn, !lines.isEmpty {
            lines[lines.count - 1] += text
        } else {
            let asked = voice.last { $0.isLetter || $0.isNumber || "?\u{FF1F}\u{061F}".contains($0) }.map { !$0.isLetter && !$0.isNumber } ?? false
            if !Self.isBlank(voice), !asked { lines = [] }
            lines.append(text)
        }
        voice = ""
        at = now
    }

    /// The voice spoke.
    mutating func spoke(_ text: String) { voice = String((voice + text).suffix(200)) }

    /// The last thing said, all of it, asks to end the call. With the built-in end phrases: the
    /// ones someone chose are for calls on their own Hermes.
    var hangUp: Bool {
        VoiceSpokenCommands.asksToEndCall(said, endPhrases: VoiceSpokenCommandDefaults.endConversationPhrases)
    }

    mutating func take() -> String {
        let asked = lines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "\n")
        lines = []
        // Counted as the owner's Hermes counts, and never cut inside a character.
        var room = Self.maxLength
        return String(asked.prefix { character in
            room -= character.unicodeScalars.count
            return room >= 0
        })
    }
}

/// A guest's Live call (guest access, stage 4B): GPT-Live on the owner's
/// OpenAI key. The owner's Hermes makes the call and holds it; this device
/// only sends its WebRTC offer and gets the answer, so there is no key here,
/// and it sends nothing on the call but sound (OpenAI refuses its events).
/// What the voice hands over goes to the owner's Hermes as this guest's own
/// turn, and its reply reaches the voice from there. None of the owner's own
/// GPT-Live call (briefing, memory, tools, jobs) is used. The desktop's twin
/// is state/guestLive.ts.
@MainActor
final class GuestLiveCall: ObservableObject {
    enum Phase: Equatable { case ready, connecting, on, standby, over(String) }

    struct Times {
        /// Transcription runs behind the voice, so a handover waits this long for its last words.
        var lateWords: Duration = .milliseconds(600)
        /// How long a handover with no words yet waits for them.
        var noWords: Duration = .seconds(6)
        var checkIn: Duration = .seconds(15)
        var connect: Duration = .seconds(20)
        var drop: Duration = .seconds(6)
        /// Words that ask to hang up end the call once nothing more is said for this long ("Hang up… the laundry").
        var hangUp: Duration = .seconds(2)
    }

    @Published private(set) var phase: Phase = .ready
    @Published private(set) var muted = false
    /// A phone call, Siri or an alarm has the sound: nobody is heard until it lets go.
    @Published private(set) var soundPaused = false
    /// Something the guest asked on this call went into the chat.
    @Published private(set) var sent = false
    private(set) var id = ""

    private let makePeer: @MainActor () -> GPTLivePeer
    private let microphone: @MainActor () async -> Bool
    private let microphoneAllowed: @MainActor () -> Bool
    private let audio: VoiceAudioSessionCoordinator
    private let times: Times
    private var session: GuestSession?
    /// The call's chat, held for as long as the call is on: whoever started it may have no screen that does.
    private var model: GuestChatModel?
    private var marker: String?
    private var peer: GPTLivePeer?
    private var words = GuestHeardWords()
    private var handed: Set<String> = []
    /// The owner's Hermes was asked for the call, so it's told when this device hangs up.
    private var asked = false
    private var connected = false
    /// OpenAI's events reach this device: without them nothing asked would ever be handed over.
    private var started = false
    private var tasks: [Task<Void, Never>] = []
    private var drop: Task<Void, Never>?
    private var hangUp: Task<Void, Never>?
    /// Requests go one after another, so the first names the chat the next go on in.
    private var sending: Task<Void, Never>?
    private var listeners: Set<AnyCancellable> = []
    /// This device's one guest call: held from the start to the end.
    private var claim: VoiceAudioLease?

    init(makePeer: @escaping @MainActor () -> GPTLivePeer = { WebRTCGPTLivePeer() },
         microphone: @escaping @MainActor () async -> Bool = { await AVAudioApplication.requestRecordPermission() },
         microphoneAllowed: @escaping @MainActor () -> Bool = { AVAudioApplication.shared.recordPermission == .granted },
         audio: VoiceAudioSessionCoordinator? = nil,
         times: Times = Times()) {
        self.makePeer = makePeer
        self.microphone = microphone
        self.microphoneAllowed = microphoneAllowed
        self.audio = audio ?? .shared
        self.times = times
    }

    private func isOn(_ call: String) -> Bool {
        guard id == call else { return false }
        switch phase {
        case .connecting, .on, .standby: return true
        case .ready, .over: return false
        }
    }

    /// `asksPermission`: false where nobody can answer the system's question (the phone is away while driving).
    func start(_ model: GuestChatModel, asksPermission: Bool = true) {
        switch phase {
        case .ready, .over: break
        case .connecting, .on, .standby: return
        }
        // A chat opened before the bot was shared anew belongs to the old sharing.
        guard !model.sharingEnded else { return phase = .over("access_changed") }
        guard asksPermission || microphoneAllowed() else { return phase = .over("no_microphone") }
        let call = "c" + GuestJoin.randomID(21)
        id = call
        marker = nil
        words = GuestHeardWords()
        handed = []
        asked = false
        connected = false
        started = false
        sent = false
        soundPaused = false
        muted = false
        sending = nil
        session = model.session
        // Another call starting ends this one first. Before the offer is made, the first to take the microphone
        // is this call's own peer, once there is one: nobody holds it yet, and that isn't another call.
        claim = audio.claimGuestCall { [weak self] in
            guard let self, self.isOn(call), self.peer == nil || self.asked || self.audio.hasCaptureOwner else { return }
            self.end("replaced")
        }
        // One switch turns WebRTC's sound on and off for the whole app: ending this call would silence the other.
        guard claim != nil else { return phase = .over("other_call") }
        phase = .connecting
        self.model = model
        model.session.liveOver.sink { [weak self] over in
            guard let self, over.call == self.id else { return }
            self.end(over.reason, tell: false)
        }.store(in: &listeners)
        model.session.callMustEnd(bot: model.bot.id).sink { [weak self] reason in
            guard let self, self.isOn(call) else { return }
            self.end(reason)
        }.store(in: &listeners)
        guard isOn(call) else { return }
        tasks = [Task { await connect(call, model) }]
    }

    private func connect(_ call: String, _ model: GuestChatModel) async {
        let session = model.session
        do {
            // Whether this guest may call at all, before the microphone opens.
            let marker = try await session.classicGrant(bot: model.bot.id)
            guard isOn(call) else { return }
            self.marker = marker
            let allowed = await microphone()
            guard isOn(call) else { return }
            guard allowed else { return end("no_microphone") }
            guard !audio.hasCaptureOwner else { return end("other_call") }
            let peer = makePeer()
            self.peer = peer
            follow(peer, call, model)
            peer.setMicrophoneEnabled(!muted)
            let offer = try await peer.makeOffer()
            guard isOn(call) else { return }
            // The owner's own call that began meanwhile looked like this call's own peer taking the microphone.
            guard !audio.ownersCallIsOn else { return end("replaced") }
            asked = true
            let answer = try await session.liveStart(call: call, bot: model.bot.id, marker: marker, offer: offer)
            guard isOn(call) else { return tellOver(call, session) }
            try await peer.acceptAnswer(answer)
            guard isOn(call) else { return }
            later(times.connect) { [weak self] in
                guard let self, self.isOn(call), self.phase == .connecting else { return }
                self.end("live_failed")
            }
            tasks.append(Task { await checkIn(call, session) })
        } catch let error as GuestRequestError {
            // A Hermes that never answered, or not in a way that can be used, may still have made the call.
            let mayBeOn = ["unreachable", "unavailable", "live_failed"].contains(error.code)
            if isOn(call) { end(error.code, tell: mayBeOn) } else if mayBeOn { tellOver(call, session) }
        } catch {
            if isOn(call) { end("live_failed") } else { tellOver(call, session) }
        }
    }

    /// Hung up while the owner's Hermes was asked: that end may have reached it before the call existed there.
    private func tellOver(_ call: String, _ session: GuestSession) {
        guard asked || id != call else { return }
        Task { try? await session.liveEnd(call: call) }
    }

    /// On, once the sound is connected and OpenAI's events come in.
    private func ready() {
        if phase == .connecting, connected, started { phase = .on }
    }

    private func follow(_ peer: GPTLivePeer, _ call: String, _ model: GuestChatModel) {
        peer.onMessage = { [weak self, weak model] text in
            guard let self, let model, self.isOn(call) else { return }
            self.received(text, call, model)
        }
        peer.onConnected = { [weak self] in
            guard let self, self.isOn(call) else { return }
            self.connected = true
            self.ready()
        }
        peer.onAudioPaused = { [weak self] paused in
            guard let self, self.isOn(call) else { return }
            self.soundPaused = paused
        }
        peer.onDisconnected = { [weak self] in
            guard let self, self.isOn(call) else { return }
            self.end("lost")
        }
        peer.onConnectionInterrupted = { [weak self] interrupted in
            guard let self, self.isOn(call) else { return }
            self.drop?.cancel()
            self.drop = nil
            guard interrupted else { return }
            let wait = self.times.drop
            self.drop = Task { [weak self] in
                try? await Task.sleep(for: wait)
                guard !Task.isCancelled, let self, self.isOn(call) else { return }
                self.end("lost")
            }
        }
    }

    private func received(_ text: String, _ call: String, _ model: GuestChatModel) {
        guard let message = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return }
        let type = message["type"] as? String
        // A call that can't start says why here; one that's on goes on, as the owner's own does.
        if type == "error" {
            if phase == .connecting { end("live_failed") }
            return
        }
        started = true
        ready()
        switch type {
        case "session.paused":
            phase = .standby
            return
        case "session.resumed":
            phase = .on
            return
        default:
            break
        }
        switch GPTLiveProtocol.decode(message) {
        case .inputTranscript(let said):
            words.heard(said)
            // The voice can't end the call, so Conduit reads a hang-up itself, whatever the voice makes of it.
            hangUp?.cancel()
            hangUp = nil
            guard words.hangUp else { return }
            let wait = times.hangUp
            hangUp = Task { [weak self] in
                try? await Task.sleep(for: wait)
                guard !Task.isCancelled, let self, self.isOn(call) else { return }
                self.end()
            }
        case .outputTranscript(let said):
            words.spoke(said)
        case .delegation(let delegation, _):
            guard handed.insert(delegation).inserted else { return }
            tasks.append(Task { await handOver(delegation, call, model) })
        case .sessionClosed(let reason):
            end(reason == "expired" ? "expired" : "voice_ended")
        default:
            break
        }
    }

    private func handOver(_ delegation: String, _ call: String, _ model: GuestChatModel) async {
        let until = ContinuousClock.now.advanced(by: times.noWords)
        repeat {
            try? await Task.sleep(for: times.lateWords)
            guard isOn(call), !Task.isCancelled else { return }
            // Words that ask to hang up are never a request: the call ends, or more words make them one.
        } while (words.isEmpty || words.hangUp) && ContinuousClock.now < until
        // With no words, the owner's Hermes tells the voice that nothing came of it.
        guard let marker, !words.isEmpty, !words.hangUp else { return }
        let said = words.take()
        let before = sending
        // Its own task: hanging up doesn't cancel a request already on its way.
        sending = Task { [weak self] in
            await before?.value
            guard let self, self.isOn(call) else { return }
            let taken = await model.liveRequest(said, marker: marker, live: GuestLiveTurn(call: call, delegation: delegation))
            if taken, self.id == call { self.sent = true }
        }
    }

    private func checkIn(_ call: String, _ session: GuestSession) async {
        while true {
            try? await Task.sleep(for: times.checkIn)
            guard isOn(call), !Task.isCancelled else { return }
            do {
                try await session.liveOn(call: call)
            } catch let error as GuestRequestError where error.code != "unreachable" && error.code != "unavailable" {
                guard isOn(call) else { return }
                return end(error.code == "call_ended" ? "lost" : error.code, tell: false)
            } catch {
                // Unreachable passes: the owner's Hermes ends the call itself if it goes on.
            }
        }
    }

    private func later(_ wait: Duration, _ run: @escaping @MainActor () -> Void) {
        tasks.append(Task {
            try? await Task.sleep(for: wait)
            if !Task.isCancelled { run() }
        })
    }

    func mute(_ on: Bool) {
        muted = on
        peer?.setMicrophoneEnabled(!on)
    }

    /// Ends the call here: the microphone and the sound at once, then the owner's Hermes is told, unless it ended it.
    func end(_ reason: String = "hung_up", tell: Bool = true) {
        let call = id
        guard isOn(call) else { return }
        phase = .over(reason)
        listeners = []
        drop?.cancel()
        drop = nil
        hangUp?.cancel()
        hangUp = nil
        let running = tasks
        tasks = []
        peer?.onMessage = nil
        peer?.onDisconnected = nil
        peer?.onConnectionInterrupted = nil
        peer?.onConnected = nil
        peer?.onAudioPaused = nil
        peer?.close()
        peer = nil
        if let claim { audio.releaseGuestCall(claim) }
        claim = nil
        for task in running { task.cancel() }
        let session = session
        self.session = nil
        model = nil
        if tell, asked, let session { Task { try? await session.liveEnd(call: call) } }
    }

    /// Why a call ended or didn't start, in the guest's words. `sent`: something they asked went into the chat.
    static func overText(_ reason: String, sent: Bool) -> String {
        switch reason {
        case "other_call":
            return AppLocalization.string("There's already a call on. End it, then call again.")
        case "no_microphone":
            return AppLocalization.string("Conduit can't use the microphone. Allow it for Conduit in Settings, then try again.", table: .rooms)
        case "live_off":
            return AppLocalization.string("Live calls are off for this bot.", table: .rooms)
        case "live_limit":
            return AppLocalization.string("This bot has no more Live calls today. Its host's settings limit them.", table: .rooms)
        case "not_yours", "revoked", "stale_bot", "access_changed":
            return AppLocalization.string("The call ended because your access to this bot changed.", table: .rooms)
        case "live_failed", "unreachable", "unavailable":
            return AppLocalization.string("The call couldn't start. Try again in a moment.", table: .rooms)
        default:
            return sent ? AppLocalization.string("The call ended. What you asked is in the chat.", table: .rooms)
                : AppLocalization.string("The call ended.", table: .rooms)
        }
    }
}

/// A Live call in a new guest chat: consent first, then the call's own controls. Approvals and replies show in the chat.
struct GuestLiveBar: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var call = GuestLiveCall()
    @ObservedObject var model: GuestChatModel
    let close: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            status
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { controls }
                VStack { controls }
            }
            .buttonStyle(.bordered)
        }
        .padding()
        .animation(.snappy, value: call.phase)
        .onDisappear { call.end() }
        .onChange(of: scenePhase) { _, phase in
            // The system permission sheet can temporarily make the scene inactive.
            if phase == .background { call.end() }
        }
    }

    @ViewBuilder private var status: some View {
        switch call.phase {
        case .ready:
            consent
        case .connecting:
            ProgressView(AppLocalization.string("Connecting…"))
        case .on:
            onCall(AppLocalization.string("On a Live call", table: .rooms), symbol: "waveform")
        case .standby:
            onCall(AppLocalization.string("On standby. Say something to go on.", table: .rooms), symbol: "pause.circle")
        case .over(let reason):
            Text(verbatim: GuestLiveCall.overText(reason, sent: call.sent)).fixedSize(horizontal: false, vertical: true)
            // Before every call, Call again too.
            consent
        }
    }

    @ViewBuilder private func onCall(_ words: String, symbol: String) -> some View {
        if call.soundPaused {
            Label(AppLocalization.string("Paused while something else uses the sound", table: .rooms), systemImage: "speaker.slash")
        } else {
            Label(call.muted ? words + " · " + AppLocalization.string("Muted") : words, systemImage: call.muted ? "mic.slash" : symbol)
        }
    }

    private var consent: some View {
        Text(verbatim: String(format: AppLocalization.string("Live call: OpenAI hears you and speaks, on your host's OpenAI account. What you ask %@ goes into this chat, which your host can read. Choose Call if you agree.", table: .rooms), model.bot.name))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("guest.live.consent")
    }

    private var isOver: Bool {
        if case .over = call.phase { return true }
        return false
    }

    @ViewBuilder private var controls: some View {
        switch call.phase {
        case .ready, .over:
            Button(isOver ? AppLocalization.string("Call again", table: .rooms) : AppLocalization.string("Call")) { call.start(model) }
                .disabled(scenePhase != .active)
                .accessibilityIdentifier("guest.live.call")
        case .connecting, .on, .standby:
            Button(call.muted ? AppLocalization.string("Unmute") : AppLocalization.string("Mute")) { call.mute(!call.muted) }
        }
        if model.runningTurn != nil {
            Button(AppLocalization.string("Stop")) { Task { await model.stop() } }
        }
        Button(role: .destructive) {
            call.end()
            close()
        } label: {
            Text(verbatim: call.phase == .ready ? AppLocalization.string("Cancel")
                : isOver ? AppLocalization.string("Close") : AppLocalization.string("End call"))
        }
    }
}
