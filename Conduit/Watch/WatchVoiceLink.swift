//
//  WatchVoiceLink.swift
//  Conduit
//
//  The iPhone end of Apple Watch voice (designs/apple-watch-voice-direct.md
//  and apple-watch-gpt-live.md). The Watch runs its call itself; this side
//  answers its WatchConnectivity messages: the call's setup, single-use
//  tokens, tool calls, job polls and grant renewals go to the broker
//  (WatchDirectBroker), and the Watch's log lines to the call log.
//

import Combine
import Foundation
import UIKit
import WatchConnectivity

@MainActor
final class WatchVoiceLink: ObservableObject {
    static let shared = WatchVoiceLink()

    @Published private(set) var isActivated = false
    @Published private(set) var isPaired = false
    @Published private(set) var isWatchAppInstalled = false
    @Published private(set) var isReachable = false

    /// The Watch session's state read from WatchConnectivity now, not the
    /// copies above, which a change reaches only once its delegate call
    /// hops to the main actor: a call deciding whether a Watch may have
    /// answered reads this.
    var liveSessionState: (activated: Bool, paired: Bool) {
        guard WCSession.isSupported() else { return (true, false) }
        let session = WCSession.default
        let activated = session.activationState == .activated
        return (activated, activated && session.isPaired)
    }

    let log = WatchPhoneCallLog.shared
    /// Sets up and serves the Watch's calls.
    private(set) lazy var direct = WatchDirectBroker(link: self)
    private let proxy = PhoneWatchSessionProxy()
    /// What the Watch app should show from this phone, and what it was
    /// last sent.
    private(set) var context: WatchPhoneContext?
    private var sharedContext: WatchPhoneContext?

    /// Pure tracking of what `WCSession.updateApplicationContext` last took,
    /// reset whenever the paired Watch is switched, unpaired, or loses the
    /// Watch app so the next reachable Watch receives the full context.
    struct ContextSyncState: Equatable {
        private(set) var context: WatchPhoneContext?
        private(set) var sharedContext: WatchPhoneContext?

        mutating func setContext(_ context: WatchPhoneContext) {
            self.context = context
        }

        mutating func resetShared() {
            sharedContext = nil
        }

        /// Returns the context to push when `activated && paired && watchAppInstalled`
        /// and it differs from `sharedContext`. Resets `sharedContext` whenever
        /// the Watch is not paired or the Watch app is not installed.
        mutating func nextContextToSend(activated: Bool, paired: Bool, watchAppInstalled: Bool) -> WatchPhoneContext? {
            if !paired || !watchAppInstalled {
                sharedContext = nil
                return nil
            }
            guard activated, let context, context != sharedContext else { return nil }
            return context
        }

        mutating func markShared(_ context: WatchPhoneContext) {
            sharedContext = context
        }
    }

    private var contextSync = ContextSyncState()

    private init() {}

    func activate() {
        guard WCSession.isSupported() else { return }
        proxy.link = self
        WCSession.default.delegate = proxy
        WCSession.default.activate()
    }

    /// Memory-off confirmations that came before the session was up.
    private var unsentConfirmations: [UUID] = []

    /// Immediate propagation is best effort. Server revocation does not
    /// depend on this device-to-device link being available. The host's
    /// confirmation is sent once, so it's queued too: a Watch out of reach
    /// would otherwise say it's still syncing until the call ends (issue
    /// 5179). The Watch takes it twice as it does once.
    static func turnOffMemory(_ ticket: UUID, confirmed: Bool = false) {
        guard WCSession.isSupported() else { return }
        guard WCSession.default.activationState == .activated else {
            // The session isn't up yet: the confirmation goes once it is.
            if confirmed { shared.unsentConfirmations.append(ticket) }
            return
        }
        let message = WatchVoiceWire.encode(.memoryOff(ticket: ticket, confirmed: confirmed))
        if confirmed { WCSession.default.transferUserInfo(message) }
        guard WCSession.default.isReachable else { return }
        WCSession.default.sendMessage(message, replyHandler: nil, errorHandler: { _ in })
    }

    /// The app's state, for the call log.
    static var appStateName: String {
        switch UIApplication.shared.applicationState {
        case .active: return "active"
        case .inactive: return "inactive"
        case .background: return "background"
        @unknown default: return "unknown"
        }
    }

    /// A Watch call answering a call from Hermes, whose start came through
    /// the relay (HermesNativeCalls): the Watch's link to this phone is
    /// down under its call screen. Served as if it had come over the link,
    /// so the same start arriving over it gets the same answer.
    func startAnsweredCall(_ start: WatchVoiceWire.Message, reply: @escaping ([String: Any]) -> Void) {
        direct.handle(start, reply: reply)
    }

    /// Which Watch voices can start, and whether calls from Hermes ring
    /// this phone (WatchCallVoices): the session's application context,
    /// which the Watch reads whenever it runs next. Sent once the session
    /// is up and the Watch app installed.
    func share(_ context: WatchPhoneContext) {
        var context = context
        context.guests = guests ?? lastSent?.guests
        self.context = context
        contextSync.setContext(context)
        sendContext()
    }

    /// The owners a guest turned the Watch on for; nil until this launch has read them.
    private var guests: [WatchGuestOffer]?

