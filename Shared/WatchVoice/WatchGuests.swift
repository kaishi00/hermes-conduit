//
//  WatchGuests.swift
//  Conduit and the Conduit Watch app
//
//  Guest access on the Apple Watch. The Watch is a device of its own: it
//  makes its own keys and inbox, joins with a one-time invite the guest's
//  iPhone asks the owner's Hermes for (`guest.watch`), and from then on
//  talks to that Hermes by itself, with the iPhone or without it. The
//  iPhone's keys never come here, and nothing here falls back to the
//  owner's calls. The iPhone app compiles this too, for its tests.
//

import Combine
import Foundation

/// An owner whose bots the guest turned on for this Watch, as the iPhone's
/// context lists them. No key or token: the invite is asked for apart.
struct WatchGuestOffer: Codable, Equatable {
    /// The owner's guest inbox (`GuestAccess.id`).
    var owner: String
    var name: String
    /// Made each time the guest turns the Watch on. A Watch the owner
    /// removed doesn't come back under the same one.
    var epoch: String
}

/// What the iPhone answered to a Watch asking for its invite.
enum WatchGuestInviteAnswer: Equatable {
    case invite(String)
    case refused(String)
    /// The iPhone didn't answer: out of reach, or a Conduit without this.
    case noAnswer
}

extension WatchPhoneContext {
    /// Whether the iPhone has guest access only, or nil where this doesn't tell: the iPhone couldn't read its
    /// guest records. A dashboard says no, from an iPhone app that knows nothing of guests too.
    var saysGuestOnly: Bool? { guestOnly ?? (activeDashboardID == nil ? nil : false) }

    /// Shared before what an earlier launch sent could be read: where this doesn't tell, that word stands.
    func keepingGuestOnly(from last: WatchPhoneContext?) -> WatchPhoneContext {
        guard guestOnly == nil, let said = last?.guestOnly else { return self }
        var kept = self
        kept.guestOnly = said
        return kept
    }
}

/// Every owner sharing bots with this Watch, and one running `GuestSession`
/// for each while the app is on screen.
@MainActor
final class WatchGuests: ObservableObject {
    /// Why an owner's bots aren't here yet.
    enum Wait: Equatable {
        case joining
        /// The iPhone has to be near once, for the invite.
        case needsPhone
        case failed(String)
    }

    struct Ended: Equatable {
        let owner: String
        let name: String
    }

    let store: GuestAccessStore
    @Published private(set) var sessions: [String: GuestSession] = [:]
    @Published private(set) var waits: [String: Wait] = [:]
    /// The Keychain can't be read just now: the Watch is locked.
    @Published private(set) var locked = false
    /// An owner's Hermes ended this Watch's access.
    @Published var ended: Ended?
    @Published private(set) var offers: [WatchGuestOffer] = []

    /// What the owner sees among the guest's devices. The Watch app sets it.
    var deviceName = ""
    /// Asks the iPhone for an invite. The Watch app sets it.
    var askPhone: (WatchGuestOffer) async -> WatchGuestInviteAnswer = { _ in .noAnswer }

    private let mailbox: (URL) -> GuestMailboxing
    private let defaults: UserDefaults
    private let now: () -> Date
    private var active = false
    /// The iPhone's list came this launch, an empty one too.
    private var heard = false
    private var joins: [String: Task<Void, Never>] = [:]
    /// Owners with a Live call on, which goes on with the wrist down: how many hold each.
    private var held: [String: Int] = [:]
    static let epochsKey = "watch.guest.epochs"
    static let spentKey = "watch.guest.spent"

    init(store: GuestAccessStore? = nil, mailbox: @escaping (URL) -> GuestMailboxing = { GuestMailbox(url: $0) },
         defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init) {
        self.store = store ?? GuestAccessStore(defaults: defaults)
        self.mailbox = mailbox
        self.defaults = defaults
        self.now = now
        locked = self.store.unreadable
    }

    /// The owners joined here, in the order they were.
    var joined: [GuestAccess] { store.joined }

    // MARK: - What the iPhone says

