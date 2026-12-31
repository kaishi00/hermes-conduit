//
//  VoiceConversationController.swift
//  Conduit
//

import Combine
import Foundation

@MainActor
final class VoiceConversationController: ObservableObject {
    struct Configuration: Equatable {
        /// Conservative acoustic barge-in threshold, unchanged from the
        /// legacy single VAD threshold. Listening-side speech detection no
        /// longer uses this value; it adapts via `speechDetector` instead.
        var bargeInActivityThreshold: Float = 0.075
        /// The Standard pause; `VoiceTurnPause` has the longer ones.
        var trailingSilence: TimeInterval = 1.25
        var idleSilence: TimeInterval = 12
        /// The longest turn, hands-free or held: room to read a passage
        /// aloud, while a voice in the background can't hold a turn open for
        /// good. Its recording (9.6 MB) stays under Hermes' 25 MB upload limit.
        var maximumUtterance: TimeInterval = 300
        /// A press shorter than this is a tap, not a turn: nothing is sent.
        var pushToTalkMinimumHold: TimeInterval = 0.3
        var bargeInDuration: TimeInterval = 0.3
        /// Speech over a reply may fall under the threshold for one
        /// microphone level, a consonant or the gap between two words,
        /// without starting `bargeInDuration` over. The quiet level comes
        /// within this long of the loud one before it (one comes every 20 ms
        /// or so), and the next loud one within twice this. Any more, and
        /// coughs, knocks and typing would stop replies too.
        var bargeInDipTolerance: TimeInterval = 0.04
        var speechDetector = VoiceSpeechDetectorConstants()
    }

    @Published private(set) var state: VoiceConversationState = .idle {
        didSet { if oldValue == .speaking, state != .speaking { traceReplyEnded() } }
    }
    @Published private(set) var latestTranscript = ""
    /// Words Hermes has recognized so far in the open utterance, when the
    /// profile streams speech-to-text (`stt.streaming`). Cleared when the
    /// next listening window opens.
    @Published private(set) var liveTranscript = ""
    @Published private(set) var lastBargeInState: VoiceConversationState?
    /// The current listening window steers the running Hermes turn instead
    /// of starting a new one: the user spoke while Hermes was thinking.
    @Published private(set) var isSteeringTurn = false
    @Published private(set) var isOutputMuted = false
    @Published private(set) var isMicrophonePaused = false { didSet { syncHeadsetMute() } }
    /// The profile's push-to-talk setting (#886), for the voice screen.
    /// Whether it applies right now is `isPushToTalkActive`.
    @Published private(set) var isPushToTalkEnabled = false
    /// The push-to-talk button is held: the listening window stays open
    /// through silence until it is released.
    @Published private(set) var isPushToTalkHeld = false
    /// Latest raw microphone input peak from the capture service. This is
    /// presentation state: it moves whenever audio reaches Conduit,
    /// regardless of whether the speech detector classifies it as speech,
    /// and returns to zero whenever capture is paused, stopped, suspended,
    /// or interrupted.
    ///
    /// Read from `microphoneMeter`, which publishes on its own: the meter
    /// ticks up to 20 times a second, and only the level bars draw it. On
    /// the controller every tick re-rendered the whole voice sheet
    /// (issue 1970).
    var microphoneLevel: Float { microphoneMeter.level }
    let microphoneMeter = VoiceMicrophoneMeter()
    /// Publication clock for meter throttling: level events arrive at tap
    /// buffer rate (~50 Hz), far faster than any useful UI animation, and
    /// every @Published assignment re-renders observing surfaces.
    private var lastMeterPublication: Date?
    /// Automatic speaker-safe suspension while Hermes is audibly playing on
    /// a route whose output can feed the microphone. Deliberately separate
    /// from `isMicrophonePaused`: that flag is explicit user intent ("Microphone
    /// paused"), this one is Conduit protecting the barge-in detector from
    /// the assistant's own TTS and must never read as a user-selected pause.
    @Published private(set) var isPlaybackCaptureSuspended = false
    /// The conversation failed because another app took the audio (a phone
    /// call, Siri): CarPlay listens again once it gives the audio back.
    /// Cleared by the next listening window.
    private(set) var failedForAudioInterruption = false
    @Published private(set) var conversationTranscript: [VoiceConversationTranscriptEntry] = []
    /// Set by `suspendRuntimeForLifecycle()` until the runtime is explicitly
    /// re-armed by a fresh listen or torn down by `stop()`. Suspended runtime
    /// state rejects capture events outright: `hasLiveVoiceSession` remains
    /// LOGICAL ownership (the conversation is restorable) and must never be
    /// read as a claim that capture is live.
    private(set) var isRuntimeSuspended = false { didSet { syncHeadsetMute(); noteUseChanged() } }
    private var preferences = VoiceProfilePreferences()

    let configuration: Configuration
    private let capture: AudioCaptureService
    private let playback: SpeechPlaybackService
    private let deviceTranscriber: DeviceSpeechTranscriptionService
    private var gateway: VoiceGatewayService?
    /// Decides whether acoustic barge-in is safe while Hermes speaks.
    /// Production reads the live AVAudioSession route; tests inject a fixed
    /// or mutable policy so route classification is deterministic.
    private let routePolicyProvider: @MainActor () -> VoiceBargeInRoutePolicy
    private let submit: @MainActor (String) async -> Bool
    /// Why the chat refused a transcript, when the app knows (another app
    /// holds the chat, or a rewind is counting its turns); nil for the
    /// generic failure.
    private let submitRefusal: @MainActor () -> String?
    /// Cancels the authoritative Hermes turn. Returns whether the
    /// cancellation actually succeeded (true also when there was nothing
    /// left to cancel). Call sites that only need the interrupt to have been
    /// *attempted* (barge-in, manual Interrupt, spoken End Conversation)
    /// discard the result; the suspended-orphan path acts on it.
    private let interrupt: @MainActor () async -> Bool
    /// Adds the user's words to the running Hermes turn without stopping
    /// it (Hermes' steer). With no running turn the words become a new
    /// turn instead; a failed steer is dropped and the turn carries on.
    /// Nil turns speech while Hermes thinks off: it is then ignored.
    private let steerTurn: (@MainActor (String) async -> VoiceSteerOutcome)?
    /// Whether words sent now wait for a turn of their own behind the
    /// running one (a busy chat set to Queue).
    private let queuesBehindRunningTurn: @MainActor () -> Bool
    /// A steer that reaches Hermes after its last tool call runs as its own
    /// turn once the reply finishes. Set when the steered turn completes,
    /// so the conversation adopts that follow-up reply while it listens.
    private var promotedSteerReplyDeadline: Date?
    /// How long after a steered turn completes its follow-up reply is
    /// still adopted.
    var promotedSteerReplyWindow: TimeInterval = 30
    private var steerSentThisTurn = false
    /// A late steer's follow-up reply that started while the steered reply
    /// was still playing, held until that speech settles.
    private var heldPromotedSteerEvents: [VoiceAssistantEvent] = []
    /// Approvals already said out loud in this conversation, by request.
    private var announcedApprovals: Set<String> = []
    /// An approval's notice that couldn't be said yet (the user was
    /// speaking), and whether it still waits when it can be.
    private var pendingApprovalNotice: (line: String, stillWaiting: @MainActor () -> Bool)?
    /// The notice playing ends its own speech, then the microphone opens
    /// for the yes or no while Hermes' turn waits on it.
    private var approvalNoticeOpensAnswerWindow = false
    /// Installed by AppState: the authoritative Voice Close teardown
    /// (persist mute → `endVoiceSession` → sheet dismissal). A spoken End
    /// Conversation phrase converges on it instead of a second teardown;
    /// nil falls back to the controller-owned `stop()`.
    private let endConversationRequest: (@MainActor () -> Void)?
    /// Background-job seam (issue #163): spoken job commands and the
    /// hand-back of finished jobs. Nil disables both, leaving the
    /// conversation exactly as before.
    private let backgroundJobs: VoiceBackgroundJobHandling?
    /// Submission of a finished job's hand-back into the voice session.
    /// Kept apart from `utteranceTask` so it never aliases a user turn.
    private var backgroundNoticeTask: Task<Void, Never>?
    /// The deferred delivery check scheduled when listening opens.
    private var backgroundNoticeDeliveryTask: Task<Void, Never>?
    /// Releases an accepted hand-back whose reply never starts, so one
    /// silent turn cannot block every later job update while the user is
    /// away. Cancelled once the reply starts or a spoken turn takes over.
    private var backgroundHandBackWatchdogTask: Task<Void, Never>?
    /// How long an accepted hand-back may wait for its reply to start.
    var backgroundHandBackStartTimeout: Duration = .seconds(60)
    private var captureEventsTask: Task<Void, Never>?
    private enum SpeechQueueItem: Equatable {
        case text(String)
        /// The end of an acknowledgement: its stream finishes here.
        case boundary
    }
    private var speechDeltas: [SpeechQueueItem] = []
    /// Keeps a persona's emoji and *narrated actions* out of speech; the
    /// transcript still shows the full reply.
    private var spokenTextFilter = SpokenTextFilter()
    /// The last reply this conversation took as its own turn's (or said
    /// as one Hermes started itself), so its replay isn't said again.
    private var lastOwnReply: String?
    private var isDrainingSpeech = false
    private var speechStream: VoiceSpeechStream?
    private var assistantFinished = false
    private var receivedAssistantDelta = false
    private var lastInterimAssistantText: String?
    /// Hermes' acknowledgement is queued or playing while its turn works on.
    private var isSpeakingAcknowledgement = false
    private var utteranceStartedAt: Date?
    private var lastSpeechAt: Date?
    /// The speech over a reply being counted toward `bargeInDuration`.
    private lazy var talkOverSpeech = TalkOverDetector(
        threshold: configuration.bargeInActivityThreshold,
        duration: configuration.bargeInDuration,
        dipTolerance: configuration.bargeInDipTolerance
    )

    /// Names the conversation in Last connection's trace; nil (tests) keeps
    /// it out.
    var traceName: String?
    /// Whether this conversation's audio cancels Hermes' own voice from the
    /// microphone, for the trace.
    var traceCancelsEcho: @MainActor () -> Bool = { false }
    /// The trace run this conversation opened (`LiveCallTrace.run`).
    private var traceRun: Int?
    /// The reply being spoken, heard by an open microphone.
    private var talkOverLevels: TalkOverLevels?
    /// The microphone's state over the reply, as last noted.
    private var tracedReplyMicrophone: String?
    /// The microphone's route and echo cancelling, as last noted.
    private var tracedMicrophone: String?
    /// System uptime at the press: a clock change can't turn a hold into a tap.
    private var pushToTalkPressedAt: TimeInterval?
    /// Whether a surface that can hold the push-to-talk button presents
    /// the conversation. AppState answers false for CarPlay and for a call
    /// from Hermes, which stay hands-free with push to talk on.
    private let pushToTalkSurfaceAvailable: @MainActor () -> Bool
    private var isForegroundActive = true
    /// App-level foreground state, deliberately separate from
    /// `isForegroundActive`: the phone scene is on screen (or CarPlay
    /// presents the shared conversation while the phone is locked). Asking
    /// iOS to present a permission alert, and running a provider test from
    /// Voice settings, need the app on screen — NOT a presenting Voice
    /// surface. The surface gate is false whenever the Voice sheet is
    /// closed, which is exactly the state Voice settings is in, so reading
    /// it here refuses legitimate settings actions.
    private var isApplicationForegroundActive = true
    /// Hands-free listening while the phone is locked or Conduit is in the
    /// background ("Keep listening when locked"). Nobody can tap Listen or
    /// unpause then, so silence never pauses the microphone and every reply
    /// opens the next listening turn. Only while the conversation is still
    /// running: a session that failed or closed in the background reads
    /// false even before AppState restates the gate.
    var isBackgroundListening: Bool { isBackgroundListeningRequested && isConversationRunning }
    private var isBackgroundListeningRequested = false
    private var isVoiceSessionActive = false { didSet { syncHeadsetMute(); noteUseChanged() } }
    private var isAwaitingVoiceAssistant = false
    private var awaitedAssistantResponseStarted = false
    /// The words this conversation waits on were queued behind a turn
    /// Hermes started itself: until that one ends its reply isn't theirs
    /// (issue 5278). Set only while `isAwaitingVoiceAssistant` is.
    private var waitsBehindUnaskedTurn = false
    /// Every session id POSITIVELY confirmed to route this conversation's
    /// assistant stream: the id captured at `beginVoiceTurn` plus any runtime
    /// rebind admitted while the turn is live. Hermes events carry runtime
    /// routing ids, so raw equality with the captured id alone would silently
    /// drop the assistant's voice the moment a resume rebinds the runtime.
    private var expectedAssistantSessionIDs: Set<String> = []
    /// Set when a suspension retired the voice-side continuation of a
    /// still-running Hermes turn. The next user submission cancels that
    /// orphaned turn first (user-initiated, same seam as Stop) so its late
    /// events can never alias onto the new turn's ownership.
    private var suspendedInFlightTurnOrphaned = false
    private var operationGeneration: UInt64 = 0
    /// Monotonic revision bumped by `pauseMicrophone()`, teardown/stop, and
    /// unmute requests so a queued headset-unmute `Task` cannot undo a newer
    /// mute or run after teardown.
    private var muteRequestRevision: UInt64 = 0
    private var initialWidgetCaptureAuthorization: WidgetInitialCaptureAuthorization?
    private var utteranceTask: Task<Void, Never>?
    /// Live speech-to-text for the open listening window: opened when speech
    /// starts, fed the recording as it grows, finished with the utterance.
    private var liveTranscription: VoiceLiveTranscription?
    private var liveTranscriptionOpening: Task<Void, Never>?
    /// The utterance's session while it delivers the final transcript.
    private var finishingLiveTranscription: VoiceLiveTranscription?
    /// Bumped per listening window, so a session that opens late, or a
    /// partial from an earlier window, can't land in this one.
    private var liveTranscriptionWindow: UInt64 = 0
    /// The window that already tried to open a session: one attempt per
    /// window, so a failed open isn't retried on every level event.
    private var liveTranscriptionAttemptedWindow: UInt64?
    private var liveTranscriptionSentBytes = 0
    /// Why the user's speech server failed this utterance, for the error.
    private var speechServerFailure: String?
    private var bargeInTask: Task<Void, Never>?
    private var speechDrainTask: Task<Void, Never>?
    private var speechDrainRevision: UInt64 = 0
    private var isProviderTestRunning = false { didSet { syncHeadsetMute(); noteUseChanged() } }
    private let headsetMute: HeadsetMicrophoneMute
    private var activeAssistantTranscriptEntryID: UUID?
    /// Adaptive listening-side speech detector (issue #130). Acoustic
    /// barge-in does not use it; that path keeps the conservative fixed
    /// threshold in `configuration.bargeInActivityThreshold`.
    private var speechDetector: VoiceSpeechDetector
    /// The room's level while Hermes thinks, learned from the barge-in
    /// monitor. A steer window opens mid-speech, so its detector starts
    /// from this floor rather than learning one from the user's voice.
    /// Each turn learns its own; a steer's return to thinking keeps it.
    private var thinkingRoom: VoiceRoomNoiseFloor

