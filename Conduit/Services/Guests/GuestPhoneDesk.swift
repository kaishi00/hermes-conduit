import Combine
import Foundation
import UIKit

/// Why a bot's ask got nothing, as the owner's plugin takes it.
enum GuestPhoneRefusal: String {
    case off, denied, failed, over
    case notAllowed = "not_allowed"
    case openApp = "open_app"
}

/// Where Conduit is as an ask comes in.
enum GuestPhonePlace {
    case front
    /// Behind another app or Siri, with the phone unlocked.
    case behind
    /// The phone is locked, or Conduit waits behind its own sign-in.
    case locked

    @MainActor static var current: GuestPhonePlace {
        of(waits: AppStateRuntimeRegistry.shared.appState.guestSharesWait, unlocked: UIApplication.shared.isProtectedDataAvailable,
           onPhone: PhoneScenePresence.isInForeground)
    }

    /// `onPhone`: the phone's own window. CarPlay's keeps the app active with the phone locked or on another app.
    static func of(waits: Bool, unlocked: Bool, onPhone: Bool) -> GuestPhonePlace {
        if waits || !unlocked { return .locked }
        return onPhone ? .front : .behind
    }
}

/// Reads this device's calendar, reminders and location (GuestPhoneReader); a fake stands in for tests.
@MainActor
protocol GuestPhoneReading: AnyObject {
    /// iOS lets Conduit read it now.
    func isAllowed(_ kind: GuestPhoneKind) -> Bool
    /// Asks iOS, showing its prompt the first time.
    func requestAccess(_ kind: GuestPhoneKind) async -> Bool
    /// The answer's `data`, or nil when it couldn't be read.
    func read(_ ask: GuestPhoneAsk) async -> GuestJSON?
}

/// What bots people share with this device may read on it: the switches, and each ask.
///
/// A bot asks in a message's own turn, and only the device that sent it is asked. Every ask is checked
/// here again (`refusal`) as it comes, after the guest's answer, and once more with what was read in
/// hand, so a switch turned off, Pause, Stop, a revoke or iOS taking the permission away also stops
/// one on its way. Nothing is read otherwise, and nothing is kept.
@MainActor
final class GuestPhoneDesk: ObservableObject {
    enum Choice { case once, chat, deny }

    /// An ask waiting for the guest's OK, for its sheet.
    struct Question: Identifiable, Equatable {
        let ask: GuestPhoneAsk
        let botName: String
        let ownerName: String
        /// Asked only because others can see the chat, so it can be allowed for the whole chat.
        let offersChat: Bool
        var id: String { ask.id }
    }

    @Published private(set) var question: Question?
    /// Stops every read on this device, keeping what's chosen.
    @Published var paused: Bool { didSet { defaults.set(paused, forKey: Self.pausedKey) } }
    static let pausedKey = "guest.phone.paused"

    private let reader: GuestPhoneReading
    private let defaults: UserDefaults
    private let now: () -> Date
    private let place: @MainActor () -> GuestPhonePlace
    private var chosen: Choice?
    /// Said no to in this turn: a bot that asks again isn't put to them twice.
    private var denied: Set<String> = []
    /// Asks taken already: an envelope that comes again changes nothing.
    private var taken: Set<String> = []
    /// One at a time, so two asks never put up two sheets.
    private var line: Task<Void, Never>?

    init(reader: GuestPhoneReading? = nil, defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init,
         place: @escaping @MainActor () -> GuestPhonePlace = { GuestPhonePlace.current }) {
        self.reader = reader ?? GuestPhoneReader()
        self.defaults = defaults
        self.now = now
        self.place = place
        paused = defaults.bool(forKey: Self.pausedKey)
    }

    func attach(_ session: GuestSession) {
        session.phoneOffers = { [weak self, weak session] bot in
            guard let self, let session else { return nil }
            return self.offers(bot, in: session)
        }
        session.onPhoneAsk = { [weak self, weak session] ask in
            guard let self, let session else { return }
            self.take(ask, from: session)
        }
        session.onStop = { [weak self, weak session] turn in
            guard let self, let session else { return }
            self.noteStop(turn, in: session)
        }
    }

    // MARK: Stop

    /// Turns the guest stopped, by owner and turn, with when. Kept apart from the Keychain's record, which
    /// may refuse the write: a Stop that was neither saved there nor heard by the owner still holds after a relaunch.
    static let stoppedKey = "guest.phone.stopped"
    private static let stopKept: TimeInterval = 7 * 86_400

    private func noteStop(_ turn: String, in session: GuestSession) {
        var stops = defaults.dictionary(forKey: Self.stoppedKey) as? [String: Double] ?? [:]
        let at = now().timeIntervalSince1970
        // An ask lives about a minute; one this old can't come any more.
        stops = stops.filter { at - $0.value < Self.stopKept }
        stops[key(turn, session)] = at
        defaults.set(stops, forKey: Self.stoppedKey)
    }

    private func isStopped(_ turn: String, in session: GuestSession) -> Bool {
        session.stoppedTurns.contains(turn) || defaults.dictionary(forKey: Self.stoppedKey)?[key(turn, session)] != nil
    }

