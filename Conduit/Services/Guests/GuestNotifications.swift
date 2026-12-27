import CryptoKit
import Foundation

/// A tapped guest notification's place: the owner (their guest inbox), the bot and the chat.
struct GuestRoute: Equatable, Sendable {
    let owner: String
    let bot: String?
    let chat: String?
    /// The sign-in and the sharing of the bot this device had when it was tapped (`GuestApp.open`):
    /// one that waits never opens under a later one.
    /// `share` is empty for a listed bot whose sharing has no id, nil for a bot not listed then.
    var device: String? = nil
    var share: String? = nil
}

/// What turning a guest's notifications on needs of the push service (a fake in tests).
@MainActor
protocol GuestPushPairing: AnyObject {
    func guestPairing(dashboardID: UUID) async throws -> (code: String, relayURL: URL, installationID: String)
    @discardableResult
    func saveGuestKey(kid: String, secret: Data, installationID: String, gatewayID: String, dashboardID: UUID) -> Bool
    func removeGuestKey(kid: String)
    /// Drops the relay pairing the key `kid` was saved under, from this device: the owner's
    /// later pushes are refused at the relay.
    func dropGuestPairing(kid: String) async
    /// The same for a pairing whose key was never saved.
    func dropGuestGateway(_ gatewayID: String) async
    /// The key is still here (turning the app's notifications off, or a relay move, removes it).
    func holdsGuestKey(kid: String) -> Bool
}

extension PushNotificationService: GuestPushPairing {}

/// What it needs of the owner's session.
@MainActor
protocol GuestPushRegistering: AnyObject {
    var access: GuestAccess { get }
    /// Still this owner's guest: not left, revoked or stopped.
    var isLive: Bool { get }
    func registerPush(relayURL: URL, code: String, installationID: String, kid: String, secret: Data) async throws -> String
    @discardableResult
    func update(_ change: (inout GuestAccess) -> Void) -> Bool
}

extension GuestSession: GuestPushRegistering {}

/// A guest's notifications from one owner (guest access stage 3): one relay pairing per owner,
/// minted under a UUID made for it alone, claimed by the owner's plugin (`guest.push`), and a key
/// saved under the gateway the owner's reply names, so the extension opens what the owner seals.
/// Off until the guest turns it on in Settings; Leave, revoke and off remove the key.
@MainActor
enum GuestNotifications {
    /// Why turning on didn't work, in the guest's words.
    static var couldNotTurnOn: String {
        AppLocalization.string("Notifications couldn't be turned on. Try again later.", table: .rooms)
    }

    /// A claimed gateway may appear in a sweep before the owner's reply names it.
    private(set) static var registering = Set<UUID>()

    /// Turns this owner's notifications on, or again with a new key: the new key is saved before
    /// the old one goes. Returns nil, or the words for why not.
    static func turnOn(_ session: GuestPushRegistering, push: GuestPushPairing) async -> String? {
        let dashboardID = session.access.pushDashboardID ?? UUID()
        guard registering.insert(dashboardID).inserted else { return couldNotTurnOn }
        defer { registering.remove(dashboardID) }
        if session.access.pushDashboardID == nil {
            guard session.update({
                $0.pushDashboardID = dashboardID
                $0.pushStartedAt = Date()
            }) else { return couldNotTurnOn }
        } else if session.access.pushKid == nil {
            // A retry re-arms the bounded shield from this attempt; best effort so a
            // record that refuses the timestamp still gets its claim (the live
            // registering set covers it while the attempt runs).
            _ = session.update { $0.pushStartedAt = Date() }
        }
        do {
            let pairing = try await push.guestPairing(dashboardID: dashboardID)
            let kid = NotificationE2E.newKid()
            let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            let gateway = try await session.registerPush(relayURL: pairing.relayURL, code: pairing.code,
                                                         installationID: pairing.installationID, kid: kid, secret: secret)
            // Left or revoked while the owner claimed it: no key is kept, and the pairing goes.
            guard session.isLive else {
                retire(kid: kid)
                await push.dropGuestGateway(gateway)
                return couldNotTurnOn
            }
            guard push.saveGuestKey(kid: kid, secret: secret, installationID: pairing.installationID, gatewayID: gateway,
                                    dashboardID: dashboardID) else {
                // The owner claimed the pairing, but no key opens it here: it goes, and a push
                // sealed for it opens the guest home.
                retire(kid: kid)
                await push.dropGuestGateway(gateway)
                return couldNotTurnOn
            }
            let old = session.access.pushKid
            // The record keeps the key it installed: a save that fails rolls the key and pairing back.
            guard session.update({
                $0.pushKid = kid
                $0.pushStartedAt = nil
            }) else {
                retire(kid: kid)
                push.removeGuestKey(kid: kid)
                await push.dropGuestGateway(gateway)
                return couldNotTurnOn
            }
            if let old, old != kid {
                retire(kid: old)
                push.removeGuestKey(kid: old)
            }
            return nil
        } catch let error as PushNotificationError {
            // A denied permission says how to allow it in Settings, as Settings > Notifications does.
            if case .permissionDenied = error { return error.errorDescription ?? couldNotTurnOn }
            return couldNotTurnOn
        } catch {
            return couldNotTurnOn
        }
    }