    /// The floor a steer window would start from now (tests).
    var thinkingNoiseFloor: Float? { thinkingRoom.floor }

    init(
        capture: AudioCaptureService? = nil,
        playback: SpeechPlaybackService? = nil,
        deviceTranscriber: DeviceSpeechTranscriptionService? = nil,
        gateway: VoiceGatewayService? = nil,
        configuration: Configuration = Configuration(),
        routePolicyProvider: (@MainActor () -> VoiceBargeInRoutePolicy)? = nil,
        submit: @escaping @MainActor (String) async -> Bool,
        interrupt: @escaping @MainActor () async -> Bool,
        steer: (@MainActor (String) async -> VoiceSteerOutcome)? = nil,
        queuesBehindRunningTurn: (@MainActor () -> Bool)? = nil,
        onEndConversation: (@MainActor () -> Void)? = nil,
        backgroundJobs: VoiceBackgroundJobHandling? = nil,
        pushToTalkSurfaceAvailable: (@MainActor () -> Bool)? = nil,
        submitRefusal: (@MainActor () -> String?)? = nil,
        headsetMute: HeadsetMicrophoneMute? = nil,
        onUseChanged: (@MainActor () -> Void)? = nil
    ) {
        self.onUseChanged = onUseChanged
        let capture = capture ?? AVAudioCaptureService()
        self.capture = capture
        self.playback = playback ?? AVSpeechPlaybackService()
        self.deviceTranscriber = deviceTranscriber ?? AppleOnDeviceSpeechTranscriber()
        self.gateway = gateway
        self.configuration = configuration
        speechDetector = VoiceSpeechDetector(constants: configuration.speechDetector)
        thinkingRoom = VoiceRoomNoiseFloor(constants: configuration.speechDetector)
        // Built here (not as a default parameter value) so the live route
        // read stays in MainActor context, matching the capture default.
        if let routePolicyProvider {
            self.routePolicyProvider = routePolicyProvider
        } else {
            self.routePolicyProvider = { VoiceBargeInRoutePolicy.current() }
        }
        self.submit = submit
        self.submitRefusal = submitRefusal ?? { nil }
        self.interrupt = interrupt
        self.steerTurn = steer
        self.queuesBehindRunningTurn = queuesBehindRunningTurn ?? { false }
        self.endConversationRequest = onEndConversation
        self.backgroundJobs = backgroundJobs
        self.pushToTalkSurfaceAvailable = pushToTalkSurfaceAvailable ?? { true }
        // Resolved here, not as a default argument: those are evaluated
        // outside the main actor.
        self.headsetMute = headsetMute ?? .shared
        captureEventsTask = Task { [weak self, capture] in
            for await event in capture.events {
                guard !Task.isCancelled else { return }
                self?.handleCaptureEvent(event)
            }
        }
    }

    deinit { captureEventsTask?.cancel() }

    /// Swaps the gateway for FUTURE operations only (pinned Option B
    /// semantics): an in-flight conversation keeps the gateway it captured at
    /// its operation boundaries, and the caller that replaces connection
    /// ownership must stop this controller first — the server-replacement
    /// boundary in `AppState.retireSpeechOperationsForServerReplacement`
    /// does. A plain swap is deliberately not an ownership change: capability
    /// refreshes install fresh-but-equivalent instances (same bridge, server,
    /// and profile) mid-conversation by design, so pointer inequality is not
    /// a signal that the old operation's server authority ended.
    func setGateway(_ gateway: VoiceGatewayService?) {
        self.gateway = gateway
    }

    /// Establishes explicit ownership of assistant events for one voice turn.
    /// UI integration should refresh this when a fresh session is created.
    func beginVoiceTurn(sessionID: String) {
        // With push-to-talk nothing takes the microphone yet, but the owner's call is on.
        VoiceAudioSessionCoordinator.shared.guestCallMustYield()
        isVoiceSessionActive = true
        isAwaitingVoiceAssistant = false
        awaitedAssistantResponseStarted = false
        expectedAssistantSessionIDs = [sessionID]
        conversationTranscript.removeAll(keepingCapacity: true)
        activeAssistantTranscriptEntryID = nil
        announcedApprovals = []
        endApprovalNotice()
    }

    /// Adds session ids an admitted resume positively rebound to this
    /// conversation while the voice turn is live (runtime-old → runtime-new).
    /// `ofConversationContaining` is the reconciled conversation's accepted
    /// id set: the extension only applies when the turn's captured ids
    /// POSITIVELY overlap it, so a reconcile belonging to a different
    /// conversation can never inject its runtime into this turn's ownership.
    /// Inactive sessions ignore the call: a fresh turn's capture starts from
    /// its own id only.
    func extendAssistantSessionIDs(
        _ sessionIDs: Set<String>,
        ofConversationContaining knownIDs: Set<String>
    ) {
        guard isVoiceSessionActive,
              !expectedAssistantSessionIDs.isEmpty,
              !expectedAssistantSessionIDs.isDisjoint(with: knownIDs) else { return }
        expectedAssistantSessionIDs.formUnion(sessionIDs.filter { !$0.isEmpty })
    }

    func endVoiceSession() { stop() }

    func setProfilePreferences(_ preferences: VoiceProfilePreferences) {
        self.preferences = preferences
        isOutputMuted = preferences.outputMuted
        let pushToTalk = preferences.pushToTalk == true
        if isPushToTalkEnabled != pushToTalk { isPushToTalkEnabled = pushToTalk }
    }

    /// Push to talk applies: the setting is on and the phone's voice
    /// screen, where the button is, presents the conversation. A locked
    /// phone, CarPlay and calls from Hermes stay hands-free.
    var isPushToTalkActive: Bool {
        isPushToTalkEnabled && !isBackgroundListeningRequested && pushToTalkSurfaceAvailable()
    }

    /// Whether a press would open a window right now. While Hermes works
    /// with nothing to steer into (reply speech queued, output muted, no
    /// steer seam), a press waits for the reply instead.
    var canPushToTalkNow: Bool {
        guard isPushToTalkActive, !isPushToTalkHeld, state != .transcribing else { return false }
        switch state {
        case .thinking:
            return isPlaybackCaptureSuspended || isSteerAvailable
        case .muted:
            return isPlaybackCaptureSuspended
        default:
            return true
        }
    }

    /// Push to talk's press from the button. The press is taken at once, so
    /// a release that lands before the window opens still finds it held.
    /// Returns false when the press does nothing (`canPushToTalkNow`).
    @discardableResult
    func pressPushToTalk() -> Bool {
        guard claimPushToTalkPress() else { return false }
        Task { await openPushToTalkWindow() }
        return true
    }

    /// Push to talk's press: listen until release. Pressing while Hermes
    /// speaks stops the reply first, as talking over it does; pressing while
    /// Hermes works steers the running turn.
    func beginPushToTalk() async {
        guard claimPushToTalkPress() else { return }
        await openPushToTalkWindow()
    }

    private func claimPushToTalkPress() -> Bool {
        guard canPushToTalkNow else { return false }
        isPushToTalkHeld = true
        pushToTalkPressedAt = ProcessInfo.processInfo.systemUptime
        return true
    }

    private func openPushToTalkWindow() async {
        isMicrophonePaused = false
        // A press over an approval's notice answers it: the turn that waits
        // on it goes on.
        stopApprovalNotice()
        if isPlaybackCaptureSuspended || state == .speaking || state == .muted {
            await stopAssistantReplyAndListen()
        } else if state == .thinking {
            bargeInTask?.cancel()
            bargeInTask = nil
            let generation = operationGeneration
            isSteeringTurn = true
            await startListening()
            guard isCurrent(generation) else {
                isSteeringTurn = false
                return
            }
            if isSteeringTurn, state != .listening { resumeTurnAfterSteer() }
        } else if state != .listening {
            await startListening()
        }
        // Released before the window opened: nothing was recorded yet.
        if !isPushToTalkHeld, state == .listening, utteranceTask == nil {
            cancelPushToTalkUtterance()
        } else if state != .listening {
            isPushToTalkHeld = false
        }
    }

    /// Push to talk's release. `send` false is slide-away-to-cancel: the
    /// words are dropped and nothing reaches Hermes. `minimumHold` false is
    /// VoiceOver's Send, a deliberate second tap rather than a hold.
    func endPushToTalk(send: Bool, minimumHold: Bool = true) {
        guard isPushToTalkHeld else { return }
        isPushToTalkHeld = false
        // Still opening: the press drops the window once it opens. Already
        // sent by the length cap: nothing left to do.
        guard state == .listening, utteranceTask == nil else { return }
        let heldFor = pushToTalkPressedAt.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0
        if send, !minimumHold || heldFor >= configuration.pushToTalkMinimumHold {
            scheduleFinishUtterance()
        } else {
            cancelPushToTalkUtterance()
        }
    }

    /// Drops the held window's audio without a transcription or a send.
    private func cancelPushToTalkUtterance() {
        _ = try? capture.finishUtterance()
        resetLiveTranscription()
        if isSteeringTurn {
            resumeTurnAfterSteer()
        } else {
            settleOpenSessionAfterAssistantTurn()
        }
    }

    /// Whether a completed assistant response automatically opens the next
    /// listening turn, and idle silence keeps listening instead of pausing
    /// the microphone. It does not control session lifetime, user pause,
    /// barge-in, or route policy.
    var isContinuousConversationEnabled: Bool {
        preferences.continuousConversation
    }

    /// Observability seam: the preference blob currently applied to the
    /// controller (mirrors the last `setProfilePreferences`), so hosts and
    /// tests can read back what a preference mutation path actually reapplied.
    var activePreferences: VoiceProfilePreferences {
        preferences
    }

    /// True while a voice session or provider test is armed or live — i.e.
    /// while voice audio ownership may exist or is being acquired — so
    /// audio-adjacent side features (response haptics) stand down.
    ///
    /// Deliberately does NOT key off `state != .idle`: a terminal
    /// `.failed("Audio was interrupted.")` has no live operation and must
    /// not suppress Core Haptics indefinitely. The explicit ownership flags
    /// cover every real ownership window: `startListening` raises
    /// `isVoiceSessionActive` before its permission await (arming window),
    /// all listening/thinking/speaking/muted/transcribing states occur with
    /// it raised, and provider tests raise `isProviderTestRunning`. A failed
    /// arming attempt keeps the flag until the session is stopped or
    /// re-armed — bounded by the voice sheet's lifetime and conservative in
    /// the safe direction.
    var hasLiveVoiceSession: Bool {
        isVoiceSessionActive || isProviderTestRunning
    }

    /// A conversation runs (a call), not a provider test, which raises
    /// isVoiceSessionActive too.
    var hasConversationSession: Bool { isVoiceSessionActive && !isProviderTestRunning }

    /// The user is in this conversation now: not one kept open while the
    /// app is in the background, where Hermes may ring (issue 5271).
    var isConversationInUse: Bool { hasConversationSession && !isRuntimeSuspended }

    /// Told each time `hasConversationSession` or `isConversationInUse`
    /// changed. A provider test raises its two flags one after the other, so
    /// a listener reads the settled state a main-actor turn later.
    private let onUseChanged: (@MainActor () -> Void)?
    private var notedUse = (session: false, inUse: false)

    private func noteUseChanged() {
        let use = (session: hasConversationSession, inUse: isConversationInUse)
        guard use != notedUse else { return }
        notedUse = use
        onUseChanged?()
    }

    /// Observability seam: whether a gateway reference is currently installed.
    /// The server-replacement boundary clears this reference; tests pin the
    /// clearing through here because a stale gateway's failure mode (reaching
    /// the outgoing server's bridge) is behavioral and hard to observe.
    var isGatewayAttached: Bool { gateway != nil }

    /// Voice presentation-surface gate (AppState feeds it): true while at
    /// least one legitimate Voice presentation surface is active — the phone
    /// foreground scene, or CarPlay presenting the shared conversation.
    /// Listening and microphone work only under this gate. Deactivation-side
    /// teardown is owned by the caller: AppState routes an open Voice
    /// conversation through `suspendRuntimeForLifecycle()` (logical
    /// preservation) and a closed one through `stop()` (full teardown).
    ///
    /// This gate is NOT the app-foreground fact: see
    /// `setApplicationForegroundActive(_:)` for the consumers that need the
    /// app on screen rather than a presenting Voice surface.
    func setForegroundActive(_ active: Bool) {
        isForegroundActive = active
    }

    /// App-foreground gate (AppState feeds it alongside the surface gate).
    /// Permission alerts and the settings-launched provider tests are gated
    /// on the app being on screen; a phone Voice surface is not required and
    /// is in fact absent while the user works in Voice settings.
    func setApplicationForegroundActive(_ active: Bool) {
        isApplicationForegroundActive = active
    }

    /// AppState sets this while an open conversation keeps running with the
    /// phone locked, and clears it when the phone presents Voice again.
    func setBackgroundListening(_ active: Bool) {
        isBackgroundListeningRequested = active
    }

    /// Whether the conversation is actually running: listening, or a turn
    /// in flight. An idle or failed session, a paused microphone, or a
    /// suspended runtime has nothing to keep going with the phone locked.
    var isConversationRunning: Bool {
        guard isVoiceSessionActive, !isRuntimeSuspended, !isMicrophonePaused else { return false }
        switch state {
        case .listening, .transcribing, .thinking, .speaking, .muted: return true
        case .idle, .failed: return false
        }
    }

    /// Observability seam: whether the app-foreground gate currently admits
    /// permission and provider-test work. Tests pin it through here because
    /// the failure it guards against — a foreground settings action refused
    /// as though the app were backgrounded — leaves no observable state
    /// behind (no mode change, no surfaced error).
    var isApplicationForegroundGateOpen: Bool { isApplicationForegroundActive }

    func requestOnDeviceTranscriptionPermissions() async -> VoiceProviderTestResult {
        guard isApplicationForegroundActive else {
            return .failure(AppLocalization.string("Voice permissions can only be requested while Conduit is in the foreground.", table: .voice))
        }
        guard await capture.requestPermission() else {
            return .failure(VoiceAudioError.microphonePermissionDenied.localizedDescription)
        }
        guard await deviceTranscriber.requestPermission() else {
            return .failure(AppLocalization.string("Speech Recognition permission is required for on-device transcription.", table: .voice))
        }
        return .success(AppLocalization.string("On-device speech recognition is ready.", table: .voice))
    }

