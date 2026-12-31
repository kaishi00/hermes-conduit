//
//  WatchVoiceCall.swift
//  Conduit Watch
//
//  The one call the Watch app shows, whichever engine runs it: Gemini Live
//  on the Watch itself or Grok on the Hermes host (WatchDirectCallModel,
//  which runs both conversations), or GPT-Live through the Hermes host's
//  audio bridge (WatchBridgeCallModel). The screens read the
//  call from here and send its controls here, so they never depend on the
//  engine.
//

import Combine
import SwiftUI
import WatchKit

/// Why a call ended, when nothing went wrong: the screens don't show
/// these as errors.
enum WatchCallEnd {
    static let byUser = "ended on the Watch"
    static let goodbye = "Hermes said goodbye."
    /// The call's grant has no audio streams left (the host refused one, or
    /// the Watch used them all): only a new call gets more.
    static let streamsSpent = String(localized: "This call can't reconnect to Hermes again. Start the call again.")
    /// A call from Hermes the iPhone kept on its headset (#1204): the
    /// model's part is over, and the call goes on as `onPhone`.
    static let onPhone = "kept on the iPhone's headset"
    /// watchOS gave the call's socket no network, and none ever opened
    /// (WatchNoNetwork, #1346).
    static let noNetwork = String(localized: "Your Watch couldn't get a network connection for the call. Keep your iPhone nearby with Bluetooth on, or join Wi-Fi on the Watch, and try again.")
    /// watchOS 10 refuses every call socket (-1009) whatever the audio
    /// route, headphones included (#1346): a call there ends before it
    /// starts, and says so. Trying again can't help.
    static let oldWatchOS = String(localized: "Calls from the Watch don't work on watchOS 10, which gives them no network connection. Talk to Hermes in Conduit on your iPhone instead.")

    static func canRetry(_ reason: String?) -> Bool {
        !isNormal(reason) && reason != oldWatchOS
    }

    static func isNormal(_ reason: String?) -> Bool {
        guard let reason else { return true }
        return reason == byUser || reason == goodbye || reason == onPhone
    }
}

/// The voice a Watch call talks to, picked on the Watch.
enum WatchVoiceEngine: String, CaseIterable, Identifiable {
    case geminiLive
    case qwenLive
    case gptLive
    case grokLive
    case localLive

    static let storageKey = "watchVoice.engine"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .geminiLive: return String(localized: "Gemini Live")
        case .qwenLive: return String(localized: "Qwen Live")
        case .gptLive: return String(localized: "GPT-Live")
        case .grokLive: return String(localized: "Grok")
        case .localLive: return String(localized: "Local Live")
        }
    }

    var detail: String {
        switch self {
        case .geminiLive: return String(localized: "Connects directly from your Watch")
        case .qwenLive: return String(localized: "Connects directly from your Watch")
        case .gptLive, .grokLive: return String(localized: "Runs on your Hermes host")
        case .localLive: return String(localized: "Your own speech server")
        }
    }

    /// This voice as the iPhone names it (WatchCallVoices).
    var callVoice: WatchCallVoices.Voice {
        switch self {
        case .geminiLive: return .geminiLive
        case .qwenLive: return .qwenLive
        case .gptLive: return .gptLive
        case .grokLive: return .grokLive
        case .localLive: return .localLive
        }
    }

    var symbol: String {
        switch self {
        case .geminiLive: return "sparkles"
        case .qwenLive: return "sparkles"
        case .gptLive: return "waveform.path.ecg"
        case .grokLive: return "bolt.fill"
        case .localLive: return "house.fill"
        }
    }
}

/// The chat a Watch call's requests go into, picked on the Watch.
enum WatchCallChat: String, CaseIterable, Identifiable {
    /// The bot's Bot Chat, with everything said there before.
    case botChat
    /// A new chat with the same bot, for each call.
    case fresh

