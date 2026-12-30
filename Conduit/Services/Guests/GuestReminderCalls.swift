import AudioToolbox
import CallKit
import Combine
import Foundation
import UIKit
import UserNotifications

/// One reminder that calls, the time it came round.
struct GuestRing: Identifiable, Equatable, Sendable {
    /// `<reminder>.<due>`: the same on every device, and what `guest.ring` answers.
    let id: String
    /// The exact sharing it's from: two owners can share bots with one name.
    let guest: ShareDraftGuest
    let botName: String
    let ownerName: String
    var text: String
    let until: Date
}

/// The ring while Conduit is open: a system alert sound, so Silent mode silences it as it does the notification.
@MainActor
protocol GuestRingSounding: AnyObject {
    func start()
    func stop()
}

@MainActor
final class GuestRingSound: GuestRingSounding {
    private var sound: SystemSoundID = 0
    private var ringing = 0

    /// One already sounding goes on, not from its beginning.
    func start() {
        guard sound == 0, let url = Bundle.main.url(forResource: "guest-reminder-ring", withExtension: "wav"),
              AudioServicesCreateSystemSoundID(url as CFURL, &sound) == kAudioServicesNoError else { return }
        play(ringing)
    }

    private func play(_ run: Int) {
        guard run == ringing, sound != 0 else { return }
        // Called back off the main thread.
        AudioServicesPlayAlertSoundWithCompletion(sound) { @Sendable [weak self] in
            Task { @MainActor [weak self] in self?.play(run) }
        }
    }

    func stop() {
        ringing += 1
        guard sound != 0 else { return }
        AudioServicesDisposeSystemSoundID(sound)
        sound = 0
    }
}

/// A guest's reminder that calls, on this device: it rings, and once answered here a voice on this device
/// reads the fixed words. No microphone, turn, provider or chat is part of it. The owner's Hermes settles
/// who answered: only its ok speaks, so two devices never both do. Anything else shows the words and why.
@MainActor
final class GuestReminderCalls: ObservableObject {
    enum Phase: Equatable {
        case ringing
        /// Answer was tapped; `asked` once the owner's Hermes was asked, which waits for the screen to be up.
        case answering(asked: Bool)
        case speaking
        /// Read aloud: whole, or cut short.
        case said(cut: Bool)
        /// Not read aloud, and why.
        case notSaid(String)
    }

    @Published private(set) var ring: GuestRing?
    @Published private(set) var phase: Phase = .ringing

    private unowned let app: GuestApp
    private let audio: VoiceAudioSessionCoordinator
    private let sound: GuestRingSounding
    private let readout: GuestReadout
    private let now: () -> Date
    private let isActive: @MainActor () -> Bool
    private let isOnPhone: @MainActor () -> Bool
    /// A dashboard's sign-in is over Conduit: no sheet, so nothing is answered or read aloud.
    private let isCovered: @MainActor () -> Bool
    private let retryDelay: TimeInterval
    private let clearNotifications: @MainActor (@escaping @Sendable (GuestRingTap) -> Bool) -> Void
    /// Answered, declined or over, on this device or another: its other half (push or mailbox) comes too late to ring.
    private var settled: [String] = []
    /// When an owner took a bot back: a reminder from before that isn't the later sharing's.
    private var takenBack: [String: Date] = [:]
    /// Its push makes no sound: it's on screen, and quiet.
    private var isSilent = false
    private var lease: VoiceAudioLease?
    private var work: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var ending: AnyCancellable?
    private static let callObserver = CXCallObserver()

    init(app: GuestApp, audio: VoiceAudioSessionCoordinator? = nil, sound: GuestRingSounding? = nil,
         readout: GuestReadout? = nil, now: @escaping () -> Date = Date.init,
         isActive: @escaping @MainActor () -> Bool = { GuestReminderCalls.isInUse },
         isOnPhone: (@MainActor () -> Bool)? = nil,
         isCovered: @escaping @MainActor () -> Bool = { AppStateRuntimeRegistry.shared.appState.guestSharesWait },
         retryDelay: TimeInterval = 3,
         clearNotifications: @escaping @MainActor (@escaping @Sendable (GuestRingTap) -> Bool) -> Void = { GuestReminderCalls.clearDelivered($0) }) {
        self.app = app
        self.audio = audio ?? .shared
        self.sound = sound ?? GuestRingSound()
        self.readout = readout ?? GuestReadout()
        self.now = now
        self.isActive = isActive
        self.isOnPhone = isOnPhone ?? { GuestReminderCalls.callObserver.calls.contains { !$0.hasEnded } }
        self.isCovered = isCovered
        self.retryDelay = retryDelay
        self.clearNotifications = clearNotifications
    }