    func startListening(includePreRoll: Bool = false) async {
        failedForAudioInterruption = false
        // Any window but a steer ends the turn whose room was learned.
        if !isSteeringTurn { thinkingRoom.reset() }
        let widgetAuthorization = initialWidgetCaptureAuthorization
        initialWidgetCaptureAuthorization = nil
        guard isForegroundActive else { return }
        guard widgetAuthorization?.mayStartCapture != false else { return }
        // Push to talk: only a held button opens a window. Every automatic
        // relisten (after a reply, an empty transcript, a spoken Stop, the
        // voice screen opening) settles to wait for the next press instead.
        if isPushToTalkActive, !isPushToTalkHeld {
            // A widget's or Shortcut's Talk has done its part once the call
            // waits for the press: the launch ends here, so its deadline
            // never reports it expired over a call the user is in (#1934).
            widgetAuthorization?.conversationDidSettle()
            if isSteeringTurn {
                resumeTurnAfterSteer()
            } else if isVoiceSessionActive {
                releaseHeldCapture()
                settleOpenSessionAfterAssistantTurn()
            } else {
                state = .idle
            }
            return
        }
        let generation = operationGeneration
        isVoiceSessionActive = true
        // A fresh listen re-arms the runtime: suspended state ends here.
        rearmRuntimeAfterCaptureRestart()
        guard let gateway else {
            releaseHeldCapture()
            state = .failed(AppLocalization.string("Voice isn't set up yet. Check Settings > Voice.", table: .voice))
            return
        }
        _ = gateway // keeps the availability check explicit at the state edge.
        guard await capture.requestPermission() else {
            guard isCurrent(generation) else { return }
            releaseHeldCapture()
            state = .failed(VoiceAudioError.microphonePermissionDenied.localizedDescription)
            return
        }
        guard isCurrent(generation), widgetAuthorization?.mayStartCapture != false else { return }
        do {
            try capture.startListening(includePreRoll: includePreRoll)
            widgetAuthorization?.captureDidStart()
            resetLiveTranscription()
            // Starting may choose this conversation's audio (echo-cancelling
            // or not), which decides the route policy: classify it afresh
            // rather than trust a value cached while idle.
            cachedRoutePolicy = nil
            traceMicrophoneStarted()
            // Defense in depth: capture must never end up live over audible
            // playback, whichever flag paused it.
            if isMicrophonePaused || isPlaybackCaptureSuspended { capture.pause() }
            // Fresh listening window: the detector must not inherit noise or
            // speech state from the previous one. A steer opens mid-speech,
            // so it starts from the room heard while Hermes thought.
            if isSteeringTurn, let floor = thinkingRoom.floor {
                speechDetector.reset(learnedNoiseFloor: floor)
            } else {
                speechDetector.reset()
            }
            resetMicrophoneMeter()
            utteranceStartedAt = Date()
            lastSpeechAt = nil
            restartTalkOverSpeech()
            state = .listening
            scheduleBackgroundJobNoticeDelivery()
        } catch {
            // iOS can still refuse the microphone in the background (a route
            // change or another app took it while locked); its raw avfaudio
            // error means nothing on the lock screen or after unlocking.
            state = .failed(isBackgroundListeningRequested
                ? AppLocalization.string("Listening stopped while your phone was locked. Tap Listen to continue.", table: .voice)
                : UserFacingError.message(for: error))
        }
    }

    func installInitialWidgetCaptureAuthorization(_ authorization: WidgetInitialCaptureAuthorization?) {
        initialWidgetCaptureAuthorization = authorization
    }

    /// Keeps the AirPods / headset mute gesture (#331) pointed at this
    /// conversation while it is live, mirroring `isMicrophonePaused` with the
    /// system input mute.
    private func syncHeadsetMute() {
        if hasLiveVoiceSession && !isRuntimeSuspended {
            headsetMute.claim(by: self, muted: isMicrophonePaused) { [weak self] muted in
                guard let self else { return }
                if muted {
                    self.pauseMicrophone()
                } else {
                    self.muteRequestRevision &+= 1
                    let revision = self.muteRequestRevision
                    Task { @MainActor [weak self] in
                        guard let self, self.muteRequestRevision == revision else { return }
                        await self.resumeMicrophone(expectedRevision: revision)
                        if self.muteRequestRevision == revision, self.isMicrophonePaused {
                            self.syncHeadsetMute()
                        }
                    }
                }
            }
        } else {
            headsetMute.release(by: self)
        }
    }

    func pauseMicrophone() {
        muteRequestRevision &+= 1
        // Explicit user intent never discards the speaker-safety fact: while
        // the suspension flag survives, any later listen request during
        // audible playback still routes through the interrupt path instead
        // of resuming a live microphone over Hermes' voice. Presentation is
        // handled by the sheet, which shows the user-paused state whenever
        // `isMicrophonePaused` is set.
        capture.pause()
        resetLiveTranscription()
        speechDetector.reset()
        resetMicrophoneMeter()
        isMicrophonePaused = true
        if state == .speaking { traceReplyMicrophone() }
    }

    func resumeMicrophone() async {
        muteRequestRevision &+= 1
        await resumeMicrophone(expectedRevision: muteRequestRevision)
    }

    private func resumeMicrophone(expectedRevision: UInt64) async {
        guard muteRequestRevision == expectedRevision else { return }
        guard isForegroundActive else { return }
        if isPlaybackCaptureSuspended {
            // On a speaker-safe route there is no "listen while Hermes
            // speaks": a listen request during playback means interrupt.
            await interruptAssistantPlayback(expectedRevision: expectedRevision)
            return
        }
        if !isMicrophonePaused {
            switch state {
            case .idle, .failed:
                await startListening()
            default:
                break
            }
            return
        }
        guard isVoiceSessionActive, muteRequestRevision == expectedRevision else { return }
        do {
            try capture.resume()
            isMicrophonePaused = false
            // Resuming may choose this conversation's audio too (after a
            // lifecycle suspension released it): classify the route afresh.
            cachedRoutePolicy = nil
            traceMicrophoneStarted()
            if state == .speaking { traceReplyMicrophone() }
            // Un-pausing after a lifecycle suspension is a genuine
            // recapture: the runtime gate must end here exactly as it does
            // in startListening(), or a restored previously-paused session
            // would present Listening with a microphone that hears nothing.
            rearmRuntimeAfterCaptureRestart()
            // Pause is a real resource pause, so resume opens a fresh
            // listening window: speech timestamps from before the pause must
            // not immediately finish an utterance or idle-pause again, and
            // the detector must not inherit pre-pause noise/speech state.
            speechDetector.reset()
            utteranceStartedAt = Date()
            lastSpeechAt = nil
            restartTalkOverSpeech()
            // Listen from a settled continuous-OFF session: capture is live
            // again, so the state must not remain .idle.
            if state == .idle { state = .listening }
        } catch {
            state = .failed(UserFacingError.message(for: error))
        }
    }

    /// The speaker-safe manual override for when automatic playback
    /// suspension is active (the sheet's Interrupt control): stop playback,
    /// retire the in-flight assistant turn through the authoritative
    /// interruption seam, and open a fresh microphone window. Pre-roll is
    /// deliberately not reused — while Hermes spoke on an open speaker it
    /// may contain the assistant's own TTS.
    func interruptAssistantPlayback(expectedRevision: UInt64? = nil) async {
        guard isPlaybackCaptureSuspended else { return }
        if let expectedRevision, muteRequestRevision != expectedRevision { return }
        await stopAssistantReplyAndListen(expectedRevision: expectedRevision)
    }

    private func stopAssistantReplyAndListen(expectedRevision: UInt64? = nil) async {
        if let expectedRevision, muteRequestRevision != expectedRevision { return }
        let revision = expectedRevision ?? muteRequestRevision
        bargeInTask?.cancel()
        bargeInTask = nil
        if approvalNoticeOpensAnswerWindow {
            // Interrupt over an approval's notice: the notice stops and the
            // microphone opens for the answer; the turn waiting on it goes on.
            stopApprovalNotice()
            guard muteRequestRevision == revision else { return }
            await openApprovalAnswerWindow(operation: operationGeneration)
            return
        }
        if isAcknowledgementSteerable {
            // Interrupt over Hermes' acknowledgement: it stops and the
            // microphone opens to steer; the work it acknowledged goes on.
            stopAcknowledgement()
            guard muteRequestRevision == revision else { return }
            isMicrophonePaused = false
            let generation = operationGeneration
            isSteeringTurn = true
            await startListening()
            guard isCurrent(generation) else {
                isSteeringTurn = false
                return
            }
            if isSteeringTurn, state != .listening { resumeTurnAfterSteer() }
            return
        }
        cachedRoutePolicy = nil
        // Deliberately leaves lastBargeInState alone: that property records
        // acoustic barge-in provenance, and this path always lands in
        // .listening.
        let generation = operationGeneration
        dropPromotedSteerReply()
        playback.stop()
        cancelSpeechDrainAndStream()
        clearSpeechQueue()
        assistantFinished = false
        let turnStillRunning = isAwaitingVoiceAssistant
        // The in-flight assistant response is intentionally interrupted; its
        // terminal event belongs to the retired turn, not the next one.
        isAwaitingVoiceAssistant = false
        awaitedAssistantResponseStarted = false
        isPlaybackCaptureSuspended = false
        // Manual Interrupt proceeds on the attempt regardless of the
        // cancellation result: the local turn retirement below already
        // re-opened the listening window.
        if turnStillRunning { await cancelRetiredTurn() }
        // The interruption is a real re-entrant async boundary (Hermes
        // cancellation/recovery), and the sheet can close while it is in
        // flight — stop() then advances the generation and tears the session
        // down. The fence stops the stale continuation from resurrecting
        // capture (isCurrent also covers foreground loss and session teardown).
        guard isCurrent(generation) else { return }
        // A newer mute/pause request arriving during the interrupt await wins:
        // never clear `isMicrophonePaused` or restart capture over it.
        guard muteRequestRevision == revision else {
            if state == .speaking { state = .idle }
            return
        }
        // The tap itself is an explicit request to speak now, so a pending
        // user pause ends with it.
        isMicrophonePaused = false
        await startListening()
    }

    /// Stop (the CarPlay voice screen): Hermes' spoken reply stops and the
    /// conversation listens, on any route. Where the microphone is closed
    /// while Hermes speaks this is the sheet's Interrupt; where it is open
    /// (talking over is allowed) it is what talking over does. A Stop in the
    /// silent gap between spoken sentences (still `.speaking`) retires the
    /// in-flight turn the same way. A Settings speech-provider test also
    /// reads as `.speaking`, but it is no conversation to stop or reopen.
    func stopAssistantReply() async {
        guard !isProviderTestRunning,
              isPlaybackCaptureSuspended || state == .speaking else { return }
        await stopAssistantReplyAndListen()
    }

    func stop() {
        failedForAudioInterruption = false
        releaseRuntimeResources()
        isMicrophonePaused = false
        isVoiceSessionActive = false
        isAwaitingVoiceAssistant = false
        awaitedAssistantResponseStarted = false
        expectedAssistantSessionIDs = []
        suspendedInFlightTurnOrphaned = false
        isRuntimeSuspended = false
        announcedApprovals = []
        state = .idle
        endTrace("Ended")
    }

    /// Lifecycle suspension (app backgrounded / scene inactive) for a Voice
    /// conversation that stays logically open: releases every runtime audio
    /// and task ownership through the same primitive as `stop()`, but
    /// preserves the conversation — transcript, session ownership, and an
    /// explicit user pause — so AppState can restore it on foreground return.
    /// State settles to .idle (open, not listening). The in-flight assistant
    /// turn's voice-side continuation is retired WITHOUT cancelling the
    /// Hermes turn (its outcome reconciles through the authoritative chat
    /// transcript); the orphan is remembered so the next user submission
    /// cancels it, preventing its late events from aliasing onto the new
    /// turn's ownership.
    func suspendRuntimeForLifecycle() {
        releaseRuntimeResources()
        // Sticky across consecutive suspensions: the first suspension already
        // cleared isAwaitingVoiceAssistant, so a plain overwrite would forget
        // an orphan that is still running server-side. Safe to retain — the
        // cancel seam no-ops once the orphan has settled.
        suspendedInFlightTurnOrphaned = suspendedInFlightTurnOrphaned || isAwaitingVoiceAssistant
        isAwaitingVoiceAssistant = false
        awaitedAssistantResponseStarted = false
        isRuntimeSuspended = true
        state = .idle
    }

    /// Shared teardown primitive for `stop()` and
    /// `suspendRuntimeForLifecycle()`: releases every audio/task ownership
    /// and fences all in-flight work with a generation bump. Logical
    /// conversation identity (session ownership, awaiting state, transcript,
    /// user pause) is intentionally untouched here — `stop()` erases it for
    /// Close; suspension preserves it for restoration.
    ///
    /// INVARIANT: every path that retires in-flight Voice work goes through
    /// here. `isCurrent(_:)` trusts the generation bump alone for teardown
    /// fencing, so a retirement that clears session state or dismisses a
    /// surface without this bump would let superseded work apply.
    private func releaseRuntimeResources() {
        operationGeneration &+= 1
        muteRequestRevision &+= 1
        cachedRoutePolicy = nil
        utteranceTask?.cancel()
        utteranceTask = nil
        bargeInTask?.cancel()
        bargeInTask = nil
        backgroundNoticeTask?.cancel()
        backgroundNoticeTask = nil
        backgroundNoticeDeliveryTask?.cancel()
        backgroundNoticeDeliveryTask = nil
        cancelBackgroundHandBackWatchdog()
        cancelSpeechDrainAndStream()
        capture.stop()
        cancelLiveTranscription()
        deviceTranscriber.cancel()
        playback.stop()
        clearSpeechQueue()
        assistantFinished = false
        isPlaybackCaptureSuspended = false
        endSteerBookkeeping()
        endApprovalNotice()
        speechDetector.reset()
        thinkingRoom.reset()
        resetMicrophoneMeter()
        isPushToTalkHeld = false
    }

    func setOutputMuted(_ muted: Bool) {
        isOutputMuted = muted
        if muted {
            dropPromotedSteerReply()
            playback.stop()
            cancelSpeechDrainAndStream()
            clearSpeechQueue()
            approvalNoticeOpensAnswerWindow = false
            if state == .speaking { state = .muted }
            endPlaybackCaptureSuspensionAfterMute()
        } else if state == .muted {
            state = .thinking
        }
    }