    /// The iPhone has guest access only: no Hermes of the wearer's to call. As last heard, in an
    /// earlier launch too: the app can open, and call on open, before the iPhone's word is read.
    var guestOnly: Bool { defaults.bool(forKey: Self.guestOnlyKey) }
    static let guestOnlyKey = "watch.guest.only"

    /// Whether the iPhone's last word was read this launch, or waited for long enough. None at all counts too.
    private(set) var modeRead = false
    private var awaitingMode: [(_ guestOnly: Bool) -> Void] = []
    /// How long a call asked for at a cold start waits for that. It's read off the Watch itself, so the
    /// iPhone being away doesn't hold it up; if it never comes, what was last heard decides.
    var modeWait: Duration = .seconds(2)

    /// Runs `act` once it's known whether the wearer has a Hermes of their own to call: at once, as a
    /// rule, and never later than `modeWait`.
    func whenModeKnown(_ act: @escaping (_ guestOnly: Bool) -> Void) {
        guard !modeRead else { return act(guestOnly) }
        awaitingMode.append(act)
        guard awaitingMode.count == 1 else { return }
        Task { [weak self, modeWait] in
            try? await Task.sleep(for: modeWait)
            self?.settleMode()
        }
    }

    /// The iPhone's word was read, or didn't come in time: from here on nothing waits for it.
    private func settleMode() {
        modeRead = true
        let waiting = awaitingMode
        awaitingMode = []
        for act in waiting { act(guestOnly) }
    }

    /// The iPhone's context, as it's read at launch (nil: it never shared one) and each time it changes.
    func phoneSaid(_ context: WatchPhoneContext?) {
        if let says = context?.saysGuestOnly, guestOnly != says {
            objectWillChange.send()
            defaults.set(says, forKey: Self.guestOnlyKey)
        }
        settleMode()
        offered(context?.guests)
    }

    /// The iPhone's list. Nil (an iPhone app without this, or one that can't
    /// read its own records) says nothing: what's here stays.
    func offered(_ list: [WatchGuestOffer]?) {
        guard let list else { return }
        heard = true
        offers = list
        reconcile()
    }

    /// Back in reach: an invite that couldn't be asked for is asked again.
    func phoneReachable() { reconcile() }

    /// Tried again by a tap.
    func retry() { reconcile() }

    func becameActive() {
        active = true
        reconcile()
        for session in sessions.values {
            session.start()
            Task { await session.refreshBots() }
        }
    }

    /// watchOS suspends the app soon after: reading stops, and a reply still
    /// running is asked after when the app is back.
    func wentToBackground() {
        active = false
        for (owner, session) in sessions where held[owner] == nil { session.stop() }
    }

    /// A Live call needs its owner's session, in the background too.
    func hold(_ owner: String, _ on: Bool) {
        let count = (held[owner] ?? 0) + (on ? 1 : -1)
        held[owner] = count > 0 ? count : nil
        if held[owner] == nil, !active { sessions[owner]?.stop() }
    }

    // MARK: - Joining