    static let storageKey = "watchVoice.chat"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .botChat: return String(localized: "Bot Chat")
        case .fresh: return String(localized: "Fresh chat")
        }
    }

    var detail: String {
        switch self {
        case .botChat: return String(localized: "Continues the bot's Bot Chat")
        case .fresh: return String(localized: "Each call starts clean")
        }
    }

    var symbol: String {
        switch self {
        case .botChat: return "bubble.left.and.bubble.right.fill"
        case .fresh: return "square.and.pencil"
        }
    }
}

@MainActor
final class WatchVoiceCall: ObservableObject {
    /// The app's one call: the screens and a call from Hermes answered on
    /// the Watch (HermesWatchCalls) share it.
    static let shared = WatchVoiceCall()

    enum Phase: Equatable {
        case idle
        /// Starting the Watch's audio and asking the iPhone for the call.
        case preparing
        case connecting
        case listening
        case speaking
        case reconnecting
        /// The connection broke and a fresh one waits for the iPhone: the
        /// wrist comes up.
        case lost
        /// Siri or an alarm took the microphone: a tap brings it back.
        case needsTap
        /// A call from Hermes answered here that the iPhone kept, since a
        /// headset (AirPods) was on there (#1204): its voice plays there,
        /// and Mute and End here control it (HermesWatchCalls).
        case onPhone
        case ending
        case ended(String?)
    }

    @Published var engine: WatchVoiceEngine {
        didSet { UserDefaults.standard.set(engine.rawValue, forKey: WatchVoiceEngine.storageKey) }
    }
    /// The chat the wearer's calls go into. A call from Hermes keeps to its
    /// own.
    @Published var chat: WatchCallChat {
        didSet { UserDefaults.standard.set(chat.rawValue, forKey: WatchCallChat.storageKey) }
    }
    /// Opening Conduit starts a call, with no tap on the orb.
    @Published var startsOnOpen: Bool {
        didSet { UserDefaults.standard.set(startsOnOpen, forKey: Self.startsOnOpenKey) }
    }
    static let startsOnOpenKey = "watchStartsCallOnOpen"
    /// Whether coming to the front is an open that starts a call.
    private var callOnOpen = WatchCallOnOpen()
    /// Calls asked for before it's known whether there's a Hermes to call.
    private var deferred = WatchDeferredStarts()
    /// The tapped notification the Watch says is the iPhone's, over
    /// whatever screen is up, until the user has read it (issue 5409).
    @Published private(set) var tappedNotification: WatchCallOnOpen.Tap?
    /// The start handed to the call's model, which begins on a later turn
    /// of the main queue.
    private var startTask: Task<Void, Never>?
    /// A call on open was skipped for the microphone permission: logged
    /// once a launch.
    private var loggedOpenSkip = false
    /// The scene's last phase, nil until SwiftUI reports the first.
    private var scenePhase: ScenePhase?
    /// A call asked for from outside the app (`requestCall`) while the app
    /// wasn't in front yet: it starts once the app is. Only the latest
    /// request is kept; every source asks for the same call.
    private var pendingRequest: (source: String, at: Date)?
    /// The engine of the call on screen, which a change of `engine` during
    /// the call doesn't move.
    @Published private(set) var callEngine: WatchVoiceEngine
    /// The bot tapped on Home for the call on screen; nil for the
    /// hands-free profile (the Watch's button, call on open, Siri, a call
    /// from Hermes).
    @Published private(set) var callAgent: WatchPhoneContext.WatchAgent?
    /// The call answers a call from Hermes, which names its own bot.
    @Published private(set) var answersRing = false
    /// The bot the call screen shows, fixed at the start: the one tapped
    /// on Home, or else the hands-free profile's, first in the iPhone's
    /// list then. A call started before the iPhone's context arrived gets
    /// it from the first context that does, and keeps it. None for a call
    /// from Hermes, which names its own bot, or with a single bot.
    @Published private(set) var shownAgent: WatchPhoneContext.WatchAgent?
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var caption: String?
    @Published private(set) var transcript: [WatchVoiceWire.DirectTurn] = []
    @Published private(set) var isMuted = false
    @Published private(set) var jobsRunning = 0
    @Published private(set) var startUnconfirmed = false
    @Published private(set) var pendingApproval: WatchJobAnswer.Approval?
    /// Who pays for a GPT-Live call, once the host confirmed it.
    @Published private(set) var billing: GPTLiveBilling?
    /// When the call connected, for the call timer.
    @Published private(set) var liveSince: Date?
    @Published private(set) var endedAt: Date?

