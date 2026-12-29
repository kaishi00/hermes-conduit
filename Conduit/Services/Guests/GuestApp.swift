import Combine
import Foundation
import UserNotifications

/// What the root shows (RootView): the full app once there's a dashboard,
/// the guest app when this device only has guest access, else sign-in.
enum GuestRootRoute: Equatable {
    case fullApp
    case guestApp
    case login

    static func choose(hasDashboard: Bool, hasGuestAccess: Bool, wantsOwnLogin: Bool) -> GuestRootRoute {
        if hasDashboard { return .fullApp }
        if hasGuestAccess, !wantsOwnLogin { return .guestApp }
        return .login
    }
}

/// An invite link waiting for its Join as guest card (GuestApp.openLink).
struct GuestLinkedInvite: Identifiable, Equatable {
    let id: UUID
    let text: String

    init(id: UUID = UUID(), text: String) {
        self.id = id
        self.text = text
    }
}

/// An owner stopped sharing with this device (GuestRevokedView).
struct GuestRevokedNotice: Identifiable, Equatable {
    let id = UUID()
    let ownerName: String
    let bots: [GuestBot]

    var title: String {
        if bots.count == 1, let bot = bots.first {
            return String(format: AppLocalization.string("%1$@ stopped sharing %2$@", table: .rooms), ownerName, bot.name)
        }
        return String(format: AppLocalization.string("%@ stopped sharing their bots with you", table: .rooms), ownerName)
    }
}

/// Every owner sharing bots with this device, and one running `GuestSession`
/// per joined owner. The guest app and Settings > Multiplayer > Shared with
/// you both read it.
@MainActor
final class GuestApp: ObservableObject {
    static let shared = GuestApp(shareDefaults: ShareDraftSettings.groupDefaults, shareInbox: ShareDraftInbox.production,
                                 tellWatch: { WatchVoiceLink.shared.shareGuests($0) })

    let store: GuestAccessStore
    /// Reminders that call, on this device.
    private(set) lazy var reminderCalls = GuestReminderCalls(app: self)
    @Published private(set) var sessions: [String: GuestSession] = [:]
    /// Each joined owner's files and bot pictures, shared by its chats (stage 3).
    @Published private(set) var downloads: [String: GuestDownloads] = [:]
    /// A tapped notification's chat, for the guest home that takes it (`takesTaps`) to open.
    @Published var openRoute: GuestRoute?
    /// Goes up for a tapped notification that opens the guest home: the home closes what's open.
    @Published var homeGeneration = 0
    /// Goes up for every tapped guest notification: the newest one wins (GuestTaps).
    @Published var taps = 0
    /// The guest home over whatever is on screen, for a tap with no guest home there to take it.
    @Published var tapScreen: GuestTapScreen?
    /// The chat open in it, or being opened, so one put away and shown again comes back on that chat.
    var tapScreenChat: GuestRoute?
    /// The one of those that is open: a tap dropped while its chat was still being found goes back to it.
    var tapScreenShown: GuestRoute?
    /// Which opening of a chat there that is: a new chat's id can come once its view has gone.
    var tapScreenOpen: UUID?
    /// The tap a guest home (not the tap's own) took last, and when.
    var takenTap: (route: GuestRoute, order: Int, at: Date)?
    /// A tapped notification from an owner this device has nothing left of.
    @Published var tapRefused = false
    /// Guest homes on screen, but not the tap's own (GuestRootView): one of those on its way out takes nothing.
    var homesOnScreen = 0
    /// Goes up whenever something newer is tapped, a dashboard's too, before anything about it is known.
    var tapOrder = 0
    /// The last tap that was given its place.
    var placedTap = 0
    /// A tap whose keys or records couldn't be read yet.
    var waitingTap: Task<Void, Never>?
    @Published var revokedNotice: GuestRevokedNotice?
    /// Guest settings' "Have your own Hermes?": the sign-in screen over the guest app.
    @Published var wantsOwnLogin = false
    /// An invite link another app opened (a tap in Messages, the Camera's scan): Join as guest shows its card.
    @Published var linkedInvite: GuestLinkedInvite?
    /// What another app shared to one of these bots, in its new chat, over whatever is on screen (GuestShares).
    @Published var sharedChat: GuestSharedChat?
    /// Something shared that couldn't open.
    @Published var shareNotice: GuestShareNotice?
    /// Shares closed while their message was still going: they may come back, so no other opens meanwhile.
    @Published var sharesUnderWay: Set<UUID> = []

