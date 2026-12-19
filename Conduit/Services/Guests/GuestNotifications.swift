import CryptoKit
import Foundation

/// A tapped guest notification's place: the owner (their guest inbox), the bot and the chat.
struct GuestRoute: Equatable, Sendable {
    let owner: String
    let bot: String?
    let chat: String?
}

/// What turning a guest's notifications on needs of the push service (a fake in tests).
@MainActor
protocol GuestPushPairing: AnyObject {
    func guestPairing(dashboardID: UUID) async throws -> (code: String, relayURL: URL, installationID: String)
    @discardableResult
    func saveGuestKey(kid: String, secret: Data, installationID: String, gatewayID: String, dashboardID: UUID) -> Bool
    func removeGuestKey(kid: String)
}

extension PushNotificationService: GuestPushPairing {}

/// What it needs of the owner's session.
@MainActor
protocol GuestPushRegistering: AnyObject {
    var access: GuestAccess { get }
    func registerPush(relayURL: URL, code: String, installationID: String, kid: String, secret: Data) async throws -> String
    func update(_ change: (inout GuestAccess) -> Void)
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

    /// Turns this owner's notifications on, or again with a new key: the new key is saved before
    /// the old one goes. Returns nil, or the words for why not.
    static func turnOn(_ session: GuestPushRegistering, push: GuestPushPairing) async -> String? {
        let dashboardID = session.access.pushDashboardID ?? UUID()
        if session.access.pushDashboardID == nil { session.update { $0.pushDashboardID = dashboardID } }
        do {
            let pairing = try await push.guestPairing(dashboardID: dashboardID)
            let kid = NotificationE2E.newKid()
            let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            let gateway = try await session.registerPush(relayURL: pairing.relayURL, code: pairing.code,
                                                         installationID: pairing.installationID, kid: kid, secret: secret)
            guard push.saveGuestKey(kid: kid, secret: secret, installationID: pairing.installationID, gatewayID: gateway,
                                    dashboardID: dashboardID) else { return couldNotTurnOn }
            let old = session.access.pushKid
            session.update { $0.pushKid = kid }
            if let old, old != kid { push.removeGuestKey(kid: old) }
            return nil
        } catch {
            return couldNotTurnOn
        }
    }

    /// Off: the key goes, so a later push from this owner can't be opened.
    static func turnOff(_ session: GuestPushRegistering, push: GuestPushPairing) {
        guard let kid = session.access.pushKid else { return }
        push.removeGuestKey(kid: kid)
        session.update { $0.pushKid = nil }
    }

    /// Leave or revoke, with no session to update: just the key.
    static func removeKey(kid: String) {
        PushNotificationService.e2eKeyStore.remove(kid: kid)
    }

    /// The place a guest push names, from its verified routing payload; nil for any other push.
    nonisolated static func route(_ payload: [String: Any]) -> GuestRoute? {
        guard let owner = payload["guest"] as? String, RoomEnvelope.matches(owner, "^[A-Za-z0-9_-]{43}$") else { return nil }
        let bot = (payload["profile"] as? String) ?? (payload["profile_name"] as? String)
        let chat = payload["session_id"] as? String
        return GuestRoute(owner: owner, bot: bot?.isEmpty == false ? bot : nil, chat: chat?.isEmpty == false ? chat : nil)
    }

    /// A tapped notification's guest place: only a push that opens with this device's key.
    nonisolated static func route(userInfo: [AnyHashable: Any], store: E2EKeyStoring = KeychainE2EKeyStore()) -> GuestRoute? {
        guard case .verified(let verified) = NotificationE2E.evaluate(
            userInfo,
            records: store.records(),
            knownGatewayIDs: NotificationSharedSettings.knownGatewayIDs,
            keysProvisioned: NotificationSharedSettings.keysProvisioned
        ) else { return nil }
        return route(verified.routingPayload)
    }
}