    /// Muting stops the audible playback that justified a playback capture
    /// suspension, so capture becomes live again for monitoring — unless the
    /// user explicitly paused it, which stays authoritative.
    private func endPlaybackCaptureSuspensionAfterMute() {
        guard isPlaybackCaptureSuspended else { return }
        isPlaybackCaptureSuspended = false
        guard !isMicrophonePaused, isVoiceSessionActive else { return }
        do {
            try capture.resume()
            beginBargeInMonitoring()
        } catch {
            state = .failed(UserFacingError.message(for: error))
        }
    }

    /// Records a short sample and transcribes it without creating a chat turn.
    /// This is used exclusively by profile settings to validate the configured
    /// Hermes provider end to end.
    func runTranscriptionTest(duration: TimeInterval = 4) async -> VoiceProviderTestResult {
        stop()
        guard isApplicationForegroundActive else {
            return .failure(AppLocalization.string("Voice tests only run while Conduit is in the foreground.", table: .voice))
        }
        guard let gateway else {
            return .failure(AppLocalization.string("Conduit could not connect this test to the selected profile."))
        }
        isVoiceSessionActive = true
        isProviderTestRunning = true
        let generation = operationGeneration
        defer {
            capture.stop()
            isProviderTestRunning = false
            // The test recording is over: the meter must not freeze at the
            // last captured level.
            resetMicrophoneMeter()
            if isCurrent(generation) { state = .idle }
            isVoiceSessionActive = false
        }
        guard await capture.requestPermission() else {
            return .failure(VoiceAudioError.microphonePermissionDenied.localizedDescription)
        }
        guard isCurrent(generation) else {
            return .failure(AppLocalization.string("The speech-to-text test was cancelled.", table: .voice))
        }
        do {
            try capture.startListening(includePreRoll: false)
            state = .listening
            try await Task.sleep(for: .seconds(duration))
            guard isCurrent(generation) else {
                return .failure(AppLocalization.string("The speech-to-text test was cancelled.", table: .voice))
            }
            let audio = try capture.finishUtterance()
            state = .transcribing
            // Recording is done: the settings meter must not freeze at the
            // last captured level while the provider transcribes.
            resetMicrophoneMeter()
            let heard = try await engineTranscript(audio, gateway: gateway, live: nil)
            let transcript = DictationCorrections.apply(heard.text)
            guard isCurrent(generation) else {
                return .failure(AppLocalization.string("The speech-to-text test was cancelled.", table: .voice))
            }
            guard !transcript.isEmpty else {
                return .failure(AppLocalization.string("The selected speech-to-text provider returned an empty transcript.", table: .voice))
            }
            latestTranscript = transcript
            return .success(AppLocalization.string("Transcribed: \(transcript)", table: .voice))
        } catch {
            if isCurrent(generation) { state = .failed(UserFacingError.message(for: error)) }
            return .failure(UserFacingError.message(for: error))
        }
    }

    /// Speaks a fixed, non-chat phrase through the same streaming/fallback
    /// transport and playback services used by a conversation.
    func runSpeechTest(text: String) async -> VoiceProviderTestResult {
        stop()
        guard isApplicationForegroundActive else {
            return .failure(AppLocalization.string("Voice tests only run while Conduit is in the foreground.", table: .voice))
        }
        guard let gateway else {
            return .failure(AppLocalization.string("Conduit could not connect this test to the selected profile."))
        }
        isVoiceSessionActive = true
        isProviderTestRunning = true
        // The TTS provider test runs outside a voice conversation, so its
        // playback must claim standalone (output-only) session ownership.
        playback.ownershipIntent = .standalonePlayback
        playback.playbackRate = 1
        let generation = operationGeneration
        defer {
            speechStream?.cancel()
            speechStream = nil
            playback.stop()
            isProviderTestRunning = false
            resetMicrophoneMeter()
            if isCurrent(generation) { state = .idle }
            isVoiceSessionActive = false
        }
        do {
            state = .thinking
            // The test passes only when the route actually delivered speech:
            // a stream that connects and finishes silently is a failed
            // provider test, not a passed one.
            var deliveredAudio = false
            let stream = try await gateway.openSpeechStream(
                onStart: { [weak self] rate in
                    guard let self else { return }
                    try self.playback.start(sampleRate: rate)
                    self.state = .speaking
                },
                onPCM16: { [weak self] data, rate in
                    guard let self else { return }
                    // Only PCM the playback service actually accepted and
                    // scheduled counts as delivered speech — an unaligned
                    // or empty chunk schedules zero bytes and must not
                    // turn the provider test into a false pass.
                    let acceptedBytes = try self.playback.enqueuePCM16(data, sampleRate: rate)
                    if acceptedBytes > 0 { deliveredAudio = true }
                },
                onEncodedAudio: { [weak self] data in
                    guard let self else { return }
                    // Mirror the PCM path: only audio that actually reaches
                    // playback counts as delivered, so an empty payload
                    // cannot turn the test into a false pass.
                    guard !data.isEmpty else { return }
                    try await self.playback.playEncodedAudioData(data)
                    guard self.isCurrent(generation) else {
                        self.playback.stop()
                        throw CancellationError()
                    }
                    deliveredAudio = true
                    self.state = .speaking
                }
            )
            speechStream = stream
            try await stream.append(text)
            guard isCurrent(generation) else {
                return .failure(AppLocalization.string("The speech playback test was cancelled.", table: .voice))
            }
            _ = try await stream.finish()
            guard isCurrent(generation) else {
                return .failure(AppLocalization.string("The speech playback test was cancelled.", table: .voice))
            }
            try playback.finish()
            await playback.drain()
            guard isCurrent(generation) else {
                return .failure(AppLocalization.string("The speech playback test was cancelled.", table: .voice))
            }
            guard deliveredAudio else {
                return .failure(AppLocalization.string("Hermes connected, but the selected speech provider returned no audio.", table: .voice))
            }
            return .success(AppLocalization.string("Speech playback completed.", table: .voice))
        } catch {
            if isCurrent(generation) { state = .failed(UserFacingError.message(for: error)) }
            return .failure(UserFacingError.message(for: error))
        }
    }

    /// How much the open turn has recorded. Muting restarts the turn's clock
    /// but keeps its recording, so the limit goes by both.
    private var recordedDuration: TimeInterval {
        Double(capture.recordedPCM16.count) / (VoiceAudioSessionConfiguration.capture.outputSampleRate * 2)
    }

    /// The silence after speech that ends a hands-free turn: the profile's
    /// choice, read as each level arrives, so a change applies at once.
    private var turnEndingPause: TimeInterval {
        guard let pause = preferences.turnPause, pause != .standard else { return configuration.trailingSilence }
        return pause.seconds
    }

    /// Public for deterministic state-machine tests and for capture services
    /// which coalesce level events differently on route changes.
    func ingestAudioLevel(_ level: Float, at date: Date = Date()) {
        switch state {
        case .listening:
            if utteranceStartedAt == nil { utteranceStartedAt = date }
            switch speechDetector.observe(level, at: date) {
            case .started, .continued:
                lastSpeechAt = date
                openLiveTranscriptionIfNeeded()
            case .none: break
            }
            pumpLiveTranscription()
            if let started = utteranceStartedAt,
               max(date.timeIntervalSince(started), recordedDuration) >= configuration.maximumUtterance {
                scheduleFinishUtterance(capped: true)
            } else if isPushToTalkHeld {
                // Held: silence never ends the turn; release does. The cap
                // above sends, and the hold ends with the finger.
                break
            } else if let speech = lastSpeechAt, date.timeIntervalSince(speech) >= turnEndingPause {
                scheduleFinishUtterance()
            } else if lastSpeechAt == nil, let started = utteranceStartedAt,
                      date.timeIntervalSince(started) >= configuration.idleSilence {
                if isSteeringTurn {
                    // Nothing came of it: Hermes' turn carries on as is.
                    resumeTurnAfterSteer()
                } else if isContinuousConversationEnabled || isBackgroundListening {
                    // Hands-free: a long think before speaking shouldn't
                    // need a tap to go on (#517).
                    restartSilentListeningWindow(at: date)
                } else {
                    pauseMicrophone()
                }
            }
        case .thinking, .speaking, .muted:
            // Speaker-safe suspension: while capture is suspended during
            // assistant playback, no acoustic barge-in may be scheduled —
            // even from a stale level event that slipped past the paused
            // tap.
            guard !isPlaybackCaptureSuspended else { break }
            // Push to talk: the press talks over or steers, never the
            // microphone level.
            guard !isPushToTalkActive else {
                restartTalkOverSpeech()
                break
            }
            // Speech over an audible reply talks over it (a new turn).
            // Speech while Hermes thinks steers the running turn. Anything
            // else (silent gaps mid-reply, muted output) is ignored, so it
            // can't cut the turn short.
            let talkOver = isTalkOverAvailable
            let overAcknowledgement = state == .speaking && isAcknowledgementSteerable
            if state == .thinking { thinkingRoom.observe(level, at: date) }
            if state == .speaking { talkOverLevels?.observe(level, at: date, counts: talkOver || overAcknowledgement) }
            guard talkOver || overAcknowledgement || isSteerAvailable else {
                restartTalkOverSpeech()
                break
            }
            if talkOverSpeech.observe(level, at: date) {
                talkOverLevels?.talkedOver(at: configuration.bargeInActivityThreshold)
                if overAcknowledgement {
                    stopAcknowledgement()
                    scheduleSteer()
                } else if talkOver {
                    scheduleBargeIn()
                } else {
                    scheduleSteer()
                }
            }
        default:
            break
        }
    }

    func receiveAssistantEvent(_ event: VoiceAssistantEvent) {
        let sessionID: String
        switch event {
        case .started(let id), .delta(let id, _), .interim(let id, _, _), .completed(let id, _, _),
                .failed(let id, _), .interrupted(let id):
            sessionID = id
        }
        if routePromotedSteerReply(event, sessionID: sessionID) { return }
        // A turn in this chat Classic didn't ask for. One Hermes started
        // itself (a background agent finished, or a Bot Chat's coordinator
        // reports work, Eric 2026-11-02) is said when it's quiet, in any
        // chat (issue 5271).
        if case .started = event, expectedAssistantSessionIDs.contains(sessionID) {
            lastOwnReply = nil  // a new turn: the same words again are its own, no replay
        }
        if case .completed(_, let content, _) = event, isVoiceSessionActive, !isAwaitingVoiceAssistant,
           expectedAssistantSessionIDs.contains(sessionID), let backgroundJobs {
            noteUnaskedReply(content, sessionID: sessionID, backgroundJobs: backgroundJobs)
            return
        }
        guard isVoiceSessionActive,
              isAwaitingVoiceAssistant,
              expectedAssistantSessionIDs.contains(sessionID) else { return }
        if case .idle = state { return }
        if case .failed = state { return }
        if waitsBehindUnaskedTurn {
            switch event {
            case .started:
                waitsBehindUnaskedTurn = false  // the next turn: the user's words'
            case .delta, .interim:
                return
            case .completed(_, let content, _):
                waitsBehindUnaskedTurn = false
                if let backgroundJobs { noteUnaskedReply(content, sessionID: sessionID, backgroundJobs: backgroundJobs) }
                return
            case .failed, .interrupted:
                waitsBehindUnaskedTurn = false
                return
            }
        }
        switch event {
        case .started:
            awaitedAssistantResponseStarted = true
            cancelBackgroundHandBackWatchdog()
            activeAssistantTranscriptEntryID = nil
            receivedAssistantDelta = false
            lastInterimAssistantText = nil
            assistantFinished = false
            clearSpeechQueue()
            cancelSpeechDrainAndStream()
            approvalNoticeOpensAnswerWindow = false
            if state == .thinking || state == .muted { beginBargeInMonitoring() }
        case .delta(_, let text):
            awaitedAssistantResponseStarted = true
            cancelBackgroundHandBackWatchdog()
            receivedAssistantDelta = true
            appendAssistantTranscriptDelta(text)
            guard !isOutputMuted else { return }
            let spoken = spokenTextFilter.feed(text)
            if !spoken.isEmpty { speechDeltas.append(.text(spoken)) }
            startSpeechDrainIfNeeded()
        case .interim(_, let text, let alreadyStreamed):
            awaitedAssistantResponseStarted = true
            cancelBackgroundHandBackWatchdog()
            completeAssistantTranscript(text)
            lastInterimAssistantText = text.trimmingCharacters(in: .whitespacesAndNewlines)
            // Only feed commentary absent from message.delta. Finish the
            // filter at the segment boundary so held markdown cannot leak
            // into the next segment. This is NOT turn completion.
            if !isOutputMuted {
                // Streamed commentary this conversation missed (it joined
                // mid-turn) is said from the interim's own text.
                let streamedHere = alreadyStreamed && receivedAssistantDelta
                let spoken = (streamedHere ? "" : spokenTextFilter.feed(text))
                    + spokenTextFilter.finish()
                if !spoken.isEmpty { speechDeltas.append(.text(spoken)) }
                // Even a short/unpunctuated acknowledgement must flush the
                // provider's sentence buffer while tools are still running.
                if speechStream != nil || !speechDeltas.isEmpty {
                    speechDeltas.append(.boundary)
                    isSpeakingAcknowledgement = true
                }
            }
            spokenTextFilter.reset()
            receivedAssistantDelta = false
            startSpeechDrainIfNeeded()
        case .completed(_, let content, let alreadyShown):
            // The gateway emits messageStart before a completion. Ignore a
            // late completion from the assistant turn we intentionally
            // interrupted while waiting for the next turn to begin.
            guard awaitedAssistantResponseStarted else { return }
            // Suppress a preview/reuse only when this voice consumer actually
            // received its interim. A reconnect without it still speaks the
            // final snapshot as recovery.
            let repeatsInterim = alreadyShown
                && lastInterimAssistantText == content?.trimmingCharacters(in: .whitespacesAndNewlines)
            if !repeatsInterim { completeAssistantTranscript(content) }
            // Hermes normally supplies both deltas and a final snapshot. The
            // final snapshot is a recovery value, not another utterance.
            // The filter's held tail is spoken with it.
            if !isOutputMuted && !repeatsInterim {
                let spoken = (!receivedAssistantDelta ? spokenTextFilter.feed(content ?? "") : "")
                    + spokenTextFilter.finish()
                if !spoken.isEmpty { speechDeltas.append(.text(spoken)) }
            }
            assistantFinished = true
            isAwaitingVoiceAssistant = false
            awaitedAssistantResponseStarted = false
            lastOwnReply = content?.trimmingCharacters(in: .whitespacesAndNewlines)
            endApprovalNotice()
            if steerSentThisTurn {
                promotedSteerReplyDeadline = Date().addingTimeInterval(promotedSteerReplyWindow)
            }
            steerSentThisTurn = false
            startSpeechDrainIfNeeded()
        case .failed(_, let message):
            // A barge-in can produce a terminal cancellation from the prior
            // assistant response after the next user turn has been submitted.
            // It has no message-start/delta for this newly awaited response,
            // so it must not fail the new voice turn.
            guard awaitedAssistantResponseStarted || !isCancellationMessage(message) else { return }
            isAwaitingVoiceAssistant = false
            awaitedAssistantResponseStarted = false
            endSteerBookkeeping()
            endApprovalNotice()
            state = .failed(message)
            playback.stop()
            cancelSpeechDrainAndStream()
            endPlaybackCaptureSuspensionWithoutRelistening()
        case .interrupted:
            guard awaitedAssistantResponseStarted else { return }
            isAwaitingVoiceAssistant = false
            awaitedAssistantResponseStarted = false
            endSteerBookkeeping()
            endApprovalNotice()
            playback.stop()
            cancelSpeechDrainAndStream()
            endPlaybackCaptureSuspensionWithoutRelistening()
            state = .idle
        }
    }