    /// Takes a `conduit://guest#…` or `https://hermesconduit.app/join#…` link; false for any other link. The person still taps Join.
    @discardableResult
    func openLink(_ url: URL) -> Bool {
        let text = url.absoluteString
        // An invite link itself, not another link that carries one somewhere in it.
        guard GuestInvite.prefixes.contains(where: { text.lowercased().hasPrefix($0.lowercased()) }),
              let invite = GuestInvite.parse(text) else { return false }
        // Tapped again while its card is the one up (in either spelling, and for the same
        // owner): that card stays, so it isn't stacked twice with two Join buttons.
        let current = linkedInvite.flatMap { GuestInvite.parse($0.text) }
        if current?.invite != invite.invite || current?.inbox != invite.inbox {
            linkedInvite = GuestLinkedInvite(text: text)
        }
        return true
    }

    /// The Join card on screen scanned or pasted another invite: the link host knows
    /// which invite its card shows, keeping the same sheet (no second Join card over it).
    func cardShows(_ text: String) {
        guard let linked = linkedInvite, linked.text != text else { return }
        linkedInvite = GuestLinkedInvite(id: linked.id, text: text)
    }

    /// What bots may read on this device, and their asks (stage 6).
    let phone: GuestPhoneDesk

    private let mailbox: (URL) -> GuestMailboxing
    /// Where fetched files and bot pictures are kept (a temp folder in tests).
    private let downloadsRoot: URL
    /// Where staged upload copies are kept (a temp folder in tests).
    let uploadsRoot: URL
    /// Where the bots are listed for the share sheet and Siri, and the share sheet's drafts: the app's own only.
    private let shareDefaults: UserDefaults?
    private let shareInbox: ShareDraftInbox?
    private var publishedTargets: [SharedBotListing]?
    /// Tells the Apple Watch which owners are on for it (GuestWatch): the app's own only.
    private let tellWatch: (([WatchGuestOffer]) -> Void)?
    private var watching: AnyCancellable?
    @Published private var finishing: Set<String> = []
    /// Joins the Join card is sending now: their saved record is the card's, so it neither routes to
    /// the guest app (the card would go, and its errors with it) nor gets finished a second time.
    @Published private(set) var joiningHere: Set<String> = []

    /// How long a background finish that failed waits before its next try.
    private let finishRetryDelay: TimeInterval
    static let finishTries = 5

    init(store: GuestAccessStore? = nil, mailbox: @escaping (URL) -> GuestMailboxing = { GuestMailbox(url: $0) },
         finishRetryDelay: TimeInterval = 15, downloadsRoot: URL = GuestDownloads.defaultRoot,
         uploadsRoot: URL = GuestUploads.defaultRoot, shareDefaults: UserDefaults? = nil, shareInbox: ShareDraftInbox? = nil,
         tellWatch: (([WatchGuestOffer]) -> Void)? = nil, phone: GuestPhoneDesk? = nil) {
        self.tellWatch = tellWatch
        self.phone = phone ?? GuestPhoneDesk()
        self.store = store ?? GuestAccessStore()
        self.mailbox = mailbox
        self.finishRetryDelay = finishRetryDelay
        self.downloadsRoot = downloadsRoot
        self.uploadsRoot = uploadsRoot
        self.shareDefaults = shareDefaults
        self.shareInbox = shareInbox
        // Whatever reads the app (its route, Shared with you) reads the store through it,
        // so a record forgotten in the background redraws them too.
        watching = self.store.$all.sink { [weak self] _ in
            Task { @MainActor in
                self?.objectWillChange.send()
                self?.refresh()
            }
        }
    }

    var hasAccess: Bool { store.all.contains { $0.isJoined || !joiningHere.contains($0.ownerInbox) } }

    func beginJoin(ownerInbox: String) { joiningHere.insert(ownerInbox) }
    /// The card is done with its join: a saved join it left (Hermes unreachable) goes to the guest
    /// app and is finished there in the background.
    func endJoin(ownerInbox: String) {
        guard joiningHere.remove(ownerInbox) != nil else { return }
        refresh()
    }
    var joined: [GuestAccess] { store.joined }