    let direct = WatchDirectCallModel()
    let bridge = WatchBridgeCallModel()
    private var cancellables: Set<AnyCancellable> = []
    private var refreshQueued = false
    /// The call's words reach the screen at most ten times a second, as on
    /// the iPhone: they come faster than that, and each drew the whole call
    /// screen again.
    private lazy var wordsPacer = LiveTranscriptPublishPacer { [weak self] in self?.showWords() }
    /// The ended call's summary was dismissed: its model's end is old news
    /// until the next call starts.
    private var summaryDismissed = false
    /// The call went on as `onPhone`: what the model shows is old news.
    private var onPhone = false
    /// The model's previous call when a new one was started, until the
    /// model begins the new one: until then, what it shows is old news.
    private var previousModelCall: UInt32?
    /// The call started with no context from the iPhone at all, so the
    /// first one to arrive fixes its bot. A context listing a single bot
    /// fixes none: bars stay bars for the whole call.
    private var awaitsContext = false

    init() {
        let stored = UserDefaults.standard.string(forKey: WatchVoiceEngine.storageKey).flatMap(WatchVoiceEngine.init(rawValue:))
        engine = stored ?? .geminiLive
        callEngine = stored ?? .geminiLive
        chat = UserDefaults.standard.string(forKey: WatchCallChat.storageKey).flatMap(WatchCallChat.init(rawValue:)) ?? .botChat
        startsOnOpen = UserDefaults.standard.object(forKey: Self.startsOnOpenKey) as? Bool ?? true
        // Models publish before they change: read them once the change is in.
        for model in [direct.objectWillChange, bridge.objectWillChange] {
            model.sink { [weak self] _ in self?.queueRefresh() }.store(in: &cancellables)
        }
        // A call started before the iPhone's context arrived (call on open
        // at a cold launch) gets its bot once it does, and keeps it.
        WatchLink.shared.$phoneContext
            .receive(on: DispatchQueue.main)
            .sink { [weak self] context in
                self?.fillShownAgent(from: context)
                self?.endWithoutAHermes(context)
            }
            .store(in: &cancellables)
    }

    /// The iPhone turned out to have guest access only: a call to the wearer's own Hermes has none to
    /// reach. One from Hermes that was answered is that Hermes's to end.
    private func endWithoutAHermes(_ context: WatchPhoneContext?) {
        guard context?.guestOnly == true, isActive, !answersRing else { return }
        takeBackCall()
    }

    /// Only a call that started before any context arrived, and only from
    /// the first one: the bot shown never changes during a call.
    func fillShownAgent(from context: WatchPhoneContext?) {
        guard awaitsContext, let context else { return }
        awaitsContext = false
        guard isActive, !answersRing, callAgent == nil, shownAgent == nil else { return }
        shownAgent = context.agents?.first
    }

    /// A call is starting, running or ending.
    var isActive: Bool {
        switch phase {
        case .idle, .ended: return false
        default: return true
        }
    }

    /// The call screen is up: a call is on, or one just ended and its
    /// summary hasn't been dismissed.
    var isPresenting: Bool { phase != .idle }

    var endedReason: String? {
        if case .ended(let reason) = phase { return reason }
        return nil
    }

    // MARK: Controls