    /// A turn this conversation didn't ask for ended: its reply waits for
    /// the next quiet moment when Hermes started the turn itself.
    private func noteUnaskedReply(_ content: String?, sessionID: String, backgroundJobs: VoiceBackgroundJobHandling) {
        let reply = (content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // The supervisor filters it for speech, as for every mode.
        if reply.isEmpty {
        } else if reply == lastOwnReply {
            lastOwnReply = nil  // only its replay is skipped: the same words later are new
        } else if backgroundJobs.noteChatReport(reply, sessionID: sessionID) {
            lastOwnReply = reply  // a replay of it isn't said twice
            deliverPendingBackgroundJobNoticeIfIdle()
        } else {
            lastOwnReply = nil
        }
    }

    /// Words sent now go behind a turn Hermes started itself, not into it.
    private func wouldWaitBehindUnaskedTurn() -> Bool {
        guard let backgroundJobs, queuesBehindRunningTurn() else { return false }
        return backgroundJobs.hermesStartedLatestTurn(in: expectedAssistantSessionIDs)
    }

    private func handleCaptureEvent(_ event: VoiceCaptureEvent) {
        switch event {
        case .level(let level, let date, let generation):
            // Raw capture level always feeds the visible input meter —
            // including provider tests, where seeing "the microphone hears
            // me" distinguishes capture failure from detection failure —
            // while conversational VAD stays exclusive to the live Voice
            // Conversation. Publication is meter-resolution (~20 Hz), not
            // tap-buffer resolution: every assignment re-renders observing
            // surfaces.
            //
            // Generation identity first: a frame is valid only for the
            // input-tap generation that produced it, so queued frames from
            // a torn-down tap are rejected even when a new generation is
            // already live. Then defense in depth — logical capture state:
            // stale events must also not reach presentation or VAD during
            // a user pause, a #146 suspension, or after the voice session
            // ended. Provider tests are live capture and still count.
            guard generation == capture.captureGeneration else { return }
            // Suspended runtime rejects capture events outright — before the
            // meter, before VAD: hasLiveVoiceSession is logical ownership
            // only and never means capture is live here.
            guard !isRuntimeSuspended else { return }
            let captureLive = !isMicrophonePaused
                && !isPlaybackCaptureSuspended
                && isVoiceSessionActive
            guard captureLive || isProviderTestRunning else { return }
            // A same-generation event can still surface after
            // finishUtterance() closed the turn: capture keeps running into
            // the transcription wait. The meter was reset for that state and
            // the UI hides it there, so republishing would only churn
            // @Published state.
            guard state != .transcribing else { return }
            if lastMeterPublication == nil || date.timeIntervalSince(lastMeterPublication!) >= 0.05 {
                microphoneMeter.level = level
                lastMeterPublication = date
            }
            guard !isProviderTestRunning else { return }
            ingestAudioLevel(level, at: date)
        case .interrupted(let generation):
            // An interruption event against lifecycle-suspended runtime
            // belongs to the capture that was already released: it must not
            // destroy the preserved logical session (ownership, orphan
            // bookkeeping, restoration eligibility). Real interruptions of
            // live foreground capture still reach failForAudioInterruption.
            guard !isRuntimeSuspended else { return }
            // Defense-in-depth (the service fences this before emitting):
            // only an interruption belonging to the currently installed
            // capture generation may fail the session.
            guard generation == capture.captureGeneration else { return }
            failForAudioInterruption()
        case .routeChanged:
            // Provider tests own the session exclusively; no capture is live
            // during the TTS test, so route-driven suspension would only
            // pollute speaker-safe state across the test boundary.
            guard !isProviderTestRunning else { return }
            // AVAudioEngine's tap remains valid across normal Bluetooth/wired
            // route changes. The next capture event re-establishes timing,
            // and a different microphone means a different noise floor.
            restartTalkOverSpeech()
            cachedRoutePolicy = nil
            thinkingRoom.reset()
            if state == .listening { speechDetector.reset() }
            suspendIfRouteBecameOpenSpeaker()
        }
    }

    /// Zeroes the visible meter and clears the publication clock so the
    /// first event of a fresh capture window always publishes.
    private func resetMicrophoneMeter() {
        microphoneMeter.level = 0
        lastMeterPublication = nil
    }

    /// Safety net for routes that change while Hermes is audibly speaking:
    /// moving onto an open speaker must never leave live acoustic barge-in
    /// running. Moving onto a headset mid-utterance stays conservative — the
    /// suspension holds until the next playback boundary.
    private func suspendIfRouteBecameOpenSpeaker() {
        guard currentRoutePolicy() == .speakerSafeHalfDuplex else { return }
        guard state == .speaking || isPlaybackCaptureSuspended else { return }
        if state == .speaking { traceReplyMicrophone() }
        suspendCaptureForPlayback()
    }

    /// Idle silence with Continuous Conversation on, or on a locked phone
    /// (where a paused microphone can't be unpaused, and pausing releases
    /// the audio session iOS keeps Conduit running for). The silent audio
    /// is dropped instead and a fresh listening window opens on the same
    /// capture.
    private func restartSilentListeningWindow(at date: Date) {
        do {
            try capture.startListening(includePreRoll: false)
            resetLiveTranscription()
            // A fresh window, as after a resume: no speech or barge-in state
            // carries over from the silence.
            speechDetector.reset()
            resetMicrophoneMeter()
            restartTalkOverSpeech()
            lastSpeechAt = nil
            utteranceStartedAt = date
        } catch {
            pauseMicrophone()
        }
    }

    private func scheduleFinishUtterance(capped: Bool = false) {
        // The task claims the window synchronously, before another level or
        // button release can finish it. A cancelled task may still run after
        // a new call starts: don't let it consume that call's recording.
        guard utteranceTask == nil else { return }
        let generation = operationGeneration
        utteranceTask = Task { [weak self] in
            await self?.finishUtterance(generation: generation, capped: capped)
        }
    }

    private func finishUtterance(generation: UInt64, capped: Bool) async {
        defer { if operationGeneration == generation { utteranceTask = nil } }
        guard isCurrent(generation), !Task.isCancelled, state == .listening, let gateway else { return }
        do {
            let live = detachLiveTranscription()
            let audio: VoiceCapturedAudio
            do {
                audio = try capture.finishUtterance()
            } catch {
                live?.cancel()
                throw error
            }
            state = .transcribing
            // Utterance complete: the meter follows the now-inactive capture
            // and the detector must not carry this turn's noise/speech state
            // into the next one.
            resetMicrophoneMeter()
            speechDetector.reset()
            let heard = try await engineTranscript(audio, gateway: gateway, live: live)
            let transcript = DictationCorrections.apply(heard.text)
            guard isCurrent(generation) else { return }
            latestTranscript = transcript
            // The final words replace the live ones on screen.
            liveTranscript = ""
            let steering = isSteeringTurn
            if transcript.isEmpty {
                if steering {
                    resumeTurnAfterSteer()
                } else {
                    await startListening()
                }
                return
            }
            // Command boundary: spoken commands are recognized only on the
            // existing transcription completion path, never during raw
            // capture. End Conversation is checked first so a phrase present
            // in both lists deterministically takes the stronger action.
            // A length cutoff or a vocabulary replacement cannot authorize a hang-up.
            if !capped, heard.complete, isWholeUtteranceEndConversationCommand(heard.text),
               isWholeUtteranceEndConversationCommand(transcript) {
                await endConversationForSpokenCommand()
                return
            }
            conversationTranscript.append(
                VoiceConversationTranscriptEntry(speaker: .user, text: transcript)
            )
            if steering, !isWholeUtteranceStopCommand(transcript),
               let backgroundJobs, let command = VoiceBackgroundJobCommands.parse(transcript) {
                // A background-job command is handled locally, never steered
                // to Hermes. Its confirmation is shown, not spoken: the
                // running turn's reply is what plays next.
                let reply = await backgroundJobs.performVoiceCommand(command)
                guard isCurrent(generation) else { return }
                conversationTranscript.append(
                    VoiceConversationTranscriptEntry(speaker: .assistant, text: reply)
                )
                resumeTurnAfterSteer()
                return
            }
            if steering {
                // Steered into the running turn: Hermes keeps working with
                // the user's words added, and its reply is still this
                // conversation's. A spoken Stop cancels the turn instead.
                if !isWholeUtteranceStopCommand(transcript), isAwaitingVoiceAssistant, let steerTurn {
                    let outcome = await steerTurn(transcript)
                    guard isCurrent(generation) else { return }
                    switch outcome {
                    case .steered:
                        // The words went into the turn, so its reply is theirs.
                        waitsBehindUnaskedTurn = false
                        if isAwaitingVoiceAssistant {
                            steerSentThisTurn = true
                        } else {
                            // The reply finished while the steer was in
                            // flight: arm the follow-up adoption the
                            // completion would have.
                            promotedSteerReplyDeadline = Date().addingTimeInterval(promotedSteerReplyWindow)
                        }
                        resumeTurnAfterSteer()
                        return
                    case .failed:
                        resumeTurnAfterSteer()
                        return
                    case .noRunningTurn:
                        break
                    }
                }
                // Stop, or the turn finished while the user spoke (the
                // words are then a new turn): the reply's held speech is
                // dropped, as talking over it would. It stays in the
                // transcript.
                isSteeringTurn = false
                cancelSpeechDrainAndStream()
                clearSpeechQueue()
                assistantFinished = false
            }
            if isWholeUtteranceStopCommand(transcript) {
                // Spoken Stop proceeds on the attempt: its local semantics
                // (cancel, stop playback, relisten) do not depend on the
                // server-side cancellation result. The turn it cancels is
                // retired first, as barge-in and Interrupt do: its terminal
                // event belongs to the retired turn and must not end the
                // window this Stop reopens (#1691). The steer and approval
                // bookkeeping that terminal would have closed ends here.
                // A Stop with no turn of this conversation's running still
                // cancels whatever runs in the chat, without the orphan retry.
                let turnStillRunning = isAwaitingVoiceAssistant
                isAwaitingVoiceAssistant = false
                awaitedAssistantResponseStarted = false
                endSteerBookkeeping()
                endApprovalNotice()
                if turnStillRunning { await cancelRetiredTurn() } else { _ = await interrupt() }
                guard isCurrent(generation) else { return }
                playback.stop()
                await startListening()
                return
            }
            if let backgroundJobs, let command = VoiceBackgroundJobCommands.parse(transcript) {
                // Consumed locally like Stop: the command never reaches the
                // voice conversation's Hermes session. The job itself runs
                // in its own session.
                state = .thinking
                beginBargeInMonitoring()
                let reply = await backgroundJobs.performVoiceCommand(command)
                // A barge-in during the await already reopened listening;
                // the job still started, only the confirmation is dropped.
                guard isCurrent(generation), state == .thinking else { return }
                speakLocalNotice(reply)
                return
            }
            state = .thinking
            beginBargeInMonitoring()
            // A turn orphaned by lifecycle suspension is still running
            // server-side; the user speaking now is a user-initiated
            // cancellation of that orphan (same seam as Stop), and it must
            // happen before the new submission so the orphan's late events
            // can never be consumed as the new turn's reply. The orphan flag
            // is cleared only on a SUCCESSFUL cancellation in a still-current
            // operation: a failed cancel (or a superseded await) retains it
            // and blocks this submission — the orphan's late events must
            // never be admitted as the new turn's reply.
            if suspendedInFlightTurnOrphaned {
                let cancelledOrphan = await interrupt()
                guard isCurrent(generation) else { return }
                guard cancelledOrphan else {
                    // A failed cancellation must not leave the microphone,
                    // barge-in monitoring, playback, or runtime tasks alive
                    // under a failed UI state. Release runtime ownership via
                    // the shared primitive while PRESERVING the logical
                    // session and the sticky orphan — the user's next
                    // Listen + utterance retries the cancellation.
                    releaseRuntimeResources()
                    state = .failed(AppLocalization.string("Hermes could not cancel the previous response.", table: .voice))
                    return
                }
                suspendedInFlightTurnOrphaned = false
            }
            // Completion clears ownership for the previous response. Arm the
            // same authoritative session again immediately before each new
            // voice submission so continuous conversation accepts its reply.
            cancelBackgroundHandBackWatchdog()
            isAwaitingVoiceAssistant = true
            awaitedAssistantResponseStarted = false
            waitsBehindUnaskedTurn = wouldWaitBehindUnaskedTurn()
            steerSentThisTurn = false
            dropPromotedSteerReply()
            guard await submit(transcript) else {
                guard isCurrent(generation) else { return }
                isAwaitingVoiceAssistant = false
                state = .failed(submitRefusal()
                    ?? AppLocalization.string("Hermes could not submit the transcription.", table: .voice))
                return
            }
            guard isCurrent(generation) else { return }
            // The gateway turned out to have no Queue, or the turn is over.
            if waitsBehindUnaskedTurn, !wouldWaitBehindUnaskedTurn() { waitsBehindUnaskedTurn = false }
        } catch is CancellationError {
            isSteeringTurn = false
            if isCurrent(generation) {
                liveTranscript = ""
                state = .idle
            }
        } catch {
            guard isCurrent(generation) else { return }
            liveTranscript = ""
            // A steer that couldn't be heard is dropped; the turn it was
            // meant for carries on.
            if isSteeringTurn {
                resumeTurnAfterSteer()
                return
            }
            // A push-to-talk press that caught no audio just waits for the
            // next press.
            if isPushToTalkActive, (error as? VoiceAudioError) == .noAudioCaptured {
                settleOpenSessionAfterAssistantTurn()
                return
            }
            state = .failed(UserFacingError.message(for: error))
        }
    }

    /// Keep the original final for spoken controls. A speech server can
    /// salvage words on timeout without having heard the whole utterance.
    private func engineTranscript(
        _ audio: VoiceCapturedAudio,
        gateway: VoiceGatewayService,
        live: VoiceLiveTranscription?
    ) async throws -> (text: String, complete: Bool) {
        switch preferences.resolvedTranscriptionMode {
        case .hermes:
            if let live {
                // The live result is ready at the end of speech; without one
                // (an error, nothing recognized) the recording is uploaded.
                finishingLiveTranscription = live
                let text = await live.finish()
                if finishingLiveTranscription === live { finishingLiveTranscription = nil }
                if let text { return (text, (live as? HermesLiveTranscription)?.finalAfterEnd ?? true) }
                try Task.checkCancellation()
            }
            return (try await gateway.transcribe(audio), true)
        case .appleOnDevice:
            live?.cancel()
            return (try await deviceTranscriber.transcribe(audio), true)
        case .speechServer:
            // No upload fallback: the user chose their own server so their
            // voice stays off other services. A session that wasn't open
            // yet (a short utterance) gets the whole recording now.
            var session = live
            if session == nil, let serverGateway = gateway as? SpeechServerTranscriptionGateway {
                speechServerFailure = nil
                session = await serverGateway.openSpeechServerTranscription(
                    sampleRate: audio.sampleRate,
                    onPartial: { _ in },
                    onFailure: { [weak self] reason in self?.speechServerFailure = reason }
                )
                session?.push(audio.pcm16Data)
            }
            guard let server = session else {
                throw VoiceSpeechServerError.message(speechServerFailure
                    ?? AppLocalization.string("Could not reach your speech server through Hermes.", table: .voice))
            }
            finishingLiveTranscription = server
            let text = await server.finish()
            if finishingLiveTranscription === server { finishingLiveTranscription = nil }
            try Task.checkCancellation()
            if let text { return (text, (server as? SpeechServerTranscription)?.completeForCommands ?? false) }
            // A failure is shown; an utterance with no words (a noise the
            // server's detector skipped) just keeps listening.
            if let speechServerFailure { throw VoiceSpeechServerError.message(speechServerFailure) }
            return ("", false)
        }
    }

    /// A new listening window (or none): anything streamed for the last one
    /// is dropped, and its words leave the screen.
    private func resetLiveTranscription() {
        liveTranscriptionWindow &+= 1
        liveTranscriptionOpening?.cancel()
        liveTranscriptionOpening = nil
        liveTranscription?.cancel()
        liveTranscription = nil
        liveTranscriptionSentBytes = 0
        if !liveTranscript.isEmpty { liveTranscript = "" }
    }

    /// Runtime teardown: the open window's session and one still finishing.
    private func cancelLiveTranscription() {
        resetLiveTranscription()
        finishingLiveTranscription?.cancel()
        finishingLiveTranscription = nil
    }

    /// Opens Hermes' live speech-to-text when speech starts in a window, so
    /// a silent window never opens a socket. Hermes transcription only.
    private func openLiveTranscriptionIfNeeded() {
        guard liveTranscriptionAttemptedWindow != liveTranscriptionWindow,
              !isProviderTestRunning else { return }
        let mode = preferences.resolvedTranscriptionMode
        let opener: (@MainActor (@escaping @MainActor (String) -> Void) async -> VoiceLiveTranscription?)
        switch mode {
        case .hermes:
            guard let liveGateway = gateway as? VoiceLiveTranscriptionGateway else { return }
            opener = { onPartial in
                await liveGateway.openLiveTranscription(
                    sampleRate: VoiceAudioSessionConfiguration.capture.outputSampleRate,
                    onPartial: onPartial
                )
            }
        case .speechServer:
            guard let serverGateway = gateway as? SpeechServerTranscriptionGateway else { return }
            speechServerFailure = nil
            opener = { [weak self] onPartial in
                await serverGateway.openSpeechServerTranscription(
                    sampleRate: VoiceAudioSessionConfiguration.capture.outputSampleRate,
                    onPartial: onPartial,
                    onFailure: { [weak self] reason in self?.speechServerFailure = reason }
                )
            }
        case .appleOnDevice:
            return
        }
        let window = liveTranscriptionWindow
        liveTranscriptionAttemptedWindow = window
        liveTranscriptionOpening = Task { [weak self] in
            let session = await opener { [weak self] text in
                guard let self, self.liveTranscriptionWindow == window else { return }
                self.liveTranscript = text
            }
            guard let self, !Task.isCancelled, self.liveTranscriptionWindow == window else {
                session?.cancel()
                return
            }
            self.liveTranscriptionOpening = nil
            self.liveTranscription = session
            // Everything recorded so far, pre-roll included, goes first.
            self.pumpLiveTranscription()
        }
    }

    /// Sends what the open utterance recorded since the last push.
    private func pumpLiveTranscription() {
        guard let liveTranscription else { return }
        let recorded = capture.recordedPCM16
        guard recorded.count > liveTranscriptionSentBytes else { return }
        let start = recorded.index(recorded.startIndex, offsetBy: liveTranscriptionSentBytes)
        liveTranscription.push(recorded.subdata(in: start..<recorded.endIndex))
        liveTranscriptionSentBytes = recorded.count
    }

    /// The utterance is over: its session gets the last of the recording
    /// and leaves the window. A session still opening is dropped, and the
    /// recording is uploaded instead. The words stay on screen until the
    /// next window opens.
    private func detachLiveTranscription() -> VoiceLiveTranscription? {
        pumpLiveTranscription()
        let session = liveTranscription
        liveTranscription = nil
        liveTranscriptionWindow &+= 1
        liveTranscriptionOpening?.cancel()
        liveTranscriptionOpening = nil
        liveTranscriptionSentBytes = 0
        return session
    }

    private func beginBargeInMonitoring() {
        // Seam-level invariant: no barge-in monitoring affordance while a
        // playback suspension is active, so a future capture service cannot
        // reintroduce the feedback loop one layer down.
        guard !isPlaybackCaptureSuspended else { return }
        do {
            try capture.beginBargeInMonitoring()
            if isMicrophonePaused { capture.pause() }
        }
        catch { state = .failed(UserFacingError.message(for: error)) }
    }

    /// Hermes begins audible playback. On routes where the output can feed
    /// the microphone, capture is suspended so the assistant's own TTS can
    /// never enter the level detector, pre-roll, or transcription input.
    /// Isolated headset routes keep live barge-in monitoring.
    private func applyPlaybackCapturePolicy() {
        // Fast path for the per-encoded-chunk callback: once suspended, the
        // policy can only flip back at a playback boundary.
        guard !isPlaybackCaptureSuspended else { return }
        traceReplyMicrophone()
        if currentRoutePolicy() == .speakerSafeHalfDuplex {
            suspendCaptureForPlayback()
        } else {
            beginBargeInMonitoring()
        }
    }

    /// Route classification cached between capture `.routeChanged` events:
    /// `AVAudioSession.currentRoute` materializes port descriptions, which
    /// is too expensive to repeat on every encoded-audio chunk.
    private var cachedRoutePolicy: VoiceBargeInRoutePolicy?

    // MARK: Trace

    private func trace(_ label: String) {
        guard let traceRun else { return }
        LiveCallTrace.shared.note(label, run: traceRun)
    }

    /// The conversation's first microphone start opens its trace; later ones
    /// go on in it, unless a live call has taken it since, and are noted when
    /// the route or the echo cancelling changed.
    private func traceMicrophoneStarted() {
        guard let traceName else { return }
        if traceRun == nil || traceRun != LiveCallTrace.shared.run {
            LiveCallTrace.shared.begin(traceName, first: "Starting conversation")
            traceRun = LiveCallTrace.shared.run
            tracedMicrophone = nil
        }
        let microphone = "Microphone started: \(GeminiLiveConversationController.traceInputRoute()), echo cancelling \(traceCancelsEcho() ? "on" : "off")\(isPushToTalkActive ? ", push to talk" : "")"
        guard microphone != tracedMicrophone else { return }
        tracedMicrophone = microphone
        trace(microphone)
    }

    /// Whether the microphone stays open over the reply: noted as the reply
    /// starts, and again when a pause or another route changes it.
    private func traceReplyMicrophone() {
        guard traceRun != nil else { return }
        let isOpen = currentRoutePolicy() == .fullDuplex && !isMicrophonePaused
        let microphone = isMicrophonePaused ? "paused" : isOpen ? "open" : "closed, the speaker would reach it"
        guard microphone != tracedReplyMicrophone else { return }
        tracedReplyMicrophone = microphone
        trace("Speaking: microphone \(microphone)")
        if isOpen, !isPushToTalkActive, talkOverLevels == nil {
            talkOverLevels = TalkOverLevels(duration: configuration.bargeInDuration, dipTolerance: configuration.bargeInDipTolerance)
        }
    }

    private func traceReplyEnded() {
        tracedReplyMicrophone = nil
        guard let levels = talkOverLevels else { return }
        talkOverLevels = nil
        trace(levels.summary(needed: configuration.bargeInActivityThreshold))
    }

    private func endTrace(_ label: String) {
        if let traceRun, traceRun == LiveCallTrace.shared.run { LiveCallTrace.shared.end(label) }
        traceRun = nil
    }

    private func currentRoutePolicy() -> VoiceBargeInRoutePolicy {
        if let cachedRoutePolicy { return cachedRoutePolicy }
        let policy = routePolicyProvider()
        cachedRoutePolicy = policy
        return policy
    }

    /// Tears microphone rendering down for the duration of assistant
    /// playback. Uses the real resource pause (tap, engine, converter, and
    /// capture session lease all go away) without touching the explicit
    /// user-pause flag, and freezes barge-in timing so playback audio that
    /// leaked in before the suspension cannot half-schedule a barge-in.
    private func suspendCaptureForPlayback() {
        // A barge-in scheduled just before audible playback (or before a
        // route change) must not fire after suspension: it would stop
        // playback and reopen capture with speaker-contaminated pre-roll.
        bargeInTask?.cancel()
        bargeInTask = nil
        guard !isPlaybackCaptureSuspended else { return }
        isPlaybackCaptureSuspended = true
        restartTalkOverSpeech()
        // Capture is torn down for the duration of playback: the meter must
        // read zero (not frozen) and the detector must not carry state into
        // the next listening window.
        speechDetector.reset()
        resetMicrophoneMeter()
        if keepsMicrophoneThroughPlayback {
            capture.holdForPlayback()
        } else {
            capture.pause()
        }
    }

    /// "Keep listening when locked" keeps the microphone through assistant
    /// playback (frames dropped, hardware kept): iOS won't start recording
    /// while Conduit is in the background, so a capture torn down for a
    /// reply on a locked phone could never reopen and the conversation
    /// failed with avfaudio error 2003329396. Keyed off the preference, not
    /// the lock, so a reply that starts on screen and ends after the lock
    /// still has a running microphone to come back to.
    private var keepsMicrophoneThroughPlayback: Bool {
        preferences.keepListeningWhenLocked == true
    }

    /// A turn that ends without a next listening window (failed or
    /// interrupted reply) ends the playback suspension with the microphone
    /// off. A held capture is still running, so release it the way the
    /// pause it stands in for would have; an already paused one is a no-op.
    /// A relisten that fails before reaching capture would otherwise leave a
    /// playback hold's microphone running behind the failed state.
    private func releaseHeldCapture() {
        if capture.isHeldForPlayback { capture.pause() }
    }

    private func endPlaybackCaptureSuspensionWithoutRelistening() {
        if isPlaybackCaptureSuspended { capture.pause() }
        isPlaybackCaptureSuspended = false
    }

    private func failForAudioInterruption() {
        operationGeneration &+= 1
        muteRequestRevision &+= 1
        cachedRoutePolicy = nil
        utteranceTask?.cancel()
        utteranceTask = nil
        bargeInTask?.cancel()
        bargeInTask = nil
        backgroundNoticeTask?.cancel()
        backgroundNoticeTask = nil
        backgroundNoticeDeliveryTask?.cancel()
        backgroundNoticeDeliveryTask = nil
        cancelBackgroundHandBackWatchdog()
        cancelSpeechDrainAndStream()
        capture.stop()
        cancelLiveTranscription()
        deviceTranscriber.cancel()
        playback.stop()
        clearSpeechQueue()
        assistantFinished = false
        isMicrophonePaused = false
        isPlaybackCaptureSuspended = false
        isPushToTalkHeld = false
        endSteerBookkeeping()
        endApprovalNotice()
        speechDetector.reset()
        thinkingRoom.reset()
        resetMicrophoneMeter()
        isVoiceSessionActive = false
        isAwaitingVoiceAssistant = false
        awaitedAssistantResponseStarted = false
        expectedAssistantSessionIDs = []
        suspendedInFlightTurnOrphaned = false
        isRuntimeSuspended = false
        // Terminal path: release session-ownership bookkeeping so audio-
        // adjacent side features (response haptics) do not stand down
        // forever after an interruption.
        failedForAudioInterruption = true
        state = .failed(AppLocalization.string("Audio was interrupted.", table: .voice))
        endTrace("Audio was interrupted")
    }

    /// Clears the lifecycle-suspension gate after the capture runtime has
    /// genuinely been re-armed (fresh listen or un-pause recapture). One seam
    /// so `startListening` and `resumeMicrophone` cannot diverge.
    private func rearmRuntimeAfterCaptureRestart() {
        isRuntimeSuspended = false
    }

    /// Whether speech may talk over Hermes right now: only while its reply
    /// is audibly playing, or once the reply has fully arrived (no Hermes
    /// turn is left to cancel) until the speech settles. While Hermes is
    /// thinking, working between spoken sentences, or answering with
    /// output muted, the user's speech would only cut the turn short, so
    /// it is ignored.
    private var isTalkOverAvailable: Bool {
        // An approval's notice: the yes or no comes once it has been said,
        // and must not cancel the turn that waits on it.
        guard state == .speaking, !approvalNoticeOpensAnswerWindow else { return false }
        // An acknowledgement: speech over it steers the turn it acknowledged.
        guard !isAcknowledgementSteerable else { return false }
        return playback.isPlaying || !isAwaitingVoiceAssistant
    }

    /// Whether cutting the speech short right now steers Hermes' running
    /// turn instead of cancelling it: what plays is only its
    /// acknowledgement ("Checking now"), with nothing of the reply queued
    /// behind it. Talking over it, Interrupt, CarPlay's Stop and a push to
    /// talk press all stop the acknowledgement and open a steer window.
    private var isAcknowledgementSteerable: Bool {
        guard isSpeakingAcknowledgement,
              steerTurn != nil,
              isAwaitingVoiceAssistant,
              !assistantFinished,
              !isOutputMuted,
              !approvalNoticeOpensAnswerWindow,
              utteranceTask == nil,
              backgroundNoticeTask == nil,
              !suspendedInFlightTurnOrphaned else { return false }
        // Every queued text ends at an acknowledgement's boundary.
        return speechDeltas.last.map { $0 == .boundary } ?? true
    }

    /// Speech over a reply counts from nothing again, in the trace too.
    private func restartTalkOverSpeech() {
        talkOverSpeech.reset()
        talkOverLevels?.startOver()
    }

    /// Stops the acknowledgement's speech and goes back to waiting on the
    /// turn; the caller opens the steer window.
    private func stopAcknowledgement() {
        restartTalkOverSpeech()
        playback.stop()
        cancelSpeechDrainAndStream()
        clearSpeechQueue()
        cachedRoutePolicy = nil
        // As for an approval's notice: the steer window's startListening
        // reopens capture. Pausing here would drop a locked phone's
        // held microphone, which couldn't start again.
        isPlaybackCaptureSuspended = false
        state = .thinking
    }

    /// Whether speech may steer the running Hermes turn right now: Hermes
    /// is thinking (no reply speech in the pipeline yet), the turn has
    /// been submitted, and a steer seam is installed.
    private var isSteerAvailable: Bool {
        guard steerTurn != nil,
              state == .thinking,
              isAwaitingVoiceAssistant,
              !isOutputMuted,
              utteranceTask == nil,
              backgroundNoticeTask == nil,
              !suspendedInFlightTurnOrphaned,
              speechDeltas.isEmpty,
              !isDrainingSpeech,
              speechStream == nil else { return false }
        return true
    }

    private func scheduleSteer() {
        guard bargeInTask == nil else { return }
        let generation = operationGeneration
        bargeInTask = Task { [weak self] in
            await self?.beginSteer(generation: generation)
        }
    }

    /// Opens a listening window whose utterance steers the running turn.
    /// The turn keeps its ownership throughout; its reply speech is held
    /// until the steer lands. Pre-roll keeps the words that triggered it.
    private func beginSteer(generation: UInt64) async {
        defer {
            if operationGeneration == generation, !Task.isCancelled { bargeInTask = nil }
        }
        guard !Task.isCancelled, !isPlaybackCaptureSuspended, isSteerAvailable else { return }
        isSteeringTurn = true
        await startListening(includePreRoll: true)
        guard isCurrent(generation) else {
            // Superseded (backgrounded, torn down): never leave reply
            // speech held for a window that isn't open.
            isSteeringTurn = false
            return
        }
        guard isSteeringTurn else { return }
        // The window never opened (backgrounded, permission): carry on.
        if state != .listening { resumeTurnAfterSteer() }
    }

    /// Ends a steer window: back to waiting on the same turn, and its held
    /// reply speech (or the end of a reply that finished meanwhile) plays.
    private func resumeTurnAfterSteer() {
        isSteeringTurn = false
        switch state {
        case .idle, .failed: return
        default: break
        }
        state = .thinking
        beginBargeInMonitoring()
        if let pending = pendingApprovalNotice {
            pendingApprovalNotice = nil
            // Said after the reply speech held for the steer, if any.
            if pending.stillWaiting() {
                sayApprovalNotice(pending.line)
                return
            }
        }
        if !speechDeltas.isEmpty || assistantFinished { startSpeechDrainIfNeeded() }
    }

    /// Hermes' running turn stopped on an approval in this conversation's
    /// chat. Nothing else would be said until someone answers it, so the
    /// user hears what it asks and that a yes or no answers it, then the
    /// microphone opens for that answer (a steer, which answers it). Each
    /// request is said once; while the user is speaking it waits for the
    /// words to land, and is dropped if they answered it.
    func noteApprovalWaiting(sessionID: String, request: String, line: String,
                             stillWaiting: @escaping @MainActor () -> Bool) {
        guard isVoiceSessionActive, isAwaitingVoiceAssistant,
              expectedAssistantSessionIDs.contains(sessionID),
              !announcedApprovals.contains(request) else { return }
        announcedApprovals.insert(request)
        if !isSteeringTurn, utteranceTask == nil, bargeInTask == nil,
           state == .thinking || state == .speaking || state == .muted {
            sayApprovalNotice(line)
        } else {
            pendingApprovalNotice = (line: line, stillWaiting: stillWaiting)
        }
    }

    /// Shows the notice and says it after any reply speech already queued,
    /// as the end of that speech. Muted, it is only shown.
    private func sayApprovalNotice(_ notice: String) {
        // "Say yes" needs a held button, or can't be heard at all.
        let line = approvalAnswerHint.map { notice + " " + $0 } ?? notice
        conversationTranscript.append(VoiceConversationTranscriptEntry(speaker: .assistant, text: line))
        activeAssistantTranscriptEntryID = nil
        guard !isOutputMuted else { return }
        // The reply's held tail goes first; the notice isn't filtered.
        let tail = spokenTextFilter.finish()
        speechDeltas.append(.text(tail.isEmpty ? line : tail + " " + line))
        approvalNoticeOpensAnswerWindow = true
        startSpeechDrainIfNeeded()
    }

    /// How to answer when speaking alone won't: push to talk needs the
    /// button held, and a paused microphone hears nothing.
    private var approvalAnswerHint: String? {
        if isMicrophonePaused { return AppLocalization.string("The microphone is paused: answer on the card.", table: .voice) }
        if isPushToTalkActive { return AppLocalization.string("Hold to talk to answer.", table: .voice) }
        return nil
    }

    /// After the notice: a listening window whose words steer the waiting
    /// turn, so a yes or no answers the approval. Silence goes back to
    /// waiting on the turn, as an empty steer does.
    private func openApprovalAnswerWindow(operation: UInt64) async {
        // The reply went on meanwhile (or the turn ended): it carries on.
        guard isCurrent(operation), isAwaitingVoiceAssistant, !isSteeringTurn,
              !isDrainingSpeech, speechDeltas.isEmpty, speechStream == nil,
              utteranceTask == nil, bargeInTask == nil else { return }
        approvalNoticeOpensAnswerWindow = false
        cachedRoutePolicy = nil
        isPlaybackCaptureSuspended = false
        state = .thinking
        // A microphone the user paused can't hear the answer, and a window
        // over it would hold the reply's speech with nothing to end it.
        guard !isMicrophonePaused else { return }
        isSteeringTurn = true
        await startListening()
        guard isSteeringTurn else { return }
        if state != .listening { resumeTurnAfterSteer() }
    }

    /// Cuts an approval's notice short, back to waiting on the turn.
    private func stopApprovalNotice() {
        guard approvalNoticeOpensAnswerWindow else { return }
        approvalNoticeOpensAnswerWindow = false
        playback.stop()
        cancelSpeechDrainAndStream()
        clearSpeechQueue()
        isPlaybackCaptureSuspended = false
        state = .thinking
    }

    private func endApprovalNotice() {
        pendingApprovalNotice = nil
        approvalNoticeOpensAnswerWindow = false
    }

    private func endSteerBookkeeping() {
        isSteeringTurn = false
        steerSentThisTurn = false
        promotedSteerReplyDeadline = nil
        heldPromotedSteerEvents = []
    }

    /// A steer that reached Hermes after its last tool call runs as its
    /// own turn once the steered reply finished. That reply is adopted so
    /// it is spoken like the reply it answers: at once while the
    /// conversation listens and the user hasn't started speaking, or, when
    /// it starts while the steered reply is still playing, held until that
    /// speech settles and the conversation listens again. Returns true when
    /// the event was held.
    private func routePromotedSteerReply(_ event: VoiceAssistantEvent, sessionID: String) -> Bool {
        guard let deadline = promotedSteerReplyDeadline,
              isVoiceSessionActive,
              !isAwaitingVoiceAssistant,
              expectedAssistantSessionIDs.contains(sessionID) else { return false }
        if !heldPromotedSteerEvents.isEmpty {
            heldPromotedSteerEvents.append(event)
            return true
        }
        guard case .started = event else { return false }
        guard Date() <= deadline else {
            promotedSteerReplyDeadline = nil
            return false
        }
        if state == .listening, !isMicrophonePaused, !isPushToTalkHeld, lastSpeechAt == nil, utteranceTask == nil {
            promotedSteerReplyDeadline = nil
            isAwaitingVoiceAssistant = true
            awaitedAssistantResponseStarted = false
            waitsBehindUnaskedTurn = false
            state = .thinking
            beginBargeInMonitoring()
            return false
        }
        if state == .speaking || state == .muted || (state == .thinking && isDrainingSpeech) {
            // The steered reply is still playing (or its speech is about to
            // start): hold the follow-up until that speech settles
            // (`replayHeldPromotedSteerReply`).
            heldPromotedSteerEvents.append(event)
            return true
        }
        // The user has moved on (speaking, or a new turn): not ours.
        promotedSteerReplyDeadline = nil
        return false
    }

    /// Called once the steered reply's speech settled and the conversation
    /// listens again: the held follow-up reply is adopted and played.
    private func replayHeldPromotedSteerReply() {
        guard !heldPromotedSteerEvents.isEmpty else { return }
        let events = heldPromotedSteerEvents
        heldPromotedSteerEvents = []
        guard state == .listening else {
            promotedSteerReplyDeadline = nil
            return
        }
        // The hold outlived the window on purpose: it started inside it.
        promotedSteerReplyDeadline = .distantFuture
        events.forEach(receiveAssistantEvent)
        promotedSteerReplyDeadline = nil
    }

    /// The user moved past the steered reply (talked over it, interrupted,
    /// muted, or it failed): its late follow-up isn't adopted or replayed.
    private func dropPromotedSteerReply() {
        heldPromotedSteerEvents = []
        promotedSteerReplyDeadline = nil
    }

    private func scheduleBargeIn() {
        guard bargeInTask == nil else { return }
        let generation = operationGeneration
        bargeInTask = Task { [weak self] in
            await self?.beginBargeIn(generation: generation)
        }
    }

    private func beginBargeIn(generation: UInt64) async {
        // A cancelled task must neither act nor stomp a successor's handle.
        defer {
            if operationGeneration == generation, !Task.isCancelled { bargeInTask = nil }
        }
        // Cancellation is binding before the destructive prefix: a barge-in
        // that lost the race to a playback suspension must not stop the
        // playback or retire the turn it is supposed to protect.
        guard !Task.isCancelled else { return }
        guard !isPlaybackCaptureSuspended else { return }
        guard isTalkOverAvailable else { return }
        lastBargeInState = state
        trace("Talked over the reply")
        // Talking over the steered reply moves on from its follow-up too.
        dropPromotedSteerReply()
        // A reply that already arrived in full has no Hermes turn left to
        // cancel: talking over it only stops the speech.
        let turnStillRunning = isAwaitingVoiceAssistant
        playback.stop()
        cancelSpeechDrainAndStream()
        clearSpeechQueue()
        assistantFinished = false
        // The in-flight assistant response is intentionally being interrupted.
        // Its terminal event belongs to the retired turn, not the next one.
        isAwaitingVoiceAssistant = false
        awaitedAssistantResponseStarted = false
        // The barge-in proceeds on the attempt: its local recovery (stop
        // playback, retire the turn, relisten) does not depend on the
        // server-side cancellation result.
        if turnStillRunning { await cancelRetiredTurn() }
        // Cancellation is re-checked after the await: the suspension may have
        // engaged while the interruption was in flight, and reopening capture
        // now would hear the assistant's own speaker output.
        guard !Task.isCancelled else { return }
        guard isCurrent(generation) else { return }
        guard !isPlaybackCaptureSuspended else { return }
        await startListening(includePreRoll: true)
    }

    /// Cancels a turn an intentional stop (talking over, Interrupt,
    /// CarPlay's Stop, a spoken Stop) already retired. The stop proceeds on
    /// the attempt; when the cancel fails the turn may still be running, so
    /// it is kept as an orphan and the next submission cancels it first, as
    /// after a suspension, so its late reply is never taken as the new one.
    private func cancelRetiredTurn() async {
        guard !(await interrupt()), isVoiceSessionActive else { return }
        suspendedInFlightTurnOrphaned = true
    }

    /// A spoken End Conversation phrase consumed the utterance locally: the
    /// session closes through the same effective teardown as the sheet's
    /// Close action — AppState installs that path here (persist mute →
    /// `endVoiceSession` → sheet dismissal); the fallback covers callers
    /// without the seam. This runs regardless of `continuousConversation`
    /// and is never followed by a relisten.
    ///
    /// Closing FIRST fences every stale continuation (the teardown bumps
    /// the operation generation and cancels the in-flight tasks) before the
    /// interrupt await, so a completion racing the Hermes cancellation
    /// cannot reopen capture or playback. One self-interaction needs care:
    /// this method runs INSIDE `utteranceTask`, and the teardown's
    /// `utteranceTask?.cancel()` would mark the current task cancelled —
    /// `HermesClient.rpc` throws `CancellationError` for cancelled tasks,
    /// which would abort the turn-cancel below exactly when there is a live
    /// Hermes turn to cancel. Clearing the handle first makes that cancel a
    /// no-op; the task ends on its own right after.
    private func endConversationForSpokenCommand() async {
        utteranceTask = nil
        if let endConversationRequest {
            endConversationRequest()
        } else {
            stop()
        }
        // Spoken End Conversation proceeds on the attempt: the session is
        // already closed above, so the server-side cancellation result
        // cannot change local state anymore.
        _ = await interrupt()
    }

    /// Delivery is deferred one main-actor turn so the task that reopened
    /// listening (a finished utterance, a barge-in, a drained reply) has
    /// released its handle first.
    private func scheduleBackgroundJobNoticeDelivery() {
        guard backgroundJobs != nil else { return }
        backgroundNoticeDeliveryTask?.cancel()
        backgroundNoticeDeliveryTask = Task { [weak self] in
            guard !Task.isCancelled, let self else { return }
            self.backgroundNoticeDeliveryTask = nil
            self.deliverPendingBackgroundJobNoticeIfIdle()
        }
    }

    /// Hands the next pending background-job update to the conversation,
    /// but only in a quiet listening window: the user is not mid-utterance,
    /// no reply is pending or playing, and no other turn is in flight.
    /// Otherwise the update stays pending until the next listening window.
    func deliverPendingBackgroundJobNoticeIfIdle() {
        guard let backgroundJobs,
              isVoiceSessionActive,
              isForegroundActive,
              isApplicationForegroundActive,
              !isRuntimeSuspended,
              !isProviderTestRunning,
              state == .listening,
              lastSpeechAt == nil,
              utteranceTask == nil,
              bargeInTask == nil,
              backgroundNoticeTask == nil,
              !isAwaitingVoiceAssistant,
              !isDrainingSpeech,
              !suspendedInFlightTurnOrphaned,
              let notice = backgroundJobs.takePendingNotice() else { return }
        switch notice {
        case .speak(let text):
            speakLocalNotice(text)
        case .submit(let prompt, let fallback):
            let generation = operationGeneration
            state = .thinking
            beginBargeInMonitoring()
            // Same ownership arming as a spoken submission: the reply to
            // the hand-back is spoken like any other assistant turn.
            isAwaitingVoiceAssistant = true
            awaitedAssistantResponseStarted = false
            waitsBehindUnaskedTurn = wouldWaitBehindUnaskedTurn()
            backgroundNoticeTask = Task { [weak self] in
                guard let self else { return }
                let submitted = await self.submit(prompt)
                guard self.operationGeneration == generation else { return }
                self.backgroundNoticeTask = nil
                guard self.isCurrent(generation), self.state == .thinking else { return }
                guard submitted else {
                    self.isAwaitingVoiceAssistant = false
                    self.speakLocalNotice(fallback)
                    return
                }
                self.startBackgroundHandBackWatchdog(generation: generation, fallback: fallback)
            }
        }
    }

    private func startBackgroundHandBackWatchdog(generation: UInt64, fallback: String) {
        guard isAwaitingVoiceAssistant, !awaitedAssistantResponseStarted else { return }
        let timeout = backgroundHandBackStartTimeout
        backgroundHandBackWatchdogTask?.cancel()
        backgroundHandBackWatchdogTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard let self, !Task.isCancelled else { return }
            self.backgroundHandBackWatchdogTask = nil
            guard self.isCurrent(generation),
                  self.state == .thinking,
                  self.isAwaitingVoiceAssistant,
                  !self.awaitedAssistantResponseStarted else { return }
            // Queued behind a turn of Hermes' own still running: its time starts
            // after that one, also when nothing told the call it ended.
            guard !self.waitsBehindUnaskedTurn || !self.wouldWaitBehindUnaskedTurn() else {
                self.startBackgroundHandBackWatchdog(generation: generation, fallback: fallback)
                return
            }
            // The hand-back was accepted but its reply never began. Drop
            // ownership (a late reply stays unowned) and say where the
            // result is, which relistens like any finished reply.
            self.isAwaitingVoiceAssistant = false
            self.speakLocalNotice(fallback)
        }
    }