    /// On in Settings: a key was made for this owner and is still here.
    static func isOn(_ access: GuestAccess, push: GuestPushPairing) -> Bool {
        access.pushKid.map(push.holdsGuestKey(kid:)) ?? false
    }

    /// Off: the device drops the relay pairing, so the owner's pushes stop at the relay, and the key
    /// goes, so one already on its way can't be opened. Waits for the relay drop so Off isn't reported
    /// before the relay knows.
    @discardableResult
    static func turnOff(_ session: GuestPushRegistering, push: GuestPushPairing) async -> Bool {
        guard let kid = session.access.pushKid else { return true }
        // Save Off first: if the record can't be written, keep the key and pairing
        // rather than leaving a saved record naming a kid whose key is gone.
        guard session.update({ $0.pushKid = nil }) else { return false }
        await push.dropGuestPairing(kid: kid)
        retire(kid: kid)
        push.removeGuestKey(kid: kid)
        return true
    }

    /// Leave or revoke, with no session to update: just the key.
    static func removeKey(kid: String) {
        retire(kid: kid)
        PushNotificationService.e2eKeyStore.remove(kid: kid)
    }

    static let retiredKidsKey = "guest.retiredPushKids"

    /// A guest key removed (off, Leave, revoke, a new key): a push sealed for it that's tapped
    /// later can't be opened, but is still a guest's, so it opens the guest home and never a
    /// dashboard. The newest 64 are kept.
    nonisolated static func retire(kid: String, defaults: UserDefaults = .standard) {
        var kids = defaults.stringArray(forKey: retiredKidsKey) ?? []
        kids.removeAll { $0 == kid }
        kids.append(kid)
        defaults.set(Array(kids.suffix(64)), forKey: retiredKidsKey)
    }

    /// A tapped push sealed for a guest key this device removed.
    nonisolated static func isRetiredGuestPush(_ userInfo: [AnyHashable: Any], defaults: UserDefaults = .standard) -> Bool {
        guard let kid = NotificationE2E.envelopeKid(userInfo) else { return false }
        return isRetiredGuestKid(kid, defaults: defaults)
    }

    nonisolated static func isRetiredGuestKid(_ kid: String, defaults: UserDefaults = .standard) -> Bool {
        (defaults.stringArray(forKey: retiredKidsKey) ?? []).contains(kid)
    }

    /// The saved guest records, read from the Keychain without the main-actor store (a tap can arrive off it).
    /// nil when they can't be read now, which is never the same as having none.
    nonisolated static func guestRecords() -> [GuestAccess]? {
        switch KeychainHelper.readGuestAccess() {
        case .empty: return []
        case .unreadable: return nil
        case .data(let data): return try? JSONDecoder().decode([GuestAccess].self, from: data)
        }
    }

    /// What a tapped push is, as far as this device's keys and guest records say now.
    enum Tap: Equatable, Sendable {
        case guest(GuestRoute)
        /// Not a guest's: a dashboard's, as before.
        case other
        /// The keys or the records can't be read now. `isGuests`: it opened with a key here and
        /// names a guest inbox, so whatever becomes of it, it's never a dashboard's.
        case unreadable(isGuests: Bool)
    }