    // MARK: The switches

    /// What a bot may read here now.
    func choices(_ bot: String, in session: GuestSession) -> GuestPhoneChoices? {
        guard let saved = session.phoneChoices(of: bot) else { return nil }
        if let newer = unsaved[key(bot, session)], newer.grant == saved.grant, newer.share == saved.share { return newer }
        // What's saved is older than something turned off since: nothing of it counts until it's chosen again.
        return isHeld(bot, session) ? GuestPhoneChoices(grant: saved.grant, share: saved.share) : saved
    }

    func isOn(_ kind: GuestPhoneKind, bot: String, in session: GuestSession) -> Bool {
        choices(bot, in: session)?.kinds.contains(kind) == true
    }

    private func offers(_ bot: String, in session: GuestSession) -> [GuestPhoneKind] {
        guard !paused, let choices = self.choices(bot, in: session) else { return [] }
        return GuestPhoneKind.allCases.filter(choices.kinds.contains)
    }

    /// Asks the owner which grant each bot is under now, so a switch chosen under an older one shows off
    /// before the bot asks. One that can't be checked stays: the ask itself is checked anyway.
    func recheck(_ session: GuestSession) async {
        for bot in session.access.bots.map(\.id) { await recheck(bot, in: session) }
    }

    private func recheck(_ bot: String, in session: GuestSession) async {
        guard let chosen = choices(bot, in: session), let grant = try? await session.classicGrant(bot: bot),
              grant != chosen.grant, choices(bot, in: session)?.grant == chosen.grant else { return }
        let gone = session.update { access in access.phoneChoices?.removeValue(forKey: bot) }
        settle(gone, bot, session, else: GuestPhoneChoices(grant: chosen.grant, share: chosen.share))
    }

    enum TurnOnFailure: Equatable { case notAllowed, unreachable }

    /// Turns a kind on once the guest has read what it means: iOS is asked, then the owner for the
    /// grant it's for. Nil when it's on.
    func turnOn(_ kind: GuestPhoneKind, bot: String, in session: GuestSession) async -> TurnOnFailure? {
        let share = session.share(of: bot)
        guard await reader.requestAccess(kind) else { return .notAllowed }
        guard let grant = try? await session.classicGrant(bot: bot), session.isLive, session.share(of: bot) == share else { return .unreachable }
        var next = GuestPhoneChoices(grant: grant, share: share)
        if let now = choices(bot, in: session), now.grant == grant, now.share == share { next = now }
        if !next.kinds.contains(kind) { next.kinds.append(kind) }
        guard save(next, bot: bot, in: session) else { return .unreachable }
        settle(true, bot, session, else: next)
        return nil
    }

    /// Off at once, with what was allowed for whole chats.
    func turnOff(_ kind: GuestPhoneKind, bot: String, in session: GuestSession) {
        change(bot, in: session) { choices in
            choices.kinds.removeAll { $0 == kind }
            if kind == .location { choices.alwaysLocation = false }
            choices.chats = choices.chats.mapValues { $0.filter { $0 != kind } }.filter { !$0.value.isEmpty }
        }
    }

    func setAlwaysLocation(_ on: Bool, bot: String, in session: GuestSession) {
        change(bot, in: session) { $0.alwaysLocation = on && $0.kinds.contains(.location) }
    }

    private func change(_ bot: String, in session: GuestSession, _ edit: (inout GuestPhoneChoices) -> Void) {
        guard var next = choices(bot, in: session) else { return }
        edit(&next)
        settle(save(next, bot: bot, in: session), bot, session, else: next)
    }

    /// A change the Keychain won't take counts all the same until Conduit quits. After that everything for
    /// the bot is off until something is chosen again: a failed save never brings a switch back on.
    private func settle(_ saved: Bool, _ bot: String, _ session: GuestSession, else choices: GuestPhoneChoices) {
        let key = key(bot, session)
        unsaved[key] = saved ? nil : choices
        var held = Set(defaults.stringArray(forKey: Self.heldKey) ?? [])
        guard saved ? held.remove(key) != nil : held.insert(key).inserted else { return }
        defaults.set(held.sorted(), forKey: Self.heldKey)
    }

    static let heldKey = "guest.phone.held"
    private func isHeld(_ bot: String, _ session: GuestSession) -> Bool {
        defaults.stringArray(forKey: Self.heldKey)?.contains(key(bot, session)) == true
    }

    private func save(_ choices: GuestPhoneChoices, bot: String, in session: GuestSession) -> Bool {
        session.update { access in
            var all = access.phoneChoices ?? [:]
            all[bot] = choices
            access.phoneChoices = all
        }
    }

    /// Changes the Keychain didn't take, by owner and bot.
    @Published private var unsaved: [String: GuestPhoneChoices] = [:]
    private func key(_ id: String, _ session: GuestSession) -> String { session.access.ownerInbox + "|" + id }

    // MARK: An ask

    private func take(_ ask: GuestPhoneAsk, from session: GuestSession) {
        guard taken.insert(ask.id).inserted else { return }
        let before = line
        line = Task { [weak self] in
            await before?.value
            await self?.answer(ask, from: session)
        }
    }