    // MARK: - From the owner's Hermes

    /// Conduit is in front on the device itself, where a ring can be seen and answered.
    static var isInUse: Bool {
        isInUse(active: UIApplication.shared.applicationState == .active, onPhone: PhoneScenePresence.isInForeground,
                covered: AppStateRuntimeRegistry.shared.appState.guestSharesWait)
    }

    /// `onPhone`: the phone's own window. CarPlay's keeps the app active with the phone locked or on another app.
    /// `covered`: a dashboard's sign-in is over it, and GuestRingHost shows nothing.
    static func isInUse(active: Bool, onPhone: Bool, covered: Bool) -> Bool { active && onPhone && !covered }

    /// How a ring's notification shows while the app is active: without its sound only where Conduit rings itself.
    static func presentation(inUse: Bool) -> UNNotificationPresentationOptions { inUse ? [.banner, .list] : [.banner, .list, .sound] }

    /// A `guest.reminder` with `ring`. Rings only on a Conduit that's in use, and never over another call or
    /// ring: its notification and its card on the guest home are there either way. False when it didn't.
    @discardableResult
    func offer(id: String, bot: String, text: String, until: Date, silent: Bool = false, from session: GuestSession) -> Bool {
        guard isActive(), until > now(), !isBusy, !isOnPhone(), !isSettled(id, session.access.ownerInbox),
              let ring = make(id: id, bot: bot, text: text, until: until, session: session), claim() else { return false }
        isSilent = silent
        begin(ring, .ringing)
        return true
    }

    /// Its push, come while Conduit is in use: rings here too, for the mailbox may be out of reach. False when
    /// it can't, another call or ring being on included, and its notification has to. One that's over here
    /// already (answered, taken back, its guest gone) makes no sound at all: nothing is left to answer.
    func offer(_ tap: GuestRingTap) -> Bool {
        guard isActive() else { return false }
        guard tap.ring.isRinging(at: now()), !isSettled(tap.ring.id, tap.owner) else { return true }
        if app.store.unreadable { app.store.reload() }
        app.refresh()
        // Records that can't be read say nothing about who still shares, so its notification rings.
        guard let session = app.session(ownerInbox: tap.owner) else { return !app.store.unreadable }
        // A bot this phone's list doesn't have yet can have been shared a moment ago: its notification rings.
        if session.isLive, !session.leaving, !session.access.bots.contains(where: { $0.id == tap.bot }),
           takenBack[Self.key(tap.bot, tap.owner)].map({ Self.due(tap.ring.id) >= $0 }) ?? true { return false }
        guard make(id: tap.ring.id, bot: tap.bot, text: tap.text, until: tap.ring.until, session: session) != nil else { return true }
        // Its other half came first.
        if ring?.id == tap.ring.id, ring?.guest.owner == tap.owner {
            if tap.isSilent, phase == .ringing {
                isSilent = true
                sound.stop()
            }
            return true
        }
        return offer(id: tap.ring.id, bot: tap.bot, text: tap.text, until: tap.ring.until, silent: tap.isSilent, from: session)
    }

    /// `guest.ring_over`: another device settled it, or nobody did.
    func over(id: String, outcome: String, from session: GuestSession) {
        settle(id, session.access.ownerInbox)
        if outcome == "withdrawn" { session.dismissArrivedReminder(id: id) }
        guard let ring, ring.id == id, ring.guest.owner == session.access.ownerInbox else { return }
        // An answer that failed leaves its words up to read. One still on the way isn't read once they're taken back.
        var isUnread = false
        switch phase {
        case .notSaid, .answering: isUnread = true
        default: break
        }
        guard isWaiting || (isUnread && outcome == "withdrawn") else { return }
        // Taken back: its words aren't shown any more either.
        if outcome == "withdrawn" { self.ring?.text = "" }
        finish(.notSaid(GuestRingNotifications.overText(outcome)))
    }