    /// The home-only place: the guest app's home, closing whatever chat was open, never a dashboard.
    nonisolated static let guestHome = GuestRoute(owner: "", bot: nil, chat: nil)

    /// A verified guest push's place, bound to the guest pairing whose dashboard its key was
    /// made for: the owner is that pairing's, never only what the payload says.
    nonisolated static func boundRoute(record: E2EKeyRecord, payload: [String: Any], guests: [GuestAccess]) -> GuestRoute? {
        guard let dashboard = record.dashboardID,
              let access = guests.first(where: { $0.pushDashboardID?.uuidString == dashboard }),
              access.pushKid == record.kid else { return nil }
        if let named = payload["guest"] as? String, RoomEnvelope.matches(named, "^[A-Za-z0-9_-]{43}$"),
           named != access.ownerInbox { return nil }
        let bot = (payload["profile"] as? String) ?? (payload["profile_name"] as? String)
        let chat = payload["session_id"] as? String
        return GuestRoute(owner: access.ownerInbox, bot: bot?.isEmpty == false ? bot : nil, chat: chat?.isEmpty == false ? chat : nil)
    }

    /// The place a guest push names, from its verified routing payload; nil for any other push.
    nonisolated static func route(_ payload: [String: Any]) -> GuestRoute? {
        guard let owner = payload["guest"] as? String, RoomEnvelope.matches(owner, "^[A-Za-z0-9_-]{43}$") else { return nil }
        let bot = (payload["profile"] as? String) ?? (payload["profile_name"] as? String)
        let chat = payload["session_id"] as? String
        return GuestRoute(owner: owner, bot: bot?.isEmpty == false ? bot : nil, chat: chat?.isEmpty == false ? chat : nil)
    }

    /// A tapped notification's guest place: only a push that opens with this device's key.
    /// Its owner comes from the guest pairing whose dashboard the key was made for, never from
    /// the payload alone; a replayed push opens only the guest home.
    nonisolated static func route(userInfo: [AnyHashable: Any], store: E2EKeyStoring = KeychainE2EKeyStore(),
                                  guests: [GuestAccess]? = nil, seen: E2ESeenStore = .shared) -> GuestRoute? {
        guard case .guest(let route) = tap(userInfo: userInfo, store: store, guests: guests ?? guestRecords(), seen: seen) else { return nil }
        return route
    }

    /// `route`, telling a push that isn't a guest's from one that can't be read yet. `guests` nil: unreadable.
    nonisolated static func tap(userInfo: [AnyHashable: Any], store: E2EKeyStoring = KeychainE2EKeyStore(),
                                guests: [GuestAccess]?, seen: E2ESeenStore = .shared) -> Tap {
        // Every guest push is sealed, and the extension keeps the key id of one it couldn't open.
        guard let kid = NotificationE2E.guestHomeKid(userInfo) ?? NotificationE2E.envelopeKid(userInfo) else { return .other }
        let keys = store.readRecords()
        let evaluation = NotificationE2E.evaluate(
            userInfo,
            records: keys ?? [],
            knownGatewayIDs: NotificationSharedSettings.knownGatewayIDs,
            keysProvisioned: NotificationSharedSettings.keysProvisioned
        )
        if case .verified(let verified) = evaluation {
            let isGuests = verified.routingPayload["guest"] is String
            guard let guests else { return isGuests ? .unreadable(isGuests: true) : .other }
            guard let bound = boundRoute(record: verified.record, payload: verified.routingPayload, guests: guests) else {
                // A guest's, for a pairing this device doesn't have any more: the home, never a dashboard.
                return isGuests ? .guest(guestHome) : .other
            }
            // A sealed message routes once: a replay of it opens only the guest home.
            guard seen.insert(verified.envelope.replayKey, namespace: "guest") else { return .guest(guestHome) }
            return .guest(bound)
        }
        // A guest push whose key was removed, or is current but the push expired: a known guest key
        // (retired or current) opens the guest home, never a dashboard.
        if isRetiredGuestKid(kid) { return .guest(guestHome) }
        let isGuests = guests?.contains { $0.pushKid == kid } ?? false
        guard keys != nil, guests != nil else { return .unreadable(isGuests: isGuests) }
        return isGuests ? .guest(guestHome) : .other
    }
}