    private var epochs: [String: String] {
        get { defaults.dictionary(forKey: Self.epochsKey) as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: Self.epochsKey) }
    }

    private var spent: [String] { defaults.stringArray(forKey: Self.spentKey) ?? [] }

    private func spend(_ owner: String) {
        guard let epoch = epochs[owner] else { return }
        epochs[owner] = nil
        if !spent.contains(epoch) { defaults.set(Array((spent + [epoch]).suffix(64)), forKey: Self.spentKey) }
    }

    private func offer(_ owner: String) -> WatchGuestOffer? { offers.first { $0.owner == owner } }

    private func reconcile() {
        if store.unreadable { store.reload() }
        locked = store.unreadable
        guard !locked else { return }
        // Before the iPhone was ever heard this launch, what was joined stays and works.
        if heard {
            for access in store.all where offer(access.ownerInbox)?.epoch != epochs[access.ownerInbox] {
                forget(access)
            }
            for owner in Array(waits.keys) where offer(owner) == nil { waits[owner] = nil }
        }
        for access in store.joined { run(access) }
        guard active else { return }
        for offer in offers where store.access(ownerInbox: offer.owner)?.isJoined != true && !spent.contains(offer.epoch) {
            join(offer)
        }
    }

    private func join(_ offer: WatchGuestOffer) {
        guard joins[offer.owner] == nil else { return }
        waits[offer.owner] = .joining
        joins[offer.owner] = Task { [weak self] in
            guard let self else { return }
            let wait = await self.joinNow(offer)
            self.joins[offer.owner] = nil
            // Turned off, or off and on again, meanwhile: the newer word decides.
            guard self.offer(offer.owner) == offer else {
                if self.offer(offer.owner) == nil { self.waits[offer.owner] = nil }
                self.reconcile()
                return
            }
            self.waits[offer.owner] = wait
        }
    }

    private func joinNow(_ offer: WatchGuestOffer) async -> Wait? {
        do {
            let access: GuestAccess
            if let pending = store.access(ownerInbox: offer.owner), pending.pendingJoin != nil,
               TimeInterval(pending.pendingJoin?.exp ?? 0) > now().timeIntervalSince1970 {
                // Cut off before its welcome: the same join again needs no iPhone.
                access = try await GuestJoin.finish(pending, store: store, mailbox: mailbox(pending.mailbox), now: now)
            } else {
                let invite: GuestInvite
                switch await askPhone(offer) {
                case .noAnswer: return .needsPhone
                case .refused(let code): return .failed(code)
                case .invite(let text):
                    // Only the owner it was asked for: never another's sharing in its place.
                    guard let read = GuestInvite.parse(text), read.inbox == offer.owner else { return .failed("unavailable") }
                    invite = read
                }
                guard self.offer(offer.owner) == offer else { return nil }
                epochs[offer.owner] = offer.epoch
                access = try await GuestJoin.join(invite, deviceName: deviceName, store: store,
                                                  mailbox: mailbox(invite.mailbox), now: now)
            }
            guard self.offer(offer.owner) == offer else {
                forget(access)
                return nil
            }
            run(access)
            return nil
        } catch let error as GuestJoinError {
            switch error {
            case .storeUnreadable: return .failed("locked")
            case .unreachable, .timedOut, .unavailable: return .failed("unreachable")
            case .alreadyJoined: return nil
            // This invite is no good any more: the next try asks for another.
            case .expired, .used, .unknown, .staleBot: return .failed("unavailable")
            }
        } catch {
            return .failed("unavailable")
        }
    }

    // MARK: - Sessions

    private func run(_ access: GuestAccess) {
        if let session = sessions[access.ownerInbox] {
            if session.access.deviceID == access.deviceID { return }
            session.stop()
        }
        let session = GuestSession(access: access, store: store, mailbox: mailbox(access.mailbox), now: now)
        session.onRevoked = { [weak self] gone in
            guard let self, self.sessions[gone.ownerInbox]?.access.deviceID == gone.deviceID else { return }
            self.sessions[gone.ownerInbox] = nil
            self.spend(gone.ownerInbox)
            self.ended = Ended(owner: gone.ownerInbox, name: gone.ownerName)
        }
        sessions[access.ownerInbox] = session
        if active {
            session.start()
            Task { await session.refreshBots() }
        }
    }

    /// The guest turned it off on the iPhone, which had the owner's Hermes end it first.
    private func forget(_ access: GuestAccess) {
        if let session = sessions.removeValue(forKey: access.ownerInbox) {
            session.onRevoked = nil
            session.stop()
        }
        store.remove(ownerInbox: access.ownerInbox, deviceID: access.deviceID)
        epochs[access.ownerInbox] = nil
        objectWillChange.send()
    }

    /// Takes this Watch out, and only this Watch: never `guest.leave`, which gives up the
    /// guest's access on the iPhone too. It's gone from here whatever the answer.
    func remove(_ owner: String) async {
        guard let session = sessions[owner] else { return }
        session.onRevoked = nil
        let access = session.access
        await session.leaveAsWatch()
        guard sessions[owner] === session else { return }
        spend(owner)
        forget(access)
    }
}

extension GuestSession {
    /// The owner's Hermes answers with `guest.revoked` for this device, which ends the wait.
    func leaveAsWatch() async {
        _ = try? await request("guest.watch", [.init("do", .string("leave"))])
    }
}