    func mailbox(for url: URL) -> GuestMailboxing { mailbox(url) }

    /// Starts a session for every joined owner and stops the ones gone; a join
    /// cut off before its welcome is finished in the background.
    func refresh() {
        deliverLandedRevocations()
        publishShareTargets()
        if let tellWatch, let offers = watchOffers { tellWatch(offers) }
        let joined = store.joined
        let inboxes = Set(joined.map(\.ownerInbox))
        for (inbox, session) in sessions where !inboxes.contains(inbox) {
            session.stop()
            sessions.removeValue(forKey: inbox)
            forgetFiles(of: session.access)
        }
        // Its owner revoked or left: what was shared to their bot closes with it.
        if let open = sharedChat, sessions[open.owner] !== open.model.session { sharedChat = nil }
        // Nobody shares with this device any more: nothing for a tap's guest home to show.
        if tapScreen != nil, !hasAccess, !store.unreadable { closeTapScreen() }
        for access in joined where sessions[access.ownerInbox] == nil {
            let session = GuestSession(access: access, store: store, mailbox: mailbox(access.mailbox))
            session.onRevoked = { [weak self] gone in
                guard let self else { return }
                // A replacement sign-in for the same owner keeps its notice/files; a normal revoke (record gone) shows.
                if let current = self.store.access(ownerInbox: gone.ownerInbox), current.deviceID != gone.deviceID { return }
                self.revokedNotice = GuestRevokedNotice(ownerName: gone.ownerName, bots: gone.bots)
                self.forgetFiles(of: gone)
            }
            phone.attach(session)
            session.onRing = { [weak self, weak session] id, bot, text, until in
                guard let session else { return }
                self?.reminderCalls.offer(id: id, bot: bot, text: text, until: until, from: session)
            }
            session.onRingOver = { [weak self, weak session] id, outcome in
                guard let session else { return }
                self?.reminderCalls.over(id: id, outcome: outcome, from: session)
            }
            session.onBotsTakenBack = { [weak self, weak session] bots in
                guard let session else { return }
                self?.reminderCalls.tookBack(bots, from: session)
            }
            sessions[access.ownerInbox] = session
            downloads[access.ownerInbox] = GuestDownloads(owner: access.ownerInbox, root: downloadsRoot, session: session)
            GuestUploads(owner: access.ownerInbox, root: uploadsRoot, session: session).sweep()
            session.start()
        }
        for access in store.all where !joiningHere.contains(access.ownerInbox) {
            guard let pending = access.pendingJoin, (pending.backgroundAttempts ?? 0) < Self.finishTries else { continue }
            // A newer request for this owner can start while an old retry sleeps.
            let inbox = access.ownerInbox, key = inbox + "|" + pending.req
            guard !finishing.contains(key) else { continue }
            finishing.insert(key)
            Task {
                defer { finishing.remove(key) }
                while !Task.isCancelled {
                    guard !joiningHere.contains(inbox), var saved = store.access(ownerInbox: inbox),
                          let current = saved.pendingJoin, current.req == pending.req else { return }
                    let spent = max(0, current.backgroundAttempts ?? 0)
                    guard spent < Self.finishTries else { return }
                    // Reserve durably before any mailbox work, even if the app dies mid-send.
                    saved.pendingJoin?.backgroundAttempts = spent + 1
                    guard store.save(saved) else { return }
                    do {
                        _ = try await GuestJoin.finish(saved, store: store, mailbox: mailbox(saved.mailbox))
                        return
                    } catch {
                        guard spent + 1 < Self.finishTries, !joiningHere.contains(inbox),
                              store.access(ownerInbox: inbox)?.pendingJoin?.req == pending.req else { return }
                        try? await Task.sleep(nanoseconds: UInt64(finishRetryDelay * 1_000_000_000))
                    }
                }
            }
        }
    }

