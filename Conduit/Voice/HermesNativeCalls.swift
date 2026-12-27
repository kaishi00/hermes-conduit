//
//  HermesNativeCalls.swift
//  Conduit
//
//  Hermes calls you, step 2 (#449): a call from Hermes rings like a phone
//  call. The relay sends it as a VoIP push (relay 0.9+, to the PushKit
//  token Conduit registers), and it is reported to CallKit before the
//  PushKit callback returns: iOS stops delivering VoIP pushes to an app
//  that doesn't. Answering opens voice in the call's chat, as the
//  notification's Talk button does, and the CallKit call lasts as long as
//  that voice conversation: ending either ends both.
//
//  A push that can't ring is still reported, then ended at once (on iOS
//  26.4+ only when iOS says it must be): one that arrives late (the phone
//  was offline) or can't be answered becomes a missed-call notification,
//  one that arrives while voice is in use the usual "Hermes wants to talk"
//  notification, and a replay nothing. A call
//  Do Not Disturb silences stays silent. A call the user declines or
//  doesn't get to answer is reported to the host too, so Hermes hears it in
//  that chat's next turn. With relay 0.10+ the call rings on the Apple
//  Watch too, and answering or declining on either stops the other
//  (designs/hermes-calls-watch.md); with relay 0.11+ a Watch answer's
//  start comes with the stop, and this phone hands the Watch call its
//  session through the relay (HermesRingHandoff). Answered on the Watch while
//  this phone has a headset on (AirPods), the call stays here instead, so
//  it plays on the headset as a phone call does, and the Watch's call
//  screen keeps Mute and End through the relay (HermesRingControl, #1204).
//  CallKit is off in China's App
//  Store, so there Conduit never registers a PushKit token and calls keep
//  arriving as notifications.
//  (designs/hermes-calls-you-449.md)
//

import AVFAudio
import CallKit
import Foundation
import Intents
import OSLog
import PushKit
import StoreKit
import UIKit
import UserNotifications

private let nativeCallsLogger = Logger(subsystem: "com.milim.relay", category: "HermesCalls")

/// Where calls may ring: CallKit isn't allowed in China's App Store.
enum HermesNativeCallStorefront {
    static let defaultsKey = "hermesCalls.storefront"

    /// `countryCode` is the App Store's ISO 3166-1 alpha-3 code; nil (no
    /// App Store account) rings.
    static func allowsCalls(_ countryCode: String?) -> Bool {
        countryCode?.uppercased() != "CHN"
    }
}

/// What a VoIP push does once it is reported to CallKit.
enum HermesNativeCallPlan: Equatable {
    case ring
    /// Ended at once, with this notification instead.
    case endAtOnce(Notice)

    enum Notice: Equatable {
        case none
        /// "Missed call from Hermes", answered like the call.
        case missed
        /// "Hermes wants to talk": voice couldn't open for an answered call.
        case talk
        /// A missed call: the user was already in a call (another bot's
        /// included, all-live stage 2), so it didn't ring. Its buttons call
        /// back or open the chat it was about (Eric 2026-11-15).
        case busy
        /// A call Conduit couldn't read.
        case unreadable
    }

    /// A push this much older than when the relay sent it rings no more.
    static let lateAfter: TimeInterval = 90

    static func plan(
        for call: PushNotificationService.VoIPCall,
        now: Date,
        voiceInUse: Bool,
        ringingEnabled: Bool = true
    ) -> HermesNativeCallPlan {
        guard call.target != nil else { return .endAtOnce(.unreadable) }
        guard !call.replayed else { return .endAtOnce(.none) }
        if let sentAt = call.sentAt, now.timeIntervalSince(sentAt) > lateAfter { return .endAtOnce(.missed) }
        guard ringingEnabled else { return .endAtOnce(.talk) }
        return voiceInUse ? .endAtOnce(.busy) : .ring
    }

    /// Whether the push is a call of its own, with its own trace: a replay
    /// or a push Conduit couldn't read leaves the last call's trace alone.
    var startsTrace: Bool {
        switch self {
        case .ring, .endAtOnce(.missed), .endAtOnce(.talk), .endAtOnce(.busy): return true
        case .endAtOnce(.none), .endAtOnce(.unreadable): return false
        }
    }

    /// How the call trace names it.
    var traceLabel: String {
        switch self {
        case .ring: return "ring"
        case .endAtOnce(.none): return "end at once, nothing posted"
        case .endAtOnce(.missed): return "end at once, missed call"
        case .endAtOnce(.talk): return "end at once, wants to talk"
        case .endAtOnce(.busy): return "end at once, busy in a call: missed call"
        case .endAtOnce(.unreadable): return "end at once, unreadable"
        }
    }
}

@MainActor
final class HermesNativeCalls: NSObject {
    static let shared = HermesNativeCalls()

    /// How long a call rings before it counts as missed.
    static let unansweredAfter: Duration = .seconds(45)
    /// How long a call the Apple Watch answered keeps ringing here for the
    /// relay's stop.
    static let watchStopWait: Duration = .seconds(4)
    /// How long an answered call waits for Hermes' connection.
    static let connectionTimeout: Duration = .seconds(20)
    /// How long an answered call waits for CallKit's audio.
    static let audioTimeout: Duration = .seconds(3)
    /// How long the voice conversation it opens has to start.
    static let voiceStartTimeout: Duration = .seconds(15)
    /// How long an answered call waits for Conduit to come on screen.
    static let phoneScreenWait: Duration = .milliseconds(1500)

    /// Made once and kept: PushKit misbehaves when its registry is
    /// replaced, so "Ring like a phone call" turns its push types on and
    /// off instead.
    private var registry: PKPushRegistry?
    /// Whether calls ring through PushKit right now.
    private var isRinging = false
    private var provider: CXProvider?
    /// Answers and ends calls this phone keeps from the Watch's answer.
    private let callController = CXCallController()
    private var storefrontTask: Task<Void, Never>?
    private var isActivated = false

    /// Calls ring through CallKit in this build. Off, every call comes as
    /// the "Hermes wants to talk" notification (#449's first step), for a
    /// build App Review wants without CallKit: set ConduitHermesCallsRing
    /// to NO in both apps' Info.plist and drop `voip` from their
    /// UIBackgroundModes.
    static var ringingBuilt: Bool {
        Bundle.main.object(forInfoDictionaryKey: "ConduitHermesCallsRing") as? Bool ?? true
    }
    /// "Ring like a phone call" in Calls from Hermes, on this iPhone. Off,
    /// calls come as the notification.
    static let ringsKey = "hermesCalls.ringsLikeCall"
    static var ringingWanted: Bool { UserDefaults.standard.object(forKey: ringsKey) as? Bool ?? true }
    /// Whether "Ring like a phone call" is offered: a build that rings, in
    /// a storefront that allows it.
    static var offersRinging: Bool {
        let known = UserDefaults.standard.string(forKey: HermesNativeCallStorefront.defaultsKey)
        return ringingBuilt && HermesNativeCallStorefront.allowsCalls(known.flatMap { $0.isEmpty ? nil : $0 })
    }

    private struct Call {
        let target: ConduitNotificationTarget
        /// Who it said was calling, kept for a report again when it settles.
        var callerName: String = HermesCallerName.fallback
        /// When the relay sent it, if it said.
        var sentAt: Date?
        /// The ring it shares with the Apple Watch, when it rings there too.
        var ring: HermesRing? = nil
        /// This phone already told the relay to stop the Watch ringing (in
        /// the car). Answering or ending here still settles: a decline the
        /// relay never got is settled then, and a repeat is only refused.
        var watchStopped = false
        /// Telling the relay this phone answered it.
        var settling: Task<HermesRingSettleResult, Never>? = nil
        /// What settling this ring on the relay returned, once known.
        var settlementResult: HermesRingSettleResult? = nil
        var answered = false
        /// When it was answered, so a hang-up says how long after.
        var answeredAt: Date?
        /// The voice conversation the answer opened is running.
        var voiceStarted = false
        var unanswered: Task<Void, Never>?
        /// "Answer automatically" (issue 3421): answers it once its wait
        /// is over, unless the user answered or declined first.
        var autoAnswer: Task<Void, Never>? = nil
        /// Conduit answered it by itself and its audio hasn't started: it
        /// goes on the speaker if it would start on the earpiece, as no one
        /// is holding the phone to their ear.
        var answeredItself = false
        /// "Start on the speaker" was on when it was answered, and its
        /// audio hasn't started: it moves from the earpiece once.
        var startsOnSpeaker = false
        var work: Task<Void, Never>?
        /// Answered on the Watch with a headset on here, and kept here
        /// (#1204): the Watch's call screen controls it through the ring's
        /// control, and the ring is already the Watch's, so nothing settles.
        var keptFromWatch = false
        /// The ring's control as last read or posted here, so a change it
        /// brought isn't posted back.
        var controlMuted = false
        var controlEnded = false
        /// The call's voice's own mute as last seen (`nativeCallVoiceMuted`):
        /// only a change of it is the user's, and reaches the Watch.
        var inAppMuted: Bool? = nil
        /// Reads the Watch's Mute and End.
        var following: Task<Void, Never>? = nil
    }
    /// Calls reported to CallKit and not ended.
    private var calls: [UUID: Call] = [:]
    #if DEBUG
    /// What calls' ends left behind, for tests (issue 4051): while set,
    /// `post` and `report` keep their notification and outcome here instead
    /// of posting it or writing the outbox.
    struct EndsForTesting {
        var notices: [UNNotificationRequest] = []
        var outcomes: [HermesCallOutcomeOutbox.Entry] = []
    }
    var endsForTesting: EndsForTesting?
    #endif
    /// Each ring's call, for a Watch call that answers it, and the ring, to
    /// store that call's session at the relay: on disk, for a stop that
    /// launches Conduit afresh (HermesRingRecords, #1780).
    private let ringRecords = UserDefaults.standard
    private var audioActive = false
    /// Notes every route change of the call's audio in the call trace
    /// while CallKit has it, so a Speaker button that disagrees with where
    /// the sound comes out shows up in a copied trace.
    private var routeObserver: NSObjectProtocol?
    /// The volume buttons during a call, for its trace: a quiet call on the
    /// speaker reads differently at 20% than at 100%.
    private var volumeObservation: NSKeyValueObservation?
    private var volumeNote: Task<Void, Never>?
    private var audioWaiters: [CheckedContinuation<Void, Never>] = []

    /// Whether `PKPushRegistry` should be instantiated with its delegate at
    /// launch (regardless of the user's "Ring like a phone call" toggle) so a
    /// late VoIP push delivered before the relay clears the token is still
    /// handled and synchronously reported to CallKit when required.
    nonisolated static func shouldInstantiatePushRegistry(ringingBuilt: Bool, offersRinging: Bool) -> Bool {
        ringingBuilt && offersRinging
    }

    /// Whether a sealed start for `ringID` is handed to the Watch: once,
    /// and never from a recovery read for a ring whose Watch call already
    /// took its start over the link (that would prepare the running call
    /// again); a stop push still hands it, since the link's answer may not
    /// have reached the Watch.
    nonisolated static func handsWatchStart(recovered: Bool, handedOff: Bool, startedOverLink: Bool) -> Bool {
        !handedOff && !(recovered && startedOverLink)
    }

    /// Whether a Watch handoff `start` carried by a `ringSettled` push should
    /// launch a Watch session: suppress only when this iPhone already owns the
    /// settled call (confirmed settlement win or kept on its headset). While
    /// settlement is still unresolved (`settlement == nil`) or when the Watch
    /// won (`.alreadySettled(_, by: .watch)`), the start must still dispatch
    /// so `connect` ending the iPhone call as `.answeredElsewhere` never
    /// strands the call on both devices.
    nonisolated static func shouldStartWatchCall(
        hasStart: Bool,
        isAnsweredHere: Bool,
        settlement: HermesRingSettleResult?,
        keptFromWatch: Bool = false
    ) -> Bool {
        guard hasStart else { return false }
        guard isAnsweredHere else { return true }
        if keptFromWatch { return false }
        switch settlement {
        case .settled, .alreadySettled(_, by: .phone):
            return false
        case nil, .alreadySettled(_, by: .watch), .failed, .unconfirmed:
            return true
        }
    }

    /// At launch, before it returns: a call that launched Conduit waits on
    /// the PushKit registry.
    func activate() {
        guard !isActivated else { return }
        isActivated = true
        // Unit tests run inside the app: no calls there.
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        // Decided before this returns, so a call that launched Conduit
        // finds the registry (an empty value: no App Store answer yet).
        if let known = UserDefaults.standard.string(forKey: HermesNativeCallStorefront.defaultsKey) {
            storefrontChanged(known.isEmpty ? nil : known)
        }
        // Keep the PushKit delegate attached even when "Ring like a phone
        // call" is off: if a VoIP push arrives before the relay forgets the
        // token, PushKit still delivers it so we can synchronously report-and-
        // end when required instead of getting terminated by iOS.
        if Self.shouldInstantiatePushRegistry(ringingBuilt: Self.ringingBuilt, offersRinging: Self.offersRinging) {
            ensurePushRegistry()
        }
        storefrontTask = Task {
            let current = await Storefront.current
            self.storefrontChanged(current?.countryCode)
            for await update in Storefront.updates {
                self.storefrontChanged(update.countryCode)
            }
        }
    }

    private func storefrontChanged(_ countryCode: String?) {
        let defaults = UserDefaults.standard
        let key = HermesNativeCallStorefront.defaultsKey
        // No answer (no App Store account, or offline): the last one known
        // stands.
        let known = countryCode ?? defaults.string(forKey: key).flatMap { $0.isEmpty ? nil : $0 }
        defaults.set(known ?? "", forKey: key)
        if Self.ringingBuilt, Self.ringingWanted, HermesNativeCallStorefront.allowsCalls(known) {
            startRinging()
        } else {
            // Where CallKit isn't allowed, calls on end too. Once the
            // setting has turned ringing off, a call still on carries on.
            stopRinging(endingCalls: isRinging)
            // A call the user started ends where CallKit isn't allowed,
            // whatever the ringing setting.
            if !HermesNativeCallStorefront.allowsCalls(known), !outgoing.isEmpty {
                AppStateRuntimeRegistry.shared.existing?.endVoiceForNativeCall()
                for id in Array(outgoing.keys) { endOutgoing(id, reason: .failed) }
            }
        }
    }