    /// Bots the owner took back. Their notifications go, and shared again later, nothing from before rings.
    func tookBack(_ bots: Set<String>, from session: GuestSession) {
        let owner = session.access.ownerInbox
        for bot in bots { takenBack[Self.key(bot, owner)] = now() }
        clearNotifications { $0.owner == owner && bots.contains($0.bot) }
    }

    // MARK: - From its notification

    /// Answer, or a tap on the notification itself: the same screen, answered already or still ringing.
    /// False when that sharing is over (nothing to answer, and no other bot does), or while another one rings
    /// or is read: that one stays, and the guest home has this one's card.
    @discardableResult
    func open(_ tap: GuestRingTap, answer: Bool) -> Bool {
        if app.store.unreadable { app.store.reload() }
        app.refresh()
        guard let session = app.session(ownerInbox: tap.owner),
              let ring = make(id: tap.ring.id, bot: tap.bot, text: tap.text, until: tap.ring.until, session: session) else { return false }
        let isUp = self.ring?.id == ring.id && self.ring?.guest == ring.guest
        // Already up, or answered already: a second tap asks nothing again. One that couldn't be
        // answered (the owner out of reach, another call on) is tried again.
        if isUp, isBusy || !answer || isSettled(ring.id, tap.owner) {
            if tap.isSilent, phase == .ringing {
                isSilent = true
                sound.stop()
            }
            if answer { self.answer() }
            return true
        }
        guard !isSettled(ring.id, tap.owner) else { return false }
        guard !isBusy else { return false }
        isSilent = tap.isSilent
        guard !isOnPhone(), claim() else {
            begin(ring, .notSaid(Self.soundTaken))
            return true
        }
        begin(ring, answer ? .answering(asked: false) : .ringing)
        // Its screen is there already, so it won't say again that it's up.
        if isUp { shown() }
        return true
    }

    /// Decline on the notification, in the background.
    func decline(_ tap: GuestRingTap) async {
        if app.store.unreadable { app.store.reload() }
        app.refresh()
        guard let session = app.session(ownerInbox: tap.owner), session.isLive,
              session.access.bots.contains(where: { $0.id == tap.bot }) else { return }
        if ring?.id == tap.ring.id, ring?.guest.owner == tap.owner { close() }
        settle(tap.ring.id, tap.owner)
        let guest = ShareDraftGuest(owner: tap.owner, bot: tap.bot, share: session.share(of: tap.bot))
        await tellDeclined(tap.ring.id, until: tap.ring.until, guest, session, app)
    }

    /// Decline on one that can't be read yet (the Keychain, just after a launch): tried again for a few seconds.
    func decline(delay: TimeInterval = GuestApp.tapReadDelay, tries: Int = GuestApp.tapReadTries,
                 read: @MainActor () -> GuestRingTap?) async {
        for _ in 0..<tries {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            if let tap = read() { return await decline(tap) }
        }
    }

    // MARK: - On its screen

    /// The screen is up. Nothing rings or speaks without one to stop it on.
    func shown() {
        guard !isCovered() else { return }
        switch phase {
        // Up only as its minute ended: missed, not a last short ring.
        case .ringing where ring.map { now() >= $0.until } ?? true: finish(.notSaid(missed))
        case .ringing: if !isSilent { sound.start() }
        case .answering(asked: false): ask()
        default: break
        }
    }

    func answer() {
        guard ring != nil, phase == .ringing else { return }
        sound.stop()
        phase = .answering(asked: false)
        // Answered on its notification with the sign-in over its screen: asked once that's back.
        if !isCovered() { ask() }
    }

    func decline() {
        guard let ring, phase == .ringing else { return }
        let session = app.sharing(ring.guest)?.session
        close()
        settle(ring.id, ring.guest.owner)
        guard let session else { return }
        Task { [app] in await tellDeclined(ring.id, until: ring.until, ring.guest, session, app) }
    }