    /// Tells the share sheet and Siri which bots there are now. A record that can't be read says nothing.
    private func publishShareTargets() {
        guard let shareDefaults, !store.unreadable else { return }
        let targets = store.joined.flatMap { access in
            access.bots.filter(\.isUsable).map {
                SharedBotListing(guest: ShareDraftGuest(owner: access.ownerInbox, bot: $0.id, share: access.botShares?[$0.id]), ownerName: access.ownerName, botName: $0.name)
            }
        }
        guard targets != publishedTargets else { return }
        publishedTargets = targets
        GuestShareTargets.publish(targets, to: shareDefaults)
        SiriProfileShortcuts.refresh()
        dropSharesOfEndedSharings()
    }

    /// Shares waiting for a bot its owner took back go now, not when they're opened, and say so. The one
    /// that's open, or closed while it was going, does that itself. An owner left or gone is `forgetFiles`'.
    private func dropSharesOfEndedSharings() {
        let handled = sharesUnderWay.union(sharedChat.map { [$0.id] } ?? [])
        let joined = Dictionary(store.joined.map { ($0.ownerInbox, $0) }, uniquingKeysWith: { first, _ in first })
        let dropped = dropShares(except: handled) { guest in
            guard let access = joined[guest.owner] else { return false }
            return !access.bots.contains { $0.id == guest.bot } || access.botShares?[guest.bot] != guest.share
        }
        if dropped { sayShareGone() }
    }

    /// The final reservation isn't a failure until the in-flight attempt returns.
    func joinStopped(_ access: GuestAccess) -> Bool {
        guard let pending = access.pendingJoin, !joiningHere.contains(access.ownerInbox) else { return false }
        return !finishing.contains(access.ownerInbox + "|" + pending.req)
    }

    func session(ownerInbox: String) -> GuestSession? { sessions[ownerInbox] }

    /// The owner's files and bot pictures.
    func downloads(for ownerInbox: String) -> GuestDownloads? { downloads[ownerInbox] }

    /// False when the record couldn't be removed: Leave stays available rather than reporting done.
    @discardableResult
    func leave(ownerInbox: String) async -> Bool {
        let session = sessions[ownerInbox]
        let access = session?.access ?? store.access(ownerInbox: ownerInbox)
        let left: Bool
        if let session {
            left = await session.leave()
        } else if let access {
            left = store.remove(ownerInbox: ownerInbox, deviceID: access.deviceID)
        } else {
            left = store.remove(ownerInbox: ownerInbox)
        }
        guard left else { return false }
        // A replacement join for the same owner meanwhile is left alone: tear down only the dead old
        // session and its push key, then let refresh start the replacement's session (its files stay).
        if let access, let current = store.access(ownerInbox: ownerInbox), current.deviceID != access.deviceID {
            if let session, sessions[ownerInbox] === session {
                session.stop()
                sessions.removeValue(forKey: ownerInbox)
            }
            if let kid = access.pushKid { GuestNotifications.removeKey(kid: kid) }
            refresh()
            return true
        }
        if let session {
            if sessions[ownerInbox] === session { sessions.removeValue(forKey: ownerInbox) }
        } else {
            sessions.removeValue(forKey: ownerInbox)
        }
        if let access { forgetFiles(of: access) }
        return true
    }

    /// Clears an unreadable saved guest record: stops sessions synchronously first so their late
    /// completions can't save the old record back once writes reopen, then forgets their files.
    @discardableResult
    func resetUnreadableStore() -> Bool {
        let previous = store.all
        let running = Array(sessions.values)
        for session in running { session.stop() }
        guard store.resetUnreadable() else {
            // Clear failed: the record stays unreadable; the sessions can carry on.
            for session in running { session.start() }
            return false
        }
        for access in previous { forgetFiles(of: access) }
        for session in running { forgetFiles(of: session.access) }
        // Reset forgets every saved guest sign-in, so wipe all guest files too (a cold unreadable
        // store has no records in memory, and a replacement for the same owner must start clean).
        try? FileManager.default.removeItem(at: uploadsRoot)
        try? FileManager.default.removeItem(at: downloadsRoot)
        dropShares { _ in true }
        sharedChat = nil
        downloads.removeAll()
        sessions.removeAll()
        revokedNotice = nil
        return true
    }

    /// Leave or revoke: this owner's notification key, fetched files, staged uploads and waiting shares go.
    private func forgetFiles(of access: GuestAccess) {
        forgetFiles(owner: access.ownerInbox, pushKid: access.pushKid)
    }