    /// "Ring like a phone call" changed: calls ring, or come as the
    /// notification, from now on.
    func ringingSettingChanged() {
        // Not activated (unit tests): nothing rings.
        guard storefrontTask != nil else { return }
        // A call already ringing or on carries on: only new calls change.
        if Self.ringingWanted {
            storefrontChanged(nil)
        } else {
            stopRinging(endingCalls: false)
        }
    }

    /// The CallKit provider, made once: ringing needs it, and so does a
    /// call the user starts (Siri, Recents), with ringing off too.
    private func ensureProvider() {
        guard provider == nil else { return }
        let configuration = CXProviderConfiguration()
        configuration.supportsVideo = false
        configuration.maximumCallGroups = 1
        configuration.maximumCallsPerCallGroup = 1
        // An address a contact can hold, so a Focus can allow Hermes.
        configuration.supportedHandleTypes = HermesCallerName.handleTypes
        // In the Phone app's Recents, where a tap opens Conduit with an
        // INStartCallIntent that starts the bot's voice (issue 3421).
        configuration.includesCallsInRecents = true
        let provider = CXProvider(configuration: configuration)
        // On the main queue, like the PushKit registry: the delegate
        // methods below assume it.
        provider.setDelegate(self, queue: .main)
        self.provider = provider
    }

    private func ensurePushRegistry() {
        guard registry == nil else { return }
        let registry = PKPushRegistry(queue: .main)
        registry.delegate = self
        self.registry = registry
    }

    private func startRinging() {
        guard !isRinging else { return }
        isRinging = true
        ensureProvider()
        ensurePushRegistry()
        if let registry {
            registry.desiredPushTypes = [.voIP]
            // Ringing again: the token PushKit already gave goes back to
            // the relay.
            if let token = registry.pushToken(for: .voIP) { PushNotificationService.shared.updateVoIPToken(Self.hex(token)) }
        }
        nativeCallsLogger.info("Hermes calls ring natively")
    }

    /// Calls go back to notifications: the relay forgets the token.
    private func stopRinging(endingCalls: Bool) {
        if isRinging {
            isRinging = false
            registry?.desiredPushTypes = []
            nativeCallsLogger.info("Hermes calls come as notifications")
        }
        PushNotificationService.shared.updateVoIPToken(nil)
        guard endingCalls else { return }
        for call in calls.values where call.answered {
            endVoice(of: call.target)
        }
        // Only a call that never connected was missed.
        for (id, call) in Array(calls) { finish(id, reason: .failed, notice: call.answered ? .none : .missed) }
    }

    // MARK: Ringing

    /// Who the call says is calling: its profile, the main one by the name
    /// the user gave it on the call's dashboard (the active one for a push
    /// from a relay that names none).
    private static func callerName(_ target: ConduitNotificationTarget?) -> String {
        HermesCallCopy.callerName(profile: target?.profile, mainName: mainProfileName(target), profileName: target?.profileName, title: target?.call?.title)
    }

    /// The profile alone, as a missed call names it.
    private static func profileName(_ target: ConduitNotificationTarget) -> String {
        HermesCallerName.name(profile: target.profile, mainName: mainProfileName(target), profileName: target.profileName)
    }

    private static func mainProfileName(_ target: ConduitNotificationTarget?) -> String? {
        guard let target else { return nil }
        let dashboardID = target.dashboardID ?? AppStateRuntimeRegistry.shared.existing?.activeDashboardID
        return ProfileAppearanceStore().loadDefaultName(dashboardID: dashboardID)
    }

    /// `mustReport`: whether this push needs a CallKit call
    /// (`mustReportPush`; before iOS 26.4, always). It doesn't while Conduit
    /// is on screen, or an answered or Siri call is on: then a push that
    /// wouldn't ring here shows no call at all.
    private func receive(_ userInfo: [AnyHashable: Any], mustReport: Bool = true, completion: @escaping () -> Void) {
        if let settled = HermesRingSettled.from(userInfo) {
            ringSettled(settled, mustReport: mustReport, completion: completion)
            return
        }
        let call = PushNotificationService.shared.receiveVoIPCall(userInfo)
        let ring = HermesRing.from(userInfo)
        if let ring, let target = call.target, let record = HermesRingRecords.Entry(ring: ring, target: target, sentAt: call.sentAt, at: Date()) {
            HermesRingRecords.record(record, in: ringRecords)
        }
        // If ringing was turned off (or disallowed) before the relay cleared
        // our VoIP token, re-trigger token clearance and downgrade the call to
        // a regular notification while still obeying PushKit's mustReport rule.
        if !isRinging {
            PushNotificationService.shared.updateVoIPToken(nil)
        }
        // Never created here: reporting comes first.
        let appState = AppStateRuntimeRegistry.shared.existing
        let busy = appState.map { $0.isVoiceInUse || $0.isWatchVoiceCallActive } ?? false
        let plan = HermesNativeCallPlan.plan(
            for: call,
            now: Date(),
            voiceInUse: busy || !calls.isEmpty || !outgoing.isEmpty,
            ringingEnabled: isRinging
        )
        if plan == .endAtOnce(.unreadable) { setUpKeysAgain(appState) }
        // Read once, as the call arrives: CarPlay coming up while it rings
        // leaves the Watch ringing too.
        let inCar = CarPlayVoiceCoordinator.shared.isConnected || WakeRoutePolicy.currentRouteIsCarPlay()
        // Busy in voice or another call here, or in the car: the Apple Watch
        // stops ringing it.
        let watchStops = ring != nil && Self.stopsWatchRing(plan: plan, inCar: inCar)
        // In the car the call rings here, so its settle is kept on the call:
        // `connect` still hears a Watch that answered first.
        var carSettling: Task<HermesRingSettleResult, Never>?
        if watchStops, let ring {
            let settling = settleRing(ring, outcome: .declined)
            if plan == .ring { carSettling = settling }
        }
        // A push while a call is live, or while a Siri call is on, ends at
        // once: the live call keeps its trace.
        let traced = Self.pushStartsTrace(plan, liveCalls: calls.count, siriCalls: outgoing.count)
        if traced {
            HermesCallTrace.shared.begin(
                "Push received: \(plan.traceLabel) (app \(appState == nil ? "starting" : "running"), voice busy: \(busy), in the car: \(inCar))"
            )
        }
        let id = UUID()
        let update = CXCallUpdate()
        update.remoteHandle = HermesCallerName.callHandle(profile: call.target?.profile)
        let callerName = Self.callerName(call.target)
        update.localizedCallerName = callerName
        update.hasVideo = false
        update.supportsHolding = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        update.supportsDTMF = false
        if Self.showsCall(plan, mustReport: mustReport), provider == nil {
            ensureProvider()
        }
        guard Self.showsCall(plan, mustReport: mustReport) else {
            // Nothing to ring, and iOS doesn't need a call reported: none
            // is shown and ended, which only gives CallKit more to do.
            if traced { HermesCallTrace.shared.note("Not shown: iOS needs no call for it") }
            endedAtOnce(plan, target: call.target, sentAt: call.sentAt, ringID: ring?.id)
            completion()
            return
        }
        guard let provider else {
            if traced { HermesCallTrace.shared.note("No CallKit provider") }
            completion()
            return
        }
        if plan == .ring, let target = call.target {
            calls[id] = Call(target: target, callerName: callerName, sentAt: call.sentAt, ring: ring, watchStopped: watchStops, settling: carSettling)
            setRingtone(HermesRingtoneStore().ringtone(profile: target.profile), on: provider)
        }
        provider.reportNewIncomingCall(with: id, update: update) { error in
            Task { @MainActor in
                // A ring already settled here needs no settling again.
                self.reported(id, plan: plan, traced: traced, target: call.target, sentAt: call.sentAt, ring: watchStops ? nil : ring, error: error)
                completion()
            }
        }
    }

    /// A call this iPhone couldn't open: its host seals with a key Conduit
    /// doesn't hold, or has none yet (a pairing made on the host). Every
    /// connected dashboard's keys are checked now, since the call can't say
    /// whose it was, so the next call rings (issue 5499).
    private func setUpKeysAgain(_ appState: AppState?) {
        nativeCallsLogger.notice("Hermes call couldn't be opened with this iPhone's keys: ended at once")
        guard let appState else { return }
        let end = BackgroundTaskHold.begin("conduit.hermesCall.keys")
        Task { @MainActor in
            await appState.provisionNotificationEncryptionOnEveryDashboard()
            end()
        }
    }

    /// The calling bot's ringtone (issue 2445), set as its call is about to
    /// be reported: the provider rings every call with the sound it holds
    /// then. Only a call that rings sets it, so one shown and ended at once
    /// leaves it alone.
    private func setRingtone(_ ringtone: HermesRingtone, on provider: CXProvider) {
        let sound = ringtone.ringtoneSound
        let configuration = provider.configuration
        guard configuration.ringtoneSound != sound else { return }
        configuration.ringtoneSound = sound
        provider.configuration = configuration
    }

    /// Whether the Apple Watch, which the relay rings alongside this
    /// iPhone, stops ringing as soon as the call reaches here. In the car
    /// the call is the car's: CallKit shows it on CarPlay and talks through
    /// the car, while a call answered on the wrist talks through the Watch.
    nonisolated static func stopsWatchRing(plan: HermesNativeCallPlan, inCar: Bool) -> Bool {
        switch plan {
        case .endAtOnce(.talk), .endAtOnce(.busy): return true
        case .ring: return inCar
        default: return false
        }
    }

    /// Whether the Apple Watch stops ringing a call CallKit wouldn't show
    /// here: a Focus (Driving too) or a blocked caller silences it on the
    /// iPhone, and the Watch keeps that quiet. Hermes has already heard it
    /// went unanswered.
    nonisolated static func stopsWatchRing(after code: CXErrorCodeIncomingCallError.Code?) -> Bool {
        code == .filteredByDoNotDisturb || code == .filteredByBlockList
    }

    private func reported(_ id: UUID, plan: HermesNativeCallPlan, traced: Bool, target: ConduitNotificationTarget?, sentAt: Date?, ring: HermesRing?, error: Error?) {
        if let error {
            calls[id] = nil
            let code = (error as? CXErrorCodeIncomingCallError)?.code
            nativeCallsLogger.notice("Hermes call not shown: \(LogRedaction.message(error), privacy: .public)")
            if traced {
                HermesCallTrace.shared.note("CallKit didn't show it (code \(code.map { String($0.rawValue) } ?? "unknown"))")
            }
            // A call that should have rung didn't (one CallKit already has
            // is no new call): Hermes hears it went unanswered.
            if code != .callUUIDAlreadyExists, plan == .ring || plan == .endAtOnce(.missed) {
                report(.missed, for: target, sentAt: sentAt)
            }
            if let ring, plan == .ring, Self.stopsWatchRing(after: code) {
                if traced { HermesCallTrace.shared.note("Silenced here: the Watch stops ringing too") }
                settleRing(ring, outcome: .declined)
            }
            if code == .callUUIDAlreadyExists { return }
            // Do Not Disturb or a blocked caller: the user asked for quiet.
            // One that was never going to ring still leaves its notice, which
            // a Focus silences itself.
            if plan == .ring, code == .filteredByDoNotDisturb || code == .filteredByBlockList { return }
            if case .endAtOnce(let notice) = plan {
                post(notice, for: target)
            } else {
                post(.talk, for: target)
            }
            if plan != .endAtOnce(.none) { noticed(ring?.id) }
            return
        }
        switch plan {
        case .endAtOnce(let notice):
            if traced { HermesCallTrace.shared.note("Ended at once") }
            provider?.reportCall(with: id, endedAt: Date(), reason: notice == .missed ? .unanswered : .failed)
            endedAtOnce(plan, target: target, sentAt: sentAt, ringID: ring?.id)
        case .ring:
            guard calls[id] != nil else { return }
            if let ring, calls[id]?.watchStopped == false {
                HermesRingSettler.follow(ring, on: .phone, active: { [weak self] in
                    guard let call = self?.calls[id] else { return false }
                    return !call.answered && !call.keptFromWatch && call.ring?.id == ring.id
                }, receive: { [weak self] stop in
                    self?.ringSettled(stop, mustReport: false, recovered: true, completion: {})
                })
            }
            HermesCallTrace.shared.note(calls[id]?.watchStopped == true ? "Ringing (in the car: not on the Watch)" : "Ringing")
            calls[id]?.unanswered = Task {
                do { try await Task.sleep(for: Self.unansweredAfter) } catch { return }
                guard self.calls[id]?.answered == false else { return }
                self.finish(id, reason: .unanswered, notice: .missed)
            }
            if let delay = HermesAutoAnswerStore().choice(profile: calls[id]?.target.profile).delay {
                HermesCallTrace.shared.note("Answers by itself in \(delay.components.seconds) s")
                calls[id]?.autoAnswer = Task { await self.answerByItself(id, after: delay) }
            }
            // Hermes' connection starts coming up while it rings.
            AppStateRuntimeRegistry.shared.appState.setNativeHermesCallActive(true)
        }
    }