    private func cancelBackgroundHandBackWatchdog() {
        backgroundHandBackWatchdogTask?.cancel()
        backgroundHandBackWatchdogTask = nil
    }

    /// Speaks a fixed notice through the conversation's own speech path,
    /// then continues exactly like a finished assistant reply (relisten, or
    /// settle when continuous conversation is off). No Hermes turn exists,
    /// so assistant events stay unowned throughout.
    private func speakLocalNotice(_ text: String) {
        conversationTranscript.append(
            VoiceConversationTranscriptEntry(speaker: .assistant, text: text)
        )
        activeAssistantTranscriptEntryID = nil
        if state != .thinking {
            state = .thinking
            beginBargeInMonitoring()
        }
        cancelSpeechDrainAndStream()
        clearSpeechQueue()
        if !isOutputMuted { speechDeltas.append(.text(text)) }
        assistantFinished = true
        startSpeechDrainIfNeeded()
    }

    private func isWholeUtteranceEndConversationCommand(_ transcript: String) -> Bool {
        ClassicEndCommand.matches(transcript, endPhrases: preferences.resolvedSpokenEndConversationPhrases)
    }

    private func isWholeUtteranceStopCommand(_ transcript: String) -> Bool {
        VoiceSpokenCommands.matches(transcript, phrases: preferences.resolvedSpokenStopPhrases)
    }