    /// `ring`: the call from Hermes it answers (HermesWatchCalls), which
    /// the iPhone opens it with. `answer`: where its session comes through
    /// the relay, with the call id and engine the start sent to the iPhone
    /// named.
    /// `agent`: the bot tapped on Home, which the iPhone sets the call up
    /// for; nil for the hands-free profile.
    func start(ring: String? = nil, answer: HermesRingAnswer? = nil, engine chosen: WatchVoiceEngine? = nil, agent: WatchPhoneContext.WatchAgent? = nil) {
        guard !isActive else { return }
        // Whatever asked: with guest access only there's no Hermes of the wearer's to call.
        guard ring != nil || !WatchLink.shared.guests.guestOnly else {
            WatchCallLog.shared.note("callRefusedGuestOnly")
            return
        }
        deferred.started()
        // A tap on Home before the iPhone's word was read: a moment later, or not at all.
        if ring == nil, !WatchLink.shared.guests.modeRead {
            let ask = deferred.ask
            WatchLink.shared.guests.whenModeKnown { [weak self] guestOnly in
                guard let self, self.deferred.counts(ask) else { return }
                guard !guestOnly else {
                    WatchCallLog.shared.note("callRefusedGuestOnly")
                    return
                }
                self.start(engine: chosen, agent: agent)
            }
            return
        }
        // The wearer asked for, or answered, their own call: a guest call ends for it.
        WatchGuestLiveCall.makeWay()
        callOnOpen.forgetStartedCall()
        startUnconfirmed = false
        callEngine = chosen ?? engine
        callAgent = ring == nil ? agent : nil
        answersRing = ring != nil
        shownAgent = ring == nil ? (agent ?? WatchLink.shared.phoneContext?.agents?.first) : nil
        awaitsContext = ring == nil && agent == nil && WatchLink.shared.phoneContext == nil
        summaryDismissed = false
        liveSince = nil
        endedAt = nil
        caption = nil
        transcript = []
        isMuted = false
        billing = nil
        onPhone = false
        guard Self.callsWork else {
            WatchCallLog.shared.note("callNotOnThisWatchOS", ["engine": callEngine.rawValue])
            endedAt = Date()
            WKInterfaceDevice.current().play(.failure)
            phase = .ended(WatchCallEnd.oldWatchOS)
            return
        }
        phase = .preparing
        previousModelCall = modelCallID
        let profile = callAgent?.profile
        let engine = callEngine
        let fresh = ring == nil && chat == .fresh
        startTask = Task {
            // Taken back before the model had begun it (takeBackCall).
            guard !Task.isCancelled else { return }
            switch engine {
            case .geminiLive: await direct.start(engine: .gemini, ring: ring, answer: answer, profile: profile, freshChat: fresh)
            case .qwenLive: await direct.start(engine: .qwen, ring: ring, answer: answer, profile: profile, freshChat: fresh)
            case .grokLive: await direct.start(engine: .grok, ring: ring, answer: answer, profile: profile, freshChat: fresh)
            case .localLive: await direct.start(engine: .localLive, ring: ring, answer: answer, profile: profile, freshChat: fresh)
            case .gptLive: await bridge.start(ring: ring, answer: answer, profile: profile, freshChat: fresh)
            }
        }
    }

    /// Watch calls can get a network here: not on watchOS 10 (#1346),
    /// whose Watches (Series 4 and 5, SE 1st generation) can't update.
    static var callsWork: Bool {
        if #available(watchOS 11, *) { return true }
        return false
    }

    /// The start a call on `engine` asks the iPhone for its session with,
    /// as each model sends it.
    static func startRequest(engine: WatchVoiceEngine, callID: UInt32, ring: String?) -> WatchVoiceWire.Message {
        switch engine {
        case .geminiLive: return WatchDirectCallModel.startRequest(engine: .gemini, callID: callID, ring: ring)
        case .qwenLive: return WatchDirectCallModel.startRequest(engine: .qwen, callID: callID, ring: ring)
        case .grokLive: return WatchDirectCallModel.startRequest(engine: .grok, callID: callID, ring: ring)
        case .localLive: return WatchDirectCallModel.startRequest(engine: .localLive, callID: callID, ring: ring)
        case .gptLive: return WatchBridgeCallModel.startRequest(callID: callID, ring: ring)
        }
    }