    /// "Answer automatically" (issue 3421): the call answers through
    /// CallKit, as a tap on Answer does, once it has rung for `delay`. A
    /// call already answered (here or on the Watch), declined or ended
    /// meanwhile is left alone, and one rings on for a tap while voice is
    /// in use or another call is on the phone.
    private func answerByItself(_ id: UUID, after delay: Duration) async {
        do { try await Task.sleep(for: delay) } catch { return }
        guard let call = calls[id], !call.answered, !call.keptFromWatch else { return }
        // Voice started here, or a Watch call, while it rang: the answer
        // would end it at once as "Hermes wants to talk" and move the
        // running conversation's audio, so it rings on for a tap.
        if let appState = AppStateRuntimeRegistry.shared.existing,
           let busy = Self.voiceBlocksAutoAnswer(voiceInUse: appState.isVoiceInUse, watchCall: appState.isWatchVoiceCallActive) {
            HermesCallTrace.shared.note("Not answering by itself: \(busy)")
            return
        }
        // A phone call of any app's, a cellular one included: answering
        // would put it on hold, so this call rings on for a tap.
        if Self.otherCallBlocksAutoAnswer(id, calls: callController.callObserver.calls.map { (uuid: $0.uuid, hasEnded: $0.hasEnded) }) {
            HermesCallTrace.shared.note("Not answering by itself: another call is on")
            return
        }
        calls[id]?.answeredItself = true
        HermesCallTrace.shared.note("Answering by itself")
        do {
            try await callController.request(CXTransaction(action: CXAnswerCallAction(call: id)))
        } catch {
            calls[id]?.answeredItself = false
            HermesCallTrace.shared.note("Couldn't answer by itself: \(LogRedaction.message(error))")
        }
    }

    /// An answered call's move from the earpiece when its audio starts:
    /// one that answered by itself (issue 3421), or one answered with
    /// "Start on the speaker" on; the trace's step, or nil for no move.
    nonisolated static func speakerMoveNote(answeredItself: Bool, startsOnSpeaker: Bool) -> String? {
        if answeredItself { return "Answered by itself: on the speaker" }
        if startsOnSpeaker { return "Start on the speaker: on the speaker" }
        return nil
    }

    /// The speaker move, made before CallKit activates the call's audio:
    /// CallKit's own Speaker button never learns of a move made once the
    /// audio is on (#1171), so on the lock screen it showed off with the
    /// call on the speaker, and a first tap seemed to do nothing (a tester
    /// on build 291). Made on the call's category and route, from the
    /// earpiece only, so a headset, Bluetooth or the car keeps the call.
    /// didActivate still moves a call whose audio came up on the earpiece
    /// anyway, as before.
    private static func moveToSpeakerBeforeAudio(_ note: String?) {
        let audio = VoiceAudioSessionCoordinator.shared
        guard let step = earlySpeakerMoveNote(note, onEarpiece: audio.isNativeCallOnEarpiece) else { return }
        HermesCallTrace.shared.note(audio.setNativeCallSpeaker(true) ? step : step + " failed")
    }

    /// The early move's trace step, or nil for no move: only a call that
    /// moves (an automatic answer, Start on the speaker, Siri's call) and
    /// only from the earpiece.
    nonisolated static func earlySpeakerMoveNote(_ note: String?, onEarpiece: Bool) -> String? {
        guard let note, onEarpiece else { return nil }
        return note + " (before the call's audio)"
    }

    /// What keeps a call from answering by itself, for the trace: voice in
    /// Conduit, or a call the Watch runs. Nil when neither is on.
    nonisolated static func voiceBlocksAutoAnswer(voiceInUse: Bool, watchCall: Bool) -> String? {
        voiceInUse ? "voice is in use" : watchCall ? "a Watch call is on" : nil
    }

    /// Whether another call on the phone (any app's, a cellular one too)
    /// keeps a call from answering by itself.
    nonisolated static func otherCallBlocksAutoAnswer(_ id: UUID, calls: [(uuid: UUID, hasEnded: Bool)]) -> Bool {
        calls.contains { $0.uuid != id && !$0.hasEnded }
    }

    /// Whether a ring that stands for a call the user asked for still waits
    /// for an answer: `answered` is its call's flag, nil once the ring was
    /// declined or ended and its call is gone. Only then may it answer by
    /// itself, or count as unanswered.
    nonisolated static func ringStillWaitsForAnAnswer(answered: Bool?) -> Bool {
        answered == false
    }

    /// Whether a VoIP push needs a CallKit call. iOS 26.4+ says so itself
    /// (`systemRequires`), but its "no" can't be trusted in the background:
    /// it still kills Conduit seconds later when no call is reported
    /// (0xBAADCA11), and after a few kills it stops delivering calls until
    /// Conduit is reinstalled (issue 5499). So "no" counts only with Conduit
    /// on the iPhone's screen (`onScreen`; CarPlay's alone keeps the app
    /// active with the iPhone locked), or while a call of ours is under way (`onACall`), which a
    /// call shown and ended at once would interrupt.
    nonisolated static func mustReportPush(systemRequires: Bool, onScreen: Bool, onACall: Bool) -> Bool {
        systemRequires || !(onScreen || onACall)
    }

    /// Whether a push is reported to CallKit: every one that rings, and
    /// every one that needs a call.
    static func showsCall(_ plan: HermesNativeCallPlan, mustReport: Bool) -> Bool {
        mustReport || plan == .ring
    }

    /// A push that doesn't ring: its notice instead.
    private func endedAtOnce(_ plan: HermesNativeCallPlan, target: ConduitNotificationTarget?, sentAt: Date?, ringID: String?) {
        guard case .endAtOnce(let notice) = plan else { return }
        post(notice, for: target)
        // Nothing posted (a push again for a call still ringing): it can
        // still leave its missed call later.
        if notice != .none { noticed(ringID) }
        // A call that arrived too late never rang, so no one could have
        // answered it: Hermes hears it was missed.
        if notice == .missed { report(.missed, for: target, sentAt: sentAt) }
    }

    /// A ring taken here or whose notice is posted: a later stop for it,
    /// after a relaunch too, posts no second missed call.
    private func noticed(_ ringID: String?) {
        guard let ringID else { return }
        HermesRingRecords.markHandled(ringID: ringID, in: ringRecords)
    }

    // MARK: Answering

    private func answer(_ action: CXAnswerCallAction) {
        if outgoing[action.callUUID]?.ringsBack == true {
            answerRingBack(action)
            return
        }
        guard calls[action.callUUID] != nil else {
            HermesCallTrace.shared.note("Answered a call that had ended")
            action.fail()
            return
        }
        HermesCallTrace.shared.note("Answered")
        calls[action.callUUID]?.answered = true
        calls[action.callUUID]?.answeredAt = Date()
        HermesCallConnectingTone.shared.beginCall()
        // Taken here: a stop for its ring that comes later leaves no missed call.
        noticed(calls[action.callUUID]?.ring?.id)
        calls[action.callUUID]?.unanswered?.cancel()
        calls[action.callUUID]?.autoAnswer?.cancel()
        calls[action.callUUID]?.startsOnSpeaker = HermesCallSpeakerStart().isOn
        // CallKit activates the session once the action is fulfilled.
        VoiceAudioSessionCoordinator.shared.configureForIncomingCall()
        if let call = calls[action.callUUID] {
            Self.moveToSpeakerBeforeAudio(Self.speakerMoveNote(answeredItself: call.answeredItself, startsOnSpeaker: call.startsOnSpeaker))
        }
        action.fulfill()
        // Answering is the go-ahead for the call's voice to listen, locked
        // or not.
        AppStateRuntimeRegistry.shared.appState.setNativeHermesCallAnswered(true)
        let id = action.callUUID
        // The Apple Watch stops ringing (Conduit is running the call, so no
        // background time is needed). A call kept from the Watch's answer
        // is the Watch's ring already.
        if let ring = calls[id]?.ring, calls[id]?.keptFromWatch != true {
            calls[id]?.settling = Task {
                let result = await HermesRingSettler.settle(ring, by: .phone, outcome: .answered)
                self.calls[id]?.settlementResult = result
                return result
            }
        }
        calls[id]?.work = Task { await self.connect(id) }
    }

    /// Brings Hermes up, opens the call's chat and its voice, then keeps
    /// the CallKit call for as long as that voice conversation runs.
    private func connect(_ id: UUID) async {
        guard let target = calls[id]?.target else { return }
        guard let request = target.call else {
            HermesCallTrace.shared.note("No call in the push")
            finish(id, reason: .failed, notice: .missed)
            return
        }
        let appState = AppStateRuntimeRegistry.shared.appState
        appState.setNativeHermesCallActive(true)
        let audioWait = Date()
        await waitForAudio()
        HermesCallTrace.shared.note(audioActive ? "Call audio ready" : "Call audio not ready, going on", since: audioWait)
        guard calls[id] != nil, !Task.isCancelled else { return }
        // Settings' Try a test call: no chat to open and nothing for Hermes
        // to hear. It says calls work, then hangs up.
        if HermesTestCall.isTest(target) {
            HermesCallTrace.shared.note("Test call: saying calls work")
            // No voice opens, so the connecting tone stops here, for good.
            HermesCallConnectingTone.shared.voiceOpening()
            await CallLineSpeaker.shared.say(HermesTestCall.spokenLine(callerName: calls[id]?.callerName ?? HermesCallerName.fallback))
            guard calls[id] != nil, !Task.isCancelled else { return }
            finish(id, reason: .remoteEnded, notice: .none)
            return
        }
        // Opening the chat and its voice can take seconds: the call isn't
        // silent meanwhile (openVoiceConversation stops it).
        if audioActive { HermesCallConnectingTone.shared.start() }
        // The Apple Watch rang too and was answered first: the call is there.
        // Declined there first, the answer here still stands: the user
        // picked up on the iPhone.
        // With no Watch paired, nothing answers first: the settle runs on
        // (and records its result) without holding voice back (issue 4822,
        // from XRGC-Digital's #4571).
        let watch = WatchVoiceLink.shared.liveSessionState
        if let settling = calls[id]?.settling {
            if HermesRingSettleWait.awaitsSettle(watchSessionActivated: watch.activated, watchPaired: watch.paired) {
                let result = await settling.value
                calls[id]?.settlementResult = result
                if case .alreadySettled(.answered, by: .watch) = result {
                    guard calls[id] != nil else { return }
                    HermesCallTrace.shared.note("Answered on the Watch first")
                    finish(id, reason: .answeredElsewhere, notice: .none, end: .elsewhere(.answered))
                    return
                }
            } else {
                // Voice opens meanwhile, but the relay still has the last
                // word: another device that answered first (a computer's
                // answer reads as the Watch's here) ends this call then.
                Task { @MainActor [weak self] in
                    let result = await settling.value
                    guard let self, self.calls[id] != nil else { return }
                    self.calls[id]?.settlementResult = result
                    if case .alreadySettled(.answered, by: .watch) = result {
                        HermesCallTrace.shared.note("Answered elsewhere first")
                        self.finish(id, reason: .answeredElsewhere, notice: .none, end: .elsewhere(.answered))
                    }
                }
            }
        }
        // Answered unlocked, Conduit comes to the front with the call, and
        // its return to the app (a connection check, maybe a reconnect, the
        // chat it restores) would race an open from here. The call opens
        // the way its notification's Talk button does instead: the route
        // that open waits behind, retries once, and answers the call.
        let onScreen = await waitForPhoneScreen()
        guard calls[id] != nil, !Task.isCancelled else { return }
        if onScreen {
            HermesCallTrace.shared.note("Conduit on screen: opening like the Talk button")
            await openThroughRoute(id, target: target, appState: appState)
            return
        }
        // Answered locked, Conduit stays in the background, where nothing
        // routes: the call opens its chat itself.
        HermesCallTrace.shared.note("Conduit in the background: opening from the call")
        let connectionWait = Date()
        let wasConnected = appState.isConnected
        var connected = await CarPlayVoiceCoordinator.awaitConnection(of: appState, timeout: Self.connectionTimeout)
        HermesCallTrace.shared.note(
            connected ? (wasConnected ? "Already connected" : "Connected") : "Not connected in time",
            since: connectionWait
        )
        guard calls[id] != nil, !Task.isCancelled else { return }
        // A cold launch can take longer to come on screen: once it has, the
        // same race holds.
        if PhoneScenePresence.isInForeground {
            HermesCallTrace.shared.note("Conduit came on screen: opening like the Talk button")
            await openThroughRoute(id, target: target, appState: appState)
            return
        }
        // The call's chat is already the one open and settled, its rows up
        // (the user was in it, and the return to the app resumed it; never a
        // cold launch's restored id with no transcript yet): its voice opens
        // now. Opening it again read its history first, 7 s on a busy host
        // with the call silent all along (2026-12-03). A socket quiet since
        // iOS held Conduit suspended may have died unseen, its rows missing
        // the reply the call is about: one ping first, and one that doesn't
        // answer closes it, and the chat opens the usual way once the
        // connection is back. The ping decides, never `isConnected` alone:
        // the close reaches it a moment later, so the wait for the drop
        // comes before the wait for the reconnect.
        var socketAnswered = true
        if connected, appState.hermesCallChatIsOpen(target), let client = appState.client {
            socketAnswered = await appState.quietTransportLiveness(client) != false
            guard calls[id] != nil, !Task.isCancelled else { return }
            if !socketAnswered {
                HermesCallTrace.shared.note("Quiet connection didn't answer", since: connectionWait)
                await appState.awaitConnectionDropped(timeout: .seconds(2))
                connected = await CarPlayVoiceCoordinator.awaitConnection(of: appState, timeout: Self.connectionTimeout)
                HermesCallTrace.shared.note(connected ? "Reconnected" : "Not reconnected in time", since: connectionWait)
                guard calls[id] != nil, !Task.isCancelled else { return }
            }
        }
        if connected, socketAnswered, appState.hermesCallChatIsOpen(target) {
            HermesCallTrace.shared.note("Call's chat already open: no reopen", since: connectionWait)
            guard appState.answerHermesCall(request) else {
                finish(id, reason: .failed, notice: .talk)
                return
            }
            await keepCallWhileVoiceRuns(id, appState: appState, startTimeout: Self.voiceStartTimeout)
            return
        }
        let chatWait = Date()
        let errorBefore = appState.errorMessage
        guard connected, await appState.openNotificationTarget(target) else {
            nativeCallsLogger.notice("Hermes call answered but not opened (connected: \(connected, privacy: .public))")
            if connected {
                let shown = appState.errorMessage != nil && appState.errorMessage != errorBefore
                HermesCallTrace.shared.note("Chat not opened\(shown ? ", error shown" : "")", since: chatWait)
            }
            // The user picked up: what's left is "Hermes wants to talk".
            finish(id, reason: .failed, notice: .talk)
            return
        }
        guard calls[id] != nil else {
            HermesCallTrace.shared.note("Chat opened, call already ended", since: chatWait)
            return
        }
        HermesCallTrace.shared.note("Chat opened", since: chatWait)
        // Another voice conversation started while it rang: the job's news
        // reaches the user there, never as this call.
        guard appState.answerHermesCall(request) else {
            finish(id, reason: .failed, notice: .talk)
            return
        }
        await keepCallWhileVoiceRuns(id, appState: appState, startTimeout: Self.voiceStartTimeout)
    }

