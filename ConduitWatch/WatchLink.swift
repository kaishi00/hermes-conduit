//
//  WatchLink.swift
//  Conduit Watch
//
//  The Watch end of WatchConnectivity: a call's control messages to and
//  from Conduit on the iPhone, with reachability tracked for the call log.
//  The session's delegate calls arrive on a background queue; everything
//  is handled on the main actor.
//

import Foundation
import WatchConnectivity

@MainActor
final class WatchLink: ObservableObject {
    static let shared = WatchLink()

    @Published private(set) var isReachable = false
    @Published private(set) var isActivated = false
    @Published private(set) var isCompanionInstalled = false
    /// What Conduit on the iPhone last shared: which voices can start, and
    /// whether calls from Hermes ring it. Nil from an older iPhone app.
    @Published private(set) var phoneContext: WatchPhoneContext?
    /// Every reachable ↔ unreachable change since launch.
    private(set) var reachabilityChanges = 0

    private let proxy = SessionDelegateProxy()
    /// The bots others share with this Watch's wearer.
    let guests = WatchGuests()

    private init() {
        guests.deviceName = "Apple Watch"
        guests.askPhone = { [weak self] offer in await self?.askInvite(offer) ?? .noAnswer }
    }

    /// The iPhone's one-time invite for `offer`. It's never queued: an answer nobody waits for would leave an invite about.
    private func askInvite(_ offer: WatchGuestOffer) async -> WatchGuestInviteAnswer {
        guard WCSession.default.activationState == .activated, WCSession.default.isReachable else { return .noAnswer }
        return await withCheckedContinuation { continuation in
            send(.guestInvite(owner: offer.owner, epoch: offer.epoch), reply: { answer in
                guard case .guestInvited(let owner, let invite, let code)? = answer, owner == offer.owner else {
                    return continuation.resume(returning: .noAnswer)
                }
                continuation.resume(returning: invite.map(WatchGuestInviteAnswer.invite) ?? .refused(code ?? "unavailable"))
            }, failure: { _ in continuation.resume(returning: .noAnswer) })
        }
    }

    func activate() {
        guard WCSession.isSupported() else { return }
        proxy.link = self
        WCSession.default.delegate = proxy
        WCSession.default.activate()
    }

    /// Sends a control message. With `reply`, the iPhone answers with a
    /// message (nil if it couldn't be read); `failure` gets the send error.
    func send(
        _ message: WatchVoiceWire.Message,
        reply: ((WatchVoiceWire.Message?) -> Void)? = nil,
        failure: ((Error) -> Void)? = nil
    ) {
        let session = WCSession.default
        guard session.activationState == .activated else {
            failure?(WatchLinkError.notActivated)
            return
        }
        let payload = WatchVoiceWire.encode(message)
        if let reply {
            session.sendMessage(payload, replyHandler: { answer in
                let decoded = WatchVoiceWire.decode(answer)
                WatchVoiceMain.async { reply(decoded) }
            }, errorHandler: { error in
                WatchVoiceMain.async { failure?(error) }
            })
        } else {
            session.sendMessage(payload, replyHandler: nil, errorHandler: { error in
                WatchVoiceMain.async { failure?(error) }
            })
        }
    }

    // One running Watch call. Reconnects replace sockets, not this veto.
    @Published private(set) var memory: WatchMemoryAccess?
    @Published private(set) var preparingMemory = false
    @Published private(set) var vetoed = false
    private var memoryCall: UInt32?
    private weak var memoryRelay: WatchToolRelayClient?
    private var retryOff: Task<Void, Never>?
    private let vetoKey = "watch.voice.memory.off.v1"

    func prepareMemory(_ id: UInt32) {
        retryOff?.cancel()
        memoryCall = id
        memory = nil
        memoryRelay = nil
        preparingMemory = true
        vetoed = false
    }

    func endMemory(_ id: UInt32) {
        guard memoryCall == id else { return }
        retryOff?.cancel()
        retryOff = nil
        memoryCall = nil
        memory = nil
        memoryRelay = nil
        preparingMemory = false
        vetoed = false
    }

    func admitMemory(_ id: UInt32, ticket: UUID?, relay: WatchToolRelayClient?) {
        guard memoryCall == id else { return }
        preparingMemory = false
        guard let ticket else { return }
        let access = WatchMemoryAccess(ticket: ticket, relay: relay)
        access.onChange = { [weak self] in self?.objectWillChange.send() }
        memory = access
        memoryRelay = relay
        if vetoed || UserDefaults.standard.stringArray(forKey: vetoKey)?.contains(ticket.uuidString) == true {
            turnOffMemory()
        }
    }

    func renewMemory(_ id: UInt32, relay: WatchToolRelayClient?) {
        guard memoryCall == id, let memory else { return }
        memoryRelay = relay
        guard let relay else { return }
        memory.renewed(relay)
        if memory.pending { Task { await memory.revoke(on: relay) } }
    }

    func turnOffMemory() {
        vetoed = true
        guard let memory, !memory.off else { return }
        receiveOff(memory.ticket)
        // The paired phone can also retry a server write after this grant
        // expires. This message can only disable this particular call.
        let message = WatchVoiceWire.Message.memoryOff(ticket: memory.ticket)
        if isReachable { send(message) }
        queue(message)
    }

