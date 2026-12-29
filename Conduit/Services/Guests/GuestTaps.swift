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
    /// is tried again for a few seconds. `first`: what it read as when tapped. `guest` runs once, as soon
    /// as it's known to be a guest's, `other` when it isn't one, or nothing ever said it is.
    func openTapped(first: GuestNotifications.Tap = .unreadable(isGuests: false),
                    delay: TimeInterval = GuestApp.tapReadDelay, tries: Int = GuestApp.tapReadTries,
                    read: @escaping @MainActor () -> GuestNotifications.Tap,
                    guest: @escaping @MainActor () -> Void = {}, other: @escaping @MainActor () -> Void) {
        dropWaitingTap()
        /// True once it's settled. `known` is kept: a sealed push reads as its chat only once, and one
        /// known to be a guest's stays one, whatever a later read can't say. `told`: `guest` has run.
        func settle(_ known: inout GuestNotifications.Tap, told: inout Bool, last: Bool) -> Bool {
            if case .unreadable(let isGuests) = known {
                known = read()
                if isGuests, known == .other { known = .guest(GuestNotifications.guestHome) }
                if isGuests, case .unreadable = known { known = .unreadable(isGuests: true) }
            }
            // Before the records are read: an older dashboard's tap mustn't open while this one waits.
            switch known {
            case .guest, .unreadable(isGuests: true):
                if !told {
                    told = true
                    guest()
                }
            case .unreadable, .other: break
            }
            switch known {
            case .guest(let route):
                if store.unreadable { store.reload() }
                guard !store.unreadable || last else { return false }
                // Records still unreadable can't say whether it's shared now.
                open(store.unreadable ? GuestNotifications.guestHome : route)
                return true
            case .unreadable(isGuests: true):
                guard last else { return false }
                open(GuestNotifications.guestHome)
                return true
            case .unreadable where !last:
                return false
            case .unreadable, .other:
                standDownTap()
                other()
                return true
            }
        }
        var known = first, told = false
        guard !settle(&known, told: &told, last: tries <= 1) else { return }
        waitingTap = Task { [known, told] in
            var known = known, told = told
            for left in stride(from: tries - 1, to: 0, by: -1) {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                // A newer tap took its place.
                guard !Task.isCancelled else { return }
                if settle(&known, told: &told, last: left == 1) { return }
            }
        }
    }

    /// A tapped notification: the chat it names, or the guest home for an owner this device no longer has.
    func open(_ route: GuestRoute) {
        dropWaitingTap()
        if store.unreadable { store.reload() }
        taps += 1
        guard store.joined.contains(where: { $0.ownerInbox == route.owner }) else {
            // An owner left or gone: the guest home, with whatever chat was open closed.
            tapScreenChat = nil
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
        openRoute = bound(route)
    }

    /// The route with this device's sign-in and the bot's sharing as they are now. A bot on the list with
    /// no sharing id of its own (an older record) is that sharing too, not any later one.
    func bound(_ route: GuestRoute) -> GuestRoute {
        guard let access = store.joined.first(where: { $0.ownerInbox == route.owner }) else { return route }
        var bound = route
        bound.device = access.deviceID
        bound.share = access.bots.first { $0.id == route.bot }.map { access.botShares?[$0.id] ?? "" }
        return bound
    }

    /// A newer tap: whatever an older guest's was still waiting for is dropped.
    func dropWaitingTap() {
        waitingTap?.cancel()
        waitingTap = nil
        openRoute = nil
        // Its chat isn't open yet in the tap's screen: put away and shown again, that's on what is, or the home.
        tapScreenChat = tapScreenShown
        tapRefused = false
        tapOrder += 1
    }

    /// Something newer was tapped: a guest's tap still waiting is dropped, and its screen closes, so
    /// neither shows over what was asked for since. Unsent words stay with their chats.
    func standDownTap() {
        dropWaitingTap()
        placedTap = taps
        closeTapScreen()
    }

    func closeTapScreen() {
        openRoute = nil
        tapScreenChat = nil
        tapScreenShown = nil
        tapScreenOpen = nil
        if tapScreen != nil { tapScreen = nil }
    }

    /// Something of the guest's own is over the home on screen: a chat shared from another app, or a
    /// tapped invite's Join card. A tap gets its own home over it, and it stays as it was.
    private var homeIsCovered: Bool { sharedChat != nil || linkedInvite != nil }

    /// Whether a guest home opens tapped chats: the tap's own when it's up, else the one on screen.
    func takesTaps(tapScreen isTapScreen: Bool) -> Bool {
        isTapScreen || (tapScreen == nil && !homeIsCovered)
    }

    /// Gives the newest tap a guest home if there's none on screen to take it. `rootIsHome`: the guest
    /// app is what this device shows, on screen or about to be.
    func placeTap(rootIsHome: Bool) {
        guard placedTap != taps else { return }
        placedTap = taps
        guard tapScreen == nil, homeIsCovered || !(rootIsHome || homesOnScreen > 0) else { return }
        tapScreen = GuestTapScreen()
    }

    /// A guest home (not the tap's own) left the screen. One on its way out as a notification was tapped
    /// still counted, so the tap got no home of its own: the last to go has it placed again, one it took as
    /// it went included.
    func homeLeft(now: Date = Date()) {
        homesOnScreen = max(0, homesOnScreen - 1)
        guard homesOnScreen == 0, tapScreen == nil else { return }
        if openRoute == nil, let takenTap, takenTap.order == tapOrder, now.timeIntervalSince(takenTap.at) < 2 {
            openRoute = takenTap.route
        }
        takenTap = nil
        if openRoute != nil { taps += 1 }
    }

    /// The new chat open in the tap's screen has its id: put away and shown again, it's back on that chat,
    /// under the sign-in and sharing it was started with.
    func tapScreenChatNamed(_ chat: String, open: UUID) {
        guard tapScreenOpen == open, var shown = tapScreenShown, shown.chat == nil else { return }
        // Not another one being opened over it.
        let isNext = tapScreenChat == shown
        shown.chat = chat
        tapScreenShown = shown
        if isNext { tapScreenChat = shown }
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
              route.share == nil || route.share == (session.share(of: bot.id) ?? "") else { return nil }
        return (session, bot, chat)
    }
}