    /// An answered call's own voice conversation is running. Until then,
    /// voice an interruption ended isn't the call's, and restarting it
    /// would take the call's place (its open finds voice in use).
    var isCallVoiceRunning: Bool {
        calls.values.contains { $0.voiceStarted } || outgoing.values.contains { $0.voiceStarted }
    }

    /// Opens the call as its notification's Talk button would, then keeps
    /// the CallKit call while the voice it opens runs.
    private func openThroughRoute(_ id: UUID, target: ConduitNotificationTarget, appState: AppState) async {
        PushNotificationService.shared.routeAnsweredHermesCall(target)
        await keepCallWhileVoiceRuns(id, appState: appState, startTimeout: Self.connectionTimeout + Self.voiceStartTimeout)
    }

    /// Whether `target` is a ringing call the user answered, still going on.
    func isAnswered(_ target: ConduitNotificationTarget) -> Bool {
        calls.values.contains { $0.answered && $0.target == target }
    }

    /// The route gave up on the call's chat, or opened it but couldn't open
    /// its voice (voice was already in use): the call ends now, not after
    /// its start wait, and its news waits in "Hermes wants to talk", as
    /// when the call opens the chat itself.
    func routedAnswerFailed(_ target: ConduitNotificationTarget) {
        for (id, call) in calls where call.answered && call.target == target {
            finish(id, reason: .failed, notice: .talk)
        }
    }