    func end() {
        guard phase != .onPhone else {
            endOnPhone()
            return
        }
        switch callEngine {
        case .geminiLive, .qwenLive, .grokLive, .localLive: direct.end()
        case .gptLive: bridge.end()
        }
    }

    /// Stops the voice while it speaks; brings the microphone back after
    /// Siri or an alarm.
    func tap() {
        guard phase != .onPhone else { return }
        switch callEngine {
        case .geminiLive, .qwenLive, .grokLive, .localLive: direct.tapOrb()
        case .gptLive: bridge.tapOrb()
        }
    }

    func toggleMute() {
        guard phase != .onPhone else {
            isMuted.toggle()
            HermesWatchCalls.shared.phoneCallMuted(isMuted)
            return
        }
        switch callEngine {
        case .geminiLive, .qwenLive, .grokLive, .localLive: direct.toggleMute()
        case .gptLive: bridge.toggleMute()
        }
    }

    /// The iPhone muted or unmuted the call it kept.
    func phoneMuted(_ muted: Bool) {
        guard phase == .onPhone else { return }
        isMuted = muted
    }

    /// The call the iPhone kept is over, ended here or there.
    func endOnPhone() {
        guard phase == .onPhone else { return }
        endedAt = Date()
        WKInterfaceDevice.current().play(.stop)
        phase = .ended(nil)
    }

    /// Answers the approval the card showed, never one queued behind it.
    func answerApproval(_ approval: WatchJobAnswer.Approval, approve: Bool) {
        switch callEngine {
        case .geminiLive, .qwenLive, .grokLive, .localLive: direct.answerApproval(approval, approve: approve)
        case .gptLive: bridge.answerApproval(approval, approve: approve)
        }
    }

    /// Back to the home screen after a call's summary.
    func dismissEnded() {
        guard case .ended = phase else { return }
        summaryDismissed = true
        phase = .idle
        caption = nil
        transcript = []
        liveSince = nil
        endedAt = nil
    }

    func scenePhaseChanged(_ newPhase: ScenePhase) {
        direct.scenePhaseChanged(newPhase)
        bridge.scenePhaseChanged(newPhase)
        // Opened: the first active since launch, or the first since the
        // app went to the background (either can pass through inactive on
        // the way). A wrist raise never left inactive and starts nothing:
        // watchOS keeps the app frontmost (inactive) with the wrist down,
        // and only backgrounds it on a press of the crown or once Return
        // to Clock runs out (WatchKit, "Taking advantage of frontmost app
        // state").
        scenePhase = newPhase
        if newPhase != .active { callOnOpen.resignedActive(toBackground: newPhase == .background) }
        // Said when it was tapped: old news at the next open. A reply that
        // wasn't sent is said until it's read.
        if newPhase == .background, tappedNotification == .onPhone { tappedNotification = nil }
        if newPhase == .background { deferred.leftTheApp() }
        if newPhase == .active {
            let openWaited = deferred.cameToTheFront()
            if let request = pendingRequest {
                pendingRequest = nil
                let age = Date().timeIntervalSince(request.at)
                if age < Self.requestLifetime {
                    startRequested(source: request.source)
                } else {
                    WatchCallLog.shared.note("callRequestExpired", ["source": request.source, "seconds": Int(age)])
                }
            }
            if callOnOpen.becameActive() || openWaited { startOnOpenIfWanted() }
        }
        // Call diagnostics only: an idle wrist raise isn't worth a line.
        guard isActive else { return }
        WatchCallLog.shared.note("scenePhase", ["phase": "\(newPhase)", "reachable": WatchLink.shared.isReachable])
    }

    /// How long a call asked for before the app came to the front still
    /// starts when it does.
    static let requestLifetime: TimeInterval = 60

