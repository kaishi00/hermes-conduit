//
//  WatchBridgeCallModel.swift
//  Conduit Watch
//
//  A GPT-Live call on the Watch through the Hermes host's audio bridge
//  (designs/apple-watch-gpt-live.md), on the ChatGPT subscription or the
//  host's Nous credits, as the iPhone's grant says. GPT-Live speaks WebRTC only, which watchOS doesn't have, so the
//  conduit_push plugin holds the WebRTC call and the Watch streams to it:
//  one WebSocket through the push relay, every message sealed with the
//  call's grant (WatchAudioBridgeWire). The iPhone only builds the call's
//  briefing and asks Hermes for the grant; after that the call runs
//  without it, wrist up or down.
//
//  The call shell is the direct Gemini call's (WatchDirectCallModel):
//  option E, the play-and-record audio session alone, activated
//  asynchronously and again every 25 s (the FB24377808 workaround the
//  device runs settled on); the URLSession socket; half duplex, since the
//  Watch can't cancel its own echo, with a tap to stop GPT-Live.
//
//  GPT-Live hands real work to the app as delegations. As on the phone,
//  each becomes a Hermes job, here through the grant's relay route, and
//  its outcome goes back on the delegation once nobody is speaking. A job
//  that asks for approval shows Approve and Deny on the Watch.
//
//  The bridge sends GPT-Live's audio as one continuous stream, silence
//  included: the Watch plays only stretches of speech, so the speaker
//  (and with it the microphone hold) follows what GPT-Live says.
//
//  Measures what the device test needs: each step of the start, each
//  reply's time from the end of the user's speech to audible speech and
//  from GPT-Live's transcript of it, rejoins, delegations and jobs, data
//  both ways, time with the screen off, gaps in the app's run.
//

import AVFAudio
import Foundation
import SwiftUI
import WatchKit

