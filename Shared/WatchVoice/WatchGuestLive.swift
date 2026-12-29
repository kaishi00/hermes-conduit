//
//  WatchGuestLive.swift
//  Conduit and the Conduit Watch app
//
//  A guest's Live call on their Apple Watch. The call is the one their
//  iPhone would make (GuestLiveCall): GPT-Live on the owner's OpenAI key,
//  made, checked, counted and ended by the owner's Hermes. The Watch has no
//  WebRTC, so that Hermes carries the sound: a sealed link through the push
//  relay, opened with what the owner's Hermes gave this Watch alone
//  (`guest.live` with `audio: "host"`, notifier dashboard/api/guest_watch_live.py).
//
//  Only sound goes up on the link. What the voice hands over goes to the
//  owner's Hermes as this guest's own turn over the guest lane, and an
//  approval waits for a tap. Nothing of the owner's own Watch call is used:
//  no briefing, memory, tools or jobs. The iPhone app compiles this too, for
//  its tests.
//

import Combine
import Foundation

extension GuestAccess {
    /// The owner's Hermes can carry a Live call's sound to this guest's Watch.
    var takesWatchLive: Bool { features.contains("watch-live") }
}

/// What the Watch connects with for a call's sound. It changes when the relay's grant is renewed.
struct WatchGuestLiveAudio: Equatable {
    let url: URL
    let grantID: String
    let root: Data
    let watchKey: String

    /// Nil for anything this Watch can't use, a link that isn't encrypted on the way included.
    init?(json: GuestJSON?) {
        guard let text = json?["url"]?.string, let url = URL(string: text), url.scheme == "wss", url.host?.isEmpty == false,
              let grant = json?["grant"]?.string, !grant.isEmpty,
              let key = json?["key"]?.string, let root = Data(base64URL: key), root.count == 32,
              let watchKey = json?["watch_key"]?.string, !watchKey.isEmpty,
              json?["version"]?.int == Int(WatchAudioBridgeWire.version) else { return nil }
        self.url = url
        grantID = grant
        self.root = root
        self.watchKey = watchKey
    }
}

extension GuestSession {
    /// Starts a Live call whose sound the owner's Hermes carries. A repeat is the same call.
    func watchLiveStart(call: String, bot: String, marker: String) async throws -> WatchGuestLiveAudio {
        let data = try await request("guest.live", [.init("call", .string(call)), .init("bot", .string(bot)),
                                                    .init("classic", .string(marker)), .init("audio", .string("host"))])
        guard let audio = WatchGuestLiveAudio(json: data["audio"]) else { throw GuestRequestError(code: "live_failed") }
        return audio
    }

    /// Still on the call: what to connect with from now on.
    func watchLiveOn(call: String) async throws -> WatchGuestLiveAudio? {
        WatchGuestLiveAudio(json: try await request("guest.live.on", [.init("call", .string(call))])["audio"])
    }
}

/// The link the sound goes over (WatchBridgeSocket on the Watch).
@MainActor
protocol WatchGuestLiveLine: AnyObject {
    var onMessage: ((Data) -> Void)? { get set }
    /// open, waiting, close, complete, receiveFailed.
    var onEvent: ((String, [String: Any]) -> Void)? { get set }
    func send(_ data: Data, done: ((Bool) -> Void)?)
    func ping(done: @escaping (Bool) -> Void)
    func close()
}

/// The Watch's microphone and speaker for one call.
@MainActor
protocol WatchGuestLiveSound: AnyObject {
    /// 16 kHz mono, only while the guest may be heard.
    var onCapture: (([Int16]) -> Void)? { get set }
    /// Siri, an alarm or another call took the sound, or gave it back.
    var onPaused: ((Bool) -> Void)? { get set }
    /// Nil once it runs, else why not: `no_microphone` or `no_sound`.
    func start() async -> String?
    /// 24 kHz mono.
    func play(_ samples: [Int16])
    /// Stops what the voice is saying now.
    func hush()
    /// Nothing heard until now is passed on any more, also what the microphone still has to hand over
    /// (WatchGuestMicrophone).
    func forget()
    /// After Siri or an alarm: a tap brings the microphone back.
    func resume()
    /// Once a second.
    func tick()
    func stop()
}