    /// A call asked for from outside the app: the Action button or a
    /// control (watchOS 26), the watch face complication or a shortcut
    /// (TalkToHermesIntent, WatchCallURL). It starts whatever Call on open
    /// says, and from a wrist raise too: the press asked for it.
    func requestCall(source: String) {
        WatchCallLog.shared.note("callRequested", ["source": source, "screen": scenePhase.map { "\($0)" } ?? "launching"])
        guard scenePhase == .active else {
            if let older = pendingRequest {
                WatchCallLog.shared.note("callRequestReplaced", ["source": older.source, "by": source])
            }
            pendingRequest = (source, Date())
            return
        }
        startRequested(source: source)
    }

    private func startRequested(source: String) {
        let ask = deferred.ask
        WatchLink.shared.guests.whenModeKnown { [weak self] guestOnly in
            // Guest access only: the shared bots are on Home, and there's no Hermes of the wearer's to call.
            guard let self, !guestOnly else { return }
            guard self.deferred.counts(ask) else {
                WatchCallLog.shared.note("callRequestSuperseded", ["source": source])
                return
            }
            // Gone from the front while it waited: it starts when the app is back, as one asked for then.
            guard self.scenePhase == .active else {
                self.pendingRequest = (source, Date())
                return
            }
            self.startRequestedNow(source: source)
        }
    }

    private func startRequestedNow(source: String) {
        // A call from Hermes ringing or answered is the call.
        guard !isActive, !HermesWatchCalls.shared.holdsCall else {
            WatchCallLog.shared.note("callRequestDropped", ["source": source, "callOn": isActive, "hermesCall": HermesWatchCalls.shared.holdsCall])
            return
        }
        // On watchOS 10, start() ends it at once and logs callNotOnThisWatchOS.
        if Self.callsWork { WatchCallLog.shared.note("callStartedOnRequest", ["source": source, "engine": engine.rawValue]) }
        dismissEnded()
        start()
    }

    private func startOnOpenIfWanted() {
        let ask = deferred.ask
        WatchLink.shared.guests.whenModeKnown { [weak self] guestOnly in
            // Another call, or a notification tapped to open this one, came meanwhile: that decides.
            guard let self, !guestOnly, self.deferred.openCounts(ask) else { return }
            switch self.scenePhase {
            case .active: self.startOnOpenNow()
            case .inactive: self.deferred.openWaitsForTheWrist(ask)
            default: break
            }
        }
    }

    private func startOnOpenNow() {
        // A call from Hermes ringing or answered is the call.
        // On watchOS 10 the home screen says calls don't work there.
        // Opening the app never ends a guest call that's on.
        guard !isScreenshotFixture, Self.callsWork, startsOnOpen, !isActive, !HermesWatchCalls.shared.holdsCall, !WatchGuestLiveCall.isAnyOn else { return }
        // Back from the background is an open, however soon after a call
        // ended: reading the summary with the wrist down and up again
        // never leaves inactive. Return to Clock running out on the summary
        // does background the app; opening it after that is an open too
        // (the call is saved on the iPhone).
        // The microphone prompt is left to a tap on Start.
        guard WatchAudio.hasPermission else {
            if !loggedOpenSkip {
                loggedOpenSkip = true
                WatchCallLog.shared.note("callOnOpenSkipped", ["reason": "noMicrophonePermission"])
            }
            return
        }
        WatchCallLog.shared.note("callStartedOnOpen", ["engine": engine.rawValue])
        dismissEnded()
        start()
        callOnOpen.startedCall()
    }

    /// A notification mirrored from the iPhone was tapped here, which opens
    /// Conduit: only a call from Hermes starts a call (issue 5409). The
    /// rest are the iPhone's, and the Watch says so.
    func notificationTapped(identifier: String, category: String, action: String) {
        let tap = WatchCallOnOpen.tap(identifier: identifier, category: category, action: action)
        WatchCallLog.shared.note("notificationTapped", ["tap": "\(tap)", "screen": scenePhase.map { "\($0)" } ?? "launching"])
        guard tap != .call else { return }
        deferred.notificationTapped()
        // A call the user is in goes on.
        if callOnOpen.notificationTapped(), isActive { takeBackCall() }
        tappedNotification = tap
    }