    /// What the Watch was last sent, from an earlier launch too.
    private var lastSent: WatchPhoneContext? {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return nil }
        return WatchPhoneContext.decode(WCSession.default.applicationContext)
    }

    /// Guest access changed. The rest of the context stays as it was.
    func shareGuests(_ offers: [WatchGuestOffer]) {
        guard guests != offers else { return }
        guests = offers
        resendGuests()
    }

    /// Conduit here only has guest access: the Watch shows no dashboard's bots or calls. The
    /// next context a dashboard shares ends it.
    func shareGuestOnly(accent: String) {
        var only = WatchPhoneContext(accent: accent)
        only.guests = guests ?? lastSent?.guests
        only.guestOnly = true
        context = only
        contextSync.setContext(only)
        sendContext()
    }

    private func resendGuests() {
        // What an earlier launch sent can't be read before the session is up, and an empty one in its
        // place would take the Watch's bots and guest-only state away: it goes then, or with the first one shared.
        guard context != nil || isActivated else { return }
        guard let guests, var next = context ?? lastSent ?? (guests.isEmpty ? nil : WatchPhoneContext()) else { return }
        next.guests = guests
        context = next
        contextSync.setContext(next)
        sendContext()
    }

    private func sendContext() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        let next = contextSync.nextContextToSend(
            activated: session.activationState == .activated,
            paired: session.isPaired,
            watchAppInstalled: session.isWatchAppInstalled
        )
        sharedContext = contextSync.sharedContext
        guard let next else { return }
        do {
            try session.updateApplicationContext(next.encoded())
            contextSync.markShared(next)
            sharedContext = contextSync.sharedContext
        } catch {
            log.note("watchContextNotShared", ["error": error.localizedDescription])
        }
    }

    // MARK: Receiving

    fileprivate func sessionDeactivated() {
        contextSync.resetShared()
        sharedContext = nil
    }

    fileprivate func sessionChanged(_ session: WCSession, activation: Bool = false) {
        isActivated = session.activationState == .activated
        isPaired = session.isPaired
        isWatchAppInstalled = session.isWatchAppInstalled
        isReachable = session.isReachable
        if !session.isPaired || !session.isWatchAppInstalled {
            contextSync.resetShared()
            sharedContext = nil
        }
        if activation {
            log.note("linkActivated", ["paired": session.isPaired, "watchAppInstalled": session.isWatchAppInstalled])
        }
        if isActivated, context == nil { resendGuests() } else { sendContext() }
        if isActivated {
            let tickets = unsentConfirmations
            unsentConfirmations = []
            for ticket in tickets { Self.turnOffMemory(ticket, confirmed: true) }
        }
    }

    fileprivate func received(_ message: WatchVoiceWire.Message, reply: (([String: Any]) -> Void)?) {
        switch message {
        case .report(let line):
            log.watchReport(line)
            reply?([:])
        case .note(let line):
            log.watchNote(line)
            reply?([:])
        case .memoryOff, .memoryRead, .directStart, .bridgeStart, .grokStart, .localLiveStart, .directToken, .directTool, .directToolCancel, .directPoll, .directEnd, .directGrant:
            direct.handle(message, reply: reply)
        case .callsToken(let token, let key, let engine, let phoneHeadset):
            // Calls from Hermes ring the Watch too (designs/hermes-calls-watch.md),
            // while its voice can start (WatchCallVoices). Its key opens an
            // answered call's start (HermesRingHandoff). A Watch that can
            // control a call left on this phone's headset gets one (#1204).
            let keySaved = key.flatMap(WatchToolSeal.data(base64URL:)).map(HermesRingHandoffKey.save)
            UserDefaults.standard.set(phoneHeadset == true, forKey: HermesNativeCalls.watchControlsKey)
            log.note("watchCallsToken", ["token": token != nil, "key": keySaved.map { $0 ? "saved" : "unsaved" } ?? "none", "engine": engine ?? "none", "phoneHeadset": phoneHeadset == true])
            PushNotificationService.shared.updateWatchVoIPToken(token, engine: engine)
            // Not started just for this: the next connect checks.
            AppStateRuntimeRegistry.shared.existing?.watchCallTokenChanged()
            reply?([:])
        case .guestInvite(let owner, let epoch):
            // Only its answer carries the invite, so one nobody waits for makes none.
            guard let reply else { return }
            let task = UIApplication.shared.beginBackgroundTask(withName: "guest-watch-invite")
            Task {
                reply(WatchVoiceWire.encode(await GuestApp.shared.answerWatch(owner: owner, epoch: epoch)))
                if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
            }
        default:
            reply?([:])
        }
    }
}

// MARK: - WCSession delegate

/// WCSession's delegate, off the main actor: hands everything to the link
/// in order.
private final class PhoneWatchSessionProxy: NSObject, WCSessionDelegate {
    weak var link: WatchVoiceLink?

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        WatchVoiceMain.async { [weak self] in self?.link?.sessionChanged(session, activation: true) }
    }

    func sessionDidBecomeInactive(_ session: WCSession) {}

    func sessionDidDeactivate(_ session: WCSession) {
        // Another Watch was chosen: forget what the previous Watch had
        // and start talking to the new one.
        WatchVoiceMain.async { [weak self] in self?.link?.sessionDeactivated() }
        session.activate()
    }

    func sessionWatchStateDidChange(_ session: WCSession) {
        WatchVoiceMain.async { [weak self] in self?.link?.sessionChanged(session) }
    }

    func sessionReachabilityDidChange(_ session: WCSession) {
        WatchVoiceMain.async { [weak self] in self?.link?.sessionChanged(session) }
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard let decoded = WatchVoiceWire.decode(message) else { return }
        WatchVoiceMain.async { [weak self] in self?.link?.received(decoded, reply: nil) }
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        guard let decoded = WatchVoiceWire.decode(message) else {
            replyHandler([:])
            return
        }
        WatchVoiceMain.async { [weak self] in
            guard let link = self?.link else {
                replyHandler([:])
                return
            }
            link.received(decoded, reply: replyHandler)
        }
    }

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        guard let decoded = WatchVoiceWire.decode(userInfo) else { return }
        WatchVoiceMain.async { [weak self] in self?.link?.received(decoded, reply: nil) }
    }
}