    /// Whether Conduit is on screen within a moment of the answer.
    /// A locked phone (its protected data shut) can't bring Conduit on
    /// screen until it's unlocked, so the call opens from here at once:
    /// it waited out the whole `phoneScreenWait` on every locked answer
    /// (1.9 s before the chat opened, Ul'dah 2026-11-02).
    private func waitForPhoneScreen() async -> Bool {
        guard UIApplication.shared.isProtectedDataAvailable else {
            return PhoneScenePresence.isInForeground
        }
        let until = ContinuousClock.now + Self.phoneScreenWait
        while !PhoneScenePresence.isInForeground {
            guard ContinuousClock.now < until else { return false }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return false }
        }
        return true
    }

    /// Keeps the CallKit call for as long as the voice conversation it
    /// opened runs, once it starts within `startTimeout`.
    private func keepCallWhileVoiceRuns(_ id: UUID, appState: AppState, startTimeout: Duration) async {
        var started = false
        let voiceWait = Date()
        let startBy = ContinuousClock.now + startTimeout
        while calls[id] != nil, !Task.isCancelled {
            if appState.isVoiceInUse {
                if !started {
                    HermesCallTrace.shared.note("Voice in use", since: voiceWait)
                    HermesCallConnectingTone.shared.stop("voice in use")
                }
                started = true
                calls[id]?.voiceStarted = true
                inAppMuteChanged(id, muted: appState.nativeCallVoiceMuted)
            } else if started || ContinuousClock.now > startBy {
                break
            }
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
        }
        guard calls[id] != nil else { return }
        HermesCallTrace.shared.note(
            started ? "Voice ended" : "Voice not in use in time (\(appState.hermesCallVoiceTraceSummary))",
            since: voiceWait
        )
        // Voice ended in the app, or never started: the CallKit call ends,
        // and voice still opening doesn't. The user picked up, so what's
        // left is "Hermes wants to talk", not a missed call.
        if !started { endVoice(of: calls[id]?.target) }
        finish(id, reason: started ? .remoteEnded : .failed, notice: started ? .none : .talk)
    }

    /// An answered call is over: the voice conversation it opened ends,
    /// and an open still on its way, from here or routed, doesn't happen.
    private func endVoice(of target: ConduitNotificationTarget?) {
        if let target { PushNotificationService.shared.clearPendingTarget(target) }
        AppStateRuntimeRegistry.shared.existing?.endVoiceForNativeCall()
    }

    private func waitForAudio() async {
        guard !audioActive else { return }
        let timeout = Task {
            do { try await Task.sleep(for: Self.audioTimeout) } catch { return }
            self.resumeAudioWaiters()
        }
        await withCheckedContinuation { continuation in
            audioWaiters.append(continuation)
        }
        timeout.cancel()
    }

    private func resumeAudioWaiters() {
        let waiters = audioWaiters
        audioWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    // MARK: Calls the user starts

    /// A call the user started with Siri (issue 3421): "Call <bot> in
    /// Conduit". Nothing rang, so nothing is settled or told to Hermes
    /// when it ends.
    private struct OutgoingCall {
        let profile: String
        /// No one holds the phone to their ear, so a call that would start
        /// on the earpiece goes on the speaker once, as one that answers
        /// automatically does.
        var movesToSpeaker = true
        /// Its voice conversation is running (`isCallVoiceRunning`).
        var voiceStarted = false
        /// Its voice open's cleanup fence (`hermesCallOpenGeneration`).
        let generation = UUID()
        /// Its voice open has returned, so a late return can no longer
        /// end what it opened: the fence goes when the call ends.
        var openReturned = false
        var work: Task<Void, Never>? = nil
        /// iOS refused the outgoing call (Conduit wasn't on screen, issue
        /// 4067), so the bot rings the iPhone instead: an incoming call to
        /// CallKit, which it takes from the background, and the same
        /// conversation once it's answered.
        var ringsBack = false
        var answered = false
        var unanswered: Task<Void, Never>? = nil
        /// The user asked for the call, so it is answered for them at
        /// once where iOS lets Conduit; refused, it rings for a tap.
        var answering: Task<Void, Never>? = nil
    }
    private var outgoing: [UUID: OutgoingCall] = [:]

    enum StartCallResult: Equatable {
        case started
        /// iOS refused the outgoing call with Conduit off screen, so the
        /// bot is ringing the iPhone instead (issue 4067).
        case ringing
        /// CallKit isn't offered here (the storefront, or a build without it).
        case unavailable
        /// A call from Hermes, or one the user started, is already on.
        case busy
        case failed
    }

    /// Starts a call to a bot through CallKit: Hermes connects, a fresh
    /// voice conversation with the bot starts as Siri's "Talk to Conduit"
    /// does, and the CallKit call lasts as long as it runs. iOS takes an
    /// outgoing call only from an app on screen (issue 4067: error 6 from
    /// the background or a locked iPhone), so one it refuses rings the
    /// iPhone as a call from the bot instead (`ringBack`), which CallKit
    /// takes from the background, and answering it starts the same call.
    ///
    /// `comeForward` brings Conduit on screen where the intent can (iOS
    /// 26's foreground mode): asked only with the iPhone unlocked, where
    /// it needs no unlock and the call then starts with no tap. Locked,
    /// or where it can't, the bot rings.
    func startCall(profile: String, comeForward: (@MainActor () async -> Bool)? = nil) async -> StartCallResult {
        guard Self.offersRinging else { return .unavailable }
        ensureProvider()
        guard !isBusyForOutgoing else { return .busy }
        HermesCallTrace.shared.begin("Call started from Siri")
        var code = await placeOutgoing(profile: profile)
        guard let refused = code else { return .started }
        guard Self.ringsBack(after: refused.code) else { return .failed }
        if let comeForward, Self.comesForwardFirst(unlocked: UIApplication.shared.isProtectedDataAvailable, onScreen: PhoneScenePresence.isInForeground) {
            if !(await comeForward()) {
                HermesCallTrace.shared.note("Conduit couldn't come forward")
            } else if await waitForPhoneScreen() {
                HermesCallTrace.shared.note("Conduit came forward: starting it again")
                guard !isBusyForOutgoing else { return .busy }
                code = await placeOutgoing(profile: profile)
                guard let again = code else { return .started }
                guard Self.ringsBack(after: again.code) else { return .failed }
            } else {
                HermesCallTrace.shared.note("Conduit wasn't on screen in time")
            }
        }
        guard !isBusyForOutgoing else { return .busy }
        return await ringBack(profile: profile)
    }

    /// Voice already running (here or a Watch call) isn't the call's: its
    /// open would find voice in use, and a hang up would end it. Nor a
    /// call from Hermes, one the user started, or any other on the phone.
    private var isBusyForOutgoing: Bool {
        let voiceBusy = AppStateRuntimeRegistry.shared.existing.map { $0.isVoiceInUse || $0.isWatchVoiceCallActive } ?? false
        return voiceBusy || !calls.isEmpty || !outgoing.isEmpty || callController.callObserver.calls.contains(where: { !$0.hasEnded })
    }

    /// CallKit's refusal of an outgoing call; `code` nil for one it
    /// didn't name.
    private struct OutgoingRefusal {
        let code: CXErrorCodeRequestTransactionError.Code?
    }

    /// Asks CallKit for the outgoing call. Nil once it's on.
    private func placeOutgoing(profile: String) async -> OutgoingRefusal? {
        let id = UUID()
        outgoing[id] = OutgoingCall(profile: profile)
        let action = CXStartCallAction(call: id, handle: HermesCallerName.callHandle(profile: profile))
        do {
            try await callController.request(CXTransaction(action: action))
            return nil
        } catch {
            outgoing[id] = nil
            let code = (error as? CXErrorCodeRequestTransactionError)?.code
            HermesCallTrace.shared.note("CallKit didn't start it (code \(code.map { String($0.rawValue) } ?? "unknown")): \(LogRedaction.message(error))")
            return OutgoingRefusal(code: code)
        }
    }

    /// Whether a refused call first tries bringing Conduit on screen: only
    /// an unlocked iPhone's (a locked one would ask for the unlock the
    /// ring spares), and not when Conduit is on screen already, where the
    /// refusal has another cause.
    nonisolated static func comesForwardFirst(unlocked: Bool, onScreen: Bool) -> Bool {
        unlocked && !onScreen
    }

    /// Whether a refused outgoing call rings the iPhone instead. Not when
    /// CallKit already holds a call (it would refuse the ring too, or put
    /// that call on hold); every other refusal, the background's
    /// `invalidAction` first, since what iOS answers there isn't promised.
    nonisolated static func ringsBack(after code: CXErrorCodeRequestTransactionError.Code?) -> Bool {
        code != .maximumCallGroupsReached && code != .callUUIDAlreadyExists
    }

    /// The call iOS wouldn't let Conduit place, as a call from the bot:
    /// CallKit takes an incoming call from the background and shows it on
    /// the lock screen, where it's answered with no unlock. A new id, as
    /// the refused one's fate in CallKit isn't promised.
    private func ringBack(profile: String) async -> StartCallResult {
        guard let provider else {
            HermesCallTrace.shared.note("No CallKit provider")
            return .failed
        }
        let id = UUID()
        var call = OutgoingCall(profile: profile)
        call.ringsBack = true
        outgoing[id] = call
        setRingtone(HermesRingtoneStore().ringtone(profile: profile), on: provider)
        let update = Self.outgoingUpdate(handle: HermesCallerName.callHandle(profile: profile), profile: profile)
        do {
            try await provider.reportNewIncomingCall(with: id, update: update)
        } catch {
            outgoing[id] = nil
            let code = (error as? CXErrorCodeIncomingCallError)?.code
            HermesCallTrace.shared.note("CallKit didn't ring it either (code \(code.map { String($0.rawValue) } ?? "unknown"))")
            return .failed
        }
        // Declined before this returned: the user has their answer.
        guard outgoing[id] != nil else { return .ringing }
        HermesCallTrace.shared.note("Ringing here instead")
        // Hermes' connection starts coming up while it rings.
        AppStateRuntimeRegistry.shared.appState.setNativeHermesCallActive(true)
        outgoing[id]?.unanswered = Task {
            do { try await Task.sleep(for: Self.unansweredAfter) } catch { return }
            guard Self.ringStillWaitsForAnAnswer(answered: self.outgoing[id]?.answered) else { return }
            self.endOutgoing(id, reason: .unanswered)
        }
        outgoing[id]?.answering = Task {
            // Answered by a tap, declined or ended before this ran: nothing
            // left to answer.
            guard Self.ringStillWaitsForAnAnswer(answered: self.outgoing[id]?.answered) else { return }
            // Voice, a Watch call or another phone call that started while
            // CallKit took the ring: the answer would cut into it, so this
            // one rings for a tap, as a call that answers by itself does.
            if let appState = AppStateRuntimeRegistry.shared.existing,
               let busy = Self.voiceBlocksAutoAnswer(voiceInUse: appState.isVoiceInUse, watchCall: appState.isWatchVoiceCallActive) {
                HermesCallTrace.shared.note("Rings for a tap: \(busy)")
                return
            }
            if Self.otherCallBlocksAutoAnswer(id, calls: self.callController.callObserver.calls.map { (uuid: $0.uuid, hasEnded: $0.hasEnded) }) {
                HermesCallTrace.shared.note("Rings for a tap: another call is on")
                return
            }
            do {
                try await self.callController.request(CXTransaction(action: CXAnswerCallAction(call: id)))
            } catch {
                guard !Task.isCancelled, Self.ringStillWaitsForAnAnswer(answered: self.outgoing[id]?.answered) else { return }
                HermesCallTrace.shared.note("Rings for a tap: iOS didn't let Conduit answer it")
            }
        }
        return .ringing
    }

    /// The user answered the ring that stands for the call they asked for.
    private func answerRingBack(_ action: CXAnswerCallAction) {
        let id = action.callUUID
        guard let call = outgoing[id], !call.answered else {
            action.fail()
            return
        }
        HermesCallTrace.shared.note("Answered")
        outgoing[id]?.answered = true
        outgoing[id]?.unanswered?.cancel()
        outgoing[id]?.answering?.cancel()
        VoiceAudioSessionCoordinator.shared.configureForIncomingCall()
        if call.movesToSpeaker { Self.moveToSpeakerBeforeAudio("Started from Siri: on the speaker") }
        action.fulfill()
        beginOutgoing(id)
    }

    private static func outgoingUpdate(handle: CXHandle, profile: String) -> CXCallUpdate {
        let update = CXCallUpdate()
        update.remoteHandle = handle
        update.localizedCallerName = outgoingName(profile: profile)
        update.hasVideo = false
        update.supportsHolding = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        update.supportsDTMF = false
        return update
    }

    private func startOutgoing(_ action: CXStartCallAction) {
        let id = action.callUUID
        guard let call = outgoing[id] else {
            action.fail()
            return
        }
        VoiceAudioSessionCoordinator.shared.configureForIncomingCall()
        if call.movesToSpeaker { Self.moveToSpeakerBeforeAudio("Started from Siri: on the speaker") }
        action.fulfill()
        provider?.reportOutgoingCall(with: id, startedConnectingAt: Date())
        provider?.reportCall(with: id, updated: Self.outgoingUpdate(handle: action.handle, profile: call.profile))
        beginOutgoing(id)
    }

    /// The call is on in CallKit (placed, or its ring answered): Hermes
    /// connects and its voice opens.
    private func beginOutgoing(_ id: UUID) {
        let appState = AppStateRuntimeRegistry.shared.appState
        appState.setNativeHermesCallActive(true)
        // The user asked for it: its voice may listen with the phone
        // locked, as an answered call's does.
        appState.setNativeHermesCallAnswered(true)
        outgoing[id]?.work = Task { await self.connectOutgoing(id) }
    }

    /// The bot's name, as a call from it would show it.
    private static func outgoingName(profile id: String) -> String {
        let names = UserDefaults.standard.dictionary(forKey: "conduit.knownProfileNames.v1") as? [String: String]
        let mainName = ProfileAppearanceStore().loadDefaultName(dashboardID: AppStateRuntimeRegistry.shared.existing?.activeDashboardID)
        return HermesCallerName.name(profile: id, mainName: mainName, profileName: names?[id])
    }

    private func connectOutgoing(_ id: UUID) async {
        guard let profile = outgoing[id].map({ $0.profile }) else { return }
        let appState = AppStateRuntimeRegistry.shared.appState
        await waitForAudio()
        guard outgoing[id] != nil, !Task.isCancelled else { return }
        let connectionWait = Date()
        let connected = await CarPlayVoiceCoordinator.awaitConnection(of: appState, timeout: Self.connectionTimeout)
        HermesCallTrace.shared.note(connected ? "Connected" : "Not connected in time", since: connectionWait)
        guard outgoing[id] != nil, !Task.isCancelled else { return }
        guard let generation = outgoing[id]?.generation else { return }
        var intent = PendingVoiceIntent(profile: profile, startsFreshConversation: true, source: .siri)
        intent.callGeneration = generation
        let errorBefore = appState.errorMessage
        var opened = false
        if connected, !appState.isVoiceInUse { opened = await appState.openVoiceConversation(intent) }
        outgoing[id]?.openReturned = true
        guard opened else {
            HermesCallTrace.shared.note("Voice not opened")
            // Hung up while it opened: endOutgoing kept the fence for this
            // return, and nothing opened, so it goes now (if still ours).
            if outgoing[id] == nil, Self.openStillOwnsVoice(generation, current: appState.hermesCallOpenGeneration) {
                appState.keepVoiceFromHermesCallCleanup()
            }
            endOutgoing(id, reason: .failed)
            return
        }
        let ownsVoice = Self.openStillOwnsVoice(generation, current: appState.hermesCallOpenGeneration)
        // Hung up while it opened: the voice it opened goes too, unless
        // voice started another way since (that start took the fence).
        guard outgoing[id] != nil else {
            if ownsVoice {
                HermesCallTrace.shared.note("Voice opened after the call ended: ending it")
                appState.endVoiceForNativeCall()
                appState.keepVoiceFromHermesCallCleanup()
            }
            return
        }
        // Voice started another way while it opened: that voice is the
        // user's, so the call ends and leaves it.
        guard ownsVoice else {
            HermesCallTrace.shared.note("Voice started another way: ending the call")
            endOutgoing(id, reason: .failed)
            return
        }
        // Its preparation failed (the error is on screen): no voice to wait for.
        if !appState.isVoiceInUse, appState.errorMessage != nil, appState.errorMessage != errorBefore {
            HermesCallTrace.shared.note("Voice not prepared")
            endOutgoing(id, reason: .failed)
            return
        }
        // Off screen (locked) the sheet may not run its own auto-listen;
        // the call starts it from here, as an answered call's does.
        appState.startDeferredVoiceSheetAutoListen()
        // A ring that stood in for it is an incoming call to CallKit,
        // connected since its answer.
        if outgoing[id]?.ringsBack == false { provider?.reportOutgoingCall(with: id, connectedAt: Date()) }
        // Until the voice it opened ends, as an answered call's.
        var started = false
        let startBy = ContinuousClock.now + Self.voiceStartTimeout
        while outgoing[id] != nil, !Task.isCancelled {
            if appState.isVoiceInUse {
                started = true
                outgoing[id]?.voiceStarted = true
            } else if started || ContinuousClock.now > startBy {
                break
            }
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
        }
        guard outgoing[id] != nil else { return }
        HermesCallTrace.shared.note(started ? "Voice ended" : "Voice not in use in time")
        if !started { appState.endVoiceForNativeCall() }
        endOutgoing(id, reason: started ? .remoteEnded : .failed)
    }

    /// Whether a call push starts the call trace: not while a call is
    /// live, nor while a Siri call is on (that call keeps its trace).
    nonisolated static func pushStartsTrace(_ plan: HermesNativeCallPlan, liveCalls: Int, siriCalls: Int) -> Bool {
        plan.startsTrace && liveCalls == 0 && siriCalls == 0
    }

    /// Whether a Siri call's voice open may still end what it opened: no
    /// voice started another way since it began.
    nonisolated static func openStillOwnsVoice(_ generation: UUID, current: UUID?) -> Bool {
        current == generation
    }

    /// The call is over: its fence no longer marks anything as its own.
    /// Kept while its open may still be running, so that open's late
    /// return can still end what it opened; any end after the open has
    /// returned clears it, voice or not.
    private func releaseFence(of call: OutgoingCall) {
        guard call.voiceStarted || call.openReturned, let appState = AppStateRuntimeRegistry.shared.existing,
              Self.openStillOwnsVoice(call.generation, current: appState.hermesCallOpenGeneration) else { return }
        appState.keepVoiceFromHermesCallCleanup()
    }

    private func endOutgoing(_ id: UUID, reason: CXCallEndedReason) {
        guard let call = outgoing.removeValue(forKey: id) else { return }
        releaseFence(of: call)
        HermesCallTrace.shared.note("Call ended (\(Self.traceLabel(reason)))")
        call.work?.cancel()
        call.unanswered?.cancel()
        call.answering?.cancel()
        provider?.reportCall(with: id, endedAt: Date(), reason: reason)
        settle()
    }

    /// A tap on a Hermes call in the Phone app's Recents opens Conduit
    /// with an INStartCallIntent naming the bot it was with. Its voice
    /// starts as Siri's "Talk to Conduit" with it does: Conduit is on
    /// screen, so no CallKit call is needed. False for a call naming none
    /// of the dashboard in use's bots.
    @discardableResult
    func callBack(_ activity: NSUserActivity) -> Bool {
        guard let intent = activity.interaction?.intent as? INStartCallIntent,
              let handle = intent.contacts?.first?.personHandle?.value,
              let profile = Self.profile(calling: handle, among: ConduitProfileEntityQuery.localProfiles().map(\.id)) else {
            nativeCallsLogger.notice("Recents call back named no bot here")
            return false
        }
        PendingVoiceIntentStore.shared.enqueue(PendingVoiceLaunchPolicy.makeSiriPendingIntent(profile: profile))
        return true
    }

    /// Which of `profiles` a Hermes call in the Phone app's Recents (or a
    /// saved bot contact) names, by the address its calls ring from: the
    /// address folds case and drops characters, so it's matched, not read
    /// back. Nil for one that names none of them.
    nonisolated static func profile(calling handle: String, among profiles: [String]) -> String? {
        let address = handle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard address.hasPrefix("hermes+") else { return nil }
        return profiles.first { HermesCallerName.contactAddress(profile: $0) == address }
    }

    // MARK: Ending

    /// Conduit ends the call: CallKit hears why, and `notice` follows.
    /// `end`: how it ended when not by `notice` alone (on the Watch).
    private func finish(_ id: UUID, reason: CXCallEndedReason, notice: HermesNativeCallPlan.Notice, end: HermesCallEnd? = nil) {
        guard let call = calls.removeValue(forKey: id) else { return }
        HermesCallConnectingTone.shared.stop("call ended")
        HermesCallTrace.shared.note("Call ended (\(Self.traceLabel(reason)))")
        call.unanswered?.cancel()
        call.autoAnswer?.cancel()
        call.work?.cancel()
        endOnWatch(call)
        provider?.reportCall(with: id, endedAt: Date(), reason: reason)
        // A test call missed or declined leaves no missed call and tells
        // Hermes nothing: no chat has it.
        let test = HermesTestCall.isTest(call.target)
        post(test ? .none : notice, for: call.target)
        // Its notice is posted (or it was taken): not again for a later stop.
        if call.answered || notice != .none { noticed(call.ring?.id) }
        // It rang out, or stopped ringing, before the user picked up.
        if !test {
            report(HermesCallOutcome.of(end ?? .finished(notice), answered: call.answered), for: call.target, sentAt: call.sentAt)
        }
        settle()
    }

    /// The Apple Watch answered or declined a call that rang on both: this
    /// one stops ringing. Reported to CallKit when the push needs it
    /// (`mustReportPush`; always before iOS 26.4): a call still on the phone
    /// is reported again under its own id, which CallKit already has; any
    /// other is reported and ended at once. Where the push needs no call
    /// (`mustReport` false: an answered call is on here, or Conduit is on
    /// screen), none is reported.
    /// `recovered`: read from the relay while ringing (HermesRingSettler.follow), not a stop push.
    private func ringSettled(_ settled: HermesRingSettled, mustReport: Bool = true, recovered: Bool = false, completion: @escaping () -> Void) {
        if mustReport, provider == nil {
            ensureProvider()
        }
        let match = calls.first { $0.value.ring?.id == settled.id }
        // Kept on disk: a stop that launched Conduit afresh has no call here,
        // and still hands the Watch its session (#1780).
        let record = HermesRingRecords.entry(ringID: settled.id, in: ringRecords)
        let reason: CXCallEndedReason = settled.outcome == .answered ? .answeredElsewhere : .declinedElsewhere
        guard mustReport else {
            if let match, !match.value.answered, keepWatchAnswer(match.key, settled: settled) {
                completion()
                return
            }
            if let match, !match.value.answered {
                HermesCallTrace.shared.note(settled.outcome == .answered ? "Answered on the Watch" : "Declined on the Watch")
                finish(match.key, reason: reason, notice: settled.outcome == .answered ? .none : .missed, end: .elsewhere(settled.outcome))
            }
            if match == nil { declinedOnWatch(settled, record: record) }
            let activeCall = self.calls.values.first { $0.ring?.id == settled.id }
            if let start = settled.start,
               Self.shouldStartWatchCall(
                   hasStart: true,
                   isAnsweredHere: activeCall?.answered ?? false,
                   settlement: activeCall?.settlementResult,
                   keptFromWatch: activeCall?.keptFromWatch ?? false
               ) {
                startWatchCall(start, ringID: settled.id, ring: match?.value.ring ?? record?.ring, target: match?.value.target ?? record?.target, sentAt: match?.value.sentAt ?? record?.sentAt, recovered: recovered)
            }
            completion()
            return
        }
        guard let provider else {
            completion()
            return
        }
        let id = match?.key ?? UUID()
        let update = CXCallUpdate()
        update.remoteHandle = HermesCallerName.callHandle(profile: match?.value.target.profile ?? record?.profile)
        update.localizedCallerName = match?.value.callerName ?? record.map { Self.callerName($0.target) } ?? HermesCallerName.fallback
        update.hasVideo = false
        provider.reportNewIncomingCall(with: id, update: update) { error in
            // CallKit calls back on its own queue: the provider is read again
            // on the main actor rather than carried over from there.
            Task { @MainActor in
                if let error {
                    let code = (error as? CXErrorCodeIncomingCallError)?.code
                    // Re-reporting an already-ringing call's UUID can return
                    // callUUIDAlreadyExists; log any other failure explicitly.
                    if match == nil || code != .callUUIDAlreadyExists {
                        nativeCallsLogger.notice("ring settle CallKit report failed: \(LogRedaction.message(error), privacy: .public)")
                        HermesCallTrace.shared.note("Ring settle report failed (code \(code.map { String($0.rawValue) } ?? "unknown"))")
                    }
                }
                if match != nil, self.calls[id]?.answered == false, self.keepWatchAnswer(id, settled: settled) {
                    completion()
                    return
                }
                if match != nil {
                    // Answered here too: the race in `connect` settles it.
                    if self.calls[id]?.answered == false {
                        HermesCallTrace.shared.note(settled.outcome == .answered ? "Answered on the Watch" : "Declined on the Watch")
                        // Declined there, it leaves the same missed call a decline here does.
                        self.finish(id, reason: reason, notice: settled.outcome == .answered ? .none : .missed, end: .elsewhere(settled.outcome))
                    } else if self.calls[id] == nil, error == nil {
                        // Ended meanwhile: the report above may have rung it again.
                        self.provider?.reportCall(with: id, endedAt: Date(), reason: reason)
                    }
                } else {
                    if error == nil {
                        self.provider?.reportCall(with: id, endedAt: Date(), reason: reason)
                    }
                    self.declinedOnWatch(settled, record: record)
                }
                let activeCall = self.calls.values.first { $0.ring?.id == settled.id }
                if let start = settled.start,
                   Self.shouldStartWatchCall(
                       hasStart: true,
                       isAnsweredHere: activeCall?.answered ?? false,
                       settlement: activeCall?.settlementResult,
                       keptFromWatch: activeCall?.keptFromWatch ?? false
                   ) {
                    self.startWatchCall(start, ringID: settled.id, ring: match?.value.ring ?? record?.ring, target: match?.value.target ?? record?.target, sentAt: match?.value.sentAt ?? record?.sentAt)
                }
                completion()
            }
        }
    }

    /// The Apple Watch answered, and its link to this phone is down under
    /// its call screen: its call's start came with the stop. It's answered
    /// as if it had come over the link, and the answer (the session, or why
    /// not) goes to the relay, sealed, for the Watch to fetch. One that
    /// can't reach the relay leaves the Watch's call to fail, and one the
    /// Watch's voice refused ends there: the call is missed then, here and
    /// for Hermes (#1780).
    private func startWatchCall(_ sealedStart: String, ringID: String, ring: HermesRing?, target: ConduitNotificationTarget?, sentAt: Date?, recovered: Bool = false) {
        let log = WatchVoiceLink.shared.log
        func failed(_ why: String) {
            HermesCallTrace.shared.note("The Watch's answer couldn't be handed its session (\(why))")
            // Answered here meanwhile, or its missed call already posted: the
            // user is on the call, or has the notice.
            guard !calls.contains(where: { $0.value.ring?.id == ringID && $0.value.answered }),
                  HermesRingRecords.entry(ringID: ringID, in: ringRecords)?.handled != true else { return }
            missedOnWatch(target, ringID: ringID, sentAt: sentAt)
        }
        guard let ring else {
            log.note("watchAnswerHandoff", ["ok": false, "why": "unknownRing"])
            failed("unknownRing")
            return
        }
        // A dashboard Conduit can't read fails closed: no session is built
        // for a call it can't place on a dashboard.
        guard target?.hasMalformedDashboardID != true else {
            log.note("watchAnswerHandoff", ["ok": false, "why": "unrecognizedDashboard"])
            failed("unrecognizedDashboard")
            return
        }
        guard let key = HermesRingHandoffKey.load() else {
            log.note("watchAnswerHandoff", ["ok": false, "why": "noKey"])
            failed("noKey")
            return
        }
        guard let start = HermesRingHandoff.openStart(sealedStart, key: key, ringID: ringID) else {
            log.note("watchAnswerHandoff", ["ok": false, "why": "unreadableStart"])
            failed("unreadableStart")
            return
        }
        // The stop push and the ring's recovery read can both bring the same
        // sealed start: it's handed once. A recovery read never hands a start
        // the Watch's call already took over the link, which would prepare
        // its running call again; a stop push still does, as before, since
        // the link's answer may not have reached the Watch.
        guard Self.handsWatchStart(recovered: recovered, handedOff: handedOff.contains(ringID), startedOverLink: watchStartedRings.contains(ringID)) else {
            log.note("watchAnswerHandoff", ["ok": true, "why": "alreadyStarted"])
            return
        }
        handedOff = Array((handedOff + [ringID]).suffix(32))
        let end = BackgroundTaskHold.begin("conduit.hermesCall.watchStart")
        let startedAt = Date()
        WatchVoiceLink.shared.startAnsweredCall(start) { reply in
            guard let data = reply[WatchVoiceWire.messageKey] as? Data,
                  let sealed = try? HermesRingHandoff.seal(data, root: key, direction: .session, ringID: ringID) else {
                log.note("watchAnswerHandoff", ["ok": false, "why": "unsealable", "bytes": (reply[WatchVoiceWire.messageKey] as? Data)?.count ?? 0])
                Task { @MainActor in
                    failed("unsealable")
                    end()
                }
                return
            }
            // Refused (its voice can't start): the Watch says why and ends,
            // and the call is still missed.
            let refused: Bool
            if case .callRefused(_, _)? = try? JSONDecoder().decode(WatchVoiceWire.Message.self, from: data) { refused = true } else { refused = false }
            Task { @MainActor in
                var status = await HermesRingHandoff.store(ring, sealed: sealed)
                // No answer, a busy relay or one that faltered: once more, as
                // the kept call's store does, since a lost response may still
                // have stored it (a store replaces).
                if status == 0 || status == 429 || (500..<600).contains(status) {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    status = await HermesRingHandoff.store(ring, sealed: sealed)
                }
                log.note("watchAnswerHandoff", [
                    "ok": status == 200,
                    "status": status,
                    "bytes": sealed.count,
                    "ms": Int(Date().timeIntervalSince(startedAt) * 1000),
                ])
                if status != 200 {
                    failed("store \(status)")
                } else if refused {
                    failed("refused")
                }
                end()
            }
        }
    }

    /// The Watch answered and its call can't start: the missed call it
    /// leaves, so the user can answer it in the chat, and Hermes hears it
    /// wasn't taken. A ring this phone has no record of says only that
    /// Hermes called, and Hermes can't be told: nothing names the call.
    private func missedOnWatch(_ target: ConduitNotificationTarget?, ringID: String, sentAt: Date?) {
        HermesRingRecords.markHandled(ringID: ringID, in: ringRecords)
        post(Self.watchMissedNotice(for: target), for: target)
        report(.missed, for: target, sentAt: sentAt)
    }

    /// Declined on the Watch, with no call here to finish: Conduit was
    /// started afresh by the stop. The ring's record leaves the missed call a
    /// decline here does, and Hermes hears it was declined (#1780).
    private func declinedOnWatch(_ settled: HermesRingSettled, record: HermesRingRecords.Entry?) {
        // Taken or noticed here already (a stop sent again, or one after the
        // user answered and hung up here): nothing more.
        guard settled.by == .watch, settled.outcome == .declined, let record, record.handled != true else { return }
        HermesCallTrace.shared.note("Declined on the Watch")
        HermesRingRecords.markHandled(ringID: record.ringID, in: ringRecords)
        let target = record.target
        post(Self.watchMissedNotice(for: target), for: target)
        report(.declined, for: target, sentAt: record.sentAt)
    }

    /// The notice a call the Watch settled leaves when this phone has no
    /// call for it: the call's own, or, with no record of it or a dashboard
    /// Conduit can't read (it routes nowhere), the plain one.
    nonisolated static func watchMissedNotice(for target: ConduitNotificationTarget?) -> HermesNativeCallPlan.Notice {
        guard let target, !target.hasMalformedDashboardID else { return .unreadable }
        return .missed
    }

    // MARK: Kept from the Watch (#1204)

    /// Where this phone's audio goes that keeps a call the Watch answered
    /// here: a headset, wired or Bluetooth (AirPods), which also says the
    /// phone is near. Never the car's (there the Watch doesn't ring).
    nonisolated static let headsetPorts: Set<AVAudioSession.Port> = [.headphones, .usbAudio, .bluetoothHFP, .bluetoothA2DP, .bluetoothLE]

    nonisolated static func keepsWatchAnswer(watchControls: Bool, outputs: [AVAudioSession.Port]) -> Bool {
        watchControls && outputs.contains(where: headsetPorts.contains) && !outputs.contains(.carAudio)
    }

    /// The Watch said with its call token that it can leave an answered
    /// call on this phone's headset and control it (`callsToken`'s
    /// `phoneHeadset`); an older Watch can't.
    static let watchControlsKey = "hermesCalls.watchControlsPhoneCalls"

    /// The Watch answered a call still ringing here, with a headset on
    /// here: this phone answers its own ring instead, so the voice plays
    /// on the headset, and the Watch's call screen keeps Mute and End
    /// (HermesRingControl). Whether it does; false leaves the answer to the
    /// Watch, as before.
    private func keepWatchAnswer(_ id: UUID, settled: HermesRingSettled) -> Bool {
        // The same stop again (a repeated push): already being kept.
        if calls[id]?.keptFromWatch == true { return true }
        guard settled.outcome == .answered, let sealedStart = settled.start,
              let ring = calls[id]?.ring, calls[id]?.answered == false, !watchStartedRings.contains(ring.id),
              let key = HermesRingHandoffKey.load(),
              let start = HermesRingHandoff.openStart(sealedStart, key: key, ringID: ring.id),
              let callID = start.watchCallID else { return false }
        // The route as the call would have it.
        VoiceAudioSessionCoordinator.shared.configureForIncomingCall()
        let route = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType)
        let watchControls = UserDefaults.standard.bool(forKey: Self.watchControlsKey)
        guard Self.keepsWatchAnswer(watchControls: watchControls, outputs: route) else {
            HermesCallTrace.shared.note(route.isEmpty ? "Answered on the Watch, no audio route here yet" : "Answered on the Watch, audio here on \(HermesCallAudioRoute.describe(.sharedInstance()))")
            return false
        }
        HermesCallTrace.shared.note("Answered on the Watch with a headset on here: keeping it here")
        calls[id]?.keptFromWatch = true
        calls[id]?.unanswered?.cancel()
        calls[id]?.autoAnswer?.cancel()
        let end = BackgroundTaskHold.begin("conduit.hermesCall.keepFromWatch")
        Task {
            defer { end() }
            await self.keepFromWatch(id, ring: ring, key: key, callID: callID, sealedStart: sealedStart)
        }
        return true
    }

    private func keepFromWatch(_ id: UUID, ring: HermesRing, key: Data, callID: UInt32, sealedStart: String) async {
        let log = WatchVoiceLink.shared.log
        // A relay that can't carry the Watch's Mute and End (older than
        // 0.17) leaves the call to the Watch: its End must end this one.
        // Read first, so a mute the Watch already sent stands; written
        // only for a ring the relay lost. A relay it can't read leaves the
        // call to the Watch rather than write over what it may hold.
        var control: HermesRingControl.State?
        switch await HermesRingControl.current(ring) {
        case .state(let state): control = state
        case .gone: control = await HermesRingControl.set(ring, by: .phone, muted: false, attempts: 2)
        case .notYet, .retry: control = nil
        }
        guard let control else {
            log.note("watchAnswerKept", ["ok": false, "why": "noControl"])
            handBackToWatch(id, ring: ring, sealedStart: sealedStart)
            return
        }
        guard calls[id] != nil else {
            // Ended here meanwhile: so is the Watch's.
            _ = await HermesRingControl.set(ring, by: .phone, ended: true, attempts: 5)
            return
        }
        do {
            try await callController.request(CXTransaction(action: CXAnswerCallAction(call: id)))
        } catch {
            log.note("watchAnswerKept", ["ok": false, "why": "answer", "error": error.localizedDescription])
            handBackToWatch(id, ring: ring, sealedStart: sealedStart)
            return
        }
        // Muted or ended on the Watch already: so is this call, and an
        // ended one needs no call screen there.
        if control.seq > 0 { await watchControlChanged(id, state: control) }
        guard !control.ended, calls[id] != nil else { return }
        // The Watch's start waits on this, for its call screen to control
        // this call.
        guard let data = try? JSONEncoder().encode(WatchVoiceWire.Message.callOnPhone(callID: callID)),
              let sealed = try? HermesRingHandoff.seal(data, root: key, direction: .session, ringID: ring.id) else { return }
        // The Watch can only hear it this way while it's on its call screen.
        var status = 0
        for attempt in 1...3 {
            status = await HermesRingHandoff.store(ring, sealed: sealed)
            let retryable = status == 0 || status == 429 || (500..<600).contains(status)
            guard retryable, attempt < 3, calls[id] != nil else { break }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        log.note("watchAnswerKept", ["ok": status == 200, "status": status])
        guard calls[id] != nil else { return }
        calls[id]?.following = Task {
            await HermesRingControl.follow(ring, after: control.seq, rewrite: {
                // The relay restarted: this call's mute again, or its end.
                guard let call = self.calls[id] else { return await HermesRingControl.set(ring, by: .phone, ended: true, attempts: 5) != nil }
                return await HermesRingControl.set(ring, by: .phone, muted: call.controlMuted, attempts: 5) != nil
            }, changed: { state in
                await self.watchControlChanged(id, state: state)
            })
        }
    }

    /// Whether the call answering this ring is kept here from the Watch's
    /// answer: a Watch start for it gets `callOnPhone`, never a session.
    func keepsWatchAnswer(ringID: String) -> Bool {
        calls.values.contains { $0.keptFromWatch && $0.ring?.id == ringID }
    }

    /// Rings whose sealed start this phone is handing the Watch, or handed
    /// it: a second stop for the same ring starts nothing again.
    private var handedOff: [String] = []
    /// Rings whose Watch call already started over the link: never kept
    /// here after that, or both would answer.
    private var watchStartedRings: [String] = []

    func startedOnWatch(ringID: String) {
        guard !watchStartedRings.contains(ringID) else { return }
        watchStartedRings = Array((watchStartedRings + [ringID]).suffix(16))
    }

    /// Kept from the Watch, then couldn't be: the Watch takes the call, as
    /// when it answers with no headset here.
    private func handBackToWatch(_ id: UUID, ring: HermesRing, sealedStart: String) {
        guard let call = calls[id], !call.answered else { return }
        HermesCallTrace.shared.note("Couldn't keep it here: the Watch takes it")
        calls[id]?.keptFromWatch = false
        finish(id, reason: .answeredElsewhere, notice: .none, end: .elsewhere(.answered))
        startWatchCall(sealedStart, ringID: ring.id, ring: ring, target: call.target, sentAt: call.sentAt)
    }

    /// The Watch's Mute or End, for a call kept from its answer.
    private func watchControlChanged(_ id: UUID, state: HermesRingControl.State) async {
        guard calls[id]?.keptFromWatch == true else { return }
        if state.ended {
            calls[id]?.controlEnded = true
            HermesCallTrace.shared.note("Ended on the Watch")
            try? await callController.request(CXTransaction(action: CXEndCallAction(call: id)))
            return
        }
        guard calls[id]?.controlMuted != state.muted else { return }
        calls[id]?.controlMuted = state.muted
        HermesCallTrace.shared.note(state.muted ? "Muted on the Watch" : "Unmuted on the Watch")
        try? await callController.request(CXTransaction(action: CXSetMutedCallAction(call: id, muted: state.muted)))
    }

    /// Muted or unmuted here: the Watch's call screen hears it.
    private func muteOnWatch(_ id: UUID, muted: Bool) {
        guard let call = calls[id], call.keptFromWatch, let ring = call.ring, call.controlMuted != muted else { return }
        calls[id]?.controlMuted = muted
        let end = BackgroundTaskHold.begin("conduit.hermesCall.muteOnWatch")
        Task {
            defer { end() }
            // Until it lands, or a newer mute or the call's end takes over.
            var rounds = 0
            while self.calls[id]?.controlMuted == muted {
                if await HermesRingControl.set(ring, by: .phone, muted: muted, attempts: 5) != nil { return }
                rounds += 1
                if rounds == 1 { HermesCallTrace.shared.note("The Watch didn't hear the \(muted ? "mute" : "unmute") yet") }
                guard rounds < 12 else { return }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    /// The call's voice was muted or unmuted by its own controls in
    /// Conduit (the call screen's Mute, the minimised bar, Classic's
    /// microphone): the Watch hears it, and CallKit's Mute shows it.
    private func inAppMuteChanged(_ id: UUID, muted: Bool?) {
        guard let muted, let call = calls[id], call.keptFromWatch else { return }
        let before = call.inAppMuted
        calls[id]?.inAppMuted = muted
        // Its first reading counts only as a mute (made before the voice
        // was in use): the voice may not show a mute from the Watch yet.
        guard before.map({ $0 != muted }) ?? muted, call.controlMuted != muted else { return }
        HermesCallTrace.shared.note(muted ? "Muted in Conduit" : "Unmuted in Conduit")
        muteOnWatch(id, muted: muted)
        callController.request(CXTransaction(action: CXSetMutedCallAction(call: id, muted: muted))) { _ in }
    }

    /// A call kept from the Watch's answer ended here: so does the Watch's.
    private func endOnWatch(_ call: Call) {
        guard call.keptFromWatch, let ring = call.ring else { return }
        call.following?.cancel()
        guard !call.controlEnded else { return }
        let end = BackgroundTaskHold.begin("conduit.hermesCall.endOnWatch")
        Task {
            _ = await HermesRingControl.set(ring, by: .phone, ended: true, attempts: 10)
            end()
        }
    }

    /// The call a Watch call answers (designs/hermes-calls-watch.md), kept
    /// from its push. A phone call still ringing for it is left for the
    /// relay's stop, which comes as a VoIP push: ended here first, that push
    /// would have to show a call of its own and end it at once, and iOS has
    /// killed Conduit in the background for that. It stops here after
    /// `watchStopWait`, in case the relay's word never comes.
    func answeredOnWatch(ringID: String) -> ConduitNotificationTarget? {
        if let match = calls.first(where: { $0.value.ring?.id == ringID }), !match.value.answered {
            let id = match.key
            HermesCallTrace.shared.note("Answered on the Watch, waiting for the relay's stop")
            match.value.unanswered?.cancel()
            match.value.autoAnswer?.cancel()
            calls[id]?.unanswered = Task {
                do { try await Task.sleep(for: Self.watchStopWait) } catch { return }
                guard self.calls[id]?.answered == false else { return }
                HermesCallTrace.shared.note("Answered on the Watch, no stop from the relay")
                self.finish(id, reason: .answeredElsewhere, notice: .none, end: .elsewhere(.answered))
            }
        }
        guard let target = HermesRingRecords.entry(ringID: ringID, in: ringRecords)?.target else { return nil }
        // A dashboard Conduit can't read fails closed: the call isn't run on
        // the one open here.
        guard !target.hasMalformedDashboardID else {
            HermesCallTrace.shared.note("Answered on the Watch, for a dashboard Conduit can't read")
            return nil
        }
        return target
    }

    /// Tells the relay how this phone settled the ring, with the time to
    /// finish if Conduit goes back to the background meanwhile.
    @discardableResult
    private func settleRing(_ ring: HermesRing, outcome: HermesRingOutcome) -> Task<HermesRingSettleResult, Never> {
        let end = BackgroundTaskHold.begin("conduit.hermesCall.settle")
        return Task {
            let result = await HermesRingSettler.settle(ring, by: .phone, outcome: outcome)
            end()
            return result
        }
    }

    /// What a hang-up of an answered call says, timed from the answer: a
    /// call hung up before its voice started never spoke (a slow chat open
    /// left it silent, 2026-12-03).
    nonisolated static func hangUpNote(voiceStarted: Bool) -> String {
        voiceStarted ? "Hung up" : "Hung up before the call's voice started"
    }

    /// Whether call audio coming on (late, or back) restarts the connecting
    /// tone for a call: answered, its voice not started. An answered call
    /// always has its work running until it ends and leaves `calls`; the
    /// tone itself stays off once the voice is opening (`voiceOpening`).
    nonisolated static func audioRestartsConnectingTone(answered: Bool, voiceStarted: Bool) -> Bool {
        answered && !voiceStarted
    }

    /// The user declined or hung up in CallKit.
    private func end(_ action: CXEndCallAction) {
        if let call = outgoing.removeValue(forKey: action.callUUID) {
            HermesCallTrace.shared.note(call.ringsBack && !call.answered ? "Declined" : "Hung up")
            call.work?.cancel()
            call.unanswered?.cancel()
            call.answering?.cancel()
            action.fulfill()
            // Only the voice this call opened, or the open still running.
            if let appState = AppStateRuntimeRegistry.shared.existing,
               call.voiceStarted || Self.openStillOwnsVoice(call.generation, current: appState.hermesCallOpenGeneration) {
                appState.endVoiceForNativeCall()
            }
            releaseFence(of: call)
            settle()
            return
        }
        guard let call = calls.removeValue(forKey: action.callUUID) else {
            action.fulfill()
            return
        }
        HermesCallConnectingTone.shared.stop("hung up")
        HermesCallTrace.shared.note(
            call.answered ? Self.hangUpNote(voiceStarted: call.voiceStarted) : "Declined",
            since: call.answered ? call.answeredAt : nil
        )
        call.unanswered?.cancel()
        call.autoAnswer?.cancel()
        call.work?.cancel()
        endOnWatch(call)
        action.fulfill()
        // Declined here: the Apple Watch stops ringing too.
        if !call.answered, let ring = call.ring { settleRing(ring, outcome: .declined) }
        if call.answered {
            endVoice(of: call.target)
        } else {
            post(.missed, for: call.target)
        }
        noticed(call.ring?.id)
        report(HermesCallOutcome.of(.declined, answered: call.answered), for: call.target, sentAt: call.sentAt)
        settle()
    }

    private static func traceLabel(_ reason: CXCallEndedReason) -> String {
        switch reason {
        case .failed: return "failed"
        case .remoteEnded: return "ended by Conduit"
        case .unanswered: return "unanswered"
        case .answeredElsewhere: return "answered elsewhere"
        case .declinedElsewhere: return "declined elsewhere"
        @unknown default: return "reason \(reason.rawValue)"
        }
    }

    private func observeRoute() {
        stopObservingRoute()
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            // On main: the block's assumeIsolated depends on it.
            queue: .main
        ) { note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                .flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            MainActor.assumeIsolated {
                HermesCallTrace.shared.note(
                    "Audio route: \(HermesCallAudioRoute.describe(.sharedInstance())) (\(HermesCallAudioRoute.describe(reason)))"
                )
                // The call screen's Speaker button follows the route.
                VoiceAudioSessionCoordinator.shared.nativeCallRouteChanged()
            }
        }
        volumeObservation = AVAudioSession.sharedInstance().observe(\.outputVolume) { [weak self] _, _ in
            Task { @MainActor in self?.volumeChanged() }
        }
    }

    /// One step once the buttons settle, not one for every press.
    private func volumeChanged() {
        volumeNote?.cancel()
        volumeNote = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            HermesCallTrace.shared.note("Volume: \(HermesCallAudioRoute.volume(.sharedInstance()))")
        }
    }

    private func stopObservingRoute() {
        volumeObservation?.invalidate()
        volumeObservation = nil
        volumeNote?.cancel()
        volumeNote = nil
        guard let routeObserver else { return }
        NotificationCenter.default.removeObserver(routeObserver)
        self.routeObserver = nil
    }

    private func settle() {
        guard calls.isEmpty, outgoing.isEmpty else { return }
        stopObservingRoute()
        VoiceAudioSessionCoordinator.shared.nativeCallEnded()
        AppStateRuntimeRegistry.shared.existing?.setNativeHermesCallActive(false)
    }

    /// The user didn't pick up: the host that placed the call hears so,
    /// now if it can be reached, else once it's connected again. Timed from
    /// when the relay sent it: one that reached an offline phone hours
    /// later was placed then, not now.
    private func report(_ outcome: HermesCallOutcome?, for target: ConduitNotificationTarget?, sentAt: Date?) {
        // A test call (Settings' Try a test call) tells Hermes nothing, on
        // every path: decline, reset, busy, late or CallKit refusing it.
        guard !HermesTestCall.isTest(target) else { return }
        guard let outcome, let target,
              let entry = HermesCallOutcomeOutbox.Entry(outcome, target: target, at: sentAt ?? Date()) else { return }
        #if DEBUG
        if endsForTesting != nil {
            endsForTesting?.outcomes.append(entry)
            return
        }
        #endif
        HermesCallOutcomeOutbox.record(entry, in: .standard)
        AppStateRuntimeRegistry.shared.existing?.deliverHermesCallOutcomes()
    }

    private func post(_ notice: HermesNativeCallPlan.Notice, for target: ConduitNotificationTarget?) {
        // Nor does it leave a missed call: its chat doesn't exist, and
        // Settings already says what happened.
        guard !HermesTestCall.isTest(target) else { return }
        let request: UNNotificationRequest?
        switch notice {
        case .none: request = nil
        case .missed: request = target.flatMap { HermesCallNotifications.callRequest(for: $0, missed: true, callerName: Self.profileName($0)) }
        case .talk: request = target.flatMap { HermesCallNotifications.callRequest(for: $0, missed: false, callerName: Self.profileName($0)) }
        case .busy: request = target.flatMap { HermesCallNotifications.callRequest(for: $0, missed: true, callerName: Self.profileName($0)) }
        case .unreadable: request = HermesCallNotifications.unreadableMissedCallRequest()
        }
        guard let request else { return }
        #if DEBUG
        if endsForTesting != nil {
            endsForTesting?.notices.append(request)
            return
        }
        #endif
        // A stop that launched Conduit may be all that keeps it running: the
        // notice is posted before iOS can suspend it.
        let end = BackgroundTaskHold.begin("conduit.hermesCall.notice")
        Task { @MainActor in
            await HermesCallNotifications.post(request)
            end()
        }
    }
}

// MARK: - PushKit

extension HermesNativeCalls: PKPushRegistryDelegate {
    private nonisolated static func hex(_ token: Data) -> String {
        token.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) {
        let token = Self.hex(pushCredentials.token)
        MainActor.assumeIsolated {
            guard registry === self.registry, self.isRinging else { return }
            PushNotificationService.shared.updateVoIPToken(token)
        }
    }

    nonisolated func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
        MainActor.assumeIsolated {
            guard registry === self.registry, self.isRinging else { return }
            PushNotificationService.shared.updateVoIPToken(nil)
        }
    }

    /// iOS 26.4+ calls this one instead, saying whether the push needs a
    /// CallKit call (`mustReportPush` says when that holds): one that can't
    /// ring here and needn't be reported shows none.
    @available(iOS 26.4, *)
    nonisolated func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingVoIPPushWith payload: PKPushPayload, metadata: PKVoIPPushMetadata, withCompletionHandler completion: @escaping @Sendable () -> Void) {
        let userInfo = payload.dictionaryPayload
        let systemRequires = metadata.mustReport
        MainActor.assumeIsolated {
            let mustReport = Self.mustReportPush(
                systemRequires: systemRequires,
                onScreen: PhoneScenePresence.isInForeground,
                onACall: self.calls.values.contains(where: \.answered)
                    // One iOS had the bot ring back for only rings until it's answered.
                    || self.outgoing.values.contains { $0.answered || !$0.ringsBack }
            )
            self.receive(userInfo, mustReport: mustReport, completion: completion)
        }
    }

    nonisolated func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload, for type: PKPushType, completion: @escaping () -> Void) {
        let userInfo = payload.dictionaryPayload
        // The registry delivers on the main queue; the call is reported
        // before this returns.
        MainActor.assumeIsolated {
            self.receive(userInfo, completion: completion)
        }
    }
}

