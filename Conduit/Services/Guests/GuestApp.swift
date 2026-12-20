import Combine
import Foundation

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
    static let shared = GuestApp()

    let store: GuestAccessStore
    @Published private(set) var sessions: [String: GuestSession] = [:]
    /// Each joined owner's files and bot pictures, shared by its chats (stage 3).
    @Published private(set) var downloads: [String: GuestDownloads] = [:]
    /// A tapped notification's chat, for the guest app to open.
    @Published var openRoute: GuestRoute?
    /// Goes up for a tapped notification that opens the guest home: the home closes what's open.
    @Published private(set) var homeGeneration = 0
    @Published var revokedNotice: GuestRevokedNotice?
    /// Guest settings' "Have your own Hermes?": the sign-in screen over the guest app.
    @Published var wantsOwnLogin = false
    /// An invite link another app opened (a tap in Messages, the Camera's scan): Join as guest shows its card.
    @Published var linkedInvite: GuestLinkedInvite?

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

    private let mailbox: (URL) -> GuestMailboxing
    /// Where fetched files and bot pictures are kept (a temp folder in tests).
    private let downloadsRoot: URL
    private var watching: AnyCancellable?
    @Published private var finishing: Set<String> = []
    /// Joins the Join card is sending now: their saved record is the card's, so it neither routes to
    /// the guest app (the card would go, and its errors with it) nor gets finished a second time.
    @Published private(set) var joiningHere: Set<String> = []

    /// How long a background finish that failed waits before its next try.
    private let finishRetryDelay: TimeInterval
    static let finishTries = 5

    init(store: GuestAccessStore? = nil, mailbox: @escaping (URL) -> GuestMailboxing = { GuestMailbox(url: $0) },
         finishRetryDelay: TimeInterval = 15, downloadsRoot: URL = GuestDownloads.defaultRoot) {
        self.store = store ?? GuestAccessStore()
        self.mailbox = mailbox
        self.finishRetryDelay = finishRetryDelay
        self.downloadsRoot = downloadsRoot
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
        let joined = store.joined
        let inboxes = Set(joined.map(\.ownerInbox))
        for (inbox, session) in sessions where !inboxes.contains(inbox) {
            session.stop()
            sessions.removeValue(forKey: inbox)
            forgetFiles(of: session.access)
        }
        for access in joined where sessions[access.ownerInbox] == nil {
            let session = GuestSession(access: access, store: store, mailbox: mailbox(access.mailbox))
            session.onRevoked = { [weak self] gone in
                self?.revokedNotice = GuestRevokedNotice(ownerName: gone.ownerName, bots: gone.bots)
                self?.forgetFiles(of: gone)
            }
            sessions[access.ownerInbox] = session
            downloads[access.ownerInbox] = GuestDownloads(owner: access.ownerInbox, root: downloadsRoot, session: session)
            GuestUploads(owner: access.ownerInbox, session: session).sweep()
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
        let access = store.access(ownerInbox: ownerInbox)
        let left: Bool
        if let session = sessions[ownerInbox] {
            left = await session.leave()
        } else {
            left = store.remove(ownerInbox: ownerInbox)
        }
        guard left else { return false }
        sessions.removeValue(forKey: ownerInbox)
        if let access { forgetFiles(of: access) }
        return true
    }

    /// A tapped notification: the chat it names, or the guest home for an owner this device no longer has.
    func open(_ route: GuestRoute) {
        guard store.joined.contains(where: { $0.ownerInbox == route.owner }) else {
            // An owner left or gone: the guest home, with whatever chat was open closed.
            openRoute = nil
            homeGeneration += 1
            return
        }
        openRoute = route
    }

    /// Leave or revoke: this owner's notification key, fetched files and staged uploads go.
    private func forgetFiles(of access: GuestAccess) {
        if let kid = access.pushKid { GuestNotifications.removeKey(kid: kid) }
        let inbox = access.ownerInbox
        if let kept = downloads.removeValue(forKey: inbox) {
            kept.wipe()
        } else {
            try? FileManager.default.removeItem(at: downloadsRoot.appendingPathComponent(inbox, isDirectory: true))
        }
        try? FileManager.default.removeItem(at: GuestUploads.defaultRoot.appendingPathComponent(inbox, isDirectory: true))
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
        phase = .card(invite)
        app.cardShows(text)
        return true
    }

    func pasteRefused() {
        error = AppLocalization.string("The clipboard has no guest invite.", table: .rooms)
    }

    /// Go on the invite box with text that holds no invite.
    func typedRefused() {
        error = Self.typedRefusal
    }

    /// The box changed: its refusal was for the text that was there.
    func typedEdited() {
        if error == Self.typedRefusal { error = nil }
    }

    private static var typedRefusal: String { AppLocalization.string("That isn't a guest invite link.", table: .rooms) }

    func scanAgain() {
        error = nil
        phase = .scanning
        release()
    }

    /// The Join screen went away: a join it left saved is the guest app's now.
    func close() { release() }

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
            release()
            app.refresh()
            phase = .joined(access)
        } catch let failure as GuestJoinError {
            error = Self.message(failure, owner: invite.owner)
            phase = .card(invite)
        } catch {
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

    static func privacyNote(_ invite: GuestInvite) -> String {
        String(format: AppLocalization.string(
            "These bots run on %1$@'s computer, so %2$@ can read anything you send them, even in a private chat.", table: .rooms),
               invite.owner, invite.owner)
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
        case .storeUnreadable:
            return String(format: AppLocalization.string("This device can't read your saved guest sign-in. Join again with a new invite from %@.", table: .rooms), owner)
        case .unavailable, .unreachable, .timedOut:
            return String(format: AppLocalization.string("Couldn't reach %@'s Hermes. Check your connection and try again.", table: .rooms), owner)
        }
    }
}