    /// Returns after the first try, for a notification's button has little time. One the owner's Hermes
    /// didn't hear is said again while its minute lasts and the bot is still shared. `app` is held for that
    /// long: this manager only borrows it.
    private func tellDeclined(_ id: String, until: Date, _ guest: ShareDraftGuest, _ session: GuestSession, _ app: GuestApp) async {
        guard await !isHeard(id, session) else { return }
        Task { [now, retryDelay] in
            while now() < until {
                try? await Task.sleep(for: .seconds(retryDelay))
                guard now() < until, app.sharing(guest) != nil else { return }
                if await isHeard(id, session) { return }
            }
        }
    }

    /// Whether the owner's Hermes has the decline, or has no use for it any more.
    private func isHeard(_ id: String, _ session: GuestSession) async -> Bool {
        do {
            _ = try await session.settleRing(id: id, answer: false)
            return true
        } catch {
            return ["taken", "over", "gone", "revoked", "not_yours"].contains((error as? GuestRequestError)?.code ?? "")
        }
    }

    /// Done, or Stop while it's being read.
    func close() {
        quiet()
        ending = nil
        ring = nil
        phase = .ringing
    }

    /// Conduit left the screen: the ring stops, and its notification still offers Answer.
    func left() {
        if phase == .ringing { sound.stop() }
    }

    /// A dashboard's sign-in came over its screen: it falls silent, and what's left is there to read after.
    func covered() {
        switch phase {
        case .ringing: sound.stop()
        case .speaking: finish(.said(cut: true))
        default: break
        }
    }

    // MARK: - Parts

    static var soundTaken: String { AppLocalization.string("Another call is on, so it wasn't read aloud.", table: .rooms) }
    private var missed: String { AppLocalization.string("Missed reminder") }

    /// Not asked yet: ringing, or answered with its screen still to come.
    private var isWaiting: Bool { phase == .ringing || phase == .answering(asked: false) }

    /// One is on screen that isn't finished.
    private var isBusy: Bool {
        guard ring != nil else { return false }
        switch phase {
        case .said, .notSaid: return false
        default: return true
        }
    }

    private func make(id: String, bot: String, text: String, until: Date, session: GuestSession) -> GuestRing? {
        guard session.isLive, !session.leaving, let shared = session.access.bots.first(where: { $0.id == bot }) else { return nil }
        if let since = takenBack[Self.key(bot, session.access.ownerInbox)], Self.due(id) < since { return nil }
        return GuestRing(id: id, guest: ShareDraftGuest(owner: session.access.ownerInbox, bot: bot, share: session.share(of: bot)),
                         botName: shared.name, ownerName: session.access.ownerName, text: text, until: until)
    }

    private static func key(_ id: String, _ owner: String) -> String { "\(owner)/\(id)" }

    /// When it was due: the second half of its id.
    private static func due(_ id: String) -> Date {
        Date(timeIntervalSince1970: id.split(separator: ".").last.flatMap { TimeInterval($0) } ?? 0)
    }

    private func isSettled(_ id: String, _ owner: String) -> Bool { settled.contains(Self.key(id, owner)) }

    private func settle(_ id: String, _ owner: String) {
        clearNotifications { $0.ring.id == id && $0.owner == owner }
        guard !isSettled(id, owner) else { return }
        settled = Array((settled + [Self.key(id, owner)]).suffix(GuestReminders.maxSeen))
    }

    private func claim() -> Bool {
        quiet()
        lease = audio.claimGuestCall { [weak self] in self?.yielded() }
        return lease != nil
    }