// MARK: - CallKit

extension HermesNativeCalls: CXProviderDelegate {
    nonisolated func providerDidReset(_ provider: CXProvider) {
        MainActor.assumeIsolated { self.reset() }
    }

    /// CallKit reset: every call it had ends, each leaving its trace.
    private func reset() {
        HermesCallTrace.shared.note("CallKit reset")
        HermesCallConnectingTone.shared.stop("CallKit reset")
        let answered = self.calls.values.filter(\.answered).map(\.target)
        for call in self.calls.values {
            call.unanswered?.cancel()
            call.autoAnswer?.cancel()
            call.work?.cancel()
            self.endOnWatch(call)
            // A call still ringing leaves its trace, as on every other end.
            if !call.answered { self.post(.missed, for: call.target) }
            self.noticed(call.ring?.id)
            self.report(HermesCallOutcome.of(.reset, answered: call.answered), for: call.target, sentAt: call.sentAt)
        }
        self.calls = [:]
        let ended = Array(self.outgoing.values)
        for call in ended {
            call.work?.cancel()
            call.unanswered?.cancel()
            call.answering?.cancel()
        }
        self.outgoing = [:]
        if !ended.isEmpty { AppStateRuntimeRegistry.shared.existing?.endVoiceForNativeCall() }
        for call in ended { self.releaseFence(of: call) }
        self.audioActive = false
        VoiceAudioSessionCoordinator.shared.nativeCallAudioDeactivated()
        self.stopObservingRoute()
        NotificationCenter.default.post(name: .hermesCallAudioDeactivated, object: nil)
        self.resumeAudioWaiters()
        for target in answered { self.endVoice(of: target) }
        self.settle()
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        MainActor.assumeIsolated { self.answer(action) }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        MainActor.assumeIsolated { self.startOutgoing(action) }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        MainActor.assumeIsolated { self.end(action) }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        MainActor.assumeIsolated {
            guard self.calls[action.callUUID]?.answered == true || self.outgoing[action.callUUID] != nil else {
                action.fail()
                return
            }
            AppStateRuntimeRegistry.shared.existing?.setVoiceMutedForNativeCall(action.isMuted)
            action.fulfill()
            self.muteOnWatch(action.callUUID, muted: action.isMuted)
        }
    }

