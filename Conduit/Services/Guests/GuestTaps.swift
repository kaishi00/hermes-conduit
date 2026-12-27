import Foundation

/// The guest home a tapped notification opened over whatever was on screen.
struct GuestTapScreen: Identifiable, Equatable {
    let id = UUID()
}

/// A tapped guest notification, from the tap to the guest home that opens its chat. A device with
/// only guest access has that home on screen; with a dashboard, `GuestTapHost` shows one over
/// whatever is there. `openRoute` waits for whichever it is, and one home takes it, once.
extension GuestApp {
    /// How often a tap whose keys or records can't be read is tried again, and how many times.
    static let tapReadDelay: TimeInterval = 0.25
    static let tapReadTries = 20

    /// A tapped push. Usually read at once; one that can't be yet (the Keychain, just after a launch)
    /// is tried again for a few seconds. `other` runs when it isn't a guest's, or nothing says it is.
    func openTapped(delay: TimeInterval = GuestApp.tapReadDelay, tries: Int = GuestApp.tapReadTries,
                    read: @escaping @MainActor () -> GuestNotifications.Tap, other: @escaping @MainActor () -> Void) {
        standDownTap()
        /// True once it's settled. `known` is kept: a sealed push reads as its chat only once.
        func settle(_ known: inout GuestNotifications.Tap, last: Bool) -> Bool {
            if case .unreadable = known { known = read() }
            switch known {
            case .other:
                other()
                return true
            case .guest(let route):
                if store.unreadable { store.reload() }
                guard !store.unreadable || last else { return false }
                open(route)
                return true
            case .unreadable(let isGuests):
                guard last else { return false }
                if isGuests { open(GuestNotifications.guestHome) } else { other() }
                return true
            }
        }
        var known = GuestNotifications.Tap.unreadable(isGuests: false)
        guard !settle(&known, last: tries <= 1) else { return }
        waitingTap = Task { [known] in
            var known = known
            for left in stride(from: tries - 1, to: 0, by: -1) {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                // A newer tap took its place.
                guard !Task.isCancelled else { return }
                if settle(&known, last: left == 1) { return }
            }
        }
    }

    /// A tapped notification: the chat it names, or the guest home for an owner this device no longer has.
    func open(_ route: GuestRoute) {
        waitingTap?.cancel()
        waitingTap = nil
        if store.unreadable { store.reload() }
        taps += 1
        guard let access = store.joined.first(where: { $0.ownerInbox == route.owner }) else {
            // An owner left or gone: the guest home, with whatever chat was open closed.
            openRoute = nil
            homeGeneration += 1
            // With nobody sharing there's no home to show: it says so.
            if !hasAccess, !store.unreadable {
                placedTap = taps
                tapRefused = true
            }
            return
        }
        // A cold launch can be tapped before anything else asked for the sessions.
        refresh()
        var bound = route
        bound.device = access.deviceID
        bound.share = route.bot.flatMap { access.botShares?[$0] }
        openRoute = bound
    }

    /// Something newer was tapped: a guest's tap still waiting is dropped, and its screen closes, so
    /// neither shows over what was asked for since. Unsent words stay with their chats.
    func standDownTap() {
        waitingTap?.cancel()
        waitingTap = nil
        openRoute = nil
        placedTap = taps
        closeTapScreen()
    }

    func closeTapScreen() {
        openRoute = nil
        tapScreenChat = nil
        if tapScreen != nil { tapScreen = nil }
    }

    /// Whether a guest home opens tapped chats: the tap's own when it's up, else the one on screen. Under
    /// something shared from another app the tap gets its own, over it.
    func takesTaps(tapScreen isTapScreen: Bool) -> Bool {
        isTapScreen || (tapScreen == nil && sharedChat == nil)
    }

    /// Gives the newest tap a guest home if there's none on screen to take it. `rootIsHome`: the guest
    /// app is what this device shows, on screen or about to be.
    func placeTap(rootIsHome: Bool) {
        guard placedTap != taps else { return }
        placedTap = taps
        guard tapScreen == nil, sharedChat != nil || !(rootIsHome || homesOnScreen > 0) else { return }
        tapScreen = GuestTapScreen()
    }

    /// The tap's home was put away behind Face ID: its chat opens again with it. Asked once unlocked, since
    /// the home on its way out would take it.
    func keepTapScreenChat() {
        if tapScreen != nil, openRoute == nil { openRoute = tapScreenChat }
    }

    /// The bot a tapped chat is with, by the owner's current list and nothing else: never another bot in
    /// its place. A push that names none (it always does) opens a chat only when there's just one.
    static func tappedBot(_ route: GuestRoute, bots: [GuestBot]) -> GuestBot? {
        guard let id = route.bot else { return bots.count == 1 ? bots.first : nil }
        return bots.first { $0.id == id }
    }

    /// Where a tapped chat opens, or nil for the home alone: its owner left, its bot taken back, or the
    /// sign-in or the sharing it was tapped under ended meanwhile. A bot not on the saved list may have
    /// been shared since, so the owner is asked before it's given up.
    func destination(for route: GuestRoute) async -> (session: GuestSession, bot: GuestBot, chat: String)? {
        guard let chat = route.chat, let session = session(ownerInbox: route.owner) else { return nil }
        if Self.tappedBot(route, bots: session.access.bots) == nil { await session.refreshBots() }
        guard sessions[route.owner] === session, session.isLive,
              route.device == nil || route.device == session.access.deviceID,
              let bot = Self.tappedBot(route, bots: session.access.bots),
              route.share == nil || route.share == session.share(of: bot.id) else { return nil }
        return (session, bot, chat)
    }
}