    private func begin(_ ring: GuestRing, _ phase: Phase) {
        self.ring = ring
        self.phase = phase
        // Left, revoked, or the bot taken back or shared anew: nothing of it stays up.
        ending = app.session(ownerInbox: ring.guest.owner).map { session in
            session.callMustEnd(bot: ring.guest.bot).merge(with: session.$leaving.filter { $0 }.map { _ in "leaving" }).first()
        }?.sink { [weak self] _ in
            guard self?.ring?.id == ring.id else { return }
            self?.close()
        }
        guard isWaiting else { return }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.ring?.id == ring.id, self.isWaiting else { return }
                if self.now() >= ring.until { return self.finish(.notSaid(self.missed)) }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func ask() {
        guard let ring, let session = app.sharing(ring.guest)?.session else { return close() }
        phase = .answering(asked: true)
        work = Task { [weak self] in
            let words: String
            do {
                words = try await session.settleRing(id: ring.id, answer: true)
            } catch {
                guard !Task.isCancelled else { return }
                self?.refused((error as? GuestRequestError)?.code ?? "unreachable", ring)
                return
            }
            self?.settle(ring.id, ring.guest.owner)
            await self?.speak(words, ring)
        }
    }

    private func refused(_ code: String, _ ring: GuestRing) {
        guard self.ring?.id == ring.id else { return }
        switch code {
        case "taken": finish(.notSaid(AppLocalization.string("Answered on another device")))
        case "over": finish(.notSaid(missed))
        case "gone", "revoked", "not_yours":
            // The same, and its card goes too.
            self.ring?.text = ""
            app.session(ownerInbox: ring.guest.owner)?.dismissArrivedReminder(id: ring.id)
            finish(.notSaid(AppLocalization.string("This reminder was taken back.")))
        default:
            // Not settled: its notification can still be answered.
            return finish(.notSaid(String(format: AppLocalization.string("Couldn't reach %@'s Hermes, so it wasn't read aloud.", table: .rooms), ring.ownerName)))
        }
        settle(ring.id, ring.guest.owner)
    }

    private func speak(_ words: String, _ ring: GuestRing) async {
        // After the wait: still up, still shared, and the sound still ours.
        guard !Task.isCancelled, self.ring?.id == ring.id, phase == .answering(asked: true) else { return }
        guard let (session, _) = app.sharing(ring.guest) else { return close() }
        self.ring?.text = words
        guard lease != nil, !isOnPhone() else { return finish(.notSaid(Self.soundTaken)) }
        // The sign-in came up while the owner's Hermes was asked.
        guard !isCovered() else { return finish(.said(cut: true)) }
        phase = .speaking
        let cut: Bool
        do { cut = try await readout.say(words) } catch { cut = true }
        guard !Task.isCancelled, self.ring?.id == ring.id, phase == .speaking else { return }
        // Heard whole: its card has nothing left to say.
        if !cut { session.dismissArrivedReminder(id: ring.id) }
        finish(.said(cut: cut))
    }

    /// The owner's own call took the sound.
    private func yielded() {
        let wasOn = isBusy
        quiet()
        if wasOn { phase = .notSaid(Self.soundTaken) }
    }

    private func finish(_ phase: Phase) {
        quiet()
        self.phase = phase
    }

    private func quiet() {
        sound.stop()
        readout.stop()
        work?.cancel()
        work = nil
        timer?.cancel()
        timer = nil
        if let lease { audio.releaseGuestCall(lease) }
        lease = nil
    }

    /// Takes ringing notifications down. Read back by what they say, as the relay names them.
    static func clearDelivered(_ goes: @escaping @Sendable (GuestRingTap) -> Bool) {
        // Called back off the main thread.
        UNUserNotificationCenter.current().getDeliveredNotifications { @Sendable delivered in
            let gone = delivered.filter {
                $0.request.content.categoryIdentifier == GuestRingNotifications.categoryIdentifier
                    && GuestNotifications.ringTap(userInfo: $0.request.content.userInfo).map(goes) == true
            }.map(\.request.identifier)
            if !gone.isEmpty { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: gone) }
        }
    }
}

/// A verified push that rings, bound to the guest pairing its key was made for.
struct GuestRingTap: Equatable, Sendable {
    let owner: String
    let bot: String
    let text: String
    let ring: GuestRingNotifications.Ring
    /// Its notification makes no sound (`content.sound`): a ring in Conduit doesn't either.
    var isSilent = false
}