    nonisolated func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        MainActor.assumeIsolated {
            HermesCallTrace.shared.note("CallKit audio on")
            VoiceAudioSessionCoordinator.shared.nativeCallAudioActivated()
            HermesCallTrace.shared.note("Audio route: \(HermesCallAudioRoute.describe(audioSession))")
            // CallKit holds one call at a time here (maximumCallGroups 1,
            // and a second push plans `.busy`), so the answered call is
            // the one whose audio this is.
            // A call answered by itself (issue 3421) goes on the speaker
            // once, when it would start on the earpiece: headphones, a car
            // or a Bluetooth speaker keep it, and audio coming back later
            // leaves wherever the user put it.
            if let started = self.outgoing.first(where: { $0.value.movesToSpeaker })?.key {
                self.outgoing[started]?.movesToSpeaker = false
                if VoiceAudioSessionCoordinator.shared.isNativeCallOnEarpiece {
                    HermesCallTrace.shared.note("Started from Siri: on the speaker")
                    VoiceAudioSessionCoordinator.shared.setNativeCallSpeaker(true)
                }
            }
            // "Start on the speaker" moves an answered call the same way.
            if let answered = self.calls.first(where: { $0.value.answered && ($0.value.answeredItself || $0.value.startsOnSpeaker) }) {
                let note = Self.speakerMoveNote(answeredItself: answered.value.answeredItself, startsOnSpeaker: answered.value.startsOnSpeaker)
                self.calls[answered.key]?.answeredItself = false
                self.calls[answered.key]?.startsOnSpeaker = false
                if let note, VoiceAudioSessionCoordinator.shared.isNativeCallOnEarpiece {
                    HermesCallTrace.shared.note(note)
                    VoiceAudioSessionCoordinator.shared.setNativeCallSpeaker(true)
                }
            }
            self.audioActive = true
            // Audio that came on late (after connect's wait) or came back
            // while the call still opens: the tone resumes until its voice
            // opens. Once the voice is opening, it never starts again.
            if self.calls.values.contains(where: { Self.audioRestartsConnectingTone(answered: $0.answered, voiceStarted: $0.voiceStarted) }) {
                HermesCallConnectingTone.shared.start()
            }
            self.observeRoute()
            self.resumeAudioWaiters()
            NotificationCenter.default.post(name: .hermesCallAudioActivated, object: nil)
            AppStateRuntimeRegistry.shared.existing?.hermesCallAudioActivated()
        }
    }

    nonisolated func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        MainActor.assumeIsolated {
            HermesCallConnectingTone.shared.stop("call audio off")
            HermesCallTrace.shared.note("CallKit audio off")
            VoiceAudioSessionCoordinator.shared.nativeCallAudioDeactivated()
            self.audioActive = false
            self.stopObservingRoute()
            NotificationCenter.default.post(name: .hermesCallAudioDeactivated, object: nil)
        }
    }

    nonisolated func provider(_ provider: CXProvider, timedOutPerforming action: CXAction) {
        action.fail()
    }
}