    private func answer(_ ask: GuestPhoneAsk, from session: GuestSession) async {
        // Days it can't say or read are never put to the guest.
        let days = [ask.from, ask.to].compactMap { $0 }
        if days.contains(where: { GuestPhoneDays.start($0) == nil }) || (ask.kind == .calendar && days.count < 2) {
            return await refuse(ask, refusal(ask, in: session) ?? .failed, from: session)
        }
        /// The guest said yes to this very ask. Without it, what stood for a yes must stand to the end.
        var approved = false
        func verdict() -> GuestPhoneRefusal? {
            refusal(ask, in: session) ?? (!approved && needsOK(ask, in: session) ? .denied : nil)
        }
        if refusal(ask, in: session) == nil, needsOK(ask, in: session) {
            switch await put(ask, from: session) {
            case .deny: denied.insert(Self.denial(ask))
            case .chat:
                approved = true
                // Not for an ask that ended as they tapped: its sheet was already on its way out.
                if verdict() == nil { change(ask.bot, in: session) { $0.chats[ask.chat, default: []].append(ask.kind) } }
            case .once: approved = true
            case nil:
                // It went away unanswered: never a yes, even if everything stands again by now.
                return await refuse(ask, refusal(ask, in: session) ?? .openApp, from: session)
            }
        }
        if let code = verdict() { return await refuse(ask, code, from: session) }
        guard let data = await reader.read(ask) else {
            return await refuse(ask, verdict() ?? .failed, from: session)
        }
        // Once more after a moment without the network, each time only if it still may.
        for attempt in 0..<2 {
            if let code = verdict() { return await refuse(ask, code, from: session) }
            if await session.answerPhone(ask, [.init("ok", .bool(true)), .init("data", data)]) { return }
            if attempt == 0 { try? await Task.sleep(nanoseconds: 1_000_000_000) }
        }
    }

    private func refuse(_ ask: GuestPhoneAsk, _ code: GuestPhoneRefusal, from session: GuestSession) async {
        guard code != .over else { return }  // nobody waits for it any more
        _ = await session.answerPhone(ask, [.init("ok", .bool(false)), .init("code", .string(code.rawValue))])
        // One of the two grants is over. If it's the one the switches are for, they show it.
        if let grant = choices(ask.bot, in: session)?.grant, grant != ask.grant { await recheck(ask.bot, in: session) }
    }

    /// Why an ask gets nothing as things are now; nil while it may be answered.
    private func refusal(_ ask: GuestPhoneAsk, in session: GuestSession) -> GuestPhoneRefusal? {
        guard session.isLive, !session.leaving, session.access.takesPhone, now() < ask.until, !isStopped(ask.turn, in: session),
              let open = session.access.openTurns.first(where: { $0.turn == ask.turn }), open.bot == ask.bot, open.stopped != true,
              session.access.bots.contains(where: { $0.id == ask.bot }), open.share == session.share(of: ask.bot),
              (session.chatOfTurn[ask.turn] ?? ask.chat) == ask.chat else { return .over }
        guard !paused, let choices = self.choices(ask.bot, in: session),
              choices.kinds.contains(ask.kind) else { return .off }
        guard choices.grant == ask.grant else { return .off }
        guard !denied.contains(Self.denial(ask)) else { return .denied }
        guard reader.isAllowed(ask.kind) else { return .notAllowed }
        switch place() {
        case .front: return nil
        // Never into a chat others can see, though it was allowed for that chat: the guest isn't here to see it go.
        case .behind: return ask.kind == .location || ask.shared || needsOK(ask, in: session) ? .openApp : nil
        case .locked: return .openApp
        }
    }

    /// Asked for each time: location, unless always allowed, and anything in a chat others can see,
    /// unless allowed for that chat.
    private func needsOK(_ ask: GuestPhoneAsk, in session: GuestSession) -> Bool {
        eachTime(ask, in: session) || (ask.shared && choices(ask.bot, in: session)?.chats[ask.chat]?.contains(ask.kind) != true)
    }

    private func eachTime(_ ask: GuestPhoneAsk, in session: GuestSession) -> Bool {
        ask.kind == .location && choices(ask.bot, in: session)?.alwaysLocation != true
    }

    private static func denial(_ ask: GuestPhoneAsk) -> String { ask.turn + "|" + ask.kind.rawValue }

    /// Puts the ask to the guest, until they answer or it's over. Nil when it was over first.
    private func put(_ ask: GuestPhoneAsk, from session: GuestSession) async -> Choice? {
        chosen = nil
        question = Question(ask: ask, botName: session.access.bots.first { $0.id == ask.bot }?.name ?? ask.bot,
                            ownerName: session.access.ownerName, offersChat: ask.shared && !eachTime(ask, in: session))
        while chosen == nil, refusal(ask, in: session) == nil { try? await Task.sleep(nanoseconds: 100_000_000) }
        question = nil
        return chosen
    }

    func choose(_ choice: Choice, for id: String) {
        guard question?.id == id, chosen == nil else { return }
        chosen = choice
    }
}