@MainActor
final class WatchGuestLiveCall: ObservableObject {
    enum Phase: Equatable { case ready, connecting, on, standby, reconnecting, over(String) }

    struct Times {
        var lateWords: Duration = .milliseconds(600)
        var noWords: Duration = .seconds(6)
        var hangUp: Duration = .seconds(2)
        var checkIn: Duration = .seconds(15)
        /// A link that opened but didn't start.
        var started: Duration = .seconds(20)
        var retry: Duration = .seconds(1)
        /// Away longer than this, the owner's Hermes ends the call (AWAY_S there is 45 s).
        var away: TimeInterval = 40
        /// While away, the owner's Hermes is asked about the call this often.
        var askAgain: TimeInterval = 10
        var tick: Duration = .seconds(1)
        var pingEvery: TimeInterval = 20
    }

    /// The Watch's one guest call, for whatever else wants the sound.
    private(set) static weak var current: WatchGuestLiveCall?
    static var isAnyOn: Bool { current?.isOn == true }
    /// The wearer's own call starts: theirs wins.
    static func makeWay() { current?.end("replaced") }

    @Published private(set) var phase: Phase = .ready
    @Published private(set) var muted = false
    @Published private(set) var soundPaused = false
    /// Something the guest asked on this call went into the chat.
    @Published private(set) var sent = false
    private(set) var id = ""

    private var holdSession: (Bool) -> Void = { _ in }
    private var attention: (_ needsOK: Bool) -> Void = { _ in }
    /// Prompts the guest was already told of.
    private var noticed: Set<String> = []
    /// The call's chat, watched for prompts after the call too: a request can need an OK once it's over.
    private weak var noticing: GuestChatModel?
    private var promptListener: AnyCancellable?

    private let makeLine: (WatchGuestLiveAudio) -> WatchGuestLiveLine
    private let makeSound: () -> WatchGuestLiveSound
    private let times: Times
    private let clock: () -> TimeInterval

    private var session: GuestSession?
    private var model: GuestChatModel?
    private var share: String?
    private var marker: String?
    private var sound: WatchGuestLiveSound?
    private var line: WatchGuestLiveLine?
    private var stream: WatchAudioBridgeStream?
    private var audio: WatchGuestLiveAudio?
    /// Each connection's number: a link given up on still reports its end.
    private var connection = 0
    private var lineLive = false
    private var streams = 0
    private var lostAt: TimeInterval?
    /// When a lost link last had the owner's Hermes asked about the call.
    private var askedAt: TimeInterval?
    private var sendsWaiting = 0
    private var pingAt: TimeInterval = 0
    private var pingMisses = 0
    private var pingOut = false
    private var asked = false
    private var words = GuestHeardWords()
    private var handed: Set<String> = []
    private var tasks: [Task<Void, Never>] = []
    private var retrying: Task<Void, Never>?
    private var hangUp: Task<Void, Never>?
    private var sending: Task<Void, Never>?
    private var listeners: Set<AnyCancellable> = []
    /// A stream id is taken once per grant, and a grant takes 32.
    static let maxStreams = 30
    static let maxSendsWaiting = 20

    init(line: @escaping (WatchGuestLiveAudio) -> WatchGuestLiveLine, sound: @escaping () -> WatchGuestLiveSound,
         times: Times = Times(), clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        makeLine = line
        makeSound = sound
        self.times = times
        self.clock = clock
    }

    var isOn: Bool {
        switch phase {
        case .connecting, .on, .standby, .reconnecting: return true
        case .ready, .over: return false
        }
    }

    private func isOn(_ call: String) -> Bool { id == call && isOn }

    // MARK: - Start