    fileprivate func receiveOff(_ ticket: UUID, confirmed: Bool = false) {
        // Off can beat the handoff, including an incoming call via relay.
        var recent = UserDefaults.standard.stringArray(forKey: vetoKey) ?? []
        if !recent.contains(ticket.uuidString) {
            recent.append(ticket.uuidString)
            UserDefaults.standard.set(Array(recent.suffix(64)), forKey: vetoKey)
        }
        guard let memory, memory.ticket == ticket else { return }
        if confirmed {
            retryOff?.cancel()
            memory.confirmOff(ticket)
            return
        }
        guard !memory.off else { return }
        memory.disable()
        guard memory.pending, let relay = memoryRelay else { return }
        retryOff?.cancel()
        retryOff = Task { [weak self] in
            // Never hold up the local veto. Leave budget for jobs and the
            // token renewal; the phone also retries through its own outbox.
            await memory.revoke(on: relay)
            for wait in [5, 20, 60] where memory.pending {
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled, let self, self.memory === memory, memory.pending,
                      let current = self.memoryRelay, current.callsLeft > 3 else { return }
                await memory.revoke(on: current)
            }
        }
    }

    /// Snapshot the exact grant even when the provider socket doesn't change.
    func dispatchGate(_ read: WatchMemoryRead) -> @MainActor () -> Bool {
        { [weak self, weak memory, weak memoryRelay] in
            guard let self, let memory, self.memory === memory, !memory.off,
                  self.memoryCall == read.callID, memory.ticket == read.ticket else { return false }
            guard memory.requiresServer else { return true }
            guard let memoryRelay, self.memoryRelay === memoryRelay else { return false }
            return !memoryRelay.isGone && !memoryRelay.expires(within: 0)
        }
    }

    func readMemory(_ read: WatchMemoryRead, query: String? = nil,
                    failed: @escaping @MainActor () -> Void = {},
                    current: @escaping @MainActor () -> WatchMemoryRead?,
                    deliver: @escaping @MainActor (String?) -> Void) {
        guard current() == read else { return }
        let permitted = dispatchGate(read)
        guard let memory, permitted() else { deliver(nil); return }
        if memory.requiresServer {
            guard let relay = memoryRelay else { deliver(nil); return }
            Task {
                let value = await memory.read(on: relay, query: query) { permitted() && current() == read }
                guard current() == read else { return }
                deliver(permitted() ? value : nil)
            }
            return
        }
        // Compatibility for a phone-only handoff from an older host. Never
        // downgrade a scoped call on a failed, denied, or expired request.
        func finish(_ reply: WatchVoiceWire.Message?) {
            let owner = current()
            guard owner == read else { return }
            if permitted(), case .memoryFailed(let id, let scope)? = reply, id == read.callID, scope == read.ticket { failed() }
            deliver(permitted() ? read.text(reply, current: owner) : nil)
        }
        send(.memoryRead(callID: read.callID, ticket: read.ticket, query: query),
             reply: { finish($0) }, failure: { _ in finish(nil) })
    }

    /// Queues a control message for whenever the iPhone app can take it,
    /// reachable or not. In order, after anything queued before it. False
    /// if the session isn't active, so nothing was queued.
    @discardableResult
    func queue(_ message: WatchVoiceWire.Message) -> Bool {
        let session = WCSession.default
        guard session.activationState == .activated else { return false }
        session.transferUserInfo(WatchVoiceWire.encode(message))
        return true
    }

    fileprivate func activationCompleted(_ session: WCSession) {
        isActivated = session.activationState == .activated
        isCompanionInstalled = session.isCompanionAppInstalled
        isReachable = session.isReachable
        // The last one shared before this launch.
        phoneContext = WatchPhoneContext.decode(session.receivedApplicationContext) ?? phoneContext
        guests.offered(phoneContext?.guests)
        HermesWatchCalls.keepMainProfileNames(phoneContext)
        HermesWatchCalls.keepRingtones(phoneContext)
        WatchCallLog.shared.note("linkActivated", ["reachable": session.isReachable, "companionInstalled": session.isCompanionAppInstalled])
        // Lines that waited for the link, some from a previous run.
        WatchCallLog.shared.sendBatch()
    }

    fileprivate func phoneContextChanged(_ context: WatchPhoneContext?) {
        guard let context, context != phoneContext else { return }
        phoneContext = context
        guests.offered(context.guests)
        HermesWatchCalls.keepMainProfileNames(context)
        HermesWatchCalls.keepRingtones(context)
    }

    fileprivate func reachabilityChanged(_ reachable: Bool) {
        guard reachable != isReachable else { return }
        isReachable = reachable
        reachabilityChanges += 1
        if reachable { guests.phoneReachable() }
        WatchCallLog.shared.note("reachability", ["reachable": reachable])
    }
}

enum WatchLinkError: LocalizedError {
    case notActivated

    var errorDescription: String? {
        switch self {
        case .notActivated: return String(localized: "The link to your iPhone isn't ready.")
        }
    }
}

/// WCSession's delegate, off the main actor: answers what needs an answer
/// at once and hands the rest to the link.
private final class SessionDelegateProxy: NSObject, WCSessionDelegate {
    weak var link: WatchLink?

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        WatchVoiceMain.async { [weak self] in self?.link?.activationCompleted(session) }
    }

    func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        WatchVoiceMain.async { [weak self] in self?.link?.reachabilityChanged(reachable) }
    }

    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        let context = WatchPhoneContext.decode(applicationContext)
        WatchVoiceMain.async { [weak self] in self?.link?.phoneContextChanged(context) }
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        receiveOff(message)
    }

    /// A confirmation the phone queued while this Watch was out of reach.
    /// It names its call's grant, so a late or repeated one changes no other.
    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        receiveOff(userInfo)
    }

    private func receiveOff(_ message: [String: Any]) {
        guard case .memoryOff(let ticket, let confirmed)? = WatchVoiceWire.decode(message) else { return }
        WatchVoiceMain.async { [weak self] in self?.link?.receiveOff(ticket, confirmed: confirmed) }
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        replyHandler([:])
    }
}