extension GuestApp {
    /// Answer, or a tap, on a ring's notification while the Keychain can't be read (just after a launch): tried
    /// again for a few seconds, as openTapped does, and still answered then. A newer tap takes its place.
    /// `opened` runs once it's known to be a ring's; `otherwise` when it opens nothing here.
    func openRingTapped(answer: Bool, with calls: GuestReminderCalls? = nil, delay: TimeInterval = GuestApp.tapReadDelay, tries: Int = GuestApp.tapReadTries,
                        read: @escaping @MainActor () -> GuestRingTap?, opened: @escaping @MainActor () -> Void = {},
                        otherwise: @escaping @MainActor () -> Void) {
        dropWaitingTap()
        let calls = calls ?? reminderCalls
        waitingTap = Task {
            for _ in 1..<max(tries, 2) {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled else { return }
                guard let tap = read() else { continue }
                guard answer || tap.ring.isRinging(at: Date()) else { break }
                opened()
                if calls.open(tap, answer: answer) { return }
                break
            }
            otherwise()
        }
    }
}

extension GuestNotifications {
    /// The ring a shown notification is of, silent as it is.
    nonisolated static func ringTap(content: UNNotificationContent) -> GuestRingTap? {
        ringTap(userInfo: content.userInfo, isSilent: content.sound == nil)
    }

    /// The same from a kept `userInfo`, for one that couldn't be read at once.
    nonisolated static func ringTap(userInfo: [AnyHashable: Any], isSilent: Bool) -> GuestRingTap? {
        var tap = ringTap(userInfo: userInfo)
        tap?.isSilent = isSilent
        return tap
    }

    /// nil for any other push, one that can't be opened, or one whose guest record can't be read: those go the
    /// ordinary way. Reading it uses nothing up: the ring's own id makes answering it twice harmless.
    nonisolated static func ringTap(userInfo: [AnyHashable: Any], store: E2EKeyStoring = KeychainE2EKeyStore(),
                                    guests: [GuestAccess]? = nil) -> GuestRingTap? {
        let known: [GuestAccess]? = guests ?? guestRecords()
        guard let known, case .verified(let verified) = NotificationE2E.evaluate(
            userInfo, records: store.records(), knownGatewayIDs: NotificationSharedSettings.knownGatewayIDs,
            keysProvisioned: NotificationSharedSettings.keysProvisioned),
            let ring = GuestRingNotifications.ring(verified.content),
            let bound = boundRoute(record: verified.record, payload: verified.routingPayload, guests: known),
            let bot = bound.bot else { return nil }
        return GuestRingTap(owner: bound.owner, bot: bot, text: verified.content["body"] as? String ?? "", ring: ring)
    }

    /// Whether a ring's push that gives no tap is from an owner this device isn't a guest of any more, so nothing is
    /// left to answer. Not one that can't be read, or a guest's whose key changed: those can still be real.
    nonisolated static func ringHasNoGuest(userInfo: [AnyHashable: Any], store: E2EKeyStoring = KeychainE2EKeyStore(),
                                           guests: [GuestAccess]?) -> Bool {
        guard let guests else { return false }
        if guests.isEmpty { return true }
        guard case .verified(let verified) = NotificationE2E.evaluate(
            userInfo, records: store.records(), knownGatewayIDs: NotificationSharedSettings.knownGatewayIDs,
            keysProvisioned: NotificationSharedSettings.keysProvisioned),
            let owner = route(verified.routingPayload)?.owner else { return false }
        return !guests.contains { $0.ownerInbox == owner }
    }
}

extension GuestSession {
    /// Answers or declines a reminder that calls, for this device. The words come with the owner's ok, and only
    /// the first device gets one: `taken`, `over` and `gone` say why not.
    func settleRing(id: String, answer: Bool) async throws -> String {
        let data = try await request("guest.ring", [.init("id", .string(id)), .init("did", .string(answer ? "answer" : "decline"))])
        return data["text"]?.string ?? ""
    }
}

extension GuestRingNotifications {
    /// Answer opens Conduit, which is what speaks, so iOS asks to unlock first; Decline is done in the background.
    static func category() -> UNNotificationCategory {
        let answer = UNNotificationAction(identifier: answerActionIdentifier,
                                          title: AppLocalization.string("Answer", table: .rooms), options: [.foreground])
        let decline = UNNotificationAction(identifier: declineActionIdentifier,
                                           title: AppLocalization.string("Decline"), options: [.destructive])
        return UNNotificationCategory(identifier: categoryIdentifier, actions: [answer, decline], intentIdentifiers: [], options: [])
    }
}