    private func appendAssistantTranscriptDelta(_ text: String) {
        guard !text.isEmpty else { return }
        if let id = activeAssistantTranscriptEntryID,
           let index = conversationTranscript.firstIndex(where: { $0.id == id }) {
            conversationTranscript[index].text += text
            return
        }
        let entry = VoiceConversationTranscriptEntry(speaker: .assistant, text: text)
        activeAssistantTranscriptEntryID = entry.id
        conversationTranscript.append(entry)
    }

    private func completeAssistantTranscript(_ content: String?) {
        if let content, !content.isEmpty {
            if let id = activeAssistantTranscriptEntryID,
               let index = conversationTranscript.firstIndex(where: { $0.id == id }) {
                conversationTranscript[index].text = content
            } else {
                let entry = VoiceConversationTranscriptEntry(speaker: .assistant, text: content)
                conversationTranscript.append(entry)
            }
        }
        activeAssistantTranscriptEntryID = nil
    }

    private func clearSpeechQueue() {
        speechDeltas.removeAll()
        spokenTextFilter.reset()
        isSpeakingAcknowledgement = false
    }

    private func startSpeechDrainIfNeeded() {
        guard !isDrainingSpeech else { return }
        // A steer's listening window holds the reply's speech until the
        // user's words reach Hermes; `resumeTurnAfterSteer` starts it.
        guard !isSteeringTurn else { return }
        isDrainingSpeech = true
        let operation = operationGeneration
        let revision = speechDrainRevision
        speechDrainTask = Task { [weak self] in
            await self?.drainSpeechQueue(operation: operation, revision: revision)
        }
    }