    /// A queued revocation whose removal landed later: release its files and
    /// show its stopped-sharing notice once, unless a replacement sign-in took over.
    private func deliverLandedRevocations() {
        for notice in store.takeLandedRevocations() {
            if let current = store.access(ownerInbox: notice.ownerInbox), current.deviceID != notice.deviceID { continue }
            forgetFiles(owner: notice.ownerInbox, pushKid: notice.pushKid)
            revokedNotice = GuestRevokedNotice(ownerName: notice.ownerName, bots: notice.bots)
        }
    }

    /// Shares waiting for these bots go, and their "Draft ready" notifications.
    @discardableResult
    private func dropShares(except kept: Set<UUID> = [], for gone: (ShareDraftGuest) -> Bool) -> Bool {
        guard let shareInbox else { return false }
        let ids = shareInbox.pending().filter { $0.envelope.guest.map(gone) ?? false }.map(\.envelope.id).filter { !kept.contains($0) }
        guard !ids.isEmpty else { return false }
        ids.forEach(shareInbox.remove(id:))
        UNUserNotificationCenter.current().removeDeliveredNotifications(
            withIdentifiers: ids.map { ShareDraftInbox.notificationIdentifierPrefix + $0.uuidString })
        return true
    }

    private func forgetFiles(owner inbox: String, pushKid: String?) {
        if let kid = pushKid { GuestNotifications.removeKey(kid: kid) }
        dropShares { $0.owner == inbox }
        if let kept = downloads.removeValue(forKey: inbox) {
            kept.wipe()
        } else {
            try? FileManager.default.removeItem(at: downloadsRoot.appendingPathComponent(inbox, isDirectory: true))
        }
        try? FileManager.default.removeItem(at: uploadsRoot.appendingPathComponent(inbox, isDirectory: true))
    }
}

/// Join as guest: an invite read from the camera or the clipboard, its card, and the join.
@MainActor
final class GuestJoinModel: ObservableObject {
    enum Phase: Equatable {
        case scanning
        case card(GuestInvite)
        case joining(GuestInvite)
        case joined(GuestAccess)
    }

    @Published private(set) var phase: Phase = .scanning
    @Published private(set) var error: String?
    /// The saved guest record can't be read: the Join screen offers Reset guest access beside the error.
    @Published private(set) var storeUnreadable = false
    /// The Reset guest access confirmation alert.
    @Published var confirmingReset = false
    /// The invite box's refusal is showing for its current text.
    private var typedRefusalShown = false

    private let app: GuestApp
    private let deviceName: String
    private let now: () -> Date

    init(app: GuestApp, deviceName: String, now: @escaping () -> Date = Date.init) {
        self.app = app
        self.deviceName = deviceName
        self.now = now
    }

    /// Takes scanned or pasted text; false when it holds no guest invite (the scanner keeps looking).
    @discardableResult
    func read(_ text: String) -> Bool {
        guard let invite = GuestInvite.parse(text) else { return false }
        error = invite.isExpired(now: now()) ? Self.message(.expired, owner: invite.owner) : nil
        typedRefusalShown = false
        storeUnreadable = false
        phase = .card(invite)
        app.cardShows(text)
        return true
    }

    func pasteRefused() {
        error = AppLocalization.string("The clipboard has no guest invite.", table: .rooms)
        typedRefusalShown = false
    }

    /// Go on the invite box with text that holds no invite.
    func typedRefused() {
        error = Self.typedRefusal
        typedRefusalShown = true
    }

    /// The box changed: its refusal was for the text that was there.
    func typedEdited() {
        if typedRefusalShown {
            error = nil
            typedRefusalShown = false
        }
    }

    private static var typedRefusal: String { AppLocalization.string("That isn't a guest invite link.", table: .rooms) }

    func scanAgain() {
        error = nil
        typedRefusalShown = false
        storeUnreadable = false
        phase = .scanning
        release()
    }

    /// The Join screen went away: a join it left saved is the guest app's now.
    func close() { release() }

    /// Asks before clearing an unreadable saved sign-in: it may be a live record behind a transient failure.
    func askReset() { confirmingReset = true }

    /// Dismissed the confirmation without clearing anything.
    func cancelReset() { confirmingReset = false }