    /// The Open Conduit complication, for picking a voice or a bot first: this
    /// open starts no call, whatever Call on open says, as with a tapped
    /// notification that isn't a call.
    func openedForHome() {
        WatchCallLog.shared.note("openedForHome", ["screen": scenePhase.map { "\($0)" } ?? "launching"])
        deferred.notificationTapped()
        // A call the user is in goes on; the summary of one that ended goes, for Home.
        if callOnOpen.notificationTapped(), isActive { takeBackCall() }
        dismissEnded()
    }

    func dismissTappedNotification() { tappedNotification = nil }

    /// Ends the call this open just started, all of it at once, so the next
    /// call can start: straight back to the home screen, with no summary of
    /// a call nobody asked for.
    private func takeBackCall() {
        WatchCallLog.shared.note("callOnOpenTakenBack")
        startTask?.cancel()
        summaryDismissed = true
        switch callEngine {
        case .geminiLive, .qwenLive, .grokLive, .localLive: direct.end()
        case .gptLive: bridge.endAtOnce()
        }
        phase = .idle
    }

    // MARK: Screenshot fixture

    /// Set by `-conduitScreenshotCall home|speaking|listening|ended|approval|approvalDenyOnly` (debug builds only):
    /// the App Store screenshot run (scripts/app-store) shows a call in that
    /// state with no audio or connection behind it.
    private(set) var isScreenshotFixture = false

    func applyScreenshotFixture(arguments: [String] = ProcessInfo.processInfo.arguments) {
        #if DEBUG
        guard let index = arguments.firstIndex(of: "-conduitScreenshotCall"), index + 1 < arguments.count else { return }
        isScreenshotFixture = true
        if arguments[index + 1] == "home" { return }
        // Demo content, English only like the rest of the demo world.
        let now = Date()
        callEngine = engine
        transcript = [
            .init(role: .user, text: "What's on my calendar this afternoon?", at: now.addingTimeInterval(-70)),
            .init(role: .assistant, text: "Two things: a dentist appointment at 3, and Maya's soccer practice at 5:30. Want me to set a reminder to leave by 2:40?", at: now.addingTimeInterval(-62)),
            .init(role: .user, text: "Yes, and text Maya's coach that we might be ten minutes late.", at: now.addingTimeInterval(-40)),
            .init(role: .assistant, text: "Reminder set for 2:40. I've drafted the text to Coach Rivera and started a job to send it.", at: now.addingTimeInterval(-30)),
        ]
        liveSince = now.addingTimeInterval(-83)
        jobsRunning = 1
        switch arguments[index + 1] {
        case "ended":
            endedAt = now
            phase = .ended(nil)
        case "listening":
            phase = .listening
        case "approval", "approvalDenyOnly":
            // A Local Live call's own request, on the job approvals' card.
            pendingApproval = WatchJobAnswer.Approval(
                grantID: "", jobID: "", title: "Delete the old build folder", requestID: "fixture",
                command: "rm -rf ~/Projects/site/build", description: "",
                canApproveOnce: arguments[index + 1] == "approval")
            phase = .speaking
        default:
            caption = transcript.last?.text
            phase = .speaking
        }
        #endif
    }

    // MARK: State

    private func queueRefresh() {
        guard !refreshQueued else { return }
        refreshQueued = true
        WatchVoiceMain.async { [weak self] in
            guard let self else { return }
            self.refreshQueued = false
            self.refresh()
        }
    }