    /// - holding: keeps the guest's session reading while the wrist is down, and lets it go after.
    /// - mayStart: false while the wearer's own call, or one ringing, has the sound.
    /// - attention: something waits for the guest: an OK, or else a question for the iPhone. The voice never
    ///   says so, and the wrist may be down.
    func start(_ model: GuestChatModel, holding: @escaping (Bool) -> Void, mayStart: () -> Bool, attention: @escaping (_ needsOK: Bool) -> Void) {
        guard !isOn else { return }
        holdSession = holding
        self.attention = attention
        let session = model.session
        let call = "c" + GuestJoin.randomID(21)
        id = call
        marker = nil
        words = GuestHeardWords()
        handed = []
        asked = false
        sent = false
        muted = false
        soundPaused = false
        sending = nil
        audio = nil
        streams = 0
        lostAt = nil
        askedAt = nil
        guard !model.sharingEnded, session.isLive else { return phase = .over("access_changed") }
        guard session.access.takesWatchLive, session.access.bots.first(where: { $0.id == model.bot.id })?.live == true else {
            return phase = .over("live_off")
        }
        guard mayStart(), Self.current?.isOn != true else { return phase = .over("other_call") }
        self.session = session
        self.model = model
        share = session.share(of: model.bot.id)
        Self.current = self
        phase = .connecting
        holdSession(true)
        session.liveOver.sink { [weak self] over in
            guard let self, over.call == self.id else { return }
            self.end(over.reason, tell: false)
        }.store(in: &listeners)
        // Fires before the change: looked at once it's made.
        session.objectWillChange.sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.checkAccess(call) }
        }.store(in: &listeners)
        noticing = model
        promptListener = session.objectWillChange.sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.noticePrompts() }
        }
        tasks = [Task { await self.connect(call, model, session) }, Task { await self.everySecond(call) }]
    }

    private func connect(_ call: String, _ model: GuestChatModel, _ session: GuestSession) async {
        do {
            // Whether this guest may call at all, before the microphone opens.
            let marker = try await session.classicGrant(bot: model.bot.id)
            guard isOn(call) else { return }
            self.marker = marker
            let sound = makeSound()
            self.sound = sound
            sound.onCapture = { [weak self] samples in self?.captured(samples, call) }
            sound.onPaused = { [weak self] paused in
                guard let self, self.isOn(call) else { return }
                self.soundPaused = paused
            }
            // Before the owner's Hermes makes a call that costs money.
            let refusal = await sound.start()
            guard isOn(call) else { return sound.stop() }
            if let refusal { return end(refusal) }
            asked = true
            let audio: WatchGuestLiveAudio
            do {
                audio = try await session.watchLiveStart(call: call, bot: model.bot.id, marker: marker)
            } catch let error as GuestRequestError where error.code == "unreachable" {
                // The host answers only once the call is made, which can take longer than a request waits.
                guard isOn(call) else { return tellOver(call, session) }
                audio = try await session.watchLiveStart(call: call, bot: model.bot.id, marker: marker)
            }
            guard isOn(call) else { return tellOver(call, session) }
            self.audio = audio
            open(call)
            tasks.append(Task { await self.checkIn(call, session) })
        } catch let error as GuestRequestError {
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

    private func checkAccess(_ call: String) {
        guard isOn(call), let session, let model else { return }
        if !session.isLive { return end("revoked") }
        guard session.access.bots.contains(where: { $0.id == model.bot.id }), session.share(of: model.bot.id) == share else {
            return end("access_changed")
        }
    }

    // MARK: - The link

    private func closeLine() {
        line?.onMessage = nil
        line?.onEvent = nil
        line?.close()
        line = nil
        stream = nil
        lineLive = false
        sendsWaiting = 0
        pingMisses = 0
        pingOut = false
    }

    private func open(_ call: String) {
        guard isOn(call), let audio else { return }
        retrying?.cancel()
        retrying = nil
        closeLine()
        connection += 1
        guard streams < Self.maxStreams, let stream = WatchAudioBridgeStream(grantID: audio.grantID, root: audio.root) else {
            return lost(call)
        }
        self.stream = stream
        let number = connection
        let line = makeLine(audio)
        self.line = line
        line.onEvent = { [weak self] kind, _ in
            guard let self, self.connection == number, self.isOn(call) else { return }
            switch kind {
            case "open":
                // Only a link that opened takes a stream: one turned away sent none.
                self.streams += 1
                self.line?.send(WatchAudioBridgeWire.hello(streamID: stream.streamID), done: nil)
                self.seal(WatchAudioBridgeWire.start(engine: WatchAudioBridgeWire.gptLive, voice: nil, briefing: nil, greeting: nil, history: []),
                          .control)
            case "close", "complete", "receiveFailed":
                self.lost(call)
            default:
                break
            }
        }
        line.onMessage = { [weak self] data in
            guard let self, self.connection == number, self.isOn(call) else { return }
            self.received(data, call)
        }
        pingAt = clock()
        let wait = times.started
        tasks.append(Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self, self.isOn(call), self.connection == number, !self.lineLive else { return }
            self.lost(call)
        })
    }

    /// The link went: the call goes on at the owner's Hermes for a while, so this Watch comes back to the same one.
    private func lost(_ call: String) {
        guard isOn(call) else { return }
        closeLine()
        connection += 1
        let since = lostAt ?? clock()
        lostAt = since
        if phase != .connecting { phase = .reconnecting }
        guard retrying == nil else { return }
        let wait = times.retry
        retrying = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self, self.isOn(call), let session = self.session else { return }
            guard self.clock() - since < self.times.away else {
                return self.end(self.phase == .connecting ? "live_failed" : "lost")
            }
            self.retrying = nil
            // Whether it's still on, and what to connect with now: asked now and then, and never waited for,
            // since a renewed link can turn this Watch away for a while before the host's side is there.
            if self.askedAt.map({ self.clock() - $0 >= self.times.askAgain }) ?? true {
                self.askedAt = self.clock()
                self.tasks.append(Task { await self.refresh(call, session) })
            }
            self.open(call)
        }
    }

    private func seal(_ plain: Data, _ kind: WatchAudioBridgeWire.Kind, done: ((Bool) -> Void)? = nil) {
        guard let line, let message = try? stream?.seal(plain, kind: kind) else {
            done?(false)
            return
        }
        line.send(message, done: done)
    }

    private func captured(_ samples: [Int16], _ call: String) {
        guard isOn(call), lineLive, !muted, !soundPaused, !samples.isEmpty, sendsWaiting < Self.maxSendsWaiting else { return }
        sendsWaiting += 1
        let number = connection
        seal(WatchAudioBridgeWire.pcm(samples), .audio) { [weak self] _ in
            guard let self, self.connection == number else { return }
            self.sendsWaiting = max(0, self.sendsWaiting - 1)
        }
    }

    private func received(_ data: Data, _ call: String) {
        guard WatchAudioBridgeWire.notice(data) == nil, let opened = try? stream?.open(data) else { return }
        switch opened.kind {
        case .audio:
            if lineLive { sound?.play(WatchAudioBridgeWire.samples(opened.plain)) }
        case .event:
            heard(String(decoding: opened.plain, as: UTF8.self), call)
        case .control:
            // The relay's grant was renewed: the same call, over a new link.
            if let object = try? GuestJSON.parse(opened.plain), object["type"]?.string == "moved" {
                if let moved = WatchGuestLiveAudio(json: object["audio"]) { adopt(moved, call) }
                return
            }
            switch WatchAudioBridgeWire.control(opened.plain) {
            case .started(let started) where started.engine == WatchAudioBridgeWire.gptLive && !started.hasWatchRates:
                end("audio_format")
            case .started(let started) where started.engine == WatchAudioBridgeWire.gptLive:
                if !lineLive { sound?.forget() }
                lineLive = true
                lostAt = nil
                askedAt = nil
                if phase != .standby { phase = .on }
            case .started, .ended, .error:
                lost(call)
            case nil:
                break
            }
        }
    }

    private func adopt(_ next: WatchGuestLiveAudio, _ call: String) {
        guard next != audio else { return }
        if next.grantID != audio?.grantID { streams = 0 }
        audio = next
        open(call)
    }

    // MARK: - What's said

    private func heard(_ text: String, _ call: String) {
        guard let message = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any], let model else { return }
        switch message["type"] as? String {
        case "error":
            if phase == .connecting { end("live_failed") }
            return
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
            // The voice can't end the call, so Conduit reads a hang-up itself.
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
            tasks.append(Task { await self.handOver(delegation, call, model) })
        case .sessionClosed(let reason):
            end(reason == "expired" ? "expired" : "voice_ended")
        default:
            break
        }
    }

    /// As on the iPhone (GuestLiveCall.handOver).
    private func handOver(_ delegation: String, _ call: String, _ model: GuestChatModel) async {
        let until = ContinuousClock.now.advanced(by: times.noWords)
        repeat {
            try? await Task.sleep(for: times.lateWords)
            guard isOn(call), !Task.isCancelled else { return }
        } while !words.isRequest && ContinuousClock.now < until
        guard let marker, words.isRequest else { return }
        let said = words.take()
        let before = sending
        sending = Task { [weak self] in
            await before?.value
            guard let self, self.isOn(call) else { return }
            let taken = await model.liveRequest(said, marker: marker, live: GuestLiveTurn(call: call, delegation: delegation))
            if taken, self.id == call { self.sent = true }
        }
    }

    // MARK: - While it's on

    private func checkIn(_ call: String, _ session: GuestSession) async {
        while true {
            try? await Task.sleep(for: times.checkIn)
            guard isOn(call), !Task.isCancelled else { return }
            await refresh(call, session)
        }
    }

    private func refresh(_ call: String, _ session: GuestSession) async {
        do {
            let next = try await session.watchLiveOn(call: call)
            guard isOn(call), let next else { return }
            adopt(next, call)
        } catch let error as GuestRequestError where error.code != "unreachable" && error.code != "unavailable" {
            guard isOn(call) else { return }
            end(error.code == "call_ended" ? "lost" : error.code, tell: false)
        } catch {
            // Unreachable passes: the owner's Hermes ends the call itself if it goes on.
        }
    }

    private func everySecond(_ call: String) async {
        while true {
            try? await Task.sleep(for: times.tick)
            guard isOn(call), !Task.isCancelled else { return }
            checkAccess(call)
            guard isOn(call) else { return }
            sound?.tick()
            ping(call)
        }
    }

    private func noticePrompts() {
        // The transcripts first: they change with every word of a reply.
        guard let model = noticing, model.session.transcripts.values.contains(where: { transcript in
            transcript.openPrompt.map { !noticed.contains($0.id) } ?? false
        }) else { return }
        let new = model.turns.compactMap { model.openPrompt($0.id) }.filter { noticed.insert($0.id).inserted }
        if !new.isEmpty { attention(new.contains { $0.kind == "approval" }) }
    }

    /// A link that died without closing says nothing: two pings unanswered in a row, and it's gone.
    private func ping(_ call: String) {
        guard let line, lineLive, clock() - pingAt >= times.pingEvery else { return }
        pingAt = clock()
        if pingOut { pingMisses += 1 }
        guard pingMisses < 2 else { return lost(call) }
        pingOut = true
        let number = connection
        line.ping { [weak self] ok in
            guard let self, self.connection == number, ok else { return }
            self.pingOut = false
            self.pingMisses = 0
        }
    }

    // MARK: - Controls

    func mute(_ on: Bool) {
        // Heard while muted, it must not go out with the first words after.
        sound?.forget()
        muted = on
    }

    /// Stops the voice while it speaks, or brings the microphone back after Siri or an alarm.
    func tap() {
        if soundPaused { sound?.resume() } else { sound?.hush() }
    }

    /// Ends the call here: the microphone and the sound at once, then the owner's Hermes is told, unless it ended it.
    func end(_ reason: String = "hung_up", tell: Bool = true) {
        guard isOn else { return }
        let call = id
        phase = .over(reason)
        listeners = []
        closeLine()
        connection += 1
        sound?.onCapture = nil
        sound?.onPaused = nil
        sound?.stop()
        sound = nil
        audio = nil
        hangUp?.cancel()
        hangUp = nil
        retrying?.cancel()
        retrying = nil
        let running = tasks
        tasks = []
        for task in running { task.cancel() }
        let session = session
        self.session = nil
        model = nil
        if Self.current === self { Self.current = nil }
        let letGo = holdSession
        let tells = tell && asked
        // The session goes on until the owner's Hermes has heard of the end, wrist down or not.
        Task {
            if tells, let session { try? await session.liveEnd(call: call) }
            letGo(false)
        }
    }
}