@MainActor
final class WatchBridgeCallModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        /// Starting the Watch's audio and asking the iPhone for the call.
        case preparing
        case connecting
        case listening
        case speaking
        case reconnecting
        /// Siri or an alarm took the microphone: a tap brings it back.
        case needsTap
        case ending
        case ended(String?)
    }

    static let engine = WatchAudioBridgeWire.gptLive
    static let captureRate = WatchAudio.captureRate
    static let playbackRate = Double(WatchAudioBridgeWire.watchOutputRate)
    static let sessionWait: TimeInterval = 30
    static let sessionRetryDelay: TimeInterval = 2
    static let flushInterval: TimeInterval = 0.1
    /// After GPT-Live stops playing, the microphone stays closed this long
    /// so the speaker's echo can't read as the user.
    static let echoTail: TimeInterval = 0.35
    static let reactivateEvery: TimeInterval = 25
    static let reactivationTimeout: TimeInterval = 10
    /// GPT-Live's start on the host: its WebRTC offer (ICE gathering
    /// included) and the connection after the answer, with one retry.
    static let startedWait: TimeInterval = 45
    /// The relay turns the Watch away until the host's bridge is there.
    static let hostOfflineRetries = 8
    static let maxRejoins = 3
    /// The relay closes a socket silent for a minute.
    static let pingInterval: TimeInterval = 20
    /// Pings failed or unanswered in a row before the socket counts as lost.
    static let pingMissLimit = 2
    /// Model audio louder than this (PCM16 peak) is speech.
    static let speechPeak = 600
    /// This much quiet ends a stretch of GPT-Live's speech.
    static let speechGap: TimeInterval = 0.6
    /// No loud audio for this long ends a stretch, chunks arriving or not.
    static let silentStretch: TimeInterval = 2
    /// Quiet audio kept before speech starts, so its first sound isn't cut.
    static let leadIn: TimeInterval = 0.1
    /// Results wait for this much quiet after the user and GPT-Live, as on
    /// the phone.
    static let userQuietInterval: TimeInterval = 2
    static let modelQuietInterval: TimeInterval = 1
    static let jobNewsWait = 15
    static let jobNewsPause: TimeInterval = 15
    static let jobNewsRetry: TimeInterval = 2
    /// A new job starts only with this many grant calls left, so its news
    /// can follow it to a result.
    static let callsForNewJob = 10
    /// Grant calls job news leaves for answering approvals.
    static let callsKeptForApprovals = 2
    /// Conversation a rejoined session is seeded with.
    static let historyTurns = 40
    static let endTimeout: TimeInterval = 4
    static let sendsInFlightLimit = 20
    /// Text events outstanding on one connection; at this many the socket
    /// stopped taking them (#1231).
    static let eventsInFlightLimit = 32
    static let timelineInterval: TimeInterval = 30

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var caption: String?
    @Published private(set) var isMuted = false
    @Published private(set) var relayJobsRunning = 0
    /// Who pays for the call, once the host confirmed it.
    @Published private(set) var billing: GPTLiveBilling?
    @Published private(set) var pendingApproval: WatchJobAnswer.Approval?

    private let link = WatchLink.shared
    private let audio = WatchAudio()
    private(set) var callID: UInt32 = 0
    private var callUUID = UUID()
    private var callStartedDate = Date()
    private var callStartedAt: TimeInterval = 0
    private var timers: [Timer] = []
    private var flushTimer: Timer?
    private var scenePhase: ScenePhase = .active

    // The call from the iPhone
    private var sessionRequests = 0
    private var sessionAt: TimeInterval?
    private var bridgeURL: URL?
    private var grantID: String?
    private var grantRoot: Data?
    private var watchKey: String?
    private var briefing: String?
    private var memoryTicket: UUID?
    private var memoryRead: WatchMemoryRead? {
        guard isActive, live, endRequestedAt == nil, let memoryTicket else { return nil }
        return WatchMemoryRead(callID: callID, ticket: memoryTicket, generation: connection)
    }
    private var greeting: String?
    /// A call from Hermes opens with this turn (designs/hermes-calls-watch.md).
    private var openingTurn: String?
    /// The call from Hermes this call answers.
    private var ring: String?
    /// The bot tapped on Home; nil for the hands-free profile.
    private var profile: String?
    /// The user picked a fresh chat for the call, not the bot's Bot Chat.
    private var freshChat = false
    /// Answered from the call screen, where the link to the iPhone is down:
    /// the iPhone's answer comes through the relay too (HermesRingHandoff).
    private var answer: HermesRingAnswer?
    private var handoff: Task<Void, Never>?
    /// The link's requests ran out of time while the relay's fetch went on.
    private var linkGaveUp = false
    private var voice: String?
    /// The billing the grant named (WatchVoiceWire.AudioBridge).
    private var grantedBilling: String?
    private var relay: WatchToolRelayClient?

    // The connection
    private var socket: WatchBridgeSocket?
    private var stream: WatchAudioBridgeStream?
    private var connection = 0
    private var streamsOpened = 0
    private var live = false
    private var started: WatchAudioBridgeWire.Started?
    private var connectStartedAt: TimeInterval?
    private var socketOpenedAt: TimeInterval?
    private var startSentAt: TimeInterval?
    private var firstStartedAt: TimeInterval?
    private var hostOfflineTries = 0
    private var rejoins = 0
    private var rejoinStartedAt: TimeInterval?
    private var rejoinTimes: [Double] = []
    private var drops = 0
    private var lastPingAt: TimeInterval = 0
    private var pingFailures = 0
    /// This socket's pings failed or unanswered in a row.
    private var pingMisses = 0
    private var pingOutstanding = false
    private var openFailures = 0
    /// Sockets watchOS gave no network (#1346).
    private var noNetwork = WatchNoNetwork()
    private var hostError: String?
    private var bytesUpBefore = 0
    private var bytesDownBefore = 0

    // Audio session
    private var audioSessionActivated: Bool?
    private var lastActivationAt: TimeInterval?
    private var reactivationStartedAt: TimeInterval?
    private var reactivations = 0
    private var reactivationFailures = 0
    private var reactivationTimes: [Double] = []
    private var restartingAudio = false
    private var restartAttempts = 0
    /// Siri or an alarm stopped the microphone, and nothing has started it
    /// again: the call needs a tap, whatever a reconnect did to the phase.
    private var microphoneStopped = false

    // Uplink
    private var pendingSamples: [Int16] = []
    private var sendsInFlight = 0
    private var sendStall = LiveSendStall()
    /// The current connection's text events outstanding: handed to the
    /// socket and not yet completed.
    private var eventsInFlight = 0
    /// Times this call gave a connection up for its text backlog.
    private var eventsBackloggedTrips = 0
    private var chunksUp = 0
    private var chunksDropped = 0
    private var sendFailures = 0
    private var activity = WatchVoiceActivity()
    private var lastPlaybackEndedAt: TimeInterval?

    // Downlink
    private var modelSpeaking = false
    private var suppressingTurn = false
    private var lastLoudAt: TimeInterval?
    /// The audio's dropped-playback count when this call started.
    private var playbackStallsAtStart = 0
    private var leadInSamples: [Int16] = []
    private var audioChunksDown = 0
    private var speechStretches = 0
    private var speechEndAtTurnStart: TimeInterval?
    private var heardAtTurnStart: TimeInterval?
    private var awaitingFirstAudio = false
    private var replyTimes: [Double] = []
    private var heardReplyTimes: [Double] = []
    private var unopened = 0
    private var events: [String: Int] = [:]

    // Conversation
    /// The call's settled lines, for the transcript page and the saved call.
    @Published private(set) var transcript: [WatchVoiceWire.DirectTurn] = []
    /// Lines passed on with a delegation already.
    private var handledLines = 0
    /// Settled lines dropped from the front to keep the call's tail, and
    /// the user's among them, so counts of the user's lines still hold.
    private var transcriptLinesDropped = 0
    private var userLinesDropped = 0
    private var userLine = ""
    /// The profile's spoken end phrases: the user saying one ends the
    /// call once GPT-Live's goodbye has played, as on the iPhone.
    private var endPhrases: [String] = []
    /// When the user said one of them; the microphone stays closed after.
    private var goodbyeHeardAt: TimeInterval?
    /// A delegation already took the user's words still being heard: their
    /// line counts as handled when it lands, so it isn't sent again.
    private var openLineDelegated = false
    /// Delegations made while the user's line would end the call as it
    /// stands: its final decides, as on the phone ("Hang up… the laundry"),
    /// or its wait when none comes.
    private var heldHandoffs = LiveHeldHandoffs()
    private var handedOver = LiveHandedOverWords()
    private var assistantLine = ""
    /// Builds the turns the GA events don't end themselves (issue 2236),
    /// and when its open turn last grew, for `tick` to end a quiet one.
    private var turns = GPTLiveProtocol.TurnAssembler()
    private var turnGrewAt: TimeInterval?
    /// When GPT-Live's transcript of the user's last turn came.
    private var heardAt: TimeInterval?
    private var lastModelTurnEndedAt: TimeInterval?
    private var endRequestedAt: TimeInterval?

    // Delegations and jobs
    private struct Pending {
        var text: String
        var channel: GPTLiveProtocol.Channel
        var delegationID: String?
        /// The settled job whose outcome this says (#1210).
        var newsJobID: String? = nil
    }
    /// Answers waiting for a quiet moment.
    private var pendingSends: [Pending] = []
    /// The user's request GPT-Live talks about but never delegates, as on
    /// the iPhone (issue 5324).
    private var workClaim = LiveWorkClaim()
    /// A settled job's outcome from its news, not yet said: the status
    /// context still names it, and a model that lets it pass hears it once
    /// more, as on the iPhone (#1210). By job id.
    private struct UnsaidNews {
        let title: String
        let status: String
        let text: String
        var resent = false
        var sentAt: TimeInterval?
    }
    private var unsaidNews: [String: UnsaidNews] = [:]
    private var saidNews: [String: String] = [:]
    private var matchedNews: Set<String> = []
    private var newsInterrupted = false
    private var lastModelWordsAt: TimeInterval?
    private var lastNewsPlayback: TimeInterval?
    private var stallsAtNewsPlayback = 0
    private var lastUserWords: TimeInterval?
    /// How long a job's outcome may go unspoken after it was sent before it
    /// is sent once more (GeminiLiveConversationController.outcomeSpeechGrace).
    static let newsSpeechGrace: TimeInterval = 6
    private var admission = LiveDelegationAdmission()
    /// Each delegation's connection: a rejoined session can't take an
    /// answer on the old one's delegations, so those go as session context.
    private var delegationConnection: [String: Int] = [:]
    /// How many of the user's lines each delegation was made after, to
    /// tell when they kept talking before its result (#379).
    private var delegationUserLines: [String: Int] = [:]
    /// The user's lines Hermes never got, as the phone keeps them
    /// (GPTLiveConversationController.keptEntries), by their place in the
    /// whole call: trimmed lines count.
    private var keptLines: Set<Int> = []
    /// The lines, both sides', a job Hermes took brought already: the next
    /// request brings the others while they fit. And those each delegation's
    /// request brought first.
    private var heardLines: Set<Int> = []
    private var delegationFresh: [String: Set<Int>] = [:]
    /// The delegations whose job Hermes took.
    private var takenDelegations: Set<String> = []
    /// Each delegation's own lines, and the kept ones its request took along.
    private var delegationWords: [String: Set<Int>] = [:]
    private var delegationCarried: [String: Set<Int>] = [:]
    /// Delegations whose words Hermes doesn't have, and the one made on the
    /// line still being heard: its line gets a place once it settles.
    private var untakenDelegations: Set<String> = []
    private var openLineDelegation: String?
    /// Jobs answering a delegation, by job id.
    private var jobDelegations: [String: String] = [:]
    /// Jobs this call started that still run, with their titles: the job
    /// status GPT-Live is told, as on the phone.
    private var runningJobs: [String: (title: String, status: String)] = [:]
    /// The host's job ids by their number in this call, as GPT-Live names
    /// them in a correction ("Job 2: …", #455).
    private var jobNumbers: [Int: String] = [:]
    private var delegations = 0
    private var delegationsAnswered = 0
    @Published private(set) var starts = WatchJobStarts()
    /// The relay jobs this call started, for its saved transcript.
    private var jobLog = WatchVoiceWire.DirectJobLog()
    private var lookupsInstead = 0
    private var followUps = 0
    private var followingJobs = false
    private var newsInFlight = false
    private var nextNewsAt: TimeInterval = 0
    private var jobNewsItems = 0
    private var approvals: [WatchJobAnswer.Approval] = []
    private var approvalsShown = 0
    private var approvalsAnswered = 0

    // Liveness and screen
    private var lastTickAt: TimeInterval?
    private var watchSuspendedMs = 0
    private var watchGaps = 0
    private var screenOffSince: TimeInterval?
    private var screenOffSeconds: TimeInterval = 0
    private var lastTimelineAt: TimeInterval?
    private var batteryAtStart: Float = -1

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    var isActive: Bool {
        switch phase {
        case .idle, .ended: return false
        default: return true
        }
    }

    init() {
        audio.onCapture = { [weak self] samples, at in self?.captured(samples, at: at) }
        audio.onPlaybackStarted = { [weak self] at in self?.playbackStarted(at: at) }
        audio.onDrained = { [weak self] in self?.playbackDrained() }
        audio.onInterruption = { [weak self] began in self?.audioInterrupted(began: began) }
    }

    // MARK: Controls

    func start(ring: String? = nil, answer: HermesRingAnswer? = nil, profile: String? = nil, freshChat: Bool = false) async {
        guard !isActive else { return }
        reset()
        self.ring = ring
        self.profile = profile
        self.freshChat = freshChat
        // The id the start sent through the relay named.
        self.answer = answer
        if let answer { callID = answer.callID }
        link.prepareMemory(callID)
        phase = .preparing
        let id = callID
        guard await WatchAudio.requestPermission() else {
            if callID == id { finish(WatchAudioError.permissionDenied.localizedDescription) }
            return
        }
        guard callID == id, phase == .preparing else { return }
        let activated = await activateAudioSession()
        guard callID == id, phase == .preparing else {
            if activated, !isActive {
                try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
            }
            return
        }
        audioSessionActivated = activated
        guard activated else {
            finish(String(localized: "The Watch's audio session didn't start. Try again."))
            return
        }
        lastActivationAt = now
        do {
            try audio.start(options: WatchAudio.Options(activatesSession: false), playbackRate: Self.playbackRate)
        } catch {
            finish(String(localized: "The microphone didn't start: \(error.localizedDescription)"))
            return
        }
        WKInterfaceDevice.current().isBatteryMonitoringEnabled = true
        batteryAtStart = WKInterfaceDevice.current().batteryLevel
        note("bridgeCallStart", [
            "callID": Int64(callID),
            "engine": Self.engine,
            "keepAliveMs": Int((now - callStartedAt) * 1000),
            "reachable": link.isReachable,
        ])
        timers = [
            WatchVoiceMain.timer(every: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            },
        ]
        requestSession()
    }

    func end() {
        guard isActive else { return }
        guard live, endRequestedAt == nil else {
            finish(WatchCallEnd.byUser)
            return
        }
        endRequestedAt = now
        phase = .ending
        audio.stopPlayback()
        send(WatchAudioBridgeWire.end, kind: .control)
    }

    /// Over now, without waiting for the host's goodbye: closing the grant
    /// ends the bridge there.
    func endAtOnce() { finish(WatchCallEnd.byUser) }

    /// The orb: stops GPT-Live while it speaks, brings the microphone back
    /// after Siri or an alarm.
    func tapOrb() {
        if phase == .needsTap || microphoneStopped {
            restartAudio()
            return
        }
        guard modelSpeaking || audio.isPlaying else { return }
        // Playback stops now and the rest of this stretch of speech is
        // dropped; the microphone opens, and GPT-Live stops when it hears
        // the user.
        interruptNews()
        audio.stopPlayback()
        // Only a stretch still arriving is dropped: pressed while an ended
        // one's tail plays, the next must be heard (issue 1790).
        suppressingTurn = modelSpeaking
        modelSpeaking = false
        lastPlaybackEndedAt = now
        awaitingFirstAudio = false
        if phase == .speaking { phase = .listening }
        note("bridgeInterrupt", ["screen": "\(scenePhase)"])
    }

    func toggleMute() {
        guard isActive else { return }
        isMuted.toggle()
        pendingSamples = []
        cancelFlushTimer()
        activity.reset()
    }

    func scenePhaseChanged(_ newPhase: ScenePhase) {
        let previous = scenePhase
        scenePhase = newPhase
        guard isActive, previous != newPhase else { return }
        if newPhase == .active, let since = screenOffSince {
            screenOffSeconds += now - since
            screenOffSince = nil
        } else if newPhase != .active, screenOffSince == nil {
            screenOffSince = now
        }
        note("bridgeScenePhase", ["phase": "\(newPhase)", "live": live, "reachable": link.isReachable])
    }

    /// The Watch's Approve or Deny for the request on screen.
    func answerApproval(_ approval: WatchJobAnswer.Approval, approve: Bool) {
        // A second quick tap lands after the card moved on: it answers
        // nothing rather than the next command, which the user hasn't read.
        guard pendingApproval == approval, let relay else { return }
        approvals.removeAll { $0 == approval }
        pendingApproval = approvals.first
        let choice = approve ? WatchJobAnswer.approve : WatchJobAnswer.deny
        let id = callID
        Task { [weak self] in
            let outcome = await relay.run(name: WatchJobAnswer.answerApproval,
                                          arguments: WatchJobAnswer.answerArguments(approval, choice: choice))
            guard let self, self.callID == id, self.isActive else { return }
            // The grant ran out (it isn't renewed: the bridge belongs to it),
            // so no card can be answered from the Watch any more.
            if case .unavailable(let reason, let grantGone, _) = outcome, Self.grantRanOut(reason: reason, grantGone: grantGone) {
                self.note("bridgeApproval", ["choice": choice, "taken": false, "outcome": outcome.logLabel, "reason": reason])
                self.approvalsRanOut()
                return
            }
            var taken = false
            // Hermes answered, and turned it down (already handled, or
            // expired), or the plugin held it back because the request
            // changed (its new card comes with news): asking again can't
            // change that.
            var refused = false
            if case .answered(let body) = outcome {
                let result = WatchJobAnswer.result(body: body)
                taken = WatchJobAnswer.answerTaken(result)
                refused = !taken
                // Job news has stopped (the calls left are kept for
                // answers), so the new request's card can't follow.
                if result["status"] == "changed", !self.followingJobs {
                    self.caption = String(localized: "The job's request changed. Answer it in Conduit on your iPhone.")
                }
            }
            self.note("bridgeApproval", ["choice": choice, "taken": taken, "outcome": outcome.logLabel])
            if taken {
                self.approvalsAnswered += 1
                let what = approve ? "approved" : "denied"
                self.pendingSends.append(Pending(
                    text: "[On their Watch, the user \(what) the command background job \"\(approval.title)\" asked to run.]",
                    channel: .commentary,
                    delegationID: nil
                ))
            } else if !refused, !self.approvals.contains(approval) {
                self.approvals.insert(approval, at: 0)
                self.pendingApproval = self.approvals.first
            }
            self.nextNewsAt = self.now
            self.flushPending()
        }
    }

    /// The grant is spent, closed or about to expire. It isn't renewed (the
    /// bridge belongs to it), so for this call it ran out.
    private static func grantRanOut(reason: String, grantGone: Bool) -> Bool {
        WatchBridgeDelegation.grantRanOut(reason: reason, grantGone: grantGone, sent: false)
    }

    /// As above, for a call that may have gone out: only the relay or
    /// Hermes turning it away for the grant says it didn't run.
    private static func grantRanOut(reason: String, grantGone: Bool, sent: Bool) -> Bool {
        WatchBridgeDelegation.grantRanOut(reason: reason, grantGone: grantGone, sent: sent)
    }

    private func approvalsRanOut() {
        approvals = []
        pendingApproval = nil
        stopFollowingJobs("approvalsRanOut")
        caption = String(localized: "This call's access to Hermes ran out, so it can't answer the job's request.")
    }

    // MARK: The call from the iPhone

    static func startRequest(callID: UInt32, ring: String?, profile: String? = nil, freshChat: Bool = false) -> WatchVoiceWire.Message {
        .bridgeStart(callID: callID, version: freshChat ? WatchVoiceWire.freshChatVersion : WatchVoiceWire.version, engine: engine, ring: ring, profile: profile, showsBilling: true, freshChat: freshChat ? true : nil)
    }

    private func requestSession() {
        sessionRequests += 1
        let id = callID
        if sessionRequests == 1, let answer { fetchHandoff(answer) }
        link.send(Self.startRequest(callID: id, ring: ring, profile: profile, freshChat: freshChat), reply: { [weak self] answer in
            guard let self, self.callID == id, self.phase == .preparing else { return }
            self.sessionAnswered(answer)
        }, failure: { [weak self] error in
            guard let self, self.callID == id, self.phase == .preparing else { return }
            self.note("bridgeStartFailed", [
                "error": error.localizedDescription,
                "reachable": self.link.isReachable,
                "attempt": self.sessionRequests,
            ])
            guard self.now - self.callStartedAt < Self.sessionWait else {
                // The relay's fetch may still bring it.
                if self.handoff != nil {
                    self.linkGaveUp = true
                    return
                }
                self.finish(String(localized: "Couldn't reach Conduit on your iPhone."))
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.sessionRetryDelay) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.callID == id, self.phase == .preparing else { return }
                    self.requestSession()
                }
            }
        })
    }

    /// The iPhone's answer to the start, over the link or through the relay.
    private func sessionAnswered(_ answer: WatchVoiceWire.Message?) {
        switch answer {
        case .bridgeSession(_, let session)?:
            begin(session)
        case .callRefused(_, let reason)?:
            note("bridgeRefused", ["reason": reason])
            finish(reason)
        case .callOnPhone?:
            // A call from Hermes the iPhone kept on its headset (#1204):
            // the call screen controls it from here (WatchVoiceCall).
            note("bridgeOnPhone", [:])
            finish(WatchCallEnd.onPhone)
        default:
            finish(String(localized: "Conduit on the iPhone sent something this Watch app can't read. Update both."))
        }
    }

    /// The iPhone's answer through the relay, for a call answered from the
    /// call screen: whichever of it and the link's answer comes first
    /// starts the call.
    private func fetchHandoff(_ answer: HermesRingAnswer) {
        let id = callID
        let deadline = Date().addingTimeInterval(Self.sessionWait - (now - callStartedAt))
        handoff = Task { [weak self] in
            let outcome = await HermesRingHandoff.fetchSession(answer, until: deadline)
            guard let self, self.callID == id, self.phase == .preparing else { return }
            self.handoff = nil
            switch outcome {
            case .message(let message):
                self.note("bridgeHandoff", ["session": true, "afterTapMs": Int((self.now - self.callStartedAt) * 1000)])
                self.sessionAnswered(message)
            case .unavailable(let why):
                self.note("bridgeHandoff", ["session": false, "why": why, "afterTapMs": Int((self.now - self.callStartedAt) * 1000)])
                if self.linkGaveUp { self.finish(String(localized: "Couldn't reach Conduit on your iPhone.")) }
            }
        }
    }

    private func begin(_ session: WatchVoiceWire.BridgeSession) {
        sessionAt = now
        guard let bridge = session.grant.audio,
              let url = URL(string: bridge.url), url.scheme == "wss",
              let root = WatchToolSeal.data(base64URL: session.grant.key), root.count == 32 else {
            finish(String(localized: "The iPhone's GPT-Live call couldn't be read. Update Conduit on both devices."))
            return
        }
        guard bridge.version == Int(WatchAudioBridgeWire.version) else {
            finish(String(localized: "Update the Hermes notifier plugin and Conduit to matching versions."))
            return
        }
        // Delegations, jobs and approvals all go through the grant.
        guard let relayClient = WatchToolRelayClient(session.grant) else {
            finish(String(localized: "The iPhone's GPT-Live call couldn't be read. Update Conduit on both devices."))
            return
        }
        bridgeURL = url
        grantID = session.grant.grantID
        grantRoot = root
        watchKey = session.grant.watchKey
        briefing = session.briefingText
        memoryTicket = session.memoryTicket
        greeting = session.greeting
        openingTurn = session.openingTurn
        voice = session.voice
        grantedBilling = bridge.billing
        endPhrases = session.endPhrases ?? []
        relay = relayClient
        link.admitMemory(callID, ticket: memoryTicket, relay: relayClient)
        note("bridgeSession", [
            "afterTapMs": Int((now - callStartedAt) * 1000),
            "requests": sessionRequests,
            "briefingBytes": session.briefingBytes,
            "compressedBytes": session.briefing.count,
            "briefingRead": briefing != nil,
            "greeting": greeting != nil,
            "openingTurn": openingTurn != nil,
            "engines": bridge.engines,
            "relayTools": relayClient.tools.sorted(),
            "maxJobs": relayClient.maxJobs,
            "grantExpiresInS": session.grant.expiresAt.map { Int($0.timeIntervalSinceNow) } as Any,
        ])
        phase = .connecting
        connect()
    }

    // MARK: Connection

    private func connect() {
        guard isActive, let bridgeURL, let grantID, let grantRoot, let watchKey else { return }
        // A stream id is taken once per grant, and a grant takes 32.
        guard streamsOpened < 30 else {
            finish(WatchCallEnd.streamsSpent)
            return
        }
        guard let stream = WatchAudioBridgeStream(grantID: grantID, root: grantRoot) else {
            finish(String(localized: "Couldn't reconnect to Hermes."))
            return
        }
        closeSocket()
        streamsOpened += 1
        connection += 1
        let number = connection
        // A host error explains only its own connection's failure.
        hostError = nil
        self.stream = stream
        live = false
        started = nil
        admission.reconnect()
        heldHandoffs = LiveHeldHandoffs()
        handedOver = LiveHandedOverWords()
        if openLineDelegated {
            userLine = ""
            openLineDelegated = false
            openLineDelegation = nil
        }
        turns = GPTLiveProtocol.TurnAssembler(endPhrases: endPhrases)
        turnGrewAt = nil
        socketOpenedAt = nil
        startSentAt = nil
        connectStartedAt = now
        modelSpeaking = false
        suppressingTurn = false
        leadInSamples = []
        let socket = WatchBridgeSocket(url: bridgeURL, watchKey: watchKey)
        socket.onEvent = { [weak self] kind, fields in self?.socketEvent(number, kind, fields) }
        socket.onMessage = { [weak self] data in self?.received(data, connection: number) }
        self.socket = socket
        lastPingAt = now
    }

    private func socketEvent(_ number: Int, _ kind: String, _ fields: [String: Any]) {
        // A socket already given up on reports its close too.
        guard number == connection, socket != nil, isActive else { return }
        switch kind {
        case "open":
            socketOpenedAt = now
            noNetwork.socketOpened()
            note("bridgeSocketOpen", [
                "connection": number,
                "ms": connectStartedAt.map { Int((now - $0) * 1000) } as Any,
                "screen": "\(scenePhase)",
            ])
            sendStart()
        case "waiting":
            note("bridgeSocketWaiting", ["connection": number, "screen": "\(scenePhase)"])
        case "close", "complete", "receiveFailed":
            var details = fields
            details["connection"] = number
            details["event"] = kind
            details["live"] = live
            details["screen"] = "\(scenePhase)"
            note("bridgeSocketClosed", details)
            if endRequestedAt == nil, noNetwork.socketEnded(fields) {
                openFailures += 1
                finish(WatchCallEnd.noNetwork)
                return
            }
            connectionLost(code: fields["code"] as? Int ?? socket?.closeCode, opened: socketOpenedAt != nil)
        default:
            break
        }
    }

    /// The hello in clear, then the sealed start. A rejoined session gets
    /// the conversation so far, and no second greeting.
    private func sendStart() {
        guard let stream else { return }
        socket?.send(WatchAudioBridgeWire.hello(streamID: stream.streamID))
        let rejoining = firstStartedAt != nil
        let history = rejoining
            ? transcript.suffix(Self.historyTurns).map { GPTLiveProtocol.historyItem(role: $0.role.rawValue, text: $0.text) }
            : []
        send(WatchAudioBridgeWire.start(
            engine: Self.engine,
            voice: voice,
            briefing: briefing,
            greeting: rejoining ? nil : greeting,
            callOpening: !rejoining && openingTurn != nil,
            history: history
        ), kind: .control)
        startSentAt = now
    }

    /// Counts the socket's data and lets it go; its own close is ignored.
    private func closeSocket() {
        guard let socket else { return }
        bytesUpBefore += socket.bytesUp
        bytesDownBefore += socket.bytesDown
        socket.close()
        self.socket = nil
        eventsInFlight = 0
        startSentAt = nil
        pingMisses = 0
        pingOutstanding = false
    }

    private func connectionLost(code: Int?, opened: Bool) {
        let wasLive = live
        live = false
        pendingSamples = []
        cancelFlushTimer()
        closeSocket()
        if endRequestedAt != nil {
            finish(WatchCallEnd.byUser)
            return
        }
        // The call's grant ended: closed on Hermes or the relay, or expired.
        if code == 4010 {
            // An error from before a live session isn't why the grant ended.
            finish((wasLive ? nil : hostError) ?? String(localized: "The call's access to Hermes ended."))
            return
        }
        if !opened { openFailures += 1 }
        // Turned away until the host's bridge reaches the relay.
        if code == 4503, !wasLive, firstStartedAt == nil, hostOfflineTries < Self.hostOfflineRetries {
            hostOfflineTries += 1
            retry(after: 1)
            return
        }
        if let hostError, !wasLive {
            finish(hostError)
            return
        }
        drops += 1
        guard rejoins < Self.maxRejoins else {
            finish(String(localized: "Lost the connection to Hermes."))
            return
        }
        rejoins += 1
        rejoinStartedAt = now
        phase = .reconnecting
        interruptNews()
        // What the model said before the drop was heard.
        workClaim.said(assistantLine, at: now)
        assistantLine = ""
        audio.stopPlayback()
        retry(after: 1)
    }

    private func retry(after delay: TimeInterval) {
        let id = callID
        let number = connection
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.callID == id, self.connection == number, self.isActive, self.endRequestedAt == nil else { return }
                self.connect()
            }
        }
    }

    private func received(_ data: Data, connection number: Int) {
        guard number == connection, socket != nil, isActive else { return }
        // The relay's notices go to the host only.
        guard WatchAudioBridgeWire.notice(data) == nil, var stream else { return }
        let opened: (kind: WatchAudioBridgeWire.Kind, plain: Data)
        do {
            opened = try stream.open(data)
            self.stream = stream
        } catch {
            unopened += 1
            if unopened <= 5 { note("bridgeUnopened", ["error": "\(error)", "bytes": data.count]) }
            return
        }
        switch opened.kind {
        case .control:
            if let control = WatchAudioBridgeWire.control(opened.plain) { handle(control) }
        case .event:
            handleEvent(String(decoding: opened.plain, as: UTF8.self))
        case .audio:
            handleAudio(WatchAudioBridgeWire.samples(opened.plain))
        }
    }

    private func handle(_ control: WatchAudioBridgeWire.Control) {
        switch control {
        case .started(let info):
            live = true
            started = info
            hostOfflineTries = 0
            phase = audio.isPlaying ? .speaking : .listening
            let rejoining = firstStartedAt != nil
            if !rejoining { firstStartedAt = now }
            if rejoining, let since = rejoinStartedAt { rejoinTimes.append(now - since) }
            rejoinStartedAt = nil
            note("bridgeStarted", [
                "connection": connection,
                "rejoin": rejoining,
                "afterTapMs": Int((now - callStartedAt) * 1000),
                "afterSocketMs": socketOpenedAt.map { Int((now - $0) * 1000) } as Any,
                "afterStartMs": startSentAt.map { Int((now - $0) * 1000) } as Any,
                "voice": info.voice as Any,
                "inputRate": info.inputRate,
                "outputRate": info.outputRate,
                "briefingApplied": info.briefingApplied,
                "greetingApplied": info.greetingApplied,
                "gaEvents": info.gaEvents,
                "voiceInstructions": info.voiceInstructions != nil,
                "briefingRest": info.briefingRest?.count ?? 0,
                "billing": info.billing as Any,
            ])
            guard let confirmed = info.confirmedBilling(granted: grantedBilling) else {
                finish(String(localized: "Hermes started GPT-Live on another billing than the one you chose, so the call ended."))
                return
            }
            billing = confirmed
            // The host's rates are fixed for wire version 1; other rates
            // would play at the wrong speed and send mis-framed audio.
            if !info.hasWatchRates {
                note("bridgeRateMismatch", ["input": info.inputRate, "output": info.outputRate])
                finish(String(localized: "Hermes sends GPT-Live's audio in a format this Watch build can't play. Update Conduit and the conduit_push plugin together."))
                return
            }
            // A call from Hermes: the model says what it called about, as
            // the phone's GPT-Live call asks it to; any other call greets when
            // the user asked for a greeting. Once, never on a rejoin, and only
            // when the host didn't already have it speak first (an older
            // plugin did; the model no longer does from its instructions,
            // notifier #541).
            if WatchAudioBridgeWire.sendsOpeningTurn(rejoining: rejoining, started: info),
               let opening = openingTurn ?? greeting.map(LiveVoiceGreeting.turn) {
                pendingSends.insert(Pending(text: opening, channel: .speakable, delegationID: nil), at: 0)
            }
            // Codex's GA endpoint drops the briefing the start carried, so
            // each session it starts, a rejoin's too, gets it as
            // instructions first, as on the iPhone (issue 2236). Sent here,
            // ahead of anything pending, and left out of the backlog count:
            // a long briefing is dozens of appends at once, which would read
            // as a socket that stopped taking text.
            if info.sendsBriefing, let briefing, !briefing.isEmpty {
                let briefing = GPTLiveProtocol.briefing(briefing, withVoiceInstructions: info.voiceInstructions)
                for message in GPTLiveProtocol.contextAppendMessages(briefing, channel: .instructions, dialect: .ga) {
                    sendEvent(message, counted: false)
                }
            }
            // The host seeded the start of a briefing too long for the
            // session; the rest (the profile's voice instructions among it)
            // follows, as on the iPhone (issues 4342, 4846).
            if !info.sendsBriefing, let rest = info.briefingRest {
                for message in GPTLiveProtocol.contextAppendMessages(rest, channel: .instructions, dialect: info.gptLiveDialect) {
                    sendEvent(message, counted: false)
                }
            }
            // Both the original start and any host remainder were built
            // without memory. Fetch private notes afresh only now, and never
            // put them in pendingSends (which survives replacement).
            if let read = memoryRead {
                link.readMemory(read, current: { [weak self] in self?.memoryRead }) { [weak self] text in
                    guard let self, let text, !text.isEmpty else { return }
                    for frame in GPTLiveProtocol.contextAppendMessages(text, channel: .instructions, dialect: info.gptLiveDialect) {
                        self.sendEvent(frame, counted: false)
                    }
                }
            }
            flushPending()
        case .ended(let reason):
            note("bridgeEnded", ["reason": reason as Any, "asked": endRequestedAt != nil, "connection": connection])
            if endRequestedAt != nil {
                finish(nil)
            } else {
                // GPT-Live or the host ended the session: a fresh one,
                // seeded with the conversation, unless the host said why
                // it can't.
                connectionLost(code: nil, opened: true)
            }
        case .error(let code, let message):
            note("bridgeHostError", ["code": code as Any, "message": String(message.prefix(200)), "live": live])
            if code == WatchAudioBridgeWire.streamsSpent {
                // No stream left to rejoin on: waiting for a start is pointless.
                finish(endRequestedAt == nil ? WatchCallEnd.streamsSpent : WatchCallEnd.byUser)
                return
            }
            if code == WatchAudioBridgeWire.timeLimit {
                finish(endRequestedAt == nil ? String(localized: "This call reached its time limit on Nous credits.") : WatchCallEnd.byUser)
                return
            }
            let text = message.isEmpty ? String(localized: "GPT-Live failed on Hermes.") : message
            switch code ?? "" {
            case "unreachable", "failed":
                // Worth another try once it was working; "ended" follows.
                if firstStartedAt == nil { hostError = text }
            default:
                hostError = text
            }
            if !live, firstStartedAt == nil { finish(text) }
        }
    }

    // MARK: GPT-Live's events

    private func handleEvent(_ text: String) {
        if let data = text.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let type = object["type"] as? String {
            events[type, default: 0] += 1
        }
        guard let event = GPTLiveProtocol.decode(text) else { return }
        if case .delegation(let id, _) = event, !admission.receive(id) { return }
        if case .inputTranscript = event { interruptNews() }
        guard started?.gptLiveDialect == .ga else {
            handleEngineEvent(event)
            return
        }
        for assembled in turns.receive(event) { handleEngineEvent(assembled) }
        switch event {
        case .inputTranscript: turnGrewAt = now
        case .outputTranscript: if !turns.holdsHandoff { turnGrewAt = now }
        default: if !turns.hasOpenTurn { turnGrewAt = nil }
        }
    }

    /// Ends the open GA turn once the talk has gone quiet for a moment.
    private func endQuietTurnIfDue(at time: TimeInterval) {
        guard let grewAt = turnGrewAt, turns.hasOpenTurn else { return }
        guard time - grewAt >= turns.openTurnQuietInterval / .seconds(1) else { return }
        turnGrewAt = nil
        guard let done = turns.flush() else { return }
        for event in [done] + turns.takeHeld() { handleEngineEvent(event) }
        // What the model said over the user's words is a turn of its own.
        if turns.hasOpenTurn { turnGrewAt = time }
    }

    private func handleEngineEvent(_ event: GPTLiveProtocol.ServerEvent) {
        switch event {
        case .sessionStarted:
            break
        case .speechStarted:
            interruptNews()
            lastUserWords = now
            admission.speechStarted(at: now)
        case .inputTranscript(let words):
            if !words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                handedOver.heard(at: now)
                if admission.input(at: now) { openLineDelegated = true }
            }
            userLine += words
            caption = String(userLine.suffix(120))
        case .outputTranscript(let words):
            if assistantLine.isEmpty, userLine.isEmpty, !microphoneStopped, !suppressingTurn { newsInterrupted = false }
            lastModelWordsAt = now
            if !words.isEmpty { admission.modelSpoke() }
            assistantLine += words
            caption = String(assistantLine.suffix(120))
        case .turnDone(let role, let words):
            let text = words.trimmingCharacters(in: .whitespacesAndNewlines)
            // Frameless can finish with an empty transcript, after the words.
            let said = text.isEmpty ? (role == "user" ? userLine : assistantLine) : text
            if role == "user" {
                if !text.isEmpty, admission.input(at: now) { openLineDelegated = true }
                admission.finish()
                interruptNews()
                lastUserWords = now
                userLine = ""
                heardAt = now
            } else if role == "assistant" {
                if !newsInterrupted, !suppressingTurn, !microphoneStopped {
                    let spoken = text.isEmpty ? assistantLine : text
                    let exposed = unsaidNews.filter { $0.value.sentAt != nil }
                    let matches = GPTLiveAnswerEvidence.confirmed(exposed.map {
                        ($0.key, GPTLiveAnswerEvidence(prompt: $0.value.text))
                    }, in: spoken)
                    matchedNews.formUnion(matches)
                }
                workClaim.said(said, at: now)
                assistantLine = ""
                lastModelTurnEndedAt = now
            }
            // A held handoff needs the words an empty final leaves out.
            // So does a delegation made on them, for its retry.
            let line = role == "user" && (!heldHandoffs.isEmpty || openLineDelegation != nil) ? said.trimmingCharacters(in: .whitespacesAndNewlines) : text
            let before = role == "user" ? handedOver.finish(at: now) : nil
            if !line.isEmpty {
                transcript.append(.init(role: role == "user" ? .user : .assistant, text: line, at: Date()))
                caption = String(line.suffix(120))
                trimTranscript()
            }
            if role == "user", goodbyeHeardAt == nil, endRequestedAt == nil,
               before.map({ VoiceSpokenCommands.tailEndsCall(said, after: $0, endPhrases: endPhrases) })
                ?? VoiceSpokenCommands.asksToEndCall(said, endPhrases: endPhrases) {
                goodbyeHeardAt = now
                note("bridgeGoodbyeHeard", [:])
            }
            if role == "user", openLineDelegated {
                openLineDelegated = false
                if !line.isEmpty {
                    handledLines = transcript.count
                    placeOpenLine()
                }
                openLineDelegation = nil
            } else if role == "user" {
                workClaim.heard(said, at: now, answering: relay?.canRun(WatchCallAnswer.tool) ?? false)
            }
            // Once a goodbye is heard, `delegated` starts nothing.
            if role == "user" { takeHeldHandoffs() }
            if role == "user", let early = admission.retry(for: text, at: now) {
                delegated(id: early.id, itemText: early.text)
            }
        case .delegation(let id, let text):
            delegated(id: id, itemText: text)
        case .error(let code, let message):
            note("bridgeEngineError", ["code": code as Any, "message": String(message.prefix(200))])
        case .sessionClosed(let reason):
            note("bridgeSessionClosed", ["reason": reason as Any])
        }
    }

    // MARK: Audio

    private func handleAudio(_ samples: [Int16]) {
        audioChunksDown += 1
        guard !samples.isEmpty, endRequestedAt == nil, phase != .needsTap else { return }
        let loud = samples.contains { abs(Int($0)) > Self.speechPeak }
        // Quiet before this chunk: with no chunks between stretches, a new
        // stretch's first loud chunk still shows the old one ended.
        let quietBefore = lastLoudAt.map { now - $0 } ?? .infinity
        if loud { lastLoudAt = now }
        let quietFor = lastLoudAt.map { now - $0 } ?? .infinity
        if suppressingTurn {
            // Dropped until this stretch of speech ends; the next is heard
            // (issue 1790).
            if quietBefore > Self.speechGap {
                suppressingTurn = false
            } else {
                if quietFor > Self.speechGap { suppressingTurn = false }
                return
            }
        }
        if modelSpeaking {
            audio.enqueue(samples, sampleRate: Self.playbackRate)
            if quietFor > Self.speechGap { modelSpeaking = false }
            return
        }
        guard loud else {
            leadInSamples.append(contentsOf: samples)
            let keep = Int(Self.playbackRate * Self.leadIn)
            if leadInSamples.count > keep { leadInSamples.removeFirst(leadInSamples.count - keep) }
            return
        }
        // A new stretch of speech.
        modelSpeaking = true
        speechStretches += 1
        if !audio.isPlaying {
            speechEndAtTurnStart = activity.lastVoicedAt
            heardAtTurnStart = heardAt
            heardAt = nil
            awaitingFirstAudio = true
        }
        audio.enqueue(leadInSamples + samples, sampleRate: Self.playbackRate)
        leadInSamples = []
        phase = .speaking
    }

    private func playbackStarted(at audibleAt: TimeInterval) {
        guard awaitingFirstAudio else { return }
        awaitingFirstAudio = false
        lastNewsPlayback = audibleAt
        stallsAtNewsPlayback = audio.playbackStalls
        var fields: [String: Any] = ["screen": "\(scenePhase)", "connection": connection]
        if let speechEnd = speechEndAtTurnStart, audibleAt > speechEnd, audibleAt - speechEnd < 30 {
            let reply = audibleAt - speechEnd
            replyTimes.append(reply)
            fields["replyMs"] = Int(reply * 1000)
        }
        if let heard = heardAtTurnStart, audibleAt > heard, audibleAt - heard < 30 {
            heardReplyTimes.append(audibleAt - heard)
            fields["heardToAudioMs"] = Int((audibleAt - heard) * 1000)
        }
        speechEndAtTurnStart = nil
        heardAtTurnStart = nil
        note("bridgeTurn", fields)
    }

    /// A stretch of speech whose audio stopped coming: only a quiet chunk
    /// ends one in handleAudio, so with no chunks at all it would read as
    /// speaking, with the microphone held, until GPT-Live spoke again.
    private func endSilentStretchIfDue(at: TimeInterval) {
        // Speech still playing keeps its stretch; a playback that stopped
        // moving is dropped by the audio's stall check first.
        guard modelSpeaking, !audio.isPlaying, let lastLoudAt, at - lastLoudAt >= Self.silentStretch else { return }
        modelSpeaking = false
        note("bridgeSpeechStopped", ["quietMs": Int((at - lastLoudAt) * 1000)])
        playbackDrained()
    }

    /// The user said an end phrase: once GPT-Live's goodbye has played
    /// (or none came), the call ends as if End was tapped.
    private func endAfterGoodbyeIfDue(at: TimeInterval) {
        guard let heard = goodbyeHeardAt, endRequestedAt == nil else { return }
        let quietSince = max(heard, lastLoudAt ?? 0, lastPlaybackEndedAt ?? 0)
        let quiet = !modelSpeaking && !audio.isPlaying && at - quietSince >= Self.goodbyeGrace
        guard quiet || at - heard >= Self.goodbyeTimeout else { return }
        end()
    }

    static let goodbyeGrace: TimeInterval = 1.5

    private func takeHeldHandoffs() {
        for item in heldHandoffs.take() { delegated(id: item.id, itemText: item.text, wholeTurn: true) }
    }

    /// The final of the line a handoff waits for never came.
    private func takeHeldHandoffsIfDue(at: TimeInterval) {
        guard live, heldHandoffs.isDue(at: at) else { return }
        if VoiceSpokenCommands.asksToEndCall(userLine, endPhrases: endPhrases) {
            goodbyeHeardAt = at
            note("bridgeGoodbyeHeard", [:])
        }
        takeHeldHandoffs()
    }
    static let goodbyeTimeout: TimeInterval = 10

    private func playbackDrained() {
        // WatchAudio also calls onDrained after dropping stalled buffers.
        if audio.playbackStalls != stallsAtNewsPlayback {
            interruptNews()
            lastNewsPlayback = nil
        }
        lastPlaybackEndedAt = now
        guard isActive, phase == .speaking, !modelSpeaking else { return }
        phase = .listening
        checkNewsSpoken()
        flushPending()
    }

    private func captured(_ samples: [Int16], at time: TimeInterval) {
        guard isActive, live, endRequestedAt == nil, goodbyeHeardAt == nil, !isMuted, phase != .needsTap, !isMicrophoneHeld else { return }
        activity.process(samples, sampleRate: Self.captureRate, endingAt: time)
        pendingSamples.append(contentsOf: samples)
        scheduleFlushIfNeeded()
    }

    private func scheduleFlushIfNeeded() {
        guard flushTimer == nil, !pendingSamples.isEmpty else { return }
        flushTimer = WatchVoiceMain.timer(every: Self.flushInterval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.flushTimer = nil
                self?.flushUplink()
            }
        }
    }

    private func cancelFlushTimer() {
        flushTimer?.invalidate()
        flushTimer = nil
    }

    /// Half duplex: GPT-Live's voice from the speaker must not read as the
    /// user. The host sends silence meanwhile.
    private var isMicrophoneHeld: Bool {
        if audio.isPlaying || modelSpeaking { return true }
        if let lastPlaybackEndedAt, now - lastPlaybackEndedAt < Self.echoTail { return true }
        return false
    }

    private func flushUplink() {
        guard live, endRequestedAt == nil, !pendingSamples.isEmpty else { return }
        let samples = pendingSamples
        pendingSamples = []
        guard sendsInFlight < Self.sendsInFlightLimit else {
            chunksDropped += 1
            return
        }
        chunksUp += 1
        sendsInFlight += 1
        let id = callID
        send(WatchAudioBridgeWire.pcm(samples), kind: .audio) { [weak self] ok in
            guard let self, self.callID == id else { return }
            self.sendsInFlight = max(0, self.sendsInFlight - 1)
            if !ok { self.sendFailures += 1 }
        }
    }

    private func send(_ plain: Data, kind: WatchAudioBridgeWire.Kind, done: ((Bool) -> Void)? = nil) {
        guard let socket, var stream else {
            done?(false)
            return
        }
        do {
            let message = try stream.seal(plain, kind: kind)
            self.stream = stream
            socket.send(message, done: done)
        } catch {
            note("bridgeSealFailed", ["error": "\(error)", "bytes": plain.count])
            done?(false)
        }
    }

    /// `counted: false` keeps a one-off burst (the GA briefing) out of
    /// the backlog check.
    private func sendEvent(_ message: [String: Any], counted: Bool = true) {
        guard let text = try? GPTLiveProtocol.encode(message) else { return }
        guard counted else {
            send(Data(text.utf8), kind: .event)
            return
        }
        eventsInFlight += 1
        let number = connection
        send(Data(text.utf8), kind: .event) { [weak self] _ in
            guard let self, self.connection == number else { return }
            self.eventsInFlight = max(0, self.eventsInFlight - 1)
        }
    }

    private func audioInterrupted(began: Bool) {
        guard isActive, endRequestedAt == nil else { return }
        note("bridgeAudioInterruption", ["began": began, "screen": "\(scenePhase)"])
        if began {
            interruptNews()
            pendingSamples = []
            cancelFlushTimer()
            activity.reset()
            audio.stopPlayback()
            modelSpeaking = false
            microphoneStopped = true
            // Still waiting for the iPhone's session: its reply, retries and
            // timeout all need .preparing. The tap prompt comes once live.
            if phase != .preparing { phase = .needsTap }
        } else if scenePhase == .active {
            restartAudio()
        }
    }

    /// The session activated again asynchronously first, as at the start;
    /// never with the synchronous call.
    private func restartAudio() {
        guard !restartingAudio, endRequestedAt == nil else { return }
        restartingAudio = true
        restartAttempts += 1
        let attempt = restartAttempts
        let id = callID
        let startedAt = now
        // An activation that never returns would swallow every later tap.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.reactivationTimeout) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.restartingAudio, self.restartAttempts == attempt else { return }
                self.restartingAudio = false
                self.note("bridgeAudioRestartHung", ["ms": Int((self.now - startedAt) * 1000)])
            }
        }
        Task { [weak self] in
            guard let self else { return }
            let activated = await self.activateAudioSession()
            // Given up on as hung, and maybe tapped again since: the newer
            // attempt carries on.
            guard self.restartAttempts == attempt, self.restartingAudio else { return }
            self.restartingAudio = false
            guard self.callID == id, self.isActive, self.endRequestedAt == nil else {
                if activated, !self.isActive {
                    try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
                }
                return
            }
            guard activated else {
                self.note("bridgeAudioRestartFailed", ["error": "activation failed"])
                return
            }
            self.lastActivationAt = self.now
            do {
                try self.audio.start(options: WatchAudio.Options(activatesSession: false), playbackRate: Self.playbackRate)
                self.microphoneStopped = false
                if self.live {
                    self.phase = .listening
                } else if self.phase == .needsTap {
                    self.phase = .reconnecting
                }
            } catch {
                self.note("bridgeAudioRestartFailed", ["error": error.localizedDescription])
            }
        }
    }

    /// Play and record with the default route policy, so the built-in
    /// speaker plays, or a headset connected to the Watch
    /// (setWatchCallCategory), activated asynchronously (option E).
    private func activateAudioSession() async -> Bool {
        let session = AVAudioSession.sharedInstance()
        let startedAt = now
        do {
            try session.setWatchCallCategory()
            let activated = try await session.activate(options: [])
            note("bridgeAudioSession", [
                "activated": activated,
                "ms": Int((now - startedAt) * 1000),
                "outputs": session.currentRoute.outputs.map { $0.portType.rawValue },
            ])
            return activated
        } catch {
            let error = error as NSError
            note("bridgeAudioSession", ["activated": false, "domain": error.domain, "code": error.code])
            return false
        }
    }

    // MARK: Delegations

    /// GPT-Live handed work to the app: a Hermes job through the grant, as
    /// the phone runs one; a web lookup when the user allows no jobs from
    /// the Watch.
    private func delegated(id: String, itemText: String, wholeTurn: Bool = false) {
        if !wholeTurn, !openLineDelegated, goodbyeHeardAt == nil, endRequestedAt == nil,
           heldHandoffs.hold(id: id, text: itemText, open: userLine, endPhrases: endPhrases, at: now) {
            return
        }
        // A lookup isn't the work the user asked for.
        if !LiveWorkClaim.isLookup(delegation: itemText) { workClaim.acted(at: now) }
        // Once a goodbye is heard the call is closing: no new work starts,
        // as on the phone.
        guard endRequestedAt == nil, goodbyeHeardAt == nil else { return }
        let continuation = admission.takeChat(itemText, at: now)
        guard continuation || admission.take(at: now, ga: started?.gptLiveDialect == .ga) else {
            if admission.waitForWords(id: id, text: itemText, at: now) {
                delegationConnection[id] = connection
                answer(id, LiveDelegationAdmission.waitingForInput, channel: .commentary)
                return
            }
            note("bridgeNoFreshInput", [:])
            delegationConnection[id] = connection
            answer(id, LiveDelegationAdmission.noNewInput, channel: .commentary)
            return
        }
        delegations += 1
        delegationConnection[id] = connection
        var lines = transcript.enumerated().map { index, turn in
            WatchBridgeDelegation.Line(role: turn.role, text: turn.text, handled: index < handledLines,
                                       kept: keptLines.contains(transcriptLinesDropped + index),
                                       heard: heardLines.contains(transcriptLinesDropped + index))
        }
        let open = userLine.trimmingCharacters(in: .whitespacesAndNewlines)
        if !open.isEmpty { lines.append(.init(role: .user, text: open, handled: false, heard: false)) }
        let firstLine = transcriptLinesDropped
        let settled = transcript.count
        delegationWords[id] = Set(lines.indices.prefix(transcript.count).filter { lines[$0].role == .user && !lines[$0].handled }.map { firstLine + $0 })
        openLineDelegation = open.isEmpty ? nil : id
        // Until a request with them goes, Hermes doesn't have them.
        keepWords(of: id)
        handledLines = transcript.count
        openLineDelegated = !open.isEmpty
        delegationUserLines[id] = userLinesDropped + lines.filter { $0.role == .user }.count
        let userWords = lines.filter { $0.role == .user && !$0.handled }.map(\.text).joined(separator: " ")
        guard continuation || !userWords.isEmpty else { return }
        if started?.gptLiveDialect == .ga, !userWords.isEmpty { handedOver.took(userWords, at: now) }
        let grounded = WatchBridgeDelegation.groundedItem(itemText, userWords: userWords)
        // The kept lines that fit go; the others wait for the next request.
        func composed(_ text: String) -> String {
            let composed = WatchBridgeDelegation.requestWithKept(itemText: text, lines: lines)
            delegationCarried[id] = Set(composed.kept.map { firstLine + $0 })
            // The line still open gets its place once it settles (placeOpenLine).
            delegationFresh[id] = Set(composed.fresh.filter { $0 < settled }.map { firstLine + $0 })
            return composed.request
        }
        let request = composed(grounded)
        let ownWords = WatchBridgeDelegation.requestWords(itemText: grounded, userWords: userWords)
        note("bridgeDelegation", [
            "hasText": !itemText.isEmpty,
            "requestChars": request.count,
            "jobs": relay?.hasJobs == true,
            "screen": "\(scenePhase)",
        ])
        // "End call:" (or the user's own words asking to end, when the
        // delegation carries none): the call ends once the goodbye has
        // played, as after a spoken end phrase, unless the user emptied
        // their end phrases to turn ending by voice off. Never a job for Hermes.
        if VoiceSpokenCommands.isEndCallMarker(ownWords) || VoiceSpokenCommands.asksToEndCall(ownWords, endPhrases: endPhrases) {
            if !endPhrases.isEmpty {
                goodbyeHeardAt = now
                note("bridgeEndCallDelegated", [:])
            }
            return
        }
        // "Hang", and nothing after it: the start of a hang-up is no request.
        guard !request.isEmpty, !VoiceSpokenCommands.startsAHangUp(userWords, endPhrases: endPhrases) else {
            answer(id, WatchBridgeDelegation.noRequest, channel: .speakable)
            return
        }
        guard let relay else {
            answer(id, WatchBridgeDelegation.notStarted("the Watch has no way to reach Hermes for this call."), channel: .speakable)
            return
        }
        // A fresh delegation ID isn't permission to duplicate uncertain
        // work. Check before interpreting model-supplied routing markers.
        if !continuation, starts.needsCheck(userWords) {
            // The same words as a start Hermes may have: sent already.
            wordsWent(of: id, withKept: false)
            if relay.canRun(WatchJobAnswer.listJobs), relay.callsLeft > Self.callsKeptForApprovals,
               let check = starts.retry(grant: relay.grantID, spoken: userWords) {
                startJob(for: id, request: check, relay: relay)
            } else {
                warnUnconfirmed(id, about: starts.asked(userWords))
            }
            return
        }
        // "Find chat: GPU setup" and "Read chat: 2": the user's earlier
        // chats, found and read on the host through the grant, as the phone
        // finds and reads them. Neither is work for Hermes.
        if let query = VoiceChatToolText.findChatMarker(in: ownWords) {
            // GPT-Live can leave the words out: the user's own then.
            let words = query.isEmpty ? userWords : query
            runChatTool(for: id, name: WatchToolAnswer.findChat, query: WatchBridgeDelegation.clipped(words, bytes: 300), relay: relay)
            return
        }
        if let number = VoiceChatToolText.readChatMarker(in: ownWords) {
            runChatTool(for: id, name: WatchToolAnswer.readChat, query: number, relay: relay)
            return
        }
        if VoiceChatToolText.openChatMarker(in: ownWords) != nil {
            answer(id, WatchToolAnswer.delegatedCantOpen, channel: .commentary)
            return
        }
        // "Answer: 2" for the call from Hermes this call answers: the host
        // passes it to Hermes (WatchCallAnswer). Never an approval: on the
        // Watch the user taps those.
        if relay.tools.contains(WatchCallAnswer.tool),
           let arguments = WatchCallAnswer.delegatedArguments(itemText, userWords: userWords, approves: false) {
            answerCall(for: id, arguments: arguments, relay: relay)
            return
        }
        // Any other answer marker answers nothing here, and is never new
        // work: a bare "Answer:" with nothing said yet, or one on a call
        // that can't answer Hermes.
        let marker = itemText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if marker.hasPrefix("answer:") {
            answer(id, relay.tools.contains(WatchCallAnswer.tool)
                ? WatchCallAnswer.missingArgument(name: "answer_question")["error"] ?? ""
                : "This call can't give Hermes the answer. Tell the user to answer in that chat in Conduit on their iPhone.",
                channel: .commentary)
            return
        }
        if ["approve:", "deny:"].contains(where: marker.hasPrefix) {
            answer(id, "Approvals aren't given by voice on the Watch. Tell the user to answer in that chat in Conduit on their iPhone.", channel: .commentary)
            return
        }
        // "Job 2: make it Alex" puts the user's words into job 2 while it
        // runs (#455). A number with no job is just new work.
        // Read where the phone reads it: the delegation's own text, else
        // the user's words GPT-Live left it in.
        // "Add to job 2: a quiet table" adds to job 2 without changing its
        // direction: the job is steered, not redirected.
        let addition = WatchBridgeDelegation.addToJobMarker(in: ownWords)
        if let marker = addition ?? WatchBridgeDelegation.jobMarker(in: ownWords) {
            if let jobID = jobNumbers[marker.number] {
                let adds = addition != nil || WatchBridgeDelegation.directedChange(userWords, number: marker.number, addition: true)
                guard WatchBridgeDelegation.directedChange(userWords, number: marker.number, addition: adds) else {
                    answer(id, WatchBridgeDelegation.changeNotSent, channel: .commentary)
                    return
                }
                let words = WatchBridgeDelegation.followUpWords(userWords: userWords, delegated: marker.rest)
                guard !words.isEmpty else {
                    answer(id, WatchBridgeDelegation.noRequest, channel: .speakable)
                    return
                }
                followUp(for: id, jobID: jobID, words: words, kind: adds ? "add" : nil, relay: relay)
                return
            }
            // A bare "Job 9:" asks for nothing, as on the phone: the user's
            // lines would only repeat the marker.
            let request = marker.rest.isEmpty ? "" : composed(marker.rest)
            guard !request.isEmpty else {
                answer(id, WatchBridgeDelegation.noRequest, channel: .speakable)
                return
            }
            startNewWork(for: id, request: request, userWords: userWords, ownWords: marker.rest, relay: relay)
            return
        }
        // "New job: check the weather": separate work, never the answer to
        // the question the call waits on, as on the phone.
        // GPT-Live often leaves a delegation's text, and so its "Answer:",
        // empty: on a call that answers Hermes, a delegation that marks
        // nothing else is the user's answer to the question it waits on, as
        // on the phone. Only once nothing takes a spoken answer (an
        // approval, which the user taps, or every question answered) is it
        // new work (WatchCallAnswer.unmarkedRoute, issue 3332).
        switch WatchCallAnswer.unmarkedRoute(ownWords: ownWords, userWords: userWords,
                                             granted: relay.tools.contains(WatchCallAnswer.tool),
                                             canRun: relay.canRun(WatchCallAnswer.tool)) {
        case .newJob(let rest):
            let request = rest.isEmpty ? "" : composed(rest)
            guard !request.isEmpty else {
                answer(id, WatchBridgeDelegation.noRequest, channel: .speakable)
                return
            }
            startNewWork(for: id, request: request, userWords: userWords, ownWords: rest, relay: relay)
        case .probe(let spoken):
            answerCall(for: id, arguments: ["answer": spoken], relay: relay) { [weak self] spent in
                // A goodbye or End while the host answered: no new work, as above.
                guard let self, self.endRequestedAt == nil, self.goodbyeHeardAt == nil else { return }
                // The probe's grant call (when it went) the job's budget never counted.
                self.startNewWork(for: id, request: request, userWords: userWords, ownWords: ownWords, relay: relay, spentOnProbe: spent)
            }
        case .newWork:
            startNewWork(for: id, request: request, userWords: userWords, ownWords: ownWords, relay: relay)
        }
    }

    /// Hermes doesn't have this delegation's words: the Watch answered it
    /// itself, or its request was refused. The next request brings them.
    private func keepWords(of id: String) {
        untakenDelegations.insert(id)
        keptLines.formUnion(delegationWords[id] ?? [])
        keptLines.formUnion(delegationCarried[id] ?? [])
        takenDelegations.remove(id)
        heardLines.subtract(delegationFresh[id] ?? [])
        heardLines.subtract(delegationWords[id] ?? [])
    }

    /// Hermes has them; a job's request took the kept lines along too.
    private func wordsWent(of id: String, withKept: Bool) {
        untakenDelegations.remove(id)
        keptLines.subtract(delegationWords[id] ?? [])
        guard withKept else { return }
        keptLines.subtract(delegationCarried[id] ?? [])
        takenDelegations.insert(id)
        heardLines.formUnion(delegationFresh[id] ?? [])
        heardLines.formUnion(delegationWords[id] ?? [])
    }

    /// The line a delegation was made on has settled as the newest.
    private func placeOpenLine() {
        guard let id = openLineDelegation else { return }
        let place = transcriptLinesDropped + transcript.count - 1
        delegationWords[id, default: []].insert(place)
        if untakenDelegations.contains(id) { keptLines.insert(place) }
        if takenDelegations.contains(id) { heardLines.insert(place) }
    }

    /// `spentOnProbe`: grant calls an `answer_call` probe the host took no
    /// answer from spent first, left out of the new job's budget.
    private func startNewWork(for id: String, request: String, userWords: String, ownWords: String, relay: WatchToolRelayClient, spentOnProbe: Int = 0) {
        let tool = relay.hasJobs ? WatchJobAnswer.startJob : WatchToolAnswer.webSearch
        guard relay.tools.contains(tool) else {
            answer(id, WatchBridgeDelegation.notStarted("jobs from the Watch are off in Conduit's Watch settings."), channel: .speakable)
            return
        }
        // The grant's half hour or its calls ran out. Renewing it wouldn't
        // keep the call: the audio bridge belongs to the grant.
        guard relay.canRun(tool) else {
            answer(id, WatchBridgeDelegation.notStarted(WatchBridgeDelegation.grantRanOut), channel: .speakable)
            return
        }
        if relay.hasJobs {
            // Too few calls left to follow a new job's news to its result.
            guard relay.callsLeft + spentOnProbe >= Self.callsForNewJob else {
                answer(id, WatchBridgeDelegation.notStarted(WatchBridgeDelegation.grantNearlyOut), channel: .speakable)
                return
            }
            guard starts.reserved < relay.maxJobs else {
                answer(id, WatchBridgeDelegation.notStarted("this call has used all \(relay.maxJobs) job slots, including any unconfirmed starts. They can raise it in Conduit's Watch settings."), channel: .speakable)
                return
            }
            let start = Self.startArguments(request, relay: relay)
            guard let arguments = start.arguments else {
                answer(id, WatchBridgeDelegation.notStarted(start.refusal), channel: .speakable)
                return
            }
            startJob(for: id, request: starts.begin(grant: relay.grantID, spoken: userWords, arguments: arguments), relay: relay)
        } else {
            lookUp(for: id, query: WatchBridgeDelegation.clipped(ownWords, bytes: 300), relay: relay)
        }
    }

    /// A delegation's start_job: "for Fam, …" runs on Fam where the host
    /// runs jobs on the user's other profiles, as the iPhone's jobs do.
    /// Nil, with why, for one of the user's profiles the host doesn't run
    /// this call's jobs on: a delegation has no way through the iPhone.
    static func startArguments(_ request: String, relay: WatchToolRelayClient) -> (arguments: [String: Any]?, refusal: String) {
        let task = WatchBridgeDelegation.removingQuickMarker(request)
        // Ordinary work goes to the chat the call's first such job made (#1250).
        let joinsCall = WatchJobAnswer.joinsCall(request, profile: nil)
        switch relay.jobRoute(instructions: task, spokenProfile: nil) {
        case nil:
            return (["instructions": task, "joins_call": joinsCall], "")
        case .relay(let instructions, nil):
            return (["instructions": instructions, "joins_call": joinsCall], "")
        case .relay(let instructions, let profile?):
            return (["instructions": instructions, "profile": profile], "")
        case .viaPhone(let label):
            return (nil, VoiceJobProfiles.viaPhoneReply(label))
        case .unknown(let name):
            // Only a spoken profile can be unknown; a delegation names none.
            return (nil, VoiceJobProfiles.unknownProfileReply(name))
        }
    }

    // Like a result, give a warning one quiet reminder unless matching
    // speech actually drained. Never repeat the start. Coalesce warnings;
    // the status under the timer is independent of model speech.
    private static let warningKey = "local:unconfirmed"
    /// The start the warning is about, when it's known.
    private var warnedStart: String?

    /// Returns the delegations whose warning hadn't gone out yet: with the
    /// warning gone, each still needs a reply.
    @discardableResult
    private func clearWarning() -> [String] {
        let key = Self.warningKey
        let unanswered = pendingSends.filter { $0.newsJobID == key }.compactMap(\.delegationID)
        pendingSends.removeAll { $0.newsJobID == key }
        unsaidNews[key] = nil
        matchedNews.remove(key)
        warnedStart = nil
        return unanswered
    }

    private func warnUnconfirmed(_ delegationID: String, about start: String?) {
        clearWarning()
        warnedStart = start
        let text = WatchBridgeDelegation.relay(WatchJobStarts.warning)
        unsaidNews[Self.warningKey] = UnsaidNews(title: "", status: "unknown", text: text)
        delegationsAnswered += 1
        pendingSends.append(Pending(text: text, channel: .speakable, delegationID: delegationID, newsJobID: Self.warningKey))
        flushPending()
    }

    private func startJob(for delegationID: String, request: WatchJobStarts.Request, relay: WatchToolRelayClient) {
        let id = callID
        let sentAt = now
        // A receipt check carries no words of its own.
        if !request.retry { wordsWent(of: delegationID, withKept: true) }
        Task { [weak self] in
            let outcome = await relay.start(request)
            guard let self, self.callID == id, self.isActive else { return }
            var fields: [String: Any] = ["outcome": outcome.logLabel, "ms": Int((self.now - sentAt) * 1000), "screen": "\(self.scenePhase)", "receiptCheck": request.retry]
            if case .unavailable(let reason, _, _) = outcome { fields["reason"] = reason }
            if self.starts.finish(request, outcome) {
                fields["status"] = "unconfirmed"
                self.followJobs()
                self.warnUnconfirmed(delegationID, about: request.rid)
            } else {
                // Asked again while this was still going, and the answer came
                // before the warning was said: that delegation hears the
                // answer instead (issue 5163). Aloud only when this one's
                // own reply isn't.
                var waiting: [String] = []
                switch self.starts.warned(about: self.warnedStart, answered: request) {
                case .stands: break
                case .answered: waiting = self.clearWarning().filter { $0 != delegationID }
                case .settled:
                    for id in self.clearWarning() where id != delegationID {
                        self.answer(id, WatchBridgeDelegation.relay(WatchJobStarts.settled), channel: .commentary)
                    }
                }
                switch outcome {
                case .answered(let body):
                    let result = WatchJobAnswer.result(body: body)
                    let status = result["status"] ?? "error"
                    fields["status"] = status
                    let accepted = WatchBridgeDelegation.relay("The original job was accepted. No second copy was sent.")
                    if status == "started" || status == "accepted" {
                        var number: Int?
                        if let jobID = result["job_id"] {
                            self.jobLog.started(jobID: jobID, title: result["title"] ?? "")
                            // News may have arrived before this receipt. Don't
                            // resurrect finished work or assign a second number.
                            if self.unsaidNews[jobID] == nil && self.saidNews[jobID] == nil {
                                if !request.retry { self.jobDelegations[jobID] = delegationID }
                                let next = self.jobNumbers.first { $0.value == jobID }?.key ?? (self.jobNumbers.count + 1)
                                self.jobNumbers[next] = jobID
                                number = next
                                if self.runningJobs[jobID] == nil {
                                    self.runningJobs[jobID] = (Self.jobTitle(result["title"]), "running")
                                }
                            }
                        }
                        if request.retry {
                            self.answer(delegationID, accepted, channel: .speakable)
                        } else {
                            self.answer(delegationID, WatchBridgeDelegation.working(title: result["title"] ?? "Hermes job", number: number), channel: .commentary)
                        }
                        for id in waiting { self.answer(id, accepted, channel: request.retry ? .commentary : .speakable) }
                        if number != nil { self.sendJobStatus() }
                        self.followJobs()
                    } else {
                        if !request.retry { self.keepWords(of: delegationID) }
                        let reason = result["message"] ?? result["error"] ?? "Hermes didn't take the job."
                        self.answer(delegationID, WatchBridgeDelegation.notStarted(reason), channel: .speakable)
                        for id in waiting { self.answer(id, WatchBridgeDelegation.notStarted(reason), channel: .commentary) }
                    }
                case .unavailable(let reason, let gone, let sent):
                    if !request.retry { self.keepWords(of: delegationID) }
                    let message = Self.grantRanOut(reason: reason, grantGone: gone, sent: sent)
                        ? WatchBridgeDelegation.grantRanOut : "Hermes couldn't be reached from the Watch."
                    self.answer(delegationID, WatchBridgeDelegation.notStarted(message), channel: .speakable)
                    for id in waiting { self.answer(id, WatchBridgeDelegation.notStarted(message), channel: .commentary) }
                case .timedOut: break // Always unconfirmed above.
                }
            }
            self.note("bridgeJobStart", fields)
        }
    }

    /// A correction to a job this call started, into the job on the host.
    private func followUp(for delegationID: String, jobID: String, words: String, kind: String? = nil, relay: WatchToolRelayClient) {
        followUps += 1
        guard relay.tools.contains(WatchJobAnswer.interruptJob) else {
            answer(delegationID, WatchBridgeDelegation.followUpsUnavailable, channel: .speakable)
            return
        }
        guard relay.canRun(WatchJobAnswer.interruptJob) else {
            answer(delegationID, WatchBridgeDelegation.relay("Hermes didn't get that (\(WatchBridgeDelegation.grantRanOutClause))"), channel: .speakable)
            return
        }
        guard let arguments = WatchJobAnswer.arguments(name: WatchJobAnswer.interruptJob, ["job_id": jobID, "message": words, "kind": kind ?? ""]) else {
            answer(delegationID, WatchBridgeDelegation.noRequest, channel: .speakable)
            return
        }
        let id = callID
        let sentAt = now
        Task { [weak self] in
            let outcome = await relay.run(name: WatchJobAnswer.interruptJob, arguments: arguments)
            guard let self, self.callID == id, self.isActive else { return }
            let result: WatchJobAnswer.FollowUp
            // One Hermes may have counts as sent, so it never goes twice.
            var mayHaveGone = false
            switch outcome {
            case .answered(let body): result = WatchJobAnswer.FollowUp(body: body)
            case .timedOut:
                mayHaveGone = true
                result = .failed("it took too long to answer")
            case .unavailable(let reason, let grantGone, let sent):
                let ranOut = Self.grantRanOut(reason: reason, grantGone: grantGone, sent: sent)
                mayHaveGone = sent && !ranOut
                result = .failed(ranOut
                    ? WatchBridgeDelegation.grantRanOutClause
                    : sent ? "Hermes didn't confirm it got the words" : "Hermes couldn't be reached from the Watch")
            }
            switch result {
            case .interrupted, .queued, .unconfirmed: mayHaveGone = true
            case .finished, .failed, .unknownJob: break
            }
            if mayHaveGone { self.wordsWent(of: delegationID, withKept: false) }
            let reply = WatchBridgeDelegation.followUpReply(result)
            self.note("bridgeFollowUp", ["outcome": outcome.logLabel, "result": Self.label(result), "ms": Int((self.now - sentAt) * 1000)])
            self.answer(delegationID, reply.text, channel: reply.speakable ? .speakable : .commentary)
        }
    }

    /// The outcome's name for the log: never the words or the title.
    private static func label(_ outcome: WatchJobAnswer.FollowUp) -> String {
        switch outcome {
        case .interrupted: return "interrupted"
        case .queued: return "queued"
        case .finished: return "finished"
        case .failed: return "failed"
        case .unconfirmed: return "unconfirmed"
        case .unknownJob: return "unknownJob"
        }
    }

    /// The user's answer to what the call from Hermes waits on, through the
    /// grant to the host; its reply (and a batch's next question) goes
    /// back on the delegation. The log carries the outcome, never the answer.
    /// `otherwise`: a delegation that marked no answer goes on as work
    /// when the host took no answer from it, or the probe never left the
    /// Watch, with the grant calls it spent (WatchCallAnswer.probeResult).
    private func answerCall(for delegationID: String, arguments: [String: Any], relay: WatchToolRelayClient,
                            otherwise: ((Int) -> Void)? = nil) {
        guard relay.canRun(WatchCallAnswer.tool) else {
            let ranOut: String = WatchBridgeDelegation.grantRanOut
            answer(delegationID, "The answer didn't reach Hermes: " + ranOut + " Tell the user to answer in Conduit on their iPhone.", channel: .commentary)
            return
        }
        let id = callID
        let sentAt = now
        Task { [weak self] in
            let outcome = await relay.run(name: WatchCallAnswer.tool, arguments: arguments)
            guard let self, self.callID == id, self.isActive else { return }
            let text: String
            if let otherwise, case .newWork(let spent) = WatchCallAnswer.probeResult(outcome) {
                self.note("bridgeCallAnswer", ["outcome": spent > 0 ? "notAnswer" : "notSent", "ms": Int((self.now - sentAt) * 1000)])
                otherwise(spent)
                return
            }
            switch outcome {
            case .answered(let body):
                // Unconfirmed, Hermes may have it: it counts as sent.
                if let status = body["status"] as? String, ["answered", "unconfirmed"].contains(status) {
                    self.wordsWent(of: delegationID, withKept: false)
                }
                text = WatchCallAnswer.delegatedReply(body: body)
            case .timedOut:
                // Hermes may have it: it counts as sent.
                self.wordsWent(of: delegationID, withKept: false)
                text = WatchCallAnswer.timedOutReply
            case .unavailable(let reason, let gone, let sent):
                if sent, !Self.grantRanOut(reason: reason, grantGone: gone, sent: sent) { self.wordsWent(of: delegationID, withKept: false) }
                text = WatchCallAnswer.unavailableReply
            }
            self.note("bridgeCallAnswer", ["outcome": outcome.logLabel, "ms": Int((self.now - sentAt) * 1000)])
            self.answer(delegationID, text, channel: .commentary)
        }
    }

    /// A chat search or read through the grant, answered on the delegation
    /// as quiet context, as the phone answers it.
    private func runChatTool(for delegationID: String, name: String, query: String, relay: WatchToolRelayClient) {
        let failed: (String) -> String = { reason in
            name == WatchToolAnswer.findChat ? VoiceChatToolText.delegatedSearchFailed(reason) : VoiceChatToolText.delegatedReadFailed(reason)
        }
        guard !query.isEmpty else {
            answer(delegationID, failed(name == WatchToolAnswer.findChat ? "it had no words to search for." : "it had no chat number."), channel: .commentary)
            return
        }
        guard relay.tools.contains(name) else {
            answer(delegationID, failed("the Hermes host's Conduit plugin needs an update (0.18) for chats on the Watch."), channel: .commentary)
            return
        }
        guard relay.canRun(name) else {
            answer(delegationID, failed(WatchBridgeDelegation.grantRanOut), channel: .commentary)
            return
        }
        let id = callID
        let sentAt = now
        let turn = admission.generation
        let source = connection
        Task { [weak self] in
            let outcome = await relay.run(name: name, query: query)
            guard let self, self.callID == id, self.isActive else { return }
            let text: String
            switch outcome {
            case .answered(let body):
                if name == WatchToolAnswer.findChat, self.connection == source, body["ok"] as? Bool == true {
                    self.admission.foundChats(WatchToolAnswer.chatMatches(body).count, for: turn, at: self.now)
                }
                text = WatchToolAnswer.delegatedChatReply(name: name, body: body)
            case .timedOut:
                text = failed("that took too long.")
            case .unavailable(let reason, let grantGone, let sent):
                if Self.grantRanOut(reason: reason, grantGone: grantGone, sent: sent) {
                    text = failed(WatchBridgeDelegation.grantRanOut)
                } else {
                    text = failed(sent ? "Hermes didn't answer." : "Hermes couldn't be reached from the Watch.")
                }
            }
            self.note("bridgeChat", ["tool": name, "outcome": outcome.logLabel, "ms": Int((self.now - sentAt) * 1000)])
            self.answer(delegationID, text, channel: .commentary)
        }
    }

    private func lookUp(for delegationID: String, query: String, relay: WatchToolRelayClient) {
        let id = callID
        let sentAt = now
        lookupsInstead += 1
        Task { [weak self] in
            let outcome = await relay.run(name: WatchToolAnswer.webSearch, query: query)
            guard let self, self.callID == id, self.isActive else { return }
            let text: String
            switch outcome {
            case .answered(let body):
                let result = WatchToolAnswer.result(name: WatchToolAnswer.webSearch, body: body)
                text = WatchToolAnswer.fallbackText(for: result) ?? WatchBridgeDelegation.relay("The lookup found nothing.")
            case .timedOut:
                text = WatchBridgeDelegation.relay("The lookup took too long.")
            case .unavailable(let reason, let grantGone, let sent):
                if Self.grantRanOut(reason: reason, grantGone: grantGone, sent: sent) {
                    text = WatchBridgeDelegation.notStarted(WatchBridgeDelegation.grantRanOut)
                } else if sent {
                    text = WatchBridgeDelegation.relay("The lookup got no answer from Hermes.")
                } else {
                    text = WatchBridgeDelegation.relay("Hermes couldn't be reached from the Watch for the lookup.")
                }
            }
            self.note("bridgeLookup", ["outcome": outcome.logLabel, "ms": Int((self.now - sentAt) * 1000)])
            self.answer(delegationID, text, channel: .speakable)
        }
    }

    /// Quiet notes go at once; anything GPT-Live should say waits for a
    /// quiet moment, as on the phone.
    private func answer(_ delegationID: String?, _ text: String, channel: GPTLiveProtocol.Channel) {
        guard !text.isEmpty else { return }
        if delegationID != nil, channel == .speakable { delegationsAnswered += 1 }
        pendingSends.append(Pending(text: text, channel: channel, delegationID: delegationID))
        flushPending()
    }

    private func flushPending() {
        guard live, endRequestedAt == nil, !pendingSends.isEmpty else { return }
        var quiet = isQuiet && !unsaidNews.values.contains { news in
            news.sentAt.map { now - $0 < Self.newsSpeechGrace } ?? false
        }
        var kept: [Pending] = []
        var backlogged = false
        for item in pendingSends {
            // A socket that stopped taking text is given up, as the phone's
            // writer does: the replies not yet sent stay pending for the
            // rejoined session rather than piling up behind it. Checked per
            // reply: its chunks go out together, never half of it.
            if backlogged || eventsInFlight >= Self.eventsInFlightLimit {
                backlogged = true
                kept.append(item)
                continue
            }
            guard item.channel == .commentary || quiet else {
                kept.append(item)
                continue
            }
            // A rejoined session doesn't know the old one's delegations.
            let delegationID = item.delegationID.flatMap { delegationConnection[$0] == connection ? $0 : nil }
            if let jobID = item.newsJobID {
                guard unsaidNews[jobID]?.text == item.text else { continue }
                matchedNews.remove(jobID)
                unsaidNews[jobID]?.sentAt = now
                newsInterrupted = false
                quiet = false
            }
            var text = item.text
            // The model's next reply is about this, which can say work is done.
            if item.channel == .speakable, item.text != LiveWorkClaim.delegationNote { workClaim.told(at: now) }
            if item.channel == .speakable, let asked = item.delegationID {
                if userSpokeAfter(asked) { text = WatchBridgeDelegation.resultAfterUserNote + text }
                // Only its first result waited on the user, as on the phone.
                delegationUserLines[asked] = nil
            }
            let dialect = started?.gptLiveDialect ?? .frameless
            for message in GPTLiveProtocol.contextAppendMessages(text, channel: item.channel, delegationID: delegationID, dialect: dialect) {
                sendEvent(message)
            }
        }
        // Never kept as text: by the next connection the work may have been
        // delegated.
        if kept.contains(where: { $0.text == LiveWorkClaim.delegationNote }) {
            kept.removeAll { $0.text == LiveWorkClaim.delegationNote }
            workClaim.notSent(at: now)
        }
        pendingSends = kept
        if backlogged {
            eventsBackloggedTrips += 1
            note("bridgeEventsBacklogged", ["eventsInFlight": eventsInFlight, "trips": eventsBackloggedTrips, "kept": kept.count])
            connectionLost(code: nil, opened: true)
        }
    }

    private func interruptNews() {
        newsInterrupted = true
        matchedNews.removeAll()
    }

    /// A matching transcript is provisional until playback drains. A tap or
    /// audio interruption before then leaves the result outstanding.
    private func checkNewsSpoken() {
        guard live, endRequestedAt == nil, !unsaidNews.isEmpty, !modelSpeaking, !audio.isPlaying else { return }
        for jobID in matchedNews {
            guard let news = unsaidNews[jobID], let sent = news.sentAt,
                  let playback = lastNewsPlayback, playback >= sent, audio.playbackStalls == stallsAtNewsPlayback else { continue }
            matchedNews.remove(jobID)
            note("bridgeResultMatchedAfterPlayback", [:])
            saidNews[jobID] = news.text
            unsaidNews[jobID] = nil
            pendingSends.removeAll { $0.newsJobID == jobID }
            sendJobStatus()
        }
        guard isQuiet else { return }
        for (jobID, news) in unsaidNews {
            guard !news.resent, let sent = news.sentAt, now - sent >= Self.newsSpeechGrace else { continue }
            note("bridgeResultReminderQueued", [:])
            unsaidNews[jobID]?.resent = true
            pendingSends.append(Pending(text: news.text, channel: .speakable, delegationID: nil, newsJobID: jobID))
        }
    }

    /// The user said more after asking for this, as the phone checks:
    /// what they said since comes first (#379). A delegation made before
    /// any words of theirs has no line to count from.
    private func userSpokeAfter(_ delegationID: String) -> Bool {
        guard let known = delegationUserLines[delegationID], known > 0 else { return false }
        return userLinesDropped + transcript.filter { $0.role == .user }.count > known
    }

    /// Keeps the settled lines to what the saved call can hold (#1008):
    /// the oldest go once a turn settles. A delegation takes its context
    /// from the newest lines (WatchBridgeDelegation.request), and the
    /// user's line still being heard is kept apart.
    private func trimTranscript() {
        let dropped = WatchVoiceWire.DirectTranscript.overflow(transcript)
        guard dropped > 0 else { return }
        userLinesDropped += transcript.prefix(dropped).filter { $0.role == .user }.count
        transcript.removeFirst(dropped)
        handledLines = max(0, handledLines - dropped)
        transcriptLinesDropped += dropped
        keptLines = keptLines.filter { $0 >= transcriptLinesDropped }
        heardLines = heardLines.filter { $0 >= transcriptLinesDropped }
    }

    private var isQuiet: Bool {
        guard !modelSpeaking, !audio.isPlaying, !microphoneStopped, userLine.isEmpty else { return false }
        if !assistantLine.isEmpty, let lastModelWordsAt, now - lastModelWordsAt < Self.newsSpeechGrace { return false }
        if let lastUserWords, now - lastUserWords < Self.userQuietInterval { return false }
        if let lastModelTurnEndedAt, now - lastModelTurnEndedAt < Self.modelQuietInterval { return false }
        if let voiced = activity.lastVoicedAt, now - voiced < Self.userQuietInterval { return false }
        if let ended = lastPlaybackEndedAt, now - ended < Self.modelQuietInterval { return false }
        return true
    }

    // MARK: Jobs

    private func followJobs() {
        followingJobs = true
        nextNewsAt = now
    }

    /// While jobs started through the relay may run, asks Hermes for their
    /// news, wrist up or down: one ask at a time.
    private func fetchJobNewsIfDue() {
        guard followingJobs, !newsInFlight, endRequestedAt == nil, now >= nextNewsAt, let relay else { return }
        // Job news stops before it spends the calls an approval on screen
        // needs; job results still come as notifications.
        guard !relay.isGone, !relay.expires(within: WatchToolRelayClient.expiryMargin),
              relay.callsLeft > Self.callsKeptForApprovals else {
            stopFollowingJobs(relay.isGone ? "grantGone" : "callsOrTimeLow")
            return
        }
        newsInFlight = true
        let id = callID
        Task { [weak self] in
            let outcome = await relay.run(name: WatchJobAnswer.jobNews, arguments: ["wait_s": Self.jobNewsWait])
            guard let self, self.callID == id, self.isActive else { return }
            self.newsInFlight = false
            // News stopped while this was out: its cards can't be answered.
            guard self.followingJobs else { return }
            switch outcome {
            case .answered(let body):
                guard let news = WatchJobAnswer.news(from: body, grantID: relay.grantID) else {
                    self.nextNewsAt = self.now + self.newsPause(Self.jobNewsPause, relay: relay)
                    return
                }
                self.jobNews(news)
                // More waiting comes at once; a quiet poll waits its turn.
                self.nextNewsAt = self.now + (news.items.isEmpty && !news.more ? self.newsPause(Self.jobNewsPause, relay: relay) : Self.jobNewsRetry)
            case .timedOut:
                self.nextNewsAt = self.now + self.newsPause(Self.jobNewsRetry, relay: relay)
            case .unavailable(let reason, let grantGone, _):
                self.note("bridgeJobNewsFailed", ["reason": reason, "grantGone": grantGone])
                if grantGone { self.stopFollowingJobs("grantGone") }
                self.nextNewsAt = self.now + self.newsPause(Self.jobNewsPause, relay: relay)
            }
        }
    }

    static func jobTitle(_ title: String?) -> String {
        guard let title, !title.isEmpty else { return "Hermes job" }
        return title
    }

    /// The phone's job status context: GPT-Live answers "how's my job
    /// going?" from it instead of delegating or guessing.
    private func sendJobStatus() {
        // A settled job is named until its outcome is said, as the iPhone
        // lists it (#1210).
        let jobs = jobNumbers.sorted { $0.key < $1.key }.compactMap { entry in
            runningJobs[entry.value].map { (number: entry.key, title: $0.title, status: $0.status) }
                ?? unsaidNews[entry.value].map { (number: entry.key, title: $0.title, status: $0.status) }
        }
        answer(nil, WatchBridgeDelegation.statusContext(jobs), channel: .commentary)
    }

    /// Job news ends for this call; the jobs' results still come as
    /// notifications, so their count is no longer known.
    private func stopFollowingJobs(_ reason: String) {
        guard followingJobs else { return }
        followingJobs = false
        relayJobsRunning = 0
        note("bridgeJobNewsStopped", ["reason": reason, "callsLeft": relay?.callsLeft as Any])
    }

    /// At least `base`, and spread so the grant's calls last as long as the
    /// grant does (its end ends the call): a job keeps getting news to
    /// the end of the call, later when calls run low.
    private func newsPause(_ base: TimeInterval, relay: WatchToolRelayClient) -> TimeInterval {
        let spare = relay.callsLeft - Self.callsKeptForApprovals
        guard let expiresAt = relay.expiresAt, spare > 0 else { return base }
        return max(base, expiresAt.timeIntervalSinceNow / Double(spare))
    }

    private func jobNews(_ news: WatchJobAnswer.News) {
        relayJobsRunning = news.running
        jobNewsItems += news.items.count
        let open = Set(news.openApprovals.map { WatchJobAnswer.openKey(jobID: $0.jobID, requestID: $0.requestID, fingerprint: $0.fingerprint) })
        approvals.removeAll { !open.contains(WatchJobAnswer.openKey(jobID: $0.jobID, requestID: $0.requestID, fingerprint: $0.fingerprint)) }
        var shown = 0
        var statusChanged = false
        for item in news.items {
            jobLog.heard(jobID: item.jobID, title: item.title, sessionID: item.sessionID)
            if ["finished", "failed", "cancelled"].contains(item.status) {
                statusChanged = runningJobs.removeValue(forKey: item.jobID) != nil || statusChanged
            } else if let known = runningJobs[item.jobID] {
                if known.status != item.status {
                    runningJobs[item.jobID] = (known.title, item.status)
                    statusChanged = true
                }
            } else {
                // A start whose answer was lost: numbered and counted from
                // its first news, so GPT-Live hears of it.
                if !jobNumbers.values.contains(item.jobID) { jobNumbers[jobNumbers.count + 1] = item.jobID }
                runningJobs[item.jobID] = (Self.jobTitle(item.title), item.status)
                statusChanged = true
            }
            // A new request replaces the job's last one; news without one
            // leaves the card to the open-requests list above.
            if let approval = item.approval {
                approvals.removeAll { $0.jobID == item.jobID }
                approvals.append(approval)
                approvalsShown += 1
                shown += 1
            }
            // GPT-Live can't answer an approval here: the user taps it.
            guard let text = WatchJobAnswer.notice(for: item, voiceApprovals: false) else { continue }
            let settled = ["finished", "failed", "cancelled"].contains(item.status)
            // The same outcome reported again is already on its way, and
            // may have had its one resend (#1210).
            if settled, unsaidNews[item.jobID]?.text == text || saidNews[item.jobID] == text { continue }
            if settled { matchedNews.remove(item.jobID) }
            if settled {
                // Newer news keeps the job's one resend spent.
                let resent = unsaidNews[item.jobID]?.resent ?? false
                note("bridgeResultReceived", [:])
                unsaidNews[item.jobID] = UnsaidNews(title: Self.jobTitle(item.title), status: item.status, text: text, resent: resent)
                statusChanged = true
            }
            let delegationID = settled ? jobDelegations.removeValue(forKey: item.jobID) : nil
            pendingSends.append(Pending(text: text, channel: .speakable, delegationID: delegationID, newsJobID: settled ? item.jobID : nil))
        }
        pendingApproval = approvals.first
        if statusChanged { sendJobStatus() }
        if shown > 0 { WKInterfaceDevice.current().play(.notification) }
        if !news.items.isEmpty {
            note("bridgeJobNews", [
                "statuses": news.items.map(\.status),
                "resultChars": news.items.map { $0.result?.count ?? 0 },
                "running": news.running,
                "approvalsOnScreen": approvals.count,
                "screen": "\(scenePhase)",
            ])
        }
        if news.running == 0, !news.more, approvals.isEmpty { followingJobs = false }
        flushPending()
    }

    // MARK: Lifecycle

    private func tick() {
        guard isActive else { return }
        let at = now
        if let last = lastTickAt, at - last > 1.5 {
            let missed = Int((at - last - 1) * 1000)
            watchSuspendedMs += missed
            watchGaps += 1
            if watchGaps <= 20 { note("bridgeWatchGap", ["ms": missed, "screen": "\(scenePhase)"]) }
        }
        lastTickAt = at
        // A reconnect moved the phase on while the microphone stayed
        // stopped: the tap that brings it back has to show again.
        if microphoneStopped, endRequestedAt == nil, phase == .listening || phase == .speaking {
            phase = .needsTap
        }
        if phase == .preparing, at - callStartedAt >= Self.sessionWait + 15 {
            finish(String(localized: "Conduit on your iPhone didn't answer."))
            return
        }
        if !live, let sent = startSentAt, at - sent > Self.startedWait {
            note("bridgeStartTimedOut", ["connection": connection])
            startSentAt = nil
            connectionLost(code: nil, opened: true)
            return
        }
        if let endAt = endRequestedAt, at - endAt > Self.endTimeout {
            finish(nil)
            return
        }
        endQuietTurnIfDue(at: at)
        takeHeldHandoffsIfDue(at: at)
        endAfterGoodbyeIfDue(at: at)
        reactivateIfDue()
        audio.checkPlayback()
        endSilentStretchIfDue(at: at)
        pingIfDue()
        if endStalledConnection() { return }
        fetchJobNewsIfDue()
        checkNewsSpoken()
        if pendingSends.isEmpty, live, endRequestedAt == nil, goodbyeHeardAt == nil, isQuiet, workClaim.take(at: at) {
            note("bridgeWorkClaim", [:])
            answer(nil, LiveWorkClaim.delegationNote, channel: .speakable)
        }
        flushPending()
        timelineIfDue()
    }

    /// Microphone sends that stopped completing are a lost connection, as
    /// in the other live modes (LiveVoiceSocketWriter): the pings take up
    /// to a minute to say so (issue 5207).
    private func endStalledConnection() -> Bool {
        guard live, sendStall.check(done: chunksUp - sendsInFlight, waiting: sendsInFlight >= Self.sendsInFlightLimit) else { return false }
        note("bridgeSendsStalled", ["sendsInFlight": sendsInFlight, "chunksDropped": chunksDropped])
        sendStall = LiveSendStall()
        connectionLost(code: nil, opened: true)
        return true
    }

    /// The FB24377808 workaround: the session activated again before
    /// watchOS would revoke the network, 35 to 39 s after an activation.
    private func reactivateIfDue() {
        if let started = reactivationStartedAt, now - started > Self.reactivationTimeout {
            reactivationStartedAt = nil
            reactivationFailures += 1
            note("bridgeReactivateHung", ["ms": Int((now - started) * 1000)])
        }
        guard reactivationStartedAt == nil, !restartingAudio, let last = lastActivationAt, now - last >= Self.reactivateEvery else { return }
        let id = callID
        let startedAt = now
        reactivationStartedAt = startedAt
        let session = AVAudioSession.sharedInstance()
        Task { [weak self] in
            var activated = false
            do {
                activated = try await session.activate(options: [])
            } catch {}
            guard let self else { return }
            guard self.callID == id, self.isActive else {
                if !self.isActive { try? session.setActive(false, options: [.notifyOthersOnDeactivation]) }
                return
            }
            guard self.reactivationStartedAt == startedAt else {
                if activated { self.lastActivationAt = self.now }
                return
            }
            self.reactivationStartedAt = nil
            self.lastActivationAt = self.now
            self.reactivations += 1
            self.reactivationTimes.append(self.now - startedAt)
            if !activated {
                self.reactivationFailures += 1
                self.note("bridgeReactivateFailed", ["ms": Int((self.now - startedAt) * 1000), "screen": "\(self.scenePhase)"])
            }
        }
    }

    private func pingIfDue() {
        guard let socket, now - lastPingAt >= Self.pingInterval else { return }
        lastPingAt = now
        // Unanswered for a whole interval counts as failed: a socket that
        // died without closing (after a suspension) never fails its receive.
        if pingOutstanding {
            missedPing()
            guard self.socket === socket else { return }
        }
        pingOutstanding = true
        socket.ping { [weak self, weak socket] ok in
            guard let self, let socket, self.socket === socket else { return }
            self.pingOutstanding = false
            if ok {
                self.pingMisses = 0
            } else {
                self.missedPing()
            }
        }
    }

    private func missedPing() {
        pingFailures += 1
        pingMisses += 1
        // One miss can be a late pong after a suspension; two in a row is a
        // dead socket. Before the start, the start's own timeout covers it.
        guard pingMisses >= Self.pingMissLimit, live else { return }
        note("bridgeSocketSilent", ["misses": pingMisses, "connection": connection])
        connectionLost(code: nil, opened: true)
    }

    private func timelineIfDue() {
        let at = now
        guard at - (lastTimelineAt ?? callStartedAt) >= Self.timelineInterval else { return }
        lastTimelineAt = at
        note("bridgeTimeline", [
            "sinceStartS": Int(at - callStartedAt),
            "phase": "\(phase)",
            // Why the phase is speaking: speech still arriving, or audio
            // still queued.
            "modelSpeaking": modelSpeaking,
            "playing": audio.isPlaying,
            "live": live,
            "screen": "\(scenePhase)",
            "kbUp": (bytesUpBefore + (socket?.bytesUp ?? 0)) / 1024,
            "kbDown": (bytesDownBefore + (socket?.bytesDown ?? 0)) / 1024,
            "chunksUp": chunksUp,
            "audioChunksDown": audioChunksDown,
            "sendFailures": sendFailures,
            "engine": audio.isEngineRunning,
            "outputs": AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portType.rawValue },
        ])
    }

    private func reset() {
        answer = nil
        handoff?.cancel()
        handoff = nil
        linkGaveUp = false
        callID = UInt32.random(in: 1...UInt32.max)
        callUUID = UUID()
        callStartedDate = Date()
        callStartedAt = now
        playbackStallsAtStart = audio.playbackStalls
        closeSocket()
        stream = nil
        relay = nil
        caption = nil
        isMuted = false
        relayJobsRunning = 0
        pendingApproval = nil
        sessionRequests = 0
        sessionAt = nil
        bridgeURL = nil
        grantID = nil
        grantRoot = nil
        watchKey = nil
        briefing = nil
        memoryTicket = nil
        greeting = nil
        openingTurn = nil
        ring = nil
        voice = nil
        grantedBilling = nil
        billing = nil
        connection = 0
        streamsOpened = 0
        live = false
        started = nil
        connectStartedAt = nil
        socketOpenedAt = nil
        startSentAt = nil
        firstStartedAt = nil
        hostOfflineTries = 0
        rejoins = 0
        rejoinStartedAt = nil
        rejoinTimes = []
        drops = 0
        lastPingAt = 0
        pingFailures = 0
        openFailures = 0
        noNetwork = WatchNoNetwork()
        hostError = nil
        bytesUpBefore = 0
        bytesDownBefore = 0
        audioSessionActivated = nil
        lastActivationAt = nil
        reactivationStartedAt = nil
        reactivations = 0
        reactivationFailures = 0
        reactivationTimes = []
        restartingAudio = false
        microphoneStopped = false
        pendingSamples = []
        cancelFlushTimer()
        sendsInFlight = 0
        eventsInFlight = 0
        eventsBackloggedTrips = 0
        chunksUp = 0
        chunksDropped = 0
        sendFailures = 0
        activity = WatchVoiceActivity()
        lastPlaybackEndedAt = nil
        modelSpeaking = false
        suppressingTurn = false
        lastLoudAt = nil
        leadInSamples = []
        audioChunksDown = 0
        speechStretches = 0
        speechEndAtTurnStart = nil
        heardAtTurnStart = nil
        awaitingFirstAudio = false
        replyTimes = []
        heardReplyTimes = []
        unopened = 0
        events = [:]
        transcript = []
        handledLines = 0
        transcriptLinesDropped = 0
        userLinesDropped = 0
        userLine = ""
        openLineDelegated = false
        assistantLine = ""
        turns = GPTLiveProtocol.TurnAssembler()
        turnGrewAt = nil
        heardAt = nil
        lastModelTurnEndedAt = nil
        endRequestedAt = nil
        endPhrases = []
        goodbyeHeardAt = nil
        heldHandoffs = LiveHeldHandoffs()
        handedOver = LiveHandedOverWords()
        pendingSends = []
        workClaim = LiveWorkClaim()
        unsaidNews = [:]
        saidNews = [:]
        matchedNews.removeAll()
        newsInterrupted = false
        lastModelWordsAt = nil
        lastNewsPlayback = nil
        lastUserWords = nil
        admission = LiveDelegationAdmission()
        delegationConnection = [:]
        delegationUserLines = [:]
        keptLines = []
        heardLines = []
        delegationFresh = [:]
        takenDelegations = []
        delegationWords = [:]
        delegationCarried = [:]
        untakenDelegations = []
        openLineDelegation = nil
        jobDelegations = [:]
        runningJobs = [:]
        jobNumbers = [:]
        delegations = 0
        delegationsAnswered = 0
        followUps = 0
        starts = WatchJobStarts()
        jobLog.reset()
        lookupsInstead = 0
        followingJobs = false
        newsInFlight = false
        nextNewsAt = 0
        jobNewsItems = 0
        approvals = []
        approvalsShown = 0
        approvalsAnswered = 0
        lastTickAt = nil
        watchSuspendedMs = 0
        watchGaps = 0
        screenOffSince = scenePhase == .active ? nil : now
        screenOffSeconds = 0
        lastTimelineAt = nil
        batteryAtStart = -1
    }

    private func finish(_ reason: String?) {
        guard isActive else { return }
        link.endMemory(callID)
        timers.forEach { $0.invalidate() }
        timers = []
        cancelFlushTimer()
        handoff?.cancel()
        handoff = nil
        closeSocket()
        stream = nil
        live = false
        // Ends the grant on the relay and so on Hermes, which ends the
        // bridge; the iPhone revokes it too once the call's end reaches it.
        // Jobs still running keep running in Hermes, and their results
        // come as notifications.
        relay?.close()
        relay = nil
        approvals = []
        pendingApproval = nil
        audio.stop(deactivating: false)
        if audioSessionActivated == true {
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        }
        if let since = screenOffSince { screenOffSeconds += now - since }
        phase = .ended(reason)
        let saved = WatchVoiceWire.DirectTranscript.capped(transcript.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        let queued = link.queue(.directEnd(callID: callID, transcript: .init(
            callUUID: callUUID.uuidString,
            startedAt: callStartedDate,
            endedAt: Date(),
            turns: saved,
            engine: Self.engine,
            jobs: jobLog.jobs.isEmpty ? nil : jobLog.jobs
        )))
        let battery = WKInterfaceDevice.current().batteryLevel
        WKInterfaceDevice.current().isBatteryMonitoringEnabled = false
        WatchCallLog.shared.report("bridgeCallSummary", [
            "callID": Int64(callID),
            "engine": Self.engine,
            "reason": reason as Any,
            "durationS": Int(now - callStartedAt),
            "sessionMs": sessionAt.map { Int(($0 - callStartedAt) * 1000) } as Any,
            "firstStartedMs": firstStartedAt.map { Int(($0 - callStartedAt) * 1000) } as Any,
            "sessionRequests": sessionRequests,
            "playbackStalls": audio.playbackStalls - playbackStallsAtStart,
            "streamsOpened": streamsOpened,
            "openFailures": openFailures,
            "offlineRefusals": noNetwork.refusals,
            "drops": drops,
            "rejoins": rejoins,
            "rejoinMaxMs": WatchVoiceStats.milliseconds(rejoinTimes.max()) as Any,
            "turns": speechStretches,
            "replies": replyTimes.count,
            "replyP50Ms": WatchVoiceStats.milliseconds(WatchVoiceStats.percentile(replyTimes, 0.5)) as Any,
            "replyP95Ms": WatchVoiceStats.milliseconds(WatchVoiceStats.percentile(replyTimes, 0.95)) as Any,
            "heardReplyP50Ms": WatchVoiceStats.milliseconds(WatchVoiceStats.percentile(heardReplyTimes, 0.5)) as Any,
            "heardReplyP95Ms": WatchVoiceStats.milliseconds(WatchVoiceStats.percentile(heardReplyTimes, 0.95)) as Any,
            "delegations": delegations,
            "delegationAnswersQueued": delegationsAnswered,
            "followUps": followUps,
            "jobStartAttempts": starts.attempts,
            "jobsStarted": starts.started,
            "jobsAccepted": starts.accepted,
            "jobStartsUncertain": starts.uncertain,
            "jobStartsOutstanding": starts.outstanding.count,
            "unspokenUpdates": unsaidNews.count,
            "lookupsInstead": lookupsInstead,
            "jobNewsItems": jobNewsItems,
            "approvalsShown": approvalsShown,
            "approvalsAnswered": approvalsAnswered,
            "unsentAnswers": pendingSends.count,
            "kbUp": bytesUpBefore / 1024,
            "kbDown": bytesDownBefore / 1024,
            "chunksUp": chunksUp,
            "chunksDropped": chunksDropped,
            "sendFailures": sendFailures,
            "pingFailures": pingFailures,
            "unopened": unopened,
            "events": events,
            "reactivations": reactivations,
            "reactivationFailures": reactivationFailures,
            "reactivationMaxMs": WatchVoiceStats.milliseconds(reactivationTimes.max()) as Any,
            "screenOffS": Int(screenOffSeconds),
            "watchSuspendedMs": watchSuspendedMs,
            "watchGaps": watchGaps,
            "transcriptLines": saved.count,
            "transcriptLinesDropped": transcriptLinesDropped,
            "transcriptQueued": queued,
            "batteryStart": batteryAtStart,
            "batteryEnd": battery,
        ])
    }

    private func note(_ event: String, _ fields: [String: Any]) {
        WatchCallLog.shared.note(event, fields)
    }
}