    private func refresh() {
        // The model's part of a call the iPhone kept is over.
        guard !summaryDismissed, !isScreenshotFixture, !onPhone else { return }
        let next: Phase
        switch callEngine {
        case .geminiLive, .qwenLive, .grokLive, .localLive: next = Self.phase(direct.phase)
        case .gptLive: next = Self.phase(bridge.phase)
        }
        // Only a dismissed summary goes back to the home screen: a model
        // at rest before its start has run isn't the end of the call, and
        // still holds the last call's lines; nor is the end it still shows.
        if next == .idle { return }
        if let previous = previousModelCall {
            guard modelCallID != previous else { return }
            previousModelCall = nil
        }
        switch callEngine {
        case .geminiLive, .qwenLive, .grokLive, .localLive:
            show(direct.isMuted, in: \.isMuted)
            show(direct.runningJobs + direct.relayJobsRunning, in: \.jobsRunning)
            show(direct.starts.unconfirmed, in: \.startUnconfirmed)
            show(direct.pendingApproval, in: \.pendingApproval)
        case .gptLive:
            show(bridge.isMuted, in: \.isMuted)
            show(bridge.relayJobsRunning, in: \.jobsRunning)
            show(bridge.starts.unconfirmed, in: \.startUnconfirmed)
            show(bridge.pendingApproval, in: \.pendingApproval)
            show(bridge.billing, in: \.billing)
        }
        // A state's words come with it: only a growing line waits.
        let words = modelWords
        if phase != next {
            showWords()
        } else if words.caption != caption || words.transcript != transcript {
            wordsPacer.changed(count: words.transcript.count)
        }
        if case .ended(.some(WatchCallEnd.onPhone)) = next {
            onPhone = true
            caption = nil
            transcript = []
            isMuted = false
            billing = nil
            jobsRunning = 0
            startUnconfirmed = false
            liveSince = Date()
            WKInterfaceDevice.current().play(.start)
            phase = .onPhone
            return
        }
        if liveSince == nil, next == .listening || next == .speaking {
            liveSince = Date()
            WKInterfaceDevice.current().play(.start)
        }
        if case .ended(let reason) = next, endedAt == nil {
            endedAt = Date()
            WKInterfaceDevice.current().play(WatchCallEnd.isNormal(reason) ? .stop : .failure)
        }
        if phase != next { phase = next }
    }

    private var modelWords: (caption: String?, transcript: [WatchVoiceWire.DirectTurn]) {
        switch callEngine {
        case .geminiLive, .qwenLive, .grokLive, .localLive: return (direct.caption, direct.transcript)
        case .gptLive: return (bridge.caption, bridge.transcript)
        }
    }

    /// Can come a moment after the change that asked for it: by then the
    /// call may be over, on the iPhone, or another's.
    private func showWords() {
        guard !summaryDismissed, !isScreenshotFixture, !onPhone, previousModelCall == nil else { return }
        let words = modelWords
        show(words.caption, in: \.caption)
        show(words.transcript, in: \.transcript)
    }

    /// Publishes a change only: a model changes many times a second, mostly
    /// in what no screen shows, and every publish draws the screens again.
    private func show<Value: Equatable>(_ value: Value, in path: ReferenceWritableKeyPath<WatchVoiceCall, Value>) {
        if self[keyPath: path] != value { self[keyPath: path] = value }
    }

    private var modelCallID: UInt32 {
        switch callEngine {
        case .geminiLive, .qwenLive, .grokLive, .localLive: return direct.callID
        case .gptLive: return bridge.callID
        }
    }

    private static func phase(_ phase: WatchDirectCallModel.Phase) -> Phase {
        switch phase {
        case .idle: return .idle
        case .preparing: return .preparing
        case .connecting: return .connecting
        case .listening: return .listening
        case .speaking: return .speaking
        case .reconnecting: return .reconnecting
        case .lost: return .lost
        case .needsTap: return .needsTap
        case .ending: return .ending
        case .ended(let reason): return .ended(reason)
        }
    }

    private static func phase(_ phase: WatchBridgeCallModel.Phase) -> Phase {
        switch phase {
        case .idle: return .idle
        case .preparing: return .preparing
        case .connecting: return .connecting
        case .listening: return .listening
        case .speaking: return .speaking
        case .reconnecting: return .reconnecting
        case .needsTap: return .needsTap
        case .ending: return .ending
        case .ended(let reason): return .ended(reason)
        }
    }
}