    /// Clears the unreadable saved guest sign-in after confirmation; on failure keeps the error and says so.
    @discardableResult
    func resetGuestAccess() -> Bool {
        confirmingReset = false
        guard app.store.unreadable else {
            // The store healed meanwhile: nothing to reset, and no failure to report.
            storeUnreadable = false
            error = nil
            return true
        }
        guard app.resetUnreadableStore() else {
            error = Self.resetFailed
            return false
        }
        storeUnreadable = false
        error = nil
        return true
    }

    /// The invite whose join this card holds: kept past a failed try, so the card and its error
    /// stay up (the saved join isn't the guest app's) until the person scans again or leaves.
    private var holding: String?

    private func release() {
        guard let inbox = holding else { return }
        holding = nil
        app.endJoin(ownerInbox: inbox)
    }

    func join() async {
        guard case .card(let invite) = phase else { return }
        error = nil
        phase = .joining(invite)
        if holding != invite.inbox {
            release()
            holding = invite.inbox
            app.beginJoin(ownerInbox: invite.inbox)
        }
        do {
            let access = try await GuestJoin.join(invite, deviceName: deviceName, store: app.store,
                                                  mailbox: app.mailbox(for: invite.mailbox), now: now)
            storeUnreadable = false
            release()
            app.refresh()
            phase = .joined(access)
        } catch let failure as GuestJoinError {
            storeUnreadable = failure == .storeUnreadable
            error = Self.message(failure, owner: invite.owner)
            phase = .card(invite)
        } catch {
            storeUnreadable = false
            self.error = Self.message(.unavailable, owner: invite.owner)
            phase = .card(invite)
        }
    }

    /// The card's title: "Eric is sharing Furina with you" or "Eric is sharing 2 bots with you".
    static func sharingTitle(_ invite: GuestInvite) -> String {
        if invite.bots.count == 1, let bot = invite.bots.first {
            return String(format: AppLocalization.string("%1$@ is sharing %2$@ with you", table: .rooms), invite.owner, bot.name)
        }
        // The count gets its own plural string, joined in as the name is.
        let bots = String(format: AppLocalization.string("%lld bots", table: .rooms), invite.bots.count)
        return String(format: AppLocalization.string("%1$@ is sharing %2$@ with you", table: .rooms), invite.owner, bots)
    }

    /// Before accepting an invite: only join if the person running Hermes is trusted.
    static var trustNote: String {
        AppLocalization.string("Only join if you trust who runs Hermes.", table: .rooms)
    }

    /// Who can read what a guest sends, before accepting an invite.
    static var privacyNote: String {
        AppLocalization.string(
            "Guest Access is for family members who trust each other. Private keeps your chats out of the host's chat list in Conduit. The host administrator can still read messages and files their machine processes. If the host uses a hosted AI model, its provider may also process what you send.",
            table: .rooms)
    }

    static func message(_ error: GuestJoinError, owner: String) -> String {
        switch error {
        case .expired:
            return String(format: AppLocalization.string("This invite has expired. Ask %@ for a new one.", table: .rooms), owner)
        case .used:
            return String(format: AppLocalization.string("This invite was already used. Ask %@ for a new one.", table: .rooms), owner)
        case .unknown:
            return String(format: AppLocalization.string("This invite isn't valid anymore. Ask %@ for a new one.", table: .rooms), owner)
        case .alreadyJoined:
            return AppLocalization.string("This device already joined. Open Settings to see who's sharing with you.", table: .rooms)
        case .staleBot:
            return String(format: AppLocalization.string(
                "Ask %@ to remove or replace the missing bot, or send you a fresh invite.", table: .rooms), owner)
        case .storeUnreadable:
            return AppLocalization.string("This device's saved guest sign-in can't be read. Reset guest access to join again.", table: .rooms)
        case .unavailable, .unreachable, .timedOut:
            return String(format: AppLocalization.string("Couldn't reach %@'s Hermes. Check your connection and try again.", table: .rooms), owner)
        }
    }

    static var resetTitle: String { AppLocalization.string("Reset guest access?", table: .rooms) }

    static var resetMessage: String {
        AppLocalization.string("This removes the saved guest sign-in on this device. You'll need a new invite to join again.", table: .rooms)
    }

    static var resetFailed: String { AppLocalization.string("Couldn't reset guest access. Try again.", table: .rooms) }
}