    private func drainSpeechQueue(operation: UInt64, revision: UInt64) async {
        defer {
            if isSpeechDrainCurrent(operation: operation, revision: revision) {
                isDrainingSpeech = false
                speechDrainTask = nil
            }
        }
        var reachedBoundary = false
        do {
            guard isSpeechDrainCurrent(operation: operation, revision: revision), let gateway else { return }
            if speechStream == nil && !speechDeltas.isEmpty {
                // Assistant speech during a live voice conversation joins the
                // capture-owned session instead of reconfiguring it.
                playback.ownershipIntent = .conversationPlayback
                // Read Aloud's speed setting never applies to conversations.
                playback.playbackRate = 1
                let openedStream = try await gateway.openSpeechStream(
                    onStart: { [weak self] rate in
                        guard let self,
                              self.isSpeechDrainCurrent(operation: operation, revision: revision),
                              !self.isOutputMuted else { return }
                        try self.playback.start(sampleRate: rate)
                        self.state = .speaking
                        self.applyPlaybackCapturePolicy()
                    },
                    onPCM16: { [weak self] data, rate in
                        guard let self,
                              self.isSpeechDrainCurrent(operation: operation, revision: revision),
                              !self.isOutputMuted else { return }
                        _ = try self.playback.enqueuePCM16(data, sampleRate: rate)
                    },
                    onEncodedAudio: { [weak self] data in
                        guard let self,
                              self.isSpeechDrainCurrent(operation: operation, revision: revision),
                              !self.isOutputMuted else { return }
                        try await self.playback.playEncodedAudioData(data)
                        guard self.isSpeechDrainCurrent(operation: operation, revision: revision),
                              !self.isOutputMuted else {
                            self.playback.stop()
                            throw CancellationError()
                        }
                        self.state = .speaking
                        self.applyPlaybackCapturePolicy()
                    }
                )
                guard isSpeechDrainCurrent(operation: operation, revision: revision) else {
                    openedStream.cancel()
                    return
                }
                speechStream = openedStream
            }
            while !speechDeltas.isEmpty, let speechStream, !isOutputMuted {
                switch speechDeltas.removeFirst() {
                case .text(let text):
                    try await speechStream.append(text)
                case .boundary:
                    reachedBoundary = true
                }
                guard isSpeechDrainCurrent(operation: operation, revision: revision) else { return }
                if reachedBoundary { break }
            }
            if reachedBoundary || assistantFinished || approvalNoticeOpensAnswerWindow, let speechStream {
                _ = try await speechStream.finish()
                guard isSpeechDrainCurrent(operation: operation, revision: revision) else { return }
                try playback.finish()
                await playback.drain()
                guard isSpeechDrainCurrent(operation: operation, revision: revision) else { return }
                self.speechStream = nil
                if reachedBoundary { isSpeakingAcknowledgement = speechDeltas.contains(.boundary) }
            }
        } catch {
            guard isSpeechDrainCurrent(operation: operation, revision: revision) else { return }
            if isSpeechCancellation(error) {
                speechStream = nil
                approvalNoticeOpensAnswerWindow = false
                // A cancelled drain never reaches the replay below.
                dropPromotedSteerReply()
                if assistantFinished {
                    assistantFinished = false
                    // Speaker-safe: a suspended capture must not resume
                    // while the cancelled stream's already-scheduled audio
                    // still renders out of the speaker.
                    if isPlaybackCaptureSuspended { playback.stop() }
                    isPlaybackCaptureSuspended = false
                    await startListening()
                }
                return
            }
            if isSpeakingAcknowledgement, isAwaitingVoiceAssistant, !assistantFinished {
                // Only the acknowledgement couldn't be said: Hermes' turn
                // goes on, and its reply gets a fresh stream.
                speechStream = nil
                cachedRoutePolicy = nil
                playback.stop()
                // The rest of the failed acknowledgement, unless the drain
                // already took its boundary.
                if !reachedBoundary, let boundary = speechDeltas.firstIndex(of: .boundary) {
                    speechDeltas.removeSubrange(...boundary)
                }
                isSpeakingAcknowledgement = speechDeltas.contains(.boundary)
                endPlaybackCaptureSuspensionAfterMute()
                if state == .speaking { state = .thinking }
                if !speechDeltas.isEmpty {
                    Task { @MainActor [weak self] in self?.startSpeechDrainIfNeeded() }
                }
                return
            }
            // Terminal drain failure: settle playback like every other
            // terminal path so the lease and engine do not outlive the turn.
            // (The cancellation branch above intentionally keeps ownership —
            // an interrupted stream's already-scheduled audio renders out.)
            dropPromotedSteerReply()
            playback.stop()
            endPlaybackCaptureSuspensionWithoutRelistening()
            if state == .speaking || state == .thinking { state = .failed(UserFacingError.message(for: error)) }
            return
        }
        // A later segment may arrive while finish()/playback.drain() is
        // suspended. Hand it to a fresh stream after this drain releases its
        // ownership, before settling the turn or reopening listening.
        if !speechDeltas.isEmpty, speechStream == nil {
            guard isSpeechDrainCurrent(operation: operation, revision: revision) else { return }
            Task { @MainActor [weak self] in self?.startSpeechDrainIfNeeded() }
            return
        }
        if approvalNoticeOpensAnswerWindow, !assistantFinished, speechDeltas.isEmpty, speechStream == nil {
            guard isSpeechDrainCurrent(operation: operation, revision: revision) else { return }
            // Once this drain has settled, so the turn's reply can start
            // one of its own. The notice stays the notice until then, so a
            // Stop in between still keeps the turn.
            Task { @MainActor [weak self] in await self?.openApprovalAnswerWindow(operation: operation) }
            return
        }
        if approvalNoticeOpensAnswerWindow, !speechDeltas.isEmpty {
            // Reply text that arrived while the notice finished: said next,
            // and the answer window opens after it.
            guard isSpeechDrainCurrent(operation: operation, revision: revision) else { return }
            Task { @MainActor [weak self] in self?.startSpeechDrainIfNeeded() }
            return
        }
        if reachedBoundary, isAwaitingVoiceAssistant, !assistantFinished,
           !approvalNoticeOpensAnswerWindow, speechDeltas.isEmpty, speechStream == nil {
            // The acknowledgement finished, not the Hermes turn. Re-arm
            // thinking/steering only after playback drained, never while
            // the loudspeaker could still feed its own words into capture.
            if isPlaybackCaptureSuspended {
                isPlaybackCaptureSuspended = false
                cachedRoutePolicy = nil
                if !isMicrophonePaused {
                    do { try capture.resume() }
                    catch { state = .failed(UserFacingError.message(for: error)); return }
                }
            }
            state = isOutputMuted ? .muted : .thinking
            if !isMicrophonePaused { beginBargeInMonitoring() }
        }
        if assistantFinished && speechDeltas.isEmpty && speechStream == nil {
            assistantFinished = false
            guard isSpeechDrainCurrent(operation: operation, revision: revision) else { return }
            // Conversation continuation only. Safety/recovery restarts
            // (barge-in, manual Interrupt, empty transcript, spoken stop,
            // stream cancellation after the assistant finished) always
            // re-listen and are intentionally not gated here.
            if (preferences.continuousConversation && !isPushToTalkActive) || isBackgroundListening {
                cachedRoutePolicy = nil
                isPlaybackCaptureSuspended = false
                await startListening()
                guard isSpeechDrainCurrent(operation: operation, revision: revision),
                      !heldPromotedSteerEvents.isEmpty else { return }
                // After this drain's bookkeeping settles, so the follow-up
                // reply can start a drain of its own.
                Task { @MainActor [weak self] in self?.replayHeldPromotedSteerReply() }
            } else {
                // Continuous conversation off, or push to talk: the
                // follow-up reply isn't spoken (it still shows in chat).
                dropPromotedSteerReply()
                settleOpenSessionAfterAssistantTurn()
            }
        }
    }

    /// Continuous conversation OFF: leave the voice session/sheet open after
    /// a completed assistant turn without opening the next listening window.
    /// Capture is paused without the user-pause flag so the sheet's Listen
    /// control remains "start the next turn", not "unpause".
    private func settleOpenSessionAfterAssistantTurn() {
        cachedRoutePolicy = nil
        isPlaybackCaptureSuspended = false
        // Full-duplex routes keep capture live through TTS for barge-in.
        if !isMicrophonePaused {
            capture.pause()
        }
        speechDetector.reset()
        resetMicrophoneMeter()
        state = .idle
    }

    private func cancelSpeechDrainAndStream() {
        speechDrainRevision &+= 1
        let task = speechDrainTask
        let stream = speechStream
        speechDrainTask = nil
        speechStream = nil
        isDrainingSpeech = false
        isSpeakingAcknowledgement = false
        task?.cancel()
        stream?.cancel()
    }

    private func isSpeechDrainCurrent(operation: UInt64, revision: UInt64) -> Bool {
        isCurrent(operation) && revision == speechDrainRevision
    }

    private func isSpeechCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }

    private func isCancellationMessage(_ message: String) -> Bool {
        let normalized = message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.contains("cancelled") || normalized.contains("canceled")
    }

    /// Whether an in-flight runtime operation is still the current one. The
    /// generation fences superseded AND torn-down work (`stop()` and
    /// `suspendRuntimeForLifecycle()` both bump it), so the remaining term is
    /// the app-foreground fact: results must not apply once the app is off
    /// screen. It is deliberately NOT the capture gate — a provider test
    /// started from Voice settings runs with no Voice surface presenting, and
    /// the surface gate would discard its own progress.
    private func isCurrent(_ generation: UInt64) -> Bool {
        generation == operationGeneration && isApplicationForegroundActive && isVoiceSessionActive
    }
}

/// The classic voice microphone's level, published apart from its
/// controller so a tick re-renders only the bars reading it (issue 1970).
@MainActor
final class VoiceMicrophoneMeter: ObservableObject {
    @Published fileprivate(set) var level: Float = 0
}