extension Notification.Name {
    /// CallKit gave a call from Hermes its audio: at the answer, or back
    /// after an interruption. Under CallKit the system's interruption end
    /// isn't promised, so voice an interruption paused resumes on this.
    /// Answered in the car, CallKit's audio can also come on after the
    /// call's voice started on a session Conduit activated itself (#1145).
    static let hermesCallAudioActivated = Notification.Name("conduit.hermesCall.audioActivated")
    /// CallKit took the call's audio back (an interruption, or the call
    /// ending): nothing plays or records until it's activated again.
    static let hermesCallAudioDeactivated = Notification.Name("conduit.hermesCall.audioDeactivated")
}

/// Where a call's audio goes, in a call trace's words.
enum HermesCallAudioRoute {
    static func describe(_ session: AVAudioSession) -> String {
        let outputs = session.currentRoute.outputs.map { describe($0.portType) }
        let speakerDefault = session.categoryOptions.contains(.defaultToSpeaker) ? ", speaker by default" : ""
        return (outputs.isEmpty ? "no output" : outputs.joined(separator: " + ")) + speakerDefault
            + ", \(describe(session.mode)), volume \(volume(session))"
    }

    /// The volume buttons' level, as a percentage.
    static func volume(_ session: AVAudioSession) -> String {
        percent(session.outputVolume)
    }

    static func percent(_ level: Float) -> String {
        "\(Int((min(max(level, 0), 1) * 100).rounded()))%"
    }

    static func describe(_ mode: AVAudioSession.Mode) -> String {
        switch mode {
        case .voiceChat: return "voice chat"
        case .videoChat: return "video chat"
        case .default: return "default mode"
        case .spokenAudio: return "spoken audio"
        default: return mode.rawValue
        }
    }

    static func describe(_ port: AVAudioSession.Port) -> String {
        switch port {
        case .builtInSpeaker: return "Speaker"
        case .builtInReceiver: return "Earpiece"
        case .headphones: return "Headphones"
        case .bluetoothHFP, .bluetoothA2DP, .bluetoothLE: return "Bluetooth"
        case .carAudio: return "CarPlay"
        default: return port.rawValue
        }
    }

    static func describe(_ reason: AVAudioSession.RouteChangeReason?) -> String {
        switch reason {
        case .newDeviceAvailable?: return "device added"
        case .oldDeviceUnavailable?: return "device removed"
        case .categoryChange?: return "category"
        case .override?: return "override"
        case .wakeFromSleep?: return "wake"
        case .noSuitableRouteForCategory?: return "no route"
        case .routeConfigurationChange?: return "configuration"
        default: return "other"
        }
    }
}

// MARK: - Ring records

/// Each ring's call, kept on disk for `life` (#1780): a Watch that answers sends its start with the relay's stop, a
/// VoIP push that can launch Conduit afresh when the ringing app was quit
/// or killed meanwhile. The record lets that launch store the Watch call's
/// session as a running one would, open it on the calling profile, and say
/// the call was missed when it can't. The ring's token only settles and
/// hands off this ring, which the relay forgets within the same ten minutes.
struct HermesRingRecords: Codable, Equatable {
    struct Entry: Codable, Equatable {
        var ringID: String
        var token: String
        var url: URL
        var at: Date
        /// When the relay sent the call, for the outcome Hermes hears.
        var sentAt: Date?
        var profile: String?
        var profileName: String?
        var sessionID: String
        var durableSessionID: String?
        var dashboard: String?
        var hasMalformedDashboardID: Bool
        var relayGatewayID: String?
        var callID: String
        var kind: String?
        var title: String?
        var sessionIDs: [String]
        var reason: String?
        /// A scheduled job's run placed it (HermesCallRequest.scheduled);
        /// nil in a record an older build kept.
        var scheduled: Bool? = nil
        /// Taken here, or its missed call posted: a later stop for the ring
        /// (sent again, or after the call here ended) leaves no second one.
        var handled: Bool? = nil

        /// Nil for a push that isn't a call.
        init?(ring: HermesRing, target: ConduitNotificationTarget, sentAt: Date? = nil, at: Date) {
            guard let call = target.call else { return nil }
            ringID = ring.id
            token = ring.token
            url = ring.url
            self.at = at
            self.sentAt = sentAt
            profile = target.profile
            profileName = target.profileName
            sessionID = target.sessionId
            durableSessionID = target.durableSessionID
            dashboard = target.dashboardID?.uuidString
            hasMalformedDashboardID = target.hasMalformedDashboardID
            relayGatewayID = target.relayGatewayID
            callID = call.id
            kind = call.kind?.rawValue
            title = call.title
            sessionIDs = call.sessionIDs
            reason = call.reason
            scheduled = call.scheduled ? true : nil
        }

        var ring: HermesRing { HermesRing(id: ringID, token: token, url: url) }

        var target: ConduitNotificationTarget {
            ConduitNotificationTarget(
                profile: profile,
                profileName: profileName,
                sessionId: sessionID,
                durableSessionID: durableSessionID,
                dashboardID: dashboard.flatMap(UUID.init(uuidString:)),
                hasMalformedDashboardID: hasMalformedDashboardID,
                relayGatewayID: relayGatewayID,
                type: HermesCallRequest.type,
                call: HermesCallRequest(
                    id: callID,
                    kind: kind.flatMap(HermesCallRequest.Kind.init(rawValue:)),
                    title: title,
                    sessionIDs: sessionIDs,
                    reason: reason,
                    scheduled: scheduled == true
                )
            )
        }
    }

    static let storageKey = "conduit.hermesRingRecords.v1"
    /// How long a ringing call's record is kept for a Watch call that
    /// answers it: as long as the relay keeps its ring.
    static let life: TimeInterval = 600
    /// Rings come one at a time: a handful covers any burst of them.
    static let maximumEntries = 8

    var entries: [Entry] = []

    mutating func add(_ entry: Entry) {
        var entry = entry
        // A push sent again keeps what was already done for its ring.
        if entries.contains(where: { $0.ringID == entry.ringID && $0.handled == true }) { entry.handled = true }
        entries.removeAll { $0.ringID == entry.ringID }
        entries.append(entry)
        if entries.count > Self.maximumEntries { entries.removeFirst(entries.count - Self.maximumEntries) }
    }

    mutating func prune(now: Date, life: TimeInterval = Self.life) {
        entries.removeAll { now.timeIntervalSince($0.at) >= life || $0.at.timeIntervalSince(now) > life }
    }

    func entry(ringID: String) -> Entry? { entries.last { $0.ringID == ringID } }

    /// Whether a ring was handled, kept with it; false with no record.
    @discardableResult
    mutating func markHandled(ringID: String) -> Bool {
        guard let index = entries.lastIndex(where: { $0.ringID == ringID }) else { return false }
        entries[index].handled = true
        return true
    }

    static func load(from defaults: UserDefaults, now: Date = Date()) -> HermesRingRecords {
        guard let data = defaults.data(forKey: storageKey),
              var records = try? JSONDecoder().decode(HermesRingRecords.self, from: data) else { return HermesRingRecords() }
        let count = records.entries.count
        records.prune(now: now)
        // An outlived ring's token goes from disk too, not at the next ring.
        if records.entries.count != count { records.store(in: defaults) }
        return records
    }

    func store(in defaults: UserDefaults) {
        if entries.isEmpty {
            defaults.removeObject(forKey: Self.storageKey)
        } else if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    /// Keeps `entry`, dropping any that outlived the ring.
    static func record(_ entry: Entry, in defaults: UserDefaults, now: Date = Date()) {
        var records = load(from: defaults, now: now)
        records.add(entry)
        records.store(in: defaults)
    }

    /// Notes the ring as taken or noticed here, on disk, so a relaunch
    /// knows it too.
    static func markHandled(ringID: String, in defaults: UserDefaults, now: Date = Date()) {
        var records = load(from: defaults, now: now)
        guard records.entry(ringID: ringID)?.handled != true, records.markHandled(ringID: ringID) else { return }
        records.store(in: defaults)
    }

    /// The ring's record, while the relay keeps the ring.
    static func entry(ringID: String, in defaults: UserDefaults, now: Date = Date()) -> Entry? {
        load(from: defaults, now: now).entry(ringID: ringID)
    }
}

#if DEBUG
/// Each way a call ends, for tests (issue 4051). `endsForTesting` should be
/// set first, so nothing is posted or written.
extension HermesNativeCalls {
    /// A call ringing here, as CallKit reported it.
    func ringForTesting(_ target: ConduitNotificationTarget) -> UUID {
        let id = UUID()
        calls[id] = Call(target: target)
        return id
    }

    /// The user declined it in CallKit.
    func declineForTesting(_ id: UUID) {
        end(CXEndCallAction(call: id))
    }

    /// CallKit reset with every call it had.
    func resetForTesting() {
        reset()
    }

    /// It rang out unanswered, or stopped another way `finish` ends it.
    func finishForTesting(_ id: UUID, reason: CXCallEndedReason, notice: HermesNativeCallPlan.Notice) {
        finish(id, reason: reason, notice: notice)
    }

    /// A push that never rang: busy in a call, late, or a repeat.
    func endedAtOnceForTesting(_ plan: HermesNativeCallPlan, target: ConduitNotificationTarget) {
        endedAtOnce(plan, target: target, sentAt: nil, ringID: nil)
    }

    /// CallKit refused to show it.
    func refusedForTesting(_ plan: HermesNativeCallPlan, target: ConduitNotificationTarget, error: Error) {
        let id = UUID()
        calls[id] = Call(target: target)
        reported(id, plan: plan, traced: false, target: target, sentAt: nil, ring: nil, error: error)
    }
}
#endif

/// Whether opening a phone-answered call's voice waits for its ring's settle
/// (the answer's POST to the relay, up to its timeout). Only a Watch can
/// have answered first (its 409), so with the Watch session up and no Watch
/// paired voice doesn't wait; a session not up yet (a cold launch) counts
/// as maybe paired. By XRGC-Digital (#4571).
enum HermesRingSettleWait {
    static func awaitsSettle(watchSessionActivated: Bool, watchPaired: Bool) -> Bool {
        !watchSessionActivated || watchPaired
    }
}
